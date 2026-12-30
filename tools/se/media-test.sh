#!/bin/bash
# SPDX-License-Identifier: MIT
set -eu
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d "${TMPDIR:?}/nano-media.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
clang -fno-objc-arc -Itools/medialib -Isrc/coldboot-machine-20261201 -Iios \
    -framework Foundation -framework AudioToolbox -framework CoreGraphics \
    -framework ImageIO -lsqlite3 tools/se/media-test.m tools/medialib/art.c -o "$tmp/test"
clang -fno-objc-arc -Wno-deprecated-declarations -Itools/medialib -Isrc/coldboot-machine-20261201 -Iios \
    -framework Foundation -framework AudioToolbox \
    -framework CoreGraphics -framework ImageIO -framework AVFoundation -framework CoreMedia \
    -lsqlite3 tools/se/media-video-test.m tools/medialib/art.c tools/medialib/film.c -o "$tmp/video"
"$tmp/video" "$tmp/empty"
"$tmp/test" "$tmp/video"
