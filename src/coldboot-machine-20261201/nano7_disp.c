/*
 * nano7_disp.c -- 0x39000000 display pipe (2D blitter) for the iPod
 * nano 7G (S5L8747). Frame done on VIC IRQ 37.
 *
 * It is a memory-to-memory 2D blitter, not a scan-out (Session 18 RE, ring
 * interpreter 0x081baae0, record builders 0x081bb534/3dc/8e8/83c/a3c):
 *   +0x00  status        bit0 idle/ready (init + power-off spin for it),
 *                        bit1 running (submit 0x083bab28 won't kick)
 *   +0x04  mode + kick   bits 25:24 L0 mode, 29:28 L1 mode: 0 copy,
 *                        2 blend (+0x280 words), 1 solid fill (+0x290,
 *                        written as is, alpha included);
 *                        ring command 10 ORs in bit0 = kick (one-shot)
 *   +0x08  irq enable    bit0      +0x0c irq status bit0 frame done, W1C
 *   L0 (source)  +0x10 format (6 = ARGB8888, straight alpha; 4 = RGB565,
 *                opaque: the decoded album art / placeholder, Session 29;
 *                15 = 8-bit alpha, the colour is in the low bytes of
 *                +0x280: glyphs of a text in an East Asian font),
 *                +0x14 addr,
 *                +0x1c stride (pixels, low half), +0x20 origin (x<<16|y,
 *                in quarter pixels), +0x24 size (w<<16|h)
 *   L1 (destination, read-modify-write)  +0x30 format, +0x34 base,
 *                +0x3c stride (pixels), +0x40 size, +0x44 position (x<<16|y)
 *   +0x50/+0x54  x/y step (src<<16)/dst, 0x10000 = 1:1 (nearest here)
 *   +0x280..+0x28c blend: w0/w1 source colour/alpha factor, w2/w3 dest;
 *                each: bits 30:29 selector (0 = the word's own constant:
 *                bytes 0-2 colour, byte 0 alpha), 27:24 op (0 one, 1 source
 *                alpha, 7 constant alpha = low byte of w1 / w3), bit 28 =
 *                1 - factor. out = S * fs + D * fd per channel.
 *   +0x04 bit 17 (Session 66): set by the record builder 0x081bb8e8 from
 *                a per-blit state flag (params +0x2c), seen only on the
 *                compositor's blit of an OpenGL ES layer (mode 0x22020000,
 *                same factors as every other blend) and on the home
 *                screen's icon blits. Modeled as "source premultiplied":
 *                a source-alpha colour factor becomes one (out = S + D *
 *                (1 - sa), like AC_SRC_ALPHA). Evidence: the icon images
 *                (0x089d47b0, 0x089c8388 in snap6) are premultiplied -
 *                98 % of their partly transparent pixels have no channel
 *                above alpha; ignoring the bit multiplied them by alpha a
 *                second time (dark edges), "opaque" gave black squares.
 *                For a GL layer whose alpha is < 1 on opaque surfaces
 *                (N64-style games: the GPU writes the blended alpha) the
 *                straight reading darkened it to S * sa over the cleared
 *                surface; now one blit shows the GPU's colours exactly.
 *                When two GL frames land in the intermediate surface before
 *                a composite (it is cleared only after), the second adds
 *                the first * (1 - sa): such pixels come out brighter, as
 *                they would on the device under this reading.
 *                NANO7_DISP_BIT17=0 ignores the bit (old behaviour).
 *   +0x290 fill colour (ARGB)   +0x260 version, driver wants >= 0x60005
 *   +0x60..+0xef  scaler taps across: nine phases (sixteenths of a pixel,
 *                9..15 are 7..1 mirrored) of eight taps, two per word, the
 *                first in the high half, nine bits with sign, sum 128;
 *                the pixel itself is the fourth. +0xf0..+0x137 the same for
 *                the rows: four taps, the row itself is the second. The OS
 *                loads another set per ratio: the pixel alone for 1:1,
 *                smoother ones to make a picture smaller.
 * Other offsets (+0x220.. colour matrix) are stored.
 *
 * Model: the blit runs at the kick; +0x00 = 2 (running), 20 us + 5 ns per
 * pixel later +0x00 = 1, +0x0c bit0, IRQ 37 while (+0x0c & +0x08 & 1).
 * Sources in format 6, 4 or 15, destinations in format 6 or 4 are blitted
 * (others logged once per format). RGB565 pictures go through the scaler
 * taps (photos: 480 x 864 made half as large); 32-bit surfaces take the
 * nearest pixel, which costs the touch 4 less and only shows while an app
 * opens or closes (0.3 s). What is on screen is the
 * LCD controller's business (nano7_lcd.c). NANO7_DISP_TRACE=1 logs every
 * kick.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include "nano7_disp.h"
#include "hw/core/cpu.h"
#include "qemu/timer.h"
#include "target/arm/cpu.h"
#include "exec/address-spaces.h"
#include "migration/vmstate.h"
#include "sysemu/runstate.h"
#include "nano7_clock.h"

#define DISP_SIZE       0x1000
#define DISP_BLIT_NS    20000       /* per blit, plus 5 ns per pixel */
#define DISP_LOG_MAX    64      /* then every 256th kick */
/* the OS clears a surface of 1947 x 38 for the radio's dial */
#define DISP_MAX_W      4096
#define DISP_MAX_H      4096
#define DISP_PREMUL     (1u << 17)      /* +0x04: source premultiplied */

#define LATE_ROWS       432

/* fills of whole rows that are only noted so far: disp_late_note */
typedef struct {
    uint32_t dst, stride;       /* the picture: registers 0x34, 0x3c */
    unsigned n;                 /* rows that wait */
    bool row[LATE_ROWS];
    uint32_t colour[LATE_ROWS];
} DispLate;

typedef struct Nano7DispState {
    MemoryRegion mr;
    uint32_t regs[DISP_SIZE / 4];
    uint32_t status, irq_status;
    QEMUTimer *timer;
    uint64_t last_px;
    bool bit17;                 /* model +0x04 bit 17 (NANO7_DISP_BIT17=0: no) */
    qemu_irq irq;
    uint64_t kicks, frames;
    uint64_t blits, blit_px;
    bool trace;                 /* NANO7_DISP_TRACE: log every kick/dump */
    uint32_t warned_fmts;       /* bit n: format n already reported */
    uint32_t layout_seen[256];  /* layouts (layer regs minus FB addresses) */
    unsigned layout_logs;
    unsigned log_lines;
    DispLate late;
    bool may_wait;              /* in the queue: fills can be put off */
} Nano7DispState;

static Nano7DispState *disp_singleton;

static uint32_t disp_guest_pc(void)
{
    return current_cpu ? ARM_CPU(current_cpu)->env.regs[15] : 0;
}

static void disp_summary(void)
{
    if (disp_singleton) {
        fprintf(stderr, "[nano7-disp] summary: %" PRIu64 " kicks, %" PRIu64
                " frames done, %" PRIu64 " blits (%" PRIu64 " px)\n",
                disp_singleton->kicks, disp_singleton->frames,
                disp_singleton->blits, disp_singleton->blit_px);
    }
}

static void disp_update(Nano7DispState *s)
{
    qemu_set_irq(s->irq, (s->irq_status & s->regs[0x08 / 4] & 1) != 0);
}

static bool disp_src_fmt_ok(uint32_t fmt)
{
    return fmt == 6 || fmt == 4 || fmt == 15;
}

/* Blend factors (0..255) come from the +0x280 words: selector 0 = the
 * word's own constant for this channel (bytes 0-2 colour, byte 0 alpha),
 * else op 0 one, 1 source alpha, 7 constant alpha (low byte of w1 / w3);
 * bit 28 inverts.  Checked against every preset the driver uses (Session
 * 18).  premul: mode bit 17 (see the header): the source colour is
 * already multiplied by its alpha, so a "source alpha" colour factor is
 * one.  Source format 4 = RGB565 (R in bits 15:11). */
/* One blend factor decoded once per blit (see disp_factor): the value is
 * either a constant or the source alpha, optionally inverted. */
typedef struct {
    uint8_t use_sa, val, inv;
} DispFac;

static DispFac disp_fac_decode(uint32_t w, bool sa_is_one, unsigned konst,
                               unsigned chan_const)
{
    DispFac f = { 0, 255, (w >> 28) & 1 };

    if (!((w >> 29) & 3)) {
        f.val = chan_const;
    } else {
        switch ((w >> 24) & 0xf) {
        case 0:  f.val = 255; break;
        case 1:  if (sa_is_one) { f.val = 255; } else { f.use_sa = 1; } break;
        case 7:  f.val = konst; break;
        default: f.val = 255; break;
        }
    }
    return f;
}

static inline unsigned disp_fac(DispFac f, unsigned sa)
{
    unsigned v = f.use_sa ? sa : f.val;

    return f.inv ? 255 - v : v;
}

/* Is [a, a + len) plain guest RAM (so address_space_map gives a direct
 * pointer, not a bounce buffer)? */
static bool disp_is_ram(uint32_t a, uint32_t len)
{
    MemoryRegion *mr;
    hwaddr xlat, l = len;

    RCU_READ_LOCK_GUARD();
    mr = address_space_translate(&address_space_memory, a, &xlat, &l, true,
                                 MEMTXATTRS_UNSPECIFIED);
    return memory_region_is_ram(mr) && !memory_region_is_rom(mr) && l >= len;
}

/* the OS's own data at a, to look at or change in place, or NULL */
static void *disp_ram(uint32_t a, uint32_t len)
{
    static uint8_t *ram;

    a = (a & 0x7fffffff) - 0x08000000;
    if (!ram) {
        hwaddr xlat, l = 0x04000000;
        MemoryRegion *mr;

        RCU_READ_LOCK_GUARD();
        mr = address_space_translate(&address_space_memory, 0x08000000, &xlat,
                                     &l, true, MEMTXATTRS_UNSPECIFIED);
        if (!memory_region_is_ram(mr) || l < 0x04000000) {
            return NULL;
        }
        ram = (uint8_t *)memory_region_get_ram_ptr(mr) + xlat;
    }
    return a < 0x04000000 && len <= 0x04000000 - a && !(a & 3) ? ram + a : NULL;
}

/* map [a, a + len) of guest RAM for the whole blit, or NULL */
static uint8_t *disp_map(uint32_t a, uint32_t len, bool wr)
{
    static int nomap = -1;   /* NANO7_DISP_NOMAP=1: per-row bus access (A/B) */
    hwaddr l = len;
    void *p;

    if (nomap < 0) {
        const char *e = getenv("NANO7_DISP_NOMAP");

        nomap = e && atoi(e);
    }
    if (nomap || (uint64_t)a + len > 0x80000000u || !disp_is_ram(a, len)) {
        return NULL;
    }
    p = address_space_map(&address_space_memory, a, &l, wr,
                          MEMTXATTRS_UNSPECIFIED);
    if (p && l < len) {
        address_space_unmap(&address_space_memory, p, l, wr, 0);
        p = NULL;
    }
    return p;
}

#if defined(__ARM_NEON__) || defined(__ARM_NEON)
#include <arm_neon.h>

