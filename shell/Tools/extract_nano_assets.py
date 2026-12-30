#!/usr/bin/env python3
"""Rebuilds every Apple asset the apps bundle from iPod nano firmware.

--model nano6 (default, the watch app): iPod nano 6 firmware 1.2 (36B10147).
--model nano7 (the iPhone app): iPod nano 7 firmware 1.1.2 (39A10023), see the end.

The repo holds no Apple artwork, fonts or sounds (decision 9). This script recreates them:

  Resources/NanoAssets/Images/n6_NNNN.png   1509 bitmaps from SilverImagesDB (NNNN = index)
  Resources/NanoAssets/Fonts/               Helvetica, HelveticaBold, CinecavXMono, ipod_glyphs
  Resources/NanoAssets/Sounds/              5 alarm tones and 2 VoiceOver clicks
  Resources/NanoAssets/strings_en_zhTW.json SilverDB strings (zh_TW keys, en from en_GB)
  Resources/Generated/{Watch,Phone}Assets.xcassets   app icon (Tools/make_app_icon.py)

Sources, in the order tried when none is given:
  --ipsw PATH      the iPod_1.2_36B10147.ipsw zip (local copy: firmware/nano6/)
  --ipsw-url [URL] download Apple's public IPSW into run/firmware-cache/ first (112 MB);
                   default URL is the one in Apple's iTunes firmware catalog
  --mse PATH       an extracted Firmware.MSE
  --fat16 PATH     the rsrc partition image (local copy: firmware/nano6/rsrc.fat16)

The rsrc partition is plaintext in the MSE (format 4; the other slots are AES, format 3),
so no decryption is needed. Inputs are only read, never written.

  extract_nano_assets.py [source] [--out DIR] [--generated DIR] [--verify] [--write-manifest]

--verify compares the output with Tools/nano_assets_manifest.tsv (pixel SHA-256 for PNGs,
file SHA-256 for the rest) and exits 1 on any difference. --write-manifest rewrites it.
Needs Python 3 and Pillow.

nano 7 (--model nano7) differs only in its defaults:
  source   the local 1.1.2 IPSW at firmware/nano7/ (LOCAL_IPSW7), or --ipsw/--ipsw-url/--mse/--fat16;
           the MSE image header magic is 8740 (nano 6: 8723)
  output   Resources/NanoAssets7/Images/n7_NNNN.png (1603 bitmaps), Fonts/ (Helvetica,
           HelveticaBold, ipod_glyphs), Sounds/ (25 Clock alert sounds), strings_en_zhTW.json,
           Fitness/ (run templates and the spoken-feedback voices, see build_fitness); no app icon
  manifest Tools/nano7_assets_manifest.tsv
"""
import argparse
import hashlib
import io
import json
import os
import struct
import subprocess
import sys
import urllib.request
import zipfile
from array import array

from PIL import Image

HERE = os.path.dirname(os.path.abspath(__file__))
APP = os.path.normpath(os.path.join(HERE, '..'))
REPO = os.path.normpath(os.path.join(APP, '..', '..'))
MANIFEST = os.path.join(HERE, 'nano_assets_manifest.tsv')

PUBLIC_IPSW_URL = ('https://appldnld.apple.com/iPod/SBML/osx/bundles/'
                   '041-1920.20111004.CpeEw/iPod_1.2_36B10147.ipsw')
PUBLIC_IPSW_SIZE = 112554060
PUBLIC_IPSW_SHA256 = '84b27d59f376eaf51270f2ee7ee67016e67fc992882d518f9b294ee21122297d'
LOCAL_IPSW = os.path.join(REPO, 'firmware', 'nano6', 'iPod_1.2_36B10147.ipsw')
LOCAL_FAT16 = os.path.join(REPO, 'firmware', 'nano6', 'rsrc.fat16')
EXTERNAL_DRIVE = '/Volumes/TiPlus 7100/'

PUBLIC_IPSW7_URL = ('https://appldnld.apple.com/ipod/sbml/osx/bundles/'
                    '031-59796-20160525-8E6A5D46-21FF-11E6-89D1-C5D3662719FC/iPod_1.1.2_39A10023.ipsw')
