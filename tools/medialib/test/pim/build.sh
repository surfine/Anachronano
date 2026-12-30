#!/bin/bash
# SPDX-License-Identifier: MIT
# the programs for cases.py, into build/medialib/pim/
set -e
H="$(cd "$(dirname "$0")" && pwd)"; R="$(cd "$H/../../../.." && pwd)"
O="$R/build/medialib/pim"; M="$R/src/coldboot-machine-20261201"
mkdir -p "$O"
clang -g -fno-objc-arc -fsanitize=address,undefined -Wall \
    -Wno-deprecated-declarations -I"$R/ios" -Dtime=bench_time -c \
    -o "$O/pim.o" "$R/ios/pim.m"
clang -g -fno-objc-arc -fsanitize=address,undefined -Wall \
    -Wno-deprecated-declarations -I"$R/ios" -o "$O/ios.run" "$H/ios.m" \
    "$O/pim.o" "$R/ios/pimtext.m" "$R/ios/notehtml.m" -framework Foundation
clang -g -O2 -fno-objc-arc -fsanitize=address,undefined -Wall \
    -Wno-deprecated-declarations -I"$R/ios" -o "$O/text.run" "$H/text.m" \
    "$R/ios/pimtext.m" -framework Foundation
clang -g -O1 -fsanitize=address,undefined -Wall -I"$H/inc" -I"$M" \
    $(pkg-config --cflags glib-2.0) -o "$O/nano.run" "$H/nano.c" \
    "$M/nano7_share.c" $(pkg-config --libs glib-2.0)
