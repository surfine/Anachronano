# SPDX-License-Identifier: MIT
"""fakeios.py SCHEMA.txt MEDIA_DIR SONG.. -- a made-up iOS 5 media library with
the tables of a real one (SCHEMA.txt: 'table NAME CREATE ...' lines) around
real song files.  What it holds is printed as JSON, for checkpixo.py.
KIND=FILE instead of SONG: 4 a podcast, 8 an audiobook, 2097152 iTunes U; videos: 2 a film,
32 a music video, 64 a part of a TV show, 6 a podcast.
GENIUS=1 in the environment: as if iTunes had worked out Genius for the songs."""
import hashlib, json, os, shutil, sqlite3, struct, subprocess, sys
schema, media, songs = sys.argv[1], sys.argv[2], sys.argv[3:]
shutil.rmtree(media, ignore_errors=True)
it = media + '/iTunes_Control/iTunes'; os.makedirs(it + '/Artwork')
d = sqlite3.connect(it + '/MediaLibrary.sqlitedb'); d.execute('pragma journal_mode=wal')
cols = {}
for l in open(schema):
    if l.startswith('table ') and 'VIRTUAL' not in l and 'sqlite_stat1' not in l:
        d.execute(l.split(' ', 2)[2]); n = l.split()[1]; cols[n] = [r[1] for r in d.execute('pragma table_info("%s")' % n)]