/* A blend factor for eight pixels: ((sa & use) | val) ^ inv */
typedef struct {
    uint8x8_t use, val, inv;
} DispFacV;

static inline DispFacV disp_facv(DispFac f)
{
    DispFacV v = { vdup_n_u8(f.use_sa ? 255 : 0),
                   vdup_n_u8(f.use_sa ? 0 : f.val),
                   vdup_n_u8(f.inv ? 255 : 0) };

    return v;
}

static inline uint8x8_t disp_facv_get(const DispFacV *f, uint8x8_t sa)
{
    return veor_u8(vorr_u8(vand_u8(sa, f->use), f->val), f->inv);
}

/* (n + 127) / 255 == (t + (t >> 8)) >> 8 with t = n + 128, for n <= 255*255.
 * vraddhn adds the 128 and takes the high half. */
static inline uint8x8_t disp_div255(uint16x8_t n)
{
    return vraddhn_u16(n, vrshrq_n_u16(n, 8));
}

/* The same for the sum of two products. Saturating the additions also
 * clamps malformed premultiplied pixels whose sum exceeds 255*255, just as
 * the scalar MIN does. */
static inline uint8x8_t disp_mix8(uint8x8_t src, uint8x8_t dst,
                                  uint8x8_t fs, uint8x8_t fd)
{
    uint16x8_t n = vqaddq_u16(vmull_u8(src, fs), vmull_u8(dst, fd));
    uint16x8_t t = vqaddq_u16(n, vdupq_n_u16(128));

    return vshrn_n_u16(vqaddq_u16(t, vshrq_n_u16(t, 8)), 8);
}

enum { ROW_GENERIC, ROW_OVER, ROW_OVER_SA, ROW_OVER_PREMUL, ROW_CONST };

typedef struct {
    int kind;
    bool zero_keeps;    /* a source word of 0 leaves the destination */
    bool clear_keeps;   /* so does any source with alpha 0 */
    bool opaque_copies; /* alpha 255 copies the source */
    bool sat;           /* ROW_CONST: a sum can exceed 255 * 255 */
    DispFacV fs[4], fd[4];
    uint8x8_t cs, cd;   /* ROW_CONST: factor per byte lane */
} DispRow;

/* load through a core register: the compiler must not turn the tests below
 * into NEON (moving a result back stalls the Cortex-A8 for ~20 cycles) */
#define DISP_LD(p) ({ uint32_t v_ = (p); __asm__("" : "+r" (v_)); v_; })

/* these three: 8 pixels s over the 8 at on (d itself, or a colour), into d */
static inline void disp_over_premul8(uint8_t *d, const uint8_t *s,
                                     const uint8_t *on)
{
    uint8x8x4_t a = vld4_u8(s), b = vld4_u8(on);
    uint8x8_t f = vmvn_u8(a.val[3]);

    /* (S * 255 + D * f + 127) / 255 == S + (D * f + 127) / 255 */
    b.val[0] = vqadd_u8(a.val[0], disp_div255(vmull_u8(b.val[0], f)));
    b.val[1] = vqadd_u8(a.val[1], disp_div255(vmull_u8(b.val[1], f)));
    b.val[2] = vqadd_u8(a.val[2], disp_div255(vmull_u8(b.val[2], f)));
    b.val[3] = vqadd_u8(a.val[3], disp_div255(vmull_u8(b.val[3], f)));
    vst4_u8(d, b);
}

/* sq: the source's alpha is multiplied by itself, like its colours */
static inline void disp_over8(uint8_t *d, const uint8_t *s, const uint8_t *on,
                              bool sq)
{
    uint8x8x4_t a = vld4_u8(s), b = vld4_u8(on);
    uint8x8_t sa = a.val[3], f = vmvn_u8(sa);

    b.val[0] = disp_div255(vmlal_u8(vmull_u8(b.val[0], f), a.val[0], sa));
    b.val[1] = disp_div255(vmlal_u8(vmull_u8(b.val[1], f), a.val[1], sa));
    b.val[2] = disp_div255(vmlal_u8(vmull_u8(b.val[2], f), a.val[2], sa));
    b.val[3] = sq ? disp_div255(vmlal_u8(vmull_u8(b.val[3], f), sa, sa)) :
               vqadd_u8(sa, disp_div255(vmull_u8(b.val[3], f)));
    vst4_u8(d, b);
}

/* not inline: its registers would be spilled around every other row */
static void __attribute__((noinline))
disp_generic8(uint8_t *d, const uint8_t *s, const uint8_t *on, const DispRow *r)
{
    uint8x8x4_t a = vld4_u8(s), b = vld4_u8(on);
    uint8x8_t sa = a.val[3];

    for (unsigned c = 0; c < 4; c++) {
        b.val[c] = disp_mix8(a.val[c], b.val[c], disp_facv_get(&r->fs[c], sa),
                             disp_facv_get(&r->fd[c], sa));
    }
    vst4_u8(d, b);
}

/* One blend by constants, 8 pixels; sat: a sum can exceed 255 * 255 */
static inline uint8x16_t disp_const4(uint8x16_t a, uint8x16_t b, uint8x8_t cs,
                                     uint8x8_t cd, bool sat)
{
    if (sat) {
        return vcombine_u8(disp_mix8(vget_low_u8(a), vget_low_u8(b), cs, cd),
                           disp_mix8(vget_high_u8(a), vget_high_u8(b), cs, cd));
    }
    return vcombine_u8(disp_div255(vmlal_u8(vmull_u8(vget_low_u8(a), cs),
                                            vget_low_u8(b), cd)),
                       disp_div255(vmlal_u8(vmull_u8(vget_high_u8(a), cs),
                                            vget_high_u8(b), cd)));
}

static inline void disp_row_const(uint8_t *d, const uint8_t *s, uint32_t n,
                                  uint8x8_t cs, uint8x8_t cd, bool sat)
{
    for (; n; n -= 8, s += 32, d += 32) {
        uint8x16_t a = vld1q_u8(s), b = vld1q_u8(d);
        uint8x16_t c = vld1q_u8(s + 16), e = vld1q_u8(d + 16);

        __builtin_prefetch(s + 256);
        __builtin_prefetch(d + 256);
        vst1q_u8(d, disp_const4(a, b, cs, cd, sat));
        vst1q_u8(d + 16, disp_const4(c, e, cs, cd, sat));
    }
}

/*
 * Most of what the compositor blends is clear or opaque for long stretches,
 * and then the memory is what takes the time. Whole cache lines (16 pixels,
 * d on a line) go through these two: how many lines from s on are clear
 * (each word below lim), and how many are opaque, which they copy. A line
 * that is written whole is not read from memory first, unless a prefetch
 * asked for it: so the destination has none here (0.36 ms against 0.75 ms
 * for a screen on the touch 4).
 */
#ifdef __arm__
#define DISP_LDM8   "ldmia  %[s]!, {r3, r4, r5, r6, r8, r9, r10, r11}\n\t"
#define DISP_FOLD8(op)                                                      \
    op " r3, r3, r4\n\t" op " r5, r5, r6\n\t" op " r8, r8, r9\n\t"          \
    op " r10, r10, r11\n\t" op " r3, r3, r5\n\t" op " r8, r8, r10\n\t"
#define DISP_CLOBBER "r3", "r4", "r5", "r6", "r8", "r9", "r10", "r11", "cc"

static uint32_t disp_clear_lines(const uint32_t *s, uint32_t lines,
                                 uint32_t lim)
{
    uint32_t left = lines, t;

    __asm__("1:\n\t"
            "pld    [%[s], #320]\n\t"
            DISP_LDM8 DISP_FOLD8("orr")
            "orr    %[t], r3, r8\n\t"
            DISP_LDM8 DISP_FOLD8("orr")
            "orr    %[t], %[t], r3\n\t"
            "orr    %[t], %[t], r8\n\t"
            "cmp    %[t], %[lim]\n\t"
            "bhs    2f\n\t"
            "subs   %[n], %[n], #1\n\t"
            "bne    1b\n"
            "2:"
            : [s] "+r" (s), [n] "+r" (left), [t] "=&r" (t)
            : [lim] "r" (lim)
            : DISP_CLOBBER, "memory");
    return left;
}

static uint32_t disp_opaque_lines(uint32_t *d, const uint32_t *s,
                                  uint32_t lines)
{
    uint32_t left = lines, t;

    __asm__("1:\n\t"
            "pld    [%[s], #320]\n\t"
            DISP_LDM8 DISP_FOLD8("and")
            "and    %[t], r3, r8\n\t"
            DISP_LDM8 DISP_FOLD8("and")
            "and    %[t], %[t], r3\n\t"
            "and    %[t], %[t], r8\n\t"
            "cmp    %[t], #0xff000000\n\t"
            "blo    2f\n\t"
            "sub    r3, %[s], #64\n\t"
            "vld1.32 {d16-d19}, [r3]!\n\t"
            "vld1.32 {d20-d23}, [r3]\n\t"
            "subs   %[n], %[n], #1\n\t"
            "vst1.32 {d16-d19}, [%[d], :256]!\n\t"
            "vst1.32 {d20-d23}, [%[d], :256]!\n\t"
            "bne    1b\n"
            "2:"
            : [d] "+r" (d), [s] "+r" (s), [n] "+r" (left), [t] "=&r" (t)
            :
            : DISP_CLOBBER, "q8", "q9", "q10", "q11", "memory");
    return left;
}
#elif defined(__aarch64__) && defined(__ARM_NEON)
static uint32_t disp_clear_lines(const uint32_t *s, uint32_t lines,
                                 uint32_t lim)
{
    for (; lines; lines--, s += 16) {
        uint32x4_t v0 = vld1q_u32(s);
        uint32x4_t v1 = vld1q_u32(s + 4);
        uint32x4_t v2 = vld1q_u32(s + 8);
        uint32x4_t v3 = vld1q_u32(s + 12);
        uint32x4_t o = vorrq_u32(vorrq_u32(v0, v1), vorrq_u32(v2, v3));
        uint64x2_t o64 = vreinterpretq_u64_u32(o);
        uint64_t x = vgetq_lane_u64(o64, 0) | vgetq_lane_u64(o64, 1);
        uint32_t w = (uint32_t)(x | (x >> 32));

        if (w >= lim) {
            break;
        }
    }
    return lines;
}

static uint32_t disp_opaque_lines(uint32_t *d, const uint32_t *s,
                                  uint32_t lines)
{
    for (; lines; lines--, s += 16, d += 16) {
        uint32x4_t v0 = vld1q_u32(s);
        uint32x4_t v1 = vld1q_u32(s + 4);
        uint32x4_t v2 = vld1q_u32(s + 8);
        uint32x4_t v3 = vld1q_u32(s + 12);
        uint32x4_t a = vandq_u32(vandq_u32(v0, v1), vandq_u32(v2, v3));

        if (vminvq_u32(a) < 0xff000000u) {
            break;
        }
        vst1q_u32(d, v0);
        vst1q_u32(d + 4, v1);
        vst1q_u32(d + 8, v2);
        vst1q_u32(d + 12, v3);
    }
    return lines;
}
#else
static uint32_t disp_clear_lines(const uint32_t *s, uint32_t lines,
                                 uint32_t lim)
{
    for (; lines; lines--, s += 16) {
        uint32_t w = 0;

        for (unsigned i = 0; i < 16; i++) {
            w |= s[i];
        }
        if (w >= lim) {
            break;
        }
    }
    return lines;
}

