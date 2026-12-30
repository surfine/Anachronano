#!/bin/zsh
# SPDX-License-Identifier: MIT
# oslog.sh RUNDIR PORT SECS : cold boot under lldb, print every RetailOS log call
# (0x0841bea4: fmt in r0, args r1-r3) until the panic helper 0x08001190.
D=$1; P=$2; S=${3:-200}; FW=$HOME/Documents/NanoOnTouch4/firmware; Q=/tmp/n31/build/qemu-9.1.2/build/qemu-system-arm
cp $D/nand.n7pg $D/nand.g
(NANO7_V7_MMUOFF_UNALIGNED=1 NANO7_OS_ALIGN_OFF=1 NANO7_PPN_GEOM=real NANO7_AES_GID_TABLE=$D/gid.tab NANO7_NANDC_FILE=$FW/coldboot/N31.bootloader.rb3 NANO7_TIMER_FAST=2000 $Q -M "nano7,bootrom=$FW/roms/vrom_skip2.bin,nand-miss=blank,nand-store=$D/nand.g" -accel tcg -display none -serial null -gdb tcp::$P -S > $D/g.log 2>&1 &)
sleep 1
cat > $D/oslog.py <<'PY'
import lldb
def hit(frame, bp_loc, d):
    try:
        p = frame.GetThread().GetProcess(); e = lldb.SBError()
        r = [frame.FindRegister('r%d' % i).GetValueAsUnsigned() for i in range(4)]
        lr = frame.FindRegister('lr').GetValueAsUnsigned()
        if lr == 0x080107d5:
            return False
        s = ''
        if r[0] > 0x08000000:
            s = p.ReadCStringFromMemory(r[0], 200, e) or ''
        print('OSLOG %08x %08x %08x %08x lr=%08x | %s' % (r[0], r[1], r[2], r[3], lr, s.rstrip()), flush=True)
    except Exception as x:
        print('OSLOGERR', x, flush=True)
    return False
def panic(frame, bp_loc, d):
    print('OSPANIC lr=%08x' % frame.FindRegister('lr').GetValueAsUnsigned())
    return True
PY
{ echo "gdb-remote $P"; echo "command script import $D/oslog.py";
  echo "breakpoint set -a 0x0841bea4 -H"; echo "breakpoint command add -F oslog.hit 1";
  echo "breakpoint set -a 0x08001190 -H"; echo "breakpoint command add -F oslog.panic 2";
  echo "process continue"; echo "register read pc lr r0 r1 r2"; } > $D/l.txt
timeout $S lldb --arch armv7 -s $D/l.txt -b 2>&1 | grep -aE "OSLOG|OSPANIC|^\s+(pc|lr|r[0-2]) ="
pkill -f "tcp::$P"
