#!/usr/bin/env python3
"""A tiny command server for the guest, reachable through QEMU hostfwd 127.0.0.1:2323.

Each line is run with /bin/sh; stdout+stderr are returned, then a __D__ marker.
"""
import socket, subprocess

s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("0.0.0.0", 2323))
s.listen(2)
while True:
    c, _ = s.accept()
    f = c.makefile("rwb", 0)
    try:
        while True:
            line = f.readline()
            if not line:
                break
            cmd = line.decode("utf-8", "replace").strip()
            if not cmd:
                continue
            if cmd in ("exit", "quit"):
                break
            try:
                p = subprocess.run(cmd, shell=True, capture_output=True, timeout=60)
                out = p.stdout + p.stderr
            except Exception as e:
                out = ("error: %s" % e).encode()
            f.write(out + b"\n__D__\n")
    except Exception:
        pass
    finally:
        try:
            c.close()
        except Exception:
            pass
