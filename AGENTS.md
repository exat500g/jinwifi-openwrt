# AGENTS.md

给 agent 的操作手册：**为 JIN-JAX3000C（烬路由，MT7981B）构建并刷入 OpenWrt 24.10.3。**

目标产物是一个 `jax3000c-openwrt.img`，可直接上传到原厂 U-Boot 恢复页
（`http://192.168.1.1/`）完成刷机。你不应尝试其他刷写方式（见 §6 禁止事项）。

---

## 0. 一句话流程

```bash
sudo bash scripts/build.sh                # 构建（必须 root）
# 上传 jax3000c-openwrt.img 到 http://192.168.1.1/
# 刷完：ssh root@192.168.1.1（无密码）
```

---

## 1. 前置条件

**工具链**（Debian/Ubuntu 或 WSL）：

```bash
sudo apt update
sudo apt install -y squashfs-tools u-boot-tools device-tree-compiler xz-utils xxd coreutils python3 openssl tar
```

必需命令：`unsquashfs` `mksquashfs` `mkimage` `dumpimage` `dtc` `xz` `xxd` `md5sum`
`python3` `openssl` `tar`
脚本会自动检查，缺哪个会直接报错并提示上面的 apt 行。

**权限**：请用 `root` 或 `sudo` 运行。rootfs 里的 `/dev/console` 是字符设备，
`mksquashfs` 重建它需要 `CAP_MKNOD`；脚本会在打包后检查该节点，缺失即报错。

**文件系统**：构建目录必须是 **Linux 原生文件系统**（`/tmp`、`/home` 等）。
在 WSL 下 `/mnt/c` `/mnt/d` 等 DrvFs 挂载点无法创建 `/dev` 设备节点，squashfs 打包会失败。
脚本默认 `WORK=/tmp/jax3000c-build`，并在启动时用 `stat -f` 检查文件系统类型，
落在 DrvFs/FUSE/网络盘上会立刻报错而不是等到 `mksquashfs` 阶段才失败。

**网络**：默认从 `downloads.openwrt.org` 下载官方镜像。离线构建用 `OWRT_ITB=` 指定本地文件（见 §3）。

---

## 2. 目录结构

```
scripts/build.sh          主构建脚本
scripts/make_container.py TAR → 厂商可接受的 AES 加密容器（含自检）
scripts/pack.sh           同上，纯 shell+openssl 实现（无 Python 依赖）
scripts/apply_preset.py   把 preset/ 写入 squashfs 根目录
scripts/kernel.its        内核 FIT 描述（LZMA 内核 + 设备树）
dt/jax3000c.dts           设备树源码
preset/etc/config/        要烤进固件的配置（WiFi / 网络）
docs/IMAGE_FORMAT.md      AES 加密容器格式规范（完整可独立实现）
```

---

## 3. 构建

```bash
cd <repo>
sudo bash scripts/build.sh
```

产物：`jax3000c-openwrt.img`（约 9.97 MB / 9,973,856 字节），脚本结尾会打印 size、md5 和 `SELF-CHECK PASSED`。

**环境变量**：

| 变量 | 作用 | 默认 |
|---|---|---|
| `OWRT_VER` | OpenWrt 版本 | `24.10.3` |
| `OWRT_ITB` | 用本地 sysupgrade `.itb`，不联网（原地读取，不会覆盖缓存） | 空（联网下载） |
| `WORK` | 构建目录（必须原生 Linux FS） | `/tmp/jax3000c-build` |
| `OUT` | 输出路径 | `<repo>/jax3000c-openwrt.img` |
| `SOURCE_DATE_EPOCH` | 固定所有时间戳，使构建可复现（md5 稳定） | 空（用当前时间） |

首次构建会把官方 `.itb` 下载到 `$WORK`，之后复用该缓存。下载失败不会留下半个文件；
传 `OWRT_ITB=` 时脚本直接读你给的文件，不会把它写进缓存。

**可复现构建**：squashfs / FIT / tar 都会记录时间戳，所以两次构建的 md5 默认不同。
设 `SOURCE_DATE_EPOCH`（任意 Unix 秒数）后，相同输入会得到**逐字节相同**的镜像：

