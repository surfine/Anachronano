#!/bin/bash
# install.sh [remove]: put the AirPods parts on the touch 4, or take them away.
# New files in /Library/MobileSubstrate/DynamicLibraries and airpodsctl in
# /var/mobile/nanoontouch4; nothing of iOS is changed.  Restarts BTServer
# (Bluetooth is away for a few seconds) and removes everything again if
# BTServer does not stay up with it.
set -e
here=$(cd "$(dirname "$0")" && pwd); R="$here/../.."; O="$R/build/airpods"
DEV=${DEV:-$R/build/touch4-cross/device.sh}; . "$R/tools/native-run/device-call.sh"
P=/Library/MobileSubstrate/DynamicLibraries; N=/var/mobile/nanoontouch4

if [ "$1" = remove ]; then
    call /dev/null "rm -f $P/TouchAirPods.* $P/TouchAirPodsSettings.* $N/airpodsctl; killall BTServer Preferences 2>/dev/null; true"
    exit
fi
# FILE DEVICE_PATH MODE.  A new file renamed over the old one: iOS kills a
# process that loads a library whose file was written over
put() {
    call "$1" "cat > $2.new"
    call "$1" "cmp -s - $2.new && chown root:wheel $2.new && chmod $3 $2.new && mv $2.new $2" ||
        { echo "$2: not written" >&2; exit 1; }
}
for f in TouchAirPods TouchAirPodsSettings; do
    put "$O/$f.dylib" "$P/$f.dylib" 755
    put "$O/$f.plist" "$P/$f.plist" 644
done
put "$O/airpodsctl" "$N/airpodsctl" 755
call /dev/null "C=/var/mobile/Library/Logs/CrashReporter
    n=\$(ls \$C | grep -c '^BTServer_'); killall Preferences BTServer 2>/dev/null; sleep 13
    if [ \$(ls \$C | grep -c '^BTServer_') != \$n ]; then
        rm -f $P/TouchAirPods.* $P/TouchAirPodsSettings.*; killall BTServer
        echo 'BTServer crashed with it: removed again'; exit 1
    fi
    $N/airpodsctl"
