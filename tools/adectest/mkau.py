#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""mkau.py IN.m4a OUT.au: the raw access units of an AAC or Apple Lossless file, for adectest"""
import json, struct, subprocess, sys
src, dst = sys.argv[1:3]
j = json.loads(subprocess.check_output(['ffprobe', '-v', 'error', '-select_streams', 'a:0', '-show_streams',
    '-show_packets', '-show_data_hash', 'crc32', '-of', 'json', src]))
s = j['streams'][0]; data = open(src, 'rb').read(); depth = pb = mb = kb = 0; rate = int(s['sample_rate'])
if s['codec_name'] == 'alac':
    i = data.index(b'alac', data.index(b'alac', data.index(b'stsd')) + 4) + 8   # the 'alac' box inside the sample entry
    depth, pb, mb, kb = data[i + 5:i + 9]
with open(dst, 'wb') as f:
    f.write(struct.pack('<8I', {'aac': 1, 'alac': 2}[s['codec_name']], rate, depth, pb, mb, kb, 0, 0))
    for p in j['packets']:
        o, n = int(p['pos']), int(p['size']); f.write(struct.pack('<I', n) + data[o:o + n])
print(dst, s['codec_name'], rate, len(j['packets']), 'units', depth, pb, mb, kb)
