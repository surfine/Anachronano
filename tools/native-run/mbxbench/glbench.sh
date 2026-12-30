#!/bin/bash
# SPDX-License-Identifier: MIT
# glbench.sh SCENE.bin [REPS] [MBXR.c] -- replay a dumped MBX scene on the
# touch 4 through the GPU path (gles_frame()) of MBXR.c, compare it with
# the dumped CPU result, time both, and fetch SCENE.bin.gpu.ppm (top: the
# GPU frame; bottom: the CPU frame dimmed, pixels off by more than 4 white).
# Scenes come from a run with NANO7_MBXR_SCENES=dir (NANO7_MBXR_SCENES_N=2;
# each is ~18 MB with a 2048x2048 texture: pull them off the device and
# delete them).  The scene and the bench are removed from the device after.
# Output: time, fragments, and pixels / depth values that differ from the
# dumped result (must be 0).
set -u
here=$(cd "$(dirname "$0")" && pwd); X="$here/../../../build/touch4-cross"
scene=$(cd "$(dirname "$1")" && pwd)/$(basename "$1"); reps=${2:-2}
src=${3:-$here/../../../src/coldboot-machine-20261201/nano7_mbxr.c}
src=$(cd "$(dirname "$src")" && pwd)/$(basename "$src")
out=$scene.gpu.ppm
D=/var/mobile/nanoontouch4/native-run/mbxbench
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
cd "$t"     # device.sh leaves a known-hosts file in the current directory
python3 "$here/gen.py" --main "$here/glbench.inc" "$t/bench.c" "$src" || exit 1
# iOS 5 libSystem: link against what the device has at run time
"$X/tc/armv7-ios-gcc" -O2 -w -DMBXR_GLES_DRAW "$t/bench.c" -o "$t/bench" -Wl,-undefined,dynamic_lookup -framework OpenGLES -framework Foundation -lobjc || exit 1
codesign -f -s - "$t/bench" 2>/dev/null
ds() { for _ in 1 2 3 4 5; do "$X/device.sh" "$@" 2>/dev/null && return 0; sleep 3; done; return 1; }
ds "mkdir -p $D" </dev/null
# a new file each time: iOS kills a binary overwritten in place
ds "rm -f $D/bench.new; cat > $D/bench.new && chmod +x $D/bench.new && mv -f $D/bench.new $D/bench" < "$t/bench"
ds "cat > $D/scene.bin" < "$scene"
# a new binary: under a 20 s watchdog
ds "cd $D; ./bench $reps scene.bin & p=\$!; (sleep 20; kill -9 \$p 2>/dev/null) & wait \$p" </dev/null; r=$?
ds "cat $D/scene.bin.gpu.ppm" </dev/null > "$out"; ds "rm -rf $D" </dev/null
exit $r
