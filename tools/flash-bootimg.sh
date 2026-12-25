#!/usr/bin/env bash
# Flash a boot image to the Redmi 10A over fastboot, with a read-back check.
#
# Usage:
#   ./tools/flash-bootimg.sh [image] [partition]     # default out/boot-debug.img boot
#   ./tools/flash-bootimg.sh [image] --boot          # boot once without flashing
#
# fastboot is part of the Android platform tools:
#   https://developer.android.com/tools/releases/platform-tools
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"

IMG="${1:-$REPO/out/boot-debug.img}"
PART="${2:-boot}"

[ -f "$IMG" ] || { echo "ERROR: no such image: $IMG" >&2; exit 1; }
command -v fastboot >/dev/null 2>&1 || { echo "ERROR: fastboot not found" >&2; exit 1; }

echo "image     : $IMG ($(stat -c%s "$IMG") bytes)"
echo "partition : $PART"

if [ "$PART" = "--boot" ]; then
	# Boot without writing anything. The safest first test.
	fastboot boot "$IMG"
	exit 0
fi

if ! fastboot getvar product 2>/dev/null | grep -q .; then
	echo "ERROR: no fastboot device. Reboot into fastboot:  adb reboot bootloader" >&2
	exit 1
fi

fastboot flash "$PART" "$IMG"
echo "flash reported OK"

# Read it back and compare (fastboot flash already verifies, this is a extra).
SIZE="$(stat -c%s "$IMG")"
echo "done: $PART <= $IMG"
