#!/usr/bin/env bash
#
# lib_l4t.sh
# 公共库：自动查找本机及外接存储中的 NVIDIA Linux_for_Tegra 目录并识别其版本与状态

# 获取实际用户主目录（兼容 sudo 调用）
l4t_resolve_user_home() {
  if [ -n "${SUDO_USER:-}" ] && [ "${SUDO_USER}" != "root" ]; then
    getent passwd "${SUDO_USER}" 2>/dev/null | cut -d: -f6 || echo "${HOME}"
  else
    echo "${HOME}"
  fi
}

# 读取 Linux_for_Tegra 的 L4T 版本（如 R36.5.0）
l4t_get_version() {
  local dir="$1"
  local branch="" major="" minor="" rev=""

  if [ -f "${dir}/nv_tegra/bsp_version" ]; then
    branch="$(awk -F= '/^BSP_BRANCH=/{gsub(/[^0-9]/,"",$2); print $2}' "${dir}/nv_tegra/bsp_version" | head -n1)"
    major="$(awk -F= '/^BSP_MAJOR=/{gsub(/[^0-9]/,"",$2); print $2}' "${dir}/nv_tegra/bsp_version" | head -n1)"
    minor="$(awk -F= '/^BSP_MINOR=/{gsub(/[^0-9]/,"",$2); print $2}' "${dir}/nv_tegra/bsp_version" | head -n1)"
    if [ -n "${branch}" ] && [ -n "${major}" ]; then
      if [ -n "${minor}" ]; then
        echo "R${branch}.${major}.${minor}"
      else
        echo "R${branch}.${major}"
      fi
      return
    fi
  fi

  if [ -f "${dir}/rootfs/etc/nv_tegra_release" ]; then
    branch="$(sed -n 's/^# R\([0-9]\+\).*/\1/p' "${dir}/rootfs/etc/nv_tegra_release" | head -n1)"
    rev="$(sed -n 's/.*REVISION: \([0-9.]\+\).*/\1/p' "${dir}/rootfs/etc/nv_tegra_release" | head -n1)"
    if [ -n "${branch}" ] && [ -n "${rev}" ]; then
      echo "R${branch}.${rev}"
      return
    fi
  fi

  echo "unknown"
}

# 校验目录是否为有效的 Linux_for_Tegra
# 参数2（可选）：要求的相对路径工具（如 tools/backup_restore/l4t_backup_restore.sh）
l4t_is_valid_dir() {
  local dir="$1"
  local req_tool="${2:-}"
  [ -d "${dir}" ] || return 1

  if [ -n "${req_tool}" ]; then
    [ -e "${dir}/${req_tool}" ] || return 1
    return 0
  fi

  [ -f "${dir}/flash.sh" ] || \
    [ -f "${dir}/tools/backup_restore/l4t_backup_restore.sh" ] || \
    [ -f "${dir}/tools/kernel_flash/l4t_initrd_flash.sh" ]
}

# 判断 rootfs 是否已配置好
l4t_has_rootfs() {
  local dir="$1"
  [ -f "${dir}/rootfs/etc/nv_tegra_release" ] && [ -d "${dir}/rootfs/usr" ]
}

# 判断是否已有备份产物
l4t_has_backup_images() {
  local dir="$1"
  [ -f "${dir}/tools/backup_restore/images/nvpartitionmap.txt" ]
}

