# SPDX-License-Identifier: MIT
"""cases.py SCHEMA.txt DIR SONG.. (5) [-- CASE..] -- playlists, voice memos and counts from the nano to iOS and back, above all when both sides
have changed them, when something is cut off half-way, and when an older state comes back.  SCHEMA.txt: iOS's library, for fakeios.py; first build.sh"""
import random, time
from bench import *
a = sys.argv[1:]; only = a[a.index('--') + 1:] if '--' in a else []; a = a[:a.index('--')] if '--' in a else a
Bench.schema, Bench.root, Bench.songs_ = os.path.abspath(a[0]), os.path.abspath(a[1]), [os.path.abspath(x) for x in a[2:]]
shutil.rmtree(Bench.root, ignore_errors=True); os.makedirs(Bench.root)
P = 0x6c17054421d06ac7; N = -0x1234567890abcdef; cases = []
def case(f): cases.append(f); return f
def gym(name, n=2, **k):                # iOS has the list Gym with songs 1..n, the nano its library
    b = Bench(name); b.list(P, 'Gym', b.songs[:n], **k); b.sync(); b.nano('library', 'save', 'st'); return b, b.songs
def turn(b):                            # iOS takes it, the next library brings it back
    b.lists(); b.sync(); b.nano('load', 'st', 'library', 'save', 'st')
def shown(b):                           # the nano's playlists: its own over those of its library
    a, pid = {}, None
    for l in b.out('gen-%s/lists' % b.gen()).split('\n') + b.out('lists').split('\n'):
        w = l.split(' ')
        if w[0] == 'list': pid = int(w[1], 16); a[pid] = [' '.join(w[5:]), None]; w[2] in ('-', 'gone') and a.pop(pid)
        elif pid in a and w[0] == 'name': a[pid][0] = l[5:]
        elif pid in a and w[0] == 'songs': a[pid][1] = b.nr([(int(x, 16) + (1 << 63)) % (1 << 64) - (1 << 63) for x in w[1:]])
    return {k: tuple(v) for k, v in a.items()}
def quiet(b):                           # nothing happens any more, and both have the same
    g = b.gen(); b.lists(); b.sync(); b.same(b.gen(), g, 'another library without a change'); m = b.q('select primary_container_pid from db_info')[0][0]
    ios = {pid & U: (b.ios(pid)[0].replace('\t', ' '), [x for x in b.ios(pid)[1] if x in range(1, 6)]) for pid, in b.q('select container_pid from container where not coalesce(is_hidden,0) and not coalesce(distinguished_kind,0) and container_pid<>?', m)}
    b.same(shown(b), ios, 'the nano does not show what iOS has')

# ------------------------------------------------------------------ playlists
@case
def edits():
    b, s = gym('only the nano changes a list')
    for new in (s[:4], [s[3], s[0]], [s[0], s[1], s[0]], []):
        b.nano('load', 'st', *b.edit(P, 'Gym', new), 'look', 'save', 'st'); b.lists(); b.same(b.ios(P), ('Gym', b.nr(new))); turn(b); quiet(b)
@case
def unknown():
    b = Bench('things in the list that the nano does not know'); s = b.songs; b.q('insert into item (item_pid) values (777)')
    b.list(P, 'Gym', [s[0], 777, s[1]]); b.sync(); b.nano('library', *b.edit(P, 'Gym', [s[1], s[0], s[2]]), 'look'); b.lists(); b.same(b.ios(P), ('Gym', [2, 1, 777, 3]))
@case
def both_sides():
    for was, ios, nano, want in (([1, 2], [1, 2, 5], [1, 2, 3], [1, 2, 3, 5]), ([1, 2], [2], [1, 2, 3], [2, 3]), ([1, 2], [1, 2, 4], [2], [2, 4]), ([1, 2, 3], [3, 2, 1], [1, 3], [3, 1]),
                                 ([1, 2], [1, 2, 3], [1, 2, 3], [1, 2, 3]), ([1, 1, 2], [1, 1, 1, 2], [1, 2], [1, 2]), ([1, 2], [], [1, 2, 3], [3]), ([], [4], [5], [4, 5]), ([1, 2], [2, 1], [], []),
                                 ([1, 2], [1, 2, 4], [1, 2, 3, 5], [1, 2, 3, 5, 4]), ([1], [1, 2], [1, 2, 2], [1, 2, 2])):
        b, s = gym('both change %s: iOS %s, nano %s' % (was, ios, nano), 0); L = lambda x: [s[i - 1] for i in x]
        b.list(P, 'Gym', L(was)); b.sync(); b.nano('load', 'st', 'library', 'save', 'st'); b.list(P, 'Party', L(ios))
        b.nano('load', 'st', *b.edit(P, 'Gym', L(nano)), 'look', 'save', 'st'); b.lists(); b.same(b.ios(P), ('Party', want))
        os.unlink(b.d + '/out/lists.done'); b.lists(); b.same(b.ios(P), ('Party', want), 'a second time'); turn(b); b.same(b.ios(P), ('Party', want)); quiet(b)
