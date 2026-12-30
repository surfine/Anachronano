#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""mknano6sites.py INASM OSOS.DEC OUT.txt OUT.hints

Generate native-run site list and instruction-start / branch-target hint
bitmaps for iPod nano 6G RetailOS (S5L8723, ARM1176).

Output format matches nano7_nrun.c:
  OUT.txt:
    M nano6
    X 0x08000000 0x08590000
    I 0x22000040 0x22007800
    S <addr> <len> <thumb> <enc> <src>
  OUT.hints:
    NRH1 block for DRAM [exec_lo, exec_hi)
    NRH1 block for IRAM [iram_lo, iram_hi)
"""
import re
import struct
import sys
from pathlib import Path

from hintcheck import unsafe_starts

DRAM_BASE = 0x08000000
EXEC_LO = 0x08000000
EXEC_HI = 0x08590000

IRAM_BASE = 0x22000000
IRAM_LO = 0x22000040
IRAM_HI = 0x22007800
IRAM_SRC_OFF = 0x0088d9c0  # IRAM 0x22000000..0x22007800 in osos payload

inasm_path, osos_path, out_txt, out_hints = sys.argv[1:5]
raw = Path(osos_path).read_bytes()
assert raw[:7] == b'87232.0', f'unexpected osos header: {raw[:8]!r}'
osos = raw[0x400:]
iram = osos[IRAM_SRC_OFF : IRAM_SRC_OFF + 0x8000]

# Reuse the ARM/Thumb steppers from mksites.py
mksites_src = (Path(__file__).resolve().parent / 'mksites.py').read_text()
flow = {'img': osos, 'BASE': DRAM_BASE, 'struct': struct}
for p, q in (('def hw(o):', 'LIMIT = exec_hi'),
             ('def tb_targets(a):', 'while work:')):
    exec(mksites_src[mksites_src.index(p):mksites_src.index(q)], flow)


def sens_enc(enc, ln, t):
    if t and ln == 2:
        # Thumb16: svc (0xdfxx) or cps (0xb66x/0xb67x)
        return (enc & 0xff00) == 0xdf00 or (enc & 0xffe8) == 0xb660
    if t:
        h1, h2 = enc >> 16, enc & 0xffff
        if (h1 & 0xffef) == 0xf3ef and (h2 & 0xf0ff) == 0x8000:
            return True  # mrs
        if (h1 & 0xffe0) == 0xf380 and (h2 & 0xf0ff) == 0x8000:
            return bool(h1 & 0x10) or bool(h2 & 0x0300)  # msr
        if h1 == 0xf3af and (h2 & 0xf800) == 0x8000 and (h2 & 0x0700):
            return True  # cps
        if h1 == 0xf3de and (h2 & 0xff00) == 0x8f00:
            return True  # eret
        if (h1 & 0xffd0) in (0xe810, 0xe990, 0xe800, 0xe980) and (h1 & 0xffc0) != 0xe800:
            return True  # rfe / srs
        if (enc & 0xffe00fff) == 0xeee00a10 and ((enc >> 16) & 0xf) != 1:
            return True  # vmrs/vmsr non-fpscr
        if (enc & 0xef100f10) == 0xee000f10:
            return True  # p15
        if (enc & 0xef100f10) == 0xee000e10:
            return True  # p14
        return False
    # ARM32
    if (enc >> 28) == 0xf:
        return (enc & 0xfff1fe20) == 0xf1000000 or (enc & 0x0e500000) in (0x08100000, 0x08400000)
    if (enc & 0x0f000000) == 0x0f000000:
        return True  # svc
    if (enc & 0x0fffffff) == 0x0320f003:
        return True  # ARMv7 wfi
    if (enc & 0x0fbf0fff) == 0x010f0000:
        return True  # mrs
    if (enc & 0x0fb0fff0) == 0x0120f000 or ((enc & 0x0fb0f000) == 0x0320f000 and (enc & 0x000f0000)):
        return bool(enc & (1 << 22)) or bool(enc & 0x00030000)  # spsr or cpsr_c/x
    if (enc & 0x0c10f000) == 0x0010f000 and (enc & 0x02000090) != 0x90:
        return True  # subs/movs pc, ...
    if (enc & 0x0e400000) == 0x08400000:
        return True  # ldm/stm ^
    if (enc & 0x0fe00fff) == 0x0ee00a10 and ((enc >> 16) & 0xf) != 1:
        return True  # vmrs/vmsr non-fpscr (fpexc, fpinst, fpinst2, fpsid)
    if (enc & 0x0f000f10) == 0x0e000f10:
        return True  # mcr/mrc p15 (includes ARMv6 wfi 0xee070f90 & CPACR)
    if (enc & 0x0f000f10) == 0x0e000e10:
        return True  # mcr/mrc p14
    return False


# Parse in_asm.log: collect ALL DRAM OSOS insns (bootloader never executes < 0x08590000)
# and ALL post-OSOS IRAM/VA0 insns (after 0x0801ebce or matching osos IRAM image).
rx = re.compile(r'0x([0-9a-f]{8}):\s+((?:[0-9a-f]{8})|(?:[0-9a-f]{4}(?: [0-9a-f]{4})?))\s+(\S+)\s*(.*)')
dram_traced = {}
dram_starts = set()
iram_traced = {}
iram_starts = set()
newblock = False


def img_enc(buf, base, a, ln, t):
    o = a - base
    if not t:
        return struct.unpack_from('<I', buf, o)[0]
    if ln == 2:
        return struct.unpack_from('<H', buf, o)[0]
    return (struct.unpack_from('<H', buf, o)[0] << 16) | struct.unpack_from('<H', buf, o + 2)[0]


for line in open(inasm_path):
    if line.startswith('IN:'):
        newblock = True
        continue
    m = rx.match(line)
    if not m:
        continue
    a = int(m.group(1), 16)
    h = m.group(2)
    mn = m.group(3)
    ops = m.group(4).strip()
    t = len(h) != 8
    ln = 2 if (t and len(h) == 4) else 4
    enc = int(h.replace(' ', ''), 16)
    if EXEC_LO <= a < EXEC_HI:
        if img_enc(osos, DRAM_BASE, a, ln, t) == enc:
            dram_traced[a] = (ln, t, enc, mn, ops)
            if newblock:
                dram_starts.add(a)
    else:
        ia = a + IRAM_BASE if a < 0x40000 else a
        if IRAM_LO <= ia < IRAM_HI:
            if img_enc(iram, IRAM_BASE, ia, ln, t) == enc:
                iram_traced[ia] = (ln, t, enc, mn, ops)
                if newblock:
                    iram_starts.add(ia)
    newblock = False

print(f'Traced matching OSOS bytes: DRAM={len(dram_traced)}, IRAM={len(iram_traced)}')

CTL_RX = re.compile(
    r'^(b|bl|bx|blx)(eq|ne|cs|hs|cc|lo|mi|pl|vs|vc|hi|ls|ge|lt|gt|le)?(\.w|\.n)?$'
    r'|^cbn?z|^tb[bh]|^svc|^eret|^it|^bkpt|^udf'
)


def build_region(name, buf, base, lo, hi, traced, bstarts, extra_seeds):
    flow['img'] = buf
    flow['BASE'] = base
    reach = {}

    # A QEMU TB start (IN:) is only a real branch target if execution could not
    # have fallen straight into it: QEMU also splits TBs at every MMIO access
    # (CF_LAST_IO), which would otherwise mark every MMIO insn and its successor
    # as branch targets and block 16-bit Thumb promotion!
    def falls_into(a):
        for back in (2, 4):
            q = traced.get(a - back)
            if q and q[0] == back:
                ln_, t_, enc_, mn_, ops_ = q
                if CTL_RX.match(mn_):
                    return False
                if ops_.startswith('pc,') or ops_ == 'pc':
                    return False
                if mn_.startswith(('pop', 'ldm', 'rfe')) and 'pc' in ops_:
                    return False
                return True
        return False

    targets_set = {a for a in bstarts if not falls_into(a)}
    for tg, _ in extra_seeds:
        if lo <= tg < hi:
            targets_set.add(tg)

    work = [(a, t) for a, (ln, t, enc, mn, ops) in traced.items()] + list(extra_seeds)
    # Track literal/data words referenced by pc-relative loads so we never misclassify them
    lit_words = set()
    while work:
        a, t = work.pop()
        while True:
            if a in reach or not (lo <= a < hi - 4) or (a & (1 if t else 3)):
                break
            if a in lit_words:
                break
            ln, targets, falls = flow['thumb_step'](a) if t else flow['arm_step'](a)
            # Mark pc-relative literal words (ARM ldr rt,[pc,#imm] and Thumb ldr rt,[pc,#imm])
            o = a - base
            if not t:
                w = struct.unpack_from('<I', buf, o)[0]
                if (w & 0x0f7f0000) == 0x051f0000:
                    off = w & 0xfff
                    la = a + 8 + (off if (w & (1 << 23)) else -off)
                    lit_words.update((la, la + 2))
            elif ln == 2:
                h1 = struct.unpack_from('<H', buf, o)[0]
                if (h1 >> 11) == 9:
                    la = ((a + 4) & ~3) + (h1 & 0xff) * 4
                    lit_words.update((la, la + 2))
            reach[a] = (ln, t)
            for tg, tt in targets:
                if lo <= tg < hi:
                    targets_set.add(tg)
                    work.append((tg, tt))
            if not falls:
                break
            a += ln

    # Remove any literal words accidentally reached
    for la in list(lit_words):
        reach.pop(la, None)

    # Build start & target bitmaps
    nbits = (hi - lo) // 2
    bm_start = bytearray((nbits + 7) // 8)
    bm_target = bytearray((nbits + 7) // 8)

    def setb(bm, addr):
        if lo <= addr < hi:
            i = (addr - lo) // 2
            bm[i >> 3] |= 1 << (i & 7)

    def getb(bm, addr):
        if not (lo <= addr < hi):
            return False
        i = (addr - lo) // 2
        return bool(bm[i >> 3] & (1 << (i & 7)))

    for a in reach:
        setb(bm_start, a)
    for a in targets_set:
        setb(bm_target, a)

    # Clear starts inside PC-relative data/tables (hintcheck.py)
    hw_fn = lambda addr: struct.unpack_from('<H', buf, addr - base)[0]
    bad = unsafe_starts(hw_fn, lo, hi, lambda addr: getb(bm_start, addr))
    for a in bad:
        i = (a - lo) // 2
        bm_start[i >> 3] &= ~(1 << (i & 7))
        reach.pop(a, None)

    # Over-approximate branch targets across Thumb code / unreached non-ARM code
    # so 16-bit Thumb promotion never merges across an indirect/untraced target.
    # Skip known ARM instructions (whose upper halfword 0xe000..0xe7ff looks like
    # Thumb b.n!) and literal pool words.
    def sx(v, bits):
        return v - (1 << bits) if v >> (bits - 1) else v

    arm_halfwords = set()
    for a, (ln, t) in reach.items():
        if not t:
            arm_halfwords.add(a)
            arm_halfwords.add(a + 2)
            # Decode ARM b / bl / blx targets
            w = struct.unpack_from('<I', buf, a - base)[0]
            if (w >> 28) == 0xf:
                if (w & 0x0e000000) == 0x0a000000:
                    setb(bm_target, a + 8 + sx(w & 0xffffff, 24) * 4 + ((w >> 23) & 2))
            elif (w & 0x0e000000) == 0x0a000000:
                setb(bm_target, a + 8 + sx(w & 0xffffff, 24) * 4)

    # Also skip ARM-only section in DRAM (0x08380000..0x08590000) during Thumb sweep
    thumb_sweep_hi = min(hi - 2, 0x08380000) if base == DRAM_BASE else hi - 2
    for a in range(lo, thumb_sweep_hi, 2):
        if a in arm_halfwords or a in lit_words or a in bad:
            continue
        h1 = hw_fn(a)
        if 0xd000 <= h1 < 0xde00:
            setb(bm_target, a + 4 + sx(h1 & 0xff, 8) * 2)
        elif 0xe000 <= h1 < 0xe800:
            setb(bm_target, a + 4 + sx(h1 & 0x7ff, 11) * 2)
        elif 0xf000 <= h1 < 0xf800 and a + 2 < hi:
            h2 = hw_fn(a + 2)
            # ARMv6 Thumb-1 32-bit bl (0xf800) / blx (0xe800)
            if (h2 & 0xe800) == 0xe800:
                off = ((sx(h1 & 0x7ff, 11) << 12) | ((h2 & 0x7ff) << 1))
                if h2 & 0x1000:
                    setb(bm_target, a + 4 + off)
                else:
                    setb(bm_target, ((a + 4) & ~3) + (off & ~3))

    # For DRAM ARM section (0x08380000..0x08590000), decode ARM b/bl/blx targets
    if base == DRAM_BASE:
        for a in range(0x08380000, hi - 4, 4):
            w = struct.unpack_from('<I', buf, a - base)[0]
            if (w >> 28) == 0xf and (w & 0x0e000000) == 0x0a000000:
                setb(bm_target, a + 8 + sx(w & 0xffffff, 24) * 4 + ((w >> 23) & 2))
            elif (w & 0x0e000000) == 0x0a000000:
                setb(bm_target, a + 8 + sx(w & 0xffffff, 24) * 4)

    # Extract sensitive sites from reach
    sites = {}
    for a, (ln, t) in reach.items():
        enc = img_enc(buf, base, a, ln, t)
        if sens_enc(enc, ln, t):
            # Sanity check: ignore Thumb16 svc other than semihosting 0xdfab if untraced
            # (Thumb16 switch tables sometimes contain 0xdfXX halfwords)
            if t and ln == 2 and (enc & 0xff00) == 0xdf00 and enc != 0xdfab and a not in traced:
                continue
            sites[a] = (ln, int(t), enc, 't' if a in traced else 's')

    print(f'{name}: reachable={len(reach)}, bad_data_cleared={len(bad)}, targets_from_trace={len(targets_set)}, sites={len(sites)} '
          f'({sum(1 for v in sites.values() if v[3]=="t")} traced, {sum(1 for v in sites.values() if v[3]=="s")} static)')
    hdr = struct.pack('<4I', 0x3148524e, lo, hi, nbits)
    return sites, hdr + bytes(bm_start) + bytes(bm_target)


# Extra IRAM seeds: vectors at 0x22000000..0x22000024 + all DRAM ldr pc,[pc,#-4] veneers into IRAM
iram_seeds = []
for off in range(0, 0x28, 4):
    w = struct.unpack_from('<I', iram, off)[0]
    if (w >> 24) == 0xea:
        imm = w & 0xffffff
        if imm & 0x800000:
            imm -= 0x1000000
        tg = IRAM_BASE + off + 8 + imm * 4
        if IRAM_LO <= tg < IRAM_HI:
            iram_seeds.append((tg, False))
for off in range(4, EXEC_HI - DRAM_BASE - 4, 4):
    if struct.unpack_from('<I', osos, off - 4)[0] == 0xe51ff004:
        w = struct.unpack_from('<I', osos, off)[0]
        tg = w & ~1
        if IRAM_LO <= tg < IRAM_HI:
            iram_seeds.append((tg, bool(w & 1)))
# Also check function pointers in osos & iram pointing to ARM/Thumb functions in IRAM
print(f'Extra IRAM seeds from vectors + DRAM veneers: {len(iram_seeds)}')

dram_sites, dram_hint = build_region('DRAM', osos, DRAM_BASE, EXEC_LO, EXEC_HI, dram_traced, dram_starts, [])
iram_sites, iram_hint = build_region('IRAM', iram, IRAM_BASE, IRAM_LO, IRAM_HI, iram_traced, iram_starts, iram_seeds)

# Also scan ARM-only section of DRAM (0x08380000..0x08590000) for any missed ARM msr/mrs/wfi/fpexc/cp15/ldm^
# that weren't statically reached (e.g. only called via function pointers)
arm_extra = 0
for a in range(0x08380000, EXEC_HI - 4, 4):
    if a in dram_sites:
        continue
    w = struct.unpack_from('<I', osos, a - DRAM_BASE)[0]
    # Only match very unambiguous unconditional ARM privileged instructions
    if (w == 0xee070f90 or w == 0xe321f093 or w == 0xe321f013 or w == 0xe8fddfff or
            w == 0xef123456 or (w & 0xfffffff0) == 0xe121f000 or
            (w & 0xffff0fff) == 0xe10f0000 or (w & 0xfffef0ff) == 0xeef80a10 or
            (w & 0xffef0fff) == 0xee010f50):
        # Check neighbors look like ARM code (cond == 0xe or 0x0..0xd, not ASCII/zeros)
        prev_w = struct.unpack_from('<I', osos, a - 4 - DRAM_BASE)[0]
        next_w = struct.unpack_from('<I', osos, a + 4 - DRAM_BASE)[0]
        if (prev_w >> 28) <= 0xe and (next_w >> 28) <= 0xe and prev_w != 0 and next_w != 0:
            dram_sites[a] = (4, 0, w, 'x')
            arm_extra += 1
print(f'Extra ARM DRAM function-pointer sites scanned: {arm_extra}')

# Same unambiguous ARM scan in IRAM [0x22000040, 0x22007800)
iram_extra = 0
for a in range(IRAM_LO, IRAM_HI - 4, 4):
    if a in iram_sites:
        continue
    w = struct.unpack_from('<I', iram, a - IRAM_BASE)[0]
    if (w == 0xe321f093 or w == 0xe321f013 or w == 0x1321f013 or w == 0xe8fddfff or
            w == 0xe1b0f00e or (w & 0xfffffff0) == 0xe121f000 or
            (w & 0xfffffff0) == 0xe16ff000 or (w & 0xfffffff0) == 0xe169f000 or
            (w & 0xffff0fff) == 0xe10f0000 or (w & 0xffff0fff) == 0xe14f0000):
        prev_w = struct.unpack_from('<I', iram, a - 4 - IRAM_BASE)[0]
        next_w = struct.unpack_from('<I', iram, a + 4 - IRAM_BASE)[0]
        if prev_w != 0 and next_w != 0 and (prev_w >> 28) <= 0xe:
            iram_sites[a] = (4, 0, w, 'x')
            iram_extra += 1
print(f'Extra ARM IRAM function-pointer sites scanned: {iram_extra}')

all_sites = {}
all_sites.update(dram_sites)
all_sites.update(iram_sites)

with open(out_txt, 'w') as f:
    f.write('M nano6\n')
    f.write(f'X 0x{EXEC_LO:x} 0x{EXEC_HI:x}\n')
    f.write(f'I 0x{IRAM_LO:x} 0x{IRAM_HI:x}\n')
    for a in sorted(all_sites):
        ln, t, enc, src = all_sites[a]
        f.write(f'S 0x{a:08x} {ln} {t} 0x{enc:08x} {src}\n')

with open(out_hints, 'wb') as f:
    f.write(dram_hint)
    f.write(iram_hint)

print(f'Wrote {len(all_sites)} total sites to {out_txt} and {len(dram_hint)+len(iram_hint)} bytes to {out_hints}')
