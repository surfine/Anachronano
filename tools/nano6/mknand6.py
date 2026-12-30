#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""mknand6.py -- synthesize a bootable iPod nano 6G (S5L8723) NAND image
directly from Apple's official iPod_1.2_36B10147.ipsw (or Firmware.MSE).

No physical NAND dump is required:
  - Extracts Firmware.MSE and its plaintext (format-4) rsrc FAT16 partition
    directly from the official IPSW.
  - Builds clean, anonymous S5L8723 Whimory VFL/FTL metadata blocks (zero
    device-unique serials or keys) and MBR partitions.
  - Writes N6ND0001 (raw pages, compatible with every build) or N6NZ0001
    (--pack, lossless per-page zlib, ~10x smaller and natively supported by
    nano6_fmss.c).
"""
from __future__ import annotations

import argparse
import struct
import sys
import zipfile
import zlib
from pathlib import Path

PAGE_RAW = 16384
SECTOR_DATA = 1024
SECTOR_STRIDE = 1077
SECTOR_DATA_OFF = 63

VFL_SEED = 0xAABBCCDD


def encode_page(payload8k: bytes, meta10: bytes) -> bytes:
    """Pack an 8192-byte logical page + 10-byte spare tag into 16384-byte raw NAND."""
    assert len(meta10) == 10
    p8 = payload8k.ljust(8192, b"\x00")[:8192]
    out = bytearray(PAGE_RAW)
    for j in range(8):
        hdr_off = 0 if j == 0 else (10 + j * SECTOR_STRIDE)
        out[hdr_off:hdr_off + 10] = meta10
        d_off = SECTOR_DATA_OFF + j * SECTOR_STRIDE
        out[d_off:d_off + SECTOR_DATA] = p8[j * SECTOR_DATA:(j + 1) * SECTOR_DATA]
    return bytes(out)


def encode_data_page(lpn: int, seq: int, payload8k: bytes) -> bytes:
    meta = struct.pack("<IIBB", lpn, seq, 0xFF, 0x40)
    return encode_page(payload8k, meta)


def lpn_to_linear_row(lpn: int) -> int:
    """Inverse of nano6_fmss.c's n6_volume_page mapping (physical block = vblk*2 + 6)."""
    return ((lpn & ~255) + 0x300) | ((lpn & 1) << 7) | ((lpn & 254) >> 1)


def load_mse_and_rsrc(source: Path) -> tuple[bytes, bytes]:
    if zipfile.is_zipfile(source):
        with zipfile.ZipFile(source) as zf:
            mse = None
            for name in zf.namelist():
                if name.endswith("Firmware.MSE"):
                    mse = zf.read(name)
                    break
            if mse is None:
                raise ValueError(f"Firmware.MSE not found inside {source}")
    else:
        mse = source.read_bytes()

    # Locate the plaintext (format-4) rsrc slot inside Firmware.MSE
    rsrc = None
    for i in range(16):
        e = mse[0x5000 + i * 40:0x5000 + i * 40 + 40]
        if e[:4] == b"\x00\x00\x00\x00":
            continue
        slot = e[4:8][::-1].decode("ascii", errors="replace").strip()
        if slot == "rsrc":
            off = struct.unpack_from("<I", e, 12)[0] + 0x1000
            if mse[off:off + 4] != b"8723" or mse[off + 7] != 4:
                raise ValueError("unexpected rsrc IMG1 header in Firmware.MSE")
            body_len = struct.unpack_from("<I", mse, off + 0x0C)[0]
            rsrc = mse[off + 0x400:off + 0x400 + body_len]
            break
    if rsrc is None:
        raise ValueError("rsrc partition not found in Firmware.MSE")
    return mse, rsrc


def build_outer_mbr() -> bytes:
    b = bytearray(8192)
    # Partition 0: FAT32 data (0x0c) at LBA 49216 (0xc040), size 938432 (0xe51c0)
    struct.pack_into("<B3sB3sII", b, 446 + 0, 0x80, b"\x10\x0e\x03", 0x0C, b"\x79\x3c\x3d", 49216, 938432)
    # Partition 1: Firmware.MSE (0x3f) at LBA 64 (0x40), size 49152 (0xc000)
    struct.pack_into("<B3sB3sII", b, 446 + 16, 0x00, b"\x01\x02\x00", 0x3F, b"\x10\x0d\x03", 64, 49152)
    # Partition 2: metadata (0x3e) at LBA 1, size 4
    struct.pack_into("<B3sB3sII", b, 446 + 32, 0x00, b"\x00\x02\x00", 0x3E, b"\x00\x05\x00", 1, 4)
    b[510:512] = b"\x55\xaa"
    return bytes(b)


