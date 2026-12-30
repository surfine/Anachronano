#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Cold-boot NAND: VFL (nandgen3) + sftl data superblocks holding a logical disk.
sftl replay with no checkpoint: each data superblock = 1024 vpages (vpn i ->
vCAU i%4, MLC page i//4, same block), every 4 KB sector = one LBA with meta
{type 1, flags 0, u16 seq lo, u32 seq hi, u32 lba, u32 0}. Blank pages end a block."""
import struct, sys
from nandgen import Store
from nandgen3 import vfl_pages, addr

SB_VPAGES = 1024
FIRST_SB = 0

def put_lbas(st, lbas):
    """lbas: dict lba -> 4096-byte block. Packed 4 LBAs per page in LBA order."""
    items = sorted(lbas.items())
    seq = 1
    vp = 0
    for i in range(0, len(items), 4):
        chunk = items[i:i + 4]
        sb, k = divmod(vp, SB_VPAGES - 4)  # last page of each CAU left for
                                           # the block TOC (sftl skips it)
        sb += FIRST_SB
        data = b''; metas = []
        for lba, blk in chunk:
            # +0xc repeats +4 (RetailOS's RW sftl, as NanoEmu saw on the device)
            metas.append(bytes([1, 0]) + struct.pack('<HIII', seq & 0xffff, seq >> 16, lba, seq >> 16))
            data += blk
            seq += 1
        st.put(*addr(k % 4, sb, k // 4, slc=0), data, metas)
        vp += 1
    return vp

def mbr(parts):
    b = bytearray(4096)
    for i, (typ, start, count) in enumerate(parts):
        struct.pack_into('<B3sB3sII', b, 446 + 16 * i, 0, b'\xfe\xff\xff', typ, b'\xfe\xff\xff', start, count)
    b[510:512] = b'\x55\xaa'
    # iBoot's BdsN31 ("Validating ressource file", 0x0bbf1934) reads the
    # first 0x90 bytes of LBA 0 of every block device for a provisioning
    # header: V1 {1, 0, 4} needs no key, V2 'PRVD' is signed with the
    # per-device UID key. A V1 header in the MBR's boot-code area.
    struct.pack_into('<III', b, 0, 1, 0, 4)
    return bytes(b)

DATA_LBA = 49216
DATA_BLOCKS = 0x3b9aca - DATA_LBA

def _sfn_list(names):
    """8.3 short names (11 bytes) for a directory's long names, unique."""
    out, used = {}, set()
    for nm in names:
        base, _, ext = nm.rpartition('.') if '.' in nm.lstrip('.') else (nm, '', '')
        clean = lambda t: ''.join(c if c.isalnum() and c.isascii() else '_'
                                  for c in t.upper()).replace(' ', '')
        b, e = clean(base) or '_', clean(ext)[:3]
        if len(b) <= 8 and (b + '.' + e if e else b) == nm.upper() and \
                (b.ljust(8) + e.ljust(3)).encode() not in used:
            sfn = (b.ljust(8) + e.ljust(3)).encode()
        else:
            for i in range(1, 100000):
                t = '~%d' % i
                sfn = (b[:8 - len(t)] + t).ljust(8).encode() + e.ljust(3).encode()
                if sfn not in used:
                    break
        used.add(sfn); out[nm] = sfn
    return out

def _lfn_entries(name, sfn):
    csum = 0
    for c in sfn:
        csum = (((csum & 1) << 7) + (csum >> 1) + c) & 0xff
    u = name.encode('utf-16-le')
    chars = [u[i:i + 2] for i in range(0, len(u), 2)] + [b'\0\0']
    n = -(-len(name) // 13)
    chars += [b'\xff\xff'] * (n * 13 - len(chars))
    ents = []
    for k in range(n):
        c = chars[k * 13:(k + 1) * 13]
        e = bytearray(32)
        e[0] = (k + 1) | (0x40 if k == n - 1 else 0)
        e[1:11] = b''.join(c[0:5]); e[11] = 0x0f; e[13] = csum
        e[14:26] = b''.join(c[5:11]); e[28:32] = b''.join(c[11:13])
        ents.append(bytes(e))
    return ents[::-1]

def fat32_volume(nsect, src=None, spc=8, label=b'IPOD       '):
    """FAT32 volume with 4096-byte sectors (one sector = one FTL LBA), as a
    restored nano's data partition: empty, or holding the host folder src
    (long names, contiguous files). Returns {sector: 4096 bytes} for every
    sector in use incl. the whole reserved area and both FATs: sftl fails
    reads of never-written LBAs."""
    import os
    bps, rsvd, nfats = 4096, 32, 2
    csz = bps * spc
    fatsz = 1
    while True:
        clusters = (nsect - rsvd - nfats * fatsz) // spc
        need = -(-(clusters + 2) * 4 // bps)
        if need <= fatsz:
            break
        fatsz = need
    data0 = rsvd + nfats * fatsz
    # tree: node = [path, is_dir, children, first cluster, size]
    def walk(path):
        kids = []
        if path:
            for nm in sorted(os.listdir(path)):
                if nm.startswith('.') or nm == '__MACOSX':
                    continue
                full = os.path.join(path, nm)
                kids.append((nm, walk(full) if os.path.isdir(full) else
                             [full, False, None, 0, os.path.getsize(full)]))
        return [path, True, kids, 0, 0]
    root = walk(src)
    fat = [0x0ffffff8, 0x0fffffff]
    def alloc(n):
        c0 = len(fat)
        for i in range(n):
            fat.append(c0 + i + 1 if i < n - 1 else 0x0fffffff)
        return c0
    order = []
    def plan(node, is_root):
        names = [nm for nm, _ in node[2]]
        sf = _sfn_list(names)
        ents = 0 if is_root else 2
        for nm in names:
            ents += 1 + len(_lfn_entries(nm, sf[nm]))
        ents += 1 if is_root else 0      # volume label
        node.append(sf)
        node[3] = alloc(max(1, -(-(ents + 1) * 32 // csz)))
        order.append(node)
        for nm, ch in node[2]:
            if ch[1]:
                plan(ch, False)
            elif ch[4]:
                ch[3] = alloc(-(-ch[4] // csz))
    plan(root, True)
    assert len(fat) - 2 <= clusters
    out = {}
    def put(cl, data):
        sec = data0 + (cl - 2) * spc
        data = data.ljust(-(-len(data) // csz) * csz, b'\0') if data else bytes(csz)
        for i in range(0, len(data), bps):
            out[sec + i // bps] = data[i:i + bps]
    stamp = struct.pack('<HHHHH', 0, ((2026 - 1980) << 9) | (12 << 5) | 1, 0,
                        0, ((2026 - 1980) << 9) | (12 << 5) | 1)
    def dirent(sfn, attr, cl, size):
        e = bytearray(32); e[0:11] = sfn; e[11] = attr
        e[14:16] = b'\0\0'; e[16:18] = stamp[2:4]; e[18:20] = stamp[2:4]
        struct.pack_into('<H', e, 20, cl >> 16)
        e[22:24] = b'\0\0'; e[24:26] = stamp[2:4]
        struct.pack_into('<HI', e, 26, cl & 0xffff, size)
        return bytes(e)
    parent = {id(root): 0}
    for node in order:
        is_root = node is root
        d = bytearray()
        if is_root:
            d += dirent(label, 0x08, 0, 0)
        else:
            d += dirent(b'.          ', 0x10, node[3], 0)
            d += dirent(b'..         ', 0x10, parent[id(node)], 0)
        sf = node[5]
        for nm, ch in node[2]:
            for e in _lfn_entries(nm, sf[nm]):
                d += e
            d += dirent(sf[nm], 0x10 if ch[1] else 0x20, ch[3], 0 if ch[1] else ch[4])
            if ch[1]:
                parent[id(ch)] = 0 if is_root else node[3]
        put(node[3], bytes(d))
        for nm, ch in node[2]:
            if not ch[1] and ch[4]:
                put(ch[3], open(ch[0], 'rb').read())
    used = len(fat) - 2
    bs = bytearray(bps)
    bs[0:3] = b'\xeb\x58\x90'; bs[3:11] = b'MSWIN4.1'
    struct.pack_into('<HBHBHHBHHHII', bs, 11, bps, spc, rsvd, nfats, 0, 0,
                     0xf8, 0, 63, 255, 0, nsect)
    struct.pack_into('<IHHIHH', bs, 36, fatsz, 0, 0, 2, 1, 6)
    bs[64] = 0x80; bs[66] = 0x29
    struct.pack_into('<I', bs, 67, 0x1d0a2007)
    bs[71:82] = label; bs[82:90] = b'FAT32   '
    bs[510:512] = b'\x55\xaa'
    fsi = bytearray(bps)
    struct.pack_into('<I', fsi, 0, 0x41615252)
    struct.pack_into('<III', fsi, 484, 0x61417272, clusters - used, len(fat))
    fsi[510:512] = b'\x55\xaa'
    for i in range(rsvd):
        out[i] = bytes(bps)
    out[0] = bytes(bs); out[1] = bytes(fsi); out[6] = bytes(bs); out[7] = bytes(fsi)
    fatb = struct.pack('<%dI' % len(fat), *fat)
    for f in range(nfats):
        for i in range(fatsz):
            out[rsvd + f * fatsz + i] = fatb[i * bps:(i + 1) * bps].ljust(bps, b'\0')
    return out

def disk_from_mse(mse, data_src=None):
    # Firmware partition type 0x3f: iBoot's PartitionDxe skips type 0, while
    # RetailOS's firmware locator (RAM 0x08024c4c) takes the first entry of
    # type 0x00 or 0x3f ('?'), else an APM "Apple_MDFW" entry. 0x3f satisfies
    # both; the real device's byte is unverified. Data: FAT32 (type 0x0b is
    # one of the types the OS FAT driver accepts, RAM 0x08143454).
    lbas = {0: mbr([(0x3f, 64, 49152), (0x0b, DATA_LBA, DATA_BLOCKS)])}
    # The data partition is the disk a host sees in disk mode, with its own
    # partition table (the real device's RAM holds an APM 'ER' map of this
    # size: Mac-formatted). Windows-style here: an MBR whose FAT32 entry the
    # OS FAT driver (RAM 0x08143454) accepts, volume at disk block 64.
    vol_start = 64
    inner = bytearray(4096)
    struct.pack_into('<B3sB3sII', inner, 446, 0, b'\xfe\xff\xff', 0x0b,
                     b'\xfe\xff\xff', vol_start, DATA_BLOCKS - vol_start)
    inner[510:512] = b'\x55\xaa'
    lbas[DATA_LBA] = bytes(inner)
    for k, v in fat32_volume(DATA_BLOCKS - vol_start, data_src).items():
        lbas[DATA_LBA + vol_start + k] = v
    for off in range(0, len(mse), 4096):
        # every block, zeros included: a restore writes the whole firmware
        # partition, and sftl fails reads of never-written LBAs
        lbas[64 + off // 4096] = mse[off:off + 4096].ljust(4096, b'\0')
    return lbas

if __name__ == '__main__':
    ram = open(sys.argv[1], 'rb').read()
    mse = open(sys.argv[2], 'rb').read()
    st = Store(); vfl_pages(st, ram)
    lbas = disk_from_mse(mse, sys.argv[4] if len(sys.argv) > 4 else None)
    n = put_lbas(st, lbas)
    st.write(sys.argv[3])
    print('lbas', len(lbas), 'vpages', n, 'pages', len(st.pages))
