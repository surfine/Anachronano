#!/bin/bash
# SPDX-License-Identifier: MIT
# restore-app.sh BACKUP_DIR
# Put an earlier version back on the touch 4: the native-run QEMU with its
# helpers, site list, hints and scripts, the app's executable, and the saved
# state of that time (an older QEMU cannot read a state that a newer one saved,
# and would show an error instead of starting).
# BACKUP_DIR (from backup-app.sh) has nanoontouch4.tar.gz (from /var/mobile/nanoontouch4),
# NanoOnTouch4.app.tar.gz (from /Applications) and SHA256SUMS of the files in
# them. Everything is checked before the device is touched, and again there.
set -e
here=$(cd "$(dirname "$0")" && pwd); X="$here/../../build/touch4-cross"; DEV=${DEV:-$X/device.sh}; . "$here/device-call.sh"
[ -r "$1/SHA256SUMS" ] || { echo "usage: $0 BACKUP_DIR" >&2; exit 2; }
b=$(cd "$1" && pwd); N=/var/mobile/nanoontouch4; A=/Applications/NanoOnTouch4.app
t=$(mktemp -d); trap 'rm -rf "$t" "$t.txt"' EXIT
for f in nanoontouch4 NanoOnTouch4.app; do tar -xzf "$b/$f.tar.gz" -C "$t"; done
(cd "$t" && shasum -a 256 -c "$b/SHA256SUMS") > "$t.txt" || { grep -v ': OK$' "$t.txt"; echo "the backup is damaged; nothing changed" >&2; exit 1; }
cd "$X"                                     # device.sh keeps its host key file in the current directory
dev() { call /dev/null "$1" 2>&1; }
put() {                                     # FILE DEVICE_PATH MODE
    call "$1" "cat > $2.new"
    call "$1" "cmp -s - $2.new && chmod $3 $2.new && mv -f $2.new $2" || { echo "$2: not written" >&2; exit 1; }
    echo "restored $2"
}
B=qemu-system-arm-nrun
if ! dev "killall -0 $B 2>/dev/null && { echo '$B is running: press Home in NanoOnTouch4 and try again'; exit 1; }; killall NanoOnTouch4 2>/dev/null; sleep 1; killall -9 NanoOnTouch4 2>/dev/null; true"; then
    exit 1
fi
# The saved state first: the newer QEMU reads it too, so an interruption leaves
# something that starts. The directory is exchanged as a whole, and the one it
# replaces is kept, also when this runs twice.
S=$N/pixo-native
dev "rm -rf $S/st.restore && mkdir $S/st.restore"
if [ -d "$t/pixo-native/st/slot0" ]; then
    dev "mkdir $S/st.restore/slot0"
    for f in "$t"/pixo-native/st/slot0/*; do put "$f" "$S/st.restore/slot0/${f##*/}" 644; done
fi
dev "set -e; cd $S
chown -R mobile:mobile st.restore
n=st.replaced; i=1; while [ -e \$n ]; do n=st.replaced.\$i; i=\$((i+1)); done
[ ! -d st ] || { mv st \$n; echo \"the saved state that was there is now $S/\$n\"; }
mv st.restore st"
for f in $B mbxgpu; do put "$t/pixo-native/$f" "$S/$f" 755; done
# older backups have none
for f in mediadec videodec pixosync; do
    [ ! -e "$t/pixo-native/$f" ] || put "$t/pixo-native/$f" "$S/$f" 755
done
for f in nrun-sites.txt nrun-hints.bin; do put "$t/pixo-native/$f" "$S/$f" 644; done
if [ -d "$t/pixo-native/apps" ]; then
    COPYFILE_DISABLE=1 tar -czf "$t/apps.tar.gz" -C "$t/pixo-native/apps" .
    dev "rm -rf $S/apps.restore $S/apps.old && mkdir -p $S/apps.restore"
    call "$t/apps.tar.gz" "tar -xzf - -C $S/apps.restore"
    dev "set -e; chown -R mobile:mobile $S/apps.restore
         [ ! -e $S/apps ] || mv $S/apps $S/apps.old
         mv $S/apps.restore $S/apps
         rm -rf $S/apps.old"
    echo "restored $S/apps"
else
    dev "rm -rf $S/apps"
    echo "removed $S/apps (not in backup)"
fi
for f in qemu-native.sh switch-mode.sh; do put "$t/$f" "$N/$f" 755; done
put "$t/NanoOnTouch4.app/NanoOnTouch4" "$A/NanoOnTouch4" 755
[ ! -e "$t/NanoOnTouch4.app/Info.plist" ] || put "$t/NanoOnTouch4.app/Info.plist" "$A/Info.plist" 644
dev "$N/switch-mode.sh native"