```bash
SOURCE_DATE_EPOCH=1700000000 sudo -E bash scripts/build.sh
```

发布镜像时建议固定它，这样别人可以用 md5 核对产物。

离线构建示例：

```bash
OWRT_ITB=/path/to/openwrt-24.10.3-mediatek-filogic-mediatek_mt7981-rfb-squashfs-sysupgrade.itb \
  sudo -E bash scripts/build.sh
```

**成功的判据**（都要满足）：

1. 末尾出现 `SELF-CHECK PASSED`
2. 打印的 `size` 约 9,973,856 字节（> 9 MB）且 `md5` 非空
3. `part[0] name=b'firmware' head=24`（说明 part 表正确）

构建过程中脚本会自行拦下这些错误（不必等到刷机才发现）：

| 检查点 | 报错 |
|---|---|
| 工具缺失 | `missing tool: <x>` |
| `WORK` 在 DrvFs/FUSE 上 | `WORK=... is on 'v9fs'` |
| 输入不是 FIT（错文件/下载损坏/传了 initramfs） | `... is not a FIT image (magic ...)` |
| 拆不出 gzip 内核或 squashfs | `no gzip kernel sub-image in ...` |
| 内核不是 LZMA | `kernel.itb: kernel sub-image is not LZMA` |
| rootfs 缺 `/dev/console` 字符节点 | `... is not a character device (mknod denied ...)` |
| 预设没烤进去 / root 密码没清空 | `preset/... was not applied` / `root password was not cleared` |
| TAR 不是 ustar 或缺成员 | `sysupgrade.tar is not ustar format` / `missing ...` |

---

## 3a. AES 加密封装（要单独重打包时看这节）

成品镜像就是一个 **AES-128-CBC 加密的私有容器**。若已有 `sysupgrade.tar`
（内含 `sysupgrade-*/kernel` 与 `sysupgrade-*/root`），可以只做封装：

```bash
python3 scripts/make_container.py sysupgrade.tar out.img
# 或纯 shell（无 Python 依赖）
bash scripts/pack.sh sysupgrade.tar out.img
```

两个脚本产出的文件**逐字节相同**，且都会自检。

### 加密参数（硬性要求）

| 项 | 值 |
|---|---|
| 算法 | **AES-128-CBC**，无填充（`nopad`） |
| 密钥 | `*jin--firwmware*`（16 字节 ASCII，厂商把 firmware 拼错） |
| IV | 16 字节 `0x00` |
| 明文补零 | 长度补到 16 的整数倍，用 `0x00` |

### 明文结构（共 60 字节头 + 24 字节 part 条目 + TAR）

| 偏移 | 长度 | 字段 |
|---|---|---|
| `0x00` | 16 | MD5，覆盖 `plain[0x10 : 60 + pack_size]` |
| `0x10` | 4 (LE) | `head_size` = **60** |
| `0x14` | 16 | `product` = `"mt7981"` + NUL 填充 |
| `0x24` | 16 | `model` = `"jin"` + NUL 填充 |
| `0x34` | 4 (LE) | `pack_size` = `24 + len(tar)` |
| `0x38` | 4 (LE) | `num_parts` = **1** |
| `0x3C` | 4 (LE) | part: `head_size` = 24 |
| `0x40` | 16 | part: `name` = `"firmware"` + NUL 填充 |
| `0x50` | 4 (LE) | part: `data_size` = `len(tar)` |
| `0x54` | — | TAR 字节 |

**TAR 要求**：`ustar` 格式、checksum 正确、成员名 `sysupgrade-*/kernel`（FIT，内核 LZMA）
与 `sysupgrade-*/root`（squashfs）。

完整规范与纯 openssl 逐步命令见 `docs/IMAGE_FORMAT.md`。

---

## 4. 改配置（改完重新构建）

所有可改项都在 `preset/`：

**`preset/etc/config/wireless`** —— WiFi

