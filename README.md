# Redmi 10A (dandelion / garden) — debug boot image

Mainline-ish Linux + postmarketOS/Nura debug initramfs for the **Xiaomi Redmi 10A**
(`dandelion` / `garden`, MediaTek Helio G25 / MT6762G).

**Status: the CI build is green** and publishes the `redmi10a-debug-bootimg`
artifact (see *What you get* below). Nothing here has been booted on hardware
yet — the first `fastboot boot` is the experiment.

**This is a debug-only deliverable.** It boots a kernel and drops you on a shell.
The whole point is to get the device reachable headlessly over USB:

* serial console on `ttyS0`
* USB gadget with **RNDIS**
* DHCP server on the device (`172.16.42.1/24`)
* **`telnet 172.16.42.1 23`** — no password, straight to `/bin/sh`

No rootfs switch, no Wi-Fi, no GPU work. Just a prompt.

---

## Why it is not a plain boot image

A normal mainline kernel cannot be flashed straight into `boot` on this phone.
MediaTek's LK bootloader wants a downstream boot image, and the out-of-tree
DTS/properties in a mainline kernel do not satisfy it. This is the same wall the
Nura and blossom ports hit.

The fix used here is **uniLoader chainloading**:

```
fastboot flash boot boot-debug.img
        │
        ▼
   LK (stock bootloader)
   ├─ reads the boot image: kernel = uniLoader.gz
   ├─ reads the stock dtbo partition and applies it to the DTB in the boot image
   └─ jumps to 0x40080000
        │
        ▼
   uniLoader  (blobs embedded at build time)
   ├─ ignores the DTB LK handed it, uses its own embedded mainline DTB
   ├─ copies the embedded Image   -> 0x60000000
   ├─ copies the embedded ramdisk -> 0x51100000
   ├─ writes linux,initrd-start / linux,initrd-end into /chosen
   └─ jumps to the kernel
        │
        ▼
   Linux 7.3.8 (meowchik69 dandelion patchset)
   └─ unpacks the debug initramfs and runs /init
```

Because uniLoader discards LK's DTB, the **DTB in the boot image only matters to
LK** (for the dtbo overlay step). Linux always gets the mainline DTB that is
embedded in `uniLoader.gz`.

---

## What you get

GitHub Actions builds and publishes a `redmi10a-debug-bootimg` artifact:

| file | what it is |
| --- | --- |
| `boot-debug.img` | the debug boot image (self-contained, mainline DTB) |
| `boot-debug-stockdtb.img` | outer DTB from a booting dandelion ROM — the dtbo partition applies to it cleanly; the first image to try |
| `boot-debug-diag.img` | headless DTB (DSI/panel off), `panic=5` (self-reboots), `initcall_debug`, our gadget — **the safe debug/test image** |
| `uniLoader.gz` | the shim, with kernel + DTB + initramfs embedded |
| `initramfs.cpio.gz` | the debug initramfs |
| `mt6762g-xiaomi-dandelion.dtb` | the mainline DTB |
| `mt6762g-xiaomi-dandelion-headless.dtb` | mainline DTB with DSI/phy/panel disabled |
| `Image.gz` | the kernel, gzip-compressed |
| `dtbo.img` | optional "minimal" overlay, see below |

Known-good facts from device testing (2026-12-26):

* The full chain boots: LK → dtbo on the ROM DTB → uniLoader → kernel 7.3.8 →
  `/init` runs, `usb0` comes up at `172.16.42.1`, udhcpd and telnetd start.
* The host interface name changes between boots (`enp0s29f7u5i1`, then
  `enp0s29f7u5`) — always check `ip link` before configuring the host IP
  `172.16.42.10/24`.
* The kernel arms the PMIC long-press reset only if `mtk-pmic-keys` probed;
  check `dmesg | grep -iE "pmic-keys|mt6357|pwrap"` from the shell. Without
  it, a wedged kernel cannot be reset with the power button (reboot-reason
  support and the PMIC long-press path are planned work, see below).
* `reboot <mode>` on this kernel does not carry a boot reason (busybox cannot
  pass one and `mtk_wdt_restart` ignores the argument) — power off and press
  keys while LK is running instead. Planned: a `reboot-reason` helper binary
  plus a vendor-style boot-mode encoding patch for `mtk_wdt_restart` so
  `reboot recovery` / `reboot bootloader` work like on Android.

## Next phase: rootfs on a micro-SD card (Route A)

The kernel already has everything Route A needs built in (`CONFIG_MMC_MTK=y`,
`CONFIG_MMC_BLOCK=y`, `CONFIG_EXT4_FS=y`): the SD slot is `&mmc1` in the DTB
and shows up as `/dev/mmcblk1` (the eMMC is `mmcblk0`). The plan:

