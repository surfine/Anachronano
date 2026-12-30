# SPDX-License-Identifier: MIT
import subprocess,socket,time,os,sys
# usage: dump_at.py N outfile  -- stop when N nand reads seen, dump 0x0bc00000+4MB, regs
N=int(sys.argv[1]); out=sys.argv[2]; extra=sys.argv[3] if len(sys.argv)>3 else ''
FW=os.path.expanduser('~/Documents/NanoOnTouch4/firmware')
env=dict(os.environ,NANO7_NAND_RTRACE='1',NANO7_NANDC_FILE=FW+'/bootloader.dec',NANO7_TIMER_FAST='2000')
log=open(out+'.log','w')
p=subprocess.Popen(['/tmp/n31/build/qemu-9.1.2/build/qemu-system-arm','-M','nano7,bootrom=/tmp/n31/rx-check/vrom-verify.bin,nand-miss=blank'+extra,'-accel','tcg','-display','none','-serial','null','-monitor','tcp:127.0.0.1:4702,server,nowait'],env=env,stderr=log,stdout=log)
time.sleep(0.3)
s=socket.create_connection(('127.0.0.1',4702))
while True:
    n=open(out+'.log').read().count('nand] read')
    if n>=N: break
    time.sleep(0.01)
def cmd(c):
    s.sendall((c+'\n').encode()); time.sleep(0.4)
    s.settimeout(0.5); b=b''
    try:
        while True: b+=s.recv(65536)
    except Exception: pass
    return b.decode('latin1')
cmd('stop')
print(cmd('info registers'))
cmd('pmemsave 0x0bc00000 0x400000 "%s"'%out)
time.sleep(1)
cmd('quit'); p.wait()
