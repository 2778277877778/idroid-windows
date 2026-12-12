#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Dependency-free OCI/Docker image puller and rootfs builder for iDroid Windows.

Why this exists: the Windows port must materialise the public arm64 image
``ghcr.io/tiann/idroid`` without Docker, without a container runtime, and without
any pip packages (the host only guarantees CPython 3.9+; this machine has 3.14).
Everything here is CPython standard library only.

What it does
------------
1. Talks to any OCI Distribution v2 registry (anonymous bearer-token flow).
2. Resolves ``tag`` -> index -> the ``linux/arm64`` manifest.
3. Downloads config + layers into a content-addressed cache with SHA-256
   verification and HTTP Range resume.
4. Applies the layers in order to a single rootfs, honouring OCI whiteout
   semantics (``.wh.<name>`` and ``.wh..wh..opq``), symlinks, hardlinks and
   modes, and emits either an uncompressed ``.tar`` (default: lossless, the file
   the VM consumes) or a directory tree (best effort on NTFS).

Commands
--------
    python oci.py pull   --ref ghcr.io/tiann/idroid:latest --platform linux/arm64 \
                         --out runtime/vm/idroid-rootfs.tar [--format tar|dir]
    python oci.py inspect --ref ghcr.io/tiann/idroid:latest
    python oci.py selftest

Exit codes: 0 ok, 1 failure, 2 usage. Nothing is ever reported as done unless the
bytes were verified, so a caller can trust exit code 0.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import socket
import struct
import sys
import tarfile
import time
import urllib.error
import urllib.parse
import urllib.request

try:  # Python 3.14+ ships zstd in the standard library (PEP 784).
    from compression import zstd as _zstd  # type: ignore
except Exception:  # pragma: no cover - older interpreters simply lack zstd
    _zstd = None

USER_AGENT = "idroid-win-oci/1.0 (+https://github.com/tiann/iDroid)"

MANIFEST_TYPES = {
    "application/vnd.oci.image.manifest.v1+json",
    "application/vnd.docker.distribution.manifest.v2+json",
}
INDEX_TYPES = {
    "application/vnd.oci.image.index.v1+json",
    "application/vnd.docker.distribution.manifest.list.v2+json",
}
DOCKER_HUB = "registry-1.docker.io"
DOCKER_HUB_ALIASES = {"docker.io", "index.docker.io", "registry.hub.docker.com"}

GZIP_MAGIC = b"\x1f\x8b"
ZSTD_MAGIC = b"\x28\xb5\x2f\xfd"


# --------------------------------------------------------------------------- #
# small helpers
# --------------------------------------------------------------------------- #
class OciError(RuntimeError):
    """Any failure that means the rootfs must not be treated as provisioned."""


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


def _retry(fn, what: str, attempts: int = 4, base_delay: float = 1.5):
    """Retry transient network errors; a hard failure surfaces the last error."""
    last: Exception | None = None
    for i in range(attempts):
        try:
            return fn()
        except (urllib.error.URLError, socket.timeout, TimeoutError, ConnectionError, OciError) as exc:
            last = exc
            if i == attempts - 1:
                break
            delay = base_delay * (2 ** i)
            log(f"  ! {what}: {type(exc).__name__}: {exc} -> retry in {delay:.1f}s")
            time.sleep(delay)
    raise OciError(f"{what} failed after {attempts} attempts: {last}")


# --------------------------------------------------------------------------- #
# reference parsing
# --------------------------------------------------------------------------- #
class ImageRef:
    __slots__ = ("registry", "repository", "reference", "is_digest")

    def __init__(self, registry: str, repository: str, reference: str):
        self.registry = registry
        self.repository = repository
        self.reference = reference
        self.is_digest = reference.startswith("sha256:")

    @property
    def api_base(self) -> str:
        return f"https://{self.registry}/v2/{self.repository}"

    def __str__(self) -> str:
        return f"{self.registry}/{self.repository}@{self.reference}" if self.is_digest \
            else f"{self.registry}/{self.repository}:{self.reference}"


def parse_ref(text: str) -> ImageRef:
    s = text.strip()
    if not s:
        raise OciError("empty image reference")
    digest = None
    if "@" in s:
        s, digest = s.split("@", 1)
    registry, _, rest = s.partition("/")
    if not rest or ("." not in registry and ":" not in registry and registry != "localhost"):
        # Bare "repo" or "org/repo" -> Docker Hub, which we do not support for iDroid
        # images but still resolve correctly instead of guessing.
        registry, rest = DOCKER_HUB, (s if rest else registry)
    if registry in DOCKER_HUB_ALIASES:
        registry = DOCKER_HUB
    if digest:
        return ImageRef(registry, rest, digest)
    repo, _, tag = rest.rpartition(":")
    if not repo or "/" in tag:
        repo, tag = rest, "latest"
    return ImageRef(registry, repo, tag or "latest")


