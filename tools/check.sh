#!/bin/bash
# SPDX-License-Identifier: MIT
# Rebuild and run every check that can be done without an iOS device.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

echo "== 1. argv builder =="
clang -fobjc-arc -framework Foundation -Isrc tools/nanoargs_test.m src/nanoargs.m \
      -o /tmp/nanoargs_test
/tmp/nanoargs_test | tail -3

echo "== 2. RFB protocol / input =="
clang -O2 -Wall -Isrc src/rfb.c src/rfbtest.c -o /tmp/rfbtest
python3 tools/rfb_server_test.py > /tmp/rfb_srv.log 2>&1 &
SRV=$!
sleep 1
timeout 30 /tmp/rfbtest 5959 1 > /tmp/rfb_client.log 2>&1 || true
wait $SRV || { cat /tmp/rfb_srv.log; exit 1; }
tail -4 /tmp/rfb_srv.log

echo "== 3. app build =="
./ios/build.sh > /tmp/app_build.log 2>&1
grep -E "^built" /tmp/app_build.log
for f in NanoOnTouch4 qemu-system-arm qemu-system-arm-tci; do
    file "build/NanoOnTouch4.app/$f" | grep -q "arm_v7" || { echo "$f not armv7"; exit 1; }
done
echo "ok   all three binaries are arm_v7"

echo "== 4. smoke boot (macOS QEMU, stub guest) =="
MQ=/tmp/n31/src/third_party/NanoEmu/emulator/vendor/qemu-9.1.2/build-tci/qemu-system-arm
if [ -x "$MQ" ]; then
    rm -rf /tmp/smoke-test && mkdir -p /tmp/smoke-test/{state,screens}
    "$MQ" -M "nano7,entry=0x09e00000,cpsr=0xd3,state-dir=/tmp/smoke-test/state,screens-dir=/tmp/smoke-test/screens" \
          -vnc 127.0.0.1:14 -display none > /tmp/smoke-test/qemu.log 2>&1 &
    QPID=$!
    sleep 4
    timeout 25 /tmp/rfbtest 5914 1 > /tmp/smoke-test/client.log 2>&1 || true
    if grep -q "frame 1 saved" /tmp/smoke-test/client.log; then
        echo "ok   $(grep -o 'frame 1 saved.*' /tmp/smoke-test/client.log)"
    else
        echo "FAIL smoke: could not get a frame"; cat /tmp/smoke-test/client.log; kill $QPID; exit 1
    fi
    kill $QPID 2>/dev/null || true
else
    echo "skip (no macOS QEMU build)"
fi

echo "== 5. package =="
rm -rf build/ipa && mkdir -p build/ipa/Payload
cp -R build/NanoOnTouch4.app build/ipa/Payload/
( cd build/ipa && zip -qry ../NanoOnTouch4-0.1.ipa Payload )
python3 - <<'PY'
import zipfile, os
p = 'build/NanoOnTouch4-0.1.ipa'
z = zipfile.ZipFile(p)
assert z.testzip() is None
print("ok   %s %.1f MB, %d entries" % (p, os.path.getsize(p)/1048576, len(z.namelist())))
PY