@case
def deleted():
    b, s = gym('the nano deletes a list'); b.nano('load', 'st', *b.edit(P, 'Gym', s[:2], deleted=True), 'look', 'save', 'st'); b.lists(); b.same(b.ios(P), None); turn(b); quiet(b)
    b, s = gym('the nano deletes a list that iOS has changed'); b.list(P, 'Gym', s); b.nano('load', 'st', *b.edit(P, 'Gym', s[:2], deleted=True), 'look', 'save', 'st'); b.lists(); b.same(b.ios(P), ('Gym', [1, 2, 3, 4, 5])); turn(b); quiet(b)
    b, s = gym('the nano deletes a list that has another name in iOS now'); b.list(P, 'Party', s[:2]); b.nano('load', 'st', *b.edit(P, 'Gym', s[:2], deleted=True), 'look', 'save', 'st'); b.lists(); b.same(b.ios(P), ('Party', [1, 2])); turn(b); quiet(b)
    b, s = gym('a list that makes itself: deleted, not edited', smart_is_dynamic=1, smart_criteria=b'x'); b.items(P, s[:3]); b.nano('load', 'st', *b.edit(P, 'Gym', s[:1]), 'look'); b.lists(); b.same(b.ios(P), ('Gym', [1, 2, 3]))
    b.nano('load', 'st', *b.edit(P, 'Gym', [], deleted=True), 'look'); b.lists(); b.same(b.ios(P), None)
    b, s = gym('a folder stays', smart_is_folder=1); b.nano('load', 'st', *b.edit(P, 'Gym', [], deleted=True), 'look'); b.lists(); b.check(b.ios(P))
@case
def made():
    b, s = gym('a list made on the nano, edited, and deleted'); b.nano('load', 'st', *b.edit(N, 'New Playlist 1', s[:2]), 'look', 'save', 'st'); b.lists(); b.same(b.ios(N), ('New Playlist 1', [1, 2]))
    b.nano('load', 'st', *b.edit(N, 'New Playlist 1', s[:3]), 'look', 'save', 'st'); b.lists(); b.same(b.ios(N), ('New Playlist 1', [1, 2, 3]))
    b.list(N, 'Mine', s[1:4]); b.nano('load', 'st', *b.edit(N, 'New Playlist 1', [s[2], s[4]]), 'look', 'save', 'st'); b.lists(); b.same(b.ios(N), ('Mine', [3, 5, 4])); turn(b); quiet(b)
    b, s = gym('made on the nano, taken, its file deleted before the next library'); b.nano('load', 'st', *b.edit(N, 'New', s[:2]), 'look', 'save', 'st'); b.lists(); b.check(b.ios(N)); b.nano('load', 'st', 'delete', PL(N), 'look', 'save', 'st'); b.lists(); b.same(b.ios(N), None); turn(b); quiet(b)
    b, s = gym('the same, changed in iOS in between'); b.nano('load', 'st', *b.edit(N, 'New', s[:2]), 'look', 'save', 'st'); b.lists(); b.list(N, 'New', s[:4]); b.nano('load', 'st', 'delete', PL(N), 'look', 'save', 'st'); b.lists(); b.same(b.ios(N), ('New', [1, 2, 3, 4])); turn(b); quiet(b)
    b, s = gym('made and deleted before iOS has seen it'); b.nano('load', 'st', *b.edit(N, 'New', s[:2]), 'look', 'delete', PL(N), 'look', 'save', 'st'); b.lists(); b.same(b.ios(N), None)
    b, s = gym('the deletion waits while another library comes'); b.nano('load', 'st', *b.edit(N, 'New', s[:2]), 'look', 'save', 'st'); b.lists(); b.nano('load', 'st', 'delete', PL(N), 'look', 'save', 'st'); b.sync(); b.nano('load', 'st', 'library', 'save', 'st'); b.lists(); b.same(b.ios(N), None); turn(b); quiet(b)
    b, s = gym('iOS deletes a list that the nano goes on with'); b.q('delete from container where container_pid=?', P); b.nano('load', 'st', *b.edit(P, 'Gym', s[:3]), 'look', 'save', 'st'); b.lists(); b.same(b.ios(P), ('Gym', [1, 2, 3])); turn(b); quiet(b)
