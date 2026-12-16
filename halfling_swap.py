#!/usr/bin/env python3
"""Convert a Human68k boot XDF into a Halfling68k boot XDF.

Reads a standard X68000 2HD XDF image whose root contains HUMAN.SYS and
COMMAND.X, and writes a new image in which the OS is replaced by
Halfling68k (yunkya2/halfling68k):

  * sector 0 becomes Halfling's boot sector (sys/boot.bin)
  * HUMAN.SYS and COMMAND.X are removed
  * HALFLING.SYS (sys/halfling.bin) is added as the first data file,
    allocated contiguously (the Halfling boot sector loads it that way)
  * every other file/directory is carried over byte-for-byte, keeping
    names (incl. Human68k 18.3 long-name fields), attributes and
    timestamps

The image is rebuilt from scratch with the same FAT12 layout that
Halfling's own mkxdf.py produces (1 reserved sector, 2 FATs of 2
sectors, 192 root entries, 1024-byte sectors/clusters), so data stored
outside files (copy protection, raw sector tricks) is NOT preserved.

Usage:
    halfling_swap.py INPUT.xdf [OUTPUT.xdf]
                     [--boot BOOT.BIN] [--shell HALFLING.BIN]

Default output: <input stem>_halfling.xdf next to the input.
Default binaries: sys/boot.bin and sys/halfling.bin next to this script.
"""

import argparse
import struct
import sys
import time
from pathlib import Path

SECTOR = 1024
TOTAL = 1232            # 77 cyl * 2 head * 8 sec
NFATS = 2
SPF = 2                 # sectors per FAT
ROOT_ENTRIES = 192
ROOT_SECTORS = ROOT_ENTRIES * 32 // SECTOR   # 6
DATA_START = 1 + NFATS * SPF + ROOT_SECTORS  # sector 9

DROP_NAMES = {b"HUMAN   SYS", b"COMMAND X  "}
SHELL_NAME = b"HALFLING   "[:8] + b"SYS"


# ---------------------------------------------------------------- source

class SourceImage:
    """Minimal FAT12 reader for a standard 2HD XDF."""

    def __init__(self, data: bytes):
        if len(data) != TOTAL * SECTOR:
            raise ValueError(f"not a 2HD XDF image ({len(data)} bytes)")
        b = data
        bps = b[11] | b[12] << 8
        spc = b[13]
        res = b[14] | b[15] << 8
        nfat = b[16]
        nroot = b[17] | b[18] << 8
        tot = b[19] | b[20] << 8
        spf = b[22] | b[23] << 8
        if (bps, spc, res, nfat, nroot, tot, spf) != \
                (SECTOR, 1, 1, NFATS, ROOT_ENTRIES, TOTAL, SPF):
            raise ValueError(
                "unsupported geometry: "
                f"bps={bps} spc={spc} res={res} fats={nfat} "
                f"root={nroot} total={tot} spf={spf} "
                "(expected standard 2HD: 1024/1/1/2/192/1232/2)")
        self.d = data
        self.fat_off = res * SECTOR
        self.root_off = (res + nfat * spf) * SECTOR

    def fat_get(self, n):
        o = self.fat_off + n * 3 // 2
        v = self.d[o] | self.d[o + 1] << 8
        return (v >> 4) if n & 1 else (v & 0xFFF)

    def chain(self, c):
        out = []
        while 2 <= c < 0xFF8:
            out.append(c)
            c = self.fat_get(c)
        return out

    def read_chain(self, clus, size):
        out = bytearray()
        for c in self.chain(clus):
            s = DATA_START + c - 2
            out += self.d[s * SECTOR:(s + 1) * SECTOR]
        return bytes(out[:size])

    def parse_dir(self, raw):
        """Parse 32-byte entries; stop at the 0x00 terminator."""
        entries = []
        for i in range(0, len(raw), 32):
            e = raw[i:i + 32]
            if len(e) < 32 or e[0] == 0x00:
                break
            if e[0] == 0xE5:
                continue
            entries.append(e)
        return entries

    def root_entries(self):
        raw = self.d[self.root_off:self.root_off + ROOT_SECTORS * SECTOR]
        return self.parse_dir(raw)

    def dir_entries(self, clus):
        raw = bytearray()
        for c in self.chain(clus):
            s = DATA_START + c - 2
            raw += self.d[s * SECTOR:(s + 1) * SECTOR]
        return self.parse_dir(bytes(raw))


