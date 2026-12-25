#!/usr/bin/env bash
# Pack the debug boot image.
#
#   kernel  : uniLoader.gz  (embeds the mainline Image + mainline DTB + initramfs)
#   ramdisk : our debug initramfs (also embedded in uniLoader; LK just wants one)
#   dtb     : dt_table(mainline DTB)
#
# Offsets are the Redmi 10A / blossom values used by the Nura and mobile-config
# recipes (header v2, 2048-byte pages).
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="${OUT:-$HERE/../out}"

KERNEL_IMG="${1:-$OUT/uniLoader.gz}"
RAMDISK="${2:-$OUT/initramfs.cpio.gz}"
DTB="${3:-$OUT/mt6762g-xiaomi-dandelion.dtb}"
TARGET="${4:-$OUT/boot-debug.img}"

CMDLINE="${CMDLINE:-bootopt=64S3,32N2,64N2 buildvariant=user earlycon=mtk8250,0x11002000 console=ttyS0,921600n1 console=tty0 clk_ignore_unused regulator_ignore_unused pd_ignore_unused ignore_loglevel panic=10 oops=panic}"

for f in "$KERNEL_IMG" "$RAMDISK" "$DTB"; do
	[ -f "$f" ] || { echo "ERROR: missing input: $f" >&2; exit 1; }
done
mkdir -p "$(dirname "$TARGET")"

python3 "$HERE/bootimg.py" pack \
	--kernel "$KERNEL_IMG" \
	--ramdisk "$RAMDISK" \
	--dtb "$DTB" \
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