def build_inner_mbr() -> bytes:
    b = bytearray(8192)
    # Single FAT32 partition starting at sector 64, size 938368 (0xe5180)
    struct.pack_into("<B3sB3sII", b, 446, 0x80, b"\x01\x02\x00", 0x0C, b"\x69\x2f\x3a", 64, 938368)
    b[510:512] = b"\x55\xaa"
    return bytes(b)


def vfl_sign(buf2k: bytearray) -> bytes:
    s = VFL_SEED
    x = VFL_SEED
    for w, in struct.iter_unpack("<I", buf2k[:0x7F8]):
        s = (s + w) & 0xFFFFFFFF
        x ^= w
    struct.pack_into("<II", buf2k, 0x7F8, s, x)
    return bytes(buf2k)


def build_vfl_ctx(gen: int, page_off: int, ftl_ctrl_vblk: int) -> bytes:
    """Clean Whimory VFL context page (2048-byte struct inside 8192-byte page)."""
    b = bytearray(0x800)
    struct.pack_into("<I", b, 0x00, gen)
    struct.pack_into("<I", b, 0x04, (~gen + 1) & 0xFFFFFFFF)
    struct.pack_into("<I", b, 0x08, 1)            # active VFL block = 1
    struct.pack_into("<I", b, 0x0C, page_off << 16)
    struct.pack_into("<I", b, 0x10, 6)            # first usable block
    struct.pack_into("<I", b, 0x14, 0x30000)
    struct.pack_into("<I", b, 0x18, 2)
    struct.pack_into("<HH", b, 0x28, 2, 4)        # VFL ctrl blocks
    for off in range(0x2C, 0x1A0, 2):
        struct.pack_into("<H", b, off, 0xFFF0)
    for off in range(0x1A0, 0x1A6, 2):
        struct.pack_into("<H", b, off, 0xFFFF)
    struct.pack_into("<H", b, 0x1A6, 0)           # zero bad-block remaps
    # VFL FTL control block list at +0x68e
    struct.pack_into("<HHHH", b, 0x68E, 1, 2, 3, 4)
    struct.pack_into("<HHHHH", b, 0x696, 0x07A0, 0x07A0, 0, 3, ftl_ctrl_vblk)
    struct.pack_into("<HH", b, 0x6DA, 0x0011, 0x0015)
    struct.pack_into("<I", b, 0x7F4, 2)
    signed = vfl_sign(b)
    return signed.ljust(8192, b"\x00")


