# SPDX-License-Identifier: MIT
"""For mkfuncs.py and mkiram.py: the data between the instructions."""


def data_words(hw, a, limit):
    """-> the ranges (address, length) of data that the Thumb instruction at a
    reads relative to pc: a literal, or the table of a tbb / tbh"""
    h = hw(a)
    b = (a + 4) & ~3
    if h >> 11 == 9:                                    # ldr rt, [pc, #n]
        return [(b + (h & 255) * 4, 4)]
    if h < 0xe800 or a + 4 > limit:
        return []
    h2 = hw(a + 2)
    sign = 1 if h & 0x80 else -1
    if h & 0xff7f in (0xf81f, 0xf83f, 0xf85f, 0xf91f, 0xf93f) and \
            h2 >> 12 != 15:                             # ldr{,b,h,sb,sh}.w
        return [((b + sign * (h2 & 0xfff)) & ~1, 4 if h & 0x60 == 0x40 else 2)]
    if h & 0xff7f == 0xe95f:                            # ldrd
        return [(b + sign * (h2 & 255) * 4, 8)]
    if h & 0xff3f == 0xed1f and h2 & 0x0e00 == 0x0a00:  # vldr
        return [(b + sign * (h2 & 255) * 4, 8 if h2 & 0x100 else 4)]
    if h == 0xe8df and h2 & 0xffe0 == 0xf000:           # tbb, tbh
        half, t, low, i = h2 & 16, a + 4, None, 0
        while i < 1024:
            p = t + (2 * i if half else i)
            if p + 2 > limit or low is not None and p >= low:
                break
            e = hw(p) if half else hw(p & ~1) >> 8 * (p & 1) & 255
            if e:                                       # 0 pads the table
                low = t + 2 * e if low is None else min(low, t + 2 * e)
            i += 1
        return [(t, low - t)] if low else []
    return []


def unsafe_starts(hw, lo, hi, start):
    """the marked starts in [lo, hi) that lie in data the marked code reads"""
    out = set()
    for a in range(lo, hi - 4, 2):
        if not start(a):
            continue
        # ARM code is marked as well, one start per word: not to be read as
        # Thumb. After a load the next instruction is marked.
        h = hw(a)
        if h < 0xe800 and not start(a + 2) or \
                h >= 0xe800 and (start(a + 2) or
                                 h != 0xe8df and not start(a + 4)):
            continue
        for d, n in data_words(hw, a, hi):
            out.update(x for x in range(d & ~1, d + n, 2)
                       if lo <= x < hi and start(x))
    return out
