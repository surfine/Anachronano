#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""mse_n6.py -- offline pack/split for the iPod nano 6 (S5L8723) Firmware.MSE.

The nano 6 MSE (UpdaterFamilyID 36, build 36B10147) holds 9 partition
slots: disk diag appl lbat bdsw bdhw chrg osos (GID/AES encrypted, format 3)
and rsrc (plaintext FAT16, format 4).

  mse_n6.py pack   Firmware.MSE OUT.img1 OUT.json [slot ...]
      Concatenates the encrypted bodies of the given slots (default: all
      encrypted slots except osos) into one IMG1 for
      `wInd3x decrypt OUT.img1 OUT.dec`.  The nano 6 partition headers use
      the magic "8732", but wInd3x only accepts a real DFU image magic
      ("8723" == Nano6), so a synthetic header is built here.

  mse_n6.py split  Firmware.MSE OUT.json OUT.dec OUTDIR
      Undoes the cross-image CBC chaining (every image is encrypted with
      IV=0, so image k's first plaintext block was xored with image k-1's
      last ciphertext block during the batch decrypt) and writes
      OUTDIR/<slot>.dec  (IMG1, format byte 4, plaintext body) plus
      OUTDIR/<slot>.img1 (the original encrypted partition image).

  mse_n6.py slots  Firmware.MSE
      Lists the slots with their offsets and body sizes.
