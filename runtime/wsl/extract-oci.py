#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Pull the iDroid linux/arm64 image from ghcr.io and turn it into a WSL2 rootfs.

The iDroid container image (ghcr.io/tiann/idroid) is a plain Debian rootfs with
/usr/local/bin/ikernel, /usr/local/bin/fwprep and /opt/idroid/{docker,tools} in it.
WSL2 on ARM64 Windows can run that rootfs natively, so this script does the one thing
Docker would otherwise do on the user's behalf:

  1. authenticate anonymously to the registry (ghcr.io token endpoint, pull scope),
  2. resolve the manifest for a platform (default linux/arm64), including the
     multi-arch image index -> image manifest indirection,
  3. download every layer blob and verify its sha256 against the manifest digest,
  4. apply the layers in order onto a directory, implementing the OCI/overlay
     semantics that matter: whiteouts (.wh.<name>), opaque directory markers
     (.wh..wh..opq), symlinks, hardlinks, regular files replacing directories,
     modes/owners/timestamps, and path-through-symlink resolution,
  5. optionally emit a tarball (tar.gz or tar) that `wsl --import` can consume.

Only the Python standard library is used: this has to run on a stock Windows machine
with nothing but the Microsoft Store Python installed.

Two honest caveats, both reported at run time:

  * Windows without Developer Mode (or an elevated token) cannot create symlinks
    (WinError 1314), while the image contains real symlinks (/bin -> usr/bin, ...).
    With --symlink-mode auto (the default) the materialised directory keeps them in
    the manifest and warns; the emitted tarball is still exactly right, because tar
    entries are synthesised from the manifest. Use --symlink-mode require to fail
    hard instead, or run the extraction inside WSL/Linux.
  * The materialised directory is for inspection and for building the tarball. WSL2
    cannot boot from a directory on NTFS: it consumes the tarball. NTFS also cannot
    store every Linux name faithfully (':' silently becomes an alternate data stream,
    which would lose dpkg's "pkg:arch.*" files, and names that differ only in case
    collide), so those names are escaped as %XX in the directory while the manifest and
    the tarball keep the real ones.

Usage
-----
    python runtime/wsl/extract-oci.py --out C:\\idroid\\rootfs --tar-gz C:\\idroid\\idroid-rootfs.tar.gz
    python runtime/wsl/extract-oci.py --dry-run
    python runtime/wsl/extract-oci.py --selftest          # offline overlay-engine tests

Exit codes: 0 ok, 2 usage, 3 registry/network, 4 integrity, 5 apply, 6 unsupported,
7 symlink privilege required, 8 self-test failure.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import gzip
import hashlib
import io
import json
import os
import shutil
import stat
import sys
import tarfile
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

DEFAULT_REGISTRY = "ghcr.io"
DEFAULT_REPO = "tiann/idroid"
DEFAULT_REF = "latest"
DEFAULT_PLATFORM = "linux/arm64"

INDEX_TYPES = (
    "application/vnd.oci.image.index.v1+json",
    "application/vnd.docker.distribution.manifest.list.v2+json",
)
MANIFEST_TYPES = (
    "application/vnd.oci.image.manifest.v1+json",
    "application/vnd.docker.distribution.manifest.v2+json",
)
ACCEPT_ALL = ", ".join(INDEX_TYPES + MANIFEST_TYPES)

# OCI/Docker layer media types we know how to unpack.
TAR_GZIP_TYPES = (
    "application/vnd.oci.image.layer.v1.tar+gzip",
    "application/vnd.docker.image.rootfs.diff.tar.gzip",
)
TAR_PLAIN_TYPES = (
    "application/vnd.oci.image.layer.v1.tar",
    "application/vnd.docker.image.rootfs.diff.tar",
)
TAR_ZSTD_TYPES = (
    "application/vnd.oci.image.layer.v1.tar+zstd",
    "application/vnd.docker.image.rootfs.diff.tar.zstd",
)

GZIP_MAGIC = b"\x1f\x8b"
ZSTD_MAGIC = b"\x28\xb5\x2f\xfd"
WHITEOUT_PREFIX = ".wh."
WHITEOUT_OPAQUE = ".wh..wh..opq"
WHITEOUT_PLINK = ".wh..wh.plnk"

CHUNK = 1 << 20  # 1 MiB


class UsageError(Exception):
    pass


class RegistryError(Exception):
    pass


class IntegrityError(Exception):
    pass


class UnsupportedError(Exception):
    pass


class ApplyError(Exception):
    pass


class SymlinkPrivilegeError(Exception):
    pass


class RangeIgnoredError(Exception):
    """The registry answered a Range request with the whole blob (HTTP 200)."""


def log(*args, **kwargs):
    kwargs.setdefault("flush", True)
    print(*args, file=sys.stderr, **kwargs)


def mib(n: float) -> str:
    return "%.2f MiB" % (n / (1024.0 * 1024.0))


def human_rate(n: float, seconds: float) -> str:
    if seconds <= 0:
        return "-"
    return "%.1f MiB/s" % (n / (1024.0 * 1024.0) / seconds)


# --------------------------------------------------------------------------- http


def _request(url, headers, timeout, retries, what="request"):
    """urllib request with a small retry/backoff policy for registries."""
    attempt = 0
    while True:
        attempt += 1
        req = urllib.request.Request(url, headers=headers)
        try:
            return urllib.request.urlopen(req, timeout=timeout)
        except urllib.error.HTTPError as e:
            retryable = e.code in (408, 429, 500, 502, 503, 504)
            if retryable and attempt < retries:
                delay = 0.0
                try:
                    delay = float(e.headers.get("Retry-After") or 0)
                except (TypeError, ValueError):
                    delay = 0.0
                delay = delay or min(2.0 ** (attempt - 1), 20.0)
                log("  %s: HTTP %d, retrying in %.0fs (%d/%d)" % (what, e.code, delay, attempt, retries))
                time.sleep(delay)
                continue
            detail = ""
            try:
                detail = e.read(400).decode("utf-8", "replace").strip()
            except Exception:
                pass
            raise RegistryError("%s failed: HTTP %d %s %s" % (what, e.code, e.reason, detail))
        except (urllib.error.URLError, TimeoutError, OSError) as e:
            if attempt < retries:
                delay = min(2.0 ** (attempt - 1), 20.0)
                log("  %s: %s, retrying in %.0fs (%d/%d)" % (what, e, delay, attempt, retries))
                time.sleep(delay)
                continue
            raise RegistryError("%s failed: %s" % (what, e))


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            chunk = f.read(CHUNK)
            if not chunk:
                break
            h.update(chunk)
    return "sha256:" + h.hexdigest()


