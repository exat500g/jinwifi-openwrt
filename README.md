# JIN-JAX3000C (MT7981B) — OpenWrt 24.10.3 刷机套件

把 **JIN-JAX3000C（烬路由）** 刷成官方 **OpenWrt 24.10.3**，**保留 WiFi（双频）**，并且
生成一个**能直接喂给原厂 U-Boot 恢复页**的固件文件。

原厂把恢复页的固件升级做成了**私有 AES-128-CBC 加密容器**（不是开源 bl-mt798x 的逻辑），
所以直接把标准 OpenWrt 的 `.itb` / `.bin` 上传会一路 `UPDATE FAILED`。本仓库包含：

* 完整逆向记录（`docs/REVERSE_ENGINEERING_NOTES.md`）：密钥、容器格式、分区、启动链、踩过的坑
* 一键构建脚本：从**官方 OpenWrt 镜像**出发，产出可上传的加密固件
* 可直接改的预设：SSID / 密码 / 网络 / root 密码

---

## 硬件

| 项 | 值 |
|---|---|
| SoC | MT7981B（2× Cortex-A53 1.3GHz，aarch64） |
| RAM | 512 MB |
| NAND | 128 MB Macronix SPI-NAND（CS0，page 2048，OOB 64，eraseblock 128 KiB） |
| WiFi | MT7976（AX3000，2.4G + 5G），EEPROM 在 Factory 分区 |
| WAN | 2.5G，Motorcomm PHY（mdio 5，复位 GPIO14） |
| LAN | 4× GbE，MT7531 交换机（复位 GPIO39，无中断线） |
| U-Boot | 2023.07，`board/mediatek/common`，带 **NMBM** |

分区（原厂）：

```
mtd0  BL2          0x000000  1 MiB
mtd1  u-boot-env   0x100000  512 KiB
mtd2  Factory      0x180000  2 MiB   (WiFi EEPROM)
mtd3  FIP          0x380000  1.875 MiB (U-Boot 本体)
mtd4  FID          0x560000  128 KiB  (product/model/版本，升级校验用)
mtd5  log          0x580000  256 KiB
mtd6  ubi          0x5c0000  ~118 MiB (kernel / rootfs / rootfs_data)
```

> 本仓库的镜像只写 `ubi` 分区。BL2 / FIP / Factory / FID 不动，**恢复页保底始终可用**。

---

## 快速开始

```bash
# 依赖（Debian/Ubuntu 或 WSL）
sudo apt install squashfs-tools u-boot-tools device-tree-compiler xz-utils python3 openssl

# 构建（默认下载官方 24.10.3 mediatek/filogic mediatek_mt7981-rfb sysupgrade 镜像）
bash scripts/build.sh

# 产物
#   jax3000c-openwrt.img     <- 上传到恢复页
```

默认预设（可在 `preset/` 修改）：

| 项 | 值 |
|---|---|
| 2.4G SSID | `OpenWRT`（开放，无密码） |
| 5G SSID | `OpenWRT-5G`（开放，无密码） |
| root 密码 | 空 |
| LAN | `192.168.1.1` |
| WAN | `eth1`，dhcp（PPPoE 自己改 `/etc/config/network`） |

### 刷机步骤

1. 断电重启路由器，按住复位键（或它自己引导失败）进入恢复页 `http://192.168.1.1/`
2. 选择 `jax3000c-openwrt.img` 上传
3. 等它自己刷完重启（页面会显示成功）
4. 连 LAN 口或连 WiFi `OpenWRT`，`ssh root@192.168.1.1`（无密码）

### 回滚原厂

在同一个恢复页上传官方 OTA（`jin-V1.0.18_dev.a9d22a7e`——它是同一个 AES 容器的
另一种封装）。建议刷机前先备好该文件。

---

## 关键坑（详见 docs）

1. **Web 页只收 AES 加密容器** —— 裸 FIT/UBI 一定 `UPDATE FAILED`。密钥 `*jin--firwmware*`（厂商拼错）。
2. **flash 版内核必须是 lzma** —— gzip 内核 `bootm` 不支持，会直接回恢复页。
3. **`wifi-device` 必须写 `option path`** —— 否则 PHY 绑不上，AP 起不来
   （2.4G `platform/soc/18000000.wifi`，5G `...wifi+1`）。
4. **不要用 Linux 的 `ubiformat` 写** —— U-Boot 用 NMBM，两边块映射不一致；
   让 U-Boot 自己通过 TAR 升级路径写。

---

## 目录

```
scripts/build.sh          一键构建（下载官方镜像 → 重压内核 → 打 TAR → AES 容器）
scripts/make_container.py TAR → AES 加密容器（含自检）
scripts/apply_preset.py   把 preset/ 烤进 squashfs 根目录
scripts/kernel.its        内核 FIT 描述（lzma + dts）
dt/jax3000c.dts           设备树（MT7981 RFB 基础上加本机分区/WiFi/交换机修复）
preset/etc/config/        WiFi / 网络预设
docs/                     完整逆向与排错记录
```

---

## 免责声明

刷机有变砖风险（虽然本机已实测成功，且 BL2/FIP 不动、恢复页保底）。请自行承担。
本仓库不含任何厂商固件、设备备份、私钥或 MAC 地址。
