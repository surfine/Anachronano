#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""gen.py OLD_DIR NEW_DIR OUT_DIR -- write blit.c and mbx.c: the old and new
blitter / texture fetch side by side on random input (see difftest.sh)."""
import re, sys, os
here = os.path.dirname(os.path.abspath(__file__))
old_dir, new_dir, out = sys.argv[1:4]
rd = lambda p: open(p).read()
def cut(s, a, b): return s[s.index(a):s.index(b)]
# blitter: everything from the first helper to the layout logger
od, nd = rd(old_dir + '/nano7_disp.c'), rd(new_dir + '/nano7_disp.c')
first = lambda s: min(s.index(k) for k in ('static inline uint32_t disp_ld', 'static bool disp_src_fmt_ok') if k in s)
o = od[first(od):od.index('/* Log all layer')].replace('disp_', 'old_')
n = nd[first(nd):nd.index('/* Log all layer')].replace('disp_', 'new_')
# the new one again without its NEON rows, as the reference for the RGB565 path
r = re.sub(r'__ARM_NEON(?:__)?', 'NO_NEON', nd[first(nd):nd.index('/* Log all layer')].replace('disp_', 'ref_'))
r = re.sub(r'\bDisp(Fir|Fac|FacV|Row|Col)\b', r'Ref\1', r)
head = rd(here + '/blit_head.h').replace('/* LATE: DispLate, from the new source */\n',
                                         cut(nd, '#define LATE_ROWS', 'typedef struct Nano7DispState'))
open(out + '/blit.c', 'w').write(head + o + n + r + rd(here + '/blit_main.inc'))
# texture fetch
om, nm = rd(old_dir + '/nano7_mbxr.c'), rd(new_dir + '/nano7_mbxr.c')
structs = cut(om, 'typedef struct MbxVtx {', '} MbxTri;') + '} MbxTri;\n'
host = cut(nm, 'typedef struct HostTex {', '} HostTex;') + '} HostTex;\n'
names = ['tex_wrap', 'sample_level', 'sample', 'edge_d', 'uv_at', 'tex_fetch', 'uv_pre', 'UvPre',
         'tw_spread', 'tw_spread_init', 'twiddle_fast', 'tex_texel']
def ren(src, p):
    for k in names:
        src = re.sub(r'\b' + k + r'\b', p + k, src)
    return src
def tex_part(m):
    start = '/* twiddle() by table' if '/* twiddle() by table' in m else 'static inline int tex_wrap'
    return cut(m, start, '/*\n * Coverage (Session 67)')
o = ren(tex_part(om), 'old_')
n = ren(tex_part(nm), 'new_')
if 'byte_f[' in n:      # the byte -> float table raster() fills in unorm8_init()
    n = ('static float byte_f[256];\n__attribute__((constructor)) static void byte_f_init(void)'
         ' { for (int i = 0; i < 256; i++) byte_f[i] = i; }\n') + n
open(out + '/mbx.c', 'w').write(rd(here + '/mbx_head.h') + structs + host + o + n + rd(here + '/mbx_main.inc'))
