#!/usr/bin/env python3
"""Send one shell command to the guest's Python command server and print its output."""
import socket, sys, time

arg = sys.argv[1]
if arg.startswith("@"):
    cmd = open(arg[1:], "r", encoding="utf-8").read()
else:
    cmd = arg

s = socket.create_connection(("127.0.0.1", 2323), 5)
s.settimeout(3)
time.sleep(0.5)
s.sendall(cmd.encode() + b"\n")
buf = b""
start = time.time()
while time.time() - start < 30:
    try:
        d = s.recv(65536)
        if not d:
            break
        buf += d
        if b"__D__" in buf:
            break
    except socket.timeout:
        break
print(buf.decode("utf-8", "replace"))
s.close()
