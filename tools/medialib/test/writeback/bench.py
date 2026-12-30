# SPDX-License-Identifier: MIT
"""bench.py -- a nano's data disk, iOS's two databases and DIR in one folder, and the programs of build.sh that work on them"""
import os, shutil, sqlite3, struct, subprocess, sys
sys.dont_write_bytecode = True
here = os.path.dirname(os.path.abspath(__file__)); repo = os.path.abspath(here + '/../../../..'); prog = repo + '/build/medialib/'
sys.path[:0] = [repo + '/tools/coldboot', repo + '/src/coldboot-machine-20261201']
U = (1 << 64) - 1; T0 = 1798000000
PL = lambda pid: '/iPod_Control/iTunes/Playlist_%X.plist' % (pid & U)

class Bench:
    root = schema = songs_ = None
    def __init__(s, name):
        s.name, s.log, s.d, s.t = name, [], s.root + '/' + ''.join(c if c.isalnum() else '-' for c in name)[:40], T0
        shutil.rmtree(s.d, ignore_errors=True); os.makedirs(s.d); disk, media = s.root + '/base.disk', s.root + '/base.media'
        if not os.path.exists(disk):
            import nandgen4 as g
            n = 60000; vol = g.fat32_volume(n, None); f = open(disk, 'wb'); f.truncate((n + 64) * 4096)
            m = bytearray(512); m[446:462] = struct.pack('<8BII', 0, 0, 0, 0, 0x0b, 0, 0, 0, 64, n); m[510:] = b'\x55\xaa'; f.write(m)
            for k, b in vol.items(): f.seek((64 + k) * 4096); f.write(b)
            f.close()
        if not os.path.exists(media): subprocess.run([sys.executable, '-B', here + '/../fakeios.py', s.schema, media] + s.songs_, check=True, capture_output=True)
        subprocess.run(['cp', '-c', disk, s.d + '/disk'], check=True); subprocess.run(['cp', '-cR', media, s.d + '/media'], check=True); os.mkdir(s.d + '/out'); open(s.d + '/out/stats-on', 'w').close()   # iOS's library may be written
        s.rec = s.d + '/media/Recordings'; os.mkdir(s.rec); s.dbf = s.d + '/media/iTunes_Control/iTunes/MediaLibrary.sqlitedb'
        s.rq('create table ZRECORDING (Z_PK integer primary key,Z_ENT integer,Z_OPT integer,ZITUNESPERSISTENTID integer,ZLABELPRESET integer,ZSYNCED integer,ZDATE timestamp,ZDURATION float,ZCUSTOMLABEL varchar,ZPATH varchar)')
        s.songs = [r[0] for r in s.q('select item_pid from item_extra where media_kind=1 and title like "Song%" order by title')]
    def _sql(s, f, sql, a): c = sqlite3.connect(f); r = c.execute(sql, a).fetchall(); c.commit(); c.close(); return r
    def q(s, sql, *a): return s._sql(s.dbf, sql, a)
    def rq(s, sql, *a): return s._sql(s.rec + '/Recordings.db', sql, a)
    def run(s, what, *a, ok=0, **env):
        r = subprocess.run(a, cwd=s.d, capture_output=True, text=True, env=dict(os.environ, **env)); s.log += [' ' + what] + ['  ' + l.strip() for l in (r.stdout + r.stderr).split('\n') if l.strip()]
        s.check(r.returncode == ok, 'exit %d' % r.returncode); return r.stdout
    def check(s, ok, *what):
        if not ok: print('FAILED: %s\n%s\n' % (s.name, '\n'.join(s.log)), *what); sys.exit(1)
    def same(s, a, b, what=''): s.check(a == b, what, '\n is     ', a, '\n not    ', b)
    # the three programs
    def sync(s): return s.run('pixosync', prog + 'pixosync-mac', '-m', 'media', '-o', 'out', '-f')
    def nano(s, *a, at=None):
        if at is not None: s.t = T0 + at
        s.t += 1; return s.run('nano: ' + ' '.join(a), prog + 'writeback/nano.run', 'disk', 'out', 'now', str(s.t), *a)
    def lists(s, **k): return s.run('app: lists', prog + 'writeback/ios.run', 'lists', **k)
    def stats(s, **k): return s.run('app: stats', prog + 'writeback/ios.run', 'stats', **k)
    def memos(s, *a): return s.run('app: memos', prog + 'writeback/memos.run', *a)
    # what there is
    def out(s, f): p = s.d + '/out/' + f; return open(p).read() if os.path.exists(p) else ''
    def gen(s): return s.out('manifest').split('\n')[0][9:]
    def list(s, pid, name, items, **k):
        s.q('replace into container (container_pid,name,name_order,is_saveable) values (?,?,9,1)', pid, name); s.items(pid, items)
        for c, v in k.items(): s.q('update container set %s=? where container_pid=?' % c, v, pid)
        s.log.append(' iOS: "%s" has %s' % (name, s.nr(items)))
    def items(s, pid, items): s.q('replace into container_items (container_pid,item_pid_data) values (?,?)', pid, struct.pack('<%dq' % len(items), *items))
    def nr(s, items): return [s.songs.index(x) + 1 if x in s.songs else x if x > 5 else 'pid %d' % x for x in items]
    def ios(s, pid):                    # name and songs, 1.. ; None: there is no such list
        n = s.q('select name from container where container_pid=?', pid); i = s.q('select item_pid_data from container_items where container_pid=?', pid)
        return n and (n[0][0], s.nr(struct.unpack('<%dq' % (len(i[0][0]) // 8), i[0][0]) if i and i[0][0] else ())) or None
    def plist(s, pid, name, items, deleted=False, cut=None, raw=None):      # as the nano's OS writes it
        esc = name.replace('&', '&amp;').replace('<', '&lt;').replace('>', '&gt;')
        t = '<?xml version="1.0" encoding="UTF-8"?>\n<!DOCTYPE plist PUBLIC "-//Apple Computer//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n<plist version="1.0">\n<dict>\n\t<key>name</key>\n\t<string>%s</string>\n' % esc
        t += '\t<key>playlistDeleted</key>\n\t<%s/>\n\t<key>playlistPersistentID</key>\n\t<integer>%d</integer>\n\t<key>trackPersistentIDs</key>\n\t<array>\n%s\t</array>\n</dict>\n</plist>\n' % ('true' if deleted else 'false', pid & U, ''.join('\t\t<integer>%d</integer>\n' % (i & U) for i in items))
        b = t.encode()[:cut]; b = b.replace(*raw) if raw else b; f = 'p%d' % len(os.listdir(s.d)); open(s.d + '/' + f, 'wb').write(b); return f
    def edit(s, pid, name, items, **k): return ['write', PL(pid), s.plist(pid, name, items, **k)]
    def files(s, folder='/iPod_Control/iTunes'):                            # the names in a folder of the nano's disk
        r = subprocess.run([prog + 'writeback/nano.run', 'disk', 'out', 'ls', folder], cwd=s.d, capture_output=True, text=True); return sorted(r.stdout.split('\n')[:-1])
    def memo(s, key, size=2000, label=0, own=None, date=T0):
        p = '%s/%s.m4a' % (s.rec, key); open(p, 'wb').write(os.urandom(1000) + bytes(size - 1000)); os.utime(p, (date, date))
        s.rq('insert into ZRECORDING (Z_ENT,Z_OPT,ZLABELPRESET,ZCUSTOMLABEL,ZDATE,ZDURATION,ZPATH) values (1,1,?,?,?,7.1,?)', label, own, date - 978307200, p)
    def recs(s): return {os.path.basename(p)[:-4]: (os.path.exists(p) and os.path.getsize(p), k, own) for p, k, own in s.rq('select ZPATH,ZLABELPRESET,ZCUSTOMLABEL from ZRECORDING')}
