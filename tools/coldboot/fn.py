# SPDX-License-Identifier: MIT
import re,sys
src=open('/tmp/n31/ghidra/'+sys.argv[1]).read()
for a in sys.argv[2:]:
    m=re.search(r'(?ms)^// ==== \w+ @ 0*%s\n(.*?)(?=^// ==== |\Z)'%a.lower().replace('0x','').lstrip('0'),src)
    print('// ====',a); print(m.group(1) if m else 'NOT FOUND')
