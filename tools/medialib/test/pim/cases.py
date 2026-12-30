# SPDX-License-Identifier: MIT
"""cases.py DIR [CASE..] -- contacts, calendar, reminders and notes: what is done on the nano goes to iOS and back.
The nano's side is the real nano7_share.c (nano.run), the helper is the real pim.m with a property list in place of
iOS's databases (ios.run); build.sh makes both.  The nano's four apps are here, as they read and write their files.
JOBS: so many processes at a time (5); a long case comes in parts.  SEEDS: how many for the ones with random changes."""
import os, plistlib, random, re, shutil, subprocess, sys, time
R = os.path.abspath(os.path.join(os.path.dirname(__file__), '../../../../build/medialib/pim'))
ROOT = os.path.abspath(sys.argv[1]); only = sys.argv[2:]; PART = os.environ.get('PART', '0/1'); SEEDS = int(os.environ.get('SEEDS', 40))
if 'PART' in os.environ: shutil.rmtree(ROOT, ignore_errors=True); os.makedirs(ROOT)
cases, bad, checks = [], 0, 0
def case(f, parts=1): cases.append(f); f.parts = parts; return f
def parts(n): return lambda f: case(f, n)
def part(n): k, of = map(int, PART.split('/')); return range(k, n, of)
CON, CAL, REM = 'Contacts/items.txt', 'Calendar/events.txt', 'Reminders/items.txt'

class B:
    def __init__(s, name):
        s.name, s.d = name, '%s/%d' % (ROOT, len(os.listdir(ROOT))); os.makedirs(s.d)
        s.i = dict(contacts=[], events=[], lists=[dict(id='L0', title='Reminders', items=[])], notes=[], next=0); s.store()
    def store(s): plistlib.dump(s.i, open(s.d + '/ios.plist', 'wb'))
    def read(s): s.i = plistlib.load(open(s.d + '/ios.plist', 'rb')); return s.i
    def sync(s, kinds=15, all=1, want='0', **env):
        r = subprocess.run([R + '/ios.run', s.d, str(kinds), str(all)], capture_output=True, text=True, env={**os.environ, **env})
        if r.stderr: print(r.stderr[-3000:]); raise SystemExit(1)
        if want is not None: s.same(r.stdout.strip(), want, 'the helper')
        s.read(); return r.returncode
    def nano(s, *a, err=0):
        r = subprocess.run([R + '/nano.run', s.d, *a], capture_output=True)
        if r.stderr and not err: print(r.stderr.decode()[-3000:]); raise SystemExit(1)
        return r.stdout.decode()
    def cat(s, p): return s.nano('cat', p)[:-1]
    def lines(s, p): return s.cat(p).split('\n')[:-1]
    def f(s, k): return [x['f'] for x in s.i[k]]
    def items(s, n=0): return [x['f'] for x in s.i['lists'][n]['items']]
    def same(s, a, b, what=''):
        global bad, checks; checks += 1
        if a != b:
            bad += 1; x, y = repr(a), repr(b); i = next((i for i in range(min(len(x), len(y))) if x[i] != y[i]), min(len(x), len(y))); i = max(0, i - 60) if len(x + y) > 600 else 0
            print('  WRONG  %s%s\n     is   %s\n     want %s' % (s.name, what and ': ' + what, *('...'[:3 * (i > 0)] + z[i:i + 300] + '...'[:3 * (len(z) > i + 300)] for z in (x, y))))
    def left(s): return sorted(os.listdir(s.d + '/Data.edits')) if os.path.isdir(s.d + '/Data.edits') else []
    def old(s): return len(os.listdir(s.d + '/Data.old')) if os.path.isdir(s.d + '/Data.old') else 0
    def quiet(s, what=''):              # nothing is left, and another round changes nothing
        s.same(s.left(), [], 'changes left ' + what); a = s.i; s.sync(); s.same(s.i, a, 'another round ' + what)

# ---- the nano's apps: load() and save() of contacts.c, calendar.c, reminders.c
def contacts(t):
    b, a, i, n = t.encode(), [], 0, len(t.encode()); assert n < 64 * (96 * 5 + 16)
    while i < n and len(a) < 64:
        c = [b''] * 5
        for f in range(5):
            while i < n and b[i] not in b'\t\n' and len(c[f]) < 95: c[f] += b[i:i + 1]; i += 1
            if i < n and b[i] == 9: i += 1
            else: break
        while i < n and b[i] != 10: i += 1
        i += 1
        if c[0]: a.append([x.decode().replace('|', '\n') for x in c])
    return a
def contacts_save(a): return ''.join('\t'.join(x.replace('\n', '|').replace('\t', '|') for x in c) + '\n' for c in a)
def calendar(t):
    a = []; assert len(t) < 128 * 80
    for l in t.split('\n')[:-1]:
        d, h, x = l.split('\t', 2); assert len(d) == 10 and (h == '-' or len(h) == 5); a.append([d, h, x[:63]])
    assert len(a) <= 128 and all(x[2] for x in a); return a
def calendar_save(a): return ''.join('\t'.join(x) + '\n' for x in a)
def reminders(t):
    assert len(t) < 128 * 132; a = [[l[0], l[2:][:127]] for l in t.split('\n') if l[:1] in ('0', '1')]
    assert len(a) <= 128; return a
def reminders_save(a): return ''.join('\t'.join(x) + '\n' for x in a)
APP = {CON: (contacts, contacts_save), CAL: (calendar, calendar_save)}
def app(b, p, f):                       # open, do f(entries), which is saved; what the app had is returned
    load, save = APP.get(p, (reminders, reminders_save)); t = b.cat(p).replace('(none)', ''); a = load(t); b.same(save(a), t, 'the app reads it another way')
    b.nano('cat', p, 'put', p, save(f(a) or a)); return a
class Notes:                            # notes.c: a list with the notes' beginnings, an editor that writes with each letter
    def __init__(s, b): s.b, s.st, s.id, s.text = b, '%s/notes%d' % (b.d, random.getrandbits(40)), None, ''; b.nano('save', s.st); s.scan()
    def go(s, *a, **k): return s.b.nano('load', s.st, *a, 'save', s.st, **k)
    def p(s, i): return 'Notes/note%d.txt' % i
    def scan(s): s.ids = sorted(int(x[4:-4]) for x in s.go('scan', 'Notes').split('\n') if re.fullmatch(r'note\d+\.txt', x)); return s
    def write(s): s.go('put', s.p(s.id), s.text[:4095], err=1)
    def open(s, i): s.id = i; s.text = s.go('cat', s.p(i))[:-1] if s.go('exists', s.p(i)) == '1\n' else ''; s.write(); return s
    def type(s, t, at=None): at = len(s.text) if at is None else at; s.text = s.text[:at] + t + s.text[at:]; s.write(); return s
    def back(s): s.write(); s.id = None; return s.scan()
    def new(s): i = max(s.ids, default=-1) + 1; s.go('put', s.p(i), ''); s.scan(); return s.open(i)
    def rm(s, i=None): x = s.go('rm', s.p(s.id if i is None else i)); s.id = None; s.scan(); return x
def rec(i, *f): return dict(id=i, f=list(f))
ANNA = ['Anna Berg', '+49 30 123', 'anna@example.com', 'Hauptstr. 5\n10827 Berlin\nGermany', 'Likes tea']
WANG = ['王小明', '138 0013 8000', '', '北京市朝阳区', '喜欢喝茶。']

# ---- what the nano shows
@case
def shown():
    b = B('texts in ASCII'); b.i['contacts'] = [rec('a', *ANNA), rec('w', *WANG), rec('e', '😀', '1', '', '', 'x\ty|z')]
    b.i['events'] = [rec('1', '2026-12-25', '18:30', 'Café „Größe“ – Ärger…'), rec('2', '2026-12-26', '-', '圣诞节 party in Zürich 晚上')]
    b.i['notes'] = [rec('n2', 'zwei\nwörter\n'), rec('n1', '早上好\nHello 世界!')]
    b.i['lists'][0]['items'] = [rec('r', '0', 'Milk\nand bread'), rec('s', '1', 'Søren Łódź 東京')]
    b.i['lists'].append(dict(id='L1', title='Einkäufe/…', items=[rec('t', '0', 'Brot')])); b.store(); b.sync()
    b.same(b.lines(CON), ['Anna Berg\t+49 30 123\tanna@example.com\tHauptstr. 5|10827 Berlin|Germany\tLikes tea',
        'Wang Xiao Ming\t138 0013 8000\t\tbei jing shi chao yang qu\txi huan he cha. ', '?\t1\t\t\tx y/z'])
    b.same(b.lines(CAL), ['2026-12-25\t18:30\tCafe "Grosse" - Arger...', '2026-12-26\t-\tsheng dan jie party in Zurich wan shang'])
    b.same(b.lines(REM), ['0\tMilk and bread', '1\tSoren Lodz dong jing']); b.same(b.lines('Reminders/Einkaufe-.../items.txt'), ['0\tBrot'])
    b.same(b.nano('ls', 'Notes', 'ls', 'Reminders'), 'note0.txt\nnote1.txt\nEinkaufe-.../\nitems.txt\n')
    b.same(b.cat('Notes/note0.txt'), 'zao shang hao\nHello shi jie!'); b.same(b.cat('Notes/note1.txt'), 'zwei\nworter\n'); b.quiet()
@parts(3)
def apps():
    rnd = random.Random(5 + part(9)[0]); al = 'abc XYZ,.|/\t\n0189äöüßéñøæł王小明東京あカ한글Приветرا😀👨‍👩‍👧–—…“”、。！（）\u00a0\r'
    w = lambda n: ''.join(rnd.choice(al) for _ in range(rnd.randrange(n)))
    for k in part(12):
        b = B('any text: the apps read what is written'); b.i['contacts'] = [rec('c%d' % i, w(20), w(30), w(40), w(200), w(300)) for i in range(rnd.choice((3, 64, 80)))]
        b.i['events'] = [rec('e%d' % i, '2026-%02d-%02d' % (1 + i % 12, 1 + i % 28), rnd.choice(('-', '%02d:05' % (i % 24))), 'x' + w(90)) for i in range(rnd.choice((3, 128, 200)))]
        b.i['lists'][0]['items'] = [rec('r%d' % i, rnd.choice('01'), w(200)) for i in range(rnd.choice((3, 128, 200)))]
        b.i['notes'] = [rec('n%d' % i, w(rnd.choice((9, 900, 6000)))) for i in range(12)]; b.store(); b.sync(); n = b.i
        app(b, CON, lambda a: None); app(b, CAL, lambda a: None); app(b, REM, lambda a: None); b.same(b.left(), [], 'opening it is a change')
        for i in range(12): t = b.cat('Notes/note%d.txt' % i); b.same(len(t) <= 4095 and all(32 <= ord(c) < 127 or c == '\n' for c in t), True)
        b.quiet(); b.same(b.i, n)
