/*
 * nano7_lcd.c -- 0x38900000 LCD controller of the iPod nano 7G (S5L8740):
 * two scan-out windows read from DRAM, plus the panel's tearing-effect
 * (TE) pulse that paces the OS display driver.
 *
 * RE (Session 18, snap6 build): the screenshot capturer 0x08240860 and
 * the commit 0x08080b70 (from 0x0807558c) use, per window w (0 at +0x20,
 * 1 at +0x40):
 *   +0x00 ctl     alpha bits 7:0, format bits 11:8 (4 RGB565, 7 ARGB8888),
 *                 flags bit16/bit21 (full-screen layer: 0x002107ff)
 *   +0x04 base    DRAM address (bit31 cleared)
 *   +0x08 stride  pixels (& 0xfff)
 *   +0x0c src     x bits 26:16, y bits 10:0
 *   +0x10 size    w bits 24:16, h bits 8:0
 *   +0x14 dst     x << 16 | y on the panel
 *   +0x04 (block) bit4 window 0 enable, bit5 window 1 enable
 * The commit only runs from the TE GPIO callback 0x08060b19 (GPIO 14 =
 * PDAT1 0x3cf00024 bit 6, group 1 bit 6, VIC IRQ 32): without TE pulses
 * new frames are rendered but never flipped. The LCD's own IRQ 13 has an
 * assert-stub handler: never raised here.
 *
 * The panel (a command-mode MIPI DSI panel with its own frame memory) is
 * also written directly through the DSI controller at 0x3d800000 by the
 * homebrew SDK (hb_mipi.c: hb_fill_rect, hb_mipi_blit_rgb888) and the
 * homebrew launcher (code at 0x08006xxx): payload words at +0x38 (bytes
 * LSB first), then a packet header at +0x34 (type 0x29 = DCS long write,
 * length << 8) sends them; +0x44 FIFO control is polled for bits 22/20
 * (header/payload FIFO empty) and bit 21 (payload FIFO full); +0x10 config
 * bit28 is cleared per packet. DCS 0x2a / 0x2b set the column / page
 * window, 0x2c / 0x3c write RGB888 pixels from the window start / onward.
 *
 * Block register 0 (Session 66): bit 0 = controller enable (0x08049f38
 * sets it, 0x08053a00 clears it); bit 8 = stop request and bit 1 =
 * stopped status. The display power-down path (0x0824803c, run when the
 * screen goes off or changes mode: Power, volume overlay, app switches)
 * sets bit 8 and waits for it to clear (0x0814de88), then waits for bit 1
 * to be set (0x08248228) - each wait 2 s, then the OS panic handler
 * 0x08001190 reboots. That was the crash on non-Home buttons. Model: the
 * stop completes at once (bit 8 reads clear, bit 1 set); re-enabling
 * (bit 0 0 -> 1) clears bit 1. Nothing waits for bit 1 to clear.
 * Model: registers read back what was written. Every 16.67 ms GPIO 14
 * goes low for 1 ms (falling edge -> pending). At each TE the enabled
 * windows are composited (window 0 opaque, window 1 over it with its
 * alpha); a changed composite is copied into the panel memory (GRAM), so
 * direct DSI drawing survives until the OS flips a new frame. GRAM goes to
 * nano7_ui.c (the QEMU console, rotation / zoom) at the TE after a change.
 * DSI packets complete at once. With
 * disp-dump=DIR a changed frame is also written as DIR/screen-NNNNN.ppm.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include <math.h>
#if defined(__ARM_NEON__) || defined(__ARM_NEON)
#include <arm_neon.h>
#endif
#include "nano7_lcd.h"
#include "nano7_film.h"
#include "nano7_vdec.h"
#include "nano7_gpio.h"
#include "nano7_osui.h"
#include "qemu/timer.h"
#include "hw/core/cpu.h"
#include "target/arm/cpu.h"
#include "exec/address-spaces.h"
#include "nano7_ui.h"
#include "nano7_clock.h"
#include "migration/vmstate.h"

#define LCD_SIZE        0x1000
#define LCD_TE_PERIOD   16666667    /* ns, 60 Hz */
#define LCD_TE_LOW      1000000     /* ns the TE line stays low */
#define LCD_DUMP_MAX    500
#define LCD_PROBE       36          /* every so many rows: did it change? */

typedef struct Nano7LcdState {
    MemoryRegion mr;
    uint32_t regs[LCD_SIZE / 4];
    QEMUTimer *te_timer;
    bool te_low;
    uint32_t stops;             /* reg 0 stop requests (the first logged) */
    bool dsi_trace;             /* NANO7_DSI_TRACE: log all DSI traffic */
    char *dump_dir;
    uint32_t fb[NANO7_LCD_W * NANO7_LCD_H];   /* panel GRAM, XRGB: shown */
    uint32_t lit[NANO7_LCD_W * NANO7_LCD_H];  /* fb under a dimmed backlight */
    unsigned bl_code;
    bool bl_off;
    uint8_t bl_lut[256];
    uint32_t comp[NANO7_LCD_W * NANO7_LCD_H]; /* last window composite */
    bool dirty;                 /* GRAM changed since the last TE */
    bool sent;                  /* scanned out for a 0x2c since the last TE */
    MemoryRegion dsim_mr;       /* 0x3d800000 MIPI DSI controller */
    MemoryRegion bridge_mr;     /* 0x38300000 DSI transport bridge */
    uint32_t bridge_regs[0x100 / 4];
    uint32_t dsim_regs[LCD_SIZE / 4];
    uint8_t dsi_rx_words;
    uint8_t pkt[0x4000];        /* payload FIFO */
    unsigned pkt_len;
    unsigned win_x0, win_x1, win_y0, win_y1, cur_x, cur_y;
    uint64_t dsi_packets, dsi_pixels;
    uint32_t last_hash;
    uint64_t tes, dumps, base_changes;
    bool warned_fmt;
    bool written[LCD_SIZE / 4];
    uint64_t updates;           /* frames pushed to the console */
    uint64_t check_frames, check_diffs; /* NANO7_LCD_CHECK */
    /* the source bytes each window row was last composited from (not
     * migrated: a load or a window change starts over) */
    uint8_t *shadow[2];
    size_t shadow_len[2];
    uint32_t shadow_key[2][10];
    uint32_t *turned[2];        /* a turned window as the panel gets it */
    uint32_t *film;             /* the video layer as the panel gets it */
    uint32_t film_key[16];      /* ... for these registers and this picture */
    uint32_t film_there[16];    /* the same, of the one that GRAM has alone */
    bool film_due;              /* its picture is not there yet */
    struct LcdOver *over;       /* window 0 over a film: lcd_over */
    bool shadow_ok;
    uint64_t rows_skipped, rows_composed;
    bool gram_is_comp;          /* fb holds the last composite */
    bool comp_stale;            /* ... and comp has not been updated */
    /* the last picture, if GRAM has not got it yet: lcd_compose_direct */
    const uint8_t *late;        /* the OS's buffer with it, or NULL */
    size_t late_line;           /* bytes from row to row there */
    const uint8_t *from;        /* the buffer the last picture came from */
    unsigned y0, y1;            /* rows changed since the last lcd_show */
    uint64_t commits, te_scans;
    unsigned quiet;             /* TE pulses since the last commit */
    int64_t te_at;              /* when the next TE pulse is due */
    int64_t beat;               /* and its place in the rhythm */
    bool held;                  /* it is late, see lcd_te */
    bool ready;                 /* a finished frame waits for it */
    bool waiting;               /* the thread that draws waits for it */
    int64_t ready_at, wait_at;
    int64_t others;             /* so long the other threads may keep it */
    bool same;                  /* the last frame was like the one before */
    unsigned sames;             /* so many in a row, see lcd_rest */
} Nano7LcdState;

static Nano7LcdState *lcd_singleton;

static void lcd_summary(void)
{
    Nano7LcdState *s = lcd_singleton;

    if (s) {
        fprintf(stderr, "[nano7-lcd] summary: %" PRIu64 " TE pulses, %" PRIu64
                " window-base changes, %" PRIu64 " console updates, %" PRIu64
                " screen dumps, %" PRIu64 " DSI packets (%" PRIu64 " px); "
                "row-scan check %" PRIu64 " frames, %" PRIu64 " differ; "
                "%" PRIu64 " commits, %" PRIu64 " scans without one; "
                "written regs:", s->tes, s->base_changes, s->updates,
                s->dumps, s->dsi_packets, s->dsi_pixels, s->check_frames,
                s->check_diffs, s->commits, s->te_scans);
        for (unsigned i = 0; i < LCD_SIZE / 4; i++) {
            if (s->written[i]) {
                fprintf(stderr, " +0x%03x=%08x", i * 4, s->regs[i]);
            }
        }
        fputc('\n', stderr);
    }
}

static uint32_t lcd_pixel(uint32_t fmt, const uint8_t *p)
{
    if (fmt == 4) {                                 /* RGB565 */
        uint16_t v = lduw_le_p(p);
        uint32_t r = (v >> 11) & 0x1f, g = (v >> 5) & 0x3f, b = v & 0x1f;

        return 0xff000000 | (r << 3 | r >> 2) << 16 | (g << 2 | g >> 4) << 8 |
               (b << 3 | b >> 2);
    }
    return ldl_le_p(p);                             /* ARGB8888 */
}

static void lcd_window(Nano7LcdState *s, int w)
{
    uint32_t *r = &s->regs[(0x20 + 0x20 * w) / 4];
    uint32_t ctl = r[0], base = r[1] & 0x7fffffff, stride = r[2] & 0xfff;
    uint32_t sx = (r[3] >> 16) & 0x7ff, sy = r[3] & 0x7ff;
    uint32_t ww = (r[4] >> 16) & 0x1ff, wh = r[4] & 0x1ff;
    uint32_t dx = r[5] >> 16, dy = r[5] & 0xffff;
    uint32_t fmt = (ctl >> 8) & 0xf, galpha = ctl & 0xff;
    unsigned bpp = fmt == 4 ? 2 : 4, x, y, turn = ctl >> 22 & 3;
    unsigned cw = turn & 1 ? NANO7_LCD_H : NANO7_LCD_W;
    unsigned ch = turn & 1 ? NANO7_LCD_W : NANO7_LCD_H;
    g_autofree uint8_t *row = NULL;

    if (fmt != 4 && fmt != 7) {
        if (!s->warned_fmt) {
            s->warned_fmt = true;
            fprintf(stderr, "[nano7-lcd] window %d format %u not modeled\n",
                    w, fmt);
        }
        return;
    }
    if (!base || !stride) {
        return;
    }
    if (turn & 1) {
        x = dx;
        dx = dy;
        dy = x;
    }
    row = g_malloc(ww * bpp);
    for (y = 0; y < wh && dy + y < ch; y++) {
        address_space_read(&address_space_memory,
                           base + ((sy + y) * stride + sx) * bpp,
                           MEMTXATTRS_UNSPECIFIED, row, ww * bpp);
        for (x = 0; x < ww && dx + x < cw; x++) {
            uint32_t p = lcd_pixel(fmt, row + x * bpp);
            unsigned u = dx + x, v = dy + y;
            uint32_t *o = &s->comp[
                turn == 0 ? v * NANO7_LCD_W + u :
                turn == 1 ? (NANO7_LCD_H - 1 - u) * NANO7_LCD_W + v :
                turn == 2 ? (NANO7_LCD_H - 1 - v) * NANO7_LCD_W +
                            NANO7_LCD_W - 1 - u :
                            u * NANO7_LCD_W + NANO7_LCD_W - 1 - v];

            if (w == 0) {
                *o = p & 0xffffff;
            } else {
                unsigned a = ((p >> 24) * galpha + 127) / 255;
                uint32_t out = 0;
                int sh;

                for (sh = 0; sh < 24; sh += 8) {
                    unsigned c = (((p >> sh) & 0xff) * a +
                                  ((*o >> sh) & 0xff) * (255 - a) + 127) / 255;

                    out |= c << sh;
                }
                *o = out;
            }
        }
    }
}

