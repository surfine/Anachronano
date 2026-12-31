/*
 * S5L8740 MBX Lite: register/command completion draft, not a renderer.
 * Reference: docs/research/gpu-mbx.md (gpu-mbx-spec.md was unavailable).
 * Register-pair jobs are applied by firmware; the last pair, +0x680 = 1,
 * starts the render.
 * Completion is synchronous; FIFO words are consumed immediately, hence
 * +0x12c occupancy is always zero (0x7b words free).
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include "nano7_mbx.h"
#include "hw/sysbus.h"
#include "qapi/error.h"
#include "qemu/module.h"
#include "migration/vmstate.h"
#include "hw/core/cpu.h"
#include "target/arm/cpu.h"
#include "qemu/timer.h"
#include "exec/address-spaces.h"
#include "nano7_clock.h"
#include "nano7_mbxr.h"
#include "nano7_power.h"
#if defined(__ARM_NEON__) || defined(__ARM_NEON)
#include <arm_neon.h>
#endif

#define MBX_CORE_WORDS (0x4000 / 4)
#define MBX_PLANE_WORDS (0x1000 / 4)
#define MBX_STATUS  (0x12c / 4)
#define MBX_ENABLE  (0x130 / 4)
#define MBX_CLEAR   (0x134 / 4)
#define MBX_MMU     (0x1020 / 4)
#define MBX_TA_NS       50000           /* end of TA list -> TA done */
#define MBX_RENDER_NS   500000          /* TA done -> render done */
#define MBX_JOB_NS      100000          /* +0x680 render start -> done (min) */
#define MBX_JOB_MAX_NS  50000000        /* cap (e.g. stats reset by a load) */

typedef struct Nano7MbxState Nano7MbxState;
typedef struct Nano7MbxWindow {
    MemoryRegion mr;
    Nano7MbxState *s;
    unsigned index;
} Nano7MbxWindow;

struct Nano7MbxState {
    SysBusDevice parent_obj;
    Nano7MbxWindow window[7];
    qemu_irq irq;
    uint32_t core[MBX_CORE_WORDS];
    uint32_t plane[3][MBX_PLANE_WORDS];
    uint32_t sync_left[3];
    QEMUTimer *ta_timer;        /* TA done / render done sequence */
    QEMUTimer *job_timer;       /* +0x680 render job done */
    uint64_t job_work;          /* frags + VGP instructions at last job */
    bool ta_armed;              /* +0x800 seen, end of list pending */
    bool ta_end, render_pending;  /* end-of-list seen / render running */
    uint64_t scenes, renders, jobs;
    uint64_t w4_words, w6_doorbells;
    MbxR *r;                    /* software renderer (nano7_mbxr.c) */
    bool r_loaded;              /* the state load carried the renderer */
    bool trace;                 /* NANO7_MBX_TRACE: log writes */
    bool nano6_w5_sync;         /* nano 6: a W5 sync barrier reports only
                                   bit 10 (0x400), not the TA overflow */
    uint64_t trace_n;

    /* nano 6 MBX 2D command-stream state (W5, fifo == 1; not migrated) */
    struct {
        uint8_t state;          /* 0 idle, 1 src_va, 2 dst_va, 3 alpha,
                                   4 clip_y, 5 clip_x, 6 mask_va,
                                   7 blt_col, 8 blt_tl, 9 blt_br */
        uint32_t src_hdr, src_va;
        uint32_t dst_hdr, dst_va;
        uint32_t src_off;
        uint32_t scale;
        uint32_t alpha;
        uint32_t clip_x1, clip_y1, clip_x2, clip_y2;
        uint32_t blt_hdr, blt_col, blt_tl;
        uint64_t fills, blits;
        unsigned unk_logs;
    } d2;
};

OBJECT_DECLARE_SIMPLE_TYPE(Nano7MbxState, NANO7_MBX)

static void mbx_update_irq(Nano7MbxState *s)
{
    qemu_set_irq(s->irq, (s->core[MBX_STATUS] &
                         s->core[MBX_ENABLE] & 0xffff) != 0);
}

/* end of list consumed: TA done (if a scene was started), then render
 * done MBX_RENDER_NS later */
static void mbx_ta_done(void *opaque)
{
    Nano7MbxState *s = opaque;

    if (s->ta_end) {
        s->ta_end = false;
        /* NOT bit 5: that is the TA parameter-buffer overflow (partial
         * render) event - its handler 0x0814fb10 flags ctx+0x98, and the
         * next FIFO space wait then asks for a depth store (bridge call
         * 0x1b -> 0x080b14f8), which 1.1.2 never supports (asserts). A
         * scene that fits renders by itself and only reports bit 4. */
        s->ta_armed = false;
        s->render_pending = true;
        nano7_timer_mod(s->ta_timer, nano7_now_ns() + MBX_RENDER_NS);
    } else if (s->render_pending) {
        s->render_pending = false;
        s->core[MBX_STATUS] |= 0x10;
        s->renders++;
        mbx_update_irq(s);
    }
}

/* render job latency: the job's work (fragments rasterised plus VGP
 * instructions since the previous job, one per GPU clock) at the clock the
 * guest programmed (nano7_power.c), never under the fixed MBX_JOB_NS */
static int64_t mbx_job_ns(Nano7MbxState *s)
{
    MbxrStats st;
    uint64_t work;
    int64_t ns;

    mbxr_get_stats(s->r, &st);
    work = st.frags + st.vgp_ins;
    ns = (int64_t)((work - s->job_work) * 1e3 / nano7_power_gpu_mhz());
    s->job_work = work;
    return MIN(MAX(ns, MBX_JOB_NS), MBX_JOB_MAX_NS);
}

static void mbx_job_done(void *opaque)
{
    Nano7MbxState *s = opaque;

    /* bits 2, 3, and 6 together (matches real S5L8740 ISP completion status) */
    s->core[MBX_STATUS] |= 0x04 | 0x08 | 0x40;
    s->jobs++;
    mbx_update_irq(s);
}

static Nano7MbxState *mbx_singleton;
static bool mbx2d_trace;
static bool mbx3d_trace;
static bool mbx2d_copy060;

