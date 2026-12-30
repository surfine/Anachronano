# SPDX-License-Identifier: MIT
# Ghidra post-script: export functions, strings+xrefs, symbols
import json
from ghidra.program.model.symbol import RefType
out="/private/tmp/claude-501/s/536778879845/scratchpad/osos_out"
import os
try: os.makedirs(out)
except: pass
fm=currentProgram.getFunctionManager()
funcs=[]
for f in fm.getFunctions(True):
    funcs.append({"a":"0x%08x"%f.getEntryPoint().getOffset(),"n":f.getName(),"sz":f.getBody().getNumAddresses()})
with open(out+"/functions.json","w") as fp: json.dump(funcs,fp)
# strings via listing defined data
from ghidra.program.model.data import StringDataType
st=currentProgram.getListing()
strs=[]
di=st.getDefinedData(True)
for d in di:
    dt=d.getDataType()
    tn=dt.getName().lower()
    if "string" in tn or "char" in tn:
        v=d.getValue()
        if v is None: continue
        s=str(v)
        if len(s)<3: continue
        refs=[]
        for r in getReferencesTo(d.getAddress()):
            refs.append("0x%08x"%r.getFromAddress().getOffset())
        strs.append({"a":"0x%08x"%d.getAddress().getOffset(),"s":s,"xr":refs[:8]})
with open(out+"/strings.json","w") as fp: json.dump(strs,fp)
print("EXPORT_DONE funcs=%d strs=%d"%(len(funcs),len(strs)))