static uint32_t disp_opaque_lines(uint32_t *d, const uint32_t *s,
                                  uint32_t lines)
{
    for (; lines; lines--, s += 16, d += 16) {
        uint32_t w = ~0u;

        for (unsigned i = 0; i < 16; i++) {
            w &= s[i];
        }
        if (w >> 24 != 255) {
            break;
        }
        memcpy(d, s, 64);
    }
    return lines;
}
#endif

static void disp_row_fill(uint32_t *d, uint32_t v, uint32_t n)
{
    uint32x4_t q = vdupq_n_u32(v);

    for (; n && ((uintptr_t)d & 63); n--) {
        *d++ = v;
    }
    for (; n >= 16; n -= 16, d += 16) {
        vst1q_u32(d, q);
        vst1q_u32(d + 4, q);
        vst1q_u32(d + 8, q);
        vst1q_u32(d + 12, q);
    }
    while (n--) {
        *d++ = v;
    }
}

/* Blend n (a multiple of 8) pixels in place; s and d are the same row or do
 * not overlap. bg: 8 pixels of the colour that d is to have before, but does
 * not have yet (not for ROW_CONST); all of d is written then. */
static void disp_row_blend(uint32_t *d, const uint32_t *s, uint32_t n,
                           const DispRow *r, const uint32_t *bg)
{
    if (r->kind == ROW_CONST) {
        if (r->sat) {
            disp_row_const((uint8_t *)d, (const uint8_t *)s, n, r->cs, r->cd,
                           true);
        } else {
            disp_row_const((uint8_t *)d, (const uint8_t *)s, n, r->cs, r->cd,
                           false);
        }
        return;
    }
    while (n) {
        uint32_t w = DISP_LD(s[0]), k = w >> 24;
        bool clear = k == 0 && r->zero_keeps;
        bool opaque = k == 255 && r->opaque_copies;

        if ((clear || opaque) && n >= 16 && !((uintptr_t)d & 63)) {
            uint32_t m = n / 16;

            m -= clear ? disp_clear_lines(s, m, r->clear_keeps ? 1u << 24 : 1) :
                 disp_opaque_lines(d, s, m);
            if (m) {
                if (clear && bg) {
                    disp_row_fill(d, *bg, m * 16);
                }
                n -= m * 16;
                s += m * 16;
                d += m * 16;
                continue;
            }
        }
        __builtin_prefetch(s + 64);
        if (clear) {
            w |= DISP_LD(s[1]);
            w |= DISP_LD(s[2]);
            w |= DISP_LD(s[3]);
            w |= DISP_LD(s[4]);
            w |= DISP_LD(s[5]);
            w |= DISP_LD(s[6]);
            w |= DISP_LD(s[7]);
            clear = !(r->clear_keeps ? w >> 24 : w);
        } else if (opaque) {
            w &= DISP_LD(s[1]);
            w &= DISP_LD(s[2]);
            w &= DISP_LD(s[3]);
            w &= DISP_LD(s[4]);
            w &= DISP_LD(s[5]);
            w &= DISP_LD(s[6]);
            w &= DISP_LD(s[7]);
            opaque = w >> 24 == 255;
        }
        if (opaque) {
            vst1q_u32(d, vld1q_u32(s));
            vst1q_u32(d + 4, vld1q_u32(s + 4));
        } else if (!clear) {
            const uint8_t *on = (const uint8_t *)(bg ? bg : d);

            if (!bg) {
                __builtin_prefetch(d + 48);
            }
            if (r->kind == ROW_OVER_PREMUL) {
                disp_over_premul8((uint8_t *)d, (const uint8_t *)s, on);
            } else if (r->kind == ROW_OVER) {
                disp_over8((uint8_t *)d, (const uint8_t *)s, on, false);
            } else if (r->kind == ROW_OVER_SA) {
                disp_over8((uint8_t *)d, (const uint8_t *)s, on, true);
            } else {
                disp_generic8((uint8_t *)d, (const uint8_t *)s, on, r);
            }
        } else if (bg) {
            vst1q_u32(d, vld1q_u32(bg));
            vst1q_u32(d + 4, vld1q_u32(bg + 4));
        }
        n -= 8;
        s += 8;
        d += 8;
    }
}

/*
 * Nearly every picture of the OS begins with two fills of whole rows, the
 * screen cleared and then white up to the status bar, and all of it is drawn
 * over after that: the memory was written three times and read twice. Such a
 * fill is only noted here. An operation that covers rows that wait does away
 * with them, and a blend over whole rows takes the colour from here and
 * writes them at once (bg of disp_row_blend).
 *
 * The OS cannot see it. For it an operation is over when the event behind it
 * in the queue says so, and disp_late_end comes before that; also before an
 * operation that reads the picture or draws another one, before an access to
 * the registers past the queue, and when the machine stops.
 * NANO7_DISP_LATE=0: each fill at once.
 */
static void disp_late_fill(Nano7DispState *s, unsigned y, unsigned end)
{
    DispLate *l = &s->late;

    for (end = MIN(end, LATE_ROWS); l->n && y < end; ) {
        uint32_t len, v = l->colour[y];
        unsigned e = y;
        uint8_t *p;

        while (e < end && l->row[e] && l->colour[e] == v) {
            l->row[e++] = false;
        }
        if (e == y) {
            y++;
            continue;
        }
        l->n -= e - y;
        len = (e - y) * l->stride * 4;
        p = disp_map((l->dst + y * l->stride * 4) & 0x7fffffff, len, true);
        if (p) {
            disp_row_fill((uint32_t *)p, v, len / 4);
            address_space_unmap(&address_space_memory, p, len, true, len);
        }
        y = e;
    }
}

static void disp_late_end(Nano7DispState *s)
{
    if (s->late.n) {
        disp_late_fill(s, 0, LATE_ROWS);
    }
}

static bool disp_late_note(Nano7DispState *s, uint32_t dst, uint32_t stride,
                           unsigned y, unsigned n, uint32_t v)
{
    DispLate *l = &s->late;

    if (!s->may_wait || y + n > LATE_ROWS || (dst & 3) ||
        !disp_is_ram((dst + y * stride * 4) & 0x7fffffff, n * stride * 4)) {
        return false;
    }
    if (l->dst != dst || l->stride != stride) {
        disp_late_end(s);
        l->dst = dst;
        l->stride = stride;
    }
    for (; n; n--, y++) {
        l->n += !l->row[y];
        l->row[y] = true;
        l->colour[y] = v;
    }
    return true;
}

/* rows y .. y + n are written now; true: all of them waited for one colour */
static bool disp_late_drop(Nano7DispState *s, unsigned y, unsigned n,
                           uint32_t *v, bool only_if)
{
    DispLate *l = &s->late;
    bool one = true;

    for (unsigned i = y; i < y + n; i++) {
        one = one && l->row[i] && l->colour[i] == l->colour[y];
    }
    if (only_if && !one) {
        return false;
    }
    *v = l->colour[y];
    for (; n; n--, y++) {
        l->n -= l->row[y];
        l->row[y] = false;
    }
    return one;
}

static void disp_row_setup(DispRow *r, const DispFac *fs, const DispFac *fd,
                           const uint8_t ftab[256][8], const uint8_t *fcls)
{
    bool cst = true, over = true, one = true;
    uint8_t cs[8], cd[8];
    unsigned c;

    r->sat = false;
    r->zero_keeps = true;
    for (c = 0; c < 4; c++) {
        r->fs[c] = disp_facv(fs[c]);
        r->fd[c] = disp_facv(fd[c]);
        cst = cst && !fs[c].use_sa && !fd[c].use_sa;
        cs[c] = cs[c + 4] = ftab[0][c];
        cd[c] = cd[c + 4] = ftab[0][4 + c];
        r->sat |= cs[c] + cd[c] > 255;
        r->zero_keeps = r->zero_keeps && ftab[0][4 + c] == 255;
        /* the destination's factor is 1 - source alpha on every channel */
        over = over && fd[c].use_sa && fd[c].inv;
        one = one && !fs[c].use_sa && ftab[0][c] == 255;
    }
    r->clear_keeps = fcls[0] == 2;
    r->opaque_copies = fcls[255] == 1;
    r->cs = vld1_u8(cs);
    r->cd = vld1_u8(cd);
    if (cst) {
        r->kind = ROW_CONST;
    } else if (over && one) {
        r->kind = ROW_OVER_PREMUL;
    } else if (over && fs[0].use_sa && !fs[0].inv && fs[1].use_sa &&
               !fs[1].inv && fs[2].use_sa && !fs[2].inv && !fs[3].use_sa &&
               ftab[0][3] == 255) {
        r->kind = ROW_OVER;
    } else if (over && fs[0].use_sa && !fs[0].inv && fs[1].use_sa &&
               !fs[1].inv && fs[2].use_sa && !fs[2].inv && fs[3].use_sa &&
               !fs[3].inv) {
        r->kind = ROW_OVER_SA;
    } else {
        r->kind = ROW_GENERIC;
    }
}
#endif

/* the factors per source alpha, every step-th from 0 on; see disp_blit */
static void disp_fac_table(uint8_t ftab[256][8], uint8_t *fcls,
                           const DispFac *fs, const DispFac *fd, unsigned step)
{
    for (unsigned a = 0; a < 256; a += step) {
        bool cs = true, cd = true;

        for (unsigned x = 0; x < 4; x++) {
            ftab[a][x] = disp_fac(fs[x], a);
            ftab[a][4 + x] = disp_fac(fd[x], a);
            cs = cs && ftab[a][x] == 255 && ftab[a][4 + x] == 0;
            cd = cd && ftab[a][x] == 0 && ftab[a][4 + x] == 255;
        }
        fcls[a] = cs ? 1 : cd ? 2 : 0;
    }
}

/*
 * RGB565 destinations and scaled RGB565 sources: the photo viewer keeps
 * each photo as a 480 x 864 RGB565 surface, makes it half as large in a
 * second one and puts that onto the frame. Every pixel passes through BGRA
 * bytes; the NEON rows give the same bytes as the C ones.
 */
typedef struct {
    int16_t h[16][8], v[16][4];         /* per phase, sum 128 */
    /* The taps in 8 bits, each of h for the four bytes of a pixel.  As they
     * add up to 128, pixels less 128 give the result less 128, and then sums
     * of 16 bits are enough.  RetailOS has such taps for each scale. */
    int8_t hb[16][32], vb[16][4];
    bool small;
} DispFir;

/* where an output pixel's eight source pixels and taps are; no taps: one
 * pixel alone */
typedef struct {
    int32_t off;
    const int8_t *t;
} DispCol;

