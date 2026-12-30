#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""vncmon.py [-p PORT] [--png DIR] CMD... -- drive the nano7 screen over VNC and
time what the guest shows.

While the commands run, every framebuffer update from QEMU's VNC server is
stamped with the host clock and logged to stdout (one line per update that
changed something).  After the last command a summary gives, for every tap,
key and swipe: how long until the screen first changed, how long until it
stopped changing (quiet for QUIET seconds), and how many updates it took.

  tap X Y [MS]        touch down at X,Y, hold MS (default 120), release
  key NAME [MS]       home, power, play, volup, voldown
  swipe X1 Y1 X2 Y2 [MS] [HOLD]
  sleep SECONDS
  wait-pixel X Y R G B [TOL] [MAXS]   wait until the pixel is within TOL
                                     (default 6) of the colour, for at most
                                     MAXS seconds (default 60)
  wait-home [MAXS]    wait for the home screen: centre pixel (120,216) near
                     (59,59,59)
  wait-stable [QUIET] [MAXS]          wait until no change for QUIET seconds
                                     (default 2), for at most MAXS (default 60)
  quiet MS            quiet time for the summaries (default 2000)

The update request is incremental and the encoding raw, so an update only
carries what changed on the 240x432 screen.  PORT defaults to 35900: forward
it to the device first with tools/native-run/vnc-tunnel.sh.
"""
import json, select, socket, struct, sys, time

def rd(s, n):
    b = b''
    while len(b) < n:
        c = s.recv(n - len(b))
        if not c:
            raise EOFError('VNC connection closed')
        b += c
    return b

class Mon:
    def __init__(self, port, png=None):
        self.s = socket.create_connection(('127.0.0.1', port), timeout=20)
        s = self.s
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
        # raw encoding only; QEMU takes pointer positions from a client
        # only after it has sent SetEncodings (vnc.c set_encodings)
        s.sendall(struct.pack('>BxHi', 2, 1, 0))
        # 32 bpp, little endian, true colour, R at bit 16
        s.sendall(struct.pack('>BxxxBBBBHHHBBBxxx', 0, 32, 24, 0, 1, 255, 255, 255, 16, 8, 0))
        self.fb = bytearray(self.w * self.h * 4)
        self.png = png
        self.t0 = time.time()
        self.on_change = None
        self.events = []            # (t, changed pixels, bbox)
        self.actions = []           # the summary's rows
        self.request(incremental=False)

    def request(self, incremental=True):
        self.s.sendall(struct.pack('>BBHHHH', 3, incremental, 0, 0, self.w, self.h))

    def now(self):
        return time.time() - self.t0

    def pixel(self, x, y):
        o = (y * self.w + x) * 4
        return self.fb[o + 2], self.fb[o + 1], self.fb[o]

    def poll(self, wait):
        """serve the connection for up to `wait` seconds; returns at once after
        an update (its time) or None when nothing arrived"""
        end = time.time() + wait
        while True:
            t = time.time()
            if t >= end:
                return None
            r, _, _ = select.select([self.s], [], [], end - t)
            if not r:
                return None
            typ = rd(self.s, 1)[0]
            if typ == 0:
                rd(self.s, 1)
                nrect = struct.unpack('>H', rd(self.s, 2))[0]
                changed = 0
                visible_change = False
                x0, y0, x1, y1 = self.w, self.h, 0, 0
                for _ in range(nrect):
                    x, y, w, h, enc = struct.unpack('>HHHHi', rd(self.s, 12))
                    if enc != 0:
                        raise RuntimeError('unexpected encoding %d' % enc)
                    d = rd(self.s, w * h * 4)
                    changed += w * h
                    x0, y0, x1, y1 = min(x0, x), min(y0, y), max(x1, x + w), max(y1, y + h)
                    for r in range(h):
                        o = ((y + r) * self.w + x) * 4
                        row = d[r * w * 4:(r + 1) * w * 4]
                        if self.on_change and not visible_change:
                            visible_change = self.fb[o:o + w * 4] != row
                        self.fb[o:o + w * 4] = row
                t = time.time() - self.t0
                self.events.append((t, changed, (x0, y0, x1, y1)))
                print('%.3f update px=%d bbox=%d,%d-%d,%d centre=%d,%d,%d' %
                      ((t, changed, x0, y0, x1, y1) + self.pixel(120, 216)), flush=True)
                if visible_change:
                    self.on_change(time.monotonic())
                if self.png:
                    self.save('%s/%09.3f.png' % (self.png, t))
                self.request()
                return t
            elif typ == 1:
                rd(self.s, 1); rd(self.s, 2); rd(self.s, 6 * struct.unpack('>H', rd(self.s, 2))[0])
            elif typ == 2:
                pass
            elif typ == 3:
                rd(self.s, 3); rd(self.s, struct.unpack('>I', rd(self.s, 4))[0])
            else:
                raise RuntimeError('unknown server message %d' % typ)

    def save(self, path):
        from PIL import Image
        im = Image.frombuffer('RGBA', (self.w, self.h), bytes(self.fb), 'raw', 'BGRA', 0, 1)
        im.convert('RGB').save(path)

    def ptr(self, x, y, down):
        self.s.sendall(struct.pack('>BBHH', 5, 1 if down else 0, x, y))

    def key(self, sym, down):
        self.s.sendall(struct.pack('>BBxxI', 4, 1 if down else 0, sym))

    def idle(self, seconds):
        """pass the time while keeping the connection served"""
        end = time.time() + seconds
        while True:
            t = time.time()
            if t >= end:
                return
            self.poll(min(0.1, end - t))

    def action(self, name, fn):
        """run an input action, then measure until the screen is quiet.
        first: start of the action -> first change; settle: end of the action
        -> last change"""
        start = time.time() - self.t0
        fn()
        a = time.time() - self.t0          # the action is over (finger lifted)
        first = None
        last = a
        n = 0
        px = 0
        deadline = time.time() + self.maxs
        while time.time() < deadline:
            self.poll(0.05)
            new = [e for e in self.events if e[0] >= start]
            if new:
                if first is None:
                    first = new[0][0]
                last = max(last, new[-1][0])
                n += len(new)
                px += sum(e[1] for e in new)
                self.events = []
                continue
            if first is not None and time.time() - self.t0 - last >= self.quiet:
                break
        row = {'action': name, 'at': round(start, 3), 'held': round(a - start, 3),
               'first': None if first is None else round(first - start, 3),
               'settle': round(last - a, 3) if first is not None else None,
               'updates': n, 'pixels': px}
        self.actions.append(row)
        print(json.dumps(row), flush=True)
        return row

def main(a):
    port = 35900
    png = None
    if a and a[0] == '-p':
        port = int(a[1]); a = a[2:]
    if a and a[0] == '--png':
        png = a[1]; a = a[2:]
    if not a:
        sys.exit(__doc__)
    m = Mon(port, png)
    m.quiet = 2.0
    m.maxs = 60.0
    keys = {'home': 0x68, 'power': 0x70, 'play': 0x20, 'volup': 0x3d, 'voldown': 0x2d}

    def num(i, default):
        if i < len(a) and a[i].lstrip('-').isdigit():
            return int(a[i]), i + 1
        return default, i

    def tap():
        x, y = int(a[i + 1]), int(a[i + 2])
        ms, _ = num(i + 3, 120)
        m.ptr(x, y, False); time.sleep(0.05)
        m.ptr(x, y, True); time.sleep(ms / 1000)
        m.ptr(x, y, False); time.sleep(0.05)

    def key():
        sym = keys[a[i + 1]]
        ms, _ = num(i + 2, 200)
        m.key(sym, True); time.sleep(ms / 1000)
        m.key(sym, False); time.sleep(0.05)

    def swipe():
        x1, y1, x2, y2 = (int(t) for t in a[i + 1:i + 5])
        ms, j = num(i + 5, 400)
        hold, _ = num(j, 50)
        n = 16
        m.ptr(x1, y1, False); time.sleep(0.05)
        m.ptr(x1, y1, True)
        for k in range(1, n + 1):
            time.sleep(ms / 1000 / n)
            m.ptr(x1 + (x2 - x1) * k // n, y1 + (y2 - y1) * k // n, True)
        time.sleep(hold / 1000)
        m.ptr(x2, y2, False)

    i = 0
    while i < len(a):
        c = a[i]
        if c in ('tap', 'key', 'swipe'):
            label = ' '.join(a[i:i + (3 if c == 'tap' else 5 if c == 'swipe' else 2)])
            m.action(label, {'tap': tap, 'key': key, 'swipe': swipe}[c])
            i += {'tap': 3, 'key': 2, 'swipe': 5}[c]
            if i < len(a) and a[i].lstrip('-').isdigit():
                i += 1
            if c == 'swipe' and i < len(a) and a[i].lstrip('-').isdigit():
                i += 1
            continue
        if c == 'sleep':
            m.idle(float(a[i + 1])); i += 2
        elif c == 'quiet':
            m.quiet = int(a[i + 1]) / 1000.0; i += 2
        elif c in ('wait-pixel', 'wait-home'):
            if c == 'wait-home':
                x, y, rgb = 120, 216, (59, 59, 59)
                tol, j = 8, i + 1
            else:
                x, y = int(a[i + 1]), int(a[i + 2])
                rgb = (int(a[i + 3]), int(a[i + 4]), int(a[i + 5]))
                tol, j = num(i + 6, 6)
            maxs, j = num(j, 60)
            t = time.time()
            ok = False
            while time.time() - t < maxs:
                m.poll(0.05)
                p = m.pixel(x, y)
                if all(abs(p[k] - rgb[k]) <= tol for k in range(3)):
                    ok = True
                    break
            row = {'wait': c, 'at': round(t - m.t0, 3), 'after': round(time.time() - t, 3), 'ok': ok}
            m.actions.append(row)
            print(json.dumps(row), flush=True)
            i = j
        elif c == 'wait-stable':
            q, j = num(i + 1, int(m.quiet * 1000))
            m.quiet = q / 1000.0
            maxs, j = num(j, 60)
            last = time.time()
            deadline = time.time() + maxs
            while time.time() < deadline:
                e = m.poll(0.05)
                if e:
                    last = time.time()
                    m.events = []
                elif time.time() - last >= m.quiet:
                    break
            i = j
        elif c == 'mark':
            print(json.dumps({'mark': a[i + 1], 'at': round(m.now(), 3), 'abs': round(time.time(), 3),
                              'centre': m.pixel(120, 216)}), flush=True)
            i += 2
        elif c == 'save':
            m.save(a[i + 1]); i += 2
        else:
            sys.exit('unknown command ' + c)
    print(json.dumps({'summary': m.actions}), flush=True)

if __name__ == '__main__':
    main(sys.argv[1:])