class Registry:
    def __init__(self, registry, repo, token=None, timeout=120, retries=3, chunk_size=2 << 20, parallel=4):
        self.registry = registry
        self.repo = repo
        self.timeout = timeout
        self.retries = retries
        self.chunk_size = chunk_size
        self.parallel = max(1, parallel)
        self._token = token
        self.blob_requests = 0
        self.blob_retries = 0
        self._counter_lock = threading.Lock()

    def _count(self, attribute):
        with self._counter_lock:
            setattr(self, attribute, getattr(self, attribute) + 1)

    # -- auth ---------------------------------------------------------------

    def token(self):
        if self._token is None:
            self._token = self._fetch_token()
        return self._token

    def _fetch_token(self):
        query = urllib.parse.urlencode(
            {"scope": "repository:%s:pull" % self.repo, "service": self.registry}
        )
        url = "https://%s/token?%s" % (self.registry, query)
        log("authenticating anonymously to %s (repo %s, scope pull)" % (self.registry, self.repo))
        with _request(url, {"Accept": "application/json"}, self.timeout, self.retries, "token") as r:
            body = r.read()
        try:
            data = json.loads(body)
        except ValueError:
            raise RegistryError("token endpoint returned non-JSON: %r" % body[:200])
        tok = data.get("token") or data.get("access_token")
        if not tok:
            raise RegistryError("token endpoint returned no token: %r" % (data,))
        return tok

    def _headers(self, accept=None):
        h = {"Authorization": "Bearer " + self.token(), "User-Agent": "idroid-win-oci-extractor/1"}
        if accept:
            h["Accept"] = accept
        return h

    # -- registry API -------------------------------------------------------

    def get_manifest(self, reference):
        url = "https://%s/v2/%s/manifests/%s" % (self.registry, self.repo, reference)
        with _request(url, self._headers(ACCEPT_ALL), self.timeout, self.retries, "manifest") as r:
            body = r.read()
            ctype = (r.headers.get("Content-Type") or "").split(";")[0].strip()
            digest = r.headers.get("Docker-Content-Digest")
            length = r.headers.get("Content-Length")
        calc = "sha256:" + hashlib.sha256(body).hexdigest()
        if digest and digest != calc:
            # Some registries omit or mis-set this header for tag lookups; never trust it.
            log("  note: Docker-Content-Digest %s != computed %s (using computed)" % (digest, calc))
        log("  manifest %s: %s bytes, type %s, digest %s" % (reference, len(body), ctype or "?", digest or calc))
        return body, ctype, calc

    def get_json(self, reference):
        body, ctype, digest = self.get_manifest(reference)
        try:
            return json.loads(body), ctype, digest
        except ValueError:
            raise RegistryError("manifest %s is not JSON" % reference)

    def download_blob(self, digest, dest, expected_size=None, label="blob"):
        """Download one blob to ``dest``, verifying it against the manifest digest.

        Layers are tens of megabytes and a long transfer gets cut (a 20 MiB layer died
        mid-stream on the link this was written on). So the blob is fetched in bounded
        byte ranges with resume: a dropped connection costs one range, not the layer, and
        the ranges run in parallel because a single connection to a registry is often
        throttled far below the available bandwidth. Completed ranges are recorded next
        to the partial file, so a killed process continues where it stopped. The whole
        file is hashed before it is used, so nothing has to be trusted from the resume
        bookkeeping.
        """
        if expected_size is None:
            raise UsageError("internal: a blob size is required for a resumable download")
        if expected_size == 0:
            with open(dest, "wb"):
                pass
            return 0, 0.0
        if self.parallel > 1 and expected_size > self.chunk_size:
            try:
                return self._download_ranges(digest, dest, expected_size, label)
            except RangeIgnoredError:
                log("    %s: the registry ignored byte ranges; using one connection" % label)
                return self._download_sequential(digest, dest, expected_size, label)
        return self._download_sequential(digest, dest, expected_size, label)

    # -- shared plumbing ----------------------------------------------------

    def _blob_url(self, digest):
        return "https://%s/v2/%s/blobs/%s" % (self.registry, self.repo, digest)

    def _finish(self, digest, dest, expected_size, label, started):
        tmp = dest + ".part"
        elapsed = time.time() - started
        size = os.path.getsize(tmp)
        if size != expected_size:
            raise IntegrityError(
                "%s downloaded %d bytes, manifest says %d" % (digest, size, expected_size)
            )
        actual = sha256_file(tmp)
        if actual != digest:
            _unlink_quiet(tmp)
            raise IntegrityError("%s sha256 mismatch: got %s" % (digest, actual))
        try:
            os.replace(tmp, dest)
        except OSError as e:
            raise RegistryError("cannot store blob %s at %s: %s" % (digest, dest, e))
        _unlink_quiet(tmp + ".done")
        return size, elapsed

    def _fetch_range(self, digest, tmp, done_file, start, end, label, url, chunk_index):
        """Fetch one inclusive byte range into the preallocated file, with retries."""
        remaining_total = end - start + 1
        attempt = 0
        while True:
            try:
                headers = self._headers()
                headers["Range"] = "bytes=%d-%d" % (start, end)
                self._count("blob_requests")
                with _request(url, headers, self.timeout, 1, "blob %s" % digest) as r:
                    status = r.status
                    if status == 200 and start > 0:
                        raise RangeIgnoredError()
                    if status not in (200, 206):
                        raise RegistryError("unexpected HTTP %d for %s" % (status, digest))
                    remaining = remaining_total
                    with open(tmp, "r+b") as f:
                        f.seek(start)
                        while remaining > 0:
                            data = r.read(min(262144, remaining))
                            if not data:
                                raise IntegrityError(
                                    "connection closed with %d of %d bytes of this range"
                                    % (remaining, remaining_total)
                                )
                            f.write(data)
                            remaining -= len(data)
                        f.flush()
                        try:
                            os.fsync(f.fileno())
                        except OSError:
                            pass
                with open(done_file, "a", encoding="ascii") as d:
                    d.write("%d\n" % chunk_index)
                    d.flush()
                return remaining_total
            except RangeIgnoredError:
                raise
            except (RegistryError, IntegrityError, OSError) as e:
                attempt += 1
                self._count("blob_retries")
                if attempt >= self.retries:
                    raise RegistryError(
                        "%s: range at %d failed %d times (%s)" % (label, start, attempt, e)
                    )
                delay = min(2.0 ** attempt, 15.0)
                log(
                    "    %s: range at %d: %s; retrying in %.0fs (%d/%d)"
                    % (label, start, e, delay, attempt, self.retries)
                )
                time.sleep(delay)

    # -- parallel, resumable ------------------------------------------------

    def _download_ranges(self, digest, dest, expected_size, label):
        url = self._blob_url(digest)
        tmp = dest + ".part"
        done_file = tmp + ".done"
        chunk = self.chunk_size
        starts = list(range(0, expected_size, chunk))
        done = set()
        prefix_bytes = 0
        if os.path.exists(tmp):
            prefix_bytes = os.path.getsize(tmp)
            if prefix_bytes > expected_size:
                _unlink_quiet(tmp)
                prefix_bytes = 0
        if prefix_bytes and os.path.exists(done_file):
            # A previous parallel run: trust its bookkeeping.
            try:
                with open(done_file, "r", encoding="ascii") as f:
                    done = {int(line) for line in f if line.strip().isdigit()}
            except (OSError, ValueError):
                done = set()
        elif prefix_bytes:
            # A previous sequential run: its whole chunks are complete.
            os.makedirs(os.path.dirname(os.path.abspath(done_file)) or ".", exist_ok=True)
            done = {i for i, start in enumerate(starts) if start + chunk <= prefix_bytes}
        if prefix_bytes < expected_size:
            with open(tmp, "ab") as f:
                f.truncate(expected_size)  # sparse on NTFS/ext4; range writes fill it in
        with open(done_file, "a", encoding="ascii") as f:
            for i in sorted(done):
                f.write("%d\n" % i)
        todo = [(i, starts[i]) for i in range(len(starts)) if i not in done]
        resumed_bytes = sum(min(chunk, expected_size - starts[i]) for i in done)
        if resumed_bytes:
            log("    %s: resuming at %s of %s" % (label, mib(resumed_bytes), mib(expected_size)))
        total_bytes = expected_size
        progress = [resumed_bytes, total_bytes]
        stop = threading.Event()

        def reporter():
            started = time.time()
            while not stop.wait(2.0):
                if not sys.stderr.isatty():
                    continue
                now = time.time()
                elapsed = max(now - started, 1e-6)
                sys.stderr.write(
                    "\r    %s: %s / %s  %s (%d/%d ranges)   "
                    % (
                        label,
                        mib(progress[0]),
                        mib(total_bytes),
                        human_rate(progress[0] - resumed_bytes, elapsed),
                        len(done),
                        len(starts),
                    )
                )
                sys.stderr.flush()

        started = time.time()
        thread = threading.Thread(target=reporter, daemon=True)
        thread.start()
        try:
            with concurrent.futures.ThreadPoolExecutor(max_workers=self.parallel) as pool:
                futures = {}
                for index, start in todo:
                    end = min(start + chunk, expected_size) - 1
                    futures[
                        pool.submit(self._fetch_range, digest, tmp, done_file, start, end, label, url, index)
                    ] = start
                for future in concurrent.futures.as_completed(futures):
                    got = future.result()
                    with self._counter_lock:
                        progress[0] += got
        finally:
            stop.set()
            thread.join(timeout=1.0)
            if sys.stderr.isatty():
                sys.stderr.write("\r" + " " * 90 + "\r")
                sys.stderr.flush()
        return self._finish(digest, dest, expected_size, label, started)

    # -- one connection (also the fallback) --------------------------------

    def _download_sequential(self, digest, dest, expected_size, label):
        url = self._blob_url(digest)
        tmp = dest + ".part"
        _unlink_quiet(tmp + ".done")
        if os.path.exists(tmp) and os.path.getsize(tmp) > expected_size:
            _unlink_quiet(tmp)
        got = os.path.getsize(tmp) if os.path.exists(tmp) else 0
        if got:
            log("    %s: resuming at %s of %s" % (label, mib(got), mib(expected_size)))
        started = time.time()
        chunk = self.chunk_size
        interactive = sys.stderr.isatty()
        last_report = 0.0
        consecutive_failures = 0
        while got < expected_size:
            start = got
            end = min(start + chunk, expected_size) - 1
            try:
                headers = self._headers()
                headers["Range"] = "bytes=%d-%d" % (start, end)
                self._count("blob_requests")
                with _request(url, headers, self.timeout, 1, "blob %s" % digest) as r:
                    status = r.status
                    if status == 200 and start > 0:
                        log("    %s: the registry ignored the Range request; restarting" % label)
                        try:
                            r.close()
                        except Exception:
                            pass
                        _unlink_quiet(tmp)
                        got = 0
                        continue
                    if status not in (200, 206):
                        raise RegistryError("unexpected HTTP %d for %s" % (status, digest))
                    remaining = end - start + 1
                    with open(tmp, "ab") as f:
                        while remaining > 0:
                            data = r.read(min(262144, remaining))
                            if not data:
                                raise IntegrityError(
                                    "connection closed with %d of %d bytes of this range"
                                    % (remaining, end - start + 1)
                                )
                            f.write(data)
                            got += len(data)
                            remaining -= len(data)
                consecutive_failures = 0
            except (RegistryError, IntegrityError, OSError) as e:
                consecutive_failures += 1
                self._count("blob_retries")
                if consecutive_failures >= self.retries:
                    raise RegistryError(
                        "%s: giving up after %d consecutive failures (%s); %s of %s received"
                        % (label, consecutive_failures, e, mib(got), mib(expected_size))
                    )
                delay = min(2.0 ** consecutive_failures, 15.0)
                log(
                    "    %s: %s; retrying in %.0fs (%d/%d) at %s"
                    % (label, e, delay, consecutive_failures, self.retries, mib(got))
                )
                time.sleep(delay)
                if os.path.exists(tmp):
                    got = os.path.getsize(tmp)
                continue
            if interactive:
                now = time.time()
                if now - last_report >= 2.0:
                    last_report = now
                    elapsed = max(now - started, 1e-6)
                    sys.stderr.write(
                        "\r    %s: %s / %s  %s   "
                        % (label, mib(got), mib(expected_size), human_rate(got, elapsed))
                    )
                    sys.stderr.flush()
        if interactive:
            sys.stderr.write("\r" + " " * 78 + "\r")
        return self._finish(digest, dest, expected_size, label, started)

    def get_blob_bytes(self, digest, expected_size=None):
        url = "https://%s/v2/%s/blobs/%s" % (self.registry, self.repo, digest)
        with _request(url, self._headers(), self.timeout, self.retries, "blob %s" % digest) as r:
            body = r.read()
        if expected_size is not None and len(body) != expected_size:
            raise IntegrityError("%s size %d != manifest size %d" % (digest, len(body), expected_size))
        calc = "sha256:" + hashlib.sha256(body).hexdigest()
        if calc != digest:
            raise IntegrityError("%s sha256 mismatch: got %s" % (digest, calc))
        return body


