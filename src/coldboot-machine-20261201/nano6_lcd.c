/*
 * nano6_lcd.c -- 0x38300000 DSI bridge, 0x38900000 240x240 RGB LCD scan-out
 * controller (2 windows, direct DRAM fast path, backlight dimming, zero-copy
 * desktop fb.shm + iOS IOSurface support), and 0x38501000 auxiliary register
 * of the iPod nano 6G (S5L8723).
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include <math.h>
#include <sys/mman.h>
#include <fcntl.h>
#include "nano6_lcd.h"
#include "nano7_lcd.h"
#include "nano6.h"
#include "nano7_clock.h"
#include "nano7_power.h"
#include "nano7_mbx.h"
#include "nano7_mbxr.h"
#include "nano7_i2s.h"
#include "hw/core/cpu.h"
#include "target/arm/cpu.h"
#include "exec/address-spaces.h"
#include "ui/console.h"
#include "qemu/timer.h"
#include "migration/vmstate.h"

#ifdef NANO_SELF_IOS
#include "nano7_iosapp.h"
#endif

#define LCD_REG_SIZE      0x100
#define DISP_LCD_REG_SIZE 0x2000
#define AUX_REG_SIZE      0x1000
#define LCD_STATUS        0x1c
#define LCD_FIFO          0x40
#define LCD_STATUS_VAL    0x00001003u
#define NANO6_PANEL_W     NANO6_LCD_W
#define NANO6_PANEL_H     NANO6_LCD_H
#define NANO6_DUMP_MAX    64
#define NANO6_DRAM_BASE   0x08000000u
#define NANO6_DRAM_SIZE   (64u * 1024u * 1024u)

uint32_t *(*nano6_lcd_surface)(const uint32_t *fb);

typedef struct Nano6LcdState {
    MemoryRegion mr;
    uint32_t regs[LCD_REG_SIZE / 4];
    uint64_t fifo_writes;
    uint32_t fifo_bytes;
    uint32_t scan[NANO6_PANEL_W * NANO6_PANEL_H];
} Nano6LcdState;

typedef struct Nano6DispLcdState {
    MemoryRegion mr;
    uint32_t regs[DISP_LCD_REG_SIZE / 4];
    QemuConsole *con;
    uint32_t gram[NANO6_PANEL_W * NANO6_PANEL_H]; /* raw scanned-out pixels */
    uint32_t fb[NANO6_PANEL_W * NANO6_PANEL_H];   /* displayed (backlight applied) */
    const uint32_t *direct_src;                   /* direct DRAM w0 fast path */
    bool gram_valid;                              /* true when gram holds latest */
    uint32_t bl_code;
    bool bl_off;
    uint8_t bl_lut[256];
    uint32_t last_hash;
    uint64_t presents, dumps, base_changes;
    char *dump_dir;
    bool attached;
    bool trace;
    bool raw_turn;
    unsigned trace_n;
    /* Desktop shared framebuffer + telemetry */
    Nano6FbShm *shm;
    QEMUTimer *hud_timer;
    bool ui_paused;
    int ui_speed;
    bool ui_muted;
    uint32_t state_seq;
    int64_t hud_t0;
    uint64_t hud_presents0;
    MbxrStats hud_mbx0;
} Nano6DispLcdState;

typedef struct Nano6AuxState {
    MemoryRegion mr;
    uint32_t regs[AUX_REG_SIZE / 4];
} Nano6AuxState;

static Nano6LcdState nano6_lcd_state;
static Nano6DispLcdState nano6_disp_lcd_state;
static Nano6AuxState nano6_aux_state;
static bool nano6_lcd_trace;

static inline uint32_t nano6_cur_pc(void)
{
    return current_cpu ? ARM_CPU(current_cpu)->env.regs[15] : 0;
}

static uint8_t *nano6_lcd_dram_ptr(void)
{
    static uint8_t *ram;

    if (!ram) {
        hwaddr xlat = 0, len = NANO6_DRAM_SIZE;
        MemoryRegion *mr;

        RCU_READ_LOCK_GUARD();
        mr = address_space_translate(&address_space_memory, NANO6_DRAM_BASE,
                                     &xlat, &len, false,
                                     MEMTXATTRS_UNSPECIFIED);
        if (mr && memory_region_is_ram(mr) && len >= NANO6_DRAM_SIZE) {
            ram = (uint8_t *)memory_region_get_ram_ptr(mr) + xlat;
        }
    }
    return ram;
}

static inline uint32_t nano6_rgb565_to_xrgb(uint16_t v)
{
    uint32_t r = (v >> 11) & 0x1f;
    uint32_t g = (v >> 5) & 0x3f;
    uint32_t b = v & 0x1f;
    return 0xff000000u | ((r << 3 | r >> 2) << 16) |
           ((g << 2 | g >> 4) << 8) | (b << 3 | b >> 2);
}

static inline uint32_t div255(uint32_t x)
{
    uint32_t t = x + 128u;
    return (t + (t >> 8)) >> 8;
}

