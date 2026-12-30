#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""mknand7.py -- synthesize nano 7G cold-boot artifacts from official Apple firmware.

Produces:
  1) vrom_skip2.bin   -- patches the 1-instruction DFU wait in the user's own
                         64 KiB n7g_bootrom.bin (0x3d4c: bne -> nop).
  2) nand.factory.n7pg -- builds a clean cold-boot NAND (VFL + anonymous generic
                          SysCfg + sftl + MBR + Firmware.MSE + FAT32 data disk)
                          directly from Firmware.MSE (or an official .ipsw),
                          requiring NO NanoEmu RAM snapshot.
"""
from __future__ import annotations

import argparse
import hashlib
import os
import struct
import sys
import zipfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

from nandgen import Store, special_page
from nandgen3 import NV, BLOCKS, SIG_BLOCK, CTX, SCFG_V, addr, meta
from nandgen4 import disk_from_mse, put_lbas

# S5L8747 64 KiB boot ROM patch: NOP the boot-state wait loop branch at +0x3d4c
VROM_PATCH_OFF = 0x3D4C
VROM_ORIG_INSN = 0x1A000014  # bne +0x58
VROM_NOP_INSN  = 0xE1A00000  # mov r0, r0 (ARM NOP)

TOTAL_LBAS = 0x3B9ACA
USABLE_BLOCKS = 0x424


def patch_bootrom(src: Path, dst: Path) -> None:
    rom = bytearray(src.read_bytes())
    if len(rom) != 0x10000:
        raise ValueError(f"expected 65536-byte nano 7G bootrom, got {len(rom)} bytes")
    insn, = struct.unpack_from("<I", rom, VROM_PATCH_OFF)
    if insn == VROM_NOP_INSN:
        pass  # already patched
    elif insn == VROM_ORIG_INSN:
        struct.pack_into("<I", rom, VROM_PATCH_OFF, VROM_NOP_INSN)
    else:
        raise ValueError(
            f"unexpected instruction at 0x{VROM_PATCH_OFF:x}: 0x{insn:08x} "
            f"(expected 0x{VROM_ORIG_INSN:08x})"
        )
    dst.parent.mkdir(parents=True, exist_ok=True)
    dst.write_bytes(rom)


def synth_xrmw_sig() -> bytes:
    """Standard 0x600-byte VFL 'xrmw' signature block (public geometry constants)."""
    b = bytearray(0x600)
    b[0:4] = b"xrmw"
    struct.pack_into(
        "<11I",
        b,
        4,
        0,          # flags
        6,          # version
        1,          # num_ce_groups
        1,          # banks_per_ce
        0,
        2,          # channels
        2,          # ces_per_channel
        0x8000,     # pages/geometry parameter
        0,
        1,
        0,
    )
    struct.pack_into("<2I", b, 48, 1, 2)
    b[56:64] = b"1.1 (39A"
    return bytes(b)


def synth_syscfg(serial: str = "ANACHRONANO7", model: str = "MKN52",
                 sw_ver: str = "1.1.2") -> bytes:
    """Synthesize a clean, anonymous 0x2000-byte Apple SysCfg ('gfCS') block."""
    entries: list[tuple[bytes, bytes]] = [
        (b"SrNm", serial.encode("ascii")[:16].ljust(16, b"\x00")),
        (b"FwId", bytes.fromhex("0000000106edce2400270a0000000000")),
        (b"HwId", b"\xff" * 16),
        (b"HwVr", bytes.fromhex("00000000160025000000000000000000")),
        (b"SwVr", sw_ver.encode("ascii")[:16].ljust(16, b"\x00")),
        (b"MLB#", b"ANACHRONANO7MLB0"),
        (b"AccO", bytes.fromhex("01000c00000000000000000000000000")),
        (b"CNTB", bytes.fromhex("00000000c0020000401d0000ffffffff")),
        (b"Mod#", model.encode("ascii")[:16].ljust(16, b"\x00")),
        (b"Regn", bytes.fromhex("01000200020032000000000000000000")),
        (b"BMac", bytes.fromhex("02000000000700000000000000000000")),
    ]
    size = 24 + 20 * len(entries)
    b = bytearray(0x2000)
    struct.pack_into("<4sIIIII", b, 0, b"gfCS", size, 0x2000, 0x00010001, 0, len(entries))
    for i, (tag, val) in enumerate(entries):
        off = 24 + i * 20
        b[off:off + 4] = tag[::-1]
        b[off + 4:off + 20] = val[:16].ljust(16, b"\x00")
    return bytes(b)


def synth_vfl_header() -> bytes:
    """Synthesize the 0x200-byte VFL context header + per-vCAU pointers."""
    hdr = bytearray(0x200)
    struct.pack_into("<IIHHHH", hdr, 0, 0xFFFFFFFF, TOTAL_LBAS, 0, 0x0800,
                     USABLE_BLOCKS, USABLE_BLOCKS)
    for i, (v, blk) in enumerate(CTX):
        struct.pack_into("<HBB", hdr, 0x100 + 4 * i, blk, v, 0)
    ptrs = bytearray(NV * 0x20)
    for v in range(NV):
        struct.pack_into("<H", ptrs, v * 0x20, 1 + v)
    return bytes(hdr) + bytes(ptrs)


def synth_vfl_pages(st: Store) -> None:
    sig = synth_xrmw_sig()
    data, m = special_page(0x8101, 0, [(0, SIG_BLOCK)], 0x600, 1, sig)
    st.put(*addr(0, SIG_BLOCK, 0), data, [m] * 4)

    scfg = synth_syscfg()
    data, m = special_page(0x8105, 0, [(SCFG_V, SIG_BLOCK)], 0x2000, 1, scfg)
    st.put(*addr(SCFG_V, SIG_BLOCK, 0), data, [m] * 4)

    header = synth_vfl_header()
    pages = {0: (header, meta(0x20, 0xFF, 0xFF))}
    for v in range(NV):
        tbl = [0] * BLOCKS
        for cv, cb in CTX:
            if cv == v:
                tbl[cb] = 0xBFF1
        if v == 0:
            tbl[SIG_BLOCK] = 0x8101
        if v == SCFG_V:
            tbl[SIG_BLOCK] = 0x8105
        pages[1 + v] = (struct.pack("<%dH" % BLOCKS, *tbl), meta(0x20, v, 0))
    pages[1 + NV] = (header, meta(0x20, 0xFF, 0xFF))
    for v, b in CTX[:4]:
        for p, (d, mm) in pages.items():
            st.put(*addr(v, b, p), d, [mm] * 4)


def load_mse(source: Path) -> bytes:
    if zipfile.is_zipfile(source):
        with zipfile.ZipFile(source) as zf:
            for name in zf.namelist():
                if name.endswith("Firmware.MSE"):
                    return zf.read(name)
            raise ValueError(f"no Firmware.MSE found inside {source}")
    return source.read_bytes()


def build_nand7(mse_or_ipsw: Path, out_path: Path, data_dir: Path | None = None) -> tuple[int, int]:
    mse = load_mse(mse_or_ipsw)
    st = Store()
    synth_vfl_pages(st)
    lbas = disk_from_mse(mse, str(data_dir) if data_dir else None)
    vp = put_lbas(st, lbas)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    st.write(str(out_path))
    return len(lbas), len(st.pages)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    sub = ap.add_subparsers(dest="cmd", required=True)

    p_rom = sub.add_parser("patch-bootrom", help="Patch n7g_bootrom.bin -> vrom_skip2.bin")
    p_rom.add_argument("bootrom", type=Path)
    p_rom.add_argument("-o", "--out", type=Path, required=True)

    p_nand = sub.add_parser("build-nand", help="Synthesize nand.factory.n7pg from Firmware.MSE or .ipsw")
    p_nand.add_argument("firmware", type=Path, help="Firmware.MSE or official iPod nano 7G .ipsw")
    p_nand.add_argument("-o", "--out", type=Path, required=True)
    p_nand.add_argument("--data-dir", type=Path, default=None, help="Optional FAT32 data partition folder")

    args = ap.parse_args()
    if args.cmd == "patch-bootrom":
        patch_bootrom(args.bootrom, args.out)
        print(f"patched {args.out} ({args.out.stat().st_size} bytes, sha256={hashlib.sha256(args.out.read_bytes()).hexdigest()[:16]})")
    elif args.cmd == "build-nand":
        lbas, pages = build_nand7(args.firmware, args.out, args.data_dir)
        print(f"built {args.out}: {lbas} LBAs, {pages} NAND pages ({args.out.stat().st_size / 1048576:.1f} MiB)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
