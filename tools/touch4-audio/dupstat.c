// SPDX-License-Identifier: MIT
/* dupstat SECS | dupstat -f FILE -- read-only look at the nano's audio ring on
 * the touch 4. Finds 1024-frame (4096 B, 23.2 ms) blocks that repeat bit-exact
 * right after themselves at ANY 4-byte phase (the "X, X" seam), which is what
 * the speaker plays as a broken sound. Reports each event with its phase in
 * frames within the 4096 B DMA grid, the FNV-1a of the repeated block (same
 * hash as the model's NANO7_DIAG answer log) and the sample jump at the seam,
 * plus DMA write cadence, peak and a summary. No audio is printed or saved.
 * -f FILE: scan a raw s16le stereo file on the Mac instead of the ring.
 * Build: clang -target armv7-apple-ios5.1 -isysroot $X/sdk -mios-version-min=5.1
 *        -O2 -w dupstat.c -o dupstat; codesign -f -s - dupstat */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/mman.h>
#include <sys/time.h>
#include "../../src/coldboot-machine-20261201/nano7_audioring.h"

#define BLK 4096
#define WORDS 1024
#define B 0x100000001b3ULL
#define BUFSZ (96 * 1024)

static double now(void)
{
    struct timeval t;
    gettimeofday(&t, NULL);
    return t.tv_sec + t.tv_usec / 1e6;
}

static uint32_t ld32(const uint8_t *p)
{
    return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 |
           (uint32_t)p[3] << 24;
}

static uint64_t winhash(const uint8_t *p)
{
    uint64_t h = 0;
    int i;
    for (i = 0; i < WORDS; i++) h = h * B + ld32(p + i * 4);
    return h;
}

static uint32_t fnv(const uint8_t *p, size_t n)
{
    uint32_t h = 2166136261u;
    while (n--) h = (h ^ *p++) * 16777619u;
    return h;
}

static int allzero(const uint8_t *p, int n)
{
    int i;
    for (i = 0; i < n; i++) if (p[i]) return 0;
    return 1;
}

static int seam_jump(const uint8_t *a, const uint8_t *b)
{
    int i, m = 0;
    for (i = 0; i < 4; i++) {
        int x = (int16_t)(a[i * 2] | a[i * 2 + 1] << 8);
        int y = (int16_t)(b[i * 2] | b[i * 2 + 1] << 8);
        int d = x - y;
        if (d < 0) d = -d;
        if (d > m) m = d;
    }
    return m;
}

static uint8_t *buf;
static uint64_t base = 0, bytes = 0, powb = 1, hcur = 0, hist[WORDS];
static size_t fill = 0, hpos = 0, scan_from = 0;
static int hvalid = 0, dups = 0;
static uint64_t last_dup_abs = 0;
static int have_dup = 0;
static double t0;
static int peak = 0;

static void reset_scan(void)
{
    hvalid = 0;
    hpos = 0;
    scan_from = 0;
}

static void feed(const uint8_t *data, size_t n, double tn)
{
    size_t i;

    for (i = 0; i + 1 < n; i += 2) {
        int s = (int16_t)(data[i] | data[i + 1] << 8);
        if (s < 0) s = -s;
        if (s > peak) peak = s;
    }
    while (n) {
        size_t chunk = n > 65536 ? 65536 : n;

        if (fill + chunk > BUFSZ) {
            size_t drop = (fill - BUFSZ / 2) & ~(size_t)3;
            size_t nh;

            memmove(buf, buf + drop, fill - drop);
            base += drop;
            fill -= drop;
            nh = hpos > drop ? hpos - drop : 0;
            hpos = nh;
            if (nh + BLK <= fill) {
                hcur = winhash(buf + nh);
                hist[(nh / 4) % WORDS] = hcur;
                hvalid = 1;
                scan_from = nh;
            } else {
                hvalid = 0;
                scan_from = 0;
            }
        }
        memcpy(buf + fill, data, chunk);
        fill += chunk;
        data += chunk;
        n -= chunk;
        bytes += chunk;

        if (!hvalid) {
            if (fill < BLK) continue;
            hcur = winhash(buf);
            hist[0] = hcur;
            hpos = 0;
            hvalid = 1;
            scan_from = 0;
        }
        while (hpos + 4 + BLK <= fill) {
            size_t np = hpos + 4;
            uint32_t wout = ld32(buf + hpos);
            uint32_t win = ld32(buf + np + BLK - 4);
            uint64_t h = (hcur - (uint64_t)wout * powb) * B + win;

            hcur = h;
            hpos = np;
            if (np >= BLK && np - BLK >= scan_from) {
                uint64_t prev = hist[((np - BLK) / 4) % WORDS];
                if (h == prev) {
                    uint64_t absb = base + np - BLK;
                    if (!(have_dup && absb < last_dup_abs + 8192) &&
                        !allzero(buf + np - BLK, BLK) &&
                        !memcmp(buf + np - BLK, buf + np, BLK)) {
                        int phase = (int)((absb / 4) % 1024);
                        int j = (np + 4 <= fill) ?
                            seam_jump(buf + np + BLK - 4, buf + np + BLK) : -1;
                        last_dup_abs = absb;
                        have_dup = 1;
                        dups++;
                        printf("dup #%d at %.2f s: stream byte %llu, phase %d frames, fnv %08x, seam jump %d%s\n",
                               dups, tn - t0, (unsigned long long)absb,
                               phase, fnv(buf + np - BLK, BLK), j,
                               j >= 8000 ? " BIG" : "");
                        fflush(stdout);
                    }
                }
            }
            hist[(np / 4) % WORDS] = h;
        }
    }
}