/* NANO7_LCD_SLOW=1: the scan before the touch 4 work (every row composited,
 * libc memcmp), for A/B */
static bool lcd_slow(void)
{
    static int slow = -1;

    if (slow < 0) {
        const char *e = getenv("NANO7_LCD_SLOW");
        slow = e && e[0] == '1';
    }
    return slow;
}

/*
 * One window's part of output row oy, composited onto row[] (same result as
 * lcd_window for that row). src: the window's source mapped once per frame
 * (row y at src + y * stride * bpp), or NULL to read the row here.
 */
typedef struct LcdWin {
    bool on;
    uint32_t base, stride, sx, sy, ww, wh, dx, dy, fmt, galpha, bpp, turn;
    const uint8_t *src;
    hwaddr map_len;
} LcdWin;

/* 4 x 4 pixels: column k of the rows a, b, c, d to row k from o on */
static inline void lcd_turn4(uint32_t *o, ptrdiff_t step, const uint32_t *a,
                             const uint32_t *b, const uint32_t *c,
                             const uint32_t *d)
{
#if defined(__ARM_NEON__) || defined(__ARM_NEON)
    uint32x4x2_t p = vtrnq_u32(vld1q_u32(a), vld1q_u32(b));
    uint32x4x2_t q = vtrnq_u32(vld1q_u32(c), vld1q_u32(d));

    vst1q_u32(o, vcombine_u32(vget_low_u32(p.val[0]), vget_low_u32(q.val[0])));
    vst1q_u32(o + step,
              vcombine_u32(vget_low_u32(p.val[1]), vget_low_u32(q.val[1])));
    vst1q_u32(o + step * 2,
              vcombine_u32(vget_high_u32(p.val[0]), vget_high_u32(q.val[0])));
    vst1q_u32(o + step * 3,
              vcombine_u32(vget_high_u32(p.val[1]), vget_high_u32(q.val[1])));
#else
    for (int k = 0; k < 4; k++, o += step) {
        o[0] = a[k];
        o[1] = b[k];
        o[2] = c[k];
        o[3] = d[k];
    }
#endif
}

/*
 * Bits 23:22 of a window's control word turn it: 1 = its top is at the
 * panel's left edge, 2 = upside down, 3 = its top is at the right edge
 * (0x080a1cc4, for a photo or a film when the nano is held sideways; which
 * way round 1 and 3 are follows from what the OS makes of a touch then).
 * The size and the place are those of the picture before that, the place
 * with x and y exchanged.  s->turned gets the window as the panel sees it and
 * v describes that, so nothing else has to know.
 */
static void lcd_win_turn(Nano7LcdState *s, int w, LcdWin *v)
{
    uint32_t cx = v->turn & 1 ? v->dy : v->dx, cy = v->turn & 1 ? v->dx : v->dy;
    uint32_t cw = v->turn & 1 ? NANO7_LCD_H : NANO7_LCD_W;
    uint32_t ch = v->turn & 1 ? NANO7_LCD_W : NANO7_LCD_H;
    uint32_t u, y, n, x0;
    const uint8_t *src = v->src;

    if (!src || cx >= cw || cy >= ch) {
        v->on = false;
        return;
    }
    v->ww = MIN(v->ww, cw - cx);
    v->wh = MIN(v->wh, ch - cy);
    if (!s->turned[w]) {
        s->turned[w] = g_malloc(sizeof(s->comp));
    }
    if (v->turn == 2 || v->fmt != 7) {
        /* the OS has no use for these: pixel by pixel */
        for (y = 0; y < v->wh; y++) {
            const uint8_t *p = src + (hwaddr)y * v->stride * v->bpp;

            for (u = 0; u < v->ww; u++, p += v->bpp) {
                uint32_t a = v->turn == 1 ? v->ww - 1 - u :
                             v->turn == 3 ? u : v->wh - 1 - y;
                uint32_t b = v->turn == 1 ? y :
                             v->turn == 3 ? v->wh - 1 - y : v->ww - 1 - u;

                s->turned[w][a * NANO7_LCD_W + b] = lcd_pixel(v->fmt, p);
            }
        }
    } else {
        /* 16 rows of the source at a time: a cache line of each */
        ptrdiff_t step = v->turn == 1 ? -NANO7_LCD_W : NANO7_LCD_W;

        for (y = 0; y < v->wh; y += n) {
            n = MIN(v->wh - y, 16);
            x0 = v->turn == 1 ? y : v->wh - y - n;
            for (u = 0; u < v->ww; u += 4) {
                uint32_t k, m = MIN(v->ww - u, 4);
                uint32_t *o = s->turned[w] + x0 +
                              (v->turn == 1 ? v->ww - 1 - u : u) * NANO7_LCD_W;
#define PX(i) ((const uint32_t *)(src + ((hwaddr)(v->turn == 1 ? y + (i) : \
                                  y + n - 1 - (i)) * v->stride + u) * 4))

                if (!(u & 15)) {
                    for (k = 0; k < n; k++) {
                        __builtin_prefetch(PX(k) + 32);
                    }
                }
                for (k = 0; k + 4 <= n && m == 4; k += 4) {
                    lcd_turn4(o + k, step, PX(k), PX(k + 1), PX(k + 2),
                              PX(k + 3));
                }
                for (; k < n; k++) {
                    for (uint32_t j = 0; j < m; j++) {
                        o[k + (ptrdiff_t)j * step] = PX(k)[j];
                    }
                }
#undef PX
            }
        }
    }
    address_space_unmap(&address_space_memory, (void *)src, v->map_len, false,
                        0);
    v->src = (const uint8_t *)s->turned[w];
    v->map_len = 0;
    v->stride = NANO7_LCD_W;
    v->fmt = 7;
    v->bpp = 4;
    if (v->turn == 2) {
        v->dx = NANO7_LCD_W - cx - v->ww;
        v->dy = NANO7_LCD_H - cy - v->wh;
    } else {
        v->dx = v->turn == 1 ? cy : NANO7_LCD_W - cy - v->wh;
        v->dy = v->turn == 1 ? NANO7_LCD_H - cx - v->ww : cx;
        u = v->ww;
        v->ww = v->wh;
        v->wh = u;
    }
}

static void lcd_over_forget(Nano7LcdState *s);

static void lcd_win_setup(Nano7LcdState *s, int w, LcdWin *v)
{
    uint32_t *r = &s->regs[(0x20 + 0x20 * w) / 4];
    uint32_t ctl = r[0];

    memset(v, 0, sizeof(*v));
    v->base = r[1] & 0x7fffffff;
    v->stride = r[2] & 0xfff;
    v->sx = (r[3] >> 16) & 0x7ff;
    v->sy = r[3] & 0x7ff;
    v->ww = (r[4] >> 16) & 0x1ff;
    v->wh = r[4] & 0x1ff;
    v->dx = r[5] >> 16;
    v->dy = r[5] & 0xffff;
    v->fmt = (ctl >> 8) & 0xf;
    v->galpha = ctl & 0xff;
    v->bpp = v->fmt == 4 ? 2 : 4;
    if (v->fmt != 4 && v->fmt != 7) {
        if (!s->warned_fmt) {
            s->warned_fmt = true;
            fprintf(stderr, "[nano7-lcd] window %d format %u not modeled\n",
                    w, v->fmt);
        }
        return;
    }
    if (!v->base || !v->stride || !v->ww || !v->wh) {
        return;
    }
    v->on = true;
    {
        hwaddr need = ((hwaddr)(v->wh - 1) * v->stride + v->ww) * v->bpp;
        hwaddr len = need;
        void *p = address_space_map(&address_space_memory,
                                    (uint32_t)(v->base + (v->sy * v->stride +
                                                          v->sx) * v->bpp),
                                    &len, false, MEMTXATTRS_UNSPECIFIED);

        if (p && len < need) {
            address_space_unmap(&address_space_memory, p, len, false, 0);
            p = NULL;
        }
        v->src = p;
        v->map_len = len;
    }
    v->turn = ctl >> 22 & 3;
    if (v->turn) {
        if (!w) {
            lcd_over_forget(s);
        }
        lcd_win_turn(s, w, v);
    }
}

static void lcd_win_done(LcdWin *v)
{
    if (v->src && v->map_len) {
        address_space_unmap(&address_space_memory, (void *)v->src, v->map_len,
                            false, 0);
    }
}

static void lcd_win_row(LcdWin *v, int w, uint32_t oy, uint32_t *out,
                        uint8_t *tmp)
{
    uint32_t y = oy - v->dy, x, n;
    const uint8_t *row;

    if (!v->on || oy < v->dy || y >= v->wh || v->dx >= NANO7_LCD_W) {
        return;
    }
    if (v->src) {
        row = v->src + (hwaddr)y * v->stride * v->bpp;
    } else {
        address_space_read(&address_space_memory,
                           v->base + ((v->sy + y) * v->stride + v->sx) * v->bpp,
                           MEMTXATTRS_UNSPECIFIED, tmp, v->ww * v->bpp);
        row = tmp;
    }
    n = MIN(v->ww, NANO7_LCD_W - v->dx);
    out += v->dx;
    if (w == 0) {
        if (v->fmt == 7) {
            for (x = 0; x < n; x++) {
                out[x] = ldl_le_p(row + x * 4) & 0xffffff;
            }
        } else {
            for (x = 0; x < n; x++) {
                out[x] = lcd_pixel(4, row + x * 2) & 0xffffff;
            }
        }
        return;
    }
    for (x = 0; x < n; x++) {
        uint32_t p = lcd_pixel(v->fmt, row + x * v->bpp);
        unsigned a = ((p >> 24) * v->galpha + 127) / 255;
        uint32_t o = out[x], res = 0;
        int sh;

        if (a == 255) {                 /* (c * 255 + 127) / 255 == c */
            out[x] = p & 0xffffff;
            continue;
        }
        if (a == 0) {
            continue;
        }
        for (sh = 0; sh < 24; sh += 8) {
            unsigned c = (((p >> sh) & 0xff) * a +
                          ((o >> sh) & 0xff) * (255 - a) + 127) / 255;

            res |= c << sh;
        }
        out[x] = res;
    }
}

/* Equal or not, for row-sized buffers. iOS 5's memcmp compares byte by
 * byte: 2-3.5 ms for a 240x432 32-bit frame on the touch 4, against 0.7 ms
 * for a word loop; this one takes 32 bytes a step. */
