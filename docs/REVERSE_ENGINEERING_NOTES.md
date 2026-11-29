# JIN-JAX3000C 逆向与刷机记录

本文记录把 **JIN-JAX3000C（MT7981B，烬路由）** 从原厂固件（OpenWrt 21.02 + MTK SDK）
刷成 **官方 OpenWrt 24.10.3** 的全过程，重点是与厂商 U-Boot 的私有机制打交道的部分。

**结论先行**：
- 原厂 U-Boot 恢复页（`http://192.168.1.1/`）的固件升级是**私有 AES-128-CBC 加密容器**，
  并非开源 bl-mt798x 的逻辑。裸 FIT / 裸 UBI 一律被拒（页面显示 `UPDATE FAILED`）。
- 密钥、容器格式、写入路径全部通过对**实机备份的 FIP（U-Boot 本体）反汇编**得到，见 §10。
- 内核必须 **LZMA** 压缩；gzip 内核 `bootm` 不支持，会回到恢复页。
- 最终成品见仓库根目录 README，构建脚本为 `scripts/build.sh`。

> 下文的 §1~§9 是当时的排查过程记录（含若干后来被证伪的假设），§9 的「已证伪」清单
> 仍然有效且值得一读——它们记录了哪些直觉是错的。§10 是最终定论。

---

## 1. 硬件与分区（已实机验证）

| 项 | 值 |
|---|---|
| SoC | MT7981B（2×A53 1.3GHz，ARM64） |
| RAM | 512 MB |
| NAND | 128 MB Macronix SPI-NAND（**CS0**，page 2048，OOB 64，eraseblock 128KiB） |
| WiFi | MT7976（AX3000，2.4G+5G），EEPROM 在 Factory 分区 |
| WAN | 2.5G，Motorcomm PHY，mdio 地址 5，复位 GPIO14 |
| LAN | 4×GbE，MT7531 交换机，复位 **GPIO39**，**无中断线** |
| 坏块 | **2 个（PEB 468、711）**，`ubiformat` 自动跳过 |

```
mtd0  0x000000  0x100000  "BL2"          (1 MiB)
mtd1  0x100000  0x080000  "u-boot-env"   (512 KiB)
mtd2  0x180000  0x200000  "Factory"      (2 MiB, WiFi EEPROM, 前2字节 0x7981)
mtd3  0x380000  0x1e0000  "FIP"          (1.875 MiB, 厂商 U-Boot 2023.07)
mtd4  0x560000  0x020000  "FID"          (128 KiB)
mtd5  0x580000  0x040000  "log"          (256 KiB)
mtd6  0x5c0000  0x7640000 "ubi"          (~118 MiB)
NMBM 管理区 0x7c00000-0x8000000 —— 绝对不要碰
```

**原厂备份**（完整，SHA256 双端校验过）：mtd1_BL2.bin … mtd7_ubi.bin（本机私有备份，不入库）

---

## 2. 厂商 U-Boot 行为（反汇编 + 源码双重确认）

源码仓库：`https://github.com/hanwckf/bl-mt798x`，目录 `uboot-mtk-20230718-09eda825/`
本地已下载：上游 bl-mt798x 源码（board/mediatek/common/）

### 2.1 启动流程
`mtkboardboot` → `board_boot_default()` → `mtd_boot_image()`（`board/mediatek/common/mtd_helper.c:1176`）：

```c
mtd_kernel = get_mtd_device_nm("kernel");   // 有独立 "kernel" MTD 分区吗？没有
mtd = get_mtd_device_nm("ubi");
if (mtd_kernel && same parent) boot_from_mtd(...);
else                          boot_from_ubi(mtd);   // ← 走这条
```

`boot_from_ubi()`（同文件 :1039）：
```c
mount_ubi(mtd, false);
ret = read_ubi_volume("kernel", 0x46000000, 0);
if (ret == ENODEV)                                        // 0x13
    ret = read_ubi_volume("fit", 0x46000000, 0);
return boot_from_mem(0x46000000);      // → run_command("bootm 0x46000000[#bootconf]")
```

- `CONFIG_SYS_LOAD_ADDR = 0x46000000`（卷读取缓冲区）
- 反汇编确认：读卷返回 **`cmp w0, #0x13`**（ENODEV）才回退到 `fit`
- **失败即进网页**：`cmd_mtkboardboot.c` 里 `board_boot_default()` 失败后直接 `run_command("httpd")`。
  **没有 bootcount / watchdog 重试机制**（FIP 里搜过 bootcount/bootlimit/boot_failure 全无）。

### 2.2 网页升级（`mtkupgrade fw`）→ 关键在于校验
`board/mediatek/common/bootmenu_mtd.c` 的 `validate_firmware()`：
```c
if (IS_ENABLED(CONFIG_MTK_UPGRADE_IMAGE_VERIFY)) {
    ret = verify_image_ram(data, size, mtd->erasesize, verify_rootfs, &ii, NULL, NULL);
    if (ret) return 0;                              // 通过
    cprintln(ERROR, "*** Firmware integrity verification failed ***");
    return -EBADMSG;                                // ← 网页显示 UPDATE FAILED
}
```
`verify_rootfs = CONFIG_MTK_UPGRADE_IMAGE_ROOTFS_VERIFY`（需要确认是否开启，**见 §5 待确认**）。

