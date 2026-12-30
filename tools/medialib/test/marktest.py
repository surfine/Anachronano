# SPDX-License-Identifier: MIT
"""marktest.py PIXOSYNC SCHEMA.txt DIR SONG.. -- what comes into DIR/out/marks when iOS's library changes"""
import json, os, shutil, sqlite3, subprocess, sys
here = os.path.dirname(os.path.abspath(__file__)); prog, schema, d, songs = sys.argv[1], sys.argv[2], os.path.abspath(sys.argv[3]), sys.argv[4:]
shutil.rmtree(d, ignore_errors=True); os.mkdir(d); media, out = d + '/media', d + '/out'
j = json.loads(subprocess.run([sys.executable, here + '/fakeios.py', schema, media] + songs, check=True, capture_output=True, text=True).stdout)
db = media + '/iTunes_Control/iTunes/MediaLibrary.sqlitedb'
pod, = [m['pid'] for m in j['songs'] if m['kind'] == 4][:1]; song, = [m['pid'] for m in j['songs'] if m['kind'] == 1][:1]
book, = [m['pid'] for m in j['songs'] if m['kind'] == 8][:1]
def ios(*a):
    c = sqlite3.connect(db); [c.execute(s, p) for s, p in a]; c.commit(); c.close()
def run(want):
    r = subprocess.run([prog, '-m', media, '-o', out, '-f'], capture_output=True, text=True); assert not r.returncode, r.stderr
    assert want in r.stdout, r.stdout
    p = out + '/marks'; t = open(p).read().split('\n') if os.path.exists(p) else []
    gen = open(out + '/manifest').readline().split()[1]
    if t: assert t[-2:] == ['end', ''] and (t[0] == 'N7MARKS1 ' + gen or want == 'another'), t
    return {int(l[:16], 16) - (int(l[:16], 16) >> 63 << 64): l[17:] for l in t[1:-2]}, gen, os.path.getmtime(p) if t else 0
val = lambda pid, col: 'update item_stats set %s=? where item_pid=?' % col
m0, g0, _ = run('another'); assert not m0
def base(pid):      # as the nano got it with the library
    c = sqlite3.connect(out + '/gen-' + g0 + '/Dynamic.itdb')
    return c.execute('select user_rating,has_been_played,cast(bookmark_time_ms as integer) from item_stats where item_pid=?', (pid,)).fetchone()
m, g, t1 = run('same'); assert not m and g == g0
ios((val(song, 'user_rating'), (100, song)), (val(song, 'play_count_user'), (77, song)))
m, g, _ = run('same'); assert g == g0 and m == {song: '100 - - %d - -' % base(song)[0]}, m
ios((val(pod, 'bookmark_time_ms'), (123456.7, pod)), (val(pod, 'has_been_played'), (1, pod)))
m, g, t1 = run('same'); assert g == g0 and set(m) == {song, pod} and m[pod].split()[1:3] == ['1', '123456'] and m[pod].split()[3:] == list(map(str, base(pod))), m
m, g, t2 = run('same'); assert t1 == t2                     # nothing new: the file stays
ios((val(song, 'user_rating'), (base(song)[0], song)))       # as in the nano's library again: must stay in the list
m, g, _ = run('same'); assert m[song] == '%d - - %d - -' % ((base(song)[0],) * 2), m
open(out + '/told', 'w').write('%016x\n%016x 5 1\n' % (1, book & (1 << 64) - 1))      # the nano changed that one itself
m, g, _ = run('same'); assert book in m and not os.path.exists(out + '/told'), m
ios(('update item_extra set title=? where item_pid=?', ('Another title', song)))
m, g, _ = run('another'); assert g != g0
m, g1, _ = run('same'); assert g1 == g and not m, m
print('ok: marks')
