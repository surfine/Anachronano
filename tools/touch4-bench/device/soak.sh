#!/bin/sh
# SPDX-License-Identifier: MIT
# soak.sh MINUTES [NAME=VALUE ..]: use the app as somebody would, over and over:
# songs, lists, photos, Clock, radio, Settings, shaking, iOS and back, the lock
# screen, the screen going off by itself, the power button. After each round one
# line of vital signs (vit), with
#   DEAD          the home page did not follow a finger
#   QEMU GONE     it ended by itself
#   CRASH-LOG     RetailOS restarted (nano7_regfile.c)
#   NOT-UNLOCKED  the rounds after this one ran below the lock screen
#   NOT-ENDED     Home did not end QEMU within 40 s
# "touch rt/stop" ends it after the round. Do not send files to the touch 4
# meanwhile: sshd takes a third of its processor. The steps: rt/soak.log
. "$(dirname "$0")/common.sh"
tested; min=$1; shift; UP=5
rm -rf $T/st $T/crash.log $T/accel soak.log stop
env_for_qemu "$@"; cp -R base $T/st; chown -R mobile $T
H="pt:300,430,80" L="swipe:200,300,40,300,200" G="swipe:40,300,200,300,200"
B="swipe:30,250,220,250,200" X="swipe:200,250,30,250,150"
U="swipe:120,380,120,120,150" D="swipe:120,120,120,380,150"
go() {  # from the home page and back to it; then: does it follow a finger?
    GAPS=0 ./fps win:900 tap:200,8,80 $H wait:600 $H wait:700 "$@" win:1500 $H wait:700 \
        win:1300 lab:alive1 $L lab:alive2 $G > step.log 2>&1; cat step.log >> soak.log
}
open; end=$(($(date +%s) + min * 60)); r=0; bad=0
while [ $(date +%s) -lt $end ] && [ ! -e stop ]; do
    e= wrong=; case $((r / 13 % 4)) in 0) row=100,200;; 1) row=100,260;; 2) row=100,320;; 3) row=100,140;; esac
    case $((r % 13)) in
    0) what=songs
        go win:1800 tap:60,65,80 tap:100,290,80 win:2500 $U $U win:3500 tap:$row,80 \
            win:3000 tap:120,360,80 tap:120,360,80 win:1500 $B;;
    1) what=albums
        go win:1800 tap:60,65,80 tap:100,230,80 win:2500 $U $U win:1500 tap:100,200,80 \
            win:3500 tap:100,200,80 win:3000 tap:200,360,80 tap:200,360,80 win:1500 $B;;
    2) what=photos; echo "0 0 0 0 0 -1 0" > $T/accel; sleep 3      # upright
        go win:2000 tap:60,330,80 tap:100,50,80 $U $D tap:40,60,80 win:1500 $X $X $X $X tap:120,216,80
        rm -f $T/accel;;
    3) what=clock
        go win:1300 $L win:1800 tap:60,65,80 win:1300 $X $X $B $H wait:600 $L win:4000 tap:175,65,80 \
            win:1500 swipe:120,350,120,100,200 swipe:120,100,120,350,200 tap:100,128,80 $B;;
    4) what=others
        go win:1500 tap:175,65,80 $H tap:60,190,80 $H tap:175,190,80 $H win:3000 tap:175,330,80 $H;;
    5) what=ios; ./gs home; ended; sleep 3; open; go win:1500;;
    6) what=shake; echo "5 2 2 0" > $T/accel; sleep 2; rm -f $T/accel; sleep 3
        echo "0 0 0 0 1 0 -.1" > $T/accel                           # on its side
        go win:2000 tap:60,330,80 tap:100,50,80 tap:40,60,80 wait:2500 \
            win:1500 swipe:200,120,200,340,150 swipe:200,120,200,340,150
        rm -f $T/accel;;
    7) what=lock; go win:1800 tap:60,65,80 tap:100,290,80 win:3500 tap:$row,80
        ./gs lock; sleep 20; open; go win:1500;;
    8) what=dark; sleep 65; go win:1500;;
    9) what=power; go win:1500 pt:300,60,80 wait:3000 pt:300,60,80 wait:500;;
    10) what=radio; stop=tap:120,392,80
        go win:1500 tap:175,330,80 wait:1500 $stop wait:500 $stop wait:1000 tap:200,392,80 wait:1000 \
            swipe:180,330,60,330,300 wait:600 $H wait:1500 tap:175,330,80 $stop wait:500 $stop wait:1000 $H;;
    11) what=setclock                       # the pictures of both must fit
        go win:1500 $L win:2500 tap:60,65,80 $X $H tap:175,65,80 $H tap:60,65,80 $H tap:175,65,80 $H tap:60,65,80 $H;;
    12) what=world                          # clock face 6 of 6 and back
        n="tap:216,406,80 wait:900" p="tap:22,406,80 wait:900"
        go $L wait:1000 tap:60,65,80 wait:3000 tap:120,200,80 wait:1200 $n $n $n $n $n wait:5000 $H \
            wait:900 tap:60,65,80 wait:3000 tap:120,200,80 wait:1200 $p $p $p $p $p;;
    esac
    s=$wrong; kill -0 $pid 2>/dev/null || s="$s QEMU GONE"
    for l in alive1 alive2; do
        c=$(sed -n "s/^$l .*new *\([0-9]*\) in.*/\1/p" step.log)
        [ -n "$c" ] && [ "$c" -ge 5 ] || s="$s DEAD($l:$c)"
    done
    [ -s $T/crash.log ] && s="$s CRASH-LOG"
    echo "$r $what$s $e $(./vit)"
    [ -z "$s" ] || { bad=$((bad + 1)); [ $bad -lt 4 ] || break; }
    kill -0 $pid 2>/dev/null || open
    r=$((r + 1))
done
wrong=; ./gs home; ended; [ -z "$wrong" ] || bad=$((bad + 1))
echo "end: $e, $r rounds, $bad bad"
[ ! -s $T/crash.log ] || cat $T/crash.log
rm -rf $T/st step.log
[ $bad = 0 ]
