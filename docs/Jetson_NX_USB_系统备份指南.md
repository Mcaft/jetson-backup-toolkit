# Jetson NX 通过 USB 口进行系统备份与恢复指南

本文整理了 **NVIDIA Jetson Xavier NX** 与 **Jetson Orin NX / Orin Nano** 通过 USB 接口进行系统备份、同机型恢复与跨机型/跨容量迁移的完整方法。

> 本仓库已提供配套封装脚本（位于 `scripts/` 目录），日常操作可直接调用脚本，详见项目根目录 [README.md](../README.md)。

---

## 一、方案选择

| 方案 | 使用的 USB 接口 | 适用版本与型号 | 特点 |
| :--- | :--- | :--- | :--- |
| **方案一：`l4t_backup_restore.sh`（同机型整机克隆）** | Recovery USB 口（Micro-USB / Type-C）连接 Ubuntu 宿主机 | **JetPack 5.1.2+ / JetPack 6.x**<br>Orin NX（NVMe）、Xavier NX（eMMC/NVMe/SD） | 官方完整备份工具，同时备份引导（QSPI）、分区表与根文件系统；要求目标机型号一致且磁盘容量 ≥ 源盘 |
| **方案二：黄金 `rootfs.tar.zst` + 流式灌装（跨机型/跨容量推荐）** | Recovery USB 口连接 Ubuntu 宿主机 | **JetPack 5.1.2+ / JetPack 6.x**<br>Orin NX 16GB ↔ 8GB、大盘 ↔ 小盘 | 先刷目标机专属 QSPI 与分区表，再通过 initrd + NFS 流式灌入 `nvme0n1p1.tar.zst` 并自动修正 `PARTUUID` / EFI `UUID` / `nvpmodel` |
| **方案三：`flash.sh -G`（旧版 eMMC 克隆）** | Recovery USB 口连接 Ubuntu 宿主机 | **JetPack 4.x / 5.x**<br>主要适用于 Xavier NX（内置 eMMC） | 仅克隆主系统分区（`APP`），生成 `.img` 和 `.img.raw` |
| **方案四：`rsync` 在线增量同步 / 外接移动硬盘打包** | 网线 / USB RNDIS / 机身 USB-A 口 | 所有型号与版本 | 无需进入恢复模式、不挑硬盘容量，适合日常增量更新或无宿主机本地备份 |

---

## 二、前期准备（USB 恢复模式方案通用）

### 1. 宿主机环境要求
- **系统**：物理机 **Ubuntu 20.04 / 22.04**（不建议使用虚拟机，USB 长时间传输中途重连极易掉线失败）。
- **剩余空间**：宿主机至少预留 `Linux_for_Tegra`（约 7～14 GB）+ 备份镜像（ext4 经 `zstd` 压缩后通常为实际已用空间的 40%～60%）的空间。
- **BSP 目录**：准备与源 Jetson 系统版本**完全一致**的 `Linux_for_Tegra` 目录，路径必须为**纯英文无空格**且位于 **`ext4`** 分区。
  - 可先运行 `./scripts/jetson_find_l4t.sh` 自动查找本机及 `/mnt`、`/media` 挂载盘中已有的 `Linux_for_Tegra`（显示版本、rootfs 与备份状态）；
  - 若尚未下载，可用 `sudo ./scripts/jetson_prepare_bsp.sh --release <版本号>` 自动下载配置；
  - `scripts/jetson_backup.sh` 与 `scripts/jetson_cross_restore.sh` 省略 `--l4t-dir` 时也会自动查找定位。
- **USB 数据线**：确保使用支持**数据传输**的 USB 线，建议直连宿主机主板后端 USB 口，避免经过 USB Hub。

### 2. 查看源机型号与 L4T 版本
在源机开机状态下（可通过 USB RNDIS `ssh <user>@192.168.55.1`）执行：

```bash
cat /etc/nv_tegra_release
tr -d '\0' < /proc/device-tree/model; echo ""
df -h && lsblk
```

### 3. 让 Jetson NX 进入恢复模式（Force Recovery Mode）
1. **完全断电**：拔掉 Jetson 电源线。
2. **连接 USB**：用数据线将 Jetson 的 **Recovery USB 口**连接到 Ubuntu 宿主机。
3. **短接/按住恢复键并上电**：
   - 官板开发套件：短接 **`FC REC`** 与 **`GND`** 引脚（或按住 `RECOVERY` 键不放），接通电源，等待约 2 秒后松开。
   - *(部分载板也支持在开机状态下通过 `sudo reboot --force forced-recovery` 软重启进入。)*
4. **宿主机校验连接**：
   ```bash
   lsusb
   ```
   看到 Vendor ID 为 `0955` 的恢复模式设备即表示成功：
   - **Jetson Xavier NX**：常见 ID 为 `0955:7e19`
   - **Jetson Orin NX 16GB**：常见 ID 为 `0955:7323`
   - **Jetson Orin NX 8GB**：常见 ID 为 `0955:7423`
   - *(若显示 `0955:7020`，说明仍处于正常开机 RNDIS 模式，尚未进入恢复模式。)*

---

## 三、方案一：使用 `l4t_backup_restore.sh` 整机备份与同机型恢复

官方工具位于 `Linux_for_Tegra/tools/backup_restore/l4t_backup_restore.sh`。也可以直接使用本仓库封装脚本 `scripts/jetson_backup.sh`。

### 1. 宿主机前置准备
```bash
cd /path/to/Linux_for_Tegra

# 安装宿主机刷机/备份依赖（首次执行）
sudo ./tools/l4t_flash_prerequisites.sh

# 临时关闭自动挂载，防止干扰分区读写
sudo systemctl stop udisks2.service

# 确保 NFS 服务已启动（官方 README 明确要求）
sudo service nfs-kernel-server start

# 临时关闭 USB 自动休眠，防止长时间传输断连
sudo bash -c 'echo -1 > /sys/module/usbcore/parameters/autosuspend'
```