@case
def half():
    for cut in (0, 500, -20):
        b, s = gym('at one look the file is cut at %d' % cut); b.nano('load', 'st', *b.edit(P, 'Gym', s[:3]), *b.edit(N, 'New', s[:1]), 'look', 'save', 'st'); b.lists()
        for many in ('glance', 'look'):
            b.nano('load', 'st', *b.edit(P, 'Gym', s[:4], cut=cut), *b.edit(N, 'New', s[:1], cut=cut), many, 'save', 'st'); b.lists(); b.same((b.ios(P), b.ios(N)), (('Gym', [1, 2, 3]), ('New', [1])), many)
        b.nano('load', 'st', *b.edit(P, 'Gym', s[:4]), *b.edit(N, 'New', s[:2]), 'look', 'save', 'st'); b.lists(); b.same((b.ios(P), b.ios(N)), (('Gym', [1, 2, 3, 4]), ('New', [1, 2])))
    b, s = gym('at one look the file is not there'); b.nano('load', 'st', *b.edit(N, 'New', s[:1]), 'look', 'save', 'st'); b.lists(); b.nano('load', 'st', 'delete', PL(N), 'glance', 'save', 'st'); b.lists(); b.check(b.ios(N))
    b.nano('load', 'st', 'glance', *b.edit(N, 'New', s[:2]), 'look', 'save', 'st'); b.lists(); b.same(b.ios(N), ('New', [1, 2]))
@case
def older_version():
    b, s = gym('files of an older version, nobody knows how old'); b.nano('load', 'st', *b.edit(P, 'Gym', s[:1]), *b.edit(N, 'New', s[:2]), *b.edit(5, 'Old', [], deleted=True)); b.list(P, 'Gym', s); b.list(5, 'Old', s[:1]); b.sync()
    open(b.d + '/st', 'w').write('%-63s' % 'old'); b.nano('load', 'st', 'library', 'save', 'st'); b.lists(); b.same((b.ios(P), b.ios(N), b.ios(5)), (('Gym', [1, 2, 3, 4, 5]), ('New', [1, 2]), ('Old', [1]))); turn(b); quiet(b)
@case
def older_state():
    b, s = gym('an older state comes back'); b.nano('load', 'st', *b.edit(P, 'Gym', s[:3]), 'look', 'save', 'st'); b.lists(); subprocess.run(['cp', '-c', b.d + '/disk', b.d + '/disk1']); b.nano('load', 'st', *b.edit(P, 'Gym', s[:4]), 'look'); b.lists()
    os.rename(b.d + '/disk1', b.d + '/disk'); b.nano('load', 'st', 'look', 'save', 'st'); b.lists(); b.same(b.ios(P), ('Gym', [1, 2, 3, 4]))
    b.nano('load', 'st', *b.edit(P, 'Gym', [s[0], s[2], s[4]]), 'look', 'save', 'st'); b.lists(); b.same(b.ios(P), ('Gym', [1, 3, 5, 4]), 'edited there'); turn(b); quiet(b)
@case
def clock():
    b, s = gym('the date goes back a day'); b.nano('load', 'st', *b.edit(P, 'Gym', s[:3]), 'look', 'save', 'st'); turn(b); b.nano('load', 'st', *b.edit(P, 'Gym', s[:4]), 'look', 'save', 'st', at=-86400); b.lists(); b.same(b.ios(P), ('Gym', [1, 2, 3, 4])); turn(b); quiet(b)
    b, s = gym('the date was in the future once'); b.nano('load', 'st', *b.edit(P, 'Gym', s[:3]), 'look', 'save', 'st', at=5 * 365 * 86400); turn(b); b.nano('load', 'st', *b.edit(P, 'Gym', s[:4]), 'look', 'save', 'st', at=9000); b.lists(); b.same(b.ios(P), ('Gym', [1, 2, 3, 4])); turn(b); quiet(b)
