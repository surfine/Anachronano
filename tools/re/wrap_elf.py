# SPDX-License-Identifier: MIT
import struct, sys
payload=open('osos.payload.bin','rb').read()
BASE=0x08000000
ehsize=52; phsize=32
e_phoff=ehsize
load_off=ehsize+phsize  # file offset where payload bytes begin
# ELF32 header, little-endian, EM_ARM(40), ET_EXEC(2)
eh=struct.pack('<16sHHIIIIIHHHHHH',
  b'\x7fELF\x01\x01\x01'+b'\x00'*9, 2,40,1,BASE,e_phoff,0,0x05000000,ehsize,phsize,1,0,0,0)
# program header PT_LOAD(1), flags RWX(7)
ph=struct.pack('<IIIIIIII',1,load_off,BASE,BASE,len(payload),len(payload),7,0x1000)
open('osos.elf','wb').write(eh+ph+payload)
print('wrote osos.elf base=0x%08x entry=0x%08x size=%d'%(BASE,BASE,len(payload)))
