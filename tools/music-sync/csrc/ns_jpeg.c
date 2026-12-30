/* ns_jpeg.c — reduced-scale JPEG decoder (see ns_jpeg.h).
 *
 * Memory for an 800x800 4:2:0 progressive cover at 1/2 scale: 15,000 blocks x (16 coefficients
 * x 2 bytes + an 8-byte nonzero map) = 600 KB, plus 240 KB of component planes and 480 KB of
 * RGB output. The nonzero map is what lets progressive refinement scans be parsed correctly
 * while the high-frequency coefficients themselves are thrown away. At 1/8 scale only DC is
 * kept, every AC scan is skipped outright, and no map is needed. */
#include "ns_jpeg.h"
#include "ns.h"
#include <string.h>

static const uint8_t ZZ[64] = {
     0,  1,  8, 16,  9,  2,  3, 10, 17, 24, 32, 25, 18, 11,  4,  5,
    12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13,  6,  7, 14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63 };

/* C8[x][u] = 4096 * C(u)/2 * cos((2x+1) u pi / 16), C(0) = 1/sqrt(2) */
static const int16_t C8[8][8] = {
    {1448, 2009, 1892, 1703, 1448, 1138, 784, 400},
    {1448, 1703, 784, -400, -1448, -2009, -1892, -1138},
    {1448, 1138, -784, -2009, -1448, 400, 1892, 1703},
    {1448, 400, -1892, -1138, 1448, 1703, -784, -2009},
    {1448, -400, -1892, 1138, 1448, -1703, -784, 2009},
    {1448, -1138, -784, 2009, -1448, -400, 1892, -1703},
    {1448, -1703, 784, 400, -1448, 2009, -1892, 1138},
    {1448, -2009, 1892, -1703, 1448, -1138, 784, -400},
};

typedef struct {
    uint16_t lut[512];          /* 9-bit lookup: (len << 8) | value; 0 = use the slow path */
    int32_t  maxcode[18], valptr[17], mincode[17];
    uint8_t  vals[256];
    bool     present;
} huff_t;

typedef struct {
    int id, h, v, tq;
    int cw, ch;                 /* component size in pixels */
    int bw, bh;                 /* stored block grid (padded to whole MCUs) */
    int bwr, bhr;               /* blocks actually covering the component (non-interleaved scans) */
    int td, ta, pred;
    int16_t *coef;              /* bw*bh*K */
    uint8_t *nz;                /* bw*bh*8, zigzag-indexed nonzero bits (progressive 1/2, 1/4 only) */
    uint8_t *plane; int pw, ph; /* reduced-scale samples */
    int16_t  scratch[64];       /* baseline: the one block being decoded */
} comp_t;

typedef struct {
    const uint8_t *p; uint32_t len, pos;
    uint32_t acc; int nbits; bool marker; bool bad;
    huff_t dc[4], ac[4];
    uint16_t qt[4][64];         /* natural order */
    comp_t c[3]; int nc;
    int W, H, hmax, vmax, mcux, mcuy;
    bool progressive, have_frame; int restart, adobe;
    int s, n, K; bool bitmap; int8_t keep[64];
    int eobrun;
    int ns, sc[4], ss, se, ah, al;
    int32_t A[8][8];            /* reduced IDCT basis for n */
    int f;                      /* extra integer box shrink applied when converting to RGB */
} jdec;

