#!/usr/bin/env python3
"""Inspect a DTB or a dt_table / dtbo.img.

Useful for the dtbo question on this device: a dtbo only applies if the base
DTB contains the nodes its fragments target. This prints, for every entry in
the container:

  * id / rev / size (from the dt_table header)
  * the fragment targets (target = <&label> becomes an unresolved 0xffffffff
    that is resolved through __fixups__)
  * the __fixups__ and __symbols__ tables
  * a dump of the overlay structure

Usage:
    python3 tools/dtbinfo.py path/to/dtbo.img
    python3 tools/dtbinfo.py path/to/something.dtb
"""

import struct
import sys

FDT_MAGIC = 0xD00DFEED
DT_TABLE_MAGIC = 0xD7B7AB1E

FDT_BEGIN_NODE = 1
FDT_END_NODE = 2
FDT_PROP = 3
FDT_NOP = 4
FDT_END = 9

DT_TABLE_HEADER_SIZE = 32
DT_ENTRY_HEADER_SIZE = 32


# ---------------------------------------------------------------------------
# minimal FDT reader
# ---------------------------------------------------------------------------

class Node:
    def __init__(self, name):
        self.name = name
        self.props = {}          # name -> bytes
        self.children = []

    def get(self, path):
        node = self
        for part in [p for p in path.split("/") if p]:
            node = next((c for c in node.children if c.name == part), None)
            if node is None:
                return None
        return node


def _align4(n):
    return (n + 3) & ~3


def parse_fdt(data):
    if len(data) < 40:
        raise ValueError("too short to be an FDT")
    (magic, totalsize, off_struct, off_strings, off_rsvmap, version,
     last_comp, boot_cpuid, size_strings, size_struct) = struct.unpack_from(">10I", data, 0)
    if magic != FDT_MAGIC:
        raise ValueError(f"bad FDT magic 0x{magic:08x}")
    strings = data[off_strings:off_strings + size_strings]
    blob = data[off_struct:off_struct + size_struct]

    def str_at(off):
        end = strings.find(b"\x00", off)
        return strings[off:end].decode("utf-8", "replace")

    root = None
    stack = []
    pos = 0
    while pos + 4 <= len(blob):
        token = struct.unpack_from(">I", blob, pos)[0]
        pos += 4
        if token == FDT_BEGIN_NODE:
            end = blob.find(b"\x00", pos)
            name = blob[pos:end].decode("utf-8", "replace")
            pos = _align4(end + 1)
            node = Node(name)
            if stack:
                stack[-1].children.append(node)
            else:
                root = node
            stack.append(node)
        elif token == FDT_END_NODE:
            if stack:
                stack.pop()
        elif token == FDT_PROP:
            plen, nameoff = struct.unpack_from(">II", blob, pos)
            pos += 8
            value = blob[pos:pos + plen]
            pos = _align4(pos + plen)
            if stack:
                stack[-1].props[str_at(nameoff)] = value
        elif token == FDT_NOP:
            continue
        elif token == FDT_END:
            break
        else:
            raise ValueError(f"unexpected token {token} at struct offset {pos - 4}")
    if root is None:
        raise ValueError("no root node")
    return root


def _phandle_name(value):
    if len(value) == 4:
        raw = struct.unpack(">I", value)[0]
        if raw == 0xFFFFFFFF:
            return "<unresolved phandle 0xffffffff>"
        return f"phandle 0x{raw:08x}"
    return value.hex()