@case
def many():
    b = B('more than fits'); b.i['contacts'] = [rec('c%d' % i, 'Name %d ' % i + 'n' * 90, *['f' * 200] * 4) for i in range(70)]
    b.i['notes'] = [rec('n%d' % i, 'note %d' % i) for i in range(300)]; b.i['lists'][0]['items'] = [rec('r%d' % i, '0', 'x' * 300) for i in range(140)]
    b.i['lists'] += [dict(id='L%d' % i, title='List', items=[]) for i in range(1, 21)]; b.store(); b.sync(); a = b.i
    b.same(len(contacts(b.cat(CON))), 56); b.same(len(reminders(b.cat(REM))), 112); b.same(len(b.nano('ls', 'Notes').split()), 250)
    b.same(len(b.nano('ls', 'Reminders').strip().split('\n')), 17); b.quiet()
    app(b, CON, lambda a: a.pop(3) and None); b.sync(); b.same(len(b.f('contacts')), 69); b.same(len(contacts(b.cat(CON))), 56)
    app(b, REM, lambda a: a.pop(0) and None); b.sync(); b.same(len(b.items()), 139); b.quiet()

# ---- one side at a time
@case
def contact():
    b = B('contacts: changed, new, deleted'); b.i['contacts'] = [rec('a', *ANNA), rec('w', *WANG)]; b.store(); b.sync()
    def f(a): a[1][1] = '139 1'; a[1][4] += ' ok'
    app(b, CON, f); b.sync(); b.same(b.f('contacts')[1], ['王小明', '139 1', '', '北京市朝阳区', '喜欢喝茶。 ok']); b.quiet()
    def f(a): a[1][0] = 'Wang Da Ming'; a[1][3] = a[1][3].replace('chao yang', 'hai dian')
    app(b, CON, f); b.sync(); b.same(b.f('contacts')[1][0::3], ['王Da明', '北京市hai dian区'], 'a piece of a text'); b.quiet()
    app(b, CON, lambda a: a.append(['Bob', '1', '', 'Street 1\nTown', ''])); b.same(b.lines(CON)[2], 'Bob\t1\t\tStreet 1|Town\t', 'at once'); b.sync()
    b.same(b.f('contacts')[2], ['Bob', '1', '', 'Street 1\nTown', '']); b.quiet(); app(b, CON, lambda a: a.pop(0) and None); b.sync()
    b.same([x[0] for x in b.f('contacts')], ['王Da明', 'Bob']); b.same(b.old(), 2, 'copies are kept'); b.quiet()
@case
def cut():
    b = B('a long text: what the nano does not show stays'); long = 'x' * 80 + ' 一二三四五六七八'; b.i['contacts'] = [rec('a', 'A', '', '', '', long)]
    N = 'Notes/note0.txt'; T = ['第%d line' % i for i in range(700)]; b.i['notes'] = [rec('n', '\n'.join(T))]; b.store(); b.sync(); b.same(b.lines(CON)[0], 'A\t\t\t\t' + 'x' * 80 + ' yi er san si')
    def f(a): a[0][4] = 'y' + a[0][4][3:]
    app(b, CON, f); b.sync(); b.same(b.f('contacts')[0][4], 'y' + long[3:]); t = b.cat(N); h, m, e = t.partition('[...]\n')
    b.same((len(t) <= 3500, h.endswith('\n'), h.split('\n')[:2], e.split('\n')[-1]), (True, True, ['di 0 line', 'di 1 line'], 'di 699 line'), 'its middle is not there')
    k = h.count('\n'); l = T.index('第' + e.split('\n')[0].split(' ', 1)[1]); st = b.d + '/st'
    def put(x, want): b.nano('load', st, 'put', N, x, 'save', st); b.sync(); b.same(b.f('notes')[0][0], '\n'.join(want)); b.quiet()
    b.nano('cat', N, 'save', st); T[0] += 'A'; T[-1] += ' end'; put('di 0 lineA' + t[9:] + ' end', T); t = 'di 0 lineA' + t[9:] + ' end'; h, m, e = t.partition(m)
    T[k:k] = ['B']; T[l + 1:l + 1] = ['C']; t = h + 'B\n' + m + 'C\n' + e; put(t, T); T[350] = 'iOS'; b.i['notes'][0]['f'][0] = '\n'.join(T); b.store(); b.sync()
    T[-1] += '!'; t += '!'; put(t, T); t = t.replace(m, ''); put(t, T); T[-1] += '?'; put(t + '?', T); T[k] = 'D'; put(t.replace('\nB\n', '\nD\n') + '?', T); b.same(b.old(), 0)
@case
def event():
    b = B('events: new, deleted'); b.i['events'] = [rec('1', '2026-12-25', '18:30', '晚餐'), rec('2', '2026-12-26', '-', 'Two')]; b.store(); b.sync()
    app(b, CAL, lambda a: a.append(['2026-12-31', '23:00', 'Party'])); b.sync(); b.same(b.f('events')[2], ['2026-12-31', '23:00', 'Party']); b.quiet()
    app(b, CAL, lambda a: a.pop(0) and None); b.sync(); b.same([x[2] for x in b.f('events')], ['Two', 'Party']); b.quiet()
@case
def reminder():
    b = B('reminders: done, new, deleted, lists'); b.i['lists'][0]['items'] = [rec('m', '0', '牛奶'), rec('n', '0', 'Bread'), rec('o', '0', 'Bread')]; b.store(); b.sync()
    def f(a): a[0][0] = '1'
    app(b, REM, f); b.sync(); b.same(b.items()[0], ['1', '牛奶']); b.quiet()
    def f(a): a[2][0] = '1'
    app(b, REM, f); b.sync(); b.same(b.items()[1:], [['0', 'Bread'], ['1', 'Bread']], 'the second of two'); b.quiet()
    app(b, REM, lambda a: a.append(['0', 'New one'])); b.sync(); b.same(b.items()[3], ['0', 'New one']); app(b, REM, lambda a: a.pop(0) and None); b.sync()
    b.same([x[1] for x in b.items()], ['Bread', 'Bread', 'New one']); b.quiet()
    b.same(b.nano('mkdir', 'Reminders', 'mkdir', 'Reminders/List 1', 'exists', 'Reminders/List 1', 'mkdir', 'Reminders/List 1'), '(13)\n1\n(13)\n')
    app(b, 'Reminders/List 1/items.txt', lambda a: a.append(['0', 'In it'])); b.nano('put', 'Reminders/List 1/hide_done', '1'); b.sync()
    b.same((b.i['lists'][1]['title'], b.items(1)), ('List 1', [['0', 'In it']])); b.same(b.cat('Reminders/List 1/hide_done'), '1'); b.quiet()
@case
def note():
    b = B('notes: written, new, deleted'); b.i['notes'] = [rec('b', '第二 note'), rec('a', 'First\nline')]; b.store(); b.sync(); n = 'Notes/note%d.txt'
    b.same([b.cat(n % i) for i in (0, 1)], ['First\nline', 'di er note']); b.nano('cat', n % 1, *sum((['put', n % 1, 'di er note' + '!!!'[:i]] for i in (1, 2, 3)), []))
    b.same(len(b.left()), 1, 'one change for all the letters'); b.sync(all=0, want='1'); b.same(b.f('notes')[0][0], '第二 note', 'still being written')
    b.sync(); b.same(b.f('notes')[0][0], '第二 note!!!'); b.quiet()
    b.nano('put', n % 2, ''); b.sync(); b.same(len(b.i['notes']), 2, 'an empty one'); b.same(b.nano('exists', n % 2, 'cat', n % 2), '1\n\n'); b.quiet()
    b.nano('cat', n % 2, 'put', n % 2, 'H', 'put', n % 2, 'Hello'); b.sync(); b.same(b.f('notes')[0], ['Hello']); b.quiet()
    b.nano('cat', n % 0, 'rm', n % 0); b.same(b.nano('exists', n % 0, 'ls', 'Notes'), '0\nnote1.txt\nnote2.txt\n'); b.sync()
    b.same([x[0] for x in b.f('notes')], ['Hello', '第二 note!!!']); b.same(b.old(), 1); b.quiet()
    b.nano('head', n % 2, 'rm', n % 2, 'put', n % 2, 'Another'); b.sync(); b.same([x[0] for x in b.f('notes')], ['Another', '第二 note!!!'], 'the same number again'); b.quiet()
    b.nano('put', n % 3, 'x', 'rm', n % 3); b.same(b.left(), [], 'new and deleted'); b.nano('cat', n % 2, 'put', n % 2, 'Anothe', 'put', n % 2, 'Another'); b.same(b.left(), [], 'changed back')
    b.nano('mkdir', 'Notes/Folder 1', 'put', 'Notes/Folder 1/note0.txt', 'Inside'); b.sync(); b.same(b.f('notes')[0], ['Inside'])
    b.same(b.nano('ls', 'Notes', 'ls', 'Notes/Folder 1'), 'Folder 1/\nnote1.txt\nnote2.txt\nnote0.txt\n'); b.quiet()
    b.nano('cat', n % 2, 'put', n % 2, ''); b.sync(); b.same((b.f('notes')[1], b.old()), ([''], 3), 'emptied: a copy'); b.quiet()