/* ---------------------------------------------------------------- bits */
static void fill(jdec *j)
{
    while (j->nbits <= 24) {
        uint32_t b = 0;
        if (!j->marker && j->pos < j->len) {
            b = j->p[j->pos];
            if (b == 0xFF) {
                uint8_t nb = j->pos + 1 < j->len ? j->p[j->pos + 1] : 0xD9;
                if (nb == 0x00) j->pos += 2;
                else { j->marker = true; b = 0; }
            } else j->pos++;
        }
        j->acc |= b << (24 - j->nbits);
        j->nbits += 8;
    }
}
static uint32_t getbits(jdec *j, int n)
{
    if (!n) return 0;
    fill(j);
    uint32_t v = j->acc >> (32 - n);
    j->acc <<= n; j->nbits -= n;
    return v;
}
static int getbit(jdec *j) { return (int)getbits(j, 1); }
static int extend(jdec *j, int s)
{
    if (!s) return 0;
    if (s > 16) { j->bad = true; return 0; }
    int v = (int)getbits(j, s);
    if (v < (1 << (s - 1))) v += 1 - (1 << s);
    return v;
}
static int hdecode(jdec *j, const huff_t *h)
{
    fill(j);
    uint16_t e = h->lut[j->acc >> 23];
    if (e) { int l = e >> 8; j->acc <<= l; j->nbits -= l; return e & 255; }
    int code = 0;
    for (int l = 1; l <= 16; l++) {
        code = (code << 1) | (int)(j->acc >> 31);
        j->acc <<= 1; j->nbits--;
        if (code <= h->maxcode[l]) {
            int idx = h->valptr[l] + code - h->mincode[l];
            return (idx >= 0 && idx < 256) ? h->vals[idx] : 0;
        }
    }
    j->bad = true;
    return 0;
}
static void build_huff(huff_t *h, const uint8_t *counts, const uint8_t *vals, int nv)
{
    memset(h, 0, sizeof *h);
    memcpy(h->vals, vals, (size_t)nv);
    int code = 0, k = 0;
    for (int l = 1; l <= 16; l++) {
        h->valptr[l] = k; h->mincode[l] = code;
        code += counts[l - 1]; k += counts[l - 1];
        h->maxcode[l] = counts[l - 1] ? code - 1 : -1;
        code <<= 1;
    }
    h->maxcode[17] = 0x7fffffff;
    code = 0; k = 0;
    for (int l = 1; l <= 9; l++) {
        for (int i = 0; i < counts[l - 1]; i++, k++, code++) {
            int shift = 9 - l, base = code << shift;
            if (base + (1 << shift) > 512 || k >= nv) continue;
            for (int f = 0; f < (1 << shift); f++) h->lut[base | f] = (uint16_t)(l << 8 | vals[k]);
        }
        code <<= 1;
    }
    h->present = true;
}

/* ---------------------------------------------------------------- coefficient access */
static inline bool nz_get(const jdec *j, const int16_t *blk, const uint8_t *nz, int k)
{
    if (j->bitmap) return (nz[k >> 3] >> (k & 7)) & 1;
    int i = j->keep[k];
    return i >= 0 && blk[i] != 0;
}
static inline void coef_set(const jdec *j, int16_t *blk, uint8_t *nz, int k, int v)
{
    int i = j->keep[k];
    if (i >= 0) blk[i] = (int16_t)v;
    if (j->bitmap && v) nz[k >> 3] |= (uint8_t)(1 << (k & 7));
}
static inline void coef_refine(const jdec *j, int16_t *blk, int k, int p1, int m1)
{
    int i = j->keep[k];
    if (i < 0) return;
    int c = blk[i];
    if ((c & p1) == 0) blk[i] = (int16_t)(c + (c >= 0 ? p1 : m1));
}


