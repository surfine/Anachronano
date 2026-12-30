#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""filmtest.py PIXOSYNC SCHEMA TMPDIR -- films of many kinds through film.c: what
the nano is shown of the large ones must be a film of the small size, else
the same (ffprobe reads it), and the decoder's parameter set the one of the file."""
import json, os, shutil, struct, subprocess, sys
here = os.path.dirname(os.path.abspath(__file__)); pixo, schema, tmp = sys.argv[1:4]
KINDS = [  # size, rate, x264's options, does the nano get it as it is (1), smaller (2), not at all (0)
    ('640x360', 24, '-profile:v main -level 3.0 -bf 3', 1), ('720x576', 25, '-profile:v high -level 3.0', 1), ('720x480', 30, '-profile:v high -level 3.1', 1),
    ('640x480', 30, '-profile:v main -level 4.0', 2), ('1280x720', 30, '-profile:v main -level 3.1', 2), ('1280x720', 24, '-profile:v high -level 4.1 -refs 4 -x264-params weightp=2:cqm=jvt', 2),
    ('960x540', 24, '-profile:v baseline -level 3.1', 2), ('960x640', 30, '-profile:v main -level 3.1 -x264-params vbv-maxrate=5000:vbv-bufsize=5000:nal-hrd=vbr', 2), ('854x480', 25, '-profile:v main -level 3.1', 2),
    ('1024x576', 25, '-profile:v high -level 3.1 -aspect 16:9', 2), ('1280x544', 24, '-profile:v high -level 3.1', 2), ('720x1280', 30, '-profile:v main -level 3.1', 2), ('540x960', 30, '-profile:v baseline -level 3.1', 2),
    ('1440x1080', 24, '-profile:v high -level 4.0', 0), ('1920x1080', 24, '-profile:v high -level 4.0', 0), ('640x480', 24, 'mpeg4', 0), ('1280x720', 30, '-profile:v main -level 3.1 -bsf:v h264_metadata=level=3.1:overscan_appropriate_flag=0', 2),
    ('1280x720', 30, 'videotoolbox', 2),
]
os.makedirs(tmp, exist_ok=True); names = []
for i, (size, rate, opt, want) in enumerate(KINDS):
    f = '%s/k%02d.m4v' % (tmp, i); names.append(f)
    if not os.path.exists(f):
        v = ['-c:v', 'mpeg4'] if opt == 'mpeg4' else ['-c:v', 'h264_videotoolbox', '-profile:v', 'main', '-level', '3.1', '-b:v', '2M'] if opt == 'videotoolbox' else ['-c:v', 'libx264'] + opt.split()
        subprocess.run(['ffmpeg', '-v', 'error', '-y', '-f', 'lavfi', '-i', 'testsrc2=size=%s:rate=%d' % (size, rate), '-f', 'lavfi', '-i', 'sine', '-t', '1', '-pix_fmt', 'yuv420p', '-metadata', 'title=k%02d' % i] + v
                       + ['-c:a', 'aac'] + ['-movflags', '+faststart'] * (i % 2) + [f], check=True)
m, o = tmp + '/m', tmp + '/o'
for d in (m, o): shutil.rmtree(d, ignore_errors=True)
lib = json.loads(subprocess.check_output([sys.executable, here + '/fakeios.py', schema, m] + ['2=' + n for n in names]))
print(subprocess.check_output([pixo, '-m', m, '-o', o], text=True).splitlines()[0])
text = open(o + '/films').read().splitlines(); assert text[0] == 'N7FILMS1' and text[-1] == 'end'
films = {l[5:].split('\t')[0]: l.split('\t')[1].split() for l in text if l.startswith('film ')}
sets = {l.split()[1]: l.split()[2:] for l in text if l.startswith('sets ')}
manifest = open(o + '/manifest').read()
def sps(b):
    i = b.index(b'avcC') + 4; n = struct.unpack_from('>H', b, i + 6)[0]; return b[i + 8:i + 8 + n]
def probe(f):
    s = json.loads(subprocess.check_output(['ffprobe', '-v', 'error', '-select_streams', 'v', '-show_streams', '-show_entries', 'stream', '-of', 'json', f]))['streams'][0]; return s
bad = 0; pairs = {}
for i, (size, rate, opt, want) in enumerate(KINDS):
    f = '%s/iTunes_Control/Music/%s' % (m, lib['songs'][i]['file']); got = 0 if os.path.basename(f) not in manifest else 2 if f in films else 1; w, h = map(int, size.split('x')); say = ''
    ok = got == want
    if got == 2:
        b = bytearray(open(f, 'rb').read()); real = sps(b); p = films[f]
        for at, x in zip(p[::2], p[1::2]): x = bytes.fromhex(x); b[int(at):int(at) + len(x)] = x
        g = tmp + '/small.m4v'; open(g, 'wb').write(b); s = probe(g); t = probe(f); fake = sps(b); r = sets[fake.hex()]
        # ffprobe decodes a picture, too: with the small set it complains, so only the headers count
        err = abs(s['width'] / s['height'] / (w / h) - 1)
        ok = ok and r[0] == real.hex() and (int(r[1]), int(r[2])) == (w, h) and s['level'] == 30 and s['width'] % 16 == s['height'] % 16 == 0 and s['width'] <= 720 and s['height'] <= 576 and err < .02 \
            and s['profile'] == t['profile'] and s['has_b_frames'] == t['has_b_frames'] and s.get('refs') == t.get('refs') and s.get('color_space') == t.get('color_space') and len(fake) == len(real)
        say = '-> %dx%d (%.1f %%)' % (s['width'], s['height'], 100 * err); assert pairs.setdefault(bytes(fake), real) == real
    bad += not ok; print('ok ' if ok else 'BAD', size, rate, opt[:60], 'as it is' if got == 1 else 'not taken' if not got else say)
print('%d of %d wrong' % (bad, len(KINDS))); sys.exit(bad > 0)