static void mbx_summary(void)
{
    Nano7MbxState *s = mbx_singleton;

    if (s && (s->scenes || s->d2.fills || s->d2.blits)) {
        if (s->nano6_w5_sync && s->r) {
            MbxrStats st = { 0 };
            mbxr_get_stats(s->r, &st);
            fprintf(stderr, "[nano6-3d] W4=%" PRIu64 " W6=%" PRIu64
                    " frames=%" PRIu64 " vertices=%" PRIu64
                    " fragments=%" PRIu64 "\n", s->w4_words,
                    s->w6_doorbells, st.frames, st.verts, st.frags);
        }
        fprintf(stderr, "[nano7-mbx] summary: %" PRIu64 " scenes, %" PRIu64
                " renders done, %" PRIu64 " render jobs, 2D %" PRIu64
                " fills / %" PRIu64 " blits\n",
                s->scenes, s->renders, s->jobs, s->d2.fills, s->d2.blits);
    }
}

typedef struct Mbx2dMmuCache {
    const uint32_t *core;
    const uint8_t *dram;
    uint32_t va_pg, pa_pg;
    bool valid;
} Mbx2dMmuCache;

static uint8_t *mbx2d_dram_ptr(void)
{
    static uint8_t *ram;

    if (!ram) {
        hwaddr xlat = 0, len = 64u * 1024u * 1024u;
        MemoryRegion *mr;

        RCU_READ_LOCK_GUARD();
        mr = address_space_translate(&address_space_memory, 0x08000000u,
                                     &xlat, &len, false,
                                     MEMTXATTRS_UNSPECIFIED);
        if (mr && memory_region_is_ram(mr) && len >= 64u * 1024u * 1024u) {
            ram = (uint8_t *)memory_region_get_ram_ptr(mr) + xlat;
        }
    }
    return ram;
}

static inline bool mbx2d_xlat(Mbx2dMmuCache *c, uint32_t va, uint32_t *pa)
{
    uint32_t pg = va >> 12;

    if (likely(c->valid && c->va_pg == pg)) {
        *pa = (c->pa_pg << 12) | (va & 0xfffu);
        return true;
    }
    if (va >> 25) {
        return false;
    }
    uint32_t root = c->core[(0x1000 >> 2) + ((va >> 22) & 7)];
    if (!root) {
        return false;
    }
    uint32_t pte_pa = (root & ~0xfffu) + ((va >> 12) & 0x3ffu) * 4;
    uint32_t pte;
    if (likely(c->dram && pte_pa >= 0x08000000u && pte_pa <= 0x0bfffffcu)) {
        pte = ldl_le_p(c->dram + (pte_pa - 0x08000000u));
    } else {
        pte = address_space_ldl_le(&address_space_memory, pte_pa,
                                   MEMTXATTRS_UNSPECIFIED, NULL);
    }
    if (pte < 0x08000000u || pte >= 0x0c000000u) {
        return false;
    }
    c->va_pg = pg;
    c->pa_pg = pte >> 12;
    c->valid = true;
    *pa = (pte & ~0xfffu) | (va & 0xfffu);
    return true;
}

static unsigned mbx2d_bpp(uint32_t hdr)
{
    uint32_t fmt = (hdr >> 15) & 0x1fu;

    if (fmt == 0x0c) {          /* 0x60000: ARGB8888 */
        return 4;
    }
    if (fmt == 0x03) {          /* 0x18000: 8-bit */
        return 1;
    }
    return 2;                   /* 0x30000 RGB565, 0x50000 16-bit */
}

static inline unsigned mbx2d_div255(unsigned x)
{
    unsigned t = x + 128u;
    return (t + (t >> 8)) >> 8;
}

static inline unsigned mbx2d_blend_fac(unsigned code, bool inv, unsigned sa,
                                       unsigned da, unsigned ga)
{
    unsigned f;

    switch (code) {
    case 0:  f = 0; break;
    case 1:  f = sa; break;
    case 2:  f = da; break;
    case 3:  f = ga; break;
    case 4:  f = mbx2d_div255(sa * ga); break;
    case 5:  f = mbx2d_div255(da * ga); break;
    case 6:  f = 255; break;
    default: f = 255; break;
    }
    return inv ? 255 - f : f;
}

static inline uint32_t mbx2d_blend_px(uint32_t sp, uint32_t dp, uint32_t alpha_ctrl)
{
    unsigned sa = sp >> 24;
    unsigned da = dp >> 24;
    unsigned ga = (alpha_ctrl >> 12) & 0xffu;
    unsigned fs = mbx2d_blend_fac((alpha_ctrl >> 20) & 7u,
                                  (alpha_ctrl >> 23) & 1u, sa, da, ga);
    unsigned fd = mbx2d_blend_fac((alpha_ctrl >> 24) & 7u,
                                  (alpha_ctrl >> 27) & 1u, sa, da, ga);

    if (fs == 255 && fd == 0) {
        return sp;
    }
    if (fs == 0 && fd == 255) {
        return dp;
    }
    unsigned b = mbx2d_div255((sp & 0xffu) * fs + (dp & 0xffu) * fd);
    unsigned g = mbx2d_div255(((sp >> 8) & 0xffu) * fs + ((dp >> 8) & 0xffu) * fd);
    unsigned r = mbx2d_div255(((sp >> 16) & 0xffu) * fs + ((dp >> 16) & 0xffu) * fd);
    unsigned a = mbx2d_div255(sa * fs + da * fd);
    if (b > 255) { b = 255; }
    if (g > 255) { g = 255; }
    if (r > 255) { r = 255; }
    if (a > 255) { a = 255; }
    return (a << 24) | (r << 16) | (g << 8) | b;
}

#if defined(__ARM_NEON__) || defined(__ARM_NEON)
#include <arm_neon.h>

static inline uint8x8_t mbx2d_over_ch(uint8x8_t sc, uint8x8_t dc,
                                      uint16x8_t sa, uint16x8_t ia)
{
    uint16x8_t num = vmlaq_u16(vmulq_u16(vmovl_u8(sc), sa), vmovl_u8(dc), ia);
    uint16x8_t t = vaddq_u16(num, vdupq_n_u16(128));

    t = vaddq_u16(t, vshrq_n_u16(t, 8));
    return vmovn_u16(vshrq_n_u16(t, 8));
}

/* Source-over run (alpha_ctrl: fs = sa, fd = 255 - sa, mbx2d_blend_px with
 * (0x09100000 & 0x0ff00000)): eight pixels at a time with NEON, one lane per
 * pixel of each channel. The arithmetic is the same as mbx2d_blend_px's:
 * div255(sa * s + (255 - sa) * d) per channel, which is exact for sa = 0
 * and sa = 255 as well. */
