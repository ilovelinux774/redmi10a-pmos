#!/usr/bin/env bash
# Build uniLoader for the Xiaomi "blossom" family (Redmi 10A = dandelion).
#
# uniLoader is a secondary bootloader that:
#   * is flashed as the boot.img *kernel*,
#   * embeds the real (mainline) kernel, DTB and ramdisk,
#   * ignores the DTB that LK hands it and boots the embedded one,
#   * injects linux,initrd-start / linux,initrd-end into /chosen.
#
# That is what lets a mainline kernel boot behind MediaTek's LK, which would
# otherwise reject the boot image over dtbo / DTS requirements.
set -euo pipefail

UNILOADER_REPO="${UNILOADER_REPO:-https://github.com/ivoszbg/uniLoader}"
WORKDIR="${WORKDIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
# Pinned so our WDT-arming patch always applies deterministically.
# (PATCH_FILE needs WORKDIR -- define it first; with `set -u` an unset
# reference kills the script instantly, which is exactly what happened
# on the first attempt: "Build uniLoader" failed in <1 s.)
UNILOADER_COMMIT="${UNILOADER_COMMIT:-ebfce2a040b120ff16d232f30978816c8c9c1317}"
PATCH_FILE="$WORKDIR/uniloader/0001-uniloader-blossom-arm-wdt.patch"
OUT="${OUT:-$WORKDIR/out}"
UNILOADER_SRC="${UNILOADER_SRC:-$WORKDIR/uniLoader}"
JOBS="${JOBS:-$(nproc)}"

for tool in make gzip git; do
	command -v "$tool" >/dev/null 2>&1 || { echo "ERROR: '$tool' not found" >&2; exit 1; }
done
command -v aarch64-linux-gnu-gcc >/dev/null 2>&1 || {
	echo "ERROR: aarch64 cross compiler not found (apt-get install gcc-aarch64-linux-gnu)" >&2
	exit 1
}

for f in Image "${DTB_OVERRIDE:-$OUT/mt6762g-xiaomi-dandelion.dtb}" \
         "${RAMDISK_OVERRIDE:-$OUT/initramfs.cpio.gz}"; do
	[ -f "$f" ] || { echo "ERROR: missing build artifact $f" >&2; exit 1; }
done

echo "[uniloader] fetching $UNILOADER_REPO @ $UNILOADER_COMMIT"
if [ ! -d "$UNILOADER_SRC/.git" ]; then
	git clone --depth 1 "$UNILOADER_REPO" "$UNILOADER_SRC"
fi
git -C "$UNILOADER_SRC" fetch --depth 1 origin "$UNILOADER_COMMIT" >/dev/null 2>&1
git -C "$UNILOADER_SRC" checkout -q --detach FETCH_HEAD
ACTUAL="$(git -C "$UNILOADER_SRC" rev-parse HEAD)"
if [ "$ACTUAL" != "$UNILOADER_COMMIT" ]; then
	echo "ERROR: checked out $ACTUAL, expected $UNILOADER_COMMIT" >&2
	exit 1
fi

echo "[uniloader] applying WDT-arming patch"
if git -C "$UNILOADER_SRC" apply --check "$PATCH_FILE" 2>/dev/null; then
	git -C "$UNILOADER_SRC" apply "$PATCH_FILE"
	echo "[uniloader] patch applied (blossom early_init arms RGU watchdog)"
else
	echo "[uniloader] patch does not apply cleanly (already applied?) - continuing"
fi

echo "[uniloader] installing blobs"
mkdir -p "$UNILOADER_SRC/blob"
cp "$OUT/Image" "$UNILOADER_SRC/blob/Image"
# DTB_OVERRIDE: embed a different mainline DTB (e.g. the headless variant used
# by the diagnostic image). Defaults to the standard one.
# RAMDISK_OVERRIDE: embed a different ramdisk (e.g. the pmOS initramfs for the
# pmOS debug-shell image). Defaults to the debug initramfs.
cp "${DTB_OVERRIDE:-$OUT/mt6762g-xiaomi-dandelion.dtb}" "$UNILOADER_SRC/blob/dtb"
cp "${RAMDISK_OVERRIDE:-$OUT/initramfs.cpio.gz}" "$UNILOADER_SRC/blob/ramdisk"
cp "$OUT/initramfs.cpio.gz" "$UNILOADER_SRC/blob/ramdisk"

echo "[uniloader] blossom_defconfig"
make -C "$UNILOADER_SRC" ARCH=aarch64 CROSS_COMPILE=aarch64-linux-gnu- blossom_defconfig

echo "[uniloader] building ($JOBS jobs)"
make -C "$UNILOADER_SRC" ARCH=aarch64 CROSS_COMPILE=aarch64-linux-gnu- -j"$JOBS"

cp "$UNILOADER_SRC/uniLoader.gz" "${UNILOADER_GZ_OUT:-$OUT/uniLoader.gz}"
ls -l "${UNILOADER_GZ_OUT:-$OUT/uniLoader.gz}" "$UNILOADER_SRC/uniLoader"
echo "[uniloader] done"