/* NANO7_LCD_NONEON=1: the word loop only (A/B) */
static bool lcd_noneon(void)
{
    static int v = -1;

    if (v < 0) {
        v = getenv("NANO7_LCD_NONEON") != NULL;
    }
    return v;
}

bool nano_lcd_same(const void *a, const void *b, size_t n)
{
    if (lcd_slow() || (((uintptr_t)a | (uintptr_t)b | n) & 3)) {
        return !memcmp(a, b, n);
    }
    const uint32_t *x = a, *y = b;
    size_t w = n / 4, i = 0;

#if defined(__ARM_NEON__) || defined(__ARM_NEON)
    /* NEON, 64 bytes a step, the lines 256 bytes ahead asked for, one test
     * at the end (moving a NEON value to an ARM register stalls the A8 for
     * ~20 cycles): on the touch 4 a whole 240 x 432 frame compares in
     * ~0.55 ms instead of ~1.3 ms for the word loop below as clang
     * vectorizes it (build/perf-nanoemu/bench/cmpbench.c) */
    if (w >= 16 && !lcd_noneon()) {
        uint32x4_t d = vdupq_n_u32(0);

        for (; i + 16 <= w; i += 16) {
            __builtin_prefetch(x + i + 64);
            __builtin_prefetch(y + i + 64);
            d = vorrq_u32(d, vorrq_u32(
                vorrq_u32(veorq_u32(vld1q_u32(x + i), vld1q_u32(y + i)),
                          veorq_u32(vld1q_u32(x + i + 4), vld1q_u32(y + i + 4))),
                vorrq_u32(veorq_u32(vld1q_u32(x + i + 8), vld1q_u32(y + i + 8)),
                          veorq_u32(vld1q_u32(x + i + 12),
                                    vld1q_u32(y + i + 12)))));
        }
        uint32x2_t e = vorr_u32(vget_low_u32(d), vget_high_u32(d));
        if (vget_lane_u32(e, 0) | vget_lane_u32(e, 1)) {
            return false;
        }
    }
#endif
    for (; i + 8 <= w; i += 8) {
        /* the Cortex-A8 L2 does not prefetch: ask for the lines ahead */
        __builtin_prefetch(x + i + 64);
        __builtin_prefetch(y + i + 64);
        if ((x[i] ^ y[i]) | (x[i + 1] ^ y[i + 1]) | (x[i + 2] ^ y[i + 2]) |
            (x[i + 3] ^ y[i + 3]) | (x[i + 4] ^ y[i + 4]) |
            (x[i + 5] ^ y[i + 5]) | (x[i + 6] ^ y[i + 6]) |
            (x[i + 7] ^ y[i + 7])) {
            return false;
        }
    }
    for (; i < w; i++) {
        if (x[i] != y[i]) {
            return false;
        }
    }
    return true;
}

/* Composite row by row and compare each row with the last composite: the
 * frame stays in a row buffer, nothing is cleared or hashed unless it
 * changed. Same comp and fb as the full-frame version
 * (NANO7_LCD_OLDSCAN=1), which cost several ms per TE on the touch 4. */
static bool lcd_compose_rows(Nano7LcdState *s)
{
    LcdWin win[2];
    uint32_t row[NANO7_LCD_W];
    uint8_t tmp[0x1ff * 4];
    bool changed = s->tes == 1;
    bool en0 = s->regs[0x04 / 4] & 0x10, en1 = s->regs[0x04 / 4] & 0x20;
    bool cover;
    unsigned y;

    if (en0) {
        lcd_win_setup(s, 0, &win[0]);
    } else {
        win[0].on = false;
        win[0].src = NULL;
    }
    if (en1) {
        lcd_win_setup(s, 1, &win[1]);
    } else {
        win[1].on = false;
        win[1].src = NULL;
    }
    /* window 0 writes every pixel of the rows it covers fully */
    cover = win[0].on && win[0].dx == 0 && win[0].ww >= NANO7_LCD_W;
    /* A row's composite depends only on the window parameters and the source
     * bytes of that row in each window: when they are the bytes it was last
     * composited from, comp already holds it */
    {
        bool keep = true;

        for (int w = 0; w < 2; w++) {
            LcdWin *v = &win[w];
            uint32_t key[10] = { 0 };   /* an off window's fields are unset */

            if (v->on) {
                uint32_t k[10] = { 1, v->base, v->stride, v->sx, v->sy, v->ww,
                                   v->wh, v->dx, v->dy, v->fmt | v->galpha << 8 |
                                   (v->src != NULL) << 16 | v->turn << 17 };
                memcpy(key, k, sizeof(key));
            }
            size_t need = v->on && v->src ? (size_t)v->wh * v->ww * v->bpp : 0;

            if (memcmp(key, s->shadow_key[w], sizeof(key))) {
                memcpy(s->shadow_key[w], key, sizeof(key));
                keep = false;
            }
            if (need > s->shadow_len[w]) {
                g_free(s->shadow[w]);
                s->shadow[w] = g_malloc(need);
                s->shadow_len[w] = need;
                keep = false;
            }
            if (v->on && !v->src) {
                keep = false;           /* rows read one by one: no shadow */
            }
        }
        if (lcd_slow() || changed) {
            keep = false;
        }
        if (!keep) {
            s->shadow_ok = false;
        }
    }
    for (y = 0; y < NANO7_LCD_H; y++) {
        uint32_t *c = &s->comp[y * NANO7_LCD_W];
        bool same = s->shadow_ok;

        for (int w = 0; w < 2; w++) {
            LcdWin *v = &win[w];
            uint32_t wy = y - v->dy;
            size_t rb = (size_t)v->ww * v->bpp;

            if (!v->on || !v->src || y < v->dy || wy >= v->wh ||
                v->dx >= NANO7_LCD_W) {
                continue;
            }
            {
                const uint8_t *src = v->src + (hwaddr)wy * v->stride * v->bpp;
                uint8_t *sh = s->shadow[w] + (size_t)wy * rb;

                if (same && nano_lcd_same(src, sh, rb)) {
                    continue;
                }
                same = false;
                memcpy(sh, src, rb);
            }
        }
        if (same) {
            s->rows_skipped++;
            continue;
        }
        s->rows_composed++;
        if (!(cover && y >= win[0].dy && y - win[0].dy < win[0].wh)) {
            memset(row, 0, sizeof(row));
        }
        lcd_win_row(&win[0], 0, y, row, tmp);
        lcd_win_row(&win[1], 1, y, row, tmp);
        if (changed || !nano_lcd_same(row, c, sizeof(row))) {
            memcpy(c, row, sizeof(row));
            changed = true;
        }
    }
    lcd_win_done(&win[0]);
    lcd_win_done(&win[1]);
    s->shadow_ok = true;
    return changed;
}

/* NANO7_LCD_TE_SCAN=1: look for changes at every TE pulse */
static bool lcd_te_scan(void)
{
    static int on = -1;

    if (on < 0) {
        const char *e = getenv("NANO7_LCD_TE_SCAN");
        on = e && e[0] == '1';
    }
    return on;
}

#define LCD_BL_FULL     0x180       /* see lcd_present */

static bool lcd_full_light(Nano7LcdState *s)
{
    return !s->bl_off && (!s->bl_code || s->bl_code >= LCD_BL_FULL);
}

/* rows y0..y1-1 of GRAM changed */
static void lcd_mark_rows(Nano7LcdState *s, unsigned y0, unsigned y1)
{
    if (!s->dirty) {
        s->y0 = y0;
        s->y1 = y1;
    } else {
        s->y0 = MIN(s->y0, y0);
        s->y1 = MAX(s->y1, y1);
    }
    s->dirty = true;
}

/* One row of 32-bit pixels against GRAM, or against another buffer of the OS,
 * the top byte left out. Compared to the end first: nearly every row is either
 * the same or, in an animation, different anyway. */
static bool lcd_row_differs(const uint32_t *d, const uint32_t *p)
{
    unsigned i;

#if defined(__ARM_NEON__) || defined(__ARM_NEON)
    uint32x4_t o = vdupq_n_u32(0);

    for (i = 0; i < NANO7_LCD_W; i += 16) {
        __builtin_prefetch(p + i + 80);
        __builtin_prefetch(d + i + 80);
        o = vorrq_u32(o, vorrq_u32(
            vorrq_u32(veorq_u32(vld1q_u32(p + i), vld1q_u32(d + i)),
                      veorq_u32(vld1q_u32(p + i + 4), vld1q_u32(d + i + 4))),
            vorrq_u32(veorq_u32(vld1q_u32(p + i + 8), vld1q_u32(d + i + 8)),
                      veorq_u32(vld1q_u32(p + i + 12),
                                vld1q_u32(d + i + 12)))));
    }
    uint32x2_t e = vorr_u32(vget_low_u32(o), vget_high_u32(o));

    return ((vget_lane_u32(e, 0) | vget_lane_u32(e, 1)) & 0xffffff) != 0;
#else
    uint32_t o = 0;

    for (i = 0; i < NANO7_LCD_W; i++) {
        o |= (ldl_le_p(p + i) & 0xffffff) ^ d[i];
    }
    return o != 0;
#endif
}

/* One row to d, GRAM, without its top byte, and to e with 0xff there; either
 * may be NULL. No prefetch of the destinations: they are written whole. */
static void lcd_row_copy(uint32_t *d, uint32_t *e, const uint32_t *p)
{
    unsigned i;

#if defined(__ARM_NEON__) || defined(__ARM_NEON)
    const uint32x4_t m = vdupq_n_u32(0xffffff), a = vdupq_n_u32(0xff000000);

    if (!d) {
        for (i = 0; i < NANO7_LCD_W; i += 16) {
            __builtin_prefetch(p + i + 80);
            vst1q_u32(e + i, vorrq_u32(vld1q_u32(p + i), a));
            vst1q_u32(e + i + 4, vorrq_u32(vld1q_u32(p + i + 4), a));
            vst1q_u32(e + i + 8, vorrq_u32(vld1q_u32(p + i + 8), a));
            vst1q_u32(e + i + 12, vorrq_u32(vld1q_u32(p + i + 12), a));
        }
        return;
    }
    for (i = 0; i < NANO7_LCD_W; i += 16) {
        uint32x4_t w = vandq_u32(vld1q_u32(p + i), m);
        uint32x4_t x = vandq_u32(vld1q_u32(p + i + 4), m);
        uint32x4_t y = vandq_u32(vld1q_u32(p + i + 8), m);
        uint32x4_t z = vandq_u32(vld1q_u32(p + i + 12), m);

        __builtin_prefetch(p + i + 80);
        vst1q_u32(d + i, w);
        vst1q_u32(d + i + 4, x);
        vst1q_u32(d + i + 8, y);
        vst1q_u32(d + i + 12, z);
        if (e) {
            vst1q_u32(e + i, vorrq_u32(w, a));
            vst1q_u32(e + i + 4, vorrq_u32(x, a));
            vst1q_u32(e + i + 8, vorrq_u32(y, a));
            vst1q_u32(e + i + 12, vorrq_u32(z, a));
        }
    }
#else
    for (i = 0; i < NANO7_LCD_W; i++) {
        uint32_t v = ldl_le_p(p + i) & 0xffffff;

        if (d) {
            d[i] = v;
        }
        if (e) {
            e[i] = v | 0xff000000;
        }
    }
#endif
}