# --------------------------------------------------------------------------- #
# registry client
# --------------------------------------------------------------------------- #
class Registry:
    def __init__(self, ref: ImageRef, token_override: str | None = None):
        self.ref = ref
        self._token = token_override
        self._token_deadline = 0.0

    # -- auth ---------------------------------------------------------------
    def _fetch_token(self) -> str:
        scope = f"repository:{self.ref.repository}:pull"
        for url in (
            f"https://{self.ref.registry}/token?scope={urllib.parse.quote(scope, safe='')}"
            f"&service={urllib.parse.quote(self.ref.registry, safe='')}",
            f"https://{self.ref.registry}/v2/token?scope={urllib.parse.quote(scope, safe='')}"
            f"&service={urllib.parse.quote(self.ref.registry, safe='')}",
        ):
            try:
                req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
                with urllib.request.urlopen(req, timeout=30) as resp:
                    payload = json.loads(resp.read().decode("utf-8"))
            except urllib.error.HTTPError as exc:
                if exc.code in (401, 403, 404):
                    continue
                raise OciError(f"token endpoint {url} -> HTTP {exc.code}") from exc
            except (urllib.error.URLError, socket.timeout, TimeoutError) as exc:
                raise OciError(f"token endpoint {url} unreachable: {exc}") from exc
            token = payload.get("token") or payload.get("access_token")
            if not token:
                raise OciError(f"token endpoint {url} returned no token")
            expires = int(payload.get("expires_in") or 300)
            self._token_deadline = time.time() + max(30, expires - 30)
            return str(token)
        raise OciError(
            f"registry {self.ref.registry} offered no anonymous pull token for "
            f"{self.ref.repository} (image may be private or removed)"
        )

    def _auth(self) -> str:
        if self._token is None or time.time() >= self._token_deadline:
            self._token = _retry(self._fetch_token, "registry token")
        return self._token  # type: ignore[return-value]

    def _request(self, url: str, accept: str | None = None, extra: dict | None = None,
                 method: str = "GET") -> urllib.request.Request:
        headers = {"User-Agent": USER_AGENT, "Authorization": f"Bearer {self._auth()}"}
        if accept:
            headers["Accept"] = accept
        if extra:
            headers.update(extra)
        return urllib.request.Request(url, headers=headers, method=method)

    # -- API ----------------------------------------------------------------
    def get_manifest(self) -> tuple[dict, str, bytes]:
        """Return (parsed manifest, media type, raw bytes), resolving an index."""
        accept = ", ".join(sorted(MANIFEST_TYPES | INDEX_TYPES))
        url = f"{self.ref.api_base}/manifests/{self.ref.reference}"
        req = self._request(url, accept)
        try:
            with urllib.request.urlopen(req, timeout=60) as resp:
                raw = resp.read()
                ctype = resp.headers.get("Content-Type", "").split(";")[0].strip()
                digest = resp.headers.get("Docker-Content-Digest") or ""
        except urllib.error.HTTPError as exc:
            if exc.code == 404:
                raise OciError(f"{self.ref}: manifest not found (HTTP 404)") from exc
            raise OciError(f"{self.ref}: manifest request -> HTTP {exc.code}") from exc

        if digest.startswith("sha256:") and hashlib.sha256(raw).hexdigest() != digest.split(":", 1)[1]:
            raise OciError(f"{self.ref}: manifest digest mismatch vs Docker-Content-Digest")

        manifest = json.loads(raw.decode("utf-8"))
        mtype = manifest.get("mediaType") or ctype
        if mtype in INDEX_TYPES or "manifests" in manifest:
            chosen = self._select_platform(manifest)
            if digest and self.ref.is_digest is False:
                log(f"  index {self.ref.reference} -> {chosen['platform'].get('os')}/"
                    f"{chosen['platform'].get('architecture')} "
                    f"{chosen['digest'][:19]}…")
            self.ref.reference = chosen["digest"]
            self.ref.is_digest = True
            url = f"{self.ref.api_base}/manifests/{chosen['digest']}"
            req = self._request(url, accept)
            with urllib.request.urlopen(req, timeout=60) as resp:
                raw = resp.read()
                ctype = resp.headers.get("Content-Type", "").split(";")[0].strip()
            manifest = json.loads(raw.decode("utf-8"))
            mtype = manifest.get("mediaType") or ctype
        if mtype not in MANIFEST_TYPES and "layers" not in manifest:
            raise OciError(f"{self.ref}: unexpected manifest media type {mtype!r}")
        return manifest, mtype, raw

    @staticmethod
    def _select_platform(index: dict, want_os: str = "linux",
                         want_arch: str = "arm64") -> dict:
        best = None
        for entry in index.get("manifests", []):
            plat = entry.get("platform") or {}
            if plat.get("os") != want_os or plat.get("architecture") != want_arch:
                continue
            # Prefer a non-variant arm64 (v8) entry; accept arm64/v8 alike.
            variant = (plat.get("variant") or "").lower()
            score = 0 if variant in ("", "v8") else 1
            if best is None or score < best[0]:
                best = (score, entry)
        if best is None:
            offered = sorted({(m.get("platform") or {}).get("architecture", "?")
                              for m in index.get("manifests", [])})
            raise OciError(f"image index has no {want_os}/{want_arch} manifest (offered: {offered})")
        return best[1]

    def download_blob(self, digest: str, size: int | None, dest: str,
                      progress_every: float = 5.0, connections: int = 4) -> str:
        """Download one blob to ``dest`` with Range resume; verify SHA-256.

        ``connections > 1`` splits a large blob into contiguous ranges that are fetched
        in parallel: ghcr.io hands out roughly 10-30 KiB/s per TCP connection on this
        network regardless of link capacity, so a single stream makes a 30 MiB layer
        take tens of minutes. Ranges are the same bytes the serial path would read,
        every chunk length is checked, and the concatenation is verified against the
        manifest digest before it is promoted.
        """
        algo, _, want = digest.partition(":")
        if algo != "sha256":
            raise OciError(f"unsupported blob digest algorithm {algo!r}")
        if os.path.exists(dest) and sha256_file(dest) == want:
            return dest
        part = dest + ".part"
        have = os.path.getsize(part) if os.path.exists(part) else 0
        if size is not None and have > size:
            os.remove(part)
            have = 0
        if (connections > 1 and size and have == 0 and size >= 8 << 20):
            try:
                self._download_ranged(digest, size, part, want, connections)
                os.replace(part, dest)
                return dest
            except OciError as exc:
                log(f"  ! parallel download failed ({exc}); falling back to one stream")
                for i in range(connections):
                    try:
                        os.remove(f"{part}.{i}")
                    except OSError:
                        pass
                have = 0
        url = f"{self.ref.api_base}/blobs/sha256:{want}"
        deadline = time.time() + 3600  # a single blob may take a while on a slow link
        stall_since = time.time()
        last_report = 0.0
        last_bytes = have

        attempt = 0
        while True:
            attempt += 1
            extra = {"Range": f"bytes={have}-"} if have else {}
            req = self._request(url, extra=extra)
            try:
                resp = urllib.request.urlopen(req, timeout=60)
            except urllib.error.HTTPError as exc:
                if exc.code == 416 and have:
                    os.remove(part)          # our partial is bogus; start over
                    have = 0
                    continue
                raise OciError(f"blob sha256:{want[:19]}… -> HTTP {exc.code}") from exc
            except (urllib.error.URLError, socket.timeout, TimeoutError) as exc:
                if attempt > 6 or have >= (size or 0) > 0:
                    raise OciError(f"blob sha256:{want[:19]}… unreachable: {exc}") from exc
                time.sleep(2 * attempt)
                continue
            if resp.status == 200 and have:
                have = 0                     # server ignored Range
            mode = "ab" if have else "wb"
            h = hashlib.sha256()
            if have:
                with open(part, "rb") as f:
                    for chunk in iter(lambda: f.read(1 << 20), b""):
                        h.update(chunk)
            with open(part, mode) as f:
                while True:
                    chunk = resp.read(1 << 20)
                    if not chunk:
                        break
                    f.write(chunk)
                    h.update(chunk)
                    have += len(chunk)
                    now = time.time()
                    if now - last_report >= progress_every:
                        rate = (have - last_bytes) / max(1e-6, now - (last_report or now - progress_every))
                        pct = f"{have * 100.0 / size:.1f}%" if size else "?"
                        log(f"    {digest[:19]}… {human(have)}/{human(size or 0)} ({pct}) "
                            f"{human(rate)}/s")
                        last_report, last_bytes = now, have
                    if have != last_bytes:
                        stall_since = now
            if h.hexdigest() == want:
                os.replace(part, dest)
                if size is not None and have != size:
                    log(f"  ! size differs from manifest ({have} vs {size}) but digest matches")
                return dest
            # Digest mismatch: a truncated or corrupted transfer. Resume once more if
            # the connection simply ended early, otherwise fail loudly.
            if size is not None and have < size and time.time() < deadline and attempt <= 4:
                log(f"  ! short/corrupt blob ({human(have)} of {human(size)}); resuming")
                continue
            raise OciError(f"blob sha256:{want[:19]}… digest mismatch after {human(have)}")

    def get_blob_bytes(self, digest: str, size: int | None, cache_dir: str) -> bytes:
        dest = blob_cache_path(cache_dir, digest)
        self.download_blob(digest, size, dest)
        with open(dest, "rb") as f:
            return f.read()

    def _download_ranged(self, digest: str, size: int, part: str, want: str,
                         connections: int) -> None:
        """Fetch ``size`` bytes as ``connections`` contiguous ranged requests."""
        import concurrent.futures as futures
        import threading

        url = f"{self.ref.api_base}/blobs/sha256:{want}"
        chunk = (size + connections - 1) // connections
        ranges = [(i, i * chunk, min(size, (i + 1) * chunk) - 1) for i in range(connections)]
        ranges = [r for r in ranges if r[1] <= r[2]]
        progress = {"done": 0}
        lock = threading.Lock()
        t0 = time.time()

        def advance(n: int) -> None:
            with lock:
                progress["done"] += n

        def fetch(idx: int, start: int, end: int) -> None:
            want_len = end - start + 1
            path = f"{part}.{idx}"
            have = os.path.getsize(path) if os.path.exists(path) else 0
            if have > want_len:
                os.remove(path)
                have = 0
            if have == want_len:
                advance(want_len)
                return
            attempt = 0
            while have < want_len:
                attempt += 1
                if attempt > 8:
                    raise OciError(f"chunk {idx} incomplete: {have}/{want_len}")
                try:
                    # Resume inside the chunk: ghcr.io sometimes returns fewer bytes
                    # than a range asks for, so each connection keeps asking from where
                    # it actually stopped instead of discarding the partial chunk.
                    req = self._request(url, extra={
                        "Range": f"bytes={start + have}-{end}"})
                    with urllib.request.urlopen(req, timeout=120) as resp:
                        if resp.status != 206:
                            raise OciError(f"range {start + have}-{end} -> HTTP {resp.status}")
                        with open(path, "ab") as f:
                            while have < want_len:
                                block = resp.read(65536)
                                if not block:
                                    break
                                f.write(block)
                                have += len(block)
                                advance(len(block))
                except (urllib.error.URLError, urllib.error.HTTPError, OciError,
                        socket.timeout, TimeoutError, ConnectionError) as exc:
                    if attempt > 8:
                        raise OciError(f"chunk {idx} failed: {exc}") from exc
                    time.sleep(min(10, 2 * attempt))
                if have < want_len:
                    time.sleep(min(10, attempt * 2))

        with futures.ThreadPoolExecutor(max_workers=connections) as pool:
            pending = [pool.submit(fetch, i, s, e) for i, s, e in ranges]
            last_report = 0.0
            while not all(p.done() for p in pending):
                time.sleep(5.0)
                now = time.time()
                if now - last_report >= 10:
                    last_report = now
                    done = progress["done"]
                    rate = done / max(1e-6, now - t0)
                    log(f"    {digest[:19]}… {human(done)}/{human(size)} "
                        f"({done * 100.0 / size:.0f}%) {human(rate)}/s "
                        f"[{connections} streams]")
            for p in pending:
                p.result()      # re-raises a chunk failure

        # Concatenate in range order and verify the whole blob before promoting it.
        h = hashlib.sha256()
        with open(part, "wb") as out:
            for i, _, _ in ranges:
                path = f"{part}.{i}"
                with open(path, "rb") as f:
                    for block in iter(lambda: f.read(1 << 20), b""):
                        h.update(block)
                        out.write(block)
        if h.hexdigest() != want:
            raise OciError(f"assembled blob digest mismatch ({h.hexdigest()[:16]}…)")
        for i, _, _ in ranges:
            try:
                os.remove(f"{part}.{i}")
            except OSError:
                pass