`verify_image_ram()`（`verify_helper.c`）→ `parse_image_ram()`（`image_helper.c`）：

| 上传内容 | `parse_image_ram` 判定 | 后续 |
|---|---|---|
| FIT，后面无 squashfs | `IMAGE_RAW`，`rootfs_size=0` | `verify_rootfs` 时直接 return true ✅ |
| **FIT + 追加 squashfs** | `IMAGE_RAW` + `rootfs_size=超级块bytes_used` | 校验 `/rootfs` 节点 ⚠️ |
| FIT + 内嵌 rootfs 子镜像 | `IMAGE_RAW`，`rootfs_size=0`（找不到追加的 magic） | 同上 ✅ |
| 纯 UBI 镜像 | `header_type != HEADER_FIT` → `"Not an FIT image"` | ❌ 必失败 |
| tar | `IMAGE_TAR` | 走另一分支 |

**`verify_rootfs_fit()` 的硬性要求**（这就是多次 UPDATE FAILED 的根源）：
```c
rootfs_noffset = fdt_path_offset(fit, "/rootfs");     // 必须是【顶层】节点，不是 /images/rootfs-1
if (rootfs_noffset < 0) { if (rootfs_size) return false; return true; }
...
cell = fdt_getprop(fit, rootfs_noffset, "size", &len);
fit_rootfs_size = fdt32_to_cpu(*cell);
if (fit_rootfs_size > rootfs_size) {                  // ← "Incomplete rootfs"
    printf("Incomplete rootfs\n"); return false;
}
// 然后逐个 hash 子节点校验实际 rootfs 数据
```

**`rootfs_size` 来自 `find_rootfs_ram()`**，它扫描 squashfs magic 后读超级块 **`bytes_used`**（偏移 40，小端 u64），
**不是文件长度**。本机 `ext_p5.bin`：文件 5435392，`bytes_used` **5433792**（尾部 1600 字节是填充）。

### 2.3 写入路径
`mtd_upgrade_image()`（`mtd_helper.c:1082`）：
```c
parse_image_ram(...);
if (ii.header_type == HEADER_FIT) return write_ubi_fit_image(data, size, mtd);
if (ii.type == IMAGE_UBI2)        return mtd_update_generic(mtd, data, size, true);  // 裸写，遇坏块可能失败
if (ii.type == IMAGE_TAR)         return write_ubi2_tar_image(...);
```

`write_ubi_fit_image()`（同文件 :649）：
```c
mount_ubi(mtd, true);
if (!ubi_find_volume("fit") && !ubi_find_volume("fip")) {
    ubi_detach();
    mtd_erase_skip_bad(mtd, 0, mtd->size, ...);      // 整盘擦除（跳坏块）
    mount_ubi(mtd, true);                            // 重建 UBI
}
remove_ubi_volume("rootfs_data");                    // 先删，腾 PEB
update_ubi_volume("fit", -1, data, size);            // 建 fit 卷并写入
create_ubi_volume("rootfs_data", 0, -1, autoresize);
```
**注意：不会创建 `kernel` 卷。** 重启后 `boot_from_ubi` 读 `kernel` 得 ENODEV → 回退读 `fit` → `bootm`。

### 2.4 NMBM（重点）
`CONFIG_ENABLE_NAND_NMBM=y`，env `mtdids=nmbm0=nmbm0`。
- U-Boot 用 **NMBM** 把坏块重映射，给 UBI 一个逻辑连续的块视图
- OpenWrt 6.6 内核 **没有 NMBM**
- ⇒ **Linux 里用 `ubiformat` 裸写的 UBI，U-Boot 可能读不出正确内容**（块映射不一致）
- ⇒ **必须让 U-Boot 自己写 flash**（网页 `write_ubi_fit_image` 路径）

---

## 3. 内核侧机制（OpenWrt 24.10.3，内核 6.6.104）

源码树：OpenWrt 24.10.3 源码树

| 补丁 | 作用 |
|---|---|
| `generic/pending-6.6/920-device_tree_cmdline.patch` | 内核读 DT `/chosen/bootargs-append` 追加到 cmdline |
| `generic/pending-6.6/490-ubi-auto-attach-...` | 自动挂载名为 `ubi` 或 `data` 的 MTD |
| `generic/pending-6.6/491-ubi-auto-create-ubiblock-device-for-rootfs.patch` | 卷名 == `rootfs` **或 `fit`** 且非 ubifs → 自动建 ubiblock |
| `generic/pending-6.6/493-ubi-set-ROOT_DEV-...` | ubiblock 卷名为 **`rootfs`** 时，若 ROOT_DEV==0 则设为其 |
| `generic/pending-6.6/510-block-add-uImage.FIT-subimage-block-driver.patch` | fitblk 驱动 |
| `generic/pending-6.6/511-init-bypass-device-lookup-for-dev-fit-rootfs.patch` | `root=/dev/fit*` 允许等待设备（rootwait） |

配置确认（`mediatek/filogic/config-6.6`）：`CONFIG_UIMAGE_FIT_BLK=y`、`CONFIG_MTD_UBI_BLOCK=y`；
`generic/config-6.6`：`CONFIG_MTD_ROOTFS_ROOT_DEV=y`。

