#!/usr/bin/env bash
# Build the debug initramfs (gzip-compressed cpio, newc format).
#
# The busybox inside must be *static aarch64*: it is the phone's kernel that
# executes it. A host-arch busybox (e.g. Debian/Ubuntu's busybox-static on an
# x86_64 CI runner) cannot be exec'd by the kernel -> ENOEXEC ->
# "Kernel panic - No working init found" -- which is exactly what killed the
# first round of images.
#
# Default: download Debian's prebuilt busybox-static (arm64, static) from
# deb.debian.org, plus the amd64 build of the same version purely to run
# --list natively for the applet symlinks. Override with an existing aarch64
# binary:  BUSYBOX=/path/to/busybox ./tools/build-initramfs.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$HERE/initramfs"
OUT="${1:-$HERE/../out}"
BUSYBOX="${BUSYBOX:-}"
BB_POOL="${BB_POOL:-https://deb.debian.org/debian/pool/main/b/busybox}"

mkdir -p "$OUT"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

command -v curl >/dev/null 2>&1 || { echo "ERROR: curl not found" >&2; exit 1; }

if [ -n "$BUSYBOX" ]; then
	[ -x "$BUSYBOX" ] || { echo "ERROR: BUSYBOX=$BUSYBOX is not executable" >&2; exit 1; }
	mkdir -p "$STAGE/bin"
	cp "$BUSYBOX" "$STAGE/bin/busybox"
else
	echo "[initramfs] fetching prebuilt static busybox from Debian pool"
	latest_deb() { # $1 = architecture
		curl -fsL --retry 3 "$BB_POOL/" \
			| grep -oE "busybox-static_[^\"]*_$1\.deb" \
			| sort -uV | tail -n1
	}

	ARM64_DEB="$(latest_deb arm64)"
	AMD64_DEB="$(latest_deb amd64)"
	[ -n "$ARM64_DEB" ] || { echo "ERROR: no busybox-static arm64 .deb found in $BB_POOL" >&2; exit 1; }
	[ -n "$AMD64_DEB" ] || { echo "ERROR: no busybox-static amd64 .deb found in $BB_POOL" >&2; exit 1; }
	echo "[initramfs] arm64: $ARM64_DEB"
	echo "[initramfs] amd64 (for --list only): $AMD64_DEB"

	fetch_deb() { # $1 = filename
		[ -f "$OUT/$1" ] || curl -fL --retry 3 -o "$OUT/$1" "$BB_POOL/$1"
		command -v dpkg-deb >/dev/null 2>&1 || {
			echo "ERROR: dpkg-deb not found" >&2
			exit 1
		}
		rm -rf "$OUT/bb-$1.d"
		dpkg-deb -x "$OUT/$1" "$OUT/bb-$1.d"
	}
	fetch_deb "$ARM64_DEB"
	fetch_deb "$AMD64_DEB"

	# Older Debian ships /bin/busybox, trixie+ (usrmerge) ships /usr/bin/busybox.
	find_extracted_busybox() { # $1 = extraction dir
		for cand in "$1/bin/busybox" "$1/usr/bin/busybox"; do
			[ -f "$cand" ] && { printf '%s\n' "$cand"; return 0; }
		done
		return 1
	}

	ARM64_BIN="$(find_extracted_busybox "$OUT/bb-$ARM64_DEB.d")" \
		|| { echo "ERROR: no busybox binary inside $ARM64_DEB" >&2; exit 1; }
	HOSTBB="$(find_extracted_busybox "$OUT/bb-$AMD64_DEB.d")" \
		|| { echo "ERROR: no busybox binary inside $AMD64_DEB" >&2; exit 1; }

	mkdir -p "$STAGE/bin"
	cp "$ARM64_BIN" "$STAGE/bin/busybox"
	# Same upstream version, built for the host: runs natively, so we can ask
	# it for its applet list (the arm64 binary cannot run on x86_64).
	[ -x "$HOSTBB" ] || chmod 0755 "$HOSTBB"
	"$HOSTBB" --list > "$OUT/busybox-applets.txt"
fi

# ---------------------------------------------------------------------------
# Sanity check: the kernel must be able to exec this binary. EM_AARCH64=183.
# ---------------------------------------------------------------------------
BB="$STAGE/bin/busybox"
[ -f "$BB" ] || { echo "ERROR: busybox missing from staging tree" >&2; exit 1; }
python3 - "$BB" <<'PY'
import struct, sys
with open(sys.argv[1], "rb") as fh:
    hdr = fh.read(20)
if len(hdr) < 20 or hdr[:4] != b"\x7fELF":
    sys.exit("ERROR: busybox is not an ELF file")
bits, machine = hdr[4], struct.unpack_from("<H", hdr, 18)[0]
if bits != 2 or machine != 183:
    sys.exit(f"ERROR: busybox is ELF class {bits}, machine {machine}; need "
             "64-bit aarch64 (EM_AARCH64). A host-arch busybox makes the "
             "kernel panic with ENOEXEC 'No working init found'.")
print("[initramfs] busybox ELF check: 64-bit aarch64 OK")
PY

chmod 0755 "$BB"

for d in proc sys dev tmp run root etc var/log var/lib/misc; do
	mkdir -p "$STAGE/$d"
done

# One symlink per applet; everything lives in /bin and PATH covers it.
echo "[initramfs] linking applets..."
if [ -s "$OUT/busybox-applets.txt" ]; then
	APPLET_LIST="$OUT/busybox-applets.txt"
else
	# BUSYBOX override path: try running it natively (aarch64 host).
	"$BB" --list > "$OUT/busybox-applets.txt" 2>/dev/null || {
		echo "ERROR: cannot list applets (foreign-arch binary and no cached" >&2
		echo "       busybox-applets.txt). Run this once on any x86_64 host or" >&2
		echo "       install qemu-user-static and retry." >&2
		exit 1
	}
	APPLET_LIST="$OUT/busybox-applets.txt"
fi
while IFS= read -r applet; do
	[ -n "$applet" ] || continue
	[ -e "$STAGE/bin/$applet" ] && continue
	ln -sf /bin/busybox "$STAGE/bin/$applet"
done < "$APPLET_LIST"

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
command -v cpio >/dev/null 2>&1 || { echo "ERROR: cpio not found" >&2; exit 1; }
( cd "$STAGE" && find . -print0 | cpio --null -o -H newc --owner 0:0 2>/dev/null ) \
	| gzip -9 > "$OUT/initramfs.cpio.gz"

ls -l "$OUT/initramfs.cpio.gz"
echo "[initramfs] top-level contents:"
( cd "$STAGE" && find . -maxdepth 2 | sort | head -30 )