static inline uint32_t blend_over(uint32_t dst, uint32_t src, uint32_t galpha)
{
    uint32_t a = div255((src >> 24) * galpha);
    if (a == 0) {
        return dst;
    }
    if (a == 255) {
        return 0xff000000u | (src & 0xffffffu);
    }
    uint32_t ia = 255u - a;
    uint32_t r = div255(((src >> 16) & 0xffu) * a + ((dst >> 16) & 0xffu) * ia);
    uint32_t g = div255(((src >> 8) & 0xffu) * a + ((dst >> 8) & 0xffu) * ia);
    uint32_t b = div255((src & 0xffu) * a + (dst & 0xffu) * ia);
    return 0xff000000u | (r << 16) | (g << 8) | b;
}

static void nano6_disp_lcd_window(Nano6DispLcdState *s, int w)
{
    uint32_t *r = &s->regs[(0x20 + 0x20 * w) / 4];
    uint32_t ctl = r[0], base = r[1] & 0x7fffffffu, stride = r[2] & 0xfffu;
    uint32_t sx = (r[3] >> 16) & 0x7ffu, sy = r[3] & 0x7ffu;
    uint32_t ww = (r[4] >> 16) & 0x1ffu, wh = r[4] & 0x1ffu;
    uint32_t dx = r[5] >> 16, dy = r[5] & 0xffffu;
    uint32_t fmt = (ctl >> 8) & 0xfu, galpha = ctl & 0xffu;
    unsigned bpp = fmt == 4 ? 2 : 4;
    /* nano 6's physical panel is mounted 90 deg rotated relative to upright
     * (osos sets ctl bits 23:22 = 1 for upright UI); subtract 1 unless raw. */
    unsigned turn = s->raw_turn ? ((ctl >> 22) & 3u)
                                : ((((ctl >> 22) & 3u) + 3u) & 3u);
    uint8_t *dram = nano6_lcd_dram_ptr();
    const uint8_t *src_base = NULL;
    uint8_t row_buf[NANO6_PANEL_W * 4];

    if ((fmt != 4 && fmt != 7) || !base || !stride || !ww || !wh) {
        return;
    }
    if (turn & 1) {
        uint32_t t = dx;
        dx = dy;
        dy = t;
    }
    if (dx >= NANO6_PANEL_W || dy >= NANO6_PANEL_H) {
        return;
    }
    if (ww > NANO6_PANEL_W - dx) {
        ww = NANO6_PANEL_W - dx;
    }
    if (wh > NANO6_PANEL_H - dy) {
        wh = NANO6_PANEL_H - dy;
    }

    if (dram && base >= NANO6_DRAM_BASE) {
        uint64_t off0 = (uint64_t)(base - NANO6_DRAM_BASE) +
                        (uint64_t)(sy * stride + sx) * bpp;
        uint64_t span = (uint64_t)((wh - 1) * stride + ww) * bpp;
        if (off0 + span <= NANO6_DRAM_SIZE) {
            src_base = dram + off0;
        }
    }

    uint32_t *dst_fb = s->gram;
    size_t row_stride = (size_t)stride * bpp;

    for (unsigned y = 0; y < wh; y++) {
        const uint8_t *row;
        if (src_base) {
            row = src_base + (size_t)y * row_stride;
        } else {
            address_space_read(&address_space_memory,
                               base + ((sy + y) * stride + sx) * bpp,
                               MEMTXATTRS_UNSPECIFIED, row_buf, ww * bpp);
            row = row_buf;
        }

        unsigned v = dy + y;
        if (turn == 0) {
            uint32_t *o = dst_fb + v * NANO6_PANEL_W + dx;
            if (w == 0) {
                if (fmt == 7) {
                    const uint32_t *sp = (const uint32_t *)row;
                    for (unsigned x = 0; x < ww; x++) {
                        o[x] = 0xff000000u | (sp[x] & 0xffffffu);
                    }
                } else {
                    const uint16_t *sp = (const uint16_t *)row;
                    for (unsigned x = 0; x < ww; x++) {
                        o[x] = nano6_rgb565_to_xrgb(sp[x]);
                    }
                }
            } else if (galpha) {
                if (fmt == 7) {
                    const uint32_t *sp = (const uint32_t *)row;
                    for (unsigned x = 0; x < ww; x++) {
                        uint32_t p = sp[x];
                        if (p >> 24) {
                            o[x] = blend_over(o[x], p, galpha);
                        }
                    }
                } else {
                    const uint16_t *sp = (const uint16_t *)row;
                    for (unsigned x = 0; x < ww; x++) {
                        o[x] = blend_over(o[x], nano6_rgb565_to_xrgb(sp[x]),
                                          galpha);
                    }
                }
            }
        } else {
            for (unsigned x = 0; x < ww; x++) {
                uint32_t p = (fmt == 4) ?
                             nano6_rgb565_to_xrgb(lduw_le_p(row + x * 2)) :
                             ldl_le_p(row + x * 4);
                unsigned u = dx + x;
                uint32_t *o = &dst_fb[
                    turn == 1 ? (NANO6_PANEL_H - 1 - u) * NANO6_PANEL_W + v :
                    turn == 2 ? (NANO6_PANEL_H - 1 - v) * NANO6_PANEL_W +
                                (NANO6_PANEL_W - 1 - u) :
                                u * NANO6_PANEL_W + (NANO6_PANEL_W - 1 - v)];
                if (w == 0) {
                    *o = 0xff000000u | (p & 0xffffffu);
                } else if (galpha) {
                    *o = blend_over(*o, p, galpha);
                }
            }
        }
    }
}