### 3.1 fitblk 驱动要求（`510-...patch` 源码）
```c
ubootver = of_get_property(of_chosen, "u-boot,version", NULL);
if (!ubootver) return 0;                    // 厂商 U-Boot 会注入（FIP 0x8ae10 有该字符串）
rootdisk = of_parse_phandle(of_chosen, "rootdisk", 0);   // 必须存在
...
config_loadables = fdt_getprop(fit, node, "loadables", ...);
if (!config_loadables) { pr_err("FIT: No loadables configured"); return -ENOENT; }
// rootfs 子镜像必须：
if (image_pos % PAGE_SIZE) skip;            // data-offset 必 4096 对齐
if (image_len % PAGE_SIZE) skip;            // data-size 必 4096 倍数
```
即：FIT 的 `config-1` 必须有 `loadables = "rootfs-1"`（**不是 `rootfs =`**），
且 `rootfs-1` 的 `data-offset`/`data-size` 都是 4096 对齐。

### 3.2 两种可行的挂根方案

**方案 A（fitblk）**：FIT 里含 rootfs 子镜像 → 卷名 `fit` → `/dev/fit0` → DT 里 `root=/dev/fit0`
- 要求：`loadables`、4096 对齐、DT 有 `rootdisk` phandle + `volumes/ubi-volume-fit{volname="fit"}`
- 官方 spim-nand overlay 证实结构：`/partitions/partition@580000/volumes/ubi-volume-fit/volname="fit"`

**方案 B（卷名 rootfs）**：独立的 `rootfs` 卷（裸 squashfs）→ 491+493 自动 ubiblock + 设 ROOT_DEV
- DT 里只需 `rootwait`（甚至不用写 `root=`）
- 卷布局 = 原厂（`kernel`/`rootfs`/`rootfs_data`），原厂固件每天正常运行证明可行
- **但**：网页写入只建 `fit` 卷，**不会**建 `rootfs` 卷 → 方案 B 只能靠 Linux 端 `ubiformat` → 撞 NMBM 问题

---

## 4. 已构建产物（构建目录）

| 文件 | 说明 | 结果 |
|---|---|---|
| `jax-initramfs-v5.itb`（md5 `ecc1d927…`） | RAM 测试镜像，WiFi 已启用 | ✅ **多次成功启动 RAM OpenWrt**（唯一稳定可用的入口） |
| `jax-flash-v7.itb` / `v8.ubi` / `v9.itb` | 早期 fit 卷尝试 | ❌ UPDATE FAILED |
| `jax-flash-v10.ubi`（md5 `ca714366…`） | 三卷布局 kernel/rootfs/rootfs_data | ✅ 写入成功（ubiformat、坏块跳过、kernel 卷逐字节校验通过）**但重启回恢复页** ❌ |
| `jax-web-v11.img` / `v12.img` | 加了顶层 `/rootfs` 节点 | ❌ UPDATE FAILED（`/rootfs/size` 用了文件长度而非 bytes_used） |
| **`jax-web-v13.img`**（md5 `760cd39f…`） | **`/rootfs/size` = 5433792 (bytes_used)**，其余同 v12 | **未测试** ← 首要候选 |

关键源文件：
- `build_webimg_v13.py` — 构建 v13（含 FDT 读写、`bytes_used` 修正、自检）
- `web-v13.its` — FIT 描述（kernel gzip @0x48000000 + jax-v7.dtb + rootfs-1 + 顶层 rootfs 节点）
- `jax-v7.dts` — 设备树（fitblk 方案：`root=/dev/fit0` + `rootdisk=<0x99>` + `ubi-volume-fit` 卷节点 + WiFi 已启用 + 交换机复位 GPIO39 无中断）
- `jax-v10.dts` — 设备树（方案 B：只 `rootwait`，无 fitblk 节点）
- `ext_p0.bin` — 官方 sysupgrade 内核（**gzip** 压缩，5,645,738 B）→ 解压后 12,623,880 B，ARM64 Image，text_offset=0
- `ext_p5.bin` — 官方 squashfs rootfs（5,435,392 B，`bytes_used` 5,433,792）
- `init_p0.bin` / `init_p1.bin` — 官方 initramfs 内核（**lzma**）/ initrd
- `preset/etc/config/wireless` — 双频 AP 配置

---

## 5. ★ mtdparts 异常（**已排除为失败原因，但值得修正**）

### 5.1 事实
`mtd2_u-boot-env.bin` 里的 `mtdparts`：

```
nmbm0:1024k(bl2),512k(u-boot-env),2048k(factory),1536k(fip),512k(fid),256k(log),252160k(ubi)
                                                                              ^^^^^^^^ 246.2 MiB
```

- 实际 NAND = **128 MiB**，实际 ubi 分区 = `0x7640000` = **118.2 MiB**（121088 KiB）
- 分区起始 0x5c0000 = 5888 KiB = 1024+512+2048+1536+512+256 ✓（前面都对）
- 但 ubi 长度 **252160 KiB 比整块 NAND 还大 124 MiB**

### 5.2 ★★ 结论：**不是 UPDATE FAILED 的原因（已证伪）**
我一度认为这会导致写入越界失败。**这个结论是错的**，证据：

