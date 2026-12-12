#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Measure a launcher screenshot: is it a real, non-empty picture?

Used by tests/mock-panel/verify.ps1.  Prints one JSON object; exits 0 when the image
could be measured (the caller decides pass/fail), 1 on a read error and 2 when Pillow
is not installed.

    python tests/mock-panel/analyze_shot.py --file screenshot.png
    python tests/mock-panel/analyze_shot.py --file a.png --diff b.png
"""

import argparse
import json
import sys
import warnings

try:
    from PIL import Image, ImageChops
except ImportError:  # pragma: no cover
    print(json.dumps({"error": "Pillow is not installed"}))
    raise SystemExit(2)

# Pillow 12 deprecates getdata(); it is still the clearest row-major API here.
warnings.filterwarnings("ignore", category=DeprecationWarning)


def luma(r, g, b):
    return 0.299 * r + 0.587 * g + 0.114 * b


def parse_crop(value, size):
    """Parse "left,top,width,height"; clamp it to the image."""
    parts = [int(part.strip()) for part in value.split(",")]
    if len(parts) != 4:
        raise ValueError("--crop wants left,top,width,height")
    left, top, width, height = parts
    left = max(0, min(size[0] - 1, left))
    top = max(0, min(size[1] - 1, top))
    width = max(1, min(size[0] - left, width))
    height = max(1, min(size[1] - top, height))
    return (left, top, left + width, top + height)


def analyze(path, crop=None):
    image = Image.open(path)
    image.load()
    rgb = image.convert("RGB")
    box = parse_crop(crop, image.size) if crop else None
    applied = list(box) if box else None
    if box:
        rgb = rgb.crop(box)
    width, height = rgb.size
    total = width * height

    # Unique colours: getcolors is implemented in C and is much faster than a set()
    # over ~900k pixels.  If the image has more colours than the budget, fall back
    # to a fixed lattice sample and say so.
    colors = rgb.getcolors(maxcolors=1 << 24)
    sampled = False
    if colors is None:
        sampled = True
        small = rgb.resize((max(1, width // 3), max(1, height // 3)), Image.NEAREST)
        colors = small.getcolors(maxcolors=1 << 24) or []
    distinct = len(colors)

    # One pass over the pixels for the spatial checks (white card row profile).
    pixels = rgb.getdata()
    dark = 0
    white = 0
    saturated = 0
    luma_sum = 0.0
    white_row = [0] * height
    index = 0
    for (r, g, b) in pixels:
        y = index // width
        index += 1
        l = luma(r, g, b)
        luma_sum += l
        if l < 16.0:
            dark += 1
        if r > 230 and g > 230 and b > 230:
            white += 1
            white_row[y] += 1
        high = r if r > g else g
        if b > high:
            high = b
        low = r if r < g else g
        if b < low:
            low = b
        if high - low > 100 and high > 120:
            saturated += 1

    max_white_row = max(white_row) if white_row else 0
    white_rows_100 = sum(1 for count in white_row if count >= 100)

    return {
        "file": path,
        "width": width,
        "height": height,
        "crop": applied,
        "pixels": total,
        "distinct_colors": distinct,
        "distinct_colors_sampled": sampled,
        "mean_luma": round(luma_sum / total, 2),
        "dark_fraction": round(dark / total, 4),
        "near_white_fraction": round(white / total, 4),
        "max_white_row": max_white_row,
        "white_rows_ge_100": white_rows_100,
        "saturated_fraction": round(saturated / total, 4),
        # A picture that is essentially all black, or has almost no colours, is not
        # evidence that the panel rendered anything.
        "nonempty": not (dark / total > 0.95 and distinct < 8),
    }


def diff(path_a, path_b):
    a = Image.open(path_a).convert("RGB")
    b = Image.open(path_b).convert("RGB")
    if a.size != b.size:
        return {"file": path_b, "error": "size mismatch %s vs %s" % (a.size, b.size)}
    delta = ImageChops.difference(a, b)
    # Count pixels whose worst channel moved by more than 12 (below JPEG-ish noise).
    masks = [channel.point(lambda v: 255 if v > 12 else 0) for channel in delta.split()]
    merged = ImageChops.lighter(ImageChops.lighter(masks[0], masks[1]), masks[2])
    histogram = merged.histogram()
    changed = sum(histogram[1:])  # Bin 0 is unchanged pixels; 255 is changed.
    total = a.size[0] * a.size[1]
    return {
        "file": path_b,
        "compared_with": path_a,
        "changed_pixels": changed,
        "changed_fraction": round(changed / total, 4),
        "bbox": list(delta.getbbox()) if delta.getbbox() else None,
    }


def main(argv):
    parser = argparse.ArgumentParser(description="Analyze an iDroidWin screenshot.")
    parser.add_argument("--file", required=True, help="PNG to measure")
    parser.add_argument("--diff", default="", help="second PNG; report changed pixels")
    parser.add_argument("--crop", default="",
                        help="measure only left,top,width,height (e.g. the panel surface)")
    args = parser.parse_args(argv)
    try:
        result = analyze(args.file, args.crop or None)
        if args.diff:
            result["diff"] = diff(args.file, args.diff)
    except Exception as error:  # noqa: BLE001 - report, the caller decides
        print(json.dumps({"error": "%s: %s" % (type(error).__name__, error),
                          "file": args.file}))
        return 1
    print(json.dumps(result))
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