static void disp_fir_taps(const Nano7DispState *s, DispFir *f)
{
    for (unsigned p = 0; p < 9; p++) {
        int sum = 0;

        for (unsigned k = 0; k < 8; k++) {
            f->h[p][k] = sextract32(s->regs[(0x60 + 16 * p) / 4 + k / 2],
                                    k & 1 ? 0 : 16, 9);
            sum += f->h[p][k];
        }
        if (sum != 128) {               /* no taps loaded: the pixel alone */
            memset(f->h[p], 0, sizeof(f->h[p]));
            f->h[p][3] = 128;
        }
        sum = 0;
        for (unsigned k = 0; k < 4; k++) {
            f->v[p][k] = sextract32(s->regs[(0xf0 + 8 * p) / 4 + k / 2],
                                    k & 1 ? 0 : 16, 9);
            sum += f->v[p][k];
        }
        if (sum != 128) {
            memset(f->v[p], 0, sizeof(f->v[p]));
            f->v[p][1] = 128;
        }
    }
    for (unsigned p = 9; p < 16; p++) {
        for (unsigned k = 0; k < 8; k++) {
            f->h[p][k] = f->h[16 - p][7 - k];
        }
        for (unsigned k = 0; k < 4; k++) {
            f->v[p][k] = f->v[16 - p][3 - k];
        }
    }
    f->small = true;
    for (unsigned p = 0; p < 16; p++) {
        int hs = 0, vs = 0;

        for (unsigned k = 0; k < 8; k++) {
            hs += abs(f->h[p][k]);
            memset(f->hb[p] + 4 * k, f->h[p][k], 4);
            f->small = f->small && (f->h[p][k] < 128 ||
                                    (k == 3 && f->h[p][k] == 128));
        }
        for (unsigned k = 0; k < 4; k++) {
            vs += abs(f->v[p][k]);
            f->vb[p][k] = f->v[p][k];
            f->small = f->small && (f->v[p][k] < 128 ||
                                    (k == 1 && f->v[p][k] == 128));
        }
        /* 128 * 255 at most; a 128 is alone */
        f->small = f->small && hs < 256 && vs < 256 &&
            (f->h[p][3] < 128 || hs == 128) &&
            (f->v[p][1] < 128 || vs == 128);
    }
}

/* n pixels of a source in format fmt -> BGRA bytes */
static void disp_row_expand(uint8_t *d, const uint8_t *p, unsigned n,
                            unsigned fmt, uint32_t rgb)
{
    unsigned x = 0;

    if (fmt == 6) {
        memcpy(d, p, n * 4);
        return;
    }
    if (fmt == 15) {
        for (; x < n; x++) {
            stl_le_p(d + x * 4, (uint32_t)p[x] << 24 | (rgb & 0xffffff));
        }
        return;
    }
#if defined(__ARM_NEON__) || defined(__ARM_NEON)
    for (; x + 8 <= n; x += 8) {
        uint16x8_t v = vreinterpretq_u16_u8(vld1q_u8(p + x * 2));
        uint8x8x4_t o;

        o.val[2] = vshrn_n_u16(v, 8);
        o.val[2] = vsri_n_u8(o.val[2], o.val[2], 5);
        o.val[1] = vshrn_n_u16(v, 3);
        o.val[1] = vsri_n_u8(o.val[1], o.val[1], 6);
        o.val[0] = vmovn_u16(vshlq_n_u16(v, 3));
        o.val[0] = vsri_n_u8(o.val[0], o.val[0], 5);
        o.val[3] = vdup_n_u8(255);
        vst4_u8(d + x * 4, o);
    }
#endif
    for (; x < n; x++) {
        uint32_t v = lduw_le_p(p + x * 2);
        uint32_t r = (v >> 11) & 0x1f, g = (v >> 5) & 0x3f, b = v & 0x1f;

        stl_le_p(d + x * 4, 0xff000000u | (r << 3 | r >> 2) << 16 |
                 (g << 2 | g >> 4) << 8 | (b << 3 | b >> 2));
    }
}

/* BGRA bytes -> n RGB565 pixels, the low bits dropped */
static void disp_row_pack(uint8_t *d, const uint8_t *p, unsigned n)
{
    unsigned x = 0;

#if defined(__ARM_NEON__) || defined(__ARM_NEON)
    for (; x + 8 <= n; x += 8) {
        uint8x8x4_t v = vld4_u8(p + x * 4);
        uint16x8_t o = vshll_n_u8(v.val[2], 8);

        o = vsriq_n_u16(o, vshll_n_u8(v.val[1], 8), 5);
        o = vsriq_n_u16(o, vshll_n_u8(v.val[0], 8), 11);
        vst1q_u8(d + x * 2, vreinterpretq_u8_u16(o));
    }
#endif
    for (; x < n; x++) {
        const uint8_t *q = p + x * 4;

        stw_le_p(d + x * 2, (q[2] >> 3) << 11 | (q[1] >> 2) << 5 | q[0] >> 3);
    }
}

/* one source row across: n pixels at 0, step, 2 * step .. (16.16) of a row
 * of BGRA bytes that goes on for three pixels before and four behind */
static void disp_fir_across(uint8_t *d, const uint8_t *p, unsigned n,
                            uint32_t step, uint32_t last, const DispFir *f)
{
    for (unsigned x = 0; x < n; x++) {
        uint32_t pos = x * step;
        const uint8_t *q = p + ((int)MIN(pos >> 16, last) - 3) * 4;
        const int16_t *t = f->h[(pos >> 12) & 15];

#if defined(__ARM_NEON__) || defined(__ARM_NEON)
        int16x8_t a = vreinterpretq_s16_u16(vmovl_u8(vld1_u8(q)));
        int16x8_t b = vreinterpretq_s16_u16(vmovl_u8(vld1_u8(q + 8)));
        int16x8_t c = vreinterpretq_s16_u16(vmovl_u8(vld1_u8(q + 16)));
        int16x8_t e = vreinterpretq_s16_u16(vmovl_u8(vld1_u8(q + 24)));
        int16x4_t t0 = vld1_s16(t), t1 = vld1_s16(t + 4);
        int32x4_t m = vmull_lane_s16(vget_low_s16(a), t0, 0);
        uint16x4_t o;

        m = vmlal_lane_s16(m, vget_high_s16(a), t0, 1);
        m = vmlal_lane_s16(m, vget_low_s16(b), t0, 2);
        m = vmlal_lane_s16(m, vget_high_s16(b), t0, 3);
        m = vmlal_lane_s16(m, vget_low_s16(c), t1, 0);
        m = vmlal_lane_s16(m, vget_high_s16(c), t1, 1);
        m = vmlal_lane_s16(m, vget_low_s16(e), t1, 2);
        m = vmlal_lane_s16(m, vget_high_s16(e), t1, 3);
        o = vqrshrun_n_s32(m, 7);
        vst1_lane_u32((uint32_t *)(d + x * 4),
                      vreinterpret_u32_u8(vqmovn_u16(vcombine_u16(o, o))), 0);
#else
        for (unsigned c = 0; c < 4; c++) {
            int m = 64;

            for (unsigned k = 0; k < 8; k++) {
                m += q[k * 4 + c] * t[k];
            }
            d[x * 4 + c] = MIN(MAX(m >> 7, 0), 255);
        }
#endif
    }
}

#if defined(__ARM_NEON__) || defined(__ARM_NEON)
/* BGRA bytes less 128, or back; whole 16 bytes */
static void disp_row_flip(uint8_t *d, unsigned n)
{
    uint8x16_t f = vdupq_n_u8(0x80);

    for (unsigned i = 0; i < n * 4; i += 16) {
        vst1q_u8(d + i, veorq_u8(vld1q_u8(d + i), f));
    }
}

/* where each pixel comes from; one more, so that they come in pairs */
static void disp_fir_cols(DispCol *at, unsigned n, uint32_t step,
                          uint32_t last, const DispFir *f)
{
    for (unsigned x = 0; x <= n; x++) {
        uint32_t pos = MIN(x, n - 1) * step, p = (pos >> 12) & 15;

        at[x].off = ((int)MIN(pos >> 16, last) - 3) * 4;
        at[x].t = f->hb[p];
    }
}

/* disp_fir_across() for f->small, of bytes less 128 */
static void disp_fir_across_small(uint8_t *d, const uint8_t *p, unsigned n,
                                  const DispCol *at, const DispFir *f)
{
    for (unsigned x = 0; x < n; x += 2) {
        int8x8x4_t a = vld1_s8_x4((const int8_t *)p + at[x].off);
        int8x8x4_t s = vld1_s8_x4(at[x].t);
        int8x8x4_t b = vld1_s8_x4((const int8_t *)p + at[x + 1].off);
        int8x8x4_t t = vld1_s8_x4(at[x + 1].t);
        int16x8_t k = vmull_s8(a.val[0], s.val[0]);
        int16x8_t m = vmull_s8(b.val[0], t.val[0]);

        k = vmlal_s8(k, a.val[1], s.val[1]);
        m = vmlal_s8(m, b.val[1], t.val[1]);
        k = vmlal_s8(k, a.val[2], s.val[2]);
        m = vmlal_s8(m, b.val[2], t.val[2]);
        k = vmlal_s8(k, a.val[3], s.val[3]);
        m = vmlal_s8(m, b.val[3], t.val[3]);
        k = vcombine_s16(vadd_s16(vget_low_s16(k), vget_high_s16(k)),
                         vadd_s16(vget_low_s16(m), vget_high_s16(m)));
        vst1_s8((int8_t *)d + x * 4, vqrshrn_n_s16(k, 7));
    }
    if (f->h[0][3] == 128) {            /* does not fit in 8 bits */
        for (unsigned x = 0; x < n; x++) {
            if (at[x].t == f->hb[0]) {
                memcpy(d + x * 4, p + at[x].off + 3 * 4, 4);
            }
        }
    }
}

/* disp_fir_down() for f->small, out of bytes less 128 */
static void disp_fir_down_small(uint8_t *d, uint8_t *const r[4], unsigned n,
                                const int8_t *t)
{
    int8x8_t t0 = vdup_n_s8(t[0]), t1 = vdup_n_s8(t[1]);
    int8x8_t t2 = vdup_n_s8(t[2]), t3 = vdup_n_s8(t[3]);
    uint8x16_t f = vdupq_n_u8(0x80);

    for (unsigned i = 0; i < n * 4; i += 16) {
        int8x16_t a = vld1q_s8((const int8_t *)r[0] + i);
        int8x16_t b = vld1q_s8((const int8_t *)r[1] + i);
        int8x16_t c = vld1q_s8((const int8_t *)r[2] + i);
        int8x16_t e = vld1q_s8((const int8_t *)r[3] + i);
        int16x8_t l = vmull_s8(vget_low_s8(a), t0);
        int16x8_t h = vmull_s8(vget_high_s8(a), t0);

        l = vmlal_s8(l, vget_low_s8(b), t1);
        h = vmlal_s8(h, vget_high_s8(b), t1);
        l = vmlal_s8(l, vget_low_s8(c), t2);
        h = vmlal_s8(h, vget_high_s8(c), t2);
        l = vmlal_s8(l, vget_low_s8(e), t3);
        h = vmlal_s8(h, vget_high_s8(e), t3);
        vst1q_u8(d + i, veorq_u8(f, vreinterpretq_u8_s8(
            vcombine_s8(vqrshrn_n_s16(l, 7), vqrshrn_n_s16(h, 7)))));
    }
}