static void nano6_disp_lcd_dump_ppm(Nano6DispLcdState *s, uint32_t hash,
                                    uint32_t nonblack)
{
    g_autofree char *path = NULL;
    FILE *f;
    uint8_t rgb[NANO6_PANEL_W * 3];

    if (!s->dump_dir || s->dumps >= NANO6_DUMP_MAX) {
        return;
    }
    path = g_strdup_printf("%s/frame-%05" PRIu64 ".ppm", s->dump_dir, s->dumps);
    f = fopen(path, "wb");
    if (!f) {
        return;
    }
    fprintf(f, "P6\n%d %d\n255\n", NANO6_PANEL_W, NANO6_PANEL_H);
    for (unsigned y = 0; y < NANO6_PANEL_H; y++) {
        for (unsigned x = 0; x < NANO6_PANEL_W; x++) {
            uint32_t p = s->fb[y * NANO6_PANEL_W + x];
            rgb[x * 3 + 0] = (p >> 16) & 0xff;
            rgb[x * 3 + 1] = (p >> 8) & 0xff;
            rgb[x * 3 + 2] = p & 0xff;
        }
        fwrite(rgb, 1, sizeof(rgb), f);
    }
    fclose(f);
    fprintf(stderr, "[nano6-disp-lcd] dumped %s (nonblack=%u/%u hash=0x%08x)\n",
            path, nonblack, NANO6_PANEL_W * NANO6_PANEL_H, hash);
    s->dumps++;
}

static void nano6_lcd_apply_backlight_from(Nano6DispLcdState *s,
                                           const uint32_t *src)
{
    const unsigned n = NANO6_PANEL_W * NANO6_PANEL_H;

    if (s->bl_off) {
        for (unsigned i = 0; i < n; i++) {
            s->fb[i] = 0xff000000u;
        }
    } else if (s->bl_code >= 0x180u) {
#if defined(__ARM_NEON__) || defined(__ARM_NEON)
        const uint32x4_t amask = vdupq_n_u32(0xff000000u);
        for (unsigned i = 0; i < n; i += 16) {
            vst1q_u32(s->fb + i, vorrq_u32(vld1q_u32(src + i), amask));
            vst1q_u32(s->fb + i + 4, vorrq_u32(vld1q_u32(src + i + 4), amask));
            vst1q_u32(s->fb + i + 8, vorrq_u32(vld1q_u32(src + i + 8), amask));
            vst1q_u32(s->fb + i + 12, vorrq_u32(vld1q_u32(src + i + 12), amask));
        }
#else
        for (unsigned i = 0; i < n; i++) {
            s->fb[i] = 0xff000000u | (src[i] & 0xffffffu);
        }
#endif
    } else {
        const uint8_t *lut = s->bl_lut;
#if defined(__ARM_NEON__) || defined(__ARM_NEON)
        if (nano_lcd_scale(s->fb, src, n, lut, 255)) {
            return;
        }
#endif
        for (unsigned i = 0; i < n; i++) {
            uint32_t p = src[i];
            s->fb[i] = 0xff000000u |
                       ((uint32_t)lut[(p >> 16) & 0xffu] << 16) |
                       ((uint32_t)lut[(p >> 8) & 0xffu] << 8) |
                       (uint32_t)lut[p & 0xffu];
        }
    }
}

static void nano6_lcd_apply_backlight(Nano6DispLcdState *s)
{
    const uint32_t *src = s->gram_valid ? s->gram
                        : (s->direct_src ? s->direct_src : s->gram);
    nano6_lcd_apply_backlight_from(s, src);
}

static void nano6_lcd_publish_shm_meta(Nano6DispLcdState *s)
{
    Nano6FbShm *m = s->shm;
    uint32_t flags;

    if (!m) {
        return;
    }
    flags = (!s->bl_off ? NANO6_FBSHM_FLAG_BACKLIGHT : 0u) |
            (s->ui_paused ? NANO6_FBSHM_FLAG_PAUSED : 0u) |
            (s->ui_muted ? NANO6_FBSHM_FLAG_MUTED : 0u);
    m->flags = flags;
    m->speed = s->ui_paused ? 0u : (uint32_t)MAX(s->ui_speed, 1);
    m->profile = nano7_power_profile();
    m->cpu_mhz = (float)nano7_power_cpu_mhz();
    m->gpu_mhz = (float)nano7_power_gpu_mhz();
    m->temp_c = (float)nano7_power_temp();
    m->lcd_presents = (uint32_t)s->presents;
    m->state_seq = s->state_seq;
}

