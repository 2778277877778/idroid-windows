#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Extract a linux/arm64 OCI image into one tar that preserves symlinks and whiteouts.

The iDroid rootfs comes from ghcr.io/tiann/idroid:latest. Docker is not installed on this
host, and Windows cannot create the image's symlinks without a privilege, so this writes the
final tar directly from the registry layers: no host extraction, no privilege required.
"""
import argparse, hashlib, io, json, os, sys, tarfile, time, urllib.request

UA = {"User-Agent": "idroid-win-oci/1.0"}

def get(url, headers=None):
    req = urllib.request.Request(url, headers={**UA, **(headers or {})})
    return urllib.request.urlopen(req, timeout=120)

def token(registry, repo):
    u = f"https://{registry}/token?scope=repository:{repo}:pull&service={registry}"
    with get(u) as r:
        return json.load(r)["token"]

def manifest(registry, repo, ref, tok):
    u = f"https://{registry}/v2/{repo}/manifests/{ref}"
    with get(u, {"Authorization": "Bearer " + tok,
                 "Accept": "application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.v2+json"}) as r:
        return json.load(r), r.headers.get("Content-Type", "")

def blob(registry, repo, digest, size, tok):
    """Download one layer with Range resume; ghcr.io sometimes closes large bodies early."""
    import tempfile
    tmp = tempfile.NamedTemporaryFile(delete=False)
    got = 0
    try:
        for attempt in range(1, 9):
            headers = {"Authorization": "Bearer " + tok}
            if got:
                headers["Range"] = f"bytes={got}-"
            with get(f"https://{registry}/v2/{repo}/blobs/{digest}", headers) as r:
                if got and r.status != 206:
                    # Server ignored Range; start the layer over.
                    got = 0
                    tmp.seek(0)
                    tmp.truncate()
                while True:
                    chunk = r.read(1 << 20)
                    if not chunk:
                        break
                    tmp.write(chunk)
                    got += len(chunk)
            if got >= size:
                break
            print(f"  short read {got}/{size}, retrying ({attempt})")
            time.sleep(1)
        if got != size:
            raise SystemExit(f"layer {digest}: got {got}/{size} bytes")
        tmp.flush()
        h = hashlib.sha256()
        with open(tmp.name, "rb") as f:
            for chunk in iter(lambda: f.read(1 << 20), b""):
                h.update(chunk)
        if "sha256:" + h.hexdigest() != digest:
            raise SystemExit(f"digest mismatch for {digest}")
        with open(tmp.name, "rb") as f:
            return f.read()
    finally:
        tmp.close()
        try:
            os.unlink(tmp.name)
        except OSError:
            pass

def norm(name):
    name = name.replace("\\", "/")
    while name.startswith("./"):
        name = name[2:]
    name = name.lstrip("/")
    return name

def apply_layer(data, entries):
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:*") as tf:
        for m in tf:
            name = norm(m.name)
            if not name:
                continue
            base = name.rsplit("/", 1)[-1]
            parent = name.rsplit("/", 1)[0] if "/" in name else ""
            if base == ".wh..wh..opq":
                for p in list(entries):
                    if p == parent or p.startswith(parent + "/"):
                        if p != parent:
                            del entries[p]
                continue
            if base.startswith(".wh."):
                victim = (parent + "/" if parent else "") + base[4:]
                for p in list(entries):
                    if p == victim or p.startswith(victim + "/"):
                        del entries[p]
                continue
            content = None
            if m.isreg():
                f = tf.extractfile(m)
                content = f.read() if f else b""
            entries[name] = {
                "type": m.type, "mode": m.mode, "uid": m.uid, "gid": m.gid,
                "mtime": int(m.mtime), "link": m.linkname, "content": content,
                "devmajor": m.devmajor, "devminor": m.devminor,
            }

def add_parents(path, entries):
    parts = path.split("/")[:-1]
    cur = ""
    for p in parts:
        cur = p if not cur else cur + "/" + p
        if cur not in entries:
            entries[cur] = {"type": tarfile.DIRTYPE, "mode": 0o755, "uid": 0, "gid": 0,
                            "mtime": 0, "link": "", "content": None, "devmajor": 0, "devminor": 0}

def write_tar(path, entries):
    with tarfile.open(path, "w", format=tarfile.PAX_FORMAT) as tf:
        for name in sorted(entries, key=lambda p: (p.count("/"), p)):
            e = entries[name]
            ti = tarfile.TarInfo(name)
            ti.mode = e["mode"] & 0o7777
            ti.uid = e["uid"]; ti.gid = e["gid"]; ti.mtime = e["mtime"]
            if e["type"] == tarfile.DIRTYPE:
                ti.type = tarfile.DIRTYPE
                tf.addfile(ti)
            elif e["type"] == tarfile.SYMTYPE:
                ti.type = tarfile.SYMTYPE; ti.linkname = e["link"]
                tf.addfile(ti)
            elif e["type"] == tarfile.LNKTYPE:
                ti.type = tarfile.LNKTYPE; ti.linkname = norm(e["link"])
                tf.addfile(ti)
            elif e["type"] == tarfile.CHRTYPE or e["type"] == tarfile.BLKTYPE:
                ti.type = e["type"]; ti.devmajor = e["devmajor"]; ti.devminor = e["devminor"]
                tf.addfile(ti)
            elif e["type"] == tarfile.FIFOTYPE:
                ti.type = tarfile.FIFOTYPE
                tf.addfile(ti)
            else:
                content = e["content"] or b""
                ti.type = tarfile.REGTYPE; ti.size = len(content)
                tf.addfile(ti, io.BytesIO(content))

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--registry", default="ghcr.io")
    ap.add_argument("--repo", default="tiann/idroid")
    ap.add_argument("--ref", default="latest")
    ap.add_argument("--platform", default="linux/arm64")
    ap.add_argument("--out", required=True)
    ap.add_argument("--cache", default="")
    ap.add_argument("--manifest", default="")
    args = ap.parse_args()

    tok = token(args.registry, args.repo)
    idx, ctype = manifest(args.registry, args.repo, args.ref, tok)
    plat = args.platform
    if "manifests" in idx:
        want = [m for m in idx["manifests"] if f'{m["platform"]["os"]}/{m["platform"]["architecture"]}' == plat]
        if not want:
            raise SystemExit(f"no {plat} manifest")
        man, _ = manifest(args.registry, args.repo, want[0]["digest"], tok)
    else:
        man = idx
    layers = man["layers"]
    print(f"platform {plat}: {len(layers)} layers, config {man['config']['digest']}")
    entries = {}
    os.makedirs(os.path.dirname(os.path.abspath(args.out)) or ".", exist_ok=True)
    for i, l in enumerate(layers, 1):
        print(f"layer {i}/{len(layers)} {l['digest']} {l['size']/1048576:.2f} MiB")
        data = blob(args.registry, args.repo, l["digest"], l["size"], tok)
        apply_layer(data, entries)
        print(f"  entries now {len(entries)}")
    for p in list(entries):
        add_parents(p, entries)
    write_tar(args.out, entries)
    size = os.path.getsize(args.out)
    has_ikernel = "usr/local/bin/ikernel" in entries
    has_fwprep = "usr/local/bin/fwprep" in entries
    print(f"wrote {args.out}: {size} bytes, {len(entries)} entries, ikernel={has_ikernel}, fwprep={has_fwprep}")
    report = {"registry": args.registry, "repo": args.repo, "ref": args.ref, "platform": plat,
              "layers": [l["digest"] for l in layers], "tar_bytes": size, "entries": len(entries),
              "ikernel": has_ikernel, "fwprep": has_fwprep}
    if args.manifest:
        with open(args.manifest, "w") as f:
            json.dump(report, f, indent=2)
    return 0

if __name__ == "__main__":
    sys.exit(main())