/*
 * A photo is shown exactly half as large.  Then all columns have the same
 * taps, and three planes of one colour each take a third of the time.
 */
#define HALF_PAD    32                  /* read and written behind a plane */

/* a row of sw pixels -> n of each colour, less 128, `plane` bytes apart */
static void disp_half_across(uint8_t *d, const uint8_t *p, unsigned sw,
                             unsigned n, unsigned plane, const int16_t *t,
                             uint8_t *tmp)
{
    uint16_t *w = (uint16_t *)tmp;
    uint8_t *e = tmp + (2 * n + HALF_PAD) * 2, *o = e + 3 * plane;
    int8x8_t t0 = vdup_n_s8(t[0]), t1 = vdup_n_s8(t[1]);
    int8x8_t t2 = vdup_n_s8(t[2]), t3 = vdup_n_s8(t[3]);
    int8x8_t t4 = vdup_n_s8(t[4]), t5 = vdup_n_s8(t[5]);
    int8x8_t t6 = vdup_n_s8(t[6]), t7 = vdup_n_s8(t[7]);
    uint8x8_t f = vdup_n_u8(0x80);

    sw = MIN(sw, 2 * n + 4);
    memcpy(w + 4, p, sw * 2);
    for (unsigned k = 0; k < 4; k++) {
        w[k] = w[4];
        w[sw + 4 + k] = w[sw + 3];
    }
    /* the even and the odd ones, from two pairs before the first */
    for (unsigned x = 0; x < n + 4; x += 8) {
        uint16x8x2_t v = vld2q_u16(w + 2 * x);

        for (unsigned k = 0; k < 2; k++) {
            uint8_t *q = (k ? o : e) + x;
            uint8x8_t r = vshrn_n_u16(v.val[k], 8);
            uint8x8_t g = vshrn_n_u16(v.val[k], 3);
            uint8x8_t b = vmovn_u16(vshlq_n_u16(v.val[k], 3));

            vst1_u8(q, veor_u8(vsri_n_u8(b, b, 5), f));
            vst1_u8(q + plane, veor_u8(vsri_n_u8(g, g, 6), f));
            vst1_u8(q + 2 * plane, veor_u8(vsri_n_u8(r, r, 5), f));
        }
    }
    for (unsigned c = 0; c < 3; c++, d += plane, e += plane, o += plane) {
        for (unsigned x = 0; x < n; x += 16) {
            const int8_t *u = (int8_t *)e + x, *v = (int8_t *)o + x;
            int8x16_t a = vld1q_s8(v), b = vld1q_s8(u + 1);
            int8x16_t g = vld1q_s8(v + 1), h = vld1q_s8(u + 2);
            int16x8_t k = vmull_s8(vget_low_s8(a), t0);
            int16x8_t l = vmull_s8(vget_high_s8(a), t0);
            int16x8_t m = vmull_s8(vget_low_s8(b), t1);
            int16x8_t q = vmull_s8(vget_high_s8(b), t1);

            a = vld1q_s8(v + 2);
            b = vld1q_s8(u + 3);
            k = vmlal_s8(k, vget_low_s8(g), t2);
            l = vmlal_s8(l, vget_high_s8(g), t2);
            m = vmlal_s8(m, vget_low_s8(h), t3);
            q = vmlal_s8(q, vget_high_s8(h), t3);
            g = vld1q_s8(v + 3);
            h = vld1q_s8(u + 4);
            k = vmlal_s8(k, vget_low_s8(a), t4);
            l = vmlal_s8(l, vget_high_s8(a), t4);
            m = vmlal_s8(m, vget_low_s8(b), t5);
            q = vmlal_s8(q, vget_high_s8(b), t5);
            k = vmlal_s8(k, vget_low_s8(g), t6);
            l = vmlal_s8(l, vget_high_s8(g), t6);
            m = vmlal_s8(m, vget_low_s8(h), t7);
            q = vmlal_s8(q, vget_high_s8(h), t7);
            vst1q_s8((int8_t *)d + x,
                     vcombine_s8(vqrshrn_n_s16(vaddq_s16(k, m), 7),
                                 vqrshrn_n_s16(vaddq_s16(l, q), 7)));
        }
    }
}

/* three planes of bytes -> n RGB565 pixels */
static void disp_half_pack(uint8_t *d, const uint8_t *p, unsigned n,
                           unsigned plane)
{
    unsigned x = 0;

    for (; x + 8 <= n; x += 8) {
        uint16x8_t v = vshll_n_u8(vld1_u8(p + 2 * plane + x), 8);

        v = vsriq_n_u16(v, vshll_n_u8(vld1_u8(p + plane + x), 8), 5);
        v = vsriq_n_u16(v, vshll_n_u8(vld1_u8(p + x), 8), 11);
        vst1q_u8(d + x * 2, vreinterpretq_u8_u16(v));
    }
    for (; x < n; x++) {
        stw_le_p(d + x * 2, (p[2 * plane + x] >> 3) << 11 |
                 (p[plane + x] >> 2) << 5 | p[x] >> 3);
    }
}

/* dw x dh pixels out of 2 * dw x 2 * dh or a little more */
static void disp_half(uint8_t *d, uint32_t dline, const uint8_t *p,
                      uint32_t sline, unsigned dw, unsigned dh, unsigned sw,
                      unsigned sh, const DispFir *f)
{
    unsigned plane = ROUND_UP(dw, 16) + HALF_PAD;
    g_autofree uint8_t *buf = g_malloc(plane * 3 * 5 + plane * 6 +
                                       (2 * dw + HALF_PAD) * 2);
    uint8_t *out = buf + 12 * plane, *tmp = out + 3 * plane;
    int have[4] = { -1, -1, -1, -1 };

    for (unsigned y = 0; y < dh; y++) {
        const int16_t *t = f->v[0];
        uint8_t *r[4];

        for (int k = 0; k < 4; k++) {
            int sy = MIN(MAX((int)(2 * y) + k - 1, 0), (int)sh - 1);

            r[k] = buf + (sy & 3) * 3 * plane;
            if (t[k] && have[sy & 3] != sy) {
                have[sy & 3] = sy;
                disp_half_across(r[k], p + sy * sline, sw, dw, plane,
                                 f->h[0], tmp);
            }
        }
        disp_fir_down_small(out, r, plane * 3 / 4, f->vb[0]);
        disp_half_pack(d + y * dline, out, dw, plane);
    }
}
#endif

/* four rows of n BGRA pixels -> one */
static void disp_fir_down(uint8_t *d, uint8_t *const r[4], unsigned n,
                          const int16_t *t)
{
    unsigned i = 0;

    n *= 4;
#if defined(__ARM_NEON__) || defined(__ARM_NEON)
    int16x4_t tv = vld1_s16(t);

    for (; i + 8 <= n; i += 8) {
        int16x8_t a = vreinterpretq_s16_u16(vmovl_u8(vld1_u8(r[0] + i)));
        int16x8_t b = vreinterpretq_s16_u16(vmovl_u8(vld1_u8(r[1] + i)));
        int16x8_t c = vreinterpretq_s16_u16(vmovl_u8(vld1_u8(r[2] + i)));
        int16x8_t e = vreinterpretq_s16_u16(vmovl_u8(vld1_u8(r[3] + i)));
        int32x4_t l = vmull_lane_s16(vget_low_s16(a), tv, 0);
        int32x4_t h = vmull_lane_s16(vget_high_s16(a), tv, 0);

        l = vmlal_lane_s16(l, vget_low_s16(b), tv, 1);
        h = vmlal_lane_s16(h, vget_high_s16(b), tv, 1);
        l = vmlal_lane_s16(l, vget_low_s16(c), tv, 2);
        h = vmlal_lane_s16(h, vget_high_s16(c), tv, 2);
        l = vmlal_lane_s16(l, vget_low_s16(e), tv, 3);
        h = vmlal_lane_s16(h, vget_high_s16(e), tv, 3);
        vst1_u8(d + i, vqmovn_u16(vcombine_u16(vqrshrun_n_s32(l, 7),
                                               vqrshrun_n_s32(h, 7))));
    }
#endif
    for (; i < n; i++) {
        int m = 64;

        for (unsigned k = 0; k < 4; k++) {
            m += r[k][i] * t[k];
        }
        d[i] = MIN(MAX(m >> 7, 0), 255);
    }
}

static void disp_late_all(Nano7DispState *s)
{
#if defined(__ARM_NEON__) || defined(__ARM_NEON)
    disp_late_end(s);
#endif
}

