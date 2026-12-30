# SPDX-License-Identifier: MIT
# sourced by run.sh and soak.sh (iOS 5's sh; no ps, awk, head or tail there)
N=/var/mobile/nanoontouch4; R=$N/rt; T=$R/ap; A=/Applications/NanoOnTouch4.app
cd $R || exit 1

tested() {      # the app starts what is in rt/, not what is installed
    ls -la $A/qemu-system-arm | grep -q "rt/start.sh" ||
        { echo "the installed version is in place: run.sh on"; exit 1; }
}
# What went wrong is added to $wrong; the scripts report it and fail.
unlock() {      # "sys": to the lock screen, whatever app is under it
    # iOS may be at something else for some seconds: look again, then try again
    for try in 1 2 3; do
        for look in 1 2 3 4; do
            ./gs stat | grep -q "locked 0" && return
            [ $try$look = 11 ] && break
            sleep 1
        done
        ./gs home wait 800 sys drag 53 432 285 432 1000 wait 1500 > /dev/null
    done
    ./gs stat | grep -q "locked 0" || wrong="$wrong NOT-UNLOCKED"
}
open() {        # the app in front, and QEMU's pid
    unlock; $N/sblaunch me.aaron.nanoontouch4 > /dev/null; sleep ${UP:-4}
    pid=$(sed 's/\..*//' $T/run.token)
}
ended() {       # wait until QEMU has saved itself and is gone
    n=0; while [ -n "$pid" ] && kill -0 $pid 2>/dev/null && [ $n -lt 40 ]; do
        sleep 1; n=$((n + 1))
    done
    e="qemu ended after $n s"
    [ $n -lt 40 ] || { e="qemu did not end"; wrong="$wrong NOT-ENDED"; }
}
env_for_qemu() {    # NAME=VALUE ..: what start.sh reads
    : > $T/env
    for i in "$@"; do case "$i" in QLOG=*) echo "$i";; *) echo "export $i";; esac; done >> $T/env
}
