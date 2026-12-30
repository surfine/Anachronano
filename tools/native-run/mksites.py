#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""mksites.py INASM OS.BIN OUT.txt OUT.hints

Turn a Mac QEMU `-d in_asm` trace of a cold boot (the blocks RetailOS really
executed) into the patch input for the native-run engine:

  OUT.txt    one line per sensitive instruction inside the OS image:
               S <addr> <len> <thumb> <encoding> <src>
             plus the configuration lines the engine verifies before use:
               X <exec_lo> <exec_hi>         native-executable range
               V <lazy_vfp_switch_fn>        RetailOS lazy VFP switch
  OUT.hints  two bitmaps, one bit per halfword of [exec_lo, exec_hi):
             instruction starts, then branch targets (block starts and
             direct-branch operands). Used to decide whether a 16-bit Thumb
             site may be merged with its neighbour into one 4-byte branch.

The engine classifies each encoding itself; this script only says where the
instructions are. src: t = seen in the trace, s = static scan (not executed
in the trace; found by pattern, see below).
"""
import re, struct, sys

inasm, osbin, out_txt, out_hints = sys.argv[1:5]
BASE = 0x08000000
img = open(osbin, 'rb').read()

ins = {}            # addr -> (hex, mnemonic, ops)
starts = set()      # block starts
newblock = False
rx = re.compile(r'0x([0-9a-f]{8}):\s+((?:[0-9a-f]{8})|(?:[0-9a-f]{4}(?: [0-9a-f]{4})?))\s+(\S+)\s*(.*)')
for line in open(inasm):
    if line.startswith('IN:'):
        newblock = True
        continue
    m = rx.match(line)
    if not m:
        continue
    a = int(m.group(1), 16)
    ins[a] = (m.group(2), m.group(3), m.group(4).strip())
    if newblock:
        starts.add(a)
        newblock = False

os_ins = {a: v for a, v in ins.items() if BASE <= a < BASE + len(img)}
exec_lo = BASE
exec_hi = (max(os_ins) + 0x1000 + 0xfff) & ~0xfff
print(f'{len(os_ins)} traced OS instructions, exec range {exec_lo:#x}-{exec_hi:#x}')

def is_thumb(h):
    return len(h) != 8          # "df46" / "f3ef 8100" vs "e10f0000"

def sensitive(h, mn, ops):
    if mn.startswith('svc'): return True
    if mn.startswith(('cps', 'mrs', 'msr', 'wfi', 'rfe', 'srs')): return True
    if mn.startswith('eret'): return True      # Thumb subs pc, lr, #0
    if len(h) == 8:                           # ARM: flag-setting op into pc
        w = int(h, 16)
        if (w >> 28) != 0xf and (w & 0x0c10f000) == 0x0010f000 and (w & 0x02000090) != 0x90:
            return True
    if mn.startswith(('mcr', 'mrc')): return True
    if mn.startswith(('vmrs', 'vmsr')): return 'fpscr' not in ops
    if mn.startswith(('subs', 'movs')) and ops.startswith('pc'): return True
    if mn.startswith(('ldm', 'stm', 'pop', 'push')) and '^' in ops: return True
    return False

sites = {}
for a, (h, mn, ops) in os_ins.items():
    if a >= exec_hi or not sensitive(h, mn, ops):
        continue
    t = is_thumb(h)
    enc = int(h.replace(' ', ''), 16)
    ln = 2 if (t and len(h) == 4) else 4
    # the image must still hold what the trace executed
    o = a - BASE
    if t:
        got = struct.unpack_from('<H', img, o)[0]
        if ln == 4:
            got = (got << 16) | struct.unpack_from('<H', img, o + 2)[0]
    else:
        got = struct.unpack_from('<I', img, o)[0]
    # 'r': the image differs (code written at run time); the engine holds
    # that page non-executable until the expected bytes show up
    sites[a] = (ln, int(t), enc, 't' if got == enc else 'r')

# ---------------------------------------------------------------------------
# Static reachability. The trace only holds what one boot executed; a
# privileged instruction on any other path (cpsid in an error branch, say)
# would run in host user mode, where the CPU quietly ignores it. So follow
# the code from every traced instruction: fall through, both sides of every
# conditional branch, every direct call target.
def hw(o):
    return struct.unpack_from('<H', img, o)[0]
def wd(o):
    return struct.unpack_from('<I', img, o)[0]
def sx(v, bits):
    return v - (1 << bits) if v >> (bits - 1) else v

LIMIT = exec_hi - BASE
reach = {}                  # addr -> (len, thumb)
work = [(a, is_thumb(h)) for a, (h, mn, ops) in os_ins.items()]
it_left = {}                # addr -> instructions of an IT block still to come
def tb_targets(a):
    """targets of the tbb / tbh [pc, rm] at a: the table runs up to the
    lowest target (over-approximate by the padding byte)"""
    o = a - BASE
    half = hw(o + 2) & 0x10
    tab = a + 4; lo = None; out = []; i = 0
    while i < 1024 and (lo is None or tab + (i * 2 if half else i) < lo):
        to = tab - BASE + (i * 2 if half else i)
        if to + 2 > len(img):
            break
        e = hw(to) if half else img[to]
        t = tab + 2 * e
        out.append(t)
        if e:
            lo = t if lo is None else min(lo, t)
        i += 1
    return out

def thumb_step(a):
    """-> (len, [(target, thumb)], falls_through)"""
    o = a - BASE
    h1 = hw(o)
    if h1 < 0xe800:
        ln = 2
        if 0xd000 <= h1 < 0xde00:
            return ln, [(a + 4 + sx(h1 & 0xff, 8) * 2, True)], True
        if 0xde00 <= h1 < 0xdf00:
            return ln, [], False                     # udf
        if 0xe000 <= h1 < 0xe800:
            return ln, [(a + 4 + sx(h1 & 0x7ff, 11) * 2, True)], False
        if (h1 & 0xf500) == 0xb100:
            return ln, [(a + 4 + ((((h1 >> 9) & 1) << 6) | (((h1 >> 3) & 0x1f) << 1)), True)], True
        if (h1 & 0xff80) == 0x4700:
            return ln, [], False                     # bx
        if (h1 & 0xff00) == 0xbd00:
            return ln, [], False                     # pop {.., pc}
        if (h1 & 0xff00) in (0x4600, 0x4400) and ((h1 >> 4) & 8 | (h1 & 7)) == 15:
            return ln, [], False                     # mov / add pc
        if (h1 & 0xff00) == 0xbe00:
            return ln, [], False                     # bkpt
        return ln, [], True
    ln = 4
    h2 = hw(o + 2)
    if 0xf000 <= h1 < 0xf800 and (h2 & 0x8000):
        s_ = (h1 >> 10) & 1; j1 = (h2 >> 13) & 1; j2 = (h2 >> 11) & 1
        big = (s_ << 24) | ((~(j1 ^ s_) & 1) << 23) | ((~(j2 ^ s_) & 1) << 22) | ((h1 & 0x3ff) << 12) | ((h2 & 0x7ff) << 1)
        k = h2 & 0xd000
        if k == 0x9000:
            return ln, [(a + 4 + sx(big, 25), True)], False            # b.w
        if k == 0xd000:
            return ln, [(a + 4 + sx(big, 25), True)], True             # bl
        if k == 0xc000:
            return ln, [(((a + 4) & ~3) + sx(big & ~1, 25), False)], True  # blx
        if k == 0x8000 and (h1 & 0x0380) != 0x0380:
            imm = (s_ << 20) | (j2 << 19) | (j1 << 18) | ((h1 & 0x3f) << 12) | ((h2 & 0x7ff) << 1)
            return ln, [(a + 4 + sx(imm, 21), True)], True             # b<cond>.w
        if h1 == 0xf3de and (h2 & 0xff00) == 0x8f00:
            return ln, [], False                                       # eret
        return ln, [], True
    if (h1 & 0xfff0) == 0xe8d0 and (h2 & 0xffe0) == 0xf000:
        return ln, [], False                         # tbb / tbh
    if (h1 & 0xffd0) in (0xe890, 0xe910) and (h2 & 0x8000):
        return ln, [], False                         # ldm / pop with pc
    if (h1 & 0xff70) == 0xf850 and (h2 >> 12) == 15 and (h1 & 0xf) != 15:
        return ln, [], False                         # ldr pc, [..]
    if (h1 & 0xffd0) in (0xe810, 0xe990):
        return ln, [], False                         # rfe
    return ln, [], True

def arm_step(a):
    w = wd(a - BASE)
    cond = w >> 28
    if cond == 0xf:
        if (w & 0x0e000000) == 0x0a000000:           # blx imm
            t = a + 8 + sx(w & 0xffffff, 24) * 4 + ((w >> 23) & 2)
            return 4, [(t, True)], True
        if (w & 0x0e500000) == 0x08100000:
            return 4, [], False                      # rfe
        return 4, [], True
    al = cond == 0xe
    if (w & 0x0e000000) == 0x0a000000:
        t = a + 8 + sx(w & 0xffffff, 24) * 4
        return 4, [(t, False)], bool(w & 0x01000000) or not al
    if (w & 0x0ffffff0) == 0x012fff10:
        return 4, [], not al                         # bx
    wr_pc = False
    if (w & 0x0c000000) == 0 and ((w >> 12) & 15) == 15 and (w & 0x01900000) != 0x01000000 \
            and (w & 0x02000090) != 0x90:
        wr_pc = True                                 # data processing into pc
    if (w & 0x0c100000) == 0x04100000 and ((w >> 12) & 15) == 15:
        wr_pc = True                                 # ldr pc
    if (w & 0x0e108000) == 0x08108000:
        wr_pc = True                                 # ldm with pc
    if (w & 0x0ff000f0) == 0x07f000f0:
        return 4, [], False                          # udf
    return 4, [], not (wr_pc and al)

def it_count(h1):
    m = h1 & 0xf
    return 4 - ((m & -m).bit_length() - 1) if m else 0

while work:
    a, t = work.pop()
    while True:
        if a in reach or not (BASE <= a < BASE + LIMIT - 4) or (a & (1 if t else 3)):
            break
        ln, targets, falls = thumb_step(a) if t else arm_step(a)
        reach[a] = (ln, t)
        cond_it = it_left.pop(a, 0)
        if t and ln == 2 and (hw(a - BASE) & 0xff00) == 0xbf00 and (hw(a - BASE) & 0xf):
            cond_it = it_count(hw(a - BASE)) + 1     # the IT itself, then n
        for tg, tt in targets:
            if BASE <= tg < BASE + LIMIT:
                work.append((tg, tt))
        if cond_it > 1:
            it_left[a + ln] = cond_it - 1
            falls = True                             # conditional: may be skipped
        if not falls:
            break
        a += ln
print(f'{len(reach)} statically reachable instructions ({len(os_ins)} traced)')

def enc_of(a):
    ln, t = reach[a]
    o = a - BASE
    if not t:
        return wd(o)
    return hw(o) if ln == 2 else (hw(o) << 16) | hw(o + 2)

def sensitive_enc(enc, ln, t):
    if t and ln == 2:
        return (enc & 0xff00) == 0xdf00 or (enc & 0xffe8) == 0xb660
    if t:
        h1, h2 = enc >> 16, enc & 0xffff
        if (h1 & 0xffef) == 0xf3ef and (h2 & 0xf0ff) == 0x8000: return True     # mrs
        if (h1 & 0xffe0) == 0xf380 and (h2 & 0xf0ff) == 0x8000:                  # msr
            return bool(h1 & 0x10) or bool(h2 & 0x0300)       # spsr, or cpsr control
        if h1 == 0xf3af and (h2 & 0xf800) == 0x8000 and (h2 & 0x0700): return True  # cps
        if h1 == 0xf3de and (h2 & 0xff00) == 0x8f00: return True
        if (h1 & 0xffd0) in (0xe810, 0xe990, 0xe800, 0xe980) and (h1 & 0xffc0) != 0xe800 : return True  # rfe/srs
        if (enc & 0xffef0fff) == 0xeee80a10: return True                         # fpexc
        if (enc & 0xef100f10) == 0xee000f10: return True                         # mcr/mrc p15
        if (enc & 0xef100f10) == 0xee000e10: return True                         # p14
        return False
    if (enc >> 28) == 0xf:
        return (enc & 0xfff1fe20) == 0xf1000000 or (enc & 0x0e500000) in (0x08100000, 0x08400000)
    if (enc & 0x0f000000) == 0x0f000000: return True                             # svc
    if (enc & 0x0fffffff) == 0x0320f003: return True                             # wfi
    if (enc & 0x0fbf0fff) == 0x010f0000: return True                             # mrs
    if (enc & 0x0fb0fff0) == 0x0120f000 or (enc & 0x0fb0f000) == 0x0320f000:     # msr
        return bool(enc & 0x00400000) or bool(enc & 0x00030000)
    if (enc & 0x0c10f000) == 0x0010f000 and (enc & 0x02000090) != 0x90 and (enc & 0x01900000) != 0x01000000:
        return True                                                              # <op>s pc
    if (enc & 0x0e400000) == 0x08400000: return True                             # ldm/stm ^
    if (enc & 0x0fef0fff) == 0x0ee80a10: return True
    if (enc & 0x0f100f10) == 0x0e000f10: return True
    if (enc & 0x0f100f10) == 0x0e000e10: return True
    return False

nreach = 0
for a, (ln, t) in reach.items():
    if a in sites or a >= exec_hi:
        continue
    e = enc_of(a)
    if sensitive_enc(e, ln, t):
        sites[a] = (ln, int(t), e, 't' if a in os_ins else 'x')
        nreach += 1
print(f'{nreach} more sensitive instructions on reachable paths')

# static scan for supervisor calls the trace did not execute. An unpatched
# svc would enter the iOS kernel with r12 = a RetailOS kernel function
# number, so coverage matters more than for anything else.
def hw(o):
    return struct.unpack_from('<H', img, o)[0]

nstat = 0
for o in range(0, exec_hi - BASE - 4, 4):           # ARM: exact words
    w = struct.unpack_from('<I', img, o)[0]
    # svc, semihosting, cpsid i, cpsie i
    if w in (0xef00000a, 0xef000046, 0xef000047, 0xef123456, 0xf10c0080,
             0xf1080080) and BASE + o not in sites:
        sites[BASE + o] = (4, 0, w, 's'); nstat += 1
for o in range(0, exec_hi - BASE - 4, 2):           # Thumb exception return
    if hw(o) == 0xf3de and (hw(o + 2) & 0xff00) == 0x8f00 and BASE + o not in sites:
        sites[BASE + o] = (4, 1, (0xf3de << 16) | hw(o + 2), 's'); nstat += 1
skipped = []
for o in range(8, exec_hi - BASE - 2, 2):           # Thumb: svc after "mov ip"
    h = hw(o)
    if h not in (0xdf46, 0xdf47, 0xdf0a, 0xdfab) or BASE + o in sites:
        continue
    near = h == 0xdfab and (hw(o - 2) & 0xff00) == 0x2000 or \
           any((hw(o - 2 * i) & 0xff87) == 0x4684 for i in range(1, 5)) or \
           any(hw(o - 2 * i) == 0xf04f and (hw(o - 2 * i + 2) & 0x0f00) == 0x0c00
               for i in range(2, 6))
    if near:
        sites[BASE + o] = (2, 1, h, 's'); nstat += 1
    else:
        skipped.append(BASE + o)
print(f'{len(sites)} sites ({nstat} from the static scan); '
      f'{len(skipped)} Thumb svc-looking halfwords left alone')

with open(out_txt, 'w') as f:
    f.write(f'X {exec_lo:#x} {exec_hi:#x}\n')
    f.write('V 0x0862d294\n')
    f.write('C 0x08ab2170\n')    # OS's copy of IRAM during standby (0x08154564)
    for a in sorted(sites):
        ln, t, enc, src = sites[a]
        f.write(f'S {a:#010x} {ln} {t} {enc:#x} {src}\n')
    for a in skipped:
        f.write(f'# unpatched svc-like halfword at {a:#010x}\n')

# hint bitmaps
nbits = (exec_hi - exec_lo) // 2
bm_start = bytearray((nbits + 7) // 8)
bm_target = bytearray((nbits + 7) // 8)
def setbit(bm, a):
    if exec_lo <= a < exec_hi:
        i = (a - exec_lo) // 2
        bm[i >> 3] |= 1 << (i & 7)
for a in os_ins:
    setbit(bm_start, a)
for a in reach:
    setbit(bm_start, a)

# Branch targets. A translation-block start is a target only if execution
# could not simply have fallen into it: QEMU also starts a block at every
# device access, which would rule out exactly the instructions that matter.
ctl = re.compile(r'^(b|bl|bx|blx)(eq|ne|cs|hs|cc|lo|mi|pl|vs|vc|hi|ls|ge|lt|gt|le)?(\.w|\.n)?$|^cbn?z|^tb[bh]|^svc|^eret|^it')
def falls_into(a):
    for back in (2, 4):
        q = os_ins.get(a - back)
        if q and (2 if len(q[0]) == 4 else 4) == back:
            return not (ctl.match(q[1]) or 'pc' in q[2])
    return False
for a in starts:
    if not falls_into(a):
        setbit(bm_target, a)
brx = re.compile(r'#0x([0-9a-f]+)$')
for a, (h, mn, ops) in os_ins.items():
    if ctl.match(mn):
        m = brx.search(ops)
        if m:
            setbit(bm_target, int(m.group(1), 16))
# Static direct-branch operands, decoded at every halfword (over-approximate:
# also data and misaligned decodes; that only costs some patches).
def sx(v, bits):
    return v - (1 << bits) if v >> (bits - 1) else v
n_static = 0
for o in range(0, exec_hi - BASE - 4, 2):
    h1 = hw(o); pc = BASE + o + 4; t = None
    if 0xd000 <= h1 < 0xde00:
        t = pc + sx(h1 & 0xff, 8) * 2
    elif 0xe000 <= h1 < 0xe800:
        t = pc + sx(h1 & 0x7ff, 11) * 2
    elif (h1 & 0xf500) == 0xb100:
        t = pc + (((h1 >> 9) & 1) << 6 | ((h1 >> 3) & 0x1f) << 1)
    elif 0xf000 <= h1 < 0xf800:
        h2 = hw(o + 2)
        if (h2 & 0xd000) == 0x9000 or (h2 & 0xd000) == 0xd000:      # b.w / bl
            s_ = (h1 >> 10) & 1; j1 = (h2 >> 13) & 1; j2 = (h2 >> 11) & 1
            imm = (s_ << 24) | ((~(j1 ^ s_) & 1) << 23) | ((~(j2 ^ s_) & 1) << 22) | ((h1 & 0x3ff) << 12) | ((h2 & 0x7ff) << 1)
            t = pc + sx(imm, 25)
        elif (h2 & 0xd000) == 0x8000 and (h1 & 0x0380) != 0x0380:   # b<cond>.w
            s_ = (h1 >> 10) & 1; j1 = (h2 >> 13) & 1; j2 = (h2 >> 11) & 1
            imm = (s_ << 20) | (j2 << 19) | (j1 << 18) | ((h1 & 0x3f) << 12) | ((h2 & 0x7ff) << 1)
            t = pc + sx(imm, 21)
    if t is not None and exec_lo <= t < exec_hi:
        setbit(bm_target, t); n_static += 1
    if h1 == 0xe8df and (hw(o + 2) & 0xffe0) == 0xf000:              # tbb / tbh
        for t_ in tb_targets(BASE + o):
            setbit(bm_target, t_); n_static += 1
print(f'{n_static} static branch operands')
with open(out_hints, 'wb') as f:
    f.write(struct.pack('<4sIII', b'NRH1', exec_lo, exec_hi, nbits))
    f.write(bm_start); f.write(bm_target)
print(f'hints: {len(bm_start) * 2 + 16} bytes')
