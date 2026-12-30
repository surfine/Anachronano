#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Minimal RFB 3.8 server that checks what our client sends.

Serves one 240x432 frame with a known pattern, then asserts the client's
SetPixelFormat / SetEncodings / FramebufferUpdateRequest / PointerEvent /
KeyEvent bytes. Exit code 0 = the client speaks the protocol we documented.
"""
import socket, struct, sys, time

W, H = 240, 432

def rx(c, n):
    b = b""
    while len(b) < n:
        d = c.recv(n - len(b))
        if not d:
            raise SystemExit("client closed early")
        b += d
    return b

def main():
    s = socket.socket()
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("127.0.0.1", 5959))
    s.listen(1)
    print("listening on 5959")
    c, _ = s.accept()

    c.sendall(b"RFB 003.008\n")
    assert rx(c, 12) == b"RFB 003.008\n", "version"
    c.sendall(bytes([1, 1]))                     # one security type: None
    assert rx(c, 1) == b"\x01", "security choice"
    c.sendall(struct.pack(">I", 0))              # SecurityResult OK
    assert rx(c, 1) == b"\x01", "shared flag"

    # ServerInit: w,h,pixelformat(16),namelen,name
    pf = struct.pack(">BBBBHHHBBB3x", 32, 24, 0, 1, 255, 255, 255, 16, 8, 0)
    name = b"nano7"
    c.sendall(struct.pack(">HH", W, H) + pf + struct.pack(">I", len(name)) + name)

    # SetPixelFormat
    msg = rx(c, 20)
    assert msg[0] == 0, "SetPixelFormat type"
    bpp, depth, be, tc = msg[4], msg[5], msg[6], msg[7]
    rmax, gmax, bmax = struct.unpack(">HHH", msg[8:14])
    rsh, gsh, bsh = msg[14], msg[15], msg[16]
    assert (bpp, depth, be, tc) == (32, 24, 0, 1), (bpp, depth, be, tc)
    assert (rmax, gmax, bmax) == (255, 255, 255), (rmax, gmax, bmax)
    assert (rsh, gsh, bsh) == (0, 8, 16), (rsh, gsh, bsh)
    print("ok   SetPixelFormat 32bpp RGBX (shifts 0/8/16)")

    # SetEncodings
    hdr = rx(c, 4)
    assert hdr[0] == 2, "SetEncodings type"
    n = struct.unpack(">H", hdr[2:4])[0]
    encs = struct.unpack(">%di" % n, rx(c, 4 * n))
    assert encs == (0,), encs
    print("ok   SetEncodings = Raw only")

    # FramebufferUpdateRequest (non-incremental, full screen)
    req = rx(c, 10)
    assert req[0] == 3 and req[1] == 0, req[:2]
    x, y, w, h = struct.unpack(">HHHH", req[2:10])
    assert (x, y, w, h) == (0, 0, W, H), (x, y, w, h)
    print("ok   first FBUR is full, non-incremental")

    # one full-screen raw rect: R=x, G=y, B=0x40
    px = bytearray(W * H * 4)
    i = 0
    for y in range(H):
        for x in range(W):
            px[i] = x & 0xFF
            px[i + 1] = y & 0xFF
            px[i + 2] = 0x40
            i += 4
    c.sendall(struct.pack(">BxH", 0, 1) + struct.pack(">HHHHi", 0, 0, W, H, 0) + bytes(px))
    print("sent 240x432 raw frame")

    # The client sends the next FBUR after each update, and pointer/key events
    # when the user acts.  Answer every FBUR with an empty update so the client
    # keeps running, and record the input events we get.
    events = []
    deadline = time.time() + 15
    c.settimeout(8)
    while time.time() < deadline and len([e for e in events if e[0] in (5, 4)]) < 3:
        t = rx(c, 1)[0]
        if t == 3:
            rx(c, 9)
            events.append(("fbur",))
            c.sendall(struct.pack(">BxH", 0, 0))       # 0 rects
        elif t == 5:
            m, x, y = struct.unpack(">BHH", rx(c, 5))
            events.append((5, m, x, y))
            c.sendall(struct.pack(">BxH", 0, 0))
        elif t == 4:
            d, k = struct.unpack(">BxxI", rx(c, 7))
            events.append((4, d, k))
            c.sendall(struct.pack(">BxH", 0, 0))
        else:
            raise SystemExit("unexpected client message %d" % t)

    print("client events:", events)
    pts = [e for e in events if e[0] == 5]
    keys = [e for e in events if e[0] == 4]
    assert len(pts) >= 2, "expected pointer press+release"
    assert pts[0][1] == 1 and pts[1][1] == 0, pts
    assert (pts[0][2], pts[0][3]) == (120, 200), pts[0]
    print("ok   PointerEvent press/release at 120,200")
    if keys:
        assert keys[0][1] == 1, keys
        print("ok   KeyEvent keysym 0x%x down" % keys[0][2])
    c.close()
    print("\nall protocol checks passed")

main()