static void mbx2d_blend_over_run(uint8_t *dpb, const uint8_t *spb, int n)
{
    const uint16x8_t k255 = vdupq_n_u16(255);
    int i = 0;

    for (; i + 8 <= n; i += 8) {
        uint8x8x4_t s = vld4_u8(spb + (size_t)i * 4);
        uint64_t a64 = vget_lane_u64(vreinterpret_u64_u8(s.val[3]), 0);

        if (a64 == 0) {
            continue;
        }
        if (a64 == ~0ULL) {
            vst4_u8(dpb + (size_t)i * 4, s);
            continue;
        }
        uint8x8x4_t d = vld4_u8(dpb + (size_t)i * 4);
        uint16x8_t sa = vmovl_u8(s.val[3]);
        uint16x8_t ia = vsubq_u16(k255, sa);
        uint8x8x4_t o;

        o.val[0] = mbx2d_over_ch(s.val[0], d.val[0], sa, ia);
        o.val[1] = mbx2d_over_ch(s.val[1], d.val[1], sa, ia);
        o.val[2] = mbx2d_over_ch(s.val[2], d.val[2], sa, ia);
        o.val[3] = mbx2d_over_ch(s.val[3], d.val[3], sa, ia);
        vst4_u8(dpb + (size_t)i * 4, o);
    }
    for (; i < n; i++) {
        uint32_t s = spb[i * 4] | spb[i * 4 + 1] << 8 |
                     spb[i * 4 + 2] << 16 | (uint32_t)spb[i * 4 + 3] << 24;
        uint32_t d = dpb[i * 4] | dpb[i * 4 + 1] << 8 |
                     dpb[i * 4 + 2] << 16 | (uint32_t)dpb[i * 4 + 3] << 24;
        unsigned sa = s >> 24, ia = 255 - sa;
        unsigned b = mbx2d_div255((s & 0xffu) * sa + (d & 0xffu) * ia);
        unsigned g = mbx2d_div255(((s >> 8) & 0xffu) * sa + ((d >> 8) & 0xffu) * ia);
        unsigned r = mbx2d_div255(((s >> 16) & 0xffu) * sa + ((d >> 16) & 0xffu) * ia);
        unsigned a = mbx2d_div255(sa * sa + (d >> 24) * ia);
        uint32_t out = (a << 24) | (r << 16) | (g << 8) | b;

        memcpy(dpb + i * 4, &out, 4);
    }
}
#endif

static inline uint32_t mbx2d_rgb565_to_argb(uint16_t v)
{
    uint32_t r = (v >> 11) & 0x1fu, g = (v >> 5) & 0x3fu, b = v & 0x1fu;
    return 0xff000000u | ((r << 3 | r >> 2) << 16) |
           ((g << 2 | g >> 4) << 8) | (b << 3 | b >> 2);
}

