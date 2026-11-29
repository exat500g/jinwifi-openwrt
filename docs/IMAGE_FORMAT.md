# 镜像格式规范（AES 加密容器）

原厂 U-Boot 恢复页（`http://192.168.1.1/`）只接受下面这种格式。**别的手工包装一定会
`UPDATE FAILED`**。本文件给出完整、可独立实现的规范；`scripts/make_container.py` 是参考实现，
`scripts/pack.sh` 是纯 shell（openssl）实现。

---

## 1. 总览

```
image = AES-128-CBC( plaintext, key, iv=0, zero-pad to 16 )
        │
        └── plaintext = header(60B) ‖ part_entry(24B) ‖ sysupgrade.tar
```

* 加密算法：**AES-128-CBC**，**无填充**（`nopad`，自己补零到 16 字节整数倍）
* 密钥（16 字节 ASCII，注意厂商把 firmware 拼错成 `firwmware`）：

  ```
  *jin--firwmware*
  ```

* IV：**16 字节全 0x00**

---

## 2. 明文结构

### 2.1 头部（`head_size = 60 = 0x3C` 字节）

| 偏移 | 长度 | 类型 | 值 / 含义 |
|---|---|---|---|
| `0x00` | 16 | bytes | **MD5**：覆盖 `plaintext[0x10 : head_size + pack_size]` |
| `0x10` | 4 | u32 **小端** | `head_size` = `60`（`0x3C`） |
| `0x14` | 16 | ASCII | `product`，必须 `"mt7981"` 后补 `\0` 到 16 字节 |
| `0x24` | 16 | ASCII | `model`，必须 `"jin"` 后补 `\0` 到 16 字节 |
| `0x34` | 4 | u32 小端 | `pack_size` = `24 + len(tar)` |
| `0x38` | 4 | u32 小端 | `num_parts` = `1` |
| `0x3C` | — | — | 头部结束，接 part 表 |

> MD5 的计算范围从 `0x10` 开始（**不含** MD5 字段自身），长度 `head_size + pack_size`，
> 即覆盖 header 其余部分 + 全部 part。

### 2.2 part 表（每个条目 24 字节）

| 偏移 | 长度 | 类型 | 值 |
|---|---|---|---|
| `+0x00` | 4 | u32 小端 | `part_head_size` = `24` |
| `+0x04` | 16 | ASCII | `part_name` = `"firmware"` 补 `\0` 到 16 字节 |
| `+0x14` | 4 | u32 小端 | `part_data_size` = TAR 长度 |

紧跟着就是 part 数据（TAR 字节）。当前只有 1 个 part。

### 2.3 TAR（标准 OpenWrt sysupgrade）

```
sysupgrade-mt7981-spim-nand-2500wan-gmac2/          ← 目录项(typeflag '5', size 0)
sysupgrade-mt7981-spim-nand-2500wan-gmac2/CONTROL   ← BOARD=mt7981-spim-nand-2500wan-gmac2
sysupgrade-mt7981-spim-nand-2500wan-gmac2/kernel    ← FIT (ITB)，内核须 LZMA
sysupgrade-mt7981-spim-nand-2500wan-gmac2/root      ← squashfs (hsqs)
```

要求：

* 必须是 `ustar` 格式；**tar 头 checksum 必须正确**（U-Boot 会验）
* 成员名必须以 `sysupgrade` 开头，且 basename 精确为 `kernel` / `root`
* 成员顺序不限
* `kernel` 必须是 FIT（`d00dfeed`），其中 kernel 子镜像 **LZMA 压缩**
* `root` 必须是 squashfs（`hsqs`）

---

## 3. 零填充

明文长度按 16 字节对齐（`pad = (-len) % 16`，用 `0x00` 填充），然后再加密。
解密方按 `(len + 15) >> 4` 个块解密，所以尾部多余字节会被忽略。

---

## 4. 纯 openssl 实现（无 Python）

假设已有 `header_body.bin`（即 `plaintext[0x10:]`，含 header 其余 44B + part 24B + tar）：

