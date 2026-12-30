# SPDX-License-Identifier: MIT
"""memotest.py PIXOSYNC SCHEMA.txt DIR MEMO.m4a SONG.. -- voice memos: what the nano gets of iOS's, and when changes on either side need another library"""
import os, shutil, sqlite3, subprocess, sys
here = os.path.dirname(os.path.abspath(__file__)); prog, schema, d, memo, songs = sys.argv[1], sys.argv[2], os.path.abspath(sys.argv[3]), sys.argv[4], sys.argv[5:]
shutil.rmtree(d, ignore_errors=True); os.mkdir(d); media, out = d + '/media', d + '/out'; rec = media + '/Recordings'
subprocess.run([sys.executable, here + '/fakeios.py', schema, media] + songs, check=True, capture_output=True)
def run(want):
    global gen
    r = subprocess.run([prog, '-m', media, '-o', out], capture_output=True, text=True); assert not r.returncode, r.stderr
    assert want in r.stdout, (want, r.stdout)
    m = open(out + '/manifest').read().split('\n'); gen = m[0].split()[1]; m = m[:m.index('end')]; assert 'drop /Recordings' in m
    f = [l.split('\t') for l in m if ' /Recordings/' in l]
    for a, host in f: s = os.stat(host); assert a.split()[1:3] == [str(s.st_size), str(int(s.st_mtime))], a
    return sorted(a.split('/Recordings/')[1][:-4] for a, _ in f)
def ios(sql, *a): c = sqlite3.connect(rec + '/Recordings.db'); c.execute(sql, a); c.commit(); c.close()
def add(name, date, preset=0, own=None, path=None):         # as VoiceMemos.framework does
    p = '%s/%s.m4a' % (rec, name); shutil.copy(memo, p); os.utime(p, (date, date))
    ios('insert into ZRECORDING (Z_ENT,Z_OPT,ZLABELPRESET,ZDATE,ZDURATION,ZCUSTOMLABEL,ZPATH) values (1,1,?,?,7.1,?,?)', preset, date - 978307200, own, path or '/var/mobile/Media/Recordings/%s.m4a' % name if path != '' else p)
def line(n):                        # "NAME[@time it was given that name]", "-DATE TIME@when": deleted
    n, _, t = n.partition('@'); return ('gone %s\t%s\n' % (n[1:], t) if n[0] == '-' else 'memo %s.m4a\t%s\n' % (n, t or 0))
def nano(*names): open(out + '/memos', 'w').write('N7MEMOS1 %s\n' % gen + ''.join(map(line, names)) + 'end\n')      # what lies in its folder now
def took(*names): open(out + '/memos.done', 'w').write('N7MEMOS1 done\n' + ''.join(map(line, names)))                # what iOS has been told
assert run('another') == []; g = gen; assert run('nothing new') == []           # iOS never had one
os.mkdir(rec); c = sqlite3.connect(rec + '/Recordings.db')
c.execute('CREATE TABLE ZRECORDING ( Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER, ZITUNESPERSISTENTID INTEGER, ZLABELPRESET INTEGER, ZSYNCED INTEGER, ZDATE TIMESTAMP, ZDURATION FLOAT, ZCUSTOMLABEL VARCHAR, ZPATH VARCHAR )'); c.commit(); c.close()
assert run('nothing new') == [] and gen == g
A, B, C, D = '20261201 101500', '20261224 181233', '20261224 181300', '20261224 181301'; T = 1796091300
add(A, T, path=''); add(B, T + 9, 2, path=''); add(C, T + 99, 7, 'Milk/eggs: "2"\tkg?.', path=''); add(C + '-1', T + 100, 1, path=''); add('gone', T, path='/nowhere/20260101 000000.m4a')
all4 = [A, B + ' Interview', C + ' Milk eggs   2  kg', D + ' Podcast']
assert run('another') == all4 and gen != g; g = gen; assert run('nothing new') == all4
nano(*all4); run('nothing new')
nano(A + ' Idea@100', *all4[1:]); run('nothing new')                                # another label on the nano, iOS has not got it yet
ios('update ZRECORDING set ZLABELPRESET=4 where Z_PK=1'); took(A + ' Idea@100'); assert run('nothing new') == [A + ' Idea'] + all4[1:] and gen == g      # now it has
ios('update ZRECORDING set ZLABELPRESET=0 where Z_PK=1'); assert run('another') == all4 and gen != g        # taken away again in iOS
g = gen; nano(A, '-%s@200' % B, *all4[2:]); run('nothing new')                                 # one deleted on the nano
ios('delete from ZRECORDING where Z_PK=2'); os.remove('%s/%s.m4a' % (rec, B)); took('-%s@200' % B); assert run('nothing new') == all4[:1] + all4[2:] and gen == g
ios('delete from ZRECORDING where Z_PK=1'); assert run('another') == all4[2:]   # one deleted in iOS
nano(*all4[2:]); g = gen; run('nothing new'); add('20261225 090000', T + 9999, 5, path=''); assert run('another') == all4[2:] + ['20261225 090000 Meeting']
g = gen; os.truncate(rec + '/20261225 090000.m4a', 30000); run('another'); assert gen != g          # cut in iOS
g = gen; took(); nano('-20261225 090000@300', *all4[2:]); ios("update ZRECORDING set ZLABELPRESET=1 where ZPATH like '%090000.m4a'"); assert run('another')[-1] == '20261225 090000 Podcast' and gen != g   # both at once: iOS's counts
# recorded on the nano: iOS gets it (ios/memos.m), and notes in memos.own what it has got
R = '20261226 120000'; all3 = all4[2:]; ios('delete from ZRECORDING where ZPATH like ?', '%090000.m4a'); run('another'); g = gen; new = R + ' Memo@400'
def own(name): s = os.stat('%s/%s.m4a' % (rec, R)); open(out + '/memos.own', 'w').write('N7MEMOS1 own\nmemo %s.m4a\t%d %d\t/var/mobile/Media/Recordings/%s.m4a\t1\n' % (name, s.st_size, s.st_mtime, R))
nano(*all3, new); assert run('nothing new') == all3 and gen == g                # iOS does not have it yet
add(R, T + 20000, 6, path=''); own(R + ' Memo'); assert run('nothing new') == all3 + [R + ' Memo'] and gen == g         # now it does; before memos.done says so
took(new); assert run('nothing new') == all3 + [R + ' Memo'] and gen == g
nano(*all3, R + ' Idea@500'); run('nothing new'); ios('update ZRECORDING set ZLABELPRESET=4 where ZPATH like ?', '%' + R + '%'); took(R + ' Idea@500'); assert run('nothing new') == all3 + [R + ' Idea'] and gen == g
nano(*all3, R + ' Meeting@550'); run('nothing new'); assert gen == g            # and once more, iOS still has the one before
nano(*all3, '-%s@600' % R); run('nothing new'); assert gen == g                 # deleted on the nano: iOS has not done it yet
nano(*all3, R + ' Idea@500'); os.truncate('%s/%s.m4a' % (rec, R), 20000); assert run('another') == all3 + [R + ' Idea'] and gen != g    # cut in iOS: the nano gets that
g = gen; nano(*all3, R + ' Idea@0'); run('nothing new'); assert gen == g        # its library has iOS's one now, whatever memos.own says
ios('delete from ZRECORDING where ZPATH like ?', '%' + R + '%'); assert run('another') == all3; g = gen; nano(*all3); run('nothing new'); assert gen == g       # deleted in iOS
R = '20261226 130000'; nano(*all3, R + ' Memo@700'); add(R, T + 30000, 6, path=''); own(R + ' Memo'); took(R + ' Memo@700'); run('nothing new'); assert gen == g
ios('delete from ZRECORDING where ZPATH like ?', '%' + R + '%'); assert run('another') == all3 and gen != g     # the same with one that no library had: the nano's own copy goes
g = gen; nano(*all3); run('nothing new'); assert gen == g
# the workouts of iOS's Nike + iPod go the same way: one file each, in the folder of its sensor
E = media + '/iTunes_Control/Device/Trainer/Workouts/Empeds'; RUN, WALK, NEW = '2026-12-20 18;30;00', '2026-12-21 08;00;00', '2026-12-26 07;15;08'; memos = ''.join(map(line, all3))
def put(name, kind, sensor='S1', size=900):
    p = '%s/%s/latest' % (E, sensor); os.makedirs(p, exist_ok=True); t = '<?xml version="1.0"?><sportsData type="%s">' % kind; open('%s/%s.xml' % (p, name), 'w').write(t.ljust(size) + '</sportsData>'); return p
