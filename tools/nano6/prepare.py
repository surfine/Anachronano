#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Build bootloader-fs.dec and bootloader-diag.dec from official N20 bootloader.dec."""
import argparse
import lzma
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

FV_SECTION_OFF = 0xBF30
FV_SECTION_END = FV_SECTION_OFF + 0x16F18
FV_SIZE = 251680
PE_FS_SLOT_SIZE = 0xC2C0
PE_SYSINFO_SLOT_SIZE = 0x1480


def _compile_pe(driver_src: Path, pad_target: int, tmp: Path, stem: str) -> bytes:
    elf = tmp / f"{stem}.elf"
    driver = tmp / f"{stem}.pe"
    subprocess.run([
        "arm-none-eabi-gcc", "-Os", "-mthumb", "-mcpu=arm1176jzf-s",
        "-std=gnu11", "-ffreestanding", "-ffunction-sections",
        "-fno-builtin", "-nostdlib",
        f"-Wl,-T,{HERE}/nano6_fs.ld,--emit-relocs",
        str(driver_src), "-o", str(elf),
    ], check=True)
    import elf2pe
    elf2pe.build_pe(elf, driver, pad_target=pad_target)
    pe_bytes = driver.read_bytes()
    if len(pe_bytes) != pad_target:
        raise ValueError(f"driver PE size {len(pe_bytes)} != {pad_target}")
    return pe_bytes


def build_variant(loader: Path, driver_src: Path, inject_sysinfo: bool = False) -> bytes:
    raw = bytearray(loader.read_bytes())
    if len(raw) != 147200 or raw[FV_SECTION_OFF:FV_SECTION_OFF + 4] != bytes.fromhex("186f0102"):
        raise ValueError("Expected a decrypted N20 bootloader.dec (147200 bytes)")
    start = FV_SECTION_OFF + struct.unpack_from("<H", raw, FV_SECTION_OFF + 20)[0]
    fv = bytearray(lzma.LZMADecompressor(format=lzma.FORMAT_ALONE).decompress(
        raw[start:FV_SECTION_END], max_length=FV_SIZE + 1))
    pe = fv.rfind(b"MZ\0\0", 0x2DF58, 0x2E050)
    if len(fv) != FV_SIZE or pe < 0:
        raise ValueError("Unexpected EFI firmware volume layout; no image was written")

    with tempfile.TemporaryDirectory() as tmp:
        tmp_path = Path(tmp)
        fv[pe:pe + PE_FS_SLOT_SIZE] = _compile_pe(driver_src, PE_FS_SLOT_SIZE, tmp_path, "driver")
        if inject_sysinfo:
            pe2 = fv.rfind(b"MZ\0\0", 0x3C180, 0x3C280)
            if pe2 < 0:
                raise ValueError("Unexpected EFI firmware volume layout (missing SysInfo slot)")
            fv[pe2:pe2 + PE_SYSINFO_SLOT_SIZE] = _compile_pe(
                HERE / "sysinfo.c", PE_SYSINFO_SLOT_SIZE, tmp_path, "sysinfo")

    stream = bytearray(lzma.compress(
        fv, format=lzma.FORMAT_ALONE,
        filters=[dict(id=lzma.FILTER_LZMA1, dict_size=1 << 24)]))
    struct.pack_into("<Q", stream, 5, len(fv))
    if len(stream) > FV_SECTION_END - start or lzma.decompress(stream, format=lzma.FORMAT_ALONE) != fv:
        raise ValueError("EFI volume did not round trip")
    raw[start:FV_SECTION_END] = stream.ljust(FV_SECTION_END - start, b"\0")
    return bytes(raw)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("loader", type=Path, help="Path to bootloader.dec (or bootloader-fs.dec)")
    parser.add_argument("--mode", choices=["fs", "diag", "both"], default="diag",
                        help="Which loader(s) to generate (default: diag for backward compatibility)")
    parser.add_argument("-o", "--out-dir", type=Path, default=None,
                        help="Output directory (defaults to loader's directory)")
    parser.add_argument("--force", action="store_true", help="Overwrite existing output files")
    args = parser.parse_args()

    out_dir = args.out_dir or args.loader.parent
    out_dir.mkdir(parents=True, exist_ok=True)
    targets = []
    if args.mode in ("fs", "both"):
        targets.append(("bootloader-fs.dec", HERE / "fs.c", True))
    if args.mode in ("diag", "both"):
        targets.append(("bootloader-diag.dec", HERE / "diag.c", False))

    for name, src, inject_sysinfo in targets:
        binary = build_variant(args.loader, src, inject_sysinfo=inject_sysinfo)
        path = out_dir / name
        if args.force:
            path.write_bytes(binary)
        elif not path.exists() or path.read_bytes() != binary:
            with path.open("xb") as f:
                f.write(binary)
        print(path)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
