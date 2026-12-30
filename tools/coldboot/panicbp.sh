#!/bin/zsh
# SPDX-License-Identifier: MIT
# panicbp.sh RUNDIR PORT : break at RetailOS panic helper 0x08001190, print lr/r0 and r0 string
D=$1; P=$2; FW=$HOME/Documents/NanoOnTouch4/firmware; Q=/tmp/n31/build/qemu-9.1.2/build/qemu-system-arm
cp $D/nand.n7pg $D/nand.g
(NANO7_V7_MMUOFF_UNALIGNED=1 NANO7_OS_ALIGN_OFF=1 NANO7_PPN_GEOM=real NANO7_AES_GID_TABLE=$D/gid.tab NANO7_NANDC_FILE=$FW/coldboot/N31.bootloader.rb3 NANO7_TIMER_FAST=2000 $Q -M "nano7,bootrom=$FW/roms/vrom_skip2.bin,nand-miss=blank,nand-store=$D/nand.g" -accel tcg -display none -serial null -gdb tcp::$P -S > $D/g.log 2>&1 &)
sleep 1
{ echo "gdb-remote $P"; echo "breakpoint set -a 0x08001190 -H"; echo continue; echo "register read pc lr r0 r1 r2 r3 sp"; echo 'memory read --force -c96 $r0'; echo 'memory read --force -s4 -c16 -fx $sp'; } > $D/l.txt
timeout ${PANIC_SECS:-115} lldb --arch armv7 -s $D/l.txt -b 2>&1 | grep -E "^\s+(pc|lr|r[0-3]|sp) =|^0x"
pkill -f "tcp::$P"
