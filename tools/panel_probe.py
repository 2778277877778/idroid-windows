#!/usr/bin/env python3
"""Read the iDroid panel link from the Windows side and save the first frame as PNG."""
import socket, struct, sys, time, os

host, port, out, seconds = sys.argv[1], int(sys.argv[2]), sys.argv[3], int(sys.argv[4])
s = socket.create_connection((host, port), timeout=5)
s.settimeout(5)
frames = 0
start = time.time()
first = None
try:
    while time.time() - start < seconds:
        hdr = b""
        while len(hdr) < 16:
            c = s.recv(16 - len(hdr))
            if not c:
                raise SystemExit("closed")
            hdr += c
        magic, a, b, c = struct.unpack("<IIII", hdr)
        if magic == 0x42464449:  # IDFB
            w, h, seq = a, b, c
            data = b""
            need = w * h * 4
            while len(data) < need:
                chunk = s.recv(min(1 << 20, need - len(data)))
                if not chunk:
                    raise SystemExit("closed mid-frame")
                data += chunk
            frames += 1
            if first is None:
                first = (w, h, data)
                print(f"frame {w}x{h} seq={seq} bytes={len(data)}")
            if frames % 10 == 0:
                print(f"frames={frames} elapsed={time.time()-start:.1f}s")
        elif magic == 0x57504449:  # IDPW
            print(f"power on={a} refresh={b}")
        elif magic == 0x52534449:  # IDSR
            print(f"sensor {a} interval {b} us")
        else:
            print(f"unknown header 0x{magic:08x}")
            break
except socket.timeout:
    print("timeout")
finally:
    s.close()

if first:
    w, h, data = first
    # RGBA8 -> PNG via Pillow if present, else PPM
    try:
        from PIL import Image
        img = Image.frombytes("RGBA", (w, h), data)
        img.save(out)
        print("saved", out, img.size)
    except Exception as e:
        ppm = out + ".ppm"
        with open(ppm, "wb") as f:
            f.write(b"P6\n%d %d\n255\n" % (w, h))
            rgb = bytearray(w * h * 3)
            for i in range(w * h):
                rgb[i*3:i*3+3] = data[i*4:i*4+3]
            f.write(rgb)
        print("Pillow unavailable (%s); saved %s" % (e, ppm))
else:
    print("no frames")
