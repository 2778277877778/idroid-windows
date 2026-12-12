#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Convert an iDroid rootfs ``.tar`` into a gzipped ``newc`` cpio initramfs.

Why: the Windows host has no ``mkfs.ext4``, so a persistent ext4 root disk has to be
built inside the VM (runtime/qemu/install-rootfs.ps1) - and the Alpine netboot
initramfs does not ship e2fsprogs, so that path needs extra packages from the network.
A cpio initramfs sidesteps all of it: the kernel unpacks the archive into rootfs (tmpfs)
and execs ``rdinit``, so the iDroid userland boots from RAM with no block filesystem.

Trade-offs, stated plainly:
  * the root is RAM-backed: writes are lost on poweroff (fine for validation, not for
    install/persistence - use the ext4 path for that)
  * hardlinks are materialised as separate files
  * size: the initramfs has to fit in guest RAM alongside the running system

Usage:
    python rootfs_to_cpio.py --tar runtime/vm/idroid-rootfs.tar \
        --out runtime/vm/idroid-rootfs.cpio.gz
"""

from __future__ import annotations

import argparse
import gzip
import json
import os
import sys
import tarfile

MAGIC = 0o070701
S_IFDIR, S_IFREG, S_IFLNK = 0o040000, 0o100000, 0o120000


def write_header(name: bytes, ino: int, mode: int, uid: int, gid: int, nlink: int,
                 mtime: int, size: int) -> bytes:
    # "newc" header: the 6-byte ASCII magic is NOT zero padded, every other field is
    # exactly 8 hex digits. Using %08x for the magic would emit 00070701 and the kernel
    # then reports "Initramfs unpacking failed: no cpio magic".
    fields = (ino, mode, uid, gid, nlink, mtime, size, 0, 0, 0, 0, len(name) + 1, 0)
    out = b"070701" + b"".join(b"%08x" % f for f in fields) + name + b"\0"
    return out + b"\0" * ((4 - (len(out) % 4)) % 4)


def pad4(n: int) -> bytes:
    return b"\0" * ((4 - (n % 4)) % 4)


def convert(tar_path: str, out_path: str, level: int = 6, strip_prefix: str = "") -> dict:
    stats = {"entries": 0, "dirs": 0, "files": 0, "symlinks": 0, "hardlinks_copied": 0,
             "bytes_out": 0, "unsafe_skipped": 0}
    tmp = out_path + ".tmp"
    os.makedirs(os.path.dirname(os.path.abspath(out_path)) or ".", exist_ok=True)
    ino = 0
    seen: set[str] = set()
    with tarfile.open(tar_path, "r") as tf, gzip.open(tmp, "wb", compresslevel=level) as out:
        for member in tf:
            name = member.name.replace("\\", "/")
            while name.startswith("./"):
                name = name[2:]
            name = name.lstrip("/")
            if not name or name == ".":
                continue
            parts = [p for p in name.split("/") if p not in ("", ".")]
            if any(p == ".." for p in parts):
                stats["unsafe_skipped"] += 1
                continue
            if strip_prefix and parts and parts[0] == strip_prefix:
                parts = parts[1:]
                if not parts:
                    continue
            name = "/".join(parts)
            if name in seen:
                continue
            seen.add(name)
            ino += 1
            enc = name.encode("utf-8", "surrogateescape")
            if member.isdir():
                stats["dirs"] += 1
                out.write(write_header(enc, ino, S_IFDIR | (member.mode & 0o7777),
                                       member.uid, member.gid, 2, int(member.mtime), 0))
            elif member.issym():
                stats["symlinks"] += 1
                target = member.linkname.encode("utf-8", "surrogateescape")
                out.write(write_header(enc, ino, S_IFLNK | (member.mode & 0o7777),
                                       member.uid, member.gid, 1, int(member.mtime),
                                       len(target)))
                out.write(target)
                out.write(pad4(len(target)))
            elif member.islnk():
                stats["hardlinks_copied"] += 1
                src = tf.extractfile(member)
                data = src.read() if src is not None else b""
                out.write(write_header(enc, ino, S_IFREG | (member.mode or 0o644) & 0o7777,
                                       member.uid, member.gid, 1, int(member.mtime),
                                       len(data)))
                out.write(data)
                out.write(pad4(len(data)))
            elif member.isfile():
                stats["files"] += 1
                size = member.size
                out.write(write_header(enc, ino, S_IFREG | (member.mode & 0o7777),
                                       member.uid, member.gid, 1, int(member.mtime), size))
                src = tf.extractfile(member)
                written = 0
                if src is not None:
                    while True:
                        block = src.read(1 << 20)
                        if not block:
                            break
                        out.write(block)
                        written += len(block)
                if written != size:          # keep the archive coherent
                    stats["truncated"] = stats.get("truncated", 0) + 1
                out.write(pad4(size))
            else:
                # device/fifo nodes: skip, they cannot be represented usefully here
                continue
            stats["entries"] += 1
        ino += 1
        out.write(write_header(b"TRAILER!!!", 0, 0, 0, 0, 1, 0, 0))
    os.replace(tmp, out_path)
    stats["bytes_out"] = os.path.getsize(out_path)
    stats["tar"] = os.path.abspath(tar_path)
    stats["out"] = os.path.abspath(out_path)
    return stats


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--tar", required=True, help="rootfs tar produced by oci.py pull")
    ap.add_argument("--out", required=True, help="output .cpio.gz (kernel initramfs)")
    ap.add_argument("--level", type=int, default=6, help="gzip level")
    ap.add_argument("--strip-prefix", default="", help="drop this leading path component")
    ap.add_argument("--json-out", default=None)
    args = ap.parse_args(argv)
    if not os.path.exists(args.tar):
        print(json.dumps({"ok": False, "error": f"missing {args.tar}"}, indent=2))
        return 1
    try:
        stats = convert(args.tar, args.out, args.level, args.strip_prefix)
    except (OSError, tarfile.TarError) as exc:
        print(json.dumps({"ok": False, "error": f"{type(exc).__name__}: {exc}"}, indent=2))
        return 1
    payload = {"ok": stats["entries"] > 0, **stats}
    if args.json_out:
        with open(args.json_out, "w", encoding="utf-8") as f:
            json.dump(payload, f, indent=2)
    print(json.dumps(payload, indent=2))
    return 0 if payload["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
