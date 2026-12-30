#!/bin/sh
# SPDX-License-Identifier: MIT
# NanoOnTouch4.app runs this in place of QEMU (native mode): the same power-on
# boot as cold-boot mode, with the RetailOS image running directly on the
# touch 4's CPU (tools/native-run).  Installed by tools/native-run/install-app.sh.
N=/var/mobile/nanoontouch4; P=$N/pixo-coldboot; D=$N/pixo-native
B=qemu-system-arm-nrun
cd "$D" || exit 1
# The UIKit launcher probes the executable before starting a machine.
if [ "$#" -eq 1 ] && [ "$1" = -version ]; then
    exec "$D/$B" -version
fi
# The launcher passes -M nano6,...; environment alone may survive a switch.
is_nano6=0
for arg in "$@"; do
    case "$arg" in
        nano6,*) is_nano6=1; break ;;
    esac
done
if [ "$is_nano6" = 1 ]; then
    case "$NANO6_FIRMWARE" in
    */osos.dec|osos.dec)
        if [ -f "$D/n6-sites.txt" ] && [ -f "$D/n6-hints.bin" ]; then
            export NANO7_NRUN=1
            export NANO7_NRUN_SITES="$D/n6-sites.txt"
            export NANO7_NRUN_HINTS="$D/n6-hints.bin"
            export NANO7_NRUN_STATS="$D/n6.stats"
            export NANO7_NRUN_CRUMB="$D/n6.crumb"
        fi
        ;;
    esac
    export NANO7_MBXR_GPU_HELPER="$D/mbxgpu"
    export NANO7_TEMP=24
    # State and requests between the nano 6 and iOS (nano6_link.c, ios/link.m):
    # the volume and the brightness are in the nano 6's own chips.
    export NANO6_LINK=/nano6.link6
    TOK=$$.$RANDOM$RANDOM; echo "$TOK" > "$D/run.token"
    mine() { kill -0 $$ && [ "$(cat "$D/run.token")" = "$TOK" ]; }
    app=$PPID
    ( while kill -0 $app 2>/dev/null; do
          # Save the visible state before RetailOS dims or enters standby.
          sleep 1
          mine || exit 0
      done
      kill -TERM $$; sleep 30; mine && kill -9 $$ ) < /dev/null > /dev/null 2>&1 &
    exec "$D/$B" -L /Applications/NanoOnTouch4.app/pc-bios "$@" 2> /dev/null
fi
unset NANO6_FIRMWARE
# Resume, like a VM (2026-12-04): when the factory state exists (made once by
# a cold boot, see tools/native-run/run-nrun.sh "factory"), every launch loads
# the last saved state over the factory NAND, opened read-only; the session's
# NAND writes stay in memory and go into the save.  audio-out: the PCM goes
# into a shared ring the app plays (nano7_audioring.h).  rtc=host: the nano keeps
# the touch 4's time (re-synced after each load, nano7_pmu.c).  QEMU saves on SIGTERM (the
# app sends it when it goes to the background).  Delete $D/st/slot0 to start
# again from the factory state.
if [ -f "$D/factory/slot0/devices.vmstate" ] && [ -f "$P/nand.factory.n7pg" ]; then
    [ -d "$D/st" ] || mkdir "$D/st"
    # slot0.old without slot0: a save stopped during its last step, and QEMU
    # finishes it.  The factory copy gets its name only when it is complete.
    if [ ! -f "$D/st/slot0/devices.vmstate" ] && [ ! -d "$D/st/slot0.old" ]; then
        # slot0.bad: QEMU could not load it, and QEMU keeps only one.  It gets
        # another name here, or a factory copy that does not load either would
        # take its place.
        if cmp -s "$D/factory/slot0/devices.vmstate" "$D/st/slot0.bad/devices.vmstate"; then
            rm -rf "$D/st/slot0.bad"
        elif [ -d "$D/st/slot0.bad" ]; then
            rm -rf "$D/st/unreadable"; mv "$D/st/slot0.bad" "$D/st/unreadable"
        fi
        rm -rf "$D/st/slot0" "$D/st/slot0.tmp"
        cp -R "$D/factory/slot0" "$D/st/slot0.tmp" && mv "$D/st/slot0.tmp" "$D/st/slot0" || exit 1
    fi
    export NANO7_NAND_OVERLAY=1 NANO7_LOAD_STATE=1 NANO7_SAVE_ON_EXIT=1 NANO7_STATE_GZ=1
    first=1
    for a in "$@"; do
        [ $first = 1 ] && { set --; first=0; }
        case "$a" in
        nano7,*nand-store=*)
            pre=${a%%nand-store=*}; after=${a#*nand-store=}
            case "$after" in *,*) rest=",${after#*,}" ;; *) rest= ;; esac
            a="${pre}nand-store=$P/nand.factory.n7pg$rest,state-dir=$D/st,rtc=host,audio-out=shm:/nano7.audio" ;;
        esac
        set -- "$@" "$a"
    done