PUBLIC_IPSW7_SIZE = 121168449
PUBLIC_IPSW7_SHA256 = '960d570aa073f278f21b2c99d1aa3601ef136539353492b71cc71f462870a252'
LOCAL_IPSW7 = os.path.join(REPO, 'firmware', 'nano7', 'iPod_1.1.2_39A10023.ipsw')
MANIFEST7 = os.path.join(HERE, 'nano7_assets_manifest.tsv')

# nano 7: the Clock timer's 25 alert sounds (names in SilverDB 0x0dad0b19-0x0dad0b31).
SOUNDS7 = ['marimba.m4a'] + [f'{n}.m4a' for n in (
    'Alarm', 'Ascending', 'Bark', 'Bell Tower', 'Blues', 'Boing', 'Crickets', 'Digital', 'Doorbell',
    'Duck', 'Harp', 'Motorcycle', 'Old Car Horn', 'Old Phone', 'Piano Riff', 'Pinball', 'Robot',
    'Sci-Fi', 'Sonar', 'Strum', 'Timba', 'Time Passing', 'Trill', 'Xylophone')]
# The other UI sounds in Resources/Sounds. The OS image that would say when each plays
# is encrypted, so they are extracted for reference and not wired to any moment.
SOUNDS7 += ['clicker.wav', 'bleep_context.wav', 'volumebeep.wav', 'shake.wav', 'camera.wav',
            'criticalbattery.wav']

# Per-model settings. The decoder and the FAT16 reader are the same for both.
MODELS = {
    'nano6': dict(magic=b'8723', url=PUBLIC_IPSW_URL, size=PUBLIC_IPSW_SIZE,
                  sha256=PUBLIC_IPSW_SHA256, ipsw=LOCAL_IPSW, fat16=LOCAL_FAT16,
                  out='NanoAssets', prefix='n6_', manifest=MANIFEST, icon=True,
                  fonts=None, sounds=None, label='iPod nano 6 firmware 1.2 (36B10147)'),
    'nano7': dict(magic=b'8740', url=PUBLIC_IPSW7_URL, size=PUBLIC_IPSW7_SIZE,
                  sha256=PUBLIC_IPSW7_SHA256, ipsw=LOCAL_IPSW7, fat16=None,
                  out='NanoAssets7', prefix='n7_', manifest=MANIFEST7, icon=False,
                  fonts=['Helvetica.ttf', 'HelveticaBold.ttf', 'ipod_glyphs.ttf'], sounds=SOUNDS7,
                  label='iPod nano 7 firmware 1.1.2 (39A10023)'),
}

FONTS = ['Helvetica.ttf', 'HelveticaBold.ttf', 'CinecavXMono.otf', 'ipod_glyphs.ttf']
SOUNDS = ['Alarm.m4a', 'Ascending.m4a', 'Bell Tower.m4a', 'Digital.m4a', 'Sonar.m4a',
          'VoiceOver_ScrollPage.wav', 'VoiceOver_Select.wav']


def die(msg):
    sys.exit('extract_nano_assets: ' + msg)


def check_readable(path):
    """Refuses a link into the external drive when the drive is not mounted."""
    if os.path.islink(path):
        target = os.path.realpath(path)
        if target.startswith(EXTERNAL_DRIVE) and not os.path.exists(target):
            die(f'{path} points to {target}: 需要接上 TiPlus 7100')
    if not os.path.isfile(path):
        die(f'missing {path}')


# --- firmware containers -------------------------------------------------------------