# ---- both sides
@case
def contact_both():
    def go(what, f, ios, want, n=None):
        b = B('contacts, both sides: ' + what); b.i['contacts'] = [rec('a', *ANNA), rec('w', *WANG)]; b.store(); b.sync()
        a = contacts(b.nano('cat', CON, 'save', b.d + '/st')[:-1]); ios(b.i); b.store(); b.sync(); f(a)
        b.nano('load', b.d + '/st', 'put', CON, contacts_save(a), 'save', b.d + '/st'); b.sync(); b.same([x[:2] for x in b.f('contacts')], want); b.quiet(); return b
    def phone(a): a[0][1] = '555'
    def iphone(i): i['contacts'][0]['f'][1] = '777'
    def mail(i): i['contacts'][0]['f'][2] = 'new@x'
    def gone(i): i['contacts'].pop(0)
    b = go('another field', phone, mail, [['Anna Berg', '555'], ['王小明', WANG[1]]]); b.same(b.f('contacts')[0][2], 'new@x')
    b = go('the same field', phone, iphone, [['Anna Berg', '555'], ['王小明', WANG[1]]]); b.same(b.old(), 1)
    go('deleted on the nano, changed in iOS', lambda a: a.pop(0), iphone, [['Anna Berg', '777'], ['王小明', WANG[1]]])
    go('deleted in both', lambda a: a.pop(0), gone, [['王小明', WANG[1]]])
    go('changed on the nano, deleted in iOS', phone, gone, [['王小明', WANG[1]], ['Anna Berg', '555']])
    go('another one deleted in iOS', lambda a: a[1].__setitem__(1, '9'), gone, [['王小明', '9']])
    go('new in both', lambda a: a.append(['N', '1', '', '', '']), lambda i: i['contacts'].append(rec('z', 'Z', '2', '', '', '')), [['Anna Berg', ANNA[1]], ['王小明', WANG[1]], ['Z', '2'], ['N', '1']])
@case
def open_app():
    b = B('an app that stays open, one change after the other'); b.i['contacts'] = [rec('a', *ANNA)]; b.store(); b.sync(); st = b.d + '/st'
    a = contacts(b.nano('cat', CON, 'save', st)[:-1])
    def step(want, sync=True):
        b.nano('load', st, 'put', CON, contacts_save(a), 'save', st)
        if sync: b.sync(); b.same([x[:2] for x in b.f('contacts')], want)
    a.append(['Bob  ', '1', '', '', '']); step([ANNA[:2], ['Bob  ', '1']]); b.i['contacts'][1]['f'][0] = 'Bob'; b.store(); b.sync()
    a[1][1] = '2'; step([ANNA[:2], ['Bob', '2']]); a[0][1] = '3'; step(None, False); a[0][1] = '4'; step(None, False); a.append(['C', '', '', '', '']); step(None, False)
    b.same(len(b.left()), 3); a.pop(1); step([['Anna Berg', '4'], ['C', '']]); b.quiet()
    a = contacts(b.nano('cat', CON, 'save', st)[:-1]); a.append(['D', '7', '', '', '']); step([['Anna Berg', '4'], ['C', ''], ['D', '7']])
    a.pop(); step([['Anna Berg', '4'], ['C', '']]); b.quiet('(a new one, deleted before the app is opened again)')
@case
def lists_both():
    def go(what, ios, f, want):
        b = B('lists of reminders: ' + what); b.i['lists'].append(dict(id='L1', title='Shop', items=[rec('m', '0', 'Milk')])); b.store(); b.sync(); p = 'Reminders/Shop/items.txt'
        a = reminders(b.nano('cat', p, 'save', b.d + '/st')[:-1]); ios(b); b.store(); b.sync(); f(a); b.nano('load', b.d + '/st', 'put', p, reminders_save(a)); b.sync()
        b.same({l['title']: [x['f'] for x in l['items']] for l in b.i['lists']}, {'Reminders': [], **want}); b.quiet(); return b
    def ren(b): b.i['lists'][1]['title'] = 'Groceries'
    def gone(b): b.i['lists'].pop(1)
    def done(a): a[0][0] = '1'
    new = lambda a: a.append(['0', 'Eggs'])
    b = go('another name in iOS', ren, done, {'Groceries': [['1', 'Milk']]}); b.same(b.nano('ls', 'Reminders'), 'Groceries/\nitems.txt\n')
    go('another name in iOS, something new', ren, new, {'Groceries': [['0', 'Milk'], ['0', 'Eggs']]})
    go('deleted in iOS, something new', gone, new, {'Shop': [['0', 'Eggs']]}); go('deleted in iOS, done', gone, done, {})
    go('deleted in iOS, deleted here', gone, lambda a: a.pop(), {})
    b = B('two lists with the same name'); b.i['lists'] += [dict(id='L1', title='A', items=[]), dict(id='L2', title='A', items=[rec('x', '0', 'x')])]; b.store(); b.sync()
    b.same(b.nano('ls', 'Reminders'), 'A/\nA 2/\nitems.txt\n'); b.i['lists'].pop(1); b.store(); b.sync(); b.same(b.lines('Reminders/A 2/items.txt'), ['0\tx']); b.quiet()
@case
def notes_both():
    def go(what, was, ios, nano, want):
        b = B('notes, both sides: ' + what); b.i['notes'] = [rec('n', was)]; b.store(); b.sync(); t = b.nano('cat', 'Notes/note0.txt', 'save', b.d + '/st')[:-1]
        if ios is None: b.i['notes'].pop()
        else: b.i['notes'][0]['f'][0] = ios
        b.store(); b.sync(); b.nano('load', b.d + '/st', *(['rm', 'Notes/note0.txt'] if nano is None else ['put', 'Notes/note0.txt', nano, 'save', b.d + '/st'])); b.sync()
        b.same([x[0] for x in b.f('notes')], want); b.quiet(); return b
    go('different places', '一二\nthree\nfour', '一二\nthree\nfour 五', 'yi er\nthree X\nfour', ['一二\nthree X\nfour 五'])
    go('the other way round', 'one\ntwo\n三', '〇 one\ntwo\n三', 'one\ntwo\nsan!', ['〇 one\ntwo\n三!'])
    go('both at the end', 'list', 'list\niOS', 'list\nnano', ['list\niOS\nnano']); go('both at the end of a line', 'list', 'list iOS', 'list nano', ['list iOS\n nano'])
    b = go('the same word', 'one two three', 'one 2 three', 'one zwei three', ['one zwei three', 'one 2 three'])
    b.nano('load', b.d + '/st', 'put', 'Notes/note0.txt', 'one zwei three four'); b.sync(); b.same([x[0] for x in b.f('notes')], ['one zwei three four', 'one 2 three'], 'it goes on there')
    go('the same in both', 'a', 'b', 'b', ['b']); go('deleted here, changed there', 'a', 'a!', None, ['a!']); go('deleted in both', 'a', None, None, [])
    go('changed here, deleted there', 'a', None, 'a b', ['a b']); go('emptied here, changed there', 'abc', 'abc def', '', [' def'])
@case
def unknown():
    b = B('an app that was open before this was shared'); b.i['contacts'] = [rec('a', *ANNA)]; b.i['notes'] = [rec('n', 'iOS')]; b.store(); b.sync()
    b.same(b.nano('put', CON, 'Sample\t\t\t\t\n'), "(the nano's own disk)\n"); b.nano('put', 'Notes/note0.txt', 'mine'); b.sync(); b.same([x[0] for x in b.f('notes')], ['mine', 'iOS'])
    b.same(len(b.f('contacts')), 1); b.quiet(); b.same(b.nano('put', 'Reminders/Nothing/items.txt', '0\tx\n'), '(not possible)\n')
    b.same(b.nano('rm', CON, 'rm', 'Reminders', 'exists', CON), '(not possible)\n(not possible)\n1\n'); b.same(b.nano('cat', 'Other/x'), "(the nano's own disk)\n")
    for p in ('Notes/../x', 'Notes/.x', 'Notes//x', 'Notes/a/b/c/d', 'NotesX/a', '/x'): b.same(b.nano('exists', p), "(the nano's own disk)\n", p)

@case
def slow():
    b = B('there are more notes than can be made at once'); b.i['notes'] = [rec('n%d' % i, 'Note %d' % i) for i in range(9, -1, -1)]; b.store(); have = lambda: [b.cat(a.p(i)) for i in Notes(b).ids]; a = Notes(b)
    b.sync(want='16', SLOW='8'); n = len(have()); b.same(have(), ['Note %d' % i for i in range(n)], 'the first ones, the oldest has the lowest number'); b.same(0 < n < 5, True); a = Notes(b).open(1); a.type('!')
    b.i['notes'].insert(0, rec('n10', 'Note 10')); b.i['notes'][-1]['f'][0] += ' (iOS)'; b.store(); r = 1
    while b.sync(want=None, SLOW='8') | len(have()) < 11 and r < 9: r += 1
    b.sync(); b.same((have(), 1 < r < 6), (['Note 0 (iOS)', 'Note 1!'] + ['Note %d' % i for i in range(2, 11)], True)); b.same(sorted(x[0] for x in b.f('notes')), sorted(have())); b.quiet()

