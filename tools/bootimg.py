#!/usr/bin/env python3
"""Android boot image (header v2) and dt_table tooling for the Redmi 10A port.

Implements, from the AOSP definitions in
system/tools/mkbootimg/include/bootimg/bootimg.h and
system/tools/dtboimg/dtboimg.h:

  * pack    - build a header v2 boot image (kernel + ramdisk + dtb dt_table)
  * unpack  - split a header v2 boot image back into its sections
  * dttable - wrap a bare DTB in the dt_table container LK expects
  * verify  - parse a boot image and print a JSON summary

The previous attempt put a *bare* FDT in the header-v2 dtb section.  Stock
MediaTek boot images put a dt_table there (magic 0xd7b7ab1e, the same container
as dtbo.img).  This tool always wraps the DTB unless --raw-dtb is given.

Licensed to the public domain; the struct layouts are AOSP Apache-2.0.
"""

import argparse
import hashlib
import json
import os
import struct
import sys
from hashlib import sha1

BOOT_MAGIC = b"ANDROID!"
BOOT_MAGIC_SIZE = 8
BOOT_NAME_SIZE = 16
BOOT_ARGS_SIZE = 512
BOOT_EXTRA_ARGS_SIZE = 1024
BOOT_ID_SIZE = 32

BOOT_IMAGE_HEADER_V2_SIZE = 1660

DT_TABLE_MAGIC = 0xD7B7AB1E
DT_TABLE_HEADER_SIZE = 32
DT_ENTRY_HEADER_SIZE = 32
DT_ENTRY_COUNT_MAX = 16


# ---------------------------------------------------------------------------
# header v2
# ---------------------------------------------------------------------------

def _pack_u32(v):
    return struct.pack("<I", v & 0xFFFFFFFF)


def _pack_u64(v):
    return struct.pack("<Q", v & 0xFFFFFFFFFFFFFFFF)


def _asciiz(value, size):
    data = value.encode("utf-8", "replace") if isinstance(value, str) else value
    if len(data) > size:
        raise ValueError(f"value {value!r} does not fit in {size} bytes")
    return data + b"\x00" * (size - len(data))


def _sha1_id(sections):
    """AOSP boot image id: for each section, hash the bytes then the u32 size.

    Missing sections contribute a zero size word, matching mkbootimg.py.
    """
    digest = sha1()
    for data in sections:
        if data:
            digest.update(data)
            digest.update(_pack_u32(len(data)))
        else:
            digest.update(_pack_u32(0))
    return digest.digest()


