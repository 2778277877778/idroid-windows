#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Drive a QEMU serial console exposed as ``-serial tcp:127.0.0.1:PORT,server,nowait``.

QEMU is started by the caller (see ``boot-test.ps1`` / ``start.ps1``); this is the
"expect" side: connect to the socket, collect the console stream, wait for a prompt
(or any regex), optionally send lines, and write a transcript.

Every run ends with a JSON block on stdout so a caller can assert on it:

    {"ok": true, "prompts_seen": [...], "transcript": "...", "commands": [...]}

The transcript is written verbatim *and* an ANSI-stripped copy, because the Linux
console emits colour/erase sequences that make a raw capture unreadable in a log
viewer.

Usage:
    python expect_serial.py --port 4500 --transcript logs/serial.log \
        --expect 'login:|/ #' --send '' --command 'uname -a'
"""

from __future__ import annotations

import argparse
import json
import os
import re
import socket
import sys
import time

ANSI = re.compile(rb"\x1b\[[0-9;?]*[A-Za-z]|\x1b\][^\x07]*\x07|\x1b[()][A-Za-z0-9]|\r")


def strip_ansi(data: bytes) -> str:
    text = ANSI.sub(b"", data).decode("utf-8", "replace")
    return text.replace("\x00", "")


class Console:
    def __init__(self, host: str, port: int, connect_timeout: float = 30.0):
        self.buf = bytearray()
        self.host, self.port = host, port
        deadline = time.time() + connect_timeout
        last: Exception | None = None
        while time.time() < deadline:
            try:
                self.sock = socket.create_connection((host, port), timeout=5)
                self.sock.settimeout(0.5)
                return
            except OSError as exc:
                last = exc
                time.sleep(0.5)
        raise RuntimeError(f"could not connect to serial {host}:{port}: {last}")

    def pump(self, seconds: float) -> bytes:
        """Read whatever arrives within ``seconds``."""
        end = time.time() + seconds
        got = bytearray()
        while time.time() < end:
            try:
                chunk = self.sock.recv(65536)
            except socket.timeout:
                continue
            except OSError:
                break
            if not chunk:
                break
            got += chunk
            self.buf += chunk
        return bytes(got)

    def send(self, text: str) -> None:
        self.sock.sendall(text.encode())

    def wait_for(self, pattern: str, timeout: float, on_data=None) -> bool:
        # The buffer is bytes (console output is not guaranteed UTF-8 mid-sequence),
        # so the pattern is compiled as bytes. ANSI escapes are stripped from the
        # search copy: a prompt is often followed by a cursor-position query such as
        # ESC[6n, and matching against raw bytes then fails on a lookahead like '#$'.
        rx = re.compile(pattern.encode("utf-8"))
        end = time.time() + timeout
        while time.time() < end:
            data = self.pump(0.5)
            if data and on_data:
                on_data(data)
            if rx.search(strip_ansi(bytes(self.buf)).encode("utf-8")):
                return True
        return False

    def drain_marker(self) -> None:
        self.buf.clear()

    def close(self) -> None:
        try:
            self.sock.close()
        except OSError:
            pass


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Expect-style driver for a QEMU serial socket")
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, required=True)
    ap.add_argument("--transcript", required=True, help="raw transcript file")
    ap.add_argument("--expect", default=r"login:|~ #|/ #|# $|localhost:|emergency recovery shell",
                    help="regex that means 'a shell or login prompt appeared'")
    ap.add_argument("--expect-timeout", type=float, default=180.0)
    ap.add_argument("--boot-timeout", type=float, default=5.0,
                    help="how long to keep reading even without a prompt match")
    ap.add_argument("--send", action="append", default=[],
                    help="line to send once a prompt is seen (repeatable; '' = bare newline)")
    ap.add_argument("--command", action="append", default=[],
                    help="shell command to send after the prompt; output is captured")
    ap.add_argument("--command-settle", type=float, default=6.0,
                    help="seconds to read after sending each command")
    ap.add_argument("--json-out", default=None)
    args = ap.parse_args(argv)

    os.makedirs(os.path.dirname(os.path.abspath(args.transcript)) or ".", exist_ok=True)
    raw = bytearray()
    started = time.time()
    prompts: list[str] = []
    command_results: list[dict] = []
    ok = False
    error = None

    # The transcript is written as bytes arrive, so a crash or kill mid-run still
    # leaves the console output that actually came out of the guest.
    sink = open(args.transcript, "wb")

    def record(chunk: bytes) -> None:
        raw.extend(chunk)
        sink.write(chunk)
        sink.flush()

    try:
        con = Console(args.host, args.port)
    except RuntimeError as exc:
        sink.close()
        payload = {"ok": False, "error": str(exc), "transcript": args.transcript}
        print(json.dumps(payload, indent=2))
        return 1

    try:
        # Phase 1: wait for the guest to reach a prompt.
        matched = con.wait_for(args.expect, args.expect_timeout, on_data=record)
        if matched:
            ok = True
            prompts.append(args.expect)
        else:
            error = (f"no prompt matching {args.expect!r} within "
                     f"{args.expect_timeout:.0f}s ({len(raw)} bytes captured)")
        # Phase 2: nudge the console and capture the extra output.
        for line in args.send or ([ "" ] if not args.command else []):
            con.send(line + "\n")
            record(con.pump(1.0))
        # Phase 3: run shell commands one at a time and capture their output.
        for cmd in args.command:
            con.drain_marker()
            con.send(cmd + "\n")
            chunk = con.pump(args.command_settle)
            record(chunk)
            text = strip_ansi(chunk)
            command_results.append({
                "command": cmd,
                "echo": text[-4000:],
                "bytes": len(chunk),
            })
        con.send("\n")
        record(con.pump(0.5))
    except Exception as exc:                      # noqa: BLE001 - always report
        error = f"{type(exc).__name__}: {exc}"
        ok = False
    finally:
        con.close()

    text_all = strip_ansi(bytes(raw))
    sink.close()
    clean_path = os.path.splitext(args.transcript)[0] + ".txt"
    with open(clean_path, "w", encoding="utf-8", errors="replace") as f:
        f.write(text_all)

    summary = {
        "ok": ok,
        "error": error,
        "port": args.port,
        "seconds": round(time.time() - started, 1),
        "bytes": len(raw),
        "transcript": os.path.abspath(args.transcript),
        "transcript_text": os.path.abspath(clean_path),
        "prompts_matched": prompts,
        "commands": command_results,
        "tail": text_all[-3000:],
    }
    if args.json_out:
        with open(args.json_out, "w", encoding="utf-8") as f:
            json.dump(summary, f, indent=2)
    print(json.dumps(summary, indent=2))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
