/*
 * nano7_film.h -- a picture of a film (Y, and Cb Cr for every 2 x 2 pixels) as
 * the LCD controller puts it on the panel: scaled, in RGB, turned.
 *
 * A straight line between two pixels each way; the controller has taps for
 * more of them.  Colours: BT.601, 16..235.  With and without NEON the same
 * result (tools/native-run/lcdtest/filmtest.c).
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef NANO7_FILM_H
#define NANO7_FILM_H

#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#if (defined(__ARM_NEON__) || defined(__ARM_NEON)) && !defined(FILM_PLAIN)
#include <arm_neon.h>
#define FILM_NEON 1
#endif

#define FILM_MAX    1024                /* longest row, there and here */
#define FILM_STRIP  16                  /* rows turned at a time */

typedef struct Film {
    const uint8_t *y, *c;               /* the planes */
    unsigned line;                      /* bytes from row to row, in both */
    unsigned sx, sy, sw, sh;            /* the part shown */
    unsigned w, h;                      /* its size, before it is turned */
    uint32_t xs, ys;                    /* step for a pixel, 16.16 */
    uint32_t top;                       /* bits 31:24 of every pixel */
} Film;

/* eight pixels of a row: where the left ones are, from at on, how much of the
 * right one goes in (of 128) */
typedef struct FilmTap {
    uint16_t at;
    uint8_t l[8], f[8];
} FilmTap;

static inline int32_t film_clip(int32_t p, int32_t max)
{
    return p < 0 ? 0 : p > max ? max : p;
}

/* taps for n pixels: the first at p, step apart, in a row of len */
static inline void film_taps(FilmTap *t, unsigned n, int32_t p, uint32_t step,
                             unsigned len)
{
    int32_t max = (len - 1) << 16;

    for (unsigned i = 0; i < n; i += 8, t++) {
        for (unsigned k = 0; k < 8; k++, p += step) {
            int32_t q = film_clip(p, max);

            if (!k) {
                t->at = q >> 16;
            }
            t->l[k] = (q >> 16) - t->at;
            t->f[k] = q >> 9 & 127;
        }
    }
}

/* o = a and b, f / 128 of the latter; n: up to 15 more are written */
static inline void film_rows(uint8_t *o, const uint8_t *a, const uint8_t *b,
                             unsigned f, unsigned n)
{
#ifdef FILM_NEON
    uint8x8_t l = vdup_n_u8(128 - f), r = vdup_n_u8(f);

    for (unsigned i = 0; i < n; i += 16) {
        uint8x16_t x = vld1q_u8(a + i), y = vld1q_u8(b + i);

        __builtin_prefetch(a + i + 128);
        __builtin_prefetch(b + i + 128);
        vst1q_u8(o + i, vcombine_u8(
            vrshrn_n_u16(vmlal_u8(vmull_u8(vget_low_u8(x), l),
                                  vget_low_u8(y), r), 7),
            vrshrn_n_u16(vmlal_u8(vmull_u8(vget_high_u8(x), l),
                                  vget_high_u8(y), r), 7)));
    }
#else
    for (unsigned i = 0; i < n; i++) {
        o[i] = (a[i] * (128 - f) + b[i] * f + 64) >> 7;
    }
#endif
}

/* the same with Cb and Cr taken apart: n of each */
static inline void film_rows2(uint8_t *u, uint8_t *v, const uint8_t *a,
                              const uint8_t *b, unsigned f, unsigned n)
{
#ifdef FILM_NEON
    uint8x8_t l = vdup_n_u8(128 - f), r = vdup_n_u8(f);

    for (unsigned i = 0; i < n; i += 8) {
        uint8x8x2_t x = vld2_u8(a + i * 2), y = vld2_u8(b + i * 2);

        __builtin_prefetch(a + i * 2 + 128);
        __builtin_prefetch(b + i * 2 + 128);
        vst1_u8(u + i, vrshrn_n_u16(vmlal_u8(vmull_u8(x.val[0], l),
                                             y.val[0], r), 7));
        vst1_u8(v + i, vrshrn_n_u16(vmlal_u8(vmull_u8(x.val[1], l),
                                             y.val[1], r), 7));
    }
#else
    for (unsigned i = 0; i < n; i++) {
        u[i] = (a[i * 2] * (128 - f) + b[i * 2] * f + 64) >> 7;
        v[i] = (a[i * 2 + 1] * (128 - f) + b[i * 2 + 1] * f + 64) >> 7;
    }
#endif
}