- 2.4G 段 `radio0`、5G 段 `radio1`
- ⚠️ **每个 `config wifi-device` 必须保留 `option path`**：
  - 2.4G：`option path 'platform/soc/18000000.wifi'`
  - 5G：`option path 'platform/soc/18000000.wifi+1'`
  删掉或写错，PHY 绑不上，AP 完全不启动（`wifi status` 会显示 `retry_setup_failed: true`）。
- 改 SSID 改 `option ssid`；要加密就把 `option encryption 'none'` 换成 `psk2` 并加 `option key '密码'`。

**`preset/etc/config/network`** —— 网络

- `lan`：默认 `192.168.1.1/24`，桥接 `lan1`-`lan4`
- `wan`：默认 `eth1` + `dhcp`。PPPoE 改成 `option proto 'pppoe'` 并加
  `option username` / `option password`。

**root 密码**：构建时**强制清空**（`root::`）。如需设密码，改 `scripts/apply_preset.py`
里的 `clear_root_password()` 调用。

**SSH 公钥**：把公钥放到 `preset/authorized_keys`，构建时会装到
`/etc/dropbear/authorized_keys`。

改完直接重跑 `sudo bash scripts/build.sh`。

---

## 5. 刷机步骤

### 5.1 进入恢复页

**重要前提**：恢复页（`http://192.168.1.1/`）只在**原厂 U-Boot 引导失败时**才出现。
设备一旦跑起 OpenWrt，就没有恢复页了——要再刷必须让它回到 U-Boot 的失败路径。

进入方式（任选，成功率从高到低）：

1. **原厂固件状态下重启**：路由器断电重启。原厂固件若引导失败会自动进恢复页。
2. **按住复位键上电**：按住 reset 键（GPIO1，低有效）再上电，保持 10 秒。
   U-Boot 的 `webuibtn=1`（GPIO1）检测到按下会直接进 web failsafe。
3. **已在 OpenWrt 里**：先 `ssh root@192.168.1.1 reboot`，重启瞬间按住 reset。

> 若设备已经在跑 OpenWrt 且无法进恢复页，只能用**串口（115200 8N1）**在 U-Boot
> 阶段打断、或从 OpenWrt 里手工擦 `ubi` 分区制造引导失败。串口不可得时**不要**
> 冒险，因为一旦擦坏又没有恢复页就只能上编程器。

确认恢复页可达：

```bash
curl -s -o /dev/null -w '%{http_code}\n' http://192.168.1.1/
# 恢复页：200 或 405
# 已跑 OpenWrt：200，但 POST /upload 会返回 404（用来区分）
```

PC 需接 LAN 口，网段 `192.168.1.x`。

### 5.2 上传固件

在浏览器打开 `http://192.168.1.1/`，选择 `jax3000c-openwrt.img` 上传。

**命令行等价方式**（若页面不方便）：

```bash
# 先确认是恢复页（返回非 404）
curl -s -o /dev/null -w '%{http_code}\n' -X POST http://192.168.1.1/upload
# 若不是 404，再上传
curl -F "firmware=@jax3000c-openwrt.img" http://192.168.1.1/upload
```

上传后设备会校验容器并写入 NAND，然后自动重启。整个过程 1–3 分钟。
页面上出现成功提示、设备重启即完成。

### 5.3 验证

```bash
# 等约 60–90 秒
ping 192.168.1.1

# 无密码 SSH
ssh -o PreferredAuthentications=password -o PubkeyAuthentication=no root@192.168.1.1 \
  'uname -r; cat /etc/openwrt_release | head -3'

# 期望：6.6.104 / OpenWrt 24.10.3
```

连 WiFi：SSID `OpenWRT`（2.4G）或 `OpenWRT-5G`（5G），开放网络。

### 5.4 刷后检查清单

```bash
ssh root@192.168.1.1 '
  uname -r                                    # 6.6.104
  iw dev | grep -E "Interface|ssid"           # phy0-ap0 / phy1-ap0 + 两个 SSID
  wifi status | grep -c "\"up\": true"        # 期望 2
  mount | grep overlay                        # /dev/ubi0_2
  df -h /overlay | tail -1                    # 有可写空间
'
```

