/* ns_png.c — streaming PNG decoder for cover thumbnails.
 *
 * Inflates IDAT with miniz's tinfl into a 32 KB wrapping window, rebuilds one scanline at a
 * time (only the previous line is kept for unfiltering), converts it to RGB (alpha composited
 * on black) and hands each row to a callback. Memory: ~45 KB + two scanlines, whatever the
 * image size. Non-interlaced only; interlaced PNGs return false (caller may fall back). */
#include "ns_png.h"
#include "ns.h"
#include <string.h>

#include "miniz.h"      /* built with -DMINIZ_NO_STDIO -DMINIZ_NO_TIME -DMINIZ_NO_ARCHIVE_APIS -DMINIZ_NO_ZLIB_APIS -DMINIZ_NO_MALLOC */

static uint32_t be32(const uint8_t *p) { return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3]; }

typedef struct {
    int w, h, depth, ctype, bpp_bits, chans;
    uint32_t stride;                 /* bytes per scanline without the filter byte */
    uint8_t *cur, *prev;             /* scanline buffers (stride + 1, filter byte first) */
    uint32_t fill; int y;
    uint8_t plte[256][3]; uint8_t trns_pal[256]; int ntrns; uint16_t trns_key[3]; bool have_key;
    uint8_t *rgb;                    /* w*3 output row */
    ns_png_row_fn cb; void *user;
    bool bad;
} pngd;

static uint8_t paeth(int a, int b, int c)
{
    int p = a + b - c, pa = p > a ? p - a : a - p, pb = p > b ? p - b : b - p, pc = p > c ? p - c : c - p;
    return (uint8_t)((pa <= pb && pa <= pc) ? a : pb <= pc ? b : c);
}

static int sample(const pngd *d, const uint8_t *row, int x, int ch)
{
    if (d->depth == 16) return row[(x * d->chans + ch) * 2];                     /* high byte */
    if (d->depth == 8) return row[x * d->chans + ch];
    int per = 8 / d->depth, byte = row[x / per], shift = (per - 1 - x % per) * d->depth;
    return (byte >> shift) & ((1 << d->depth) - 1);
}

static void emit_row(pngd *d)
{
    const uint8_t *row = d->cur + 1;
    int maxv = d->ctype == 3 ? 255 : (d->depth >= 8 ? 255 : (1 << d->depth) - 1);
    for (int x = 0; x < d->w; x++) {
        int r, g, b, a = 255;
        switch (d->ctype) {
        case 0: { int v = sample(d, row, x, 0); if (d->have_key && v == d->trns_key[0]) a = 0; r = g = b = v * 255 / maxv; break; }
        case 2: r = sample(d, row, x, 0); g = sample(d, row, x, 1); b = sample(d, row, x, 2);
                if (d->have_key && r == d->trns_key[0] && g == d->trns_key[1] && b == d->trns_key[2]) a = 0; break;
        case 3: { int i = sample(d, row, x, 0); r = d->plte[i][0]; g = d->plte[i][1]; b = d->plte[i][2]; if (i < d->ntrns) a = d->trns_pal[i]; break; }
        case 4: r = g = b = sample(d, row, x, 0); a = sample(d, row, x, 1); break;
        default: r = sample(d, row, x, 0); g = sample(d, row, x, 1); b = sample(d, row, x, 2); a = sample(d, row, x, 3); break;
        }
        uint8_t *o = d->rgb + 3 * x;
        o[0] = (uint8_t)(r * a / 255); o[1] = (uint8_t)(g * a / 255); o[2] = (uint8_t)(b * a / 255);
    }
    d->cb(d->user, d->y, d->rgb);
}

static void unfilter(pngd *d)
{
    uint8_t *c = d->cur + 1; const uint8_t *p = d->prev + 1;
    int f = d->cur[0], bpp = (d->bpp_bits + 7) / 8;
    uint32_t n = d->stride;
    switch (f) {
    case 0: break;
    case 1: for (uint32_t i = (uint32_t)bpp; i < n; i++) c[i] = (uint8_t)(c[i] + c[i - bpp]); break;
    case 2: for (uint32_t i = 0; i < n; i++) c[i] = (uint8_t)(c[i] + p[i]); break;
    case 3: for (uint32_t i = 0; i < n; i++) c[i] = (uint8_t)(c[i] + (((i >= (uint32_t)bpp ? c[i - bpp] : 0) + p[i]) >> 1)); break;
    case 4: for (uint32_t i = 0; i < n; i++) c[i] = (uint8_t)(c[i] + paeth(i >= (uint32_t)bpp ? c[i - bpp] : 0, p[i], i >= (uint32_t)bpp ? p[i - bpp] : 0)); break;
    default: d->bad = true; break;
    }
}