static void mbx2d_exec(Nano7MbxState *s, uint32_t blt_br)
{
    uint32_t hdr = s->d2.blt_hdr;
    uint32_t rop = hdr & 0xffffu;
    bool blend = (hdr & (1u << 17)) != 0;
    bool clip = (hdr & (1u << 18)) != 0;
    int dx1 = (s->d2.blt_tl >> 16) & 0x1fff;
    int dy1 = s->d2.blt_tl & 0x1fff;
    int dx2 = (blt_br >> 16) & 0x1fff;
    int dy2 = blt_br & 0x1fff;
    int sx0 = (s->d2.src_off >> 14) & 0x1fff;
    int sy0 = s->d2.src_off & 0x1fff;
    uint32_t sx_step = s->d2.scale ? ((s->d2.scale >> 4) & 0x3ffu) : 32;
    uint32_t sy_step = s->d2.scale ? ((s->d2.scale >> 18) & 0x3ffu) : 32;
    uint32_t src_stride = s->d2.src_hdr & 0x7fffu;
    uint32_t dst_stride = s->d2.dst_hdr & 0x7fffu;
    unsigned sbpp = mbx2d_bpp(s->d2.src_hdr);
    unsigned dbpp = mbx2d_bpp(s->d2.dst_hdr);
    int x0 = dx1, y0 = dy1, x1 = dx2, y1 = dy2;
    uint8_t *dram = mbx2d_dram_ptr();
    Mbx2dMmuCache sc = { .core = s->core, .dram = dram };
    Mbx2dMmuCache dc = { .core = s->core, .dram = dram };

    if (!sx_step) {
        sx_step = 32;
    }
    if (!sy_step) {
        sy_step = 32;
    }
    if (mbx2d_trace) {
        uint32_t spa = 0, dpa = 0;
        uint32_t s0 = 0, d0 = 0;

        mbx2d_xlat(&sc, s->d2.src_va, &spa);
        mbx2d_xlat(&dc, s->d2.dst_va, &dpa);
        if (spa && dram) {
            s0 = ldl_le_p(dram + (spa - 0x08000000u));
        }
        if (dpa && dram) {
            d0 = ldl_le_p(dram + (dpa - 0x08000000u));
        }
        fprintf(stderr, "[nano6-2d] t=%.3f %s rop=%04x blend=%d clip=%d turn=%u "
                "src_hdr=%08x dst_hdr=%08x src_va=%08x dst_va=%08x "
                "src_pa=%08x dst_pa=%08x src0=%08x dst0=%08x "
                "rect=(%d,%d)-(%d,%d) src_off=(%d,%d) step=(%u,%u) "
                "alpha=%08x col=%08x\n",
                nano7_now_ns() / 1e9,
                (rop == 0xf0f0u || rop == 0x0000u || rop == 0xffffu) ?
                    "fill" : "blit",
                rop, blend, clip, (hdr >> 25) & 3, s->d2.src_hdr,
                s->d2.dst_hdr, s->d2.src_va, s->d2.dst_va, spa, dpa, s0, d0,
                dx1, dy1, dx2, dy2, sx0, sy0, sx_step, sy_step,
                s->d2.alpha, s->d2.blt_col);
    }
    if (clip) {
        if (x0 < (int)s->d2.clip_x1) { x0 = s->d2.clip_x1; }
        if (y0 < (int)s->d2.clip_y1) { y0 = s->d2.clip_y1; }
        if (x1 > (int)s->d2.clip_x2) { x1 = s->d2.clip_x2; }
        if (y1 > (int)s->d2.clip_y2) { y1 = s->d2.clip_y2; }
    }
    if (x0 >= x1 || y0 >= y1 || !dst_stride) {
        return;
    }
    /* The alpha control word 0x06000000 decodes as fs = ZERO, fd = ONE,
     * so mbx2d_blend_px would leave the destination untouched and the whole
     * BLT would be a no-op.  That is exactly the control word the nano 6
     * home screen wallpaper layer arrives with, and on the device the layer
     * replaces the frame.  Read it as a copy (fs = ONE, fd = ZERO, i.e.
     * 0x00600000) so the wallpaper is actually drawn. */
    uint32_t alpha = s->d2.alpha;

    if (rop == 0xccccu && blend && sbpp == 4 && dbpp == 4 &&
        (alpha & 0x0ff00000u) == 0x06000000u) {
        if (!mbx2d_copy060) {
            return;
        }
        alpha = (alpha & ~0x0ff00000u) | 0x00600000u;
    }
    if (rop == 0xf0f0u || rop == 0x0000u || rop == 0xffffu) {
        uint32_t col = rop == 0x0000u ? 0 :
                       rop == 0xffffu ? 0xffffffffu : s->d2.blt_col;
        s->d2.fills++;
        if (likely(dram)) {
            for (int y = y0; y < y1; y++) {
                uint32_t row_va = s->d2.dst_va + (uint32_t)y * dst_stride;
                int x = x0;
                while (x < x1) {
                    uint32_t dpa;
                    uint32_t va = row_va + (uint32_t)x * dbpp;
                    int run = (int)((4096u - (va & 0xfffu)) / dbpp);
                    if (run < 1) {
                        run = 1;
                    }
                    if (run > x1 - x) {
                        run = x1 - x;
                    }
                    if (!mbx2d_xlat(&dc, va, &dpa)) {
                        x += run;
                        continue;
                    }
                    uint8_t *dp = dram + (dpa - 0x08000000u);
                    if (dbpp == 4) {
                        uint32_t *p = (uint32_t *)dp;
                        if (blend) {
                            for (int i = 0; i < run; i++) {
                                p[i] = mbx2d_blend_px(col, p[i], alpha);
                            }
                        } else {
                            for (int i = 0; i < run; i++) {
                                p[i] = col;
                            }
                        }
                    } else if (dbpp == 2) {
                        uint16_t *p = (uint16_t *)dp;
                        uint16_t c16 = (uint16_t)col;
                        for (int i = 0; i < run; i++) {
                            p[i] = c16;
                        }
                    } else {
                        memset(dp, col & 0xffu, (size_t)run);
                    }
                    x += run;
                }
            }
            return;
        }
        for (int y = y0; y < y1; y++) {
            uint32_t row_va = s->d2.dst_va + (uint32_t)y * dst_stride;
            for (int x = x0; x < x1; x++) {
                uint32_t pa;
                if (!mbx2d_xlat(&dc, row_va + (uint32_t)x * dbpp, &pa)) {
                    continue;
                }
                if (dbpp == 4) {
                    uint32_t out = col;
                    if (blend) {
                        uint32_t dp = address_space_ldl_le(
                            &address_space_memory, pa,
                            MEMTXATTRS_UNSPECIFIED, NULL);
                        out = mbx2d_blend_px(col, dp, alpha);
                    }
                    address_space_stl_le(&address_space_memory, pa, out,
                                         MEMTXATTRS_UNSPECIFIED, NULL);
                } else if (dbpp == 2) {
                    address_space_stw_le(&address_space_memory, pa, col,
                                         MEMTXATTRS_UNSPECIFIED, NULL);
                } else {
                    address_space_stb(&address_space_memory, pa, col,
                                      MEMTXATTRS_UNSPECIFIED, NULL);
                }
            }
        }
    } else if (rop == 0xccccu ||
               (sbpp == 4 && dbpp == 4 && !blend &&
                (rop == 0xc0c0u || rop == 0xeaeau))) {
        /* A landscape panel can also be requested as the opposite LCD
         * scan plus a half-turn in W5. Rotate about the unclipped BLT. */
        unsigned turn = (hdr >> 25) & 3;
        uint32_t pat = s->d2.blt_col;

        s->d2.blits++;
        if (likely(dram && turn == 0 && sx_step == 32 && sy_step == 32)) {
            int sx_delta = sx0 - dx1;
            int sy_delta = sy0 - dy1;
            for (int y = y0; y < y1; y++) {
                uint32_t srow_va = s->d2.src_va + (uint32_t)(y + sy_delta) * src_stride;
                uint32_t drow_va = s->d2.dst_va + (uint32_t)y * dst_stride;
                int x = x0;
                while (x < x1) {
                    uint32_t sva = srow_va + (uint32_t)(x + sx_delta) * sbpp;
                    uint32_t dva = drow_va + (uint32_t)x * dbpp;
                    int srem = (int)((4096u - (sva & 0xfffu)) / sbpp);
                    int drem = (int)((4096u - (dva & 0xfffu)) / dbpp);
                    int run = MIN(x1 - x, MIN(srem, drem));
                    uint32_t spa, dpa;

                    if (run < 1) {
                        run = 1;
                    }
                    if (!mbx2d_xlat(&sc, sva, &spa) || !mbx2d_xlat(&dc, dva, &dpa)) {
                        x += run;
                        continue;
                    }
                    const uint8_t *spb = dram + (spa - 0x08000000u);
                    uint8_t *dpb = dram + (dpa - 0x08000000u);
                    if (sbpp == 4 && dbpp == 4) {
                        /* alpha 0x00600000 is fs = ONE, fd = ZERO: the
                         * source is copied over the destination, which is
                         * what the wallpaper layer needs.  A plain copy is
                         * a lot cheaper than the per-pixel blend. */
                        if (rop == 0xccccu &&
                            (!blend || (alpha & 0x0ff00000u) == 0x00600000u)) {
                            memcpy(dpb, spb, (size_t)run * 4);
                        } else {
                            const uint32_t *sp = (const uint32_t *)spb;
                            uint32_t *dp = (uint32_t *)dpb;
                            if (rop == 0xccccu) {
#if defined(__ARM_NEON__) || defined(__ARM_NEON)
                                if ((alpha & 0x0ff00000u) == 0x09100000u &&
                                    !(dp > sp && dp < sp + run) &&
                                    !(sp > dp && sp < dp + run)) {
                                    mbx2d_blend_over_run((uint8_t *)dp,
                                                         (const uint8_t *)sp,
                                                         run);
                                } else
#endif
                                for (int i = 0; i < run; i++) {
                                    dp[i] = mbx2d_blend_px(sp[i], dp[i], alpha);
                                }
                            } else if (rop == 0xeaeau) {
                                for (int i = 0; i < run; i++) {
                                    dp[i] |= sp[i] & pat;
                                }
                            } else {
                                for (int i = 0; i < run; i++) {
                                    dp[i] = sp[i] & pat;
                                }
                            }
                        }
                    } else if (sbpp == 2 && dbpp == 2) {
                        memcpy(dpb, spb, (size_t)run * 2);
                    } else if (sbpp == 2 && dbpp == 4) {
                        const uint16_t *sp = (const uint16_t *)spb;
                        uint32_t *dp = (uint32_t *)dpb;
                        if (blend) {
                            for (int i = 0; i < run; i++) {
                                dp[i] = mbx2d_blend_px(
                                    mbx2d_rgb565_to_argb(sp[i]), dp[i], alpha);
                            }
                        } else {
                            for (int i = 0; i < run; i++) {
                                dp[i] = mbx2d_rgb565_to_argb(sp[i]);
                            }
                        }
                    }
                    x += run;
                }
            }
            return;
        }
        for (int y = y0; y < y1; y++) {
            unsigned v = (turn == 2 || turn == 3) ? dy2 - 1 - y : y - dy1;
            uint32_t drow_va = s->d2.dst_va + (uint32_t)y * dst_stride;
            for (int x = x0; x < x1; x++) {
                unsigned u = (turn == 1 || turn == 2) ? dx2 - 1 - x : x - dx1;
                uint32_t sx = sx0 + (((turn & 1 ? v : u) * sx_step) >> 5);
                uint32_t sy = sy0 + (((turn & 1 ? u : v) * sy_step) >> 5);
                uint32_t srow_va = s->d2.src_va + sy * src_stride;
                uint32_t spa, dpa;
                if (!mbx2d_xlat(&sc, srow_va + sx * sbpp, &spa) ||
                    !mbx2d_xlat(&dc, drow_va + (uint32_t)x * dbpp, &dpa)) {
                    continue;
                }
                if (sbpp == 4 && dbpp == 4) {
                    uint32_t sp = likely(dram) ?
                        ldl_le_p(dram + (spa - 0x08000000u)) :
                        address_space_ldl_le(&address_space_memory, spa,
                                             MEMTXATTRS_UNSPECIFIED, NULL);
                    /* Status bar mask passes use ternary raster ops:
                     * C0 = source & pattern, EA = dest | (source & pattern). */
                    uint32_t out = rop == 0xccccu ? sp : sp & pat;
                    if (rop == 0xeaeau) {
                        uint32_t dp = likely(dram) ?
                            ldl_le_p(dram + (dpa - 0x08000000u)) :
                            address_space_ldl_le(&address_space_memory, dpa,
                                                 MEMTXATTRS_UNSPECIFIED, NULL);
                        out |= dp;
                    } else if (blend) {
                        uint32_t dp = likely(dram) ?
                            ldl_le_p(dram + (dpa - 0x08000000u)) :
                            address_space_ldl_le(&address_space_memory, dpa,
                                                 MEMTXATTRS_UNSPECIFIED, NULL);
                        out = mbx2d_blend_px(sp, dp, alpha);
                    }
                    if (likely(dram)) {
                        stl_le_p(dram + (dpa - 0x08000000u), out);
                    } else {
                        address_space_stl_le(&address_space_memory, dpa, out,
                                             MEMTXATTRS_UNSPECIFIED, NULL);
                    }
                } else if (sbpp == 2 && dbpp == 2) {
                    uint16_t sp = likely(dram) ?
                        lduw_le_p(dram + (spa - 0x08000000u)) :
                        address_space_lduw_le(&address_space_memory, spa,
                                              MEMTXATTRS_UNSPECIFIED, NULL);
                    if (likely(dram)) {
                        stw_le_p(dram + (dpa - 0x08000000u), sp);
                    } else {
                        address_space_stw_le(&address_space_memory, dpa, sp,
                                             MEMTXATTRS_UNSPECIFIED, NULL);
                    }
                } else if (sbpp == 2 && dbpp == 4) {
                    uint16_t sv = likely(dram) ?
                        lduw_le_p(dram + (spa - 0x08000000u)) :
                        address_space_lduw_le(&address_space_memory, spa,
                                              MEMTXATTRS_UNSPECIFIED, NULL);
                    uint32_t sp = mbx2d_rgb565_to_argb(sv);
                    if (blend) {
                        uint32_t dp = likely(dram) ?
                            ldl_le_p(dram + (dpa - 0x08000000u)) :
                            address_space_ldl_le(&address_space_memory, dpa,
                                                 MEMTXATTRS_UNSPECIFIED, NULL);
                        sp = mbx2d_blend_px(sp, dp, alpha);
                    }
                    if (likely(dram)) {
                        stl_le_p(dram + (dpa - 0x08000000u), sp);
                    } else {
                        address_space_stl_le(&address_space_memory, dpa, sp,
                                             MEMTXATTRS_UNSPECIFIED, NULL);
                    }
                }
            }
        }
    } else if (s->d2.unk_logs++ < 16) {
        fprintf(stderr, "[nano7-mbx] 2D unhandled BLT hdr=0x%08x col=0x%08x "
                "tl=0x%08x br=0x%08x\n", hdr, s->d2.blt_col, s->d2.blt_tl,
                blt_br);
    }
}