def pack_bootimg(kernel, ramdisk, dtb, out_path, *,
                 base=0x40078000, kernel_offset=0x00008000,
                 ramdisk_offset=0x11A88000, second_offset=0x00E88000,
                 tags_offset=0x07808000, dtb_offset=0x07808000,
                 page_size=2048, os_version="10.0.0",
                 os_patch_level="2022-02", board="", cmdline="",
                 extra_cmdline="", raw_dtb=False):
    """Write a header v2 boot image.

    `dtb` is wrapped in a dt_table unless raw_dtb=True.  Section order is the
    AOSP one: header, kernel, ramdisk, second, dtb, recovery_dtbo.
    """
    kernel_data = _read(kernel)
    ramdisk_data = _read(ramdisk)
    second_data = b""
    dtbo_data = b""

    dtb_data = _read(dtb)
    if not raw_dtb:
        dtb_data = make_dt_table(dtb_data, page_size=page_size)

    kernel_addr = base + kernel_offset
    ramdisk_addr = base + ramdisk_offset if ramdisk_data else 0
    second_addr = base + second_offset if second_data else 0
    tags_addr = base + tags_offset
    dtb_addr = base + dtb_offset

    os_ver = _parse_os_version(os_version)
    os_patch = _parse_os_patch_level(os_patch_level)
    os_version_raw = (os_ver << 11) | os_patch

    image_id = _sha1_id([kernel_data, ramdisk_data, second_data, dtbo_data, dtb_data])

    header = bytearray()
    header += BOOT_MAGIC
    header += _pack_u32(len(kernel_data))
    header += _pack_u32(kernel_addr)
    header += _pack_u32(len(ramdisk_data))
    header += _pack_u32(ramdisk_addr)
    header += _pack_u32(len(second_data))
    header += _pack_u32(second_addr)
    header += _pack_u32(tags_addr)
    header += _pack_u32(page_size)
    header += _pack_u32(2)              # header_version
    header += _pack_u32(os_version_raw)
    header += _asciiz(board, BOOT_NAME_SIZE)
    header += _asciiz(cmdline, BOOT_ARGS_SIZE)
    header += _asciiz(image_id, BOOT_ID_SIZE)  # SHA-1 padded to 32 bytes
    header += _asciiz(extra_cmdline, BOOT_EXTRA_ARGS_SIZE)
    header += _pack_u32(len(dtbo_data))  # recovery_dtbo_size
    header += _pack_u64(0)               # recovery_dtbo_offset
    header += _pack_u32(BOOT_IMAGE_HEADER_V2_SIZE)
    header += _pack_u32(len(dtb_data))   # dtb_size
    header += _pack_u64(dtb_addr)        # dtb_addr

    if len(header) != BOOT_IMAGE_HEADER_V2_SIZE:
        raise AssertionError(f"header is {len(header)} bytes, expected {BOOT_IMAGE_HEADER_V2_SIZE}")

    with open(out_path, "wb") as out:
        _write_padded(out, bytes(header), page_size)
        _write_padded(out, kernel_data, page_size)
        _write_padded(out, ramdisk_data, page_size)
        _write_padded(out, second_data, page_size)
        _write_padded(out, dtb_data, page_size)
        _write_padded(out, dtbo_data, page_size)

    return {
        "header_version": 2,
        "page_size": page_size,
        "kernel_addr": kernel_addr,
        "ramdisk_addr": ramdisk_addr,
        "second_addr": second_addr,
        "tags_addr": tags_addr,
        "dtb_addr": dtb_addr,
        "name": board,
        "cmdline": cmdline,
        "os_version_raw": os_version_raw,
        "id_sha1": image_id.hex(),
        "recovery_dtbo_size": len(dtbo_data),
        "recovery_dtbo_offset": 0,
        "header_size": BOOT_IMAGE_HEADER_V2_SIZE,
        "components": {
            "kernel": len(kernel_data),
            "ramdisk": len(ramdisk_data),
            "dtb": len(dtb_data),
        },
    }


def _write_padded(out, data, page_size):
    out.write(data)
    pad = (page_size - (len(data) & (page_size - 1))) & (page_size - 1)
    if pad:
        out.write(b"\x00" * pad)


def _read(path):
    if not path:
        return b""
    with open(path, "rb") as handle:
        return handle.read()


def _parse_os_version(value):
    parts = (value.split(".") + ["0", "0"])[:3]
    a, b, c = (int(p) for p in parts)
    return (a << 14) | (b << 7) | c


def _parse_os_patch_level(value):
    parts = value.split("-")
    year = int(parts[0]) - 2000
    month = int(parts[1])
    return (year << 4) | month


# ---------------------------------------------------------------------------
# unpack / verify
# ---------------------------------------------------------------------------

def _read_u32(data, off):
    return struct.unpack_from("<I", data, off)[0]


def _read_u64(data, off):
    return struct.unpack_from("<Q", data, off)[0]