/* n pixels of a row that has its last one twice */
static inline void film_across(uint8_t *o, const uint8_t *in, const FilmTap *t,
                               unsigned n)
{
    for (unsigned i = 0; i < n; i += 8, o += 8, t++) {
#ifdef FILM_NEON
        uint8x16_t a = vld1q_u8(in + t->at), b = vld1q_u8(in + t->at + 16);
        uint8x8x4_t x = { { vget_low_u8(a), vget_high_u8(a),
                            vget_low_u8(b), vget_high_u8(b) } };
        uint8x8_t l = vld1_u8(t->l), f = vld1_u8(t->f);
        uint16x8_t s = vmull_u8(vtbl4_u8(x, l), vsub_u8(vdup_n_u8(128), f));

        s = vmlal_u8(s, vtbl4_u8(x, vadd_u8(l, vdup_n_u8(1))), f);
        vst1_u8(o, vrshrn_n_u16(s, 7));
#else
        for (unsigned k = 0; k < 8; k++) {
            const uint8_t *p = in + t->at + t->l[k];

            o[k] = (p[0] * (128 - t->f[k]) + p[1] * t->f[k] + 64) >> 7;
        }
#endif
    }
}

/* n pixels, one Cb and Cr for two of them -> top | RRGGBB; up to 15 more */
static inline void film_rgb(uint32_t *o, const uint8_t *y, const uint8_t *u,
                            const uint8_t *v, unsigned n, uint32_t top)
{
#ifdef FILM_NEON
    const uint8x8_t lo = vdup_n_u8(16), hi = vdup_n_u8(240);
    const uint8x8_t white = vdup_n_u8(235), ky = vdup_n_u8(149);
    const uint8x8_t a = vdup_n_u8(top >> 24);
    const int16x8_t mid = vdupq_n_s16(128);

    for (unsigned i = 0; i < n; i += 16) {
        uint8x8_t cu = vmin_u8(vmax_u8(vld1_u8(u + i / 2), lo), hi);
        uint8x8_t cv = vmin_u8(vmax_u8(vld1_u8(v + i / 2), lo), hi);
        int16x8_t su = vsubq_s16(vreinterpretq_s16_u16(vmovl_u8(cu)), mid);
        int16x8_t sv = vsubq_s16(vreinterpretq_s16_u16(vmovl_u8(cv)), mid);
        int16x8_t r = vmulq_n_s16(sv, 204), b = vmulq_n_s16(su, 258);
        int16x8_t g = vmlaq_n_s16(vmulq_n_s16(sv, 104), su, 50);
        int16x8x2_t rr = vzipq_s16(r, r), gg = vzipq_s16(g, g);
        int16x8x2_t bb = vzipq_s16(b, b);

        for (unsigned k = 0; k < 2; k++) {
            uint8x8_t p = vqsub_u8(vmin_u8(vld1_u8(y + i + k * 8), white), lo);
            int16x8_t l = vreinterpretq_s16_u16(vmull_u8(p, ky));
            uint8x8x4_t x;

            x.val[0] = vqrshrun_n_s16(vqaddq_s16(l, bb.val[k]), 7);
            x.val[1] = vqrshrun_n_s16(vqsubq_s16(l, gg.val[k]), 7);
            x.val[2] = vqrshrun_n_s16(vqaddq_s16(l, rr.val[k]), 7);
            x.val[3] = a;
            vst4_u8((uint8_t *)(o + i + k * 8), x);
        }
    }
#else
    for (unsigned i = 0; i < n; i++) {
        int l = (film_clip(y[i], 235) - 16) * 149;
        int cu = film_clip(u[i / 2] - 16, 224) - 112;
        int cv = film_clip(v[i / 2] - 16, 224) - 112;
        int c[3] = { l + 258 * cu, l - 104 * cv - 50 * cu, l + 204 * cv };

        l = l < 0 ? 0 : l;
        c[0] = l + 258 * cu;
        c[1] = l - 104 * cv - 50 * cu;
        c[2] = l + 204 * cv;
        o[i] = top;
        for (int k = 0; k < 3; k++) {
            o[i] |= (uint32_t)film_clip((c[k] + 64) >> 7, 255) << (8 * k);
        }
    }
#endif
}

/* rows [0..n-1], w pixels each, to columns: pixel u of row r goes to
 * o[u * down + r * right] */
