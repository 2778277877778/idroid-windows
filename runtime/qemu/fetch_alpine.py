#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Fetch the Alpine aarch64 ``virt`` netboot triplet for the iDroid QEMU runtime.

The QEMU runtime needs three files to reach a working arm64 Linux:

* ``vmlinuz-virt``   - the arm64 Linux kernel image (6.12.x in v3.22, so ``prctl``
                       PAC support and LSE atomics are present, see PORTING_AUDIT)
* ``initramfs-virt`` - Alpine's RAM userspace (busybox + apk + mkfs/mount)
* ``modloop-virt``   - the loadable kernel modules (squashfs, served to the
                       initramfs by the guest itself or pointed at via HTTP)

Mirrors are tried in order and every file is verified against the size reported
by the first mirror plus a SHA-256 recorded in the JSON summary. Alpine's netboot
directory publishes no upstream checksums, so the recorded hash is what *we*
downloaded, not an upstream-signed value; that is stated in the summary.

Usage:
    python fetch_alpine.py --dest runtime/vm --version v3.22 --flavour virt
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import sys
import time
import urllib.error
import urllib.request

UA = {"User-Agent": "idroid-win-alpine/1.0"}

MIRRORS = [
    "https://mirrors.tuna.tsinghua.edu.cn/alpine",
    "https://mirrors.ustc.edu.cn/alpine",
    "https://mirror.sjtu.edu.cn/alpine",
    "https://dl-cdn.alpinelinux.org/alpine",
]

FILES = ["vmlinuz-{flavour}", "initramfs-{flavour}", "modloop-{flavour}"]


def log(msg: str) -> None:
    sys.stderr.write(msg + "\n")
    sys.stderr.flush()


def human(n: float) -> str:
    for unit in ("B", "KiB", "MiB", "GiB"):
        if abs(n) < 1024 or unit == "GiB":
            return f"{n:.1f} {unit}"
        n /= 1024.0
    return f"{n:.1f} GiB"


def sha256_file(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def head_size(url: str) -> int | None:
    try:
        req = urllib.request.Request(url, headers=UA, method="HEAD")
        with urllib.request.urlopen(req, timeout=25) as r:
            raw = r.headers.get("Content-Length")
            return int(raw) if raw is not None else None
    except (urllib.error.URLError, urllib.error.HTTPError, TimeoutError, OSError):
        return None


def download(url: str, dest: str, expect_size: int | None = None,
             timeout: float = 180.0) -> dict:
    part = dest + ".part"
    os.makedirs(os.path.dirname(os.path.abspath(dest)) or ".", exist_ok=True)
    have = os.path.getsize(part) if os.path.exists(part) else 0
    if expect_size is not None and have > expect_size:
        os.remove(part)
        have = 0
    t0 = time.time()
    headers = dict(UA)
    if have:
        headers["Range"] = f"bytes={have}-"
    req = urllib.request.Request(url, headers=headers)
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        if resp.status == 200 and have:
            have = 0
        mode = "ab" if have else "wb"
        h = hashlib.sha256()
        if have:
            with open(part, "rb") as f:
                for chunk in iter(lambda: f.read(1 << 20), b""):
                    h.update(chunk)
        last = time.time()
        last_bytes = have
        with open(part, mode) as f:
            while True:
                chunk = resp.read(1 << 20)
                if not chunk:
                    break
                f.write(chunk)
                h.update(chunk)
                have += len(chunk)
                now = time.time()
                if now - last >= 3:
                    log(f"    {os.path.basename(dest)} {human(have)} "
                        f"{human((have - last_bytes) / max(1e-6, now - last))}/s")
                    last, last_bytes = now, have
    size = os.path.getsize(part)
    if expect_size is not None and size != expect_size:
        raise RuntimeError(f"short download: {size} != {expect_size}")
    os.replace(part, dest)
    return {
        "path": os.path.abspath(dest),
        "bytes": size,
        "sha256": h.hexdigest(),
        "seconds": round(time.time() - t0, 1),
        "url": url,
    }


def fetch(dest: str, version: str, flavour: str, mirror_override: str | None = None,
          json_out: str | None = None) -> dict:
    os.makedirs(dest, exist_ok=True)
    subdir = f"v{version}/releases/aarch64/netboot" if not version.startswith("v") \
        else f"{version}/releases/aarch64/netboot"
    mirrors = [mirror_override] if mirror_override else MIRRORS

    summary: dict = {
        "alpine_version": version,
        "flavour": flavour,
        "dest": os.path.abspath(dest),
        "mirror": None,
        "files": {},
        "ok": False,
        "checksum_provenance":
            "sha256 computed on the downloaded bytes; the Alpine netboot directory "
            "publishes no upstream checksum file, so these are integrity records, "
            "not upstream signatures",
    }
    errors: list[str] = []
    for mirror in mirrors:
        base = f"{mirror}/{subdir}/"
        try:
            log(f"[alpine] trying {base}")
            probe = head_size(base + FILES[0].format(flavour=flavour))
            if probe is None:
                raise RuntimeError("HEAD failed for vmlinuz")
            files = {}
            for pattern in FILES:
                name = pattern.format(flavour=flavour)
                url = base + name
                size = head_size(url)
                log(f"[alpine] {name} {human(size or 0)}")
                info = download(url, os.path.join(dest, name), expect_size=size)
                files[name] = info
            summary["files"] = files
            summary["mirror"] = mirror
            summary["ok"] = True
            break
        except Exception as exc:  # noqa: BLE001 - any mirror failure moves on
            errors.append(f"{mirror}: {type(exc).__name__}: {exc}")
            log(f"[alpine] ! {mirror} failed: {exc}")
    if not summary["ok"]:
        summary["errors"] = errors
    if json_out:
        with open(json_out, "w", encoding="utf-8") as f:
            json.dump(summary, f, indent=2)
    return summary


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--dest", required=True, help="directory for kernel/initramfs/modloop")
    ap.add_argument("--version", default="v3.22")
    ap.add_argument("--flavour", default="virt")
    ap.add_argument("--mirror", default=None, help="override the mirror root")
    ap.add_argument("--json-out", default=None)
    args = ap.parse_args(argv)
    s = fetch(args.dest, args.version, args.flavour, args.mirror, args.json_out)
    print(json.dumps(s, indent=2))
    return 0 if s["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
