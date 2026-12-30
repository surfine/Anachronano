#!/bin/bash
# SPDX-License-Identifier: MIT
# Build NanoOnSE.app and NanoOnSE.tipa for iPhone SE 1st gen (arm64, iOS 15.0+)
# into build/se/. Shares ios/ sources with touch 4; touch 4 build stays untouched.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
# Prebuilt QEMU libs may live outside this worktree. Point SE_BUILD_DIR at a
# scratch tree that already contains lib/ and qemu-src/pc-bios/keymaps.
BASE="${SE_BUILD_DIR:-$ROOT/build/se}"
W="$BASE"
LIBS=("$BASE/lib/libnanoqemu.a" "$BASE/lib/libnanoqemu_tcti.a")
TCTI_MODE=0
if [ "${IOS27_TCTI:-0}" = 1 ] || [ -n "${IOS27_UDID:-}" ]; then
  TCTI_MODE=1
  W="$ROOT/build/ios27"
  LIBS=("$BASE/lib/libnanoqemu_tcti.a")
fi
APP="$W/NanoOnSE.app"
OBJ="$W/app.o"
SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
CC="$(xcrun -f clang) -target arm64-apple-ios15.0 -mcpu=apple-a9 -isysroot $SDK -O2 -g0 -fno-objc-arc -Werror=unguarded-availability-new -Wno-deprecated-declarations"
TESTDEF=""
if [ "${SE_TESTING:-0}" = 1 ]; then
  TESTDEF="-DNANO_SE_TESTING=1"
fi

if [ "$TCTI_MODE" = 1 ]; then
  # Target iOS 15.0+ with pure TCTI so the resulting IPA/TIPA runs across
  # iOS 15 through iOS 27 (LiveContainer, TrollStore, SideStore, AltStore, Sideloadly)
  # without requiring JIT or Xcode development signing.
  CC="${CC/-mcpu=apple-a9/} -DNANO_TCTI_ONLY=1"
fi
[ -f "${LIBS[0]}" ] && [ -f "$BASE/lib/libnanoqemu_tcti.a" ] || {
  echo "Run tools/se/build-qemu.sh first" >&2; exit 1
}

rm -rf "$APP" "$OBJ"
mkdir -p "$APP" "$OBJ"

# Compile shared ios/ modules + SE bridge
for src in \
  "$ROOT/src/rfb.c" \
  "$ROOT/src/nanoargs.m" \
  "$ROOT/ios/modern_photos.m" "$ROOT/tools/medialib/photo.c" "$ROOT/ios/modern_clock.m" \
  "$ROOT/ios/modern_pim.m" "$ROOT/ios/modern_rec.m" \
  "$ROOT/ios/pim.m" \
  "$ROOT/ios/pimtext.m" \
  "$ROOT/ios/modern_video.m" "$ROOT/tools/medialib/film.c" "$ROOT/ios/modern_handoff.m" "$ROOT/ios/modern_applemusic.m" "$ROOT/ios/modern_media.m" \
  "$ROOT/tools/medialib/art.c" \
  "$ROOT/ios/main.m" \
  "$ROOT/ios/mic.m" "$ROOT/ios/audio.m" \
  "$ROOT/ios/screen.m" \
  "$ROOT/ios/link.m" \
  "$ROOT/ios/motion.m" \
  "$ROOT/ios/se_bench.m" \
  "$ROOT/ios/se_test.m" \
  "$ROOT/ios/modern_disk.m" \
  "$ROOT/ios/modern_vpod.m" \
  "$ROOT/ios/nanolib_nand.c" \
  "$ROOT/src/coldboot-machine-20261201/hashab/calcHashAB.c" \
  "$ROOT/src/coldboot-machine-20261201/hashab/cipher.c" \
  "$ROOT/src/coldboot-machine-20261201/hashab/cipher_tables.c" \
  "$ROOT/src/coldboot-machine-20261201/hashab/edonr.c" \
  "$ROOT/src/coldboot-machine-20261201/hashab/expand.c" \
  "$ROOT/src/coldboot-machine-20261201/hashab/hash.c" \
  "$ROOT/src/coldboot-machine-20261201/hashab/reduce.c" \
  "$ROOT/ios/se_bridge.m" \
  "$ROOT/ios/se_jit.m"; do
  base="$(basename "${src%.*}")"
  $CC $TESTDEF -I"$ROOT/src" -I"$ROOT/src/coldboot-machine-20261201" -I"$ROOT/tools/medialib" -I"$ROOT/ios" -c "$src" -o "$OBJ/$base.o"
done

