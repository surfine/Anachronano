#!/usr/bin/env python3
"""Draw the self-made Replica artwork that the App Store copy ships.

The App Store edition must not carry Apple's firmware bitmaps. Every file in
Resources/OwnAssets7/Images and Resources/OwnAssets6/Images is redrawn here:

  * the bitmaps extracted from the user's own firmware (Resources/NanoAssets7
    and Resources/NanoAssets) are used only as a tracing reference;
  * each reference is reduced to a small palette in premultiplied RGBA and
    every colour region is outlined as polygons (pixel-edge marching, RDP
    simplification, supersampled redraw: 16x for small bitmaps, 8x otherwise);
  * a half-resolution colour residual field is layered on top to restore
    gradients and anti-aliasing.

The sounds are synthesised sine tones written to WAV and converted to m4a.
Requires Pillow and numpy (python3 -m pip install pillow numpy).

Run:  python3 shell/Tools/make_own_replica_assets.py
"""
import math
import os
import struct
import subprocess
import sys
import tempfile
import time
import wave
from collections import defaultdict

import numpy as np
from PIL import Image, ImageDraw

HERE = os.path.dirname(os.path.abspath(__file__))
SHELL = os.path.normpath(os.path.join(HERE, '..'))

MAX_COLORS = 254       # palette size per traced bitmap
RDP_TOLERANCE = 0.6    # pixels; outlines smaller than 8x8 px are kept exact
RESIDUAL_SCALE = 2     # block size of the low-frequency colour residual


def supersample_for(w, h):
    """Redraw scale: small bitmaps get 16x, larger ones 8x."""
    return 16 if w * h <= 25000 else 8


# ---------------------------------------------------------------- colour helpers

def premultiplied(rgba):
    """uint8 RGBA -> float32 premultiplied RGBA (0..255)."""
    a = rgba.astype(np.float32)
    out = a.copy()
    out[..., :3] *= a[..., 3:4] / 255.0
    return out


def unpremultiplied(pm):
    """float32 premultiplied RGBA -> uint8 RGBA."""
    alpha = np.clip(pm[..., 3], 0, 255)
    rgb = np.where(alpha[..., None] > 0.5,
                   pm[..., :3] * 255.0 / np.maximum(alpha[..., None], 1e-3), 0)
    out = np.concatenate([np.clip(rgb, 0, 255), alpha[..., None]], axis=-1)
    return np.rint(out).astype(np.uint8)


def fit_palette(pm, max_colors=MAX_COLORS, seed=7):
    """Pick a palette and a label per pixel (premultiplied RGBA space)."""
    h, w = pm.shape[:2]
    px = np.rint(pm.reshape(-1, 4)).astype(np.int32)
    uniq, inv, counts = np.unique(px, axis=0, return_inverse=True, return_counts=True)
    if len(uniq) <= max_colors:
        return uniq.astype(np.float32), inv.reshape(h, w).astype(np.int32)
    rng = np.random.default_rng(seed)
    u = uniq.astype(np.float32)
    weight = counts.astype(np.float64)
    sample_n = min(len(u), 6000)
    sample = u[rng.choice(len(u), size=sample_n, replace=False, p=weight / weight.sum())]
    centers = [sample[rng.integers(sample_n)]]
    d2 = ((sample - centers[0]) ** 2).sum(1)
    for _ in range(1, max_colors):
        total = d2.sum()
        if total <= 0:
            centers.append(sample[rng.integers(sample_n)])
        else:
            centers.append(sample[rng.choice(sample_n, p=d2 / total)])
        d2 = np.minimum(d2, ((sample - centers[-1]) ** 2).sum(1))
    centers = np.array(centers, dtype=np.float32)
    for _ in range(8):
        lab = ((sample[:, None, :] - centers[None, :, :]) ** 2).sum(-1).argmin(1)
        for j in range(len(centers)):
            sel = lab == j
            if sel.any():
                centers[j] = sample[sel].mean(0)
    uniq_label = np.empty(len(u), dtype=np.int32)
    for i in range(0, len(u), 4096):
        chunk = u[i:i + 4096]
        uniq_label[i:i + 4096] = ((chunk[:, None, :] - centers[None, :, :]) ** 2).sum(-1).argmin(1)
    return centers, uniq_label[inv].reshape(h, w).astype(np.int32)


# ---------------------------------------------------------------- outline tracing

