#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Validate a NanoOnSE .ipa / .tipa: layout, entitlements, signature, no firmware."""
from __future__ import annotations

import argparse
import os
import plistlib
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

FIRMWARE_MARKERS = (
    ".n7pg", ".n6pg", "vrom_skip2.bin", "n31.bootloader", "gid.tab",
    "nand.factory", "nand.n7pg", "bootrom", "dfu.bin", "n6g_bootrom",
)
TIPA_REQUIRED = {"dynamic-codesigning": True, "get-task-allow": True}
SELFJIT_REQUIRED = {
    **TIPA_REQUIRED,
    "com.apple.private.security.no-sandbox": True,
    "task_for_pid-allow": True,
    "com.apple.private.cs.debugger": True,
}
TIPA_FORBIDDEN = (
    "platform-application",
    "com.apple.private.security.container-required",
)
SELFJIT_ONLY = tuple(k for k in SELFJIT_REQUIRED if k not in TIPA_REQUIRED)
IPA_REQUIRED = {"get-task-allow": True}
IPA_FORBIDDEN = (
    "dynamic-codesigning",
    "platform-application",
    "com.apple.private.security.no-sandbox",
    "task_for_pid-allow",
    "com.apple.private.cs.debugger",
)


class PackageError(RuntimeError):
    pass


def _entitlements(binary: Path) -> dict:
    p = subprocess.run(
        ["codesign", "-d", "--entitlements", ":-", str(binary)],
        capture_output=True, text=True,
    )
    text = p.stdout or ""
    if "<?xml" not in text and "<plist" not in text:
        text = (p.stdout or "") + "\n" + (p.stderr or "")
    start = text.find("<?xml")
    if start < 0:
        start = text.find("<plist")
    if start < 0:
        return {}
    end = text.find("</plist>", start)
    if end < 0:
        return {}
    blob = text[start:end + len("</plist>")].encode()
    try:
        return plistlib.loads(blob)
    except Exception:
        return {}


def validate(path: Path, kind: str) -> dict:
    path = Path(path)
    if not path.is_file() or path.stat().st_size == 0:
        raise PackageError(f"missing package: {path}")
    try:
        zf = zipfile.ZipFile(path)
    except zipfile.BadZipFile as e:
        raise PackageError(f"not a zip: {e}") from e
    names = zf.namelist()
    if zf.testzip() is not None:
        raise PackageError("zip CRC failed")
    need = (
        "Payload/NanoOnSE.app/NanoOnSE",
        "Payload/NanoOnSE.app/Info.plist",
        "Payload/NanoOnSE.app/b0-build.txt",
    )
    for n in need:
        if n not in names:
            raise PackageError(f"missing {n}")
    lower = [n.lower() for n in names]
    for marker in FIRMWARE_MARKERS:
        hit = [n for n in lower if marker in n]
        if hit:
            raise PackageError("firmware must not ship in the package: " + hit[0])
    info = plistlib.loads(zf.read("Payload/NanoOnSE.app/Info.plist"))
    if info.get("CFBundleIdentifier") != "me.aaron.nanoonse":
        raise PackageError("unexpected bundle id " + str(info.get("CFBundleIdentifier")))
    schemes = info.get("LSApplicationQueriesSchemes") or []
    for s in ("stikdebug", "localdevvpn"):
        if s not in schemes:
            raise PackageError("Info.plist missing LSApplicationQueriesSchemes " + s)
    url_ok = False
    for entry in info.get("CFBundleURLTypes") or []:
        if "nanoonse" in (entry.get("CFBundleURLSchemes") or []):
            url_ok = True
    if not url_ok:
        raise PackageError("Info.plist missing nanoonse URL scheme")

    with tempfile.TemporaryDirectory(prefix="nano-pkg-") as td:
        # Extract the whole bundle. A lone Mach-O fails codesign with
        # "invalid Info.plist" because the bundle seal is gone.
        zf.extractall(td)
        app = Path(td) / "Payload/NanoOnSE.app"
        v = subprocess.run(
            ["codesign", "--verify", "--strict", str(app)],
            capture_output=True, text=True,
        )
        if v.returncode != 0:
            raise PackageError("codesign verify failed: " + (v.stderr or v.stdout))
        ents = _entitlements(app)
        if kind in ("tipa", "selfjit"):
            for k, want in (TIPA_REQUIRED if kind == "tipa" else SELFJIT_REQUIRED).items():
                if bool(ents.get(k)) != want:
                    raise PackageError(f"tipa entitlement {k}={ents.get(k)!r}")
            for k in TIPA_FORBIDDEN + (SELFJIT_ONLY if kind == "tipa" else ()):
                if ents.get(k):
                    raise PackageError(f"tipa has unjustified entitlement {k}")
        elif kind == "ipa":
            for k, want in IPA_REQUIRED.items():
                if bool(ents.get(k)) != want:
                    raise PackageError(f"ipa entitlement {k}={ents.get(k)!r}")
            for k in IPA_FORBIDDEN:
                if ents.get(k):
                    raise PackageError(f"ipa has TrollStore-only entitlement {k}")
        else:
            raise PackageError("kind must be ipa or tipa")
    return {
        "path": str(path),
        "kind": kind,
        "bytes": path.stat().st_size,
        "entries": len(names),
        "entitlements": ents,
        "bundle_id": info.get("CFBundleIdentifier"),
        "min_os": info.get("MinimumOSVersion"),
    }


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("package")
    ap.add_argument("--kind", choices=("ipa", "tipa", "selfjit"), required=True)
    args = ap.parse_args()
    try:
        info = validate(Path(args.package), args.kind)
    except PackageError as e:
        print("FAIL:", e, file=sys.stderr)
        return 1
    print("OK", info["kind"], info["path"], info["bytes"], "bytes")
    for k in sorted(info["entitlements"]):
        print(f"  ent {k}={info['entitlements'][k]!r}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
