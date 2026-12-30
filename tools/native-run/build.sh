#!/bin/bash
# SPDX-License-Identifier: MIT
# build.sh -- build the touch 4 QEMU with the native-run engine.
# Copies src/ into the QEMU tree, adds the hooks (idempotent), builds, and
# links build/touch4-cross/qemu-system-arm-nrun (non-PIE, bound at load,
# 1 MB __PAGEZERO: see nano7_nrun.c for why).
set -e
here=$(cd "$(dirname "$0")" && pwd); X="$here/../../build/touch4-cross"
tree="$X/qemu-8.2.7"; b="$tree/build-ios"
cp "$here"/src/nano7_nrun.[ch] "$here"/src/nano7_sfb.[ch] "$here"/src/nano7_lz.h "$here"/src/nano7_fn.h "$tree/hw/arm/"
# machine models shared with the Mac build: keep the tree in step with them
python3 "$here/../se/nano6-semi.py" "$tree"
cp "$here"/../../src/coldboot-machine-20261201/nano6*.[ch] "$tree/hw/arm/"
for f in nano7_clock.c nano7_clock.h nano7_power.c nano7_power.h nano7_timer.c nano7_gpio.c nano7_gpio.h nano7_lcd.c nano7_lcd.h nano7_disp.c nano7_mbx.c nano7_mbxr.c nano7_mbxr.h nano7_codec.c nano7_touch.c nano7_touch.h nano7_spicmd.c nano7_i2s.c nano7_i2s.h nano7_i2c.c nano7_i2c.h nano7_accel.c nano7_accel.h nano7_pmu.c nano7_pmu.h nano7_link.h nano7_aes.c nano7_audioring.h nano7_adsp.c nano7_adsp.h nano7_adec.h nano7_btuart.c nano7_btuart.h nano7_dma.c nano7_dma.h nano7_pl080.c nano7_pl080.h nano7_diskfs.c nano7_diskfs.h nano7_fmc.c nano7_fmc.h nano7_media.c nano7_media.h nano7_vdec.c nano7_vdec.h nano7_film.h nano7_marks.c nano7_marks.h nano7_lists.c nano7_lists.h nano7_share.c nano7_share.h nano7_apps.c nano7_apps.h nano7_osui.c nano7_osui.h nano7_picmem.c nano7_picmem.h nano7_busy.c nano7_busy.h nano7_guest.h nano7_photo.c nano7_photo.h; do
    cmp -s "$here/../../src/coldboot-machine-20261201/$f" "$tree/hw/arm/$f" ||
        cp "$here/../../src/coldboot-machine-20261201/$f" "$tree/hw/arm/$f"
done
mkdir -p "$tree/hw/arm/hashab"
cp "$here"/../../src/coldboot-machine-20261201/hashab/* "$tree/hw/arm/hashab/"
hooks=$(python3 "$here/qemu-hooks.py" "$tree") || { echo "$hooks"; echo "qemu-hooks.py failed" >&2; exit 1; }
echo "$hooks" | grep -v '^already' || true
cd "$b"
ninja build.ninja >/dev/null 2>&1 || true      # let meson reconfigure first
"$here/fixcfg.sh" "$b"
ninja qemu-system-arm-unsigned > "$X/qemu-build-nrun.log" 2>&1 || {
    grep -E "error|FAILED" "$X/qemu-build-nrun.log" | head -40; exit 1; }
python3 - "$X" <<'PY'
import shlex, subprocess, sys
from pathlib import Path
root = Path(sys.argv[1]); build = root / 'qemu-8.2.7/build-ios'
cmds = subprocess.check_output(['ninja', '-t', 'commands', 'qemu-system-arm-unsigned'], cwd=build, text=True)
cmd = shlex.split(cmds.splitlines()[-1])
cmd[cmd.index('-o') + 1] = str(root / 'qemu-system-arm-nrun')
cmd += [str(root / 'compat/cache.o'), '-Wl,-no_pie', '-Wl,-bind_at_load', '-Wl,-pagezero_size,0x100000']
subprocess.run(cmd, cwd=build, check=True, stderr=subprocess.DEVNULL)
PY
codesign -f -s - "$X/qemu-system-arm-nrun" 2>/dev/null
# mbxgpu: the GPU helper of the MBX renderer (nano7_mbxr.c, "GPU rasterizer")
python3 "$here/mbxbench/gen.py" --main "$here/mbxbench/mbxgpu.inc" "$X/mbxgpu.c" \
    "$here/../../src/coldboot-machine-20261201/nano7_mbxr.c"
"$X/tc/armv7-ios-gcc" -O2 -w -DMBXR_GLES_DRAW "$X/mbxgpu.c" -o "$X/mbxgpu" \
    -Wl,-undefined,dynamic_lookup -framework OpenGLES -framework Foundation -lobjc
codesign -f -s - "$X/mbxgpu" 2>/dev/null
# mediadec: AAC and Apple Lossless decoding (nano7_adec.h)
"$X/tc/armv7-ios-gcc" -O2 -w -I"$here/../../src/coldboot-machine-20261201" "$here/mediadec.c" -o "$X/mediadec" \
    -Wl,-undefined,dynamic_lookup
codesign -f -s - "$X/mediadec" 2>/dev/null
# videodec: H.264 decoding with iOS's decoder (nano7_vdec.h).  Without
# -no_pie the linker loses the Thumb bit of function pointers in data.
"$X/tc/armv7-ios-gcc" -O2 -w -I"$here/../../src/coldboot-machine-20261201" "$here/videodec.c" -o "$X/videodec" \
    -Wl,-no_pie -Wl,-undefined,dynamic_lookup -framework CoreMedia -framework CoreVideo -framework CoreFoundation
codesign -f -s - "$X/videodec" 2>/dev/null
ls -la "$X/qemu-system-arm-nrun"