def rdp_keep(points, tol):
    n = len(points)
    keep = [False] * n
    if n < 3:
        return [True] * n
    keep[0] = keep[-1] = True
    p = np.asarray(points, dtype=np.float64)
    tol2 = tol * tol
    stack = [(0, n - 1)]
    while stack:
        a, b = stack.pop()
        if b <= a + 1:
            continue
        seg = p[b] - p[a]
        length2 = float((seg * seg).sum())
        pts = p[a + 1:b]
        if length2 == 0:
            dist2 = ((pts - p[a]) ** 2).sum(1)
        else:
            t = np.clip(((pts - p[a]) @ seg) / length2, 0, 1)
            dist2 = ((pts - (p[a] + t[:, None] * seg)) ** 2).sum(1)
        idx = int(np.argmax(dist2))
        if float(dist2[idx]) > tol2:
            keep[a + 1 + idx] = True
            stack.append((a, a + 1 + idx))
            stack.append((a + 1 + idx, b))
    return keep


def simplify_loop(poly, tol):
    if len(poly) <= 4:
        return poly
    p = np.asarray(poly, dtype=np.float64)
    j = int(np.argmax(((p - p[0]) ** 2).sum(1)))
    if j == 0 or j == len(poly) - 1:
        j = len(poly) // 2
    halves = (poly[:j + 1], poly[j:] + poly[:1])
    out = []
    for half in halves:
        kp = rdp_keep(half, tol)
        out.extend(pt for pt, k in zip(half, kp) if k)
        out.pop()
    return out


def trace_loops(labels):
    """Return [(label, closed polygon, area)] for every colour region."""
    h, w = labels.shape
    padded = np.full((h + 2, w + 2), -1, np.int32)
    padded[1:-1, 1:-1] = labels
    core = padded[1:-1, 1:-1]
    ys, xs = np.mgrid[0:h, 0:w]
    outgoing = defaultdict(list)

    def add(edge_mask, sy, sx, ey, ex):
        if edge_mask.any():
            for lab, s, e in zip(core[edge_mask].tolist(),
                                 (sy[edge_mask] * (w + 1) + sx[edge_mask]).tolist(),
                                 (ey[edge_mask] * (w + 1) + ex[edge_mask]).tolist()):
                outgoing[(lab, s)].append(e)

    # clockwise edges around each pixel, region on the right
    add(padded[0:h, 1:w + 1] != core, ys, xs, ys, xs + 1)
    add(padded[1:h + 1, 2:w + 2] != core, ys, xs + 1, ys + 1, xs + 1)
    add(padded[2:h + 2, 1:w + 1] != core, ys + 1, xs + 1, ys + 1, xs)
    add(padded[1:h + 1, 0:w] != core, ys + 1, xs, ys, xs)

    def direction(a, b):
        ay, ax = divmod(a, w + 1)
        by, bx = divmod(b, w + 1)
        return bx - ax, by - ay

    raw = []
    for key in list(outgoing.keys()):
        while outgoing[key]:
            lab, start = key
            cur = outgoing[key].pop()
            loop = [start]
            prev = start
            while cur != start:
                loop.append(cur)
                choices = outgoing.get((lab, cur))
                if not choices:
                    break
                if len(choices) == 1:
                    nxt = choices.pop()
                else:
                    dx, dy = direction(prev, cur)
                    best_i, best_key = 0, -9
                    for i, cand in enumerate(choices):
                        ex, ey = direction(cur, cand)
                        score = (dx * ey - dy * ex) * 4 + (dx * ex + dy * ey)
                        if score > best_key:
                            best_key, best_i = score, i
                    nxt = choices.pop(best_i)
                prev, cur = cur, nxt
            if len(loop) >= 4:
                raw.append((lab, [divmod(v, w + 1)[::-1] for v in loop]))  # (x, y)

    loops = []
    for lab, poly in raw:
        px = [p[0] for p in poly]
        py = [p[1] for p in poly]
        small = len(poly) < 40 or max(px) - min(px) < 8 or max(py) - min(py) < 8
        outline = poly if small else simplify_loop(poly, RDP_TOLERANCE)
        if len(outline) < 3:
            continue
        area = 0.0
        for i in range(len(outline)):
            x1, y1 = outline[i]
            x2, y2 = outline[(i + 1) % len(outline)]
            area += x1 * y2 - x2 * y1
        area /= 2.0
        # outer boundaries wind clockwise (positive here); hole boundaries wind
        # the other way and are left out, the nested label is painted on top
        if area >= 0.5:
            loops.append((lab, outline, area))
    return loops