@case
def files():
    b, s = gym('lists.done cannot be written'); b.nano('load', 'st', *b.edit(P, 'Gym', s[:3]), 'look', 'save', 'st'); os.chmod(b.d + '/out', 0o555); b.lists(); os.chmod(b.d + '/out', 0o755); b.same(b.ios(P), ('Gym', [1, 2])); b.lists(); b.same(b.ios(P), ('Gym', [1, 2, 3]))
    b.list(P, 'Gym', s[2:]); os.chmod(b.d + '/out/lists.done', 0); b.nano('load', 'st', *b.edit(P, 'Gym', s[:2]), 'look', 'save', 'st'); b.check('later' in b.lists()); b.same(b.ios(P), ('Gym', [3, 4, 5]), 'not to be read'); os.chmod(b.d + '/out/lists.done', 0o644); b.lists(); b.same(b.ios(P), ('Gym', [4, 5]))
    b, s = gym('the app ends between the library and lists.done, iOS goes on'); b.nano('load', 'st', *b.edit(P, 'Gym', s[:3]), 'look', 'save', 'st'); b.lists(DIE='1', ok=9); b.same(b.ios(P), ('Gym', [1, 2, 3])); b.list(P, 'Gym', [s[2], s[3]]); b.lists(); b.same(b.ios(P)[1][-2:], [3, 4]); turn(b); quiet(b)
    b, s = gym('it falls over the same list three times'); b.nano('load', 'st', *b.edit(P, 'Gym', s[:3]), *b.edit(N, 'New', s[:1]), 'look')
    for i in range(4):
        b.items(P, s[:2]); b.q('delete from container where container_pid=?', N); b.lists(DIE='1', ok=9) if i < 3 else None
    b.lists(); b.check(b.ios(N) or b.ios(P)[1] == [1, 2, 3]); b.check('6c17054421d06ac7' in b.out('lists.bad') or '%016x' % (N & U) in b.out('lists.bad'))
@case
def in_flight():                        # the nano goes on with a list just while the app takes it: the nano cannot know that yet
    for new, want in (([1, 2], [1, 2, 4]), ([1, 2, 5], [1, 2, 5, 4]), (None, None)):
        b, s = gym('in flight, then %s' % new); b.nano('load', 'st', *b.edit(P, 'Gym', s[:3]), *b.edit(N, 'New', s[:2]), 'look', 'save', 'st'); b.lists(); new and b.list(P, 'Gym', s[:4])
        d = b.out('lists.done'); os.unlink(b.d + '/out/lists.done'); L = [s[i - 1] for i in new or []]
        b.nano('load', 'st', *b.edit(P, 'Gym', L, deleted=not new), *(b.edit(N, 'New', L[1:]) if new else ('delete', PL(N))), 'look', 'save', 'st'); open(b.d + '/out/lists.done', 'w').write(d); b.lists()
        b.same((b.ios(P), b.ios(N)), (want and ('Gym', want), want and ('New', new[1:]))); turn(b); quiet(b)
    b, s = gym('many versions before iOS takes any')
    for i in range(12): b.nano('load', 'st', *b.edit(P, 'Gym', s[:1 + i % 5]), 'look', 'save', 'st')
    b.same(b.out('lists').count('was '), 8); b.lists(); b.same(b.ios(P), ('Gym', [1, 2])); b.nano('load', 'st', *b.edit(P, 'Gym', s[:4]), 'look', 'save', 'st'); b.same(b.out('lists').count('was '), 0); b.lists(); b.same(b.ios(P), ('Gym', [1, 2, 3, 4])); turn(b); quiet(b)
@case
def waits():                            # an edit waits, iOS changes the list, and that comes as a library before the edit is taken
    b, s = gym('an edit waits while another library comes'); b.nano('load', 'st', *b.edit(P, 'Gym', [s[0], s[2]]), 'look', 'save', 'st'); b.list(P, 'Gym', [s[1], s[0], s[3]]); b.sync(); b.nano('load', 'st', 'library', 'save', 'st')
    b.lists(); b.same(b.ios(P), ('Gym', [1, 3, 4])); b.nano('load', 'st', *b.edit(P, 'Gym', [s[2]]), 'look', 'save', 'st'); b.lists(); b.same(b.ios(P), ('Gym', [3, 4])); turn(b); quiet(b)