/* ---------------------------------------------------------------- reduced IDCT */
static void reduced_idct_tables(int n, int32_t A[8][8])
{
    int s = 8 / n;
    for (int jj = 0; jj < n; jj++)
        for (int u = 0; u < 8; u++) {
            int32_t sum = 0;
            for (int x = jj * s; x < jj * s + s; x++) sum += C8[x][u];
            A[jj][u] = (sum + (sum >= 0 ? s / 2 : -s / 2)) / s;
        }
}
static inline uint8_t clamp8(int v) { return (uint8_t)(v < 0 ? 0 : v > 255 ? 255 : v); }
/* dequantize the kept n x n coefficients of one block and write its n x n reduced samples */
static void idct_to_plane(jdec *j, comp_t *c, const int16_t *blk, int bx, int by)
{
    int n = j->n;
    const uint16_t *q = j->qt[c->tq & 3];
    int32_t F[8][8], tmp[8][8];
    for (int v = 0; v < n; v++)
        for (int u = 0; u < n; u++) {
            int32_t f = (int32_t)blk[v * n + u] * q[v * 8 + u];
            F[v][u] = f > 8191 ? 8191 : f < -8192 ? -8192 : f;
        }
    for (int v = 0; v < n; v++)
        for (int i = 0; i < n; i++) {
            int32_t sum = 0;
            for (int u = 0; u < n; u++) sum += j->A[i][u] * F[v][u];
            tmp[v][i] = (sum + (1 << 9)) >> 10;
        }
    for (int y = 0; y < n; y++) {
        uint8_t *row = c->plane + (size_t)(by * n + y) * c->pw + bx * n;
        for (int i = 0; i < n; i++) {
            int32_t sum = 0;
            for (int v = 0; v < n; v++) sum += j->A[y][v] * tmp[v][i];
            row[i] = clamp8(((sum + (1 << 13)) >> 14) + 128);
        }
    }
}

/* ---------------------------------------------------------------- block decoders */
static void block_baseline(jdec *j, comp_t *c, int16_t *blk, uint8_t *nz)
{
    const huff_t *dc = &j->dc[c->td], *ac = &j->ac[c->ta];
    int t = hdecode(j, dc);
    c->pred += extend(j, t);
    coef_set(j, blk, nz, 0, c->pred);
    for (int k = 1; k < 64 && !j->bad; ) {
        int rs = hdecode(j, ac), r = rs >> 4, s = rs & 15;
        if (!s) { if (r == 15) { k += 16; continue; } break; }
        k += r;
        if (k > 63) break;
        coef_set(j, blk, nz, k, extend(j, s));
        k++;
    }
}
static void block_dc_first(jdec *j, comp_t *c, int16_t *blk, uint8_t *nz)
{
    int t = hdecode(j, &j->dc[c->td]);
    c->pred += extend(j, t);
    coef_set(j, blk, nz, 0, c->pred * (1 << j->al));
}
static void block_dc_refine(jdec *j, int16_t *blk)
{
    if (getbit(j) && j->keep[0] >= 0) blk[0] = (int16_t)(blk[0] | (1 << j->al));
}
static void block_ac_first(jdec *j, comp_t *c, int16_t *blk, uint8_t *nz)
{
    if (j->eobrun) { j->eobrun--; return; }
    const huff_t *ac = &j->ac[c->ta];
    for (int k = j->ss; k <= j->se && !j->bad; ) {
        int rs = hdecode(j, ac), r = rs >> 4, s = rs & 15;
        if (!s) {
            if (r < 15) { j->eobrun = (1 << r) - 1; if (r) j->eobrun += (int)getbits(j, r); break; }
            k += 16; continue;
        }
        k += r;
        if (k > 63) break;
        coef_set(j, blk, nz, k, extend(j, s) * (1 << j->al));
        k++;
    }
}
static void block_ac_refine(jdec *j, comp_t *c, int16_t *blk, uint8_t *nz)
{
    int p1 = 1 << j->al, m1 = -1 * (1 << j->al);
    int k = j->ss;
    const huff_t *ac = &j->ac[c->ta];
    if (j->eobrun == 0) {
        for (; k <= j->se && !j->bad; k++) {
            int rs = hdecode(j, ac), r = rs >> 4, s = rs & 15, v = 0;
            if (s) v = getbit(j) ? p1 : m1;
            else if (r != 15) { j->eobrun = 1 << r; if (r) j->eobrun += (int)getbits(j, r); break; }
            do {
                if (nz_get(j, blk, nz, k)) { if (getbit(j)) coef_refine(j, blk, k, p1, m1); }
                else { if (--r < 0) break; }
                k++;
            } while (k <= j->se);
            if (v && k <= 63) coef_set(j, blk, nz, k, v);
        }
    }
    if (j->eobrun > 0) {
        for (; k <= j->se; k++)
            if (nz_get(j, blk, nz, k) && getbit(j)) coef_refine(j, blk, k, p1, m1);
        j->eobrun--;
    }
}
static void decode_block(jdec *j, comp_t *c, int bx, int by)
{
    if (bx >= c->bw || by >= c->bh) return;
    if (!j->progressive) {
        memset(c->scratch, 0, sizeof c->scratch[0] * (size_t)j->K);
        block_baseline(j, c, c->scratch, NULL);
        idct_to_plane(j, c, c->scratch, bx, by);
        return;
    }
    size_t bi = (size_t)by * c->bw + bx;
    int16_t *blk = c->coef + bi * j->K;
    uint8_t *nz = c->nz ? c->nz + bi * 8 : NULL;
    if (0) {}
    else if (j->ss == 0) { if (j->ah == 0) block_dc_first(j, c, blk, nz); else block_dc_refine(j, blk); }
    else if (j->ah == 0) block_ac_first(j, c, blk, nz);
    else block_ac_refine(j, c, blk, nz);
}