1. Build a rootfs image with `tools/make-sd-rootfs.sh` (minimal Alpine
   aarch64, serial console on `ttyS0`, re-arms telnetd/udhcpd on the
   already-configured `usb0` after switch_root), `dd` it to a micro-SD card.
2. Extend `/init`: if `/dev/mmcblk1p1` mounts as ext4 and contains
   `/sbin/init`, mount the essential filesystems inside and `switch_root`
   into it; any failure falls back to today's debug shell.
3. Android/crDroid on the eMMC stays untouched — Nura lives on the card.

This tooling is prep only; nothing in the boot images references it yet.

Run it:

```sh
# 1. boot it once without touching the device (safest first test)
fastboot boot boot-debug.img

# 2. if that works, flash it
fastboot flash boot boot-debug.img
fastboot reboot
```

Then, once the device enumerates on your PC:

```sh
telnet 172.16.42.1 23
```

Serial: `console=ttyS0,921600n1` (the DTB also enables `tty0`).

---

## The dtbo problem

Attempt #1 failed at the overlay-application stage when a dtbo was flashed.
That is not a build error: LK applies whatever dtbo is in the `dtbo` partition
to the DTB found in the boot image, and an overlay written against the stock DTB
does not apply to a mainline DTB.

A few ways out — pick whichever fits:

1. **Boot without a dtbo** (what `boot-debug.img` assumes).

   ```sh
   fastboot erase dtbo        # or flash the provided overlay
   fastboot flash boot boot-debug.img
   ```

2. **Keep a dtbo** by flashing the overlay built from `dts/minimal-dto.dts`.
   It is base-DTB agnostic and exists only to satisfy LK's "there must be a
   dtbo and it must apply" check.

   ```sh
   fastboot flash dtbo dtbo.img
   ```

3. **Look at the dtbo you actually have.** `tools/dtbinfo.py` prints the
   fragments, their targets and the `__fixups__`/`__symbols__` tables, which is
   what decides whether an overlay can apply to a given base DTB:

   ```sh
   adb shell su -c "dd if=/dev/block/by-name/dtbo of=/sdcard/dtbo.img"
   adb pull /sdcard/dtbo.img
   python3 tools/dtbinfo.py dtbo.img
   ```

   If the `__fixups__` point at paths that only exist in the stock DTB, the
   self-contained image will not get past LK's overlay step and you want option
   4 instead.