class Node:
    __slots__ = ("name11", "longname", "attr", "stamp", "data", "children")

    def __init__(self, entry):
        self.name11 = bytes(entry[0:11])
        self.longname = bytes(entry[12:22])   # Human68k 18.3 extension
        self.attr = entry[11]
        self.stamp = bytes(entry[14:26])      # create/access/write fields
        self.data = None
        self.children = None


def extract_tree(img: SourceImage):
    """Return (label_entry_or_None, [Node]) for the root directory."""
    label = None
    nodes = []
    for e in img.root_entries():
        attr = e[11]
        if attr & 0x08:                       # volume label
            if label is None:
                label = e
            continue
        node = Node(e)
        clus = e[26] | e[27] << 8
        size = struct.unpack_from("<I", e, 28)[0]
        if attr & 0x10:
            node.children = extract_dir(img, clus)
        else:
            node.data = img.read_chain(clus, size) if size else b""
        nodes.append(node)
    return label, nodes


def extract_dir(img: SourceImage, clus):
    nodes = []
    for e in img.dir_entries(clus):
        if e[0:11] in (b".          ", b"..         "):
            continue
        node = Node(e)
        attr = e[11]
        c = e[26] | e[27] << 8
        size = struct.unpack_from("<I", e, 28)[0]
        if attr & 0x10:
            node.children = extract_dir(img, c)
        else:
            node.data = img.read_chain(c, size) if size else b""
        nodes.append(node)
    return nodes


# ---------------------------------------------------------------- target