四项都对 = 刷机成功。

---

## 6. 禁止事项（会失败或变砖）

1. **不要**用 `sysupgrade` 或 OpenWrt 内部刷写命令。恢复页只接受本仓库格式。
2. **不要**用 Linux 的 `ubiformat` / `ubiupdatevol` 往 `/dev/mtd*` 写 UBI。
   原厂 U-Boot 走 NMBM 块映射，两边不一致，写完必然引导失败回恢复页。
3. **不要**把内核换回 gzip 压缩（官方镜像里的原始内核就是 gzip）。该 U-Boot
   不能解压 gzip，会停在恢复页。脚本已自动转成 LZMA，别改这段。
4. **不要**在 WSL 的 `/mnt/*` 里跑构建（设备节点创建失败）。
5. **不要**动 `BL2` / `FIP` / `Factory` / `FID` 分区——本方案只写 `ubi` 分区，
   保留恢复页作为保底。
6. **不要**改 AES 参数（密钥/IV/头部字段）。改错一个字节，页面就 `UPDATE FAILED`。
   如需重打包，用 §3a 的两个脚本，不要手工拼。

---

## 6a. 只改 AES 相关参数时怎么办

如果你确实需要换 `product` / `model`（比如刷到别的机型），在启动时读 FID 分区
（`mtd5`）的 TLV：`tag 0xa1` = product，`tag 0xa2` = model。把 `make_container.py`
顶部的常量改成读到的值即可。**默认的 `mt7981` / `jin` 就是本机实测值。**

其余任何情况都不要动这个格式。

---

## 7. 回滚原厂

恢复页同样接受原厂 OTA 包（`jin-V1.0.18_dev.a9d22a7e` 之类的官方固件文件）。
在 `http://192.168.1.1/` 上传它即可回到原厂固件。

**刷机前建议先确认手上有该文件**，它是唯一的保底手段。

---

## 8. 故障排查

| 现象 | 原因 | 处理 |
|---|---|---|
| 上传后立刻 `UPDATE FAILED` | 文件不是本脚本产物，或缺 AES 封装 | 用 `scripts/build.sh` 的产物，别手工改 |
| 脚本报 `missing tool` | 工具链不全 | 按 §1 安装 |
| `create_inode: failed to create character device .../dev/console` | 在 DrvFs/网络盘上打包 | 设 `WORK=/tmp/jax3000c-build` |
| 构建成功但刷完回恢复页 | 内核压缩方式或配置被改坏 | 别改 §3 的内核 LZMA 那段，重跑脚本 |
| 刷完能 SSH 但无 WiFi | `wifi-device` 缺 `path` | 按 §4 检查 `preset/etc/config/wireless` |
| `iw dev` 为空 | 同上（PHY 未绑定） | 同上 |
| `eth1` 无 IPv4 | 未接宽带上联，DHCP 拿不到 | 正常，接上联或配 PPPoE |

**日志**：构建过程全部打印到 stdout，任何 `ERROR:` 行即失败原因。
设备侧诊断：`ssh root@192.168.1.1 'dmesg | grep -iE "mt76\|ubi\|nmbm"'`。

---

## 9. 硬件参数（供核对）

| 项 | 值 |
|---|---|
| SoC | MT7981B（2×Cortex-A53，aarch64） |
| RAM | 512 MB |
| NAND | 128 MB SPI-NAND（page 2048，OOB 64，eraseblock 128 KiB） |
| WiFi | MT7976（2.4G + 5G） |
| WAN | eth1，2.5G |
| LAN | lan1–lan4，MT7531 交换机 |

分区（原厂，本方案只写 `ubi`）：

```
BL2        0x000000   1 MiB
u-boot-env 0x100000   512 KiB
Factory    0x180000   2 MiB     WiFi EEPROM
FIP        0x380000   1.875 MiB U-Boot 本体
FID        0x560000   128 KiB   产品型号信息
log        0x580000   256 KiB
ubi        0x5c0000   ~118 MiB  kernel / rootfs / rootfs_data
```
