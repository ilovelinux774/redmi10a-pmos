#!/usr/bin/env bash
# Pack the debug boot image using the *stock* ramdisk and DTB.
#
# Use this variant when the stock dtbo partition is left in place: LK applies
# the stock dtbo to the stock DTB and is satisfied. Linux still gets the
# mainline DTB, because uniLoader ignores the DTB handed to it by LK and boots
# the DTB embedded in its own image.
#
# Usage:
#   ./tools/make-bootimg-stock.sh <stock-boot.img> [out.img]
#
# Where do I get a stock boot.img?
#   * from a MIUI fastboot ROM for M2006C3LG (extract images/.../boot.img), or
#   * from the device:  adb shell su -c "dd if=/dev/block/by-name/boot of=/sdcard/stock-boot.img"
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="${OUT:-$HERE/../out}"

STOCK="${1:-$OUT/stock-boot.img}"
TARGET="${2:-$OUT/boot-debug-stock.img}"
KERNEL_IMG="${KERNEL_IMG:-$OUT/uniLoader.gz}"

[ -f "$STOCK" ]   || { echo "ERROR: stock boot.img not found: $STOCK" >&2; exit 1; }
[ -f "$KERNEL_IMG" ] || { echo "ERROR: uniLoader.gz not found: $KERNEL_IMG" >&2; exit 1; }
mkdir -p "$(dirname "$TARGET")"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "[stock] unpacking $STOCK"
python3 "$HERE/bootimg.py" unpack --bootimg "$STOCK" --outdir "$TMP" --dtb-out "$TMP/stock-dtb.bin" >/dev/null

STOCK_RAMDISK="$TMP/ramdisk"
STOCK_DTB="$TMP/stock-dtb.bin.0.dtb"
[ -s "$STOCK_RAMDISK" ] || { echo "ERROR: stock boot.img has no ramdisk" >&2; exit 1; }
[ -s "$STOCK_DTB" ] || { echo "ERROR: stock dtb table has no entry" >&2; exit 1; }

echo "[stock] ramdisk: $(stat -c%s "$STOCK_RAMDISK") bytes, dtb: $(stat -c%s "$STOCK_DTB") bytes"

CMDLINE="${CMDLINE:-bootopt=64S3,32N2,64N2 buildvariant=user earlycon=mtk8250,0x11002000 console=ttyS0,921600n1 console=tty0 clk_ignore_unused ignore_loglevel panic=10 oops=panic}"

python3 "$HERE/bootimg.py" pack \
	--kernel "$KERNEL_IMG" \
	--ramdisk "$STOCK_RAMDISK" \
	--dtb "$STOCK_DTB" \
	--out "$TARGET" \
	--base 0x40078000 \
	--kernel-offset 0x00008000 \
	--ramdisk-offset 0x11a88000 \
	--second-offset 0x00e88000 \
	--tags-offset 0x07808000 \
	--dtb-offset 0x07808000 \
	--page-size 2048 \
	--os-version 10.0.0 \
	--os-patch-level 2022-02 \
	--cmdline "$CMDLINE"

echo
echo "Wrote $TARGET"
ls -l "$TARGET"