def blob_cache_path(cache_dir: str, digest: str) -> str:
    want = digest.split(":", 1)[1]
    return os.path.join(cache_dir, "sha256", want)


# --------------------------------------------------------------------------- #
# layer application with whiteout semantics
# --------------------------------------------------------------------------- #
WHITEOUT_PREFIX = ".wh."
OPAQUE_MARKER = ".wh..wh..opq"


class Rootfs:
    """Ordered application of OCI layers into one rootfs.

    Layer entries are spooled to a single scratch file so a whiteout from a later
    layer can retract an earlier entry without buffering whole layers in RAM.
    """

    def __init__(self, scratch_dir: str):
        os.makedirs(scratch_dir, exist_ok=True)
        self._spool_path = os.path.join(scratch_dir, "spool.bin")
        self._spool = open(self._spool_path, "w+b")
        self._entries: dict[str, dict] = {}     # path -> metadata (+spool offset/len)
        self._order: list[str] = []
        self.stats = {
            "layers": 0, "files": 0, "dirs": 0, "symlinks": 0, "hardlinks": 0,
            "whiteouts": 0, "opaque_dirs": 0, "devices_skipped": 0,
            "unsafe_paths_skipped": 0,
        }

    # -- path hygiene -------------------------------------------------------
    @staticmethod
    def normalise(name: str) -> str | None:
        n = name.replace("\\", "/")
        while n.startswith("./"):
            n = n[2:]
        n = n.lstrip("/")
        if not n or n == ".":
            return None
        parts = []
        for piece in n.split("/"):
            if piece in ("", "."):
                continue
            if piece == "..":
                return None                      # refuse traversal outright
            parts.append(piece)
        if not parts:
            return None
        return "/".join(parts)

    # -- layer ingestion ----------------------------------------------------
    def add_layer(self, tar: tarfile.TarFile) -> None:
        self.stats["layers"] += 1
        layer_paths: list[str] = []
        opaque_dirs: list[str] = []
        pending: list[tuple[str, dict]] = []

        for member in tar:
            path = self.normalise(member.name)
            if path is None:
                if member.name not in (".", "./"):
                    self.stats["unsafe_paths_skipped"] += 1
                continue
            base = path.rsplit("/", 1)[-1]
            parent = path.rsplit("/", 1)[0] if "/" in path else ""

            if base == OPAQUE_MARKER:
                opaque_dirs.append(parent)
                self.stats["opaque_dirs"] += 1
                continue
            if base.startswith(WHITEOUT_PREFIX):
                target = (parent + "/" + base[len(WHITEOUT_PREFIX):]).lstrip("/")
                self._entries.pop(target, None)
                # OCI: removing "app" removes everything below it.
                for key in [k for k in self._entries if k.startswith(target + "/")]:
                    del self._entries[key]
                self.stats["whiteouts"] += 1
                continue

            meta: dict = {
                "type": "file", "mode": member.mode,
                "uid": member.uid, "gid": member.gid,
                "mtime": int(member.mtime),
                "offset": None, "size": 0,
                "linkname": None,
            }
            if member.isdir():
                meta["type"] = "dir"
                self.stats["dirs"] += 1
            elif member.issym():
                meta["type"] = "symlink"
                meta["linkname"] = member.linkname
                self.stats["symlinks"] += 1
            elif member.islnk():
                target = self.normalise(member.linkname)
                if target is None:
                    self.stats["unsafe_paths_skipped"] += 1
                    continue
                meta["type"] = "hardlink"
                meta["linkname"] = target
                self.stats["hardlinks"] += 1
            elif member.ischr() or member.isblk() or member.isfifo():
                self.stats["devices_skipped"] += 1
                continue
            else:
                src = tar.extractfile(member)
                offset = self._spool.tell()
                length = 0
                if src is not None:
                    while True:
                        chunk = src.read(1 << 20)
                        if not chunk:
                            break
                        self._spool.write(chunk)
                        length += len(chunk)
                meta["offset"] = offset
                meta["size"] = length
                self.stats["files"] += 1

            pending.append((path, meta))
            layer_paths.append(path)

        for parent in opaque_dirs:
            prefix = (parent + "/") if parent else ""
            for key in [k for k in self._entries if (k.startswith(prefix) if prefix else True)]:
                if parent == "" or (key != parent and key.startswith(prefix)):
                    del self._entries[key]

        for path, meta in pending:
            if path not in self._entries:
                self._order.append(path)
            self._entries[path] = meta
        self._spool.flush()

    # -- final view ---------------------------------------------------------
    def _iter_final(self):
        """Yield (path, meta) in a stable order: parents before children."""
        for path in sorted(self._order):
            meta = self._entries.get(path)
            if meta is not None:
                yield path, meta

    def write_tar(self, out_path: str) -> str:
        tmp = out_path + ".tmp"
        os.makedirs(os.path.dirname(os.path.abspath(out_path)) or ".", exist_ok=True)
        emitted = 0
        with tarfile.open(tmp, "w", format=tarfile.PAX_FORMAT) as out:
            for path, meta in self._iter_final():
                out.addfile(self._tarinfo(path, meta), self._data(meta))
                emitted += 1
        os.replace(tmp, out_path)
        return f"{out_path} ({emitted} entries)"

    def write_cpio_gz(self, out_path: str, gzip_level: int = 6) -> str:
        """Emit the rootfs as a gzipped ``newc`` cpio archive.

        This is what a Linux kernel consumes as an initramfs, so the guest can boot
        the iDroid userland straight from RAM with ``rdinit=/sbin/init`` - no block
        filesystem needed. Useful on Windows hosts, which have no mkfs.ext4: the
        rootfs is still a real root filesystem, it just lives in the page cache.

        Hardlinks are materialised as separate regular files (cpio/hardlink identity
        is not preserved); symlinks, modes, uid/gid and mtimes are preserved.
        """
        import gzip

        def hdr(name: bytes, ino: int, mode: int, uid: int, gid: int, nlink: int,
                mtime: int, filesize: int) -> bytes:
            fields = (0o070701, ino, mode, uid, gid, nlink, mtime, filesize,
                      0, 0, 0, 0, len(name) + 1, 0)
            body = b"".join(b"%08x" % f for f in fields)
            out = body + name + b"\0"
            pad = (4 - (len(out) % 4)) % 4
            return out + b"\0" * pad

        ino = 1
        emitted = 0
        tmp = out_path + ".tmp"
        with gzip.open(tmp, "wb", compresslevel=gzip_level) as raw:
            for path, meta in self._iter_final():
                ino += 1
                name = path.encode("utf-8", "surrogateescape")
                if meta["type"] == "dir":
                    mode = 0o040000 | (meta["mode"] & 0o7777)
                    raw.write(hdr(name, ino, mode, meta["uid"], meta["gid"], 2,
                                  meta["mtime"], 0))
                elif meta["type"] == "symlink":
                    target = meta["linkname"].encode("utf-8", "surrogateescape")
                    mode = 0o120000 | (meta["mode"] & 0o7777)
                    raw.write(hdr(name, ino, mode, meta["uid"], meta["gid"], 1,
                                  meta["mtime"], len(target)))
                    raw.write(target)
                    raw.write(b"\0" * ((4 - (len(target) % 4)) % 4))
                else:      # file, or a hardlink materialised as a copy
                    mode = 0o100000 | (meta["mode"] & 0o7777)
                    size = meta["size"] if meta.get("offset") is not None else 0
                    raw.write(hdr(name, ino, mode, meta["uid"], meta["gid"], 1,
                                  meta["mtime"], size))
                    if size:
                        data = self._data(meta)
                        remaining = size
                        while remaining > 0:
                            block = data.read(min(1 << 20, remaining))
                            if not block:
                                break
                            raw.write(block)
                            remaining -= len(block)
                        raw.write(b"\0" * ((4 - (size % 4)) % 4))
                emitted += 1
            raw.write(hdr(b"TRAILER!!!", 0, 0, 0, 0, 1, 0, 0))
        os.replace(tmp, out_path)
        return f"{out_path} ({emitted} entries, {human(os.path.getsize(out_path))})"

    def write_dir(self, out_dir: str) -> dict:
        """Best-effort extraction to a directory.

        Windows only; report what the filesystem refused instead of pretending the
        tree is a faithful rootfs (use the tar for the VM).
        """
        os.makedirs(out_dir, exist_ok=True)
        report = {"created": 0, "symlinks_refused": 0, "hardlinks_copied": 0,
                  "errors": 0, "mode_is_lossy": True, "absolute_symlinks": 0}
        # Directories first so children can be created.
        for path, meta in self._iter_final():
            if meta["type"] != "dir":
                continue
            try:
                os.makedirs(os.path.join(out_dir, *path.split("/")), exist_ok=True)
                report["created"] += 1
            except OSError:
                report["errors"] += 1
        for path, meta in self._iter_final():
            dest = os.path.join(out_dir, *path.split("/"))
            try:
                if meta["type"] == "dir":
                    continue
                if meta["type"] == "file":
                    os.makedirs(os.path.dirname(dest) or out_dir, exist_ok=True)
                    with open(dest, "wb") as f:
                        data = self._data(meta)
                        if data is not None:
                            shutil.copyfileobj(data, f)
                    try:
                        os.chmod(dest, meta["mode"] & 0o777)
                    except OSError:
                        pass
                    report["created"] += 1
                elif meta["type"] == "symlink":
                    if meta["linkname"].startswith("/"):
                        report["absolute_symlinks"] += 1
                    os.makedirs(os.path.dirname(dest) or out_dir, exist_ok=True)
                    try:
                        os.symlink(meta["linkname"], dest)
                        report["created"] += 1
                    except OSError:
                        report["symlinks_refused"] += 1
                elif meta["type"] == "hardlink":
                    os.makedirs(os.path.dirname(dest) or out_dir, exist_ok=True)
                    target = os.path.join(out_dir, *meta["linkname"].split("/"))
                    try:
                        os.link(target, dest)
                    except OSError:
                        if os.path.isfile(target):
                            shutil.copy2(target, dest)
                            report["hardlinks_copied"] += 1
                        else:
                            report["errors"] += 1
            except OSError:
                report["errors"] += 1
        return report

    # -- internals ----------------------------------------------------------
    def _tarinfo(self, path: str, meta: dict) -> tarfile.TarInfo:
        ti = tarfile.TarInfo(path)
        ti.type = {"file": tarfile.REGTYPE, "dir": tarfile.DIRTYPE,
                   "symlink": tarfile.SYMTYPE, "hardlink": tarfile.LNKTYPE}[meta["type"]]
        ti.mode = meta["mode"] & 0o7777
        ti.uid, ti.gid = meta["uid"], meta["gid"]
        ti.mtime = meta["mtime"]
        ti.uname = ti.gname = ""
        if meta["type"] in ("symlink", "hardlink"):
            ti.linkname = meta["linkname"]
            ti.size = 0
        elif meta["type"] == "file":
            ti.size = meta["size"]
        return ti

    def _data(self, meta: dict):
        import io
        if meta["type"] != "file" or meta.get("offset") is None:
            return None
        self._spool.seek(meta["offset"])
        return io.BytesIO(self._spool.read(meta["size"]))

    def close(self) -> None:
        try:
            self._spool.close()
        finally:
            try:
                os.remove(self._spool_path)
            except OSError:
                pass

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()
        return False


