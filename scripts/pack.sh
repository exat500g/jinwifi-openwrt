#!/bin/bash
# ============================================================================
#  pack.sh - 把 sysupgrade TAR 封装成原厂恢复页可接受的 AES 加密镜像
#  纯 shell + openssl 实现，等价于 scripts/make_container.py
#  格式规范见 docs/IMAGE_FORMAT.md
#
#  用法: bash scripts/pack.sh <sysupgrade.tar> <out.img>
# ============================================================================
set -euo pipefail

[ $# -ge 2 ] || { echo "usage: $0 <sysupgrade.tar> <out.img>" >&2; exit 2; }
TAR="$1"; OUT="$2"
[ -f "$TAR" ] || { echo "ERROR: tar not found: $TAR" >&2; exit 1; }

for t in openssl md5sum xxd dd stat python3 head; do
  command -v "$t" >/dev/null || { echo "ERROR: missing tool: $t" >&2; exit 1; }
done

# The vendor U-Boot untars the payload itself: it matches members by basename
# (kernel / root) and validates the tar header checksum. Catch a wrong input here
# instead of letting it fail as UPDATE FAILED on the device.
[ "$(dd if="$TAR" bs=1 skip=257 count=5 2>/dev/null)" = "ustar" ] \
  || { echo "ERROR: $TAR is not a ustar archive" >&2; exit 1; }
for m in kernel root; do
  tar -tf "$TAR" 2>/dev/null | grep -qE "/$m\$" \
    || { echo "ERROR: $TAR has no sysupgrade-*/$m member" >&2; exit 1; }
done

KEY_HEX=$(printf '%s' '*jin--firwmware*' | xxd -p | tr -d '\n')
IV_HEX=00000000000000000000000000000000

TAR_SZ=$(stat -c%s "$TAR")
PACK_SIZE=$(( 24 + TAR_SZ ))

# little-endian u32 helper: le32 <value>  -> 4 raw bytes on stdout
le32() {
  local v=$1
  printf "$(printf '\\x%02x\\x%02x\\x%02x\\x%02x' \
    $(( v        & 0xff)) $(((v >>  8) & 0xff)) \
    $(((v >> 16) & 0xff)) $(((v >> 24) & 0xff)))"
}

WORKD=$(mktemp -d)
trap 'rm -rf "$WORKD"' EXIT
BODY="$WORKD/body.bin"

# plaintext[0x10:] : head_size | product | model | pack_size | num_parts | part entry | tar
{
  le32 60
  printf 'mt7981'; head -c 10 /dev/zero
  printf 'jin';    head -c 13 /dev/zero
  le32 "$PACK_SIZE"
  le32 1
  le32 24
  printf 'firmware'; head -c 8 /dev/zero
  le32 "$TAR_SZ"
  cat "$TAR"
} > "$BODY"

# MD5 over the whole body
MD5_HEX=$(md5sum "$BODY" | cut -d' ' -f1)
MD5_BIN="$WORKD/md5.bin"
printf "$(echo "$MD5_HEX" | sed 's/../\\x&/g')" > "$MD5_BIN"

PLAIN="$WORKD/plain.bin"
cat "$MD5_BIN" "$BODY" > "$PLAIN"

# zero-pad to 16
SZ=$(stat -c%s "$PLAIN")
PAD=$(( (16 - SZ % 16) % 16 ))
if [ "$PAD" -gt 0 ]; then head -c "$PAD" /dev/zero >> "$PLAIN"; fi

openssl enc -aes-128-cbc -K "$KEY_HEX" -iv "$IV_HEX" -nopad -in "$PLAIN" -out "$OUT"

# ---- self-check ----
DEC="$WORKD/dec.bin"
openssl enc -d -aes-128-cbc -K "$KEY_HEX" -iv "$IV_HEX" -nopad -in "$OUT" -out "$DEC"

python3 - "$DEC" "$TAR" <<'PY'
import hashlib, struct, sys
d = open(sys.argv[1], 'rb').read()
tar = open(sys.argv[2], 'rb').read()
hs = struct.unpack_from('<I', d, 0x10)[0]
ps = struct.unpack_from('<I', d, 0x34)[0]
n = struct.unpack_from('<I', d, 0x38)[0]
assert hs == 60, 'head_size %d' % hs
assert d[0x14:0x24].rstrip(b'\x00') == b'mt7981', 'product'
assert d[0x24:0x34].rstrip(b'\x00') == b'jin', 'model'
assert hashlib.md5(d[0x10:hs + ps]).digest() == d[:16], 'md5'
assert n == 1, 'num_parts'
assert d[hs + 4:hs + 20].rstrip(b'\x00') == b'firmware', 'part name'
assert d[hs + 0x18:hs + ps] == tar, 'tar payload'
print('  header/part/tar all verified')
PY

echo "OK: $OUT"
echo "  size=$(stat -c%s "$OUT")  md5=$(md5sum "$OUT" | cut -d' ' -f1)"
echo "SELF-CHECK PASSED"