`drivers/mtd/mtdpart.c:703`（bl-mt798x 源码）：
```c
if (slave->offset + slave->size > master->size) {
    slave->size = master->size - slave->offset;      // ← 自动截断
    printk(KERN_WARNING"mtd: partition \"%s\" extends beyond the end of device \"%s\" -- size truncated to %#llx\n",
           part->name, master->name, slave->size);
}
```
⇒ U-Boot 会把 ubi 分区大小**截断**到真实剩余空间（118.2 MiB），只打印警告，**不返回错误**。
⇒ `mtd->size` 是正确的 118.2 MiB，`mtd_erase_skip_bad()` 不会越界。

**所以 mtdparts 虽然写错了，但 U-Boot 能自愈，它不是 UPDATE FAILED 的根因。**
（仍然建议修正，因为 `mtdparts` 被 `mtdids`/`mtdparts` 生态共用，错误值可能影响其他工具；
修正文件已生成，见 §5.3，但**优先级低**）

### 5.3 修正文件（可选，非必须）
`mtd2_u-boot-env_fixed.bin`（524288 B，4 槽 CRC 全对，ubi 改为 `121088k`）
- U-Boot env CRC 是**小端**存储，覆盖**整个 128KiB 块**（含零填充），不是只覆盖有效条目
- 改法：`fw_setenv mtdparts nmbm0:1024k(bl2),512k(u-boot-env),2048k(factory),1536k(fip),512k(fid),256k(log),121088k(ubi)`
- **写坏 env 会丢失 MAC（ethaddr=xx:xx:xx:xx:xx:xx）** → 务必先备份 mtd1

---

## 5b. 已确认：厂商 U-Boot 里没有 rootfs 校验代码

在 FIP 里搜索以下字符串**全部 absent**：
`Incomplete rootfs`、`No rootfs node found in FIT image`、`at lease one hash node failed`、
`no hash node verified`、`Firmware integrity verification failed`、`Not an FIT image`、
`Wrong FIT image format`、`Invalid TAR archive`、`UBI raw partition is not supported`

⇒ **`CONFIG_MTK_UPGRADE_IMAGE_VERIFY` / `..._ROOTFS_VERIFY` 未编译进这个 U-Boot**
⇒ 一切"必须加 `/rootfs` 节点 / hash 必须匹配"的推论**都不适用**
⇒ v11/v12/v13 里加的 `/rootfs` 节点**无关紧要**（无害，但也不是解药）

FIP 里确实存在的失败文案：`Data is too large`、`Erase size pasts flash size`、`Operation Aborted`
—— 都与擦除/写入越界有关。（但 mtdparts 假说已证伪，见 §5.2）

---

## 5c. 厂商 U-Boot 的 DTB 身份

FIP 内偏移 `0x09adbd` 处内嵌 U-Boot 自己的 DTB（7352 字节），`model = "mt7921-glinet_gl-mt3000"`（实为 `mt7981-glinet_gl-mt3000`）。
关键：**`spi@1100a000/spi_nand@0` 节点只有 `compatible/reg/spi-max-frequency`，没有任何 `partitions` 子节点**
⇒ U-Boot 无法从 DT 得到分区，只能用 env 的 `mtdparts`（已被截断逻辑兜住，见 §5.2）
⇒ 这个 U-Boot 是从 GL-MT3000 移植的，分区布局靠 env

**没有 `/mtd-layout` 节点** ⇒ `board_mtdparts_default()` 不会覆盖 `cmdline`/`ubi_boot_part`。
这是好消息：`boot_from_ubi()` 用的 `ubi_boot_part` 默认是 `"ubi"`，与实际分区名一致。

---



1. **`CONFIG_MTK_UPGRADE_IMAGE_ROOTFS_VERIFY` 是否开启？**
   - 若未开启，`verify_rootfs=false`，则只需 FIT 本身合法即可（v13 早已满足）→ 说明失败原因是别的
   - 查法：`strings` 搜 FIP 里的 "Incomplete rootfs"；有该字符串基本说明开启（源码 `verify_rootfs_fit` 里才有）
   - 已在 FIP 搜到 `"Incomplete rootfs"` 相关字符串（`0x86811 "Ramdisk image is corrupt or invalid"` 附近）→ 需精确核对

2. **v10 重启失败的确切原因**（NMBM 假说未证实）
   - 需要 **U-Boot 串口控制台**（115200n8）看 `boot_from_ubi` 的实际打印
   - 或：U-Boot 有 `mtkload` 菜单可手动 `ubi read` + `bootm` 调试
   - 若确认是 NMBM 问题 → 只能走 U-Boot 写入路径（网页）

3. **`gzip` vs `lzma`**：`ext_p0.bin` 是 **gzip**（`1f8b08` 开头）。官方 sysupgrade.itb 里也标 gzip。
   但 `dumpimage` 显示 `init_p0.bin` 是 lzma。别搞混。

4. **FIT 头没有 CRC**：FDT 只有 magic/totalsize/offsets，**没有 header CRC 也没有 struct CRC**。
   任何"修复 CRC"的代码都会破坏 `totalsize`(offset 4) 和 `size_dt_struct`(offset 36)。
   （我在 v11/v12 早期踩过这个坑，已修正；验证方式：`dtc -I dtb -O dts -q <file>` 能解析即合法）

