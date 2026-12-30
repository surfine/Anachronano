# SPDX-License-Identifier: MIT
import struct,sys
d=open(sys.argv[1],'rb').read(); base=int(sys.argv[2],16)
def u32(a): return struct.unpack_from('<I',d,a-base)[0]
for x in sys.argv[3:]:
    if ':' in x:
        a,n=x.split(':'); a=int(a,16); n=int(n,16)
        for i in range(0,n,16):
            print(hex(a+i), ' '.join('%08x'%u32(a+i+j) for j in range(0,min(16,n-i),4)), d[a+i-base:a+i-base+min(16,n-i)])
    else:
        a=int(x,16); v=u32(a); print(hex(a),'=',hex(v), struct.pack('<I',v))