/* bring GRAM up to date after lcd_compose_direct */
static void lcd_gram(Nano7LcdState *s)
{
    const uint8_t *p = s->late;

    if (p) {
        s->late = NULL;
        for (unsigned y = 0; y < NANO7_LCD_H; y++, p += s->late_line) {
            lcd_row_copy(&s->fb[y * NANO7_LCD_W], NULL, (const uint32_t *)p);
        }
    }
}

void nano7_lcd_gram(void)
{
    if (lcd_singleton) {
        lcd_gram(lcd_singleton);
    }
}

/* bring comp up to date after lcd_compose_direct */
static void lcd_comp_sync(Nano7LcdState *s)
{
    lcd_gram(s);
    if (s->comp_stale) {
        memcpy(s->comp, s->fb, sizeof(s->comp));
        s->comp_stale = false;
        s->shadow_ok = false;
    }
}

/*
 * The video layer, below the windows.  +0x04 bit 3 shows it.
 *   +0x14          bits 7:0 its alpha
 *   +0x118         bits 1:0 turn it, as bits 23:22 of a window do
 *   +0x11c, +0x120 Y and Cb Cr (4:2:0); +0x124, +0x128 their second rows
 *   +0x130, +0x134 the part shown: x << 16 | y, width << 16 | height
 *   +0x138, +0x13c its place and its size on the panel, the same way
 *   +0x140..0x2b4  taps of the scaler (not used here: nano7_film.h)
 *   +0x2c0, +0x2c4 how far in the film a pixel to the right, down is, 16.16
 *   +0x2e0, +0x2e4 bytes from row to row of Y, of Cb Cr, << 17
 */
#define LCD_FILM_ON     0x08

static bool lcd_film_on(const Nano7LcdState *s)
{
    return s->regs[0x04 / 4] & LCD_FILM_ON;
}

bool nano7_lcd_film(void)
{
    return lcd_singleton && lcd_film_on(lcd_singleton);
}

/* what the film's picture is made from: its registers, and which it is */
static void lcd_film_from(Nano7LcdState *s, uint32_t *r)
{
    static const uint16_t from[] = {
        0x14, 0x118, 0x11c, 0x120, 0x130, 0x134, 0x138, 0x13c, 0x2c0, 0x2c4,
        0x2e0,
    };

    memset(r, 0, sizeof(s->film_key));
    for (unsigned i = 0; i < ARRAY_SIZE(from); i++) {
        r[i + 1] = s->regs[from[i] / 4];
    }
    r[0] = 1 + nano7_vdec_serial(r[3]);
}

/* the film covers the panel, and nothing below it shines through */
static bool lcd_film_covers(const uint32_t *r)
{
    return (r[1] & 0xff) == 0xff && !(r[7] & 0x0fff0fff) &&
           (r[8] >> 16 & 0xfff) >= NANO7_LCD_W &&
           (r[8] & 0xfff) >= NANO7_LCD_H;
}

/* the film without the windows to out, top in bits 31:24; false: there is
 * none. What it does not cover is left as it is. */
static bool lcd_film(const uint32_t *r, uint32_t *out, uint32_t top)
{
    unsigned turn = r[2] & 3, alpha = r[1] & 0xff, x, y, w, h, rows;
    hwaddr need, ylen, clen;
    uint8_t *py, *pc;
    Film f = { .top = top };
    bool ok = false;

    f.sx = r[5] >> 16 & 0xfff;
    f.sy = r[5] & 0xfff;
    f.sw = r[6] >> 16 & 0xfff;
    f.sh = r[6] & 0xfff;
    x = r[7] >> 16 & 0xfff;
    y = r[7] & 0xfff;
    w = r[8] >> 16 & 0xfff;
    h = r[8] & 0xfff;
    f.line = r[11] >> 17;
    if (!r[3] || !r[4] || !f.line || !f.sw || !f.sh || x >= NANO7_LCD_W ||
        y >= NANO7_LCD_H) {
        return false;
    }
    w = MIN(w, NANO7_LCD_W - x);
    h = MIN(h, NANO7_LCD_H - y);
    f.w = turn & 1 ? h : w;
    f.h = turn & 1 ? w : h;
    f.xs = r[turn & 1 ? 10 : 9];
    f.ys = r[turn & 1 ? 9 : 10];
    rows = f.sy + f.sh;
    need = ylen = (hwaddr)f.line * rows;
    py = address_space_map(&address_space_memory, r[3] & 0x7fffffff, &ylen,
                           false, MEMTXATTRS_UNSPECIFIED);
    clen = (hwaddr)f.line * ((rows + 1) / 2);
    pc = address_space_map(&address_space_memory, r[4] & 0x7fffffff, &clen,
                           false, MEMTXATTRS_UNSPECIFIED);
    if (py && pc && ylen == need && clen == (hwaddr)f.line * ((rows + 1) / 2)) {
        f.y = py;
        f.c = pc;
        ok = film_draw(&f, turn, out + y * NANO7_LCD_W + x, NANO7_LCD_W);
        for (unsigned i = 0; alpha < 255 && i < NANO7_LCD_W * NANO7_LCD_H;
             i++) {
            uint32_t p = out[i];

            out[i] = ((p & 0xff00ff) * alpha >> 8 & 0xff00ff) |
                     ((p & 0xff00) * alpha >> 8 & 0xff00) | top;
        }
    }
    if (py) {
        address_space_unmap(&address_space_memory, py, ylen, false, 0);
    }
    if (pc) {
        address_space_unmap(&address_space_memory, pc, clen, false, 0);
    }
    return ok;
}

/* window 0 over the film: its colours have its alpha in them already */
static void lcd_film_row(uint32_t *out, const uint32_t *film,
                         const uint32_t *win)
{
    unsigned x = 0;

#if defined(__ARM_NEON__) || defined(__ARM_NEON)
    for (; x + 8 <= NANO7_LCD_W; x += 8) {
        uint8x8x4_t p = vld4_u8((const uint8_t *)(win + x));
        uint8x8x4_t f = vld4_u8((const uint8_t *)(film + x));
        uint8x8_t a = vmvn_u8(p.val[3]);

        for (unsigned i = 0; i < 3; i++) {      /* / 255, to the nearest */
            uint16x8_t v = vaddq_u16(vmull_u8(f.val[i], a), vdupq_n_u16(128));

            v = vsraq_n_u16(v, v, 8);
            p.val[i] = vqadd_u8(p.val[i], vshrn_n_u16(v, 8));
        }
        p.val[3] = vdup_n_u8(0);
        vst4_u8((uint8_t *)(out + x), p);
    }
#endif
    for (; x < NANO7_LCD_W; x++) {
        uint32_t p = win[x], f = film[x], a = 255 - (p >> 24), o = 0;

        for (unsigned sh = 0; sh < 24; sh += 8) {
            unsigned c = (p >> sh & 0xff) + ((f >> sh & 0xff) * a + 127) / 255;

            o |= MIN(c, 255) << sh;
        }
        out[x] = o;
    }
}

static bool lcd_row_clear(const uint32_t *p)
{
    uint32_t o = 0;

    for (unsigned x = 0; x < NANO7_LCD_W && !o; x += 16) {
        for (unsigned i = 0; i < 16; i++) {
            o |= p[x + i];
        }
    }
    return !o;
}

/*
 * Window 0 as it lies over a film: turned, and which of its rows have
 * something in them. The OS shows its controls for some seconds after a tap;
 * the rest of the time the window is there, and empty. To turn it and look
 * through it takes 2.4 ms on the iPod touch 4, so that is done anew only if
 * its registers changed (the OS draws into one buffer and shows another), or
 * the sum over what it has drawn. Of that sum one part of LCD_OVER_PARTS is
 * made with each picture of the film, and all if it is not a new picture that
 * the OS shows.
 */
#define LCD_OVER_PARTS  8

typedef struct LcdOver {
    bool ok;                    /* the rest is for these registers */
    uint32_t key[6];
    uint32_t sum[LCD_OVER_PARTS];
    unsigned part;              /* the next one to look at again */
    LcdWin v;
    unsigned n;                 /* rows with something in them: these */
    bool row[NANO7_LCD_H];
} LcdOver;

static void lcd_over_forget(Nano7LcdState *s)
{
    if (s->over) {
        s->over->ok = false;
    }
}

static uint32_t lcd_over_sum(const uint32_t *r, unsigned part)
{
    unsigned line = (r[2] & 0xfff) * 4, all = r[4] & 0x1ff;
    unsigned y = all * part / LCD_OVER_PARTS;
    unsigned n = all * (part + 1) / LCD_OVER_PARTS - y;
    hwaddr need = (hwaddr)line * n, len = need;
    uint32_t a = 0, b = 0;
    const uint32_t *p;

    p = address_space_map(&address_space_memory, (r[1] & 0x7fffffff) +
                          (hwaddr)line * ((r[3] & 0x7ff) + y), &len, false,
                          MEMTXATTRS_UNSPECIFIED);
    if (p && len == need) {
        unsigned i = 0;

#if defined(__ARM_NEON__) || defined(__ARM_NEON)
        uint32x4_t u = vdupq_n_u32(0), v = u;
        uint32_t k[4];

        for (; i + 16 <= need / 4; i += 16) {
            __builtin_prefetch(p + i + 64);
            for (unsigned j = 0; j < 16; j += 4) {
                u = vaddq_u32(u, vld1q_u32(p + i + j));
                v = vaddq_u32(v, u);
            }
        }
        v = veorq_u32(v, vshlq_n_u32(u, 7));
        vst1q_u32(k, v);
        a = k[0] + k[1] * 3 + k[2] * 5 + k[3] * 7;
#endif
        for (; i < need / 4; i++) {
            a += p[i];
            b += a;
        }
    }
    if (p) {
        address_space_unmap(&address_space_memory, (void *)p, len, false, 0);
    }
    return a ^ b << 3;
}

static LcdOver *lcd_over(Nano7LcdState *s, bool all)
{
    const uint32_t *r = &s->regs[0x20 / 4];
    LcdOver *o = s->over;

    if (!o) {
        o = s->over = g_new0(LcdOver, 1);
    }
    if (o->ok && !memcmp(o->key, r, sizeof(o->key))) {
        unsigned i = all ? 0 : o->part, end = all ? LCD_OVER_PARTS : i + 1;

        o->part = (o->part + 1) % LCD_OVER_PARTS;
        while (i < end && lcd_over_sum(r, i) == o->sum[i]) {
            i++;
        }
        if (i == end) {
            return o;
        }
    }
    memcpy(o->key, r, sizeof(o->key));
    for (unsigned i = 0; i < LCD_OVER_PARTS; i++) {
        o->sum[i] = lcd_over_sum(r, i);
    }
    lcd_win_setup(s, 0, &o->v);
    o->n = 0;
    for (unsigned y = 0; y < NANO7_LCD_H; y++) {
        const LcdWin *v = &o->v;

        o->row[y] = v->on && v->src && v->fmt == 7 && !v->dx &&
                    v->ww >= NANO7_LCD_W && y >= v->dy && y - v->dy < v->wh &&
                    !lcd_row_clear((const uint32_t *)(v->src +
                                   (hwaddr)(y - v->dy) * v->stride * 4));
        o->n += o->row[y];
    }
    lcd_win_done(&o->v);
    o->ok = true;
    return o;
}

