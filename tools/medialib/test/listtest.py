# SPDX-License-Identifier: MIT
"""listtest.py PIXOSYNC SCHEMA.txt DIR SONG.. -- playlists changed on either side: when does the nano need another library, and which of its files go with it"""
import hashlib, json, os, shutil, sqlite3, struct, subprocess, sys
here = os.path.dirname(os.path.abspath(__file__)); prog, schema, d, songs = sys.argv[1], sys.argv[2], os.path.abspath(sys.argv[3]), sys.argv[4:]
shutil.rmtree(d, ignore_errors=True); os.mkdir(d); media, out = d + '/media', d + '/out'
j = json.loads(subprocess.run([sys.executable, here + '/fakeios.py', schema, media] + songs, check=True, capture_output=True, text=True).stdout)
db = media + '/iTunes_Control/iTunes/MediaLibrary.sqlitedb'; A, B, C = [m['pid'] for m in j['songs'] if m['kind'] == 1][:3]
U = (1 << 64) - 1; mine = 0x6c17054421d06ac7; mix, = [p for p, n in sqlite3.connect(db).execute('select container_pid,name from container') if n == 'Mix A']
def ios(*a):
    c = sqlite3.connect(db); [c.execute(s, p) for s, p in a]; c.commit(); c.close()
def has(pid, name, items):              # what the app does with a list of the nano, or a finger in iOS
    ios(('replace into container (container_pid,name,name_order,is_saveable) values (?,?,9,1)', (pid, name)),
        ('replace into container_items (container_pid,item_pid_data) values (?,?)', (pid, struct.pack('<%dq' % len(items), *items))))
def gone(pid): ios(*[('delete from %s where container_pid=?' % t, (pid,)) for t in ('container', 'container_items')])
def sha(name, items): return hashlib.sha1(name.encode() + b'\0' + struct.pack('<%dq' % len(items), *items)).hexdigest()
def nano(*own):                         # the files the nano has: pid, name or None, songs, time
    with open(out + '/lists', 'w') as f:
        f.write('N7LISTS1 %s\n' % gen)
        for pid, name, items, t in own:
            f.write('list %016x %s %d %016x %s\nsongs%s\n' % (pid & U, sha(name, items) if name else '-', t, 0, name or 'x', ''.join(' %016x' % (i & U) for i in items)))
        f.write('end\n')
def took(*done):                        # what iOS has of them
    with open(out + '/lists.done', 'w') as f:
        f.write('N7LISTS1 done\n' + ''.join('list %016x %s %d\n' % (pid & U, sha(name, items) if name else '-', t) for pid, name, items, t in done))
def run(want):
    global gen
    r = subprocess.run([prog, '-m', media, '-o', out, '-f'], capture_output=True, text=True); assert not r.returncode, r.stderr
    assert want in r.stdout, (want, r.stdout)
    m = open(out + '/manifest').read().split('\n'); gen = m[0].split()[1]; return m[m.index('end') + 1:-1]
drop = lambda pid, t: 'list %d /iPod_Control/iTunes/Playlist_%X.plist' % (t, pid & U)
run('another'); g0 = gen; nano(); assert run('same') == []
nano((mine, 'New Playlist 1', [A, B], 100)); run('same')                                # made on the nano, iOS has not got it yet
has(mine, 'New Playlist 1', [A, B]); took((mine, 'New Playlist 1', [A, B], 100)); run('same'); assert gen == g0
has(mine, 'From iOS', [A, B, C]); assert run('another') == [drop(mine, 100)] and gen != g0      # changed in iOS: the file has to go
g1 = gen; nano(); run('same')
nano((mix, 'Mix A', [B], 200)); run('same'); assert gen == g1                           # changed on the nano, not taken yet: stays
ios(('update item_extra set title=? where item_pid=?', ('Another title', A))); assert run('another') == [drop(mine, 100)]     # that one is of no use any more, but does no harm; not Mix A: iOS has not got it
g2 = gen; nano((mix, 'Mix A', [B], 200)); has(mix, 'Mix A', [B]); took((mine, 'New Playlist 1', [A, B], 100), (mix, 'Mix A', [B], 200)); run('same'); assert gen == g2
nano((mix, 'Mix A', [B], 200), (mine, None, [], 300)); gone(mine); took((mix, 'Mix A', [B], 200), (mine, None, [], 300)); run('same'); assert gen == g2    # deleted on the nano, then in iOS
nano((mix, 'Mix A', [B, C], 400), (mine, None, [], 300)); run('same'); assert gen == g2  # once more on the nano
has(mix, 'Mix A', [C]); assert sorted(run('another')) == sorted([drop(mine, 300), drop(mix, 200)])      # both at once: only files up to 200 go, the one of 400 stays until iOS has it
g3 = gen; nano((mix, 'Mix A', [B, C], 400)); has(mix, 'Mix A', [B, C]); took((mix, 'Mix A', [B, C], 400)); run('same'); assert gen == g3   # ... which is now
g3 = gen; gone(mix); assert run('another') == [drop(mix, 400)] and gen != g3             # deleted in iOS
print('ok: lists')
