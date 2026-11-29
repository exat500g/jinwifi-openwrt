#!/bin/bash
# ============================================================================
#  JIN-JAX3000C (MT7981B) -> OpenWrt 24.10.3  web-failsafe image builder
# ============================================================================
#
#  Produces an AES-encrypted container that the stock U-Boot recovery page
#  (http://192.168.1.1/) accepts. See AGENTS.md for the flashing procedure.
#
#  Inputs (all from official OpenWrt, nothing device-specific):
#    OpenWrt 24.10.3 mediatek/filogic mediatek_mt7981-rfb squashfs sysupgrade image
#
#  Output:
#    jax3000c-openwrt.img   <- upload this on the recovery page
#
#  Preset baked in (edit preset/ to change):
#    WiFi  : OpenWRT (2.4G) / OpenWRT-5G (5G), OPEN (no password)
#    root  : empty password
#    LAN   : 192.168.1.1     WAN: eth1 dhcp
#
#  Requirements (Linux / WSL):
#    unsquashfs mksquashfs mkimage dtc xz python3 openssl tar
#    Debian/Ubuntu: sudo apt install squashfs-tools u-boot-tools device-tree-compiler xz-utils
#
#  Env vars:
#    OWRT_VER   OpenWrt release          (default 24.10.3)
#    OWRT_ITB   use a local sysupgrade .itb instead of downloading
#    WORK       build dir, MUST be a native Linux FS (default /tmp/jax3000c-build)
#    OUT        output image path        (default <repo>/jax3000c-openwrt.img)
# ============================================================================
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
OWRT_VER="${OWRT_VER:-24.10.3}"
OWRT_TARGET="mediatek/filogic"
OWRT_DEVICE="mediatek_mt7981-rfb"
OWRT_BASE="openwrt-${OWRT_VER}-${OWRT_TARGET//\//-}-${OWRT_DEVICE}-squashfs-sysupgrade.itb"
OWRT_URL="https://downloads.openwrt.org/releases/${OWRT_VER}/targets/${OWRT_TARGET}/${OWRT_BASE}"

WORK="${WORK:-/tmp/jax3000c-build}"
OUT="${OUT:-$ROOT/jax3000c-openwrt.img}"

# squashfs must be built on a native Linux FS: WSL/DrvFs and other network/
# FUSE mounts cannot create the /dev character nodes a root filesystem needs.
# Default WORK is therefore /tmp; override with WORK=... if you have another
# native path. The final image is copied to $OUT (which may be on any FS).

die() { echo "ERROR: $*" >&2; exit 1; }

for t in unsquashfs mksquashfs mkimage dtc xz python3 openssl tar; do
  command -v "$t" >/dev/null || die "missing tool: $t"
done

mkdir -p "$WORK"
cd "$WORK"

# ---------------------------------------------------------------- 1. download
if [ -n "${OWRT_ITB:-}" ]; then
  [ -f "$OWRT_ITB" ] || die "OWRT_ITB not found: $OWRT_ITB"
  cp -f "$OWRT_ITB" "$OWRT_BASE"
  echo "== using local image: $OWRT_ITB =="
elif [ ! -f "$OWRT_BASE" ]; then
  echo "== downloading $OWRT_BASE =="
  if command -v curl >/dev/null; then
    curl -fL --retry 3 -o "$OWRT_BASE" "$OWRT_URL"
  else
    wget -O "$OWRT_BASE" "$OWRT_URL"
  fi
fi
echo "   $(sha256sum "$OWRT_BASE")"

# ------------------------------------------------------- 2. split the ITB
# The mediatek_mt7981-rfb sysupgrade.itb contains, as sub-images:
#   part 0 .. n-1 : kernel (gzip)            <- '1f8b08'
#   next          : flat_dt / dt overlays     <- 'd00dfeed'  (NOT kernels!)
#   last          : squashfs rootfs           <- 'hsqs'
# DTB and FIT share the same magic, so select the kernel by gzip magic, and the
# rootfs by squashfs magic; ignore all d00dfeed parts.
echo "== extracting sub-images =="
rm -f part_*.bin
for i in $(seq 0 15); do
  dumpimage -T flat_dt -p "$i" -o "part_$i.bin" "$OWRT_BASE" >/dev/null 2>&1 || true
  [ -s "part_$i.bin" ] || { rm -f "part_$i.bin"; break; }
  printf '   part %2d: %9d bytes  %s\n' "$i" "$(stat -c%s "part_$i.bin")" \
         "$(head -c4 "part_$i.bin" | xxd -p)"