5. **mkimage `-B` 是十六进制**：`-B 1000` = 4096。写 `-B 4096` 会变成 16534，对齐失效。

---

## 6. 环境与工具

- **WSL**（Ubuntu）里跑：`mkimage` / `ubinize` / `mkfs.ubifs` / `dtc` / `dumpimage` / `python3`
- 在 WSL 里操作时注意 `/mnt/<盘符>` 与 Linux 原生路径的区别（squashfs 必须在原生 FS 上打包）
- **Git Bash 会把 `/mnt/e` 转成 `C:/Program Files/Git/mnt/e`** → 用脚本文件 + `MSYS_NO_PATHCONV=1`
- 下载需代理：常用 HTTP/SOCKS 代理（如需访问外网）
- SSH 到路由器：`ssh root@192.168.1.1`（root 无密码）
- RAM OpenWrt 里 root 无密码（key 已注入）

---

## 7. 恢复原厂（已验证两次，随时可用）

1. 断电/重启，进恢复页 `http://192.168.1.1/`
2. 上传 **厂商 OTA**（官方下载的原厂固件包）
   （32,328,624 B，**完全加密容器**，熵 7.997，无明文 magic；恢复页内有解密逻辑）
3. 自动重启即回原厂
- OTA 来源：`api.jinwifi.com/api/v1/wifi/version` 的 `file_url`
- 原厂固件 = OpenWrt 21.02 + 内核 5.4.188 + MTK SDK 驱动

---

## 8. 下一步建议（按优先级，已按证伪结果重排）

### ★ 当前唯一卡点
网页上传一律 **UPDATE FAILED**，而：
- 镜像格式已全部排除（v13 的 FIT 结构、`/rootfs/size`、对齐、loadables、totalsize 全自洽）
- mtdparts 已排除（U-Boot 自动截断，见 §5.2）
- rootfs 校验已排除（FIP 里无相关代码，见 §5b）
- 容量已排除（15.9 MiB << 114 MiB）

⇒ **必须看到 U-Boot 串口输出**才能定位。网页的 "wrong file" 是通用文案。

### 第 1 步（必做）：接串口
- 参数 **115200 8N1**，3.3V TTL，通常在板子 J1/JP1 附近
- 刷 v13 时观察打印，对照下表：

| 串口输出 | 含义 | 对策 |
|---|---|---|
| `Firmware integrity verification failed` | 校验真的启用了（与 §5b 矛盾，需重查） | 按 §2.2 要求补 `/rootfs` |
| `Failed to attach UBI` / `Failed to create volume` | UBI 层问题 | 先手动 `ubi detach`/`ubi format` |
| `Erase size pasts flash size` | 分区/越界 | 核对 `mtd list` |
| `Not an FIT image` / `Wrong FIT image format` | FIT 头有问题 | 用 `dtc` 复验 |
| `Data is too large` | 写入层上限 | 核对 `mtd->size` |
| 完全没有输出 | HTTP 上传层就拒了 | 检查 multipart/文件名/大小限制 |
| 正常打印 `Updating volume 'fit'...` 后失败 | UBI 卷写入错误 | 查看后续 err 码 |

### 第 2 步：串口不可得时的盲试顺序
1. **最小 FIT**（最可能成功）：
   - FIT 只含 kernel + fdt（**不含** rootfs 子镜像，**不追加** squashfs）
   - 这样 `parse_image_ram` 得到 `rootfs_size = 0`，任何 rootfs 校验都会跳过
   - `write_ubi_fit_image` 照样写 `fit` 卷
   - 重启后靠 **fitblk**（DT v7 已配 `root=/dev/fit0` + `rootdisk`）挂根 —— 但要能挂，
     FIT 里必须有 rootfs 子镜像供 fitblk 映射。**矛盾**：FIT 不含 rootfs 则 fitblk 无内容可映射。
   - ⇒ 所以最小 FIT 必须**内嵌** rootfs 子镜像（不追加），既让 `rootfs_size=0` 跳过校验，
     又让 fitblk 有子镜像可用。**这是最值得试的一版**（v14）。构建方法见 §4 的 v12 脚本，
     去掉"追加 squashfs"和"pad FIT"两步即可。
2. 试**纯 FIT initramfs**（`jax-initramfs-v5.itb`）—— 已知能通过校验（RAM 启动已多次成功）。
   若它能通过而 v13 不能，说明确实是"追加 squashfs"这一步导致的（校验或大小）。
3. 试把 `jax-flash-v10.ubi`（纯 UBI）改名为 `.bin` 上传 —— 若串口显示 `Not an FIT image`，
   就确认了纯 UBI 不被接受（这条已知）。

### 第 3 步：v13 若成功（或任一 fit 卷写入成功）
重启后 SSH 检查：
```sh
uname -r                      # 期望 6.6.104
cat /proc/cmdline             # 期望含 root=/dev/fit0
ls /dev/fit* /dev/ubiblock*   # 期望 /dev/fit0 存在
mount | grep overlay
dmesg | grep -iE 'fitblk|FIT:|ubi0' | head -20
```

