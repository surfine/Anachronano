#!/usr/bin/env python3
"""Draw the self-made Replica artwork that the App Store copy ships.

The App Store edition must not carry Apple's firmware artwork. Every pixel in
Resources/OwnAssets7 and Resources/OwnAssets6 is drawn here: the sizes come from
own_assets7_sizes.tsv and own_assets6_sizes.tsv (index, width, height only), and the
sounds are synthesised sine tones written to WAV. Nothing is read from firmware.

Run:  python3 shell/Tools/make_own_replica_assets.py
"""
import math
import os
import struct
import subprocess
import sys
import tempfile
import wave

from PIL import Image, ImageDraw, ImageFilter, ImageFont

HERE = os.path.dirname(os.path.abspath(__file__))
SHELL = os.path.normpath(os.path.join(HERE, '..'))

# ---------------------------------------------------------------- palette / helpers

INK = (24, 26, 30)
WHITE = (255, 255, 255)
BODY = [
    (58, 63, 71), (199, 201, 204), (46, 111, 219), (63, 166, 91),
    (227, 193, 59), (224, 112, 155), (139, 92, 214), (217, 69, 62),
    (217, 179, 108), (242, 165, 194), (91, 143, 216), (123, 135, 148),
]


def hsv(h, s, v):
    h = (h % 360) / 360.0
    i = int(h * 6)
    f = h * 6 - i
    p, q, t = v * (1 - s), v * (1 - s * f), v * (1 - s * (1 - f))
    r, g, b = [(v, t, p), (q, v, p), (p, v, t), (p, q, v), (t, p, v), (v, p, q)][i % 6]
    return (int(r * 255), int(g * 255), int(b * 255))


def mix(a, b, t):
    return tuple(int(a[i] + (b[i] - a[i]) * t) for i in range(3))


def gradient(size, top, bottom):
    w, h = size
    img = Image.new('RGB', (w, max(h, 1)))
    px = img.load()
    for y in range(h):
        c = mix(top, bottom, y / max(h - 1, 1))
        for x in range(w):
            px[x, y] = c
    return img


def rounded_mask(size, radius):
    m = Image.new('L', size, 0)
    ImageDraw.Draw(m).rounded_rectangle([0, 0, size[0] - 1, size[1] - 1], radius=radius, fill=255)
    return m


def pasted(size, fill, radius):
    img = Image.new('RGBA', size, (0, 0, 0, 0))
    tile = Image.new('RGBA', size, fill)
    img.paste(tile, (0, 0), rounded_mask(size, radius))
    return img


# ---------------------------------------------------------------- our own pictograms

