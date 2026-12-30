#!/bin/bash
# The BTServer part, the Settings part and airpodsctl for iOS 5.1 (armv7), into build/airpods/
set -e
H="$(cd "$(dirname "$0")" && pwd)"; R="$(cd "$H/../.." && pwd)"
O="$R/build/airpods"; S="${IOS_SDK:-$R/build/touch4-cross/sdk}"
mkdir -p "$O"
CC="clang -target armv7-apple-ios5.1 -isysroot $S -mios-version-min=5.1 -O2 -marm -fvisibility=hidden -Wall -Wno-unused-parameter"
# -marm: today's linker leaves the Thumb bit out of the initialiser table, and
# iOS 5 then runs Thumb code as ARM
# the SDK's libSystem does not name everything it re-exports (memcmp...)
LD="-Wl,-flat_namespace -Wl,-undefined,dynamic_lookup"
$CC -dynamiclib -install_name /Library/MobileSubstrate/DynamicLibraries/TouchAirPods.dylib \
    -o "$O/TouchAirPods.dylib" "$H/btserver.c" "$H/aap.c" -framework CoreFoundation $LD 2>&1 | grep -v "^ld: warning\|deprecated" || true
$CC -o "$O/airpodsctl" "$H/airpodsctl.c" -Wl,-no_pie $LD 2>&1 | grep -v "^ld: warning\|deprecated" || true
$CC -fno-objc-arc -dynamiclib \
    -install_name /Library/MobileSubstrate/DynamicLibraries/TouchAirPodsSettings.dylib \
    -o "$O/TouchAirPodsSettings.dylib" "$H/settings.m" -framework Foundation \
    -framework UIKit -framework CoreFoundation $LD 2>&1 | grep -v "^ld: warning\|deprecated" || true
cp "$H/TouchAirPods.plist" "$H/TouchAirPodsSettings.plist" "$O/"
codesign -f -s - "$O/TouchAirPods.dylib" "$O/TouchAirPodsSettings.dylib" "$O/airpodsctl" 2>/dev/null
if nm -u "$O/TouchAirPods.dylib" "$O/airpodsctl" | grep -E "_(aap|airpods)_"; then
    echo "undefined own symbols"; exit 1
fi
ls -la "$O"
