#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Synthesize a N7PG NAND store (nano7_fmc.c format) for cold boot.
Record: 0x80 header {u32 magic 'N7PG', ce, addr, valid, meta[4][4] u32} + 4 x 4 KB."""
import struct, sys
MAGIC = 0x4750374e
SECT = 4096
def paddr(cau, block, page):
    return (1 << 23) | (cau << 19) | (block << 7) | page

class Store:
    def __init__(self): self.pages = {}
    def put(self, ce, addr, data, metas):
        data = data.ljust(4 * SECT, b'\xff')
        self.pages[(ce, addr)] = (data, metas)
    def write(self, path):
        with open(path, 'wb') as f:
            for (ce, addr), (data, metas) in self.pages.items():
                hdr = struct.pack('<4I', MAGIC, ce, addr, 0xf)
                for m in metas:
                    hdr += m.ljust(16, b'\xff')[:16]
                hdr = hdr.ljust(0x80, b'\0')
                f.write(hdr + data)

def special_page(type16, copyidx, blocks, payload_len, gen, payload):
    meta = bytes([0x30, copyidx]) + struct.pack('<H', type16)
    hdr = bytearray(b'\xff' * 0x80)
    lst = b''.join(struct.pack('<HH', c, b) for c, b in blocks)
    hdr[0:len(lst)] = lst
    struct.pack_into('<III', hdr, 0x20, 0, payload_len, gen)
    return bytes(hdr) + payload, meta

if __name__ == '__main__':
    ram = open(sys.argv[1], 'rb').read()
    sig = ram[0xd09340:0xd09340 + 0x600]
    assert sig[:4] == b'xrmw'
    st = Store()
    data, meta = special_page(0x0101, 0, [(0, 0xfff)], 0x600, 1, sig)
    st.put(0, paddr(0, 0xfff, 0), data, [meta] * 4)
    st.write(sys.argv[2])
    print('pages', len(st.pages))
