// SPDX-License-Identifier: MIT
/* mhz -- estimate the CPU clock: time a chain of dependent adds (1 per
 * cycle on Cortex-A8), best of 20 runs; read only. */
#include <stdio.h>
#include <sys/time.h>
static double now(void) { struct timeval t; gettimeofday(&t, NULL); return t.tv_sec + t.tv_usec / 1e6; }
int main(void)
{
    double best = 1e9;
    for (int r = 0; r < 20; r++) {
        unsigned n = 20000000 / 16, x = 0;
        double t0 = now();
        __asm__ volatile(
            "1:\n"
            ".rept 16\n add %0, %0, #1\n .endr\n"
            "subs %1, %1, #1\n bne 1b\n" : "+r"(x), "+r"(n) :: "cc");
        double dt = now() - t0;
        if (dt < best) best = dt;
    }
    /* 16 adds + subs + bne per iteration: ~17 cycles for 16 adds */
    printf("~%.0f MHz (20M dependent adds in %.2f ms)\n", 20e6 * 17 / 16 / best / 1e6, best * 1e3);
    return 0;
}