def parse_bootimg(path):
    with open(path, "rb") as handle:
        data = handle.read()

    if data[:8] != BOOT_MAGIC:
        raise ValueError("not an Android boot image (bad magic)")

    header_version = _read_u32(data, 40)
    if header_version != 2:
        raise ValueError(f"unsupported boot image header version {header_version}")

    page_size = _read_u32(data, 36)
    kernel_size = _read_u32(data, 8)
    ramdisk_size = _read_u32(data, 16)
    second_size = _read_u32(data, 24)
    dtb_size = _read_u32(data, 1648)
    header_size = _read_u32(data, 1644)

    offset = page_size  # header is one page
    kernel = data[offset:offset + kernel_size]
    offset += _page_align(kernel_size, page_size)
    ramdisk = data[offset:offset + ramdisk_size]
    offset += _page_align(ramdisk_size, page_size)
    second = data[offset:offset + second_size]
    offset += _page_align(second_size, page_size)
    dtb = data[offset:offset + dtb_size]

    info = {
        "header_version": header_version,
        "header_size": header_size,
        "page_size": page_size,
        "kernel_size": kernel_size,
        "kernel_addr": _read_u32(data, 12),
        "ramdisk_size": ramdisk_size,
        "ramdisk_addr": _read_u32(data, 20),
        "second_size": second_size,
        "second_addr": _read_u32(data, 28),
        "tags_addr": _read_u32(data, 32),
        "dtb_size": dtb_size,
        "dtb_addr": _read_u64(data, 1652),
        "name": data[48:48 + BOOT_NAME_SIZE].split(b"\x00", 1)[0].decode("utf-8", "replace"),
        "cmdline": data[64:64 + BOOT_ARGS_SIZE].split(b"\x00", 1)[0].decode("utf-8", "replace"),
        "extra_cmdline": data[608:608 + BOOT_EXTRA_ARGS_SIZE].split(b"\x00", 1)[0].decode("utf-8", "replace"),
        "os_version_raw": _read_u32(data, 44),
        "id_sha1": data[576:576 + 20].hex(),
        "recovery_dtbo_size": _read_u32(data, 1632),
        "recovery_dtbo_offset": _read_u64(data, 1636),
        "dtb_magic": f"0x{struct.unpack_from('>I', dtb, 0)[0]:08x}" if len(dtb) >= 4 else None,
        # dt_table is big-endian; a bare FDT starts with 0xd00dfeed little-endian.
        "dtb_is_dt_table": len(dtb) >= 4 and struct.unpack_from(">I", dtb, 0)[0] == DT_TABLE_MAGIC,
        "dtb_is_fdt": len(dtb) >= 4 and struct.unpack_from(">I", dtb, 0)[0] == 0xD00DFEED,
        "kernel_magic": kernel[:8].hex() if kernel else None,
        "ramdisk_magic": ramdisk[:8].hex() if ramdisk else None,
    }
    return info, {"kernel": kernel, "ramdisk": ramdisk, "second": second, "dtb": dtb}


