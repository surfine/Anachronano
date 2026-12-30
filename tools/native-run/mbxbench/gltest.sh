#!/bin/bash
# SPDX-License-Identifier: MIT
# gltest.sh [CASES] [MBXR.c] -- random render states through the CPU
# rasterizer and the GPU path of MBXR.c on the touch 4 (gltest.inc): how far
# apart they are, and the cases where most of the frame differs.
set -u
here=$(cd "$(dirname "$0")" && pwd); X="$here/../../../build/touch4-cross"
n=${1:-300}
src=${2:-$here/../../../src/coldboot-machine-20261201/nano7_mbxr.c}
src=$(cd "$(dirname "$src")" && pwd)/$(basename "$src")
D=/var/mobile/nanoontouch4/native-run/gltest
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
cd "$t"     # device.sh leaves a known-hosts file in the current directory
python3 "$here/gen.py" --main "$here/gltest.inc" "$t/gltest.c" "$src" || exit 1
"$X/tc/armv7-ios-gcc" -O2 -w -DMBXR_GLES_DRAW ${GLT_CFLAGS:-} "$t/gltest.c" -o "$t/gltest" -Wl,-undefined,dynamic_lookup \
    -framework OpenGLES -framework Foundation -lobjc || exit 1
codesign -f -s - "$t/gltest" 2>/dev/null
# retry only a failed SSH login (255), not a failed test
ds() { local rc; for _ in 1 2 3 4 5; do rc=0; "$X/device.sh" "$@" || rc=$?; [ $rc != 255 ] && return $rc; sleep 3; done; return $rc; }
ds "mkdir -p $D" </dev/null
ds "rm -f $D/gltest.new; cat > $D/gltest.new && chmod +x $D/gltest.new && mv -f $D/gltest.new $D/gltest" < "$t/gltest"
# a new binary: under a watchdog (20 s; n / 10 s beyond 200 cases)
w=$(( n <= 200 ? 20 : n / 10 ))
ds "cd $D; ${GLT_ENV:-} ./gltest $n 2>&1 & p=\$!; (sleep $w; kill -9 \$p 2>/dev/null) & wait \$p" </dev/null; r=$?
ds "rm -rf $D" </dev/null
exit $r
