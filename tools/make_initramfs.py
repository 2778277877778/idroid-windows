#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Repack Alpine's initramfs with an init that mounts the ext4 iDroid root and chroots.

Usage: make_initramfs.py BASE_INITRAMFS OUT_INITRAMFS INIT_SCRIPT \
           [--modules-dir DIR --module NAME ...]

The base is gzip-compressed newc cpio. All entries are kept; /init is replaced. Kernel
modules named with --module are copied to /modules/<name>.ko inside the initramfs so the
init can insmod the virtio/ext4 stack without mounting the Alpine modloop first.
"""
import argparse, gzip, os, struct, sys

HDR = struct.Struct("6s8s8s8s8s8s8s8s8s8s8s8s8s8s")
MAGIC = b"070701"

def read_cpio(data):
    entries = []
    pos = 0
    while pos + 110 <= len(data):
        fields = HDR.unpack_from(data, pos)
        if fields[0] != MAGIC:
            raise SystemExit(f"bad cpio magic at {pos}: {fields[0]!r}")
        v = [int(x, 16) for x in fields[1:]]
        (ino, mode, uid, gid, nlink, mtime, size, devmaj, devmin,
         rdevmaj, rdevmin, namesize, check) = v
        pos += 110
        name = data[pos:pos + namesize - 1].decode("utf-8", "replace")
        pos += namesize
        pos = (pos + 3) & ~3
        body = data[pos:pos + size]
        pos += size
        pos = (pos + 3) & ~3
        if name == "TRAILER!!!":
            break
        entries.append({
            "name": name, "ino": ino, "mode": mode, "uid": uid, "gid": gid,
            "nlink": nlink, "mtime": mtime, "devmaj": devmaj, "devmin": devmin,
            "rdevmaj": rdevmaj, "rdevmin": rdevmin, "check": check, "data": body,
        })
    return entries

def write_cpio(entries):
    out = bytearray()
    for e in entries:
        name = e["name"].encode() + b"\0"
        fields = [MAGIC,
                  f"{e['ino']:08x}".encode(), f"{e['mode']:08x}".encode(),
                  f"{e['uid']:08x}".encode(), f"{e['gid']:08x}".encode(),
                  f"{e['nlink']:08x}".encode(), f"{e['mtime']:08x}".encode(),
                  f"{len(e['data']):08x}".encode(),
                  f"{e['devmaj']:08x}".encode(), f"{e['devmin']:08x}".encode(),
                  f"{e['rdevmaj']:08x}".encode(), f"{e['rdevmin']:08x}".encode(),
                  f"{len(name):08x}".encode(), b"00000000"]
        out += HDR.pack(*fields)
        out += name
        # The header is 110 bytes (2 mod 4), so the name's padding depends on the header
        # length too: the next header must start on a 4-byte boundary from the archive base.
        out += b"\0" * ((4 - (110 + len(name)) % 4) % 4)
        out += e["data"]
        out += b"\0" * ((4 - len(e["data"]) % 4) % 4)
    name = b"TRAILER!!!\0"
    fields = [MAGIC] + [b"00000000"] * 11 + [f"{len(name):08x}".encode(), b"00000000"]
    out += HDR.pack(*fields) + name
    out += b"\0" * ((4 - (110 + len(name)) % 4) % 4)
    return bytes(out)

def find_module(root, name):
    for dirpath, _, files in os.walk(root):
        if name + ".ko" in files:
            return os.path.join(dirpath, name + ".ko")
        if name + ".ko.zst" in files:
            return os.path.join(dirpath, name + ".ko.zst")
    return None

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("base")
    ap.add_argument("out")
    ap.add_argument("init")
    ap.add_argument("--modules-dir", default="")
    ap.add_argument("--module", action="append", default=[])
    ap.add_argument("--add", action="append", default=[], help="host=dest")
    args = ap.parse_args()

    raw = gzip.open(args.base, "rb").read()
    entries = read_cpio(raw)
    init = open(args.init, "rb").read()
    found = False
    for e in entries:
        if e["name"] == "init":
            e["data"] = init
            e["mode"] = 0o100755
            found = True
    if not found:
        entries.insert(0, {"name": "init", "ino": 1, "mode": 0o100755, "uid": 0, "gid": 0,
                           "nlink": 1, "mtime": 0, "devmaj": 0, "devmin": 0,
                           "rdevmaj": 0, "rdevmin": 0, "check": 0, "data": init})
    if args.modules_dir:
        entries = [e for e in entries if not e["name"].startswith("modules/")]
        if not any(e["name"] == "modules" for e in entries):
            entries.append({"name": "modules", "ino": 8999, "mode": 0o040755, "uid": 0,
                            "gid": 0, "nlink": 2, "mtime": 0, "devmaj": 0, "devmin": 0,
                            "rdevmaj": 0, "rdevmin": 0, "check": 0, "data": b""})
        for name in args.module:
            path = find_module(args.modules_dir, name)
            if not path:
                print(f"warning: module {name} not found under {args.modules_dir}", file=sys.stderr)
                continue
            data = open(path, "rb").read()
            entries.append({"name": f"modules/{name}.ko", "ino": 9000 + len(entries),
                            "mode": 0o100644, "uid": 0, "gid": 0, "nlink": 1, "mtime": 0,
                            "devmaj": 0, "devmin": 0, "rdevmaj": 0, "rdevmin": 0,
                            "check": 0, "data": data})
            print(f"module {name}: {len(data)} bytes")
    for spec in args.add:
        host, dest = spec.split("=", 1) if "=" in spec else (spec, "/" + os.path.basename(spec))
        dest = dest.lstrip("/")
        data = open(host, "rb").read()
        entries.append({"name": dest, "ino": 9500 + len(entries), "mode": 0o100755,
                        "uid": 0, "gid": 0, "nlink": 1, "mtime": 0, "devmaj": 0,
                        "devmin": 0, "rdevmaj": 0, "rdevmin": 0, "check": 0, "data": data})
        print(f"add {host} -> /{dest}: {len(data)} bytes")
    blob = write_cpio(entries)
    with gzip.open(args.out, "wb", compresslevel=9) as f:
        f.write(blob)
    print(f"{args.out}: {len(entries)} entries, {len(blob)} bytes cpio, {os.path.getsize(args.out)} gz")

if __name__ == "__main__":
    main()