/* ---------------------------------------------------------------- scans */
static uint32_t next_marker(const jdec *j, uint32_t pos)
{
    while (pos + 1 < j->len) {
        if (j->p[pos] == 0xFF) {
            uint8_t m = j->p[pos + 1];
            if (m != 0x00 && m != 0xFF && !(m >= 0xD0 && m <= 0xD7)) return pos;
        }
        pos++;
    }
    return j->len;
}
static void do_restart(jdec *j)
{
    j->acc = 0; j->nbits = 0; j->marker = false; j->eobrun = 0;
    for (int i = 0; i < j->nc; i++) j->c[i].pred = 0;
    uint32_t pos = j->pos;
    while (pos + 1 < j->len && !(j->p[pos] == 0xFF && j->p[pos + 1] >= 0xD0 && j->p[pos + 1] <= 0xD7)) {
        if (j->p[pos] == 0xFF && j->p[pos + 1] != 0 && j->p[pos + 1] != 0xFF) break;   /* real marker: stop */
        pos++;
    }
    if (pos + 1 < j->len && j->p[pos] == 0xFF && j->p[pos + 1] >= 0xD0 && j->p[pos + 1] <= 0xD7) pos += 2;
    j->pos = pos;
}
static bool decode_scan(jdec *j)
{
    if (j->progressive && j->s == 8 && j->ss > 0) return true;        /* DC-only: skip AC scans */
    for (int i = 0; i < j->ns; i++) {
        comp_t *c = &j->c[j->sc[i]];
        bool need_dc = !j->progressive || (j->ss == 0 && j->ah == 0);
        bool need_ac = !j->progressive || j->ss > 0;
        if ((need_dc && !j->dc[c->td].present) || (need_ac && !j->ac[c->ta].present)) return false;
    }
    j->acc = 0; j->nbits = 0; j->marker = false; j->eobrun = 0; j->bad = false;
    for (int i = 0; i < j->nc; i++) j->c[i].pred = 0;
    int count = 0;
    if (j->ns == 1) {
        comp_t *c = &j->c[j->sc[0]];
        for (int by = 0; by < c->bhr; by++)
            for (int bx = 0; bx < c->bwr; bx++) {
                if (j->restart && count && count % j->restart == 0) do_restart(j);
                decode_block(j, c, bx, by);
                count++;
                if (j->bad) return false;
            }
    } else {
        for (int my = 0; my < j->mcuy; my++)
            for (int mx = 0; mx < j->mcux; mx++) {
                if (j->restart && count && count % j->restart == 0) do_restart(j);
                for (int i = 0; i < j->ns; i++) {
                    comp_t *c = &j->c[j->sc[i]];
                    for (int v = 0; v < c->v; v++)
                        for (int h = 0; h < c->h; h++)
                            decode_block(j, c, mx * c->h + h, my * c->v + v);
                }
                count++;
                if (j->bad) return false;
            }
    }
    return true;
}