# 递归/多路径搜索所有可用的 Linux_for_Tegra，结果写入全局数组 L4T_FOUND_DIRS
# 参数：
#   $1: required_tool（可为空）
#   $2: max_depth（默认 4）
#   $3..: 额外搜索根目录（可选）
l4t_discover_dirs() {
  local req_tool="${1:-}"
  local max_depth="${2:-4}"
  shift 2 2>/dev/null || shift $#

  L4T_FOUND_DIRS=()
  local -A seen=()
  local home_dir
  home_dir="$(l4t_resolve_user_home)"

  _l4t_try_add() {
    local cand="$1"
    [ -d "${cand}" ] || return 0
    local real_cand
    real_cand="$(cd "${cand}" 2>/dev/null && pwd -P)" || return 0
    if [ -n "${seen["${real_cand}"]:-}" ]; then
      return 0
    fi
    if l4t_is_valid_dir "${real_cand}" "${req_tool}"; then
      seen["${real_cand}"]=1
      L4T_FOUND_DIRS+=("${real_cand}")
    fi
  }

  # 1. 高优先级常见位置（毫秒级命中）
  local quick_paths=(
    "${PWD}"
    "${PWD}/Linux_for_Tegra"
    "${PWD}/../Linux_for_Tegra"
    "${home_dir}/nvidia/Linux_for_Tegra"
  )
  local p
  for p in "${quick_paths[@]}"; do
    _l4t_try_add "${p}"
  done

  shopt -s nullglob
  for p in \
    "${home_dir}"/nvidia/*/Linux_for_Tegra \
    "${home_dir}"/nvidia/nvidia_sdk/*/Linux_for_Tegra \
    /opt/*/Linux_for_Tegra \
    /opt/nvidia/*/Linux_for_Tegra \
    /mnt/*/Linux_for_Tegra \
    /mnt/*/*/Linux_for_Tegra \
    /media/*/*/Linux_for_Tegra \
    /media/*/*/*/Linux_for_Tegra; do
    _l4t_try_add "${p}"
  done
  shopt -u nullglob

  # 2. 有界目录扫描（支持自定义目录与其它常见位置，跳过大体积无关目录保证速度）
  local search_roots=("$@")
  if [ "${#search_roots[@]}" -eq 0 ]; then
    search_roots=("${home_dir}" "/opt" "/mnt" "/media")
  fi

  local root found
  for root in "${search_roots[@]}"; do
    [ -d "${root}" ] || continue
    while IFS= read -r -d '' found; do
      _l4t_try_add "${found}"
    done < <(
      find "${root}" -maxdepth "${max_depth}" \
        \( \
          -name ".git" -o -name ".cache" -o -name ".local" -o -name ".npm" \
          -o -name ".conda" -o -name "miniconda3" -o -name "anaconda3" \
          -o -name "node_modules" -o -name "snap" -o -name ".vscode" \
          -o -name "rootfs" \
        \) -prune -o \
        -type d -name "Linux_for_Tegra" -print0 2>/dev/null
    )
  done

  unset -f _l4t_try_add
}

# 自动确定 L4T_DIR（设置全局变量 L4T_DIR）
# 若已显式指定 L4T_DIR，则仅校验；若未指定，自动搜索：
#   - 找到 1 个：直接选用
#   - 找到多个：若提供 L4T_TARGET_RELEASE（如 36.5.0）优先按版本过滤；
#               仍为多个且处于交互终端时提示选择，否则报错列出全部候选路径
l4t_auto_select() {
  local req_tool="${1:-}"
  local target_release="${2:-}"
  local max_depth="${3:-4}"
  shift 3 2>/dev/null || shift $#

  if [ -n "${L4T_DIR:-}" ]; then
    if ! l4t_is_valid_dir "${L4T_DIR}" "${req_tool}"; then
      echo "[ERROR] 指定的 Linux_for_Tegra 目录无效或缺少 ${req_tool:-必要脚本}: ${L4T_DIR}" >&2
      return 1
    fi
    L4T_DIR="$(cd "${L4T_DIR}" && pwd -P)"
    echo "[INFO] 使用指定 BSP 目录: ${L4T_DIR} (L4T $(l4t_get_version "${L4T_DIR}"))"
    return 0
  fi

  echo "[INFO] 未指定 --l4t-dir，正在自动搜索本机与挂载盘中的 Linux_for_Tegra ..."
  l4t_discover_dirs "${req_tool}" "${max_depth}" "$@"

  # 如果指定了目标版本（如 36.5.0 或 R36.5.0），尝试优先匹配
  if [ -n "${target_release}" ] && [ "${#L4T_FOUND_DIRS[@]}" -gt 1 ]; then
    local norm_rel="${target_release#R}"
    local -a matched=()
    local d v
    for d in "${L4T_FOUND_DIRS[@]}"; do
      v="$(l4t_get_version "${d}")"
      if [ "${v#R}" = "${norm_rel}" ]; then
        matched+=("${d}")
      fi
    done
    if [ "${#matched[@]}" -gt 0 ]; then
      L4T_FOUND_DIRS=("${matched[@]}")
    fi
  fi

  local count="${#L4T_FOUND_DIRS[@]}"
  if [ "${count}" -eq 0 ]; then
    echo "[ERROR] 未在本机自动找到有效的 Linux_for_Tegra 目录。" >&2
    echo "[INFO]  你可以：" >&2
    echo "        1) 通过 --l4t-dir <PATH> 或 --search-root <DIR> 指定路径；" >&2
    echo "        2) 运行 sudo ./scripts/jetson_prepare_bsp.sh --release 36.5.0 自动下载配置。" >&2
    return 1
  fi

  if [ "${count}" -eq 1 ]; then
    L4T_DIR="${L4T_FOUND_DIRS[0]}"
    echo "[INFO] 自动定位到 Linux_for_Tegra: ${L4T_DIR} (L4T $(l4t_get_version "${L4T_DIR}"))"
    return 0
  fi

  echo "[INFO] 共发现 ${count} 个 Linux_for_Tegra 目录："
  local idx=1 d ver rfs_tag img_tag
  for d in "${L4T_FOUND_DIRS[@]}"; do
    ver="$(l4t_get_version "${d}")"
    rfs_tag="rootfs:无"
    l4t_has_rootfs "${d}" && rfs_tag="rootfs:已就绪"
    img_tag="images:无"
    l4t_has_backup_images "${d}" && img_tag="images:有备份"
    echo "  [${idx}] ${d}  (${ver}, ${rfs_tag}, ${img_tag})"
    idx=$((idx + 1))
  done

  if [ -t 0 ]; then
    local choice=""
    read -r -p "请选择要使用的编号 [默认 1]: " choice
    choice="${choice:-1}"
    if [[ ! "${choice}" =~ ^[0-9]+$ ]] || [ "${choice}" -lt 1 ] || [ "${choice}" -gt "${count}" ]; then
      echo "[ERROR] 无效编号: ${choice}" >&2
      return 1
    fi
    L4T_DIR="${L4T_FOUND_DIRS[$((choice - 1))]}"
    echo "[INFO] 已选择: ${L4T_DIR}"
    return 0
  else
    echo "[ERROR] 检测到多个 Linux_for_Tegra 且当前为非交互终端，请通过 --l4t-dir 显式指定。" >&2
    return 1
  fi
}

