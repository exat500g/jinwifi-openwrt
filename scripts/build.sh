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
#    unsquashfs mksquashfs mkimage dumpimage dtc xz python3 openssl tar xxd md5sum
#    Debian/Ubuntu: sudo apt install squashfs-tools u-boot-tools device-tree-compiler \
#                                 xz-utils xxd coreutils
#    Also run as root (or with sudo): the rootfs contains /dev/console and squashfs
#    can only recreate that character device with CAP_MKNOD.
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

for t in unsquashfs mksquashfs mkimage dumpimage dtc xz python3 openssl tar xxd md5sum; do
  command -v "$t" >/dev/null || die "missing tool: $t (see header for the apt line)"
done

# unsquashfs must recreate /dev/console as a character node and mksquashfs must
# see it as a char node when packing. Both need CAP_MKNOD, i.e. root. Without it,
# unsquashfs only prints a one-line "could not create character device" warning
# and the build dies later with no useful message, so fail fast here.
[ "$(id -u)" -eq 0 ] \
  || die "must run as root (try: sudo bash $0); the rootfs needs /dev/console recreated"

# mksquashfs must see /dev/console as a char node, which it can only do on a
# native Linux FS (not DrvFs/FUSE/network). Catch a wrong WORK path up front
# instead of failing later inside mksquashfs with a confusing create_inode error.
mkdir -p "$WORK"
WORK_FSTYPE=$(stat -f -c %T "$WORK")
case "$WORK_FSTYPE" in
  ext2/ext3|ext4|xfs|btrfs|tmpfs|overlayfs|f2fs|zfs) ;;
  *) die "WORK=$WORK is on '$WORK_FSTYPE' (DrvFs/FUSE/network?). Set WORK to a native Linux path, e.g. WORK=/tmp/jax3000c-build" ;;
esac

cd "$WORK"

# ---------------------------------------------------------------- 1. download
# ITB_FILE is the image actually read, ITB_SRC is what error messages should
# name: the file the user handed us (OWRT_ITB) or the URL we downloaded from.
# OWRT_ITB is used in place, never copied over the cached download, so handing
# the script a bad local file cannot poison the cache for later runs.
if [ -n "${OWRT_ITB:-}" ]; then
  [ -f "$OWRT_ITB" ] || die "OWRT_ITB not found: $OWRT_ITB"
  ITB_FILE="$OWRT_ITB"
  ITB_SRC="$OWRT_ITB"
  echo "== using local image: $OWRT_ITB =="
elif [ -f "$OWRT_BASE" ]; then
  ITB_FILE="$OWRT_BASE"
  ITB_SRC="$OWRT_BASE (cached)"
  echo "== reusing cached $OWRT_BASE =="
else
  echo "== downloading $OWRT_BASE =="
  ITB_SRC="$OWRT_URL"
  if command -v curl >/dev/null; then
    curl -fL --retry 3 -o "$OWRT_BASE.tmp" "$OWRT_URL" \
      && mv -f "$OWRT_BASE.tmp" "$OWRT_BASE" \
      || { rm -f "$OWRT_BASE.tmp"; die "download failed: $OWRT_URL"; }
  else
    wget -O "$OWRT_BASE.tmp" "$OWRT_URL" \
      && mv -f "$OWRT_BASE.tmp" "$OWRT_BASE" \
      || { rm -f "$OWRT_BASE.tmp"; die "download failed: $OWRT_URL"; }
  fi
  ITB_FILE="$OWRT_BASE"
fi
echo "   $(sha256sum "$ITB_FILE")"

# ------------------------------------------------------- 2. split the ITB
# The mediatek_mt7981-rfb sysupgrade.itb contains, as sub-images:
#   part 0 .. n-1 : kernel (gzip)            <- '1f8b08'
#   next          : flat_dt / dt overlays     <- 'd00dfeed'  (NOT kernels!)
#   last          : squashfs rootfs           <- 'hsqs'
# DTB and FIT share the same magic, so select the kernel by gzip magic, and the
# rootfs by squashfs magic; ignore all d00dfeed parts.
echo "== extracting sub-images =="
# Validate up front that the input is a FIT at all: dumpimage failing on every
# part used to be swallowed by `|| true`, so a truncated/HTML download surfaced
# later as the misleading "no gzip kernel sub-image found".
[ "$(head -c4 "$ITB_FILE" | xxd -p)" = "d00dfeed" ] \
  || die "$ITB_SRC is not a FIT image (magic $(head -c4 "$ITB_FILE" | xxd -p)); wrong file or broken download"
dumpimage -l "$ITB_FILE" > /dev/null 2>&1 \
  || die "dumpimage cannot parse $ITB_SRC; wrong file or broken download"

rm -f part_*.bin
for i in $(seq 0 15); do
  dumpimage -T flat_dt -p "$i" -o "part_$i.bin" "$ITB_FILE" >/dev/null 2>&1 || true
  [ -s "part_$i.bin" ] || { rm -f "part_$i.bin"; break; }
  printf '   part %2d: %9d bytes  %s\n' "$i" "$(stat -c%s "part_$i.bin")" \
         "$(head -c4 "part_$i.bin" | xxd -p)"
done

[ -n "$(ls part_*.bin 2>/dev/null)" ] || die "dumpimage extracted no sub-images from $ITB_SRC"

KERNEL_GZ=""
ROOTFS=""
for f in $(ls part_*.bin 2>/dev/null | sort -V); do
  magic=$(head -c4 "$f" | xxd -p)
  case "$magic" in
    1f8b08*)  [ -z "$KERNEL_GZ" ] && KERNEL_GZ="$f" ;;
    68737173) [ -z "$ROOTFS" ] && ROOTFS="$f" ;;
  esac
