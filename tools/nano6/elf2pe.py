#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Convert a linked ARM ELF32 (linked with RVA base 0x220, --emit-relocs)
into a PE32 image in the layout used by the nano6 FV-A DXE drivers."""
import struct, sys

def load_elf(path):
    b = open(path, "rb").read()
    assert b[:4] == b"\x7fELF" and b[4] == 1 and b[5] == 1, "expect ELF32 LE"
    e_shoff, = struct.unpack_from("<I", b, 0x20)
    e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<HHH", b, 0x2e)
    secs = []
    for i in range(e_shnum):
        o = e_shoff + i * e_shentsize
        name, typ, flags, addr, off, size, link, info, align, entsize = struct.unpack_from("<IIIIIIIIII", b, o)
        secs.append(dict(name=name, type=typ, addr=addr, off=off, size=size, link=link, info=info, entsize=entsize))
    shstr = b[secs[e_shstrndx]["off"]:secs[e_shstrndx]["off"] + secs[e_shstrndx]["size"]]
    for s in secs:
        n = shstr[s["name"]:]
        s["sname"] = n[:n.index(b"\0")].decode()
    # symbols
    symtab = next(s for s in secs if s["type"] == 2)
    strtab = secs[symtab["link"]]
    strs = b[strtab["off"]:strtab["off"] + strtab["size"]]
    syms = {}
    for i in range(symtab["size"] // 16):
        o = symtab["off"] + i * 16
        nm, val, sz, info, other, shndx = struct.unpack_from("<IIIBBH", b, o)
        n = strs[nm:]
        name = n[:n.index(b"\0")].decode()
        syms[name] = val
    # relocation offsets (ABS32 only) per section
    relocs = []
    for s in secs:
        if s["sname"].startswith(".rel"):
            for i in range(s["size"] // 8):
                o = s["off"] + i * 8
                r_off, r_info = struct.unpack_from("<II", b, o)
                r_type = r_info & 0xff
                if r_type == 2:  # R_ARM_ABS32
                    relocs.append(r_off)
    return b, secs, syms, sorted(set(relocs))

def build_pe(elf_path, out_path, entry_name="DriverEntry", pad_target=0xc2c0):
    b, secs, syms, abs32 = load_elf(elf_path)
    text = next(s for s in secs if s["sname"] == ".text")
    data = next(s for s in secs if s["sname"] == ".data")
    entry = syms[entry_name] | 1  # Thumb entry
    text_bytes = b[text["off"]:text["off"] + text["size"]]
    data_bytes = b[data["off"]:data["off"] + data["size"]]
    def al20(x): return (x + 0x1f) & ~0x1f
    text_rva = 0x220
    assert text["addr"] == text_rva, hex(text["addr"])
    data_rva = al20(text_rva + len(text_bytes))
    # pad text to alignment
    text_pad = data_rva - (text_rva + len(text_bytes))
    text_raw = text_bytes + bytes(text_pad)
    assert data["addr"] == data_rva, (hex(data["addr"]), hex(data_rva))
    reloc_rva = al20(data_rva + len(data_bytes))
    data_pad = bytes(reloc_rva - (data_rva + len(data_bytes)))
    # build .reloc blocks
    blocks = []
    pages = {}
    for r in abs32:
        if r >= data_rva + len(data_bytes) or r < text_rva:
            raise SystemExit("reloc outside image: %x" % r)
        pages.setdefault(r & ~0xfff, []).append(r & 0xfff)
    for page in sorted(pages):
        offs = sorted(set(pages[page]))
        if len(offs) * 2 + 8 > 0xffc:
            raise SystemExit("too many relocs in page %x" % page)
        sz = 8 + 2 * len(offs)
        if sz & 3: sz += 2
        blk = struct.pack("<II", page, sz)
        for o in offs:
            blk += struct.pack("<H", 0x3000 | o)
        if len(blk) < sz:
            blk += bytes(sz - len(blk))
        blocks.append(blk)
    reloc_bytes = b"".join(blocks)
    assert len(reloc_bytes) > 0
    reloc_dir_size = len(reloc_bytes)  # real blocks only; padding must not be included
    reloc_bytes += bytes(al20(len(reloc_bytes)) - len(reloc_bytes))
    # Pad the image to the exact SizeOfImage of the replaced driver (0xc2c0)
    # so DxeCore's page allocation for this image (and all later driver load
    # addresses, including BDS) stays identical to the stock bootloader.
    PAD_TARGET = pad_target
    pad_rva = reloc_rva + len(reloc_bytes)
    pad_len = PAD_TARGET - pad_rva
    assert pad_len >= 0
    pad_bytes = bytes(pad_len)
    size_img = PAD_TARGET
    hdr = bytearray(0x220)
    hdr[0:2] = b"MZ"
    struct.pack_into("<I", hdr, 0x3c, 0x80)
    hdr[0x80:0x84] = b"PE\0\0"
    # file header at 0x84
    struct.pack_into("<HHIIIHH", hdr, 0x84, 0x1c2, 4, 0, 0, 0, 0xe0, 0x10e)
    opt = 0x98
    struct.pack_into("<HBB", hdr, opt, 0x10b, 0, 0)
    struct.pack_into("<III", hdr, opt + 4, len(text_raw), len(data_bytes) + len(reloc_bytes) + len(pad_bytes), 0)
    struct.pack_into("<III", hdr, opt + 16, entry, text_rva, data_rva)
    struct.pack_into("<III", hdr, opt + 28, 0, 0x20, 0x20)
    struct.pack_into("<HHHHHH", hdr, opt + 40, 0, 0, 0, 0, 0, 0)
    struct.pack_into("<I", hdr, opt + 52, 0)
    struct.pack_into("<II", hdr, opt + 56, size_img, 0x220)
    struct.pack_into("<I", hdr, opt + 64, 0)
    struct.pack_into("<HH", hdr, opt + 68, 11, 0)
    struct.pack_into("<IIII", hdr, opt + 72, 0, 0, 0, 0)
    struct.pack_into("<II", hdr, opt + 88, 0, 16)
    # data directory [5] = reloc
    struct.pack_into("<II", hdr, opt + 96 + 5 * 8, reloc_rva, reloc_dir_size)
    # section table at opt + 0xe0 = 0x178
    st = opt + 0xe0
    def sec_hdr(idx, name, vsz, va, rsz, rp, flags):
        o = st + idx * 40
        nm = name.encode().ljust(8, b"\0")
        hdr[o:o + 8] = nm
        struct.pack_into("<IIIIIIHHI", hdr, o + 8, vsz, va, rsz, rp, 0, 0, 0, 0, flags)
    sec_hdr(0, ".text", len(text_raw), text_rva, len(text_raw), text_rva, 0x60000020)
    sec_hdr(1, ".data", len(data_bytes), data_rva, len(data_bytes), data_rva, 0xc0000040)
    sec_hdr(2, ".reloc", len(reloc_bytes), reloc_rva, len(reloc_bytes), reloc_rva, 0x42000040)
    sec_hdr(3, ".pad", len(pad_bytes), pad_rva, len(pad_bytes), pad_rva, 0x42000040)
    img = bytes(hdr) + text_raw + data_bytes + data_pad + reloc_bytes + pad_bytes
    assert len(img) == size_img, (hex(len(img)), hex(size_img))
    open(out_path, "wb").write(img)
    print("PE %s: %d bytes, entry=%#x text=%#x+%#x data=%#x+%#x reloc=%#x+%#x (%d abs32 in %d pages)" % (
        out_path, len(img), entry, text_rva, len(text_raw), data_rva, len(data_bytes),
        reloc_rva, len(reloc_bytes), len(abs32), len(blocks)))

if __name__ == "__main__":
    pad = int(sys.argv[4], 0) if len(sys.argv) > 4 else 0xc2c0
    build_pe(sys.argv[1], sys.argv[2], sys.argv[3] if len(sys.argv) > 3 else "DriverEntry", pad)
