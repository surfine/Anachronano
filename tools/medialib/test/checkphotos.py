# SPDX-License-Identifier: MIT
"""checkphotos.py OUT_DIR WANT.json -- reads what pixosync made of
fakephotos.py's library with a reader of its own: photos, sizes, places in the
files, albums, small pictures (against PIL's)."""
import json, os, struct, sys, time
from PIL import Image
out, want = sys.argv[1], json.load(open(sys.argv[2])); man = open(out + '/manifest').read().split('\n')
host = {l.split('\t')[0].split(' ', 3)[3]: (l.split(' ')[0], int(l.split(' ')[1]), l.split('\t')[1]) for l in man if '\t/' in l and l.startswith(('file', 'photos'))}
assert 'drop /Photos' in man and man[-2] == 'end'
kind, size, p = host['/Photos/Photo Database']; b = open(p, 'rb').read(); assert len(b) == size
kind, small, sp = host['/Photos/Thumbs/F1005_1.ithmb']; assert os.path.getsize(sp) >= small; sm = open(sp, 'rb').read()
kind, large, lp = host['/Photos/Thumbs/F1007_1.ithmb']; assert kind == 'photos'
lst = open(lp).read().split('\n'); assert lst[0] == 'N7PHOTO1' and lst[-1] == ''; lst = lst[1:-1]
u = lambda a: struct.unpack_from('<I', b, a)[0]
assert b[:4] == b'mhfd' and u(8) == len(b) and u(20) == 3
def kids(a, n):
    for _ in range(n): yield a; a += u(a + 8)
def name(a): return b[a + 36:a + 36 + u(a + 24)].decode('utf-16le' if b[a + 28] == 2 else 'utf-8')
photos, albums, fmts = [], [], {}
for s in kids(u(4), 3):
    l = s + u(s + 4); t = b[s + 12]; n = u(l + 8); first = l + u(l + 4)
    if t == 2:
        a = first
        for _ in range(n):
            m = a + u(a + 4); nm = name(m); m += u(m + 8); ids = [u(x + 16) for x in kids(m, u(a + 16))]; albums.append((nm, ids, b[a + 30])); a += u(a + 8)
        assert a == s + u(s + 8)
    else:
        for x in kids(first, n):
            if t == 3: assert b[x:x + 4] == b'mhif'; fmts[u(x + 16)] = u(x + 20); continue
            im = {}
            for m in kids(x + u(x + 4), u(x + 12)):
                q = m + 24; top, left, bot, right = struct.unpack_from('<4H', b, q + 28); im[u(q + 16)] = (u(q + 20), right - left, bot - top, name(q + 76)); assert u(q + 24) == fmts.get(u(q + 16), u(q + 24))
            photos.append((u(x + 16), u(x + 40), im))
W = want['photos']; assert len(photos) == len(W) == len(lst), (len(photos), len(W), len(lst)); assert large == len(W) * 851968
off = time.localtime().tm_gmtoff
for i, (w, (pid, date, im), l) in enumerate(zip(W, photos, lst)):
    wh, path = l.split('\t'); o, pw, ph, nm = im[1007]
    assert path == w['file'] and [pw, ph] == [w['w'], w['h']] == list(map(int, wh.split())) and o == i * 851968 and nm == ':Thumbs:F1007_1.ithmb', (i, l, w, im)
    assert abs(date - 2082844800 - w['date'] - off) in (0, 3600)
    o, pw, ph, nm = im[1005]; assert (pw, ph) == (80, 80) and o % 12800 == 0 and o < small and nm == ':Thumbs:F1005_1.ithmb'
    px = struct.unpack_from('<6400H', sm, o); pic = Image.open(w['file']).convert('RGB')
    turn = {3: Image.ROTATE_180, 6: Image.ROTATE_270, 8: Image.ROTATE_90}.get(w['orient']); pic = pic.transpose(turn) if turn else pic
    s = min(pic.size); x0, y0 = (pic.width - s) // 2, (pic.height - s) // 2; ref = pic.crop((x0, y0, x0 + s, y0 + s)).resize((80, 80), Image.LANCZOS).tobytes()
    e = sum(abs((v >> 11) * 255 // 31 - ref[3 * k]) + abs((v >> 5 & 63) * 255 // 63 - ref[3 * k + 1]) + abs((v & 31) * 255 // 31 - ref[3 * k + 2]) for k, v in enumerate(px)) / 19200
    assert e < 9, ('small picture', i, w['file'], e)
ids = {p[0]: i for i, p in enumerate(photos)}
got = [[n, [ids[x] for x in l]] for n, l, t in albums]; assert got == [list(x) for x in want['albums']], (got, want['albums'])
assert [t for *_, t in albums] == [1] + [2] * (len(albums) - 1) and fmts == {1007: 829440, 1005: 12800}
print('ok:', len(photos), 'photos,', len(albums), 'albums')
