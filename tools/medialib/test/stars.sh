#!/bin/bash
# SPDX-License-Identifier: MIT
# stars.sh MEDIA_DIR -- when does another library come out of pixosync-mac?
# After a change of stars in iOS: yes.  After a change of counts, and for stars
# that came from the nano (OUT/rated): no.  MEDIA_DIR is a made-up library
# (fakeios.py); this works on a copy.
set -e
P="$(cd "$(dirname "$0")/../../.." && pwd)/build/medialib/pixosync-mac"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
cp -R "$1" "$T/m"; O="$T/out"; mkdir "$O"; D="$T/m/iTunes_Control/iTunes/MediaLibrary.sqlitedb"; bad=0
q() { sqlite3 "$D" "$1"; }
gen() { awk 'NR==1{print $2}' "$O/manifest"; }
# WHAT kept|NEW [STARS the nano gets]
check() {
    sleep 1.1; a=$(gen); "$P" -m "$T/m" -o "$O" > "$T/log" 2>&1 || { cat "$T/log"; exit 1; }
    b=$(gen); r=kept; [ "$a" = "$b" ] || r=NEW
    s=$(sqlite3 "$O/gen-$b/Dynamic.itdb" "select user_rating from item_stats where item_pid=$X")
    if [ $r = "$2" ] && [ "${3:-$s}" = "$s" ]; then echo "ok    $1"; else echo "WRONG $1: $r, stars $s"; bad=1; fi
}
"$P" -m "$T/m" -o "$O" > /dev/null 2>&1
X=$(q "select min(item_pid) from item_stats where item_pid>0"); S="where item_pid=$X"
q "update item_stats set user_rating=40 $S";  sleep 1.1; "$P" -m "$T/m" -o "$O" > /dev/null 2>&1
q "update item_stats set play_count_user=play_count_user+1 $S"; check "a play" kept 40
q "update item_stats set user_rating=20 $S"; printf '%016x 20\n' "$X" > "$O/rated"; check "stars from the nano" kept
q "update item_stats set user_rating=100 $S"; check "stars in iOS" NEW 100
q "update item_stats set play_count_user=play_count_user+1 $S"; check "a play after that" kept 100
q "update item_stats set user_rating=0 $S"; check "stars taken away in iOS" NEW 0
q "update item_extra set title=title||'x' $S"; check "a title" NEW
rm "$O"/gen-*/base; q "update item_stats set play_count_user=play_count_user+1 $S"; check "a library from the version before" kept
exit $bad
