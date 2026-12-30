#!/bin/bash
# SPDX-License-Identifier: MIT
# Build NanoOnTouch4.app for armv7 iOS 6 (jailbroken iPod touch 4).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
SDK=${SDK:-$ROOT/build/touch4-cross/sdk}
[ -d "$SDK" ] || SDK=/tmp/ios/sdk
CC="clang -target armv7-apple-ios5.1 -isysroot $SDK -mios-version-min=5.1 -O2 -g0 -fno-objc-arc -Wno-deprecated-declarations"
APP=${APP:-$ROOT/build/NanoOnTouch4.app}
# NANO_TEST=1: the app for tools/touch4-bench (testhooks.h), never to install
[ -z "${NANO_TEST:-}" ] || CC="$CC -DNANO_TEST"
QEMU="$ROOT/build/qemu-system-arm"

mkdir -p "$APP" "$APP.o"
$CC -I"$ROOT/src" -c "$ROOT/src/rfb.c" -o "$APP.o/rfb.o"
$CC -I"$ROOT/src" -c "$ROOT/src/nanoargs.m" -o "$APP.o/nanoargs.o"
$CC -I"$ROOT/src" -I"$ROOT/src/coldboot-machine-20261201" -I"$ROOT/tools/medialib" -c "$HERE/main.m" -o "$APP.o/main.o"
$CC -I"$ROOT/src" -c "$HERE/audio.m" -o "$APP.o/audio.o"
$CC -I"$ROOT/src" -c "$HERE/screen.m" -o "$APP.o/screen.o"
$CC -I"$ROOT/src" -c "$HERE/link.m" -o "$APP.o/link.o"
$CC -I"$ROOT/src" -c "$HERE/unity.m" -o "$APP.o/unity.o"
$CC -I"$ROOT/src" -c "$HERE/stats.m" -o "$APP.o/stats.o"
$CC -I"$ROOT/src" -c "$HERE/lists.m" -o "$APP.o/lists.o"
$CC -I"$ROOT/src" -c "$HERE/memos.m" -o "$APP.o/memos.o"
for f in pim pimtext pimios pimapp notehtml; do
    $CC -I"$ROOT/src" -c "$HERE/$f.m" -o "$APP.o/$f.o"
done
$CC -I"$ROOT/src" -I"$ROOT/src/coldboot-machine-20261201" -c "$HERE/mic.m" -o "$APP.o/mic.o"
$CC -I"$ROOT/src" -c "$HERE/timer.m" -o "$APP.o/timer.o"
$CC -I"$ROOT/src" -c "$HERE/motion.m" -o "$APP.o/motion.o"
$CC -I"$ROOT/src" -c "$HERE/watch.m" -o "$APP.o/watch.o"
$CC -I"$ROOT/src" -c "$HERE/settings.m" -o "$APP.o/settings.o"
$CC -I"$ROOT/src" -I"$HERE" -c "$HERE/modern_disk.m" -o "$APP.o/modern_disk.o"
$CC -I"$ROOT/src" -I"$HERE" -c "$HERE/modern_vpod.m" -o "$APP.o/modern_vpod.o"
$CC -I"$ROOT/src" -I"$HERE" -c "$HERE/nanolib_nand.c" -o "$APP.o/nanolib_nand.o"
for f in calcHashAB cipher cipher_tables edonr expand hash reduce; do
    $CC -I"$ROOT/src/coldboot-machine-20261201/hashab" -c "$ROOT/src/coldboot-machine-20261201/hashab/$f.c" -o "$APP.o/$f.o"
