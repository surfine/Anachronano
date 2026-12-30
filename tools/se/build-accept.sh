#!/bin/bash
# SPDX-License-Identifier: MIT
set -eu
cd "$(dirname "$0")/../.."
mkdir -p build/se/bench
xcrun -sdk iphoneos clang -target arm64-apple-ios15.0 -mcpu=apple-a9 -O2 -fno-objc-arc \
  -Iios -Isrc/coldboot-machine-20261201 tools/se/se-accept.m \
  build/se/lib/libnanoqemu.a -framework AVFoundation -framework MediaPlayer -framework UIKit -framework Foundation \
  -framework QuartzCore -framework CoreGraphics -framework IOSurface \
  -framework OpenGLES -framework VideoToolbox -framework CoreMedia \
  -framework CoreVideo -framework AudioToolbox -lz -lresolv -lbz2 -liconv -lutil \
  -o build/se/bench/se-accept
xcrun strip -x build/se/bench/se-accept
codesign -fs - --entitlements tools/se/NanoOnSE.entitlements build/se/bench/se-accept
codesign --verify build/se/bench/se-accept