def runs(want): run(want); return sorted(l.split('\t')[0].split(' ', 3)[3] for l in open(out + '/manifest').read().split('\n') if ' /Workouts/' in l)
def has(*l): open(out + '/memos', 'w').write('N7MEMOS1 %s\n%s%send\n' % (gen, memos, ''.join(('gone %s\t%d\n' % (n[1:], t) if n[0] == '-' else 'memo %s.xml\t%d\n' % (n, t)) for n, t in l)))
put(RUN, 'emped'); put(WALK, 'pedometer'); open(E + '/S1/latest/notes.txt', 'w').write('x'); both = ['/Workouts/nikeinternal/%s.xml' % RUN, '/Workouts/pedometer/%s.xml' % WALK]
assert runs('another') == both; g = gen; has((RUN, 0), (WALK, 0)); assert runs('nothing new') == both and gen == g
has((RUN, 0), (WALK, 0), (NEW, 900)); runs('nothing new'); assert gen == g      # one of the nano's: iOS does not have it yet
p = put(NEW, 'emped', 'NANO', 700); st = os.stat('%s/%s.xml' % (p, NEW)); open(out + '/memos.own', 'w').write('N7MEMOS1 own\nmemo %s.xml\t%d %d\t%s/%s.xml\t1\t950\n' % (NEW, st.st_size, st.st_mtime, p, NEW)); all3r = sorted(both + ['/Workouts/nikeinternal/%s.xml' % NEW])
assert runs('nothing new') == all3r and gen == g; open(out + '/memos.done', 'w').write('N7MEMOS1 done\nmemo %s.xml\t900\n' % NEW); assert runs('nothing new') == all3r and gen == g     # now it has, in its own form
has(('-' + RUN, 960), (WALK, 0), (NEW, 900)); runs('nothing new'); os.remove(E + '/S1/latest/%s.xml' % RUN); open(out + '/memos.done', 'w').write('N7MEMOS1 done\nmemo %s.xml\t900\ngone %s\t960\n' % (NEW, RUN)); assert len(runs('nothing new')) == 2 and gen == g      # deleted on the nano, then in iOS
os.remove('%s/%s.xml' % (p, NEW)); assert runs('another') == both[1:] and gen != g; g = gen; has((WALK, 0)); assert runs('nothing new') == both[1:] and gen == g       # deleted in iOS
os.makedirs(E + '/S1/synched'); os.rename(E + '/S1/latest/%s.xml' % WALK, E + '/S1/synched/%s.xml' % WALK); assert runs('another') == both[1:]     # iTunes has it: iOS moves the file
g = gen; has((WALK, 0)); runs('nothing new'); assert gen == g
print('ok: memos and workouts')
