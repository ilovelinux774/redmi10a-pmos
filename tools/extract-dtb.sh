#!/usr/bin/env bash
# Pull the DTB out of a header-v2 boot image.
#
# The Redmi 10A's LK applies whatever is in the dtbo partition to the DTB found
# in the boot image, so the outer DTB has to be one the device's dtbo can be
# applied to. A boot image that is known to boot on the device (a working
# custom ROM, for instance) is therefore a good source for that DTB.
#
# Usage:
#   ./tools/extract-dtb.sh <boot.img> [out.dtb]
#
# The DTB is written next to the input as <boot>.dtb unless a path is given.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

BOOT="${1:-}"
[ -n "$BOOT" ] || { echo "usage: $(basename "$0") <boot.img> [out.dtb]" >&2; exit 1; }
[ -f "$BOOT" ] || { echo "ERROR: no such file: $BOOT" >&2; exit 1; }

case "$BOOT" in
	*.img) DEFAULT_OUT="${BOOT%.img}.dtb" ;;
	*)     DEFAULT_OUT="$BOOT.dtb" ;;
esac
OUT="${2:-$DEFAULT_OUT}"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

python3 "$HERE/bootimg.py" unpack \
	--bootimg "$BOOT" --outdir "$TMP" --dtb-out "$TMP/dtb.bin" >/dev/null

# bootimg.py writes <dtb-out>.0.dtb for the first dt_table entry.
DTB="$TMP/dtb.bin.0.dtb"
if [ ! -s "$DTB" ]; then
	# No dt_table: the section may be a bare FDT.
	DTB="$TMP/dtb.bin"
	[ -s "$DTB" ] || { echo "ERROR: no DTB found in $BOOT" >&2; exit 1; }
fi

cp "$DTB" "$OUT"
echo "wrote $OUT ($(stat -c%s "$OUT") bytes)"