4. **Best compatibility: use a DTB the device's dtbo already applies to.**
   `blobs/dandelion-boot-backup.dtb` is the outer DTB pulled out of a boot image
   that boots on a dandelion (crDroid backup) — the dtbo partition applies to it
   on every normal boot. CI packs it into `out/boot-debug-stockdtb.img`: the
   outer DTB survives LK's overlay step, and Linux still gets the mainline DTB
   (uniLoader ignores LK's). See the next section.

---

## Getting a stock `boot.img`

The self-contained image above is enough for a debug boot. For the most faithful
reproduction of the known-good Nura/blossom recipe you want the stock image:

* from a MIUI fastboot ROM for **M2006C3LG** (extract `boot.img` from the ROM), or
* from the device itself:

  ```sh
  adb shell su -c "dd if=/dev/block/by-name/boot of=/sdcard/stock-boot.img"
  adb pull /sdcard/stock-boot.img
  ```

You do not need a MIUI ROM specifically. Any `boot.img` that **boots on the device
right now** carries a DTB the installed dtbo already applies to — a working
custom ROM's backup is therefore a perfectly good source, and easier to get. If
you only want its DTB:

```sh
./tools/extract-dtb.sh boot-backup.img dandelion.dtb
```

Then either build locally:

```sh
./tools/make-bootimg-stock.sh stock-boot.img out/boot-debug-stock.img
```

or run the Actions workflow **build-debug-bootimg** manually and paste the
download URL into the `stock_bootimg_url` input — it produces a
`redmi10a-debug-bootimg-stock` artifact.

---

## Building

Builds run on **GitHub Actions**, not in a sandbox, on purpose.

```sh
git push                        # the workflow runs on every push
# or: Actions -> build-debug-bootimg -> Run workflow
```

The workflow installs `gcc-aarch64-linux-gnu`, `dwarves` (pahole, for BTF) and
LLVM 23.1.7, then:

1. `kernel/build-kernel.sh` — shallow-fetches
   [`haretic/android-kernel-mt6765-rabbitr1`](https://github.com/haretic/android-kernel-mt6765-rabbitr1)
   at `61713405` (v7.3.8), applies
   [`meowchik69/linux-dandelion-mainline`](https://github.com/meowchik69/linux-dandelion-mainline)
   (`patches/0001-dandelion-mainline-7.3.8.patch`, DTS, Novatek panel/touch
   drivers), then builds `Image` + `mt6762g-xiaomi-dandelion.dtb` with `LLVM=1`.
2. `tools/build-initramfs.sh` — static busybox initramfs with the RNDIS
   gadget, DHCP and telnetd.
3. `tools/build-dtbo.sh` — the minimal overlay.
4. `uniloader/build-uniloader.sh` — `blossom_defconfig`, blobs in `blob/`,
   produces `uniLoader.gz`.
5. `tools/make-bootimg.sh` — packs the header-v2 image.
6. `tools/make-bootimg-stock.sh` — same, but reuses a given boot image's
   ramdisk and DTB for the outer image.
7. `tools/extract-dtb.sh` — pulls the DTB out of a boot image.
8. `tools/dtbinfo.py` — inspects a DTB/dtbo (fragments, targets, fixups).

### Boot image layout

Header v2, 2048-byte pages, offsets matching the blossom/Nura recipes:

| field | value |
| --- | --- |
| base | `0x40078000` |
| kernel addr | `0x40080000` (uniLoader `CONFIG_TEXT_BASE`) |
| ramdisk addr | `0x51b00000` |
| tags / dtb addr | `0x47880000` |
| kernel | `uniLoader.gz` |
| ramdisk | debug initramfs |
| dtb | `dt_table(mainline DTB)` |
| cmdline | `bootopt=64S3,32N2,64N2 buildvariant=user earlycon=mtk8250,0x11002000 console=ttyS0,921600n1 console=tty0 clk_ignore_unused …` |

`tools/bootimg.py` is a from-scratch implementation of the AOSP header-v2 and
dt_table formats. Its output is byte-identical to `mkbootimg` and `mkdtboimg`
for the same inputs (checked against
`LineageOS/android_system_tools_mkbootimg` and the `mkdtboimg.py` shipped in
`xiaoxindada/SGSI-build-tool`).

---

## Repository layout

```
.github/workflows/build.yml   CI: kernel -> initramfs -> dtbo -> uniLoader -> boot.img
kernel/build-kernel.sh        kernel + DTB build (meowchik69 7.3.8 patchset)
uniloader/build-uniloader.sh  uniLoader build with blossom_defconfig
tools/bootimg.py              pack / unpack / verify boot images and dt_tables
tools/build-initramfs.sh      builds initramfs.cpio.gz
tools/initramfs/              init, login shell, udhcpd config, banner
tools/make-bootimg.sh         pack the self-contained debug image
tools/make-bootimg-stock.sh   pack using a stock boot.img's ramdisk + DTB
tools/flash-bootimg.sh        fastboot helper (flash or `fastboot boot`)
tools/build-dtbo.sh           build the minimal overlay
tools/dtbinfo.py              inspect a dtbo.img / DTB: fragments, targets, __fixups__
dts/minimal-dto.dts           the minimal overlay source
```

---

## Troubleshooting

**`fastboot boot` hangs before Linux.**
Almost certainly the dtbo overlay step in LK. Erase or replace the dtbo
partition (options 1/2 above), or build the stock-DTB variant.

**No `usb0`, no telnet.**
Read the serial log. The init script prints whether the gadget bound to a UDC.
If not, `cat /sys/class/udc/*/name` and
`echo <name> > /sys/kernel/config/usb_gadget/g1/UDC`.

**Telnet connects but the host has no address.**
`udhcpd` is on `usb0`; check `ifconfig usb0` and `/var/log/udhcpd.log` on the
device shell.

**Gadget binds but the host sees an unknown device.**
`idVendor`/`idProduct` are `0x18d1`/`0xd001`, and the only function in the
config is `rndis.usb0` — one net function per config keeps the netdev name
deterministic (`usb0`). A Windows host binds its RNDIS driver, a Linux host
uses `rndis_host`.

**Kernel panics after `free_initrd`.**
The DTB in `blob/dtb` is the one Linux uses; make sure you did not overwrite it
with the stock DTB. The stock DTB belongs only in the *outer* boot image.

---

## Notes and credits

* Kernel: `meowchik69/linux-dandelion-mainline` (7.3.8) on top of
  `haretic/android-kernel-mt6765-rabbitr1` @ `61713405`.
* Boot shim: [uniLoader](https://github.com/ivoszbg/uniLoader) (`blossom_defconfig`).
* Boot chain / offsets: the Nura wiki's blossom recipe and
  `luisnquin/mobile-config`'s `devices/xiaomi-dandelion`.
* Minimal dtbo: `dandelion64-Archives/pmaports-mt6762`
  (`device/testing/device-xiaomi-dandelion/minimal-dto.dts`).
* pmOS debug-shell behaviour (`172.16.42.1`, telnetd, udhcpd) follows
  `postmarketos-mkinitfs-hook-debug-shell`.

This is a debug port, not a daily driver: no modules, no rootfs, no display
stack beyond simplefb.

## Status: the debug deliverable works (2026-12-26)

`boot-debug-diag.img` was flashed to `boot` on a dandelion and produced a
persistent root shell over telnet: banner, BusyBox aarch64 (Debian static),
RNDIS gadget (`18d1:d001`) up at `172.16.42.1/24`, udhcpd offering
`.10`–`.50`, telnetd answering. Earlier "wedged" states were mostly host-side
illusions — see the IP-conflict trap below.

Host side (Arch, no NetworkManager on an Ethernet-only box):

```sh
ip -o link                                  # gadget interface name
sudo ip link set <name> up
sudo ip addr add 172.16.42.10/24 dev <name> # host = .10 (or .2, ... any except .1)
telnet 172.16.42.1                          # phone = .1, always
```

**IP-conflict trap:** the phone owns `172.16.42.1`. If the *host* accidentally
holds `.1` on the gadget interface (easy to do with instructions that get the
direction backwards), then `telnet 172.16.42.1` connects to the **host
itself** — identical symptom to a dead telnetd ("connection refused"). If
telnet to `.1` is refused, check `ip addr` for `.1` on your own box first.
Both `.1` (phone) and the host address answering ping at the same time is the
smoking gun of a half-wrong assignment.

## pmOS debug-shell-only image (boot-pmos-debug.img)

Same uniLoader envelope as the debug images, but the ramdisk is the
**pmOS initramfs** (postmarketos-mkinitfs) instead of our hand-rolled one,
paired with the packaged pmOS kernel (`linux-xiaomi-dandelion-7.3.8`) and
the **headless DTB** (display off, earlycon + ttyS0 alive). No rootfs is
involved: the initramfs usb-network feature serves its own telnet debug
shell on `172.16.42.1:23` and stays there forever — a pure data-collection
environment running pmOS userspace against our kernel. Built by the
`build-pmos` CI job (needs the debug build for the headless DTB).

Note: this image does *not* pet the watchdog (that logic lives in our
debug initramfs). The uniLoader-armed 30 s RGU watchdog is adopted and
auto-pinged by the kernel core (`WATCHDOG_HANDLE_BOOT_ENABLED=y`), panics
reboot after 5 s (`panic=5`), and the 8 s PMIC power-key hard reset is
armed via the DTS merge — so the usual escapes remain.

### Escape hatch hierarchy (power button / watchdog)

| hold / state | what fires | why |
| --- | --- | --- |
| power held ≥ 5 s (alive system) | initramfs monitor: clean `reboot -f` | WDT warm reset, **ramoops evidence kept** |
| power held ≥ 8 s (any state) | PMIC hardware long-press reset (MT6357 `LP_ONEKEY`, TD=0) | resets the board even with a hung kernel; power cycle, ramoops lost |
| kernel hung ≥ 30 s | `/init` pets `/dev/watchdog0`; uniLoader arms RGU for 30 s at boot | SoC self-reset → LK key window reachable |
| `reboot` from the shell | mtk_wdt restart handler | warm reset, proven on device; busybox without `-f` only signals init — `/init` traps TERM/USR1/USR2 → `reboot -f` |
| `poweroff` | **not implemented** | mainline has no MT6357 `pm_power_off`; vendor power-off goes through preloader cooperation (parked research) |

The 8 s PMIC reset required a DTS fix: `mtk-pmic-keys` defaults to
`LP_DISABLE` and *clears* the PMIC reset-enable bits at probe, so holding the
button did nothing in earlier images. `kernel/build-kernel.sh` now appends
`mediatek,long-press-mode = <1>` + `power-off-time-sec = <0>` to the main DTS
(mirrors stock 4.19 `KPD_PMIC_LPRST_TD=0` + ONEKEY_REBOOT, and meowchik69's
`mt6765-dandelion-powerkey-8s-reset.dtsi`).

Porting history on the porter's side: the dandelion is not their first
mainline bring-up — see the repo owner's j4primelte work, where both the
armv7l and arm64 downstream kernels (3.18) were built and booted pmOS
natively (initramfs → rootfs → PID 1, WiFi working), *without* lk2nd, i.e.
straight through the vendor boot chain. The dandelion project follows the
same manual-build discipline (no prebuilt pmOS package paths; kernel,
initramfs and boot image are assembled and CI-built in this repo).
