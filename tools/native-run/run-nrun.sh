#!/bin/bash
# SPDX-License-Identifier: MIT
# run-nrun.sh [-t SECS] [-k] [-q] [ENV=VALUE ...]
# Cold-boot Pixo on the touch 4 with the native-run QEMU, from a clean NAND.
#   -t SECS  device-side watchdog: kill -9 after SECS (default 20; the rule
#            for this device is that a new binary first runs with 20)
#   -k       keep the working NAND as the last run left it (default: reset
#            pixo-coldboot/nand.n7pg from nand.n7pg.clean, in place)
#   -q       plain QEMU (NANO7_NRUN off) for comparison
#   -n       no screen dumps, as in the app (writing one took ~33 ms of a tap)
#   -m ,ARGS extra machine properties, e.g. -m ,pcsample-ms=200
#   -r       resume: load the last saved state (st/slot0; the factory state
#            on first use) over the factory NAND, read-only, with the
#            session's NAND writes in memory; no cold boot
#   -v       serve the screen and take touches over VNC (127.0.0.1:5900 on the
#            device; see vnc-tunnel.sh and vnc.py)
# devstat (devstat.c, if installed in the run directory) records battery and
# temperature at the start and at fetch: the device's speed varies with them.
# Factory state (made once): `run-nrun.sh -t 900 NANO7_SAVE_NO_NAND=1
# NANO7_SAVE_QUIT=1`, wait for the Language screen, `run-nrun.sh save`, then
# `run-nrun.sh factory` (moves st/slot0 and the NAND it belongs to into place).
# The run is detached; use `run-nrun.sh status` / `fetch DIR` / `stop`.
# A first boot rewrites most of the NAND (about 230 MB), so the runs use the
# device's existing working file in place.  When done: `run-nrun.sh restore`
# (working NAND back to the clean image) and `run-nrun.sh clean` (remove the
# run directory; the device has little free space).
set -e
here=$(cd "$(dirname "$0")" && pwd); X="$here/../../build/touch4-cross"
D=/var/mobile/nanoontouch4/native-run; P=/var/mobile/nanoontouch4/pixo-coldboot
B=qemu-system-arm-nrun
# ds CMD / put FILE CMD: device.sh, retried while the SSH login itself
# fails (exit 255; logins to the touch 4 are refused now and then). put
# feeds FILE to CMD's stdin, re-read on each try.
ds() {
    local rc
    for _ in 1 2 3 4 5 6; do
        rc=0; "$X/device.sh" "$@" < /dev/null || rc=$?
        [ "$rc" != 255 ] && return "$rc"
        sleep 2
    done
    return "$rc"
}
put() {
    local rc f=$1; shift
    for _ in 1 2 3 4 5 6; do
        rc=0; "$X/device.sh" "$@" < "$f" || rc=$?
        [ "$rc" != 255 ] && return "$rc"
        sleep 2
    done
    return "$rc"
}
dev() { ds "$@" 2>&1 | grep -v "Permanently added\|Permission denied" || true; }
case "$1" in
status) dev "cd $D; echo start \$(cat run.start 2>/dev/null) now \$(date +%s); killall -0 $B 2>/dev/null && echo RUNNING || echo STOPPED; ls shots 2>/dev/null"  | tail -4
        dev "cd $D; cat run.log" | grep -a 'nrun\]\|\[run\]\|screen-\|rror\|FAULT\|abort\|qemu-system' | grep -av gpio | tail -${2:-25}
        ds "cat $D/nrun.crumb" 2>/dev/null | python3 -c "
import sys,struct
d=sys.stdin.buffer.read()[:64]
if len(d)==64:
    n='enters enter_pc site sig sig_pc sig_stage sig_addr sig_cpsr sig_lr sig_sp stage'.split()
    print('crumb: '+' '.join('%s=%#x'%(k,v) for k,v in zip(n,struct.unpack('<16I',d))))"
        dev "cat $D/nrun.stats 2>/dev/null" | head -${3:-24}; exit;;
stop)   dev "killall -9 $B 2>/dev/null; echo stopped"; exit;;
factory) dev "killall -0 $B 2>/dev/null && { echo 'still running'; exit 1; }
        cd $D && [ -f st/slot0/devices.vmstate ] && [ ! -f st/slot0/nand.bin ] || { echo 'no NAND-less slot0 in st'; exit 1; }
        rm -rf factory && mkdir factory && mv st/slot0 factory/slot0 && mv $P/nand.n7pg $P/nand.factory.n7pg &&
        chown -R mobile:mobile factory $P/nand.factory.n7pg && ls -l factory/slot0 $P/nand.factory.n7pg"; exit;;
restore) dev "killall -9 $B 2>/dev/null; cp $P/nand.n7pg.clean $P/nand.n7pg && chown mobile:mobile $P/nand.n7pg && cmp $P/nand.n7pg.clean $P/nand.n7pg && echo 'working NAND restored from the clean image'"; exit;;
clean)  dev "killall -9 $B 2>/dev/null; rm -rf $D && echo 'removed $D'"; exit;;
save)   dev "touch $D/st/save.req; chown mobile:mobile $D/st/save.req"; echo "save requested (slot0; see run.log)"; exit;;
fetch)  mkdir -p "$2"; dev "cd $D && cat run.log" > "$2/run.log"; dev "cd $D && cat nrun.stats" > "$2/nrun.stats"; ds "cat $D/nrun.stats.iram" > "$2/iram.bin" 2>/dev/null || true
        last=$(dev "ls $D/shots" | tail -1); [ -n "$last" ] && ds "cat $D/shots/$last" > "$2/$last" 2>/dev/null
        dev "cd $D; cat run.start; ls -l --time-style=+%s shots" > "$2/frames.txt"; dev "cd $D; cat devstat.start 2>/dev/null; ./devstat 2>&1" > "$2/devstat.txt"; echo "$2/$last"; exit;;
