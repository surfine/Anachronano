#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""gidtab.py -- build the GID-key answer table for the nano7 QEMU AES model.

The S5L8740 GID key never leaves the chip. Two kinds of known answers exist:
 * decrypt: an IMG1 as shipped (format 3, body AES-128-CBC with the GID key,
   IV 0) and the same image decrypted on the device (wInd3x decrypt) give
   D(C_i) = P_i ^ C_{i-1} for every body block;
 * encrypt: every IMG1 header carries E(SHA1(header[0:0x40])[0:16]) at +0x40
   (the header check of the bootrom and iBoot's ROMBootValidator).
Output "N7GID1\\0\\0" + records {u8 dir (0 decrypt, 1 encrypt), in[16], out[16]}.

  gidtab.py OUT [--mse Firmware.MSE ...] [--img1 X.img1 ...] [--pair C.img1:P.dec ...]
"""
import argparse, hashlib, struct

def img1_headers_from_mse(mse):
    for i in range(16):
        e = mse[0x5000 + i * 40:0x5000 + i * 40 + 40]
        if e[:4] == b'\0' * 4:
            continue
        off = struct.unpack_from('<I', e, 12)[0] + 0x1000
        if mse[off:off + 4] == b'8740':
            yield e[4:8][::-1].decode(), mse[off:off + 0x400]

def enc_record(hdr):
    return (1, hashlib.sha1(hdr[:0x40]).digest()[:16], hdr[0x40:0x50])

def dec_records(c, p):
    n = min(struct.unpack_from('<I', c, 0xc)[0], struct.unpack_from('<I', p, 0xc)[0])
    n = (n + 15) & ~15
    n = min(n, len(c) - 0x400, len(p) - 0x400) & ~15
    prev = bytes(16)
    for i in range(0, n, 16):
        ci = c[0x400 + i:0x400 + i + 16]
        pi = p[0x400 + i:0x400 + i + 16]
        yield (0, ci, bytes(a ^ b for a, b in zip(pi, prev)))
        prev = ci

if __name__ == '__main__':
    ap = argparse.ArgumentParser()
    ap.add_argument('out')
    ap.add_argument('--mse', action='append', default=[])
    ap.add_argument('--img1', action='append', default=[])
    ap.add_argument('--pair', action='append', default=[])
    a = ap.parse_args()
    recs = {}
    for m in a.mse:
        for name, hdr in img1_headers_from_mse(open(m, 'rb').read()):
            r = enc_record(hdr); recs[(r[0], r[1])] = r
    for f in a.img1:
        r = enc_record(open(f, 'rb').read(0x400)); recs[(r[0], r[1])] = r
    nd = 0
    for pr in a.pair:
        c, p = pr.split(':')
        c, p = open(c, 'rb').read(), open(p, 'rb').read()
        r = enc_record(c[:0x400]); recs[(r[0], r[1])] = r
        for r in dec_records(c, p):
            recs[(r[0], r[1])] = r; nd += 1
    with open(a.out, 'wb') as f:
        f.write(b'N7GID1\0\0')
        # those for encrypting first: nano7_aes.c looks no further for them
        for d, i, o in sorted(recs.values(), key=lambda r: -r[0]):
            f.write(bytes([d]) + i + o)
    print('%d records (%d decrypt blocks, %d encrypt)' % (len(recs), nd, sum(1 for k in recs if k[0] == 1)))
