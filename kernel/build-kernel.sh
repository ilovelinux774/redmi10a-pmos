#!/usr/bin/env bash
# Build the mainline(ish) kernel and DTB for the Redmi 10A (dandelion).
#
# Sources:
#   * kernel tree : haretic/android-kernel-mt6765-rabbitr1 @ 61713405 (v7.3.8)
#   * patchset/dts : meowchik69/linux-dandelion-mainline (7.3.8)
#
# Produces (in $OUT):
#   Image                              uncompressed kernel
#   Image.gz                           gzip-compressed kernel
#   mt6762g-xiaomi-dandelion.dtb       mainline DTB
#
# Toolchain: LLVM=1 (clang + ld.lld). Get clang 23.x from the LLVM GitHub
# releases or from your distro.
set -euo pipefail

KERNEL_REPO="${KERNEL_REPO:-https://github.com/haretic/android-kernel-mt6765-rabbitr1}"
KERNEL_COMMIT="${KERNEL_COMMIT:-61713405aa5bfda97fad57d6f1aed003fad2ea2b}"
KERNEL_TAG="${KERNEL_TAG:-v7.3.8}"
PATCH_REPO="${PATCH_REPO:-https://github.com/meowchik69/linux-dandelion-mainline}"

WORKDIR="${WORKDIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
OUT="${OUT:-$WORKDIR/out}"
KERNEL_SRC="${KERNEL_SRC:-$WORKDIR/linux-src}"
PATCH_SRC="${PATCH_SRC:-$WORKDIR/linux-dandelion-mainline}"
OUT_DIR="${OUT_DIR:-$OUT/kernel}"
JOBS="${JOBS:-$(nproc)}"

for tool in clang ld.lld llvm-ar llvm-nm llvm-objcopy make git cp gzip; do
	command -v "$tool" >/dev/null 2>&1 || {
		echo "ERROR: required tool '$tool' not found in PATH" >&2
		exit 1
	}
done

mkdir -p "$OUT"

echo "[kernel] fetching patchset/dts from $PATCH_REPO"
if [ ! -d "$PATCH_SRC/.git" ]; then
	git clone --depth 1 "$PATCH_REPO" "$PATCH_SRC"
fi

echo "[kernel] fetching kernel tree $KERNEL_REPO @ $KERNEL_COMMIT"
if [ ! -d "$KERNEL_SRC/.git" ]; then
	git init -q "$KERNEL_SRC"
	git -C "$KERNEL_SRC" remote add origin "$KERNEL_REPO"
fi
# Deliberately no fallback to origin/main: building the wrong tree would give a
# misleading failure much later. Abort loudly instead.
if ! git -C "$KERNEL_SRC" fetch --depth 1 --no-tags origin "$KERNEL_COMMIT"; then
	echo "ERROR: could not fetch $KERNEL_COMMIT from $KERNEL_REPO" >&2
	exit 1
fi
git -C "$KERNEL_SRC" checkout -q --detach FETCH_HEAD
ACTUAL="$(git -C "$KERNEL_SRC" rev-parse HEAD)"
if [ "$ACTUAL" != "$KERNEL_COMMIT" ]; then
	echo "ERROR: checked out $ACTUAL, expected $KERNEL_COMMIT" >&2
	exit 1
fi
echo "[kernel] checked out $ACTUAL"

echo "[kernel] applying dandelion patchset"
PATCH="$PATCH_SRC/patches/0001-dandelion-mainline-7.3.8.patch"
if git -C "$KERNEL_SRC" apply --check "$PATCH" 2>/dev/null; then
	git -C "$KERNEL_SRC" apply "$PATCH"
	echo "[kernel] patch applied"
else
	echo "[kernel] patch does not apply cleanly (already applied?) - continuing"
fi

echo "[kernel] copying DTS and out-of-tree drivers"
cp "$PATCH_SRC/dts/mt6762g-xiaomi-dandelion.dts" \
   "$KERNEL_SRC/arch/arm64/boot/dts/mediatek/"
cp "$PATCH_SRC/dts/mt6762g-xiaomi-dandelion-android.dts" \
   "$KERNEL_SRC/arch/arm64/boot/dts/mediatek/"
cp "$WORKDIR/dts/mt6762g-xiaomi-dandelion-headless.dts" \
   "$KERNEL_SRC/arch/arm64/boot/dts/mediatek/"
mkdir -p "$KERNEL_SRC/drivers/gpu/drm/panel" "$KERNEL_SRC/drivers/input/touchscreen"
cp "$PATCH_SRC/drivers/panel/panel-novatek-nt36525b-dijing.c" \
   "$KERNEL_SRC/drivers/gpu/drm/panel/"