static void mbx2d_word(Nano7MbxState *s, uint32_t v)
{
    switch (s->d2.state) {
    case 1: s->d2.src_va = v; s->d2.state = 0; return;
    case 2: s->d2.dst_va = v; s->d2.state = 0; return;
    case 3: s->d2.alpha = v; s->d2.state = 0; return;
    case 4:
        s->d2.clip_y1 = v & 0xffffu;
        s->d2.clip_y2 = v >> 16;
        s->d2.state = 5;
        return;
    case 5:
        s->d2.clip_x1 = v & 0xffffu;
        s->d2.clip_x2 = v >> 16;
        s->d2.state = 0;
        return;
    case 6: s->d2.state = 0; return; /* mask_va */
    case 7: s->d2.blt_col = v; s->d2.state = 8; return;
    case 8: s->d2.blt_tl = v; s->d2.state = 9; return;
    case 9: mbx2d_exec(s, v); s->d2.state = 0; return;
    default: break;
    }

    uint32_t top = v & 0xf0000000u;
    if (top == 0x70000000u || top == 0xf0000000u) {
        return;
    } else if ((v & 0xfc000000u) == 0x94000000u) {
        s->d2.src_hdr = v;
        s->d2.state = 1;
    } else if ((v & 0xe0000000u) == 0xa0000000u) {
        s->d2.dst_hdr = v;
        s->d2.state = 2;
    } else if (top == 0x30000000u) {
        s->d2.src_off = v;
    } else if (top == 0x60000000u) {
        s->d2.scale = v;
    } else if (v == 0x20000004u) {
        s->d2.state = 3;
    } else if (v == 0x00000001u) {
        s->d2.state = 4;
    } else if (top == 0xc0000000u) {
        s->d2.state = 6;
    } else if (top == 0x80000000u) {
        s->d2.blt_hdr = v;
        s->d2.state = 7;
    } else if (s->d2.unk_logs++ < 16) {
        fprintf(stderr, "[nano7-mbx] 2D unknown cmd 0x%08x pc=0x%08x\n", v,
                current_cpu ? ARM_CPU(current_cpu)->env.regs[15] : 0);
    }
}