def glyph(d, name, box, color=WHITE, sw=6):
    x0, y0, x1, y1 = box
    w, h = x1 - x0, y1 - y0
    cx, cy = (x0 + x1) / 2, (y0 + y1) / 2
    s = sw
    if name == 'note':
        d.ellipse([cx - w * 0.28, cy + h * 0.12, cx - w * 0.02, cy + h * 0.38], fill=color)
        d.line([cx - w * 0.05, cy + h * 0.25, cx - w * 0.05, cy - h * 0.34], fill=color, width=s)
        d.line([cx - w * 0.05, cy - h * 0.34, cx + w * 0.24, cy - h * 0.26], fill=color, width=s)
    elif name == 'film':
        d.rounded_rectangle([cx - w * 0.3, cy - h * 0.3, cx + w * 0.3, cy + h * 0.3], radius=6, outline=color, width=s)
        d.line([cx, cy - h * 0.3, cx, cy + h * 0.3], fill=color, width=s)
        for i in range(3):
            yy = cy - h * 0.3 + h * 0.6 * (i + 0.5) / 3
            d.line([cx - w * 0.3, yy, cx - w * 0.22, yy], fill=color, width=s)
            d.line([cx + w * 0.22, yy, cx + w * 0.3, yy], fill=color, width=s)
    elif name == 'heart':
        r = w * 0.16
        d.ellipse([cx - 2 * r, cy - 1.6 * r, cx, cy + 0.4 * r], fill=color)
        d.ellipse([cx, cy - 1.6 * r, cx + 2 * r, cy + 0.4 * r], fill=color)
        d.polygon([(cx - 1.85 * r, cy - 0.1 * r), (cx + 1.85 * r, cy - 0.1 * r), (cx, cy + 2 * r)], fill=color)
    elif name == 'mic':
        d.rounded_rectangle([cx - w * 0.12, cy - h * 0.34, cx + w * 0.12, cy + h * 0.1], radius=w * 0.12, fill=color)
        d.arc([cx - w * 0.22, cy - h * 0.12, cx + w * 0.22, cy + h * 0.26], 0, 180, fill=color, width=s)
        d.line([cx, cy + h * 0.24, cx, cy + h * 0.36], fill=color, width=s)
        d.line([cx - w * 0.12, cy + h * 0.36, cx + w * 0.12, cy + h * 0.36], fill=color, width=s)
    elif name == 'photo':
        d.rounded_rectangle([cx - w * 0.32, cy - h * 0.26, cx + w * 0.32, cy + h * 0.26], radius=6, outline=color, width=s)
        d.ellipse([cx + w * 0.1, cy - h * 0.18, cx + w * 0.2, cy - h * 0.08], fill=color)
        d.polygon([(cx - w * 0.26, cy + h * 0.24), (cx - w * 0.04, cy - h * 0.04), (cx + w * 0.16, cy + h * 0.24)], fill=color)
    elif name == 'radio':
        d.ellipse([cx - s, cy - s, cx + s, cy + s], fill=color)
        for r in (w * 0.18, w * 0.32):
            d.arc([cx - r, cy - r, cx + r, cy + r], -50, 50, fill=color, width=s)
            d.arc([cx - r, cy - r, cx + r, cy + r], 130, 230, fill=color, width=s)
    elif name == 'clock':
        d.ellipse([cx - w * 0.3, cy - h * 0.3, cx + w * 0.3, cy + h * 0.3], outline=color, width=s)
        d.line([cx, cy, cx, cy - h * 0.2], fill=color, width=s)
        d.line([cx, cy, cx + w * 0.16, cy + h * 0.06], fill=color, width=s)
    elif name == 'gear':
        r1, r2 = w * 0.22, w * 0.3
        pts = []
        for i in range(16):
            a = i * math.pi / 8
            r = r2 if i % 2 == 0 else r1
            pts.append((cx + r * math.cos(a - math.pi / 16), cy + r * math.sin(a - math.pi / 16)))
        d.polygon(pts, fill=color)
        d.ellipse([cx - w * 0.1, cy - h * 0.1, cx + w * 0.1, cy + h * 0.1], fill=None)
    elif name == 'book':
        d.rounded_rectangle([cx - w * 0.3, cy - h * 0.28, cx - 1, cy + h * 0.28], radius=4, outline=color, width=s)
        d.rounded_rectangle([cx + 1, cy - h * 0.28, cx + w * 0.3, cy + h * 0.28], radius=4, outline=color, width=s)
        d.line([cx, cy - h * 0.28, cx, cy + h * 0.28], fill=color, width=s)
    elif name == 'memo':
        for i, hh in enumerate((0.18, 0.3, 0.24, 0.12)):
            xx = cx - w * 0.24 + i * w * 0.14
            d.line([xx, cy - h * hh, xx, cy + h * hh], fill=color, width=s)
    elif name == 'cap':
        d.polygon([(cx, cy - h * 0.3), (cx + w * 0.34, cy - h * 0.06), (cx, cy + h * 0.14), (cx - w * 0.34, cy - h * 0.06)], fill=color)
        d.line([cx, cy - h * 0.04, cx, cy + h * 0.3], fill=color, width=s)
        d.line([cx - w * 0.2, cy + 0.02 * h, cx - w * 0.2, cy + h * 0.24], fill=color, width=s)
    elif name == 'check':
        d.line([cx - w * 0.26, cy + 0.02 * h, cx - w * 0.06, cy + h * 0.2], fill=color, width=s + 1)
        d.line([cx - w * 0.06, cy + h * 0.2, cx + w * 0.28, cy - h * 0.2], fill=color, width=s + 1)