### 第 4 步：备选挂根方案（若 fitblk 走不通）
**方案 B**：三卷 `kernel` / `rootfs` / `rootfs_data`，靠补丁 **491+493** 自动 ubiblock `rootfs` 卷并设 ROOT_DEV。
- 卷布局 = 原厂（原厂固件每天正常运行，证明这条链通）
- DT 只需 `rootwait`（`jax-v10.dts` 已备好）
- **但**网页写入只建 `fit` 卷 → 只能靠 Linux `ubiformat` 写入（v10 已试，写入成功但启动失败）
- v10 启动失败原因**未查明**（NMBM 假说未证实）；需要串口看 `boot_from_ubi` 打印

### 第 5 步：落地后配置
- WiFi：`preset/etc/config/wireless` 已备好
- PPPoE：WAN = `eth1`（2.5G），需要用户提供宽带账号密码
- 改 LAN IP / 旁路由：用户偏好 LAN 口接入主网络（192.168.31.x）

---

1. **先测 `jax-web-v13.img`**（`/rootfs/size` = bytes_used 已修正）。若通过校验 → U-Boot 写 `fit` 卷 → 重启验证。
2. 若 v13 仍 UPDATE FAILED：
   - 用 **U-Boot 串口**（115200）看真实报错（网页只说"wrong file"）
   - 或试"最小 FIT"：FIT 内嵌 rootfs 子镜像、**不追加** squashfs、**不加** `/rootfs` 节点
     → `parse_image_ram` 得 `rootfs_size=0` → `verify_rootfs_fit` 直接返回 true（跳过全部 rootfs 校验）
     → `write_ubi_fit_image` 照样写 `fit` 卷 → 重启靠 fitblk
     （这条路的疑问：内嵌子镜像时 `find_rootfs_ram` 是否真返回 0，需实测）
3. 若确认 NMBM 是启动失败主因且网页写入也无效 → 考虑：
   - 用 U-Boot 的 `mtkload` + 手动 `ubi` 命令逐步写入（需要串口）
   - 或研究给内核加 NMBM 支持（工作量大）
4. WiFi 落地后配置：`/etc/config/wireless` 已备好（双频 AP）；PPPoE 需要用户的宽带账号密码。

---

## 9. 关键结论速查

**已确认有效的**
- **网页恢复只接受 FIT**（纯 UBI 会被拒）—— v10 实测
- **网页写入只建 `fit` 卷**（`write_ubi_fit_image` 不建 `kernel`/`rootfs` 卷）
- **U-Boot 启动顺序**：卷 `kernel` → ENODEV(0x13) → 卷 `fit` → `bootm 0x46000000`
- **fitblk 需要**：`loadables` + 4096 对齐 + DT 的 `rootdisk` phandle + `u-boot,version` 注入
- **FIT 头无 CRC**：只有 magic/totalsize/offsets；写 CRC 会破坏 totalsize(4) 和 size_dt_struct(36)
- **mkimage `-B` 是十六进制**：`-B 1000` = 4096（写 `-B 4096` 会变 16534，对齐失效）
- **`/rootfs/size` 若走校验必须 = squashfs `bytes_used`**（5433792，非文件长度 5435392）
- **Uboot env CRC**：小端存储，覆盖整个 128KiB 块（含零填充）
- **唯一稳定入口**：`jax-initramfs-v5.itb` 能启动 RAM OpenWrt（已成功 4 次）

**已证伪（不要再当成原因）**
- ❌ **mtdparts 246 MiB ≠ 128 MiB 导致写入失败** → `mtdpart.c:703` 自动截断，只警告不报错
- ❌ **必须加顶层 `/rootfs` 节点** → FIP 里没有 `verify_helper.c` 任何字符串，该分支未编译
- ❌ **纯 UBI 因校验被拒** → 是 `parse_image_ram` 判定 `header_type != HEADER_FIT`，与校验无关

**未查明（下一个 agent 的首要目标）**
- ⚠️ 网页 `UPDATE FAILED` 的真实原因 —— 需要 **U-Boot 串口 115200 8N1**
- ⚠️ v10（三卷布局）写入成功但启动失败的原因 —— 同样需要串口看 `boot_from_ubi`
- ⚠️ NMBM 是否导致 Linux 写的镜像 U-Boot 读不出 —— 假说，未证实，也不是 UPDATE FAILED 的原因

---

# 10. ★★★ 最终破解与成功刷机（2026-11-30，替代 §8）

> 以下全部来自对**实机备份 `backup/mtd4_FIP.bin` 内 BL33 的反汇编**，不是推测。
> 三个历史悬案一次性全部解开。

## 10.1 Web 升级 = 私有 AES-128-CBC 容器（UPDATE FAILED 的真正原因）

厂商把 `/upload` 里 `firmware` / `bl2` / `fip` 的处理替换成私有函数（BL33 `0x46c18`），
**根本不是**开源 `validate_firmware()`。所以 v7~v13 的裸 FIT/追加 squashfs 必然失败。