def _unlink_quiet(path):
    try:
        os.unlink(path)
    except OSError:
        pass


# ---------------------------------------------------------------------- platform


def parse_platform(text):
    """'linux/arm64' or 'linux/arm64/v8' -> dict for index matching."""
    parts = [p for p in text.replace("_", "/").split("/") if p]
    if len(parts) < 2:
        raise UsageError("--platform must look like os/arch[/variant], got %r" % text)
    return {"os": parts[0], "architecture": parts[1], "variant": parts[2] if len(parts) > 2 else None}


def platform_matches(entry, want):
    if not isinstance(entry, dict):
        return False
    if entry.get("os") != want["os"] or entry.get("architecture") != want["architecture"]:
        return False
    if want["variant"]:
        have = entry.get("variant")
        # arm64 and arm64/v8 are the same thing; accept a missing variant for arm64.
        if have and have != want["variant"]:
            return False
        if not have and want["architecture"] not in ("arm64", "amd64"):
            return False
    return True


def pick_manifest(index, want):
    manifests = index.get("manifests")
    if not isinstance(manifests, list):
        raise RegistryError("index has no manifests list")
    matches = [m for m in manifests if platform_matches(m.get("platform") or {}, want)]
    if not matches:
        seen = [
            "%s/%s" % ((m.get("platform") or {}).get("os", "?"), (m.get("platform") or {}).get("architecture", "?"))
            for m in manifests
        ]
        raise UnsupportedError(
            "image index has no %s/%s manifest (available: %s)"
            % (want["os"], want["architecture"], ", ".join(seen) or "none")
        )
    # Prefer the first exact variant match, else the first platform match (attestations
    # carry platform "unknown/unknown" and are filtered out above).
    return matches[0]


# ------------------------------------------------------------------------ overlay


def normalize_name(name):
    """Tar member name -> clean relative path ('' for the root). Rejects traversal."""
    n = name.replace("\\", "/")
    parts = [p for p in n.split("/") if p not in ("", ".")]
    if any(p == ".." for p in parts):
        raise ApplyError("refusing path traversal in layer entry: %r" % name)
    if n.startswith("/") and not parts:
        return ""
    return "/".join(parts)


def _collapse_components(components):
    """Normalize a path component list, resolving '.' and '..' without leaving the root."""
    out = []
    for c in components:
        if c in ("", "."):
            continue
        if c == "..":
            if not out:
                raise ApplyError(
                    "a symlink target escapes the root: %r" % ("/".join(components),)
                )
            out.pop()
            continue
        out.append(c)
    return "/".join(out)


def _rm_readonly(_func, path, _exc):
    try:
        os.chmod(path, stat.S_IWRITE | stat.S_IREAD | stat.S_IEXEC)
    except OSError:
        pass
    try:
        _func(path)
    except OSError:
        pass


def rmtree_force(path):
    if os.path.islink(path):
        _unlink_quiet(path)
        return
    if os.path.isdir(path):
        shutil.rmtree(path, onerror=_rm_readonly)
        return
    _unlink_quiet(path)


def disk_mode_bits(mode):
    return mode & 0o7777


# Characters Windows cannot store in a file name. A ':' is the dangerous one: an
# unescaped "<dir>/pkg:arm64.list" is not rejected, it silently becomes an NTFS
# *alternate data stream* on a file named "<dir>/pkg", so the data is invisible to
# anything that does not read the ADS (and is lost by a plain copy). dpkg keeps a lot of
# those "<package>:<arch>.*" files, so escape them in the materialised tree and keep the
# real name in the manifest, which is what the tarball is built from.
_WINDOWS_INVALID_CHARS = set('<>:"|?*')


def _encode_component(name):
    if not name:
        return name
    out = []
    for ch in name:
        if ch in _WINDOWS_INVALID_CHARS or ord(ch) < 32:
            out.append("%%%02X" % ord(ch))
        else:
            out.append(ch)
    # Windows silently strips trailing dots and spaces; escape them instead.
    if out and out[-1] in (".", " "):
        out[-1] = "%%%02X" % ord(out[-1])
    return "".join(out)


def encode_disk_path(rel):
    if not rel:
        return ""
    return "/".join(_encode_component(part) for part in rel.split("/"))


