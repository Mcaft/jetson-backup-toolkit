#!/usr/bin/env bash
#
# jetson_find_l4t.sh
# 自动搜索本机与挂载存储中的所有 NVIDIA Linux_for_Tegra 目录，展示 L4T 版本、rootfs 与备份状态
#
# 示例:
#   ./scripts/jetson_find_l4t.sh
#   ./scripts/jetson_find_l4t.sh --deep
#   ./scripts/jetson_find_l4t.sh --search-root /mnt/ext_ssd
#   L4T_DIR="$(./scripts/jetson_find_l4t.sh --path-only)"

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib_l4t.sh
source "${SCRIPT_DIR}/lib_l4t.sh"

SCRIPT_NAME="$(basename "$0")"
MAX_DEPTH=4
PATH_ONLY=0
TARGET_RELEASE=""
SEARCH_ROOTS=()

usage() {
  cat <<EOF
用法:
  ${SCRIPT_NAME} [选项]

功能:
  自动搜索本机常见目录（\$HOME、~/nvidia、/opt、/mnt、/media 等）中的 Linux_for_Tegra，
  输出每个目录的 L4T 版本、rootfs 就绪状态以及是否包含 backup_restore 备份镜像。

选项:
  --search-root <DIR>    指定额外搜索根目录（可多次传入，例如外接硬盘挂载点）
  --release <VER>        仅筛选指定 L4T 版本（如 36.5.0 或 R36.5.0）
  --deep                 深度扫描（将目录扫描深度从默认 4 层提高到 6 层）
  --path-only            仅输出匹配到的第一个 Linux_for_Tegra 绝对路径（适合脚本集成）
  -h, --help             显示帮助信息

示例:
  ${SCRIPT_NAME}
  ${SCRIPT_NAME} --release 36.5.0 --path-only
  ${SCRIPT_NAME} --search-root /media/user/ext4_disk
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --search-root)
      SEARCH_ROOTS+=("$2")
      shift 2
      ;;
    --release)
      TARGET_RELEASE="$2"
      shift 2
      ;;
    --deep)
      MAX_DEPTH=6
      shift
      ;;
    --path-only)
      PATH_ONLY=1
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

l4t_discover_dirs "" "${MAX_DEPTH}" "${SEARCH_ROOTS[@]}"

# 按版本过滤
if [ -n "${TARGET_RELEASE}" ]; then
  norm_rel="${TARGET_RELEASE#R}"
  filtered=()
  for d in "${L4T_FOUND_DIRS[@]}"; do
    ver="$(l4t_get_version "${d}")"
    if [ "${ver#R}" = "${norm_rel}" ]; then
      filtered+=("${d}")
    fi
  done
  L4T_FOUND_DIRS=("${filtered[@]}")
fi

if [ "${#L4T_FOUND_DIRS[@]}" -eq 0 ]; then
  if [ "${PATH_ONLY}" -eq 0 ]; then
    echo "[WARN] 未找到匹配的 Linux_for_Tegra 目录。" >&2
    echo "[INFO] 可尝试加 --deep 深度扫描，或运行 sudo ./scripts/jetson_prepare_bsp.sh 下载配置。" >&2
  fi
  exit 1
fi

if [ "${PATH_ONLY}" -eq 1 ]; then
  echo "${L4T_FOUND_DIRS[0]}"
  exit 0
fi

echo "共发现 ${#L4T_FOUND_DIRS[@]} 个 Linux_for_Tegra 目录："
echo "--------------------------------------------------------------------------------"
idx=1
for d in "${L4T_FOUND_DIRS[@]}"; do
  ver="$(l4t_get_version "${d}")"
  rfs_status="未初始化"
  l4t_has_rootfs "${d}" && rfs_status="已就绪"
  img_status="无"
  if l4t_has_backup_images "${d}"; then
    img_size="$(du -sh "${d}/tools/backup_restore/images" 2>/dev/null | awk '{print $1}')"
    img_status="有 (${img_size:-?})"
  fi
  echo "[${idx}] ${d}"
  echo "    L4T 版本: ${ver} | rootfs: ${rfs_status} | 已有备份 images: ${img_status}"
  idx=$((idx + 1))
done
echo "--------------------------------------------------------------------------------"
