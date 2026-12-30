#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""mse_batch.py -- one-DFU-session decryption of every encrypted MSE image.

  mse_batch.py pack  Firmware.MSE batch.img1 batch.json
      concatenates the GID-encrypted bodies (format 3 slots) into one IMG1
      for `wInd3x decrypt batch.img1 batch.dec` (CBC runs across the joins)
  mse_batch.py split Firmware.MSE batch.json batch.dec OUTDIR
      undoes the cross-image chaining (each image's IV is 0: its first block
      is xored with the previous image's last ciphertext block) and writes
      OUTDIR/<slot>.dec, a format-4 IMG1 (original header, format byte 4)
      with the plaintext body, as wInd3x writes single images
"""
import json, struct, sys

def slots(mse):
    out = []
    for i in range(16):
        e = mse[0x5000 + i * 40:0x5000 + i * 40 + 40]
        if e[:4] == b'\0' * 4:
            continue
        name = e[4:8][::-1].decode()
        off = struct.unpack_from('<I', e, 12)[0] + 0x1000
        img = mse[off:off + 0x400]
        if img[:4] != b'8740':
            continue
        body = (struct.unpack_from('<I', img, 0xc)[0] + 15) & ~15  # ciphertext is padded
        out.append((name, off, img[7], body))
    return out

def pack(mse_path, out, idx):
    mse = open(mse_path, 'rb').read()
    parts, meta, pos, hdr = [], [], 0, None
    order = ['fv00', 'appl', 'gpfw', 'lbat', 'chrg', 'bdhw', 'bdsw', 'disk', 'diag']
    found = {name: (off, fmt, body) for name, off, fmt, body in slots(mse)}
    for name in order:   # boot-critical first; rsrc (plaintext FAT16 body) and
        off, fmt, body = found[name]   # osos (osos.dec exists) are not needed
        assert fmt == 3, name
        b = mse[off + 0x400:off + 0x400 + body]
        assert len(b) % 16 == 0
        if hdr is None:
            hdr = bytearray(mse[off:off + 0x400])
        meta.append({'slot': name, 'mse_off': off, 'body': body, 'pos': pos})
        parts.append(b); pos += body
    allb = b''.join(parts)
    struct.pack_into('<I', hdr, 0xc, len(allb))
    open(out, 'wb').write(bytes(hdr) + allb)
    json.dump(meta, open(idx, 'w'), indent=1)
    print('packed', len(meta), 'images,', len(allb), 'bytes')

def split(mse_path, idx, dec_path, outdir):
    mse = open(mse_path, 'rb').read()
    dec = open(dec_path, 'rb').read()
    plain = dec[0x400:]
    prev_last = None
    for m in json.load(open(idx)):
        off, body, pos = m['mse_off'], m['body'], m['pos']
        p = bytearray(plain[pos:pos + body])
        assert len(p) == body, (m['slot'], len(p), body)
        if pos:
            c_prev = mse_prev[-16:]
            for j in range(16):
                p[j] ^= c_prev[j]
        mse_prev = mse[off + 0x400:off + 0x400 + body]
        hdr = bytearray(mse[off:off + 0x400]); hdr[7] = 4
        open('%s/%s.dec' % (outdir, m['slot']), 'wb').write(bytes(hdr) + bytes(p))
        open('%s/%s.img1' % (outdir, m['slot']), 'wb').write(
            mse[off:off + 0x400 + struct.unpack_from('<I', mse, off + 0x10)[0]])
        print(m['slot'], body, bytes(p[:16]).hex())

if __name__ == '__main__':
    if sys.argv[1] == 'pack':
        pack(*sys.argv[2:5])
    else:
        split(*sys.argv[2:6])
