#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Pack a rootless .deb of the TrollStore-signed NanoOnSE.app for Sileo/Zebra.

Installs to /var/jb/Applications/NanoOnSE.app. Does not publish anything.
"""
from __future__ import annotations

import argparse
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
from pathlib import Path


def pack(app: Path, out: Path, version: str) -> None:
    app = Path(app)
    if not (app / "NanoOnSE").is_file():
        raise SystemExit("missing NanoOnSE binary in " + str(app))
    with tempfile.TemporaryDirectory(prefix="nano-deb-") as td:
        root = Path(td) / "root"
        debian = root / "DEBIAN"
        dest = root / "var/jb/Applications/NanoOnSE.app"
        debian.mkdir(parents=True)
        dest.parent.mkdir(parents=True)
        shutil.copytree(app, dest, symlinks=True)
        size_kb = max(1, sum(p.stat().st_size for p in dest.rglob("*") if p.is_file()) // 1024)
        (debian / "control").write_text(
            "Package: me.aaron.nanoonse\n"
            "Name: Nano\n"
            f"Version: {version}\n"
            "Architecture: iphoneos-arm64\n"
            "Section: Utilities\n"
            "Depends: firmware (>= 15.0)\n"
            f"Installed-Size: {size_kb}\n"
            "Maintainer: Aaron Lau\n"
            "Description: iPod nano emulator for TrollStore Lite / rootless jailbreak\n"
            " Same entitlements and self-JIT helper as the TrollStore .tipa.\n",
            encoding="utf-8",
        )
        (debian / "postinst").write_text(
            "#!/var/jb/bin/sh\n"
            "/var/jb/usr/bin/uicache -p /var/jb/Applications/NanoOnSE.app || true\n"
            "exit 0\n",
            encoding="utf-8",
        )
        (debian / "prerm").write_text(
            "#!/var/jb/bin/sh\n"
            '[ "$1" = remove ] || [ "$1" = purge ] && '
            "/var/jb/usr/bin/uicache -u /var/jb/Applications/NanoOnSE.app || true\n"
            "exit 0\n",
            encoding="utf-8",
        )
        os.chmod(debian / "postinst", 0o755)
        os.chmod(debian / "prerm", 0o755)

        control_tar = Path(td) / "control.tar.gz"
        data_tar = Path(td) / "data.tar.gz"
        with tarfile.open(control_tar, "w:gz", format=tarfile.GNU_FORMAT) as tar:
            for name in ("control", "postinst", "prerm"):
                tar.add(debian / name, arcname="./" + name)
        with tarfile.open(data_tar, "w:gz", format=tarfile.GNU_FORMAT) as tar:
            tar.add(root / "var", arcname="./var")

        debian_binary = Path(td) / "debian-binary"
        debian_binary.write_text("2.0\n", encoding="ascii")
        out = Path(out)
        out.parent.mkdir(parents=True, exist_ok=True)
        with open(out, "wb") as f:
            f.write(b"!<arch>\n")
            for p in (debian_binary, control_tar, data_tar):
                data = p.read_bytes()
                name = p.name
                header = (
                    f"{name:<16}{int(time.time()):<12}{0:<6}{0:<6}"
                    f"{'100644':<8}{len(data):<10}`\n"
                ).encode()
                f.write(header)
                f.write(data)
                if len(data) % 2:
                    f.write(b"\n")


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("app")
    ap.add_argument("deb")
    ap.add_argument("--version", default="0.1")
    args = ap.parse_args()
    pack(Path(args.app), Path(args.deb), args.version)
    print("built", args.deb, Path(args.deb).stat().st_size, "bytes")
    return 0


if __name__ == "__main__":
    sys.exit(main())
