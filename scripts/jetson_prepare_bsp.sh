#!/usr/bin/env bash
#
# jetson_prepare_bsp.sh
# 自动下载并初始化指定版本 NVIDIA L4T 的 Linux_for_Tegra（BSP + Sample Root Filesystem）
#
# 示例（JetPack 6.2.2 / L4T R36.5.0）:
#   sudo ./scripts/jetson_prepare_bsp.sh --release 36.5.0 --dest ~/nvidia/JetPack_6.2.2

set -euo pipefail

SCRIPT_NAME="$(basename "$0")"
RELEASE="36.5.0"
DEST_DIR=""
KEEP_ARCHIVES=0

usage() {
  cat <<EOF
用法:
  sudo ${SCRIPT_NAME} [选项]

选项:
  --release <VER>    L4T 版本号（默认: ${RELEASE}，对应 JetPack 6.2.2）
                     常见版本: 36.5.0 (JP 6.2.2), 36.4.4 (JP 6.2.1), 36.4.3 (JP 6.2), 35.6.0 (JP 5.1.4)
  --dest <DIR>       存放 Linux_for_Tegra 的纯英文目标目录（默认: ~/nvidia/L4T_R<VER>）
  --keep-archives    解压完成后保留 .tbz2 压缩包（默认删除以节省约 2.5 GB 空间）
  -h, --help         显示帮助信息
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --release)
      RELEASE="$2"
      shift 2
      ;;
    --dest)
      DEST_DIR="$2"
      shift 2
      ;;
    --keep-archives)
      KEEP_ARCHIVES=1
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

if [ "$(id -u)" -ne 0 ]; then
  echo "[ERROR] 请使用 sudo 运行本脚本（解压 rootfs 与 apply_binaries.sh 需要 root 权限）。" >&2
  exit 1
fi

MAJOR="${RELEASE%%.*}"
MINOR="${RELEASE#*.}"
BASE_URL="https://developer.download.nvidia.com/embedded/L4T/r${MAJOR}_Release_v${MINOR}/release"
BSP_FILE="Jetson_Linux_R${RELEASE}_aarch64.tbz2"
ROOTFS_FILE="Tegra_Linux_Sample-Root-Filesystem_R${RELEASE}_aarch64.tbz2"

if [ -z "${DEST_DIR}" ]; then
  home_dir="${HOME}"
  if [ -n "${SUDO_USER:-}" ]; then
    home_dir="$(getent passwd "${SUDO_USER}" | cut -d: -f6)"
  fi
  DEST_DIR="${home_dir}/nvidia/L4T_R${RELEASE}"
fi

mkdir -p "${DEST_DIR}"
cd "${DEST_DIR}"

echo "[INFO] 目标目录: ${DEST_DIR}"
echo "[INFO] 下载 BSP: ${BASE_URL}/${BSP_FILE}"
curl -fL -C - -o "${BSP_FILE}" "${BASE_URL}/${BSP_FILE}"

echo "[INFO] 下载 Sample Root Filesystem: ${BASE_URL}/${ROOTFS_FILE}"
curl -fL -C - -o "${ROOTFS_FILE}" "${BASE_URL}/${ROOTFS_FILE}"

TAR_OPT=("-xf")
if command -v lbzip2 >/dev/null 2>&1; then
  TAR_OPT=("-I" "lbzip2" "-xf")
fi

echo "[INFO] 解压 ${BSP_FILE}..."
tar "${TAR_OPT[@]}" "${BSP_FILE}"

echo "[INFO] 解压 ${ROOTFS_FILE} 到 Linux_for_Tegra/rootfs/..."
if command -v lbzip2 >/dev/null 2>&1; then
  tar -I lbzip2 -xpf "${ROOTFS_FILE}" -C Linux_for_Tegra/rootfs/
else
  tar -xpf "${ROOTFS_FILE}" -C Linux_for_Tegra/rootfs/
fi

if [ "${KEEP_ARCHIVES}" -eq 0 ]; then
  rm -f "${BSP_FILE}" "${ROOTFS_FILE}"
fi

cd Linux_for_Tegra
echo "[INFO] 安装宿主机刷机依赖..."
./tools/l4t_flash_prerequisites.sh

echo "[INFO] 执行 apply_binaries.sh..."
./apply_binaries.sh

echo "[INFO] 配置完成！Linux_for_Tegra 路径: ${DEST_DIR}/Linux_for_Tegra"