done
$CC -o "$APP.o/NanoOnTouch4" "$APP.o/main.o" "$APP.o/rfb.o" \
    "$APP.o/nanoargs.o" "$APP.o/audio.o" "$APP.o/link.o" "$APP.o/screen.o" "$APP.o/unity.o" \
    "$APP.o/stats.o" "$APP.o/lists.o" "$APP.o/memos.o" "$APP.o/timer.o" "$APP.o/mic.o" \
    "$APP.o/motion.o" "$APP.o/watch.o" "$APP.o/settings.o" \
    "$APP.o/modern_disk.o" "$APP.o/modern_vpod.o" "$APP.o/nanolib_nand.o" \
    "$APP.o/calcHashAB.o" "$APP.o/cipher.o" "$APP.o/cipher_tables.o" \
    "$APP.o/edonr.o" "$APP.o/expand.o" "$APP.o/hash.o" "$APP.o/reduce.o" \
    "$APP.o/pim.o" "$APP.o/pimtext.o" "$APP.o/pimios.o" "$APP.o/pimapp.o" "$APP.o/notehtml.o" \
    -framework UIKit -framework Foundation -framework CoreGraphics -framework QuartzCore \
    -framework AVFoundation -framework AudioToolbox -framework MediaPlayer \
    -framework CoreMotion -lsqlite3 \
    -Wl,-no_pie -Wl,-flat_namespace -Wl,-undefined,dynamic_lookup -pie
# -undefined dynamic_lookup would hide a forgotten object file: check our own
# symbols are all defined before shipping
if nm -u "$APP.o/NanoOnTouch4" | grep -qE "_(nano_|rfb_)"; then
    echo "ERROR: app has undefined own symbols:" >&2
    nm -u "$APP.o/NanoOnTouch4" | grep -E "_(nano_|rfb_)" >&2
    exit 1
fi
# lets timer.m set a timer of iOS's Clock app.  Signed outside the bundle: from
# the second build on that has qemu-system-arm in it, whose icon (a resource
# fork, from QEMU's build) codesign refuses.
# iOS 5.1 loads only the old SHA-1 code directory (CodeDirectory v=20001).
# Current codesign — and recent ldid releases — write v=20400, which dyld
# rejects at exec time (SIGKILL). tools/install-device.sh therefore re-signs
# the app binary on the device with its own /usr/bin/ldid; this signature is
# the fallback used when the binary is copied to the device by hand.
if command -v ldid >/dev/null 2>&1; then
    ldid -S"$HERE/NanoOnTouch4.entitlements" "$APP.o/NanoOnTouch4"
else
    echo "NOTE: ldid not found; the codesign fallback may not launch on
iOS 5.1 — sign on the device with /usr/bin/ldid (see docs/build.md)." >&2
    codesign -f -s - -i NanoOnTouch4 --entitlements "$HERE/NanoOnTouch4.entitlements" \
        "$APP.o/NanoOnTouch4"
fi
cp "$APP.o/NanoOnTouch4" "$APP/NanoOnTouch4"
cp "$HERE/Info.plist" "$APP/Info.plist"
cp "$HERE/Icon.png" "$HERE/Icon@2x.png" "$APP/"
[ -f "$QEMU" ] && cp "$QEMU" "$APP/qemu-system-arm" && chmod +x "$APP/qemu-system-arm"
TCI="$ROOT/build/qemu-system-arm-tci"
[ -f "$TCI" ] && cp "$TCI" "$APP/qemu-system-arm-tci" && chmod +x "$APP/qemu-system-arm-tci"
mkdir -p "$APP/pc-bios"
for d in "$ROOT/build/touch4-cross/qemu-8.2.7" /tmp/ios/src/qemu; do
    [ -d "$d/pc-bios/keymaps" ] && cp -R "$d/pc-bios/keymaps" "$APP/pc-bios/" && break
done
[ -d "$APP/pc-bios/keymaps" ] || { echo "ERROR: no QEMU source tree with pc-bios/keymaps" >&2; exit 1; }
# Manual checkpoint controls on the VNC path (QEMU qnum codes).
printf '\nF13 0x5d\nF14 0x5e\n' >> "$APP/pc-bios/keymaps/en-us"
if [ -x "$ROOT/build/touch4-cross/qemu-system-arm-nrun" ]; then
    cp "$ROOT/build/touch4-cross/qemu-system-arm-nrun" "$APP/qemu-system-arm"
fi
printf 'APPL????' > "$APP/PkgInfo"
echo "built $APP"
ls -la "$APP"