static void nano6_lcd_push_frame(Nano6DispLcdState *s)
{
    if (s->con) {
        dpy_gfx_update_full(s->con);
    }
    if (s->shm) {
        Nano6FbShm *m = s->shm;
        uint32_t seq = __atomic_load_n(&m->seq, __ATOMIC_RELAXED);
        __atomic_store_n(&m->seq, seq + 1, __ATOMIC_RELEASE);
        memcpy(m->pixels, s->fb, sizeof(s->fb));
        nano6_lcd_publish_shm_meta(s);
        __atomic_store_n(&m->seq, seq + 2, __ATOMIC_RELEASE);
    }
#ifdef NANO_SELF_IOS
    if (nano6_lcd_surface) {
        uint32_t *surf = nano6_lcd_surface(s->fb);
        if (surf) {
            memcpy(surf, s->fb, sizeof(s->fb));
        }
    }
    nano_ios_guest_frame_sized(s->fb, NANO6_PANEL_W, NANO6_PANEL_H);
#endif
}

static void nano6_disp_lcd_present(const char *reason)
{
    Nano6DispLcdState *s = &nano6_disp_lcd_state;
    uint32_t en = s->regs[0x04 / 4];
    bool full_w0 = false;

    if (!s->attached) {
        return;
    }
    if (en == (1u << 4)) {
        uint32_t *r = &s->regs[0x20 / 4];
        uint32_t ctl = r[0], base = r[1] & 0x7fffffffu, stride = r[2] & 0xfffu;
        uint32_t fmt = (ctl >> 8) & 0xfu;
        uint32_t ww = (r[4] >> 16) & 0x1ffu, wh = r[4] & 0x1ffu;
        unsigned turn = s->raw_turn ? ((ctl >> 22) & 3u)
                                    : ((((ctl >> 22) & 3u) + 3u) & 3u);
        uint8_t *dram = nano6_lcd_dram_ptr();

        if (fmt == 7 && turn == 0 && stride == NANO6_PANEL_W &&
            r[3] == 0 && r[5] == 0 &&
            ww >= NANO6_PANEL_W && wh >= NANO6_PANEL_H &&
            dram && base >= NANO6_DRAM_BASE) {
            uint64_t off0 = (uint64_t)(base - NANO6_DRAM_BASE);
            if (off0 + sizeof(s->fb) <= NANO6_DRAM_SIZE) {
                s->direct_src = (const uint32_t *)(dram + off0);
                s->gram_valid = false;
                s->presents++;
                nano6_lcd_apply_backlight_from(s, s->direct_src);
                nano6_lcd_push_frame(s);
                goto trace_present;
            }
        }
    }
    if (en & (1u << 4)) {
        uint32_t *r = &s->regs[0x20 / 4];
        uint32_t fmt = (r[0] >> 8) & 0xfu;
        uint32_t ww = (r[4] >> 16) & 0x1ffu, wh = r[4] & 0x1ffu;
        full_w0 = (fmt == 4 || fmt == 7) && (r[1] & 0x7fffffffu) &&
                  (r[2] & 0xfffu) && r[5] == 0 &&
                  ww >= NANO6_PANEL_W && wh >= NANO6_PANEL_H;
    }
    if (!full_w0) {
        memset(s->gram, 0, sizeof(s->gram));
    }
    if (en & (1u << 4)) {
        nano6_disp_lcd_window(s, 0);
    }
    if (en & (1u << 5)) {
        nano6_disp_lcd_window(s, 1);
    }
    s->direct_src = NULL;
    s->gram_valid = true;
    s->presents++;
    nano6_lcd_apply_backlight_from(s, s->gram);
    nano6_lcd_push_frame(s);

trace_present:

    if (s->trace || s->dump_dir || s->presents <= 3) {
        uint32_t hash = 2166136261u, nonblack = 0;
        for (unsigned i = 0; i < NANO6_PANEL_W * NANO6_PANEL_H; i++) {
            uint32_t p = s->fb[i] & 0xffffffu;
            if (p) {
                nonblack++;
            }
            hash = (hash ^ p) * 16777619u;
        }
        fprintf(stderr, "[nano6-disp-lcd] present #%" PRIu64 " (%s) t=%.3fs "
                "en=0x%08x w0=0x%08x(ctl=0x%08x sz=0x%08x) w1=0x%08x "
                "nonblack=%u hash=0x%08x\n",
                s->presents, reason,
                nano7_now_ns() / 1e9,
                en, s->regs[0x24 / 4], s->regs[0x20 / 4], s->regs[0x30 / 4],
                s->regs[0x44 / 4], nonblack, hash);
        if (s->dump_dir && (hash != s->last_hash || s->dumps == 0)) {
            s->last_hash = hash;
            nano6_disp_lcd_dump_ppm(s, hash, nonblack);
        }
    }
}

