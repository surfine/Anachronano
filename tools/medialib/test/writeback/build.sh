#!/bin/bash
# SPDX-License-Identifier: MIT
# the programs for cases.py, into build/medialib/writeback/
set -e
H="$(cd "$(dirname "$0")" && pwd)"; R="$(cd "$H/../../../.." && pwd)"
O="$R/build/medialib/writeback"; M="$R/src/coldboot-machine-20261201"
mkdir -p "$O/ios"
cp "$R"/ios/{lists,memos,stats}.[hm] "$R"/ios/{unity,watch,testhooks}.h "$O/ios/"
sed -i '' 's|"/var/mobile/nanoontouch4/media/"|"out/"|' "$O/ios/stats.h"
F="-g -fno-objc-arc -fsanitize=address,undefined -Wno-everything -I$H/inc -I$O/ios -I$R/src"
clang $F -DLISTS -c -o "$O/lists.o" "$H/ios.m"
clang $F -DSTATS -c -o "$O/stats.o" "$H/ios.m"
clang $F -Wl,-export_dynamic -o "$O/ios.run" "$H/ios.m" "$O/lists.o" "$O/stats.o" \
    -framework Foundation -lsqlite3
clang $F -DMEMOS -framework AudioToolbox -o "$O/memos.run" "$H/ios.m" -framework Foundation -lsqlite3
clang -g -O1 -fsanitize=address,undefined -Wall -I"$H/inc" -I"$M" \
    $(pkg-config --cflags glib-2.0) -o "$O/nano.run" "$H/nano.c" \
    "$M/nano7_diskfs.c" "$M/nano7_lists.c" $(pkg-config --libs glib-2.0)
"$R/tools/medialib/build.sh" mac
