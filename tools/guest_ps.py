#!/usr/bin/env python3
"""Send commands to the guest's second serial console and print the replies."""
import socket, sys, time

port = int(sys.argv[1]) if len(sys.argv) > 1 else 4457
cmds = sys.argv[2:] or ["echo SHELL_OK", "cat /proc/1/comm", "ps", "ls /proc"]
s = socket.create_connection(("127.0.0.1", port), 5)
s.settimeout(2)
time.sleep(1)
for cmd in cmds:
    s.sendall((cmd + "; echo __D__\n").encode())
    buf = b""
    start = time.time()
    while time.time() - start < 8:
        try:
            d = s.recv(8192)
            if not d:
                break
            buf += d
            if b"__D__" in buf:
                break
        except socket.timeout:
            break
    print("---", cmd, "---")
    print(buf.decode("utf-8", "replace")[-4000:])
s.close()
