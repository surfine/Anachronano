#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""texgen.py OLD.c NEW.c OUT.c -- eager texture loader (old) vs lazy loader +
tex_texel (new) over a fake GPU address space with unmapped pages."""
import re, sys
old, new, out = (open(sys.argv[1]).read(), open(sys.argv[2]).read(), sys.argv[3])
def cut(s, a, b): return s[s.index(a):s.index(b)]
def ren(src, p, names):
    for k in sorted(names, key=len, reverse=True):
        src = re.sub(r'\b' + k + r'\b', p + k, src)
    return src
common = cut(new, 'static inline uint32_t x4', '/*\n * PVRTC')
common += cut(new, 'static bool mbxr_tex_params', 'static inline uint32_t x4')
o = cut(old, 'static bool load_tex(MbxR', '/* ------------------------------------------------------------------ */\n/* rasterizer')
n = cut(new, 'static bool load_tex_lazy(', '/* ------------------------------------------------------------------ */\n/* rasterizer')
n += cut(new, '/* twiddle() by table', '/* texel index along one axis')

# OLD took a texture with bit 12 of word 0 set for twiddled, also when it has a
# row length (load_tex in nano7_mbxr.c says why that is wrong): the reference
# gets the right rule, the rest of it stays as it was
o, k = re.subn(r'bool strided = .*?;', 'bool strided = s8 != 0;', o, count=1,
               flags=re.S)
assert k == 1
o = ren(o, 'old_', ['load_tex'])
n = ren(n, 'new_', ['load_tex'])
hdr = r'''
#include <stdint.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#define MIN(a,b) ((a)<(b)?(a):(b))
#define MAX(a,b) ((a)>(b)?(a):(b))
#define MIP_MAX 12
#define MBXR_INLINE inline
#define g_new(t,n) ((t*)calloc((n),sizeof(t)))
#define g_new0(t,n) ((t*)calloc((n),sizeof(t)))
#define g_malloc(n) malloc(n)
#define g_malloc0(n) calloc(1,(n))
#define g_free free
#define g_autofree __attribute__((cleanup(afree)))
static void afree(void *p){ free(*(void**)p); }
static uint32_t ldl_le_p(const void*p){ uint32_t v; memcpy(&v,p,4); return v;}
static uint32_t lduw_le_p(const void*p){ uint16_t v; memcpy(&v,p,2); return v;}
typedef struct { uint32_t w[3]; } MbxTex;
typedef struct { bool stats; uint64_t frames, dbg_frame; } MbxR;
static void warn_once(MbxR *r, unsigned b, const char *f, uint32_t v) {}
#define TEX_FMT(w0) (((w0) >> 12) & 0x1d)
#define TEX_PVRTC (1u << 17)
#define TEX_BILINEAR (1u << 31)
#define TEX_MIP_LINEAR (1u << 30)
#define TEX_MIP_NEAREST (1u << 29)
#define TEX_CLAMP_S (1u << 31)
#define TEX_CLAMP_T (1u << 29)
/* fake GPU memory: VA = PA, 32 MB, some pages unmapped */
#define VMEM (32u << 20)
static uint8_t *vm; static uint8_t unmapped[VMEM >> 12];
static bool mmu_pa(const uint32_t *core, uint32_t va, uint32_t *pa)
{ if (va >= VMEM || unmapped[va >> 12]) return false; *pa = va; return true; }
static const uint8_t *ram_page(uint32_t pa) { return vm + (pa & ~0xfffu); }
static bool gpu_rw(const uint32_t *core, uint32_t va, void *buf, uint32_t len, bool w)
{ uint8_t *p = buf; while (len) { uint32_t pa, n = MIN(len, 0x1000 - (va & 0xfff));
  if (!mmu_pa(core, va, &pa)) return false; memcpy(p, vm + pa, n); va += n; p += n; len -= n; } return true; }
static bool load_tex_pvrtc(MbxR *r, const uint32_t *c, const MbxTex *t, struct HostTex *h) { return false; }
'''
host = cut(new, 'typedef struct HostTex {', '} HostTex;') + '} HostTex;\n'
hdr = hdr.replace('struct HostTex *h', 'void *h')
main = r'''
static uint32_t rs = 99; static uint32_t rnd(void){ rs^=rs<<13; rs^=rs>>17; rs^=rs<<5; return rs; }
int main(void)
{
    static const unsigned fmts[] = { 0x19, 0x05, 0x09, 0x01, 0x11, 0x15 };
    long texels = 0, bad = 0, both_fail = 0, cases = 0, lin = 0, rects = 0, rtex = 0;
    tw_spread_init(); vm = malloc(VMEM); for (uint32_t i = 0; i < VMEM; i++) vm[i] = rnd();
    for (int t = 0; t < 3000; t++) {
        memset(unmapped, 0, sizeof unmapped);
        if (rnd() % 2 == 0) for (int k = 0; k < 400; k++) unmapped[rnd() % (VMEM >> 12)] = 1;
        MbxTex tx; unsigned f = fmts[rnd() % 6], lw = rnd() % 9, lh = rnd() % 9;
        tx.w[0] = (lw << 24) | (lh << 20) | ((f & 0x1c) << 12) | (rnd() & 1 ? 1u << 12 : 0) | (rnd() & 1) | (rnd() & (1u<<31|1u<<29));
        uint32_t va = (rnd() % (VMEM / 2)) & ~127u;
        tx.w[1] = (va >> 7) | ((rnd() % 2 == 0) ? (1 + rnd() % 0x7f) << 18 : 0) | (rnd() & 1 ? TEX_BILINEAR : 0) |
                  (rnd() % 4 == 0 ? TEX_MIP_NEAREST : 0);
        tx.w[2] = rnd();
        MbxR r = { 0 }; r.dbg_frame = ~0ull;
        HostTex a, b; memset(&a, 0, sizeof a); memset(&b, 0, sizeof b);
        bool oa = old_load_tex(&r, NULL, &tx, &a), ob = new_load_tex(&r, NULL, &tx, &b);
        cases++;
        if (oa != ob) { bad++; if (bad < 5) printf("load result differs t=%d %d %d\n", t, oa, ob); continue; }
        if (!oa) { both_fail++; continue; }
        lin += !b.twid;
        if (a.w != b.w || a.h != b.h || a.nlev != b.nlev || a.mip != b.mip || a.linear != b.linear ||
            a.clamp_s != b.clamp_s || a.clamp_t != b.clamp_t || memcmp(a.key, b.key, 12)) { bad++; printf("header differs t=%d\n", t); continue; }
        for (unsigned l = 0; l < a.nlev; l++)
            for (unsigned y = 0; y < (1u << a.lh[l]); y++)
                for (unsigned x = 0; x < (1u << a.lw[l]); x++) {
                    uint32_t e = a.texel[a.off[l] + (y << a.lw[l]) + x], z = tex_texel(&b, l, x, y);
                    texels++; if (e != z) { bad++; if (bad < 5) printf("texel differs t=%d l%u (%u,%u) %08x %08x\n", t, l, x, y, e, z); }
                }
        for (int k = 0; k < 6; k++) {       /* rectangles: tex_rect() */
            unsigned l = rnd() % b.nlev, W = 1u << b.lw[l], H = 1u << b.lh[l];
            unsigned x0 = rnd() % W, y0 = rnd() % H, w = 1 + rnd() % (W - x0), h = 1 + rnd() % (H - y0);
            if (k == 0) { x0 = y0 = 0; w = W; h = H; }
            uint32_t *d = malloc((w * h + 1) * 4); d[w * h] = 0x5a5aa5a5;
            tex_rect(&b, l, x0, y0, w, h, d); rects++;
            for (unsigned y = 0; y < h; y++) for (unsigned x = 0; x < w; x++) {
                uint32_t e = tex_texel(&b, l, x0 + x, y0 + y); rtex++;
                if (d[y * w + x] != e) { bad++; if (bad < 9) printf("rect differs t=%d l%u %u,%u %ux%u at (%u,%u) bpp %u twid %d: %08x %08x\n", t, l, x0, y0, w, h, x, y, b.bpp, b.twid, d[y * w + x], e); }
            }
            if (d[w * h] != 0x5a5aa5a5) { bad++; printf("rect writes past the end t=%d\n", t); }
            free(d);
        }
        free(a.texel); free(b.pg);
    }
    printf("%ld textures (%ld linear, %ld fail in both), %ld texels, %ld rectangles of %ld texels, %ld mismatches\n", cases, lin, both_fail, texels, rects, rtex, bad);
    return bad != 0;
}
'''
body = ren(n, '', [])
open(out, 'w').write(hdr + host + common + o + n.replace('static MBXR_INLINE', 'static inline') + main)
