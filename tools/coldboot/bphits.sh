#!/bin/zsh
# SPDX-License-Identifier: MIT
# bphits.sh RUNDIR PORT SECS ADDR... : cold boot under lldb; print pc/lr/r0-r3 at each listed
# address (auto-continue) until the RetailOS panic helper 0x08001190.
D=$1; P=$2; S=$3; shift 3; FW=$HOME/Documents/NanoOnTouch4/firmware; Q=/tmp/n31/build/qemu-9.1.2/build/qemu-system-arm
cp $D/nand.n7pg $D/nand.g
(NANO7_V7_MMUOFF_UNALIGNED=1 NANO7_OS_ALIGN_OFF=1 NANO7_PPN_GEOM=real NANO7_AES_GID_TABLE=$D/gid.tab NANO7_NANDC_FILE=$FW/coldboot/N31.bootloader.rb3 NANO7_TIMER_FAST=2000 $Q -M "nano7,bootrom=$FW/roms/vrom_skip2.bin,nand-miss=blank,nand-store=$D/nand.g" -accel tcg -display none -serial null -gdb tcp::$P -S > $D/g.log 2>&1 &)
sleep 1
cat > $D/bph.py <<'PY'
import lldb
def hit(frame, bp_loc, d):
    try:
        r = [frame.FindRegister(n).GetValueAsUnsigned() for n in ('pc','lr','r0','r1','r2','r3','r4','sp')]
        p = frame.GetThread().GetProcess(); e = lldb.SBError()
        import os; ri = int(os.environ.get("BPMEM_REG", "3")); m = p.ReadMemory((r[ri] + int(os.environ.get("BPMEM_OFF", "0"), 0)) & 0xfffffffc, 16, e) if 0x08000000 <= (r[ri] & 0x7fffffff) < 0x0c000000 else None
        st = p.ReadMemory(r[7], 512, e)
        import struct
        mw = ' '.join('%08x' % x for x in struct.unpack('<4I', m)) if m else '-'
        sw = ' '.join('%08x' % x for x in struct.unpack("<128I", st)) if st else '-'
        print('BP pc=%08x lr=%08x r0=%08x r1=%08x r2=%08x r3=%08x r4=%08x sp=%08x [r0] %s | stk %s' % (tuple(r) + (mw, sw)), flush=True)
    except Exception as x:
        print('BPERR', x, flush=True)
    return False
def panic(frame, bp_loc, d):
    print('OSPANIC lr=%08x' % frame.FindRegister('lr').GetValueAsUnsigned(), flush=True)
    return True
PY
{ echo "gdb-remote $P"; echo "command script import $D/bph.py"; i=1
  for a in "$@"; do echo "breakpoint set -a $a -H"; echo "breakpoint command add -F bph.hit $i"; i=$((i+1)); done
  echo "breakpoint set -a 0x08001190 -H"; echo "breakpoint command add -F bph.panic $i"
  echo "process continue"; echo "register read pc lr"; } > $D/l.txt
timeout $S lldb --arch armv7 -s $D/l.txt -b 2>&1 | grep -aE "^BP|OSPANIC|^\s+(pc|lr) ="
pkill -f "tcp::$P"
