# SPDX-License-Identifier: MIT
"""Generate the relocation variant of the existing experimental VROM."""
import argparse
import struct
import subprocess
import tempfile
from pathlib import Path

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("vrom_jump", type=Path)
parser.add_argument("bootloader", type=Path)
parser.add_argument("output", type=Path)
args = parser.parse_args()

rom = bytearray(args.vrom_jump.read_bytes())
image = args.bootloader.read_bytes()
patch_offset = 0x3AD8
if len(rom) != 0x10000 or rom[patch_offset:patch_offset + 12] != bytes.fromhex(
    "000400e3000242e310ff2fe1"
):
    parser.error("expected the existing 64 KiB vrom_jump.bin")
if image[:8] != b"87402.0\x04" or len(image) < 0x400:
    parser.error("expected a plaintext 8740 IMG1")
entry, body_size = struct.unpack_from("<II", image, 8)
if entry != 0 or body_size == 0 or body_size % 4 or body_size + 0x400 > len(image):
    parser.error("unexpected bootloader entry point or body length")

assembly = f"""
.syntax unified
.arm
.text
    movw r0, #0
    movt r0, #0x2200
    add r1, r0, #0x400
    movw r2, #{body_size & 0xffff}
    movt r2, #{body_size >> 16}
    add r2, r2, r1
1:
    ldr r3, [r1], #4
    str r3, [r0], #4
    cmp r1, r2
    blo 1b
    dsb sy
    isb sy
    movw r0, #0
    movt r0, #0x2200
    bx r0
"""

with tempfile.TemporaryDirectory() as directory:
    source = Path(directory) / "relocate.S"
    obj = source.with_suffix(".o")
    stub = source.with_suffix(".bin")
    source.write_text(assembly)
    subprocess.run(["arm-none-eabi-as", "-march=armv7-a", "-o", obj, source], check=True)
    subprocess.run(["arm-none-eabi-objcopy", "-O", "binary", obj, stub], check=True)
    branch = 0xEA000000 | ((len(rom) - patch_offset - 8) >> 2)
    struct.pack_into("<I", rom, patch_offset, branch)
    rom.extend(stub.read_bytes())

args.output.write_bytes(rom)
