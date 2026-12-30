#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""patch-qemu-base.py -- patch a clean upstream QEMU 8.2.7 tree with the
Anachronano iPod nano 7G + nano 6G machines, upstream QEMU patches, and
optional iOS SE/TCTI hooks.

Idempotent: safe to re-run after editing src/coldboot-machine-20261201/ or
tools/native-run/src/. Works on a fresh download of qemu-8.2.7.tar.xz with
zero prior build/touch4-cross/ state.

Usage:
    python3 tools/patch-qemu-base.py <qemu-8.2.7-src> [--ios]
"""
from __future__ import annotations

import argparse
import pathlib
import shutil
import subprocess
import sys

HERE = pathlib.Path(__file__).resolve().parent
REPO = HERE.parent


def copy_if_changed(src: pathlib.Path, dst: pathlib.Path) -> None:
    if not dst.exists() or src.read_bytes() != dst.read_bytes():
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(src, dst)


def apply_base_patch(qemu: pathlib.Path) -> None:
    patch_file = REPO / "src/coldboot-patches/qemu-8.2.7-anachronano.patch"
    if not patch_file.is_file():
        raise SystemExit(f"Missing base QEMU patch: {patch_file}")
    sentinel = qemu / "target/arm/helper.h"
    if "nano7_media" in sentinel.read_text(encoding="utf-8"):
        return
    subprocess.run(
        ["patch", "-p1", "-N", "-i", str(patch_file)],
        cwd=str(qemu),
        check=True,
    )


def sync_sources(qemu: pathlib.Path) -> None:
    machine = REPO / "src/coldboot-machine-20261201"
    arm = qemu / "hw/arm"
    for src in sorted(machine.glob("*.[ch]")):
        copy_if_changed(src, arm / src.name)
    hashab_dst = arm / "hashab"
    hashab_dst.mkdir(parents=True, exist_ok=True)
    for src in sorted((machine / "hashab").glob("*")):
        if src.is_file():
            copy_if_changed(src, hashab_dst / src.name)
    nrun_src = REPO / "tools/native-run/src"
    for name in ("nano7_nrun.c", "nano7_nrun.h", "nano7_sfb.c", "nano7_sfb.h",
                 "nano7_lz.h", "nano7_fn.h"):
        copy_if_changed(nrun_src / name, arm / name)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("qemu_src", type=pathlib.Path, help="Path to QEMU 8.2.7 source tree")
    ap.add_argument("--ios", action="store_true", help="Also apply iOS SE/TCTI patches (apply-se.py)")
    args = ap.parse_args()

    qemu = args.qemu_src.resolve()
    if not (qemu / "hw/arm/meson.build").is_file():
        raise SystemExit(f"Not a QEMU source tree: {qemu}")

    apply_base_patch(qemu)
    sync_sources(qemu)

    subprocess.run([sys.executable, str(REPO / "tools/se/nano6-semi.py"), str(qemu)], check=True)
    if args.ios:
        subprocess.run([sys.executable, str(REPO / "tools/se/apply-se.py"), str(qemu)], check=True)

    print(f"patched QEMU 8.2.7 tree: {qemu} ({'iOS + TCTI' if args.ios else 'desktop/base'})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