def rsrc_from_mse(mse, magic=b'8723'):
    """Returns the plaintext rsrc FAT16 image from a Firmware.MSE (nano 6: 8723, nano 7: 8740)."""
    for i in range(16):
        e = mse[0x5000 + i * 40:0x5000 + i * 40 + 40]
        if e[:4] == bytes(4):
            continue
        name = e[4:8][::-1].decode(errors='replace').strip()
        off = struct.unpack_from('<I', e, 12)[0] + 0x1000
        if name != 'rsrc':
            continue
        hdr = mse[off:off + 0x400]
        if hdr[:4] != magic:
            die(f'rsrc slot header {hdr[:4]!r}, expected {magic!r} (wrong --model?)')
        if hdr[7] != 4:
            die(f'rsrc slot format {hdr[7]}, expected 4 (plaintext)')
        size = struct.unpack_from('<I', hdr, 0xc)[0]
        return mse[off + 0x400:off + 0x400 + size]
    die('no rsrc slot in the MSE')


def download_ipsw(url, size):
    cache = os.path.join(REPO, 'run', 'firmware-cache')
    os.makedirs(cache, exist_ok=True)
    dest = os.path.join(cache, os.path.basename(url))
    if not (os.path.exists(dest) and os.path.getsize(dest) == size):
        print(f'downloading {url}')
        req = urllib.request.Request(url, headers={'User-Agent': 'nano-assets/1.0'})
        with urllib.request.urlopen(req) as r, open(dest + '.part', 'wb') as f:
            while chunk := r.read(1 << 20):
                f.write(chunk)
        os.replace(dest + '.part', dest)
    return dest


def load_rsrc(args, model):
    if args.fat16:
        check_readable(args.fat16)
        return open(args.fat16, 'rb').read(), args.fat16
    if args.mse:
        check_readable(args.mse)
        return rsrc_from_mse(open(args.mse, 'rb').read(), model['magic']), args.mse
    ipsw = args.ipsw
    if args.ipsw_url:
        url = model['url'] if args.ipsw_url == 'default' else args.ipsw_url
        ipsw = download_ipsw(url, model['size'])
    if ipsw is None:
        local_ipsw, local_fat16 = model['ipsw'], model['fat16']
        if os.path.exists(local_ipsw) or os.path.islink(local_ipsw):
            ipsw = local_ipsw
        elif local_fat16 and (os.path.exists(local_fat16) or os.path.islink(local_fat16)):
            check_readable(local_fat16)
            return open(local_fat16, 'rb').read(), local_fat16
        else:
            die('no firmware found: pass --ipsw, --ipsw-url, --mse or --fat16')
    check_readable(ipsw)
    digest = hashlib.sha256(open(ipsw, 'rb').read()).hexdigest()
    if digest != model['sha256']:
        print(f'warning: {ipsw} SHA-256 {digest} differs from the public IPSW ({model["label"]})')
    with zipfile.ZipFile(ipsw) as z:
        mse = z.read('Firmware.MSE')
    return rsrc_from_mse(mse, model['magic']), ipsw