/* Read the stock RetailOS volume overlay before backlight scaling. The
 * speaker, the dark surround and both rails distinguish it from ordinary
 * progress bars. Only accept a solid fill followed by an empty track. */
int nano6_lcd_volume_hud(void)
{
    Nano6DispLcdState *s = &nano6_disp_lcd_state;
    const uint32_t *g = s->gram_valid ? s->gram
                      : (s->direct_src ? s->direct_src : s->gram);
    int width = 0;

#define RED(x, y) ((g[(y) * NANO6_PANEL_W + (x)] >> 16) & 255u)
    if (s->bl_off || RED(90, 119) < 245 || RED(110, 105) < 245 ||
        RED(110, 130) < 245 || RED(120, 119) > 75 || RED(90, 105) > 75) {
        return -1;
    }
    for (int x = 64; x <= 176; x += 8) {
        if (RED(x, 170) > 75 || RED(x, 171) < 168 ||
            RED(x, 172) > 100 || RED(x, 181) < 160) {
            return -1;
        }
    }
    /* 32 steps in a 128-pixel bar, with rounded ends. */
    for (int i = 0; i < 32; i++) {
        unsigned pixel = RED(59 + 4 * i, 176);

        if (pixel > 225 && width == i) {
            width++;
        } else if (pixel > 105) {
            return -1;
        }
    }
#undef RED
    return width * 8;
}

void nano6_lcd_set_backlight(unsigned code, bool on)
{
    Nano6DispLcdState *s = &nano6_disp_lcd_state;
    bool off = !on;
    bool changed;

    if (!s->attached) {
        return;
    }
    changed = (s->bl_code != code) || (s->bl_off != off);
    s->bl_code = code;
    s->bl_off = off;
    if (!off && code < 0x180u) {
        double scale = code > 0x64u ?
            pow((double)(code - 0x64u) / (double)(0x180u - 0x64u), 0.55) : 0.08;
        scale = CLAMP(scale, 0.08, 1.0);
        for (int i = 0; i < 256; i++) {
            s->bl_lut[i] = (uint8_t)lrint(i * scale);
        }
    }
    if (s->trace) {
        fprintf(stderr, "[nano6-disp-lcd] backlight t=%.3fs code=0x%x on=%d "
                "changed=%d\n", nano7_now_ns() / 1e9, code, on ? 1 : 0,
                changed ? 1 : 0);
    }
    if (changed) {
        nano6_lcd_apply_backlight(s);
        nano6_lcd_push_frame(s);
    }
}

bool nano6_lcd_is_on(void)
{
    return !nano6_disp_lcd_state.bl_off;
}

void nano6_lcd_refresh(void)
{
    nano6_disp_lcd_present("refresh");
}

void nano6_lcd_set_status(bool paused, int speed, bool muted,
                          bool bump_state_seq)
{
    Nano6DispLcdState *s = &nano6_disp_lcd_state;

    s->ui_paused = paused;
    s->ui_speed = speed;
    s->ui_muted = muted;
    if (bump_state_seq) {
        s->state_seq++;
    }
    if (s->shm) {
        nano6_lcd_publish_shm_meta(s);
    }
}

static void nano6_lcd_hud_tick(void *opaque)
{
    Nano6DispLcdState *s = opaque;
    int64_t now = qemu_clock_get_ns(QEMU_CLOCK_REALTIME);
    double dt = (now - s->hud_t0) / 1e9;
    MbxrStats st;

    if (s->shm && dt > 0.05) {
        nano7_mbx_stats(&st);
        uint64_t dp = s->presents - s->hud_presents0;
        uint64_t df = st.frames - s->hud_mbx0.frames;
        double gpu_cyc = (double)(st.frags - s->hud_mbx0.frags) +
                         (double)(st.vgp_ins - s->hud_mbx0.vgp_ins);
        double gpu_mhz = nano7_power_gpu_mhz();
        double gpu_pct = gpu_mhz > 0 ?
            MIN(100.0, 100.0 * gpu_cyc / (gpu_mhz * 1e6 * dt)) : 0.0;

        s->shm->fps = (float)(MAX(dp, df) / dt);
        s->shm->cpu_pct = (float)(nano7_power_cpu_busy() * 100.0);
        s->shm->gpu_pct = (float)gpu_pct;
        s->ui_muted = nano7_i2s_muted();
        nano6_lcd_publish_shm_meta(s);

        s->hud_t0 = now;
        s->hud_presents0 = s->presents;
        s->hud_mbx0 = st;
    }
    timer_mod(s->hud_timer, qemu_clock_get_ms(QEMU_CLOCK_REALTIME) + 250);
}