class Builder:
    """FAT12 image builder with mkxdf.py's layout and allocation order."""

    def __init__(self, boot: bytes):
        self.img = bytearray(TOTAL * SECTOR)
        self.img[:SECTOR] = boot
        self.nclusters = TOTAL - DATA_START
        self.fat = [0] * (self.nclusters + 2)
        self.fat[0] = 0xFFE
        self.fat[1] = 0xFFF
        self.next_cluster = 2
        self.root = []

    def alloc_chain(self, data):
        n = max(1, (len(data) + SECTOR - 1) // SECTOR)
        if self.next_cluster + n - 2 > self.nclusters:
            raise ValueError("files do not fit in the XDF image")
        first = self.next_cluster
        for i in range(n):
            cl = self.next_cluster
            self.next_cluster += 1
            self.fat[cl] = cl + 1 if i < n - 1 else 0xFFF
            lba = DATA_START + cl - 2
            chunk = data[i * SECTOR:(i + 1) * SECTOR]
            self.img[lba * SECTOR:lba * SECTOR + len(chunk)] = chunk
        return first

    @staticmethod
    def entry(name11, longname, attr, stamp, cluster, size):
        e = bytearray(32)
        e[0:11] = name11
        e[11] = attr
        e[12:22] = bytes(longname).ljust(10, b"\x00")[:10]
        e[14:26] = bytes(stamp).ljust(12, b"\x00")[:12]
        struct.pack_into("<H", e, 26, cluster)
        struct.pack_into("<I", e, 28, size)
        return bytes(e)

    def add_node(self, entries, node, parent_cluster):
        if node.children is not None:
            cl = self.next_cluster
            self.next_cluster += 1
            self.fat[cl] = 0xFFF
            entries.append(self.entry(node.name11, node.longname,
                                      node.attr, node.stamp, cl, 0))
            sub = [self.entry(b".          ", b"", 0x10, node.stamp, cl, 0),
                   self.entry(b"..         ", b"", 0x10, node.stamp,
                              parent_cluster, 0)]
            for child in node.children:
                self.add_node(sub, child, cl)
            self.finish_dir(cl, sub)
        else:
            data = node.data or b""
            cl = self.alloc_chain(data) if data else 0
            entries.append(self.entry(node.name11, node.longname,
                                      node.attr, node.stamp, cl, len(data)))

    def finish_dir(self, cluster, entries):
        data = b"".join(entries)
        need = max(1, (len(data) + SECTOR - 1) // SECTOR)
        cl = cluster
        for i in range(need):
            if i > 0:
                nxt = self.alloc_chain(b"")
                self.fat[cl] = nxt
                cl = nxt
            lba = DATA_START + cl - 2
            chunk = data[i * SECTOR:(i + 1) * SECTOR]
            self.img[lba * SECTOR:lba * SECTOR + len(chunk)] = chunk

    def finish(self):
        fat = bytearray(SPF * SECTOR)
        for i, v in enumerate(self.fat):
            off = i * 3 // 2
            if i % 2 == 0:
                fat[off] = v & 0xFF
                fat[off + 1] = (fat[off + 1] & 0xF0) | ((v >> 8) & 0x0F)
            else:
                fat[off] = (fat[off] & 0x0F) | ((v << 4) & 0xF0)
                fat[off + 1] = (v >> 4) & 0xFF
        for i in range(NFATS):
            lba = 1 + i * SPF
            self.img[lba * SECTOR:(lba + SPF) * SECTOR] = fat
        root = b"".join(self.root).ljust(ROOT_SECTORS * SECTOR, b"\x00")
        lba = 1 + NFATS * SPF
        self.img[lba * SECTOR:(lba + ROOT_SECTORS) * SECTOR] = root
        return bytes(self.img)


def fat_stamp(mtime):
    t = time.localtime(mtime)
    year = min(max(t.tm_year, 1980), 2107)
    date = ((year - 1980) << 9) | (t.tm_mon << 5) | t.tm_mday
    tm = (t.tm_hour << 11) | (t.tm_min << 5) | (t.tm_sec // 2)
    stamp = bytearray(12)
    struct.pack_into("<H", stamp, 0, tm)      # creation time  (entry 14)
    struct.pack_into("<H", stamp, 2, date)    # creation date  (entry 16)
    struct.pack_into("<H", stamp, 4, date)    # access date    (entry 18)
    struct.pack_into("<H", stamp, 8, tm)      # write time     (entry 22)
    struct.pack_into("<H", stamp, 10, date)   # write date     (entry 24)
    return bytes(stamp)


# ------------------------------------------------------- CONFIG.SYS scan

CONFIG_NAME = b"CONFIG  SYS"

# Human68k CONFIG.SYS directives that Halfling68k does not act on.
# Value: warning template; {v} is the value text after '='.
CONFIG_WARNINGS = {
    "device": "DEVICE={v} は読み込まれません（デバイスドライバは組み込まれません）",
    "exconfig": "EXCONFIG={v} のプログラムは実行されません",
    "program": "PROGRAM={v} は実行されません",
    "envset": "ENVSET={v} は無視されます（環境変数は設定されません）",
    "shell": "SHELL={v} は無視されます（Halfling は内蔵シェルを使います）",
    "title": "TITLE={v} は無視されます（ファイルは読み込まれません）",
    "key": "KEY={v} は無視されます（ファイルは読み込まれません）",
    "uskcg": "USKCG={v} は無視されます（ファイルは読み込まれません）",
    "bell": "BELL={v} は無視されます（ファイルは読み込まれません）",
    "files": "FILES={v} は無視されます",
    "buffers": "BUFFERS={v} は無視されます",
    "lastdrive": "LASTDRIVE={v} は無視されます",
    "process": "PROCESS={v} は無視されます",
    "share": "SHARE={v} は無視されます",
    "common": "COMMON={v} は無視されます",
    "break": "BREAK={v} は無視されます",
    "verify": "VERIFY={v} は無視されます",
    "newfat": "NEWFAT={v} は無視されます",
    "fflush": "FFLUSH={v} は無視されます",
    "dirsch": "DIRSCH={v} は無視されます",
    "ctty": "CTTY={v} は無視されます",
    "romdb": "ROMDB={v} は無視されます",
    "scsidev": "SCSIDEV={v} は無視されます",
    "off": "OFF={v} は無視されます",
}


def scan_config(nodes):
    """Warn about CONFIG.SYS directives Halfling68k will not act on.

    Line matching mirrors Human68k's own parser: tabs become spaces,
    the keyword must start at the beginning of the line (leading
    whitespace means Human itself ignores the line), matching is
    case-insensitive, and '=' is required after optional spaces.
    Returns a list of warning strings in file order.
    """
    data = None
    for node in nodes:
        if node.children is None and node.name11 == CONFIG_NAME:
            data = node.data or b""
            break
    if data is None:
        return []
    text = data.decode("cp932", "replace")
    warnings = []
    # Human's line reader treats both LF and Ctrl-Z as line terminators.
    for raw in text.replace("\x1a", "\n").split("\n"):
        line = raw.replace("\t", " ").rstrip("\r")
        low = line.lower()
        for kw, tmpl in CONFIG_WARNINGS.items():
            if not low.startswith(kw):
                continue
            rest = line[len(kw):]
            stripped = rest.lstrip(" ")
            if not stripped.startswith("="):
                continue
            value = stripped[1:].strip()
            warnings.append(tmpl.format(v=value))
            break
    return warnings


# ---------------------------------------------------------------- convert

def convert(src_bytes, boot, shell, shell_mtime):
    img = SourceImage(src_bytes)
    label, nodes = extract_tree(img)

    kept, dropped = [], []
    for node in nodes:
        if node.children is None and node.name11 in DROP_NAMES:
            dropped.append(node.name11)
        else:
            kept.append(node)
    if not dropped:
        raise ValueError("HUMAN.SYS / COMMAND.X not found in the root "
                         "directory - not a Human68k boot disk?")

    b = Builder(boot)
    if label is not None:
        b.root.append(bytes(label[:32]))
    stamp = fat_stamp(shell_mtime)
    cl = b.alloc_chain(shell)
    b.root.append(b.entry(SHELL_NAME, b"", 0x20, stamp, cl, len(shell)))
    for node in kept:
        b.add_node(b.root, node, 0)
    if len(b.root) > ROOT_ENTRIES:
        raise ValueError("too many files in the root directory")
    out = b.finish()
    return out, dropped, len(kept), scan_config(nodes)


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("input", type=Path)
    ap.add_argument("output", type=Path, nargs="?")
    base = Path(__file__).resolve().parent
    ap.add_argument("--boot", type=Path, default=base / "sys/boot.bin")
    ap.add_argument("--shell", type=Path, default=base / "sys/halfling.bin")
    args = ap.parse_args()

    boot = args.boot.read_bytes()
    if len(boot) != SECTOR:
        ap.error(f"boot sector must be {SECTOR} bytes: {args.boot}")
    shell_path = args.shell
    shell = shell_path.read_bytes()

    out_path = args.output or args.input.with_name(
        args.input.stem + "_halfling.xdf")
    try:
        out, dropped, kept, warnings = convert(
            args.input.read_bytes(), boot, shell,
            shell_path.stat().st_mtime)
    except ValueError as e:
        print(f"error: {args.input}: {e}", file=sys.stderr)
        return 1
    out_path.write_bytes(out)
    names = ", ".join(n.decode("cp932").strip() for n in dropped)
    print(f"{out_path}: wrote {len(out)} bytes "
          f"(dropped: {names}; kept {kept} root entries)")
    if warnings:
        print("警告: CONFIG.SYS の次の項目は Halfling68k では動作しません:")
        for w in warnings:
            print(f"  - {w}")


if __name__ == "__main__":
    sys.exit(main())
