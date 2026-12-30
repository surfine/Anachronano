#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""callers.py DEC TARGET... : Thumb-2 BL/BLX call sites (RAM addresses) of each
target in a RetailOS .dec (RAM = file offset + 0x07fffc00)."""
import struct, sys
d = open(sys.argv[1], 'rb').read(); B = 0x07fffc00
tg = {int(x, 16) for x in sys.argv[2:]}
for o in range(0x400, len(d) - 4, 2):
    h1, h2 = struct.unpack_from('<HH', d, o)
    if (h1 & 0xf800) != 0xf000 or (h2 & 0xc000) != 0xc000:
        continue
    s = (h1 >> 10) & 1; j1 = (h2 >> 13) & 1; j2 = (h2 >> 11) & 1
    i1 = 1 - (j1 ^ s); i2 = 1 - (j2 ^ s)
    off = (s << 24) | (i1 << 23) | (i2 << 22) | ((h1 & 0x3ff) << 12) | ((h2 & 0x7ff) << 1)
    if s: off -= 1 << 25
    pc = o + B + 4
    t = pc + off
    if not (h2 & 0x1000):          # BLX: ARM target, word aligned
        t &= ~3
    if t in tg:
        print(hex(o + B), '->', hex(t), 'blx' if not (h2 & 0x1000) else 'bl')
