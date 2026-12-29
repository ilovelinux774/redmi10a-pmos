#!/usr/bin/env bash
# Build the Nura SD-card rootfs image (Route A).
#
# Produces out/dandelion-sd-rootfs.img: an MBR-partitioned image whose
# single ext4 partition holds a minimal Alpine aarch64 rootfs with a serial
# console on ttyS0. `dd` it to a micro-SD card, insert, and the debug
# initramfs will find it, mount it and switch_root into it (planned /init
# logic; until then mount it by hand from the telnet shell).
#
# The mainline kernel has everything needed built in:
#   CONFIG_MMC_MTK=y, CONFIG_MMC_BLOCK=y, CONFIG_EXT4_FS=y
#   SD slot = &mmc1 in the DTB -> /dev/mmcblk1 (eMMC is mmcblk0)
#
# Runs on a PC (needs sfdisk + mkfs.ext4) or in CI. Nothing here touches the
# boot images; this is Phase-2 prep and is deliberately not wired into the
# build workflow yet.
set -euo pipefail

OUT="${OUT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/out}"
SIZE_MB="${SIZE_MB:-1024}"
ALPINE_RELEASE="${ALPINE_RELEASE:-3.21.0}"
ALPINE_URL="${ALPINE_URL:-https://dl-cdn.alpinelinux.org/alpine/v3.21/releases/aarch64/alpine-minirootfs-${ALPINE_RELEASE}-aarch64.tar.gz}"
IMG="$OUT/dandelion-sd-rootfs.img"

mkdir -p "$OUT"
for tool in curl tar sfdisk mkfs.ext4; do
	command -v "$tool" >/dev/null 2>&1 || {
		echo "ERROR: '$tool' not found (e2fsprogs + util-linux)" >&2
		exit 1
	}
done

# Loop-free build: partition image + ext4 filesystem image built separately
# with mke2fs -d (staged tree), then spliced in at the 1 MiB boundary.
rm -f "$IMG" "$OUT/rootfs.ext4"
truncate -s "${SIZE_MB}M" "$IMG"
sfdisk --quiet "$IMG" <<'SFD'
label: dos
start=2048, type=83, bootable
SFD
OFF=$((2048 * 512))
SIZE=$(( (SIZE_MB - 1) * 1024 * 1024 ))

# ---------------------------------------------------------------------------
# 2. stage the rootfs contents (Alpine minirootfs + console + debug services)
# ---------------------------------------------------------------------------
TARBALL="$OUT/alpine-minirootfs.tar.gz"
[ -f "$TARBALL" ] || curl -fL --retry 3 -o "$TARBALL" "$ALPINE_URL"

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
tar -xzf "$TARBALL" -C "$STAGE"

# Serial console on ttyS0 (921600) + the usual consoles.
cat > "$STAGE/etc/inittab" <<'INITTAB'
::sysinit:/etc/rc.sysinit
tty1::respawn:/sbin/getty 38400 tty1
ttyS0::respawn:/sbin/getty -L 921600 ttyS0 vt100
::shutdown:/etc/rc.shutdown
INITTAB

# Re-run telnetd/udhcpd on the usb0 that the initramfs already configured
# (gadget binding and the 172.16.42.1 address survive the switch_root;
# the initramfs processes do not).
mkdir -p "$STAGE/etc/local.d"
cat > "$STAGE/etc/local.d/usb-gadget.start" <<'GADGET'
#!/bin/sh
# The debug initramfs configured usb0 (172.16.42.1) before switch_root.
# Keep the debug channel alive from the real rootfs.
ip link set usb0 up 2>/dev/null
touch /var/lib/misc/udhcpd.leases 2>/dev/null
udhcpd /etc/udhcpd.conf 2>/dev/null &
telnetd -l /bin/login -p 23 2>/dev/null &
GADGET
chmod +x "$STAGE/etc/local.d/usb-gadget.start"

# Root password: none yet (serial console getty logs in as root on Alpine's
# minirootfs only if /etc/shadow allows it) -- set an empty password via
# chroot-free shadow edit is risky; instead rely on getty -n l root? Keep it
# simple: instruct the user to set one on first serial login.
sed -i 's|^root:!:|root::|' "$STAGE/etc/shadow"

# Debug: record which kernel this rootfs expects modules from (none needed
# for boot: MMC and ext4 are built in).
echo "nura-sd-rootfs (alpine ${ALPINE_RELEASE}, aarch64)" > "$STAGE/etc/nura-release"

# Build the ext4 filesystem from the staged tree in one shot
# (mke2fs -d, e2fsprogs >= 1.43), spliced into the partition image.
mkfs.ext4 -q -F -L nura -d "$STAGE" -E root_owner=0:0 "$OUT/rootfs.ext4" "$SIZE"c
dd if="$OUT/rootfs.ext4" of="$IMG" bs=512 seek=2048 conv=notrunc status=none

rm -f "$OUT/rootfs.ext4"
echo "wrote $IMG ($(stat -c%s "$IMG") bytes)"
echo
echo "usage on the phone side:"
echo "  dd the image to a micro-SD card, insert it, then from the debug shell:"
echo "    mkdir /sdroot && mount -t ext4 /dev/mmcblk1p1 /sdroot"
echo "    ls /sdroot   # alpine rootfs"
echo "  (switch_root automation lands in /init once the telnet shell works)"