class Overlay:
    """Applies OCI layers onto ``root`` while keeping the authoritative metadata.

    ``meta`` is the source of truth for every path (type, mode, uid, gid, mtime,
    symlink target), because NTFS has no POSIX mode bits and, without Developer Mode,
    no symlinks either. The tarball is written from ``meta`` plus the file bytes on
    disk, so it is correct regardless of what the host filesystem could represent.
    """

    def __init__(self, root, symlink_mode="auto"):
        self.root = os.path.abspath(root)
        self.symlink_mode = symlink_mode
        self.meta = {}
        self.counts = {
            "files": 0,
            "dirs": 0,
            "symlinks": 0,
            "symlinks_on_disk": 0,
            "symlinks_manifest_only": 0,
            "hardlinks": 0,
            "hardlinks_copied": 0,
            "whiteouts": 0,
            "opaque_dirs": 0,
            "devices_skipped": 0,
            "files_written": 0,
            "bytes_written": 0,
        }
        self.dropped_devices = []
        self._symlink_probe = None

    # -- capability probe ---------------------------------------------------

    def symlinks_supported(self):
        if self._symlink_probe is None:
            probe = os.path.join(self.root, ".idroid-symlink-probe")
            target = os.path.join(self.root, ".idroid-symlink-probe-target")
            os.makedirs(self.root, exist_ok=True)
            try:
                with open(target, "w") as f:
                    f.write("probe")
                try:
                    if os.path.lexists(probe):
                        _remove_any(probe)
                    os.symlink(target, probe)
                    self._symlink_probe = True
                except (OSError, NotImplementedError) as e:
                    winerr = getattr(e, "winerror", None)
                    log(
                        "  warning: cannot create symbolic links here (%s%s); symlinks are kept in the"
                        " manifest only%s"
                        % (
                            e.strerror or e,
                            " WinError %d" % winerr if winerr else "",
                            " (the emitted tarball is unaffected)"
                            if self.symlink_mode != "require"
                            else "",
                        )
                    )
                    self._symlink_probe = False
            finally:
                _remove_any(probe)
                _unlink_quiet(target)
        return self._symlink_probe

    # -- paths --------------------------------------------------------------

    def disk(self, rel):
        if not rel:
            return self.root
        return os.path.join(self.root, *encode_disk_path(rel).split("/"))

    def canonical(self, rel, depth=0):
        """Resolve path components that are symlinks (Docker/VFS semantics).

        Layer entries may write through a symlink (``bin/foo`` where ``bin`` is a symlink
        to ``usr/bin``); resolving through the manifest keeps the on-disk tree and the
        tarball identical whether or not the host can create symlinks.

        A *relative* symlink target is relative to the symlink's own directory, not to
        the root: in a Debian rootfs ``/usr/bin/sh`` is ``-> dash``, so ``bin/sh`` must
        end up at ``usr/bin/dash``. Getting that wrong makes ``/bin/sh`` look missing.
        """
        if depth > 40:
            raise ApplyError("symlink loop while resolving %r" % rel)
        if not rel:
            return ""
        parts = rel.split("/")
        built = []
        for i, part in enumerate(parts):
            if part == "..":
                raise ApplyError("refusing '..' in a layer path: %r" % rel)
            candidate = "/".join(built + [part])
            entry = self.meta.get(candidate)
            if entry is not None and entry["type"] == "symlink":
                target = entry["target"]
                base = [] if target.startswith("/") else list(built)
                merged = base + [p for p in target.split("/")] + parts[i + 1 :]
                new_rel = _collapse_components(merged)
                if new_rel == rel:
                    raise ApplyError("symlink cycle at %r" % candidate)
                return self.canonical(new_rel, depth + 1)
            built.append(part)
        return "/".join(built)

    def _remove(self, rel):
        """Remove one path from the manifest and from disk (file, dir or symlink)."""
        self.meta.pop(rel, None)
        _remove_any(self.disk(rel))

    def _remove_tree(self, rel):
        """Remove a path and every manifest entry beneath it, then drop it from disk."""
        prefix = rel + "/"
        for child in [p for p in self.meta if p.startswith(prefix)]:
            del self.meta[child]
        self.meta.pop(rel, None)
        _remove_any(self.disk(rel))

    def _ensure_parents(self, rel):
        parts = rel.split("/")
        for i in range(1, len(parts)):
            prefix = "/".join(parts[:i])
            entry = self.meta.get(prefix)
            if entry is not None and entry["type"] == "dir":
                os.makedirs(self.disk(prefix), exist_ok=True)
                continue
            if entry is not None:
                # A file or symlink occupies the prefix: a directory replaces it.
                log("  note: %r replaces %s at %r" % (prefix, entry["type"], prefix))
                self._remove(prefix)
            self.meta[prefix] = _dir_entry()
            os.makedirs(self.disk(prefix), exist_ok=True)
            self.counts["dirs"] += 1

    # -- layer application --------------------------------------------------

    def add_dir(self, name, mode, uid, gid, mtime):
        rel = self.canonical(name)
        if not rel:
            return
        self._ensure_parents(rel)
        entry = self.meta.get(rel)
        if entry is not None and entry["type"] != "dir":
            self._remove(rel)
        existed = rel in self.meta
        disk = self.disk(rel)
        os.makedirs(disk, exist_ok=True)
        self.meta[rel] = {
            "type": "dir",
            "mode": disk_mode_bits(mode),
            "uid": uid,
            "gid": gid,
            "mtime": mtime,
        }
        if not existed:
            self.counts["dirs"] += 1

    def add_file(self, name, src, size, mode, uid, gid, mtime):
        rel = self.canonical(name)
        if not rel:
            raise ApplyError("file entry with empty name: %r" % name)
        self._ensure_parents(rel)
        entry = self.meta.get(rel)
        if entry is not None and entry["type"] == "dir":
            self._remove_tree(rel)
        disk = self.disk(rel)
        _remove_any(disk)
        written = 0
        with open(disk, "wb") as f:
            while True:
                chunk = src.read(CHUNK)
                if not chunk:
                    break
                f.write(chunk)
                written += len(chunk)
        if size is not None and written != size:
            raise ApplyError(
                "short read for %r: wrote %d of %d bytes (corrupt layer?)" % (rel, written, size)
            )
        self.meta[rel] = {
            "type": "file",
            "mode": disk_mode_bits(mode),
            "uid": uid,
            "gid": gid,
            "mtime": mtime,
            "size": written,
        }
        self.counts["files"] += 1
        self.counts["files_written"] += 1
        self.counts["bytes_written"] += written
        _apply_owner_mode(disk, mode, mtime)

    def add_symlink(self, name, target, mode, uid, gid, mtime):
        rel = self.canonical(name)
        if not rel:
            raise ApplyError("symlink entry with empty name: %r" % name)
        self._ensure_parents(rel)
        self._remove_tree(rel) if rel in self.meta else _remove_any(self.disk(rel))
        self.meta[rel] = {
            "type": "symlink",
            "mode": disk_mode_bits(mode),
            "uid": uid,
            "gid": gid,
            "mtime": mtime,
            "target": target,
        }
        self.counts["symlinks"] += 1
        if self.symlink_mode == "skip":
            self.counts["symlinks_manifest_only"] += 1
            return
        if not self.symlinks_supported():
            if self.symlink_mode == "require":
                raise SymlinkPrivilegeError(
                    "cannot create the symlink %r -> %r: this account lacks"
                    " SeCreateSymbolicLinkPrivilege (WinError 1314). Enable Windows Developer"
                    " Mode (Settings > System > For developers), run elevated, run inside WSL, or"
                    " pass --symlink-mode auto/skip to build the tarball without on-disk symlinks."
                    % (rel, target)
                )
            self.counts["symlinks_manifest_only"] += 1
            return
        try:
            os.symlink(target, self.disk(rel), target_is_directory=target.endswith("/"))
            self.counts["symlinks_on_disk"] += 1
        except (OSError, NotImplementedError) as e:
            if self.symlink_mode == "require":
                raise SymlinkPrivilegeError("cannot create symlink %r -> %r: %s" % (rel, target, e))
            self.counts["symlinks_manifest_only"] += 1

    def add_hardlink(self, name, target_name, mode, uid, gid, mtime):
        rel = self.canonical(name)
        target_rel = self.canonical(target_name)
        if not rel:
            raise ApplyError("hardlink entry with empty name: %r" % name)
        self._ensure_parents(rel)
        if rel in self.meta:
            self._remove(rel)
        tgt_entry = self.meta.get(target_rel)
        if tgt_entry is None:
            raise ApplyError(
                "hardlink %r -> %r: target is not in the layer stack (out-of-order layer?)"
                % (rel, target_rel)
            )
        if tgt_entry["type"] not in ("file", "hardlink"):
            raise ApplyError(
                "hardlink %r -> %r: target is a %s, not a file" % (rel, target_rel, tgt_entry["type"])
            )
        group = tgt_entry.get("hard_group") or target_rel
        linked = False
        src_disk = self.disk(target_rel)
        dst_disk = self.disk(rel)
        _remove_any(dst_disk)
        if os.path.exists(src_disk):
            try:
                os.link(src_disk, dst_disk)
                linked = True
            except OSError:
                try:
                    shutil.copyfile(src_disk, dst_disk)
                except OSError as e:
                    raise ApplyError("hardlink %r -> %r failed and copy failed: %s" % (rel, target_rel, e))
        else:
            raise ApplyError("hardlink %r -> %r: target bytes missing on disk" % (rel, target_rel))
        self.meta[rel] = {
            "type": "hardlink",
            "mode": disk_mode_bits(mode),
            "uid": uid,
            "gid": gid,
            "mtime": mtime,
            "size": tgt_entry.get("size", 0),
            "hard_target": target_rel,
            "hard_group": group,
        }
        self.counts["hardlinks"] += 1
        if not linked:
            self.counts["hardlinks_copied"] += 1

    def add_whiteout(self, rel_name):
        rel = self.canonical(rel_name)
        if not rel:
            raise ApplyError("whiteout entry with empty name")
        existed = rel in self.meta or os.path.lexists(self.disk(rel))
        self._remove_tree(rel)
        if existed:
            self.counts["whiteouts"] += 1
            log("    whiteout: removed %r" % rel)

    def add_opaque(self, directory):
        rel = self.canonical(directory)
        prefix = rel + "/" if rel else ""
        victims = [p for p in self.meta if (p.startswith(prefix) if prefix else True)]
        for p in victims:
            self._remove(p)
        disk = self.disk(rel)
        if os.path.isdir(disk) and not os.path.islink(disk):
            for child in os.listdir(disk):
                _remove_any(os.path.join(disk, child))
        if rel and rel not in self.meta:
            os.makedirs(disk, exist_ok=True)
            self.meta[rel] = _dir_entry()
        self.counts["opaque_dirs"] += 1
        log("    opaque directory %r: cleared %d entr%s" % (rel or ".", len(victims), "y" if len(victims) == 1 else "ies"))

    def skip_device(self, name, dtype):
        self.counts["devices_skipped"] += 1
        if len(self.dropped_devices) < 20:
            self.dropped_devices.append("%s (%s)" % (name, dtype))

    # -- layer driver -------------------------------------------------------

    def apply_layer(self, blob_path, index, total):
        started = time.time()
        layers = self.counts.copy()
        mode = _layer_tar_mode(blob_path)
        with tarfile.open(blob_path, mode) as tf:
            for member in tf:
                name = member.name
                base = name.rsplit("/", 1)[-1]
                # Container-level markers that must never land in a rootfs.
                if base == WHITEOUT_OPAQUE:
                    self.add_opaque(name.rsplit("/", 1)[0] if "/" in name else "")
                    continue
                if base == WHITEOUT_PLINK:
                    continue
                if base.startswith(WHITEOUT_PREFIX):
                    directory = name.rsplit("/", 1)[0] if "/" in name else ""
                    victim = base[len(WHITEOUT_PREFIX) :]
                    self.add_whiteout((directory + "/" + victim) if directory else victim)
                    continue
                try:
                    rel_name = normalize_name(name)
                except ApplyError as e:
                    raise ApplyError("layer %d: %s" % (index, e))
                if not rel_name:
                    continue
                if member.isdir():
                    self.add_dir(rel_name, member.mode, member.uid, member.gid, member.mtime)
                elif member.issym():
                    self.add_symlink(
                        rel_name, member.linkname, member.mode, member.uid, member.gid, member.mtime
                    )
                elif member.islnk():
                    self.add_hardlink(
                        rel_name, member.linkname, member.mode, member.uid, member.gid, member.mtime
                    )
                elif member.isreg():
                    src = tf.extractfile(member)
                    if src is None:
                        raise ApplyError("layer %d: cannot read %r" % (index, rel_name))
                    with src:
                        self.add_file(
                            rel_name, src, member.size, member.mode, member.uid, member.gid, member.mtime
                        )
                elif member.ischr() or member.isblk():
                    self.skip_device(rel_name, "char" if member.ischr() else "block")
                elif member.isfifo():
                    self.skip_device(rel_name, "fifo")
                else:
                    self.skip_device(rel_name, "type %r" % member.type)
        # Directory modes/times are only final once every layer is applied; defer the
        # whole pass to finalize(). Record nothing else here.
        elapsed = time.time() - started
        delta = {k: self.counts[k] - layers[k] for k in self.counts}
        log(
            "    layer %d/%d applied in %.1fs: +%d files, +%d dirs, +%d symlinks, %d hardlinks,"
            " %d whiteouts, %d opaque"
            % (
                index,
                total,
                elapsed,
                delta["files"],
                delta["dirs"],
                delta["symlinks"],
                delta["hardlinks"],
                delta["whiteouts"],
                delta["opaque_dirs"],
            )
        )
        return elapsed

    def finalize(self):
        """Apply directory modes/times deepest-first (their mtimes change during layers)."""
        entries = sorted(
            ((p, e) for p, e in self.meta.items() if e["type"] == "dir"),
            key=lambda item: item[0].count("/"),
            reverse=True,
        )
        for rel, entry in entries:
            disk = self.disk(rel)
            if not os.path.isdir(disk):
                continue
            _apply_owner_mode(disk, entry["mode"], entry["mtime"])

    # -- tarball ------------------------------------------------------------

    def write_tar(self, dest, compress=True):
        """Emit a tarball that `wsl --import` can consume.

        Ordering matters: tar hardlink members must name a member archived *before*
        them, so regular files and symlinks go out first, then each hardlink group is
        emitted as one regular file followed by its LNKTYPE members.
        """
        os.makedirs(os.path.dirname(os.path.abspath(dest)) or ".", exist_ok=True)
        started = time.time()
        groups = {}
        for rel, entry in self.meta.items():
            if entry["type"] == "hardlink":
                groups.setdefault(entry["hard_group"], []).append(rel)
        dirs = sorted(p for p, e in self.meta.items() if e["type"] == "dir")
        symlinks = sorted(p for p, e in self.meta.items() if e["type"] == "symlink")
        regular = sorted(p for p, e in self.meta.items() if e["type"] == "file")
        members_only = {p for members in groups.values() for p in members}

        def add_reg(tf, rel):
            entry = self.meta[rel]
            ti = _tarinfo(rel, entry, tarfile.REGTYPE)
            ti.size = int(entry.get("size", 0))
            with open(self.disk(rel), "rb") as f:
                tf.addfile(ti, f)

        def add_link(tf, rel, target):
            ti = _tarinfo(rel, self.meta[rel], tarfile.LNKTYPE)
            ti.linkname = target
            tf.addfile(ti)

        raw = open(dest, "wb")
        try:
            gz = gzip.GzipFile(filename="", mode="wb", fileobj=raw, compresslevel=6) if compress else None
            out = gz if compress else raw
            with tarfile.open(fileobj=out, mode="w|", format=tarfile.GNU_FORMAT) as tf:
                for rel in dirs:
                    tf.addfile(_tarinfo(rel, self.meta[rel], tarfile.DIRTYPE))
                for rel in symlinks:
                    ti = _tarinfo(rel, self.meta[rel], tarfile.SYMTYPE)
                    ti.linkname = self.meta[rel]["target"]
                    tf.addfile(ti)
                for rel in regular:
                    add_reg(tf, rel)
                for group, members in sorted(groups.items()):
                    members = sorted(members)
                    root_exists = group in self.meta and self.meta[group]["type"] == "file"
                    rep = group if root_exists else members[0]
                    for rel in members:
                        if rel == rep:
                            add_reg(tf, rel)
                        else:
                            add_link(tf, rel, rep)
            if gz is not None:
                gz.close()
        finally:
            raw.close()
        elapsed = time.time() - started
        size = os.path.getsize(dest)
        digest = sha256_file(dest)
        log(
            "tarball %s: %s, sha256 %s, written in %.1fs"
            % (dest, mib(size), digest, elapsed)
        )
        # Verify the tarball round-trips before anyone imports it.
        verified = verify_tar(dest)
        return {"path": os.path.abspath(dest), "size": size, "sha256": digest, "elapsed": elapsed, "verify": verified}


