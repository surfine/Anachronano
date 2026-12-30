# SPDX-License-Identifier: MIT
import re,sys
# fa.py file addr : print function containing addr (Ghidra addr)
src=open(sys.argv[1]).read(); t=int(sys.argv[2],16)
fs=[(int(m.group(1),16),m.start()) for m in re.finditer(r'(?m)^// ==== \S+ @ ([0-9a-f]+)$',src)]
fs.sort(); best=None
for a,p in fs:
    if a<=t: best=(a,p)
a,p=best; nxt=[q for b,q in fs if q>p]; e=min(nxt) if nxt else len(src)
print(src[p:e])