/* ---------------------------------------------------------------- frame setup */
static bool setup(jdec *j, int target, uint32_t budget, ns_jpeg_alloc_fn alloc)
{
    j->hmax = j->vmax = 1;
    for (int i = 0; i < j->nc; i++) {
        if (j->c[i].h < 1 || j->c[i].h > 4 || j->c[i].v < 1 || j->c[i].v > 4) return false;
        if (j->c[i].h > j->hmax) j->hmax = j->c[i].h;
        if (j->c[i].v > j->vmax) j->vmax = j->c[i].v;
    }
    j->mcux = (j->W + 8 * j->hmax - 1) / (8 * j->hmax);
    j->mcuy = (j->H + 8 * j->vmax - 1) / (8 * j->vmax);
    for (int i = 0; i < j->nc; i++) {
        comp_t *c = &j->c[i];
        c->cw = (j->W * c->h + j->hmax - 1) / j->hmax;
        c->ch = (j->H * c->v + j->vmax - 1) / j->vmax;
        c->bwr = (c->cw + 7) / 8; c->bhr = (c->ch + 7) / 8;
        if (j->nc == 1) { c->bw = c->bwr; c->bh = c->bhr; }
        else { c->bw = j->mcux * c->h; c->bh = j->mcuy * c->v; }
    }
    int big = j->W > j->H ? j->W : j->H;
    int s = 8;
    while (s > 1 && (big + s - 1) / s < target) s >>= 1;
    for (;;) {
        int n = 8 / s, K = n * n;
        bool bitmap = j->progressive && s > 1 && s < 8;
        uint64_t blocks = 0, planes = 0;
        for (int i = 0; i < j->nc; i++) { blocks += (uint64_t)j->c[i].bw * j->c[i].bh; planes += (uint64_t)j->c[i].bw * n * j->c[i].bh * n; }
        uint64_t ow = (uint64_t)(j->W + s - 1) / s, oh = (uint64_t)(j->H + s - 1) / s;
        uint64_t big_o = ow > oh ? ow : oh, f = big_o / (uint64_t)target; if (f < 1) f = 1;
        uint64_t coefs = j->progressive ? blocks * K * 2 + (bitmap ? blocks * 8 : 0) : 0;
        uint64_t total = coefs + planes + ((ow + f - 1) / f) * ((oh + f - 1) / f) * 3 + 4096;
        if (total <= budget) { j->s = s; j->n = n; j->K = K; j->bitmap = bitmap; break; }
        if (s == 8) { ns_log("  jpeg %dx%d needs %u KB even at 1/8", j->W, j->H, (unsigned)(total >> 10)); return false; }
        s <<= 1;
    }
    for (int k = 0; k < 64; k++) {
        int p = ZZ[k], r = p >> 3, c = p & 7;
        j->keep[k] = (int8_t)((r < j->n && c < j->n) ? r * j->n + c : -1);
    }
    reduced_idct_tables(j->n, j->A);
    {
        int ow = (j->W + j->s - 1) / j->s, oh = (j->H + j->s - 1) / j->s, bo = ow > oh ? ow : oh;
        j->f = bo / target; if (j->f < 1) j->f = 1;
    }
    for (int i = 0; i < j->nc; i++) {
        comp_t *c = &j->c[i];
        size_t nb = (size_t)c->bw * c->bh;
        c->pw = c->bw * j->n; c->ph = c->bh * j->n;
        c->plane = alloc((uint32_t)((size_t)c->pw * c->ph));
        if (!c->plane) return false;
        memset(c->plane, 128, (size_t)c->pw * c->ph);
        if (!j->progressive) continue;
        c->coef = alloc((uint32_t)(nb * j->K * 2));
        if (!c->coef) return false;
        memset(c->coef, 0, nb * j->K * 2);
        if (j->bitmap) { c->nz = alloc((uint32_t)(nb * 8)); if (!c->nz) return false; memset(c->nz, 0, nb * 8); }
    }
    return true;
}