# ---- names and addresses are made of parts
@case
def in_parts():
    b = B('names and addresses'); N = lambda *p: list(p) + [''] * (5 - len(p)); A = ['Hauptstr. 5', 'Berlin', '', '10827', 'Germany']; a = 'Hauptstr. 5\n10827 Berlin\nGermany'; U = ['1 Loop', 'New York', 'NY', '10001', '']; u = '1 Loop\nNew York NY 10001'
    t = [(N('', 'Anna', '', 'Berg'), 'Anna Berg', 'Anna Maria Berg', 1, N('', 'Anna Maria', '', 'Berg')), (N('', 'Anna', '', 'Berg'), 'Berg Anna', 'Berg Anna Maria', 1, N('', 'Anna Maria', '', 'Berg')), (N('', 'Anna', '', 'Berg'), 'Anna Berg', 'Carla Stein', 1, N('', 'Carla', '', 'Stein')),
         (N('Dr.', 'Anna', 'B.', 'Berg', 'jr.'), 'Dr. Anna B. Berg jr.', 'Prof. Anna B. Stein jr.', 1, N('Prof.', 'Anna', 'B.', 'Stein', 'jr.')), (N('Dr.', 'Anna', '', 'Berg'), 'Dr. Anna Berg', 'Anna Berg', 1, N('', 'Anna', '', 'Berg')), (N('', 'Anna', '', 'Berg'), 'Anna Berg', 'Berg', 1, N('', '', '', 'Berg')),
         (N('', '小明', '', '王'), '王小明', '王大明', 1, N('', '大明', '', '王')), (N('', '小明', '', '王'), '王小明', '王 Da明', 1, N('', 'Da明', '', '王')), (N('', 'An', '', 'Anna'), 'An Anna', 'An Hanna', 1, N('', 'An', '', 'Hanna')), (N('', 'Anna', '', 'Berg'), 'Someone', 'x', 1, []),
         (A, a, a.replace('10827 Berlin', '80331 Bad Tölz'), 1, ['Hauptstr. 5', 'Bad Tölz', '', '80331', 'Germany']), (A, a, 'Neue Straße 17\n80331 Ulm\nAustria', 1, ['Neue Straße 17', 'Ulm', '', '80331', 'Austria']), (A, a, 'c/o Huber\n' + a, 1, ['c/o Huber\nHauptstr. 5'] + A[1:]), (A, a, a[:-8], 1, A[:4] + ['']),
         (A, a, a.replace('5', '5 Hinterhaus'), 1, ['Hauptstr. 5 Hinterhaus'] + A[1:]), (U, u, u.replace('New York NY 10001', 'San Francisco Bay CA 94102'), 1, ['1 Loop', 'San Francisco Bay', 'CA', '94102', '']), (U, u, u.replace('York', 'Jersey'), 1, ['1 Loop', 'New Jersey', 'NY', '10001', '']), (U, u, '', 1, [''] * 5)]
    p = ROOT + '/parts.plist'; plistlib.dump([list(x[:4]) for x in t], open(p, 'wb')); r = subprocess.run([R + '/ios.run', 'parts', p], capture_output=True); b.same(r.stderr, b'')
    for x, y in zip(t, plistlib.loads(r.stdout)): b.same(y, x[4], '%s -> %s' % x[1:3])

# ---- iOS's notes are HTML
def html(l):
    p = ROOT + '/html.plist'; plistlib.dump([[x] if isinstance(x, str) else list(x) for x in l], open(p, 'wb')); r = subprocess.run([R + '/ios.run', 'html', p], capture_output=True)
    if r.stderr: print(r.stderr.decode()[-3000:]); raise SystemExit(1)
    return plistlib.loads(r.stdout)
def tags(h): return [t for t in re.findall(r'<[^>]*>', h) if t != '<br>']
@case
def notes_text():
    b = B('the text of a note'); t = [('a<div>b</div><div><br></div><div>c</div>', 'a\nb\n\nc'), ('<div>a</div><div>b</div>', 'a\nb'), ('a<br><br>b', 'a\n\nb'), ('a<br>', 'a'), ('a<br><br>', 'a\n'),
        ('<div><br></div><div>x</div>', '\nx'), ('x  y&nbsp; z ', 'x y  z'), ('<p>a</p>\n<p>b</p>\n', 'a\nb'), ('<html><head><title>t</title><style>p {x}</style></head><body><b>bold</b> <i>it</i><ul><li>one</li><li>two</li></ul>end</body></html>', 'bold it\none\ntwo\nend'),
        ('&euro;&#20320;&#x4f60;&quot;&amp;lt; &x; & <3 a<b>c</b>', '€你你"&lt; &x; & <3 ac'), ('a<!-- <b> -->b<div title="x>y">c</div>', 'ab\nc'), ('&#x1f600;<br/>x', '😀\nx'), ('', ''), ('<div></div>', ''), ('a<div><br></div>', 'a\n'), ('x<b', 'x')]
    for (h, w), r in zip(t, html([h for h, w in t])): b.same(r[0], w, h)
@case
def notes_change():
    b = B('a note with fonts is changed'); H = '<b>Title</b><div>milk <a href="u">and</a> bread</div><div><br></div><div>end</div>'; T = 'Title\nmilk and bread\n\nend'
    t = [(T + '!', H[:-6] + '!</div>'), ('My ' + T, '<b>My Title</b>' + H[12:]), (T.replace('and', 'or'), H.replace('and', 'or')), (T.replace('milk and', 'tea &'), H.replace('milk <a href="u">and', 'tea &amp;<a href="u">')),
         (T.replace('\n\n', '\nx y\n'), H.replace('<br>', 'x y<br>')), (T.replace('\n\n', '\n'), H.replace('<br>', '')), ('Title\nmilk and bread\n', H.replace('end', '')), ('Title\nmilk and bread', H.replace('end', '').replace('<br>', '')),
         (T.replace('milk', 'milk\n  eggs'), H.replace('milk', 'milk<br>&nbsp; eggs')), (T.replace('Title\n', 'Title '), None), ('', '')]
    for (x, w), r in zip(t, html([(H, x) for x, w in t])): b.same(r[2] if len(r) > 2 else None, w, x)
    t = [('a<div>b</div>', 'a b', 'a b'), ('a', 'a\n\n  b  c ', 'a<div><br></div><div>&nbsp; b&nbsp; c&nbsp;</div>'), ('', '\nx<&>', '<div><br></div><div>x&lt;&amp;&gt;</div>')]
    for (h, x, w), r in zip(t, html([x[:2] for x in t])): b.same(r[2], w, x)
@case
def notes_any():
    b = B('any note, any change'); rnd = random.Random(3); I = ['b', 'i', 'a href="x"', 'span style="color:red"', 'font face=\'x>y\'']; w = lambda: rnd.choice(('x', 'ab', '王', '😀', 'é', '&amp;', '&nbsp;', ' ', '  ', 'longer', '\n'))
    def line(): return ''.join(w() if rnd.random() < .7 else '<%s>%s</%s>' % (t, w() + w(), t.split()[0]) for t in rnd.choices(I, k=rnd.randrange(5)))
    def note(): return ''.join(rnd.choice(('%s', '<div>%s</div>', '<div>%s</div>', '%s<br>', '<div>%s<br></div>', '<p>%s</p>', '<ul><li>%s</li></ul>', '<div style="x">%s</div>', '<div><br></div>%s')) % line() for _ in range(rnd.randrange(1, 6)))
    l = [note() for _ in range(3000)]; r = html(l); again = html([x[1] for x in r]); b.same([x[0] for x in again], [x[0] for x in r], 'written anew it is the same text')
    def change(t): i = rnd.randrange(len(t) + 1); j = min(len(t), i + rnd.choice((0, 0, 1, 2, 5))); return t[:i] + rnd.choice(('', 'new', ' ', '\n', 'a\nb', '😀', '<', 'x ')) + t[j:]
    q = [(h, change(x[0])) for h, x in zip(l, r)]; out = html(q); no = join = 0
    for (h, t), x in zip(q, out):
        if len(x) < 3: no += 1; continue
        b.same(html([x[2]])[0][0] if rnd.random() < .02 else t, t)
        if re.search('<(?!/?(div|br|p|html|body)>)[a-z]', h) and t: b.same(tags(x[2]), tags(h), 'the tags of ' + h)
    b.same(no < 400, True, '%d of 3000 not possible' % no)
@case
def fonts():
    b = B('a note that cannot be changed as it is'); b.i['notes'] = [rec('n', 'one\ntwo')]; b.store(); b.sync(); b.nano('cat', 'Notes/note0.txt', 'put', 'Notes/note0.txt', 'one two'); b.sync(FAIL='new')
    b.same([x[0] for x in b.f('notes')], ['one two', 'one\ntwo']); b.same(b.nano('cat', 'Notes/note0.txt'), 'one two\n', 'the nano goes on with its own'); b.quiet()

# ---- an app that is open while things change in iOS
@case
def types_on():
    T = 'Packing list for the trip: passport, tickets, charger, camera'; b = B('a note changed on both sides, then typed on'); b.i['notes'] = [rec('n', T)]; b.store(); b.sync(); a = Notes(b).open(0)
    b.i['notes'][0]['f'][0] = 'BOOKING X7K2P9\n' + T; b.store(); b.sync(); a.type(', hat'); b.sync(); a.type('s'); b.sync(); a.type('!'); b.sync(); b.same(b.f('notes'), [['BOOKING X7K2P9\n' + T + ', hats!']])
    a.text = 'My p' + a.text[1:]; a.write(); b.sync(); b.same(b.f('notes'), [['BOOKING X7K2P9\nMy p' + T[1:] + ', hats!']]); b.i['notes'][0]['f'][0] += '\niOS'; b.store(); b.sync(); a.type(' ok'); b.sync()
    b.same(b.f('notes'), [['BOOKING X7K2P9\nMy p' + T[1:] + ', hats!\niOS\n ok']]); a.rm(); b.sync(); b.same(len(b.f('notes')), 1, 'deleted: the nano has not shown all of it'); b.quiet()
    a.open(0); b.same(a.text, 'BOOKING X7K2P9\nMy p' + T[1:] + ', hats!\niOS\n ok'); a.rm(); b.sync(); b.same((b.f('notes'), b.old()), ([], 1)); b.quiet()
@case
def in_front():
    b = B('typed in front of a long text'); T = 'Gate code 4711. Dog bites. Key is with the neighbour Mrs. Huber, second floor left. Alarm code is 8294 and the PIN is 5530, do not forget.'; W = ' '.join('w%04d' % k for k in range(834))
    b.i['contacts'] = [rec('a', 'Anna', '1', '', '', T)]; b.i['notes'] = [rec('n', W), rec('m', W[:3000])]; b.store(); b.sync(); st = b.d + '/st'
    c = contacts(b.nano('cat', CON, 'save', st)[:-1]); c[0][4] = ('NEW: ' + c[0][4])[:95]; b.nano('load', st, 'put', CON, contacts_save(c), 'save', st); b.sync(); b.same(b.f('contacts')[0][4], 'NEW: ' + T); b.quiet()
    for k, t in ((1, W), (0, W[:3000])):
        a = Notes(b).open(k); x = 'y' * 1199 + ' '; a.type(x, 0); b.sync(); b.same(b.f('notes')[1 - k][0], x + t); a.type('z' * 9 + ' ', 1200); b.sync(); b.same(b.f('notes')[1 - k][0], x + 'z' * 9 + ' ' + t)
        a.text = a.text[600:]; a.write(); b.sync(); b.same(b.f('notes')[1 - k][0], x[600:] + 'z' * 9 + ' ' + t, 'what was pushed out comes back'); b.quiet()
