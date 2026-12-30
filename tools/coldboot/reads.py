# SPDX-License-Identifier: MIT
import sys,itertools
rows=[l.split() for l in open(sys.argv[1]) if 'nand] read' in l]
out=[]
for r in rows:
    ce=int(r[2][2:]); a=int(r[4],16)
    v=ce*2+((a>>19)&1)
    out.append('v%d blk%03x pg%d%s %s c%s'%(v,(a>>8)&0x7ff,a&0xff,'' if a>>20 else ' MLC',r[9],r[8]))
for k,g in itertools.groupby(out):
    n=len(list(g)); print(('%dx '%n if n>1 else '')+k)
