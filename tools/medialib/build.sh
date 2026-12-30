#!/bin/bash
# SPDX-License-Identifier: MIT
# pixosync for iOS 5.1 (armv7) into build/medialib/, or with "mac" for this Mac
set -e
H="$(cd "$(dirname "$0")" && pwd)"; R="$(cd "$H/../.." && pwd)"
O="$R/build/medialib"; S="${IOS_SDK:-$R/build/touch4-cross/sdk}"; mkdir -p "$O"
W="-O2 -Wall -Wextra -Wno-unused-parameter -Wno-deprecated-declarations"
F="-lsqlite3 -framework CoreGraphics -framework ImageIO -framework CoreFoundation -framework AudioToolbox"
if [ "$1" = mac ]; then
    clang $W -g -fsanitize=address,undefined -o "$O/pixosync-mac" "$H/pixosync.c" "$H/art.c" "$H/film.c" "$H/photo.c" $F
else
    clang -target armv7-apple-ios5.1 -isysroot "$S" -mios-version-min=5.1 $W \
        -idirafter "$(xcrun --show-sdk-path)/usr/include" \
        -o "$O/pixosync" "$H/pixosync.c" "$H/art.c" "$H/film.c" "$H/photo.c" $F \
        -Wl,-no_pie -Wl,-flat_namespace -Wl,-undefined,dynamic_lookup 2>&1 | grep -v "^ld: warning" || true
    codesign -f -s - "$O/pixosync" 2>/dev/null
    ls -la "$O/pixosync"
fi