def _tarinfo(rel, entry, typeflag):
    ti = tarfile.TarInfo(rel + "/" if typeflag == tarfile.DIRTYPE else rel)
    ti.type = typeflag
    ti.mode = disk_mode_bits(entry.get("mode", 0o755))
    ti.uid = entry.get("uid", 0)
    ti.gid = entry.get("gid", 0)
    ti.uname = "root"
    ti.gname = "root"
    ti.mtime = int(entry.get("mtime", 0) or 0)
    ti.size = 0
    return ti


def _dir_entry():
    return {"type": "dir", "mode": 0o755, "uid": 0, "gid": 0, "mtime": 0}


def _apply_owner_mode(disk, mode, mtime):
    bits = disk_mode_bits(mode)
    try:
        os.chmod(disk, bits & 0o777)
    except OSError:
        pass
    try:
        if mtime:
            os.utime(disk, (mtime, mtime), follow_symlinks=False)
    except (OSError, NotImplementedError, ValueError):
        pass


def _remove_any(path):
    if not os.path.lexists(path):
        return
    if os.path.islink(path):
        _unlink_quiet(path)
    elif os.path.isdir(path):
        shutil.rmtree(path, onerror=_rm_readonly)
    else:
        _unlink_quiet(path)


def _layer_tar_mode(path):
    with open(path, "rb") as f:
        magic = f.read(4)
    if magic.startswith(GZIP_MAGIC):
        return "r|gz"
    if magic == ZSTD_MAGIC:
        raise UnsupportedError(
            "%s is a zstd-compressed layer; this extractor supports gzip and plain tar only"
            % path
        )
    return "r|"


def verify_tar(path):
    """Read the archive back and return the checks the docs quote as evidence."""
    out = {
        "members": 0,
        "symlinks": 0,
        "hardlinks": 0,
        "regular_files": 0,
        "dirs": 0,
        "ikernel": None,
        "bin_is_symlink": None,
        "has_sh": False,
        "sh_path": None,
        "has_fwprep": False,
        "has_entrypoint": False,
        "notable_modes": [],
    }
    names = set()
    with tarfile.open(path, "r:gz" if _is_gzip(path) else "r:") as tf:
        for m in tf:
            out["members"] += 1
            name = m.name.rstrip("/")
            names.add(name)
            if m.issym():
                out["symlinks"] += 1
                if name == "bin":
                    out["bin_is_symlink"] = {"entry": name, "linkname": m.linkname}
            elif m.islnk():
                out["hardlinks"] += 1
            elif m.isdir():
                out["dirs"] += 1
            elif m.isreg():
                out["regular_files"] += 1
                if name == "usr/local/bin/ikernel":
                    f = tf.extractfile(m)
                    head = f.read(64) if f else b""
                    out["ikernel"] = {
                        "name": name,
                        "size": m.size,
                        "mode": "0o%o" % (m.mode & 0o7777),
                        "elf": _describe_elf(head),
                    }
                elif name == "usr/local/bin/fwprep":
                    out["has_fwprep"] = True
                elif name == "opt/idroid/docker/entrypoint.sh":
                    out["has_entrypoint"] = True
            if name in ("usr/local/bin/ikernel", "usr/bin/dash", "usr/bin/sh", "bin") and len(
                out["notable_modes"]
            ) < 8:
                kind = "dir" if m.isdir() else "symlink" if m.issym() else "hardlink" if m.islnk() else "file"
                extra = (" -> %s" % m.linkname) if (m.issym() or m.islnk()) else ""
                out["notable_modes"].append("%s mode 0o%o %s%s" % (name, m.mode & 0o7777, kind, extra))
    # Resolve /bin/sh the way the container would: through the /bin symlink.
    if out["bin_is_symlink"]:
        target = out["bin_is_symlink"]["linkname"].lstrip("/")
        candidate = target + "/sh"
        if candidate in names:
            out["has_sh"] = True
            out["sh_path"] = candidate
    if not out["has_sh"] and "usr/bin/sh" in names:
        out["has_sh"] = True
        out["sh_path"] = "usr/bin/sh"
    return out


def _is_gzip(path):
    with open(path, "rb") as f:
        return f.read(2) == GZIP_MAGIC


def _describe_elf(head):
    if len(head) < 20 or head[:4] != b"\x7fELF":
        return {"elf": False, "first_bytes": head[:8].hex()}
    ei_class = head[4]
    ei_data = head[5]
    e_type = int.from_bytes(head[16:18], "little" if ei_data == 1 else "big")
    e_machine = int.from_bytes(head[18:20], "little" if ei_data == 1 else "big")
    machines = {0xB7: "AArch64", 0x3E: "x86-64", 0x28: "ARM"}
    return {
        "elf": True,
        "class": {1: "ELF32", 2: "ELF64"}.get(ei_class, str(ei_class)),
        "endianness": {1: "little", 2: "big"}.get(ei_data, str(ei_data)),
        "type": {1: "ET_REL", 2: "ET_EXEC", 3: "ET_DYN", 4: "ET_CORE"}.get(e_type, str(e_type)),
        "machine": machines.get(e_machine, "0x%x" % e_machine),
        "machine_id": e_machine,
    }


# ---------------------------------------------------------------------- pipeline