/*
 * The film and the windows into GRAM; false: there is no film.
 * With no controls over it and all of the panel to itself, which is how a film
 * is nearly always seen, it is drawn to where the screen is shown from, as
 * lcd_compose_direct does it.
 */
static bool lcd_compose_film(Nano7LcdState *s)
{
    uint32_t en = s->regs[0x04 / 4];
    uint32_t row[NANO7_LCD_W], r[ARRAY_SIZE(s->film_key)];
    uint8_t tmp[0x1ff * 4];
    LcdWin win = { 0 };
    unsigned y0 = NANO7_LCD_H, y1 = 0;
    LcdOver *o = NULL;

    if (!nano7_vdec_there(s->regs[0x11c / 4])) {
        s->film_due = true;     /* until then the panel keeps what it has */
        return true;
    }
    lcd_film_from(s, r);
    if (en & 0x10) {
        o = lcd_over(s, !memcmp(r, s->film_there, sizeof(r)) ||
                        !memcmp(r, s->film_key, sizeof(r)));
    }
    if (!(o && o->n) && !(en & 0x20) && lcd_film_covers(r)) {
        uint32_t *e;

        if (!memcmp(r, s->film_there, sizeof(r))) {
            return true;
        }
        e = nano7_lcd_surface && lcd_full_light(s) ? nano7_lcd_surface(s->fb) :
                                                     NULL;
        if (lcd_film(r, e ? e : s->fb, e ? 0xff000000 : 0)) {
            memcpy(s->film_there, r, sizeof(r));
            s->late = (const uint8_t *)e;
            s->late_line = NANO7_LCD_W * 4;
            s->from = NULL;
            s->gram_is_comp = s->comp_stale = true;
            lcd_mark_rows(s, 0, NANO7_LCD_H);
            return true;
        }
    }
    s->film_there[0] = 0;
    if (!s->film || memcmp(r, s->film_key, sizeof(r))) {
        if (!s->film) {
            s->film = g_malloc(sizeof(s->comp));
        }
        s->film_key[0] = 0;
        if (!lcd_film_covers(r)) {
            memset(s->film, 0, sizeof(s->comp));
        }
        if (!lcd_film(r, s->film, 0)) {
            return false;
        }
        memcpy(s->film_key, r, sizeof(r));
    }
    lcd_gram(s);
    if (en & 0x20) {
        lcd_win_setup(s, 1, &win);
    }
    for (unsigned y = 0; y < NANO7_LCD_H; y++) {
        const uint32_t *f = s->film + y * NANO7_LCD_W, *p = NULL;
        uint32_t *g = s->fb + y * NANO7_LCD_W;

        if (o && o->row[y]) {
            p = (const uint32_t *)(o->v.src + (hwaddr)(y - o->v.dy) *
                                   o->v.stride * 4);
            lcd_film_row(row, f, p);
        }
        if (win.on) {
            if (!p) {
                memcpy(row, f, sizeof(row));
            }
            p = row;
            lcd_win_row(&win, 1, y, row, tmp);
        }
        f = p ? row : f;
        if (memcmp(g, f, sizeof(row))) {
            memcpy(g, f, sizeof(row));
            y0 = MIN(y0, y);
            y1 = y + 1;
        }
    }
    lcd_win_done(&win);
    s->gram_is_comp = true;
    if (y1) {
        s->comp_stale = true;
        lcd_mark_rows(s, y0, y1);
    }
    s->from = NULL;
    return true;
}

uint32_t *(*nano7_lcd_surface)(const uint32_t *fb);

/* The one window set-up RetailOS uses: window 0 alone, 32-bit pixels,
 * covering the panel. The composite is then the window's memory without the
 * top byte, so compare and copy it to GRAM in one pass over the guest's
 * buffer (the OS flips between two, so lcd_compose_rows' shadow never helps
 * on a commit). In an animation some of a few rows across the panel differ:
 * then all of it is copied without a compare, to where the screen is shown
 * from (nano7_lcd_surface). GRAM waits then: until the next commit the OS's
 * buffer holds the same, as the OS draws the next picture into the other one
 * (NANO7_LCD_CHECK counts when it does not). Whoever wants to read GRAM calls
 * lcd_gram first. False: not that set-up, nothing done.
 * NANO7_LCD_CMP=1: always compare. NANO7_LCD_LATE=0: GRAM at once; =1: wait
 * also if there is no such surface, for tests. */
static bool lcd_compose_direct(Nano7LcdState *s)
{
    static uint32_t *spare;
    static int cmp = -1, late;
    unsigned y, y0 = NANO7_LCD_H, y1 = 0;
    const uint8_t *was;
    size_t was_line;
    bool all, flip;
    LcdWin v;

    if (!s->gram_is_comp || s->tes == 1 || lcd_slow() ||
        (s->regs[0x04 / 4] & 0x30) != 0x10) {
        return false;
    }
    if (cmp < 0) {
        const char *e = getenv("NANO7_LCD_CMP");

        cmp = e && e[0] == '1';
        e = getenv("NANO7_LCD_LATE");
        late = !e || e[0] != '0';
        if (e && e[0] == '1' && !nano7_lcd_surface) {
            spare = g_malloc(sizeof(s->fb));
        }
    }
    lcd_win_setup(s, 0, &v);
    if (!v.on || !v.src || v.fmt != 7 || v.dx || v.dy ||
        v.ww < NANO7_LCD_W || v.wh < NANO7_LCD_H || ((uintptr_t)v.src & 3)) {
        lcd_win_done(&v);
        return false;
    }
#define ROW(y) ((const uint32_t *)(v.src + (hwaddr)(y) * v.stride * 4))
#define WAS(y) ((const uint32_t *)(was + (y) * was_line))
    was = s->late ? s->late : (const uint8_t *)s->fb;
    was_line = s->late ? s->late_line : NANO7_LCD_W * 4;
    flip = v.src != s->from;
    s->from = v.src;
    all = s->late == v.src;         /* drawn over: nothing to compare with */
    for (y = LCD_PROBE / 2; !all && !cmp && y < NANO7_LCD_H; y += LCD_PROBE) {
        all = lcd_row_differs(WAS(y), ROW(y));
    }
    if (all) {
        uint32_t *e = nano7_lcd_surface && lcd_full_light(s) ?
                      nano7_lcd_surface(s->fb) : spare;
        bool wait = e && flip && late &&
                    v.src != (const uint8_t *)s->turned[0];

        for (y = 0; y < NANO7_LCD_H; y++) {
            lcd_row_copy(wait ? NULL : &s->fb[y * NANO7_LCD_W],
                         e ? e + y * NANO7_LCD_W : NULL, ROW(y));
        }
        s->late = wait ? v.src : NULL;
        s->late_line = v.stride * 4;
        y0 = 0;
        y1 = NANO7_LCD_H;
    }
    for (y = y1; y < NANO7_LCD_H; y++) {
        if (lcd_row_differs(WAS(y), ROW(y))) {
            if (s->late) {
                lcd_gram(s);
                was = (const uint8_t *)s->fb;
                was_line = NANO7_LCD_W * 4;
            }
            lcd_row_copy(&s->fb[y * NANO7_LCD_W], NULL, ROW(y));
            y0 = MIN(y0, y);
            y1 = y + 1;
        }
    }
    if (s->late && !y1) {
        s->late = v.src;            /* the same, and the one shown now */
        s->late_line = v.stride * 4;
    }
#undef WAS
#undef ROW
    lcd_win_done(&v);
    if (y1) {
        s->comp_stale = true;
        lcd_mark_rows(s, y0, y1);
    }
    return true;
}

static void lcd_dump(Nano7LcdState *s)
{
    g_autofree uint8_t *rgb = g_malloc(sizeof(s->fb) / 4 * 3);
    g_autofree char *path = NULL;
    unsigned i;
    FILE *f;
    static int latest_mode = -1;

    lcd_gram(s);
    if (latest_mode < 0) {
        const char *e = getenv("NANO7_DISP_LATEST");
        latest_mode = (e && e[0] == '1') ? 1 : 0;
    }
    if (!latest_mode && s->dumps >= LCD_DUMP_MAX) {
        return;
    }
    for (i = 0; i < ARRAY_SIZE(s->fb); i++) {
        rgb[i * 3] = s->fb[i] >> 16;
        rgb[i * 3 + 1] = s->fb[i] >> 8;
        rgb[i * 3 + 2] = s->fb[i];
    }
    if (latest_mode) {
        g_autofree char *tmp = g_strdup_printf("%s/latest.ppm.tmp", s->dump_dir);
        path = g_strdup_printf("%s/latest.ppm", s->dump_dir);
        f = fopen(tmp, "wb");
        if (!f) {
            return;
        }
        fprintf(f, "P6\n%u %u\n255\n", NANO7_LCD_W, NANO7_LCD_H);
        fwrite(rgb, 3, ARRAY_SIZE(s->fb), f);
        fclose(f);
        rename(tmp, path);
        s->dumps++;
        return;
    }
    path = g_strdup_printf("%s/screen-%05" PRIu64 ".ppm", s->dump_dir, s->tes);
    f = fopen(path, "wb");
    if (!f) {
        fprintf(stderr, "[nano7-lcd] cannot write %s\n", path);
        return;
    }
    fprintf(f, "P6\n%u %u\n255\n", NANO7_LCD_W, NANO7_LCD_H);
    fwrite(rgb, 3, ARRAY_SIZE(s->fb), f);
    fclose(f);
    s->dumps++;
    fprintf(stderr, "[nano7-lcd] t=%.3f s TE %" PRIu64 " screen (win0 0x%08x) "
            "-> %s\n", nano7_now_ns() / 1e9, s->tes,
            s->regs[0x24 / 4], path);
    fflush(stderr);
}

/* The panel's light: the picture the user sees is fb times the backlight.
 * The OS's default level (DAC 0x180) is shown as is, and so is anything
 * brighter (a host pixel cannot go above its value). Below it the light is
 * taken as proportional to the DAC code (an LED current; not measured on a
 * real nano), so pixel values scale by that ratio ^ (1 / 2.2). */
static unsigned lcd_shown_y0, lcd_shown_y1;

void nano7_lcd_shown_rows(unsigned *y0, unsigned *y1)
{
    *y0 = lcd_shown_y0;
    *y1 = lcd_shown_y1;
}

static void lcd_present(Nano7LcdState *s, unsigned y0, unsigned y1)
{
    int i;

    lcd_shown_y0 = 0;
    lcd_shown_y1 = NANO7_LCD_H;
    if (s->bl_off) {
        memset(s->lit, 0, sizeof(s->lit));
        nano7_ui_frame(s->lit);
        return;
    }
    if (lcd_full_light(s)) {
        lcd_shown_y0 = y0;
        lcd_shown_y1 = y1;
        nano7_ui_frame(s->fb);
        return;
    }
    lcd_gram(s);
    /* A light change and a state load both request the entire panel.
     * Ordinary commits need only the rows dirtied since the last show. */
    lcd_shown_y0 = y0;
    lcd_shown_y1 = y1;
#if defined(__ARM_NEON__) || defined(__ARM_NEON)
    if (nano_lcd_scale(s->lit + y0 * NANO7_LCD_W, s->fb + y0 * NANO7_LCD_W,
                       (y1 - y0) * NANO7_LCD_W, s->bl_lut, 0)) {
        nano7_ui_frame(s->lit);
        return;
    }
#endif
    for (i = y0 * NANO7_LCD_W; i < y1 * NANO7_LCD_W; i++) {
        uint32_t p = s->fb[i];

        s->lit[i] = s->bl_lut[p >> 16 & 0xff] << 16 |
                    s->bl_lut[p >> 8 & 0xff] << 8 | s->bl_lut[p & 0xff];
    }
    nano7_ui_frame(s->lit);
}