static void disp_blit16(Nano7DispState *s, uint32_t ctl, const DispFac *fs,
                        const DispFac *fd)
{
    unsigned mode = (ctl >> 24) & 3;
    uint32_t sfmt = s->regs[0x10 / 4], dfmt = s->regs[0x30 / 4];
    unsigned sbpp = sfmt == 4 ? 2 : sfmt == 15 ? 1 : 4;
    unsigned dbpp = dfmt == 4 ? 2 : 4;
    uint32_t sorg = s->regs[0x20 / 4], ssz = s->regs[0x24 / 4];
    uint32_t dsz = s->regs[0x40 / 4], dpos = s->regs[0x44 / 4];
    uint32_t sw = ssz >> 16, sh = ssz & 0xffff;
    uint32_t dw = dsz >> 16, dh = dsz & 0xffff;
    uint32_t sline = (s->regs[0x1c / 4] & 0xffff) * sbpp;
    uint32_t dline = (s->regs[0x3c / 4] & 0xffff) * dbpp;
    uint32_t xstep = s->regs[0x50 / 4] ?: 0x10000;
    uint32_t ystep = s->regs[0x54 / 4] ?: 0x10000;
    uint32_t w0 = s->regs[0x280 / 4], fill = s->regs[0x290 / 4], slen = 0;
    uint32_t dlen = (dh - 1) * dline + dw * dbpp;
    bool scaled = xstep != 0x10000 || ystep != 0x10000 || sw < dw || sh < dh;
    const uint8_t *smap = NULL;
    uint8_t *dmap;
    g_autofree uint8_t *buf = NULL;
    uint8_t *out, *under, *wide, *line[4];
    int64_t have[4] = { -1, -1, -1, -1 };
    uint8_t ftab[256][8], fcls[256];
    DispCol *at = NULL;
    DispFir fir;

    if (mode != 1) {
        if (!sw || !sh || sw > 2 * DISP_MAX_W || sh > 2 * DISP_MAX_H) {
            return;
        }
        slen = (sh - 1) * sline + sw * sbpp;
        smap = disp_map((s->regs[0x14 / 4] + (sorg & 0xffff) / 4 * sline +
                         (sorg >> 16) / 4 * sbpp) & 0x7fffffff, slen, false);
    }
    dmap = disp_map((s->regs[0x34 / 4] + (dpos & 0xffff) * dline +
                     (dpos >> 16) * dbpp) & 0x7fffffff, dlen, true);
    if (!dmap || (mode != 1 && !smap)) {
        goto out;
    }
    /* columns, then rows with room for what is done four pixels at a time */
    buf = g_malloc((dw + 1) * sizeof(*at) + (dw + 4) * 4 * 6 + (sw + 11) * 4);
    out = buf + (dw + 1) * sizeof(*at);
    under = out + (dw + 4) * 4;
    for (unsigned k = 0; k < 4; k++) {
        line[k] = under + (dw + 4) * 4 * (1 + k);
    }
    wide = line[3] + (dw + 4 + 3) * 4;
    if (mode == 1) {
        for (uint32_t x = 0; x < dw; x++) {
            stl_le_p(out + x * 4, fill);
        }
        if (dbpp == 2) {
            disp_row_pack(under, out, dw);
        }
        for (uint32_t y = 0; y < dh; y++) {
            memcpy(dmap + y * dline, dbpp == 2 ? under : out, dw * dbpp);
        }
        goto done;
    }
    if (mode == 2) {
        disp_fac_table(ftab, fcls, fs, fd, 1);
        if (sfmt == 4 && fcls[255] == 1) {
            mode = 0;                   /* an opaque picture */
        }
    }
    if (scaled) {
        disp_fir_taps(s, &fir);
#if defined(__ARM_NEON__) || defined(__ARM_NEON)
        if (fir.small) {
            if (xstep == 0x20000 && ystep == 0x20000 && sfmt == 4 &&
                dfmt == 4 && mode == 0 && 2 * dw <= sw && 2 * dh <= sh &&
                fir.h[0][3] < 128 && fir.v[0][1] < 128 &&
                (smap >= dmap + dlen || dmap >= smap + slen)) {
                disp_half(dmap, dline, smap, sline, dw, dh, sw, sh, &fir);
                goto done;
            }
            at = (DispCol *)buf;
            disp_fir_cols(at, dw, xstep, sw - 1, &fir);
        }
#endif
    }
    for (uint32_t y = 0; y < dh; y++) {
        uint8_t *d = dmap + y * dline;

        if (!scaled) {
            const uint8_t *p = smap + y * sline;

            if (mode != 2 && sbpp == dbpp) {
                memmove(d, p, dw * dbpp);
                continue;
            }
            disp_row_expand(out, p, dw, sfmt, w0);
        } else {
            uint32_t pos = y * ystep;
            const int16_t *t = fir.v[(pos >> 12) & 15];
            uint8_t *r[4];

            for (int k = 0; k < 4; k++) {
                int64_t sy = MIN(MAX((int64_t)(pos >> 16) + k - 1, 0), sh - 1);

                r[k] = line[sy & 3];
                if (!t[k] || have[sy & 3] == sy) {
                    continue;
                }
                have[sy & 3] = sy;
                disp_row_expand(wide, smap + sy * sline, sw, sfmt, w0);
                for (unsigned e = 1; e <= 4; e++) {
                    memcpy(wide + (sw - 1 + e) * 4, wide + (sw - 1) * 4, 4);
                    if (e < 4) {
                        memcpy(wide - e * 4, wide, 4);
                    }
                }
#if defined(__ARM_NEON__) || defined(__ARM_NEON)
                if (at) {
                    disp_row_flip(wide - 3 * 4, sw + 7);
                    disp_fir_across_small(r[k], wide, dw, at, &fir);
                    continue;
                }
#endif
                disp_fir_across(r[k], wide, dw, xstep, sw - 1, &fir);
            }
#if defined(__ARM_NEON__) || defined(__ARM_NEON)
            if (at && t[1] == 128) {
                memcpy(out, r[1], dw * 4);
                disp_row_flip(out, dw);
            } else if (at) {
                disp_fir_down_small(out, r, dw, fir.vb[(pos >> 12) & 15]);
            } else
#endif
            disp_fir_down(out, r, dw, t);
        }
        if (mode == 2) {
            disp_row_expand(under, d, dw, dfmt, 0);
            for (uint32_t x = 0; x < dw; x++) {
                const uint8_t *f = ftab[out[x * 4 + 3]];

                for (unsigned c = 0; c < 4; c++) {
                    unsigned v = (out[x * 4 + c] * f[c] +
                                  under[x * 4 + c] * f[4 + c] + 127) / 255;

                    out[x * 4 + c] = MIN(v, 255u);
                }
            }
        }
        if (dbpp == 2) {
            disp_row_pack(d, out, dw);
        } else {
            memcpy(d, out, dw * 4);
        }
    }
done:
    s->blits++;
    s->blit_px += (uint64_t)dw * dh;
    s->last_px = (uint64_t)dw * dh;
out:
    if (dmap) {
        address_space_unmap(&address_space_memory, dmap, dlen, true, dlen);
    }
    if (smap) {
        address_space_unmap(&address_space_memory, (void *)smap, slen, false,
                            0);
    }
}

/* Run the blit described by the registers (called at the kick).
 * Same result as the per-pixel version it replaced (difftest.sh), but:
 *  - the source and destination are mapped once per blit when they are
 *    plain RAM (the two bus calls per row cost more than the pixels of a
 *    narrow blit on the touch 4), else each row is one bus access;
 *  - the blend factors depend only on the source alpha: a 256-entry table
 *    per blit for the pixel loop (the NEON rows need only its two ends),
 *    and the alphas whose factors are (1, 0) or (0, 1) on every channel
 *    copy the source or keep the destination without arithmetic
 *    ((s * 255 + 127) / 255 == s exactly). */
