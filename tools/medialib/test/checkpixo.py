# SPDX-License-Identifier: MIT
"""checkpixo.py FAKE.json OUT_DIR -- does pixosync's result hold what the made-up library holds?"""
import json, os, sqlite3, struct, sys
j = json.load(open(sys.argv[1])); o = sys.argv[2]; man = open(o + '/manifest').read().split('\n'); g = o + '/gen-' + man[0].split()[1]
c = sqlite3.connect(g + '/Library.itdb')
for n in ('Locations', 'Dynamic', 'Extras', 'Genius'): c.execute("attach '%s/%s.itdb' as %s" % (g, n, n))
for n in ('main', 'Locations', 'Dynamic', 'Extras', 'Genius'): assert c.execute('pragma %s.integrity_check' % n).fetchone() == ('ok',)
q = lambda s, *a: c.execute(s, a).fetchall()
assert q('pragma page_size') == [(4096,)] and q('pragma Locations.page_size') == [(1024,)] and q('pragma user_version') == [(26,)]
files = {l.split('\t')[0].split(' ', 3)[3]: (int(l.split()[1]), l.split('\t')[1]) for l in man if l.startswith('file ')}
assert man[-2:] == ['end', ''] and all(os.path.getsize(h) >= s for s, h in files.values())
songs = {m['pid']: m for m in j['songs']}; assert {p for p, in q('select pid from item')} == set(songs)
for pid, m in songs.items():
    r, = q('select i.title,i.artist,i.album,a.name,ar.name,g.genre,l.location,l.file_size,f.audio_format,f.sample_rate,i.total_time_ms,i.track_number,s.play_count_user,s.user_rating,ta.name,i.composer from item i join album a on a.pid=i.album_pid join artist ar on ar.pid=i.artist_pid '
           'join genre_map g on g.id=i.genre_id join location l on l.item_pid=i.pid join avformat_info f on f.item_pid=i.pid join item_stats s on s.item_pid=i.pid join track_artist ta on ta.pid=i.track_artist_pid where i.pid=?', pid)
    k = list(songs).index(pid); assert r == (m['title'], m['artist'], m['album'], m['album'], m['aa'] or m['artist'], m['genre'], m['file'], m['size'], m['fmt'], m['rate'], m['ms'], m['track'], k, 20 * (k % 6), m['artist'], m['composer'] or None), (r, m)
    assert files['/iPod_Control/Music/' + m['file']][0] == m['size']
assert [t for t, in q('select title from item order by title_order')] == [m['title'] for m in sorted(j['songs'], key=lambda m: (j['rank'][m['title']], m['pid']))]
for n, p in j['lists'].items():
    pid, = q('select pid from container where name=?', n)[0]; assert [x for x, in q('select item_pid from item_to_container where container_pid=? order by physical_order', pid)] == [x for x in p if x in songs], n
assert [n for n, in q('select name from container where is_hidden=0 order by name_order')] == ['Empty', 'Mix A', '最愛']
assert q('select count(*) from lyrics')[0][0] == (len(songs) + 3) // 4 == q('select count(*) from item where has_lyrics')[0][0]
for pid, m in songs.items():
    k = list(songs).index(pid); K = m.get('kind', 1); r, = q('select i.media_kind,i.is_song,i.is_audio_book,i.is_podcast,i.is_itunes_u,s.bookmark_time_ms,s.has_been_played,i.remember_bookmark,a.has_songs,a.feed_url is not null,(select count(*) from podcast_info where item_pid=i.pid and feed_url<>""),(select data from Extras.chapter where item_pid=i.pid) '
        'from item i join album a on a.pid=i.album_pid join item_stats s on s.item_pid=i.pid where i.pid=?'.replace('""', "''"), pid)
    assert r == (K, int(K == 1), int(K == 8), int(K in (4, 6)), int(K == 2097152), m.get('mark', 0), int(K == 1 or k % 3 == 0), int(K not in (1, 32)), int(K == 1), int(K & 2097156 != 0), int(K & 2097156 != 0), bytes.fromhex(m['chapter']) if 'chapter' in m else None), (r, m)
assert q('select count(*) from artist a where has_songs<>(select max(is_song) from item where artist_pid=a.pid)') == [(0,)]
assert q('select count(*) from album where item_count<>(select count(*) from item where album_pid=album.pid)') == [(0,)]
for pid, m in songs.items():
    K = m.get('kind', 1); v = q('select season_number,episode_sort_id,episode_id,series_name from video_info where item_pid=?', pid)
    assert v == ([(m['season'], m['part'], m['code'], m['show'] or None)] if K & 98 else []), (v, m)
    assert q('select is_movie,is_music_video,is_tv_show from item where pid=?', pid) == [(int(K == 2), int(K == 32), int(K == 64))]
gen = {m['genius']: pid for pid, m in songs.items() if 'genius' in m}
assert {p: k for k, p in gen.items()} == dict(q('select pid,genius_id from item where genius_id<>0')) == dict(q('select item_pid,genius_id from item_stats where genius_id<>0'))
assert q('select count(*) from Genius.genius_config') == [(int(bool(gen)),)] and {k for k, in q('select genius_id from Genius.genius_metadata')} == {k for k, in q('select genius_id from Genius.genius_similarities')} == set(gen)
db = open(g + '/ArtworkDB', 'rb').read(); n, = struct.unpack_from('<i', db, 132 + 96 + 8); pics = 0
from hashlib import sha1
for i in range(n):
    b = 132 + 96 + 92 + 928 * i; assert db[b:b+4] == b'mhii'; iid, sid = struct.unpack_from('<iq', db, b + 16); assert q('select artwork_cache_id,artwork_status from item where pid=?', sid) == [(iid, 1)]
    off, = struct.unpack_from('<i', db, b + 152 + 24 + 20); assert off % 115200 == 0 and off < files['/iPod_Control/Artwork/F1010_1.ithmb'][0]
print('ok:', len(songs), 'songs,', len(j['lists']), 'playlists,', n, 'with a cover,', len(gen), 'with Genius,', sum(1 for m in songs.values() if m.get('kind', 1) & 98), 'videos')