cp "$PATCH_SRC/drivers/touchscreen/novatek-nt36525-spi.c" \
   "$KERNEL_SRC/drivers/input/touchscreen/"

# ---------------------------------------------------------------------------
# Arm the MT6357 power-key hardware long-press reset (8 s, power key only).
#
# mtk-pmic-keys defaults to LP_DISABLE: at probe it CLEARS the PMIC
# PWRKEY_RST_EN bits, so without these properties holding the power button
# does nothing even with a hung kernel (BROM/mtkclient is the only escape).
# Values mirror stock 4.19 KPD config (ONEKEY_REBOOT + RST_TD=0 -> 8 s) and
# meowchik69's mt6765-dandelion-powerkey-8s-reset.dtsi documents the same
# mapping. Appending to the main dts means the headless dts (which includes
# it) inherits the properties too.
# ---------------------------------------------------------------------------
cat >> "$KERNEL_SRC/arch/arm64/boot/dts/mediatek/mt6762g-xiaomi-dandelion.dts" <<'EOF'

// PMIC power-key hardware long-press reset: armed at mtk-pmic-keys probe,
// resets the whole board in hardware even with a hung kernel.
// mediatek,long-press-mode: 1 = LP_ONEKEY (power key only)
// power-off-time-sec: raw 2-bit PWRKEY_RST_TD encoding, 0 = 8 s
&mt6357_pmic {
	keys {
		mediatek,long-press-mode = <1>;
		power-off-time-sec = <0>;
	};
};
EOF

echo "[kernel] configuring ($OUT_DIR)"
mkdir -p "$OUT_DIR"
cp "$PATCH_SRC/configs/dandelion-linux.config" "$OUT_DIR/.config"

# The stock config builds the legacy g_ether gadget into the kernel: it binds
# the UDC at boot and wins the race against the configfs gadget in the debug
# initramfs (observed: host sees 0525:a4a2 "Linux-USB Ethernet/RNDIS Gadget"
# instead of our 18d1:d001). Turn it off so /init's configfs gadget binds.
sed -i \
	-e 's|^CONFIG_USB_ETH=.*|# CONFIG_USB_ETH is not set|' \
	-e 's|^CONFIG_USB_ETH_RNDIS=.*|# CONFIG_USB_ETH_RNDIS is not set|' \
	"$OUT_DIR/.config"

# The shipped config points at drivers/video/logo/logo_project_larp_clut224.ppm,
# which is not present in the tree ("No rule to make target"). Substitute a logo
# that actually ships with the kernel.
LOGO_FILE="$(sed -n 's/^CONFIG_LOGO_LINUX_CLUT224_FILE="\(.*\)"$/\1/p' "$OUT_DIR/.config")"
if [ -n "$LOGO_FILE" ] && [ ! -f "$KERNEL_SRC/$LOGO_FILE" ]; then
	for cand in drivers/video/logo/logo_rabbit_r1_clut224.ppm \
	            drivers/video/logo/logo_linux_clut224.ppm; do
		if [ -f "$KERNEL_SRC/$cand" ]; then
			echo "[kernel] logo '$LOGO_FILE' is missing, using '$cand'"
			sed -i "s|^CONFIG_LOGO_LINUX_CLUT224_FILE=.*|CONFIG_LOGO_LINUX_CLUT224_FILE=\"$cand\"|" \
				"$OUT_DIR/.config"
			break
		fi
	done
fi

make -C "$KERNEL_SRC" O="$OUT_DIR" ARCH=arm64 LLVM=1 -j"$JOBS" olddefconfig

echo "[kernel] building Image + DTB ($JOBS jobs)"
make -C "$KERNEL_SRC" O="$OUT_DIR" ARCH=arm64 LLVM=1 -j"$JOBS" \
	Image mediatek/mt6762g-xiaomi-dandelion.dtb \
	mediatek/mt6762g-xiaomi-dandelion-headless.dtb

cp "$OUT_DIR/arch/arm64/boot/Image" "$OUT/Image"
cp "$OUT_DIR/arch/arm64/boot/dts/mediatek/mt6762g-xiaomi-dandelion.dtb" \
   "$OUT/mt6762g-xiaomi-dandelion.dtb"
cp "$OUT_DIR/arch/arm64/boot/dts/mediatek/mt6762g-xiaomi-dandelion-headless.dtb" \
   "$OUT/mt6762g-xiaomi-dandelion-headless.dtb"
gzip -c "$OUT/Image" > "$OUT/Image.gz"

ls -l "$OUT/Image" "$OUT/Image.gz" "$OUT/mt6762g-xiaomi-dandelion.dtb" \
      "$OUT/mt6762g-xiaomi-dandelion-headless.dtb"
echo "[kernel] done"