bool nano7_mbx_w5_fast(uint32_t v)
{
    Nano7MbxState *s = mbx_singleton;

    if (!s || !s->nano6_w5_sync || s->trace) {
        return false;
    }
    if (v == 0x70000000u && s->sync_left[1] == 1) {
        return false;   /* final sync barrier word raises IRQ under BQL */
    }
    mbx2d_word(s, v);
    if (v == 0xf0000000u) {
        s->sync_left[1] = 6;
    } else if (v == 0x70000000u && s->sync_left[1]) {
        s->sync_left[1]--;
    } else {
        s->sync_left[1] = 0;
    }
    return true;
}

bool nano7_mbx_status_fast(uint32_t *v)
{
    Nano7MbxState *s = mbx_singleton;

    if (!s || s->trace) {
        return false;
    }
    *v = qatomic_read(&s->core[MBX_STATUS]);
    return true;
}

static void mbx_core_reset(Nano7MbxState *s)
{
    memset(s->core, 0, sizeof(s->core));
    memset(s->sync_left, 0, sizeof(s->sync_left));
    memset(&s->d2, 0, sizeof(s->d2));
    if (s->r) {
        mbxr_reset(s->r);
    }
    s->core[0xf00 / 4] = 0x01020003;
    s->core[0xf10 / 4] = 0x00010500;
    /* +0xff0..+0xffc stay 0: the driver (RAM 0x0813f574) ORs their low
     * bytes into a PrimeCell ID and, on 0xb105f00d, wants a part number
     * 0x910/0x930 at +0xfe0/+0xfe4. The device takes the +0xf00 branch
     * instead (snap6 RAM, GPU descriptor 0x0995a50c: gen 2, rev 3, 1.5). */
    /* interrupt enable as the driver's init 0x0812b90c leaves it: the
     * snapshot resumes after that init, and the IRQ 53 handler 0x08191de4
     * only saves/restores +0x130 around its acks */
    s->core[MBX_ENABLE] = 0x8775;
    /* MMU: the driver init 0x084850e4 wrote the physical addresses of its
     * eight page tables (object 0x099655f4: 0x0995c000 + n * 4 KB, snap6)
     * to +0x1000.. before T0; the renderer translates GPU addresses with
     * them (Session 32). A cold boot rewrites them. */
    for (unsigned i = 0; i < 8; i++) {
        s->core[(0x1000 >> 2) + i] = 0x0995c000 + 0x1000 * i;
    }
    mbx_update_irq(s);
}

static void mbx_reset(DeviceState *dev)
{
    Nano7MbxState *s = NANO7_MBX(dev);
    unsigned i;

    memset(s->plane, 0, sizeof(s->plane));
    for (i = 0; i < 3; i++) {
        s->plane[i][0] = 2; /* disabled/idle shutdown acknowledgement */
    }
    s->plane[2][0x40 / 4] = 1; /* video output ready */
    mbx_core_reset(s);
}

static uint64_t mbx_read(void *opaque, hwaddr off, unsigned size)
{
    Nano7MbxWindow *w = opaque;
    Nano7MbxState *s = w->s;

    if (w->index < 3) {
        return s->plane[w->index][off / 4];
    }
    if (w->index == 3) {
        return s->core[off / 4];
    }
    return 0; /* write-only FIFO apertures */
}

