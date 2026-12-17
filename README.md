# JIN-JAX3000C — OpenWrt 24.10.3 构建与刷机套件

为 **JIN-JAX3000C（烬路由，MT7981B）** 构建可刷入的 OpenWrt 24.10.3 固件，
产物直接上传到原厂 U-Boot 恢复页（`http://192.168.1.1/`）即可完成刷机。

> **给 agent 的操作手册：[AGENTS.md](AGENTS.md)**（构建、改配置、刷机、排查，全在那一份里）

---

## 快速开始

```bash
sudo apt install -y squashfs-tools u-boot-tools device-tree-compiler xz-utils xxd coreutils python3 openssl
sudo bash scripts/build.sh          # root/sudo 必需：rootfs 要重建 /dev/console 字符设备
```

产物 `jax3000c-openwrt.img`（9,973,856 字节），上传到 `http://192.168.1.1/` 刷入。
刷完 `ssh root@192.168.1.1`（无密码）。

默认配置：

| 项 | 值 |
|---|---|
| WiFi 2.4G | `OpenWRT`（开放） |
| WiFi 5G | `OpenWRT-5G`（开放） |
| root 密码 | 空 |
| LAN | `192.168.1.1` |
| WAN | `eth1`，dhcp |

WiFi、网络、密码、SSH 公钥都可在 `preset/` 里改后重新构建。

---

## 目录

```
AGENTS.md                agent 操作手册（构建 + 刷机 + 排错）
scripts/build.sh         主构建脚本
scripts/make_container.py 打包成恢复页可接受的 AES 加密镜像
scripts/pack.sh          同上，纯 shell/openssl 版
scripts/apply_preset.py  把 preset/ 烤进根文件系统
scripts/kernel.its       内核 FIT 描述
dt/jax3000c.dts          设备树
preset/                  固件预设配置
docs/IMAGE_FORMAT.md     AES 加密容器格式规范
```

## 关于 AES 加密封装

恢复页只接受 **AES-128-CBC 加密的私有容器**（密钥 `*jin--firwmware*`，IV 全零），
裸 FIT/UBI 一律拒绝。已有 `sysupgrade.tar` 时可单独封装：

```bash
python3 scripts/make_container.py sysupgrade.tar out.img   # 或 bash scripts/pack.sh
```

完整格式规范见 [docs/IMAGE_FORMAT.md](docs/IMAGE_FORMAT.md)。

---

## 注意

- 构建目录必须在 **Linux 原生文件系统**（WSL 下用 `/tmp`，不要用 `/mnt/c` 等）。
- 本方案只写 `ubi` 分区，`BL2`/`FIP`/`Factory`/`FID` 不动，**恢复页始终可回滚原厂**。
- 刷机前建议先备好原厂 OTA 文件；在同一个恢复页上传它即可恢复原厂。
- 仓库不含厂商固件、设备备份、私钥或 MAC 地址。