@case
def numbers():
    b = B('the numbers of the notes'); b.i['notes'] = [rec('n', 'old note')]; b.store(); b.sync(); a = Notes(b); b.i['notes'].insert(0, rec('m', 'Flight AB123')); b.store(); b.sync()
    a.new(); b.sync(); b.same([x[0] for x in b.f('notes')], ['Flight AB123', 'old note'], '"+", and the number is taken'); a.type('H'); b.sync(); a.type('ello'); b.sync(); b.same([x[0] for x in b.f('notes')], ['Hello', 'Flight AB123', 'old note']); b.quiet()
    a.back(); b.same(sorted(b.cat(a.p(i)) for i in a.ids), ['Flight AB123', 'Hello', 'old note'])
    b = B('one deleted in iOS, one written'); b.i['notes'] = [rec('b', 'Second, longer than twenty-eight bytes'), rec('a', 'First')]; b.store(); b.sync(); a, l = Notes(b).open(1), Notes(b)
    b.i['notes'][0] = rec('c', 'Doctor on Monday 9:30, also a long one'); b.store(); b.sync(); b.same(l.rm(1), '(not possible)\n', 'another one now'); b.same(1 in l.ids, False); b.sync(); b.same(b.old(), 0)
    a.type('.'); b.sync(); a.type('.'); b.sync(); b.same([x[0] for x in b.f('notes')], ['Second, longer than twenty-eight bytes..', 'Doctor on Monday 9:30, also a long one', 'First']); b.quiet()
    b = B('changed in iOS, deleted from an old list'); T = 'A note that is longer than 28 bytes, really'; b.i['notes'] = [rec('a', T)]; b.store(); b.sync(); a = Notes(b); b.i['notes'][0]['f'][0] += ' (iOS)'; b.store(); b.sync()
    b.same((a.rm(0), b.left()), ('(not possible)\n', [])); b.same(a.rm(0), '', 'the list is a new one'); b.sync(); b.same((b.f('notes'), b.old()), ([], 1)); b.quiet()
    b = B('deleted in iOS, opened from an old list'); b.i['notes'] = [rec('a', T), rec('b', 'B')]; b.store(); b.sync(); a = Notes(b); b.i['notes'].pop(0); b.store(); b.sync(); a.open(1); b.same((a.text, b.left()), ('', [])); a.back(); b.same(a.ids, [0]); b.quiet()
    a.new().type('New'); b.sync(); b.same([x[0] for x in b.f('notes')], ['New', 'B']); a.back(); a.new().back(); b.same(len(a.ids), 3); b.sync(); b.same(len(b.f('notes')), 2, 'an empty one is the nano\'s alone'); a.rm(a.ids[-1]); b.same(len(a.ids), 2); b.sync(); b.quiet()
    n = max(a.ids); a.rm(n); b.sync(); b.i['notes'].insert(0, rec('z', 'from iOS')); b.store(); b.sync(); b.same(b.cat(a.p(n)), '(none)', 'no number twice'); b.same(b.cat(a.p(n + 2)), 'from iOS'); b.quiet()
@case
def new_list():
    P, H = 'Reminders/List 1/items.txt', 'Reminders/List 1/hide_done'
    for between in (0, 1):
        b = B('a new list, the helper in between: %d' % between); b.sync(); st = b.d + '/st'; b.same(b.nano('cat', REM, 'mkdir', 'Reminders/List 1', 'cat', P, 'cat', H, 'save', st), '\n(none)\n(none)\n')
        if between: b.sync(); b.same([l['title'] for l in b.i['lists']], ['Reminders', 'List 1'])
        b.same(b.nano('load', st, 'put', P, '0\tEggs\n', 'save', st), ''); b.sync(); b.same(b.items(1), [['0', 'Eggs']]); b.quiet()
        b = B('an old list on the nano, another name in iOS: %d' % between); N = 'Reminders/Shopping/items.txt'; b.i['lists'].append(dict(id='S', title='Shopping', items=[rec('s%d' % k, '0', x) for k, x in enumerate(('Milk', 'Bread', 'Butter'))])); b.store(); b.sync()
        b.nano('cat', N, 'ls', 'Reminders', 'save', st := b.d + '/st'); b.i['lists'][1]['title'] = 'Groceries'; b.store(); b.sync(); b.same(b.nano('load', st, 'mkdir', 'Reminders/Shopping', 'cat', N, 'save', st), '(none)\n')
        if between: b.sync()
        b.same(b.nano('load', st, 'put', N, '0\tEggs\n', 'save', st), ''); b.sync(); b.same([(l['title'], [x['f'][1] for x in l['items']]) for l in b.i['lists'][1:]], [('Groceries', ['Milk', 'Bread', 'Butter']), ('Shopping', ['Eggs'])]); b.quiet()
