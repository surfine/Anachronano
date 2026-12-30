#!/bin/bash
# SPDX-License-Identifier: MIT
# backup-app.sh [DIR]
# Copy the installed version from the touch 4 to the Mac, for restore-app.sh:
# everything install-app.sh replaces, and the saved state (an older QEMU cannot
# read all that a newer one saves). About 15 MB; nothing on the device changes.
# DIR: default build/touch4-backup-DATE-TIME. install-app.sh runs this first.
set -e
here=$(cd "$(dirname "$0")" && pwd); X="$here/../../build/touch4-cross"; DEV=${DEV:-$X/device.sh}; . "$here/device-call.sh"
b=${1:-$here/../../build/touch4-backup-$(date +%Y-%m-%d-%H%M%S)}; N=/var/mobile/nanoontouch4; B=qemu-system-arm-nrun
[ ! -e "$b" ] || { echo "$b: exists already" >&2; exit 1; }
rc=0; call /dev/null "[ -x $N/pixo-native/$B ]" || rc=$?
case $rc in                             # ssh's own failures are 255
0) ;;
1) echo "nothing installed yet: no backup"; exit 0;;
*) echo "the touch 4 does not answer: no backup" >&2; exit 1;;
esac
if ! call /dev/null "killall -0 $B 2>/dev/null && { echo '$B is running: press Home in NanoOnTouch4 and try again'; exit 1; }; true"; then
    exit 1
fi
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT; mkdir "$t/tar" "$t/files"
F="qemu-native.sh switch-mode.sh pixo-native/$B pixo-native/mbxgpu pixo-native/nrun-sites.txt pixo-native/nrun-hints.bin"
O="pixo-native/mediadec pixo-native/videodec pixo-native/pixosync pixo-native/st/slot0 pixo-native/apps"       # there or not
call /dev/null "cd $N && f='$F' && for o in $O; do [ ! -e \$o ] || f=\"\$f \$o\"; done && tar -czf - \$f" > "$t/tar/nanoontouch4.tar.gz"
call /dev/null "cd /Applications && tar -czf - NanoOnTouch4.app/NanoOnTouch4 NanoOnTouch4.app/Info.plist" > "$t/tar/NanoOnTouch4.app.tar.gz"
for f in "$t"/tar/*; do tar -xzf "$f" -C "$t/files"; done
for f in $F NanoOnTouch4.app/NanoOnTouch4 NanoOnTouch4.app/Info.plist; do
    [ -s "$t/files/$f" ] || { echo "$f did not arrive: no backup" >&2; exit 1; }
done
(cd "$t/files" && find . -type f | sed 's|^\./||' | sort | tr '\n' '\0' | xargs -0 shasum -a 256) > "$t/tar/SHA256SUMS"
mkdir -p "$(dirname "$b")"; mv "$t/tar" "$b"
echo "backup: $(cd "$b" && pwd) ($(grep -c . "$b/SHA256SUMS") files)"