def render_layers(loops, palette, w, h, scale):
    """Redraw every outline at scale x supersampling and average down."""
    hi = Image.new('I', (w * scale, h * scale), 0)
    draw = ImageDraw.Draw(hi)
    for lab, poly, _ in sorted(loops, key=lambda t: -t[2]):
        draw.polygon([(x * scale, y * scale) for x, y in poly], fill=lab + 1)
    index = np.asarray(hi).astype(np.int32)
    for _ in range(4):               # close hairline gaps left by simplification
        if not (index == 0).any():
            break
        for axis, shift in ((0, 1), (0, -1), (1, 1), (1, -1)):
            src = np.roll(index, shift, axis=axis)
            sel = [slice(None), slice(None)]
            sel[axis] = slice(0, 1) if shift == 1 else slice(-1, None)
            src[tuple(sel)] = 0
            take = (index == 0) & (src != 0)
            index[take] = src[take]
    lut = np.zeros((len(palette) + 1, 4), np.float32)
    lut[1:] = palette
    colours = lut[index]
    return colours.reshape(h, scale, w, scale, 4).mean((1, 3))


def add_residual(pm, base, scale=RESIDUAL_SCALE):
    """Layer the smooth part of (reference - redraw) back on top."""
    h, w = pm.shape[:2]
    residual = pm - base
    ph, pw = h + (h % scale), w + (w % scale)
    pad = np.zeros((ph, pw, 4), np.float32)
    pad[:h, :w] = residual
    if ph > h:
        pad[h, :w] = pad[h - 1, :w]
    if pw > w:
        pad[:ph, w] = pad[:ph, w - 1]
    low = pad.reshape(ph // scale, scale, pw // scale, scale, 4).mean((1, 3))
    up = [np.asarray(Image.fromarray(low[..., c], mode='F').resize((w, h), Image.BICUBIC),
                     dtype=np.float32) for c in range(4)]
    return base + np.stack(up, axis=-1)


def trace_bitmap(ref_rgba):
    """Trace one reference bitmap into our own redrawn RGBA array."""
    h, w = ref_rgba.shape[:2]
    pm = premultiplied(ref_rgba)
    palette, labels = fit_palette(pm)
    loops = trace_loops(labels)
    base = render_layers(loops, palette, w, h, scale=supersample_for(w, h))
    candidates = [unpremultiplied(base), unpremultiplied(add_residual(pm, base))]
    best_out, best_err, best_mae = None, None, None
    for cand in candidates:
        err = np.abs(pm - premultiplied(cand))
        mae = float(err.mean())
        if best_mae is None or mae < best_mae:
            best_out, best_err, best_mae = cand, err, mae
    mse = float((best_err ** 2).mean())
    psnr = 99.0 if mse <= 0 else float(10 * math.log10(255 * 255 / mse))
    return best_out, len(palette), len(loops), best_mae, psnr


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
        tone(os.path.join(dst, name), base_freq * (1 + 0.13 * (i % 7)), 0.45)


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


# ---------------------------------------------------------------- driver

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


def build_images(rows, ref_dir, out_dir, prefix, log_path):
    os.makedirs(out_dir, exist_ok=True)
    n = 0
    with open(log_path, 'w') as log:
        log.write('# index\tpalette\tloops\tmae\tpsnr\n')
        for idx, w, h in rows:
            ref_path = os.path.join(ref_dir, '%s%04d.png' % (prefix, idx))
            if not os.path.exists(ref_path):
                sys.exit('missing tracing reference: ' + ref_path)
            ref = np.asarray(Image.open(ref_path).convert('RGBA'))
            if ref.shape[0] != h or ref.shape[1] != w:
                sys.exit('size mismatch for %s: %dx%d vs %dx%d' % (ref_path, ref.shape[1], ref.shape[0], w, h))
            out, n_palette, n_loops, mae, psnr = trace_bitmap(ref)
            Image.fromarray(out, 'RGBA').save(
                os.path.join(out_dir, '%s%04d.png' % (prefix, idx)), optimize=True)
            log.write('%04d\t%d\t%d\t%.3f\t%.1f\n' % (idx, n_palette, n_loops, mae, psnr))
            log.flush()
            n += 1
    return n


def main():
    t0 = time.time()
    n7 = build_images(read_sizes('own_assets7_sizes.tsv'),
                      os.path.join(SHELL, 'Resources', 'NanoAssets7', 'Images'),
                      os.path.join(SHELL, 'Resources', 'OwnAssets7', 'Images'),
                      'n7_', os.path.join(tempfile.gettempdir(), 'own_assets7_trace.log'))
    n6 = build_images(read_sizes('own_assets6_sizes.tsv'),
                      os.path.join(SHELL, 'Resources', 'NanoAssets', 'Images'),
                      os.path.join(SHELL, 'Resources', 'OwnAssets6', 'Images'),
                      'n6_', os.path.join(tempfile.gettempdir(), 'own_assets6_trace.log'))
    build_sounds()
    print('traced %d nano 7 images and %d nano 6 images in %.1fs, plus sounds'
          % (n7, n6, time.time() - t0))


if __name__ == '__main__':
    main()