@case
def room():
    b = B('there is room for a new one'); b.i['contacts'] = [rec('c%d' % i, 'Name %02d' % i, '1', '', '', '') for i in range(70)]; b.i['events'] = [rec('e%d' % i, '2026-%02d-%02d' % (1 + i // 28, 1 + i % 28), '-', 'E%d' % i) for i in range(112)]
    b.i['lists'][0]['items'] = [rec('r%d' % i, '0' if i < 5 else '1', 'R%d' % i) for i in range(130)]; b.i['notes'] = [rec('n%d' % i, 'n%d' % i) for i in range(300)]; b.store(); b.sync()
    for p, x, most in ((CON, ['New', '0911', '', '', ''], 64), (CAL, ['2026-12-31', '-', 'Party'], 128), (REM, ['0', 'Eggs'], 128)): a = app(b, p, lambda a: a.append(x)); b.same(len(a) <= most, True, p)
    a = Notes(b); b.same(len(a.ids) < 256, True); a.new().type('Mine'); b.sync()
    b.same((b.f('contacts')[-1][0], b.f('events')[-1][2], b.items()[-1][1], b.f('notes')[0]), ('New', 'Party', 'Eggs', ['Mine'])); b.quiet()
@case
def no_letters():
    b = B('texts with nothing to be shown'); b.i['events'] = [rec('1', '2026-12-25', '18:30', 'Dinner'), rec('2', '2026-12-26', '-', '🎂'), rec('3', '2026-12-27', '-', ''), rec('4', '2026-12-28', '-', 'Hike'), rec('5', '2026-12-29', '-', 'Zoo')]
    b.i['lists'][0]['items'] = [rec('m', '0', '🥛'), rec('n', '0', ''), rec('o', '0', 'Bread')]; b.i['contacts'] = [rec('a', '', '5', '', '', ''), rec('b', '🙂', '6', '', '', ''), rec('c', 'Carl', '7', '', '', '')]; b.i['notes'] = [rec('p', '🎂'), rec('q', '')]; b.store(); b.sync(); E = lambda: [x['id'] for x in b.i['events']]
    b.same(b.lines(CAL)[1:3], ['2026-12-26\t-\t?', '2026-12-27\t-\t?']); app(b, CAL, lambda a: a.pop(3) and None); b.sync(FAIL='set'); b.same(E(), ['1', '2', '3', '5']); app(b, CAL, lambda a: a.append(['2026-12-31', '-', 'Party'])); b.sync(FAIL='set'); b.same(b.f('events')[4][2], 'Party')
    def f(a): a[1][0] = '1'
    app(b, REM, f); b.sync(); b.same([x[0] for x in b.items()], ['0', '1', '0']); b.same(b.lines(REM), ['0\t?', '1\t?', '0\tBread']); app(b, CON, lambda a: a.pop(2) and None); b.sync(); b.same([x[:2] for x in b.f('contacts')], [['', '5'], ['🙂', '6']]); b.quiet()
    a = Notes(b).open(1); a.type('x'); b.sync(); b.same([x[0] for x in b.f('notes')], ['🎂x', '']); b.quiet()
@case
def since():
    b = B('deleted, and iOS has something in it that the nano has not shown'); b.i['contacts'] = [rec('a', *ANNA)]; b.i['lists'][0]['items'] = [rec('m', '0', 'Bread')]; b.store(); b.sync(); st = b.d + '/st'
    a = contacts(b.nano('cat', CON, 'save', st)[:-1]); r = reminders(b.nano('load', st, 'cat', REM, 'save', st)[:-1]); b.i['contacts'][0]['f'][2] = 'new@x'; b.i['lists'][0]['items'][0]['f'][1] = 'Bread: gluten free'; b.store(); b.sync()
    a[0][1] = '5'; b.nano('load', st, 'put', CON, contacts_save(a), 'save', st); r[0][0] = '1'; b.nano('load', st, 'put', REM, reminders_save(r), 'save', st); b.sync(); b.same((b.f('contacts')[0][:3], b.items()), (['Anna Berg', '5', 'new@x'], [['1', 'Bread: gluten free']]))
    a.pop(); r.pop(); b.nano('load', st, 'put', CON, contacts_save(a), 'put', REM, reminders_save(r), 'save', st); b.sync(); b.same((len(b.i['contacts']), len(b.items())), (1, 1)); b.quiet()
    app(b, CON, lambda a: a.pop() and None); app(b, REM, lambda a: a.pop() and None); b.sync(); b.same((b.i['contacts'], b.items(), b.old()), ([], [], 2), 'shown, and deleted'); b.quiet()

# ---- when something goes wrong
@case
def no_place():
    b = B('a change cannot be written, later it can'); b.i['contacts'] = [rec('a', *ANNA)]; b.i['notes'] = [rec('m', 'two'), rec('n', 'one')]; b.store(); b.sync(); st = b.d + '/st'; e = b.d + '/Data.edits'; os.makedirs(e, exist_ok=True)
    a = contacts(b.nano('cat', CON, 'save', st)[:-1]); n, l = Notes(b).open(0), Notes(b); os.chmod(e, 0o555); a.append(['Bob', '0911', '', '', '']); b.nano('load', st, 'put', CON, contacts_save(a), 'save', st, err=1); n.type(' x'); b.same(l.go('rm', l.p(1), err=1), '(not possible)\n')
    b.same((b.left(), b.nano('mkdir', 'Reminders/List 1', err=1)), ([], '(3)\n')); os.chmod(e, 0o755); a.append(['Carl', '0922', '', '', '']); b.nano('load', st, 'put', CON, contacts_save(a), 'save', st); n.type('y'); l.scan(); b.same(l.rm(1), ''); b.sync()
    b.same(([x[0] for x in b.f('contacts')], b.f('notes')), (['Anna Berg', 'Bob', 'Carl'], [['one xy']])); b.quiet()
@case
def later():
    b = B('iOS does not do it for a while'); b.i['contacts'] = [rec('a', *ANNA)]; b.i['notes'] = [rec('n', 'one')]; b.store(); b.sync(); app(b, CON, lambda a: a.append(['Bob', '0911', '', '', ''])); Notes(b).open(0).type('!')
    for k in range(15): b.sync(want='2', FAIL='save'); b.same(len(b.left()), 2)
    b.sync(); b.same(([x[0] for x in b.f('contacts')], b.f('notes'), b.old()), (['Anna Berg', 'Bob'], [['one!']], 0)); b.quiet()
    app(b, CON, lambda a: a.append(['Carl', '1', '', '', ''])); n = 0
    while b.left() and n < 50: b.sync(want=None, FAIL='save'); n += 1
    b.same((n, b.old()), (20, 1), 'but not for ever'); b.sync(); b.same(b.lines(CON)[1:], ['Bob\t0911\t\t\t']); b.quiet()
@case
def not_twice():
    X = lambda n, *f: [rec('%s%d' % (f[-1][:1], k), *f) for k in range(n)]
    for one in ({}, dict(ONE='1')):
        b = B('two that look the same, one is deleted, the helper ends then'); b.i['lists'][0]['items'] = X(2, '0', 'Bread'); b.i['contacts'] = X(2, 'Anna', '', 'a@x', '', 'n'); b.i['events'] = X(2, '2026-12-25', '-', 'E'); b.store(); b.sync()
        for p, get in ((REM, lambda: b.items()), (CON, lambda: b.f('contacts')), (CAL, lambda: b.f('events'))): app(b, p, lambda a: a.pop(1) and None); b.same(b.sync(want=None, DIE='save', **one), 9); b.same(len(get()), 1); b.sync(); b.same(len(get()), 1, p); b.quiet()
        b = B('one of two deleted in both'); b.i['lists'][0]['items'] = X(2, '0', 'Bread'); b.i['contacts'] = X(2, *ANNA); b.store(); b.sync(); st = b.d + '/st'; a = contacts(b.nano('cat', CON, 'save', st)[:-1]); r = reminders(b.nano('load', st, 'cat', REM, 'save', st)[:-1])
        b.i['contacts'].pop(1); b.i['lists'][0]['items'].pop(1); b.store(); b.sync(); a.pop(1); r.pop(1); b.nano('load', st, 'put', CON, contacts_save(a), 'put', REM, reminders_save(r), 'save', st); b.sync(); b.same((len(b.f('contacts')), len(b.items())), (1, 1)); b.quiet()
        b = B('a note changed in both, the helper ends then'); b.i['notes'] = [rec('n', 'list')]; b.store(); b.sync(); a = Notes(b).open(0); b.i['notes'][0]['f'][0] = 'list\niOS'; b.store(); b.sync(); a.type('\nnano')
        b.same(b.sync(want=None, DIE='save'), 9); b.sync(); b.same(b.f('notes'), [['list\niOS\nnano']]); a.type('!'); b.sync(); b.same(b.f('notes'), [['list\niOS\nnano!']]); b.quiet()
        b = B('several at once, the helper ends after each'); b.i['lists'][0]['items'] = [rec('r%d' % k, '0', x) for k, x in enumerate(('Milk', 'Bread', 'Bread', 'Tea'))]; b.store(); b.sync()
        def f(a): a[0][0] = '1'; a.pop(1); a += [['0', 'Eggs'], ['0', 'Eggs'], ['1', 'Salt']]
        app(b, REM, f); n = 0
        while b.sync(want=None, DIE='save', **one) == 9 and n < 9: n += 1
        b.same((b.items(), n), ([['1', 'Milk'], ['0', 'Bread'], ['0', 'Tea'], ['0', 'Eggs'], ['0', 'Eggs'], ['1', 'Salt']], 5 if one else 1)); b.quiet()
    b = B('done, and only its file is left'); b.sync(); app(b, REM, lambda a: a.append(['0', 'Eggs'])); f, = b.left(); t = open(b.d + '/Data.edits/' + f).read(); b.sync(); open(b.d + '/Data.edits/' + f + '.taken', 'w').write(t); b.sync(); b.same(b.items(), [['0', 'Eggs']]); b.quiet()
@case
def kills():
    b = B('the helper ends whenever it asks for the contacts'); b.i['contacts'] = [rec('a', *ANNA)]; b.store(); b.sync(); app(b, CON, lambda a: a.append(['Bad', '1', '', '', ''])); app(b, REM, lambda a: a.append(['0', 'Buy milk'])); Notes(b).new().type('typed'); n = 0
    while b.sync(want=None, DIE='0') and n < 20: n += 1
    b.same((n, b.items(), b.f('notes'), b.left(), b.old()), (9, [['0', 'Buy milk']], [['typed']], [], 1)); b.i['notes'].insert(0, rec('x', 'new in iOS')); b.store(); b.same(b.sync(want='2', DIE='0'), 0); b.same(b.cat('Notes/note1.txt'), 'new in iOS')
    b.sync(want='2'); p = b.d + '/Data.begun'; x = plistlib.load(open(p, 'rb')); x['kind 0']['at'] -= 86400; plistlib.dump(x, open(p, 'wb')); b.same(b.sync(want=None, DIE='0'), 9); b.same(b.sync(want='2', DIE='0'), 0, 'once a day')
    x = plistlib.load(open(p, 'rb')); x['kind 0']['at'] -= 86400; plistlib.dump(x, open(p, 'wb')); b.sync(); b.same((len(b.lines(CON)), os.path.exists(p)), (1, False)); b.quiet()
LONG = 'Gate code 4711. Dog bites. Key is with the neighbour Mrs. Huber, second floor left. Alarm code is 8294 and the PIN is 5530, do not forget.'
ANN = ('Anna', '1', 'a@x', 'Weg 1', 'x')
@case
def again():                            # a field is changed again while the app is open, which has not read what became of the first change
    for text, f, one, two, want in (
            (LONG, 4, lambda s: s.replace(' Dog bites.', ''), lambda s: s.replace('Gate', 'Door'), LONG.replace(' Dog bites.', '').replace('Gate', 'Door')),
            (LONG, 4, lambda s: 'NEW ' + s, lambda s: 'VERY ' + s, 'VERY NEW ' + LONG), ('喜欢喝茶，不喜欢咖啡', 4, lambda s: s + 'ok', lambda s: s + ' yes', '喜欢喝茶，不喜欢咖啡ok yes'),
            ('王小明', 0, lambda s: s + 'x', lambda s: s + 'y', '王小明xy'), ('住在台北市大安區，電話請晚上七點以後打，門鈴壞了，請敲門，密碼是四七一一', 4, lambda s: 'NEW ' + s, lambda s: 'VERY ' + s, 'VERY NEW住在台北市大安區，電話請晚上七點以後打，門鈴壞了，請敲門，密碼是四七一一')):
        for how in ({}, dict(DIE='save'), dict(FAIL='save')):
            b = B('again, %s %s' % (text[:9], how)); r = [*ANN[:4], '']; r[f] = text; b.i['contacts'] = [rec('a', *r)]; b.store(); b.sync(); st = b.d + '/st'; a = contacts(b.nano('cat', CON, 'save', st)[:-1])
            for g in (one, two):
                a[0][f] = g(a[0][f]).encode()[:95].decode(errors='ignore'); b.nano('load', st, 'put', CON, contacts_save(a), 'save', st)
                if how: b.sync(want=None, **how)
                b.sync()
            r[f] = want; b.same(b.f('contacts'), [r]); b.quiet()
@case
def meanwhile():                        # iOS changes something before a change that did not work is tried again
    for how in (dict(FAIL='save'), dict(DIE='4')):
        b = B('meanwhile, %s' % how); b.i['contacts'] = [rec('a', *ANN), rec('b', 'Bob', '2', '', '', '')]; b.i['lists'][0]['items'] = [rec('r', '0', 'Tea')]; b.i['events'] = [rec('e', '2026-12-30', '-', 'Zoo')]; b.store(); b.sync()
        app(b, CON, lambda a: a.pop(0) and None); app(b, REM, lambda a: a.pop(0) and None); app(b, CAL, lambda a: a.pop(0) and None); b.sync(want=None, FAIL='save')
        b.i['contacts'][0]['f'][1] = '9'; b.i['lists'][0]['items'][0]['f'][1] = 'Green tea'; b.i['events'][0]['f'][2] = 'Zoo, 3 pm'; b.store(); b.sync()
        b.same(b.f('contacts'), [['Anna', '9', 'a@x', 'Weg 1', 'x'], ['Bob', '2', '', '', '']], 'a contact'); b.same(b.items(), [['0', 'Green tea']], 'a reminder'); b.same(b.f('events'), [['2026-12-30', '-', 'Zoo, 3 pm']], 'an event'); b.quiet()
    for how in (dict(FAIL='save'), dict(DIE='save')):       # changed here, deleted there: it is made again, once
        b = B('gone meanwhile, %s' % how); b.i['contacts'] = [rec('a', *ANN)]; b.store(); b.sync()
        def f(a): a[0][1] = '77'
        app(b, CON, f); b.sync(want=None, **how); b.i['contacts'] = []; b.store(); b.sync(want=None, DIE='save'); b.sync(); b.same(b.f('contacts'), [['Anna', '77', 'a@x', 'Weg 1', 'x']]); b.quiet()
    b = B('new, and changed in iOS'); b.sync(); app(b, CON, lambda a: a.append(['Zoe', '5', '', '', ''])); b.sync(want=None, DIE='save'); b.i['contacts'][0]['f'][1] = '55'; b.store(); b.sync(); b.same(b.f('contacts'), [['Zoe', '55', '', '', '']]); b.quiet()
    b = B('a note, and a field, changed in iOS after what was typed was saved there, which nobody noted'); b.i['notes'] = [rec('n', 'Milk 茶\nBread')]; b.i['contacts'] = [rec('a', *ANN[:4], '茶 and milk')]; b.store(); b.sync(); a = Notes(b).open(0)
    a.type(' and butter'); app(b, CON, lambda a: a[0].__setitem__(4, a[0][4] + ' a lot')); b.sync(kinds=8, want=None, DIE='save'); b.sync(kinds=1, want=None, DIE='save'); b.same((b.f('notes'), b.f('contacts')[0][4]), ([['Milk 茶\nBread and butter']], '茶 and milk a lot'))
    b.i['notes'][0]['f'][0] = 'Oat milk 茶\nBread and butter\nEggs'; b.i['contacts'][0]['f'][4] = 'Loves 茶 and milk a lot'; b.store(); b.sync(); b.same((b.f('notes'), b.f('contacts')[0][4]), ([['Oat milk 茶\nBread and butter\nEggs']], 'Loves 茶 and milk a lot')); b.quiet()
@case
def two_months():                       # what the nano shows is known for as long as it does
    b = B('two months'); b.i['contacts'] = [rec('a', '王小明', '1', 'a@x', '北京市', '')]; b.store(); b.sync(); st = b.d + '/st'; a = contacts(b.nano('cat', CON, 'save', st)[:-1])
    for day in (30, 61, 61): b.sync(kinds=0, want=None, AFTER=str(day * 86400))
    b.i['contacts'][0]['f'][2] = 'b@x'; b.store(); a[0][1] = '2'; b.nano('load', st, 'put', CON, contacts_save(a), 'save', st); b.sync(AFTER=str(61 * 86400)); b.same(b.f('contacts'), [['王小明', '2', 'b@x', '北京市', '']]); b.quiet()
@case
def far_away():                         # events of days iOS is not asked for
    e = dict(DAYS='2026-01-01 2028-12-31')
    for day in ('2031-05-01', '2020-02-29'):
        b = B('far away, %s' % day); b.i['events'] = [rec('e', '2026-12-30', '-', 'Zoo'), rec('f', day, '-', 'Old')]; b.store(); b.sync(**e); st = b.d + '/st'; a = calendar(b.nano('cat', CAL, 'save', st)[:-1]); b.same(a, [['2026-12-30', '-', 'Zoo']])
        a.append([day, '10:00', 'Party']); b.nano('load', st, 'put', CAL, calendar_save(a), 'save', st); b.sync(want=None, DIE='save', ONE='1', **e); b.sync(**e); b.same(b.f('events'), [['2026-12-30', '-', 'Zoo'], [day, '-', 'Old'], [day, '10:00', 'Party']], 'new')
        a.pop(); b.nano('load', st, 'put', CAL, calendar_save(a), 'save', st); b.sync(**e); b.same(b.f('events'), [['2026-12-30', '-', 'Zoo'], [day, '-', 'Old']], 'deleted'); b.sync(**e); b.same(b.left(), [])
@case
def copies():                           # nothing goes without a copy, and that stays for its time
    b = B('no room for a copy'); b.i['contacts'] = [rec('a', *ANN)]; b.i['notes'] = [rec('n', 'a long and important note')]; b.store(); b.sync(); was = b.i; os.makedirs(b.d + '/Data.old', exist_ok=True); os.chmod(b.d + '/Data.old', 0o555)
    app(b, CON, lambda a: a.pop(0) and None); Notes(b).rm(0); b.sync(want=None); b.same((b.f('contacts'), b.f('notes')), ([list(ANN)], [['a long and important note']]), 'not deleted'); os.chmod(b.d + '/Data.old', 0o755)
    b.sync(); b.same((b.f('contacts'), b.f('notes'), b.old()), ([], [], 2), 'deleted, two copies'); b.quiet()
    b = B('another text'); b.i['notes'] = [rec('n', 'Dear diary, on Monday I met Mr. Smith in the old town.')]; b.store(); b.sync(); a = Notes(b).open(0); a.text = ''; a.write(); a.type('milk, butter, bread and eggs'); b.sync(); b.same((b.f('notes'), b.old()), ([['milk, butter, bread and eggs']], 1)); b.quiet()
    b = B('put aside'); b.i['contacts'] = [rec('a', *ANN)]; b.store(); b.sync(); app(b, CON, lambda a: a.pop(0) and None); p = b.d + '/Data.edits/'
    for x in b.left(): os.utime(p + x, (time.time() - 40 * 86400,) * 2)
    for _ in range(4): b.sync(want=None, FAIL='remove', REFUSE='1')
    b.sync(want=None, AFTER='86400'); b.same([x for x in os.listdir(b.d + '/Data.old') if x.endswith('.change')] != [], True, 'the change is kept'); b.same(b.f('contacts'), [list(ANN)])
@case
def blanks():                           # a change of blanks only, which did not work at first
    for how in ('set', 'save'):
        b = B('blanks, %s' % how); b.i['notes'] = [rec('n', 'Milk Bread')]; b.store(); b.sync(); a = Notes(b).open(0); a.text = 'Milk\nBread'; a.write(); b.sync(want=None, FAIL=how); b.sync(); b.same(b.f('notes'), [['Milk\nBread']]); b.quiet()
@case
def two_places():                       # so much at two places of a note, with other lines between them: these stay as they are
    mid = '王小明住在北京\nZürich, café\n密碼是四七一一'
    for n in (100, 700, 1300):
        for typed in (n, 0):
            b = B('two places, %d %d' % (n, typed)); b.i['notes'] = [rec('n', 'top\n' + 'abcde fghi\n' * (n // 11) + mid + '\nend')]; b.store(); b.sync(); a = Notes(b).open(0); m = a.text[a.text.rindex('fghi\n') + 5:-4]; x = ''.join('new %d\n' % i for i in range(typed // 7)); a.text = 'top\n' + m + '\n' + x + 'end'; a.write(); b.sync()
            b.same(b.f('notes'), [['top\n' + mid + '\n' + x + 'end']]); b.quiet()
def every(b):                           # one of each kind of change
    b.i['contacts'] = [rec('a', *ANNA), rec('w', *WANG)]; b.i['events'] = [rec('1', '2026-12-25', '-', 'One')]
    b.i['lists'][0]['items'] = [rec('m', '0', 'Milk')]; b.i['notes'] = [rec('q', 'two'), rec('p', 'one')]; b.store(); b.sync(); S = lambda k, v: lambda a: a.__setitem__(k, v)
    return [lambda: app(b, CON, lambda a: S(1, '5')(a[0])), lambda: app(b, CON, lambda a: a.append(['N', '', '', '', ''])), lambda: app(b, CON, lambda a: a.pop(1) and None),
            lambda: app(b, CAL, lambda a: a.append(['2027-01-01', '10:00', 'Two'])), lambda: app(b, CAL, lambda a: a.pop(0) and None),
            lambda: app(b, REM, lambda a: S(0, '1')(a[0])), lambda: app(b, REM, lambda a: a.append(['0', 'Bread'])), lambda: b.nano('mkdir', 'Reminders/List 1'),
            lambda: b.nano('cat', 'Notes/note0.txt', 'put', 'Notes/note0.txt', 'one!'), lambda: b.nano('put', 'Notes/note2.txt', 'three'), lambda: b.nano('head', 'Notes/note1.txt', 'rm', 'Notes/note1.txt')]
def plain(i): return {k: sorted(([x['title'], [y['f'] for y in x['items']]] if k == 'lists' else x['f']) for x in v) for k, v in i.items() if k != 'next'}
@parts(2)
def cut_off():
    ref = B('cut off'); n = len(every(ref))
    for k in part(n):
        a = B('ends right after iOS has it, change %d' % k); every(a)[k](); a.sync(); b = B('ends right after iOS has it, change %d' % k); every(b)[k]()
        b.same(b.sync(want=None, DIE='save'), 9); b.same(len(b.left()), 1, 'it is still there'); b.sync(); b.same(plain(b.i), plain(a.i)); b.quiet()
@parts(4)
def refused():
    for k in part(11):
        for what in ('add', 'set', 'remove', 'save', 'list', 'open'):
            b = B('iOS refuses (%s), change %d' % (what, k)); every(b)[k](); was = plain(b.i); n = 0
            while b.left() and n < 5: b.sync(want=None, FAIL=what, REFUSE='1'); n += 1
            b.same(b.left(), [], 'it is given up'); b.sync(); a = B(''); every(a)[k](); a.sync()
            if n > 1: b.same((n, plain(b.i), b.old() > 0), (3, was, True), 'nothing done, the change is kept')
            else: b.same(plain(b.i), plain(a.i))
            b.quiet()
@case
def broken():
    b = B('files that say nothing'); every(b); e = b.d + '/Data.edits/'; os.makedirs(e, exist_ok=True)
    for i, t in enumerate(('', 'N7EDIT1', 'N7EDIT1 1 w 5 5\nNotes/note0.txt\nab', 'N7EDIT1 1 w -2 0\nx\n', 'N7EDIT1 1 w -1 1\nPasswords/x\nq', 'N7EDIT1 1 w -1 2\nNotes/note9.txt\n\xff\xfe')):
        open(e + '%016x' % (i + 1), 'wb').write(t.encode('latin1'))
    was = plain(b.i); b.same(b.cat('Notes/note0.txt'), 'one'); b.sync(want=None); b.same(plain(b.i), was); b.quiet(); os.rename(b.d + '/Data.known', b.d + '/x')
    b.sync(); b.same(plain(b.i), was, 'without Data.known'); b.quiet(); open(b.d + '/Data.known', 'w').write('rubbish'); b.sync(); b.same(plain(b.i), was); b.quiet()
    open(e + '.%016x' % 77, 'w').write('N7EDIT1 1 w 3 4\nNotes/note0.txt\noneone?'); b.same(b.cat('Notes/note0.txt'), 'one?', 'QEMU ended while it changed one')

# ---- any order
@parts(6)
def text():                             # what iOS's text becomes: text.m
    b = B('any text'); a = ['0 350 40 150', '350 700 40 150', '0 1200 25 100000', '0 100 60 300', '0 20 2200 4095', '0 80 1500 100000'][part(6)[0]]
    r = subprocess.run([R + '/text.run', *a.split()], capture_output=True, text=True); global checks; checks += int(re.search(r'(\d+) checks', r.stdout)[1]); b.same((r.returncode, r.stdout.count('WRONG'), r.stderr), (0, 0, ''), r.stdout[:2000])
@parts(8)
def typing():                           # the notes app is used while iOS changes notes: nothing that was written gets lost, or is there twice
    for seed in part(SEEDS):
        rnd = random.Random(seed); b = B('typing, %d' % seed); n = [0]; W = ['tea ', '茶', 'Zürich ', '王小明', 'x ', '\n', '。', '😀 ', 'long word ', 'é ', '1 ']
        def t(c): n[0] += 1; return '%s%d%s' % (c[0], n[0], c[1])
        toks = lambda x: re.findall(r'<\d+>|\{\d+\}', x); every = lambda: [toks(x[0]) for x in b.f('notes')]; must = set(); gone = set()
        def text(k): return ''.join(rnd.choice(W) + (t('{}') + ' ' if rnd.random() < .1 else '') for _ in range(k)) + t('{}')
        b.i['notes'] = [rec('n%d' % k, text(rnd.choice((3, 20, 1500) if k == 0 and seed % 2 else (3, 20)))) for k in range(4)]; b.store(); b.sync(); a = Notes(b); must.update(*every()); last = every()
        def known(x): return set(toks(x)).union(*(l for l in last if '[...]' in x and set(l) & set(toks(x))))     # what goes with it when it is deleted on the nano
        def ios():
            l = b.i['notes']; o = rnd.random()
            if o < .2 or not l: l.insert(0, rec('i%d' % n[0], text(4)))
            elif o < .3: x = l.pop(rnd.randrange(len(l))); gone.update(toks(x['f'][0]))
            else: x = rnd.choice(l)['f']; at = [0] + [m.end() for m in re.finditer(r'[ \n>}王小明茶。]', x[0])] + [len(x[0])]; at = rnd.choice(at); x[0] = x[0][:at] + t('{}') + rnd.choice((' ', '\n', '')) + x[0][at:]
            b.store(); must.update(*every())
        def nano():
            o = rnd.random()
            if a.id is None:
                if o < .2: a.new()
                elif o < .3 and a.ids: i = rnd.choice(a.ids); x = b.nano('load', a.st, 'cat', a.p(i)); gone.update(() if a.rm(i) else known(x))
                elif o < .4: a.scan()
                elif a.ids: a.open(rnd.choice(a.ids))
            elif o < .1: gone.update(known(a.text)); a.rm()
            elif o < .25: a.back()
            else:
                x = a.text; at = rnd.choice([0, len(x), len(x)] + [m.end() for m in re.finditer(r'[ \n>}]', x)])
                if o < .4: at0 = max([0] + [m.end() for m in re.finditer(r'[ \n>}]', x) if m.end() < at]); gone.update(toks(x) if '[...' in x[at0:at] else toks(x[at0:at])); a.text = x[:at0] + x[at:]; a.write()
                else: x = t('<>'); a.type(x + rnd.choice((' ', '\n', '')), at); must.add(x)
        for _ in range(40):
            o = rnd.random()
            if o < .2: ios()
            elif o < .8: nano()
            else: b.sync(want=None, **rnd.choice(({}, {}, {}, {}, dict(FAIL='save'), dict(FAIL='add'), dict(DIE='save'), dict(DIE='3')))); b.sync() if rnd.random() < .7 else None; last = every()
            must -= gone
        b.sync(); b.quiet(); l = every(); have = {x for y in l for x in y}; b.same(sorted(must - have), [], 'lost'); b.same([y for y in l if len(y) != len(set(y))], [], 'twice in one note')
        c = Notes(b); b.same(sorted(set(toks(''.join(c.open(i).text for i in list(c.ids)))) - have), [], 'on the nano only')
@parts(8)
def anything():
    for seed in part(SEEDS):
        rnd = random.Random(seed); b = B('anything, %d' % seed); W = ['tea', '茶', 'Zürich', 'a b', '王', 'x', 'long ' * 30, 'z|z', 'é', '😀 k']; n = [0]
        def w(): n[0] += 1; return '%s %d' % (rnd.choice(W), n[0])
        b.i['contacts'] = [rec('c%d' % k, w(), w(), w(), w(), w()) for k in range(4)]; b.i['events'] = [rec('e%d' % k, '2026-12-%02d' % (k + 1), '-', w()) for k in range(4)]
        b.i['lists'][0]['items'] = [rec('r%d' % k, '0', w()) for k in range(4)]; b.i['notes'] = [rec('n%d' % k, w() + '\n' + w()) for k in range(4)]; b.store(); b.sync(); st = b.d + '/st'; b.nano('save', st); mem = {}
        must = set(); toks = lambda *f: set(re.findall(r'\b[NC]\d+', ' '.join(f)))     # what was typed, and nobody has deleted or changed since
        def ios():
            k = rnd.choice(('contacts', 'events', 'items', 'notes')); l = b.i['lists'][0]['items'] if k == 'items' else b.i[k]; f = {'contacts': rnd.randrange(5), 'events': 2, 'items': 1, 'notes': 0}[k]; o = rnd.random()
            if o < .3 or not l: l.insert(0 if k == 'notes' else len(l), rec('i%d' % n[0], *{'contacts': [w(), '', '', '', ''], 'events': ['2026-12-30', '10:00', w()], 'items': ['0', w()], 'notes': [w()]}[k]))
            elif o < .5: must.difference_update(toks(*l.pop(rnd.randrange(len(l)))['f']))
            else: x = rnd.choice(l)['f']; must.difference_update(toks(x[f])); x[f] = w()
            b.store()
        def nano():
            p = rnd.choice((CON, CAL, REM, 'note'))
            if p == 'note':
                a = [x for x in b.nano('ls', 'Notes').split('\n') if x]; q = 'Notes/' + (rnd.choice(a) if a else 'note0.txt'); o = rnd.random()
                if o < .3: b.nano('load', st, 'put', 'Notes/note%d.txt' % (max([int(x[4:-4]) for x in a] or [-1]) + 1), 'new %d' % n[0], 'save', st)
                elif o < .45 and a: b.nano('load', st, 'head', q, 'rm', q, 'save', st)
                elif a: t = b.nano('load', st, 'cat', q, 'save', st)[:-1]; i = rnd.randrange(len(t) + 1); b.nano('load', st, 'put', q, t[:i] + '<%d>' % n[0] + t[i:], 'save', st)
                n[0] += 1; return
            load, save = APP.get(p, (reminders, reminders_save))
            if p not in mem or rnd.random() < .5: mem[p] = load(b.nano('load', st, 'cat', p, 'save', st)[:-1])
            a = mem[p]; o = rnd.random(); n[0] += 1
            if o < .35 or not a: a.append({CON: ['N%d' % n[0], '', '', '', ''], CAL: ['2027-01-01', '-', 'N%d' % n[0]], REM: ['0', 'N%d' % n[0]]}[p]); must.add('N%d' % n[0])
            elif o < .55 or p == CAL: must.difference_update(toks(*a.pop(rnd.randrange(len(a)))))
            elif p == CON: x = rnd.choice(a); f = rnd.randrange(5); must.difference_update(toks(x[f])); x[f] = 'C%d' % n[0]; must.add(x[f])
            else: x = rnd.choice(a); x[0] = '10'[int(x[0])]
            b.nano('load', st, 'put', p, save(a), 'save', st)
        for _ in range(25): o = rnd.random(); ios() if o < .3 else nano() if o < .75 else b.sync()
        b.sync(); b.quiet(); b.same(len(calendar(b.cat(CAL))), len(b.i['events'])); have = re.findall(r'\b[NC]\d+', ' '.join(x for k in (b.f('contacts'), b.f('events'), b.items()) for r in k for x in r))
        b.same(sorted(must - set(have)), [], 'lost'); b.same(sorted(x for x in set(have) if have.count(x) > 1), [], 'twice')
        b.same(len(b.nano('ls', 'Notes').split()), len(b.i['notes'])); b.same(len(contacts(b.cat(CON))), len(b.i['contacts'])); b.same(len(reminders(b.cat(REM))), len(b.items()))

if 'PART' in os.environ:
    f = [f for f in cases if f.__name__ == only[0]][0]; f(); print('%d checks, %d wrong' % (checks, bad)); sys.exit(bad != 0)
jobs = [(f, k) for f in sorted(cases, key=lambda f: -f.parts) for k in range(f.parts) if not only or f.__name__ in only]; now = {}; out = {}
os.makedirs(ROOT, exist_ok=True)
while jobs or now:
    while jobs and len(now) < int(os.environ.get('JOBS', 5)):
        f, k = jobs.pop(0); d = '%s/%s.%d' % (ROOT, f.__name__, k)
        now[subprocess.Popen([sys.executable, '-B', __file__, d, f.__name__], env={**os.environ, 'PART': '%d/%d' % (k, f.parts)}, stdout=open(d + '.txt', 'w'), stderr=subprocess.STDOUT)] = f, d, time.time()
    time.sleep(.05)
    for p in [p for p in now if p.poll() is not None]:
        f, d, t = now.pop(p); text = open(d + '.txt').read(); m = re.search(r'(\d+) checks, (\d+) wrong\n$', text); a = out.setdefault(f, []); a.append((int(m[1]) if m else 0, int(m[2]) if m else 1, time.time() - t))
        if p.returncode: print(text[-3000:])
        if len(a) == f.parts: print('%-14s %s %6d checks %5.1f s' % (f.__name__, 'WRONG' if sum(x[1] for x in a) else 'ok   ', sum(x[0] for x in a), sum(x[2] for x in a))); sys.stdout.flush()
checks, bad = (sum(x[k] for a in out.values() for x in a) for k in (0, 1)); print('%d checks, %d wrong' % (checks, bad)); sys.exit(bad != 0)
