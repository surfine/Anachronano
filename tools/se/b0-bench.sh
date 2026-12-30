#!/bin/bash
# SPDX-License-Identifier: MIT
# USB preflight (default), stage, collect or watch. Only this app's Documents.
set -euo pipefail
cd "$(dirname "$0")/../.."
W="$PWD/build/se"
mode=${1:-check}
case "$mode" in check|stage|collect|watch) ;; *) exit 2;; esac
clang -Wall -Wextra -Werror tools/se/b0-usb.c -o "$W/b0-usb" \
    $(pkg-config --cflags --libs libimobiledevice-1.0 libplist-2.0)
SE_USB_TARGET=
for device in $(idevice_id -l 2>/dev/null); do
    [[ $(ideviceinfo -u "$device" -k ProductType 2>/dev/null || true) == iPhone8,4 ]] || continue
    [[ -z $SE_USB_TARGET ]] || { echo "Multiple SE devices"; exit 1; }
    SE_USB_TARGET=$device
done
: "${SE_USB_TARGET:?SE not connected}"
export SE_USB_TARGET
info() { ideviceinfo -u "$SE_USB_TARGET" "$@" 2>/dev/null; }
[[ $(info -k ProductVersion) == 15.8.8 ]] || { echo "Unexpected OS"; exit 1; }
space=$(info -q com.apple.disk_usage -k TotalDataAvailable)
[[ $space =~ ^[0-9]+$ ]] || exit 1
echo "SE iOS 15.8.8 available_bytes=$space"
if [[ $mode != collect ]]; then
    cd build/touch4-cross
    total=$(find "$W/NanoOnSE.app" -type f -exec stat -f %z {} + | awk '{s+=$1}END{printf "%.0f",s}')
    for f in gid.tab N31.bootloader.rb3 nand.n7pg vrom_skip2.bin; do
        [[ -s $f && -f $f ]] || { echo "Missing boot data"; exit 1; }
        total=$((total+$(stat -f %z "$f")))
    done
    echo "app_and_inputs_bytes=$total"
    ((total < 400000000 && space >= 400000000)) || { echo "Storage check failed"; exit 1; }
else
    cd "$(mktemp -d "$W/results.XXXXXX")"
    echo "output=$PWD"
fi
installed() {
    ideviceinstaller -u "$SE_USB_TARGET" list --all -b me.aaron.nanoonse \
        -a CFBundleIdentifier 2>/dev/null | grep -F me.aaron.nanoonse >/dev/null
}
if [[ $mode == watch ]]; then
    echo "Waiting for NanoOnSE to launch"
    deadline=$((SECONDS+3600))
    while ! installed; do
        (( SECONDS < deadline )) || exit 3
        sleep 6
    done
    while true; do
        rc=0
        "$W/b0-usb" ready || rc=$?
        ((rc != 0)) || break
        ((rc == 4 && SECONDS < deadline)) || exit "$rc"
        sleep 3
    done
    space=$(info -q com.apple.disk_usage -k TotalDataAvailable)
    [[ $space =~ ^[0-9]+$ ]] && ((space >= 400000000)) || exit 1
    "$W/b0-usb" stage
    python3 "$W/../../tools/se/b0-watch.py" "$W"
    echo "remaining_bytes=$(info -q com.apple.disk_usage -k TotalDataAvailable)"
    exit
fi
if ! installed; then
    echo "NanoOnSE not found or query failed. No device writes."
    exit 3
fi
"$W/b0-usb" "$mode"