done

KERNEL_GZ=""
ROOTFS=""
for f in $(ls part_*.bin 2>/dev/null | sort -V); do
  magic=$(head -c4 "$f" | xxd -p)
  case "$magic" in
    1f8b08*)  [ -z "$KERNEL_GZ" ] && KERNEL_GZ="$f" ;;
    68737173) [ -z "$ROOTFS" ] && ROOTFS="$f" ;;
  esac
done
[ -n "$KERNEL_GZ" ] || die "no gzip kernel sub-image found in $OWRT_BASE"
[ -n "$ROOTFS" ] || die "no squashfs sub-image found in $OWRT_BASE"

echo "== kernel: $KERNEL_GZ   rootfs: $ROOTFS =="

# The kernel is gzip; this U-Boot's bootm cannot decompress gzip (prints
# "Unimplemented compression type %d"), so re-compress as LZMA with the exact
# parameters the verified vendor / RAM-boot streams use:
#   props 0x6d (lc=1 lp=2 pb=2), dict 8 MiB, real usize at offset 5.
python3 - "$KERNEL_GZ" vmlinux.bin <<'PY'
import sys, gzip
open(sys.argv[2], 'wb').write(gzip.open(sys.argv[1], 'rb').read())
PY
USIZE=$(stat -c%s vmlinux.bin)
[ "$(tail -c+57 vmlinux.bin | head -c4)" = "ARMd" ] || die "decompressed kernel is not an ARM64 Image"
echo "   ARM64 Image: $USIZE bytes"

xz --format=alone --lzma1=preset=9,lc=1,lp=2,pb=2,dict=8MiB -c vmlinux.bin > lzma_raw.bin
python3 - "$USIZE" <<'PY'
import struct, sys
d = bytearray(open('lzma_raw.bin', 'rb').read())
struct.pack_into('<Q', d, 5, int(sys.argv[1]))
open('kernel_lzma.bin', 'wb').write(d)
PY
echo "   lzma kernel: $(stat -c%s kernel_lzma.bin) bytes, hdr $(head -c8 kernel_lzma.bin | xxd -p)"

# ------------------------------------------------------------ 3. device tree
echo "== building device tree =="
dtc -I dts -O dtb -o jax3000c.dtb "$ROOT/dt/jax3000c.dts"
dtc -I dtb -O dts -q jax3000c.dtb > /dev/null   # validate

# --------------------------------------------------------- 4. rootfs+preset
echo "== rootfs + preset =="
rm -rf rootfs_tree
unsquashfs -d rootfs_tree "$ROOTFS" > /dev/null
python3 "$ROOT/scripts/apply_preset.py" rootfs_tree "$ROOT/preset"
mksquashfs rootfs_tree rootfs.bin -noappend -comp xz -b 262144 -all-root \
    -no-xattrs -no-fragments -quiet > /dev/null
python3 - <<'PY'
d = open('rootfs.bin', 'rb').read()
open('rootfs.bin', 'wb').write(d + b'\xff' * ((-len(d)) % 4096))
PY
echo "   rootfs: $(stat -c%s rootfs.bin) bytes"

# ------------------------------------------------------------- 5. kernel FIT
echo "== packing kernel FIT =="
cp "$ROOT/scripts/kernel.its" kernel.its
mkimage -f kernel.its kernel.itb > /dev/null
dumpimage -l kernel.itb | grep -E 'Image|Compression|Load|Default'

# ------------------------------------------------------------ 6. sysupgrade TAR
echo "== packing TAR =="
D="sysupgrade-mt7981-spim-nand-2500wan-gmac2"
rm -rf tar && mkdir -p "tar/$D"
echo "BOARD=mt7981-spim-nand-2500wan-gmac2" > "tar/$D/CONTROL"
cp kernel.itb "tar/$D/kernel"
cp rootfs.bin "tar/$D/root"
tar --format=ustar -C tar --owner=0 --group=0 -cf sysupgrade.tar "$D"
echo "   tar: $(stat -c%s sysupgrade.tar) bytes"

# ------------------------------------------------------- 7. AES container
echo "== AES container =="
python3 "$ROOT/scripts/make_container.py" sysupgrade.tar "$OUT"

echo
echo "================ DONE ================"
echo "image : $OUT"
echo "md5   : $(md5sum "$OUT" | cut -d' ' -f1)"
echo "Upload it at http://192.168.1.1/ on the stock recovery page."
