/*
 * filmtest.c -- nano7_film.h with NEON against the same without, on random
 * pictures, sizes, places and turns; then the time for a film of 640 x 360.
 *   cc -O2 -I ../../../src/coldboot-machine-20261201 -c -DFILM_PLAIN \
 *      -DDRAW=draw_plain -o plain.o filmtest.c
 *   cc -O2 -I ../../../src/coldboot-machine-20261201 -DDRAW=draw_neon \
 *      -DMAIN -o filmtest filmtest.c plain.o
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include <stddef.h>
#include "nano7_film.h"

void DRAW(const Film *f, unsigned turn, uint32_t *out, ptrdiff_t line);
void DRAW(const Film *f, unsigned turn, uint32_t *out, ptrdiff_t line)
{
    film_draw(f, turn, out, line);
}

#ifdef MAIN
#include <stdio.h>
#include <stdlib.h>
#include <sys/time.h>

void draw_plain(const Film *f, unsigned turn, uint32_t *out, ptrdiff_t line);

static uint8_t y[1040 * 800], c[1040 * 400];
static uint32_t a[240 * 432], b[240 * 432];

static double now(void)
{
    struct timeval t;

    gettimeofday(&t, NULL);
    return t.tv_sec * 1e3 + t.tv_usec / 1e3;
}

int main(int argc, char **argv)
{
    int n = argc > 1 ? atoi(argv[1]) : 400, bad = 0;
    Film f = { y, c };
    double t;

    for (int i = 0; i < n; i++) {
        unsigned turn = rand() & 3, w, h, x, u;

        for (unsigned k = 0; k < sizeof(y); k++) {
            y[k] = i & 1 ? rand() : (k * 7 >> 6) + (rand() & 7);
        }
        for (unsigned k = 0; k < sizeof(c); k++) {
            c[k] = i & 2 ? rand() : 128 + (rand() & 31) - (int)(k >> 13);
        }
        f.line = 16 * (1 + rand() % 64);
        f.sw = 1 + rand() % f.line;
        f.sx = rand() % (f.line - f.sw + 1);
        f.sh = 1 + rand() % 720;
        f.sy = rand() % (740 - f.sh);
        w = turn & 1 ? 432 : 240;
        h = turn & 1 ? 240 : 432;
        f.w = i & 4 ? w : 1 + rand() % w;
        f.h = i & 4 ? h : 1 + rand() % h;
        f.xs = i & 8 ? ((uint64_t)f.sw << 16) / f.w : 20000 + rand() % 240000;
        f.ys = i & 8 ? ((uint64_t)f.sh << 16) / f.h : 20000 + rand() % 240000;
        f.top = i & 16 ? 0xff000000 : 0;
        x = rand() % ((turn & 1 ? 240 - f.h : 240 - f.w) + 1);
        u = rand() % ((turn & 1 ? 432 - f.w : 432 - f.h) + 1);
        for (unsigned k = 0; k < 240 * 432; k++) {
            a[k] = b[k] = k;
        }
        draw_plain(&f, turn, a + u * 240 + x, 240);
        draw_neon(&f, turn, b + u * 240 + x, 240);
        if (memcmp(a, b, sizeof(a))) {
            unsigned k = 0;

            while (a[k] == b[k]) {
                k++;
            }
            if (bad++ < 5) {
                printf("%d: turn %u, %u x %u from %u,%u line %u -> %u x %u at "
                       "%u,%u step %x %x: pixel %u,%u %08x, not %08x\n", i,
                       turn, f.sw, f.sh, f.sx, f.sy, f.line, f.w, f.h, x, u,
                       f.xs, f.ys, k % 240, k / 240, b[k], a[k]);
            }
        }
    }
    f = (Film) { y, c, 640, 0, 1, 640, 355, 432, 240, 0x17b42, 0x17b42 };
    t = now();
    for (int i = 0; i < 100; i++) {
        draw_neon(&f, 3, b, 240);
    }
    printf("%d pictures, %d differ; 640 x 355 turned: %.2f ms", n, bad,
           (now() - t) / 100);
    t = now();
    for (int i = 0; i < 100; i++) {
        draw_plain(&f, 3, b, 240);
    }
    printf(", without NEON %.2f ms\n", (now() - t) / 100);
    return bad != 0;
}
#endif