@case
def names():
    b = Bench('names'); s = b.songs; n = ['Rock & Roll', '<b>50% %s %n %@</b>', '"quoted" \'n\' such', '中文 🎸', 'x' * 700, ' lead and trail ', 'a\tb', '', 'gone', 'list 1 - 9', 'songs 1', 'end']
    for i, x in enumerate(n): b.list(5000 + i, x, s[:2])
    b.sync(); b.nano('library', *sum((b.edit(5000 + i, x.replace('\t', ' '), s[:3]) for i, x in enumerate(n)), []), 'look', 'save', 'st'); b.lists(); b.same([b.ios(5000 + i) for i in range(len(n))], [(x, [1, 2, 3]) for x in n])
    turn(b); quiet(b); b.nano('load', 'st', *sum((b.edit(5000 + i, x.replace('\t', ' '), [], deleted=True) for i, x in enumerate(n)), []), 'look'); b.lists(); b.same([b.ios(5000 + i) for i in range(len(n))], [None] * len(n))
    b, s = gym('a name that is cut in a letter'); b.nano('load', 'st', *b.edit(N, 'NAME', s[:2], raw=(b'NAME', '中文'.encode()[:-1])), *b.edit(P, 'Gym', s[:3]), 'look'); b.lists(); b.same((b.ios(P), b.ios(N)[1]), (('Gym', [1, 2, 3]), [1, 2]))
@case
def gone_song():
    b, s = gym('a song that iOS does not have any more'); b.q('delete from item where item_pid=?', s[4]); b.nano('load', 'st', *b.edit(P, 'Gym', [s[0], s[1], s[4], s[2]]), 'look'); b.lists(); b.same(b.ios(P), ('Gym', [1, 2, 3]))
@case
def chance():                           # both sides at random; a song belongs into the list if the last one who changed that put it in
    for seed in range(int(os.environ.get('ROUNDS', 12))):
        r = random.Random(seed); b, s = gym('chance %d' % seed, r.randrange(4)); nano = list(range(1, len(b.ios(P)[1]) + 1)); base = list(nano); name = 'Gym'
        for step in range(6):
            ios = b.ios(P)[1]; base_ios = list(ios)
            if r.random() < .6: ios = [x for x in ios if r.random() < .7] + [x for x in range(1, 6) if x not in ios and r.random() < .4]; r.random() < .3 and r.shuffle(ios)
            if r.random() < .3: name = 'Name %d' % step
            b.list(P, name, [s[i - 1] for i in ios]); mine = list(nano)
            if r.random() < .7: mine = [x for x in nano if r.random() < .7] + [x for x in range(1, 6) if x not in nano and r.random() < .4]; r.random() < .3 and r.shuffle(mine)
            if mine != nano: b.nano('load', 'st', *b.edit(P, 'Gym', [s[i - 1] for i in mine]), 'look', 'save', 'st')
            b.lists(); r.random() < .3 and (os.path.exists(b.d + '/out/lists.done') and mine != nano) and (os.unlink(b.d + '/out/lists.done'), b.lists())
            put, out = set(mine) - set(nano), set(nano) - set(mine); got = b.ios(P); b.same(got[0], name); b.same(set(got[1]), (set(ios) | put) - out, 'step %d: was %s, iOS %s, nano %s -> %s' % (step, nano, ios, mine, got[1]))
            b.same(len(got[1]), len(set(got[1])), 'twice'); ios == nano and b.same(got[1], mine)
            left = [x for x in ios if x in got[1]]; ios != nano and b.same([x for x in got[1] if x in left], left, "iOS's order")
            b.sync(); b.nano('load', 'st', 'library', 'save', 'st'); nano = b.ios(P)[1]; r.random() < .3 and quiet(b)

