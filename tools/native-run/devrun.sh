#!/bin/bash
# SPDX-License-Identifier: MIT
# devrun.sh [-t SECS] [-u USER] LOCAL_BINARY [args...]
# Sign LOCAL_BINARY ad hoc, upload it to the touch 4 and run it under a
# watchdog (background + kill -9 after SECS, default 20). Prints its output.
# Hard rule for this device: every new binary goes through this script first.
set -e
T=20; U=mobile
while [[ "$1" == -* ]]; do case "$1" in -t) T=$2; shift 2;; -u) U=$2; shift 2;; *) break;; esac; done
bin=$(cd "$(dirname "$1")" && pwd)/$(basename "$1"); shift
here=$(cd "$(dirname "$0")" && pwd); X="$here/../../build/touch4-cross"
D=/var/mobile/nanoontouch4/native-run; name=$(basename "$bin")
codesign -f -s - "$bin" >/dev/null 2>&1
cd "$X"
./device.sh "mkdir -p $D && cat > $D/$name.new && chmod 755 $D/$name.new && mv $D/$name.new $D/$name && chown -R mobile:mobile $D" < "$bin"
args=""; for a in "$@"; do args="$args '$a'"; done
run="cd $D && ./$name $args > $name.out 2>&1"
[ "$U" = root ] || run="su $U -c \"$run\""
./device.sh "cd $D; ( $run ) & i=0; while [ \$i -lt $T ]; do sleep 1; i=\$((i+1)); kill -0 \$! 2>/dev/null || break; done; if kill -0 \$! 2>/dev/null; then echo '[watchdog] still running after ${T}s: kill -9'; fi; killall -9 $name 2>/dev/null; cat $D/$name.out"