static void disp_blit(Nano7DispState *s, uint32_t ctl)
{
    unsigned mode = (ctl >> 24) & 3;
    uint32_t src = s->regs[0x14 / 4], sstride = s->regs[0x1c / 4] & 0xffff;
    uint32_t sorg = s->regs[0x20 / 4], ssz = s->regs[0x24 / 4];
    uint32_t dst = s->regs[0x34 / 4], dstride = s->regs[0x3c / 4] & 0xffff;
    uint32_t dsz = s->regs[0x40 / 4], dpos = s->regs[0x44 / 4];
    uint32_t sx0 = (sorg >> 16) / 4, sy0 = (sorg & 0xffff) / 4;
    uint32_t dw = dsz >> 16, dh = dsz & 0xffff;
    uint32_t dx0 = dpos >> 16, dy0 = dpos & 0xffff;
    uint32_t xstep = s->regs[0x50 / 4], ystep = s->regs[0x54 / 4];
    uint32_t sw = ssz >> 16, sh = ssz & 0xffff;
    uint32_t fill = s->regs[0x290 / 4], x, y, span = 0;
    uint32_t sfmt = s->regs[0x10 / 4], dfmt = s->regs[0x30 / 4];
    unsigned bpp = sfmt == 4 ? 2 : sfmt == 15 ? 1 : 4;
    /* the colour of an alpha-only source is a constant, not premultiplied */
    bool premul = (ctl & DISP_PREMUL) && s->bit17 && sfmt != 15;
    uint32_t w0 = s->regs[0x280 / 4], w1 = s->regs[0x284 / 4];
    uint32_t w2 = s->regs[0x288 / 4], w3 = s->regs[0x28c / 4];
    DispFac fs[4], fd[4];
    uint8_t ftab[256][8], fcls[256];   /* per source alpha: fs[4] fd[4] */
    g_autofree uint32_t *row = NULL;
    g_autofree uint32_t *sxi = NULL;
    g_autofree uint8_t *srow = NULL;
#if defined(__ARM_NEON__) || defined(__ARM_NEON)
    g_autofree uint32_t *gather = NULL;
    bool smap_in_dst = false;
    uint32_t colour[8] __attribute__((aligned(16)));
    const uint32_t *bg = NULL;
#endif
    uint8_t *smap = NULL, *dmap = NULL;
    uint32_t sbase = 0, slen = 0, dbase = 0, dlen = 0;

    static int old_panel = -1;

    if (old_panel < 0) {
        const char *e = getenv("NANO7_NRUN_PANEL_OLD");
        old_panel = e && atoi(e);
    }
    if ((dfmt != 6 && dfmt != 4) || (mode != 1 && !disp_src_fmt_ok(sfmt))) {
        uint32_t bad = dfmt != 6 && dfmt != 4 ? dfmt : sfmt;

        if (bad < 32 && !(s->warned_fmts & (1u << bad))) {
            s->warned_fmts |= 1u << bad;
            fprintf(stderr, "[nano7-disp] blit with format L0 %u / L1 %u not "
                    "modeled (L0 6 / 4 / 15, L1 6 / 4)\n", sfmt, dfmt);
        }
        return;
    }
    if (dw > DISP_MAX_W || dh > DISP_MAX_H) {
        static bool warned;

        if (!warned) {
            warned = true;
            fprintf(stderr, "[nano7-disp] blit of %u x %u left out\n", dw, dh);
        }
        return;
    }
    if (!dst || !dw || !dh) {
        return;
    }
    if (!xstep) {
        xstep = 0x10000;
    }
    if (!ystep) {
        ystep = 0x10000;
    }
    for (x = 0; x < 4; x++) {
        unsigned sh8 = x * 8;

        if (x == 3) {
            fs[x] = disp_fac_decode(w1, false, w1 & 0xff, w1 & 0xff);
            fd[x] = disp_fac_decode(w3, false, w3 & 0xff, w3 & 0xff);
        } else {
            fs[x] = disp_fac_decode(w0, premul, w1 & 0xff, (w0 >> sh8) & 0xff);
            fd[x] = disp_fac_decode(w2, false, w3 & 0xff, (w2 >> sh8) & 0xff);
        }
    }
    if (dfmt == 4 || (sfmt == 4 && mode != 1 &&
                      (xstep != 0x10000 || ystep != 0x10000))) {
        disp_late_all(s);
        disp_blit16(s, ctl, fs, fd);
        return;
    }
#if defined(__ARM_NEON__) || defined(__ARM_NEON)
    bool rows = dw == dstride && !dx0;      /* whole ones */

    if (mode == 1 && rows && disp_late_note(s, dst, dstride, dy0, dh, fill)) {
        s->blits++;
        s->blit_px += (uint64_t)dw * dh;
        s->last_px = (uint64_t)dw * dh;
        return;
    }
#endif
    if (mode == 2) {
        disp_fac_table(ftab, fcls, fs, fd, 255);        /* its two ends */
    }
    bool linear = !old_panel && bpp == 4 && xstep == 0x10000 && sw >= dw;
    bool copy = linear && mode != 1 &&
                (mode != 2 || (fcls[0] == 1 && fcls[255] == 1));
    if (mode != 1) {
        uint32_t symax = MIN((uint32_t)(((uint64_t)(dh - 1) * ystep) >> 16),
                             sh ? sh - 1 : 0);

        span = linear ? dw : MIN((uint32_t)(((uint64_t)(dw - 1) * xstep) >> 16),
                                 sw ? sw - 1 : 0) + 1;
        sbase = (src + (sy0 * sstride + sx0) * bpp) & 0x7fffffff;
        slen = (symax * sstride + span) * bpp;
        smap = disp_map(sbase, slen, false);
    }
    dbase = (dst + (dy0 * dstride + dx0) * 4) & 0x7fffffff;
    dlen = ((dh - 1) * dstride + dw) * 4;
    dmap = disp_map(dbase, dlen, true);
    if (mode != 1 && !smap && dmap) {
        /* both or neither: the per-row path keeps the old access order */
        address_space_unmap(&address_space_memory, dmap, dlen, true, 0);
        dmap = NULL;
    }
    bool copied = copy && smap && dmap;
    bool direct = false, gathers = false, filled = false;
#if defined(__ARM_NEON__) || defined(__ARM_NEON)
    DispRow rb;
    uint32_t last_sy = UINT32_MAX;
    /* an opaque RGB565 picture: the photo viewer's onto the frame */
    bool widen = sfmt == 4 && smap && dmap && mode != 1 && sw >= dw &&
                 (mode != 2 || fcls[255] == 1) &&
                 (smap >= dmap + dlen || dmap >= smap + slen);

    copied = copied || widen;
    /* blend in guest memory: 32-bit source, both sides mapped, aligned */
    direct = !old_panel && mode == 2 && bpp == 4 && smap && dmap &&
             !(((uintptr_t)smap | (uintptr_t)dmap) & 3);
    filled = mode == 1 && dmap && !((uintptr_t)dmap & 3);
    if (direct) {
        disp_row_setup(&rb, fs, fd, ftab, fcls);
        smap_in_dst = smap < dmap + dlen && dmap < smap + slen;
        gathers = !linear || smap_in_dst;
        if (gathers) {
            gather = g_new(uint32_t, dw);
        }
    }
    if (s->late.n) {
        uint32_t at = s->late.dst & 0x7fffffff;
        uint32_t end = at + LATE_ROWS * s->late.stride * 4;

        if (!s->may_wait || dst != s->late.dst || dstride != s->late.stride ||
            (mode != 1 && sbase < end && at < sbase + slen)) {
            disp_late_end(s);
        } else if (!rows || dy0 + dh > LATE_ROWS || !dmap) {
            disp_late_fill(s, dy0, dy0 + dh);
        } else if (copied || filled) {
            disp_late_drop(s, dy0, dh, &colour[0], false);
        } else if (direct && !gathers && ystep == 0x10000 && !(dw & 7) &&
                   rb.kind != ROW_CONST &&
                   disp_late_drop(s, dy0, dh, &colour[0], true)) {
            vst1q_u32(colour, vdupq_n_u32(colour[0]));
            vst1q_u32(colour + 4, vld1q_u32(colour));
            bg = colour;
        } else {
            disp_late_fill(s, dy0, dy0 + dh);
        }
    }
#endif
    /* rows without a gap, as in the compositor's full-width strips: one row.
     * Not for the pixel loop, which reads the source row by row. */
    if (linear && (copied || direct) && ystep == 0x10000 && sh >= dh &&
        dw == dstride && dw == sstride &&
        (smap == dmap || smap >= dmap + dlen || dmap >= smap + slen)) {
        dw *= dh;
        dh = 1;
    } else if (mode == 1 && dmap && dw == dstride) {
        dw *= dh;
        dh = 1;
    }
    if (mode != 1 && !copied && (!direct || gathers)) {
        sxi = g_new(uint32_t, dw);
        for (x = 0; x < dw; x++) {
            sxi[x] = MIN((uint32_t)(((uint64_t)x * xstep) >> 16),
                         sw ? sw - 1 : 0);
        }
    }
    if (!direct && !filled && !copied) {
        row = g_new(uint32_t, dw);
        srow = g_malloc((size_t)span * bpp + 1);
        if (mode == 2) {
            disp_fac_table(ftab, fcls, fs, fd, 1);
        } else if (mode == 1) {
            for (x = 0; x < dw; x++) {
                row[x] = cpu_to_le32(fill);
            }
        }
    }
    for (y = 0; y < dh; y++) {
        uint32_t drow = dst + ((dy0 + y) * dstride + dx0) * 4;
        uint32_t sy = MIN((uint32_t)(((uint64_t)y * ystep) >> 16),
                          sh ? sh - 1 : 0);
        uint32_t doff = y * dstride * 4;

        /* Every factor is constant or affine in alpha. Matching both
         * endpoints proves a plain copy. Preserve row order and overlap. */
#if defined(__ARM_NEON__) || defined(__ARM_NEON)
        if (widen) {
            disp_row_expand(dmap + doff, smap + sy * sstride * 2, dw, 4, 0);
            continue;
        }
#endif
        if (copied) {
            memmove(dmap + doff, smap + sy * sstride * 4, dw * 4);
            continue;
        }
#if defined(__ARM_NEON__) || defined(__ARM_NEON)
        if (filled) {
            disp_row_fill((uint32_t *)(dmap + doff), fill, dw);
            continue;
        }
        if (direct) {
            uint32_t *d = (uint32_t *)(dmap + doff);
            const uint32_t *sp = (uint32_t *)(smap + sy * sstride * 4);
            const uint32_t *lo = MIN(sp, d), *hi = MAX(sp, d);
            uint32_t n = dw & ~7u;

            /* a scaled row, or one that overlaps the destination at an
             * offset, is gathered first (reads come before writes) */
            if (!linear || (smap_in_dst && lo != hi && hi - lo < dw)) {
                if (sy != last_sy || smap_in_dst) {
                    for (x = 0; x < dw; x++) {
                        gather[x] = sp[sxi[x]];
                    }
                    last_sy = sy;
                }
                sp = gather;
            }
            disp_row_blend(d, sp, n, &rb, bg);
            if (n < dw) {
                uint32_t ts[8] = { 0 }, td[8] = { 0 };

                memcpy(ts, sp + n, (dw - n) * 4);
                memcpy(td, d + n, (dw - n) * 4);
                disp_row_blend(td, ts, 8, &rb, NULL);
                memcpy(d + n, td, (dw - n) * 4);
            }
            continue;
        }
#endif
        if (mode == 2) {
            if (dmap) {
                memcpy(row, dmap + doff, dw * 4);
            } else {
                address_space_read(&address_space_memory, drow & 0x7fffffff,
                                   MEMTXATTRS_UNSPECIFIED, row, dw * 4);
            }
        }
        if (mode != 1) {
            if (smap) {
                memcpy(srow, smap + sy * sstride * bpp, span * bpp);
            } else {
                address_space_read(&address_space_memory,
                                   (src + ((sy0 + sy) * sstride + sx0) * bpp) &
                                   0x7fffffff,
                                   MEMTXATTRS_UNSPECIFIED, srow, span * bpp);
            }
            for (x = 0; x < dw; x++) {
                uint32_t S, D, out;
                const uint8_t *f;
                unsigned sa;

                if (bpp == 4) {
                    S = ldl_le_p(srow + sxi[x] * 4);
                } else if (bpp == 1) {
                    S = (uint32_t)srow[sxi[x]] << 24 | (w0 & 0xffffff);
                } else {
                    uint32_t p = lduw_le_p(srow + sxi[x] * 2);
                    uint32_t r = (p >> 11) & 0x1f, g = (p >> 5) & 0x3f;
                    uint32_t b = p & 0x1f;

                    S = 0xff000000u | (r << 3 | r >> 2) << 16 |
                        (g << 2 | g >> 4) << 8 | (b << 3 | b >> 2);
                }
                /* copy writes the source; only mode 2 blends */
                if (mode != 2) {
                    row[x] = cpu_to_le32(S);
                    continue;
                }
                sa = S >> 24;
                if (fcls[sa] == 1) {
                    row[x] = cpu_to_le32(S);
                    continue;
                }
                if (fcls[sa] == 2) {
                    continue;
                }
                D = le32_to_cpu(row[x]);
                f = ftab[sa];
                out = 0;
                for (unsigned c = 0; c < 4; c++) {
                    unsigned sh8 = c * 8;
                    unsigned v = (((S >> sh8) & 0xff) * f[c] +
                                  ((D >> sh8) & 0xff) * f[4 + c] + 127) / 255;

                    out |= MIN(v, 255u) << sh8;
                }
                row[x] = cpu_to_le32(out);
            }
        }
        if (dmap) {
            memcpy(dmap + doff, row, dw * 4);
        } else {
            address_space_write(&address_space_memory, drow & 0x7fffffff,
                                MEMTXATTRS_UNSPECIFIED, row, dw * 4);
        }
    }
    if (dmap) {
        address_space_unmap(&address_space_memory, dmap, dlen, true, dlen);
    }
    if (smap) {
        address_space_unmap(&address_space_memory, smap, slen, false, 0);
    }
    s->blits++;
    s->blit_px += (uint64_t)dw * dh;
    s->last_px = (uint64_t)dw * dh;
}

/* Log all layer / blend registers whenever the layout (anything but the
 * FB addresses) changes: the layer register semantics are still partly
 * unknown, this is the raw material. */
static void disp_log_layout(Nano7DispState *s)
{
    static const uint16_t ranges[][2] = {
        { 0x10, 0x5c }, { 0x220, 0x244 }, { 0x280, 0x290 },
    };
    uint32_t h = 2166136261u;
    unsigned r, o;

    for (r = 0; r < ARRAY_SIZE(ranges); r++) {
        for (o = ranges[r][0]; o < ranges[r][1]; o += 4) {
            if (o != 0x14 && o != 0x34) {
                h = (h ^ s->regs[o / 4]) * 16777619u;
            }
        }
    }
    for (o = 0; o < s->layout_logs; o++) {
        if (s->layout_seen[o] == h) {
            return;
        }
    }
    if (s->layout_logs >= ARRAY_SIZE(s->layout_seen)) {
        return;
    }
    s->layout_seen[s->layout_logs++] = h;
    fprintf(stderr, "[nano7-disp] t=%.3f s kick #%" PRIu64 " layout:",
            qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL) / 1e9, s->kicks);
    for (r = 0; r < ARRAY_SIZE(ranges); r++) {
        fprintf(stderr, " |%03x:", ranges[r][0]);
        for (o = ranges[r][0]; o < ranges[r][1]; o += 4) {
            fprintf(stderr, " %x", s->regs[o / 4]);
        }
    }
    fputc('\n', stderr);
}

static void disp_frame_done(void *opaque)
{
    Nano7DispState *s = opaque;

    s->frames++;
    s->status = 1;
    s->irq_status |= 1;
    disp_update(s);
}

static uint64_t disp_read(void *opaque, hwaddr offset, unsigned size)
{
    Nano7DispState *s = opaque;

    switch (offset) {
    case 0x00:
        return s->status;
    case 0x04:
        return s->regs[0x04 / 4];   /* mode bits; the kick bit reads 0 */
    case 0x0c:
        return s->irq_status;
    default:
        return s->regs[offset / 4];
    }
}

