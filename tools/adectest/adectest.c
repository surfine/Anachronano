// SPDX-License-Identifier: MIT
/* adectest.c -- run nano7_adec.h over the access units of a file made by
 * mkau.py; writes the PCM and prints frames, errors and time per unit. */
#include <stdio.h>
#include <stdlib.h>
#include <sys/time.h>
#include "nano7_adec.h"

int main(int argc, char **argv)
{
    static int16_t pcm[NANO7_ADEC_MAX_FRAMES * 2];
    static uint8_t au[65536];
    uint32_t h[8], len, units = 0, bad = 0, first = 0;
    uint64_t frames = 0;
    double t = 0, worst = 0;
    Nano7Adec d = { 0 };
    FILE *in = fopen(argv[1], "rb"), *out = fopen(argv[2], "wb");

    if (argc < 3 || !in || !out || fread(h, 4, 8, in) != 8) {
        return 2;
    }
    Nano7AdecCfg c = { .codec = h[0], .rate = h[1], .depth = h[2],
                       .pb = h[3], .mb = h[4], .kb = h[5] };
    while (fread(&len, 4, 1, in) == 1 && len <= sizeof(au) &&
           fread(au, 1, len, in) == len) {
        struct timeval a, b;
        double ms;

        gettimeofday(&a, NULL);
        int n = nano7_adec_decode(&d, &c, au, len, pcm);
        gettimeofday(&b, NULL);
        ms = (b.tv_sec - a.tv_sec) * 1e3 + (b.tv_usec - a.tv_usec) / 1e3;
        t += ms;
        worst = units && ms > worst ? ms : worst;
        first = units ? first : (uint32_t)n;
        units++;
        if (n < 0) {
            bad++;
            continue;
        }
        frames += n;
        fwrite(pcm, 2 * d.cfg.channels, n, out);
    }
    fclose(out);
    printf("units %u bad %u first %d frames %llu ch %u  %.3f ms/unit, worst "
           "%.2f ms, %.2f%% of real time, status %d\n", units, bad, (int)first,
           (unsigned long long)frames, d.cfg.channels, t / units, worst,
           t / 10 / (frames / (double)c.rate + 1e-9), (int)d.err);
    return bad != 0;
}