static inline void film_turn(uint32_t *o, ptrdiff_t down, ptrdiff_t right,
                             uint32_t (*rows)[FILM_MAX + 16], unsigned n,
                             unsigned w)
{
    unsigned r = 0, u;

#ifdef FILM_NEON
    if (n == FILM_STRIP && !(w & 3)) {
        for (u = 0; u < w; u += 4, o += down * 4) {
            for (r = 0; r < n; r += 4) {
                /* from the right for right = -1: columns in rising order */
                uint32_t (*q)[FILM_MAX + 16] = rows + (right < 0 ? n - 1 - r
                                                                 : r);
                ptrdiff_t s = right < 0 ? -1 : 1;
                uint32x4x2_t a = vtrnq_u32(vld1q_u32(q[0] + u),
                                           vld1q_u32(q[s] + u));
                uint32x4x2_t b = vtrnq_u32(vld1q_u32(q[2 * s] + u),
                                           vld1q_u32(q[3 * s] + u));
                uint32_t *d = o + (right < 0 ? (ptrdiff_t)r - (n - 1) : r);

                vst1q_u32(d, vcombine_u32(vget_low_u32(a.val[0]),
                                          vget_low_u32(b.val[0])));
                vst1q_u32(d + down, vcombine_u32(vget_low_u32(a.val[1]),
                                                 vget_low_u32(b.val[1])));
                vst1q_u32(d + down * 2, vcombine_u32(vget_high_u32(a.val[0]),
                                                     vget_high_u32(b.val[0])));
                vst1q_u32(d + down * 3, vcombine_u32(vget_high_u32(a.val[1]),
                                                     vget_high_u32(b.val[1])));
            }
        }
        return;
    }
#endif
    for (; r < n; r++, o += right) {
        for (u = 0; u < w; u++) {
            o[(ptrdiff_t)u * down] = rows[r][u];
        }
    }
}

/* f to out, line pixels from row to row, where its top left corner on the
 * panel is; turn: bits 1:0 of +0x118 (nano7_lcd.c, lcd_win_turn); false: not
 * a picture that this can draw */
static inline bool film_draw(const Film *f, unsigned turn, uint32_t *out,
                             ptrdiff_t line)
{
    static FilmTap ty[FILM_MAX / 8 + 1], tc[FILM_MAX / 16 + 1];
    static uint8_t a[FILM_MAX + 48], u[FILM_MAX / 2 + 48], v[FILM_MAX / 2 + 48];
    static uint8_t py[FILM_MAX + 16], pu[FILM_MAX / 2 + 16],
                   pv[FILM_MAX / 2 + 16];
    static uint32_t strip[FILM_STRIP][FILM_MAX + 16];
    unsigned cw = (f->sw + 1) / 2, ch = (f->sh + 1) / 2, n = 0;
    ptrdiff_t down = turn == 1 ? -line : line, right = turn == 1 ? 1 : -1;
    int32_t half = ((int32_t)f->xs - 65536) / 2;

    if (!f->w || !f->h || f->w > FILM_MAX || f->sw > FILM_MAX || !f->sw ||
        !f->sh || f->xs > 4 << 16) {
        return false;
    }
    film_taps(ty, f->w, half, f->xs, f->sw);
    /* one for two pixels: halfway between them; Cb Cr k is at pixel 2 k */
    film_taps(tc, (f->w + 1) / 2, (half + (int32_t)(f->xs / 2)) / 2, f->xs, cw);
    if (turn == 1) {
        out += (f->w - 1) * line;
    } else if (turn == 3) {
        out += f->h - 1;
    }
    for (unsigned r = 0; r < f->h; r++) {
        int32_t p = (int32_t)(r * f->ys) + ((int32_t)f->ys - 65536) / 2;
        int32_t q = film_clip(p, (f->sh - 1) << 16);
        const uint8_t *y = f->y + (f->sy + (q >> 16)) * f->line + f->sx;

        film_rows(a, y, y + (q < (int32_t)((f->sh - 1) << 16) ? f->line : 0),
                  q >> 9 & 127, f->sw);
        a[f->sw] = a[f->sw - 1];
        film_across(py, a, ty, f->w);
        if (!(r & 1)) {
            /* halfway between two rows; Cb Cr k is between 2 k and 2 k + 1 */
            q = film_clip((p + (int32_t)(f->ys / 2) - 32768) / 2,
                          (ch - 1) << 16);
            y = f->c + (f->sy / 2 + (q >> 16)) * f->line + f->sx / 2 * 2;
            film_rows2(u, v, y,
                       y + (q < (int32_t)((ch - 1) << 16) ? f->line : 0),
                       q >> 9 & 127, cw);
            u[cw] = u[cw - 1];
            v[cw] = v[cw - 1];
            film_across(pu, u, tc, (f->w + 1) / 2);
            film_across(pv, v, tc, (f->w + 1) / 2);
        }
        film_rgb(strip[n++], py, pu, pv, f->w, f->top);
        if (!(turn & 1)) {
            uint32_t *o = out + (ptrdiff_t)(turn ? f->h - 1 - r : r) * line;

            for (unsigned i = 0; i < f->w; i++) {
                o[turn ? f->w - 1 - i : i] = strip[0][i];
            }
            n = 0;
        } else if (n == FILM_STRIP || r + 1 == f->h) {
            film_turn(out, down, right, strip, n, f->w);
            out += right * (ptrdiff_t)n;
            n = 0;
        }
    }
    return true;
}

#endif