APP_ICONS_7 = {
    328: ('audiobooks', (196, 106, 43)),
    329: ('note', (226, 87, 76)),
    330: ('mic', (123, 75, 214)),
    331: ('photo', (42, 167, 201)),
    332: ('gear', (110, 120, 131)),
    333: ('heart', (214, 59, 59)),
    334: ('memo', (224, 104, 47)),
    335: ('radio', (47, 98, 196)),
    336: ('clock', (43, 47, 54)),
    337: ('cap', (43, 140, 130)),
    338: ('film', (47, 134, 217)),
}

WALL_BASE = [342, 368, 394, 420]
WALL_THUMB = [355, 381, 407, 433]


def wallpaper(choice, slot):
    base = BODY[slot % len(BODY)]
    top = mix(base, WHITE, 0.22)
    bottom = mix(base, INK, 0.35)
    img = gradient((240, 432), top, bottom).convert('RGBA')
    ov = Image.new('RGBA', (240, 432), (0, 0, 0, 0))
    d = ImageDraw.Draw(ov)
    if choice == 1:  # rays from the bottom centre
        for i in range(24):
            a = math.pi * i / 24
            d.line([(120, 432), (120 + 500 * math.cos(a), 432 - 500 * math.sin(a))], fill=(255, 255, 255, 26), width=14)
    elif choice == 2:  # diagonal weave
        for i in range(-10, 30):
            d.line([(i * 24, 0), (i * 24 + 160, 432)], fill=(255, 255, 255, 22), width=6)
            d.line([(i * 24, 432), (i * 24 + 160, 0)], fill=(255, 255, 255, 16), width=6)
    elif choice == 3:  # concentric rings
        for r in range(30, 420, 34):
            d.ellipse([120 - r, 300 - r, 120 + r, 300 + r], outline=(255, 255, 255, 26), width=7)
    elif choice == 4:  # dots
        for y in range(24, 432, 36):
            for x in range(24, 240, 36):
                d.ellipse([x - 5, y - 5, x + 5, y + 5], fill=(255, 255, 255, 30))
    elif choice >= 5:  # fifth choice: plain slate
        ov = Image.new('RGBA', (240, 432), (0, 0, 0, 0))
    img.alpha_composite(ov)
    vign = Image.new('L', (240, 432), 0)
    vd = ImageDraw.Draw(vign)
    for y in range(0, 90):
        vd.line([(0, y), (239, y)], fill=int(40 * (1 - y / 90)))
    img.alpha_composite(Image.merge('RGBA', [Image.new('L', (240, 432), 0), Image.new('L', (240, 432), 0), Image.new('L', (240, 432), 0), vign]))
    return img


def n7_role(idx, w, h):
    """Return (kind, choice, slot) for the indices carrying a known role."""
    if idx in APP_ICONS_7:
        return 'appicon', 0, 0
    if 342 <= idx <= 450 and (w, h) in ((240, 432), (117, 200)):
        if idx in (446, 447, 449, 450) or idx == 342:
            mapping = {446: (4, 0), 447: (4, 11), 449: (4, 0), 450: (4, 11), 342: (0, 0)}
            c, s = mapping[idx]
            kind = 'wallthumb' if (w, h) == (117, 200) else 'wallpaper'
            return kind, c, s
        for c in range(4):
            if WALL_BASE[c] <= idx <= WALL_BASE[c] + 11:
                return 'wallpaper', c, idx - WALL_BASE[c]
            if WALL_THUMB[c] <= idx <= WALL_THUMB[c] + 11:
                return 'wallthumb', c, idx - WALL_THUMB[c]
    if w == 240 and h == 432:
        return 'wallpaper', 5, idx % 12
    if w == 117 and h == 200:
        return 'wallthumb', 5, idx % 12
    if idx in (947, 948, 949, 950, 951, 952, 953, 954, 955, 956):
        return 'digit', idx - 947, 0
    if idx == 957:
        return 'colon', 0, 0
    if 960 <= idx <= 969:
        return 'digit', idx - 960, 1
    if idx in (971, 976):
        return 'clockface', 0, 0
    return 'generic', 0, 0


