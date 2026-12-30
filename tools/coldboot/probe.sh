#!/bin/zsh
# SPDX-License-Identifier: MIT
# probe.sh OUTDIR SECONDS PORT : boot the coldboot NAND in OUTDIR, sample PC 3x, dump 0x0b800000+8MB
OUT=$1; S=$2; P=$3; FW=$HOME/Documents/NanoOnTouch4/firmware; Q=/tmp/n31/build/qemu-9.1.2/build/qemu-system-arm
cp $OUT/nand.n7pg $OUT/nand.probe
(NANO7_PPN_GEOM=real NANO7_AES_GID_TABLE=$OUT/gid.tab NANO7_NANDC_FILE=$FW/coldboot/N31.bootloader.rb3 NANO7_TIMER_FAST=2000 $Q -M "nano7,bootrom=$FW/roms/vrom_skip2.bin,nand-miss=blank,nand-store=$OUT/nand.probe" -accel tcg -display none -serial null -monitor tcp:127.0.0.1:$P,server,nowait > $OUT/probe.log 2>&1 &)
sleep $S
for i in 1 2 3; do python3 /tmp/n31/tools/mon.py $P "info registers" | grep -a "R1[345]"; done
python3 /tmp/n31/tools/mon.py $P stop "pmemsave 0x0b800000 0x800000 \"$OUT/dram.bin\"" quit >/dev/null; sleep 1
python3 - $OUT/dram.bin <<'PY'
import struct,sys
d=open(sys.argv[1],'rb').read(); base=0x0b800000
mods=[]
for i in range(0,len(d),0x1000):
    if d[i:i+2]==b'MZ':
        pe=struct.unpack_from('<I',d,i+0x3c)[0]
        if pe<0x400 and d[i+pe:i+pe+4]==b'PE\0\0':
            opt=i+pe+24; soi=struct.unpack_from('<I',d,opt+56)[0]; ib=struct.unpack_from('<I',d,opt+28)[0]
            j=d.find(b'.dll',i,i+soi); k=d.rfind(b'/',i,j)
            if ib==base+i: mods.append((base+i,soi,d[k+1:j+4].decode('latin1') if j>0 else '?'))
open(sys.argv[1]+'.mods','w').write('\n'.join('%x %x %s'%m for m in mods))
PY
