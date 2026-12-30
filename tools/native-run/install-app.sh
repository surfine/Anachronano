#!/bin/bash
# SPDX-License-Identifier: MIT
# install-app.sh [native|coldboot|snapshot]
# Put the native-run QEMU where NanoOnTouch4.app can start it and switch the
# app to it (default: native).  Device side: /var/mobile/nanoontouch4/pixo-native
# (binary, helpers mbxgpu, mediadec and videodec, site list, hints: about 13 MB), qemu-native.sh, switch-mode.sh.
# The app's executable and Info.plist too, if there is one in build/touch4-cross
# (NanoOnTouch4).
# Nothing else outside /var/mobile/nanoontouch4 changes except the app's
# qemu-system-arm link and args.txt, which switch-mode.sh already managed.
set -e
here=$(cd "$(dirname "$0")" && pwd); X="$here/../../build/touch4-cross"; C="$here/../touch4-coldboot"
N=/var/mobile/nanoontouch4; D=$N/pixo-native; B=qemu-system-arm-nrun
mode=${1:-native}; DEV=${DEV:-$X/device.sh}; . "$here/device-call.sh"

# Reject a bad mode before touching the device.  switch-mode.sh would reject it
# too, but only after the uploads below had already changed the device.
case "$mode" in
native|coldboot|snapshot) ;;
*)
    echo "usage: $0 [native|coldboot|snapshot]" >&2
    exit 2
    ;;
esac

# Run a command on the device; return the remote exit status.
dev() { call /dev/null "$1" 2>&1; }
# FILE DEVICE_PATH MODE: in place only when it arrived whole. A cut hints file
# would load, and give a saved state other code addresses than it has.
put() {
    if ! call "$1" "cmp -s - $2"; then
        echo "uploading ${2##*/} ..."
        call "$1" "cat > $2.new"
        call "$1" "cmp -s - $2.new && chmod $3 $2.new && mv $2.new $2" || { echo "$2: not written" >&2; exit 1; }
    fi
}

if [ "$mode" = native ]; then
    test -r "$X/$B"
    # Never under a running session: it saves itself when the app leaves the screen.
    if ! dev "killall -0 $B 2>/dev/null && { echo '$B is running: press Home in NanoOnTouch4 and try again'; exit 1; }; mkdir -p $D"; then
        exit 1
    fi
    # what is there now, to go back to (restore-app.sh); NOBACKUP=1: not again
    [ -n "$NOBACKUP" ] || DEV="$DEV" "$here/backup-app.sh"
    put "$X/$B" "$D/$B" 755
    # the MBX renderer's GPU helper, next to the emulator (nano7_mbxr.c)
    put "$X/mbxgpu" "$D/mbxgpu" 755
    # decodes AAC and Apple Lossless, also next to it (nano7_adec.h)
    put "$X/mediadec" "$D/mediadec" 755
    # decodes the pictures of videos with iOS's hardware (nano7_vdec.c)
    put "$X/videodec" "$D/videodec" 755
    # makes the nano's library out of the one iOS has (tools/medialib/build.sh)
    put "$here/../../build/medialib/pixosync" "$D/pixosync" 755
    # where it writes; the app runs as mobile and $N belongs to root
    dev "mkdir -p $N/media && chown mobile $N/media"
    put "$here/data/nrun-sites.txt" "$D/nrun-sites.txt" 644
    put "$here/data/nrun-hints.bin" "$D/nrun-hints.bin" 644
    if [ -r "$here/data/n6-sites.txt" ] && [ -r "$here/data/n6-hints.bin" ]; then
        put "$here/data/n6-sites.txt" "$D/n6-sites.txt" 644
        put "$here/data/n6-hints.bin" "$D/n6-hints.bin" 644
    fi
    APPS_SRC="${APPS_DIR:-$here/../../build/nanoapps-touch4}"
    if [ -d "$APPS_SRC/Apps" ] && [ -r "$APPS_SRC/Library/resident.hbapp" ]; then
        echo "uploading apps/ ..."
        t_apps=$(mktemp -d)
        (cd "$APPS_SRC" && COPYFILE_DISABLE=1 tar --no-xattrs -czf "$t_apps/apps.tar.gz" Apps Library)
        dev "rm -rf $D/apps.new $D/apps.old && mkdir -p $D/apps.new"
        call "$t_apps/apps.tar.gz" "tar -xzf - -C $D/apps.new"
        # Verify critical files arrived intact before atomic swap
        call "$APPS_SRC/Library/resident.hbapp" "cmp -s - $D/apps.new/Library/resident.hbapp" || {
            rm -rf "$t_apps"; dev "rm -rf $D/apps.new"; echo "$D/apps: resident mismatch" >&2; exit 1; }
        rm -rf "$t_apps"
        dev "set -e; chown -R mobile:mobile $D/apps.new
             [ ! -e $D/apps ] || mv $D/apps $D/apps.old
             mv $D/apps.new $D/apps
             rm -rf $D/apps.old"
    fi
    put "$C/qemu-native.sh" "$N/qemu-native.sh" 755
    put "$C/switch-mode.sh" "$N/switch-mode.sh" 755
    A=/Applications/NanoOnTouch4.app/NanoOnTouch4
    if [ -r "$X/NanoOnTouch4" ] && ! call "$X/NanoOnTouch4" "cmp -s - $A"; then
        put "$X/NanoOnTouch4" "$A" 755
        # its background mode (music goes on) is read from here, once
        if ! call "$here/../../ios/Info.plist" "cmp -s - ${A%/*}/Info.plist"; then
            put "$here/../../ios/Info.plist" "${A%/*}/Info.plist" 644
            dev "su mobile -c uicache; true"
        fi
        # one that waits in the background would go on with the old code
        dev "killall NanoOnTouch4 2>/dev/null; sleep 1; killall -9 NanoOnTouch4 2>/dev/null; true"
    fi
fi
dev "$N/switch-mode.sh $mode"