def resolve_image(reg, ref, platform):
    index_body, ctype, index_digest = reg.get_manifest(ref)
    doc = json.loads(index_body)
    media = doc.get("mediaType") or ctype
    if "manifests" in doc or media in INDEX_TYPES:
        chosen = pick_manifest(doc, platform)
        log(
            "  image index -> %s %s (%s)"
            % (
                chosen.get("digest"),
                chosen.get("mediaType", "?"),
                "%s/%s" % ((chosen.get("platform") or {}).get("os", "?"), (chosen.get("platform") or {}).get("architecture", "?")),
            )
        )
        manifest_body, mctype, manifest_digest = reg.get_manifest(chosen["digest"])
        manifest = json.loads(manifest_body)
        if chosen.get("digest") and manifest_digest != chosen["digest"]:
            raise IntegrityError(
                "resolved manifest digest %s != index digest %s" % (manifest_digest, chosen["digest"])
            )
        if chosen.get("size") and len(manifest_body) != chosen["size"]:
            raise IntegrityError(
                "resolved manifest size %d != index size %d" % (len(manifest_body), chosen["size"])
            )
        return manifest, manifest_digest, index_digest
    # A single-platform repository: the tag resolves directly to a manifest.
    log("  tag resolves directly to an image manifest (no index)")
    return doc, index_digest, index_digest


def describe_layers(manifest):
    layers = manifest.get("layers") or []
    if not layers:
        raise UnsupportedError("manifest has no layers")
    total = 0
    rows = []
    for i, layer in enumerate(layers):
        mt = layer.get("mediaType", "")
        digest = layer.get("digest", "")
        size = int(layer.get("size") or 0)
        if not digest.startswith("sha256:"):
            raise UnsupportedError("layer %d has unsupported digest %r" % (i, digest))
        if mt in TAR_ZSTD_TYPES:
            raise UnsupportedError(
                "layer %d is zstd-compressed (%s); only gzip/plain tar layers are supported" % (i, mt)
            )
        if mt not in TAR_GZIP_TYPES + TAR_PLAIN_TYPES:
            log("  note: layer %d has unexpected media type %r; trying it as tar anyway" % (i, mt))
        total += size
        rows.append({"index": i, "mediaType": mt, "digest": digest, "size": size})
    return rows, total


def cmd_dry_run(args, reg, plan):
    log("")
    log("DRY RUN - nothing is downloaded and nothing is written.")
    log("  registry:      https://%s" % reg.registry)
    log("  repository:    %s" % args.repo)
    log("  reference:     %s" % args.ref)
    log("  platform:      %s/%s" % (plan["platform"]["os"], plan["platform"]["architecture"]))
    log("  index digest:  %s" % plan["index_digest"])
    if plan["manifest_digest"] != plan["index_digest"]:
        log("  image manifest:%s" % plan["manifest_digest"])
    cfg = plan["config"]
    if cfg:
        log("  config:        %s (%d bytes)" % (plan["config_digest"], plan["config_size"]))
        log("  image os/arch: %s/%s" % (cfg.get("os", "?"), cfg.get("architecture", "?")))
    log("  layers:        %d, %s compressed total" % (len(plan["layers"]), mib(plan["total_bytes"])))
    for row in plan["layers"]:
        log("    [%d] %s  %s" % (row["index"], row["digest"], mib(row["size"])))
    log("  rootfs target: %s" % (os.path.abspath(args.out) if args.out else "(none)"))
    if args.tar_gz:
        log("  tarball:       %s (gzip)" % os.path.abspath(args.tar_gz))
    if args.tar:
        log("  tarball:       %s (plain tar)" % os.path.abspath(args.tar))
    log("  cache:         %s" % (os.path.abspath(args.cache) if args.cache else "(temporary)"))
    return 0


def cmd_pull(args):
    platform = parse_platform(args.platform)
    if not args.out and not (args.tar_gz or args.tar):
        raise UsageError("nothing to do: pass --out DIR and/or --tar-gz FILE")
    reg = Registry(
        args.registry,
        args.repo,
        token=os.environ.get("IDROID_OCI_TOKEN") or args.token,
        timeout=args.timeout,
        retries=args.retries,
        chunk_size=max(1, args.chunk_size) << 20,
        parallel=max(1, args.parallel),
    )
    started = time.time()
    log("resolving %s/%s:%s for %s/%s" % (reg.registry, reg.repo, args.ref, platform["os"], platform["architecture"]))
    manifest, manifest_digest, index_digest = resolve_image(reg, args.ref, platform)
    layers, total = describe_layers(manifest)

    config = None
    config_digest = (manifest.get("config") or {}).get("digest")
    config_size = int((manifest.get("config") or {}).get("size") or 0)
    plan = {
        "platform": platform,
        "manifest_digest": manifest_digest,
        "index_digest": index_digest,
        "layers": layers,
        "total_bytes": total,
        "config": None,
        "config_digest": config_digest,
        "config_size": config_size,
    }
    if config_digest:
        try:
            body = reg.get_blob_bytes(config_digest, config_size or None)
            config = json.loads(body)
            plan["config"] = config
        except (RegistryError, IntegrityError, ValueError) as e:
            log("  warning: image config unavailable (%s); continuing" % e)
    if config:
        want_os = platform["os"]
        want_arch = platform["architecture"]
        got_os = config.get("os")
        got_arch = config.get("architecture")
        if (got_os and got_os != want_os) or (got_arch and got_arch != want_arch):
            raise UnsupportedError(
                "manifest platform %s/%s does not match config %s/%s"
                % (want_os, want_arch, got_os, got_arch)
            )
        log("  image config: os=%s architecture=%s, %d history entries" % (got_os, got_arch, len(config.get("history") or [])))
        env = ((config.get("config") or {}).get("Env") or [])
        for item in env:
            if item.startswith("IDROID_"):
                log("    env %s" % item)

    if args.dry_run:
        return cmd_dry_run(args, reg, plan)

    out_dir = os.path.abspath(args.out) if args.out else None
    if out_dir:
        if os.path.exists(out_dir):
            if os.listdir(out_dir):
                if not args.force:
                    raise UsageError(
                        "--out %s exists and is not empty; pass --force to delete its contents" % out_dir
                    )
                log("clearing existing %s (--force)" % out_dir)
                for child in os.listdir(out_dir):
                    _remove_any(os.path.join(out_dir, child))
        else:
            os.makedirs(out_dir, exist_ok=True)
    else:
        out_dir = tempfile.mkdtemp(prefix="idroid-rootfs-")
        log("no --out: using temporary directory %s" % out_dir)

    cache_dir = os.path.abspath(args.cache) if args.cache else tempfile.mkdtemp(prefix="idroid-oci-cache-")
    os.makedirs(cache_dir, exist_ok=True)

    overlay = Overlay(out_dir, symlink_mode=args.symlink_mode)
    if args.symlink_mode != "skip":
        overlay.symlinks_supported()

    downloaded = 0
    download_seconds = 0.0
    apply_seconds = 0.0
    layer_rows = []
    try:
        for row in layers:
            i = row["index"]
            blob = os.path.join(cache_dir, row["digest"].split(":", 1)[1])
            need = True
            if os.path.exists(blob) and os.path.getsize(blob) == row["size"]:
                log("layer %d/%d %s: cache hit (%s)" % (i + 1, len(layers), row["digest"], mib(row["size"])))
                actual = sha256_file(blob)
                if actual == row["digest"]:
                    need = False
                else:
                    log("  cached blob does not match its digest (%s); re-downloading" % actual)
                    _unlink_quiet(blob)
            if need:
                log("layer %d/%d %s: downloading %s" % (i + 1, len(layers), row["digest"], mib(row["size"])))
                got, secs = reg.download_blob(row["digest"], blob, row["size"], label="layer %d/%d" % (i + 1, len(layers)))
                downloaded += got
                download_seconds += secs
                log(
                    "  verified sha256 %s, %s in %.1fs (%s)"
                    % (row["digest"], mib(got), secs, human_rate(got, secs))
                )
            else:
                log("  verified cached sha256 %s" % row["digest"])
            apply_seconds += overlay.apply_layer(blob, i + 1, len(layers))
            layer_rows.append({"index": i, "digest": row["digest"], "size": row["size"], "mediaType": row["mediaType"], "cacheHit": not need})
        overlay.finalize()

        checks = inspector_checks(out_dir, overlay)
        elf = checks["ikernel"].get("elf") or {}
        if platform["architecture"] == "arm64" and elf.get("elf") and elf.get("machine") != "AArch64":
            raise IntegrityError(
                "ikernel is %r, but the image platform is arm64 - refusing to call this a usable rootfs"
                % (elf.get("machine"),)
            )
        report = {
            "tool": "extract-oci.py",
            "registry": "https://" + reg.registry,
            "repository": args.repo,
            "reference": args.ref,
            "platform": "%s/%s" % (platform["os"], platform["architecture"]),
            "indexDigest": index_digest,
            "manifestDigest": manifest_digest,
            "configDigest": config_digest,
            "configSize": config_size,
            "imageEnv": ((config or {}).get("config") or {}).get("Env"),
            "imageEntrypoint": ((config or {}).get("config") or {}).get("Entrypoint"),
            "layers": layer_rows,
            "compressedBytes": total,
            "downloadedBytes": downloaded,
            "downloadSeconds": round(download_seconds, 2),
            "downloadRequests": reg.blob_requests,
            "downloadRetries": reg.blob_retries,
            "applySeconds": round(apply_seconds, 2),
            "totalSeconds": round(time.time() - started, 2),
            "rootfs": out_dir,
            "symlinkMode": args.symlink_mode,
            "symlinksProbed": overlay._symlink_probe,
            "counts": overlay.counts,
            "droppedDevices": overlay.dropped_devices,
            "checks": checks,
        }
        tar_info = None
        tar_target = args.tar_gz or args.tar
        if tar_target:
            compress = bool(args.tar_gz)
            tar_info = overlay.write_tar(os.path.abspath(tar_target), compress=compress)
            report["tarball"] = tar_info
        report["ok"] = True
    finally:
        if not args.cache:
            shutil.rmtree(cache_dir, ignore_errors=True)

    if args.manifest:
        path = os.path.abspath(args.manifest)
    elif args.tar_gz or args.tar:
        path = os.path.abspath((args.tar_gz or args.tar) + ".manifest.json")
    else:
        path = out_dir.rstrip("\\/") + ".manifest.json"
    with open(path, "w", encoding="utf-8") as f:
        json.dump(report, f, indent=2, sort_keys=True)
        f.write("\n")

    summary = report["checks"]
    log("")
    log("=" * 78)
    log("rootfs:  %s" % out_dir)
    log("  files %d, dirs %d, symlinks %d (on disk %d, manifest-only %d), hardlinks %d, bytes %s"
        % (
            overlay.counts["files"],
            overlay.counts["dirs"],
            overlay.counts["symlinks"],
            overlay.counts["symlinks_on_disk"],
            overlay.counts["symlinks_manifest_only"],
            overlay.counts["hardlinks"],
            mib(overlay.counts["bytes_written"]),
        ))
    log("  whiteouts applied %d, opaque dirs %d, device nodes skipped %d"
        % (overlay.counts["whiteouts"], overlay.counts["opaque_dirs"], overlay.counts["devices_skipped"]))
    ik = summary.get("ikernel") or {}
    if ik.get("present"):
        log("  usr/local/bin/ikernel: %d bytes, sha256 %s, %s" % (ik["size"], ik["sha256"][:16] + "...", ik.get("elf", {}).get("machine")))
    else:
        log("  usr/local/bin/ikernel: MISSING")
    log("  bin/sh present: %s" % summary.get("sh_present"))
    log("  fwprep present: %s" % summary.get("fwprep_present"))
    if tar_info:
        log("tarball: %s (%s, sha256 %s)" % (tar_info["path"], mib(tar_info["size"]), tar_info["sha256"]))
        v = tar_info["verify"]
        log("  tar entries: %d (%d dirs, %d files, %d symlinks, %d hardlinks)"
            % (v["members"], v["dirs"], v["regular_files"], v["symlinks"], v["hardlinks"]))
        if v["ikernel"]:
            log("  tar usr/local/bin/ikernel: %d bytes, mode %s, elf %s"
                % (v["ikernel"]["size"], v["ikernel"]["mode"], v["ikernel"]["elf"].get("machine")))
        log("  tar bin entry: %s" % (v["bin_is_symlink"] or "not a symlink"))
    log("manifest: %s" % path)
    log("total %.1fs (download %.1fs, apply %.1fs)" % (report["totalSeconds"], download_seconds, apply_seconds))
    log("=" * 78)
    return 0


