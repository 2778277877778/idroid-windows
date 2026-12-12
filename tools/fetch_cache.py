#!/usr/bin/env python3
"""List or download the guest's dyld shared cache through the QEMU hostfwd HTTP server."""
import os, re, sys, urllib.request

BASE = "http://127.0.0.1:2324/"
OUT = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "runtime", "vm", "dyldcache")

html = urllib.request.urlopen(BASE, timeout=10).read().decode()
names = sorted(set(re.findall(r'href="(dyld_shared_cache_arm64e[^"]*)"', html)))
print(len(names), "files")
total = 0
sizes = {}
for n in names:
    req = urllib.request.Request(BASE + n, method="HEAD")
    sz = int(urllib.request.urlopen(req, timeout=10).headers.get("Content-Length", "0"))
    sizes[n] = sz
    total += sz
    print(n, sz)
print("total", total)

if "--download" in sys.argv:
    os.makedirs(OUT, exist_ok=True)
    for n in names:
        dest = os.path.join(OUT, n)
        if os.path.exists(dest) and os.path.getsize(dest) == sizes[n]:
            print("skip", n)
            continue
        print("get", n, sizes[n])
        with urllib.request.urlopen(BASE + n, timeout=60) as r, open(dest, "wb") as f:
            while True:
                b = r.read(1 << 20)
                if not b:
                    break
                f.write(b)
        print("done", n, os.path.getsize(dest))
