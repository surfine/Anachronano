#!/bin/bash
# SPDX-License-Identifier: MIT
# flow.sh OUTDIR [REFDIR] -- the Music launch flow on the touch 4 (resume from
# the snapshot, Done, open Music, Dismiss, Home, two swipes), six
# screenshots + run.log + nrun.stats in OUTDIR, a strip.png of them, and, with
# REFDIR, which screenshots differ from REFDIR's (battery and clock masked:
# they depend on timing).  Reference run: build/mbx-handoff/ref-flow.
# Build and install first (tools/native-run/build.sh; run-nrun.sh uploads a
# changed binary).  Takes about 4 minutes.  FLOW_ENV="VAR=VALUE ..." adds
# run-nrun.sh settings (e.g. FLOW_ENV=NANO7_MBXR_GPU=1).  A screenshot that
# differs only by a few levels (at most 4 of 255, e.g. the GPU path) is
# reported as close, with the largest difference.
set -u
O=$(mkdir -p "$1" && cd "$1" && pwd); REF=${2:-}
[ -n "$REF" ] && REF=$(cd "$REF" && pwd)
cd "$(dirname "$0")/.."
X=$(cd ../../build/touch4-cross && pwd)
./run-nrun.sh stop >/dev/null 2>&1
./run-nrun.sh -r -v -t 420 NANO7_NRUN_PROF=1 ${FLOW_ENV:-} 2>&1 | tail -1
for i in 1 2 3 4 5; do ./vnc-tunnel.sh >/dev/null && break; sleep 3; done
for i in $(seq 1 10); do python3 vnc.py shot "$O/00.png" >/dev/null 2>&1 && break; sleep 5; done
python3 vnc.py tap 190 50 sleep 50 shot "$O/01-home.png" tap 64 80 300 sleep 55 shot "$O/02-music.png" \
  tap 120 243 200 sleep 15 shot "$O/03-dismiss.png" key home 300 sleep 25 shot "$O/04-home.png" \
  swipe 200 300 40 300 1500 sleep 10 shot "$O/05-p2.png" swipe 200 300 40 300 1500 sleep 10 shot "$O/06-p2b.png" >/dev/null
for t in 1 2 3 4; do (cd "$O" && "$X/device.sh" "cat /var/mobile/nanoontouch4/native-run/run.log") </dev/null > "$O/run.log" 2>/dev/null && [ -s "$O/run.log" ] && break; sleep 2; done
./run-nrun.sh stop >/dev/null 2>&1; ./vnc-tunnel.sh stop
for t in 1 2 3 4; do (cd "$O" && "$X/device.sh" "cat /var/mobile/nanoontouch4/native-run/nrun.stats") </dev/null > "$O/nrun.stats" 2>/dev/null && [ -s "$O/nrun.stats" ] && break; sleep 2; done
rm -f "$O/touch4-known-hosts"
grep -h "slow render\|frame cache\|GPU" "$O/run.log"
python3 - "$O" "$REF" <<'PY'
import sys
from PIL import Image, ImageChops
o, ref = sys.argv[1], sys.argv[2]
fs = ['01-home', '02-music', '03-dismiss', '04-home', '05-p2', '06-p2b']
ims = [Image.open(f'{o}/{f}.png').convert('RGB') for f in fs]
out = Image.new('RGB', (120 * len(ims), 216))
for i, im in enumerate(ims):
    out.paste(im.resize((120, 216)), (i * 120, 0))
out.save(f'{o}/strip.png')
for f, im in zip(fs, ims):
    if ref:
        d = ImageChops.difference(Image.open(f'{ref}/{f}.png').convert('RGB'), im)
        d.paste((0, 0, 0), (220, 4, 240, 22)); d.paste((0, 0, 0), (80, 0, 170, 24))
        m = max(hi for lo, hi in d.getextrema())
        print(f, 'same' if d.getbbox() is None else
              'close (max %d)' % m if m <= 4 else 'DIFFERS %s' % (d.getbbox(),))
PY
