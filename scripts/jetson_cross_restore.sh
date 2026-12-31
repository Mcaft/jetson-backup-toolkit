#!/usr/bin/env bash
#
# jetson_cross_restore.sh
# Jetson Orin 系列跨机型 / 跨硬盘容量通用系统灌装脚本
#
# 适用场景：
#   解决官方 l4t_backup_restore.sh 无法跨模组 SKU（如 Orin NX 16GB -> 8GB）
#   或无法大盘还原小盘（如 512GB NVMe -> 256GB NVMe）的问题。
#
# 核心原理（零宿主机额外大空间占用）：
#   阶段 1 (--flash-base)    : 用官方原版 rootfs 刷入目标机匹配的 QSPI 引导与全新分区表
#   阶段 2 (--restore-rootfs): 启动 initrd 并通过 NFS 将黄金母包 nvme0n1p1.tar.zst 直接
#                              流式解压至目标机根分区，同时自动修正：
#                                1) /boot/extlinux/extlinux.conf 中的 root=PARTUUID
#                                2) /etc/fstab 中的 /boot/efi 分区 UUID
#                                3) /etc/nvpmodel.conf（按目标机 board_spec 自动匹配 SKU）

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib_l4t.sh
source "${SCRIPT_DIR}/lib_l4t.sh"

SCRIPT_NAME="$(basename "$0")"
ACTION=""
L4T_DIR="${L4T_DIR:-}"
TARGET_RELEASE=""
SEARCH_ROOTS=()
BOARD="jetson-orin-nano-devkit"
STORAGE_DEV="nvme0n1"
ROOT_PART="nvme0n1p1"
ROOTFS_ARCHIVE=""
SKIP_INITRD=0
NO_REBOOT=0
UDISKS_WAS_ACTIVE=0
NFS_EXPORTED_DIR=""
TARGET_IP="fc00:1:1::2"
HOST_IP="fc00:1:1::1"
NFS_SUBNET="[fc00:1:1::/48]"

usage() {
  cat <<EOF
用法:
  sudo ${SCRIPT_NAME} <flash-base|restore-rootfs> [选项]

子命令:
  flash-base             第 1 步：给目标机刷入同版本官方 QSPI 引导与适配本机硬盘容量的分区表
  restore-rootfs         第 2 步：进入 initrd，通过 NFS 将黄金母包 (*.tar.zst) 流式灌入目标机
                                 并自动修正 PARTUUID、EFI UUID 和 nvpmodel 功耗配置

选项:
  --l4t-dir <PATH>       显式指定 Linux_for_Tegra 路径（省略时自动全盘常见目录及挂载盘搜索）
  --release <VER>        存在多个 Linux_for_Tegra 时按 L4T 版本自动匹配（如 36.5.0）
  --search-root <DIR>    追加自动搜索根目录（可多次指定，例如外接硬盘挂载点）
  --board <NAME>         板级配置名（默认: ${BOARD}）
  --device <DEV>         目标外置磁盘名（默认: ${STORAGE_DEV}）
  --root-part <PART>     目标根分区名（默认: ${ROOT_PART}）
  --archive <FILE>       显式指定黄金根文件系统压缩包路径（省略时自动查找
                         <L4T_DIR>/tools/backup_restore/images/nvme0n1p1.tar.zst 或全盘 *.tar.zst）
                         注意：建议位于本机 ext4 等支持 NFS 导出的文件系统上
  --skip-initrd          目标机已处于 initrd（fc00:1:1::2 可连通）时跳过加载 initrd 步骤
  --no-reboot            灌装完成后不自动重启目标机，便于人工检查
  -h, --help             显示帮助信息

典型工作流（16GB/512GB -> 8GB/256GB）:
  # 1) 目标机进入 Force Recovery 模式后，刷入匹配的 R36.5.0 QSPI + 256GB 分区表
  sudo ${SCRIPT_NAME} flash-base

  # 2) 目标机再次进入 Force Recovery 模式后，流式灌入备份母包并自动修正配置
  sudo ${SCRIPT_NAME} restore-rootfs
EOF
}

log_info() { echo "[INFO] $*"; }
log_warn() { echo "[WARN] $*" >&2; }
log_err()  { echo "[ERROR] $*" >&2; }

cleanup() {
  if [ -n "${NFS_EXPORTED_DIR}" ]; then
    log_info "清理临时 NFS 导出: ${NFS_EXPORTED_DIR}"
    exportfs -u "${NFS_SUBNET}:${NFS_EXPORTED_DIR}" 2>/dev/null || true
  fi
  if [ "${UDISKS_WAS_ACTIVE}" -eq 1 ]; then
    log_info "恢复 udisks2.service ..."
    systemctl start udisks2.service || true
  fi
}
trap cleanup EXIT

