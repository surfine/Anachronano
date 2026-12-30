#!/bin/sh
# SPDX-License-Identifier: MIT
# round.sh A|B|C|D|E|F [NAME=VALUE ..]: one part of the round, step by step (fps.c)
#   A lists without music  B the same with a song playing
#   C the other apps, Clock  D Settings  E taps on songs
#   F the world clock, three dials that turn
x=$1; shift; cd "$(dirname "$0")"
home=pt:300,430,80 back=swipe:30,250,220,250,200
left=swipe:200,300,40,300,200 right=swipe:40,300,200,300,200
up=swipe:120,380,120,120,150 down=swipe:120,120,120,380,150
go() { GAPS=0 exec ./run.sh $vars -- fps win:900 tap:200,8,80 "$@"; }
vars="$*"
case $x in
A) go win:1300 lab:left $left lab:right $right lab:left $left lab:right $right \
    win:2500 lab:music tap:60,65,80 win:1500 lab:songs tap:100,290,80 \
    win:2500 lab:songs-flick $up lab:songs-flick $up lab:songs-flick $down \
    win:1500 lab:back $back lab:albums tap:100,230,80 \
    win:2500 lab:albums-flick $up lab:albums-flick $up lab:albums-flick $down \
    win:1500 lab:album tap:100,200,80 lab:back $back win:2500 lab:home $home;;
B) go win:1800 lab:music tap:60,65,80 lab:songs tap:100,290,80 \
    win:3000 lab:song-start tap:100,200,80 lab:controls tap:120,200,80 \
    win:1500 lab:back $back win:2500 lab:songs-flick $up lab:songs-flick $down \
    win:1500 lab:back $back lab:albums tap:100,230,80 \
    win:2500 lab:albums-flick $up lab:albums-flick $up lab:home $home \
    win:1300 lab:left $left lab:right $right lab:left $left \
    win:4000 lab:clock tap:60,65,80 win:2000 lab:home $home \
    lab:settings tap:175,65,80 lab:settings-flick swipe:120,350,120,100,200;;
C) go win:1300 lab:videos tap:175,65,80 lab:home $home lab:fitness tap:60,190,80 lab:home $home \
    lab:podcasts tap:175,190,80 lab:home $home lab:photos tap:60,330,80 lab:home $home \
    lab:radio tap:175,330,80 lab:radio-still idle:1200 lab:home $home lab:left $left \
    win:1800 lab:clock tap:60,65,80 lab:clock-still idle:1300 \
    win:1300 lab:clock-left swipe:200,250,40,250,200 lab:clock-left swipe:200,250,40,250,200 \
    lab:clock-right swipe:40,250,200,250,200 lab:home $home;;
D) go win:1500 lab:left $left win:4000 lab:settings-first tap:175,65,80 \
    win:1500 lab:flick swipe:120,350,120,100,200 lab:flick swipe:120,100,120,350,200 \
    lab:general tap:100,128,80 lab:general-flick swipe:120,350,120,100,200 lab:back $back \
    lab:flick swipe:120,350,120,100,200 lab:third tap:100,200,80 lab:back $back lab:home $home \
    lab:settings tap:175,65,80 lab:home $home;;
E) go win:1800 lab:music tap:60,65,80 lab:songs tap:100,290,80 win:3500 lab:song-start tap:100,200,80 \
    win:3000 lab:still idle:3000 win:1500 lab:back $back win:3500 lab:song-start tap:100,260,80 \
    win:1500 lab:back $back win:3500 lab:song-start tap:100,320,80 \
    win:3000 lab:controls tap:120,200,80 lab:still idle:3000 win:1500 lab:back $back lab:songs-flick $up;;
F) next="tap:216,406,80 wait:900"
    go $left wait:1000 tap:60,65,80 wait:3000 tap:120,200,80 wait:1200 $next $next $next $next $next \
    wait:4500 lab:world idle:2900 lab:home $home win:1800 lab:world-open tap:60,65,80 \
    lab:world idle:2900 lab:home $home;;
*) echo "round.sh A|B|C|D|E|F"; exit 1;;
esac
