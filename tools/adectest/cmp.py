#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""cmp.py OURS.pcm IN.m4a [SKIP]: compare s16 PCM with ffmpeg's decoder (all of its output, priming included; SKIP samples dropped)"""
import subprocess, sys
import numpy as np
a = np.fromfile(sys.argv[1], '<i2').astype(int)
r = np.frombuffer(subprocess.check_output(['ffmpeg', '-v', 'error', '-flags2', '+skip_manual', '-ignore_editlist', '1', '-i', sys.argv[2],
    '-map', '0:a:0', '-f', 's16le', '-']), '<i2').astype(int)
r = r[int(sys.argv[3]) if len(sys.argv) > 3 else 0:]
n = min(len(a), len(r)); d = a[:n] - r[:n]
sig = np.sqrt((r[:n] ** 2.).mean()); e = np.sqrt((d ** 2.).mean())
print(sys.argv[1].split('/')[-1], 'samples', len(a), 'ref', len(r), 'max diff', abs(d).max(), 'rms diff %.3f' % e,
      'equal' if not d.any() and len(a) == len(r) else 'SNR %.1f dB' % (20 * np.log10(sig / max(e, 1e-9))))
