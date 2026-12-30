# SPDX-License-Identifier: MIT
"""fstest.py FSTEST_BINARY MANIFEST.. -- put the libraries in one after the
other into a small volume made by nandgen4.py; after each, fsck_msdos and a
reader of its own compare every file with its original."""
import hashlib, os, struct, subprocess, sys, tempfile
here = os.path.dirname(os.path.abspath(__file__)); repo = os.path.join(here, '../../..')
sys.path.insert(0, os.path.join(repo, 'src/coldboot-machine-20261201'))
sys.path.insert(0, os.path.join(repo, 'tools/coldboot'))
import nandgen4 as g

def tree(v):
    bps, spc, rs, nf = *struct.unpack_from('<HBH', v, 11), v[16]
    fsz, = struct.unpack_from('<I', v, 36); root, = struct.unpack_from('<I', v, 44)
    fat = memoryview(v)[rs*bps:(rs+fsz)*bps].cast('I'); d0 = (rs+nf*fsz)*bps; cs = bps*spc
    def data(c):
        o = bytearray()
        while 2 <= c < 0x0ffffff8:
            o += v[d0+(c-2)*cs:d0+(c-1)*cs]; c = fat[c] & 0x0fffffff
        return bytes(o)
    out = {}
    def walk(c, path):
        d = data(c); lfn = {}
        for i in range(0, len(d), 32):
            e = d[i:i+32]
            if not e[0]: break
            if e[0] == 0xe5: lfn = {}; continue
            if e[11] == 15: lfn[e[0] & 31] = e[1:11]+e[14:26]+e[28:32]; continue
            n = b''.join(lfn[k] for k in sorted(lfn)).decode('utf-16le').split('\0')[0] if lfn else (e[:8].rstrip()+b'.'+e[8:11].rstrip()).decode('latin1').rstrip('.')
            lfn = {}
            if e[0:1] == b'.' or e[11] & 8: continue
            cl = struct.unpack_from('<H', e, 20)[0] << 16 | struct.unpack_from('<H', e, 26)[0]
            if e[11] & 16: walk(cl, path+'/'+n)
            else:
                size, = struct.unpack_from('<I', e, 28); assert path+'/'+n not in out
                out[path+'/'+n] = hashlib.sha1(data(cl)[:size]).hexdigest()
    walk(root, ''); return out

N = 60000
src = os.path.join(repo, 'firmware/coldboot/data-disk')
vol = g.fat32_volume(N, src if os.path.isdir(src) else None)
with tempfile.TemporaryDirectory() as t:
    p = t+'/disk'; f = open(p, 'wb'); f.truncate((N+64)*4096)
    m = bytearray(512); m[446:462] = struct.pack('<8BII', 0,0,0,0,0x0b,0,0,0, 64, N); m[510:] = b'\x55\xaa'
    f.write(m)
    for s, b in vol.items(): f.seek((64+s)*4096); f.write(b)
    f.close(); base = tree(open(p,'rb').read()[64*4096:]); print(len(base), 'files at first')
    for man in sys.argv[2:]:
        print(subprocess.run([sys.argv[1], p, man], check=True, capture_output=True, text=True).stdout.strip())
        v = open(p,'rb').read()[64*4096:]; got = tree(v)
        want = dict(base); lines = open(man).read().split('\n')
        want = {k: h for k, h in want.items() if not any(k.lower().startswith(l[5:].lower()+'/') for l in lines if l.startswith('drop '))}
        for l in lines:
            if l.startswith('file '):
                a, h = l.split('\t'); want[a.split(' ', 3)[3]] = hashlib.sha1(open(h,'rb').read()).hexdigest()
        assert got == want, (set(got) ^ set(want), [k for k in got if want.get(k) != got[k]][:5])
        open(t+'/v','wb').write(v)
        r = subprocess.run(['/sbin/fsck_msdos', '-n', t+'/v'], capture_output=True, text=True)
        base = got
        print('every file equal;', r.returncode, (r.stdout+r.stderr).strip().replace('\n', ' | '))
