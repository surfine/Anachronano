// SPDX-License-Identifier: MIT
/* ringstat [SECS] | ringstat -u -- read-only look at the nano's audio ring on the touch 4:
 * header, bytes written over SECS, peak level of what was written.
 * -u removes the ring (QEMU makes a new one at its next start).
 * clang -target armv7-apple-ios5.1 ... ringstat.c -o ringstat; ldid -S */
#include <stdio.h>
#include <stdlib.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/mman.h>
#include "../../src/coldboot-machine-20261201/nano7_audioring.h"

int main(int argc, char **argv)
{
    double secs = argc > 1 && argv[1][0] != '-' ? atof(argv[1]) : 1;
    int fd = shm_open(NANO7_RING_NAME, O_RDONLY);
    Nano7AudioRing *r;
    uint32_t w0, w1, n, i;
    int peak = 0;

    if (argc > 1 && argv[1][0] == '-' && argv[1][1] == 'u') {
        return shm_unlink(NANO7_RING_NAME) ? perror("shm_unlink"), 1 : 0;
    }
    if (fd < 0) {
        perror("shm_open " NANO7_RING_NAME);
        return 1;
    }
    r = mmap(NULL, sizeof(*r) + NANO7_RING_BYTES, PROT_READ, MAP_SHARED, fd, 0);
    if (r == MAP_FAILED) {
        perror("mmap");
        return 1;
    }
    w0 = r->wr;
    usleep((useconds_t)(secs * 1e6));
    w1 = r->wr;
    n = w1 - w0;
    if (n > NANO7_RING_BYTES) {
        n = NANO7_RING_BYTES;
    }
    for (i = 0; i + 1 < n; i += 2) {
        uint32_t o = (w1 - n + i) & (NANO7_RING_BYTES - 1);
        int s = (int16_t)(r->data[o] | r->data[(o + 1) & (NANO7_RING_BYTES - 1)] << 8);
        if (abs(s) > peak) peak = abs(s);
    }
    printf("magic %08x rate %u gen %u wr %u; %u bytes in %.1f s = %.0f B/s "
           "(%.2f x real time), peak %d\n", r->magic, r->rate, r->gen, w1,
           w1 - w0, secs, (w1 - w0) / secs,
           r->rate ? (w1 - w0) / secs / (r->rate * 4.0) : 0, peak);
    return 0;
}