static void feed(pngd *d, const uint8_t *data, size_t n)
{
    while (n && d->y < d->h && !d->bad) {
        uint32_t want = d->stride + 1 - d->fill;
        uint32_t take = n < want ? (uint32_t)n : want;
        memcpy(d->cur + d->fill, data, take);
        d->fill += take; data += take; n -= take;
        if (d->fill == d->stride + 1) {
            unfilter(d);
            if (d->bad) return;
            emit_row(d);
            uint8_t *t = d->prev; d->prev = d->cur; d->cur = t;
            d->fill = 0; d->y++;
        }
    }
}

bool ns_png_info(const uint8_t *data, uint32_t len, int *w, int *h)
{
    static const uint8_t sig[8] = {0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a};
    if (len < 33 || memcmp(data, sig, 8) || memcmp(data + 12, "IHDR", 4)) return false;
    *w = (int)be32(data + 16); *h = (int)be32(data + 20);
    return *w > 0 && *h > 0 && *w <= 8000 && *h <= 8000;
}

bool ns_png_decode(const uint8_t *data, uint32_t len, ns_png_alloc_fn alloc, ns_png_row_fn cb, void *user)
{
    int w, h;
    if (!ns_png_info(data, len, &w, &h)) return false;
    pngd *d = alloc(sizeof *d);
    tinfl_decompressor *inf = alloc(sizeof *inf);
    uint8_t *window = alloc(TINFL_LZ_DICT_SIZE);
    if (!d || !inf || !window) return false;
    memset(d, 0, sizeof *d);
    d->w = w; d->h = h; d->depth = data[24]; d->ctype = data[25];
    if (data[28] != 0) return false;                                  /* interlaced */
    switch (d->ctype) { case 0: d->chans = 1; break; case 2: d->chans = 3; break; case 3: d->chans = 1; break;
                        case 4: d->chans = 2; break; case 6: d->chans = 4; break; default: return false; }
    if (!(d->depth == 1 || d->depth == 2 || d->depth == 4 || d->depth == 8 || d->depth == 16)) return false;
    if ((d->ctype == 2 || d->ctype == 4 || d->ctype == 6) && d->depth < 8) return false;
    d->bpp_bits = d->chans * d->depth;
    d->stride = (uint32_t)(((uint64_t)w * d->bpp_bits + 7) / 8);
    d->cur = alloc(d->stride + 1); d->prev = alloc(d->stride + 1); d->rgb = alloc((uint32_t)w * 3);
    if (!d->cur || !d->prev || !d->rgb) return false;
    memset(d->prev, 0, d->stride + 1);
    d->cb = cb; d->user = user;
    tinfl_init(inf);
    size_t out_pos = 0;
    uint32_t pos = 8;
    bool done = false;
    while (pos + 12 <= len && !done && !d->bad) {
        uint32_t clen = be32(data + pos);
        const uint8_t *type = data + pos + 4, *body = data + pos + 8;
        if (clen > len - pos - 12) return false;
        if (!memcmp(type, "PLTE", 4)) {
            for (uint32_t i = 0; i < clen / 3 && i < 256; i++) memcpy(d->plte[i], body + 3 * i, 3);
        } else if (!memcmp(type, "tRNS", 4)) {
            if (d->ctype == 3) { d->ntrns = clen > 256 ? 256 : (int)clen; memcpy(d->trns_pal, body, (size_t)d->ntrns); }
            else if (d->ctype == 0 && clen >= 2) { d->trns_key[0] = (uint16_t)(d->depth == 16 ? body[0] : body[1]); d->have_key = true; }
            else if (d->ctype == 2 && clen >= 6) { for (int k = 0; k < 3; k++) d->trns_key[k] = (uint16_t)(d->depth == 16 ? body[2 * k] : body[2 * k + 1]); d->have_key = true; }
        } else if (!memcmp(type, "IDAT", 4)) {
            const uint8_t *in = body; size_t in_left = clen;
            for (;;) {
                size_t in_bytes = in_left, out_bytes = TINFL_LZ_DICT_SIZE - out_pos;
                tinfl_status st = tinfl_decompress(inf, in, &in_bytes, window, window + out_pos, &out_bytes,
                                                   TINFL_FLAG_PARSE_ZLIB_HEADER | TINFL_FLAG_HAS_MORE_INPUT);
                in += in_bytes; in_left -= in_bytes;
                if (out_bytes) feed(d, window + out_pos, out_bytes);
                out_pos = (out_pos + out_bytes) & (TINFL_LZ_DICT_SIZE - 1);
                if (st == TINFL_STATUS_DONE) { done = true; break; }
                if (st < 0 && st != TINFL_STATUS_NEEDS_MORE_INPUT) { d->bad = true; break; }
                if (st == TINFL_STATUS_NEEDS_MORE_INPUT && in_left == 0) break;
                if (d->bad) break;
            }
        } else if (!memcmp(type, "IEND", 4)) break;
        pos += 12 + clen;
    }
    return !d->bad && d->y == d->h;
}