/* ---------------------------------------------------------------- output */
static void sample_rgb(const jdec *j, int x, int y, int *r, int *g, int *b)
{
    const comp_t *c0 = &j->c[0];
    int Y = c0->plane[(size_t)y * c0->pw + x];
    if (j->nc == 1) { *r = *g = *b = Y; return; }
    const comp_t *c1 = &j->c[1], *c2 = &j->c[2];
    int cb = c1->plane[(size_t)(y * c1->v / j->vmax) * c1->pw + x * c1->h / j->hmax];
    int cr = c2->plane[(size_t)(y * c2->v / j->vmax) * c2->pw + x * c2->h / j->hmax];
    if (j->adobe == 0) { *r = Y; *g = cb; *b = cr; return; }       /* Adobe RGB-coded */
    cb -= 128; cr -= 128;
    *r = Y + ((91881 * cr + 32768) >> 16);
    *g = Y - ((22554 * cb + 46802 * cr + 32768) >> 16);
    *b = Y + ((116130 * cb + 32768) >> 16);
}
static bool render(jdec *j, ns_jpeg_alloc_fn alloc, uint8_t **rgb, int *ow, int *oh)
{
    if (j->progressive)
        for (int ci = 0; ci < j->nc; ci++) {
            comp_t *c = &j->c[ci];
            for (int by = 0; by < c->bh; by++)
                for (int bx = 0; bx < c->bw; bx++)
                    idct_to_plane(j, c, c->coef + ((size_t)by * c->bw + bx) * j->K, bx, by);
        }
    int RW = (j->W + j->s - 1) / j->s, RH = (j->H + j->s - 1) / j->s, f = j->f;
    int W = (RW + f - 1) / f, H = (RH + f - 1) / f;
    uint8_t *out = alloc((uint32_t)(W * H * 3));
    if (!out) return false;
    for (int y = 0; y < H; y++)
        for (int x = 0; x < W; x++) {
            int sr = 0, sg = 0, sb = 0, cnt = 0;
            for (int yy = y * f; yy < y * f + f && yy < RH; yy++)
                for (int xx = x * f; xx < x * f + f && xx < RW; xx++) {
                    int r, g, b; sample_rgb(j, xx, yy, &r, &g, &b);
                    sr += clamp8(r); sg += clamp8(g); sb += clamp8(b); cnt++;
                }
            uint8_t *o = out + ((size_t)y * W + x) * 3;
            o[0] = (uint8_t)(sr / cnt); o[1] = (uint8_t)(sg / cnt); o[2] = (uint8_t)(sb / cnt);
        }
    *rgb = out; *ow = W; *oh = H;
    return true;
}

/* ---------------------------------------------------------------- entry */
static uint16_t be16(const uint8_t *p) { return (uint16_t)(p[0] << 8 | p[1]); }

