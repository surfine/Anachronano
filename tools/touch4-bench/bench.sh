#!/bin/bash
# SPDX-License-Identifier: MIT
# bench.sh COMMAND: frame rates and endurance of NanoOnTouch4, measured on the
# touch 4 itself
#
#   start            build the tools and a test build of the app; put them, and the
#                    files install-app.sh would install, into rt/; make a saved
#                    state to start from (about 4 minutes)
#   round TAG        every screen once, 6 minutes, then the table
#   soak MINUTES     everyday use in a loop; one line of vital signs a round
#   table TAG [TAG]  the table of a round, or of two side by side
#   stop             everything back as it was, rt/ deleted
#
# Of what is installed only the app's executable and its link to the start
# script are changed, and "stop" puts both back. The saved state, the music
# folder and iOS's library stay as they are: the test build has a state and a
# folder of its own (ios/testhooks.h). The volume is 0 meanwhile.
# Results: build/touch4-bench/. DEV: the script that runs a command on the
# touch 4, default build/touch4-cross/device.sh.
set -e
here=$(cd "$(dirname "$0")" && pwd); root=$(cd "$here/../.." && pwd)
X=$root/build/touch4-cross; O=$root/build/touch4-bench
DEV=${DEV:-$X/device.sh}; . "$root/tools/native-run/device-call.sh"
N=/var/mobile/nanoontouch4; R=$N/rt; A=/Applications/NanoOnTouch4.app
B=qemu-system-arm-nrun

die() { echo "$*" >&2; exit 1; }
dev() { call /dev/null "$1"; }
put() {                                 # FILE NAME: to rt/NAME, compared
    call "$1" "cat > $R/$2 && chmod 755 $R/$2" && call "$1" "cmp -s - $R/$2" ||
        die "$2 did not arrive"
}
tool() {                                # SOURCE FRAMEWORK..: a tool for iOS 5
    local s=$1 o; o=$O/bin/$(basename "${s%.*}"); shift
    clang -target armv7-apple-ios5.1 -isysroot "$X/sdk" -mios-version-min=5.1 \
        -O2 -fno-objc-arc -w -idirafter "$(xcrun --show-sdk-path)/usr/include" \
        "$s" -o "$o" $(printf -- '-framework %s ' "$@") \
        -Wl,-no_pie -Wl,-flat_namespace -Wl,-undefined,dynamic_lookup
    codesign -f -s - "$o" 2>/dev/null
    put "$o" "$(basename "$o")"
}