def h(*a): return struct.unpack('<q', hashlib.sha1(repr(a).encode()).digest()[:8])[0]
def ins(t, **k): d.execute('insert or ignore into "%s" (%s) values (%s)' % (t, ','.join(k), ','.join('?' * len(k))), list(k.values()))
names = {}
def order(s): names.setdefault(s, 0); return s
def chapters(a):    # as iTunes writes them (libgpod: itdb_chapterdata_build_chapter_blob)
    o = b''
    for ms, name in a:
        n = name.encode('utf-16-be'); n = struct.pack('>I4s3IH', 22 + len(n), b'name', 1, 0, 0, len(n) // 2) + n
        o += struct.pack('>I4s3I', 20 + len(n), b'chap', ms, 1, 0) + n
    o += struct.pack('>I4s5I', 28, b'hedr', 1, 0, 0, 0, 1)
    return bytes(12) + struct.pack('>I4s3I', 20 + len(o), b'sean', 1, len(a) + 1, 0) + o
meta = []
for i, s in enumerate(songs):
    kind, s = (int(s.split('=', 1)[0]), s.split('=', 1)[1]) if s.split('=', 1)[0].isdigit() else (1, s)
    j = json.loads(subprocess.check_output(['ffprobe', '-v', 'error', '-show_format', '-show_streams', '-of', 'json', s]))
    a = next((x for x in j['streams'] if x['codec_type'] == 'audio'), {'sample_rate': 0, 'codec_name': ''}); t = {k.lower(): v for k, v in j['format'].get('tags', {}).items()}
    pid = h('item', s); f = 'F%02d' % (i % 12); loc = ''.join(chr(65 + (abs(pid) >> 5 * k) % 26) for k in range(4)) + os.path.splitext(s)[1]
    os.makedirs('%s/iTunes_Control/Music/%s' % (media, f), exist_ok=True); shutil.copy(s, '%s/iTunes_Control/Music/%s/%s' % (media, f, loc))
    meta.append(dict(pid=pid, file=f + '/' + loc, title=t.get('title', os.path.basename(s)), artist=t.get('artist', ''), album=t.get('album', ''), aa=t.get('album_artist', ''),
        genre=t.get('genre', 'Pop'), composer=t.get('composer', ''), track=int(t.get('track', str(i + 1)).split('/')[0]), ms=int(float(j['format']['duration']) * 1000), rate=int(a['sample_rate']),
        fmt={'aac': 502, 'alac': 601, 'mp3': 301, '': 0}[a['codec_name']], comp=int(t.get('compilation', '0')), size=os.path.getsize(s), kind=kind, mark=(61000 + 1000 * i) * (i % 2) if kind not in (1, 32) else 0,
        show=t.get('show', ''), season=int(t.get('season_number', '0')), part=int(t.get('episode_sort', '0')), code=t.get('episode_id', '')))
rank = {n: (k + 1) * (1 << 40) for k, n in enumerate(sorted({m[k] for m in meta for k in ('title', 'artist', 'album', 'aa', 'genre', 'composer', 'show')}, key=lambda x: (x == '', x)))}
for i, m in enumerate(meta):
    f = m['file'].split('/')[0]; al = h('album', m['album'], m['aa'] or m['artist'])
    ins('base_location', base_location_id=h('base', f), path='iTunes_Control/Music/' + f)
    ins('item_artist', item_artist_pid=h('artist', m['artist']), item_artist=m['artist'], series_name=m['show'])
    ins('album_artist', album_artist_pid=h('aa', m['aa']), album_artist=m['aa'])
    pod = m['kind'] & 2097156; feed = 'http://feeds.example/%d.xml' % (abs(al) % 1000) if pod else None
    ins('album', album_pid=al, album=m['album'], album_artist_pid=h('aa', m['aa']), representative_item_pid=m['pid'], feed_url=feed)
    ins('genre', genre_id=h('genre', m['genre']), genre=m['genre']); ins('composer', composer_pid=h('comp', m['composer']), composer=m['composer'])
    ins('item', item_pid=m['pid'], media_type=8 if m['kind'] == 1 else 1024, series_name_order=rank[m['show']], episode_sort_id=m['part'], title_order=rank[m['title']], item_artist_pid=h('artist', m['artist']), item_artist_order=rank[m['artist']], album_pid=al, album_order=rank[m['album']],
        album_artist_pid=h('aa', m['aa']), album_artist_order=rank[m['aa']], composer_pid=h('comp', m['composer']), composer_order=rank[m['composer']], genre_id=h('genre', m['genre']), genre_order=rank[m['genre']],
        disc_number=1, track_number=m['track'], location_kind_id=7, base_location_id=h('base', f))
    m['art'] = 100 + abs(al) % 100000 if i % 3 else 0
    ins('item_extra', item_pid=m['pid'], season_number=m['season'], episode_id=m['code'], title=m['title'], location=m['file'].split('/')[1], file_size=m['size'], media_kind=m['kind'], total_time_ms=m['ms'], sample_rate=m['rate'], audio_format=m['fmt'], bit_rate=256,
        duration=m['ms'] * m['rate'] // 1000, is_compilation=m['comp'], year=2020, date_created=761945625, date_modified=761945625, artwork_cache_id=m['art'], remember_bookmark=int(m['kind'] not in (1, 32)), exclude_from_shuffle=int(m['kind'] != 1),
        is_podcast=int(m['kind'] in (4, 6)), is_itunes_u=int(m['kind'] == 2097152), feed_url=feed, external_guid='guid-%d' % i if pod else None, date_released=761945625 - 86400 * (100 - m['track']) if pod or m['kind'] == 64 else 0,
        description='About %s' % m['title'] if pod else None)
    ins('item_stats', item_pid=m['pid'], play_count_user=i, user_rating=20 * (i % 6), has_been_played=int(m['kind'] == 1 or i % 3 == 0), bookmark_time_ms=m['mark'])
    if m['kind'] == 8 and i % 2 == 0: c = chapters([(0, 'The Beginning'), (200000, '第二章：中間'), (400000, 'The End')]); m['chapter'] = c.hex(); ins('chapter', item_pid=m['pid'], chapter_data=c)
    if i % 4 == 0: ins('lyrics', item_pid=m['pid'], checksum=1, lyrics='line one\n第二行 %d' % i)
ins('item', item_pid=5, media_type=8, base_location_id=h('base', 'F00')); ins('item_extra', item_pid=5, title='gone', location='NONE.m4a', media_kind=1)
ins('location_kind', location_kind_id=7, kind='AAC audio file')
# covers: a picture of its own for each album, in iOS's three sizes
for c in {m['art']: m for m in meta if m['art']}:
    hs = '%x' % (h('art', c) & (1 << 60) - 1); os.makedirs('%s/Artwork/%s' % (it, hs[-2:]), exist_ok=True)
    for fid, px in ((17826064, 110), (24510838, 176), (268500717, 640)):
        p = '%s/Artwork/%s/%s_%d.jpg' % (it, hs[-2:], hs, fid)
        subprocess.check_call(['ffmpeg', '-v', 'error', '-y', '-f', 'lavfi', '-i', 'testsrc2=s=%dx%d,hue=h=%d' % (px, px if c % 2 else px // 2, c % 360), '-frames:v', '1', p])
        ins('artwork_info', cache_id=str(c), format_id=fid, length=os.path.getsize(p))
if os.environ.get('GENIUS'):    # all songs but the last go together; a song's four numbers: kind, artist, album, itself
    own = [m for m in meta if m['kind'] == 1][:-1]; num = lambda *a: abs(h(*a)) % (1 << 40)
    for k, m in enumerate(own): m['genius'] = 3000 + k; d.execute('update item_extra set genius_id=? where item_pid=?', (m['genius'], m['pid']))
    rule = struct.pack('<4IQIQ', 1, 2, 0, 1, 7, 1, 7)     # one rule: a song of kind 7 goes with those of kind 7
    ins('genius_config', id=0, version=2, default_num_results=8, min_num_results=3, data=rule + struct.pack('<3I', 0, 10, 20))
    for m in own:
        ins('genius_metadata', genius_id=m['genius'], version=2, data=struct.pack('<4Q', 7, num(m['artist']), num(m['album']), m['genius']))
        like = [o['genius'] for o in own if o is not m]; ins('genius_similarities', genius_id=m['genius'], data=struct.pack('<3I', 0, 8 * len(like), len(like)) + struct.pack('<%dQ' % len(like), *like))
ins('db_info', db_pid=1, primary_container_pid=77); ins('container', container_pid=77, name='測試 iPod', is_hidden=1)
lists = {'最愛': [m['pid'] for m in meta[::-1]], 'Mix A': [meta[2]['pid'], 5, meta[0]['pid'], meta[2]['pid']], 'Empty': []}
for k, (n, p) in enumerate(lists.items()):
    ins('container', container_pid=1000 + k, name=n, name_order=(3 - k) * 1000, parent_pid=0); ins('container_items', container_pid=1000 + k, item_pid_data=struct.pack('<%dq' % len(p), *p))
d.commit(); print(json.dumps(dict(songs=meta, lists=lists, rank=rank), ensure_ascii=False), flush=True); os._exit(0)   # leaves the log beside it