# --------------------------------------------------------------------------- #
# layer stream decoding (gzip / zstd / plain tar, sniffed from magic bytes)
# --------------------------------------------------------------------------- #
def open_layer_stream(path: str):
    """Return a file object suitable for tarfile.open(fileobj=..., mode='r|')."""
    with open(path, "rb") as probe:
        magic = probe.read(4)
    if magic[:2] == GZIP_MAGIC:
        import gzip
        raw = gzip.open(path, "rb")
        return raw
    if magic == ZSTD_MAGIC:
        if _zstd is None:
            raise OciError(
                "layer is zstd-compressed but this Python lacks compression.zstd "
                f"(need CPython >= 3.14; got {sys.version.split()[0]})")
        return _zstd.open(path, "rb")
    return open(path, "rb")


def apply_layer_file(rootfs: Rootfs, layer_path: str) -> None:
    stream = open_layer_stream(layer_path)
    try:
        with tarfile.open(fileobj=stream, mode="r|") as tar:
            rootfs.add_layer(tar)
    finally:
        try:
            stream.close()
        except Exception:
            pass


# --------------------------------------------------------------------------- #
# high level pull
# --------------------------------------------------------------------------- #
def pull(ref_text: str, out: str, fmt: str = "tar", platform: str = "linux/arm64",
         cache_dir: str | None = None, scratch_dir: str | None = None,
         keep_layers: bool = False) -> dict:
    os_name, _, arch = platform.partition("/")
    arch = arch or "arm64"
    ref = parse_ref(ref_text)
    reg = Registry(ref)
    log(f"[oci] resolving {ref}")
    manifest, mtype, raw = reg.get_manifest()
    config_digest = (manifest.get("config") or {}).get("digest")
    layers = manifest.get("layers") or []
    if not layers:
        raise OciError(f"{ref}: manifest lists no layers")
    total = sum(int(l.get("size") or 0) for l in layers)
    log(f"[oci] manifest {mtype} layers={len(layers)} total={human(total)} config={config_digest}")

    cache = cache_dir or os.path.join(os.path.dirname(os.path.abspath(out)), ".oci-cache")
    os.makedirs(os.path.join(cache, "sha256"), exist_ok=True)
    scratch = scratch_dir or os.path.join(cache, "scratch")
    os.makedirs(scratch, exist_ok=True)

    image_config = None
    if config_digest:
        try:
            image_config = json.loads(reg.get_blob_bytes(
                config_digest, (manifest.get("config") or {}).get("size"), cache))
        except OciError as exc:
            log(f"[oci] ! config blob unavailable: {exc}")

    t0 = time.time()
    rootfs = Rootfs(scratch)
    try:
        for i, layer in enumerate(layers, 1):
            digest, size = layer.get("digest"), layer.get("size")
            if not digest:
                raise OciError(f"layer {i} has no digest")
            dest = blob_cache_path(cache, digest)
            if not (os.path.exists(dest) and sha256_file(dest) == digest.split(":", 1)[1]):
                log(f"[oci] layer {i}/{len(layers)} {digest[:19]}… {human(size or 0)} "
                    f"({layer.get('mediaType', '').split('.')[-1]})")
                reg.download_blob(digest, size, dest)
            else:
                log(f"[oci] layer {i}/{len(layers)} {digest[:19]}… cached")
            apply_layer_file(rootfs, dest)
            if not keep_layers:
                try:
                    os.remove(dest)
                except OSError:
                    pass
    finally:
        elapsed = time.time() - t0

    summary = {
        "ref": str(ref),
        "manifest_media_type": mtype,
        "manifest_sha256": hashlib.sha256(raw).hexdigest(),
        "layers": len(layers),
        "layer_bytes": total,
        "stats": dict(rootfs.stats),
        "elapsed_seconds": round(elapsed, 1),
        "format": fmt,
        "image_config": {
            "architecture": (image_config or {}).get("architecture"),
            "os": (image_config or {}).get("os"),
            "entrypoint": ((image_config or {}).get("config") or {}).get("Entrypoint"),
            "cmd": ((image_config or {}).get("config") or {}).get("Cmd"),
            "env": ((image_config or {}).get("config") or {}).get("Env"),
            "user": ((image_config or {}).get("config") or {}).get("User"),
        } if image_config else None,
    }
    try:
        if fmt == "tar":
            summary["output"] = rootfs.write_tar(out)
            summary["output_bytes"] = os.path.getsize(out)
        elif fmt == "dir":
            report = rootfs.write_dir(out)
            summary["output"] = out
            summary["dir_report"] = report
        else:
            raise OciError(f"unknown output format {fmt!r}")
    finally:
        rootfs.close()
    summary["stats"]["output_entries"] = (
        summary["stats"]["files"] + summary["stats"]["dirs"] +
        summary["stats"]["symlinks"] + summary["stats"]["hardlinks"])
    return summary


