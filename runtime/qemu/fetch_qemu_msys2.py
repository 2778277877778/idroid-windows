#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Acquire an unpacked Windows x86_64 QEMU from MSYS2 mirrors (user scope, no installer).

The official Windows QEMU channel is ``qemu.weilnetz.de`` (a ~196 MiB NSIS installer
that this machine pulls at ~11 KiB/s) and winget/scoop merely point at the same host.
MSYS2 mirrors carry the same QEMU (built with mingw-w64, version 11.x) as a
``.pkg.tar.zst`` that is 10-20x faster to fetch from this network, and a pacman
package is trivially unpackable - no installer, no registry, nothing system-wide.

Rather than pulling pacman's full declared dependency closure (145 packages / 236 MiB
compressed / 2.2 GiB expanded, and it drags in GTK, gstreamer, librsvg...), this tool
follows the *real* DLL imports of the extracted binaries: QEMU is one process, so the
set of DLLs it can load is exactly its static import closure plus whatever modules its
``-nographic`` path pulls in. That keeps the download to a small fraction of the
closure and is still deterministic.

Usage:
    python fetch_qemu_msys2.py --dest runtime/qemu/vendor/msys2 [--json-out report.json]
    python fetch_qemu_msys2.py --dest ... --verify-only      # just run --version

