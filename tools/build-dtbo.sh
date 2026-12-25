#!/usr/bin/env bash
# Build the optional "minimal" dtbo.
#
# MediaTek's LK wants *a* dtbo it can apply. The stock overlay only applies to
# the stock DTB, so if you boot the self-contained image (mainline DTB) while
# the stock dtbo is still in the dtbo partition, the overlay step fails.
# This overlay is base-DTB agnostic and exists purely to satisfy that check.
#
# Usage:
#   fastboot flash dtbo out/dtbo.img      # keep a dtbo present
#   fastboot erase dtbo                   # or just remove it entirely
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
OUT="${OUT:-$REPO/out}"

command -v dtc >/dev/null 2>&1 || {
	echo "ERROR: dtc not found (apt-get install device-tree-compiler)" >&2
	exit 1
}

mkdir -p "$OUT"
dtc -O dtb -o "$OUT/minimal.dtbo" "$REPO/dts/minimal-dto.dts"
python3 "$HERE/bootimg.py" dttable --dtb "$OUT/minimal.dtbo" --out "$OUT/dtbo.img" --page-size 2048

ls -l "$OUT/minimal.dtbo" "$OUT/dtbo.img"