static Nano6FbShm *nano6_fbshm_open(const char *path)
{
    size_t len = sizeof(Nano6FbShm);
    int fd;
    Nano6FbShm *m = MAP_FAILED;

    if (!path || !*path) {
        return NULL;
    }
    fd = open(path, O_RDWR | O_CREAT, 0600);
    if (fd >= 0 && ftruncate(fd, (off_t)len) == 0) {
        m = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    }
    if (fd >= 0) {
        close(fd);
    }
    if (m == MAP_FAILED) {
        fprintf(stderr, "[nano6-lcd] fb-shm %s: %s\n", path, strerror(errno));
        return NULL;
    }
    memset(m, 0, len);
    m->version = 1;
    m->width = NANO6_PANEL_W;
    m->height = NANO6_PANEL_H;
    m->flags = NANO6_FBSHM_FLAG_BACKLIGHT;
    m->speed = 1;
    m->profile = -1;
    m->cpu_mhz = 342.0f;
    m->gpu_mhz = 133.0f;
    m->temp_c = 24.0f;
    __atomic_store_n(&m->magic, NANO6_FBSHM_MAGIC, __ATOMIC_RELEASE);
    fprintf(stderr, "[nano6-lcd] fb-shm %s (%zu bytes)\n", path, len);
    return m;
}

static uint64_t nano6_lcd_read(void *opaque, hwaddr off, unsigned size)
{
    Nano6LcdState *s = opaque;
    uint32_t v = 0;

    if (off + size <= LCD_REG_SIZE) {
        if (off == LCD_STATUS) {
            v = LCD_STATUS_VAL;
        } else if (off == 0x30 || off == 0x80) {
            v = 0;
        } else {
            v = s->regs[(off & ~3u) / 4] >> ((off & 3u) * 8);
            if (size == 4) {
                v = s->regs[off / 4];
            }
        }
    }
    if (nano6_lcd_trace) {
        fprintf(stderr, "[nano6-lcd] R%d +0x%03" PRIx64 " -> 0x%08x pc=0x%08x\n",
                size, off, v, nano6_cur_pc());
    }
    return v;
}

static void nano6_lcd_write(void *opaque, hwaddr off, uint64_t val,
                            unsigned size)
{
    Nano6LcdState *s = opaque;
    uint32_t v = (uint32_t)val;
    uint32_t prev = (off < LCD_REG_SIZE) ? s->regs[off / 4] : 0;

    if (off + size <= LCD_REG_SIZE) {
        if (off == LCD_FIFO) {
            s->fifo_writes++;
            /* Disk Mode and EFI use xRGB8888 DMA directly to the panel
             * FIFO. Publish only a complete frame, never a partial pass. */
            if (size == 4 && s->regs[0x74 / 4] == 0x00f000f0) {
                Nano6DispLcdState *d = &nano6_disp_lcd_state;
                unsigned i = s->fifo_bytes / 4;
                unsigned dst = d->raw_turn ? i : (i % 240) * 240 + 239 - i / 240;
                s->scan[dst] = v | 0xff000000u;
                s->fifo_bytes += 4;
                if (s->fifo_bytes == sizeof(s->scan)) {
                    s->fifo_bytes = 0;
                    memcpy(d->gram, s->scan, sizeof(d->gram));
                    d->presents++;
                    nano6_lcd_apply_backlight(d);
                    nano6_lcd_push_frame(d);
                }
            }
        } else if (size == 4) {
            s->regs[off / 4] = v;
        } else {
            uint32_t sh = (off & 3u) * 8;
            uint32_t m = (size == 4 ? 0xffffffffu : ((1u << (size * 8)) - 1u));
            s->regs[(off & ~3u) / 4] =
                (s->regs[(off & ~3u) / 4] & ~(m << sh)) | ((v & m) << sh);
        }
    }
    if (nano6_lcd_trace) {
        fprintf(stderr, "[nano6-lcd] W%d +0x%03" PRIx64 " <- 0x%08x pc=0x%08x\n",
                size, off, v, nano6_cur_pc());
    }
    if (off == 0x80 && (v & 1u) && !(prev & 1u)) {
        nano6_te_on_present();
        nano6_disp_lcd_present("bridge+0x80");
    }
}

static const MemoryRegionOps nano6_lcd_ops = {
    .read = nano6_lcd_read,
    .write = nano6_lcd_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
    .valid = { .min_access_size = 1, .max_access_size = 4 },
};

static uint64_t nano6_disp_lcd_read(void *opaque, hwaddr off, unsigned size)
{
    Nano6DispLcdState *s = opaque;
    uint32_t v = 0;

    if (off + size <= DISP_LCD_REG_SIZE) {
        v = s->regs[off / 4];
    }
    if (s->trace && s->trace_n++ < 2000) {
        fprintf(stderr, "[nano6-disp-lcd] R%d +0x%04" PRIx64 " -> 0x%08x "
                "pc=0x%08x\n", size, off, v, nano6_cur_pc());
    }
    return v;
}

