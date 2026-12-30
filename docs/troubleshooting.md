# Jetson USB 备份与跨机型恢复常见问题排查（Troubleshooting）

本文整理了实际备份与恢复过程中最容易踩的坑及对应解决方法。

---

## 1. 恢复时报错：`You are trying to flash images from a board model that does not match`

### 原因
`nvrestore_partitions.sh` 会严格比对备份包里的 `nvpartitionmap.txt` 首行 `board_spec` 与当前目标机的 `/etc/board_spec.txt`。常见差异为模组 SKU 不同：
- `3767-...-0000-...`：Orin NX **16GB**
- `3767-...-0001-...`：Orin NX **8GB**
- `3767-...-0003-...` / `0005`：Orin Nano **8GB**
- `3767-...-0004-...`：Orin Nano **4GB**

### 解决
- **切勿强行修改 `nvpartitionmap.txt` 绕过校验**——不同 SKU 的 `QSPI0.img`、BPMP 和 DTB 不兼容，强刷会导致无法开机。
- 请改用本仓库的跨机型脚本 [`scripts/jetson_cross_restore.sh`](../scripts/jetson_cross_restore.sh)，先刷入目标机匹配的 QSPI 与分区表，再流式灌入 `nvme0n1p1.tar.zst`。

---

## 2. 备份产物能否直接保存到移动硬盘？为什么软链接会失败？

### 常见误区
- **直接 `ln -s /media/.../images Linux_for_Tegra/tools/backup_restore/images`**：会失败。因为备份过程是 Jetson 通过 **NFS** 挂载宿主机的 `backup_restore/` 目录，软链接在 Jetson 端解析时找不到宿主机路径。
- **只把移动硬盘 `mount` 到 `images/` 目录**：默认也会失败。官方脚本 NFS 导出参数为 `nohide`（没有 `crossmnt`），NFS 不会自动穿越子挂载点。
- **把 `Linux_for_Tegra` 放到 NTFS / exFAT 移动硬盘**：会失败。`rootfs/` 依赖 Linux 权限与软链接，且内核态 `nfs-kernel-server` 不支持稳定导出 NTFS/exFAT（FUSE）。

### 正确做法
1. **最稳妥（不挑移动硬盘格式）**：先备份到本机 `ext4` 盘的默认目录（17 GB 已用系统经 `zstd` 压缩后仅约 6～10 GB），完成后再 `mv` 到移动硬盘长期保存。
2. **直接写入移动硬盘**：将移动硬盘格式化为 **`ext4`** 并挂载到纯英文路径，把**整个 `Linux_for_Tegra` 目录**放到该 `ext4` 移动硬盘上运行。

---

## 3. 跨机型恢复后开机卡住 90 秒或进入 Emergency Mode

### 原因
直接把源机的根文件系统解压到目标机后，以下两个文件中的 UUID 仍是源机的：
1. `/boot/extlinux/extlinux.conf` 中的 `root=PARTUUID=<源机PARTUUID>`
2. `/etc/fstab` 中的 `UUID=<源机EFI_UUID> /boot/efi vfat defaults 0 1`

### 解决
使用 `scripts/jetson_cross_restore.sh restore-rootfs` 会自动修正上述两项；若是手动恢复，请在 initrd 中执行：
```bash
NEW_PARTUUID=$(blkid -s PARTUUID -o value /dev/nvme0n1p1)
NEW_EFI_UUID=$(blkid -s UUID -o value /dev/nvme0n1p10)
sed -i "s|root=PARTUUID=[^ ]*|root=PARTUUID=${NEW_PARTUUID}|g" /tmp/mnt_target/boot/extlinux/extlinux.conf
sed -i "s|UUID=[^ ]* /boot/efi|UUID=${NEW_EFI_UUID} /boot/efi|g" /tmp/mnt_target/etc/fstab
```

---

## 4. `lsusb` 看到 `0955:7020`，但刷机/备份脚本找不到设备

### 原因
`0955:7020`（`NVIDIA Corp. L4T running on Tegra`）代表 Jetson 处于**正常开机 RNDIS 模式**，不是 Force Recovery 恢复模式。

### 解决
断电 → 短接 `FC REC` + `GND`（或按住 `RECOVERY` 键）→ 上电 2 秒后松开，确认 `lsusb` 变为 `0955:7323`（Orin NX 16G）、`0955:7423`（Orin NX 8G）或 `0955:7e19`（Xavier NX）。

---

## 5. 备份/刷机中途 USB 断连、超时或 NFS 挂载失败

逐项排查：
1. 停止桌面自动挂载：`sudo systemctl stop udisks2.service`
2. 启动 NFS 服务：`sudo service nfs-kernel-server start`
3. 关闭 USB 自动休眠：`sudo bash -c 'echo -1 > /sys/module/usbcore/parameters/autosuspend'`
4. 检查防火墙（UFW 若启用需放行 NFS：`sudo ufw allow nfs`）及代理/VPN（宿主机开启全局 TUN 代理有时会干扰 `fc00:1:1::/48` 路由，必要时临时关闭 VPN）。
5. 避免使用虚拟机与 USB 扩展坞，直连主板后端 USB 口并更换高质量短数据线。

---

## 6. 提示不支持 `-e` 参数

`-e nvme0n1` 是在 **JetPack 5.1.2（L4T R35.4.1）** 及以后版本才引入的。若使用的是更早版本 JetPack，请确认使用对应版本的 BSP 与 `README_backup_restore.txt`，或针对 Xavier NX eMMC 改用 `flash.sh -G`。

---

## 7. 跨容量恢复后根分区未占满整块 256 GB / 512 GB 硬盘

开机登录 Jetson 后检查 `df -h /` 与 `lsblk`。若 `/dev/nvme0n1p1` 小于硬盘总容量且位于磁盘末尾，可在线无损扩容：

```bash
sudo apt-get install -y cloud-guest-utils parted
sudo sgdisk -e /dev/nvme0n1
sudo growpart /dev/nvme0n1 1
sudo resize2fs /dev/nvme0n1p1
df -h /
```