/* NANO7_LCD_CHECK=1: what a scan left in got (NULL: in GRAM, or late) must
 * be the full-frame composite, and the OS must not have changed what is late
 * since then */
static bool lcd_check_on(void)
{
    static int check = -1;

    if (check < 0) {
        const char *e = getenv("NANO7_LCD_CHECK");
        check = e && e[0] == '1';
    }
    return check;
}

static uint32_t lcd_check_was[NANO7_LCD_W * NANO7_LCD_H];
static const uint8_t *lcd_check_src;    /* the last picture was late: here */
static size_t lcd_check_line;

static void lcd_check_late(Nano7LcdState *s)
{
    static uint64_t frames, diffs;
    unsigned y;

    if (!lcd_check_src) {
        return;
    }
    frames++;
    for (y = 0; y < NANO7_LCD_H; y++) {
        if (lcd_row_differs(&lcd_check_was[y * NANO7_LCD_W],
                            (const uint32_t *)(lcd_check_src +
                                               y * lcd_check_line))) {
            diffs++;
            break;
        }
    }
    if (frames % 300 == 0 || y < NANO7_LCD_H) {
        fprintf(stderr, "[nano7-lcd] late GRAM: %" PRIu64 " frames, %" PRIu64
                " drawn over (row %u)\n", frames, diffs, y);
    }
    lcd_check_src = NULL;
}

static void lcd_check(Nano7LcdState *s, const uint32_t *got)
{
    if (lcd_check_on()) {
        g_autofree uint32_t *keep = g_memdup2(s->comp, sizeof(s->comp));

        if (got == s->comp) {
            got = keep;
        } else if (!got) {
            for (unsigned y = 0; y < NANO7_LCD_H; y++) {
                lcd_row_copy(&lcd_check_was[y * NANO7_LCD_W], NULL,
                             s->late ? (const uint32_t *)
                             (s->late + y * s->late_line) :
                             &s->fb[y * NANO7_LCD_W]);
            }
            got = lcd_check_was;
            lcd_check_src = s->late;
            lcd_check_line = s->late_line;
        }
        memset(s->comp, 0, sizeof(s->comp));
        if (s->regs[0x04 / 4] & 0x10) {
            lcd_window(s, 0);
        }
        if (s->regs[0x04 / 4] & 0x20) {
            lcd_window(s, 1);
        }
        s->check_frames++;
        if (memcmp(got, s->comp, sizeof(s->comp))) {
            s->check_diffs++;
        }
        if ((s->check_frames % 600) == 0 || s->check_diffs == 1) {
            fprintf(stderr, "[nano7-lcd] row-scan check: %" PRIu64
                    " frames, %" PRIu64 " differ\n", s->check_frames,
                    s->check_diffs);
        }
        memcpy(s->comp, keep, sizeof(s->comp));
    }
}

/* Composite the enabled windows into GRAM. */
static void lcd_compose(Nano7LcdState *s)
{
    uint32_t hash = 2166136261u;
    unsigned i;
    static int oldscan = -1;

    if (oldscan < 0) {
        const char *e = getenv("NANO7_LCD_OLDSCAN");
        oldscan = e && e[0] == '1';
    }
    lcd_check_late(s);
    s->film_due = false;
    if (lcd_film_on(s) && lcd_compose_film(s)) {
        return;
    }
    s->film_there[0] = 0;
    if (!oldscan && lcd_compose_direct(s)) {
        lcd_check(s, NULL);
        return;
    }
    lcd_comp_sync(s);
    if (!oldscan) {
        bool changed = lcd_compose_rows(s);

        lcd_check(s, s->comp);
        if (changed) {
            memcpy(s->fb, s->comp, sizeof(s->fb));
            s->gram_is_comp = true;
            lcd_mark_rows(s, 0, NANO7_LCD_H);
        }
    } else {
        memset(s->comp, 0, sizeof(s->comp));
        if (s->regs[0x04 / 4] & 0x10) {
            lcd_window(s, 0);
        }
        if (s->regs[0x04 / 4] & 0x20) {
            lcd_window(s, 1);
        }
        for (i = 0; i < ARRAY_SIZE(s->comp); i++) {
            hash = (hash ^ s->comp[i]) * 16777619u;
        }
        if (s->tes == 1 || hash != s->last_hash) {
            s->last_hash = hash;
            memcpy(s->fb, s->comp, sizeof(s->fb));
            s->gram_is_comp = true;
            lcd_mark_rows(s, 0, NANO7_LCD_H);
        }
    }
}

static void lcd_show(Nano7LcdState *s)
{
    if (!s->dirty) {
        return;
    }
    s->dirty = false;
    lcd_present(s, s->y0, s->y1);
    s->updates++;
    if (s->dump_dir) {
        lcd_dump(s);
    }
}

void nano7_lcd_film_there(void)
{
    if (lcd_singleton && lcd_singleton->film_due) {
        lcd_compose(lcd_singleton);
        lcd_show(lcd_singleton);
    }
}

bool nano7_lcd_te_waits, nano7_lcd_te_idle;
void (*nano7_lcd_sent)(void);
bool (*nano7_lcd_refresh_in)(int64_t *next, int64_t *period);

/* The next place in the rhythm after at, for a pulse now. The pulses keep to a
 * beat of 60 Hz: one that comes late, because the frame was not finished, does
 * not put off the ones after it, and work that takes 14 ms at times and 19 ms
 * at others gives 60 frames a second (57 when each pulse came 16.7 ms after
 * the one before).
 *
 * Who shows the panel on a screen of its own (touch 4) can say when that is
 * refreshed. A pulse is due LCD_TE_PHASE after it then: each refresh gets one
 * frame, and finds it also if it was late. Without that some refreshes got two
 * frames, of which one was never seen, and others none.
 * NANO7_TE_PHASE: us, -1: no matter when the screen is refreshed. */
#define LCD_TE_PHASE    2000000
#define LCD_TE_LATE     12000000    /* later than that: a new beat */
#define LCD_TE_GAP      11500000    /* the OS drops pulses within 10 ms */

static int64_t lcd_beat(int64_t now, int64_t at)
{
    int64_t period = LCD_TE_PERIOD, next, e;
    static int64_t phase = -2;

    if (phase == -2) {
        const char *v = getenv("NANO7_TE_PHASE");

        phase = v ? atoi(v) * (atoi(v) < 0 ? 1LL : 1000LL) : LCD_TE_PHASE;
    }
    if (phase >= 0 && nano7_lcd_refresh_in &&
        nano7_lcd_refresh_in(&next, &period)) {
        /* the nearest one of those times */
        at += period;
        e = (at - (now + next + phase)) % period;
        e += e < 0 ? period : 0;
        return at - (e > period / 2 ? e - period : e);
    }
    return at + period;
}

/* The panel's TE pulse, 60 Hz. The panel shows its own GRAM, which only a
 * memory write (0x2c) fills, so once RetailOS does those, look at the
 * windows here only now and then: every half second, if none came since. */
static void lcd_pulse(Nano7LcdState *s)
{
    int64_t now = nano7_now_ns(), next;
    unsigned scan = s->held && !s->sent ? 5 : 30;

    if (s->te_low) {            /* from a state saved during a pulse */
        s->te_low = false;
        nano7_gpio_set_level(NANO7_GPIO_LCD_TE, 1);
    }
    /* keep the rhythm when this runs late, unless whole pulses were missed */
    if (now < s->beat || now - s->beat >=
        (nano7_lcd_te_waits ? LCD_TE_LATE : LCD_TE_PERIOD)) {
        s->beat = now;
    }
    s->held = s->waiting = nano7_lcd_te_idle = false;
    s->beat = lcd_beat(now, s->beat);
    next = nano7_lcd_te_waits ? MAX(s->beat, now + LCD_TE_GAP) : s->beat;
    s->te_at = next;
    s->tes++;
    nano7_gpio_low_until(NANO7_GPIO_LCD_TE, now + LCD_TE_LOW);
    s->quiet = s->sent ? 0 : s->quiet + 1;
    if (!s->sent && (!s->commits || s->quiet % scan == 0 || lcd_te_scan())) {
        lcd_compose(s);
        s->te_scans++;
    }
    s->sent = false;
    lcd_show(s);
    nano7_timer_mod(s->te_timer, next);
}

/* The thread that draws (0x0802d8b4) does this for every frame: forget the
 * pulses so far, wait for a pulse, draw, hand the frame over; the next pulse
 * shows it. At a fixed 60 Hz a frame that takes 17 ms or more misses a pulse
 * and lasts 33 ms, and for the rest of the time nothing runs. A host this
 * slow has many of those. So while frames follow each other, a pulse that
 * nobody waits for yet is held back until somebody does, 33 ms at most.
 * They keep to a rhythm (lcd_beat), and the OS takes no time from them: it
 * drops those within 10 ms and masks them when nothing moves.
 *
 * A finished frame alone does not end the wait at once: the pulse would come
 * before the thread forgets the pulses so far. It gets there within a
 * fraction of LCD_TE_SOON; frames of others (a fade) go then.
 *
 * The thread that draws goes before the one that takes touches and buttons
 * and those that load. With a pulse always there, frames of 20 ms left them
 * nothing: a page that is drawn again and again took no touch for 10 s. So
 * the pulse waits until the OS has nothing else to do, or for LCD_TE_OTHERS,
 * up to LCD_TE_OTHERS_MAX when that was not enough for some frames.
 *
 * When a list has to load what comes next, it stands still, but the OS goes on
 * to draw it. Such a frame, like the one before, took most of the time from
 * the thread that loads: 0.3 s for 0.1 s of work. Then the pulse waits until
 * that thread is through (the OS has nothing else to do), or for
 * LCD_TE_SAME_MAX (NANO7_TE_SAME: ms, 0: as for the others).
 *
 * While a film plays none is held back: the OS shows each of its pictures at
 * the pulse nearest to its time.
 *
 * After LCD_TE_QUIET pulses that nobody wanted the picture stands still, and
 * the interrupt alone, 60 times a second, was a quarter of what the guest does
 * then. One every LCD_TE_STILL is left, for who waits in another place. */
#define LCD_TE_WAIT     (2 * (int64_t)LCD_TE_PERIOD)
#define LCD_TE_STILL    100000000
#define LCD_TE_QUIET    15
#define LCD_TE_SOON     1500000
#define LCD_TE_OTHERS   3000000
#define LCD_TE_OTHERS_MAX 8000000
#define LCD_TE_SAME_MAX 100000000