class Fat16:
    """Read-only FAT16 reader with VFAT long names (enough for the rsrc partition)."""

    def __init__(self, img):
        self.img = img
        bps, spc, reserved, nfats, root_entries, total16, _media, fat_sectors = \
            struct.unpack_from('<HBHBHHBH', img, 11)
        self.cluster_size = bps * spc
        self.fat_off = reserved * bps
        self.root_off = self.fat_off + nfats * fat_sectors * bps
        self.root_len = root_entries * 32
        self.data_off = self.root_off + self.root_len

    def _chain(self, cluster):
        while 2 <= cluster < 0xFFF8:
            yield cluster
            cluster = struct.unpack_from('<H', self.img, self.fat_off + cluster * 2)[0]

    def _read_chain(self, cluster, size=None):
        out = bytearray()
        for c in self._chain(cluster):
            off = self.data_off + (c - 2) * self.cluster_size
            out += self.img[off:off + self.cluster_size]
        return bytes(out if size is None else out[:size])

    def _entries(self, raw):
        lfn = {}
        for i in range(0, len(raw), 32):
            e = raw[i:i + 32]
            if e[0] == 0:
                break
            if e[0] == 0xE5:
                lfn = {}
                continue
            if e[11] == 0x0F:
                seq = e[0] & 0x1F
                part = e[1:11] + e[14:26] + e[28:32]
                lfn[seq] = part.decode('utf-16-le').split('\0')[0].replace('￿', '')
                continue
            if e[11] & 0x08:
                lfn = {}
                continue
            short = e[0:8].decode('latin-1').rstrip()
            ext = e[8:11].decode('latin-1').rstrip()
            name = ''.join(lfn[k] for k in sorted(lfn)) if lfn else (short + ('.' + ext if ext else ''))
            lfn = {}
            cluster = struct.unpack_from('<H', e, 26)[0]
            size = struct.unpack_from('<I', e, 28)[0]
            yield name, bool(e[11] & 0x10), cluster, size

    def read(self, path):
        raw = self.img[self.root_off:self.root_off + self.root_len]
        parts = path.strip('/').split('/')
        for depth, part in enumerate(parts):
            for name, is_dir, cluster, size in self._entries(raw):
                if name.lower() == part.lower():
                    if depth == len(parts) - 1:
                        if is_dir:
                            die(f'{path} is a directory')
                        return self._read_chain(cluster, size)
                    raw = self._read_chain(cluster)
                    break
            else:
                die(f'{path} not found in the rsrc partition')

    def listdir(self, path):
        """File names (not folders) directly in `path`."""
        raw = self.img[self.root_off:self.root_off + self.root_len]
        for part in path.strip('/').split('/'):
            for name, is_dir, cluster, _size in self._entries(raw):
                if is_dir and name.lower() == part.lower():
                    raw = self._read_chain(cluster)
                    break
            else:
                die(f'{path} not found in the rsrc partition')
        return sorted(n for n, is_dir, _c, _s in self._entries(raw) if not is_dir)


# --- SilverImagesDB --------------------------------------------------------------------

_RGB565 = None


