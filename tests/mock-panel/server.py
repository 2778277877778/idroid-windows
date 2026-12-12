#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Mock iDroid panel server for the Windows launcher's end-to-end UI test.

The Windows launcher (windows/iDroidWin) is a panel client for the link documented in
src/kernel/hostlink.h: it connects over TCP to 127.0.0.1:<panel port>, takes frames and
power messages, and sends touches, keys, wheel turns and timestamps back.  This script is
the other end of that link, without iOS, a framebuffer, a GPU or a runtime: it draws a
small synthetic phone UI (status bar, clock, white card, moving square), streams it as
IDFB frames, and records every input message the launcher sends as one JSONL line.

Protocol (all little-endian):
  server -> client, 16-byte headers:
    IDFB  u32 width, u32 height, u32 sequence, then width*height*4 RGBA bytes
    IDPW  u32 on, u32 refresh Hz, u32 0
    IDSR  u32 sensor, u32 microseconds, u32 0          (not sent by this mock)
  client -> server, 20 bytes unless noted:
    IDTC  u32 finger, u32 phase (0 down, 1 move, 2 up, 3 cancel), f32 x, f32 y
    IDKY  u32 usage page, u32 usage, u32 down, u32 0
    IDCR  f32 amount, then zeros
    IDTM  u64 monotonic nanoseconds, u64 0
    IDSN  u32 sensor, f32 x, f32 y, f32 z
    IDDM  48 bytes: u32 magic + 10 f32 + u32 0
    IDNP  u32 all-pictures flag, then zeros

Frames are drawn with Pillow when it is installed (standard in this checkout); without
Pillow a smaller frame is drawn with pure Python/struct so the script still has no
third-party dependency.  Usage:

    python tests/mock-panel/server.py --port 27042 --log input.jsonl

