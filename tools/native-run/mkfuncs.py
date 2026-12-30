#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""mkfuncs.py OS.BIN SITES.txt HINTS.bin [again]

Add the code that mksites.py could not see to HINTS.bin.

mksites.py follows the code from what one cold boot executed, so a function
that only a pointer leads to (a C++ method, a painter picked from a table)
has no instruction starts in the hints. The engine then cannot merge a
16-bit device access there with the instruction before it, and every such
access stays a Mach exception, ~100 us on the A4: the software blend loops
at 0x08586c00 and 0x085879e4 took up to 0.4 s for one icon.

Roots are the Thumb pointers in the image (aligned words, bit 0 set) that
lead to a "push {.., lr}", the cases of the switches (tbb, tbh) in the code
that is known, then every function those call, then functions that start in
what is still a gap. Each function is decoded on its own; one
whose instructions overlap each other, or those of the trace, is dropped,
and of two that overlap each other both are. Only starts are added: branch
targets already come from every halfword.

Prints the privileged instructions in the new code that SITES.txt does not
list. They are not added here: look at them first.

To run it on its own output, say "again": the gaps that are left then are
mostly data, so it leaves them alone.
"""
import collections, re, struct, sys
from hintcheck import unsafe_starts

osbin, sites_path, hints_path = sys.argv[1:4]
IMG_BASE = 0x07fffc00           # file offset 0 of the decrypted image
BASE = 0x08000000
img = open(osbin, 'rb').read()[BASE - IMG_BASE:]
hints = bytearray(open(hints_path, 'rb').read())
magic, exec_lo, exec_hi, nbits = struct.unpack_from('<4sIII', hints, 0)
assert magic == b'NRH1' and exec_lo == BASE
LIMIT = exec_hi - BASE

# the decoder is mksites.py's
src = open(sys.path[0] + '/mksites.py').read()
def part(a, b):
    exec(src[src.index(a):src.index(b)], globals())
part('def hw(o):', 'LIMIT = exec_hi')
part('def tb_targets(a):', 'while work:')
part('def sensitive_enc(', 'nreach = 0')


def start(a):
    i = (a - exec_lo) >> 1
    return hints[16 + (i >> 3)] >> (i & 7) & 1


def hw_at(a):
    return hw(a - BASE)


def push_lr(a):
    """is there a "push {.., lr}" at a?"""
    if not exec_lo <= a < exec_hi - 4:
        return False
    h = hw(a - BASE)
    return (h & 0xff00) == 0xb500 or \
        (h == 0xe92d and hw(a + 2 - BASE) & 0xe000 == 0x4000)


known = {}                      # start -> length, from mksites.py
for a in range(exec_lo, exec_hi, 2):
    if start(a):
        known[a] = 0
for a in known:                 # ARM code: every other halfword is no start
    known[a] = 4 if hw(a - BASE) >= 0xe800 else 2
inside = {a + 2 for a, n in known.items() if n == 4}


SVCS = (0x46, 0x47, 0x0a)       # what the OS's svc handler knows


def decode(f):
    """-> ({addr: length}, {functions called}) of the Thumb function f, or
    None if it is not one"""
    ins, calls, left, work = {}, set(), {}, [f]
    while work:
        a = work.pop()
        while a not in ins:
            if not exec_lo <= a < exec_hi - 4:
                return None
            if a in known:
                break           # joins code that is known (a shared tail)
            o = a - BASE
            h = hw(o)
            ln, targets, falls = thumb_step(a)
            if a in inside or 0xde00 <= h < 0xdf00 or \
                    (ln == 4 and (a + 2 in ins or a + 2 in known)) or \
                    ins.get(a - 2) == 4 or \
                    (h & 0xff00 == 0xdf00 and h & 0xff not in SVCS) or \
                    h & 0xffd0 in (0xe810, 0xe990) or \
                    h & 0xffdf in (0xe80d, 0xe98d):     # rfe, srs
                return None
            ins[a] = ln
            cond = left.pop(a, 0)
            if ln == 2 and (h & 0xff00) == 0xbf00 and h & 15:
                cond = it_count(h) + 1
            link = ln == 4 and (hw(o + 2) & 0xd000) in (0xd000, 0xc000)
            for t, thumb in targets:
                if link or (ln == 4 and not falls and push_lr(t)):
                    if thumb:
                        calls.add(t)        # a call, or a tail call
                else:
                    work.append(t)
            if ln == 4 and h == 0xe8df and (hw(o + 2) & 0xffe0) == 0xf000:
                # (a zero is the byte that pads the table, not a case)
                work += [t for t in tb_targets(a) if t != a + 4]
            if cond > 1:
                left[a + ln] = cond - 1
                falls = True
            if not falls:
                break
            a += ln
    return ins, calls


memo = {}
def fn(f):
    if f not in memo:
        memo[f] = decode(f)
    return memo[f]


def close(roots, bad):
    """every function reached from roots without going through a bad one"""
    seen, work = {}, list(roots)
    while work:
        f = work.pop()
        if f in seen or f in bad or f in known or not exec_lo <= f < exec_hi:
            continue
        r = fn(f)
        if r is None:
            bad.add(f)
            continue
        seen[f] = r[0]
        work += r[1]
    return seen


def settle(roots, bad):
    while True:
        funcs = close(roots, bad)
        owner = collections.defaultdict(list)
        for f, ins in funcs.items():
            for a in ins:
                owner[a].append(f)
        clash = set()
        for f, ins in funcs.items():
            for a, n in ins.items():
                if n == 4 and a + 2 in owner:
                    clash.add(f)
                    clash.update(owner[a + 2])
        if not clash:
            return funcs, owner
        bad |= clash


def cases(a):
    """the code the tbb / tbh at a leads to, if the "cmp rm, #n" and the
    branch past the table that give its length are right before it"""
    h, rm, i = hw(a + 2 - BASE), hw(a + 2 - BASE) & 15, a - 2 - BASE
    n = None
    for _ in range(5):
        c = hw(i)
        if c & 0xff00 == 0x2800 | rm << 8 and rm < 8:
            b = hw(i + 2)
            n = {0xd200: 0, 0xd800: 1}.get(b & 0xff00) if b < 0xe800 else \
                {0xf080: 0, 0xf200: 1}.get(b & 0xfbc0)
            n = None if n is None else (c & 0xff) + n
            break
        i -= 2
    if not n:
        return []
    out = []
    for k in range(n):
        e = hw(a + 4 + 2 * k - BASE) if h & 0x10 else img[a + 4 + k - BASE]
        if 2 * e < (2 * n if h & 0x10 else n):
            return []                   # into the table: not one
        out.append(a + 4 + 2 * e)
    return out


roots = set()
for a in known:                 # what the known code's tables lead to
    if hw(a - BASE) == 0xe8df and hw(a + 2 - BASE) & 0xffe0 == 0xf000:
        roots.update(cases(a))
print(f'{len(roots)} cases of switches in known code')
for o in range(0, len(img) - 3, 4):
    w = wd(o)
    if w & 1 and push_lr(w - 1):
        roots.add(w - 1)
bad = set()
funcs, owner = settle(roots, bad)
print(f'{len(known)} starts known; {len(roots)} pointers to functions; '
      f'{len(funcs)} new functions, {len(owner)} instructions, '
      f'{len(bad)} dropped')

# Functions that nothing decoded so far points at: a prologue in a gap, not
# further behind the code before it than a literal pool is long. (Without
# that rule the constant data in the middle of the image yields hundreds.)
gaps, covered, last = set(), set(owner), 0
for a in range(exec_lo, exec_hi - 4, 2) if sys.argv[4:] != ['again'] else ():
    if a in known or a in covered:
        last = a
    elif a not in inside and a not in bad and a - last <= 0x400 and \
            push_lr(a):
        r = fn(a)
        # a real one has more than a few instructions, and calls functions;
        # ARM code read as Thumb is every other halfword a b.n
        if r and len(r[0]) >= 8 and all(
                c in known or c in funcs or push_lr(c) for c in r[1]) and \
                sum(0xe000 <= hw(i - BASE) < 0xe800 for i in r[0]) * 4 <= \
                len(r[0]):
            gaps.add(a)
            covered.update(r[0])
            last = a
funcs, owner = settle(roots | gaps, bad)
print(f'with {len(gaps)} from gaps: {len(funcs)} functions, '
      f'{len(owner)} instructions, {len(bad)} dropped')

for a in owner:
    i = (a - exec_lo) >> 1
    hints[16 + (i >> 3)] |= 1 << (i & 7)

# No start may lie in a literal or a jump table that the code uses: the
# engine puts a branch over an instruction next to a device access, and one
# over the end of a table sent the OS to a wrong address, seconds or hours
# later (IRAM 0x22000974, the clock set-up, after a reboot).
nbad = 0
for a in unsafe_starts(hw_at, exec_lo, exec_hi, start):
    i = (a - exec_lo) >> 1
    hints[16 + (i >> 3)] &= ~(1 << (i & 7))
    nbad += 1
print(f'{nbad} starts taken back: in literals or jump tables')

# Nor in OS code that the NanoApps loader of this firmware replaces, at boot
# or when Settings is opened for the first time. The image does not say what
# is there then, and the loader leaves a function alone whose first bytes are
# not the original ones.
for a, n in ((0x0819c1d4, 112), (0x08215600, 16), (0x08215684, 16),
             (0x08241750, 16), (0x082b2bd6, 28), (0x08409e86, 16),
             (0x084a27f6, 16), (0x084a9adc, 16), (0x084df4c4, 40)):
    for i in range((a - exec_lo) >> 1, (a + n - exec_lo) >> 1):
        hints[16 + (i >> 3)] &= ~(1 << (i & 7))
open(hints_path, 'wb').write(hints)

listed = {int(l.split()[1], 16) for l in open(sites_path) if l[0] == 'S'}
for a in sorted(owner):
    n = 4 if hw(a - BASE) >= 0xe800 else 2
    e = hw(a - BASE) if n == 2 else hw(a - BASE) << 16 | hw(a + 2 - BASE)
    if sensitive_enc(e, n, True) and a not in listed:
        print(f'not in the site list: {a:#010x} {e:#x} in {owner[a][0]:#010x}')
