#!/bin/bash
# Build the iOS 27 Anachronano shell: 3D body, replica, firmware, Sync, and Files.
# Output: build/ios27/Anachronano-iOS27.ipa and .tipa
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
SHELL="$ROOT/shell"
VENDOR="$SHELL/Vendor/NanoQEMU"
CACHE="${ANACHRONANO_SRC_CACHE:-$ROOT/build/deps-src}"

if [ ! -f "$SHELL/project.yml" ]; then
  echo "Missing shell/project.yml. Export the public shell first." >&2
  exit 1
fi
command -v xcodegen >/dev/null || { echo "xcodegen is required to build the iOS 27 shell." >&2; exit 1; }

if [ ! -f "$ROOT/build/se/qemu-tcg/build.ninja" ] || [ ! -f "$ROOT/build/se/qemu-tcti/build.ninja" ]; then
  bash "$ROOT/tools/se/build-qemu.sh"
fi

export NANO_SHARED_ROOT="$ROOT"
export NANO_DEPS_SRC="$CACHE"
export NANO_VENDOR_DIR="$VENDOR"
export NANOSYNC_SRC="$ROOT/tools/music-sync"

"$ROOT/tools/self-qemu/build-deps.sh" dev
# tci patches a private copy. An incomplete leftover directory must be
# replaced, not copied into, or configure ends up one level too deep.
QEMU_SRC="${TMPDIR:-/tmp}/selfq/qemu-src"
if [ ! -f "$QEMU_SRC/configure" ] || [ ! -f "$QEMU_SRC/hw/arm/meson.build" ]; then
  rm -rf "$QEMU_SRC"
  mkdir -p "${TMPDIR:-/tmp}/selfq"
  cp -c -R "$ROOT/build/se/qemu-src" "$QEMU_SRC"
fi
"$ROOT/tools/self-qemu/build-qemu.sh" dev tcg
"$ROOT/tools/self-qemu/build-qemu.sh" dev tci
"$ROOT/tools/self-qemu/build-qemu.sh" dev tcti
"$ROOT/tools/self-qemu/library/build-nanolib.sh" dev

# Replica artwork is rebuilt from the user's firmware and is never stored in git.
readable() {
  [ -f "$1" ] && dd if="$1" of=/dev/null bs=16 count=1 >/dev/null 2>&1
}
extract_assets() {
  local model="$1" out="$2" ipsw="$3" fat16="${4:-}"
  if [ -n "$ipsw" ] && readable "$ipsw"; then
    python3 "$SHELL/Tools/extract_nano_assets.py" --model "$model" --ipsw "$ipsw" --out "$out" \
      || echo "$model replica artwork was not generated from $ipsw." >&2
  elif [ -n "$fat16" ] && readable "$fat16"; then
    python3 "$SHELL/Tools/extract_nano_assets.py" --model "$model" --fat16 "$fat16" --out "$out" \
      || echo "$model replica artwork was not generated from $fat16." >&2
  else
    echo "$model firmware image not found; replica artwork will be missing until extract_nano_assets.py runs." >&2
  fi
}
extract_assets nano7 "$SHELL/Resources/NanoAssets7" "${NANO7_IPSW:-$ROOT/firmware/nano7/iPod_1.1.2_39A10023.ipsw}"
extract_assets nano6 "$SHELL/Resources/NanoAssets" "${NANO6_IPSW:-$ROOT/firmware/nano6/iPod_1.2_36B10147.ipsw}" "$ROOT/firmware/nano6/rsrc.fat16"

(cd "$SHELL" && xcodegen generate)
# JIT only works in this sideload build: it receives the helper's callback on the
# nanojit scheme and checks for the two helper apps. The App Store build must not
# declare them, so they are added to a copy of Info.plist used by this build only.
PLIST="${TMPDIR:-/tmp}/anachronano-ios27-dev-Info.plist"
cp "$SHELL/NanoPhoneApp/Info.plist" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes array" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:0 dict" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:0:CFBundleURLName string me.aaronlau.Anachronano.jit" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:0:CFBundleURLSchemes array" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:0:CFBundleURLSchemes:0 string nanojit" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :LSApplicationQueriesSchemes array" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :LSApplicationQueriesSchemes:0 string stikdebug" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :LSApplicationQueriesSchemes:1 string localdevvpn" "$PLIST"
DD="${TMPDIR:-/tmp}/anachronano-ios27-dd"
xcodebuild -project "$SHELL/AnachronanoPhone.xcodeproj" -scheme AnachronanoPhone -configuration Release \
  -destination generic/platform=iOS -derivedDataPath "$DD" \
  INFOPLIST_FILE="$PLIST" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  build

APP="$DD/Build/Products/Release-iphoneos/AnachronanoPhone.app"
OUT="$ROOT/build/ios27"
rm -rf "$OUT/Payload" "$OUT/Anachronano-iOS27.ipa" "$OUT/Anachronano-iOS27.tipa" "$OUT/AnachronanoPhone.app"
mkdir -p "$OUT/Payload"
cp -c -R "$APP" "$OUT/AnachronanoPhone.app"
cp -c -R "$APP" "$OUT/Payload/AnachronanoPhone.app"
codesign -f -s - --entitlements "$SHELL/NanoPhoneApp/AnachronanoPhone.entitlements" "$OUT/Payload/AnachronanoPhone.app"
(cd "$OUT" && zip -qr Anachronano-iOS27.ipa Payload)
rm -rf "$OUT/Payload"
mkdir -p "$OUT/Payload"
cp -c -R "$OUT/AnachronanoPhone.app" "$OUT/Payload/AnachronanoPhone.app"
codesign -f -s - --entitlements "$SHELL/NanoPhoneApp/AnachronanoPhone.entitlements" "$OUT/Payload/AnachronanoPhone.app"
(cd "$OUT" && zip -qr Anachronano-iOS27.tipa Payload)
rm -rf "$OUT/Payload"
echo "iOS 27 shell: $OUT/Anachronano-iOS27.ipa"