def draw_digit(size, ch, color=WHITE):
    w, h = size
    img = Image.new('RGBA', size, (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    font = None
    for path in ('/System/Library/Fonts/SFNS.ttf', '/System/Library/Fonts/Helvetica.ttc'):
        if os.path.exists(path):
            try:
                font = ImageFont.truetype(path, int(h * 0.82))
                break
            except Exception:
                font = None
    if font is None:
        d.rounded_rectangle([2, 2, w - 3, h - 3], radius=6, outline=color, width=4)
        return img
    box = d.textbbox((0, 0), ch, font=font)
    tw, th = box[2] - box[0], box[3] - box[1]
    d.text(((w - tw) / 2 - box[0], (h - th) / 2 - box[1]), ch, font=font, fill=color)
    return img


def draw_clockface(size):
    w, h = size
    img = Image.new('RGBA', size, (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    cx, cy = w / 2, h / 2
    r = min(w, h) * 0.46
    d.ellipse([cx - r, cy - r, cx + r, cy + r], outline=(40, 42, 48, 255), width=6)
    for i in range(60):
        a = 2 * math.pi * i / 60
        r1 = r * (0.86 if i % 5 else 0.8)
        d.line([cx + r1 * math.cos(a), cy + r1 * math.sin(a), cx + r * 0.95 * math.cos(a), cy + r * 0.95 * math.sin(a)],
               fill=(40, 42, 48, 255), width=3 if i % 5 == 0 else 1)
    return img


def generic_art(idx, w, h):
    tint = hsv((idx * 47) % 360, 0.28, 0.62)
    if w >= 200 or h >= 200:
        return gradient((w, h), mix(tint, WHITE, 0.45), mix(tint, INK, 0.35)).convert('RGBA')
    if w <= 18 and h <= 18:
        img = Image.new('RGBA', (w, h), (0, 0, 0, 0))
        d = ImageDraw.Draw(img)
        r = max(1, min(w, h) / 3)
        d.ellipse([w / 2 - r, h / 2 - r, w / 2 + r, h / 2 + r], fill=(245, 246, 248, 235))
        return img
    if w >= 40 and h <= 4:
        return pasted((w, h), (210, 213, 220, 210), min(2, h // 2))
    radius = min(w, h) // 5
    img = pasted((w, h), (238, 240, 244, 235), radius)
    hi = gradient((w, h), (255, 255, 255, 60), (0, 0, 0, 40)).convert('RGBA')
    img.alpha_composite(Image.composite(hi, Image.new('RGBA', (w, h), (0, 0, 0, 0)), rounded_mask((w, h), radius)))
    return img


def n7_art(idx, w, h):
    kind, a, b = n7_role(idx, w, h)
    if kind == 'appicon':
        name, col = APP_ICONS_7[idx]
        img = gradient((w, h), mix(col, WHITE, 0.18), mix(col, INK, 0.25)).convert('RGBA')
        mask = rounded_mask((w, h), max(8, w // 4))
        out = Image.new('RGBA', (w, h), (0, 0, 0, 0))
        out.paste(img, (0, 0), mask)
        d = ImageDraw.Draw(out)
        inset = w * 0.24
        glyph(d, name, (inset, inset, w - inset, h - inset), WHITE, sw=max(4, w // 18))
        return out
    if kind == 'wallpaper':
        return wallpaper(a, b)
    if kind == 'wallthumb':
        return wallpaper(a, b).resize((w, h), Image.LANCZOS)
    if kind == 'digit':
        return draw_digit((w, h), str(a))
    if kind == 'colon':
        return draw_digit((w, h), ':')
    if kind == 'clockface':
        return draw_clockface((w, h))
    # small selected controls
    if idx in (192, 193):
        img = Image.new('RGBA', (w, h), (0, 0, 0, 0))
        r = min(w, h) / 2
        ImageDraw.Draw(img).ellipse([w / 2 - r, h / 2 - r, w / 2 + r, h / 2 + r], fill=(255, 255, 255, 255 if idx == 193 else 90))
        return img
    if idx in (3, 4):
        img = Image.new('RGBA', (w, h), (0, 0, 0, 0))
        d = ImageDraw.Draw(img)
        if idx == 3:
            d.rounded_rectangle([1, 1, w - 2, h - 2], radius=3, outline=(150, 154, 162, 255), width=2)
        else:
            d.rounded_rectangle([1, 1, w - 2, h - 2], radius=3, fill=(52, 120, 246, 255))
            d.line([w * 0.22, h * 0.52, w * 0.44, h * 0.72], fill=WHITE, width=3)
            d.line([w * 0.44, h * 0.72, w * 0.8, h * 0.3], fill=WHITE, width=3)
        return img
    if idx in (109, 110):
        glyph(ImageDraw.Draw((im := Image.new('RGBA', (w, h), (0, 0, 0, 0)))), 'check', (0, 0, w, h), (255, 255, 255, 255) if idx == 110 else (150, 154, 162, 255), sw=2)
        return im
    if idx in (111, 112, 113, 114, 115, 116):
        img = Image.new('RGBA', (w, h), (0, 0, 0, 0))
        d = ImageDraw.Draw(img)
        d.rounded_rectangle([0, 0, w - 1, h - 1], radius=h // 2, fill=(58, 60, 66, 255))
        d.rounded_rectangle([2, 2, w // 2, h - 3], radius=(h - 4) // 2, fill=(52, 120, 246, 255))
        return img
    if idx in (117, 118, 119, 120, 121):
        img = Image.new('RGBA', (w, h), (0, 0, 0, 0))
        d = ImageDraw.Draw(img)
        kw = int(w * 0.55)
        x0 = (w - kw) // 2 if idx in (117, 119, 121) else w - kw - 2
        if idx == 118:
            x0 = 2
        d.rounded_rectangle([x0, 0, x0 + kw, h - 1], radius=(h - 1) // 2, fill=(245, 246, 248, 255))
        return img
    if idx == 1160:
        img = Image.new('RGBA', (w, h), (0, 0, 0, 0))
        ImageDraw.Draw(img).rounded_rectangle([2, 2, w - 3, h - 3], radius=14, outline=(255, 214, 64, 255), width=4)
        return img
    if h <= 50 and w >= 200 and h > 60:
        return None
    if h <= 48 and w >= 200:
        return pasted((w, h), (255, 255, 255, 40), 4)
    return generic_art(idx, w, h)


# ---------------------------------------------------------------- nano 6 (watch-style replica)

def n6_art(idx, w, h):
    if w == 240 and h == 240:
        tint = hsv((idx * 31) % 360, 0.22, 0.5)
        return gradient((w, h), mix(tint, WHITE, 0.35), mix(tint, INK, 0.4)).convert('RGBA')
    return generic_art(idx, w, h)


def read_sizes(name):
    rows = []
    with open(os.path.join(HERE, name)) as f:
        for line in f:
            if line.startswith('#'):
                continue
            parts = line.strip().split('\t')
            if len(parts) == 3:
                rows.append((int(parts[0]), int(parts[1]), int(parts[2])))
    return rows


def build_images(rows, out_dir, art, prefix):
    os.makedirs(out_dir, exist_ok=True)
    n = 0
    for idx, w, h in rows:
        img = art(idx, w, h)
        if img is None:
            continue
        if img.mode != 'RGBA':
            img = img.convert('RGBA')
        img.save(os.path.join(out_dir, '%s%04d.png' % (prefix, idx)), optimize=True)
        n += 1
    return n


# ---------------------------------------------------------------- our own sounds

def tone(path, freq, seconds, decay=6.0, sample_rate=22050):
    frames = int(seconds * sample_rate)
    with wave.open(path, 'w') as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(sample_rate)
        out = []
        for i in range(frames):
            t = i / sample_rate
            env = math.exp(-decay * t)
            out.append(int(12000 * env * math.sin(2 * math.pi * freq * t)))
        w.writeframes(struct.pack('<%dh' % len(out), *out))


def write_wavs(dst, names, base_freq):
    os.makedirs(dst, exist_ok=True)
    for i, name in enumerate(sorted(names)):
        path = os.path.join(dst, name)
        tone(path, base_freq * (1 + 0.13 * (i % 7)), 0.45)


def convert_m4a(dir_path):
    for fn in os.listdir(dir_path):
        if not fn.endswith('.wav'):
            continue
        src = os.path.join(dir_path, fn)
        dst = src[:-4] + '.m4a'
        subprocess.run(['afconvert', '-f', 'm4af', '-d', 'aac', '-b', '64000', src, dst],
                       check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        os.remove(src)


def build_sounds():
    own7 = os.path.join(SHELL, 'Resources', 'OwnAssets7')
    own6 = os.path.join(SHELL, 'Resources', 'OwnAssets6')
    s7 = os.path.join(own7, 'Sounds')
    m4a7 = {'marimba.m4a', 'Alarm.m4a', 'Ascending.m4a', 'Bark.m4a', 'Bell Tower.m4a', 'Blues.m4a', 'Boing.m4a',
            'Crickets.m4a', 'Digital.m4a', 'Doorbell.m4a', 'Duck.m4a', 'Harp.m4a', 'Motorcycle.m4a', 'Old Car Horn.m4a',
            'Old Phone.m4a', 'Piano Riff.m4a', 'Pinball.m4a', 'Robot.m4a', 'Sci-Fi.m4a', 'Sonar.m4a', 'Strum.m4a',
            'Timba.m4a', 'Time Passing.m4a', 'Trill.m4a', 'Xylophone.m4a'}
    wav7 = {'bleep_context.wav', 'camera.wav', 'clicker.wav', 'criticalbattery.wav', 'shake.wav', 'volumebeep.wav'}
    tmp = tempfile.mkdtemp(prefix='own-sounds-')
    for i, nm in enumerate(sorted(m4a7)):
        tone(os.path.join(tmp, nm[:-4] + '.wav'), 392 + i * 31, 0.45, 4.0)
    convert_m4a(tmp)
    os.makedirs(s7, exist_ok=True)
    for fn in os.listdir(tmp):
        os.replace(os.path.join(tmp, fn), os.path.join(s7, fn))
    write_wavs(s7, wav7, 660)
    s6 = os.path.join(own6, 'Sounds')
    write_wavs(s6, {'VoiceOver_Select.wav', 'VoiceOver_ScrollPage.wav'}, 880)
    tmp6 = tempfile.mkdtemp(prefix='own-sounds6-')
    for i, nm in enumerate(['Alarm', 'Ascending', 'Bell Tower', 'Digital', 'Sonar']):
        tone(os.path.join(tmp6, nm + '.wav'), 330 + i * 40, 0.45, 4.0)
    convert_m4a(tmp6)
    os.makedirs(s6, exist_ok=True)
    for fn in os.listdir(tmp6):
        os.replace(os.path.join(tmp6, fn), os.path.join(s6, fn))
    os.rmdir(tmp)


def main():
    n7 = build_images(read_sizes('own_assets7_sizes.tsv'), os.path.join(SHELL, 'Resources', 'OwnAssets7', 'Images'), n7_art, 'n7_')
    n6 = build_images(read_sizes('own_assets6_sizes.tsv'), os.path.join(SHELL, 'Resources', 'OwnAssets6', 'Images'), n6_art, 'n6_')
    build_sounds()
    print('drew %d nano 7 images and %d nano 6 images, plus sounds' % (n7, n6))


if __name__ == '__main__':
    main()