else
    # No factory state: boot from the clean NAND, in place (no second copy:
    # the device has little free space).
    cp "$P/nand.n7pg.clean" "$P/nand.n7pg" || exit 1
fi
export NANO7_SKIP_BOOT_STATE=1 NANO7_V7_MMUOFF_UNALIGNED=1 NANO7_OS_ALIGN_OFF=1 NANO7_PPN_GEOM=real
export NANO7_AES_GID_TABLE="$P/gid.tab" NANO7_NANDC_FILE="$P/N31.bootloader.rb3"
export NANO7_NRUN=1 NANO7_NRUN_SITES="$D/nrun-sites.txt" NANO7_NRUN_HINTS="$D/nrun-hints.bin"
export NANO7_NRUN_STATS="$D/nrun.stats" NANO7_NRUN_CRUMB="$D/nrun.crumb"
export NANO7_NAND_CACHE=1
# The page index of the (never written) factory NAND, made on the first start:
# without it every start reads all 14,700 page headers, 15 s.
export NANO7_NAND_INDEX="$D/nand.factory.idx"
# Let RetailOS sleep normally. The app's Sleep/Wake button sends 'p'
# to the PMU. Synthetic status-bar taps can activate controls in apps.
export NANO7_KEEPAWAKE=0
# State and requests between the nano and iOS (nano7_link.h, ios/link.m).
export NANO7_LINK=/nano7.link7
# What iOS's microphone hears, for the nano's voice recorder (ios/mic.m).
export NANO7_MIC=shm:/nano7.mic
# The music iOS has (tools/medialib): made into a library for the nano now and
# whenever it changes while this runs; the nano loads it when no song plays.
export NANO7_MEDIA="$N/media"
# External NanoApps (/Apps and /Library/resident.hbapp); absent = use NAND as-is.
export NANO7_APPS="${NANO7_APPS:-$D/apps}"
if [ -x "$D/pixosync" ]; then
    # the same program makes the pictures of the Photos app when the nano asks
    export NANO7_PHOTO_HELPER="$D/pixosync"
    "$D/pixosync" -o "$N/media" -p $$ < /dev/null > /dev/null 2>&1 &
fi
# Blocks of the fonts the nano has needed, read in one go at the next start.
export NANO7_KEEP="$D/fonts.keep"
# If RetailOS ever restarts by itself: what its own crash record says (code
# addresses, 64 KB at most).
export NANO7_CRASH_LOG="$D/crash.log"
export NANO7_TEMP=24    # pin the thermal model: the slow host would heat it into "Low Battery"
# Leave no QEMU behind when the app that started it is gone (a crash, or iOS
# took its memory): save and stop.  With the app there is no time limit, music
# may play for hours in the background.  $$ is QEMU's pid after the exec below,
# $PPID the app.  The watchdog leaves within a minute of its QEMU: two
# processes per launch would stay, and iOS 5 allows 148 in all.
# The token keeps it away from a later launch that got the same pid.
TOK=$$.$RANDOM$RANDOM; echo "$TOK" > "$D/run.token"
mine() { kill -0 $$ && [ "$(cat "$D/run.token")" = "$TOK" ]; }
app=$PPID
( while kill -0 $app 2>/dev/null; do
      sleep 30
      mine || exit 0
  done
  kill -TERM $$; sleep 30; mine && kill -9 $$ ) < /dev/null > /dev/null 2>&1 &
# The machine model logs a lot; a long session would fill the disk.
exec "$D/$B" -L /Applications/NanoOnTouch4.app/pc-bios "$@" 2> /dev/null
