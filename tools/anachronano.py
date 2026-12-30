#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Anachronano -- One-click builder, official Apple IPSW firmware synthesizer,
and macOS / iOS launcher for iPod nano 6G & 7G emulation.

Commands:
  ./anachronano doctor
  ./anachronano build [macos|ios-se|ios-27|touch4|all]
  ./anachronano firmware fetch   --model nano6|nano7
  ./anachronano firmware decrypt --model nano6|nano7 [--ipsw PATH] [--wind3x PATH]
  ./anachronano firmware build   --model nano6|nano7 --ipsw PATH|auto --bootrom PATH --decrypted DIR
  ./anachronano firmware verify  DIR [--model nano6|nano7]
  ./anachronano run              [--model nano6|nano7] [--dir DIR]
  ./anachronano test
"""
from __future__ import annotations

import argparse
import hashlib
import os
import plistlib
import re
import shutil
import signal
import stat
import struct
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.request
import zipfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent

# Upstream open-source tarballs (used only when not already present in local cache)
UPSTREAM_SOURCES: dict[str, dict[str, str]] = {
    "qemu-8.2.7": {
        "url": "https://download.qemu.org/qemu-8.2.7.tar.xz",
        "archive": "qemu-8.2.7.tar.xz",
    },
    "libffi-3.8.2": {
        "url": "https://github.com/libffi/libffi/releases/download/v3.8.2/libffi-3.8.2.tar.gz",
        "archive": "libffi-3.8.2.tar.gz",
    },
    "pcre2-10.44": {
        "url": "https://github.com/PCRE2Project/pcre2/releases/download/pcre2-10.44/pcre2-10.44.tar.gz",
        "archive": "pcre2-10.44.tar.gz",
    },
    "glib-2.82.4": {
        "url": "https://download.gnome.org/sources/glib/2.82/glib-2.82.4.tar.xz",
        "archive": "glib-2.82.4.tar.xz",
    },
    "pixman-0.46.4": {
        "url": "https://www.cairographics.org/releases/pixman-0.46.4.tar.gz",
        "archive": "pixman-0.46.4.tar.gz",
    },
}

# Official Apple CDN IPSW descriptors (also dynamically resolvable via Apple's
# public https://s.mzstatic.com/version catalog).
OFFICIAL_IPSW: dict[str, dict[str, str]] = {
    "nano6": {
        "family": "36",
        "version": "1.2",
        "build": "36B10147",
        "filename": "iPod_1.2_36B10147.ipsw",
        "url": "http://appldnld.apple.com/iPod/SBML/osx/bundles/041-1920.20111004.CpeEw/iPod_1.2_36B10147.ipsw",
        "sha256": "84b27d59f376eaf51270f2ee7ee67016e67fc992882d518f9b294ee21122297d",
        "bootloader": "N20.bootloader.release.rb3",
    },
    "nano7": {
        "family": "39",
        "version": "1.1.2",
        "build": "39A10023",
        "filename": "iPod_1.1.2_39A10023.ipsw",
        "url": "http://appldnld.apple.com/ipod/sbml/osx/bundles/031-59796-20160525-8E6A5D46-21FF-11E6-89D1-C5D3662719FC/iPod_1.1.2_39A10023.ipsw",
        "sha256": "",
        "bootloader": "N31.bootloader.rb3",
    },
}


def say(msg: str) -> None:
    print(f"[anachronano] {msg}", flush=True)


def run(cmd: list[str], cwd: Path | None = None, env: dict[str, str] | None = None, check: bool = True) -> int:
    say("$ " + " ".join(str(c) for c in cmd))
    p = subprocess.run([str(c) for c in cmd], cwd=str(cwd) if cwd else None, env=env)
    if check and p.returncode != 0:
        raise SystemExit(p.returncode)
    return p.returncode


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def apfs_clone(src: Path, dst: Path) -> None:
    """Zero-copy APFS clone on macOS (per disk discipline), with fallback."""
    if dst.exists():
        shutil.rmtree(dst) if dst.is_dir() else dst.unlink()
    dst.parent.mkdir(parents=True, exist_ok=True)
    r = subprocess.run(["cp", "-c", "-R", str(src), str(dst)], capture_output=True)
    if r.returncode != 0:
        if src.is_dir():
            shutil.copytree(src, dst)
        else:
            shutil.copy2(src, dst)


def download_file(url: str, dst: Path, expected_sha256: str = "") -> Path:
    dst.parent.mkdir(parents=True, exist_ok=True)
    if dst.is_file() and dst.stat().st_size > 0:
        if not expected_sha256 or sha256_file(dst) == expected_sha256:
            say(f"using cached {dst}")
            return dst
        say(f"checksum mismatch on cached {dst}, re-downloading")
    part = dst.with_suffix(dst.suffix + ".part")
    say(f"downloading {url} -> {dst}")
    req = urllib.request.Request(url, headers={"User-Agent": "Anachronano/1.0"})
    with urllib.request.urlopen(req, timeout=60) as resp, part.open("wb") as out:
        total = int(resp.headers.get("Content-Length") or 0)
        got = 0
        last_pct = -1
        while True:
            buf = resp.read(1 << 18)
            if not buf:
                break
            out.write(buf)
            got += len(buf)
            if total > 0:
                pct = got * 100 // total
                if pct >= last_pct + 10:
                    say(f"  {pct}% ({got / 1048576:.1f} / {total / 1048576:.1f} MiB)")
                    last_pct = pct
    if expected_sha256:
        actual = sha256_file(part)
        if actual != expected_sha256:
            part.unlink(missing_ok=True)
            raise SystemExit(f"SHA-256 mismatch for {dst.name}: got {actual}, expected {expected_sha256}")
    part.replace(dst)
    return dst


def ensure_source_tree(name: str, cache_dir: Path) -> Path:
    """Ensure upstream source directory exists under cache_dir, reusing
    build/touch4-cross/<name> via APFS cp -c if already on disk."""
    target = cache_dir / name
    if target.is_dir():
        # Early releases unpacked 3.4.6 under the 3.8.2 name. Apple clang
        # rejects its aarch64 CFI. Preserve the old tree for inspection.
        if name == "libffi-3.8.2" and "PACKAGE_VERSION='3.4.6'" in (target / "configure").read_text():
            target.rename(cache_dir / f"libffi-3.4.6-{time.time_ns()}")
        else:
            return target
    legacy = ROOT / "build/touch4-cross" / name
    if legacy.is_dir():
        say(f"cloning existing local source {legacy} -> {target}")
        if name == "qemu-8.2.7":
            target.mkdir(parents=True, exist_ok=True)
            for item in legacy.iterdir():
                if item.name.startswith("build-"):
                    continue
                apfs_clone(item, target / item.name)
        else:
            apfs_clone(legacy, target)
        return target

    meta = UPSTREAM_SOURCES[name]
    tar_dir = ROOT / "build/cache"
    archive = download_file(meta["url"], tar_dir / meta["archive"])
    say(f"extracting {archive.name} -> {cache_dir}")
    cache_dir.mkdir(parents=True, exist_ok=True)
    run(["tar", "-xf", str(archive), "-C", str(cache_dir)])
    if not target.is_dir() and "alt_dir" in meta and (cache_dir / meta["alt_dir"]).is_dir():
        (cache_dir / meta["alt_dir"]).rename(target)
    if not target.is_dir():
        raise SystemExit(f"extracted {archive} but {target} was not created")
    return target


# ----------------------------------------------------------------- doctor ---

def cmd_doctor(_args: argparse.Namespace) -> int:
    ok = True
    missing_brew: list[str] = []

    def check_bin(name: str, brew_pkg: str | None = None, optional: bool = False) -> None:
        nonlocal ok
        p = shutil.which(name)
        if p:
            print(f"  [OK]   {name:18s} {p}")
        elif optional:
            print(f"  [OPT]  {name:18s} not found (optional{f': brew install {brew_pkg}' if brew_pkg else ''})")
        else:
            print(f"  [MISS] {name:18s} required{f' (brew install {brew_pkg})' if brew_pkg else ''}")
            ok = False
            if brew_pkg and brew_pkg not in missing_brew:
                missing_brew.append(brew_pkg)

    print("Anachronano build environment check:")
    check_bin("python3")
    check_bin("clang")
    check_bin("swiftc")
    check_bin("pkg-config", "pkg-config")
    check_bin("meson", "meson")
    check_bin("ninja", "ninja")
    check_bin("arm-none-eabi-gcc", "arm-none-eabi-gcc", optional=True)

    # Check glib-2.0 for macOS QEMU build
    glib_ok = subprocess.run(["pkg-config", "--exists", "glib-2.0"], capture_output=True).returncode == 0
    if glib_ok:
        ver = subprocess.check_output(["pkg-config", "--modversion", "glib-2.0"], text=True).strip()
        print(f"  [OK]   {'glib-2.0 (host)':18s} {ver}")
    else:
        print(f"  [OPT]  {'glib-2.0 (host)':18s} needed for macOS desktop QEMU (brew install glib pixman)")
        missing_brew.extend([x for x in ("glib", "pixman") if x not in missing_brew])

    # Check Xcode iOS SDK
    sdk = subprocess.run(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], capture_output=True, text=True)
    if sdk.returncode == 0 and sdk.stdout.strip():
        print(f"  [OK]   {'iphoneos SDK':18s} {sdk.stdout.strip()}")
    else:
        print(f"  [OPT]  {'iphoneos SDK':18s} not found (needed for iPhone SE / iOS 27 builds; install Xcode)")

    # Disk space
    st = os.statvfs(ROOT)
    free_gb = (st.f_bavail * st.f_frsize) / (1024 ** 3)
    print(f"  [{'OK' if free_gb >= 6 else 'WARN':4s}] {'disk free':18s} {free_gb:.1f} GiB at {ROOT}")

    if missing_brew:
        print("\nSuggested install command:")
        print("  brew install " + " ".join(missing_brew))
    return 0 if ok else 1


# ------------------------------------------------------------------ build ---

def build_macos(args: argparse.Namespace) -> None:
    say("Building macOS native QEMU (nano6 + nano7) + desktop app...")
    cache_dir = ROOT / "build/deps-src"
    out_dir = ROOT / "build/macos"
    qemu_src = out_dir / "qemu-src"
    qemu_build = out_dir / "qemu-build"
    bin_dir = out_dir / "bin"
    bin_dir.mkdir(parents=True, exist_ok=True)

    target_qemu = bin_dir / "qemu-system-arm"

    # Build fresh from src/coldboot-machine-20261201 + upstream qemu-8.2.7 so all
    # latest nano6/nano7 fixes (N6NZ0001 packed NAND, NEON LCD, audio) are included.
    if args.clean and qemu_build.exists():
        shutil.rmtree(qemu_build)
    base_qemu = ensure_source_tree("qemu-8.2.7", cache_dir)
    if not (qemu_src / "hw/arm").is_dir():
        apfs_clone(base_qemu, qemu_src)
    run([sys.executable, str(ROOT / "tools/patch-qemu-base.py"), str(qemu_src)])
    qemu_build.mkdir(parents=True, exist_ok=True)
    if not (qemu_build / "build.ninja").is_file():
        run([
            str(qemu_src / "configure"),
            "--target-list=arm-softmmu",
            "--without-default-devices",
            "--enable-fdt=internal",
            "--disable-tools", "--disable-docs", "--disable-werror",
            "--disable-guest-agent", "--disable-hvf",
            "--disable-gtk", "--disable-sdl", "--disable-cocoa",
            "--enable-vnc", "--disable-opengl", "--disable-slirp",
            "--disable-capstone", "--disable-curl", "--disable-gnutls",
            "--disable-nettle", "--disable-gcrypt", "--disable-libusb",
            "--disable-usb-redir", "--disable-dbus-display",
            "--disable-virtfs", "--disable-vmnet", "--disable-coreaudio",
            "--audio-drv-list=", "--disable-plugins",
            "--disable-linux-user", "--disable-bsd-user",
            "--disable-vhost-user",
        ], cwd=qemu_build)
    run(["ninja", "-C", str(qemu_build), "qemu-system-arm"])
    apfs_clone(qemu_build / "qemu-system-arm", target_qemu)

    # Build native macOS UI (nano6-ui) + FAT32 volume tool (nano6-volume)
    desktop_dir = ROOT / "tools/nano6-desktop"
    if not desktop_dir.is_dir():
        desktop_dir = ROOT / "run/nano6-boot"
    if (desktop_dir / "nano6.py").is_file():
        say("building native macOS UI & volume helper...")
        run([
            sys.executable, "-c",
            f"import sys; sys.path.insert(0, {str(desktop_dir)!r}); import nano6; print(nano6.ensure_native_ui())"
        ])
        package_macos_app(out_dir, desktop_dir, target_qemu)
    say(f"macOS build complete: {target_qemu} and {out_dir / 'Anachronano.app'}")


MACOS_LAUNCHER = """#!/bin/sh
# Anachronano macOS launcher
HERE="$(cd "$(dirname "$0")/.." && pwd)"
export ANACHRONANO_BUNDLE="$HERE/Resources"
[ -n "$ANACHRONANO_QEMU" ] || export ANACHRONANO_QEMU="$HERE/Resources/bin/qemu-system-arm"
PY=""
if [ -x "$HERE/Resources/python/bin/python3" ]; then
  PY="$HERE/Resources/python/bin/python3"