# Link with both JIT (libnanoqemu.a) and TCTI fallback (libnanoqemu_tcti.a)
$CC -o "$OBJ/NanoOnSE" \
  "$OBJ/se_jit.o" \
  "$OBJ/mic.o" "$OBJ/main.o" "$OBJ/rfb.o" "$OBJ/nanoargs.o" "$OBJ/audio.o" \
  "$OBJ/screen.o" "$OBJ/link.o" "$OBJ/motion.o" "$OBJ/se_bridge.o" "$OBJ/se_bench.o" "$OBJ/se_test.o" "$OBJ/modern_disk.o" "$OBJ/modern_vpod.o" "$OBJ/nanolib_nand.o" \
  "$OBJ/calcHashAB.o" "$OBJ/cipher.o" "$OBJ/cipher_tables.o" "$OBJ/edonr.o" "$OBJ/expand.o" "$OBJ/hash.o" "$OBJ/reduce.o" \
  "$OBJ/modern_video.o" "$OBJ/film.o" "$OBJ/modern_handoff.o" "$OBJ/modern_applemusic.o" "$OBJ/modern_photos.o" "$OBJ/photo.o" "$OBJ/modern_clock.o" "$OBJ/modern_pim.o" "$OBJ/modern_rec.o" "$OBJ/pim.o" "$OBJ/pimtext.o" "$OBJ/modern_media.o" "$OBJ/art.o" \
  -framework Contacts -framework EventKit -framework UserNotifications -framework PhotosUI -framework Photos -framework ImageIO -framework UniformTypeIdentifiers -framework CoreFoundation -lsqlite3 \
  "${LIBS[@]}" \
  -framework UIKit -framework Foundation -framework CoreGraphics \
  -framework QuartzCore -framework IOSurface -framework OpenGLES \
  -framework VideoToolbox -framework CoreMedia -framework CoreVideo \
  -framework AVFoundation -framework AudioToolbox -framework MediaPlayer \
  -framework CoreMotion -framework IOKit -lz -lbz2 -liconv -lresolv -lutil -lm

# Strip local symbols to keep SE storage well within the 400 MB budget
xcrun strip -x "$OBJ/NanoOnSE"

# Check for unreviewed weak imports
if nm -m "$OBJ/NanoOnSE" | grep "undefined.*weak external" >/dev/null; then
  echo "ERROR: NanoOnSE has weak imports requiring review:" >&2
  nm -m "$OBJ/NanoOnSE" | grep "undefined.*weak external" >&2
  exit 1
fi

cp "$OBJ/NanoOnSE" "$APP/NanoOnSE"
cp "$HERE/Info-SE.plist" "$APP/Info.plist"
cp "$ROOT/ios/Icon.png" "$ROOT/ios/Icon@2x.png" "$APP/"
mkdir -p "$APP/pc-bios"
cp -R "$BASE/qemu-src/pc-bios/keymaps" "$APP/pc-bios/"
uuidgen > "$APP/b0-build.txt"
printf 'APPL????' > "$APP/PkgInfo"

if [ "$TCTI_MODE" = 1 ]; then
  # Package universal iOS 15-27 TCTI-only .ipa (LiveContainer, SideStore, AltStore, Sideloadly)
  # and .tipa (TrollStore) without requiring Xcode provisioning profiles.
  codesign -f -s - --entitlements "$HERE/NanoOnSE-sideload.entitlements" "$APP"
  codesign --verify --strict --verbose "$APP"

  rm -rf "$W/Payload" "$W/Anachronano-iOS27.ipa" "$W/Anachronano-iOS27.tipa"
  mkdir -p "$W/Payload"
  cp -c -R "$APP" "$W/Payload/NanoOnSE.app"
  (cd "$W" && zip -qr Anachronano-iOS27.ipa Payload)
  rm -rf "$W/Payload"
  codesign -f -s - --entitlements "$HERE/NanoOnSE.entitlements" "$APP"
  codesign --verify --strict --verbose "$APP"
  mkdir -p "$W/Payload"
  cp -c -R "$APP" "$W/Payload/NanoOnSE.app"
  (cd "$W" && zip -qr Anachronano-iOS27.tipa Payload)
  rm -rf "$W/Payload"
  python3 "$HERE/validate-package.py" "$W/Anachronano-iOS27.ipa" --kind ipa
  python3 "$HERE/validate-package.py" "$W/Anachronano-iOS27.tipa" --kind tipa

  (
    cd "$W"
    shasum -a 256 Anachronano-iOS27.ipa Anachronano-iOS27.tipa NanoOnSE.app/NanoOnSE > SHA256SUMS
    cat SHA256SUMS
  )
  ls -lh "$W/Anachronano-iOS27.ipa" "$W/Anachronano-iOS27.tipa" "$APP/NanoOnSE"

  # Optional: also dev-sign NanoOnSE.app when IOS27_UDID is explicitly supplied.
  if [ -n "${IOS27_UDID:-}" ]; then
    python3 "$HERE/sign-ios27.py" "$APP" "$IOS27_UDID"
  fi
  exit 0
