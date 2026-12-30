#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""lcdtest.py NANO7_LCD_C OUT_C: build a host test that runs nano7_lcd.c's
row-by-row composite (lcd_compose_rows) and the full-frame one (memset +
lcd_window) on random window registers and framebuffers and compares
comp after each frame, plus the "changed" answer against an exact compare.
Then the same for what a TE or a commit runs (lcd_compose, mostly in the
set-up lcd_compose_direct takes): GRAM, the rows reported as changed, and
the copy that goes to a lent surface. GRAM may lack the last picture; then the
buffer it came from is not written before the next one, as in the OS, except
now and then on purpose (the picture must come out right all the same).
Then pictures with and without a film below the windows. Compile OUT_C with
-I for nano7_film.h."""
import re, sys
src = open(sys.argv[1]).read()

def func(name):
    m = re.search(r'^static [^\n]*\b' + name + r'\(.*?^}\n', src, re.S | re.M)
    assert m, name
    return m.group(0)

lw = src.index('typedef struct LcdWin')
rows_end = src.index('\n}\n', src.index('static bool lcd_compose_rows')) + 3
film = src[src.index('#define LCD_FILM_ON'):src.index('\n}\n', src.index('static bool lcd_compose_film')) + 3]
film = re.sub(r'^bool nano7_lcd_film\(.*?^}\n', '', film, flags=re.S | re.M)
body = (func('lcd_pixel') + func('lcd_window') + func('lcd_slow') + src[lw:rows_end] +
        re.search(r'^#define LCD_BL_FULL.*\n', src, re.M).group(0) +
        re.search(r'^#define LCD_PROBE.*?\n', src, re.M).group(0).replace('/*', '/* ', 1) +
        ''.join(func(f) for f in ('lcd_full_light', 'lcd_mark_rows', 'lcd_row_differs', 'lcd_row_copy', 'lcd_gram', 'lcd_comp_sync')) +
        'uint32_t *(*nano7_lcd_surface)(const uint32_t *fb);\n' +
        'static uint32_t lcd_check_was[NANO7_LCD_W * NANO7_LCD_H];\n' +
        'static const uint8_t *lcd_check_src;\nstatic size_t lcd_check_line;\n' +
        'static uint32_t film_serial;\nstatic uint32_t nano7_vdec_serial(uint32_t y) { return film_serial; }\n' +
        'static bool film_away;\nstatic bool nano7_vdec_there(uint32_t y) { return !film_away; }\n' +
        film +
        ''.join(func(f) for f in ('lcd_compose_direct', 'lcd_check_on', 'lcd_check_late', 'lcd_check', 'lcd_compose')))
out = r'''#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define NANO7_LCD_W 240
#define NANO7_LCD_H 432
#define MIN(a, b) ((a) < (b) ? (a) : (b))
#define g_autofree __attribute__((cleanup(freep)))
static void freep(void *p) { free(*(void **)p); }
#define g_malloc malloc
#define g_new0(t, n) ((t *)calloc(n, sizeof(t)))
#define g_free free
#define MAX(a, b) ((a) > (b) ? (a) : (b))
#define ARRAY_SIZE(a) (sizeof(a) / sizeof((a)[0]))
#define PRIu64 "llu"
static void *g_memdup2(const void *p, size_t n) { return memcpy(malloc(n), p, n); }
#ifdef __ARM_NEON__
#include <arm_neon.h>
#endif
#include "nano7_film.h"
typedef uint64_t hwaddr;
typedef struct { int x; } MemTxAttrs;
#define MEMTXATTRS_UNSPECIFIED ((MemTxAttrs){0})
static struct { int x; } address_space_memory;
#define RAM_SIZE (8u << 20)
static uint8_t ram[RAM_SIZE];
static int map_fail;
static uint32_t ldl_le_p(const void *p) { uint32_t v; memcpy(&v, p, 4); return v; }
static uint16_t lduw_le_p(const void *p) { uint16_t v; memcpy(&v, p, 2); return v; }
static void address_space_read(void *as, hwaddr a, MemTxAttrs t, void *buf, hwaddr len)
{
    for (hwaddr i = 0; i < len; i++) {
        ((uint8_t *)buf)[i] = (a + i) < RAM_SIZE ? ram[a + i] : 0xff;
    }
}
static void *address_space_map(void *as, hwaddr a, hwaddr *len, bool w, MemTxAttrs t)
{
    if (map_fail || a >= RAM_SIZE) { return NULL; }
    if (a + *len > RAM_SIZE) { *len = RAM_SIZE - a; }
    return ram + a;
}
static void address_space_unmap(void *as, void *p, hwaddr len, bool w, hwaddr al) {}
typedef struct {
    uint32_t regs[0x1000 / 4];
    uint32_t comp[NANO7_LCD_W * NANO7_LCD_H];
    uint32_t fb[NANO7_LCD_W * NANO7_LCD_H];
    uint64_t tes, check_frames, check_diffs, rows_skipped, rows_composed;
    uint32_t last_hash;
    bool warned_fmt, dirty, shadow_ok, gram_is_comp, comp_stale, bl_off;
    unsigned y0, y1, bl_code;
    uint8_t *shadow[2];
    size_t shadow_len[2];
    uint32_t shadow_key[2][10];
    const uint8_t *late, *from;
    size_t late_line;
    uint32_t *turned[2];
    uint32_t *film, film_key[16], film_there[16];
    bool film_due;
    struct LcdOver *over;
} Nano7LcdState;
''' + body + r'''
static uint32_t rnd_state = 12345;
static uint32_t rnd(void) { rnd_state = rnd_state * 1103515245u + 12345u; return rnd_state >> 1 ^ rnd_state << 7; }
static uint32_t pick(uint32_t a, uint32_t b) { return a + rnd() % (b - a + 1); }
static Nano7LcdState s;
static uint32_t ref[NANO7_LCD_W * NANO7_LCD_H], prev[NANO7_LCD_W * NANO7_LCD_H];
static uint32_t surf[NANO7_LCD_W * NANO7_LCD_H];
static int lent;
static uint32_t *lend(const uint32_t *fb) { lent++; memset(surf, 0x55, sizeof(surf)); return surf; }
static int test_compose(int n)
{
    int bad = 0, badrows = 0, badsurf = 0, lents = 0, changes = 0, lates = 0, over = 0, near = 0;
    static uint32_t was[NANO7_LCD_W * NANO7_LCD_H], behind[0x80000 / 4];
    memset(&s, 0, sizeof(s));
    map_fail = 0;
    for (int k = 0; k < n; k++) {
        uint32_t *r = &s.regs[0x20 / 4];
        bool direct = rnd() % 8;
        if (rnd() % 3 == 0 || !k) {             /* the OS's set-up, or near it */
            uint32_t turn = rnd() % 5 ? 0 : rnd() & 3;
            r[0] = turn << 22 | 7 << 8 | 0xff;
            r[2] = (turn & 1 ? 432 : 240) + (rnd() % 4 ? 0 : pick(0, 40));
            r[3] = 0;
            r[4] = turn & 1 ? 432u << 16 | 240 : 240u << 16 | 432;
            r[5] = direct ? 0 : pick(0, 20) << 16 | pick(0, 20);
            r[8] = 7 << 8 | (rnd() & 0xff);
            r[9] = pick(0x1000, RAM_SIZE - 0x80000) & ~3u;
            r[10] = 200; r[11] = 0; r[12] = pick(1, 200) << 16 | pick(1, 200); r[13] = pick(0, 99) << 16 | pick(0, 99);
        }
        if (rnd() % 2 || !k) { r[1] = pick(0x1000, 0x1003 + 3 * 4096) & ~3u; }
        s.regs[1] = 0x10 | (direct ? 0 : (rnd() % 3 ? 0 : 0x20));
        const uint8_t *shown = s.late;          /* the OS draws elsewhere, mostly */
        if (shown) { memcpy(behind, shown, s.late_line * NANO7_LCD_H); }
        int how = rnd() % 5;                    /* nothing, tops only, a few pixels, rows, all */
        for (int i = 0; how == 1 && i < 500; i++) { ram[(pick(0x1000, 0x80000) & ~3u) + 3] ^= rnd(); }
        for (int i = 0; how == 2 && i < 3; i++) { ram[pick(0x1000, 0x80000)] ^= 1 + rnd() % 255; }
        if (how == 3) { uint32_t a = pick(0x1000, 0x60000); for (int i = 0; i < 9000; i++) { ram[a + i] = rnd(); } }
        for (uint32_t a = 0x1000; how == 4 && a < 0x80000; a += 4) { uint32_t v = rnd(); memcpy(ram + a, &v, 4); }
        s.tes = k + 1;
        s.bl_code = rnd() % 6 ? 0x180 : 0x40;
        s.bl_off = rnd() % 12 == 0;
        if (shown) {
            lates++;
            for (int y = 0; y < NANO7_LCD_H; y++) {
                for (int x = 0; x < NANO7_LCD_W; x++) { was[y * NANO7_LCD_W + x] = behind[y * (s.late_line / 4) + x] & 0xffffff; }
            }
            /* the new picture must come from another buffer that does not
             * overlap, or from the very same one, drawn over */
            const uint8_t *now = ram + r[1];
            bool same = now == shown && direct;
            if (now < shown + s.late_line * NANO7_LCD_H && shown < now + (r[2] & 0xfff) * 4 * NANO7_LCD_H && !same) {
                r[1] = shown - ram > RAM_SIZE / 2 ? 0x1000 : RAM_SIZE - 0x100000;
                same = false;
            }
            if (!same) {
                memcpy((void *)shown, behind, s.late_line * NANO7_LCD_H);
                if (direct && !(r[0] >> 22 & 3) && rnd() % 4) {     /* like the last one, or nearly */
                    for (int y = 0; y < NANO7_LCD_H; y++) { memcpy(ram + r[1] + y * (r[2] & 0xfff) * 4, shown + y * s.late_line, NANO7_LCD_W * 4); }
                    for (int i = rnd() % 4; i; i--) { ram[r[1] + pick(0, 431) * (r[2] & 0xfff) * 4 + pick(0, 959)] ^= 1 + rnd() % 255; }
                    near++;
                }
            }
            over += same;
        } else {
            memcpy(was, s.fb, sizeof(was));
        }
        bool seen = !shown || ram + r[1] != shown;  /* else: any answer but "no" is right */
        static uint32_t keep[NANO7_LCD_W * NANO7_LCD_H];
        memcpy(keep, s.comp, sizeof(keep));
        memset(s.comp, 0, sizeof(s.comp));
        lcd_window(&s, 0);
        if (s.regs[1] & 0x20) { lcd_window(&s, 1); }
        memcpy(ref, s.comp, sizeof(ref));
        memcpy(s.comp, keep, sizeof(keep));
        s.dirty = false; s.y0 = s.y1 = 0;
        lent = 0;
        nano7_lcd_surface = rnd() % 4 ? lend : NULL;
        lcd_compose(&s);
        bool chg = memcmp(was, ref, sizeof(ref)) != 0;
        changes += chg;
        if (s.late) {
            for (int i = 0; i < NANO7_LCD_W * NANO7_LCD_H; i++) {
                uint32_t v = ldl_le_p(s.late + i / NANO7_LCD_W * s.late_line + i % NANO7_LCD_W * 4) & 0xffffff;
                if (v != ref[i]) { bad++; break; }
            }
            if (rnd() % 4 == 0) {               /* somebody reads GRAM */
                lcd_gram(&s);
                if (s.late || memcmp(s.fb, ref, sizeof(ref))) { bad++; }
            }
        } else if (memcmp(s.fb, ref, sizeof(ref))) { bad++; }
        if (seen ? s.dirty != (chg || s.tes == 1) : chg && !s.dirty) { badrows++; }
        for (int y = 0; y < NANO7_LCD_H; y++) {
            if (memcmp(&was[y * NANO7_LCD_W], &ref[y * NANO7_LCD_W], NANO7_LCD_W * 4) && !(y >= s.y0 && y < s.y1)) { badrows++; break; }
        }
        if (lent) {
            lents++;
            if (lent > 1 || s.bl_off || s.bl_code < 0x180 || s.y0 || s.y1 != NANO7_LCD_H) { badsurf++; }
            for (int i = 0; i < NANO7_LCD_W * NANO7_LCD_H; i++) { if (surf[i] != (ref[i] | 0xff000000)) { badsurf++; break; } }
        }
    }
    printf("lcd compose: %d frames (%d changed, %d to a surface, %d after a late one: %d of them drawn over, %d much the same), %d GRAM mismatches, %d wrong rows, %d wrong surfaces\n",
           n, changes, lents, lates, over, near, bad, badrows, badsurf);
    return bad || badrows || badsurf;
}
static int test_film(int n)
{
    int bad = 0, badrows = 0, badchg = 0, films = 0, there = 0, still = 0, badsurf = 0, turned = 0, away = 0, badaway = 0;
    static uint32_t was[NANO7_LCD_W * NANO7_LCD_H], film[NANO7_LCD_W * NANO7_LCD_H], win[NANO7_LCD_W * NANO7_LCD_H];
    memset(&s, 0, sizeof(s));
    map_fail = 0;
    for (int k = 0; k < n; k++) {
        uint32_t *r = &s.regs[0x20 / 4], *f = s.regs;
        bool on = rnd() % 4, two = rnd() % 4 == 0;
        bool stay = k && rnd() % 3;             /* window 0 as it was */
        if (!stay) {
            uint32_t turn = rnd() % 3 ? 0 : rnd() & 3, wide = turn & 1 ? 432 : 240;
            r[0] = turn << 22 | 7 << 8 | 0xff; r[1] = pick(0x1000, 0x1000 + 3 * 4096) & ~3u; r[2] = wide + (rnd() % 3 ? 0 : pick(0, 40));
            r[3] = 0; r[4] = wide << 16 | (240 + 432 - wide); r[5] = 0;
        }
        r[8] = 7 << 8 | (rnd() & 0xff); r[9] = pick(0x1000, 0x100000) & ~3u; r[10] = 200; r[11] = 0;
        r[12] = pick(1, 200) << 16 | pick(1, 200); r[13] = pick(0, 99) << 16 | pick(0, 99);
        f[1] = (rnd() % 8 ? 0x10 : 0) | (two ? 0x20 : 0) | (on ? 8 : 0);
        if (!stay && rnd() % 2) {               /* window 0: rows with nothing, and others */
            bool empty = rnd() % 2;
            for (int y = 0; y < 470; y++) { bool none = empty || rnd() % 3; for (int x = 0; x < 472 * 4; x += 4) { uint32_t v = none ? 0 : rnd(); memcpy(ram + 0x1000 + y * 472 * 4 + x, &v, 4); } }
        }
        if (rnd() % 3 == 0 || k < 2) {          /* another film */
            uint32_t turn = rnd() % 3 ? 3 : rnd() & 3, w = pick(2, 240), h = pick(2, 432), line = pick(8, 640) * 2;
            uint32_t sw = pick(2, line > 1000 ? 1000 : line), sh = pick(2, 500);
            if (rnd() % 2) { w = 240; h = 432; }    /* all of the panel */
            f[0x14 / 4] = rnd() % 4 ? 0xff : rnd() & 0xff; f[0x118 / 4] = turn;
            f[0x11c / 4] = 0x80000000u | (pick(0x200000, 0x300000) & ~7u); f[0x120 / 4] = 0x80000000u | (pick(0x500000, 0x600000) & ~7u);
            f[0x130 / 4] = rnd() % 3 ? 0 : (pick(0, line - sw) & ~1u) << 16 | (pick(0, 20) & ~1u); f[0x134 / 4] = sw << 16 | sh;
            f[0x138 / 4] = (w < 240 ? pick(0, 240 - w) : 0) << 16 | (h < 432 ? pick(0, 432 - h) : 0); f[0x13c / 4] = w << 16 | h;
            f[0x2c0 / 4] = pick(4000, 200000); f[0x2c4 / 4] = pick(4000, 200000); f[0x2e0 / 4] = f[0x2e4 / 4] = line << 17;
        }
        if (rnd() % 3 == 0) { film_serial++; for (int i = 0; i < 3000; i++) { ram[pick(0x200000, RAM_SIZE - 1)] = rnd(); } }
        for (int i = 0; i < NANO7_LCD_W * NANO7_LCD_H; i++) {
            was[i] = s.late ? ldl_le_p(s.late + i / NANO7_LCD_W * s.late_line + i % NANO7_LCD_W * 4) & 0xffffff : s.fb[i];
        }
        static uint32_t keep[NANO7_LCD_W * NANO7_LCD_H];
        memcpy(keep, s.comp, sizeof(keep));
        memset(s.comp, 0, sizeof(s.comp));
        for (int i = 0; i < NANO7_LCD_W * NANO7_LCD_H; i++) {   /* window 0, turned */
            uint32_t t = r[0] >> 22 & 3, x = i % NANO7_LCD_W, y = i / NANO7_LCD_W;
            uint32_t u = t == 0 ? x : t == 1 ? 431 - y : t == 2 ? 239 - x : y, v = t == 0 ? y : t == 1 ? x : t == 2 ? 431 - y : 239 - x;
            win[i] = ldl_le_p(ram + r[1] + v * r[2] * 4 + u * 4);
        }
        turned += (r[0] >> 22 & 3) != 0;
        if (on) {                               /* the same, a pixel at a time */
            uint32_t turn = f[0x118 / 4], x0 = f[0x138 / 4] >> 16, y0 = f[0x138 / 4] & 0xfff, w = f[0x13c / 4] >> 16, h = f[0x13c / 4] & 0xfff, a = f[0x14 / 4];
            Film m = { ram + (f[0x11c / 4] & 0x7fffffff), ram + (f[0x120 / 4] & 0x7fffffff), f[0x2e0 / 4] >> 17, f[0x130 / 4] >> 16, f[0x130 / 4] & 0xfff,
                       f[0x134 / 4] >> 16, f[0x134 / 4] & 0xfff, turn & 1 ? h : w, turn & 1 ? w : h, f[turn & 1 ? 0x2c4 / 4 : 0x2c0 / 4], f[turn & 1 ? 0x2c0 / 4 : 0x2c4 / 4] };
            memset(film, 0, sizeof(film));
            film_draw(&m, turn, film + y0 * NANO7_LCD_W + x0, NANO7_LCD_W);
            for (int i = 0; i < NANO7_LCD_W * NANO7_LCD_H; i++) {
                uint32_t p = f[1] & 0x10 ? win[i] : 0, o = 0;
                for (int sh = 0; sh < 24; sh += 8) {
                    uint32_t c = film[i] >> sh & 255; c = a < 255 ? c * a >> 8 : c;
                    c = (p >> sh & 255) + (c * (255 - (p >> 24)) * 2 + 255) / 510; o |= (c > 255 ? 255 : c) << sh;
                }
                s.comp[i] = o;
            }
        } else if (f[1] & 0x10) { lcd_window(&s, 0); }
        if (two) { lcd_window(&s, 1); }
        memcpy(ref, s.comp, sizeof(ref));
        memcpy(s.comp, keep, sizeof(keep));
        s.tes = k + 2; s.bl_code = 0x180; s.dirty = false; s.y0 = s.y1 = 0;
        nano7_lcd_surface = rnd() % 3 ? lend : NULL;
        lent = 0;
        film_away = rnd() % 4 == 0;             /* the decoder still has it */
        lcd_compose(&s);
        badaway += s.film_due != (on && film_away) || (s.film_due && (s.dirty || lent));
        film_away = false;
        if (s.film_due) { away++; lcd_compose(&s); }
        if (on && lent) {                       /* drawn to where it is shown from */
            there++;
            for (int i = 0; i < NANO7_LCD_W * NANO7_LCD_H; i++) { if (surf[i] != (ref[i] | 0xff000000)) { badsurf++; break; } }
        }
        still += on && !s.dirty;
        if (rnd() % 2) { lcd_gram(&s); }
        if (s.late) { lcd_gram(&s); s.late = NULL; }
        films += on;
        if (memcmp(s.fb, ref, sizeof(ref))) { bad++; }
        if (memcmp(was, ref, sizeof(ref)) && !s.dirty) { badchg++; }
        for (int y = 0; y < NANO7_LCD_H; y++) {
            if (memcmp(&was[y * NANO7_LCD_W], &ref[y * NANO7_LCD_W], NANO7_LCD_W * 4) && !(y >= s.y0 && y < s.y1)) { badrows++; break; }
        }
    }
    printf("lcd film: %d frames, %d with a film, %d of them drawn in place (%d wrong), %d the same again, %d waited for (%d wrong), %d windows turned, %d GRAM mismatches, %d changes not told, %d wrong rows\n", n, films, there, badsurf, still, away, badaway, turned, bad, badchg, badrows);
    /* the OS draws into the window that is shown: seen with one of the next
     * LCD_OVER_PARTS pictures of the film, and at once if there is no new one */
    int late = 0, never = 0;
    for (int k = 0; k < 60; k++) {
        uint32_t *r = &s.regs[0x20 / 4], *f = s.regs, turn = k & 3, wide = turn & 1 ? 432 : 240, at, v = 0xff102030;
        memset(ram + 0x1000, 0, 480 * 440 * 4);
        r[0] = turn << 22 | 7 << 8 | 0xff; r[1] = 0x1000; r[2] = wide; r[3] = 0; r[4] = wide << 16 | (240 + 432 - wide); r[5] = 0;
        f[1] = 0x18; f[0x14 / 4] = 0xff; f[0x118 / 4] = 3; f[0x11c / 4] = 0x200000; f[0x120 / 4] = 0x500000; f[0x130 / 4] = 0; f[0x134 / 4] = 480u << 16 | 270;
        f[0x138 / 4] = 0; f[0x13c / 4] = 240u << 16 | 432; f[0x2c0 / 4] = 73728; f[0x2c4 / 4] = 72818; f[0x2e0 / 4] = 480u << 17;
        nano7_lcd_surface = k & 4 ? lend : NULL;
        film_serial++;
        lcd_compose(&s);
        for (int i = 0; i < rnd() % 9; i++) { film_serial++; lcd_compose(&s); }
        at = 0x1000 + pick(0, 240 * 432 - 1) * 4;
        memcpy(ram + at, &v, 4);
        for (int i = 0; ; i++) {
            if (k & 8) { film_serial++; }
            lcd_compose(&s); lcd_gram(&s);
            bool seen = false;
            for (int j = 0; j < NANO7_LCD_W * NANO7_LCD_H; j++) { seen |= s.fb[j] == 0x102030; }
            if (seen) { late = i > late ? i : late; never += !(k & 8) && i; break; }
            if (i > 8) { never++; break; }
        }
    }
    printf("lcd film: drawn into the window shown: seen %d pictures later at the most, %d too late\n", late, never);
    return bad || badchg || badrows || badsurf || badaway || never;
}
int main(int argc, char **argv)
{
    int n = argc > 1 ? atoi(argv[1]) : 3000, bad = 0, badchg = 0;
    for (uint32_t i = 0; i < RAM_SIZE; i += 4) { uint32_t v = rnd(); memcpy(ram + i, &v, 4); }
    for (int k = 0; k < n; k++) {
        for (int w = 0; w < 2; w++) {
            uint32_t *r = &s.regs[(0x20 + 0x20 * w) / 4];
            bool full = rnd() % 2;
            r[0] = (rnd() % 8 ? (rnd() % 3 ? 7 : 4) : rnd() % 16) << 8 | (rnd() % 3 ? 0xff : rnd() & 0xff);
            r[1] = rnd() % 16 ? pick(0x1000, RAM_SIZE - 0x80000) & ~3u : (rnd() % 2 ? 0 : RAM_SIZE - 0x1000);
            r[2] = full ? 240 + (rnd() % 4 ? 0 : pick(0, 40)) : (rnd() % 20 ? pick(1, 600) : 0);
            r[3] = full ? 0 : (pick(0, 40) << 16 | pick(0, 40));
            r[4] = full ? (240u << 16 | 432) : (pick(0, 511) << 16 | pick(0, 511));
            if (rnd() % 10 == 0) { r[4] = (uint32_t)pick(0, 2) << 16 | pick(0, 2); }
            r[5] = full ? 0 : ((rnd() % 8 ? pick(0, 260) : pick(0, 0xffff)) << 16 |
                               (rnd() % 8 ? pick(0, 450) : pick(0, 0xffff)));
        }
        s.regs[1] = (rnd() % 4 ? 0x10 : 0) | (rnd() % 3 ? 0 : 0x20);
        map_fail = rnd() % 5 == 0;
        s.tes = k + 1;
        if (rnd() % 4 == 0) {                   /* sometimes: source changes */
            for (int i = 0; i < 64; i++) { ram[pick(0, RAM_SIZE - 1)] ^= 1 + rnd() % 255; }
        }
        memcpy(prev, s.comp, sizeof(prev));
        /* full-frame reference */
        memset(s.comp, 0, sizeof(s.comp));
        if (s.regs[1] & 0x10) { lcd_window(&s, 0); }
        if (s.regs[1] & 0x20) { lcd_window(&s, 1); }
        memcpy(ref, s.comp, sizeof(ref));
        /* row version, from the previous composite */
        memcpy(s.comp, prev, sizeof(prev));
        bool chg = lcd_compose_rows(&s);
        if (memcmp(ref, s.comp, sizeof(ref))) { bad++; }
        if (chg != (s.tes == 1 || memcmp(ref, prev, sizeof(ref)) != 0)) { badchg++; }
        /* repeat with nothing changed: no change reported */
        memcpy(prev, s.comp, sizeof(prev));
        s.tes++;
        if (lcd_compose_rows(&s) || memcmp(prev, s.comp, sizeof(prev))) { badchg++; }
    }
    printf("lcd rows: %d frames, %d composite mismatches, %d change-flag mismatches\n", n, bad, badchg);
    return (bad || badchg) | test_compose(n) | test_film(n);
}
'''
open(sys.argv[2], 'w').write(out)