# ---------------------------------------------------------------- voice memos
A, B = '20261224 101500', '20261224 113000'; F = '/Recordings/' + A
def memo(name, **k): b = Bench(name); b.memo(A, 200000, **k); b.memo(B, 3000); b.sync(); b.nano('library', 'save', 'st'); open(b.d + '/m', 'wb').write(b'x' * 200000); return b
def back(b): b.sync(); b.nano('load', 'st', 'library', 'save', 'st'); g = b.gen(); b.memos(); b.sync(); b.same(b.gen(), g, 'another library without a change'); b.same(b.files('/Recordings'), sorted(k + (' ' + ['', 'Podcast', 'Interview', 'Lecture', 'Idea', 'Meeting', 'Memo', v[2]][v[1]]).rstrip() + '.m4a' for k, v in b.recs().items()))
@case
def memos_large():
    b = memo('a recording of 5 MB'); b.memo('20261225 090000', 5 << 20); b.sync(); b.nano('load', 'st', 'library', 'look', 'save', 'st'); b.memos(); b.same(len(b.recs()), 3); back(b)
@case
def memos_label():
    b = memo('a label, and an older state'); b.nano('load', 'st', 'delete', F + '.m4a', 'write', F + ' Idea.m4a', 'm', 'look', 'save', 's2'); b.memos(); b.same(b.recs()[A], (200000, 4, None)); subprocess.run(['cp', '-c', b.d + '/disk', b.d + '/disk2'])
    b.nano('delete', F + ' Idea.m4a', 'write', F + '.m4a', 'm'); b.nano('load', 'st', 'look'); b.memos(); b.same(b.recs()[A], (200000, 4, None)); os.rename(b.d + '/disk2', b.d + '/disk'); os.rename(b.d + '/s2', b.d + '/st')
    b.nano('load', 'st', 'delete', F + ' Idea.m4a', 'write', F + ' Meeting.m4a', 'm', 'look', 'save', 'st'); b.memos(); b.same(b.recs()[A], (200000, 5, None), 'again')
    b.nano('load', 'st', 'delete', F + ' Meeting.m4a', 'look', 'save', 'st'); b.memos(); b.check(A not in b.recs()); b.check(os.path.getsize(b.d + '/out/memos.old/' + A + '.m4a') == 200000); back(b)
    b = memo('a label on both sides'); b.rq('update ZRECORDING set ZLABELPRESET=2 where ZPATH like ?', '%' + A + '%'); b.nano('load', 'st', 'delete', F + '.m4a', 'write', F + ' Idea.m4a', 'm', 'look', 'save', 'st'); b.memos(); b.same(b.recs()[A], (200000, 2, None)); back(b)
    b = memo('a label with the date a day back'); b.nano('load', 'st', 'delete', F + '.m4a', 'write', F + ' Idea.m4a', 'm', 'look', 'save', 'st'); b.memos(); b.nano('load', 'st', 'delete', F + ' Idea.m4a', 'write', F + '.m4a', 'm', 'look', 'save', 'st', at=-86400); b.memos(); b.same(b.recs()[A], (200000, 0, None)); back(b)
@case
def memos_deleted():
    b = memo('saved between the two halves of a new label'); b.nano('load', 'st', 'delete', F + '.m4a', 'save', 'st'); b.nano('load', 'st', 'glance', 'save', 'st'); b.memos(); b.check(A in b.recs()); b.nano('load', 'st', 'glance', 'write', F + ' Idea.m4a', 'm', 'look', 'save', 'st'); b.memos(); b.same(b.recs()[A], (200000, 4, None)); back(b)
    for what in ('cut', 'label', 'both'):
        b = memo('deleted, in iOS changed: ' + what)
        if what != 'label': open(b.rec + '/' + A + '.m4a', 'wb').write(b'y' * 90000)
        if what != 'cut': b.rq('update ZRECORDING set ZLABELPRESET=2 where ZPATH like ?', '%' + A + '%')
        was = b.recs(); b.nano('load', 'st', 'delete', F + '.m4a', 'look', 'save', 'st'); b.memos(); b.same(b.recs(), was); back(b)
    b = memo('deleted, and iOS has deleted it as well'); b.rq('delete from ZRECORDING where ZPATH like ?', '%' + A + '%'); os.unlink(b.rec + '/' + A + '.m4a'); b.nano('load', 'st', 'delete', F + '.m4a', 'look', 'save', 'st'); b.memos(); b.same(list(b.recs()), [B]); back(b)