/* the operation that the registers describe, v = the word that starts it */
static void disp_kick(Nano7DispState *s, uint32_t v)
{
    s->regs[0x04 / 4] = v & ~1u;
    s->kicks++;
    s->last_px = 0;
    disp_log_layout(s);
    disp_blit(s, v);
    if (s->trace || s->log_lines++ < DISP_LOG_MAX ||
        (!(s->kicks & 0xff) && !nano7_at_once())) {
        fprintf(stderr, "[nano7-disp] t=%.3f s pc=0x%08x kick #%" PRIu64
                " mode 0x%08x L0 0x%08x %08x -> L1 0x%08x size "
                "%08x at %08x, irq en %u, fmt %u/%u, blend %08x "
                "%08x %08x %08x, fill %08x, from %08x step %x %x\n",
                qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL) / 1e9,
                disp_guest_pc(), s->kicks, v & ~1u,
                s->regs[0x14 / 4], s->regs[0x24 / 4],
                s->regs[0x34 / 4], s->regs[0x40 / 4],
                s->regs[0x44 / 4], s->regs[0x08 / 4] & 1,
                s->regs[0x10 / 4], s->regs[0x30 / 4],
                s->regs[0x280 / 4], s->regs[0x284 / 4],
                s->regs[0x288 / 4], s->regs[0x28c / 4],
                s->regs[0x290 / 4], s->regs[0x20 / 4],
                s->regs[0x50 / 4], s->regs[0x54 / 4]);
        fflush(stderr);
    }
}

static void disp_write(void *opaque, hwaddr offset, uint64_t value,
                       unsigned size)
{
    Nano7DispState *s = opaque;
    uint32_t v = value;
    int64_t t0, now;

    if (offset <= 0x0c) {
        disp_late_all(s);
    }
    switch (offset) {
    case 0x04:
        s->regs[0x04 / 4] = v & ~1u;
        if (v & 1) {
            t0 = qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL);
            disp_kick(s, v);
            /* RetailOS allows it: a thread moves its queue's read index on
             * before the kick (0x081bacf8), the interrupt handler after it
             * (0x081bad48) but with interrupts masked, and neither touches
             * the queue later. */
            if (nano7_at_once()) {
                disp_frame_done(s);
                break;
            }
            s->status = 2;
            /* the blit's own time counts */
            now = qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL);
            timer_mod_ns(s->timer, MAX(now, t0 + (int64_t)s->last_px * 5) +
                         DISP_BLIT_NS);
        }
        break;
    case 0x0c:
        s->irq_status &= ~v;
        break;
    default:
        s->regs[offset / 4] = v;
        break;
    }
    disp_update(s);
}

/*
 * The OS's driver keeps a queue: register values, "start", "set this event".
 * run_queue, 0x081baae0(queue, by_irq), goes through it as far as a "start",
 * marks the queue busy and leaves. When the operation is over, the interrupt
 * handler 0x081bbec6 clears the interrupt and calls run_queue again; it does
 * nothing else. So each operation, some 12 for one picture, cost an interrupt
 * with two changes of threads: 0.12 ms on touch 4, as much as the drawing.
 *
 * Here an operation is over when it has been started, and the queue can be
 * worked off in one go. The place is 0x081baafe, where run_queue takes up the
 * next entry: r10 the queue, its words from +4 on, r5 = r10 + 0x2000 with the
 * indices (+4 write, +8 read). Entries are a word {type, words behind it,
 * ..} and those words; what each type does is in the OS's code at the
 * address given. The events of the types 11 and 12 are left to the OS.
 * Whoever adds to the queue already is its only user, and calls run_queue
 * there as long as no operation is under way.
 *
 * Only for a model that needs no time (nano7_at_once). NANO7_DISP_QUEUE=0:
 * an interrupt for each; =1: also elsewhere, for tests.
 */
#define DQ_TABLE    0x0890b788u     /* the OS's pointers to the registers */
#define DQ_WORDS    2048

static bool dq_store(Nano7DispState *s, uint32_t a, uint32_t v)
{
    a -= 0x39000000u;
    if (a >= DISP_SIZE || (a & 3)) {
        return false;
    }
    if (a == 0x04 && !(v & 1)) {
        s->regs[a / 4] = v;             /* the mode */
    } else if (a >= 0x04 && a <= 0x0c) {
        disp_write(s, a, v, 4);
    } else {
        s->regs[a / 4] = v;
    }
    return true;
}

/* one entry p[0 .. len]; false: not done, for the OS */
static bool dq_entry(Nano7DispState *s, const uint32_t *p, unsigned len,
                     const uint32_t *reg)
{
    /* types 1 to 3 and 8: which register gets the first word, the second.. */
    static const uint8_t to1[] = { 4, 5, 6, 7, 8, 9, 10 };     /* 0x081bab22 */
    static const uint8_t to2[] = { 11, 12, 13, 14, 15, 16 };   /* 0x081bab5c */
    static const uint8_t to3[] = { 34, 35, 36, 37 };           /* 0x081bab90 */
    static const uint8_t to8[] = { 24, 25, 26, 27, 28, 29, 30, 31, 32 };
                                                               /* 0x081bac7a */
    static const struct { const uint8_t *to; uint8_t n; } list[] = {
        [1] = { to1, 7 }, [2] = { to2, 6 }, [3] = { to3, 4 }, [8] = { to8, 9 },
    };
    unsigned type = p[0] & 0xff, i, n;
    const uint32_t *v = p + 1;
    uint32_t a;

    switch (type) {
    case 0:
        return true;
    case 1:
    case 2:
    case 3:
    case 8:
        if (len != list[type].n) {
            return false;
        }
        for (i = 0; i < list[type].n; i++) {
            if (!dq_store(s, reg[list[type].to[i]], v[i])) {
                return false;
            }
        }
        return true;
    case 4:                 /* 0x081babba: arrays of 4 or 2 words, some of */
    case 5:                 /* them: from the entry, or from where it says */
    case 6:
    case 7:
        n = (p[0] >> 20 & 15) * (type & 1 ? 2 : 4);
        a = reg[16 + type] + (p[0] >> 16 & 15) * (type & 1 ? 8 : 16);
        if (p[0] >> 24 & 1) {
            v = disp_ram(v[0], n * 4);
        }
        for (i = 0; v && i < n; i++) {
            if (!dq_store(s, a + i * 4, v[i])) {
                return false;
            }
        }
        return v != NULL;
    case 9:                 /* 0x081bacb8: pairs of address and value */
        if (len & 1) {
            return false;
        }
        for (i = 0; i < len; i += 2) {
            if (!dq_store(s, v[i], v[i + 1])) {
                return false;
            }
        }
        return true;
    case 10:                /* 0x081bace6: start */
        if (len) {
            return false;
        }
        disp_kick(s, s->regs[0x04 / 4] | 1);
        s->frames++;
        return true;
    default:
        return false;
    }
}

bool nano7_disp_queue_hook(uint32_t *r);
bool nano7_disp_queue_hook(uint32_t *r)
{
    Nano7DispState *s = disp_singleton;
    static int on = -1, trace, late = 1;
    const uint32_t *q = disp_ram(r[10], 4 * (DQ_WORDS + 1));
    uint32_t *at = disp_ram(r[5], 16), *reg = disp_ram(DQ_TABLE, 38 * 4), n = 0;

    if (on < 0) {
        const char *e = getenv("NANO7_DISP_QUEUE");

        on = e ? atoi(e) != 0 : nano7_at_once();
        trace = getenv("NANO7_DISP_QTRACE") != NULL;
        e = getenv("NANO7_DISP_LATE");
        late = !e || atoi(e);
    }
    if (!on || !s || !q || !at || !reg || r[5] != r[10] + 4 * DQ_WORDS ||
        s->status != 1) {
        return false;
    }
    s->may_wait = late;
    while (at[2] != at[1] && at[2] < DQ_WORDS) {
        const uint32_t *p = q + 1 + at[2];
        unsigned len = p[0] >> 8 & 0xff;

        if (trace) {
            fprintf(stderr, "[dq] %08x %u..%u: %08x +%u\n", r[13], at[2], at[1],
                    p[0], len);
        }
        if (at[2] + 1 + len > DQ_WORDS || !dq_entry(s, p, len, reg)) {
            disp_late_all(s);       /* an event is next */
            break;
        }
        at[2] += 1 + len;
        if (at[2] == DQ_WORDS) {
            at[2] = 0;
        }
        n++;
    }
    s->may_wait = false;
    if (!n) {
        return false;
    }
    r[14] = 0x081bad79;     /* more in it? */
    return true;
}

/* native-run's stubs: where a register is kept that an access only loads
 * from or stores to. NULL: the access does more (the kick, the interrupt). */
uint32_t *nano7_disp_field(uint32_t off, bool wr);
uint32_t *nano7_disp_field(uint32_t off, bool wr)
{
    Nano7DispState *s = disp_singleton;

    if (!s || (wr && off >= 0x04 && off <= 0x0c)) {
        return NULL;
    }
    return !wr && off == 0x00 ? &s->status :
           off == 0x0c ? &s->irq_status : &s->regs[off / 4];
}

static const MemoryRegionOps disp_ops = {
    .read = disp_read,
    .write = disp_write,
    .endianness = DEVICE_NATIVE_ENDIAN,
    .valid = { .min_access_size = 4, .max_access_size = 4 },
    .impl = { .min_access_size = 4, .max_access_size = 4 },
};

/* the memory is complete before it is saved */
static void disp_vm_state(void *opaque, bool running, RunState state)
{
    if (!running) {
        disp_late_all(opaque);
    }
}

static int disp_post_load(void *opaque, int version_id)
{
    memset(&((Nano7DispState *)opaque)->late, 0, sizeof(DispLate));
    disp_update(opaque);
    return 0;
}

static const VMStateDescription vmstate_disp = {
    .name = "nano7-disp",
    .version_id = 1,
    .minimum_version_id = 1,
    .post_load = disp_post_load,
    .fields = (const VMStateField[]) {
        VMSTATE_UINT32_ARRAY(regs, Nano7DispState, DISP_SIZE / 4),
        VMSTATE_UINT32(status, Nano7DispState),
        VMSTATE_UINT32(irq_status, Nano7DispState),
        VMSTATE_TIMER_PTR(timer, Nano7DispState),
        VMSTATE_UINT64(last_px, Nano7DispState),
        VMSTATE_UINT64(kicks, Nano7DispState),
        VMSTATE_UINT64(frames, Nano7DispState),
        VMSTATE_UINT64(blits, Nano7DispState),
        VMSTATE_UINT64(blit_px, Nano7DispState),
        VMSTATE_END_OF_LIST()
    }
};

void nano7_disp_attach(MemoryRegion *parent, hwaddr base, qemu_irq irq)
{
    Nano7DispState *s = g_new0(Nano7DispState, 1);
    const char *b17 = getenv("NANO7_DISP_BIT17");

    s->irq = irq;
    s->status = 1;
    s->trace = getenv("NANO7_DISP_TRACE") != NULL;
    s->bit17 = !b17 || strcmp(b17, "0");
    s->regs[0x260 / 4] = 0x60005;
    s->timer = timer_new_ns(QEMU_CLOCK_VIRTUAL, disp_frame_done, s);
    nano7_clock_track(nano7_clock_vcpu(s->timer), false);
    disp_singleton = s;
    atexit(disp_summary);
    vmstate_register_any(NULL, &vmstate_disp, s);
    qemu_add_vm_change_state_handler(disp_vm_state, s);
    memory_region_init_io(&s->mr, NULL, &disp_ops, s, "nano7.disp",
                          DISP_SIZE);
    memory_region_add_subregion_overlap(parent, base, &s->mr, 0);
}
