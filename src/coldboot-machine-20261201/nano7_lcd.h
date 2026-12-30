/*
 * nano7_lcd.h -- 0x38900000 LCD controller (2 scan-out windows) + panel TE
 * pulse for the iPod nano 7G machine. See nano7_lcd.c.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef NANO7_LCD_HEADER
#define NANO7_LCD_HEADER

#include "exec/memory.h"

#if defined(__ARM_NEON__) || defined(__ARM_NEON)
#include <arm_neon.h>

/* Find a Q15 multiplier that reproduces every entry of the backlight
 * table, caching the last LUT to avoid 510 software divisions per frame on
 * ARMv7. A nonlinear table or an unrepresentable rounding boundary falls
 * back to the scalar path. Both panels have a multiple of eight pixels. */
static inline bool nano_lcd_scale(uint32_t *dst, const uint32_t *src,
                                  unsigned count, const uint8_t *lut,
                                  uint8_t alpha)
{
    static uint8_t cached_lut[256];
    static int cached_gain = -2;
    int lo;

    if (lut[0] || (count & 7)) {
        return false;
    }
    if (cached_gain != -2 && memcmp(cached_lut, lut, 256) == 0) {
        lo = cached_gain;
    } else {
        int hi = 32767;

        lo = 0;
        for (int i = 1; i < 256; i++) {
            int mid = lut[i] * 32768;

            lo = MAX(lo, (mid - 16384 + i - 1) / i);
            hi = MIN(hi, (mid + 16383) / i);
        }
        memcpy(cached_lut, lut, 256);
        cached_gain = (lo <= hi) ? lo : -1;
        lo = cached_gain;
    }
    if (lo < 0) {
        return false;
    }
    if (lo >= 32767 && lut[255] == 255) {
        const uint32x4_t amask = vdupq_n_u32((uint32_t)alpha << 24);
        const uint32x4_t rgbmask = vdupq_n_u32(0x00ffffffu);
        unsigned i = 0;

        for (; i + 16 <= count; i += 16) {
            uint32x4_t a0 = vld1q_u32(src + i);
            uint32x4_t a1 = vld1q_u32(src + i + 4);
            uint32x4_t a2 = vld1q_u32(src + i + 8);
            uint32x4_t a3 = vld1q_u32(src + i + 12);

            vst1q_u32(dst + i, vorrq_u32(vandq_u32(a0, rgbmask), amask));
            vst1q_u32(dst + i + 4, vorrq_u32(vandq_u32(a1, rgbmask), amask));
            vst1q_u32(dst + i + 8, vorrq_u32(vandq_u32(a2, rgbmask), amask));
            vst1q_u32(dst + i + 12, vorrq_u32(vandq_u32(a3, rgbmask), amask));
        }
        for (; i < count; i += 4) {
            uint32x4_t a0 = vld1q_u32(src + i);
            vst1q_u32(dst + i, vorrq_u32(vandq_u32(a0, rgbmask), amask));
        }
        return true;
    }
    int16x8_t gain = vdupq_n_s16(lo);
    uint8x8_t avec = vdup_n_u8(alpha);
    for (unsigned i = 0; i < count; i += 8) {
        uint8x8x4_t v = vld4_u8((const uint8_t *)(src + i));

        for (int c = 0; c < 3; c++) {
            int16x8_t x = vreinterpretq_s16_u16(vmovl_u8(v.val[c]));
            v.val[c] = vreinterpret_u8_s8(vmovn_s16(vqrdmulhq_s16(x, gain)));
        }
        v.val[3] = avec;
        vst4_u8((uint8_t *)(dst + i), v);
    }
    return true;
}
#endif

bool nano_lcd_same(const void *a, const void *b, size_t n);

#define NANO7_LCD_W     240
#define NANO7_LCD_H     432

/* dump_dir: write each changed scanned-out frame as a PPM there (NULL =
 * off). Needs nano7_gpio_attach() first (TE is GPIO 14). */
void nano7_lcd_attach(MemoryRegion *parent, hwaddr base, const char *dump_dir);
/* push the current panel frame to the UI (after a state load) */
void nano7_lcd_refresh(void);
/* inside nano7_ui_frame(): the rows that changed since the last frame,
 * y0 up to but not including y1 */
void nano7_lcd_shown_rows(unsigned *y0, unsigned *y1);
/* NULL, or: where the next picture of fb, all of it, may be written as well
 * (0xffRRGGBB) before nano7_ui_frame(fb) shows it. Set by who shows it. */
extern uint32_t *(*nano7_lcd_surface)(const uint32_t *fb);
/* fb of nano7_ui_frame() may lack the last picture then: call this before
 * reading it (with the big lock held) */
void nano7_lcd_gram(void);
/* NULL, or: when the screen that shows the panel is refreshed next, ns from
 * now, and how long it is from one refresh to the next; false: not known */
extern bool (*nano7_lcd_refresh_in)(int64_t *next, int64_t *period);
/* NULL, or: called for every frame the OS sends to the panel, also one that
 * looks like the last one */
extern void (*nano7_lcd_sent)(void);
/* For pulses that come when the OS can use them (see lcd_te): it has
 * finished a frame, which the next TE pulse is to show; the thread that draws
 * begins to wait for a pulse. Who calls these sets nano7_lcd_te_waits. */
void nano7_lcd_ready(void);
/* a film is on the screen, under the windows */
bool nano7_lcd_film(void);
/* a picture of it has come (nano7_vdec_there): maybe the one to show now */
void nano7_lcd_film_there(void);
void nano7_lcd_waiting(void);
extern bool nano7_lcd_te_waits;
/* a pulse waits until the OS has nothing else to do; say so when it is */
extern bool nano7_lcd_te_idle;
void nano7_lcd_idle(void);
/* the screen or a button: there may be something to show soon */
void nano7_lcd_touched(void);
/* the device in the hand: the same, but not for long */
void nano7_lcd_moved(void);
/* backlight DAC code (nano7_pmu.c): dims the presented frame, not the GRAM */
void nano7_lcd_set_backlight(unsigned code, bool on);

#endif
