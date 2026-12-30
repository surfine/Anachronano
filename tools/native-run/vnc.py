#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""vnc.py [-p PORT] CMD... -- drive the nano7 screen over QEMU's VNC server.

  shot OUT.png        save the current frame
  tap X Y [MS]        touch down at X,Y, hold MS (default 120), release
  swipe X1 Y1 X2 Y2 [MS]   drag in about MS (default 400)
  key NAME [MS]       press a button: home, power, play, volup, voldown
  sleep SECONDS

Commands run in order over one connection.  PORT defaults to 35900: forward
it to the device first with tools/native-run/vnc-tunnel.sh.
"""
import socket, struct, sys, time

def rd(s, n):
    b = b''
    while len(b) < n:
        c = s.recv(n - len(b))
        if not c:
            raise EOFError('VNC connection closed')
        b += c
    return b

class Rfb:
    def __init__(self, port):
        s = self.s = socket.create_connection(('127.0.0.1', port), timeout=20)
        rd(s, 12); s.sendall(b'RFB 003.008\n')
        n = rd(s, 1)[0]
        if n == 0:
            raise RuntimeError(rd(s, struct.unpack('>I', rd(s, 4))[0]).decode())
        if 1 not in rd(s, n):
            raise RuntimeError('server wants authentication')
        s.sendall(b'\x01')
        if struct.unpack('>I', rd(s, 4))[0]:
            raise RuntimeError('security handshake failed')
        s.sendall(b'\x01')
        self.w, self.h = struct.unpack('>HH', rd(s, 4))
        rd(s, 16); rd(s, struct.unpack('>I', rd(s, 4))[0])
        # 32 bpp, little endian, true colour, R at bit 16
        s.sendall(struct.pack('>BxxxBBBBHHHBBBxxx', 0, 32, 24, 0, 1, 255, 255, 255, 16, 8, 0))
        s.sendall(struct.pack('>BxHi', 2, 1, 0))
        self.fb = bytearray(self.w * self.h * 4)

    def frame(self):
        s = self.s
        s.sendall(struct.pack('>BBHHHH', 3, 0, 0, 0, self.w, self.h))
        while True:
            t = rd(s, 1)[0]
            if t == 0:
                rd(s, 1)
                for _ in range(struct.unpack('>H', rd(s, 2))[0]):
                    x, y, w, h, enc = struct.unpack('>HHHHi', rd(s, 12))
                    if enc != 0:
                        raise RuntimeError('unexpected encoding %d' % enc)
                    d = rd(s, w * h * 4)
                    for r in range(h):
                        o = ((y + r) * self.w + x) * 4
                        self.fb[o:o + w * 4] = d[r * w * 4:(r + 1) * w * 4]
                return
            elif t == 2:
                pass
            elif t == 3:
                rd(s, 3); rd(s, struct.unpack('>I', rd(s, 4))[0])
            elif t == 1:
                rd(s, 1); rd(s, 2); rd(s, 6 * struct.unpack('>H', rd(s, 2))[0])
            else:
                raise RuntimeError('unknown server message %d' % t)

    def ptr(self, x, y, down):
        self.s.sendall(struct.pack('>BBHH', 5, 1 if down else 0, x, y))

    def key(self, sym, down):
        self.s.sendall(struct.pack('>BBxxI', 4, 1 if down else 0, sym))

    def save(self, path):
        from PIL import Image
        self.frame()
        im = Image.frombuffer('RGBA', (self.w, self.h), bytes(self.fb), 'raw', 'BGRA', 0, 1)
        im.convert('RGB').save(path)

def main(a):
    port = 35900
    if a and a[0] == '-p':
        port = int(a[1]); a = a[2:]
    if not a:
        sys.exit(__doc__)
    v = Rfb(port)
    i = 0
    while i < len(a):
        c = a[i]
        if c == 'shot':
            v.save(a[i + 1]); print('saved', a[i + 1], '%dx%d' % (v.w, v.h)); i += 2
        elif c == 'sleep':
            time.sleep(float(a[i + 1])); i += 2
        elif c == 'tap':
            x, y = int(a[i + 1]), int(a[i + 2]); i += 3
            ms = 120
            if i < len(a) and a[i].isdigit():
                ms = int(a[i]); i += 1
            v.ptr(x, y, False); time.sleep(0.05)
            v.ptr(x, y, True); time.sleep(ms / 1000)
            v.ptr(x, y, False); time.sleep(0.05)
        elif c == 'key':
            sym = {'home': 0x68, 'power': 0x70, 'play': 0x20, 'volup': 0x3d,
                   'voldown': 0x2d}[a[i + 1]]; i += 2
            ms = 200
            if i < len(a) and a[i].isdigit():
                ms = int(a[i]); i += 1
            v.key(sym, True); time.sleep(ms / 1000); v.key(sym, False); time.sleep(0.05)
        elif c == 'swipe':
            x1, y1, x2, y2 = (int(t) for t in a[i + 1:i + 5]); i += 5
            ms = 400
            if i < len(a) and a[i].isdigit():
                ms = int(a[i]); i += 1
            # optional hold before release: on the touch 4 a full-screen
            # pager (Clock) lags the finger by seconds; let it catch up
            hold = 50
            if i < len(a) and a[i].isdigit():
                hold = int(a[i]); i += 1
            n = 16
            v.ptr(x1, y1, False); time.sleep(0.05)
            v.ptr(x1, y1, True)
            for k in range(1, n + 1):
                time.sleep(ms / 1000 / n)
                v.ptr(x1 + (x2 - x1) * k // n, y1 + (y2 - y1) * k // n, True)
            time.sleep(hold / 1000)
            v.ptr(x2, y2, False)
        else:
            sys.exit('unknown command ' + c)

if __name__ == '__main__':
    main(sys.argv[1:])