# --------------------------------------------------------------------------- #
# self test: whiteouts, opaque dirs, symlinks, hardlinks, modes
# --------------------------------------------------------------------------- #
def selftest() -> int:
    import io
    import tempfile

    def make_layer(entries: list[tuple[str, str, bytes | None, int]]) -> bytes:
        buf = io.BytesIO()
        with tarfile.open(fileobj=buf, mode="w", format=tarfile.PAX_FORMAT) as tf:
            for name, kind, data, mode in entries:
                ti = tarfile.TarInfo(name)
                ti.mode = mode
                if kind == "file":
                    ti.size = len(data or b"")
                    tf.addfile(ti, io.BytesIO(data or b""))
                elif kind == "dir":
                    ti.type = tarfile.DIRTYPE
                    tf.addfile(ti)
                elif kind == "symlink":
                    ti.type = tarfile.SYMTYPE
                    ti.linkname = (data or b"").decode()
                    tf.addfile(ti)
                elif kind == "hardlink":
                    ti.type = tarfile.LNKTYPE
                    ti.linkname = (data or b"").decode()
                    tf.addfile(ti)
        return buf.getvalue()

    failures: list[str] = []

    def check(cond: bool, what: str) -> None:
        print(("PASS  " if cond else "FAIL  ") + what)
        if not cond:
            failures.append(what)

    l1 = make_layer([
        ("etc", "dir", None, 0o755),
        ("etc/passwd", "file", b"root:x:0:0\n", 0o644),
        ("etc/old", "file", b"stale\n", 0o600),
        ("etc/keep", "file", b"keep\n", 0o640),
        ("usr", "dir", None, 0o755),
        ("usr/bin", "dir", None, 0o755),
        ("usr/bin/busybox", "file", b"\x7fELF fake", 0o755),
        ("usr/bin/sh", "symlink", b"busybox", 0o777),
        ("usr/bin/sh2", "hardlink", b"usr/bin/busybox", 0o755),
        ("opt", "dir", None, 0o755),
        ("opt/dropped", "file", b"bye\n", 0o644),
        ("var/cache/junk", "file", b"junk\n", 0o644),
    ])
    l2 = make_layer([
        ("etc/.wh.old", "file", b"", 0o644),
        ("etc/passwd", "file", b"root:x:0:0\nnobody:*:65534:65534\n", 0o600),
        ("opt/.wh.dropped", "file", b"", 0o644),
        ("var/cache/.wh..wh..opq", "file", b"", 0o644),
        ("var/cache/fresh", "file", b"fresh\n", 0o644),
        ("../../escape", "file", b"nope\n", 0o644),
    ])

    tmp = tempfile.mkdtemp(prefix="oci-selftest-")
    try:
        for blob_name, blob in (("l1.tar", l1), ("l2.tar", l2)):
            with open(os.path.join(tmp, blob_name), "wb") as f:
                f.write(blob)
        with Rootfs(os.path.join(tmp, "scratch")) as rootfs:
            apply_layer_file(rootfs, os.path.join(tmp, "l1.tar"))
            apply_layer_file(rootfs, os.path.join(tmp, "l2.tar"))
            out_tar = os.path.join(tmp, "out.tar")
            rootfs.write_tar(out_tar)
            st = rootfs.stats
        with tarfile.open(out_tar, "r") as tf:
            names = tf.getnames()
            def read(n: str) -> bytes:
                f = tf.extractfile(n)
                return f.read() if f else b""
            check("etc/old" not in names, "whiteout .wh.old removes etc/old")
            check("opt/dropped" not in names, "whiteout .wh.dropped removes opt/dropped")
            check("var/cache/junk" not in names, "opaque dir clears previous children")
            check("var/cache/fresh" in names, "opaque dir keeps new children")
            check(read("etc/passwd") == b"root:x:0:0\nnobody:*:65534:65534\n",
                  "later layer overwrites file content")
            check("etc/keep" in names, "untouched file survives")
            check(any(n.startswith("escape") for n in names) is False,
                  "path traversal entry rejected")
            m = tf.getmember("etc/passwd")
            check(m.mode == 0o600, f"mode preserved (got {oct(m.mode)})")
            sym = tf.getmember("usr/bin/sh")
            check(sym.issym() and sym.linkname == "busybox", "symlink preserved")
            hard = tf.getmember("usr/bin/sh2")
            check(hard.islnk() and hard.linkname == "usr/bin/busybox", "hardlink preserved")
            check(st["unsafe_paths_skipped"] >= 1, "unsafe path counter incremented")
        # dir output (best effort) must not raise on Windows
        with Rootfs(os.path.join(tmp, "scratch2")) as rootfs:
            apply_layer_file(rootfs, os.path.join(tmp, "l1.tar"))
            rep = rootfs.write_dir(os.path.join(tmp, "tree"))
        check(os.path.isfile(os.path.join(tmp, "tree", "etc", "passwd")),
              "dir output writes files")
        check(rep["errors"] == 0, "dir output reports no errors")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)

    print()
    if failures:
        print(f"SELFTEST FAILED: {len(failures)} check(s)")
        return 1
    print("SELFTEST OK")
    return 0


