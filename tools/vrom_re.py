#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""vrom_re.py -- run the nano7 QEMU with a bootrom image and summarise the
unimplemented-MMIO log into a peripheral to-do list.

usage: vrom_re.py ROM.bin [SECONDS] [extra -M args...]
The emulator binary is taken from QEMU (env QEMU, default the macOS build).
"""
import os, re, subprocess, sys, collections
from pathlib import Path

ROOT = os.environ.get("ANACHRONANO_ROOT", str(Path(__file__).resolve().parents[1]))
QEMU = os.environ.get("QEMU", str(Path(ROOT) / "build" / "qemu-system-arm"))
SNAP = os.environ.get("NANO7_SNAP", f"{ROOT}/ram_snapshot")

# peripheral windows of the nano7 machine (see hw/arm/nano7.c)
MAP = [
    (0x00000000, 0x20000000, "unimpl-low"),
    (0x20000000, 0x20040000, "VROM"),
    (0x22000000, 0x22040000, "IRAM"),
    (0x08000000, 0x0c000000, "DRAM"),
    (0x38a00000, 0x38a01000, "FMC/NAND"),
    (0x38e00000, 0x38e02000, "VIC"),
    (0x3c700000, 0x3c701000, "timer"),
    (0x3c500000, 0x3c501000, "clkcon/pmgr"),
    (0x3cf00000, 0x3cf01000, "GPIO/PMU"),
    (0x39700080, 0x39700100, "GPIO irq regs"),
    (0x38900000, 0x38901000, "LCD"),
    (0x3d200000, 0x3d201000, "touch serial"),
    (0x3de00000, 0x3de01000, "SPI/engine"),
    (0x3d800000, 0x3d900000, "DSI"),
    (0x3e000000, 0x3e001000, "b3e0"),
    (0x3c800000, 0x3c801000, "b3c8"),
    (0x3c400000, 0x3c401000, "b3c4"),
]

def region(a):
    for lo, hi, name in MAP:
        if lo <= a < hi:
            return name
    return "unknown"

def main():
    rom = sys.argv[1]
    secs = int(sys.argv[2]) if len(sys.argv) > 2 else 10
    extra = sys.argv[3:]
    cmd = [QEMU, "-M", "nano7,bootrom=%s,nand-fw=%s/Firmware.MSE,nand-miss=oracle,"
                    "fw-os=%s/Firmware.MSE,entry=0x20000000" %
                    (rom, "/tmp/n31/cold", "/tmp/n31/cold"),
           "-accel", "tcg", "-display", "none", "-serial", "null"] + extra
    print("run:", " ".join(cmd))
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=secs)
        log = p.stdout + p.stderr
    except subprocess.TimeoutExpired as e:
        log = (e.stdout or b"").decode(errors="replace") + (e.stderr or b"").decode(errors="replace")
    hits = collections.Counter()
    pcs = collections.defaultdict(set)
    for line in log.splitlines():
        m = re.search(r'\[nano7-unimpl\] pc=0x([0-9a-f]+) ([WR])(\d+) addr=0x([0-9a-f]+)', line)
        if not m:
            continue
        pc, rw, size, addr = int(m.group(1),16), m.group(2), m.group(3), int(m.group(4),16)
        r = region(addr)
        hits[r] += 1
        pcs[r].add(pc)
    print("\n%-14s %6s %s" % ("region", "hits", "pcs"))
    for r, n in hits.most_common():
        print("%-14s %6d %s" % (r, n, " ".join("0x%08x" % p for p in sorted(pcs[r])[:6])))
    if not hits:
        print("no unimplemented accesses logged (or the run produced no output)")
        print(log[-1500:])

if __name__ == "__main__":
    main()