def describe_overlay(root):
    lines = []
    for child in root.children:
        if not child.name.startswith("fragment@"):
            continue
        lines.append(f"  {child.name}:")
        for prop, value in child.props.items():
            if prop in ("target", "target-path"):
                if prop == "target":
                    lines.append(f"    {prop} = {_phandle_name(value)}")
                else:
                    lines.append(f"    {prop} = {value.decode('utf-8', 'replace')}")
            elif prop == "__overlay__":
                lines.append(f"    {prop}:")
                for sub in child.children:
                    pass
        # __overlay__ is a child node, not a property
        for sub in child.children:
            if sub.name == "__overlay__":
                lines.append(f"    __overlay__: {len(sub.children)} node(s), "
                             f"{len(sub.props)} prop(s)")
                for sc in sub.children:
                    lines.append(f"      node {sc.name} ({len(sc.props)} props)")
            else:
                lines.append(f"    node {sub.name}")
        # properties directly on the fragment other than target
        for prop, value in child.props.items():
            if prop not in ("target", "target-path", "compatible", "status", "phandle"):
                lines.append(f"    {prop} = {value[:64].hex()}")
    for table in ("__fixups__", "__symbols__", "__local_fixups__"):
        node = root.get(table)
        if node is None:
            continue
        lines.append(f"  {table}:")
        for prop, value in node.props.items():
            if table == "__local_fixups__" and value:
                # sequence of (offset, ...) as u32
                words = [struct.unpack_from(">I", value, i)[0]
                         for i in range(0, len(value), 4)]
                lines.append(f"    {prop}: offsets {words}")
            else:
                lines.append(f"    {prop} -> {value.decode('utf-8', 'replace')}")
    return lines


def dump_tree(node, depth=0, max_depth=3):
    out = []
    if depth > max_depth:
        return out
    out.append("  " * depth + f"{node.name}/")
    for prop, value in node.props.items():
        try:
            text = value.decode("utf-8")
            printable = all(ch.isprintable() or ch == "\x00" for ch in text)
        except UnicodeDecodeError:
            printable = False
        if printable and text.strip("\x00"):
            text = text.rstrip("\x00")
        else:
            text = value[:32].hex() + ("..." if len(value) > 32 else "")
        out.append("  " * (depth + 1) + f"{prop} = {text}")
    for child in node.children:
        out.extend(dump_tree(child, depth + 1, max_depth))
    return out


# ---------------------------------------------------------------------------
# container
# ---------------------------------------------------------------------------

def split_dt_table(data):
    if len(data) < DT_TABLE_HEADER_SIZE:
        raise ValueError("too short for a dt_table")
    (magic, total, hsize, esize, count, off_entries, page, version) = struct.unpack_from(">8I", data, 0)
    if magic != DT_TABLE_MAGIC:
        raise ValueError(f"not a dt_table (magic 0x{magic:08x})")
    entries = []
    for i in range(min(count, 16)):
        f = struct.unpack_from(">8I", data, off_entries + i * esize)
        start = f[1]
        entries.append({
            "index": i,
            "size": f[0],
            "offset": f[1],
            "id": f[2],
            "rev": f[3],
            "custom": list(f[4:]),
            "dtb": data[start:start + f[0]],
        })
    return {
        "magic": f"0x{magic:08x}",
        "total_size": total,
        "header_size": hsize,
        "entry_size": esize,
        "count": count,
        "page_size": page,
        "version": version,
    }, entries


def main(argv):
    if not argv:
        print(__doc__)
        return 1
    path = argv[0]
    data = open(path, "rb").read()
    print(f"file: {path} ({len(data)} bytes)")

    if len(data) >= 4 and struct.unpack_from(">I", data, 0)[0] == DT_TABLE_MAGIC:
        header, entries = split_dt_table(data)
        print("dt_table:", {k: v for k, v in header.items()})
        for e in entries:
            print(f"\nentry {e['index']}: id=0x{e['id']:08x} rev=0x{e['rev']:08x} "
                  f"size={e['size']} offset={e['offset']} custom={e['custom']}")
            report_entry(e["dtb"])
    else:
        report_entry(data)
    return 0


def report_entry(dtb):
    try:
        root = parse_fdt(dtb)
    except Exception as exc:
        print(f"  (not a parsable FDT: {exc})")
        return
    print(f"  root name: {root.name!r}")
    compat = root.props.get("compatible")
    if compat:
        print(f"  compatible: {compat.decode('utf-8', 'replace')}")
    lines = describe_overlay(root)
    if lines:
        print("  overlay:")
        print("\n".join(lines))
    else:
        print("  no fragments (this is a base DTB, not an overlay)")
    print("  tree (depth 3):")
    print("\n".join(dump_tree(root, 0, 3)))


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