/* The homebrew apps draw and hand over their picture 60 times a second, also
 * when it stays as it is; that was three quarters of the CPU. After
 * LCD_TE_RESTS frames like that there is one every LCD_TE_REST, until one is
 * different or somebody touches the screen or a button. A hand is never quite
 * still: when the device moves, LCD_TE_MOVED frames show whether the app
 * follows it. NANO7_TE_REST=0: never. */
#define LCD_TE_REST     100000000
#define LCD_TE_RESTS    120
#define LCD_TE_MOVED    20

/* the next pulse is not to come before that */
static int64_t lcd_rest(Nano7LcdState *s)
{
    static int on = -1;

    if (on < 0) {
        const char *e = getenv("NANO7_TE_REST");
        on = !e || atoi(e);
    }
    return on && s->sames >= LCD_TE_RESTS && !lcd_film_on(s) ?
           s->beat + LCD_TE_REST - LCD_TE_PERIOD : 0;
}

static void lcd_awake(unsigned frames)
{
    Nano7LcdState *s = lcd_singleton;

    if (s) {
        if (lcd_rest(s)) {              /* not within LCD_TE_GAP */
            nano7_timer_mod(s->te_timer, MAX(nano7_now_ns(), s->beat -
                                             LCD_TE_PERIOD + LCD_TE_GAP));
        }
        s->sames = MIN(s->sames, LCD_TE_RESTS - frames);
    }
}

void nano7_lcd_touched(void)
{
    lcd_awake(LCD_TE_RESTS);
}

void nano7_lcd_moved(void)
{
    lcd_awake(LCD_TE_MOVED);
}

static int64_t lcd_te_others(Nano7LcdState *s, int64_t ns)
{
    static int64_t same = -1;

    if (same < 0) {
        const char *e = getenv("NANO7_TE_SAME");
        same = e ? atoi(e) * 1000000LL : LCD_TE_SAME_MAX;
    }
    return s->same && same ? same : MIN(ns, LCD_TE_OTHERS_MAX);
}

static void lcd_te(void *opaque)
{
    Nano7LcdState *s = opaque;
    int64_t now = nano7_now_ns(), rest = lcd_rest(s);
    bool film = lcd_film_on(s);

    if (now < rest) {
        nano7_lcd_te_idle = false;
        nano7_timer_mod(s->te_timer, rest);
        return;
    }
    if (nano7_lcd_te_waits && !s->waiting) {
        if (s->ready && now - s->ready_at < LCD_TE_SOON && !film) {
            nano7_timer_mod(s->te_timer, s->ready_at + LCD_TE_SOON);
            return;
        }
        if (!s->ready && !s->held &&
            ((s->sent && !film) || s->quiet >= LCD_TE_QUIET)) {
            s->held = true;
            nano7_timer_mod(s->te_timer,
                            now + (s->sent ? LCD_TE_WAIT : LCD_TE_STILL));
            return;
        }
    }
    if (nano7_lcd_te_idle) {
        s->others = lcd_te_others(s, s->others * 2);
    } else if (s->waiting && now < s->wait_at + s->others &&
               !first_cpu->halted && !film) {
        nano7_lcd_te_idle = true;
        nano7_timer_mod(s->te_timer, s->wait_at + s->others);
        return;
    }
    lcd_pulse(s);
}

void nano7_lcd_ready(void)
{
    Nano7LcdState *s = lcd_singleton;

    if (s) {
        s->ready = true;
        s->ready_at = nano7_now_ns();
        if (s->held) {
            nano7_timer_mod(s->te_timer, s->ready_at + LCD_TE_SOON);
        }
    }
}

void nano7_lcd_waiting(void)
{
    Nano7LcdState *s = lcd_singleton;

    if (s) {
        s->waiting = true;
        s->wait_at = nano7_now_ns();
        s->others = lcd_te_others(s, MAX(s->others, LCD_TE_OTHERS));
        if (s->wait_at >= s->te_at && s->wait_at >= lcd_rest(s) &&
            !lcd_film_on(s)) {
            nano7_lcd_te_idle = true;
            nano7_timer_mod(s->te_timer, s->wait_at + s->others);
        }
    }
}

void nano7_lcd_idle(void)
{
    Nano7LcdState *s = lcd_singleton;

    if (s && nano7_lcd_te_idle) {
        s->others = LCD_TE_OTHERS;
        lcd_pulse(s);
    }
}

static uint64_t lcd_read(void *opaque, hwaddr off, unsigned size)
{
    Nano7LcdState *s = opaque;

    return s->regs[off / 4];
}

static void lcd_write(void *opaque, hwaddr off, uint64_t v, unsigned size)
{
    Nano7LcdState *s = opaque;

    if ((off == 0x24 || off == 0x44) && s->regs[off / 4] != v &&
        s->base_changes++ < 16) {
        fprintf(stderr, "[nano7-lcd] t=%.3f s pc=0x%08x window %d base -> "
                "0x%08x (ctl 0x%08x, en 0x%x)\n",
                nano7_now_ns() / 1e9,
                current_cpu ? ARM_CPU(current_cpu)->env.regs[15] : 0,
                off == 0x44, (uint32_t)v, s->regs[(off - 4) / 4],
                (s->regs[0x04 / 4] >> 4) & 3);
    }
    if (off == 0x00) {                  /* enable / stop handshake */
        uint32_t old = s->regs[0];
        bool stopped = old & 2;

        if (v & 0x100) {                /* stop request: done at once */
            stopped = true;
            if (s->stops++ < 4) {
                fprintf(stderr, "[nano7-lcd] t=%.3f s pc=0x%08x stop "
                        "request (reg 0 = 0x%08x): stopped\n",
                        nano7_now_ns() / 1e9,
                        current_cpu ? ARM_CPU(current_cpu)->env.regs[15] : 0,
                        (uint32_t)v);
            }
        }
        if ((v & 1) && !(old & 1)) {
            stopped = false;            /* re-enabled */
        }
        v = (v & ~0x102ull) | (stopped ? 2 : 0);
    }
    s->regs[off / 4] = v;
    s->written[off / 4] = true;
}

/* native-run's stubs: where a register is kept that an access only loads
 * from or stores to (all but the stop handshake). written[] and the log of
 * the window addresses, for the logs only, miss what the stubs store. */
uint32_t *nano7_lcd_field(uint32_t off, bool wr);
uint32_t *nano7_lcd_field(uint32_t off, bool wr)
{
    return lcd_singleton && (off || !wr) ? &lcd_singleton->regs[off / 4] : NULL;
}

static const MemoryRegionOps lcd_ops = {
    .read = lcd_read,
    .write = lcd_write,
    .endianness = DEVICE_NATIVE_ENDIAN,
    .valid = { .min_access_size = 4, .max_access_size = 4 },
    .impl = { .min_access_size = 4, .max_access_size = 4 },
};

/* ------------------------------------------------ MIPI DSI controller --- */
#define DSIM_CONFIG     0x10
#define DSIM_ESCMODE    0x18
#define DSIM_INTSRC     0x2c
#define DSIM_RX_DONE    (1u << 18)
#define DSIM_RX_EMPTY   (1u << 24)
#define DSIM_PKTHDR     0x34
#define DSIM_PAYLOAD    0x38
#define DSIM_RXFIFO     0x3c
#define DSIM_FIFOCTRL   0x44
#define DSIM_EMPTY      (1u << 22 | 1u << 20)   /* header + payload FIFO */
#define DSIM_FULL       (1u << 21)
/* +0x00 status (Session 66): after a wake the OS re-initialises the link
 * and waits (wait helper 0x083c30a8) for bit 0 (0x080025d4: data lane 0
 * stop state) and, after a software reset, bit 20 (0x0800265a: reset
 * released); the link is always up here: lanes 0-3 + clock in stop state,
 * reset released. Without it the panel power-on failed 5 times and the OS
 * panicked at 0x0821b1a2 (the wake crash) */
#define DSIM_STATUS     0x00
#define DSIM_READY      (0xfu | 1u << 8 | 1u << 20)

static void dsi_pixel(Nano7LcdState *s, const uint8_t *rgb)
{
    if (s->cur_x < NANO7_LCD_W && s->cur_y < NANO7_LCD_H) {
        lcd_comp_sync(s);
        s->gram_is_comp = false;
        s->fb[s->cur_y * NANO7_LCD_W + s->cur_x] =
            rgb[0] << 16 | rgb[1] << 8 | rgb[2];
    }
    s->dsi_pixels++;
    if (++s->cur_x > s->win_x1) {
        s->cur_x = s->win_x0;
        if (++s->cur_y > s->win_y1) {
            s->cur_y = s->win_y0;
        }
    }
}

/* one DCS long write: command byte + parameters */
static void dsi_dcs(Nano7LcdState *s, const uint8_t *p, unsigned len)
{
    unsigned i;

    switch (p[0]) {
    case 0x2a:                  /* SET_COLUMN_ADDRESS */
        if (len >= 5) {
            s->win_x0 = p[1] << 8 | p[2];
            s->win_x1 = p[3] << 8 | p[4];
        }
        break;
    case 0x2b:                  /* SET_PAGE_ADDRESS */
        if (len >= 5) {
            s->win_y0 = p[1] << 8 | p[2];
            s->win_y1 = p[3] << 8 | p[4];
        }
        break;
    case 0x2c:                  /* WRITE_MEMORY_START */
        s->cur_x = s->win_x0;
        s->cur_y = s->win_y0;
        /* fall through */
    case 0x3c:                  /* WRITE_MEMORY_CONTINUE */
        for (i = 1; i + 3 <= len; i += 3) {
            dsi_pixel(s, p + i);
        }
        lcd_mark_rows(s, 0, NANO7_LCD_H);
        break;
    default:
        break;
    }
}

/* kept as it reads: the FIFOs are always empty */
static void dsim_fifoctrl(Nano7LcdState *s, uint32_t v)
{
    s->dsim_regs[DSIM_FIFOCTRL / 4] = (v | DSIM_EMPTY) & ~DSIM_FULL;
}

static uint64_t dsim_read(void *opaque, hwaddr off, unsigned size)
{
    Nano7LcdState *s = opaque;

    if (s->dsi_trace && off != DSIM_FIFOCTRL) {     /* NANO7_DSI_TRACE */
        fprintf(stderr, "[nano7-lcd] t=%.3f s pc=0x%08x DSIM read +0x%02x "
                "-> 0x%08x\n", nano7_now_ns() / 1e9,
                current_cpu ? ARM_CPU(current_cpu)->env.regs[15] : 0,
                (unsigned)off, s->dsim_regs[off / 4]);
    }

    if (off == DSIM_ESCMODE) {
        return (s->dsim_regs[off / 4] & ~DSIM_RX_EMPTY) |
               (s->dsi_rx_words ? 0 : DSIM_RX_EMPTY);
    }
    if (off == DSIM_RXFIFO) {
        switch (s->dsi_rx_words) {
        case 2:
            s->dsi_rx_words--;
            return 0x041c;    /* DCS long response, four payload bytes */
        case 1:
            s->dsi_rx_words--;
            return 0x112ba4b1; /* panel ID from the RetailOS RAM capture */
        default:
            return 0;
        }
    }
    if (off == DSIM_STATUS) {
        return s->dsim_regs[off / 4] | DSIM_READY;
    }
    return s->dsim_regs[off / 4];
}