def _page_align(size, page_size):
    return ((size + page_size - 1) // page_size) * page_size


# ---------------------------------------------------------------------------
# dt_table
# ---------------------------------------------------------------------------

def make_dt_table(dtb_data, *, page_size=2048, version=0, entry_id=0, rev=0):
    """Wrap one DTB in a dt_table container (the header-v2 dtb section)."""
    # Both magics are big-endian on the wire: dt_table 0xd7b7ab1e, FDT 0xd00dfeed.
    if len(dtb_data) < 4 or struct.unpack_from(">I", dtb_data, 0)[0] == DT_TABLE_MAGIC:
        raise ValueError("dtb_data already looks like a dt_table")
    if len(dtb_data) < 4 or struct.unpack_from(">I", dtb_data, 0)[0] != 0xD00DFEED:
        raise ValueError("dtb_data does not start with the FDT magic 0xd00dfeed")

    entry_offset = DT_TABLE_HEADER_SIZE + DT_ENTRY_HEADER_SIZE
    total_size = entry_offset + len(dtb_data)

    out = bytearray()
    out += struct.pack(">8I", DT_TABLE_MAGIC, total_size, DT_TABLE_HEADER_SIZE,
                       DT_ENTRY_HEADER_SIZE, 1, DT_TABLE_HEADER_SIZE,
                       page_size, version)
    out += struct.pack(">8I", len(dtb_data), entry_offset, entry_id, rev, 0, 0, 0, 0)
    out += dtb_data
    return bytes(out)


def parse_dt_table(data):
    if len(data) < DT_TABLE_HEADER_SIZE:
        raise ValueError("dt_table too short")
    (magic, total_size, header_size, entry_size, count, entries_offset,
     page_size, version) = struct.unpack_from(">8I", data, 0)
    if magic != DT_TABLE_MAGIC:
        raise ValueError(f"bad dt_table magic 0x{magic:08x}")
    entries = []
    for index in range(min(count, DT_ENTRY_COUNT_MAX)):
        off = entries_offset + index * entry_size
        fields = struct.unpack_from(">8I", data, off)
        entry = {
            "dt_size": fields[0],
            "dt_offset": fields[1],
            "id": fields[2],
            "rev": fields[3],
            "custom": list(fields[4:]),
        }
        start = entry["dt_offset"]
        end = start + entry["dt_size"]
        entry["dtb"] = data[start:end]
        entries.append(entry)
    return {
        "magic": f"0x{magic:08x}",
        "total_size": total_size,
        "header_size": header_size,
        "dt_entry_size": entry_size,
        "dt_entry_count": count,
        "dt_entries_offset": entries_offset,
        "page_size": page_size,
        "version": version,
        "entries": [{k: v for k, v in e.items() if k != "dtb"} for e in entries],
    }, entries


# ---------------------------------------------------------------------------
# cli
# ---------------------------------------------------------------------------

def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)

    pack = sub.add_parser("pack", help="build a header v2 boot image")
    pack.add_argument("--kernel", required=True)
    pack.add_argument("--ramdisk", default="")
    pack.add_argument("--dtb", required=True)
    pack.add_argument("--out", required=True)
    pack.add_argument("--base", default="0x40078000")
    pack.add_argument("--kernel-offset", default="0x00008000")
    pack.add_argument("--ramdisk-offset", default="0x11a88000")
    pack.add_argument("--second-offset", default="0x00e88000")
    pack.add_argument("--tags-offset", default="0x07808000")
    pack.add_argument("--dtb-offset", default="0x07808000")
    pack.add_argument("--page-size", default="2048")
    pack.add_argument("--os-version", default="10.0.0")
    pack.add_argument("--os-patch-level", default="2022-02")
    pack.add_argument("--board", default="")
    pack.add_argument("--cmdline", default="")
    pack.add_argument("--extra-cmdline", default="")
    pack.add_argument("--raw-dtb", action="store_true",
                      help="do not wrap the DTB in a dt_table")

    unpack = sub.add_parser("unpack", help="extract sections from a boot image")
    unpack.add_argument("--bootimg", required=True)
    unpack.add_argument("--outdir", required=True)
    unpack.add_argument("--dtb-out", default="")

    dttable = sub.add_parser("dttable", help="wrap a DTB in a dt_table")
    dttable.add_argument("--dtb", required=True)
    dttable.add_argument("--out", required=True)
    dttable.add_argument("--page-size", default="2048")
    dttable.add_argument("--id", default="0")
    dttable.add_argument("--rev", default="0")

    verify = sub.add_parser("verify", help="print a JSON summary of a boot image")
    verify.add_argument("--bootimg", required=True)
    verify.add_argument("--json", action="store_true")

    args = parser.parse_args(argv)

    if args.command == "pack":
        summary = pack_bootimg(
            args.kernel, args.ramdisk, args.dtb, args.out,
            base=int(args.base, 0),
            kernel_offset=int(args.kernel_offset, 0),
            ramdisk_offset=int(args.ramdisk_offset, 0),
            second_offset=int(args.second_offset, 0),
            tags_offset=int(args.tags_offset, 0),
            dtb_offset=int(args.dtb_offset, 0),
            page_size=int(args.page_size, 0),
            os_version=args.os_version,
            os_patch_level=args.os_patch_level,
            board=args.board,
            cmdline=args.cmdline,
            extra_cmdline=args.extra_cmdline,
            raw_dtb=args.raw_dtb,
        )
        print(json.dumps(summary, indent=2))
        return 0

    if args.command == "unpack":
        info, sections = parse_bootimg(args.bootimg)
        os.makedirs(args.outdir, exist_ok=True)
        for name, data in sections.items():
            if data:
                with open(os.path.join(args.outdir, name), "wb") as handle:
                    handle.write(data)
        dtb_path = args.dtb_out or os.path.join(args.outdir, "dtb")
        with open(dtb_path, "wb") as handle:
            handle.write(sections["dtb"])
        if info["dtb_is_dt_table"]:
            table, entries = parse_dt_table(sections["dtb"])
            info["dt_table"] = table
            for index, entry in enumerate(entries):
                if entry["dtb"]:
                    path = f"{dtb_path}.{index}.dtb"
                    with open(path, "wb") as handle:
                        handle.write(entry["dtb"])
                    info.setdefault("dt_table_dtb_files", []).append(path)
        print(json.dumps(info, indent=2))
        return 0

    if args.command == "dttable":
        data = _read(args.dtb)
        table = make_dt_table(data, page_size=int(args.page_size, 0),
                              entry_id=int(args.id, 0), rev=int(args.rev, 0))
        with open(args.out, "wb") as handle:
            handle.write(table)
        print(f"wrote {args.out}: {len(table)} bytes")
        return 0

    if args.command == "verify":
        info, sections = parse_bootimg(args.bootimg)
        if info["dtb_is_dt_table"]:
            table, _ = parse_dt_table(sections["dtb"])
            info["dt_table"] = table
        if args.json:
            print(json.dumps(info, indent=2))
        else:
            print(json.dumps(info, indent=2))
        return 0

    return 1


if __name__ == "__main__":
    sys.exit(main())
