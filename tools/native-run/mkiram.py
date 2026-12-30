#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""mkiram.py OS.BIN SITES.txt HINTS.bin

Add RetailOS's IRAM code to the native-run inputs that mksites.py made.

RetailOS copies 0x1640 bytes from its image (0x08970740) to IRAM
(0x22000000) at boot: exception vectors, a stack, then Thumb functions with
a few ARM long-branch veneers. Until now IRAM ran on TCG, and every jump
from native code into it was a Mach exception (about 0.2 ms on the A4).
The code part (0x22000200-0x22001640) has six sensitive instructions, all
svc 70 (five Thumb, one ARM); everything else runs unchanged.

Writes into SITES.txt (replacing an earlier run of this script):
  I <lo> <hi>      second native-executable range
  S ...            the svc sites (src t: checked by hand, see below)
and appends a second hint block (NRH1, same layout as mksites.py) for
[lo, hi) to HINTS.bin: instruction starts, following the code from every
pointer to it in the image, and branch targets from every halfword that
decodes as a direct branch (over-approximate, as in mksites.py).

(The starts came from a linear sweep before, which takes jump tables and
literals for code. The engine then put a branch over the end of the table at
0x22000974, and the OS went to a wrong address when it set up its clocks
after a reboot.)
"""
import struct, sys
from hintcheck import data_words, unsafe_starts

osbin, sites_path, hints_path = sys.argv[1:4]
IMG_BASE = 0x07fffc00           # file offset 0 of the decrypted image
SRC = 0x08970740                # IRAM copy in the image
IRAM = 0x22000000
LO, HI = IRAM + 0x200, IRAM + 0x1640
# ARM code inside the range: the function that goes to standby, long-branch
# veneers and one small function. (Without the first one here its words were
# starts of Thumb instructions, the engine put a branch of its own over two
# of its calls, and the OS did not wake from standby.)
ARM = [(0x22000734, 0x220007cc), (0x22000eb8, 0x22000f20),
       (0x22000f24, 0x22000fac), (0x22001448, 0x22001474)]
# svc 70: five Thumb (each after "mov.w ip, #n") and one ARM
SVC = [(0x2200043a, 2, 1, 0xdf46), (0x2200049a, 2, 1, 0xdf46),
       (0x22000554, 2, 1, 0xdf46), (0x220005ce, 2, 1, 0xdf46),
       (0x220006d2, 2, 1, 0xdf46), (0x2200144c, 4, 0, 0xef000046)]

img = open(osbin, 'rb').read()
code = img[SRC - IMG_BASE: SRC - IMG_BASE + (HI - IRAM)]


def hw(a):
    return struct.unpack_from('<H', code, a - IRAM)[0]


def wd(a):
    return struct.unpack_from('<I', code, a - IRAM)[0]


def in_arm(a):
    return any(lo <= a < hi for lo, hi in ARM)


for a, ln, t, enc in SVC:
    got = hw(a) if ln == 2 else wd(a)
    assert got == enc, (hex(a), hex(got))
    if t:
        assert (hw(a - 4), hw(a - 2) & 0xfff0) == (0xf04f, 0x0c00), hex(a)

nbits = (HI - LO) // 2
start = bytearray((nbits + 7) // 8)
target = bytearray((nbits + 7) // 8)


def setbit(bm, a):
    if LO <= a < HI:
        i = (a - LO) // 2
        bm[i >> 3] |= 1 << (i & 7)


def sx(v, bits):
    return v - (1 << bits) if v >> (bits - 1) else v


# the decoder is mksites.py's, for addresses in IRAM
flow = {'img': code, 'BASE': IRAM, 'struct': struct}
src = open(sys.path[0] + '/mksites.py').read()
for p, q in (('def hw(o):', 'LIMIT = exec_hi'),
             ('def tb_targets(a):', 'while work:')):
    exec(src[src.index(p):src.index(q)], flow)

work, seen, cond, data = [], set(), {}, set()
for lo, hi in ARM:
    for a in range(lo, hi, 4):
        setbit(start, a)
        w = wd(a)
        if w == 0xe51ff004:                 # ldr pc, [pc, #-4]: a veneer
            w = wd(a + 4)
            work += [w & ~1] if w & 1 and LO <= w < HI else []
        elif w >> 24 in (0xfa, 0xfb):       # blx
            work.append(a + 8 + sx(w & 0xffffff, 24) * 4 + (w >> 23 & 2))
        elif w & 0x0f7f0000 == 0x051f0000:  # ldr rt, [pc, #n]: a literal
            t = a + 8 + (w & 0xfff if w >> 23 & 1 else -(w & 0xfff))
            data.update((t, t + 2))
    data.update(range(lo, hi, 2))           # nothing more to find there
for o in range(4, len(img) - 3, 4):
    # the functions the OS calls: the address in a veneer of the image
    w = struct.unpack_from('<I', img, o)[0]
    if w & 1 and LO <= w < HI and not in_arm(w - 1) and \
            struct.unpack_from('<I', img, o - 4)[0] == 0xe51ff004:
        work.append(w & ~1)


def follow():
    while work:
        a = work.pop()
        while a not in seen and LO <= a < HI and not in_arm(a):
            assert a - 2 not in seen or hw(a - 2) < 0xe800, hex(a)
            seen.add(a)
            setbit(start, a)
            ln, targets, falls = flow['thumb_step'](a)
            left = cond.pop(a, 0)
            if ln == 2 and hw(a) >> 8 == 0xbf and hw(a) & 15:
                left = flow['it_count'](hw(a)) + 1
            work.extend(t for t, thumb in targets if thumb)
            if hw(a) == 0xe8df and hw(a + 2) & 0xffe0 == 0xf000:
                work.extend(t for t in flow['tb_targets'](a) if t != a + 4)
            data.update(range(a, a + ln, 2))
            for d, n in data_words(hw, a, HI):
                data.update(range(d & ~1, d + n, 2))
            if left > 1:                    # in an IT block: may be skipped
                cond[a + ln] = left - 1
                falls = True
            if not falls:
                break
            a += ln


follow()
more = []
for a in range(LO, HI, 2):
    # What is left between the functions and their literals is functions as
    # well, called by way of a pointer. Upwards: a function comes before its
    # literals. (A zero is padding.)
    if a not in data and hw(a):
        more.append(a)
        work.append(a)
        follow()
print('functions only a pointer leads to:', ' '.join(f'{a:#x}' for a in more))
bad = unsafe_starts(hw, LO, HI,
                    lambda a: start[(a - LO) >> 4] >> ((a - LO) >> 1 & 7) & 1)
assert not bad, [hex(a) for a in sorted(bad)]


for a in range(LO, HI - 4, 2):
    h1, pc, t = hw(a), a + 4, None
    if in_arm(a):
        continue
    if 0xd000 <= h1 < 0xde00:
        t = pc + sx(h1 & 0xff, 8) * 2
    elif 0xe000 <= h1 < 0xe800:
        t = pc + sx(h1 & 0x7ff, 11) * 2
    elif (h1 & 0xf500) == 0xb100:
        t = pc + (((h1 >> 9) & 1) << 6 | ((h1 >> 3) & 0x1f) << 1)
    elif 0xf000 <= h1 < 0xf800:
        h2 = hw(a + 2)
        s_, j1, j2 = (h1 >> 10) & 1, (h2 >> 13) & 1, (h2 >> 11) & 1
        if (h2 & 0xd000) in (0x9000, 0xd000):                   # b.w / bl
            imm = (s_ << 24) | ((~(j1 ^ s_) & 1) << 23) | \
                  ((~(j2 ^ s_) & 1) << 22) | ((h1 & 0x3ff) << 12) | \
                  ((h2 & 0x7ff) << 1)
            t = pc + sx(imm, 25)
        elif (h2 & 0xd000) == 0x8000 and (h1 & 0x0380) != 0x0380:  # b<c>.w
            imm = (s_ << 20) | (j2 << 19) | (j1 << 18) | \
                  ((h1 & 0x3f) << 12) | ((h2 & 0x7ff) << 1)
            t = pc + sx(imm, 21)
    if t is not None:
        setbit(target, t)
for lo, hi in ARM:                      # ARM b / bl targets
    for a in range(lo, hi, 4):
        w = wd(a)
        if (w & 0x0e000000) == 0x0a000000 and (w >> 28) != 0xf:
            setbit(target, a + 8 + sx(w & 0xffffff, 24) * 4)

MARK = '# iram (mkiram.py)'
lines = [l for l in open(sites_path) if not l.startswith(MARK) and
         not l.startswith('I ') and
         not (l.startswith('S 0x22') and l.rstrip().endswith(' t'))]
lines.append(f'{MARK}\n')
lines.append(f'I {LO:#x} {HI:#x}\n')
for a, ln, t, enc in SVC:
    lines.append(f'S {a:#010x} {ln} {t} {enc:#x} t\n')
open(sites_path, 'w').writelines(lines)

h = open(hints_path, 'rb').read()
mg, lo, hi, nb = struct.unpack_from('<4sIII', h)
first = 16 + 2 * ((nb + 7) // 8)
h = h[:first] + struct.pack('<4sIII', b'NRH1', LO, HI, nbits) + \
    bytes(start) + bytes(target)
open(hints_path, 'wb').write(h)
print(f'IRAM {LO:#x}-{HI:#x}: {len(SVC)} sites, {len(seen)} Thumb instructions, '
      f'hints {len(h) - first} bytes')