prepare_host() {
  if systemctl is-active --quiet udisks2.service 2>/dev/null; then
    UDISKS_WAS_ACTIVE=1
    log_info "临时停止 udisks2.service ..."
    systemctl stop udisks2.service
  fi

  log_info "确保 nfs-kernel-server 已启动..."
  service nfs-kernel-server start

  if [ -w /sys/module/usbcore/parameters/autosuspend ]; then
    log_info "临时关闭 USB 自动休眠 (autosuspend=-1)..."
    echo -1 > /sys/module/usbcore/parameters/autosuspend
  fi
}

check_recovery_usb() {
  if ! command -v lsusb >/dev/null 2>&1; then
    return
  fi
  local nv_dev
  nv_dev="$(lsusb | grep -i "0955:" || true)"
  if [ -z "${nv_dev}" ]; then
    log_err "未检测到 NVIDIA USB 设备，请先将目标机进入 Force Recovery 模式。"
    exit 1
  fi
  echo "${nv_dev}"
  if echo "${nv_dev}" | grep -q "0955:7020"; then
    log_err "当前设备处于正常开机模式 (0955:7020)，请先进入 Force Recovery 恢复模式。"
    exit 1
  fi
}

if [ $# -lt 1 ]; then
  usage
  exit 1
fi

case "$1" in
  flash-base|restore-rootfs)
    ACTION="$1"
    shift
    ;;
  -h|--help)
    usage
    exit 0
    ;;
  *)
    log_err "未知子命令: $1"
    usage
    exit 1
    ;;
esac

while [ $# -gt 0 ]; do
  case "$1" in
    --l4t-dir)
      L4T_DIR="$2"
      shift 2
      ;;
    --release)
      TARGET_RELEASE="$2"
      shift 2
      ;;
    --search-root)
      SEARCH_ROOTS+=("$2")
      shift 2
      ;;
    --board)
      BOARD="$2"
      shift 2
      ;;
    --device)
      STORAGE_DEV="$2"
      shift 2
      ;;
    --root-part)
      ROOT_PART="$2"
      shift 2
      ;;
    --archive)
      ROOTFS_ARCHIVE="$2"
      shift 2
      ;;
    --skip-initrd)
      SKIP_INITRD=1
      shift
      ;;
    --no-reboot)
      NO_REBOOT=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      log_err "未知参数: $1"
      usage
      exit 1
      ;;
  esac
done

if [ "$(id -u)" -ne 0 ]; then
  log_err "请使用 sudo 运行本脚本。"
  exit 1
fi

l4t_auto_select "tools/kernel_flash/l4t_initrd_flash.sh" "${TARGET_RELEASE}" 4 "${SEARCH_ROOTS[@]}"

if [ "${ACTION}" = "flash-base" ]; then
  check_recovery_usb
  prepare_host
  log_info "开始第 1 步：刷入 ${BOARD} 官方 QSPI 与 ${ROOT_PART} 底层分区..."
  cd "${L4T_DIR}"
  ./tools/kernel_flash/l4t_initrd_flash.sh \
    --external-device "${ROOT_PART}" \
    -c tools/kernel_flash/flash_l4t_t234_nvme.xml \
    -p "--no-systemimg -c bootloader/generic/cfg/flash_t234_qspi.xml" \
    --showlogs --network usb0 "${BOARD}" internal
  log_info "第 1 步完成！请再次将目标机进入 Force Recovery 模式，然后运行："
  log_info "  sudo ${SCRIPT_NAME} restore-rootfs"
  exit 0
fi

# ACTION == restore-rootfs
l4t_auto_select_archive "${L4T_DIR}" "${ROOT_PART}" 4 "${SEARCH_ROOTS[@]}"

if ! command -v sshpass >/dev/null 2>&1; then
  log_err "缺少依赖 sshpass，请先运行: sudo apt-get install -y sshpass"
  exit 1
fi

ARCHIVE_DIR="$(cd "$(dirname "${ROOTFS_ARCHIVE}")" && pwd)"
ARCHIVE_FILE="$(basename "${ROOTFS_ARCHIVE}")"
l4t_warn_if_non_nfs_fs "${ARCHIVE_DIR}"

prepare_host

if [ "${SKIP_INITRD}" -eq 0 ]; then
  check_recovery_usb
  log_info "加载目标机临时 initrd 系统（不重刷 QSPI）..."
  cd "${L4T_DIR}"
  ./tools/kernel_flash/l4t_initrd_flash.sh --initrd --showlogs --network usb0 "${BOARD}" internal
else
  log_info "已跳过加载 initrd，直接连接 ${TARGET_IP}..."
fi

log_info "临时导出母包目录至 NFS: ${ARCHIVE_DIR}"
exportfs -o rw,nohide,insecure,no_subtree_check,async,no_root_squash "${NFS_SUBNET}:${ARCHIVE_DIR}"
NFS_EXPORTED_DIR="${ARCHIVE_DIR}"