bool ns_jpeg_decode(const uint8_t *data, uint32_t len, int target, uint32_t budget,
                    ns_jpeg_alloc_fn alloc, uint8_t **rgb, int *w, int *h, int *scale_out)
{
    if (len < 4 || data[0] != 0xFF || data[1] != 0xD8) return false;
    jdec *j = alloc(sizeof *j);
    if (!j) return false;
    memset(j, 0, sizeof *j);
    j->p = data; j->len = len; j->adobe = -1;
    uint32_t pos = 2;
    bool done = false;
    while (pos + 4 <= len && !done) {
        if (data[pos] != 0xFF) { pos = next_marker(j, pos); continue; }
        uint8_t m = data[pos + 1];
        if (m == 0xFF) { pos++; continue; }
        pos += 2;
        if (m == 0xD8 || (m >= 0xD0 && m <= 0xD7) || m == 0x01) continue;
        if (m == 0xD9) break;
        if (pos + 2 > len) break;
        uint32_t seglen = be16(data + pos);
        if (seglen < 2 || pos + seglen > len) return false;
        const uint8_t *seg = data + pos + 2; uint32_t sl = seglen - 2;
        switch (m) {
        case 0xDB: {
            uint32_t i = 0;
            while (i < sl) {
                int pq = seg[i] >> 4, tq = seg[i] & 3; i++;
                for (int k = 0; k < 64; k++) {
                    if (i + (pq ? 2 : 1) > sl) return false;
                    j->qt[tq][ZZ[k]] = pq ? be16(seg + i) : seg[i];
                    i += pq ? 2 : 1;
                }
            }
            break;
        }
        case 0xC4: {
            uint32_t i = 0;
            while (i + 17 <= sl) {
                int tc = seg[i] >> 4, th = seg[i] & 3;
                const uint8_t *counts = seg + i + 1;
                int total = 0;
                for (int l = 0; l < 16; l++) total += counts[l];
                if (total > 256 || i + 17 + total > sl) return false;
                build_huff(tc ? &j->ac[th] : &j->dc[th], counts, seg + i + 17, total);
                i += 17 + (uint32_t)total;
            }
            break;
        }
        case 0xC0: case 0xC1: case 0xC2: {
            if (sl < 6 || seg[0] != 8 || j->have_frame) return false;
            j->progressive = (m == 0xC2);
            j->H = be16(seg + 1); j->W = be16(seg + 3); j->nc = seg[5];
            if ((j->nc != 1 && j->nc != 3) || sl < 6u + 3u * j->nc || j->W <= 0 || j->H <= 0) return false;
            for (int i = 0; i < j->nc; i++) {
                j->c[i].id = seg[6 + 3 * i]; j->c[i].h = seg[7 + 3 * i] >> 4; j->c[i].v = seg[7 + 3 * i] & 15; j->c[i].tq = seg[8 + 3 * i] & 3;
            }
            if (!setup(j, target, budget, alloc)) return false;
            j->have_frame = true;
            break;
        }
        case 0xC3: case 0xC5: case 0xC6: case 0xC7: case 0xC9: case 0xCA: case 0xCB: case 0xCD: case 0xCE: case 0xCF:
            return false;                                         /* lossless / hierarchical / arithmetic */
        case 0xDD: if (sl >= 2) j->restart = be16(seg); break;
        case 0xEE: if (sl >= 12 && !memcmp(seg, "Adobe", 5)) j->adobe = seg[11]; break;
        case 0xDA: {
            if (!j->have_frame || sl < 1) return false;
            j->ns = seg[0];
            if (j->ns < 1 || j->ns > 3 || sl < 4u + 2u * j->ns) return false;
            for (int i = 0; i < j->ns; i++) {
                int id = seg[1 + 2 * i], tables = seg[2 + 2 * i], ci = -1;
                for (int k = 0; k < j->nc; k++) if (j->c[k].id == id) ci = k;
                if (ci < 0) return false;
                j->sc[i] = ci; j->c[ci].td = tables >> 4 & 3; j->c[ci].ta = tables & 3;
            }
            const uint8_t *t = seg + 1 + 2 * j->ns;
            j->ss = t[0]; j->se = t[1]; j->ah = t[2] >> 4; j->al = t[2] & 15;
            if (j->se > 63 || j->ss > j->se || j->al > 13) return false;
            if (!j->progressive) { j->ss = 0; j->se = 63; j->ah = j->al = 0; }
            j->pos = pos + seglen;
            if (!decode_scan(j)) return false;
            pos = next_marker(j, j->pos);
            continue;
        }
        default: break;
        }
        pos += seglen;
    }
    if (!j->have_frame) return false;
    if (scale_out) *scale_out = j->s;
    return render(j, alloc, rgb, w, h);
}
