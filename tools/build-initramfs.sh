#!/usr/bin/env bash
# Build the debug initramfs (gzip-compressed cpio, newc format).
#
# The busybox inside must be *static aarch64*: it is the phone's kernel that
# executes it. A host-arch busybox (e.g. Debian/Ubuntu's busybox-static on an
# x86_64 CI runner) cannot be exec'd by the kernel -> ENOEXEC ->
# "Kernel panic - No working init found" -- which is exactly what killed the
# first round of images.
#
# Default: build busybox 1.36.1 from source with gcc-aarch64-linux-gnu.
# Override with an existing aarch64 binary:  BUSYBOX=/path/to/busybox ./tools/build-initramfs.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$HERE/initramfs"
OUT="${1:-$HERE/../out}"
BUSYBOX="${BUSYBOX:-}"           # optional prebuilt aarch64 busybox
BB_VERSION="${BB_VERSION:-1_36_1}"
CROSS_COMPILE="${CROSS_COMPILE:-aarch64-linux-gnu-}"

mkdir -p "$OUT"

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

if [ -n "$BUSYBOX" ]; then
	[ -x "$BUSYBOX" ] || { echo "ERROR: BUSYBOX=$BUSYBOX is not executable" >&2; exit 1; }
	mkdir -p "$STAGE/bin"
	cp "$BUSYBOX" "$STAGE/bin/busybox"
else
	BB_SRC="$OUT/busybox-$BB_VERSION"
	if [ ! -x "$BB_SRC/busybox" ]; then
		for tool in curl tar make; do
			command -v "$tool" >/dev/null 2>&1 || { echo "ERROR: '$tool' not found" >&2; exit 1; }
		done
		echo "[initramfs] building static aarch64 busybox $BB_VERSION from source"
		TARBALL="$OUT/busybox-$BB_VERSION.tar.gz"
		if [ ! -f "$TARBALL" ]; then
			curl -fL --retry 3 -o "$TARBALL" \
				"https://codeload.github.com/mirror/busybox/tar.gz/refs/tags/$BB_VERSION"
		fi
		rm -rf "$BB_SRC"
		tar -xzf "$TARBALL" -C "$OUT"
		make -C "$BB_SRC" defconfig >/dev/null
		# static: there is no dynamic loader inside the initramfs
		sed -i 's|^# CONFIG_STATIC is not set$|CONFIG_STATIC=y|' "$BB_SRC/.config"
		make -C "$BB_SRC" -j"$(nproc)" CROSS_COMPILE="$CROSS_COMPILE"
	fi
	# "make install" lays out bin/busybox plus one symlink per applet using the
	# build-time applet table -- the binary itself never runs on the (possibly
	# foreign-arch) build host.
	make -C "$BB_SRC" CONFIG_PREFIX="$STAGE" install >/dev/null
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
	echo "ERROR: cpio not found (install cpio)" >&2
	exit 1
fi

ls -l "$OUT/initramfs.cpio.gz"
echo "[initramfs] top-level contents:"
( cd "$STAGE" && find . -maxdepth 2 | sort | head -30 )
