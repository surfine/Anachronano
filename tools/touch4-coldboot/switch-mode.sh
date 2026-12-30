#!/bin/sh
# SPDX-License-Identifier: MIT
# switch-mode.sh native|coldboot|snapshot [fresh] -- choose what NanoOnTouch4.app boots.
# snapshot = the original state (args.txt + qemu-system-arm as of 2026-11-30),
# kept as *.snapshot; coldboot = power-on boot. "fresh" restores the clean NAND.
# native = the same power-on boot with RetailOS running on the touch 4's own
# CPU (qemu-native.sh; it restores the clean NAND at every launch).
set -e
N=/var/mobile/nanoontouch4; L=/var/mobile/Library/nanoontouch4; A=/Applications/NanoOnTouch4.app
[ -f "$L/args.txt.snapshot" ] || cp -p "$L/args.txt" "$L/args.txt.snapshot"
case "$1" in
coldboot)
  cp "$N/args-coldboot.txt" "$L/args.txt"
  ln -sf "$N/qemu-coldboot.sh" "$A/qemu-system-arm"
  [ "$2" = fresh ] && cp "$N/pixo-coldboot/nand.n7pg.clean" "$N/pixo-coldboot/nand.n7pg"
  chown -R mobile:mobile "$N/pixo-coldboot" "$L/args.txt" ;;
native)
  [ -x "$N/pixo-native/qemu-system-arm-nrun" ] || { echo "pixo-native is not installed"; exit 1; }
  cp "$N/args-coldboot.txt" "$L/args.txt"
  ln -sf "$N/qemu-native.sh" "$A/qemu-system-arm"
  chown -R mobile:mobile "$N/pixo-coldboot" "$N/pixo-native" "$L/args.txt" ;;
snapshot)
  cp -p "$L/args.txt.snapshot" "$L/args.txt"
  ln -sf "$N/qemu-system-arm" "$A/qemu-system-arm" ;;
*) echo "usage: $0 native|coldboot|snapshot [fresh]"; exit 1 ;;
esac
ls -la "$A/qemu-system-arm"; echo "mode: $1"
