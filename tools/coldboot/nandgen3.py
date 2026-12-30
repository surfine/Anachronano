#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Cold-boot NAND for the nano7 QEMU machine with NANO7_PPN_GEOM=real.
Geometry (= the real nano 7G): 4 vCAUs (ce = v//2, cau = v%2), 0x428 blocks,
SLC 128 pages; address = slc<<20 | cau<<19 | block<<8 | page.
VFL: signature special block (vcau 0, block 0x425, type 0x8101, 'xrmw' 0x600 B);
8 ctx blocks = blocks 0x427 (set 0, mirrors on vcau 0..3) and 0x426 (set 1);
set-0 pages: 0 header, 1+v block-status table of vcau v, NV+1 header again.
Header = 0x200 B image of VFL struct+0x11c (taken from the device's RAM) +
per-vcau u16 ptrs to the status pages at +0x200 + v*0x20."""
import struct, sys
from nandgen import Store, special_page

NV, BLOCKS = 4, 0x428
SIG_BLOCK = 0x425
CTX = [(v, 0x427) for v in range(4)] + [(v, 0x426) for v in range(4)]
GEN = 0xfffffffe
RAM_VFL = 0xd0a1f0        # VFL struct in ram-full.bin (file offset)
SCFG_RAM = 0x3bce010      # syscfg left by iBoot in ram-full.bin
SCFG_V = 1                # syscfg special block: vCAU 1, block SIG_BLOCK

def addr(v, block, page, slc=1):
    return v // 2, slc << 20 | (v % 2) << 19 | block << 8 | page

def meta(b0, b1, b2, gen=GEN):
    return bytes([b0, b1, b2, 0]) + struct.pack('<I', gen)

def vfl_pages(st, ram):
    data, m = special_page(0x8101, 0, [(0, SIG_BLOCK)], 0x600, 1,
                           ram[0xd09340:0xd09340 + 0x600])
    st.put(*addr(0, SIG_BLOCK, 0), data, [m] * 4)
    # syscfg ('SCfg', 0x2000 B): VFL special type 5 (Nand.dll -> PpnReadOnly
    # ioctl 0x6f -> ReadSpecial 0xc105); the device's own copy, as iBoot
    # left it in RAM (0x0bbce010 in the snapshot)
    scfg = ram[SCFG_RAM:SCFG_RAM + 0x2000]
    assert scfg[:4] == b'gfCS'
    data, m = special_page(0x8105, 0, [(SCFG_V, SIG_BLOCK)], 0x2000, 1, scfg)
    st.put(*addr(SCFG_V, SIG_BLOCK, 0), data, [m] * 4)
    hdr = bytearray(ram[RAM_VFL + 0x11c:RAM_VFL + 0x31c])
    for i, (v, b) in enumerate(CTX):
        struct.pack_into('<HBB', hdr, 0x100 + 4 * i, b, v, 0)
    ptrs = bytearray(NV * 0x20)
    for v in range(NV):
        struct.pack_into('<H', ptrs, v * 0x20, 1 + v)       # set 0, page 1+v
    header = bytes(hdr) + bytes(ptrs)
    pages = {0: (header, meta(0x20, 0xff, 0xff))}
    for v in range(NV):
        tbl = [0] * BLOCKS
        for cv, cb in CTX:
            if cv == v:
                tbl[cb] = 0xbff1
        if v == 0:
            tbl[SIG_BLOCK] = 0x8101
        if v == SCFG_V:
            tbl[SIG_BLOCK] = 0x8105
        pages[1 + v] = (struct.pack('<%dH' % BLOCKS, *tbl), meta(0x20, v, 0))
    pages[1 + NV] = (header, meta(0x20, 0xff, 0xff))
    for v, b in CTX[:4]:
        for p, (d, mm) in pages.items():
            st.put(*addr(v, b, p), d, [mm] * 4)

if __name__ == '__main__':
    ram = open(sys.argv[1], 'rb').read()
    assert ram[0xd09340:0xd09344] == b'xrmw'
    st = Store()
    vfl_pages(st, ram)
    st.write(sys.argv[2])
    print('pages', len(st.pages))
