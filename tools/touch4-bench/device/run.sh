#!/bin/sh
# SPDX-License-Identifier: MIT
# run.sh on | off | base
#   on    the test build of the app in place, the volume at 0
#   off   the installed app, its start script and the volumes back
#   base  make the state the others start from: language chosen, the library
#         loaded, home page
# run.sh [BASE=dir] [KEEP=dir] [UP=SECS] [NAME=VALUE ..] -- TOOL ARGS..
#   one run of the app from a copy of rt/BASE: unlock, start, TOOL, Home, and
#   wait for the end. KEEP: the state it saved goes there. NAME=VALUE: QEMU's
#   environment; QLOG=ap/FILE: its log.
. "$(dirname "$0")/common.sh"

swap() {        # EXECUTABLE SCRIPT
    rm -f $A/NanoOnTouch4.new $A/qemu-system-arm.new
    cp "$1" $A/NanoOnTouch4.new && chmod 755 $A/NanoOnTouch4.new &&
        mv -f $A/NanoOnTouch4.new $A/NanoOnTouch4 && ln -s "$2" $A/qemu-system-arm.new &&
        mv -f $A/qemu-system-arm.new $A/qemu-system-arm || exit 1
    killall -9 NanoOnTouch4 2>/dev/null         # the suspended one
}
volume() {      # CATEGORY [VALUE]: default as it was
    su mobile -c "./vols $1 ${2:-$(sed -n "s|^$1 *1 ||p" vols.installed)}" > /dev/null
}

case "$1" in
on)
    [ -s app.installed ] && [ -s vols.installed ] || exit 1
    volume Audio/Video 0; volume Ringtone 0
    echo 4 > $T/park; touch $T/noinput $T/nounity; echo "50 0" > $T/batt     # half full, no cable: it may sleep
    swap app.test $R/start.sh; tested; exit;;
off)
    pid=$(sed 's/\..*//' $T/run.token 2>/dev/null)
    [ -n "$pid" ] && kill -0 $pid 2>/dev/null && { unlock; ./gs home; }; ended
    swap app.installed $N/qemu-native.sh
    volume Audio/Video; volume Ringtone; ./gs lock; exit 0;;
base)
    # The first touch only lights the screen, which has gone dim. "Done" on the
    # language page; then Music, where the OS says once how to go back, over
    # whatever is open, and hears nothing else until "Dismiss".
    ./run.sh BASE=factory KEEP=base UP=8 -- fps win:900 tap:200,8,80 wait:25000 tap:200,8,80 wait:1500 \
        tap:200,50,80 wait:5000 pt:300,430,80 wait:2000 tap:60,65,80 wait:2500 tap:120,244,80 wait:1000 \
        swipe:30,250,220,250,200 wait:1500 pt:300,430,80 wait:2000 \
        win:1300 lab:ready swipe:200,300,40,300,200 lab:ready swipe:40,300,200,300,200 > base.log || { cat base.log; exit 1; }
    for c in $(sed -n 's/^ready .*new *\([0-9]*\) in.*/\1/p' base.log) 0; do
        [ $c -ge 5 ] && n=$((${n:-0} + 1))
    done
    [ "$n" = 2 ] || { echo "the home page does not follow a finger:"; cat base.log; exit 1; }
    # The library can be a new one since then.  Every run would begin with it,
    # and the nano hears nothing meanwhile.
    id=$(sed -n '1s/.* //p' $R/media/manifest)
    for i in 1 2; do
        grep -q "$id" base/slot0/media.bin && exit 0
        ./run.sh KEEP=base UP=8 -- fps win:900 tap:200,8,80 wait:15000 > base.log || { cat base.log; exit 1; }
        id=$(sed -n '1s/.* //p' $R/media/manifest)
    done
    grep -q "$id" base/slot0/media.bin || { echo "the state does not have the library"; exit 1; }
    exit 0;;
esac

tested; base=base; keep=; vars=
while [ $# -gt 0 ] && [ "$1" != -- ]; do
    case "$1" in
    BASE=*) base=${1#BASE=};;
    KEEP=*) keep=${1#KEEP=};;
    UP=*) UP=${1#UP=};;
    *) vars="$vars $1";;
    esac
    shift
done
shift; env_for_qemu $vars
rm -rf $T/st; [ $base = factory ] || cp -R $base $T/st || exit 1
chown -R mobile $T; ./settle; open
"./$@"
./gs home; ended; echo "$e$wrong"
[ -z "$keep" ] || { rm -rf $keep; cp -R $T/st $keep && [ -s $keep/slot0/devices.vmstate ]; } || exit 1
rm -rf $T/st
[ -z "$wrong" ]