def inspector_checks(out_dir, overlay):
    """Checks run on the materialised directory; also used as acceptance evidence."""
    ik = os.path.join(out_dir, "usr", "local", "bin", "ikernel")
    fw = os.path.join(out_dir, "usr", "local", "bin", "fwprep")
    ep = os.path.join(out_dir, "opt", "idroid", "docker", "entrypoint.sh")
    checks = {
        "ikernel": {"present": os.path.isfile(ik)},
        "fwprep_present": os.path.isfile(fw),
        "entrypoint_present": os.path.isfile(ep),
        "sh_present": False,
        "sh_resolved": None,
        "bin_entry": None,
    }
    if not os.path.isfile(ik):
        raise ApplyError("extraction finished but usr/local/bin/ikernel is not a regular file")
    with open(ik, "rb") as f:
        head = f.read(64)
    checks["ikernel"].update(
        {
            "size": os.path.getsize(ik),
            "sha256": sha256_file(ik),
            "elf": _describe_elf(head),
            "mode": "0o%o" % (overlay.meta.get("usr/local/bin/ikernel", {}).get("mode", 0)),
        }
    )
    # /bin is a symlink to usr/bin in a usr-merged Debian rootfs; follow the manifest,
    # not the host filesystem, so this check works with or without on-disk symlinks.
    canon = overlay.canonical("bin/sh")
    checks["sh_resolved"] = canon
    checks["sh_present"] = canon in overlay.meta and overlay.meta[canon]["type"] in ("file", "hardlink")
    entry = overlay.meta.get("bin")
    if entry and entry["type"] == "symlink":
        checks["bin_entry"] = {"type": "symlink", "target": entry["target"]}
    elif entry:
        checks["bin_entry"] = {"type": entry["type"]}
    probe = overlay.meta.get("etc/os-release")
    if probe is None:
        probe_disk = os.path.join(out_dir, "etc", "os-release")
        if os.path.isfile(probe_disk):
            with open(probe_disk, "r", encoding="utf-8", errors="replace") as f:
                checks["os_release"] = f.read(400).strip()
    else:
        try:
            with open(os.path.join(out_dir, "etc", "os-release"), "r", encoding="utf-8", errors="replace") as f:
                checks["os_release"] = f.read(400).strip()
        except OSError:
            pass
    if not checks["sh_present"]:
        raise ApplyError("no usable /bin/sh in the extracted rootfs (%r); WSL will not start it" % canon)
    return checks


# ---------------------------------------------------------------------- selftest


