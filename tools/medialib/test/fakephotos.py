# SPDX-License-Identifier: MIT
"""fakephotos.py MEDIA_DIR -- a made-up iOS 5 photo library: pictures of many
kinds and PhotoData/Photos.sqlite with the columns pixosync reads.  Prints what
the nano must get as JSON, for checkphotos.py."""
import json, os, random, shutil, sqlite3, sys
from PIL import Image, ImageDraw
media = sys.argv[1]; random.seed(5)
for d in ('DCIM/100APPLE', 'PhotoData/Sync/100SYNCD', 'PhotoStreamsData/1'):
    shutil.rmtree(f'{media}/{d}', ignore_errors=True); os.makedirs(f'{media}/{d}')
db = f'{media}/PhotoData/Photos.sqlite'
for e in ('', '-wal', '-shm'):
    if os.path.exists(db + e): os.unlink(db + e)
d = sqlite3.connect(db); d.execute('pragma journal_mode=wal')
d.executescript('''create table ZGENERICASSET (Z_PK integer primary key, ZCOMPLETE integer, ZHEIGHT integer, ZKIND integer,
 ZORIENTATION integer, ZWIDTH integer, ZDATECREATED timestamp, ZSORTTOKEN float, ZDIRECTORY varchar, ZFILENAME varchar);
create table ZGENERICALBUM (Z_PK integer primary key, Z_ENT integer, ZKIND integer, ZTITLE varchar);
create table Z_6ASSETS (Z_6ALBUMS integer, Z_11ASSETS integer, Z_FOK_11ASSETS integer, primary key (Z_6ALBUMS, Z_11ASSETS));''')
want = []; pk = 0
def picture(w, h, k):
    im = Image.new('RGB', (w, h)); p = ImageDraw.Draw(im)
    for i in range(12): p.rectangle((0, i * h // 12, w, (i + 1) * h // 12), fill=((k * 53 + i * 9) % 256, (k * 97 + i * 17) % 256, 255 - i * 20))
    p.rectangle((0, 0, w // 4, h // 4), fill='red'); p.rectangle((w * 3 // 4, h * 3 // 4, w, h), fill='yellow'); return im
def add(name, im, dir='DCIM/100APPLE', orient=1, kind=0, complete=1, good=True, **save):
    global pk; pk += 1; f = f'{media}/{dir}/{name}'
    if isinstance(im, bytes): open(f, 'wb').write(im); w = h = 100
    elif im: 
        ex = Image.Exif(); ex[0x112] = orient; im.save(f, exif=ex, **save); w, h = im.size
        os.utime(f, (1.7e9 + pk, 1.7e9 + pk))
    else: w = h = 100
    if orient >= 5: w, h = h, w
    t = 700000000.25 + pk * 1000
    d.execute('insert into ZGENERICASSET values (?,?,?,?,?,?,?,?,?,?)', (pk, complete, h, kind, orient, w, t, t, dir, name))
    if good:
        k = min(480 / w, 864 / h); want.append(dict(pk=pk, file=f, w=int(w * k + .5), h=int(h * k + .5), orient=orient, date=int(t) + 978307200))
    return pk
add('IMG_0001.PNG', picture(640, 960, 1)); add('IMG_0002.JPG', picture(960, 720, 2), quality=90)
for o in (3, 6, 8): add('IMG_%04d.JPG' % (o + 10), picture(960, 720, o), orient=o, quality=90)
add('IMG_0030.JPG', picture(3000, 400, 30), quality=80); add('IMG_0031.JPG', picture(200, 3000, 31), quality=80)
add('IMG_0032.PNG', picture(10, 14, 32)); add('IMG_0033.JPG', picture(2592, 1936, 33), quality=80)
add('BAD1.JPG', bytes(random.randrange(256) for _ in range(5000)), good=False); add('BAD2.PNG', b'\x89PNG\r\n\x1a\n' + bytes(300), good=False)
add('EMPTY.JPG', b'', good=False); add('GONE.JPG', None, good=False)
add('MOV_1.MOV', b'xxxx' * 100, kind=1, good=False); add('HALF.JPG', picture(640, 960, 40), complete=0, good=False)
add('STREAM.JPG', picture(640, 960, 41), dir='PhotoStreamsData/1', good=False)
s = [add('SYNC%d.JPG' % i, picture(640 + 100 * i, 800, 50 + i), dir='PhotoData/Sync/100SYNCD', quality=85) for i in range(4)]
albums = [(1, 1000, None, [1, 2]), (2, 2, 'Trip 假期 🏝', [2, 10, 4, 1]), (3, 1552, 'From Mac', s[::-1]), (4, 2, 'Empty', []), (5, 3571, 'progress', [1]), (6, 2, 'Only bad', [10, 11])]
for a, kind, title, ph in albums:
    d.execute('insert into ZGENERICALBUM values (?,6,?,?)', (a, kind, title))
    for i, x in enumerate(ph): d.execute('insert into Z_6ASSETS values (?,?,?)', (a, x, i))
d.commit()
at = {w['pk']: i for i, w in enumerate(want)}
al = [('Photo Library', list(range(len(want)))), ('Camera Roll', [i for i, w in enumerate(want) if 'DCIM' in w['file']])]
al += [(t, [at[x] for x in ph if x in at]) for a, kind, t, ph in albums if t and kind != 3571 and any(x in at for x in ph)]
print(json.dumps(dict(photos=want, albums=al), ensure_ascii=False), flush=True); os._exit(0)     # leaves the log beside it