esac
T=20; KEEP=0; RESUME=0; NR=1; DD=",disp-dump=$D/shots"; MX=""; DISP="-display none"
while [[ "$1" == -* ]]; do case "$1" in -t) T=$2; shift 2;; -k) KEEP=1; shift;; -r) RESUME=1; shift;; -q) NR=0; shift;; -n) DD=; shift;; -m) MX=$2; shift 2;; -v) DISP="-L /Applications/NanoOnTouch4.app/pc-bios -vnc 127.0.0.1:0 -display none"; shift;; *) break;; esac; done
# NANO7_TEMP: pin the thermal model (the slow host keeps the guest busy, which
# would heat the model past the OS's battery table: "Low Battery")
envs="NANO7_NRUN=$NR NANO7_TEMP=24"; NAND=$P/nand.n7pg
[ $RESUME = 1 ] && { NAND=$P/nand.factory.n7pg; envs="$envs NANO7_NAND_OVERLAY=1 NANO7_LOAD_STATE=1 NANO7_KEEPAWAKE=15"; }
 for a in "$@"; do envs="$envs $a"; done
if [ "${NRUN_REQUIRE_FACTORY:-0}" = 1 ]; then
    [ "$RESUME" = 1 ] || exit 1
    ds "cd $D && [ ! -f st/slot0/nand.bin ] && [ ! -f st/save.req ] &&
        for file in cp15.bin devices.vmstate ram-dram.bin ram-iram.bin ram-vrom.bin; do
            cmp factory/slot0/\$file st/slot0/\$file || exit 1
        done" || { echo 'slot0 differs from the factory snapshot or a save is pending' >&2; exit 1; }
fi
TOK=$(date +%s)$$   # a watchdog only kills the run it was started with
binary=${NRUN_BINARY:-"$X/$B"}
sum=$(md5 -q "$binary")
have=$(dev "cat $D/$B.md5 2>/dev/null")
if [ "$sum" != "$have" ]; then
    echo "uploading $B ..."
    put "$binary" "mkdir -p $D && cat > $D/$B.new && chmod 755 $D/$B.new && mv $D/$B.new $D/$B && echo $sum > $D/$B.md5"
fi
gsum=$(md5 -q "$X/mbxgpu")
if [ "$gsum" != "$(dev "cat $D/mbxgpu.md5 2>/dev/null")" ]; then
    echo "uploading mbxgpu ..."
    put "$X/mbxgpu" "mkdir -p $D && cat > $D/mbxgpu.new && chmod 755 $D/mbxgpu.new && mv $D/mbxgpu.new $D/mbxgpu && echo $gsum > $D/mbxgpu.md5"
fi
put "$here/data/nrun-sites.txt" "cat > $D/nrun-sites.txt"
put "$here/data/nrun-hints.bin" "cat > $D/nrun-hints.bin"
ds "killall -9 $B mbxgpu 2>/dev/null; cd $D && rm -rf shots state run.log nrun.stats && mkdir -p shots st &&
  { [ -x devstat ] && ./devstat > devstat.start 2>&1 || true; } &&
  rm -f nand.n7pg && if [ $RESUME = 1 ]; then [ -f $P/nand.factory.n7pg ] && { [ -f st/slot0/devices.vmstate ] || cp -R factory/slot0 st/; }; else { [ $KEEP = 1 ] || cp $P/nand.n7pg.clean $P/nand.n7pg; } && chown mobile:mobile $P/nand.n7pg; fi && chown -R mobile:mobile $D &&
  cat > run.sh <<EOS
#!/bin/sh
cd $D
export NANO7_SKIP_BOOT_STATE=1 NANO7_V7_MMUOFF_UNALIGNED=1 NANO7_OS_ALIGN_OFF=1 NANO7_PPN_GEOM=real
export NANO7_AES_GID_TABLE=$P/gid.tab NANO7_NANDC_FILE=$P/N31.bootloader.rb3
export NANO7_NRUN_SITES=$D/nrun-sites.txt NANO7_NRUN_HINTS=$D/nrun-hints.bin NANO7_NRUN_STATS=$D/nrun.stats NANO7_NRUN_CRUMB=$D/nrun.crumb
# NAND: the app's existing working file $P/nand.n7pg is reset from the clean
# image and used in place (a first boot rewrites ~230 MB of it, so neither an
# in-memory overlay nor a second copy fits on this device). Page cache on.
export NANO7_NAND_CACHE=1 NANO7_STATE_GZ=1
export $envs
date +%s > run.start
./$B -M nano7,bootrom=$P/vrom_skip2.bin,nand-miss=blank,nand-store=$NAND,state-dir=st$DD$MX -accel tcg,thread=single,tb-size=8 $DISP -serial none > run.log 2>&1
echo [run] exit status \\\$? >> run.log
EOS
  chmod 755 run.sh && chown mobile:mobile run.sh &&
  echo launching &&
  ( su mobile -c $D/run.sh < /dev/null > /dev/null 2>&1 & ) ; echo $TOK > run.token; ( ( sleep $T; [ \"\$(cat $D/run.token)\" = $TOK ] && killall -9 $B ) < /dev/null > /dev/null 2>&1 & ) ; echo started, watchdog ${T}s"