def cmd_selftest(args):
    """Offline tests for the tricky parts of layer application and tar emission."""
    failures = []
    tmp = tempfile.mkdtemp(prefix="idroid-oci-selftest-")

    def make_layer(path, members, compress=True):
        mode = "w:gz" if compress else "w"
        with tarfile.open(path, mode) as tf:
            for spec in members:
                name = spec["name"]
                ti = tarfile.TarInfo(name)
                ti.mode = spec.get("mode", 0o644)
                ti.mtime = spec.get("mtime", 1700000000)
                ti.uid = spec.get("uid", 0)
                ti.gid = spec.get("gid", 0)
                kind = spec.get("type", "file")
                if kind == "dir":
                    ti.type = tarfile.DIRTYPE
                    ti.mode = spec.get("mode", 0o755)
                    tf.addfile(ti)
                elif kind == "symlink":
                    ti.type = tarfile.SYMTYPE
                    ti.linkname = spec["linkname"]
                    ti.mode = spec.get("mode", 0o777)
                    tf.addfile(ti)
                elif kind == "hardlink":
                    ti.type = tarfile.LNKTYPE
                    ti.linkname = spec["linkname"]
                    tf.addfile(ti)
                else:
                    data = spec.get("data", b"")
                    if isinstance(data, str):
                        data = data.encode()
                    ti.type = tarfile.REGTYPE
                    ti.size = len(data)
                    tf.addfile(ti, io.BytesIO(data))

    def check(label, cond, detail=""):
        if cond:
            print("  PASS  %s%s" % (label, (" - " + detail) if detail else ""))
        else:
            print("  FAIL  %s%s" % (label, (" - " + detail) if detail else ""))
            failures.append(label)

    print("overlay engine self-test (no network, no registry)")
    # -- layer 1: base tree
    l1 = os.path.join(tmp, "l1.tar.gz")
    make_layer(
        l1,
        [
            {"name": "usr/", "type": "dir"},
            {"name": "usr/bin/", "type": "dir"},
            {"name": "usr/bin/dash", "type": "file", "data": "#!/bin/sh\n", "mode": 0o755},
            {"name": "usr/bin/sh", "type": "symlink", "linkname": "dash"},
            {"name": "usr/lib/", "type": "dir"},
            {"name": "usr/lib/up", "type": "symlink", "linkname": "../bin/dash"},
            {"name": "usr/lib/esc", "type": "symlink", "linkname": "../../../etc/escape"},
            {"name": "usr/bin/tool", "type": "file", "data": "tool-bytes", "mode": 0o4755},
            {"name": "usr/local/bin/ikernel", "type": "file", "data": b"\x7fELF" + b"\x00" * 60, "mode": 0o755},
            {"name": "etc/", "type": "dir"},
            {"name": "etc/keep.conf", "type": "file", "data": "keep", "mode": 0o600},
            {"name": "etc/stale.conf", "type": "file", "data": "stale", "mode": 0o644},
            {"name": "opt/olddir/", "type": "dir"},
            {"name": "opt/olddir/child", "type": "file", "data": "child", "mode": 0o644},
            {"name": "opt/flipdir/", "type": "dir"},
            {"name": "opt/flipdir/inside", "type": "file", "data": "inside", "mode": 0o644},
            {"name": "bin", "type": "symlink", "linkname": "usr/bin"},
            {"name": "usr/bin/twin", "type": "file", "data": "x" * 4096, "mode": 0o644},
            {"name": "usr/bin/twin2", "type": "hardlink", "linkname": "usr/bin/twin"},
        ],
    )
    # -- layer 2: whiteouts, opaque dir, file-over-dir, path through symlink
    l2 = os.path.join(tmp, "l2.tar.gz")
    make_layer(
        l2,
        [
            {"name": "etc/.wh.stale.conf", "type": "file", "data": ""},
            {"name": "opt/olddir/.wh..wh..opq", "type": "file", "data": ""},
            {"name": "opt/olddir/fresh", "type": "file", "data": "fresh", "mode": 0o644},
            {"name": "opt/flipdir", "type": "file", "data": "now-a-file", "mode": 0o644},
            {"name": "bin/through-symlink", "type": "file", "data": "via-bin", "mode": 0o644},
            {"name": "etc/keep.conf", "type": "symlink", "linkname": "stale.conf"},
        ],
    )
    root = os.path.join(tmp, "root")
    ov = Overlay(root, symlink_mode="skip")  # exercises the manifest-only symlink path
    ov.symlinks_supported()
    ov.apply_layer(l1, 1, 2)
    ov.apply_layer(l2, 2, 2)
    ov.finalize()

    check("meta has usr/local/bin/ikernel", "usr/local/bin/ikernel" in ov.meta)
    check("ikernel mode recorded 0o755", ov.meta["usr/local/bin/ikernel"]["mode"] == 0o755)
    check("setuid bit preserved on usr/bin/tool", ov.meta["usr/bin/tool"]["mode"] == 0o4755,
          "mode 0o%o" % ov.meta["usr/bin/tool"]["mode"])
    check("whiteout removed etc/stale.conf", "etc/stale.conf" not in ov.meta)
    check("whiteout kept etc/keep.conf", "etc/keep.conf" in ov.meta)
    check("opaque dir cleared child", "opt/olddir/child" not in ov.meta)
    check("opaque dir kept fresh file", "opt/olddir/fresh" in ov.meta)
    check("regular file replaced a directory", ov.meta["opt/flipdir"]["type"] == "file",
          "opt/flipdir inside removed: %s" % ("opt/flipdir/inside" not in ov.meta))
    check("symlink bin -> usr/bin recorded", ov.meta.get("bin", {}).get("type") == "symlink",
          ov.meta.get("bin", {}).get("target", ""))
    check("path through symlink resolved to usr/bin/through-symlink",
          "usr/bin/through-symlink" in ov.meta,
          "canonical(bin/through-symlink)=%r" % ov.canonical("bin/through-symlink"))
    check("nested relative symlink /usr/bin/sh -> dash resolved inside its directory",
          ov.canonical("usr/bin/sh") == "usr/bin/dash",
          "canonical(usr/bin/sh)=%r" % ov.canonical("usr/bin/sh"))
    check("bin/sh resolves through two symlinks to usr/bin/dash",
          ov.canonical("bin/sh") == "usr/bin/dash",
          "canonical(bin/sh)=%r" % ov.canonical("bin/sh"))
    check("symlink target with '..' resolves (usr/lib/up -> ../bin/dash)",
          ov.canonical("usr/lib/up") == "usr/bin/dash",
          "canonical(usr/lib/up)=%r" % ov.canonical("usr/lib/up"))
    try:
        escaped = ov.canonical("usr/lib/esc")
        check("symlink target escaping the root is refused", False, "resolved to %r" % escaped)
    except ApplyError as e:
        check("symlink target escaping the root is refused", True, str(e)[:50])
    check("hardlink recorded", ov.meta.get("usr/bin/twin2", {}).get("type") == "hardlink")
    check("symlinks manifest-only counted", ov.counts["symlinks_manifest_only"] >= 1,
          "%d manifest-only" % ov.counts["symlinks_manifest_only"])
    # -- path traversal must be refused
    bad = os.path.join(tmp, "evil.tar.gz")
    make_layer(bad, [{"name": "../escaped", "type": "file", "data": "nope"}])
    ov2 = Overlay(os.path.join(tmp, "root2"), symlink_mode="skip")
    try:
        ov2.apply_layer(bad, 1, 1)
        check("path traversal rejected", False, "no exception")
    except ApplyError as e:
        check("path traversal rejected", True, str(e)[:60])

    tar_path = os.path.join(tmp, "out.tar.gz")
    info = ov.write_tar(tar_path, compress=True)
    v = info["verify"]
    check("tarball symlink entries emitted", v["symlinks"] >= 1, "%d symlinks" % v["symlinks"])
    check("tarball hardlink entries emitted", v["hardlinks"] >= 1, "%d hardlinks" % v["hardlinks"])
    check("tarball carries ikernel", bool(v["ikernel"]) and v["ikernel"]["size"] > 0,
          json.dumps(v["ikernel"])) 
    check("tarball bin is symlink to usr/bin",
          bool(v["bin_is_symlink"]) and v["bin_is_symlink"]["linkname"] == "usr/bin")
    with tarfile.open(tar_path, "r:gz") as tf:
        names = {m.name: m for m in tf}
        check("tarball has usr/bin/through-symlink", "usr/bin/through-symlink" in names)
        check("tarball twin2 is a hardlink", names["usr/bin/twin2"].islnk(),
              names["usr/bin/twin2"].linkname)
        check("tarball mode of usr/bin/tool is 0o4755", (names["usr/bin/tool"].mode & 0o7777) == 0o4755,
              "0o%o" % (names["usr/bin/tool"].mode & 0o7777))
        check("tarball etc/stale.conf gone", "etc/stale.conf" not in names)
    shutil.rmtree(tmp, ignore_errors=True)
    if failures:
        print("\nSELFTEST FAILED: %d case(s): %s" % (len(failures), ", ".join(failures)))
        return 8
    print("\nSELFTEST PASSED")
    return 0


# -------------------------------------------------------------------------- main


def build_parser():
    p = argparse.ArgumentParser(
        description="Pull the iDroid OCI image from ghcr.io and build a WSL2 rootfs.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=__doc__.split("Exit codes:")[0].split("Usage\n-----")[-1],
    )
    p.add_argument("--registry", default=DEFAULT_REGISTRY, help="registry host (default %(default)s)")
    p.add_argument("--repo", default=DEFAULT_REPO, help="repository path (default %(default)s)")
    p.add_argument("--ref", default=DEFAULT_REF, help="tag or digest (default %(default)s)")
    p.add_argument("--platform", default=DEFAULT_PLATFORM, help="os/arch[/variant] to resolve (default %(default)s)")
    p.add_argument("--out", metavar="DIR", help="rootfs directory to materialise")
    p.add_argument("--tar-gz", metavar="FILE", help="also write a gzip-compressed tarball for wsl --import")
    p.add_argument("--tar", metavar="FILE", help="also write an uncompressed tarball for wsl --import")
    p.add_argument("--cache", metavar="DIR", help="keep downloaded layer blobs in DIR (reused on later runs)")
    p.add_argument(
        "--symlink-mode",
        choices=("auto", "require", "skip"),
        default="auto",
        help="auto: create symlinks if the host allows it, else record them in the manifest (default);"
        " require: fail if they cannot be created; skip: never create them on disk",
    )
    p.add_argument("--manifest", metavar="FILE", help="write the JSON report here")
    p.add_argument("--force", action="store_true", help="clear --out if it is not empty")
    p.add_argument("--dry-run", action="store_true", help="resolve and print the plan, download nothing")
    p.add_argument("--selftest", action="store_true", help="run offline overlay/tar tests and exit")
    p.add_argument("--token", help="bearer token for the registry (default: anonymous)")
    p.add_argument("--timeout", type=int, default=120, help="HTTP timeout seconds (default %(default)s)")
    p.add_argument("--retries", type=int, default=4, help="download attempts per chunk (default %(default)s)")
    p.add_argument(
        "--parallel",
        type=int,
        default=4,
        help="parallel byte-range connections per layer blob (default %(default)s); raise it on"
        " a throttled link, set 1 to force one connection",
    )
    p.add_argument(
        "--chunk-size",
        type=int,
        default=2,
        help="MiB per resumable Range request for layer blobs (default %(default)s); a dropped"
        " connection costs at most one chunk",
    )
    p.add_argument("--quiet", action="store_true", help="only print the final summary")
    return p


def main(argv=None):
    args = build_parser().parse_args(argv)
    if args.selftest:
        try:
            return cmd_selftest(args)
        except Exception as e:  # noqa: BLE001 - self-test must report, not traceback
            print("SELFTEST ERROR: %s: %s" % (type(e).__name__, e))
            import traceback

            traceback.print_exc()
            return 8
    try:
        return cmd_pull(args)
    except UsageError as e:
        log("usage error: %s" % e)
        return 2
    except SymlinkPrivilegeError as e:
        log("error: %s" % e)
        return 7
    except IntegrityError as e:
        log("integrity error: %s" % e)
        return 4
    except UnsupportedError as e:
        log("unsupported: %s" % e)
        return 6
    except RegistryError as e:
        log("registry error: %s" % e)
        return 3
    except ApplyError as e:
        log("apply error: %s" % e)
        return 5
    except KeyboardInterrupt:
        log("interrupted")
        return 130


if __name__ == "__main__":
    sys.exit(main())