@case
def memos_files():
    b = memo('memos.done cannot be written, then not be read'); b.nano('load', 'st', 'delete', F + '.m4a', 'look', 'save', 'st'); os.chmod(b.d + '/out', 0o555); b.check('later' in b.memos()); os.chmod(b.d + '/out', 0o755); b.check(A in b.recs()); b.memos(); b.check(A not in b.recs())
    os.chmod(b.d + '/out/memos.done', 0); b.nano('load', 'st', 'delete', '/Recordings/' + B + '.m4a', 'look', 'save', 'st'); b.check('later' in b.memos()); b.check(B in b.recs()); os.chmod(b.d + '/out/memos.done', 0o644); b.memos(); b.same(b.recs(), {})
    d = b.d + '/out/memos.old/'; b.same(sorted(os.listdir(d)), [A + '.m4a', B + '.m4a']); b.memos('tidy'); b.same(len(os.listdir(d)), 2)
    for f, left in (('y', 3), ('z', 1)):    # the last one does not count, what is before it does
        time.sleep(1.1); open(d + f, 'wb').truncate(65 << 20); b.memos('tidy'); b.same(len(os.listdir(d)), left, f)
    b.same(os.listdir(d), ['z'])
@case
def memos_names():
    b = Bench('labels of one\'s own, and 300 recordings'); own = ['50% off %s %n', 'tab\there', 'new\nline', '  spaces  ', 'dots...', '购物清单：牛奶/鸡蛋', '🎸 riff 🎸', 'é e\u0301', 'x' * 300, '中' * 200, '🎸' * 60, '', ' ', '.', '"*/:<>?\\|', "it's", 'a\u2028b', '\ufeffbom', 'Podcast', 'Memo', 'gone 20260101 000000', 'end']
    for i, l in enumerate(own): b.memo('20260101 %06d' % (100000 + i), 2000 + i, 7, l, T0 + i)
    c = sqlite3.connect(b.rec + '/Recordings.db')
    for i in range(300): n = '%s/20260202 %02d%02d00.m4a' % (b.rec, i // 60, i % 60); open(n, 'wb').write(b'z' * 1500); c.execute('insert into ZRECORDING (ZLABELPRESET,ZDATE,ZPATH) values (?,?,?)', (i % 7, T0 + 1000 + i - 978307200, n))
    c.commit(); c.close(); was = b.recs(); b.sync(); b.nano('library', 'look', 'save', 'st'); g = b.gen(); b.memos(); b.same(b.recs(), was); b.sync(); b.same(b.gen(), g); b.same(len(b.files('/Recordings')), len(was))

# --------------------------------------------------------------------- counts
@case
def counts():
    plays = lambda b: [r[0] for r in b.q('select play_count_user from item_stats where item_pid in (%s) order by item_pid' % ','.join(map(str, b.songs)))]
    def queue(b, tail=b''): open(b.d + '/out/stats', 'wb').write(b''.join(b'1 1 %d %016x\n' % (T0 + i, s & U) for i, s in enumerate(b.songs)) + tail)
    left = lambda b: [f for f in os.listdir(b.d + '/out') if f.startswith('stats') and f != 'stats-on']
    b = Bench('the queue'); was = plays(b); queue(b, b'\xff\n'); b.stats(); b.same((plays(b), left(b)), ([x + 1 for x in was], []))
    b = Bench('the app ends after each write'); queue(b)
    for i in range(5): b.stats(DIE='1', ok=9)
    b.stats(); b.same((plays(b), left(b)), ([x + 1 for x in was], []))
    b = Bench('the queue cannot be read once'); queue(b); os.chmod(b.d + '/out/stats', 0); b.stats(); b.same((plays(b), left(b)), (was, ['stats.now'])); os.chmod(b.d + '/out/stats.now', 0o644); b.stats(); b.same((plays(b), left(b)), ([x + 1 for x in was], []))
    line = '1 1 %d %016x' % (T0, b.songs[0] & U); i = sorted(b.songs).index(b.songs[0])
    for what, l, n in ('a note of a line that is gone', line.replace(str(T0), str(T0 - 9)), 1), ('the app ended after the write', line, 0):
        b = Bench(what); queue(b); b.stats(); now = plays(b); queue(b); open(b.d + '/out/stats.try', 'w').write('1 %d %s' % (now[i] - 1, l)); b.stats(); b.same((plays(b), left(b)), ([x + (n if k == i else 1) for k, x in enumerate(now)], []))

for f in cases:
    if not only or f.__name__ in only: f(); print('ok:', f.__name__, flush=True)