int main(int argc, char **argv)
{
    int i;

    buf = malloc(BUFSZ);
    if (!buf) return 1;
    for (i = 0; i < WORDS - 1; i++) powb *= B;
    t0 = now();
    if (argc > 2 && !strcmp(argv[1], "-f")) {
        FILE *f = fopen(argv[2], "rb");
        uint8_t chunk[4096];
        size_t n;

        if (!f) { perror(argv[2]); return 1; }
        while ((n = fread(chunk, 1, sizeof(chunk), f)) > 0) {
            feed(chunk, n, now());
        }
        fclose(f);
        printf("summary: file %.1f s, %llu bytes, %d repeats, peak %d\n",
               bytes / 176400.0, (unsigned long long)bytes, dups, peak);
        return 0;
    } else {
        double secs = argc > 1 ? atof(argv[1]) : 10;
        Nano7AudioRing *r;
        int fd = shm_open(NANO7_RING_NAME, O_RDONLY, 0);
        uint32_t p, lastw = 0, gen = 0;
        int gaps = 0, wrevents = 0;
        double t_end, last_wr_t = 0, maxgap = 0;
        uint8_t rx[65536];

        if (fd < 0) { perror("shm_open " NANO7_RING_NAME); return 1; }
        r = mmap(NULL, sizeof(*r) + NANO7_RING_BYTES, PROT_READ, MAP_SHARED, fd, 0);
        if (r == MAP_FAILED) { perror("mmap"); return 1; }
        p = lastw = __atomic_load_n(&r->wr, __ATOMIC_ACQUIRE);
        gen = r->gen;
        t0 = now();
        t_end = t0 + secs;
        while (now() < t_end) {
            uint32_t w = __atomic_load_n(&r->wr, __ATOMIC_ACQUIRE);
            double tn = now();

            if (r->gen != gen) {
                gen = r->gen;
                p = lastw = w;
                base = fill = 0;
                reset_scan();
                last_wr_t = 0;
            }
            if (w != lastw) {
                if (last_wr_t > 0) {
                    double g = tn - last_wr_t;
                    if (g > maxgap) maxgap = g;
                    if (g > 0.030) gaps++;
                }
                last_wr_t = tn;
                wrevents++;
            }
            lastw = w;
            if (w - p > NANO7_RING_BYTES) p = w - NANO7_RING_BYTES;
            while (p != w) {
                uint32_t po = p & (NANO7_RING_BYTES - 1);
                uint32_t c = NANO7_RING_BYTES - po;
                if (c > w - p) c = w - p;
                if (c > sizeof(rx)) c = sizeof(rx);
                memcpy(rx, r->data + po, c);
                feed(rx, c, tn);
                p += c;
            }
            usleep(4000);
        }
        printf("summary: %.1f s, %llu bytes (%.2f x real time), %d repeats, peak %d, %d write events, %d gaps >30 ms, max gap %.1f ms\n",
               secs, (unsigned long long)bytes,
               r->rate ? (bytes / (double)r->rate / 4) / secs : 0, dups, peak,
               wrevents, gaps, maxgap * 1000);
        return 0;
    }
}