static void dsim_write(void *opaque, hwaddr off, uint64_t v, unsigned size)
{
    Nano7LcdState *s = opaque;

    switch (off) {
    case DSIM_INTSRC:
        s->dsim_regs[off / 4] &= ~v;
        return;
    case DSIM_FIFOCTRL:
        dsim_fifoctrl(s, v);
        return;
    case DSIM_PAYLOAD:
        if (s->pkt_len + 4 <= sizeof(s->pkt)) {
            stl_le_p(s->pkt + s->pkt_len, v);
            s->pkt_len += 4;
        }
        break;
    case DSIM_PKTHDR: {
        unsigned type = v & 0x3f, len = (v >> 8) & 0xffff;

        if ((type == 0x29 || type == 0x39) && len && len <= s->pkt_len) {
            dsi_dcs(s, s->pkt, len);
        }
        if (type == 0x05 && (len & 0xff) == 0x2c) {
            /* The OS's commit, called on TE, sets the windows and then sends
             * WRITE_MEMORY_START: the controller streams the frame to the
             * panel now. Waiting for the next TE showed it 16 ms late. */
            lcd_compose(s);
            s->same = !s->dirty;
            s->sames = s->same ? s->sames + 1 : 0;
            s->sent = true;
            s->ready = false;
            s->commits++;
            nano7_osui_timers();
            if (nano7_lcd_sent) {
                nano7_lcd_sent();
            }
            lcd_show(s);
        }
        if (type == 0x06 && len == 0xa1) {
            s->dsi_rx_words = 2;
            s->dsim_regs[DSIM_INTSRC / 4] |= DSIM_RX_DONE;
        }
        if (s->dsi_packets++ < 8 || s->dsi_trace) {
            fprintf(stderr, "[nano7-lcd] t=%.3f s DSI packet type 0x%02x len "
                    "%u cmd 0x%02x\n", nano7_now_ns() /
                    1e9, type, len, s->pkt_len ? s->pkt[0] : 0);
        }
        s->pkt_len = 0;
        break;
    }
    }
    s->dsim_regs[off / 4] = v;
}

/*
 * 0x38300000 DSI transport bridge (docs/research/display-cap.md; Session 66
 * RE, snap6): the pipe set-up 0x08002728 and power-off 0x080034ac wait up
 * to 2 s for +0x1c bit 12 (bridge idle) before reconfiguring, write +0x30
 * = 1 and wait for it to read 0 (0x0800650a), then set +0x00 bit 10 and
 * wait to read it back (0x08003526); +0x80 = 1 pushes a frame to the
 * panel. Unmapped (reads 0) the waits failed on every wake -> OS panic.
 * Model: registers read back what was written; +0x1c always idle, +0x30
 * and +0x80 commands complete at once.
 */
#define BRIDGE_IDLE     0x1000

static uint64_t bridge_read(void *opaque, hwaddr off, unsigned size)
{
    Nano7LcdState *s = opaque;

    switch (off) {
    case 0x1c:
        return s->bridge_regs[off / 4] | BRIDGE_IDLE;
    case 0x30:
    case 0x80:
        return 0;
    default:
        return s->bridge_regs[off / 4];
    }
}

static void bridge_write(void *opaque, hwaddr off, uint64_t v, unsigned size)
{
    Nano7LcdState *s = opaque;

    s->bridge_regs[off / 4] = v;
}

/* native-run's stubs, as nano7_lcd_field: what each commit looks at */
uint32_t *nano7_bridge_field(uint32_t off, bool wr);
uint32_t *nano7_bridge_field(uint32_t off, bool wr)
{
    Nano7LcdState *s = lcd_singleton;

    return !s || off >= sizeof(s->bridge_regs) ||
           (!wr && (off == 0x1c || off == 0x30 || off == 0x80)) ? NULL :
           &s->bridge_regs[off / 4];
}

uint32_t *nano7_dsim_field(uint32_t off, bool wr);
uint32_t *nano7_dsim_field(uint32_t off, bool wr)
{
    Nano7LcdState *s = lcd_singleton;

    return s && !s->dsi_trace &&
           (off == DSIM_CONFIG || (off == DSIM_FIFOCTRL && !wr)) ?
           &s->dsim_regs[off / 4] : NULL;
}

static const MemoryRegionOps bridge_ops = {
    .read = bridge_read,
    .write = bridge_write,
    .endianness = DEVICE_NATIVE_ENDIAN,
    .valid = { .min_access_size = 4, .max_access_size = 4 },
    .impl = { .min_access_size = 4, .max_access_size = 4 },
};

static const MemoryRegionOps dsim_ops = {
    .read = dsim_read,
    .write = dsim_write,
    .endianness = DEVICE_NATIVE_ENDIAN,
    .valid = { .min_access_size = 4, .max_access_size = 4 },
    .impl = { .min_access_size = 4, .max_access_size = 4 },
};

static int lcd_pre_save(void *opaque)
{
    lcd_comp_sync(opaque);
    return 0;
}

static int lcd_post_load(void *opaque, int version_id)
{
    Nano7LcdState *s = opaque;

    lcd_mark_rows(s, 0, NANO7_LCD_H);   /* push the restored GRAM at the next TE */
    s->gram_is_comp = !memcmp(s->fb, s->comp, sizeof(s->fb));
    s->comp_stale = false;
    s->sent = false;
    s->sames = 0;
    s->ready = s->held = s->waiting = nano7_lcd_te_idle = false;
    s->shadow_ok = false;       /* comp came from the state: compose anew */
    s->late = s->from = NULL;
    s->film_key[0] = s->film_there[0] = 0;
    lcd_over_forget(s);
    dsim_fifoctrl(s, s->dsim_regs[DSIM_FIFOCTRL / 4]);
    return 0;
}

/* after a state load: show the restored frame now, even while paused (the
 * TE pulse that would push it runs on guest time, frozen by a pause) */
void nano7_lcd_refresh(void)
{
    if (lcd_singleton) {
        lcd_present(lcd_singleton, 0, NANO7_LCD_H);
    }
}

void nano7_lcd_set_backlight(unsigned code, bool on)
{
    Nano7LcdState *s = lcd_singleton;
    int i;

    if (!s || (code == s->bl_code && on == !s->bl_off)) {
        return;
    }
    s->bl_code = code;
    s->bl_off = !on;
    for (i = 0; i < 256; i++) {
        s->bl_lut[i] = lrint(i * pow(MIN(code, LCD_BL_FULL) /
                                     (double)LCD_BL_FULL, 1 / 2.2));
    }
    lcd_present(s, 0, NANO7_LCD_H);
}

static bool lcd_bridge_needed(void *opaque)
{
    return true;
}

static const VMStateDescription vmstate_lcd_bridge = {
    .name = "nano7-lcd/bridge",
    .version_id = 1,
    .minimum_version_id = 1,
    .needed = lcd_bridge_needed,
    .fields = (const VMStateField[]) {
        VMSTATE_UINT32_ARRAY(bridge_regs, Nano7LcdState, 0x100 / 4),
        VMSTATE_END_OF_LIST()
    }
};

static bool lcd_dsi_rx_needed(void *opaque)
{
    Nano7LcdState *s = opaque;

    return s->dsi_rx_words != 0;
}

static const VMStateDescription vmstate_lcd_dsi_rx = {
    .name = "nano7-lcd/dsi-rx",
    .version_id = 1,
    .minimum_version_id = 1,
    .needed = lcd_dsi_rx_needed,
    .fields = (const VMStateField[]) {
        VMSTATE_UINT8(dsi_rx_words, Nano7LcdState),
        VMSTATE_END_OF_LIST()
    }
};

static const VMStateDescription vmstate_lcd = {
    .name = "nano7-lcd",
    .version_id = 1,
    .minimum_version_id = 1,
    .pre_save = lcd_pre_save,
    .post_load = lcd_post_load,
    .fields = (const VMStateField[]) {
        VMSTATE_UINT32_ARRAY(regs, Nano7LcdState, LCD_SIZE / 4),
        VMSTATE_BOOL_ARRAY(written, Nano7LcdState, LCD_SIZE / 4),
        VMSTATE_TIMER_PTR(te_timer, Nano7LcdState),
        VMSTATE_BOOL(te_low, Nano7LcdState),
        VMSTATE_UINT32_ARRAY(fb, Nano7LcdState, NANO7_LCD_W * NANO7_LCD_H),
        VMSTATE_UINT32_ARRAY(comp, Nano7LcdState, NANO7_LCD_W * NANO7_LCD_H),
        VMSTATE_UINT32(last_hash, Nano7LcdState),
        VMSTATE_UINT32_ARRAY(dsim_regs, Nano7LcdState, LCD_SIZE / 4),
        VMSTATE_UINT8_ARRAY(pkt, Nano7LcdState, 0x4000),
        VMSTATE_UINT32(pkt_len, Nano7LcdState),
        VMSTATE_UINT32(win_x0, Nano7LcdState),
        VMSTATE_UINT32(win_x1, Nano7LcdState),
        VMSTATE_UINT32(win_y0, Nano7LcdState),
        VMSTATE_UINT32(win_y1, Nano7LcdState),
        VMSTATE_UINT32(cur_x, Nano7LcdState),
        VMSTATE_UINT32(cur_y, Nano7LcdState),
        VMSTATE_UINT64(tes, Nano7LcdState),
        VMSTATE_END_OF_LIST()
    },
    .subsections = (const VMStateDescription * const []) {
        &vmstate_lcd_dsi_rx,
        &vmstate_lcd_bridge,            /* optional: older states load */
        NULL
    }
};

void nano7_lcd_attach(MemoryRegion *parent, hwaddr base, const char *dump_dir)
{
    Nano7LcdState *s = g_new0(Nano7LcdState, 1);

    if (dump_dir) {
        s->dump_dir = g_strdup(dump_dir);
        g_mkdir_with_parents(dump_dir, 0755);
    }
    s->dsi_trace = getenv("NANO7_DSI_TRACE") != NULL;
    lcd_singleton = s;
    atexit(lcd_summary);
    vmstate_register_any(NULL, &vmstate_lcd, s);
    nano7_gpio_model_pin(NANO7_GPIO_LCD_TE, 1);
    s->te_timer = timer_new_ns(QEMU_CLOCK_VIRTUAL, lcd_te, s);
    nano7_clock_track(nano7_clock_vcpu(s->te_timer), true);
    nano7_timer_mod(s->te_timer, nano7_now_ns() +
                 LCD_TE_PERIOD);
    memory_region_init_io(&s->mr, NULL, &lcd_ops, s, "nano7.lcd", LCD_SIZE);
    memory_region_add_subregion_overlap(parent, base, &s->mr, 0);
    s->win_x1 = NANO7_LCD_W - 1;
    s->win_y1 = NANO7_LCD_H - 1;
    memory_region_init_io(&s->dsim_mr, NULL, &dsim_ops, s, "nano7.dsim",
                          LCD_SIZE);
    memory_region_add_subregion_overlap(parent, 0x3d800000, &s->dsim_mr, 0);
    memory_region_init_io(&s->bridge_mr, NULL, &bridge_ops, s, "nano7.dsibridge",
                          sizeof(s->bridge_regs));
    memory_region_add_subregion_overlap(parent, 0x38300000, &s->bridge_mr, 0);
}