反汇编关键点（`0x46c18`）：
```asm
0x46c2c  mov x0,#0x6a2a ; movk #0x6e69 lsl16 ; movk #0x2d2d lsl32 ; movk #0x6966 lsl48  -> "*jin--fi"
0x46c48  mov x0,#0x7772 ; movk #0x776d lsl16 ; movk #0x7261 lsl32 ; movk #0x2a65 lsl48  -> "rwmware*"
0x46c64  stp xzr,xzr,[sp,#0x38]     ; IV = 16 字节全 0
0x46c88  bl aes_key_schedule(w1=16) ; AES-128
0x46ca8  bl aes_cbc_decrypt
```

**密钥（16 字节，注意厂商把 firmware 拼成了 `firwmware`）**：
```
*jin--firwmware*
```
**IV**：16 字节 `0x00`。

### 明文容器格式（解密后）
| 偏移 | 类型 | 含义 |
|---|---|---|
| `0x00` | 16B | MD5 over `plain[0x10 : head_size+pack_size]` |
| `0x10` | u32 LE | `head_size` = **0x3c (60)** |
| `0x14` | 16B | `product`，必须是 `"mt7981\0..."`（须匹配 FID 分区 TLV `0xa1`） |
| `0x24` | 16B | `model`，必须是 `"jin\0..."`（须匹配 FID 分区 TLV `0xa2`） |
| `0x34` | u32 LE | `pack_size` = 24 + len(tar) |
| `0x38` | u32 LE | `num_parts` |
| `0x3c` | 24B | part 条目：`u32 head_size=24` + `char name[16]="firmware"` + `u32 data_size` |
| `0x54` | var | TAR 数据 |

- `fid` 分区（mtd5）实测：`tag 0xa1 len 6 "mt7981"`，`tag 0xa2 len 3 "jin"`。
- `/upload` 解密后校验 MD5 + product + model，通过则打印 `right firmware,update`；
  之后 `/result` 触发 `upgrade_part("firmware"→"fw")` → `mtkupgrade fw` → `mtd_upgrade_image()`。
- 上传时整体按 16 字节块解密（`(len+15)>>4` 块），所以文件长度需按 16 对齐（尾部补 0）。

### 内层 TAR（标准 OpenWrt sysupgrade 格式）
```
sysupgrade-<board>/                 (目录项)
sysupgrade-<board>/CONTROL          BOARD=...
sysupgrade-<board>/kernel           FIT (ITB)
sysupgrade-<board>/root             squashfs
```
`parse_tar_image()`（BL33 `0x32b0`，源码 `ref/blsrc/untar.c`）只按 `strncmp(name,"sysupgrade",10)`
+ `strcmp(basename,"kernel"/"root")` 匹配，**不校验 tar magic**，但校验 tar header checksum。
厂商 OTA 实测 TAR magic 为 GNU oldstyle `ustar  \0`，POSIX `ustar\000` 也可（checksum 对即可）。

### 写入路径（`0x44b0` = `write_ubi2_tar_image`）
U-Boot 自己 `mount_ubi` → `remove rootfs_data` → `update kernel 卷` → `update rootfs 卷`
→ `create rootfs_data (autoresize)`。**由 U-Boot 经 NMBM 写入，所以 NMBM 一致性问题天然不存在。**

## 10.2 v10 启动失败的真正原因 = 内核压缩格式

- 厂商 OTA 的 kernel = **lzma**（`6d 00 00 80 ...`）
- RAM 启动成功 4 次的 `init_p0.bin` = **lzma**
- 所有 flash 失败尝试（v7~v13）用 `ext_p0.bin` = **gzip**（`1f8b08`）
- 该 U-Boot 的 `bootm` 对 gzip 支持不可靠（BL33 有 `Unimplemented compression type %d`），
  失败即 `board_boot_default()` 退出 → 回 httpd 恢复页。

⇒ **flash 版内核必须用 lzma**，且 lzma 流参数要与已知能启动的流一致：
`props=0x6d (lc=1 lp=2 pb=2)`, `dict=8MiB`, usize=真实解压大小。
用 `xz --format=alone --lzma1=preset=9,lc=1,lp=2,pb=2,dict=8MiB` 生成，再把 offset 5..13 的
usize 改成真实值（`lzma -9` 默认 `0x5d lc3 lp0` 也能试，但 0x6d 已被实证）。

## 10.3 构建脚本与产物

- **`pwn/owimg/build_webimg_v14.py`** — 生成 AES 容器（含完整自检：解密→MD5→product/model→part 表→TAR 比对）
- `pwn/owimg/v14-kernel.its` — lzma kernel + `jax-v10.dtb` 的 FIT
- `pwn/owimg/v14_kernel_lzma.bin` — 由 `ext_p0.bin`(gzip) 解压后 lzma 重压
- `pwn/owimg/v14_rootfs.bin` — 官方 squashfs 解包后烤入 wifi/network/shadow/ssh key 再压
- **`jax-web-v14.img`** — 当时产物（当前标准产物由 `scripts/build.sh` 生成）

完整手工步骤（供重建）：
```bash
# 内核
python3 -c 'import gzip;open("/tmp/v14_Image","wb").write(gzip.open("ext_p0.bin","rb").read())'
xz --format=alone --lzma1=preset=9,lc=1,lp=2,pb=2,dict=8MiB -c /tmp/v14_Image > /tmp/x
python3 -c 'import struct;d=bytearray(open("/tmp/x","rb").read());struct.pack_into("<Q",d,5,12623880);open("v14_kernel_lzma.bin","wb").write(d)'
mkimage -f v14-kernel.its v14-kernel.itb
# rootfs: unsquashfs ext_p5.bin -> 改文件 -> mksquashfs -comp xz -b 262144 -all-root
# TAR: tar --format=ustar -C <dir> -cf /tmp/v14.tar sysupgrade-<board>
# 容器: python3 build_webimg_v14.py
```