"""
import json
import os
import struct
import sys

MAGIC_N6_PART = b'8723'   # partition image magic used by the nano 6 MSE
MAGIC_N6_DFU = b'8723'    # DFU image magic wInd3x expects for a Nano 6
HDR = 0x400               # body offset of a Nano 6 IMG1
DEFAULT_SLOTS = ['fv00', 'appl', 'gpfw', 'lbat', 'chrg', 'bdhw', 'bdsw',
                 'disk', 'diag', 'osos']
ORDER = ['disk', 'diag', 'appl', 'lbat', 'bdsw', 'bdhw', 'chrg', 'fv00',
         'gpfw', 'osos']


def slots(mse):
    """Return [(name, offset, format, body_len)] for every slot in the MSE."""
    out = []
    for i in range(16):
        e = mse[0x5000 + i * 40:0x5000 + i * 40 + 40]
        if e[:4] == bytes(4):
            continue
        name = e[4:8][::-1].decode(errors='replace').strip()
        off = struct.unpack_from('<I', e, 12)[0] + 0x1000
        img = mse[off:off + HDR]
        if img[:4] != MAGIC_N6_PART:
            continue
        fmt = img[7]
        body = struct.unpack_from('<I', img, 0xc)[0]
        body = (body + 15) & ~15          # ciphertext is padded to 0x10
        out.append((name, off, fmt, body))
    return out


def bootloader_body(path):
    """Return (header, ciphertext body) of a standalone Nano 6 DFU image."""
    d = open(path, 'rb').read()
    assert d[0:4] == MAGIC_N6_DFU and d[4:7] == b'2.0', 'not a nano 6 IMG1'
    body = (struct.unpack_from('<I', d, 0xc)[0] + 15) & ~15
    return d[:HDR], d[HDR:HDR + body], body


def pack(mse_path, out_img, out_json, only=None, bootloader=None):
    mse = open(mse_path, 'rb').read()
    found = {n: (off, fmt, body) for n, off, fmt, body in slots(mse)}
    order = [s for s in ORDER if s in found]
    if only:
        order = [s for s in order if s in only]
    parts, meta, pos = [], [], 0
    if bootloader:
        # the bootloader is a standalone DFU image, not an MSE slot; it is
        # encrypted the same way (format 3, GID key, IV 0), so it can ride
        # along in the same batch and be split back out afterwards
        hdr, b, body = bootloader_body(bootloader)
        parts.append(b)
        meta.append({'slot': 'bootloader', 'mse_off': -1, 'file': bootloader,
                     'body': body, 'pos': pos})
        pos += body
    for name in order:
        off, fmt, body = found[name]
        if fmt != 3:
            print('skip %s (format %d, not encrypted)' % (name, fmt))
            continue
        b = mse[off + HDR:off + HDR + body]
        assert len(b) == body and len(b) % 16 == 0, (name, len(b), body)
        parts.append(b)
        meta.append({'slot': name, 'mse_off': off, 'body': body, 'pos': pos})
        pos += body
    blob = b''.join(parts)

    # Synthetic Nano 6 DFU image: magic "8723", version "2.0", format 3.
    hdr = bytearray(HDR)
    hdr[0:4] = MAGIC_N6_DFU
    hdr[4:8] = b'2.0\x03'
    struct.pack_into('<I', hdr, 0x08, 0)              # entrypoint
    struct.pack_into('<I', hdr, 0x0c, len(blob))      # body length
    struct.pack_into('<I', hdr, 0x10, len(blob) + 0x380)
    struct.pack_into('<I', hdr, 0x14, len(blob) + 0x80)
    struct.pack_into('<I', hdr, 0x18, 0x300)
    open(out_img, 'wb').write(bytes(hdr) + blob + b'S' * 0x80 + b'C' * 0x300)
    json.dump(meta, open(out_json, 'w'), indent=1)
    print('packed %d images, %d bytes -> %s' % (len(meta), len(blob), out_img))
    for m in meta:
        print('  %-6s mse_off=0x%x body=%d pos=%d' %
              (m['slot'], m['mse_off'], m['body'], m['pos']))


def split(mse_path, idx_path, dec_path, outdir):
    mse = open(mse_path, 'rb').read()
    dec = open(dec_path, 'rb').read()
    plain = dec[HDR:]
    os.makedirs(outdir, exist_ok=True)
    prev_last = None
    for m in json.load(open(idx_path)):
        off, body, pos = m['mse_off'], m['body'], m['pos']
        if off < 0:                      # standalone image (bootloader)
            raw = open(m['file'], 'rb').read()
            hdr = bytearray(raw[:HDR])
            cipher = raw[HDR:HDR + body]
        else:
            hdr = bytearray(mse[off:off + HDR])
            cipher = mse[off + HDR:off + HDR + body]
        p = bytearray(plain[pos:pos + body])
        assert len(p) == body, (m['slot'], len(p), body)
        if prev_last is not None:
            # undo the CBC chain that ran across the image boundary
            for j in range(16):
                p[j] ^= prev_last[j]
        prev_last = cipher[-16:]
        hdr[7] = 4                       # plaintext
        open(os.path.join(outdir, '%s.dec' % m['slot']), 'wb').write(
            bytes(hdr) + bytes(p))
        if off >= 0:
            open(os.path.join(outdir, '%s.img1' % m['slot']), 'wb').write(
                mse[off:off + HDR + struct.unpack_from('<I', mse, off + 0x10)[0]])
        print('%-6s %8d  first16=%s' % (m['slot'], body, bytes(p[:16]).hex()))


def extract(mse_path, outdir):
    """Write every slot of the MSE out as a standalone IMG1 file."""
    mse = open(mse_path, 'rb').read()
    os.makedirs(outdir, exist_ok=True)
    for name, off, fmt, body in slots(mse):
        total = struct.unpack_from('<I', mse, off + 0x10)[0]
        img = mse[off:off + total]
        path = os.path.join(outdir, '%s.img1' % name)
        open(path, 'wb').write(img)
        print('%-6s %9d bytes  format=%d  -> %s' % (name, len(img), fmt, path))


if __name__ == '__main__':
    cmd = sys.argv[1]
    if cmd == 'extract':
        extract(sys.argv[2], sys.argv[3])
    elif cmd == 'pack':
        rest = sys.argv[5:]
        bootloader = None
        if '--bootloader' in rest:
            i = rest.index('--bootloader')
            bootloader = rest[i + 1]
            rest = rest[:i]
        pack(sys.argv[2], sys.argv[3], sys.argv[4], rest or None, bootloader)
    elif cmd == 'split':
        split(sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5])
    elif cmd == 'slots':
        for n, off, fmt, body in slots(open(sys.argv[2], 'rb').read()):
            print('%-6s off=0x%08x format=%d body=%d' % (n, off, fmt, body))
    else:
        raise SystemExit(__doc__)
