#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""gen.py [--main FILE] OUT.c MBXR.c [MBXR.c ...] -- a standalone replay of the MBX
rasterizer: each nano7_mbxr.c given (old, new, ...) contributes its
rasterizer as variant v0, v1, ...; main() replays dumped scenes
(NANO7_MBXR_SCENES) through every variant, checks the frame and depth buffer
against the dump bit for bit, and times them.  --main swaps in another
driver (rastertest.inc: random triangles, old vs new)."""
import re, sys
args = sys.argv[1:]
main_inc = __file__.replace('gen.py', 'main.inc')
if args[0] == '--main':
    main_inc, args = args[1], args[2:]
out, srcs = args[0], args[1:]
def cut(s, a, b): return s[s.index(a):s.index(b)]
first = open(srcs[0]).read()
parts = [r'''#include <stdint.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <time.h>
#define MIN(a,b) ((a)<(b)?(a):(b))
#define MAX(a,b) ((a)>(b)?(a):(b))
#define ARRAY_SIZE(a) (sizeof(a)/sizeof((a)[0]))
#define ROUND_UP(n,d) (((n)+(d)-1)/(d)*(d))
#define MIP_MAX 12
#define g_new(t,n) ((t*)calloc((n),sizeof(t)))
#define g_new0(t,n) ((t*)calloc((n),sizeof(t)))
#define g_free free
typedef struct { uint32_t w[3]; } MbxTex;
typedef struct { uint64_t frags; } MbxrStats;
typedef struct MbxR {
    uint32_t *fb; float *zb; MbxrStats st; int probe_x, probe_y;
    uint64_t frames, dbg_frame; MbxTex texs[256]; uint8_t *fbw; bool fb_dep;
} MbxR;
''']
for m in re.finditer(r'^#define (ISP_|ATEST_|FOG_RGB|TEX_)\w*.*$', first, re.M):
    parts.append(m.group(0))
parts.append(cut(first, 'typedef struct MbxVtx {', '} MbxTri;') + '} MbxTri;\n')
parts.append(cut(srcs[-1] and open(srcs[-1]).read(), 'typedef struct HostTex {', '} HostTex;') + '} HostTex;\n')
parts.append('static uint32_t ldl_le_p(const void *p) { uint32_t v; memcpy(&v, p, 4); return v; }')
parts.append('static uint32_t lduw_le_p(const void *p) { uint16_t v; memcpy(&v, p, 2); return v; }')
_t = open(srcs[-1]).read()
parts.append(cut(_t, 'static inline uint32_t x4', 'static unsigned twiddle('))
names = set()
for k, p in enumerate(srcs):
    s = open(p).read()
    start = min(s.index(m) for m in ('static inline float edge(', '/*\n * Speed on the touch 4')
                if m in s)
    body = s[start:s.index('/* the host copy of scene texture idx')]
    body = re.sub(r'^#define (TEX_TIE_BIAS|SUBPIX|LAYER0_DOT3)\b.*$', '', body, flags=re.M)
    fns = set(re.findall(r'^static (?:inline )?[\w ]+?\**\b(\w+)\(', body, re.M))
    fns |= set(re.findall(r'^typedef struct (\w+)', body, re.M))
    fns |= set(re.findall(r'^} (\w+);', body, re.M))
    fns |= {'TEX_ENV_K'}
    # static tables too, so each variant initializes its own
    fns |= set(re.findall(r'^static (?:const )?\w+ \**(\w+)(?:\[| =|;)', body, re.M))
    for f in sorted(fns, key=len, reverse=True):
        body = re.sub(r'\b' + f + r'\b', 'v%d_%s' % (k, f), body)
    parts.append(body)
for nm, val in (('TEX_TIE_BIAS', '1e-4f'), ('SUBPIX', '16'), ('LAYER0_DOT3', '(1u << 13)')):
    parts.insert(1, '#define %s %s' % (nm, val))
parts.append('typedef void (*RasterFn)(MbxR *, const MbxTri *, const HostTex *, const HostTex *, int, int);')
parts.append('static RasterFn variants[] = { %s };' % ', '.join('v%d_raster' % k for k in range(len(srcs))))
parts.append(open(main_inc).read())
open(out, 'w').write('\n'.join(parts))
