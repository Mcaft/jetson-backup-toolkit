#!/usr/bin/env bash
#
# jetson_backup.sh
# NVIDIA Jetson (Orin NX / Orin Nano / Xavier NX) 官方 USB 整机备份与同机型恢复封装脚本
#
# 功能：
#   - 自动检测 Recovery 模式 USB 连接（Vendor ID: 0955）
#   - 自动处理宿主机防干扰项（停止 udisks2、启动 nfs-kernel-server、关闭 USB 自动休眠）
#   - 退出时自动恢复 udisks2.service
#   - 封装官方 tools/backup_restore/l4t_backup_restore.sh 完成备份或同机型恢复

set -euo pipefail

SCRIPT_NAME="$(basename "$0")"
MODE=""
L4T_DIR="${L4T_DIR:-}"
BOARD="jetson-orin-nano-devkit"
STORAGE_DEV="nvme0n1"
UDISKS_WAS_ACTIVE=0

usage() {
  cat <<EOF
用法:
  sudo ${SCRIPT_NAME} <backup|restore> [选项]

模式:
  backup                 从处于恢复模式的 Jetson 整机备份至 <L4T_DIR>/tools/backup_restore/images/
  restore                将 images/ 中的备份恢复至同型号、容量 >= 源盘的 Jetson

选项:
  --l4t-dir <PATH>       Linux_for_Tegra 路径（默认自动查找 ~/nvidia/nvidia_sdk/*/Linux_for_Tegra）
  --board <NAME>         板级配置名（默认: ${BOARD}）
                           Orin NX / Orin Nano 官板: jetson-orin-nano-devkit
                           Xavier NX (eMMC):        jetson-xavier-nx-devkit-emmc
                           Xavier NX (SD):          jetson-xavier-nx-devkit
  --device <DEV>         外置存储设备名（默认: ${STORAGE_DEV}；设为 none 表示仅备份内置 eMMC/QSPI）
  -h, --help             显示帮助信息

示例:
  sudo ${SCRIPT_NAME} backup --board jetson-orin-nano-devkit --device nvme0n1
  sudo ${SCRIPT_NAME} restore --l4t-dir /path/to/Linux_for_Tegra --device nvme0n1
EOF
}

log_info() { echo "[INFO] $*"; }
log_warn() { echo "[WARN] $*" >&2; }
log_err()  { echo "[ERROR] $*" >&2; }

cleanup() {
  if [ "${UDISKS_WAS_ACTIVE}" -eq 1 ]; then
    log_info "恢复 udisks2.service ..."
    systemctl start udisks2.service || true
  fi
}
trap cleanup EXIT

detect_l4t_dir() {
  if [ -n "${L4T_DIR}" ]; then
    return
  fi
  local candidate
  local home_dir="${HOME}"
  if [ -n "${SUDO_USER:-}" ]; then
    home_dir="$(getent passwd "${SUDO_USER}" | cut -d: -f6)"
  fi
  for candidate in \
    "${PWD}/Linux_for_Tegra" \
    "${home_dir}"/nvidia/nvidia_sdk/*/Linux_for_Tegra; do
    if [ -f "${candidate}/tools/backup_restore/l4t_backup_restore.sh" ]; then
      L4T_DIR="${candidate}"
      return
    fi
  done
}

check_recovery_usb() {
  log_info "检查 USB 恢复模式连接..."
  if ! command -v lsusb >/dev/null 2>&1; then
    log_warn "未安装 lsusb，跳过 USB 检查"
    return
  fi
  local nv_dev
  nv_dev="$(lsusb | grep -i "0955:" || true)"
  if [ -z "${nv_dev}" ]; then
    log_err "未检测到任何 NVIDIA USB 设备，请先将 Jetson 进入 Force Recovery 模式并连接数据线。"
    exit 1
  fi
  echo "${nv_dev}"
  if echo "${nv_dev}" | grep -q "0955:7020"; then
    log_err "当前检测到的是 0955:7020（正常开机 RNDIS 模式），尚未进入 Force Recovery 恢复模式！"
    log_err "请断电短接 FC REC + GND 上电（或运行 sudo reboot --force forced-recovery）后重试。"
    exit 1
  fi
}

if [ $# -lt 1 ]; then
  usage
  exit 1
fi

case "$1" in
  backup|restore)
    MODE="$1"
    shift
    ;;
  -h|--help)
    usage
    exit 0
    ;;
  *)
    log_err "未知模式: $1"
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
    --board)
      BOARD="$2"
      shift 2
      ;;
    --device)
      STORAGE_DEV="$2"
      shift 2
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

detect_l4t_dir
if [ -z "${L4T_DIR}" ] || [ ! -x "${L4T_DIR}/tools/backup_restore/l4t_backup_restore.sh" ]; then
  log_err "未找到有效的 Linux_for_Tegra 目录，请通过 --l4t-dir 指定。"
  exit 1
fi

if [ ! -f "${L4T_DIR}/${BOARD}.conf" ]; then
  log_err "板级配置 ${L4T_DIR}/${BOARD}.conf 不存在，请检查 --board 参数。"
  exit 1
fi

check_recovery_usb

log_info "使用 BSP 目录: ${L4T_DIR}"
log_info "目标板级配置:  ${BOARD}"
log_info "目标存储设备:  ${STORAGE_DEV}"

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

cmd=("./tools/backup_restore/l4t_backup_restore.sh")
if [ "${STORAGE_DEV}" != "none" ] && [ -n "${STORAGE_DEV}" ]; then
  cmd+=("-e" "${STORAGE_DEV}")
fi

if [ "${MODE}" = "backup" ]; then
  cmd+=("-b" "${BOARD}")
else
  if [ ! -f "${L4T_DIR}/tools/backup_restore/images/nvpartitionmap.txt" ]; then
    log_err "未在 ${L4T_DIR}/tools/backup_restore/images/ 中找到 nvpartitionmap.txt，无法恢复。"
    exit 1
  fi
  cmd+=("-r" "${BOARD}")
fi

log_info "执行命令: ${cmd[*]}"
cd "${L4T_DIR}"
"${cmd[@]}"

if [ "${MODE}" = "backup" ]; then
  log_info "备份完成！产物路径: ${L4T_DIR}/tools/backup_restore/images"
  ls -lh "${L4T_DIR}/tools/backup_restore/images"
else
  log_info "恢复完成！可以给目标机断电重启。"
fi
