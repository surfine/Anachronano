#!/bin/bash
# SPDX-License-Identifier: MIT
# fntest.sh OUTDIR: build fntest for the touch 4 and cut the pages it needs
# from the OS's memory image. Copy both to the device, then:
#   ./fntest code.bin 6000
set -e
cd "$(dirname "$0")/../../.."
O=$1
mkdir -p "$O"
python3 - "$O/code.bin" <<'PY'
import struct, sys
pages = [0x08167000, 0x08168000, 0x083c6000, 0x0842a000, 0x0842b000,
         0x0842d000, 0x08586000, 0x08587000, 0x0865c000, 0x0865d000]
pages += range(0x08a45000, 0x08a56000, 0x1000)      # FN_MUL
ram = open('ram_snapshot/ram-full.bin', 'rb').read()
with open(sys.argv[1], 'wb') as f:
    f.write(struct.pack('<I', len(pages)))
    for a in pages:
        f.write(struct.pack('<I', a) + ram[a - 0x08000000:a - 0x07fff000])
PY
clang -target armv7-apple-ios5.1 -isysroot build/touch4-cross/sdk \
    -mios-version-min=5.1 -O2 -Wall -o "$O/fntest" \
    tools/native-run/fntest/fntest.c \
    -Wl,-no_pie -Wl,-flat_namespace -Wl,-undefined,dynamic_lookup
ldid -S "$O/fntest"
ls -l "$O"