# 搜索可用的根文件系统压缩包（*.tar.zst），结果写入全局数组 L4T_FOUND_ARCHIVES
# 参数：
#   $1: l4t_dir（可为空）
#   $2: root_part（默认 nvme0n1p1）
#   $3: max_depth（默认 4）
#   $4..: 额外搜索根目录（可选）
l4t_discover_archives() {
  local l4t_dir="${1:-}"
  local root_part="${2:-nvme0n1p1}"
  local max_depth="${3:-4}"
  shift 3 2>/dev/null || shift $#

  L4T_FOUND_ARCHIVES=()
  local -A seen=()
  local home_dir
  home_dir="$(l4t_resolve_user_home)"

  _arch_try_add() {
    local cand="$1"
    [ -f "${cand}" ] || return 0
    local dir base real_path
    dir="$(cd "$(dirname "${cand}")" 2>/dev/null && pwd -P)" || return 0
    base="$(basename "${cand}")"
    real_path="${dir}/${base}"
    if [ -n "${seen["${real_path}"]:-}" ]; then
      return 0
    fi
    seen["${real_path}"]=1
    L4T_FOUND_ARCHIVES+=("${real_path}")
  }

  # 1. 优先检查当前 L4T_DIR 下的默认路径
  if [ -n "${l4t_dir}" ]; then
    _arch_try_add "${l4t_dir}/tools/backup_restore/images/${root_part}.tar.zst"
    shopt -s nullglob
    local f
    for f in "${l4t_dir}"/tools/backup_restore/images/*.tar.zst; do
      _arch_try_add "${f}"
    done
    shopt -u nullglob
  fi

  # 2. 检查当前工作目录及常见挂载目录
  shopt -s nullglob
  local f
  for f in \
    "${PWD}/${root_part}.tar.zst" \
    "${PWD}"/*.tar.zst \
    "${PWD}"/images/*.tar.zst; do
    _arch_try_add "${f}"
  done
  shopt -u nullglob

  local search_roots=("$@")
  if [ "${#search_roots[@]}" -eq 0 ]; then
    search_roots=("${home_dir}" "/mnt" "/media" "/opt")
  fi

  local root found
  for root in "${search_roots[@]}"; do
    [ -d "${root}" ] || continue
    while IFS= read -r -d '' found; do
      _arch_try_add "${found}"
    done < <(
      find "${root}" -maxdepth "${max_depth}" \
        \( \
          -name ".git" -o -name ".cache" -o -name ".local" -o -name ".npm" \
          -o -name ".conda" -o -name "miniconda3" -o -name "anaconda3" \
          -o -name "node_modules" -o -name "snap" -o -name ".vscode" \
          -o -name "rootfs" \
        \) -prune -o \
        -type f -name "*.tar.zst" -print0 2>/dev/null
    )
  done

  unset -f _arch_try_add
}

# 自动确定 ROOTFS_ARCHIVE（设置全局变量 ROOTFS_ARCHIVE）
l4t_auto_select_archive() {
  local l4t_dir="${1:-}"
  local root_part="${2:-nvme0n1p1}"
  local max_depth="${3:-4}"
  shift 3 2>/dev/null || shift $#

  if [ -n "${ROOTFS_ARCHIVE:-}" ]; then
    if [ ! -f "${ROOTFS_ARCHIVE}" ]; then
      echo "[ERROR] 指定的黄金根文件系统压缩包不存在: ${ROOTFS_ARCHIVE}" >&2
      return 1
    fi
    local adir abase
    adir="$(cd "$(dirname "${ROOTFS_ARCHIVE}")" && pwd -P)"
    abase="$(basename "${ROOTFS_ARCHIVE}")"
    ROOTFS_ARCHIVE="${adir}/${abase}"
    echo "[INFO] 使用指定备份母包: ${ROOTFS_ARCHIVE} ($(du -sh "${ROOTFS_ARCHIVE}" | awk '{print $1}'))"
    return 0
  fi

  # 若当前 L4T_DIR 下存在精确匹配默认母包且未指定额外搜索目录，直接选用（零延迟）
  local default_arch="${l4t_dir}/tools/backup_restore/images/${root_part}.tar.zst"
  if [ -n "${l4t_dir}" ] && [ -f "${default_arch}" ] && [ $# -eq 0 ]; then
    ROOTFS_ARCHIVE="${default_arch}"
    echo "[INFO] 自动定位到默认备份母包: ${ROOTFS_ARCHIVE} ($(du -sh "${ROOTFS_ARCHIVE}" | awk '{print $1}'))"
    return 0
  fi

  echo "[INFO] 未指定 --archive，正在自动搜索本机与挂载盘中的 *.tar.zst 备份母包..."
  l4t_discover_archives "${l4t_dir}" "${root_part}" "${max_depth}" "$@"

  local count="${#L4T_FOUND_ARCHIVES[@]}"
  if [ "${count}" -eq 0 ]; then
    echo "[ERROR] 未找到任何 *.tar.zst 备份母包，请通过 --archive <FILE> 指定路径。" >&2
    return 1
  fi

  if [ "${count}" -eq 1 ]; then
    ROOTFS_ARCHIVE="${L4T_FOUND_ARCHIVES[0]}"
    echo "[INFO] 自动定位到备份母包: ${ROOTFS_ARCHIVE} ($(du -sh "${ROOTFS_ARCHIVE}" | awk '{print $1}'))"
    return 0
  fi

  echo "[INFO] 共发现 ${count} 个 *.tar.zst 备份母包："
  local idx=1 f sz mtime
  for f in "${L4T_FOUND_ARCHIVES[@]}"; do
    sz="$(du -sh "${f}" 2>/dev/null | awk '{print $1}')"
    mtime="$(date -r "${f}" '+%Y-%m-%d %H:%M' 2>/dev/null || echo '')"
    echo "  [${idx}] ${f}  (${sz:-?}, ${mtime})"
    idx=$((idx + 1))
  done

  if [ -t 0 ]; then
    local choice=""
    read -r -p "请选择要灌装的母包编号 [默认 1]: " choice
    choice="${choice:-1}"
    if [[ ! "${choice}" =~ ^[0-9]+$ ]] || [ "${choice}" -lt 1 ] || [ "${choice}" -gt "${count}" ]; then
      echo "[ERROR] 无效编号: ${choice}" >&2
      return 1
    fi
    ROOTFS_ARCHIVE="${L4T_FOUND_ARCHIVES[$((choice - 1))]}"
    echo "[INFO] 已选择母包: ${ROOTFS_ARCHIVE}"
    return 0
  else
    echo "[ERROR] 检测到多个 *.tar.zst 母包且当前为非交互终端，请通过 --archive 显式指定。" >&2
    return 1
  fi
}

# 检查目录所在文件系统是否适合 NFS 导出（NTFS/exFAT/FAT 发出明确提醒）
l4t_warn_if_non_nfs_fs() {
  local dir="$1"
  local fstype
  fstype="$(df -T "${dir}" 2>/dev/null | awk 'NR==2{print $2}')"
  case "${fstype}" in
    fuseblk|ntfs|ntfs3|exfat|vfat|msdos)
      echo "[WARN] 检测到目录位于 ${fstype} 文件系统上: ${dir}" >&2
      echo "[WARN] 内核态 nfs-kernel-server 通常无法稳定导出 NTFS/exFAT/FAT 分区；如后续 NFS 挂载失败，请先把母包复制到本机 ext4 分区再运行。" >&2
      ;;
  esac
}

