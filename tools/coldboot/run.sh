#!/bin/sh
# SPDX-License-Identifier: MIT
# run.sh STORE SECONDS OUT [extra machine opts]  -- cold boot with a NAND store copy
cp "$1" "$1.run"
Q=/tmp/n31/build/qemu-9.1.2/build/qemu-system-arm; FW=$HOME/Documents/NanoOnTouch4/firmware
NANO7_PPN_GEOM=real NANO7_NAND_RTRACE=1 NANO7_NANDC_FILE="$FW/bootloader.dec" NANO7_TIMER_FAST=2000 \
timeout "$2" "$Q" -M "nano7,bootrom=/tmp/n31/rx-check/vrom-verify.bin,nand-miss=blank,nand-store=$1.run$4" \
  -accel tcg -display none -serial null > "$3" 2>&1
grep -c "nand\] read" "$3"; tail -1 "$3"
