#!/usr/bin/env bash
#
# jetson_rsync_clone.sh
# 同大版本 JetPack 之间的在线增量同步脚本（无需进入恢复模式、不挑硬盘容量与 8G/16G 模组）
#
# 适用场景：
#   源机与目标机均已正常开机且安装了同一大版本 JetPack（如均为 JetPack 6.2.x），
#   通过网线或 USB RNDIS 直接增量同步系统环境与用户文件，同时自动排除硬件/引导专属文件。

set -euo pipefail

SCRIPT_NAME="$(basename "$0")"
SRC=""
DST=""
DRY_RUN=0
DELETE_FLAG=0

usage() {
  cat <<EOF
用法:
  ${SCRIPT_NAME} --src <USER@SRC_HOST:/> --dst <DST_DIR_OR_HOST:/> [选项]

常见用法（推荐在目标机本地以 root 权限拉取源机文件）:
  sudo ${SCRIPT_NAME} --src root@192.168.1.10:/ --dst / --dry-run
  sudo ${SCRIPT_NAME} --src root@192.168.1.10:/ --dst /

选项:
  --src <SPEC>       同步源（如 root@192.168.55.1:/）
  --dst <SPEC>       同步目标（如 / 或本地备份目录 /mnt/usb/jetson_rootfs/）
  --dry-run          演练模式：只列出将要变更的文件，不实际写入
  --delete           删除目标端多余文件（谨慎使用，务必先 --dry-run 核对）
  -h, --help         显示帮助信息

说明:
  默认排除 /dev, /proc, /sys, /tmp, /run, /mnt, /media, /lost+found,
  /boot/*, /lib/modules/*, /etc/fstab, /etc/nvpmodel.conf,
  /etc/hostname, /etc/hosts, /etc/ssh/ssh_host_* 等硬件/主机专属文件。
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --src)
      SRC="$2"
      shift 2
      ;;
    --dst)
      DST="$2"
      shift 2
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --delete)
      DELETE_FLAG=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "[ERROR] 未知参数: $1" >&2
      usage
      exit 1
      ;;
  esac
done

if [ -z "${SRC}" ] || [ -z "${DST}" ]; then
  echo "[ERROR] 必须同时指定 --src 与 --dst。" >&2
  usage
  exit 1
fi

if ! command -v rsync >/dev/null 2>&1; then
  echo "[ERROR] 未找到 rsync，请先安装: sudo apt-get install -y rsync" >&2
  exit 1
fi

cmd=(
  rsync -aAXHv --numeric-owner --info=progress2
  --exclude=/dev/*
  --exclude=/proc/*
  --exclude=/sys/*
  --exclude=/tmp/*
  --exclude=/run/*
  --exclude=/mnt/*
  --exclude=/media/*
  --exclude=/lost+found
  --exclude=/boot/*
  --exclude=/lib/modules/*
  --exclude=/etc/fstab
  --exclude=/etc/nvpmodel.conf
  --exclude=/etc/hostname
  --exclude=/etc/hosts
  --exclude=/etc/machine-id
  --exclude=/etc/ssh/ssh_host_*
)

if [ "${DRY_RUN}" -eq 1 ]; then
  cmd+=(--dry-run)
fi

if [ "${DELETE_FLAG}" -eq 1 ]; then
  cmd+=(--delete)
fi

cmd+=("${SRC}" "${DST}")

echo "[INFO] 执行同步命令:"
printf '  %q' "${cmd[@]}"
echo ""

"${cmd[@]}"
echo "[INFO] 同步完成！"
