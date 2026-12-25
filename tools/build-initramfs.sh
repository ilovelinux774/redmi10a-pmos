#!/usr/bin/env bash
# Build the debug initramfs (gzip-compressed cpio, newc format).
#
# Uses a static busybox. On Debian/Ubuntu:  apt-get install busybox-static
# The initramfs carries its own /init, so the kernel never tries /sbin/init.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$HERE/initramfs"
OUT="${1:-$HERE/../out}"
BUSYBOX="${BUSYBOX:-}"

mkdir -p "$OUT"

if [ -z "$BUSYBOX" ]; then
	for cand in /usr/bin/busybox.static /usr/bin/busybox /bin/busybox /usr/local/bin/busybox; do
		if [ -x "$cand" ]; then
			BUSYBOX="$cand"
			break
		fi
	done
fi
if [ -z "$BUSYBOX" ]; then
	echo "ERROR: static busybox not found. Install it with: apt-get install busybox-static" >&2
	exit 1
fi

echo "[initramfs] busybox: $BUSYBOX"
"$BUSYBOX" | head -n1

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

for d in bin sbin usr/bin usr/sbin etc proc sys dev tmp run root var/log var/lib/misc; do
	mkdir -p "$STAGE/$d"
done

cp "$BUSYBOX" "$STAGE/bin/busybox"
chmod 0755 "$STAGE/bin/busybox"

# One symlink per applet; everything lives in /bin and PATH covers it.
echo "[initramfs] linking applets..."
"$BUSYBOX" --list | while IFS= read -r applet; do
	[ -n "$applet" ] || continue
	[ -e "$STAGE/bin/$applet" ] && continue
	ln -sf /bin/busybox "$STAGE/bin/$applet"
done

install -m 0755 "$SRC/init"        "$STAGE/init"
install -m 0755 "$SRC/login.sh"    "$STAGE/bin/login.sh"
install -m 0644 "$SRC/udhcpd.conf" "$STAGE/etc/udhcpd.conf"
install -m 0644 "$SRC/profile"     "$STAGE/etc/profile"
install -m 0644 "$SRC/banner"      "$STAGE/etc/banner"

# Minimal identity files so tools that read them do not complain.
printf 'root:x:0:0:root:/root:/bin/sh\n' > "$STAGE/etc/passwd"
printf 'root:x:0:\n'                    > "$STAGE/etc/group"
printf 'dandelion\n'                    > "$STAGE/etc/hostname"

echo "[initramfs] packing..."
if command -v cpio >/dev/null 2>&1; then
	( cd "$STAGE" && find . -print0 | cpio --null -o -H newc --owner 0:0 2>/dev/null ) \
		| gzip -9 > "$OUT/initramfs.cpio.gz"
else
	# busybox cpio fallback (no --null / --owner support)
	BB_CPIO="$(command -v busybox || true)"
	[ -n "$BB_CPIO" ] || { echo "ERROR: neither cpio nor busybox found" >&2; exit 1; }
	( cd "$STAGE" && find . | "$BB_CPIO" cpio -o -H newc 2>/dev/null ) \
		| gzip -9 > "$OUT/initramfs.cpio.gz"
fi

ls -l "$OUT/initramfs.cpio.gz"
echo "[initramfs] contents (top level):"
( cd "$STAGE" && find . -maxdepth 2 | sort | head -40 )