log_info "连接目标机 ${TARGET_IP} 执行流式灌装与配置修正..."
sshpass -p root ssh \
  -o StrictHostKeyChecking=no \
  -o UserKnownHostsFile=/dev/null \
  -o ServerAliveInterval=15 \
  -o ServerAliveCountMax=3 \
  -o ConnectTimeout=15 \
  "root@${TARGET_IP}" \
  "STORAGE_DEV='${STORAGE_DEV}' ROOT_PART='${ROOT_PART}' HOST_IP='${HOST_IP}' ARCHIVE_DIR='${ARCHIVE_DIR}' ARCHIVE_FILE='${ARCHIVE_FILE}' NO_REBOOT='${NO_REBOOT}' bash -se" <<'EOF'
mkdir -p /mnt /tmp/mnt_target
if mountpoint -q /mnt; then
  umount /mnt
fi
mount -o nolock "[${HOST_IP}]:${ARCHIVE_DIR}" /mnt

if [ ! -b "/dev/${ROOT_PART}" ]; then
  echo "[ERROR] 目标机不存在块设备 /dev/${ROOT_PART}" >&2
  lsblk
  exit 1
fi

echo ">>> [1/5] 目标机硬件与磁盘信息："
if [ -f /etc/board_spec.txt ]; then
  echo "board_spec: $(cat /etc/board_spec.txt)"
fi
lsblk -o NAME,SIZE,TYPE,FSTYPE "/dev/${STORAGE_DEV}"

echo ">>> [2/5] 格式化目标根分区 /dev/${ROOT_PART}（保留 GPT PARTUUID）..."
mkfs.ext4 -F "/dev/${ROOT_PART}"
sync

echo ">>> [3/5] 挂载并流式解压 ${ARCHIVE_FILE}（耗时取决于体积，约 2~5 分钟）..."
mount "/dev/${ROOT_PART}" /tmp/mnt_target
tar -I zstd -xpf "/mnt/${ARCHIVE_FILE}" \
  --warning=no-timestamp --checkpoint=10000 \
  --numeric-owner --xattrs --xattrs-include='*' \
  -C /tmp/mnt_target

echo ">>> [4/5] 自动修正 PARTUUID、EFI UUID 与 nvpmodel 功耗配置..."
NEW_PARTUUID="$(blkid -s PARTUUID -o value "/dev/${ROOT_PART}")"
EFI_DEV="$(blkid -t TYPE=vfat -o device | grep "^/dev/${STORAGE_DEV}" | head -n 1 || true)"
NEW_EFI_UUID=""
if [ -n "${EFI_DEV}" ]; then
  NEW_EFI_UUID="$(blkid -s UUID -o value "${EFI_DEV}")"
fi

echo "  新根分区 PARTUUID : ${NEW_PARTUUID}"
echo "  新 EFI 分区 (${EFI_DEV:-未检测到}) UUID: ${NEW_EFI_UUID:-N/A}"

EXTLINUX="/tmp/mnt_target/boot/extlinux/extlinux.conf"
if [ -f "${EXTLINUX}" ] && [ -n "${NEW_PARTUUID}" ]; then
  sed -i "s|root=PARTUUID=[^ ]*|root=PARTUUID=${NEW_PARTUUID}|g" "${EXTLINUX}"
  if grep -qE '^[[:space:]]*FDT[[:space:]]' "${EXTLINUX}"; then
    echo "[WARN] 检测到 extlinux.conf 中显式指定了 FDT，请确认其与当前目标模组 SKU 一致："
    grep -E '^[[:space:]]*FDT[[:space:]]' "${EXTLINUX}"
  fi
fi

FSTAB="/tmp/mnt_target/etc/fstab"
if [ -f "${FSTAB}" ] && [ -n "${NEW_EFI_UUID}" ]; then
  sed -i "s|UUID=[^ ]*[[:space:]]\+/boot/efi|UUID=${NEW_EFI_UUID} /boot/efi|g" "${FSTAB}"
fi

if [ -f /etc/board_spec.txt ]; then
  TARGET_MOD="$(cut -d- -f1 /etc/board_spec.txt)"
  TARGET_SKU="$(cut -d- -f3 /etc/board_spec.txt)"
  NVP_CONF="/etc/nvpmodel/nvpmodel_p${TARGET_MOD}_${TARGET_SKU}.conf"
  if [ -f "/tmp/mnt_target${NVP_CONF}" ]; then
    ln -sf "${NVP_CONF}" /tmp/mnt_target/etc/nvpmodel.conf
    echo "  已更新 /etc/nvpmodel.conf -> ${NVP_CONF}"
  fi
fi

echo ">>> [5/5] 校验修正结果："
[ -f "${EXTLINUX}" ] && grep -E 'APPEND|FDT' "${EXTLINUX}" || true
[ -f "${FSTAB}" ] && cat "${FSTAB}" || true

sync
umount /tmp/mnt_target
umount /mnt

if [ "${NO_REBOOT}" -eq 1 ]; then
  echo "=== 灌装完成（--no-reboot 已启用，请手动重启目标机） ==="
else
  echo "=== 灌装完成，已触发目标机后台重启（1 秒后复位；如载板未自动重启可手动断电重开） ==="
  nohup sh -c 'sleep 1; reboot -f || reboot' </dev/null >/dev/null 2>&1 &
  exit 0
fi
EOF

log_info "全部步骤执行完毕！"