static void nano6_disp_lcd_write(void *opaque, hwaddr off, uint64_t val,
                                 unsigned size)
{
    Nano6DispLcdState *s = opaque;
    uint32_t v = (uint32_t)val;

    if (off + size > DISP_LCD_REG_SIZE) {
        return;
    }
    if ((off == 0x24 || off == 0x44) && s->regs[off / 4] != v &&
        s->base_changes++ < 16 && s->trace) {
        fprintf(stderr, "[nano6-disp-lcd] t=%.3fs pc=0x%08x window %d base -> "
                "0x%08x (ctl=0x%08x en=0x%x)\n",
                nano7_now_ns() / 1e9,
                nano6_cur_pc(), off == 0x44, v, s->regs[(off - 4) / 4],
                (s->regs[0x04 / 4] >> 4) & 3);
    }
    if (off == 0x00) {
        uint32_t old = s->regs[0];
        bool stopped = (old & 2u) != 0;
        if (v & 0x100u) {
            stopped = true;
        }
        if ((v & 1u) && !(old & 1u)) {
            stopped = false;
        }
        v = (v & ~0x102u) | (stopped ? 2u : 0u);
    }
    s->regs[off / 4] = v;
    if (s->trace && s->trace_n++ < 2000 && off != 0x408 && off != 0x40c) {
        fprintf(stderr, "[nano6-disp-lcd] W%d +0x%04" PRIx64 " <- 0x%08x "
                "pc=0x%08x\n", size, off, v, nano6_cur_pc());
    }
}

uint32_t *nano6_disp_lcd_field(uint32_t off, bool wr)
{
    Nano6DispLcdState *s = &nano6_disp_lcd_state;

    if (!s->attached || s->trace || off >= 0x1000 || (off & 3)) {
        return NULL;
    }
    if (wr && off == 0x00) {
        return NULL;
    }
    return &s->regs[off / 4];
}

static const MemoryRegionOps nano6_disp_lcd_ops = {
    .read = nano6_disp_lcd_read,
    .write = nano6_disp_lcd_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
    .valid = { .min_access_size = 4, .max_access_size = 4 },
};

static void nano6_disp_lcd_gfx_update(void *opaque)
{
    Nano6DispLcdState *s = opaque;

    if (s->con) {
        dpy_gfx_update_full(s->con);
    }
}

static const GraphicHwOps nano6_disp_lcd_gfx_ops = {
    .gfx_update = nano6_disp_lcd_gfx_update,
};

static uint64_t nano6_aux_read(void *opaque, hwaddr off, unsigned size)
{
    Nano6AuxState *s = opaque;
    uint32_t v = 0;

    if (off + size <= AUX_REG_SIZE) {
        v = s->regs[off / 4];
    }
    if (nano6_lcd_trace) {
        fprintf(stderr, "[nano6-aux] R%d 0x38501000+0x%03" PRIx64
                " -> 0x%08x pc=0x%08x\n", size, off, v, nano6_cur_pc());
    }
    return v;
}

static void nano6_aux_write(void *opaque, hwaddr off, uint64_t val,
                            unsigned size)
{
    Nano6AuxState *s = opaque;

    if (off + size <= AUX_REG_SIZE) {
        s->regs[off / 4] = (uint32_t)val;
    }
    if (nano6_lcd_trace) {
        fprintf(stderr, "[nano6-aux] W%d 0x38501000+0x%03" PRIx64
                " <- 0x%08x pc=0x%08x\n", size, off, (uint32_t)val,
                nano6_cur_pc());
    }
}

static const MemoryRegionOps nano6_aux_ops = {
    .read = nano6_aux_read,
    .write = nano6_aux_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
    .valid = { .min_access_size = 1, .max_access_size = 4 },
};

static const VMStateDescription vmstate_nano6_lcd = {
    .name = "nano6-lcd",
    .version_id = 1,
    .minimum_version_id = 1,
    .fields = (const VMStateField[]) {
        VMSTATE_UINT32_ARRAY(regs, Nano6LcdState, LCD_REG_SIZE / 4),
        VMSTATE_END_OF_LIST()
    }
};

static int disp_lcd_post_load(void *opaque, int version_id)
{
    Nano6DispLcdState *s = opaque;

    if (!s->bl_off && s->bl_code < 0x180u) {
        nano6_lcd_set_backlight(s->bl_code, true);
    }
    nano6_disp_lcd_present("load");
    return 0;
}

static const VMStateDescription vmstate_nano6_disp_lcd = {
    .name = "nano6-disp-lcd",
    .version_id = 1,
    .minimum_version_id = 1,
    .post_load = disp_lcd_post_load,
    .fields = (const VMStateField[]) {
        VMSTATE_UINT32_ARRAY(regs, Nano6DispLcdState, DISP_LCD_REG_SIZE / 4),
        VMSTATE_UINT32(bl_code, Nano6DispLcdState),
        VMSTATE_BOOL(bl_off, Nano6DispLcdState),
        VMSTATE_END_OF_LIST()
    }
};