static void mbx_write(void *opaque, hwaddr off, uint64_t value,
                      unsigned size)
{
    Nano7MbxWindow *w = opaque;
    Nano7MbxState *s = w->s;
    uint32_t v = value;
    unsigned n = off / 4;

    if (s->trace && s->trace_n++ < 200000) {
        fprintf(stderr, "[nano7-mbx] W%u +0x%05x = 0x%08x pc=0x%08x\n",
                w->index, (unsigned)off, v,
                current_cpu ? ARM_CPU(current_cpu)->env.regs[15] : 0);
    }

    if (w->index < 3) {
        s->plane[w->index][n] = v;
        if (!off) {
            /* Enabled has bit0, disabled acknowledges with bit1. */
            s->plane[w->index][n] = (v & ~2u) | ((v & 1) ? 0 : 2);
        } else if (w->index == 0 && off == 8 && (v & 1)) {
            /* TODO: scale/crop pixels using +0x28..+0x34 and plane state. */
            s->plane[0][n] = v & ~1u;
        }
        return;
    }
    if (w->index >= 4) {
        unsigned fifo = w->index - 4;

        /* All addresses in each aperture feed the same stream. */
        /* TA scene stream (Session 31): batches into W4, each committed
         * by a doorbell word 1 to W6 (0x08180b10); the scene ends with the
         * end-of-list control word 0xf0000000 (other 0xf....... words carry
         * flags and are followed by more data). The hardware then reports
         * TA done (bit 5) and, chaining the render itself for a plain
         * frame, render done (bit 4: the handler 0x08191e64 marks the slot
         * rendered = state 3 and wakes ctx+0x2c). The fence 0x08192194
         * writes the same word with no scene armed and waits for bit 4. */
        if (fifo == 0) {
            s->w4_words++;
            mbxr_fifo_word(s->r, v);
        } else if (fifo == 1 && s->nano6_w5_sync) {
            mbx2d_word(s, v);
        } else if (fifo == 2) {
            s->w6_doorbells++;
            mbxr_doorbell(s->r, v);
        }
        if (fifo == 0 && v == 0xf0000000) {
            s->ta_end = true;
            nano7_timer_mod(s->ta_timer, nano7_now_ns() + MBX_TA_NS);
        }
        if (v == 0xf0000000) {
            s->sync_left[fifo] = 6;
        } else if (v == 0x70000000 && s->sync_left[fifo]) {
            if (!--s->sync_left[fifo]) {
                /* Draft barrier completion: tiled + callback notification.
                 * TODO: confirm command event encoding from hardware traces.
                 * On nano 6 the W5 (fifo 1) sync reports only bit 10: bit 5
                 * is the TA parameter overflow whose handler dereferences a
                 * work object the W5 barrier never supplies (0x081e12e2 ->
                 * data abort -> 0x081874b4 reset). W4, W6 and nano 7 keep
                 * the 0x420 draft event. */
                s->core[MBX_STATUS] |=
                    (s->nano6_w5_sync && fifo == 1) ? 0x400 : 0x420;
                mbx_update_irq(s);
            }
        } else {
            s->sync_left[fifo] = 0;
            /* TODO: decode MBX command packets, tile and rasterize. */
        }
        return;
    }
    switch (off) {
    case 0x80:
        if (v & 0x111) {
            mbx_core_reset(s);
        }
        s->core[n] = v;
        break;
    case 0x12c:
        /* software-settable events: the driver writes 1 (wake-up IRQ,
         * 0x083f1e8c) or 0x20 (fake TA done, 0x0812c37a) */
        s->core[MBX_STATUS] |= v & 0xffff;
        break;
    case 0x680:
        /* render start: the last of the job's register pairs (+0x608..+0x860:
         * parameter base, target address, size, stride), which the scheduler
         * 0x0813645a writes via 0x083f1a88. +0x6ec comes before them and only
         * says which parameter buffer: a render started there still has the
         * registers of the job before, and draws into its target. Completion
         * = bits 2|3 and 6 together (0x08148c48 frees the render slot, sets
         * ctx+0x30) */
        if (mbx3d_trace) {
            fprintf(stderr, "[nano6-3d] t=%.3f render job target=%08x "
                    "size=%08x stride=%08x pbe=%08x\n",
                    nano7_now_ns() / 1e9, s->core[0x65c / 4],
                    s->core[0x654 / 4], s->core[0x660 / 4],
                    s->core[0x650 / 4]);
        }
        s->core[n] = v & ~1u;
        if (v & 1) {
            mbxr_render(s->r, s->core);
            nano7_timer_mod(s->job_timer, nano7_now_ns() + mbx_job_ns(s));
        }
        break;
    case 0x800:
        /* TA start (scene begin, 0x0812c394) */
        s->core[n] = v & ~1u;
        if (v & 1) {
            s->ta_armed = true;
            mbxr_scene_begin(s->r);
            s->scenes++;
        }
        break;
    case 0xf00:
    case 0xf10:
    case 0xff0 ... 0xffc:
        return; /* status and identification are read-only */
    case 0x134:
        s->core[MBX_STATUS] &= ~(v & 0xffff);
        break;
    case 0x808:
        s->core[n] = v & ~1u;
        if (v & 1) {
            /* stop the TA (parameter memory full): 0x08195e50 polls bit 4,
             * then starts the render with the register pairs (+0x680) */
            s->core[MBX_STATUS] |= 0x10;
        }
        break;
    case 0x838:
        /* Transfer job (+0x824 source, +0x828/+0x82c size, +0x83c target,
         * written by the pair worker 0x083f1a88): the caller 0x080b7eb4
         * polls status bit 6 with that interrupt masked (Session 27).
         * Completes at once; no pixels are moved. */
        s->core[n] = v & ~1u;
        if (v & 1) {
            s->core[MBX_STATUS] |= 0x40;
        }
        break;
    case 0x814:
    case 0x818:
    case 0x81c:
        /* TA context of slot +0x810 (0/1; slot 1 while another surface has
         * slot 0): reset (0x0812ea40, 0x080b2402), store (0x08131b8c,
         * 0x080b23c0), load (0x0813175c). All of them poll the word that
         * the IRQ 53 handler sets on status bit 8, whatever the slot, 0.5 s
         * at most; the GL flush asserts on a timeout and the OS restarts.
         * Completes at once. */
        s->core[n] = v & ~1u;
        if (v & 1) {
            s->core[MBX_STATUS] |= 0x100;
        }
        break;
    case 0x1020:
        /* Draft handshake: status mirrors translation enable; invalidation
         * completes immediately and bit8 self-clears. No DMA translation yet. */
        s->core[MBX_MMU] = (v & ~0x10100u) | ((v & 1) << 16);
        break;
    default:
        /* Includes eight MMU roots, pipeline configuration and job pointer.
         * The CPU worker writes (offset,value) pairs, +0x680 last. */
        s->core[n] = v;
        break;
    }
    mbx_update_irq(s);
}

static const MemoryRegionOps mbx_ops = {
    .read = mbx_read,
    .write = mbx_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
    .valid = { .min_access_size = 4, .max_access_size = 4 },
    .impl = { .min_access_size = 4, .max_access_size = 4 },
};

static int mbx_post_load(void *opaque, int version_id)
{
    Nano7MbxState *s = opaque;

    if (!s->r_loaded) {
        mbxr_reset(s->r);       /* older state without the renderer */
    }
    s->r_loaded = false;
    mbx_update_irq(s);
    return 0;
}

static bool mbx_renderer_needed(void *opaque)
{
    return true;
}

static int mbx_renderer_post_load(void *opaque, int version_id)
{
    ((Nano7MbxState *)opaque)->r_loaded = true;
    return 0;
}

/* the renderer's state: without it a state loaded into a fresh process
 * draws nothing until the OS happens to resend its draw state */
static const VMStateDescription vmstate_mbx_renderer = {
    .name = TYPE_NANO7_MBX "/renderer",
    .version_id = 1,
    .minimum_version_id = 1,
    .needed = mbx_renderer_needed,
    .post_load = mbx_renderer_post_load,
    .fields = (const VMStateField[]) {
        VMSTATE_STRUCT_POINTER(r, Nano7MbxState, vmstate_mbxr, MbxR),
        VMSTATE_END_OF_LIST()
    },
};