def build_ftl_checkpoint(pages: dict[int, bytes]) -> None:
    """Write clean Whimory FTL checkpoint in blocks 3864 & 3865 (vblk 0x78c)."""
    # Page 0 (type 0x46): wear/status flags
    p0 = bytearray(8192)
    for i in range(1, 23):
        struct.pack_into("<H", p0, i * 2, 1)
    for i in range(0x78C, 0x7A0):
        struct.pack_into("<H", p0, i * 2, 1)

    # Page 1 (type 0x44): logical->virtual block map (0 -> 1, i -> i + 3 for 1..1928)
    p1 = bytearray(8192)
    struct.pack_into("<H", p1, 0, 1)
    for i in range(1, 1929):
        struct.pack_into("<H", p1, i * 2, i + 3)

    # Page 2 (type 0x45): free-list / valid-page bitmap (first 0x400 bytes 0xFF, rest 0x00)
    p2 = b"\xff" * 0x400 + b"\x00" * (8192 - 0x400)

    # Page 3 (type 0x43): FTL context header (seq 0xFFFFFFF9 at page 3 of blk 3864)
    p3 = bytearray(8192)
    struct.pack_into("<I", p3, 0x00, 0xFFFFFFF9)
    struct.pack_into("<I", p3, 0x04, 2)
    struct.pack_into("<HH", p3, 0x08, 0x0012, 0x0003)
    struct.pack_into("<HH", p3, 0x0C, 0x0000, 0x0002)
    # Spare pool virtual blocks 0x78d..0x79f
    for k in range(19):
        struct.pack_into("<H", p3, 0x10 + k * 2, 0x078D + k)
    struct.pack_into("<I", p3, 0x38, 0x00078C02)
    struct.pack_into("<I", p3, 0x80, 0x00078C00)
    for off in range(0x84, 0x110, 4):
        struct.pack_into("<I", p3, off, 0xFFFFFFFF)
    struct.pack_into("<II", p3, 0x110, 0x00078C03, 0x00078C04)
    # Active log block descriptors:
    #   slot 0: vblk 0x78d (phys 3866, LBN 0x0000 -> LPN 0x0000)
    #   slot 1: vblk 0x78e (phys 3868, LBN 0x0060 -> LPN 0x6020)
    #   slots 2..17: unused (vblk=0xFFFF, lbn=0xFFFF)
    struct.pack_into("<HH", p3, 0x1A8, 0x078D, 0x0000)
    struct.pack_into("<HH", p3, 0x1B0, 1, 1)
    struct.pack_into("<I", p3, 0x1B4, 1)
    struct.pack_into("<HH", p3, 0x1BC, 0x078E, 0x0060)
    struct.pack_into("<HH", p3, 0x1C4, 1, 1)
    struct.pack_into("<I", p3, 0x1C8, 0)
    for slot in range(16):
        base = 0x1D0 + slot * 20
        struct.pack_into("<I", p3, base, 0xFFFFFFFF)
        struct.pack_into("<I", p3, base + 12, 1)
    struct.pack_into("<I", p3, 0x30C, 2)
    struct.pack_into("<HH", p3, 0x314, 3, 0x078C)
    struct.pack_into("<II", p3, 0x318, 0x00078C06, 1)
    struct.pack_into("<I", p3, 0x320, 0x00078C01)
    for off in range(0x324, 0x3C8, 4):
        struct.pack_into("<I", p3, off, 0xFFFFFFFF)
    struct.pack_into("<II", p3, 0x3CC, 5, 0x00078C05)
    struct.pack_into("<I", p3, 0x3D4, 0xFFFFFFFF)
    struct.pack_into("<HHHH", p3, 0x7F8, 0x0001, 0x4656, 0xFFFE, 0xB9A9)

    # Companion pages in block 3865 (pages 0..2)
    q0 = bytearray(8192)
    struct.pack_into("<H", q0, 2, 9)
    struct.pack_into("<H", q0, 0xC6, 1)
    struct.pack_into("<H", q0, 0xF1A, 2)
    q1 = bytearray(b"\xff" * 8192)
    struct.pack_into("<H", q1, 0, 0)
    struct.pack_into("<H", q1, 0x240, 0)
    q2 = bytearray(8192)
    struct.pack_into("<HH", q2, 0x1FFC, 3, 1)

    pages[3864 * 128 + 0] = encode_page(bytes(p0), bytes.fromhex("ffffffff0000ffffff46"))
    pages[3864 * 128 + 1] = encode_page(bytes(p1), bytes.fromhex("fdffffff0000ffffff44"))
    pages[3864 * 128 + 2] = encode_page(bytes(p2), bytes.fromhex("fbffffff0100ffffff45"))
    pages[3864 * 128 + 3] = encode_page(bytes(p3), bytes.fromhex("f9ffffff0000ffffff43"))

    pages[3865 * 128 + 0] = encode_page(bytes(q0), bytes.fromhex("feffffff0000ffffff49"))
    pages[3865 * 128 + 1] = encode_page(bytes(q1), bytes.fromhex("fcffffff0000ffffff45"))
    pages[3865 * 128 + 2] = encode_page(bytes(q2), bytes.fromhex("faffffff0000ffffff47"))


def build_reserved_blocks(pages: dict[int, bytes]) -> None:
    """Blocks 4091..4095: NANDDRIVERSIGN, generic DEVICEUNIQUEINFO, DEVICEINFOBBT."""
    a5 = b"\xa5" * 10

    # Block 4091: NANDDRIVERSIGN
    sig = bytearray(8192)
    sig[0:14] = b"NANDDRIVERSIGN"
    struct.pack_into("<I", sig, 0x34, 0x108)
    sig[0x38:0x3C] = b"\x0011C"
    struct.pack_into("<I", sig, 0x3C, 5)
    sig[0x40:0x4E] = b"version string"
    sig_raw = encode_page(bytes(sig), a5)
    for p in range(128):
        pages[4091 * 128 + p] = sig_raw

    # Blocks 4092..4093: anonymous DEVICEUNIQUEINFO
    dui0 = bytearray(8192)
    dui0[0:16] = b"DEVICEUNIQUEINFO"
    struct.pack_into("<I", dui0, 0x34, 0x2000)
    dui0[0x38:] = b"\xff" * (8192 - 0x38)
    dui0_raw = encode_page(bytes(dui0), a5)
    dui1_raw = encode_page(b"\xff" * 8192, a5)
    for blk in (4092, 4093):
        for p in range(128):
            pages[blk * 128 + p] = dui0_raw if (p % 2 == 0) else dui1_raw

    # Blocks 4094..4095: DEVICEINFOBBT (marks 4091..4095 reserved)
    bbt = bytearray(8192)
    bbt[0:13] = b"DEVICEINFOBBT"
    struct.pack_into("<I", bbt, 0x10, 4)
    for idx, rblk in enumerate((4095, 4094, 4093, 4092, 4091)):
        struct.pack_into("<I", bbt, 0x14 + idx * 4, rblk)
    bbt[0x28:0x34] = b"\xff" * 12
    struct.pack_into("<I", bbt, 0x34, 0x200)
    bbt[0x38:0x238] = b"\xff" * 0x200
    bbt[0x38] = 0xFE          # block 0 reserved
    bbt[0x237] = 0x07         # blocks 4091..4095 reserved
    bbt_raw = encode_page(bytes(bbt), a5)
    for blk in (4094, 4095):
        for p in range(128):
            pages[blk * 128 + p] = bbt_raw