```bash
KEY_HEX=$(printf '%s' '*jin--firwmware*' | xxd -p | tr -d '\n')
IV_HEX=00000000000000000000000000000000

# 1) 计算 MD5（覆盖 header_body.bin 的全部内容）
MD5_HEX=$(md5sum header_body.bin | cut -d' ' -f1)

# 2) 拼明文 = MD5(16B) ‖ header_body
printf "$(echo $MD5_HEX | sed 's/../\\x&/g')" > plain.bin
cat header_body.bin >> plain.bin

# 3) 补零到 16 字节
SZ=$(stat -c%s plain.bin); PAD=$(( (16 - SZ % 16) % 16 ))
head -c $PAD /dev/zero >> plain.bin

# 4) AES-128-CBC 加密
openssl enc -aes-128-cbc -K "$KEY_HEX" -iv "$IV_HEX" -nopad -in plain.bin -out image.img
```

`header_body.bin` 的构造（用 printf + 小端整数）：

```bash
# head_size=60, product="mt7981", model="jin", pack_size, num_parts=1
PACK_SIZE=$(( 24 + $(stat -c%s sysupgrade.tar) ))
{ printf '\x3c\x00\x00\x00'                          # head_size = 60 LE
  printf 'mt7981'; head -c 10 /dev/zero             # product 16B
  printf 'jin';    head -c 13 /dev/zero             # model 16B
  printf "$(printf '\\x%02x\\x%02x\\x%02x\\x%02x' \
      $((PACK_SIZE & 0xff)) $(((PACK_SIZE>>8) & 0xff)) \
      $(((PACK_SIZE>>16) & 0xff)) $(((PACK_SIZE>>24) & 0xff)))"
  printf '\x01\x00\x00\x00'                          # num_parts = 1 LE
  printf '\x18\x00\x00\x00'                          # part_head_size = 24 LE
  printf 'firmware'; head -c 8 /dev/zero             # part_name 16B
  printf "$(printf '\\x%02x\\x%02x\\x%02x\\x%02x' \
      $(( (PACK_SIZE-24) & 0xff )) $(( ((PACK_SIZE-24)>>8) & 0xff )) \
      $(( ((PACK_SIZE-24)>>16) & 0xff )) $(( ((PACK_SIZE-24)>>24) & 0xff )))"
  cat sysupgrade.tar
} > header_body.bin
```

> 更省事：直接 `bash scripts/pack.sh sysupgrade.tar out.img`，它已处理好全部细节并自检。

---

## 5. 自检（必须通过才算成功）

解密回读，检查 4 项：

```bash
openssl enc -d -aes-128-cbc -K "$KEY_HEX" -iv "$IV_HEX" -nopad -in image.img -out dec.bin
python3 - <<'PY'
import struct, hashlib
d = open('dec.bin','rb').read()
hs = struct.unpack_from('<I', d, 0x10)[0]        # 必须是 60
ps = struct.unpack_from('<I', d, 0x34)[0]        # pack_size
n  = struct.unpack_from('<I', d, 0x38)[0]        # 必须是 1
assert d[0x14:0x24].rstrip(b'\0') == b'mt7981'
assert d[0x24:0x34].rstrip(b'\0') == b'jin'
assert hashlib.md5(d[0x10:hs+ps]).digest() == d[:16]
assert d[hs+4:hs+20].rstrip(b'\0') == b'firmware'
assert d[hs+0x18:hs+ps] == open('sysupgrade.tar','rb').read()
print('OK')
PY
```

`scripts/make_container.py` 在写出文件后会**自动跑一遍上面的检查**，打印 `SELF-CHECK PASSED`。

---

## 6. 与 build.sh 的关系

`scripts/build.sh` 的顺序：

```
官方 sysupgrade.itb
  └─ dumpimage 拆出 kernel(gzip) / rootfs(squashfs)
  └─ kernel 重压为 LZMA（该 U-Boot 不能解 gzip）
  └─ rootfs + preset → mksquashfs
  └─ 组成 FIT (kernel.its)
  └─ 打 sysupgrade TAR
  └─ make_container.py  ← 本文档描述的 AES 封装
```

只想换配置时无需重做前面步骤，可单独重跑最后一步：

```bash
python3 scripts/make_container.py sysupgrade.tar new.img
# 或
bash scripts/pack.sh sysupgrade.tar new.img
```