### 2. 执行备份（`-b`）
确保宿主机只连接了**一台**处于恢复模式的 Jetson：

- **Jetson Orin NX / Orin Nano（NVMe SSD）**：
  ```bash
  sudo ./tools/backup_restore/l4t_backup_restore.sh -e nvme0n1 -b jetson-orin-nano-devkit
  ```
- **Jetson Xavier NX（内置 eMMC）**：
  ```bash
  sudo ./tools/backup_restore/l4t_backup_restore.sh -b jetson-xavier-nx-devkit-emmc
  ```
- **Jetson Xavier NX（SD 卡）**：
  ```bash
  sudo ./tools/backup_restore/l4t_backup_restore.sh -b jetson-xavier-nx-devkit
  ```
- **Jetson Xavier NX（外置 NVMe SSD）**：
  ```bash
  sudo ./tools/backup_restore/l4t_backup_restore.sh -e nvme0n1 -b jetson-xavier-nx-devkit-emmc
  ```

备份产物保存在 `Linux_for_Tegra/tools/backup_restore/images/`，其中 ext4 根分区会被自动打包压缩为 `nvme0n1p1.tar.zst`。

### 3. 同机型恢复（`-r`）
要求目标机与源机**模组 SKU 一致**且**硬盘容量 ≥ 源盘**：

```bash
# Orin NX (NVMe)
sudo ./tools/backup_restore/l4t_backup_restore.sh -e nvme0n1 -r jetson-orin-nano-devkit

# 结束后恢复宿主机自动挂载服务
sudo systemctl start udisks2.service
```

---

## 四、方案二：跨机型 / 跨容量迁移（如 Orin NX 16GB 512G → 8GB 256G）

当目标机与源机**模组型号不同**（例如 SKU `0000` 16GB vs `0001` 8GB）或**目标盘更小**（例如 512 GB → 256 GB）时，不要修改 `nvpartitionmap.txt` 强行刷入 `QSPI0.img`（会导致无法开机），应采用**两步流式灌装法**：

1. **第 1 步（刷目标机专属底层）**：使用官方 `l4t_initrd_flash.sh` 给目标机刷入同版本原版 QSPI 引导与新硬盘分区表：
   ```bash
   sudo ./scripts/jetson_cross_restore.sh flash-base --l4t-dir /path/to/Linux_for_Tegra
   ```
2. **第 2 步（流式灌入黄金母包并自动修正配置）**：目标机再次进入恢复模式后，将备份产出的 `nvme0n1p1.tar.zst` 通过 initrd + NFS 直接流式解压到目标机 `/dev/nvme0n1p1`，同时自动完成：
   - 更新 `/boot/extlinux/extlinux.conf` 中的 `root=PARTUUID`（保留自定义启动参数）；
   - 更新 `/etc/fstab` 中的 `/boot/efi` 分区 `UUID`；
   - 按目标机 `/etc/board_spec.txt` 自动切换 `/etc/nvpmodel.conf`。
   ```bash
   sudo ./scripts/jetson_cross_restore.sh restore-rootfs \
     --l4t-dir /path/to/Linux_for_Tegra \
     --archive /path/to/images/nvme0n1p1.tar.zst
   ```

---

## 五、方案三：使用 `flash.sh` 克隆 `APP` 分区（适用于旧版 JetPack 4.x / eMMC）

```bash
cd /path/to/Linux_for_Tegra

# 备份 APP 分区（生成 backup.img 与 backup.img.raw）
sudo ./flash.sh -r -k APP -G backup.img jetson-xavier-nx-devkit-emmc mmcblk0p1

# 恢复到目标机（务必保留 -r 参数，否则会覆盖 system.img）
cp backup.img.raw bootloader/system.img
sudo ./flash.sh -r jetson-xavier-nx-devkit-emmc mmcblk0p1
```

---

## 六、方案四：免恢复模式通用备份（`rsync` 在线克隆 / 外接移动硬盘打包）

### 1. 同大版本 JetPack 在线增量克隆
使用本仓库脚本 `scripts/jetson_rsync_clone.sh`（自动排除 `/boot/*`、`/lib/modules/*`、`/etc/fstab`、`/etc/nvpmodel.conf`、`/etc/ssh/ssh_host_*` 等主机专属文件）：

```bash
# 先演练检查
sudo ./scripts/jetson_rsync_clone.sh --src root@<源机IP>:/ --dst / --dry-run

# 确认后同步
sudo ./scripts/jetson_rsync_clone.sh --src root@<源机IP>:/ --dst /
```

### 2. 机身 USB-A 口直连移动硬盘本地打包
```bash
sudo tar --numeric-owner -czpvf /mnt/usb_backup/jetson_rootfs_backup.tar.gz \
  --exclude=/proc --exclude=/sys --exclude=/dev \
  --exclude=/tmp --exclude=/run --exclude=/mnt \
  --exclude=/media --exclude=/lost+found /
```

---

## 七、长期多机部署建议

如果团队维护多台不同配置的 Jetson 机载电脑，推荐将业务环境与底层 OS 分层管理：
1. **底层 OS**：所有机器统一刷 NVIDIA 官方纯净 JetPack。
2. **业务/算法/ROS 环境**：使用 NVIDIA Container Toolkit 打包成 Docker 镜像，配合 Git 代码仓与初始化脚本（配置 `isolcpus`、udev 规则、systemd 服务）实现跨硬件快速复现。
