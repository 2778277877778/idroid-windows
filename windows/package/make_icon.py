#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Generate windows/package/idroid.ico for the iDroid Windows launcher.

Deliberately neutral artwork: a generic smartphone glyph with a green display on a
dark rounded-square tile. No Apple logo, no traced/copyrighted artwork, no external
assets -- every pixel is drawn here with Pillow.

Usage:
    python make_icon.py [--out windows/package/idroid.ico] [--preview tmp/icon-preview.png]
"""

from __future__ import annotations

import argparse
import hashlib
import os
import sys

from PIL import Image, ImageDraw, ImageFilter

# Master canvas is drawn at 4x the largest ICO layer (256px) so curved edges stay clean.
MASTER = 1024
ICON_SIZES = [16, 24, 32, 48, 64, 128, 256]

# Palette: deep slate tile, cool-white phone body, teal display.
BG_TOP = (26, 43, 63, 255)        # #1A2B3F
BG_BOTTOM = (9, 17, 27, 255)      # #09111B
BODY = (235, 242, 249, 255)       # #EBF2F9
BODY_EDGE = (188, 201, 214, 255)  # #BCC9D6
BEZEL_DARK = (51, 65, 85, 255)    # #334155
SCREEN_TOP = (66, 232, 185, 255)  # #42E8B9
SCREEN_BOTTOM = (14, 128, 104, 255)  # #0E8068
HOME_BAR = (245, 250, 252, 235)


def _round_rect_mask(size: int, radius: int) -> Image.Image:
    mask = Image.new("L", (size, size), 0)
    ImageDraw.Draw(mask).rounded_rectangle(
        (0, 0, size - 1, size - 1), radius=radius, fill=255
    )
    return mask


def _vertical_gradient(size: int, top: tuple, bottom: tuple) -> Image.Image:
    grad = Image.new("RGBA", (1, size))
    px = grad.load()
    for y in range(size):
        t = y / max(1, size - 1)
        px[0, y] = tuple(
            int(round(top[c] + (bottom[c] - top[c]) * t)) for c in range(4)
        )
    return grad.resize((size, size), Image.Resampling.BICUBIC)


def _diagonal_gradient(size: int, top: tuple, bottom: tuple) -> Image.Image:
    # Small gradient tile stretched over the screen area; two-stop diagonal-ish look.
    base = _vertical_gradient(size, top, bottom).rotate(90, expand=True)
    return base.resize((size, size), Image.Resampling.BICUBIC)


def draw_master() -> Image.Image:
    canvas = Image.new("RGBA", (MASTER, MASTER), (0, 0, 0, 0))

    # Tile with a soft drop shadow (kept inside the canvas bounds).
    shadow = Image.new("RGBA", (MASTER, MASTER), (0, 0, 0, 0))
    ImageDraw.Draw(shadow).rounded_rectangle(
        (58, 66, MASTER - 58, MASTER - 42), radius=214, fill=(0, 0, 0, 110)
    )
    shadow = shadow.filter(ImageFilter.GaussianBlur(26))
    canvas.alpha_composite(shadow)

    tile = _vertical_gradient(MASTER, BG_TOP, BG_BOTTOM)
    tile_mask = _round_rect_mask(MASTER, 222)
    canvas.paste(tile, (0, 0), tile_mask)

    # Subtle top-edge sheen on the tile.
    sheen = Image.new("RGBA", (MASTER, MASTER), (0, 0, 0, 0))
    ImageDraw.Draw(sheen).rounded_rectangle(
        (22, 18, MASTER - 22, MASTER - 22), radius=210, outline=(255, 255, 255, 26), width=6
    )
    canvas.alpha_composite(sheen)

    # Phone body: rounded slab, 1/3 of tile width, with a soft contact shadow.
    phone_box = (300, 178, 724, 846)
    body_shadow = Image.new("RGBA", (MASTER, MASTER), (0, 0, 0, 0))
    ImageDraw.Draw(body_shadow).rounded_rectangle(
        (phone_box[0] + 12, phone_box[1] + 30, phone_box[2] + 12, phone_box[3] + 34),
        radius=100,
        fill=(0, 0, 0, 120),
    )
    body_shadow = body_shadow.filter(ImageFilter.GaussianBlur(18))
    canvas.alpha_composite(body_shadow)

    draw = ImageDraw.Draw(canvas)
    draw.rounded_rectangle(phone_box, radius=100, fill=BODY, outline=BODY_EDGE, width=8)

    # Bezel strip above the screen holds a speaker slot and a camera dot.
    draw.rounded_rectangle((470, 214, 554, 226), radius=6, fill=BEZEL_DARK)
    draw.ellipse((576, 212, 598, 234), fill=BEZEL_DARK)

    # Screen: inset, rounded, teal gradient.
    screen_box = (330, 252, 694, 770)
    screen = _diagonal_gradient(300, SCREEN_TOP, SCREEN_BOTTOM)
    screen_mask = Image.new("L", (MASTER, MASTER), 0)
    ImageDraw.Draw(screen_mask).rounded_rectangle(screen_box, radius=58, fill=255)
    canvas.paste(screen.resize((MASTER, MASTER), Image.Resampling.BICUBIC), (0, 0), screen_mask)

    # A restrained "signal arch" motif suggests a live display without any wordmark.
    arcs = Image.new("RGBA", (MASTER, MASTER), (0, 0, 0, 0))
    ad = ImageDraw.Draw(arcs)
    for radius, alpha in ((132, 70), (94, 88), (56, 110)):
        ad.arc(
            (512 - radius, 506 - radius, 512 + radius, 506 + radius),
            start=205,
            end=335,
            fill=(255, 255, 255, alpha),
            width=14,
        )
    canvas.alpha_composite(arcs)

    # Bottom bezel: home indicator.
    draw = ImageDraw.Draw(canvas)
    draw.rounded_rectangle((452, 782, 572, 798), radius=8, fill=HOME_BAR)

    return canvas


def build_sizes(master: Image.Image) -> list[Image.Image]:
    frames = []
    for size in ICON_SIZES:
        frames.append(master.resize((size, size), Image.Resampling.LANCZOS))
    return frames


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    default_out = os.path.join(os.path.dirname(os.path.abspath(__file__)), "idroid.ico")
    parser.add_argument("--out", default=default_out, help="output .ico path")
    parser.add_argument("--preview", default=None, help="optional PNG preview path")
    args = parser.parse_args()

    master = draw_master()
    frames = build_sizes(master)
    largest = frames[-1]

    # ICO payload: 256px base plus every smaller layer pre-rendered by Pillow.
    largest.save(
        args.out,
        format="ICO",
        sizes=[(s, s) for s in ICON_SIZES],
        append_images=frames[:-1],
    )

    if args.preview:
        os.makedirs(os.path.dirname(os.path.abspath(args.preview)), exist_ok=True)
        largest.save(args.preview, format="PNG")

    with open(args.out, "rb") as fh:
        digest = hashlib.sha256(fh.read()).hexdigest()
    size = os.path.getsize(args.out)
    print(f"wrote {args.out}")
    print(f"bytes={size} sha256={digest}")
    print("layers=" + ",".join(str(s) for s in ICON_SIZES))

    # Read the file back to prove Pillow can parse every layer.
    with Image.open(args.out) as ico:
        found = sorted({im.size[0] for im in _iter_ico(ico)})
    if not found:
        print("ERROR: ICO parsed with no frames", file=sys.stderr)
        return 1
    print("parsed_layers=" + ",".join(str(s) for s in found))
    return 0


def _iter_ico(im: Image.Image):
    try:
        while True:
            yield im.copy()
            im.seek(im.tell() + 1)
    except EOFError:
        return


if __name__ == "__main__":
    raise SystemExit(main())
