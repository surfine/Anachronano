#!/bin/bash
# SPDX-License-Identifier: MIT
# make-factory.sh [-t SECS] -- make the factory state on the touch 4.
# Cold boot from the clean NAND without NANO7_KEEPAWAKE (a factory made with
# KEEPAWAKE=10 ignored the Done tap after resume; one made without it works),
# wait until the Language screen is up for 5 s (RetailOS sleeps after ~20 s idle), save slot0 without the NAND (NANO7_SAVE_NO_NAND) and quit at once
# (NANO7_SAVE_QUIT), so the NAND file ends at the saved moment; then
# `run-nrun.sh factory` moves the pair into place.  Prints a line every
# minute and gives up after SECS (default 900) instead of waiting forever.
set -u
here=$(cd "$(dirname "$0")" && pwd); X="$here/../../build/touch4-cross"
D=/var/mobile/nanoontouch4/native-run
T=900; [ "${1:-}" = -t ] && T=$2
# KA=N sets NANO7_KEEPAWAKE during the cold boot (default: off).
KA=${KA-}; ka=""; [ -n "$KA" ] && ka="NANO7_KEEPAWAKE=$KA"
ds() { local out; for _ in 1 2 3 4 5 6; do out=$("$X/device.sh" "$@" </dev/null 2>/dev/null) && { echo "$out"; return 0; }; sleep 3; done; return 1; }
ds "rm -rf $D/st/slot0 $D/st/save.req" || { echo "device unreachable"; exit 1; }
"$here/run-nrun.sh" -t "$((T + 120))" NANO7_SAVE_NO_NAND=1 NANO7_SAVE_QUIT=1 $ka | tail -1
start=$(date +%s); last=0
while :; do
    el=$(( $(date +%s) - start ))
    st=$(ds "cd $D; set -- shots/*; n=\$#; killall -0 qemu-system-arm-nrun 2>/dev/null && r=run || r=stopped; echo \$n \$r \$(grep -ac 'nrun\] active' run.log)")
    set -- $st
    if [ $(( el / 60 )) -gt $last ]; then last=$(( el / 60 )); echo "[$el s] frames ${1:-?}, qemu ${2:-?}, native ${3:-?}"; fi
    [ "${2:-}" = stopped ] && { echo "[$el s] QEMU stopped before the Language screen"; exit 1; }
    [ "${1:-0}" -ge 2 ] && break
    [ "$el" -ge "$T" ] && { echo "[$el s] no Language screen after $T s: giving up"; "$here/run-nrun.sh" stop; exit 1; }
    sleep 10
done
echo "[$(( $(date +%s) - start )) s] Language screen; saving in 5 s"
sleep 5
"$here/run-nrun.sh" save
for _ in $(seq 1 30); do
    r=$(ds "killall -0 qemu-system-arm-nrun 2>/dev/null && echo run || echo stopped")
    [ "$r" = stopped ] && break
    sleep 2
done
ds "cd $D; grep -a 'save state\|nrun\] save' run.log"
"$here/run-nrun.sh" factory
