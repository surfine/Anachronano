#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""make-icon.py -- draw the Nano app icon in code (no image model).

Concept from the earlier artwork: an amber tile (red-orange at the top,
yellow at the bottom) with light diagonal stripes, and a white iPod nano
(7th generation) outline whose screen shows the stripes through it.

The tile is square and full-bleed with no corners and no gloss.
SpringBoard on iOS 5 treats apps in /Applications as prerendered and would
show it square and flat, so render-icon.sh passes it through UIKit's own
icon renderer on the touch 4 (iconrender.m), which adds Apple's mask and
highlight.  Writes icon-src/Icon-flat.png (57 px) and Icon-flat@2x.png
(114 px).  Needs Pillow.
"""
from pathlib import Path
from PIL import Image, ImageDraw, ImageFilter

SS = 1024                      # drawing size; scaled down at the end
HERE = Path(__file__).resolve().parent


def lerp(a, b, t):
    return tuple(round(x + (y - x) * t) for x, y in zip(a, b))


def tile():
    top, mid, bot = (255, 72, 0), (255, 140, 0), (255, 214, 0)
    im = Image.new("RGB", (SS, SS))
    px = im.load()
    for y in range(SS):
        t = y / (SS - 1)
        c = lerp(top, mid, t / 0.55) if t < 0.55 else lerp(mid, bot, (t - 0.55) / 0.45)
        for x in range(SS):
            px[x, y] = c
    # diagonal stripes, rising to the right, a little lighter than the tile
    stripes = Image.new("L", (SS, SS), 0)
    d = ImageDraw.Draw(stripes)
    period, width = SS // 10, SS // 20
    for k in range(-SS, 2 * SS, period):
        d.polygon([(k, SS), (k + width, SS), (k + width + SS, 0), (k + SS, 0)], fill=50)
    im.paste((255, 236, 170), mask=stripes)
    return im


def rrect(d, box, r, **kw):
    d.rounded_rectangle(box, radius=r, **kw)


def nano(size):
    """White nano 7 outline as an RGBA layer, plus its shadow."""
    w, h = round(size * 0.40), round(size * 0.79)
    x0, y0 = (size - w) // 2, (size - h) // 2
    x1, y1 = x0 + w, y0 + h
    body = Image.new("L", (size, size), 0)
    d = ImageDraw.Draw(body)
    rrect(d, (x0, y0, x1, y1), round(w * 0.11), fill=255)
    # screen opening: the stripes show through it
    b = round(w * 0.09)
    sx0, sy0, sx1 = x0 + b, y0 + b, x1 - b
    sy1 = y0 + round(h * 0.74)
    rrect(d, (sx0, sy0, sx1, sy1), round(w * 0.035), fill=0)
    # home button: a ring
    cx, cy = (x0 + x1) // 2, (sy1 + y1) // 2
    r_out, r_in = round(w * 0.15), round(w * 0.105)
    d.ellipse((cx - r_out, cy - r_out, cx + r_out, cy + r_out), fill=0)
    d.ellipse((cx - r_in, cy - r_in, cx + r_in, cy + r_in), fill=255)
    shadow = body.filter(ImageFilter.GaussianBlur(size * 0.012))
    return body, shadow


def main():
    im = tile()
    body, shadow = nano(SS)
    off = Image.new("L", (SS, SS), 0)
    off.paste(shadow, (0, round(SS * 0.008)))
    im.paste((150, 40, 0), mask=off.point(lambda v: v * 45 // 100))
    im.paste((255, 252, 245), mask=body)
    for name, px in (("Icon-flat.png", 57), ("Icon-flat@2x.png", 114)):
        im.resize((px, px), Image.LANCZOS).save(HERE / "icon-src" / name, optimize=True)
        print("wrote", HERE / "icon-src" / name)


if __name__ == "__main__":
    main()