def build_nand6(source: Path, out_path: Path, pack: bool = False) -> int:
    mse, rsrc = load_mse_and_rsrc(source)
    pages: dict[int, bytes] = {}

    # 1. Reserved blocks (4091..4095)
    build_reserved_blocks(pages)

    # 2. VFL context in block 1 starting at page 0 (gen=1 at p=0..7 pointing to FTL ctrl vblk 0x78c)
    vfl_meta = struct.pack("<IIBB", 0xFFFFFFFF, 0xFFFFFFFF, 0x00, 0x80)
    vfl_raw = encode_page(build_vfl_ctx(1, 0x08, 0x078C), vfl_meta)
    for p in range(0, 8):
        pages[128 + p] = vfl_raw

    # 3. FTL checkpoint in blocks 3864..3865
    build_ftl_checkpoint(pages)

    # 4. Outer MBR (LPN 0x00 -> blk 3866 p=0) & Inner MBR (LPN 0x6020 -> blk 3868 p=0)
    pages[3866 * 128 + 0] = encode_data_page(0x0000, 1, build_outer_mbr())
    pages[3868 * 128 + 0] = encode_data_page(0x6020, 2, build_inner_mbr())

    # 5. Firmware.MSE starting at LPN 0x20 (seq=53)
    #    LPN 0x20..0xff live in remapped vblk 0 (phys 3906 even, 3907 odd);
    #    LPN 0x100+ live at linear row lpn_to_linear_row(lpn).
    n_mse = (len(mse) + 8191) // 8192
    for k in range(n_mse):
        lpn = 0x20 + k
        chunk = mse[k * 8192:(k + 1) * 8192]
        if lpn < 0x100:
            row = (3906 + (lpn & 1)) * 128 + (lpn >> 1)
        else:
            row = lpn_to_linear_row(lpn)
        pages[row] = encode_data_page(lpn, 53, chunk)

    # 6. Plaintext rsrc FAT16 starting at LPN 0x6040 (seq=51)
    n_rsrc = (len(rsrc) + 8191) // 8192
    for k in range(n_rsrc):
        lpn = 0x6040 + k
        chunk = rsrc[k * 8192:(k + 1) * 8192]
        pages[lpn_to_linear_row(lpn)] = encode_data_page(lpn, 51, chunk)

    # Write N6ND0001 or N6NZ0001
    out_path.parent.mkdir(parents=True, exist_ok=True)
    ordered = sorted(pages.items())
    with out_path.open("wb") as f:
        if pack:
            f.write(struct.pack("<8sI", b"N6NZ0001", len(ordered)))
            for row, raw in ordered:
                z = zlib.compress(raw, 6)
                f.write(struct.pack("<IIII", 0, row, len(raw), len(z)))
                f.write(z)
        else:
            f.write(struct.pack("<8sI", b"N6ND0001", len(ordered)))
            for row, raw in ordered:
                f.write(struct.pack("<III", 0, row, len(raw)))
                f.write(raw)
    return len(ordered)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("firmware", type=Path, help="Official iPod_1.2_36B10147.ipsw or Firmware.MSE")
    ap.add_argument("-o", "--out", type=Path, required=True, help="Output nand-full2.bin (or .n6nz with --pack)")
    ap.add_argument("--pack", action="store_true", help="Write compressed N6NZ0001 format (~10x smaller)")
    args = ap.parse_args()
    count = build_nand6(args.firmware, args.out, pack=args.pack)
    mb = args.out.stat().st_size / 1048576.0
    print(f"built {args.out}: {count} pages ({mb:.1f} MiB, {'N6NZ0001' if args.pack else 'N6ND0001'})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