fi

# Package ad-hoc .ipa with get-task-allow so StikDebug can attach after sideload.
# TrollStore-only keys stay off the ipa so ordinary signers still accept it.
codesign -f -s - --entitlements "$HERE/NanoOnSE-sideload.entitlements" "$APP"
codesign --verify --strict --verbose "$APP"
rm -rf "$W/Payload" "$W/NanoOnSE.ipa"
mkdir -p "$W/Payload"
cp -c -R "$APP" "$W/Payload/NanoOnSE.app"
(cd "$W" && zip -qr NanoOnSE.ipa Payload)
rm -rf "$W/Payload"
python3 "$HERE/validate-package.py" "$W/NanoOnSE.ipa" --kind ipa

# Re-sign with TrollStore JIT entitlements for .tipa. SE_SELFJIT=1 adds the
# broader keys the self-JIT helper needs (A15+ on iOS 16.x-17.0).
TIPA_ENT="$HERE/NanoOnSE.entitlements"; TIPA_KIND=tipa
if [ "${SE_SELFJIT:-0}" = 1 ]; then TIPA_ENT="$HERE/NanoOnSE-selfjit.entitlements"; TIPA_KIND=selfjit; fi
codesign -f -s - --entitlements "$TIPA_ENT" "$APP"
codesign --verify --strict --verbose "$APP"

# Package TrollStore .tipa
rm -rf "$W/Payload" "$W/NanoOnSE.tipa"
mkdir -p "$W/Payload"
cp -c -R "$APP" "$W/Payload/NanoOnSE.app"
(cd "$W" && zip -qr NanoOnSE.tipa Payload)
rm -rf "$W/Payload"
(cd "$W" && unzip -q NanoOnSE.tipa && codesign --verify --strict --verbose Payload/NanoOnSE.app)
rm -rf "$W/Payload"
python3 "$HERE/validate-package.py" "$W/NanoOnSE.tipa" --kind "$TIPA_KIND"

# Optional rootless .deb for TrollStore Lite / Sileo. Same signed app as the tipa.
python3 "$HERE/pack-deb.py" "$APP" "$W/NanoOnSE.deb" --version "$(plutil -extract CFBundleShortVersionString raw "$APP/Info.plist")"

(
  cd "$W"
  SUMS=(NanoOnSE.tipa NanoOnSE.ipa NanoOnSE.app/NanoOnSE)
  [ -f NanoOnSE.deb ] && SUMS+=(NanoOnSE.deb)
  [ -f bin/qemu-system-arm-tcg ] && SUMS+=(bin/qemu-system-arm-tcg)
  [ -f bin/qemu-system-arm-tcti ] && SUMS+=(bin/qemu-system-arm-tcti)
  shasum -a 256 "${SUMS[@]}" > SHA256SUMS
  cat SHA256SUMS
)
# Archive the verified package by build id so a known-good build can be
# reinstalled later (build/se is ignored by git).
BID="$(cat "$APP/b0-build.txt")"
REL="$W/releases/$BID"
mkdir -p "$REL"
cp -c "$W/NanoOnSE.tipa" "$REL/NanoOnSE.tipa"
cp "$W/SHA256SUMS" "$REL/SHA256SUMS"
python3 - "$REL" "$BID" "$W" "$TESTDEF" "$ROOT" > "$REL/manifest.json" <<'PYREL'
import hashlib, json, pathlib, subprocess, sys, time
rel, bid, w, testdef, root = pathlib.Path(sys.argv[1]), sys.argv[2], pathlib.Path(sys.argv[3]), sys.argv[4], pathlib.Path(sys.argv[5])
def sha(p):
    h = hashlib.sha256()
    with open(p, 'rb') as f:
        for b in iter(lambda: f.read(1 << 20), b''):
            h.update(b)
    return h.hexdigest()
def git(*a):
    try:
        return subprocess.check_output(['git', *a], cwd=root, text=True).strip()
    except Exception:
        return ''
tipa = rel / 'NanoOnSE.tipa'
print(json.dumps({
    'schema': 1,
    'build_id': bid,
    'created': int(time.time()),
    'testing': testdef == '-DNANO_SE_TESTING=1',
    'tipa_sha256': sha(tipa),
    'tipa_bytes': tipa.stat().st_size,
    'app_sha256': sha(w / 'NanoOnSE.app/NanoOnSE'),
    'git_commit': git('rev-parse', 'HEAD'),
    'git_dirty': bool(git('status', '--porcelain', '--', 'ios', 'tools', 'src').strip()),
}, indent=2))
PYREL
ls -lh "$W/NanoOnSE.tipa" "$APP/NanoOnSE" "$REL/manifest.json"