done
[ -n "$KERNEL_GZ" ] || die "no gzip kernel sub-image in $ITB_SRC (expected squashfs-sysupgrade.itb, not initramfs)"
[ -n "$ROOTFS" ] || die "no squashfs rootfs sub-image in $ITB_SRC (expected squashfs-sysupgrade.itb, not initramfs)"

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

# Reproducible output: squashfs records a filesystem creation time and tar
# records member mtimes, so two builds a minute apart used to produce different
# bytes (and a different md5) from identical inputs. mksquashfs, mkimage and tar
# all read SOURCE_DATE_EPOCH from the environment, so exporting it pins every
# timestamp and a published md5 stays checkable. (mksquashfs refuses to accept
# both the env var and -mkfs-time, so the env var is the only mechanism used.)
REPRO_ENV=()
if [ -n "${SOURCE_DATE_EPOCH:-}" ]; then
  case "$SOURCE_DATE_EPOCH" in
    ''|*[!0-9]*) die "SOURCE_DATE_EPOCH must be a non-negative integer, got '$SOURCE_DATE_EPOCH'" ;;
  esac
  REPRO_ENV=(env "SOURCE_DATE_EPOCH=$SOURCE_DATE_EPOCH" "TZ=UTC")
fi

"${REPRO_ENV[@]}" mksquashfs rootfs_tree rootfs.bin -noappend -comp xz -b 262144 \
    -all-root -no-xattrs -no-fragments -quiet > /dev/null
python3 - <<'PY'
d = open('rootfs.bin', 'rb').read()
open('rootfs.bin', 'wb').write(d + b'\xff' * ((-len(d)) % 4096))
PY
# Sanity-check what mksquashfs actually produced: a rootfs that lost /dev/console
# (mknod denied) or lost the preset files would only fail after flashing.
[ -c rootfs_tree/dev/console ] \
  || die "rootfs_tree/dev/console is not a character device (mknod denied: run as root or use a native Linux WORK path)"
[ -f rootfs_tree/etc/config/wireless ] || die "preset/etc/config/wireless was not applied"
grep -q "^root::" rootfs_tree/etc/shadow || die "root password was not cleared in /etc/shadow"
[ "$(head -c4 rootfs.bin)" = "hsqs" ] || die "rootfs.bin is not a squashfs image"
echo "   rootfs: $(stat -c%s rootfs.bin) bytes"

# ------------------------------------------------------------- 5. kernel FIT
echo "== packing kernel FIT =="
cp "$ROOT/scripts/kernel.its" kernel.its
"${REPRO_ENV[@]}" mkimage -f kernel.its kernel.itb > /dev/null
dumpimage -l kernel.itb | grep -E 'Image|Compression|Load|Default'

# Verify the FIT really carries an LZMA ARM64 kernel + a DTB. The U-Boot only
# boots this pairing; a silent fallback to gzip here means a recovery-page boot
# loop after flashing.
dumpimage -l kernel.itb | grep -q 'Compression:  lzma compressed' \
  || die "kernel.itb: kernel sub-image is not LZMA (gzip will not boot)"
dumpimage -l kernel.itb | grep -q 'Type:         Flat Device Tree' \
  || die "kernel.itb: no device tree sub-image"
[ "$(head -c4 kernel_lzma.bin | xxd -p)" = "6d000080" ] \
  || die "kernel_lzma.bin: unexpected LZMA header ($(head -c4 kernel_lzma.bin | xxd -p))"

# ------------------------------------------------------------ 6. sysupgrade TAR
echo "== packing TAR =="
D="sysupgrade-mt7981-spim-nand-2500wan-gmac2"
rm -rf tar && mkdir -p "tar/$D"
echo "BOARD=mt7981-spim-nand-2500wan-gmac2" > "tar/$D/CONTROL"
cp kernel.itb "tar/$D/kernel"
cp rootfs.bin "tar/$D/root"
# --mtime pins member mtimes; without it the tar (and thus the image) changes
# every minute even for identical content.
TAR_MTIME=()
[ -n "${SOURCE_DATE_EPOCH:-}" ] && TAR_MTIME=(--mtime "@$SOURCE_DATE_EPOCH")
"${REPRO_ENV[@]}" tar --format=ustar -C tar --owner=0 --group=0 "${TAR_MTIME[@]}" \
    -cf sysupgrade.tar "$D"
echo "   tar: $(stat -c%s sysupgrade.tar) bytes"

# The vendor untar matches members by basename and rejects a bad header checksum.
[ "$(dd if=sysupgrade.tar bs=1 skip=257 count=5 2>/dev/null)" = "ustar" ] \
  || die "sysupgrade.tar is not ustar format"
for m in kernel root CONTROL; do
  tar -tf sysupgrade.tar | grep -qx "$D/$m" || die "sysupgrade.tar is missing $D/$m"
done
[ "$(tar -xOf sysupgrade.tar "$D/kernel" | head -c4 | xxd -p)" = "d00dfeed" ] \
  || die "tar member kernel is not a FIT image"
[ "$(tar -xOf sysupgrade.tar "$D/root" | head -c4)" = "hsqs" ] \
  || die "tar member root is not a squashfs image"

# ------------------------------------------------------- 7. AES container
echo "== AES container =="
python3 "$ROOT/scripts/make_container.py" sysupgrade.tar "$OUT"

echo
echo "================ DONE ================"
[ -s "$OUT" ] || die "output image was not written: $OUT"
SIZE=$(stat -c%s "$OUT")
[ "$SIZE" -gt 9000000 ] || die "output image is suspiciously small: $SIZE bytes"
echo "image : $OUT"
echo "size  : $SIZE bytes"
echo "md5   : $(md5sum "$OUT" | cut -d' ' -f1)"
echo "Upload it at http://192.168.1.1/ on the stock recovery page."