The first line on stdout is ``listening on 127.0.0.1:<port>`` (with ``--port 0`` the OS
picks the port, so a test never has to guess).  Ctrl+C stops the server cleanly.
"""

from __future__ import annotations

import argparse
import datetime
import json
import os
import signal
import socket
import struct
import sys
import threading
import time

# ---------------------------------------------------------------------------
# Protocol constants (src/kernel/hostlink.h).  The u32 values are the four magic
# bytes read little-endian: b"IDFB" -> 0x42464449.
# ---------------------------------------------------------------------------
IDFB = 0x42464449  # frame: width, height, sequence, RGBA
IDPW = 0x57504449  # power: on, refresh Hz, 0
IDSR = 0x52534449  # sensor rate: sensor, microseconds, 0
IDTC = 0x43544449  # touch: finger, phase, f32 x, f32 y
IDKY = 0x594B4449  # key: usage page, usage, down, 0
IDCR = 0x52434449  # wheel: f32 amount, zeros
IDTM = 0x4D544449  # timestamp: u64 ns, u64 0
IDSN = 0x4E534449  # sensor sample: sensor, f32 x, y, z
IDDM = 0x4D444449  # device motion, 48 bytes
IDNP = 0x504E4449  # which pictures: flag, zeros

TOUCH_PHASE = {0: "down", 1: "move", 2: "up", 3: "cancel"}

try:  # Pillow is optional; the no-Pillow path below stays dependency-free.
    from PIL import Image, ImageDraw, ImageFont

    HAVE_PIL = True
except Exception:  # pragma: no cover - exercised on machines without Pillow
    HAVE_PIL = False


def now_iso() -> str:
    return datetime.datetime.now().astimezone().isoformat(timespec="milliseconds")


# ---------------------------------------------------------------------------
# Pillow renderer: a synthetic but real phone UI, so the screenshot shows an actual
# picture (status bar, clock, card, moving square) rather than a test pattern.
# ---------------------------------------------------------------------------
class PillowRenderer:
    FONT_DIRS = [
        os.path.join(os.environ.get("WINDIR", r"C:\Windows"), "Fonts"),
        "/usr/share/fonts/truetype/dejavu",
        "/System/Library/Fonts",
    ]

    def __init__(self, width: int, height: int) -> None:
        self.width = width
        self.height = height
        self.scale = width / 600.0
        self.base = self._make_background()
        self.font_title = self._font(
            ["seguisb.ttf", "segoeuib.ttf", "arialbd.ttf", "DejaVuSans-Bold.ttf"],
            max(12, int(30 * self.scale)),
        )
        self.font_body = self._font(
            ["segoeui.ttf", "arial.ttf", "DejaVuSans.ttf"],
            max(9, int(19 * self.scale)),
        )
        self.font_small = self._font(
            ["segoeui.ttf", "arial.ttf", "DejaVuSans.ttf"],
            max(8, int(15 * self.scale)),
        )
        self.font_tiny = self._font(
            ["segoeui.ttf", "arial.ttf", "DejaVuSans.ttf"],
            max(7, int(13 * self.scale)),
        )
        self.font_clock = self._font(
            ["consola.ttf", "cour.ttf", "DejaVuSansMono.ttf", "segoeui.ttf"],
            max(18, int(62 * self.scale)),
        )
        self.font_status = self._font(
            ["segoeui.ttf", "arial.ttf", "DejaVuSans.ttf"],
            max(8, int(16 * self.scale)),
        )
        self.font_icon = self._font(
            ["seguisb.ttf", "arialbd.ttf", "DejaVuSans-Bold.ttf"],
            max(8, int(17 * self.scale)),
        )

    def _font(self, names, size):
        for directory in self.FONT_DIRS:
            for name in names:
                path = os.path.join(directory, name)
                if os.path.isfile(path):
                    try:
                        return ImageFont.truetype(path, size)
                    except Exception:
                        pass
        try:
            return ImageFont.load_default(size=size)
        except TypeError:  # very old Pillow
            return ImageFont.load_default()

    def _make_background(self):
        w, h = self.width, self.height
        column = Image.new("RGBA", (1, h))
        pix = column.load()
        top = (8, 10, 17)
        bottom = (27, 22, 43)
        for y in range(h):
            t = y / max(1, h - 1)
            pix[0, y] = (
                int(top[0] + (bottom[0] - top[0]) * t),
                int(top[1] + (bottom[1] - top[1]) * t),
                int(top[2] + (bottom[2] - top[2]) * t),
                255,
            )
        image = column.resize((w, h), Image.BILINEAR)
        draw = ImageDraw.Draw(image)
        # A real UI element, not noise: a thin accent strip at the very bottom.
        accent_h = max(6, int(h * 0.006))
        draw.rectangle([0, h - accent_h, w, h], fill=(58, 96, 170, 255))
        return image

    @staticmethod
    def _pingpong(value: float) -> float:
        value = value % 2.0
        return value if value <= 1.0 else 2.0 - value

    def render(self, state) -> bytes:
        w, h = self.width, self.height
        s = self.scale
        image = self.base.copy()
        draw = ImageDraw.Draw(image)

        # --- status bar -----------------------------------------------------
        bar = max(28, int(44 * s))
        draw.rectangle([0, 0, w, bar], fill=(15, 17, 26, 255))
        draw.line([(0, bar - 1), (w, bar - 1)], fill=(49, 54, 74, 255), width=1)
        draw.text((int(18 * s), bar // 2), "9:41", font=self.font_status,
                  fill=(238, 240, 247, 255), anchor="lm")
        # signal bars
        bx = w - int(150 * s)
        by = bar // 2
        for i in range(4):
            hgt = int((5 + i * 4) * s)
            draw.rectangle([bx + int(i * 8 * s), by + int(8 * s) - hgt,
                            bx + int(i * 8 * s) + int(5 * s), by + int(8 * s)],
                           fill=(226, 229, 238, 255))
        # battery: outline + two thirds charged
        bat_w, bat_h = int(42 * s), int(18 * s)
        bxx = w - bat_w - int(18 * s)
        byy = by - bat_h // 2
        draw.rounded_rectangle([bxx, byy, bxx + bat_w, byy + bat_h], radius=max(2, int(3 * s)),
                               outline=(226, 229, 238, 255), width=max(1, int(2 * s)))
        draw.rectangle([bxx + int(4 * s), byy + int(4 * s),
                        bxx + int(bat_w * 0.66), byy + bat_h - int(4 * s)],
                       fill=(120, 226, 150, 255))
        draw.rectangle([bxx + bat_w + max(1, int(2 * s)), byy + int(5 * s),
                        bxx + bat_w + max(2, int(4 * s)), byy + bat_h - int(5 * s)],
                       fill=(226, 229, 238, 255))

        # --- clock ----------------------------------------------------------
        clock = time.strftime("%H:%M:%S")
        draw.text((w // 2, bar + int(58 * s)), clock, font=self.font_clock,
                  fill=(240, 242, 250, 255), anchor="mm")
        draw.text((w // 2, bar + int(108 * s)), time.strftime("%a %d %b %Y"),
                  font=self.font_body, fill=(160, 166, 186, 255), anchor="mm")

        # --- white card -----------------------------------------------------
        card = [int(w * 0.06), int(h * 0.185), int(w * 0.94), int(h * 0.36)]
        draw.rounded_rectangle([card[0] + int(6 * s), card[1] + int(9 * s),
                                card[2] + int(6 * s), card[3] + int(9 * s)],
                               radius=max(6, int(26 * s)), fill=(4, 5, 9, 255))
        draw.rounded_rectangle(card, radius=max(6, int(26 * s)), fill=(250, 250, 252, 255))
        # green app icon
        icon = [card[0] + int(26 * s), card[1] + int(24 * s),
                card[0] + int(70 * s), card[1] + int(68 * s)]
        draw.rounded_rectangle(icon, radius=max(4, int(12 * s)), fill=(34, 197, 94, 255))
        draw.text(((icon[0] + icon[2]) // 2, (icon[1] + icon[3]) // 2), "i",
                  font=self.font_icon, fill=(255, 255, 255, 255), anchor="mm")
        text_x = card[0] + int(86 * s)
        draw.text((text_x, card[1] + int(22 * s)), "Hello from mock iDroid",
                  font=self.font_title, fill=(21, 23, 31, 255))
        draw.text((text_x, card[1] + int(62 * s)),
                  "This panel is served by tests/mock-panel/server.py",
                  font=self.font_small, fill=(104, 108, 122, 255))
        draw.text((card[0] + int(26 * s), card[1] + int(96 * s)),
                  "600 x 1300 RGBA  -  IDFB at 10 FPS",
                  font=self.font_small, fill=(58, 62, 76, 255))
        draw.text((card[0] + int(26 * s), card[1] + int(120 * s)),
                  "Touch, keys and wheel go back as IDTC / IDKY / IDCR",
                  font=self.font_small, fill=(58, 62, 76, 255))
        # live indicator row
        dot_y = card[1] + int(152 * s)
        draw.ellipse([card[0] + int(28 * s), dot_y,
                      card[0] + int(40 * s), dot_y + int(12 * s)],
                     fill=(34, 197, 94, 255))
        draw.text((card[0] + int(50 * s), dot_y - int(2 * s)),
                  "link live  -  IDPW on, 60 Hz  -  no iOS, no GPU",
                  font=self.font_small, fill=(80, 84, 98, 255))

        # --- moving square (bouncing; proves frames change every tick) ------
        size = int(120 * s)
        left = int(w * 0.07)
        right = w - int(w * 0.07) - size
        top = card[3] + int(62 * s)
        bottom = h - int(190 * s) - size
        elapsed = state.elapsed
        mx = left + self._pingpong(elapsed * 0.30) * max(1, right - left)
        my = top + self._pingpong(elapsed * 0.21 + 0.35) * max(1, bottom - top)
        colors = [
            (255, 176, 32), (255, 92, 106), (56, 189, 248),
            (167, 139, 250), (52, 211, 153), (251, 146, 60),
        ]
        color = colors[int(elapsed * 1.25) % len(colors)]
        draw.rounded_rectangle([mx + int(5 * s), my + int(7 * s),
                                mx + size + int(5 * s), my + size + int(7 * s)],
                               radius=max(4, int(18 * s)), fill=(3, 4, 8, 255))
        draw.rounded_rectangle([mx, my, mx + size, my + size],
                               radius=max(4, int(18 * s)), fill=color + (255,))
        draw.text((mx + size // 2, my + size // 2), str(state.frames % 1000),
                  font=self.font_title, fill=(22, 22, 30, 255), anchor="mm")
        draw.text((w // 2, int(h * 0.375)), "moving", font=self.font_tiny,
                  fill=(150, 156, 176, 255), anchor="mt")

        # --- last touch position: a ring the launcher's mouse just put there --
        if state.last_touch is not None:
            tx = int(max(0.0, min(1.0, state.last_touch[0])) * w)
            ty = int(max(0.0, min(1.0, state.last_touch[1])) * h)
            radius = max(10, int(30 * s))
            ring = max(2, int(5 * s))
            draw.ellipse([tx - radius, ty - radius, tx + radius, ty + radius],
                         outline=(255, 255, 255, 255), width=ring)
            draw.line([(tx - radius // 2, ty), (tx + radius // 2, ty)],
                      fill=(255, 255, 255, 255), width=ring - 1)
            draw.line([(tx, ty - radius // 2), (tx, ty + radius // 2)],
                      fill=(255, 255, 255, 255), width=ring - 1)
            draw.text((max(0, min(w - int(140 * s), tx - int(70 * s))), ty + radius + int(8 * s)),
                      "touch %.2f, %.2f" % (state.last_touch[0], state.last_touch[1]),
                      font=self.font_small, fill=(236, 238, 246, 255))

        # --- footer: animated progress bar, frame counter, input counters ----
        foot_top = h - int(150 * s)
        track = [int(w * 0.07), foot_top, int(w * 0.93), foot_top + int(10 * s)]
        draw.rounded_rectangle(track, radius=max(2, int(5 * s)), fill=(42, 46, 62, 255))
        frac = (state.frames % 150) / 150.0
        fill = [track[0], track[1],
                track[0] + max(1, int((track[2] - track[0]) * frac)), track[3]]
        draw.rounded_rectangle(fill, radius=max(2, int(5 * s)), fill=(120, 226, 150, 255))
        draw.text((int(w * 0.07), foot_top - int(26 * s)),
                  "frame %d  -  sequence %d  -  %.0f FPS target" %
                  (state.frames, state.sequence, state.fps_target),
                  font=self.font_small, fill=(196, 202, 220, 255))
        draw.text((int(w * 0.07), foot_top + int(24 * s)),
                  "IDTC %d  -  IDKY %d  -  IDCR %d  -  last phase: %s" %
                  (state.counts.get("IDTC", 0), state.counts.get("IDKY", 0),
                   state.counts.get("IDCR", 0),
                   state.last_phase if state.last_phase is not None else "-"),
                  font=self.font_small, fill=(150, 156, 176, 255))
        # home indicator
        draw.rounded_rectangle([int(w * 0.32), h - int(22 * s), int(w * 0.68), h - int(15 * s)],
                               radius=max(2, int(4 * s)), fill=(210, 213, 225, 255))
        return image.tobytes()


# ---------------------------------------------------------------------------
# Pure-Python fallback renderer (no Pillow): a smaller frame assembled with byte
# slicing and a tiny block font.  It draws the same kind of UI (status bar, card,
# clock, moving square, touch mark) with no third-party dependency.
# ---------------------------------------------------------------------------
BLOCK_FONT = {
    "0": ("111", "101", "101", "101", "111"),
    "1": ("010", "110", "010", "010", "111"),
    "2": ("111", "001", "111", "100", "111"),
    "3": ("111", "001", "111", "001", "111"),
    "4": ("101", "101", "111", "001", "001"),
    "5": ("111", "100", "111", "001", "111"),
    "6": ("111", "100", "111", "101", "111"),
    "7": ("111", "001", "010", "010", "010"),
    "8": ("111", "101", "111", "101", "111"),
    "9": ("111", "101", "111", "001", "111"),
    ":": ("000", "010", "000", "010", "000"),
    " ": ("000", "000", "000", "000", "000"),
    "-": ("000", "000", "111", "000", "000"),
}


class FallbackRenderer:
    def __init__(self, width: int, height: int) -> None:
        self.width = width
        self.height = height
        self.rows = []
        for y in range(height):
            t = y / max(1, height - 1)
            color = bytes((int(8 + 19 * t), int(10 + 12 * t), int(17 + 26 * t), 255))
            self.rows.append(color * width)

    @staticmethod
    def _rect(buf, width, x0, y0, x1, y1, color):
        x0 = max(0, min(width, int(x0)))
        x1 = max(0, min(width, int(x1)))
        y0 = max(0, y0)
        y1 = min(len(buf) // (width * 4), int(y1))
        if x1 <= x0 or y1 <= y0:
            return
        data = bytes(color)
        for y in range(y0, y1):
            start = (y * width + x0) * 4
            buf[start:start + (x1 - x0) * 4] = data * (x1 - x0)

    def _text(self, buf, x, y, text, scale, color):
        cx = x
        for ch in text:
            pattern = BLOCK_FONT.get(ch, BLOCK_FONT[" "])
            for row_index, row in enumerate(pattern):
                for col_index, bit in enumerate(row):
                    if bit == "1":
                        self._rect(buf, self.width, cx + col_index * scale,
                                   y + row_index * scale,
                                   cx + (col_index + 1) * scale,
                                   y + (row_index + 1) * scale, color)
            cx += 4 * scale

    def render(self, state) -> bytearray:
        w, h = self.width, self.height
        buf = bytearray(b"".join(self.rows))
        bar = max(14, h // 20)
        self._rect(buf, w, 0, 0, w, bar, (15, 17, 26, 255))
        self._rect(buf, w, 0, bar, w, bar + 1, (49, 54, 74, 255))
        self._text(buf, 6, 4, time.strftime("%H:%M"), max(2, w // 120),
                   (238, 240, 247, 255))
        # battery
        self._rect(buf, w, w - 26, 4, w - 8, bar - 4, (226, 229, 238, 255))
        self._rect(buf, w, w - 24, 6, w - 12, bar - 6, (120, 226, 150, 255))
        # card
        c0, c1 = int(w * 0.06), int(w * 0.94)
        t0, t1 = int(h * 0.19), int(h * 0.37)
        self._rect(buf, w, c0 + 3, t0 + 4, c1 + 3, t1 + 4, (4, 5, 9, 255))
        self._rect(buf, w, c0, t0, c1, t1, (250, 250, 252, 255))
        self._rect(buf, w, c0 + 12, t0 + 10, c0 + 34, t0 + 32, (34, 197, 94, 255))
        self._text(buf, c0 + 42, t0 + 12, "HELLO", max(2, w // 180), (21, 23, 31, 255))
        self._text(buf, c0 + 12, t0 + 44, "MOCK IDROID", max(1, w // 300),
                   (70, 74, 88, 255))
        self._text(buf, c0 + 12, t0 + 60, "IDFB %dX%d" % (w, h), max(1, w // 300),
                   (70, 74, 88, 255))
        # moving square
        size = max(12, w // 5)
        left = int(w * 0.08)
        right = w - left - size
        top = t1 + int(h * 0.05)
        bottom = h - int(h * 0.16) - size
        elapsed = state.elapsed
        mx = int(left + PillowRenderer._pingpong(elapsed * 0.30) * max(1, right - left))
        my = int(top + PillowRenderer._pingpong(elapsed * 0.21 + 0.35) * max(1, bottom - top))
        colors = [(255, 176, 32), (255, 92, 106), (56, 189, 248),
                  (167, 139, 250), (52, 211, 153)]
        color = colors[int(elapsed * 1.25) % len(colors)]
        self._rect(buf, w, mx, my, mx + size, my + size, color + (255,))
        self._text(buf, mx + size // 3, my + size // 3, str(state.frames % 100),
                   max(2, w // 160), (22, 22, 30, 255))
        # touch ring: small enough for a plain loop
        if state.last_touch is not None:
            tx = int(max(0.0, min(1.0, state.last_touch[0])) * w)
            ty = int(max(0.0, min(1.0, state.last_touch[1])) * h)
            radius = max(5, w // 30)
            for yy in range(ty - radius, ty + radius + 1):
                for xx in range(tx - radius, tx + radius + 1):
                    if 0 <= xx < w and 0 <= yy < h:
                        d2 = (xx - tx) ** 2 + (yy - ty) ** 2
                        if (radius - 2) ** 2 <= d2 <= radius ** 2:
                            start = (yy * w + xx) * 4
                            buf[start:start + 4] = bytes((255, 255, 255, 255))
        # progress bar
        p0, p1 = int(w * 0.08), int(w * 0.92)
        py = h - int(h * 0.09)
        self._rect(buf, w, p0, py, p1, py + max(4, h // 120), (42, 46, 62, 255))
        fill_x = p0 + int((p1 - p0) * ((state.frames % 150) / 150.0))
        self._rect(buf, w, p0, py, max(p0 + 1, fill_x), py + max(4, h // 120),
                   (120, 226, 150, 255))
        return buf


# ---------------------------------------------------------------------------
# Shared state and JSONL input log.
# ---------------------------------------------------------------------------
class State:
    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.start = time.monotonic()
        self.frames = 0
        self.sequence = 0
        self.last_touch = None
        self.last_phase = None
        self.counts = {}
        self.fps_target = 10.0
        self.messages = 0

    @property
    def elapsed(self) -> float:
        return time.monotonic() - self.start

    def snapshot(self):
        """Return an immutable-enough view for the renderer (called per frame)."""
        with self.lock:
            view = State()
            view.start = self.start
            view.frames = self.frames
            view.sequence = self.sequence
            view.last_touch = self.last_touch
            view.last_phase = self.last_phase
            view.counts = dict(self.counts)
            view.fps_target = self.fps_target
            return view

    def note(self, kind: str):
        with self.lock:
            self.counts[kind] = self.counts.get(kind, 0) + 1
            self.messages += 1


class JsonlLog:
    """One JSON object per line, appended with an open/write/close per record.

    Closing each record matters: a long-lived handle on Windows denies other
    processes read access, and tests watch these files while the server runs.
    """

    def __init__(self, path: str, key: str = "type") -> None:
        self.path = path
        self.key = key
        self.lock = threading.Lock()
        directory = os.path.dirname(os.path.abspath(path))
        if directory:
            os.makedirs(directory, exist_ok=True)

    def write(self, kind: str, fields: dict) -> None:
        record = {"t": now_iso(), self.key: kind}
        record.update(fields)
        line = json.dumps(record, ensure_ascii=False) + "\n"
        with self.lock:
            with open(self.path, "a", encoding="utf-8") as handle:
                handle.write(line)
                handle.flush()

    def close(self) -> None:
        pass  # nothing is held open between records


def decode_input(magic: int, payload: bytes):
    """Decode one client message (payload includes the 20/48-byte message)."""
    if magic == IDTC:
        finger, phase = struct.unpack_from("<II", payload, 4)
        x, y = struct.unpack_from("<ff", payload, 12)
        return "IDTC", {
            "finger": finger,
            "phase": phase,
            "phase_name": TOUCH_PHASE.get(phase, "unknown"),
            "x": round(x, 6),
            "y": round(y, 6),
        }
    if magic == IDKY:
        page, usage, down = struct.unpack_from("<III", payload, 4)
        return "IDKY", {"usage_page": page, "usage": usage, "down": bool(down)}
    if magic == IDCR:
        (amount,) = struct.unpack_from("<f", payload, 4)
        return "IDCR", {"amount": round(amount, 6)}
    if magic == IDTM:
        (ns,) = struct.unpack_from("<Q", payload, 4)
        return "IDTM", {"time_ns": ns}
    if magic == IDNP:
        (flag,) = struct.unpack_from("<I", payload, 4)
        return "IDNP", {"all_pictures": bool(flag)}
    if magic == IDSN:
        sensor = struct.unpack_from("<I", payload, 4)[0]
        x, y, z = struct.unpack_from("<fff", payload, 8)
        return "IDSN", {"sensor": sensor, "x": round(x, 6),
                        "y": round(y, 6), "z": round(z, 6)}
    if magic == IDDM:
        values = struct.unpack_from("<10f", payload, 4)
        return "IDDM", {"motion": [round(v, 6) for v in values]}
    return None


# ---------------------------------------------------------------------------
# Server
# ---------------------------------------------------------------------------
class PanelServer:
    def __init__(self, args) -> None:
        self.args = args
        self.state = State()
        self.state.fps_target = float(args.fps)
        self.log = JsonlLog(args.log) if args.log else None
        self.status = JsonlLog(args.status, key="event") if args.status else None
        self.shutdown = threading.Event()   # whole process is stopping
        self.listener = None
        self.conn = None
        self.conn_lock = threading.Lock()
        if HAVE_PIL and not args.no_pillow:
            self.renderer = PillowRenderer(args.width, args.height)
        else:
            # Pure Python rendering is slower; a smaller frame keeps 10 FPS honest.
            self.renderer = FallbackRenderer(args.width, args.height)
        self.started = time.monotonic()
        self.frames_sent = 0

    # -- logging ---------------------------------------------------------
    def say(self, text: str) -> None:
        print(text, flush=True)

    def event(self, name: str, fields: dict = None) -> None:
        """Lifecycle event for tests watching the server (listening, clients, frames)."""
        if self.status is not None:
            self.status.write(name, fields or {})

    def record(self, kind: str, fields: dict) -> None:
        self.state.note(kind)
        if self.log is not None:
            self.log.write(kind, fields)
        if kind == "IDTC":
            self.say("input IDTC finger=%s phase=%s(%s) x=%.4f y=%.4f" % (
                fields["finger"], fields["phase"], fields["phase_name"],
                fields["x"], fields["y"]))
        elif kind == "IDKY":
            self.say("input IDKY page=0x%02X usage=0x%02X down=%d" % (
                fields["usage_page"], fields["usage"], fields["down"]))
        elif kind == "IDCR":
            self.say("input IDCR amount=%.3f" % fields["amount"])
        elif kind == "IDTM":
            self.say("input IDTM time_ns=%d" % fields["time_ns"])
        else:
            self.say("input %s %s" % (kind, fields))

    # -- sockets ---------------------------------------------------------
    def serve(self) -> int:
        listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        listener.bind((self.args.host, self.args.port))
        listener.listen(4)
        listener.settimeout(0.5)
        self.listener = listener
        host, port = listener.getsockname()
        self.say("listening on %s:%d" % (host, port))
        self.event("listening", {
            "host": host, "port": port, "width": self.args.width,
            "height": self.args.height, "fps": self.args.fps,
            "pillow": HAVE_PIL and not self.args.no_pillow,
        })
        if self.args.port_file:
            with open(self.args.port_file, "w", encoding="utf-8") as handle:
                handle.write(str(port))
        deadline = self.started + self.args.duration if self.args.duration > 0 else None
        exit_code = 0
        try:
            while not self.shutdown.is_set():
                if deadline is not None and time.monotonic() >= deadline:
                    self.say("duration reached; stopping")
                    break
                if deadline is not None:
                    listener.settimeout(min(0.5, max(0.05, deadline - time.monotonic())))
                try:
                    conn, addr = listener.accept()
                except socket.timeout:
                    continue
                except OSError:
                    if self.shutdown.is_set():
                        break
                    raise
                self.handle_client(conn, addr)
        except KeyboardInterrupt:
            self.say("interrupted; stopping")
        finally:
            self.stop_server()
        return exit_code

    def handle_client(self, conn, addr) -> None:
        self.say("client connected from %s:%d" % (addr[0], addr[1]))
        self.event("client_connected", {"peer": "%s:%d" % (addr[0], addr[1])})
        conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        with self.conn_lock:
            self.conn = conn
        client_stop = threading.Event()
        sender = threading.Thread(target=self.send_loop, args=(conn, client_stop),
                                  daemon=True, name="frame-sender")
        reader = threading.Thread(target=self.read_loop, args=(conn, client_stop),
                                  daemon=True, name="input-reader")
        sender.start()
        reader.start()
        try:
            sender.join()
        finally:
            client_stop.set()
            try:
                conn.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            try:
                conn.close()
            except OSError:
                pass
            reader.join(2.0)
            with self.conn_lock:
                self.conn = None
            self.say("client disconnected")
            self.event("client_disconnected")

    def stop_server(self) -> None:
        self.shutdown.set()
        with self.conn_lock:
            conn = self.conn
        if conn is not None:
            try:
                conn.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            try:
                conn.close()
            except OSError:
                pass
        if self.listener is not None:
            try:
                self.listener.close()
            except OSError:
                pass
        if self.log is not None:
            self.log.close()
        if self.status is not None:
            self.status.close()

    # -- frame sender ----------------------------------------------------
    def _power_message(self) -> bytes:
        return struct.pack("<IIII", IDPW, 1, 60, 0)

    def send_loop(self, conn, client_stop) -> None:
        interval = 1.0 / max(1.0, float(self.args.fps))
        try:
            # A client that connects is told the panel is on at 60 Hz before any frame.
            conn.sendall(self._power_message())
            next_deadline = time.monotonic()
            next_report = 0.0
            while not (self.shutdown.is_set() or client_stop.is_set()):
                now = time.monotonic()
                if now < next_deadline:
                    if self.shutdown.wait(min(0.5, next_deadline - now)) or \
                            client_stop.is_set():
                        break
                    continue
                snapshot = self.state.snapshot()
                frame = self.renderer.render(snapshot)
                header = struct.pack("<IIII", IDFB, self.args.width, self.args.height,
                                     self.state.sequence)
                conn.sendall(header)
                conn.sendall(frame)
                self.frames_sent += 1
                with self.state.lock:
                    self.state.frames = self.frames_sent
                    self.state.sequence += 1
                now = time.monotonic()
                next_deadline += interval
                if next_deadline < now - 0.5:
                    next_deadline = now + interval
                if now - next_report >= 3.0:
                    next_report = now
                    self.say("streaming: %d frames sent (%.1f FPS)" %
                             (self.frames_sent, self.args.fps))
                    self.event("frames", {"count": self.frames_sent,
                                          "fps": self.args.fps})
        except (OSError, ConnectionError) as error:
            if not (self.shutdown.is_set() or client_stop.is_set()):
                self.say("frame sender stopped: %s" % error)
        finally:
            client_stop.set()

    # -- input reader ----------------------------------------------------
    def read_loop(self, conn, client_stop) -> None:
        buffer = bytearray()
        try:
            while not (self.shutdown.is_set() or client_stop.is_set()):
                data = conn.recv(65536)
                if not data:
                    break
                buffer.extend(data)
                while len(buffer) >= 20:
                    (magic,) = struct.unpack_from("<I", buffer, 0)
                    if magic == IDDM:
                        length = 48
                    elif decode_input(magic, bytes(buffer[:20])) is None:
                        # Unknown message: log it and resynchronise by dropping four
                        # bytes (a valid magic is never a prefix of these headers).
                        self.say("unknown client magic 0x%08X; resynchronising" % magic)
                        del buffer[:4]
                        continue
                    else:
                        length = 20
                    if len(buffer) < length:
                        break
                    message = bytes(buffer[:length])
                    del buffer[:length]
                    decoded = decode_input(magic, message)
                    if decoded is None:
                        continue
                    kind, fields = decoded
                    if kind == "IDTC":
                        with self.state.lock:
                            self.state.last_touch = (fields["x"], fields["y"])
                            self.state.last_phase = fields["phase_name"]
                    self.record(kind, fields)
        except (OSError, ConnectionError):
            pass
        finally:
            client_stop.set()
            # Wake a sender blocked in sendall for this socket.
            try:
                conn.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass


def parse_args(argv):
    parser = argparse.ArgumentParser(
        description="Mock iDroid panel server (kernel/hostlink.h) for the Windows launcher.")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=0,
                        help="TCP port; 0 lets the OS choose (printed on stdout)")
    parser.add_argument("--fps", type=float, default=10.0, help="frame rate (default 10)")
    parser.add_argument("--width", type=int, default=600)
    parser.add_argument("--height", type=int, default=1300)
    parser.add_argument("--log", default="mock-panel-input.jsonl",
                        help="JSONL file for every client message ('' disables)")
    parser.add_argument("--port-file", default="")
    parser.add_argument("--status", default="",
                        help="JSONL lifecycle events for test harnesses (open/close per record)")
    parser.add_argument("--duration", type=float, default=0.0,
                        help="stop after N seconds (0: run until killed)")
    parser.add_argument("--no-pillow", action="store_true",
                        help="force the pure-Python renderer (tests the fallback)")
    return parser.parse_args(argv)


def main(argv=None) -> int:
    args = parse_args(argv)
    use_pillow = HAVE_PIL and not args.no_pillow
    if not use_pillow:
        # Keep the advertised size only when the caller chose one explicitly; the
        # pure-Python renderer is much slower, so shrink to a phone-ish small frame.
        if args.width == 600 and args.height == 1300:
            args.width, args.height = 240, 520
        reason = "requested" if HAVE_PIL else "Pillow not found"
        print("%s: using the pure-Python renderer at %dx%d"
              % (reason, args.width, args.height), flush=True)
    server = PanelServer(args)

    def handle_signal(signum, frame):
        server.say("signal %d: stopping" % signum)
        server.shutdown.set()
        with server.conn_lock:
            conn = server.conn
        if conn is not None:
            try:
                conn.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
        if server.listener is not None:
            try:
                server.listener.close()
            except OSError:
                pass

    for sig in (signal.SIGINT, signal.SIGTERM):
        try:
            signal.signal(sig, handle_signal)
        except (ValueError, OSError):
            pass
    try:
        return server.serve()
    finally:
        server.stop_server()


if __name__ == "__main__":
    raise SystemExit(main())