Exit code 0 only when ``qemu-system-aarch64.exe --version`` actually ran.
"""

from __future__ import annotations

import argparse
import hashlib
import io
import json
import os
import platform
import re
import shutil
import struct
import subprocess
import sys
import tarfile
import time
import urllib.error
import urllib.request

try:
    from compression import zstd as _zstd
except Exception:  # pragma: no cover
    _zstd = None

UA = {"User-Agent": "idroid-win-qemu-fetch/1.0"}

MIRRORS = [
    "https://mirrors.tuna.tsinghua.edu.cn/msys2/mingw/ucrt64/",
    "https://mirror.sjtu.edu.cn/msys2/mingw/ucrt64/",
    "https://mirrors.ustc.edu.cn/msys2/mingw/ucrt64/",
    "https://mirrors.bfsu.edu.cn/msys2/mingw/ucrt64/",
    "https://repo.msys2.org/mingw/ucrt64/",
]

# Packages we always want: the aarch64 system emulator plus its shared data and qemu-img.
ROOT_PACKAGES = [
    "mingw-w64-ucrt-x86_64-qemu",
    "mingw-w64-ucrt-x86_64-qemu-common",
    "mingw-w64-ucrt-x86_64-qemu-image-util",
]

# QEMU loads several libraries with LoadLibrary/dlopen at startup instead of linking
# against them, so a PE import walk cannot see them. Missing ones surface as the
# Windows loader's modal dialog - which looks exactly like a hang: the first observed
# case was "Failed loading SDL3 library." while running `qemu-system-aarch64 --version`.
# SDL3 is therefore provisioned explicitly. Further entries here are only needed if a
# run reports another missing library (qemu-system-aarch64 -display help is a quick probe).
DYNAMIC_RUNTIME_PACKAGES = [
    "mingw-w64-ucrt-x86_64-sdl3",
]

# Windows/mingw system DLLs are never shipped by the msys2 ucrt64 repo.
SYSTEM_DLL = re.compile(
    r"^(ntdll|kernel32|kernelbase|user32|gdi32|advapi32|ole32|oleaut32|shell32|ws2_32|"
    r"mswsock|ucrtbase|msvcrt|msvcp140|vcruntime140|bcrypt|ncrypt|crypt32|iphlpapi|"
    r"userenv|version|winmm|dbghelp|setupapi|cfgmgr32|powrprof|psapi|shlwapi|comctl32|"
    r"comdlg32|dwmapi|secur32|dnsapi|netapi32|wtsapi32|oleacc|uxtheme|imm32|msimg32|"
    r"rpcrt4|avrt|mfplat|mfuuid|dxgi|d3d9|d3d11|d3d12|d2d1|opengl32|glu32|winhttp|"
    r"wininet|urlmon|pdh|fltlib|wevtapi|ntdsapi|wldap32|mpr|authz|sensorsapi|"
    r"api-ms-win-.*|ext-ms-.*|ntdll_ws2_32)$",
    re.IGNORECASE,
)


def log(msg: str) -> None:
    sys.stderr.write(msg + "\n")
    sys.stderr.flush()


def human(n: float) -> str:
    for unit in ("B", "KiB", "MiB", "GiB"):
        if abs(n) < 1024 or unit == "GiB":
            return f"{n:.1f} {unit}"
        n /= 1024.0
    return f"{n:.1f} GiB"


class FetchError(RuntimeError):
    pass


# --------------------------------------------------------------------------- #
# HTTP with resume + progress
# --------------------------------------------------------------------------- #
def http_get(url: str, dest: str, expect_sha256: str | None = None,
             expect_size: int | None = None, progress: bool = True) -> str:
    if os.path.exists(dest):
        if expect_sha256 is None or sha256_file(dest) == expect_sha256:
            return dest
    part = dest + ".part"
    os.makedirs(os.path.dirname(os.path.abspath(dest)) or ".", exist_ok=True)
    have = os.path.getsize(part) if os.path.exists(part) else 0
    if expect_size is not None and have > expect_size:
        os.remove(part)
        have = 0
    attempt = 0
    while True:
        attempt += 1
        headers = dict(UA)
        if have:
            headers["Range"] = f"bytes={have}-"
        t0 = time.time()
        last = t0
        last_bytes = have
        try:
            req = urllib.request.Request(url, headers=headers)
            resp = urllib.request.urlopen(req, timeout=60)
        except urllib.error.HTTPError as exc:
            if exc.code == 416 and have:
                os.remove(part)
                have = 0
                continue
            raise FetchError(f"{url} -> HTTP {exc.code}") from exc
        except (urllib.error.URLError, TimeoutError, OSError) as exc:
            if attempt >= 4:
                raise FetchError(f"{url} unreachable: {exc}") from exc
            time.sleep(2 * attempt)
            continue
        if resp.status == 200 and have:
            have = 0
        h = hashlib.sha256()
        if have:
            with open(part, "rb") as f:
                for chunk in iter(lambda: f.read(1 << 20), b""):
                    h.update(chunk)
        with open(part, "ab" if have else "wb") as f:
            while True:
                chunk = resp.read(1 << 20)
                if not chunk:
                    break
                f.write(chunk)
                h.update(chunk)
                have += len(chunk)
                now = time.time()
                if progress and now - last >= 3:
                    rate = (have - last_bytes) / max(1e-6, now - last)
                    pct = f"{have * 100.0 / expect_size:.0f}%" if expect_size else "?"
                    log(f"    {os.path.basename(dest)} {human(have)} "
                        f"({pct}) {human(rate)}/s")
                    last, last_bytes = now, have
        digest = h.hexdigest()
        if expect_sha256 is None or digest == expect_sha256:
            os.replace(part, dest)
            return dest
        if expect_size is not None and have < expect_size / 2:
            log(f"  ! short transfer ({human(have)}/{human(expect_size)}), resuming")
            continue
        raise FetchError(f"{url}: sha256 mismatch ({digest[:16]}… != {expect_sha256[:16]}…)")


def http_bytes(url: str, timeout: int = 60) -> bytes:
    req = urllib.request.Request(url, headers=UA)
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read()


def sha256_file(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


# --------------------------------------------------------------------------- #
# pacman metadata (ucrt64.db / ucrt64.files are zstd-compressed tarballs)
# --------------------------------------------------------------------------- #
def _open_compressed(path: str):
    with open(path, "rb") as probe:
        magic = probe.read(4)
    if magic == b"\x28\xb5\x2f\xfd":
        if _zstd is None:
            raise FetchError("repo metadata is zstd-compressed; CPython 3.14+ is required")
        return _zstd.open(path, "rb")
    if magic[:2] == b"\x1f\x8b":
        import gzip
        return gzip.open(path, "rb")
    return open(path, "rb")


def parse_db(path: str) -> dict[str, dict]:
    pkgs: dict[str, dict] = {}
    with tarfile.open(fileobj=_open_compressed(path), mode="r|") as tf:
        for member in tf:
            if not member.name.endswith("/desc"):
                continue
            f = tf.extractfile(member)
            if f is None:
                continue
            text = f.read().decode("utf-8", "replace")
            d: dict[str, str] = {}
            key = None
            for line in text.splitlines():
                if line.startswith("%") and line.endswith("%") and len(line) > 2:
                    key = line.strip("%")
                    d[key] = ""
                elif key:
                    d[key] = f"{d[key]}\n{line}".strip() if d[key] else line.strip()
            name = d.get("NAME")
            if not name:
                continue
            d["depends_list"] = [x.strip() for x in d.get("DEPENDS", "").splitlines() if x.strip()]
            d["provides_list"] = [x.strip() for x in d.get("PROVIDES", "").splitlines() if x.strip()]
            pkgs[name] = d
    if not pkgs:
        raise FetchError(f"{path}: no package descriptors parsed")
    return pkgs


def parse_files(path: str, pkgs: dict[str, dict]) -> dict[str, list[str]]:
    """package -> ['ucrt64/bin/foo.dll', ...] from ``ucrt64.files``.

    Pacman's ``.files`` entries are named ``<name>-<pkgver>-<pkgrel>/files`` and carry
    only a ``%FILES%`` body, so the package name has to be recovered from the member
    directory. We match it against the db names instead of parsing a version suffix.
    """
    out: dict[str, list[str]] = {}
    names_by_len = sorted(pkgs.keys(), key=len, reverse=True)
    with tarfile.open(fileobj=_open_compressed(path), mode="r|") as tf:
        for member in tf:
            if not member.name.endswith("/files"):
                continue
            folder = member.name.split("/")[0]
            name = None
            for candidate in names_by_len:
                if folder == candidate or folder.startswith(candidate + "-"):
                    name = candidate
                    break
            if name is None:
                continue
            f = tf.extractfile(member)
            if f is None:
                continue
            entries: list[str] = []
            for line in f.read().decode("utf-8", "replace").splitlines():
                s = line.strip()
                if not s or (s.startswith("%") and s.endswith("%")):
                    continue
                entries.append(s)
            out[name] = entries
    return out


# Files land under "<prefix>/bin" where prefix is "ucrt64" for the UCRT64 environment.
BIN_PREFIXES = ("ucrt64/bin/", "mingw64/bin/")


def basename_index(filemap: dict[str, list[str]]) -> dict[str, str]:
    """lowercase DLL basename -> owning package (first wins)."""
    idx: dict[str, str] = {}
    for pkg, files in filemap.items():
        for entry in files:
            low = entry.lower()
            if not low.endswith(".dll"):
                continue
            if not low.startswith(BIN_PREFIXES):
                continue
            base = low.rsplit("/", 1)[-1]
            idx.setdefault(base, pkg)
    return idx


def find_bin_dir(dest: str) -> str:
    for prefix in BIN_PREFIXES:
        candidate = os.path.join(dest, *prefix.rstrip("/").split("/"))
        if os.path.isdir(candidate):
            return candidate
    return os.path.join(dest, "ucrt64", "bin")


# --------------------------------------------------------------------------- #
# minimal PE import reader
# --------------------------------------------------------------------------- #
def pe_imports(path: str, delay_load: bool = False) -> set[str]:
    """Return the DLL names this PE image statically imports (best effort).

    ``delay_load`` adds the delay-load directory: those libraries are optional by
    construction (the loader only maps them when the feature is first used), and
    following them drags in QEMU's entire GTK/pixman/python/boost plugin world for
    a ``-nographic`` run that never touches it.
    """
    try:
        with open(path, "rb") as f:
            data = f.read()
    except OSError:
        return set()
    try:
        if data[:2] != b"MZ":
            return set()
        e_lfanew = struct.unpack_from("<I", data, 0x3C)[0]
        if data[e_lfanew:e_lfanew + 4] != b"PE\0\0":
            return set()
        coff = e_lfanew + 4
        num_sections, = struct.unpack_from("<H", data, coff + 2)
        opt_size, = struct.unpack_from("<H", data, coff + 16)
        opt = coff + 20
        magic, = struct.unpack_from("<H", data, opt)
        if magic == 0x20B:      # PE32+
            num_dirs_off, dirs_off = opt + 108, opt + 112
        elif magic == 0x10B:    # PE32
            num_dirs_off, dirs_off = opt + 92, opt + 96
        else:
            return set()
        num_dirs, = struct.unpack_from("<I", data, num_dirs_off)
        sections = []
        sec = opt + opt_size
        for i in range(num_sections):
            base = sec + i * 40
            vsize, vaddr, rawsize, rawptr = struct.unpack_from("<IIII", data, base + 8)
            sections.append((vaddr, max(vsize, rawsize), rawptr))
        if not sections:
            return set()

        def rva_to_off(rva: int) -> int | None:
            for vaddr, size, rawptr in sections:
                if vaddr <= rva < vaddr + size:
                    return rawptr + (rva - vaddr)
            return None

        names: set[str] = set()
        dirs = (1, 13) if delay_load else (1,)
        for dir_idx in dirs:          # imports (+ optionally delay-load imports)
            if num_dirs <= dir_idx:
                continue
            rva, size = struct.unpack_from("<II", data, dirs_off + dir_idx * 8)
            if not rva:
                continue
            off = rva_to_off(rva)
            if off is None:
                continue
            for i in range(4096):
                desc = off + i * 20
                if desc + 20 > len(data):
                    break
                fields = struct.unpack_from("<IIIII", data, desc)
                if not any(fields[:4]):
                    break
                name_rva = fields[3]
                if not name_rva:
                    continue
                noff = rva_to_off(name_rva)
                if noff is None:
                    continue
                end = data.find(b"\0", noff, noff + 256)
                if end < 0:
                    continue
                raw = data[noff:end].decode("ascii", "replace").split("\\")[-1]
                if raw:
                    names.add(raw)
        return names
    except (struct.error, IndexError, ValueError):
        return set()


# --------------------------------------------------------------------------- #
# package extraction
# --------------------------------------------------------------------------- #
def extract_pkg(pkg_path: str, dest: str, prefix: str = "") -> list[str]:
    """Extract a .pkg.tar.zst under ``dest``; return the extracted relative names."""
    written: list[str] = []
    os.makedirs(dest, exist_ok=True)
    with tarfile.open(fileobj=_open_compressed(pkg_path), mode="r|") as tf:
        for member in tf:
            name = member.name
            if name.startswith("./"):
                name = name[2:]
            if not name or name in (".", "/"):
                continue
            if name.startswith(".PKGINFO") or name.startswith(".BUILDINFO") or \
                    name.startswith(".INSTALL") or name.startswith(".MTREE"):
                continue
            norm = name.replace("\\", "/")
            if norm.startswith("/") or ".." in norm.split("/"):
                continue
            target = os.path.join(dest, *norm.split("/"))
            if member.isdir():
                os.makedirs(target, exist_ok=True)
                continue
            if member.issym():
                # MSYS2 ucrt64 packages occasionally carry symlinks; on NTFS we copy
                # the target if it already exists, else leave a note.
                link = os.path.join(os.path.dirname(target), member.linkname)
                try:
                    if os.path.isfile(link):
                        os.makedirs(os.path.dirname(target), exist_ok=True)
                        shutil.copy2(link, target)
                        written.append(norm)
                except OSError:
                    pass
                continue
            if member.islnk():
                src = os.path.join(dest, *member.linkname.replace("\\", "/").split("/"))
                try:
                    os.makedirs(os.path.dirname(target), exist_ok=True)
                    if os.path.isfile(src):
                        shutil.copy2(src, target)
                        written.append(norm)
                except OSError:
                    pass
                continue
            if not member.isfile():
                continue
            os.makedirs(os.path.dirname(target) or dest, exist_ok=True)
            src = tf.extractfile(member)
            if src is None:
                continue
            try:
                with open(target, "wb") as out:
                    shutil.copyfileobj(src, out)
                written.append(norm)
            except OSError as exc:
                log(f"  ! could not write {norm}: {exc}")
    return written


# --------------------------------------------------------------------------- #
# main resolution loop
# --------------------------------------------------------------------------- #
def pick_mirror(cache_dir: str) -> tuple[str, dict[str, dict], dict[str, list[str]]]:
    errors = []
    for base in MIRRORS:
        try:
            log(f"[msys2] probing {base}")
            t0 = time.time()
            db_path = os.path.join(cache_dir, "ucrt64.db")
            files_path = os.path.join(cache_dir, "ucrt64.files")
            http_get(base + "ucrt64.db", db_path, progress=False)
            http_get(base + "ucrt64.files", files_path, progress=False)
            pkgs = parse_db(db_path)
            filemap = parse_files(files_path, pkgs)
            log(f"[msys2] {base} ok: {len(pkgs)} packages, {len(filemap)} file lists, "
                f"{time.time() - t0:.1f}s, db={human(os.path.getsize(db_path))}")
            return base, pkgs, filemap
        except (FetchError, tarfile.TarError, OSError) as exc:
            errors.append(f"{base}: {exc}")
            log(f"[msys2] ! {base} failed: {exc}")
    raise FetchError("no MSYS2 mirror usable:\n  " + "\n  ".join(errors))


def resolve_package(pkgs: dict[str, dict], wanted: str) -> str | None:
    if wanted in pkgs:
        return wanted
    # strip version constraint, then consult PROVIDES
    bare = wanted.split("=")[0].split("<")[0].split(">")[0]
    if bare in pkgs:
        return bare
    for name, d in pkgs.items():
        for prov in d.get("provides_list", []):
            if prov.split("=")[0] == bare:
                return name
    return None


def fetch_qemu(dest: str, cache_dir: str, json_out: str | None = None) -> dict:
    if platform.system() != "Windows":
        raise FetchError("this provisioning path targets Windows x86_64 hosts")
    if platform.machine().lower() not in ("amd64", "x86_64"):
        raise FetchError(f"unsupported host architecture {platform.machine()}")

    report: dict = {
        "strategy": "msys2-ucrt64-import-closure",
        "dest": os.path.abspath(dest),
        "mirror": None,
        "packages": [],
        "download_bytes": 0,
        "unresolved_dlls": [],
        "roots": list(ROOT_PACKAGES),
        "ok": False,
    }
    t_start = time.time()
    base, pkgs, filemap = pick_mirror(cache_dir)
    report["mirror"] = base
    owner = basename_index(filemap)

    bin_dir = find_bin_dir(dest)
    os.makedirs(bin_dir, exist_ok=True)

    present: set[str] = {x.lower() for x in os.listdir(bin_dir)}
    queue: list[str] = []
    for root in ROOT_PACKAGES:
        resolved = resolve_package(pkgs, root)
        if not resolved:
            raise FetchError(f"package {root} not found in {base}")
        queue.append(resolved)
    report["dynamic_packages"] = []
    for extra in DYNAMIC_RUNTIME_PACKAGES:
        resolved = resolve_package(pkgs, extra)
        if resolved:
            queue.append(resolved)
            report["dynamic_packages"].append(resolved)
        else:
            log(f"  ! dynamic runtime package {extra} not present in {base}")

    seen: set[str] = set()
    scanned: set[str] = set()
    pkg_dir = os.path.join(cache_dir, "pkgs")
    os.makedirs(pkg_dir, exist_ok=True)

    while queue:
        pkg = queue.pop(0)
        if pkg in seen:
            continue
        seen.add(pkg)
        meta = pkgs[pkg]
        filename = meta.get("FILENAME")
        if not filename:
            log(f"  ! {pkg} has no FILENAME in the db, skipping")
            continue
        url = base + filename
        dest_pkg = os.path.join(pkg_dir, filename)
        size = int(meta.get("CSIZE") or 0) or None
        sha = (meta.get("SHA256SUM") or "").strip() or None
        log(f"[msys2] {pkg} {human(size or 0)}")
        try:
            http_get(url, dest_pkg, expect_sha256=sha, expect_size=size)
        except FetchError as exc:
            log(f"  ! {pkg}: {exc}")
            report["unresolved_dlls"].append(f"package download failed: {pkg}")
            continue
        report["download_bytes"] += os.path.getsize(dest_pkg)
        extract_pkg(dest_pkg, dest)
        report["packages"].append({"name": pkg, "version": meta.get("VERSION"),
                                   "bytes": size, "sha256": sha})
        for name in os.listdir(bin_dir):
            low = name.lower()
            # ``scanned`` is the guard, not ``present``: on a re-run every root binary
            # already exists, and skipping it would silently drop its whole dependency
            # subtree.
            if low in scanned:
                continue
            if not (low.endswith(".exe") or low.endswith(".dll")):
                continue
            scanned.add(low)
            for imp in pe_imports(os.path.join(bin_dir, name)):
                ilow = imp.lower()
                if SYSTEM_DLL.match(ilow) or ilow in present:
                    continue
                provider = owner.get(ilow)
                if provider is None:
                    if f"{imp}" not in report["unresolved_dlls"]:
                        report["unresolved_dlls"].append(imp)
                    continue
                prov = resolve_package(pkgs, provider)
                if prov and prov not in seen:
                    queue.append(prov)
            present.add(low)

    exe = os.path.join(bin_dir, "qemu-system-aarch64.exe")
    report["exe"] = os.path.abspath(exe) if os.path.exists(exe) else None
    report["qemu_img"] = os.path.abspath(os.path.join(bin_dir, "qemu-img.exe")) \
        if os.path.exists(os.path.join(bin_dir, "qemu-img.exe")) else None
    report["download_bytes"] = sum(os.path.getsize(os.path.join(pkg_dir, f))
                                   for f in os.listdir(pkg_dir)) if os.path.isdir(pkg_dir) else 0
    report["package_count"] = len(report["packages"])
    report["duration_seconds"] = round(time.time() - t_start, 1)

    if exe:
        report["missing_static_imports"] = missing_static_imports(exe, bin_dir)
        if report["missing_static_imports"]:
            log("[msys2] ! unresolved static imports: "
                + ", ".join(report["missing_static_imports"]))
            report["error"] = ("unresolved static imports: "
                               + ", ".join(report["missing_static_imports"]))
        else:
            version = probe_version(exe)
            report["version"] = version
            report["ok"] = version is not None and "QEMU emulator version" in version
    if not report["ok"] and "error" not in report:
        report["error"] = "qemu-system-aarch64.exe did not run"
    if json_out:
        with open(json_out, "w", encoding="utf-8") as f:
            json.dump(report, f, indent=2)
    return report


def missing_static_imports(exe: str, bin_dir: str) -> list[str]:
    """Static imports of ``exe`` that are neither system DLLs nor present next to it.

    Running the binary to find out is unreliable: Windows raises a modal loader
    dialog (which looks like a hang) instead of failing the process, so the loader
    decision is reproduced here first.
    """
    present = {f.lower() for f in os.listdir(bin_dir)}
    missing: list[str] = []
    for imp in sorted(pe_imports(exe)):
        low = imp.lower()
        if SYSTEM_DLL.match(low) or low in present:
            continue
        missing.append(imp)
    return missing


def probe_version(exe: str) -> str | None:
    kwargs: dict = {"capture_output": True, "text": True, "timeout": 45}
    if os.name == "nt":
        # CREATE_NO_WINDOW keeps a console-less parent from spawning a visible one;
        # it does not suppress the loader's missing-DLL dialog, which is why the
        # caller checks missing_static_imports() first.
        kwargs["creationflags"] = 0x08000000
    try:
        p = subprocess.run([exe, "--version"], **kwargs)
        return (p.stdout or "") + (p.stderr or "")
    except subprocess.TimeoutExpired:
        log(f"  ! {os.path.basename(exe)} --version did not return in 45s")
        return None
    except (OSError, subprocess.SubprocessError) as exc:
        log(f"  ! {os.path.basename(exe)} --version failed: {exc}")
        return None


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--dest", required=True, help="unpacked QEMU directory (user scope)")
    ap.add_argument("--cache-dir", default=None, help="package/metadata cache")
    ap.add_argument("--json-out", default=None)
    ap.add_argument("--verify-only", action="store_true",
                    help="do not download; only run --version on an existing tree")
    args = ap.parse_args(argv)

    cache = args.cache_dir or os.path.join(args.dest, ".cache")
    os.makedirs(cache, exist_ok=True)
    if args.verify_only:
        exe = os.path.join(args.dest, "mingw64", "bin", "qemu-system-aarch64.exe")
        if not os.path.exists(exe):
            print(json.dumps({"ok": False, "error": f"missing {exe}"}, indent=2))
            return 1
        v = probe_version(exe)
        print(json.dumps({"ok": bool(v and "QEMU emulator version" in v),
                          "exe": os.path.abspath(exe), "version": v}, indent=2))
        return 0 if v and "QEMU emulator version" in v else 1
    try:
        report = fetch_qemu(args.dest, cache, args.json_out)
    except FetchError as exc:
        print(json.dumps({"ok": False, "error": str(exc)}, indent=2))
        return 1
    print(json.dumps(report, indent=2))
    return 0 if report.get("ok") else 1


if __name__ == "__main__":
    sys.exit(main())
