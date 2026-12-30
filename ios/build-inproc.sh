#!/bin/bash
# SPDX-License-Identifier: MIT
# Build NanoOnTouch4Inproc.app: QEMU linked into the app, no child process.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
SDK=/tmp/ios/sdk
QBUILD=/tmp/ios/src/qemu/build51-inproc
CC="clang -target armv7-apple-ios5.1 -isysroot $SDK -mios-version-min=5.1 -O2 -g0 -fno-objc-arc -Wno-deprecated-declarations"
APP="$ROOT/build/NanoOnTouch4Inproc.app"
OBJLIST="$ROOT/build/qemu-inproc-objs.txt"

mkdir -p "$APP" "$ROOT/build/ip"
$CC -I"$ROOT/src" -DNANO_INPROC_APP -c "$ROOT/src/rfb.c"      -o "$ROOT/build/ip/rfb.o"
$CC -I"$ROOT/src" -DNANO_INPROC_APP -c "$ROOT/src/nanoargs.m" -o "$ROOT/build/ip/nanoargs.o"
$CC -I"$ROOT/src" -DNANO_INPROC_APP -c "$HERE/main.m"         -o "$ROOT/build/ip/main.o"
$CC -DNANO_INPROC_APP -c "$HERE/qemu_inproc.c"                -o "$ROOT/build/ip/qemu_inproc.o"

# QEMU object list from the in-process build (system_main.c.o exports
# nano_qemu_entry instead of main because of -DNANO_INPROC)
python3 - "$QBUILD" "$OBJLIST" <<'PYEOF'
import sys
qbuild, out = sys.argv[1], sys.argv[2]
toks = open('/tmp/qemu_inproc_objs.txt').read().split()
keep = [t for t in toks if t != '|' and not t.startswith('/') and (t.endswith('.o') or t.endswith('.a'))]
open(out, 'w').write("\n".join(keep))
print("objects:", len(keep))
PYEOF
LINKARGS=$(sed 's/-Wl,-exported_symbols_list,[^ ]*//' /tmp/qemu_inproc_link.txt)

(cd "$QBUILD" && $CC -o "$APP/NanoOnTouch4" \
    "$ROOT/build/ip/main.o" "$ROOT/build/ip/rfb.o" "$ROOT/build/ip/nanoargs.o" \
    "$ROOT/build/ip/qemu_inproc.o" \
    $(cat "$OBJLIST") \
    $LINKARGS \
    -framework UIKit -framework Foundation -framework CoreGraphics \
    -Wl,-no_pie -Wl,-undefined,dynamic_lookup -pie /tmp/ios/compat/libiossupport.a)

cp "$HERE/Info.plist" "$APP/Info.plist"
sed -i '' 's|<string>NanoOnTouch4</string>|<string>NanoOnTouch4</string>|' "$APP/Info.plist"
cp "$HERE/Icon.png" "$HERE/Icon@2x.png" "$APP/" 2>/dev/null || true
mkdir -p "$APP/pc-bios"
cp -R /tmp/ios/src/qemu/pc-bios/keymaps "$APP/pc-bios/" 2>/dev/null || \
    cp -R /tmp/n31/src/third_party/NanoEmu/emulator/vendor/qemu-9.1.2/pc-bios/keymaps "$APP/pc-bios/"
printf 'APPL????' > "$APP/PkgInfo"
echo "built $APP"
ls -lh "$APP/NanoOnTouch4" | awk '{print $5,$9}'