else
  for candidate in /opt/homebrew/bin/python3 /usr/local/bin/python3; do
    if [ -x "$candidate" ]; then PY="$candidate"; break; fi
  done
  if [ -z "$PY" ] && [ -x /usr/bin/python3 ] && /usr/bin/xcode-select -p >/dev/null 2>&1; then
    PY=/usr/bin/python3
  fi
fi
if [ -z "$PY" ]; then
  /usr/bin/osascript -e 'display dialog "Anachronano needs Python 3. Install it from python.org, then open Anachronano again." buttons {"OK"} default button 1 with icon caution' >/dev/null 2>&1 &
  exit 1
fi
exec "$PY" "$HERE/Resources/app/nano6.py" "$@"
"""


def package_macos_app(out_dir: Path, desktop_dir: Path, qemu_bin: Path) -> None:
    """Build a self-contained Anachronano.app: the app carries the QEMU binary,
    the native UI and volume helpers, and nano6.py, so it runs from /Applications
    without the source tree. Firmware and saved state live in
    ~/Library/Application Support/Anachronano."""
    app = out_dir / "Anachronano.app"
    contents = app / "Contents"
    macos_dir = contents / "MacOS"
    res_dir = contents / "Resources"
    app_dir = res_dir / "app"
    bin_dir = res_dir / "bin"
    if app.exists():
        shutil.rmtree(app)
    macos_dir.mkdir(parents=True)
    app_dir.mkdir(parents=True)
    bin_dir.mkdir(parents=True)

    launcher = macos_dir / "Anachronano"
    launcher.write_text(MACOS_LAUNCHER, encoding="utf-8")
    launcher.chmod(0o755)

    say("packaging Anachronano.app (self-contained)...")
    apfs_clone(qemu_bin, bin_dir / "qemu-system-arm")
    for name in ("nano6.py", "nano6-ui", "nano6-volume"):
        src = desktop_dir / name
        if not src.is_file():
            raise SystemExit(f"Missing {src}; build the macOS target first")
        shutil.copy2(src, app_dir / name)
    bundled_python = ROOT / "build/macos/python"
    if (bundled_python / "bin/python3").is_file():
        apfs_clone(bundled_python, res_dir / "python")
    subprocess.run(["xattr", "-cr", str(res_dir)], check=False)
    for rel in ("bin/qemu-system-arm", "app/nano6-ui", "app/nano6-volume"):
        run(["codesign", "--force", "--sign", "-", str(res_dir / rel)], check=False)

    plist = {
        "CFBundleName": "Anachronano",
        "CFBundleDisplayName": "Anachronano",
        "CFBundleIdentifier": "org.anachronano.desktop",
        "CFBundleVersion": "7",
        "CFBundleShortVersionString": "1.0.1",
        "CFBundleExecutable": "Anachronano",
        "CFBundlePackageType": "APPL",
        "LSMinimumSystemVersion": "14.0",
        "NSHighResolutionCapable": True,
    }
    with (contents / "Info.plist").open("wb") as f:
        plistlib.dump(plist, f)
    icon = ROOT / "ios/Icon@2x.png"
    if icon.is_file():
        shutil.copyfile(icon, res_dir / "AppIcon.png")
    if icon.is_file() and shutil.which("sips") and shutil.which("iconutil"):
        iconset = res_dir / "Anachronano.iconset"
        iconset.mkdir(exist_ok=True)
        for px in (16, 32, 128, 256, 512):
            for scale, suffix in ((1, ""), (2, "@2x")):
                subprocess.run(["sips", "-z", str(px * scale), str(px * scale), str(icon),
                                "--out", str(iconset / f"icon_{px}x{px}{suffix}.png")],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
        subprocess.run(["iconutil", "-c", "icns", str(iconset), "--out", str(res_dir / "AppIcon.icns")],
                       check=False)
        shutil.rmtree(iconset, ignore_errors=True)
    if (res_dir / "AppIcon.icns").is_file():
        with (contents / "Info.plist").open("rb") as f:
            p = plistlib.load(f)
        p["CFBundleIconFile"] = "AppIcon.icns"
        with (contents / "Info.plist").open("wb") as f:
            plistlib.dump(p, f)
    subprocess.run(["xattr", "-cr", str(app)], check=False)
    run(["codesign", "--force", "--sign", "-", str(app)], check=False)


def build_ios_se(args: argparse.Namespace) -> None:
    say("Building iOS 15–27 dual (arm64 JIT + TCTI) NanoOnSE.tipa (TrollStore) & NanoOnSE.ipa (LiveContainer/sideload)...")
    cache_dir = ROOT / "build/deps-src"
    for name in ("qemu-8.2.7", "libffi-3.8.2", "pcre2-10.44", "glib-2.82.4", "pixman-0.46.4"):
        ensure_source_tree(name, cache_dir)
    env = os.environ.copy()
    env["ANACHRONANO_SRC_CACHE"] = str(cache_dir)
    if args.clean or not (ROOT / "build/se/lib/libnanoqemu.a").is_file() or not (ROOT / "build/se/lib/libnanoqemu_tcti.a").is_file():
        run(["bash", str(ROOT / "tools/se/build-qemu.sh")], env=env)
    run(["bash", str(ROOT / "tools/se/build-app.sh")], env=env)
    say(f"iOS dual build complete:\n  TrollStore:    {ROOT / 'build/se/NanoOnSE.tipa'}\n  LiveContainer: {ROOT / 'build/se/NanoOnSE.ipa'}")


def build_ios_27(args: argparse.Namespace) -> None:
    say("Building the iOS 27 Anachronano shell (3D body, replica, firmware, Sync, and Files)...")
    cache_dir = ROOT / "build/deps-src"
    for name in ("qemu-8.2.7", "libffi-3.8.2", "pcre2-10.44", "glib-2.82.4", "pixman-0.46.4"):
        ensure_source_tree(name, cache_dir)
    env = os.environ.copy()
    env["ANACHRONANO_SRC_CACHE"] = str(cache_dir)
    if args.clean:
        env["ANACHRONANO_CLEAN"] = "1"
    run(["bash", str(ROOT / "tools/ios27/build-shell.sh")], env=env)
    app = ROOT / "build/ios27/AnachronanoPhone.app"
    if args.udid:
        run(["xcrun", "devicectl", "device", "install", "app", "--device", args.udid, str(app)])
    say(
        "iOS 27 build complete:\n"
        f"  LiveContainer / SideStore / AltStore: {ROOT / 'build/ios27/Anachronano-iOS27.ipa'}\n"
        f"  TrollStore:                           {ROOT / 'build/ios27/Anachronano-iOS27.tipa'}"
        + (f"\n  Installed on:                         {args.udid}" if args.udid else "")
    )


def build_touch4(_args: argparse.Namespace) -> None:
    sdk = Path(os.environ.get("SDK", str(ROOT / "build/touch4-cross/sdk")))
    if not sdk.is_dir():
        raise SystemExit(
            f"Missing armv7 iPhoneOS SDK at {sdk}.\n"
            "Place Theos's iPhoneOS9.3.sdk at build/touch4-cross/sdk (or set SDK=/path/to/sdk) and re-run."
        )
    run(["bash", str(ROOT / "tools/native-run/build.sh")])
    run(["bash", str(ROOT / "tools/medialib/build.sh")])
    run(["bash", str(ROOT / "ios/build.sh")])
    say(f"iPod touch 4 build complete: {ROOT / 'build/NanoOnTouch4.app'}")


def cmd_build(args: argparse.Namespace) -> int:
    t = args.target
    if t in ("macos", "all"):
        build_macos(args)
    if t in ("ios-se", "all"):
        build_ios_se(args)
    if t == "ios-27":
        build_ios_27(args)
    if t == "touch4":
        build_touch4(args)
    return 0


# --------------------------------------------------------------- firmware ---

def resolve_official_ipsw_url(model: str) -> tuple[str, str, str]:
    info = OFFICIAL_IPSW[model]
    url = info["url"]
    filename = info["filename"]
    sha = info["sha256"]
    # Try Apple's live official XML catalog first to guarantee freshness
    try:
        req = urllib.request.Request("https://s.mzstatic.com/version", headers={"User-Agent": "iTunes/12.13"})
        with urllib.request.urlopen(req, timeout=8) as r:
            pl = plistlib.loads(r.read())
        entry = pl.get("iPodSoftwareVersions", {}).get(info["family"], {})
        if isinstance(entry, dict) and entry.get("FirmwareURL"):
            live_url = entry["FirmwareURL"]
            if info["build"] in live_url:
                url = live_url
    except Exception:
        pass
    return url, filename, sha


def fetch_official_ipsw(model: str, dest_dir: Path | None = None) -> Path:
    url, filename, sha = resolve_official_ipsw_url(model)
    # Reuse local copy in firmware/nano6/ if present
    local_known = ROOT / "firmware" / model / filename
    if local_known.is_file():
        say(f"using existing official IPSW: {local_known}")
        return local_known
    out_dir = dest_dir or (ROOT / "build/firmware" / model)
    return download_file(url, out_dir / filename, expected_sha256=sha)


def cmd_firmware_fetch(args: argparse.Namespace) -> int:
    path = fetch_official_ipsw(args.model, args.out)
    say(f"official {args.model} IPSW ready: {path} ({path.stat().st_size / 1048576:.1f} MiB)")
    return 0


DFU_PID = {"nano6": 0x1232, "nano7": 0x1234}
RECOVERY_PID = 0x124A
MACOS_USB_HELPERS = (
    "AMPDeviceDiscoveryAgent",
    "AMPDevicesAgent",
    "MobileDeviceUpdater",
    "com.apple.amp.devicesui",
)


def find_wind3x(explicit: str = "") -> Path | None:
    if explicit:
        p = Path(explicit).expanduser().resolve()
        return p if p.is_file() else None
    for cand in (
        ROOT / "build/tools/wInd3x",
        ROOT / "wInd3x",
        ROOT / "firmware/wInd3x-patch",
    ):
        if cand.is_file():
            return cand
    found = shutil.which("wInd3x")
    return Path(found) if found else None


def parse_ioreg_usb_pids(ioreg_text: str) -> set[int]:
    """Return Apple (0x05ac) USB idProduct values from `ioreg -p IOUSB -l -w0`."""
    pids: set[int] = set()
    vendor: int | None = None
    for line in ioreg_text.splitlines():
        if '"idVendor"' in line:
            m = re.search(r"=\s*(\d+)", line)
            vendor = int(m.group(1)) if m else None
        elif '"idProduct"' in line and vendor is not None:
            m = re.search(r"=\s*(\d+)", line)
            if m and vendor == 0x05AC:
                pids.add(int(m.group(1)))
            vendor = None
    return pids


def detect_apple_usb_pids() -> set[int]:
    if sys.platform != "darwin":
        return set()
    r = subprocess.run(["/usr/sbin/ioreg", "-p", "IOUSB", "-l", "-w0"],
                       capture_output=True, text=True)
    return parse_ioreg_usb_pids(r.stdout)


def release_macos_usb_claim() -> None:
    """Stop macOS Finder/Apple Devices user helpers so they do not steal DFU USB."""
    if sys.platform != "darwin":
        return
    for name in MACOS_USB_HELPERS:
        r = subprocess.run(["/usr/bin/pgrep", "-x", name], capture_output=True, text=True)
        for tok in r.stdout.split():
            try:
                os.kill(int(tok), signal.SIGKILL)
            except OSError:
                pass


def print_dfu_instructions(model: str) -> None:
    if model == "nano6":
        print(
            "\n  How to put your iPod nano 6G into DFU mode:\n"
            "    1. Plug it directly into your Mac (skip USB hubs).\n"
            "    2. Press and hold Sleep/Wake (top right) + Volume Down (top left, right half).\n"
            "    3. Keep holding through the first black screen and Apple logo until the screen goes black a SECOND time.\n"
            "    4. Wait 1 second after the second black screen, then release both buttons.\n"
            "       (The screen will stay completely black.)"
        )
    else:
        print(
            "\n  How to put your iPod nano 7G into DFU mode:\n"
            "    1. Plug it directly into your Mac with a USB-A to Lightning cable.\n"
            "       (USB-C to Lightning cables do not enter DFU mode on nano 7G; use a USB-C to USB-A adapter if needed.)\n"
            "    2. Press and hold Sleep/Wake (top) + Home (round button below the screen).\n"
            "    3. Keep holding through the first black screen and Apple logo until the screen goes black a SECOND time.\n"
            "    4. Wait 1 second after the second black screen, then release both buttons.\n"
            "       (The screen will stay completely black.)"
        )


def print_dfu_exit_instructions(model: str) -> None:
    buttons = "Sleep/Wake + Volume Down" if model == "nano6" else "Sleep/Wake + Home"
    print(
        f"\nTo return your physical iPod nano to normal:\n"
        f"  Hold {buttons} for 8–10 seconds until the Apple logo appears, then release.\n"
        f"  Your iPod's data and settings are untouched."
    )


def wait_for_dfu(model: str) -> None:
    target = DFU_PID[model]
    other = DFU_PID["nano7" if model == "nano6" else "nano6"]
    print_dfu_instructions(model)
    print(f"\n  Waiting for iPod {model} in DFU mode (USB 05ac:{target:04x})... Press Ctrl-C to stop.", flush=True)
    warned_recovery = False
    warned_other = False
    while True:
        pids = detect_apple_usb_pids()
        if target in pids:
            print(f"  [OK] Detected iPod {model} in DFU mode!", flush=True)
            release_macos_usb_claim()
            time.sleep(0.5)
            return
        if other in pids and not warned_other:
            other_name = "nano 7G" if model == "nano6" else "nano 6G"
            print(f"  [!] Detected an iPod {other_name} in DFU mode instead. Disconnect it or pass --model {'nano7' if model == 'nano6' else 'nano6'}.", flush=True)
            warned_other = True
        if RECOVERY_PID in pids and not warned_recovery:
            print("  [!] Your iPod entered Recovery Mode (released slightly early). Hold the two buttons again until the screen goes black a second time.", flush=True)
            warned_recovery = True
        if RECOVERY_PID not in pids:
            warned_recovery = False
        time.sleep(0.5)


def extract_mse_slot(mse_path: Path, slot_name: str, out_path: Path, magic: bytes) -> Path:
    mse = mse_path.read_bytes()
    for i in range(16):
        e = mse[0x5000 + i * 40:0x5000 + i * 40 + 40]
        if e[:4] == b"\x00\x00\x00\x00":
            continue
        name = e[4:8][::-1].decode("ascii", errors="replace").strip()
        if name == slot_name:
            off = struct.unpack_from("<I", e, 12)[0] + 0x1000
            img = mse[off:off + 0x400]
            if img[:4] != magic:
                raise SystemExit(f"Unexpected header magic for {slot_name} in {mse_path}")
            body_sz = struct.unpack_from("<I", img, 0x10)[0]
            out_path.parent.mkdir(parents=True, exist_ok=True)
            out_path.write_bytes(mse[off:off + 0x400 + body_sz])
            return out_path
    raise SystemExit(f"Slot {slot_name!r} not found in {mse_path}")


def run_dfu_step(model: str, step_label: str, out_file: Path, min_size: int, cmd: list[str]) -> None:
    if out_file.is_file() and out_file.stat().st_size >= min_size:
        say(f"{step_label}: already present ({out_file.name}), skipping")
        return
    while True:
        print(f"\n=== {step_label} ===", flush=True)
        wait_for_dfu(model)
        rc = run(cmd, check=False)
        if rc == 0 and out_file.is_file() and out_file.stat().st_size >= min_size:
            say(f"{step_label}: done ({out_file.stat().st_size} bytes)")
            return
        print(f"\n  Step did not finish cleanly (exit {rc}). Re-enter DFU mode to retry (progress is saved in .rec if applicable).", flush=True)
        time.sleep(1.5)


def cmd_setup(args: argparse.Namespace) -> int:
    model = args.model
    if not model:
        ans = input("Which iPod nano do you have? Enter 6 (square screen) or 7 (tall screen with Home button): ").strip()
        if ans in ("6", "nano6", "6g", "6G"):
            model = "nano6"
        elif ans in ("7", "nano7", "7g", "7G"):
            model = "nano7"
        else:
            raise SystemExit("Please enter 6 or 7.")

    say(f"Starting guided setup for iPod {model}...")
    if model == "nano6" and not shutil.which("arm-none-eabi-gcc"):
        raise SystemExit(
            "Missing arm-none-eabi-gcc (needed to build the nano 6G bootloader driver).\n"
            "Install it first:\n"
            "  brew install arm-none-eabi-gcc\n"
            "Then run `./anachronano setup --model nano6` again."
        )

    wind3x = find_wind3x(args.wind3x)
    if not wind3x:
        raise SystemExit(
            "wInd3x not found.\n"
            "Download wInd3x from https://github.com/freemyipod/wInd3x and either:\n"
            "  - put it on your PATH, or\n"
            "  - save it at build/tools/wInd3x, or\n"
            "  - pass --wind3x /path/to/wInd3x"
        )

    ipsw = fetch_official_ipsw(model) if args.ipsw == "auto" else Path(args.ipsw).resolve()
    work = Path(args.work).resolve() if args.work else (ROOT / "build/firmware" / model / "decrypted")
    out_dir = Path(args.out).resolve() if args.out else (ROOT / "build/firmware" / model / "out")
    work.mkdir(parents=True, exist_ok=True)

    ipsw_dir = work / "ipsw"
    ipsw_dir.mkdir(exist_ok=True)
    with zipfile.ZipFile(ipsw) as zf:
        zf.extractall(ipsw_dir)
    mse = next(ipsw_dir.rglob("Firmware.MSE"), None)
    bl = next(ipsw_dir.rglob("*.rb3"), None)
    if not mse or not bl:
        raise SystemExit(f"Could not find Firmware.MSE and .rb3 bootloader inside {ipsw}")

    if model == "nano6":
        mse_tool = ROOT / "tools/nano6/mse_n6.py"
        if not (work / "img1/osos.img1").is_file():
            run([sys.executable, str(mse_tool), "extract", str(mse), str(work / "img1")])
        if not (work / "batch.img1").is_file():
            run([sys.executable, str(mse_tool), "pack", str(mse), str(work / "batch.img1"),
                 str(work / "batch.json"), "disk", "diag", "appl", "lbat", "bdsw", "bdhw", "chrg",
                 "--bootloader", str(bl)])

        bootrom = work / "n6g_bootrom.bin"
        run_dfu_step(model, "Step 1/3: Read 64 KiB boot ROM (~5 seconds)", bootrom, 65536,
                     [str(wind3x), "dump", "0x20000000", "0x10000", str(bootrom)])
        if not (work / "bootloader.dec").is_file():
            batch_dec = work / "batch.dec"
            run_dfu_step(model, "Step 2/3: Decrypt bootloader and helper images (~2 minutes)", batch_dec, 100000,
                         [str(wind3x), "decrypt", "-r", str(work / "batch.rec"), str(work / "batch.img1"), str(batch_dec)])
            run([sys.executable, str(mse_tool), "split", str(mse), str(work / "batch.json"), str(batch_dec), str(work)])
        run_dfu_step(model, "Step 3/3: Decrypt RetailOS (~10–15 minutes, resumable)", work / "osos.dec", 8000000,
                     [str(wind3x), "decrypt", "-r", str(work / "osos.rec"), str(work / "img1/osos.img1"), str(work / "osos.dec")])
    else:
        mse_tool = ROOT / "tools/coldboot/mse_batch.py"
        if not (work / "batch.img1").is_file():
            run([sys.executable, str(mse_tool), "pack", str(mse), str(work / "batch.img1"), str(work / "batch.json")])
        osos_img1 = work / "osos.img1"
        if not osos_img1.is_file():
            extract_mse_slot(mse, "osos", osos_img1, b"8740")

        bootrom = work / "n7g_bootrom.bin"
        run_dfu_step(model, "Step 1/4: Read 64 KiB boot ROM (~5 seconds)", bootrom, 65536,
                     [str(wind3x), "dump", "0x20000000", "0x10000", str(bootrom)])
        run_dfu_step(model, "Step 2/4: Decrypt bootloader (~2 minutes)", work / "bootloader.dec", 100000,
                     [str(wind3x), "decrypt", "-r", str(work / "bootloader.rec"), str(bl), str(work / "bootloader.dec")])
        if not (work / "fv00.dec").is_file():
            batch_dec = work / "batch.dec"
            run_dfu_step(model, "Step 3/4: Decrypt helper images (~3 minutes)", batch_dec, 100000,
                         [str(wind3x), "decrypt", "-r", str(work / "batch.rec"), str(work / "batch.img1"), str(batch_dec)])
            run([sys.executable, str(mse_tool), "split", str(mse), str(work / "batch.json"), str(batch_dec), str(work)])
        run_dfu_step(model, "Step 4/4: Decrypt RetailOS (~15 minutes, resumable)", work / "osos.dec", 8000000,
                     [str(wind3x), "decrypt", "-r", str(work / "osos.rec"), str(osos_img1), str(work / "osos.dec")])

    say("All DFU steps finished! Building ready-to-boot firmware folder...")
    build_ns = argparse.Namespace(
        model=model,
        ipsw=str(ipsw),
        bootrom=str(bootrom),
        decrypted=str(work),
        apps_dir=args.apps_dir,
        pack=(model == "nano6"),
        out=out_dir,
    )
    rc = cmd_firmware_build(build_ns)
    print_dfu_exit_instructions(model)
    if rc == 0 and not (ROOT / "build/macos/bin/qemu-system-arm").is_file():
        print("\nNext step on macOS:")
        print(f"  ./anachronano build macos && ./anachronano run --model {model}")
        print("  Already have the release app? Copy this folder into")
        print("  ~/Library/Application Support/Anachronano/firmware/ and open Anachronano.app.")
    return rc


def cmd_firmware_decrypt(args: argparse.Namespace) -> int:
    ipsw = fetch_official_ipsw(args.model) if args.ipsw == "auto" else Path(args.ipsw).resolve()
    wind3x = find_wind3x(args.wind3x)
    if not wind3x:
        raise SystemExit(
            "wInd3x binary not found.\n"
            "Install wInd3x (https://github.com/freemyipod/wInd3x) and pass --wind3x /path/to/wInd3x.\n"
            "Apple encrypts iPod nano firmware with the chip's internal GID key, so\n"
            "decryption requires your own physical iPod nano in DFU mode."
        )
    work = Path(args.out).resolve() if args.out else (ROOT / "build/firmware" / args.model / "decrypted")
    work.mkdir(parents=True, exist_ok=True)
    ipsw_dir = work / "ipsw"
    ipsw_dir.mkdir(exist_ok=True)
    with zipfile.ZipFile(ipsw) as zf:
        zf.extractall(ipsw_dir)
    mse = next(ipsw_dir.rglob("Firmware.MSE"), None)
    bl = next(ipsw_dir.rglob("*.rb3"), None)
    if not mse or not bl:
        raise SystemExit(f"Could not locate Firmware.MSE and .rb3 bootloader inside {ipsw}")

    say(f"Extracted official IPSW into {ipsw_dir}")
    print_dfu_instructions(args.model)
    if args.model == "nano6":
        mse_tool = ROOT / "tools/nano6/mse_n6.py"
        run([sys.executable, str(mse_tool), "extract", str(mse), str(work / "img1")])
        run([sys.executable, str(mse_tool), "pack", str(mse), str(work / "batch.img1"),
             str(work / "batch.json"), "disk", "diag", "appl", "lbat", "bdsw", "bdhw", "chrg",
             "--bootloader", str(bl)])
        print("\nNext steps (one DFU session per wInd3x command — or run `./anachronano setup --model nano6` to automate):")
        print(f"  1) Dump BootROM:   {wind3x} dump 0x20000000 0x10000 {work}/n6g_bootrom.bin")
        print(f"  2) Decrypt batch:  {wind3x} decrypt -r {work}/batch.rec {work}/batch.img1 {work}/batch.dec")
        print(f"     Then split:     python3 {mse_tool} split {mse} {work}/batch.json {work}/batch.dec {work}")
        print(f"  3) Decrypt osos:   {wind3x} decrypt -r {work}/osos.rec {work}/img1/osos.img1 {work}/osos.dec")
        print(f"  4) Build bundle:   ./anachronano firmware build --model nano6 --ipsw {ipsw} --bootrom {work}/n6g_bootrom.bin --decrypted {work} --pack")
    else:
        mse_tool = ROOT / "tools/coldboot/mse_batch.py"
        run([sys.executable, str(mse_tool), "pack", str(mse), str(work / "batch.img1"), str(work / "batch.json")])
        extract_mse_slot(mse, "osos", work / "osos.img1", b"8740")
        print("\nNext steps (one DFU session per wInd3x command — or run `./anachronano setup --model nano7` to automate):")
        print(f"  1) Dump BootROM:   {wind3x} dump 0x20000000 0x10000 {work}/n7g_bootrom.bin")
        print(f"  2) Decrypt loader: {wind3x} decrypt -r {work}/bootloader.rec {bl} {work}/bootloader.dec")
        print(f"  3) Decrypt batch:  {wind3x} decrypt -r {work}/batch.rec {work}/batch.img1 {work}/batch.dec")
        print(f"     Then split:     python3 {mse_tool} split {mse} {work}/batch.json {work}/batch.dec {work}")
        print(f"  4) Decrypt osos:   {wind3x} decrypt -r {work}/osos.rec {work}/osos.img1 {work}/osos.dec")
        print(f"  5) Build bundle:   ./anachronano firmware build --model nano7 --ipsw {ipsw} --bootrom {work}/n7g_bootrom.bin --decrypted {work}")
    return 0


def cmd_firmware_build(args: argparse.Namespace) -> int:
    model = args.model
    ipsw = fetch_official_ipsw(model) if args.ipsw == "auto" else Path(args.ipsw).resolve()
    bootrom = Path(args.bootrom).resolve()
    dec_dir = Path(args.decrypted).resolve()
    out_dir = Path(args.out).resolve() if args.out else (ROOT / "build/firmware" / model / "out")
    out_dir.mkdir(parents=True, exist_ok=True)

    if not bootrom.is_file() or bootrom.stat().st_size != 65536:
        raise SystemExit(f"Expected 65536-byte bootrom file, got: {bootrom}")

    if model == "nano6":
        bl_dec = dec_dir / "bootloader.dec"
        osos_dec = dec_dir / "osos.dec"
        if not bl_dec.is_file() or not osos_dec.is_file():
            raise SystemExit(f"Missing bootloader.dec or osos.dec in {dec_dir}")
        apfs_clone(bootrom, out_dir / "n6g_bootrom.bin")
        apfs_clone(osos_dec, out_dir / "osos.dec")
        for opt in ("disk.dec", "diag.dec"):
            if (dec_dir / opt).is_file():
                apfs_clone(dec_dir / opt, out_dir / opt)
        # Build clean MIT bootloader-fs.dec + bootloader-diag.dec from official bootloader.dec
        if shutil.which("arm-none-eabi-gcc"):
            run([sys.executable, str(ROOT / "tools/nano6/prepare.py"),
                 str(bl_dec), "--mode", "both", "--force", "-o", str(out_dir)])
        else:
            raise SystemExit("arm-none-eabi-gcc is required to build bootloader-fs.dec (brew install arm-none-eabi-gcc)")
        # Synthesize clean anonymous NAND directly from official Apple IPSW
        nand_name = "nand-full2.n6nz" if args.pack else "nand-full2.bin"
        mknand_cmd = [sys.executable, str(ROOT / "tools/nano6/mknand6.py"), str(ipsw), "-o", str(out_dir / nand_name)]
        if args.pack:
            mknand_cmd.append("--pack")
        run(mknand_cmd)
        # Also keep nand-full2.bin name if packed, since nano6_fmss.c auto-detects N6NZ0001 magic!
        if args.pack:
            (out_dir / nand_name).replace(out_dir / "nand-full2.bin")
        say(f"\nReady! Copy {out_dir} contents to:")
        say("  - macOS app: ~/Library/Application Support/Anachronano/firmware/ (then open Anachronano.app)")
        say("  - iOS 27 app (Anachronano): Files › On My iPhone › Anachronano › NanoQEMU6")
        say("  - iPhone SE and iPod touch 4 (Nano): Files › Nano › nano6")
        say(f"  - Or launch on macOS: ./anachronano run --model nano6 --dir {out_dir}")
    else:
        # nano 7G: extract official Firmware.MSE + N31.bootloader.rb3
        with tempfile.TemporaryDirectory(prefix="anachro-n7-") as tmp:
            t = Path(tmp)
            if zipfile.is_zipfile(ipsw):
                with zipfile.ZipFile(ipsw) as zf:
                    mse_name = next((n for n in zf.namelist() if n.endswith("Firmware.MSE")), None)
                    bl_name = next((n for n in zf.namelist() if n.endswith(".rb3")), None)
                    if not mse_name or not bl_name:
                        raise SystemExit(f"Invalid nano 7G IPSW: {ipsw}")
                    mse_path = t / "Firmware.MSE"
                    bl_path = out_dir / "N31.bootloader.rb3"
                    mse_path.write_bytes(zf.read(mse_name))
                    bl_path.write_bytes(zf.read(bl_name))
            else:
                mse_path = ipsw
                bl_path = dec_dir / "N31.bootloader.rb3"
                if not bl_path.is_file():
                    raise SystemExit("Pass the official .ipsw (or place N31.bootloader.rb3 in --decrypted)")
                apfs_clone(bl_path, out_dir / "N31.bootloader.rb3")
                bl_path = out_dir / "N31.bootloader.rb3"

            # 1. Patch bootrom -> vrom_skip2.bin
            run([sys.executable, str(ROOT / "tools/coldboot/mknand7.py"),
                 "patch-bootrom", str(bootrom), "-o", str(out_dir / "vrom_skip2.bin")])

            # 2. Build gid.tab from IPSW encrypted images + user's decrypted .dec files
            gid_cmd = [sys.executable, str(ROOT / "tools/coldboot/gidtab.py"),
                       str(out_dir / "gid.tab"), "--mse", str(mse_path), "--img1", str(bl_path)]
            pairs = 0
            if (dec_dir / "bootloader.dec").is_file():
                gid_cmd += ["--pair", f"{bl_path}:{dec_dir / 'bootloader.dec'}"]
                pairs += 1
            for dec in sorted(dec_dir.glob("*.dec")):
                stem = dec.stem
                img1 = dec_dir / f"{stem}.img1"
                if img1.is_file():
                    gid_cmd += ["--pair", f"{img1}:{dec}"]
                    pairs += 1
            if pairs == 0:
                say("WARNING: no <slot>.img1 + <slot>.dec pairs found in --decrypted; gid.tab will only contain header encrypt records")
            run(gid_cmd)

            # 3. Synthesize anonymous nand.factory.n7pg directly from Firmware.MSE (no RAM dump!)
            nand_cmd = [sys.executable, str(ROOT / "tools/coldboot/mknand7.py"),
                        "build-nand", str(mse_path), "-o", str(out_dir / "nand.factory.n7pg")]
            if args.apps_dir:
                nand_cmd += ["--data-dir", str(Path(args.apps_dir).resolve())]
            run(nand_cmd)
        say(f"\nReady! Copy {out_dir} contents to:")
        say("  - macOS app: ~/Library/Application Support/Anachronano/firmware/ (then open Anachronano.app)")
        say("  - iOS 27 app (Anachronano): Files › On My iPhone › Anachronano › NanoQEMU")
        say("  - iPhone SE and iPod touch 4 (Nano): Files › Nano › nano")
        say(f"  - Or launch on macOS: ./anachronano run --model nano7 --dir {out_dir}")

    return verify_firmware_dir(out_dir, model)


def verify_firmware_dir(directory: Path, model: str) -> int:
    ok = True
    if model == "nano6":
        checks = [
            ("n6g_bootrom.bin", 65536, None),
            ("bootloader-fs.dec", 147200, b"8723"),
            ("osos.dec", 1024, b"8723"),
            ("nand-full2.bin", 1024, (b"N6ND0001", b"N6NZ0001")),
        ]
    else:
        checks = [
            ("vrom_skip2.bin", 65536, None),
            ("N31.bootloader.rb3", 1024, b"8740"),
            ("gid.tab", 8, b"N7GID1\x00\x00"),
            ("nand.factory.n7pg", 4096, b"N7PG"),
        ]
    print(f"\nVerifying {model} firmware directory: {directory}")
    for name, min_sz, magic in checks:
        p = directory / name
        if model == "nano7" and name == "nand.factory.n7pg" and not p.is_file() and (directory / "nand.n7pg").is_file():
            p = directory / "nand.n7pg"
        if not p.is_file():
            print(f"  [MISS] {name}")
            ok = False
            continue
        sz = p.stat().st_size
        head = p.read_bytes()[:16]
        magic_ok = True
        if isinstance(magic, bytes):
            magic_ok = head.startswith(magic)
        elif isinstance(magic, tuple):
            magic_ok = any(head.startswith(m) for m in magic)
        if sz < min_sz or not magic_ok:
            print(f"  [BAD]  {p.name:22s} size={sz} head={head[:8]!r}")
            ok = False
        else:
            print(f"  [OK]   {p.name:22s} {sz / 1048576:6.2f} MiB")
    return 0 if ok else 1


def cmd_firmware_verify(args: argparse.Namespace) -> int:
    d = Path(args.dir).resolve()
    model = args.model or ("nano6" if (d / "n6g_bootrom.bin").is_file() else "nano7")
    return verify_firmware_dir(d, model)


# -------------------------------------------------------------------- run ---

def cmd_run(args: argparse.Namespace) -> int:
    desktop = ROOT / "tools/nano6-desktop/nano6.py"
    if not desktop.is_file():
        desktop = ROOT / "run/nano6-boot/nano6.py"
    if not desktop.is_file():
        raise SystemExit("Desktop launcher tools/nano6-desktop/nano6.py not found")
    env = os.environ.copy()
    mac_qemu = ROOT / "build/macos/bin/qemu-system-arm"
    if mac_qemu.is_file():
        env["ANACHRONANO_QEMU"] = str(mac_qemu)
    if args.dir:
        env["ANACHRONANO_FW_DIR"] = str(Path(args.dir).resolve())
    cmd = [sys.executable, str(desktop), "--model", args.model]
    if args.fresh:
        cmd.append("--fresh")
    if args.mode:
        cmd += ["--mode", args.mode]
    return run(cmd, env=env, check=False)


# ------------------------------------------------------------------- test ---

def cmd_test(_args: argparse.Namespace) -> int:
    say("Running host unit tests...")
    with tempfile.TemporaryDirectory(prefix="anachro-test-") as tmp:
        t = Path(tmp)
        # 1. layout-test.c
        if (ROOT / "tools/se/layout-test.c").is_file():
            run(["clang", "-O2", "-I", str(ROOT / "ios"),
                 str(ROOT / "tools/se/layout-test.c"), "-o", str(t / "layout-test")])
            run([str(t / "layout-test")])
        # 2. modern clock & handoff C tests
        for ctest in ("test_modern_clock.c", "test_modern_handoff.c"):
            p = ROOT / "tools/se" / ctest
            if p.is_file():
                out = t / p.stem
                run(["clang", "-O2", "-I", str(ROOT / "ios"),
                     "-I", str(ROOT / "src/coldboot-machine-20261201"),
                     str(p), "-o", str(out)])
                run([str(out)])
        # 3. nanoargs_test.m
        if (ROOT / "tools/nanoargs_test.m").is_file():
            run(["clang", "-O2", "-fno-objc-arc", "-I", str(ROOT / "src"),
                 str(ROOT / "tools/nanoargs_test.m"), str(ROOT / "src/nanoargs.m"),
                 "-framework", "Foundation", "-o", str(t / "nanoargs_test")])
            run([str(t / "nanoargs_test")])
        # 4. Python syntax check across tools & CLIs
        py_files = [
            ROOT / "tools/anachronano.py",
            ROOT / "tools/patch-qemu-base.py",
            ROOT / "tools/sync-ecosystem.py",
            ROOT / "tools/rfb_server_test.py",
            ROOT / "tools/nano6/prepare.py",
            ROOT / "tools/nano6/mknand6.py",
            ROOT / "tools/nano6/mse_n6.py",
            ROOT / "tools/coldboot/mknand7.py",
            ROOT / "tools/coldboot/mse_batch.py",
            ROOT / "tools/coldboot/gidtab.py",
            ROOT / "tools/nano6-desktop/nano6.py",
            ROOT / "tools/self-qemu/apply-ios.py",
            ROOT / "tools/self-qemu/build-live-apps.py",
            ROOT / "tools/self-qemu/tcti/apply.py",
        ]
        existing = [str(p) for p in py_files if p.is_file()]
        run([sys.executable, "-m", "py_compile", *existing])
        # 5. Verify USB DFU parser logic
        sample = '''
        "idVendor" = 1452
        "idProduct" = 4658
        "idVendor" = 1452
        "idProduct" = 4660
        "idVendor" = 9999
        "idProduct" = 4682
        '''
        assert parse_ioreg_usb_pids(sample) == {0x1232, 0x1234}, "parse_ioreg_usb_pids failed"
    say("ALL HOST TESTS PASSED!")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(
        prog="./anachronano",
        description="Anachronano builder, guided DFU firmware setup, and macOS launcher.",
    )
    sub = ap.add_subparsers(dest="cmd", required=True)

    sub.add_parser("doctor", help="Check build prerequisites and disk space")

    ps = sub.add_parser("setup", help="Interactive DFU wizard: fetch IPSW, watch USB DFU, decrypt, and build firmware folder")
    ps.add_argument("--model", choices=["nano6", "nano7"], default="", help="iPod model (prompted if omitted)")
    ps.add_argument("--ipsw", default="auto", help="Path to official .ipsw or 'auto' to download from Apple")
    ps.add_argument("--wind3x", default="", help="Path to wInd3x binary")
    ps.add_argument("--apps-dir", default="", help="(nano7) Optional folder of .nanoapp files")
    ps.add_argument("--work", type=Path, default=None, help="Intermediate working directory")
    ps.add_argument("-o", "--out", type=Path, default=None, help="Output firmware directory")

    pb = sub.add_parser("build", help="Build for macOS, iPhone SE, iOS 27, or iPod touch 4")
    pb.add_argument("target", choices=["macos", "ios-se", "ios-27", "touch4", "all"], default="macos", nargs="?")
    pb.add_argument("--udid", default="", help="Device UDID for ios-27 development signing")
    pb.add_argument("--clean", action="store_true", help="Rebuild from scratch")
    pb.add_argument("--from-scratch", action="store_true", help="Do not reuse prebuilt local macOS QEMU binary")

    pf = sub.add_parser("firmware", help="Fetch, decrypt, synthesize, or verify firmware from official Apple IPSWs")
    fsub = pf.add_subparsers(dest="fcmd", required=True)

    pff = fsub.add_parser("fetch", help="Download official Apple IPSW from Apple CDN")
    pff.add_argument("--model", choices=["nano6", "nano7"], required=True)
    pff.add_argument("-o", "--out", type=Path, default=None)

    pfd = fsub.add_parser("decrypt", help="Prepare official IPSW and print guided DFU wInd3x commands")
    pfd.add_argument("--model", choices=["nano6", "nano7"], required=True)
    pfd.add_argument("--ipsw", default="auto", help="Path to official .ipsw or 'auto' to download from Apple")
    pfd.add_argument("--wind3x", default="", help="Path to wInd3x binary")
    pfd.add_argument("-o", "--out", type=Path, default=None)

    pfb = fsub.add_parser("build", help="Build ready-to-boot files from official IPSW and decrypted dumps")
    pfb.add_argument("--model", choices=["nano6", "nano7"], required=True)
    pfb.add_argument("--ipsw", default="auto", help="Path to official .ipsw / Firmware.MSE, or 'auto'")
    pfb.add_argument("--bootrom", required=True, help="Path to your own 64 KiB bootrom dump")
    pfb.add_argument("--decrypted", required=True, help="Directory with your decrypted .dec files")
    pfb.add_argument("--apps-dir", default="", help="(nano7) Optional FAT32 data folder (e.g. NanoApps)")
    pfb.add_argument("--pack", action="store_true", help="(nano6) Compress NAND into compact N6NZ0001 (~217 MiB)")
    pfb.add_argument("-o", "--out", type=Path, default=None)

    pfv = fsub.add_parser("verify", help="Verify a prepared firmware directory")
    pfv.add_argument("dir", help="Firmware directory to validate")
    pfv.add_argument("--model", choices=["nano6", "nano7"], default="")

    pr = sub.add_parser("run", help="Launch the macOS desktop emulator")
    pr.add_argument("--model", choices=["nano6", "nano7"], default="nano6")
    pr.add_argument("--mode", choices=["osos", "disk", "diag"], default="")
    pr.add_argument("--dir", default="", help="Firmware directory (overrides default search)")
    pr.add_argument("--fresh", action="store_true", help="Cold boot without loading slot0")

    sub.add_parser("test", help="Run host unit tests and syntax checks")

    args = ap.parse_args()
    if args.cmd == "doctor":
        return cmd_doctor(args)
    if args.cmd == "setup":
        return cmd_setup(args)
    if args.cmd == "build":
        return cmd_build(args)
    if args.cmd == "firmware":
        if args.fcmd == "fetch":
            return cmd_firmware_fetch(args)
        if args.fcmd == "decrypt":
            return cmd_firmware_decrypt(args)
        if args.fcmd == "build":
            return cmd_firmware_build(args)
        if args.fcmd == "verify":
            return cmd_firmware_verify(args)
    if args.cmd == "run":
        return cmd_run(args)
    if args.cmd == "test":
        return cmd_test(args)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
