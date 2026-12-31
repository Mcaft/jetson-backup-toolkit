# Jetson Backup Toolkit

一套面向 **NVIDIA Jetson Orin NX / Orin Nano / Xavier NX** 的 USB 系统备份、同机型恢复与**跨机型 / 跨硬盘容量**通用迁移工具集与文档。

重点解决官方 `l4t_backup_restore.sh` 在实际多机部署中的两大限制：
1. **跨模组 SKU 不兼容**（例如 **Orin NX 16GB `p3767-0000` → Orin NX 8GB `p3767-0001`** 报 `board model does not match`）。
2. **大盘无法直接还原到小盘**（例如 **512 GB NVMe → 256 GB NVMe** 分区越界）。

---

## 目录结构

```text
.
├── README.md                              # 项目说明与快速上手
├── LICENSE                                # MIT License
├── scripts/
│   ├── lib_l4t.sh                         # 公共库：自动查找本机/外接盘 Linux_for_Tegra 并识别版本
│   ├── jetson_find_l4t.sh                 # 一键扫描本机与挂载盘中的所有 Linux_for_Tegra
│   ├── jetson_prepare_bsp.sh              # 自动下载并配置指定版本 L4T (Linux_for_Tegra)
│   ├── jetson_backup.sh                   # 官方 l4t_backup_restore.sh 整机备份/同机型恢复封装
│   ├── jetson_cross_restore.sh            # 跨机型 / 跨容量流式灌装脚本（零宿主机额外大空间）
│   └── jetson_rsync_clone.sh              # 同版 JetPack 在线增量克隆脚本（免恢复模式）
└── docs/
    ├── Jetson_NX_USB_系统备份指南.md       # 完整 USB 备份/恢复与通用迁移手册
    └── troubleshooting.md                 # 常见报错与避坑速查（NFS/移动硬盘/UUID/空间等）
```

---

## 方案选择指南

| 场景 | 推荐脚本 | 跨 8G/16G 模组 | 跨硬盘容量 | 需要恢复模式 |
| :--- | :--- | :---: | :---: | :---: |
| **同型号同容量整机克隆**（含 QSPI 引导） | `scripts/jetson_backup.sh` | ❌ | 仅支持小盘→大盘 | ✅ |
| **跨模组 / 跨容量迁移**（如 16G/512G → 8G/256G） | `scripts/jetson_cross_restore.sh` | ✅ | ✅ | ✅ |
| **同大版本 JetPack 日常增量同步** | `scripts/jetson_rsync_clone.sh` | ✅ | ✅ | ❌ |

---

## 快速上手

### 0. 自动查找或准备宿主机 `Linux_for_Tegra`

先检查本机或已挂载外接硬盘上是否已有 `Linux_for_Tegra`：

```bash
chmod +x scripts/*.sh
./scripts/jetson_find_l4t.sh
```

它会自动扫描当前目录、`~/nvidia`（含 `nvidia_sdk`）、`$HOME`、`/opt`、`/mnt`、`/media`，并列出每个目录的 **L4T 版本、rootfs 状态以及是否已有备份镜像**（也支持 `--deep` 深度扫描、`--search-root <目录>` 指定外接盘、`--release 36.5.0 --path-only` 输出路径）。

如果本机尚未下载，可先在源 Jetson 上执行 `cat /etc/nv_tegra_release` 查看 L4T 版本号（例如 `R36, REVISION: 5.0` 对应 JetPack 6.2.2），然后在 Ubuntu 宿主机运行：

```bash
sudo ./scripts/jetson_prepare_bsp.sh --release 36.5.0 --dest ~/nvidia/L4T_R36.5.0
```

> 宿主机目录路径务必使用**纯英文且不含空格**的路径，并位于 **`ext4`** 分区上（不要放在中文目录或 NTFS/exFAT 移动硬盘里）。  
> 下方 `jetson_backup.sh` 与 `jetson_cross_restore.sh` 均已内置自动查找，**省略 `--l4t-dir` 时会自动定位**（若发现多个版本可加 `--release 36.5.0` 或交互选择）。

---

### 1. 整机备份（制作“黄金母包”）

让源 Jetson 进入 **Force Recovery 恢复模式**（断电 → 短接 `FC REC` 与 `GND` 或按住 `RECOVERY` 键 → 上电 2 秒后松开，`lsusb` 看到 `0955:7323` / `0955:7423` / `0955:7e19`）：

```bash
sudo ./scripts/jetson_backup.sh backup \
  --l4t-dir ~/nvidia/L4T_R36.5.0/Linux_for_Tegra \
  --board jetson-orin-nano-devkit \
  --device nvme0n1
```

备份产物保存在 `<L4T_DIR>/tools/backup_restore/images/`，其中 **`nvme0n1p1.tar.zst`** 即为可用于跨机型复用的完整根文件系统母包。

---

### 2. 恢复到目标机

#### 情况 A：同型号、且目标硬盘容量 ≥ 源硬盘

目标机进入恢复模式后直接一键还原：

```bash
sudo ./scripts/jetson_backup.sh restore \
  --l4t-dir ~/nvidia/L4T_R36.5.0/Linux_for_Tegra \
  --board jetson-orin-nano-devkit \
  --device nvme0n1
```

#### 情况 B：跨机型 / 跨容量迁移（例如 Orin NX 16GB 512G → Orin NX 8GB 256G）

分两步执行，**不在宿主机解压根文件系统，不额外占用几十 GB 宿主机空间**：

```bash
# 第 1 步：目标机进入恢复模式，刷入匹配当前模组的官方 QSPI 引导与新硬盘分区表
sudo ./scripts/jetson_cross_restore.sh flash-base \
  --l4t-dir ~/nvidia/L4T_R36.5.0/Linux_for_Tegra \
  --board jetson-orin-nano-devkit

# 第 2 步：目标机再次进入恢复模式，流式灌入黄金母包并自动修正 PARTUUID、EFI UUID 与 nvpmodel
sudo ./scripts/jetson_cross_restore.sh restore-rootfs \
  --l4t-dir ~/nvidia/L4T_R36.5.0/Linux_for_Tegra \
  --board jetson-orin-nano-devkit \
  --archive ~/nvidia/L4T_R36.5.0/Linux_for_Tegra/tools/backup_restore/images/nvme0n1p1.tar.zst
```

脚本会自动完成以下适配：
- 读取目标机新生成的根分区 `PARTUUID`，更新 `/boot/extlinux/extlinux.conf`（保留源机自定义内核启动参数如 `isolcpus`、`pci=pcie_bus_perf` 等）。
- 自动检测目标机 vfat EFI 分区并更新 `/etc/fstab` 中的 `/boot/efi` `UUID`，避免开机挂载超时。
- 根据目标机 `/etc/board_spec.txt` 自动切换 `/etc/nvpmodel.conf`（例如自动从 `p3767_0000` 切换为 `p3767_0001`）。

---

### 3. 在线增量同步（免恢复模式）

当源机与目标机均为同大版本 JetPack 且正常开机连网（网线或 USB RNDIS `192.168.55.1`）时，在目标机执行：

```bash
# 先演练确认变更列表
sudo ./scripts/jetson_rsync_clone.sh --src root@<源机IP>:/ --dst / --dry-run

# 确认无误后执行同步
sudo ./scripts/jetson_rsync_clone.sh --src root@<源机IP>:/ --dst /
```

---

## 详细文档

- 完整备份、恢复与通用迁移指南：[docs/Jetson_NX_USB_系统备份指南.md](docs/Jetson_NX_USB_系统备份指南.md)
- 常见报错与避坑手册：[docs/troubleshooting.md](docs/troubleshooting.md)
