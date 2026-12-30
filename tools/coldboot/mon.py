# SPDX-License-Identifier: MIT
import socket,sys,time
s=socket.create_connection(('127.0.0.1',int(sys.argv[1])))
s.settimeout(1)
def rd():
    out=b''
    try:
        while True:
            d=s.recv(65536)
            if not d: break
            out+=d
    except socket.timeout: pass
    return out.decode('latin1')
rd()
for c in sys.argv[2:]:
    s.sendall((c+'\n').encode()); time.sleep(0.5)
    print(rd())