static const VMStateDescription vmstate_nano6_aux = {
    .name = "nano6-aux",
    .version_id = 1,
    .minimum_version_id = 1,
    .fields = (const VMStateField[]) {
        VMSTATE_UINT32_ARRAY(regs, Nano6AuxState, AUX_REG_SIZE / 4),
        VMSTATE_END_OF_LIST()
    }
};

void nano6_lcd_reset(void)
{
    memset(nano6_lcd_state.regs, 0, sizeof(nano6_lcd_state.regs));
    nano6_lcd_state.fifo_writes = 0;
    nano6_lcd_state.fifo_bytes = 0;
    memset(nano6_disp_lcd_state.regs, 0, sizeof(nano6_disp_lcd_state.regs));
    memset(nano6_disp_lcd_state.gram, 0, sizeof(nano6_disp_lcd_state.gram));
    memset(nano6_disp_lcd_state.fb, 0, sizeof(nano6_disp_lcd_state.fb));
    nano6_disp_lcd_state.direct_src = NULL;
    nano6_disp_lcd_state.gram_valid = true;
    nano6_disp_lcd_state.bl_code = 0x180u;
    nano6_disp_lcd_state.bl_off = false;
    nano6_disp_lcd_state.last_hash = 0;
}

void nano6_aux_reset(void)
{
    memset(nano6_aux_state.regs, 0, sizeof(nano6_aux_state.regs));
}

void nano6_lcd_attach(MemoryRegion *parent, hwaddr base)
{
    Nano6LcdState *s = &nano6_lcd_state;

    nano6_lcd_trace = getenv("NANO6_LCD_TRACE") != NULL;
    memset(s, 0, sizeof(*s));
    vmstate_register_any(NULL, &vmstate_nano6_lcd, s);
    memory_region_init_io(&s->mr, NULL, &nano6_lcd_ops, s, "nano6.lcd",
                          LCD_REG_SIZE);
    memory_region_add_subregion(parent, base, &s->mr);
}

void nano6_disp_lcd_attach_shm(MemoryRegion *parent, hwaddr base,
                               const char *fb_shm_path)
{
    Nano6DispLcdState *s = &nano6_disp_lcd_state;
    const char *dump = getenv("NANO6_DISP_DUMP");
    const char *raw_turn = getenv("NANO6_LCD_RAW_TURN");
    const char *shm_p = (fb_shm_path && *fb_shm_path) ? fb_shm_path :
                        getenv("NANO6_FB_SHM");

    memset(s, 0, sizeof(*s));
    s->attached = true;
    s->bl_code = 0x180u;
    s->bl_off = false;
    s->ui_speed = 1;
    s->trace = getenv("NANO6_DISP_LCD_TRACE") != NULL;
    s->raw_turn = raw_turn && raw_turn[0] == '1';
    if (dump && *dump) {
        s->dump_dir = g_strdup(dump);
        g_mkdir_with_parents(dump, 0755);
    }
    if (shm_p && *shm_p) {
        s->shm = nano6_fbshm_open(shm_p);
        if (s->shm) {
            s->hud_t0 = qemu_clock_get_ns(QEMU_CLOCK_REALTIME);
            nano7_mbx_stats(&s->hud_mbx0);
            s->hud_timer = timer_new_ms(QEMU_CLOCK_REALTIME,
                                        nano6_lcd_hud_tick, s);
            timer_mod(s->hud_timer,
                      qemu_clock_get_ms(QEMU_CLOCK_REALTIME) + 250);
        }
    }
    vmstate_register_any(NULL, &vmstate_nano6_disp_lcd, s);
    memory_region_init_io(&s->mr, NULL, &nano6_disp_lcd_ops, s,
                          "nano6.disp-lcd", DISP_LCD_REG_SIZE);
    memory_region_add_subregion_overlap(parent, base, &s->mr, 0);
    s->con = graphic_console_init(NULL, 0, &nano6_disp_lcd_gfx_ops, s);
    dpy_gfx_replace_surface(s->con, qemu_create_displaysurface_from(
                                NANO6_PANEL_W, NANO6_PANEL_H, PIXMAN_x8r8g8b8,
                                NANO6_PANEL_W * 4, (uint8_t *)s->fb));
}

void nano6_disp_lcd_attach(MemoryRegion *parent, hwaddr base)
{
    nano6_disp_lcd_attach_shm(parent, base, NULL);
}

void nano6_aux_attach(MemoryRegion *parent, hwaddr base)
{
    Nano6AuxState *s = &nano6_aux_state;

    memset(s, 0, sizeof(*s));
    vmstate_register_any(NULL, &vmstate_nano6_aux, s);
    memory_region_init_io(&s->mr, NULL, &nano6_aux_ops, s, "nano6.aux385",
                          AUX_REG_SIZE);
    memory_region_add_subregion_overlap(parent, base, &s->mr, 1);
}