static const VMStateDescription vmstate_mbx = {
    .name = TYPE_NANO7_MBX,
    .version_id = 1,
    .minimum_version_id = 1,
    .post_load = mbx_post_load,
    .fields = (const VMStateField[]) {
        VMSTATE_UINT32_ARRAY(core, Nano7MbxState, MBX_CORE_WORDS),
        VMSTATE_UINT32_2DARRAY(plane, Nano7MbxState, 3, MBX_PLANE_WORDS),
        VMSTATE_UINT32_ARRAY(sync_left, Nano7MbxState, 3),
        VMSTATE_TIMER_PTR(ta_timer, Nano7MbxState),
        VMSTATE_TIMER_PTR(job_timer, Nano7MbxState),
        VMSTATE_BOOL(ta_armed, Nano7MbxState),
        VMSTATE_BOOL(ta_end, Nano7MbxState),
        VMSTATE_BOOL(render_pending, Nano7MbxState),
        VMSTATE_END_OF_LIST()
    },
    .subsections = (const VMStateDescription * const []) {
        &vmstate_mbx_renderer,
        NULL
    },
};

static void mbx_init(Object *obj)
{
    Nano7MbxState *s = NANO7_MBX(obj);
    unsigned i;

    sysbus_init_irq(SYS_BUS_DEVICE(obj), &s->irq);
    s->trace = getenv("NANO7_MBX_TRACE") != NULL;
    mbx2d_trace = getenv("NANO6_2D_TRACE") != NULL;
    mbx3d_trace = getenv("NANO6_3D_TRACE") != NULL;
    /* The full-screen wallpaper layer of the nano 6 home screen arrives
     * with the alpha control word 0x06000000.  On the device that layer is
     * copied over the frame; skipping it left the home screen black.
     * NANO6_2D_WALLPAPER_COPY=0 restores the old skipping behaviour so the
     * two paths can be compared on the real unit. */
    {
        const char *e = getenv("NANO6_2D_WALLPAPER_COPY");
        mbx2d_copy060 = !e || strcmp(e, "0") != 0;
    }
    mbx_singleton = s;
    s->r = mbxr_new();
    atexit(mbx_summary);
    s->ta_timer = timer_new_ns(QEMU_CLOCK_VIRTUAL, mbx_ta_done, s);
    nano7_clock_track(nano7_clock_vcpu(s->ta_timer), true);
    s->job_timer = timer_new_ns(QEMU_CLOCK_VIRTUAL, mbx_job_done, s);
    nano7_clock_track(nano7_clock_vcpu(s->job_timer), true);
    for (i = 0; i < 7; i++) {
        Nano7MbxWindow *w = &s->window[i];
        g_autofree char *name = g_strdup_printf("nano7.mbx.%u", i);

        w->s = s;
        w->index = i;
        memory_region_init_io(&w->mr, obj, &mbx_ops, w, name,
                              i < 3 ? 0x1000 : i == 3 ? 0x4000 : 0x200000);
        sysbus_init_mmio(SYS_BUS_DEVICE(obj), &w->mr);
    }
    mbx_reset(DEVICE(obj));
}

static void mbx_class_init(ObjectClass *klass, void *data)
{
    DeviceClass *dc = DEVICE_CLASS(klass);

    dc->reset = mbx_reset;
    dc->vmsd = &vmstate_mbx;
    dc->desc = "S5L8740 MBX Lite completion stub";
}

static const TypeInfo mbx_type = {
    .name = TYPE_NANO7_MBX,
    .parent = TYPE_SYS_BUS_DEVICE,
    .instance_size = sizeof(Nano7MbxState),
    .instance_init = mbx_init,
    .class_init = mbx_class_init,
};

static void mbx_register_types(void)
{
    type_register_static(&mbx_type);
}
type_init(mbx_register_types)

void nano7_mbx_stats(MbxrStats *st)
{
    if (mbx_singleton) {
        mbxr_get_stats(mbx_singleton->r, st);
    } else {
        memset(st, 0, sizeof(*st));
    }
}

/*
 * For the stubs of the native-run engine (nano7_nrun.c), which do what
 * mbx_write and mbx_read do for the plain cases. The TA stream: a word that
 * is no control word goes behind the others and ends a barrier. false: every
 * word has to come here (tracing).
 */
bool nano7_mbx_fifo(uint32_t **words, uint32_t **count, uint32_t *max,
                    uint32_t **sync)
{
    Nano7MbxState *s = mbx_singleton;

    if (!s || s->trace) {
        return false;
    }
    mbxr_fifo(s->r, words, count, max);
    *sync = &s->sync_left[0];
    return true;
}

/* The core's registers that only keep their value; NULL: not one. Not the
 * event status either: who polls it waits for a timer, and a call here is
 * where the vCPU runs those that are due. */
uint32_t *nano7_mbx_field(uint32_t off, bool wr)
{
    Nano7MbxState *s = mbx_singleton;

    if (!s || s->trace || off >= sizeof(s->core)) {
        return NULL;
    }
    switch (off) {
    case 0x12c:
        return NULL;
    case 0x080:
    case 0x130:
    case 0x134:
    case 0x680:
    case 0x800:
    case 0x808:
    case 0x814:
    case 0x818:
    case 0x81c:
    case 0x838:
    case 0xf00 ... 0xfff:
    case 0x1020:
        return wr ? NULL : &s->core[off / 4];
    default:
        return &s->core[off / 4];
    }
}

static void mbx_attach(MemoryRegion *parent, qemu_irq irq, bool nano6_w5_sync)
{
    static const hwaddr bases[] = {
        0x39100000, 0x39200000, 0x39300000, 0x3b000000,
        0x3b800000, 0x3ba00000, 0x3bc00000,
    };
    DeviceState *dev = qdev_new(TYPE_NANO7_MBX);
    SysBusDevice *bus = SYS_BUS_DEVICE(dev);
    unsigned i;

    sysbus_realize_and_unref(bus, &error_fatal);
    NANO7_MBX(dev)->nano6_w5_sync = nano6_w5_sync;
    sysbus_connect_irq(bus, 0, irq);
    for (i = 0; i < ARRAY_SIZE(bases); i++) {
        memory_region_add_subregion_overlap(parent, bases[i],
                                           sysbus_mmio_get_region(bus, i), 0);
    }
}

void nano7_mbx_attach(MemoryRegion *parent, qemu_irq irq)
{
    mbx_attach(parent, irq, false);
}

/* nano 6 only: the W5 sync barrier completes with status bit 10 alone
 * (NANO6_MBX_W5_SYNC_400=0 restores the shared 0x420 behaviour). */
void nano7_mbx_attach_nano6(MemoryRegion *parent, qemu_irq irq,
                            bool w5_sync_400)
{
    mbx_attach(parent, irq, w5_sync_400);
}