case "$1" in
start)
    rc=0; dev "[ -e $R ]" || rc=$?
    case $rc in
    0) die "$R is there already: bench.sh stop";;
    1) ;;
    *) die "the touch 4 does not answer";;
    esac
    dev "test -s $N/pixo-native/factory/slot0/devices.vmstate && test -s $N/pixo-coldboot/nand.factory.n7pg" ||
        die "no factory snapshot"
    dev "[ -x $N/sblaunch ] && ls -la $A/qemu-system-arm | grep -q qemu-native.sh" ||
        die "NanoOnTouch4 is not installed in native mode"
    dev "! killall -0 $B 2>/dev/null" || die "press Home in NanoOnTouch4 first"
    mkdir -p "$O/bin"
    NANO_TEST=1 APP=$O/app/NanoOnTouch4.app "$root/ios/build.sh" > "$O/app.log" 2>&1 ||
        die "the app was not built, see $O/app.log"
    dev "mkdir -p $R/new $R/ap $R/media && cp $A/NanoOnTouch4 $R/app.installed &&
         cp -R $N/media/art-1 $N/media/gen-* $N/media/manifest $N/media/state $R/media/ 2>/dev/null; true"
    tool "$here/fps.c" CoreFoundation CoreGraphics
    tool "$here/gs.c" CoreFoundation CoreGraphics
    tool "$here/vit.c" CoreFoundation
    tool "$here/settle.c" CoreFoundation
    tool "$here/vols.m" Foundation
    put "$X/$B" new/$B
    put "$X/mbxgpu" new/mbxgpu
    put "$X/mediadec" new/mediadec
    put "$X/videodec" new/videodec
    put "$root/build/medialib/pixosync" new/pixosync
    put "$root/tools/native-run/data/nrun-sites.txt" new/nrun-sites.txt
    put "$root/tools/native-run/data/nrun-hints.bin" new/nrun-hints.bin
    put "$O/app/NanoOnTouch4.app/NanoOnTouch4" app.test
    for f in common.sh run.sh round.sh soak.sh; do put "$here/device/$f" $f; done
    # the start script that gets installed, on the files in rt/
    sed -e 's|^N=.*|&; R=$N/rt; T=$R/ap; . "$T/env"|' \
        -e 's|\$D/\(st\)\([/" ,]\)|$T/\1\2|g' \
        -e 's|\$D/\(run\.token\)|$T/\1|g' \
        -e 's|\$D/\(nrun\.stats\)|$T/\1|; s|\$D/\(nrun\.crumb\)|$T/\1|' \
        -e 's|\$D/\(n6\.stats\)|$T/\1|; s|\$D/\(n6\.crumb\)|$T/\1|' \
        -e 's|\$D/\(fonts\.keep\)|$T/\1|; s|\$D/\(crash\.log\)|$T/\1|' \
        -e 's|\$D/\(nrun-[a-z.]*\)|$R/new/\1|g; s|\$D/\(n6-[a-z.]*\)|$R/new/\1|g; s|\$D/\(pixosync\)|$R/new/\1|g; s|\$D/\(mbxgpu\)|$R/new/\1|g' \
        -e 's|\$N/media|$R/media|g; s|\$D/apps|$R/apps|g; s|"\$D/\$B"|"$R/new/$B"|g' \
        -e 's|\$D/nand.factory.idx|$T/nand.factory.idx|g; s|/nano7.link7|/nano7.rtlink7|g' \
        -e 's|2> /dev/null$|2> "${QLOG:-/dev/null}"|' \
        "$root/tools/touch4-coldboot/qemu-native.sh" > "$O/start.sh"
    ! grep -n '\$D/' "$O/start.sh" | grep -v 'factory' || die "start.sh: still on installed files"
    put "$O/start.sh" start.sh
    dev "cd $R && cp $N/pixo-native/nand.factory.idx ap/ && chown -R mobile ap media && su mobile -c ./vols > vols.installed && ./run.sh on &&
         ./run.sh base" || die "no state to start from"
    ;;
round)
    [ -n "$2" ] || die "round TAG"
    mkdir -p "$O"
    for k in A B C D E F; do
        dev "cd $R && ./round.sh $k" > "$O/$2-$k.txt" 2>&1 || die "$k failed, see $O/$2-$k.txt"
    done
    python3 "$here/table.py" "$O" "$2"
    ;;
soak)
    [ -n "$2" ] || die "soak MINUTES"
    mkdir -p "$O"
    dev "cd $R && ./soak.sh $2" 2>&1 | tee "$O/soak-$(date +%m%d-%H%M).txt"
    [ "${PIPESTATUS[0]}" = 0 ] || die "something went wrong, see the marks above"
    ;;
table)
    shift; python3 "$here/table.py" "$O" "$@"
    ;;
stop)
    dev "cd $R && { ! ls -la $A/qemu-system-arm | grep -q rt/start.sh || ./run.sh off; } &&
         ls -la $A/qemu-system-arm | grep -q qemu-native.sh && cmp app.installed $A/NanoOnTouch4" ||
        die "NOT put back: see $R on the touch 4 (run.sh off)"
    dev "rm -rf $R"
    echo "the installed app and its start script are back, rt/ is gone"
    ;;
*)
    sed -n '2,/^set -e/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 1
    ;;
esac