# --------------------------------------------------------------------------- #
# CLI
# --------------------------------------------------------------------------- #
def cmd_inspect(args) -> int:
    ref = parse_ref(args.ref)
    reg = Registry(ref)
    # Peek at the index first so the printed manifest is the platform one.
    try:
        manifest, mtype, raw = reg.get_manifest()
    except OciError as exc:
        log(f"[oci] FAIL {exc}")
        return 1
    layers = manifest.get("layers") or []
    info = {
        "ref": str(ref),
        "media_type": mtype,
        "config": manifest.get("config"),
        "layer_count": len(layers),
        "layer_bytes": sum(int(l.get("size") or 0) for l in layers),
        "layers": [{"digest": l.get("digest"), "size": l.get("size"),
                    "mediaType": l.get("mediaType")} for l in layers],
        "manifest_sha256": hashlib.sha256(raw).hexdigest(),
    }
    print(json.dumps(info, indent=2))
    return 0


def cmd_pull(args) -> int:
    try:
        summary = pull(args.ref, args.out, fmt=args.format, platform=args.platform,
                       cache_dir=args.cache_dir, keep_layers=args.keep_layers)
    except OciError as exc:
        log(f"[oci] FAIL {exc}")
        print(json.dumps({"ok": False, "error": str(exc)}, indent=2))
        return 1
    summary["ok"] = True
    print(json.dumps(summary, indent=2))
    return 0


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(
        description="Dependency-free OCI image puller / rootfs builder for iDroid Windows")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p = sub.add_parser("pull", help="pull an image and materialise a rootfs")
    p.add_argument("--ref", required=True, help="e.g. ghcr.io/tiann/idroid:latest")
    p.add_argument("--out", required=True, help="output .tar (default) or directory")
    p.add_argument("--format", choices=["tar", "dir"], default="tar")
    p.add_argument("--platform", default="linux/arm64")
    p.add_argument("--cache-dir", default=None, help="blob cache (default: <out dir>/.oci-cache)")
    p.add_argument("--keep-layers", action="store_true", help="keep verified layer blobs")
    p.set_defaults(func=cmd_pull)

    i = sub.add_parser("inspect", help="print the resolved manifest without downloading layers")
    i.add_argument("--ref", required=True)
    i.set_defaults(func=cmd_inspect)

    s = sub.add_parser("selftest", help="run the whiteout/symlink/mode self test")
    s.set_defaults(func=lambda a: selftest())

    args = ap.parse_args(argv)
    try:
        return args.func(args)
    except KeyboardInterrupt:
        log("[oci] interrupted")
        return 1


if __name__ == "__main__":
    sys.exit(main())