## 10.4 WiFi 配置要点（v14 烤入的 config 有坑）

**踩坑**：烤入的 `/etc/config/wireless` 里 `radio0/radio1` 缺 `option path`，
导致 `wifi status` 显示 `retry_setup_failed: true`、`iw dev` 为空（PHY 绑定不上）。

**正确做法**：`wifi-device` 必须带 `path`（来自 `/sys/class/ieee80211/phy*/` 的符号链接）：
- 2.4G: `option path 'platform/soc/18000000.wifi'`   （phy0, Band 1）
- 5G  : `option path 'platform/soc/18000000.wifi+1'` （phy1, Band 2）

工作配置（已 uci commit 持久化）：
```uci
config wifi-device 'radio0'
	option type 'mac80211'
	option path 'platform/soc/18000000.wifi'
	option band '2g'
	option channel '6'
	option htmode 'HE20'
	option country 'CN'
	option cell_density '0'
	option disabled '0'

config wifi-iface 'default_radio0'
	option device 'radio0'
	option network 'lan'
	option mode 'ap'
	option ssid 'OpenWRT'
	option encryption 'none'

config wifi-device 'radio1'
	option type 'mac80211'
	option path 'platform/soc/18000000.wifi+1'
	option band '5g'
	option channel '36'
	option htmode 'HE80'
	option country 'CN'
	option cell_density '0'
	option disabled '0'

config wifi-iface 'default_radio1'
	option device 'radio1'
	option network 'lan'
	option mode 'ap'
	option ssid 'OpenWRT-5G'
	option encryption 'none'
```

## 10.5 当前设备状态与运维

| 项 | 值 |
|---|---|
| LAN | `192.168.1.1`（br-lan，lan1-4） |
| WAN | `eth1` 2.5G，proto=dhcp（PPPoE 改为 `proto 'pppoe'`） |
| root 密码 | **空**（`/etc/shadow` 中 `root::`） |
| SSH | `ssh root@192.168.1.1`（无密码直登） |
| WiFi | `OpenWRT` / `OpenWRT-5G`（开放，无密码） |
| overlay | `/dev/ubi0_2`，87.9M 可用 |
| 内核 | `6.6.104`，`/proc/cmdline` = ` rootwait` |

**可选项**：
- PPPoE：把 `wan` 的 `proto` 改成 `pppoe` 并填账号密码。
- 旁路由模式：把 LAN 改成主网段（如 192.168.31.x）。

## 10.6 回滚

Web 恢复页上传原厂 OTA `stock_fw/jin-V1.0.18_dev.a9d22a7e` 即可回原厂（该页面本身就收这种
AES 容器，且已验证两次）。BL2/FIP/Factory/FID 分区未动，恢复页保底始终存在。

---

# 11. 标准固件预设（v15，2026-11-30）

用户指定：**以后刷入都用这套配置**。

| 项 | 值 |
|---|---|
| 2.4G SSID | `OpenWRT`（**开放，无密码**） |
| 5G SSID | `OpenWRT-5G`（**开放，无密码**） |
| root 密码 | 空 |
| LAN | 192.168.1.1 |
| WAN | eth1, dhcp |
| SSH key | 无（root 空密码） |

## 11.1 一键重建（改完 `preset/` 后执行）

```bash
bash scripts/build.sh
```
产物：`jax3000c-openwrt.img`，内建自检（解密→MD5→
product/model→part 表→TAR 逐字节比对）。

## 11.2 相关文件

| 文件 | 作用 |
|---|---|
| `preset/etc/config/wireless` | WiFi 预设（SSID/开放/`path` 绑定） |
| `preset/etc/config/network` | 网络预设 |
| `pwn/owimg/apply_preset.py` | 把 `preset/` 写入 squashfs 根目录（含清空 root 密码、注入 key） |
| `pwn/owimg/build_custom_fw.sh` | 一键构建：kernel FIT → rootfs → TAR → AES 容器 |
| `pwn/owimg/make_container.py` | 通用 TAR→AES 容器封装（可复用） |
| `pwn/owimg/v14-kernel.its` | kernel FIT 描述（lzma + jax-v10.dtb） |
| `pwn/owimg/jax-web-v15.img` | 当前标准固件，md5 `4b1ed895ed86fd6842daffd826ed0b11` |

**改 WiFi 密码/SSID 的正确做法**：改 `preset/etc/config/wireless`，注意每个 `wifi-device`
必须保留 `option path`（见 §10.4），然后跑 §11.1 的命令。

## 11.3 现网已同步

已通过 SSH 在运行中的设备上把 SSID 改成 `OpenWRT`/`OpenWRT-5G`、`encryption none`，
`uci commit wireless` 持久化，两个 radio 均 `up: true`。**下一步可在 Web 恢复页刷 v15
使刷机介质与现网一致**（可选；现网已是目标配置）。
