// SPDX-License-Identifier: MIT
/* ringrec NAME SECS [PCM PCMSECS] -- follow an audio ring of the touch 4 QEMU (nano7_audioring.h) like a player:
 * every 10 s the bytes written per second, and how often a player that starts LEAD ms behind the first sound
 * would have run dry; PCM: the first PCMSECS seconds of what was written, for a comparison on the Mac.
 * and the stretches of silence over 0.5 s, in seconds of audio (zeros are written too when nothing plays).
 * Time counts from the first byte that is not silence. Read-only.
 * tc/armv7-ios-gcc -O2 ringrec.c -o ringrec -Wl,-undefined,dynamic_lookup; codesign -s - */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/mman.h>
#include <sys/time.h>
#include "../../src/coldboot-machine-20261201/nano7_audioring.h"

#include <sys/sysctl.h>

/* CPU seconds so far of every process named qemu*, *.bin, mediadec or mbxgpu */
struct taskinfo { uint64_t vsize, rss, tu, ts, thu, ths; int32_t x[12]; };
int proc_pidinfo(int, int, uint64_t, void *, int);
#include <mach/mach_time.h>

static void cpu(char *o, size_t room)
{
    static double was[8];
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 }, i, n = 0;
    static struct kinfo_proc k[256];
    size_t sz = sizeof(k), len = 0;
    mach_timebase_info_data_t tb;

    mach_timebase_info(&tb);
    *o = 0;
    if (sysctl(mib, 3, k, &sz, NULL, 0)) {
        return;
    }
    for (i = 0; i < (int)(sz / sizeof(k[0])) && n < 8; i++) {
        const char *c = k[i].kp_proc.p_comm;
        struct taskinfo z;

        if ((strncmp(c, "qemu", 4) && !strstr(c, ".bin") && strcmp(c, "mediadec") && strcmp(c, "mbxgpu")) ||
            proc_pidinfo(k[i].kp_proc.p_pid, 4, 0, &z, sizeof(z)) != sizeof(z)) {
            continue;
        }
        double t = (z.tu + z.ts) * (double)tb.numer / tb.denom / 1e9;

        len += snprintf(o + len, room - len, " %s %.0f%% %lluM", c, (t - was[n]) * 10, z.rss >> 20);
        was[n++] = t;
    }
}

static double now(void)
{
    struct timeval t;

    gettimeofday(&t, NULL);
    return t.tv_sec + t.tv_usec / 1e6;
}

int main(int argc, char **argv)
{
    static const double lead[] = { 0.1, 0.25, 0.5, 1.0 };
    double secs = argc > 2 ? atof(argv[2]) : 10, t0 = 0, tl = 0, t = now(), end = t + secs + 120, stall = 0, last = 0, low = 1e9;
    double pcmsecs = argc > 4 ? atof(argv[4]) : 0, late[4] = { 0 }, win = 0;
    unsigned dry[4] = { 0 };
    uint64_t total = 0, lt = 0, wt = 0, saved = 0, snd = 0;
    uint32_t w, p;
    Nano7AudioRing *r;
    FILE *out = argc > 4 ? fopen(argv[3], "wb") : NULL;
    int fd = -1, i;

    while ((fd = shm_open(argv[1], O_RDONLY)) < 0 && now() < end) {
        usleep(200000);
    }
    if (fd < 0) {
        perror(argv[1]);
        return 1;
    }
    usleep(500000);
    r = mmap(NULL, sizeof(*r) + NANO7_RING_BYTES, PROT_READ, MAP_SHARED, fd, 0);
    if (r == MAP_FAILED) {
        perror("mmap");
        return 1;
    }
    p = r->wr;
    while ((t = now()) < end) {
        w = r->wr;
        if (w - p > NANO7_RING_BYTES) {
            printf("skipped %u bytes at %.1f s\n", w - p, t0 ? t - t0 : 0);
            p = w - NANO7_RING_BYTES;
        }
        for (; p != w; p += 4) {
            const uint8_t *d = r->data + (p & (NANO7_RING_BYTES - 1));

            if (!t0 && (d[0] | d[1] | d[2] | d[3])) {
                t0 = tl = last = win = t;
                end = t + secs;
            }
            if (t0) {
                if (d[0] | d[1] | d[2] | d[3]) {
                    if (total - snd > 88200) {
                        printf("silence %.1f-%.1f s\n", snd / 176400., total / 176400.);
                    }
                    snd = total;
                }
                total += 4;
                if (out && saved < pcmsecs * 176400) {
                    fwrite(d, 1, 4, out);
                    saved += 4;
                }
            }
        }
        if (t0) {
            for (i = 0; i < 4; i++) {           /* the player's clock stops while it is dry */
                double want = (t - t0 - lead[i] - late[i]) * 176400;

                if (want > total) {
                    late[i] += (want - total) / 176400;
                    dry[i]++;
                }
            }
            if (total != lt) {
                lt = total;
                last = t;
            } else if (t - last > stall) {
                stall = t - last;
            }
            if (t - win >= 1) {
                double v = (total - wt) / (t - win);

                low = v < low ? v : low;
                win = t;
                wt = total;
            }
            if (t - tl >= 10) {
                tl = t;
                printf("%4.0f s  %.0f B/s so far, slowest second %.0f, longest stop %.0f ms, player dry (100/250/500/1000 ms lead) "
                       "%u/%u/%u/%u times, %.0f/%.0f/%.0f/%.0f ms\n", t - t0, total / (t - t0), low, stall * 1e3,
                       dry[0], dry[1], dry[2], dry[3], late[0] * 1e3, late[1] * 1e3, late[2] * 1e3, late[3] * 1e3);
                {
                    char b[300];

                    cpu(b, sizeof(b));
                    printf("       CPU of the last 10 s:%s\n", b);
                }
                fflush(stdout);
                low = 1e9;
                stall = 0;
            }
        }
        usleep(20000);
    }
    if (out) {
        fclose(out);
    }
    if (t0 && total - snd > 88200) {
        printf("silence %.1f-%.1f s (end)\n", snd / 176400., total / 176400.);
    }
    if (!t0) {
        puts("only silence");
    }
    return !t0;
}