def _rgb565_table():
    global _RGB565
    if _RGB565 is None:
        t = []
        for v in range(65536):
            t.append(bytes((((v >> 11) & 0x1F) * 255 // 31,
                            ((v >> 5) & 0x3F) * 255 // 63,
                            (v & 0x1F) * 255 // 31)))
        _RGB565 = t
    return _RGB565


def _palette(pix):
    n = struct.unpack_from('<I', pix, 0)[0]
    pal = pix[4:4 + n * 4]
    rgba = [bytes((pal[i + 2], pal[i + 1], pal[i], pal[i + 3])) for i in range(0, len(pal), 4)]
    return n, rgba, pix[4 + n * 4:]


def decode_image(fmt, stride, bpp, w, h, pix):
    """Decodes one SilverImagesDB entry, the way the original exports were made."""
    if fmt == 6280 and bpp == 32:
        return Image.frombytes('RGBA', (w, h), pix, 'raw', 'BGRA', stride, 1)
    if fmt == 1381 and bpp == 16:
        t = _rgb565_table()
        rows = []
        for y in range(h):
            vals = array('H', pix[y * stride:y * stride + w * 2])
            if sys.byteorder != 'little':
                vals.byteswap()
            rows.append(b''.join(t[v] for v in vals))
        return Image.frombytes('RGB', (w, h), b''.join(rows))
    if fmt in (100, 101) and bpp in (8, 16):
        n, rgba, idx = _palette(pix)
        clear = bytes(4)
        rows = []
        for y in range(h):
            if bpp == 8:
                vals = idx[y * stride:y * stride + w]
            else:
                vals = array('H', idx[y * stride:y * stride + w * 2])
                if sys.byteorder != 'little':
                    vals.byteswap()
            rows.append(b''.join(rgba[v] if v < n else clear for v in vals))
        return Image.frombytes('RGBA', (w, h), b''.join(rows))
    if fmt == 8 and bpp == 8:
        return Image.frombytes('L', (w, h), pix, 'raw', 'L', stride, 1)
    if fmt == 4 and bpp == 4:
        out = bytearray(w * h)
        for y in range(h):
            row = pix[y * stride:y * stride + (w + 1) // 2]
            for x in range(w):
                b = row[x >> 1]
                out[y * w + x] = ((b >> 4) if (x & 1) == 0 else (b & 0xF)) * 17
        return Image.frombytes('L', (w, h), bytes(out))
    return None


def extract_images(db, out_dir, prefix='n6_'):
    os.makedirs(out_dir, exist_ok=True)
    hdr = struct.unpack_from('<I', db, 4)[0]
    count = struct.unpack_from('<I', db, 0x10)[0]
    written, empty = 0, 0
    for i in range(count):
        _img_id, off, size = struct.unpack_from('<III', db, 0x1c + i * 12)
        if size < 32:
            empty += 1
            continue
        pos = hdr + off
        fmt, _planes, stride, bpp = struct.unpack_from('<HHHH', db, pos)
        h, w = struct.unpack_from('<II', db, pos + 16)
        img = decode_image(fmt, stride, bpp, w, h, db[pos + 32:pos + size]) if w and h else None
        if img is None:
            die(f'image {i}: unsupported format {fmt}/{bpp}bpp')
        img.save(os.path.join(out_dir, prefix + '%04d.png' % i))
        written += 1
    return count, written, empty


# --- SilverDB strings ------------------------------------------------------------------

def silver_strings(blob):
    base = struct.unpack_from('<I', blob, 4)[0]
    n = struct.unpack_from('<I', blob, 0x20)[0]
    out = {}
    for i in range(n):
        key, off, length = struct.unpack_from('<III', blob, 0x3c + i * 12)
        out['0x%08x' % key] = blob[base + off:base + off + length].split(b'\0')[0].decode('utf-8', 'replace')
    return out


def build_strings(fat):
    zh = silver_strings(fat.read('Resources/UI/SilverDB.zh_TW.LE.bin'))
    en = silver_strings(fat.read('Resources/UI/SilverDB.en_GB.LE.bin'))
    # Key 0x80 is the table's own header record, not a UI string.
    return {k: {'en': en.get(k, ''), 'zh_TW': v} for k, v in zh.items() if k != '0x00000080'}


# --- nano 7 Fitness: run templates and spoken feedback ---------------------------------

# The voices the iPhone app speaks: the nano's own language list has English and
# Traditional Chinese; the firmware's only Chinese voice is Mandarin (ZHCN).
FITNESS_VOICES = [f'{kind}_{sex}_{lang}_voi' for kind in ('sports', 'attaboy')
                  for sex in ('male', 'female') for lang in ('ENUS', 'ZHCN')]


def build_fitness(fat, out):
    """Fitness/templates.json from Resources/TrainerTemplates/*.xml (goal, titles,
    voice-prompt schedule), and per voice Fitness/Voices/NAME.json (phrase -> clips,
    clip -> byte range) with NAME.m4a, the packed audio (each clip is a whole m4a)."""
    import re
    import xml.etree.ElementTree as ET
    dest = os.path.join(out, 'Fitness')
    os.makedirs(os.path.join(dest, 'Voices'), exist_ok=True)
    templates = []
    for name in fat.listdir('Resources/TrainerTemplates'):
        if not name.endswith('.xml'):
            continue
        root = ET.fromstring(fat.read(f'Resources/TrainerTemplates/{name}'))
        goal = root.find('goal')
        pick = lambda tag, lang: next((e.text or '').strip() for e in root.iter(tag) if e.get('lang') == lang)
        prompts = []
        for vt in root.iter('vpType'):
            for li in vt.iter('vpLI'):
                prompts.append({'trigger': vt.get('triggerType'), 'value': float(li.get('triggerValue')),
                                'ids': [v.get('promptID') for v in li.iter('vpID')]})
        templates.append({'id': name[:-4], 'category': root.get('category'),
                          'sortHint': int(root.get('sortHint') or 0),
                          'units': goal.get('units'), 'goal': float(goal.text),
                          'title': {'en': pick('title', 'en-US'), 'zh_TW': pick('title', 'zh-TW')},
                          'shortTitle': {'en': pick('shortTitle', 'en-US'), 'zh_TW': pick('shortTitle', 'zh-TW')},
                          'prompts': prompts})
    with open(os.path.join(dest, 'templates.json'), 'w') as f:
        json.dump(templates, f, ensure_ascii=False, indent=1, sort_keys=True)
    for voice in FITNESS_VOICES:
        lang = voice.split('_')[2]
        xml = fat.read(f'Resources/Voices/{lang}/{voice}.xml').decode('utf-8')
        root = ET.fromstring(xml)
        phrases = {}
        for ph in root.iter('Phrase'):
            # ZHCN strings are "english : 中文"; the English half is the key in both.
            key = (ph.findtext('PhraseString') or '').split(' : ')[0].strip()
            clips = [int(c.text) if c.tag == 'PathID' else -1 for c in ph.find('PhraseClips')]
            phrases.setdefault(key, clips)
        paths = {p.findtext('PathID'): [int(p.findtext('PathOffset')), int(p.findtext('PathLength'))]
                 for p in root.iter('Path')}
        with open(os.path.join(dest, 'Voices', f'{voice}.json'), 'w') as f:
            json.dump({'phrases': phrases, 'paths': paths}, f, ensure_ascii=False, indent=1, sort_keys=True)
        with open(os.path.join(dest, 'Voices', f'{voice}.m4a'), 'wb') as f:
            f.write(fat.read(f'Resources/Voices/{voice}/{voice}_packed_audio.m4a'))
    print(f'fitness: {len(templates)} templates, {len(FITNESS_VOICES)} voices')


# --- manifest --------------------------------------------------------------------------

def sha256(data):
    return hashlib.sha256(data).hexdigest()


def manifest_rows(out_dir, prefix=''):
    rows = []
    for root, _dirs, files in os.walk(out_dir):
        _dirs[:] = [d for d in _dirs if d != 'ImagesHD']   # --upscale output, not firmware
        for f in files:
            if f.startswith('.'):
                continue
            path = os.path.join(root, f)
            rel = prefix + os.path.relpath(path, out_dir)
            data = open(path, 'rb').read()
            if f.endswith('.png'):
                im = Image.open(io.BytesIO(data))
                im.load()
                size = '%dx%d' % im.size
                pixels = sha256(im.mode.encode() + b'\0' + im.tobytes())
            else:
                size = str(len(data))
                pixels = '-'
            rows.append((rel, size, sha256(data), pixels))
    return sorted(rows)


def write_manifest(rows, manifest=MANIFEST, label='iPod nano 6 firmware 1.2 (36B10147)'):
    with open(manifest, 'w') as f:
        f.write(f'# Apple assets rebuilt by extract_nano_assets.py from {label}.\n# path\tsize (WxH or bytes)\tfile SHA-256\t'
                'pixel SHA-256 (mode + raw pixels; PNG bytes vary with the Pillow version)\n')
        for r in rows:
            f.write('\t'.join(r) + '\n')


def verify(rows, manifest=MANIFEST):
    want = {}
    for line in open(manifest):
        if line.startswith('#') or not line.strip():
            continue
        rel, size, fsha, psha = line.rstrip('\n').split('\t')
        want[rel] = (size, fsha, psha)
    got = {r[0]: r[1:] for r in rows}
    missing = sorted(set(want) - set(got))
    extra = sorted(set(got) - set(want))
    diff = []
    for rel in sorted(set(want) & set(got)):
        size, fsha, psha = want[rel]
        gsize, gfsha, gpsha = got[rel]
        same = (gpsha == psha and gsize == size) if psha != '-' else gfsha == fsha
        if not same:
            diff.append(rel)
    print(f'verify: {len(want)} in manifest, {len(got)} rebuilt, '
          f'{len(missing)} missing, {len(extra)} extra, {len(diff)} different')
    for label, items in (('missing', missing), ('extra', extra), ('different', diff)):
        for rel in items[:10]:
            print(f'  {label}: {rel}')
    return not (missing or extra or diff)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    src = ap.add_mutually_exclusive_group()
    src.add_argument('--ipsw')
    src.add_argument('--ipsw-url', nargs='?', const='default')
    src.add_argument('--mse')
    src.add_argument('--fat16')
    ap.add_argument('--model', choices=sorted(MODELS), default='nano6')
    ap.add_argument('--out')
    ap.add_argument('--generated', default=os.path.join(APP, 'Resources', 'Generated'))
    ap.add_argument('--verify', action='store_true')
    ap.add_argument('--write-manifest', action='store_true')
    ap.add_argument('--upscale', action='store_true',
                    help='nano7 only: after extraction, make @4x AI-upscaled copies of the icon bitmaps '
                         'listed in nano7_hd_manifest.json (see nano_upscale.py); not part of --verify')
    ap.add_argument('--upscale-only', action='store_true',
                    help='nano7 only: just (re)do the upscale step on existing Images/, no firmware needed')
    ap.add_argument('--upscale-tool', default=os.environ.get('NANO_UPSCALE_TOOL'),
                    help='folder with waifu2x-ncnn-vulkan and models-cunet/')
    args = ap.parse_args()
    sys.stdout.reconfigure(line_buffering=True)

    model = MODELS[args.model]
    if args.upscale_only:
        if args.model != 'nano7' or not args.upscale_tool:
            die('--upscale-only needs --model nano7 and --upscale-tool')
        import nano_upscale
        nano_upscale.run(os.path.join(os.path.abspath(args.out or os.path.join(APP, 'Resources', model['out'])), 'Images'),
                         args.upscale_tool)
        return
    rsrc, source = load_rsrc(args, model)
    print(f'model: {args.model} ({model["label"]})')
    print(f'source: {source}')
    print(f'rsrc partition: {len(rsrc)} bytes, SHA-256 {sha256(rsrc)}')
    if rsrc[54:62] != b'FAT16   ':
        die('rsrc partition is not FAT16')
    fat = Fat16(rsrc)

    out = os.path.abspath(args.out or os.path.join(APP, 'Resources', model['out']))
    count, written, empty = extract_images(fat.read('Resources/UI/SilverImagesDB.LE.bin'),
                                           os.path.join(out, 'Images'), model['prefix'])
    print(f'images: {count} entries, {written} written, {empty} empty entries skipped')
    fonts = FONTS if model['fonts'] is None else model['fonts']
    sounds = SOUNDS if model['sounds'] is None else model['sounds']
    for sub, names in (('Fonts', fonts), ('Sounds', sounds)):
        if not names:
            continue
        os.makedirs(os.path.join(out, sub), exist_ok=True)
        for name in names:
            with open(os.path.join(out, sub, name), 'wb') as f:
                f.write(fat.read(f'Resources/{sub}/{name}'))
        print(f'{sub.lower()}: {len(names)} files')
    strings = build_strings(fat)
    with open(os.path.join(out, 'strings_en_zhTW.json'), 'w') as f:
        json.dump(strings, f, ensure_ascii=False, indent=2)
    print(f'strings: {len(strings)} keys')
    if args.model == 'nano7':
        build_fitness(fat, out)

    if model['icon']:
        subprocess.run([sys.executable, os.path.join(HERE, 'make_app_icon.py'),
                        os.path.join(out, 'Images'), os.path.abspath(args.generated)], check=True)
        generated = os.path.abspath(args.generated)
        rows = manifest_rows(out, 'NanoAssets/') + manifest_rows(generated, 'Generated/')
        print(f'output: {out} and {generated} ({len(rows)} files)')
    else:
        rows = manifest_rows(out, model['out'] + '/')
        print(f'output: {out} ({len(rows)} files)')
    if args.write_manifest:
        write_manifest(rows, model['manifest'], model['label'])
        print(f'manifest written: {model["manifest"]}')
    if args.verify and not verify(rows, model['manifest']):
        sys.exit(1)
    if args.upscale:
        if args.model != 'nano7' or not args.upscale_tool:
            die('--upscale needs --model nano7 and --upscale-tool')
        import nano_upscale
        nano_upscale.run(os.path.join(out, 'Images'), args.upscale_tool)


if __name__ == '__main__':
    main()
