// SPDX-License-Identifier: MIT
/*
 * lztest.c -- test of ../src/nano7_lz.h (the save states' RAM images).
 *   lztest TMPFILE [ROUNDS [IMAGE.gz]]
 * Random images of every kind of content and of odd lengths, and IMAGE.gz (a
 * saved RAM image): saved and loaded into a fresh and into a dirty buffer,
 * each must come back the same.  Damaged and cut files must be refused, and
 * never write outside the buffer.
 *   cc -O2 -fsanitize=address -o lztest lztest.c -lz        (Mac)
 *   the touch 4: see phase 6 report; the same source, armv7-apple-ios5.1
 */
#include "../src/nano7_lz.h"
#include <stdio.h>
#include <zlib.h>
#include <sys/stat.h>
#include <mach/mach_time.h>

static uint32_t seed = 1;
static uint32_t rnd(void)
{
    seed ^= seed << 13;
    seed ^= seed >> 17;
    return seed ^= seed << 5;
}

static double ms(void)
{
    static mach_timebase_info_data_t i;

    if (!i.denom) {
        mach_timebase_info(&i);
    }
    return (double)mach_absolute_time() * i.numer / i.denom / 1e6;
}

static void *fresh(size_t n)
{
    void *p = mmap(NULL, n, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE,
                   -1, 0);

    if (p == MAP_FAILED) {
        perror("mmap");
        exit(2);
    }
    return p;
}

/* runs of zeros, noise, short periods, copies of earlier bytes, bytes that
 * differ rarely */
static void fill(uint8_t *p, size_t n)
{
    size_t at = 0, i;

    while (at < n) {
        size_t k = 1 + rnd() % (1u << (rnd() % 18)), per = 1 + rnd() % 40;
        size_t from = at ? rnd() % at : 0;
        unsigned kind = rnd() % 6;
        uint8_t c = rnd();

        k = k < n - at ? k : n - at;
        for (i = 0; i < k && kind; i++) {
            p[at + i] = kind == 1 ? rnd() :
                        kind == 2 ? (i < per ? rnd() : p[at + i - per]) :
                        kind == 3 ? p[from + i] :
                        kind == 4 ? c : (rnd() % 97 ? c : rnd());
        }
        at += k;
    }
}

static int check(const char *f, const uint8_t *a, size_t n, bool dirty)
{
    uint8_t *b = fresh(n + 8192), *g = b + n;
    int bad = 0;
    size_t i;

    if (dirty) {
        for (i = 0; i < n; i += 1 + rnd() % 3000) {
            b[i] = rnd();
        }
    }
    memset(g, 0xa5, 4096);
    if (n7lz_load(f, b, n) != 1) {
        printf("load failed (%zu bytes)\n", n);
        bad = 1;
    } else if (memcmp(a, b, n)) {
        printf("different (%zu bytes)\n", n);
        bad = 1;
    }
    for (i = 0; i < 4096; i++) {
        if (g[i] != 0xa5) {
            printf("wrote past the end (%zu bytes)\n", n);
            bad = 1;
            break;
        }
    }
    munmap(b, n + 8192);
    return bad;
}

int main(int argc, char **argv)
{
    unsigned rounds = argc > 2 ? atoi(argv[2]) : 300, r, bad = 0, hurt = 0;
    unsigned took = 0;
    const char *f = argv[1];

    for (r = 0; r < rounds; r++) {
        size_t n = 1 + rnd() % (1u << (8 + rnd() % 13));
        uint8_t *a = fresh(n + 4096);
        struct stat st;
        int fd, k;

        fill(a, n);
        if (!n7lz_save(f, a, n)) {
            printf("save failed\n");
            return 1;
        }
        bad += check(f, a, n, false) + check(f, a, n, true);
        stat(f, &st);
        for (k = 0; k < 4; k++) {       /* one damaged byte, then a cut */
            uint8_t *b = fresh(n + 4096), o, c;
            off_t at = rnd() % st.st_size;

            fd = open(f, O_RDWR);
            pread(fd, &o, 1, at);
            c = o ^ (1u << (rnd() % 8));
            pwrite(fd, &c, 1, at);
            hurt++;
            if (n7lz_load(f, b, n) == 1) {
                took++;
            }
            pwrite(fd, &o, 1, at);
            close(fd);
            munmap(b, n + 4096);
        }
        {
            uint8_t *b = fresh(n + 4096);

            truncate(f, rnd() % st.st_size);
            hurt++;
            if (n7lz_load(f, b, n) == 1) {
                took++;
            }
            munmap(b, n + 4096);
        }
        munmap(a, n + 4096);
    }
    printf("%u images, %u bad; %u damaged files, %u taken as good\n", rounds,
           bad, hurt, took);
    if (argc > 3) {
        size_t n = 64u << 20, k = 0;
        uint8_t *a = fresh(n), *b = fresh(n);
        gzFile z = gzopen(argv[3], "rb");
        struct stat st;
        double t0, t1, t2;
        int got;

        while (z && k < n && (got = gzread(z, a + k, 1 << 20)) > 0) {
            k += got;
        }
        gzclose(z);
        t0 = ms();
        bad += !n7lz_save(f, a, k);
        t1 = ms();
        bad += n7lz_load(f, b, k) != 1;
        t2 = ms();
        bad += memcmp(a, b, k) != 0;
        stat(f, &st);
        printf("image: %zu bytes, packed %lld, save %.0f ms, load %.0f ms, "
               "%s\n", k, (long long)st.st_size, t1 - t0, t2 - t1,
               memcmp(a, b, k) ? "DIFFERENT" : "same");
    }
    unlink(f);
    return bad || took;
}
