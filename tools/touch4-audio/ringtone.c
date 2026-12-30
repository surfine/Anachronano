// SPDX-License-Identifier: MIT
/* ringtone [SECS] -- test the app's audio path without the nano: act as the
 * ring's writer (only while QEMU is not running) and write SECS (default 3)
 * of a two-note chime at real-time pace, then report whether iOS says
 * another app (NanoOnTouch4) is playing audio.
 * Link: -framework AudioToolbox -framework CoreFoundation */
#include <stdio.h>
#include <stdlib.h>
#include <math.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/mman.h>
#include <AudioToolbox/AudioToolbox.h>
#include "../../src/coldboot-machine-20261201/nano7_audioring.h"

static int otherPlaying(void)
{
    UInt32 v = 0, sz = sizeof(v);
    AudioSessionGetProperty(kAudioSessionProperty_OtherAudioIsPlaying, &sz, &v);
    return (int)v;
}

int main(int argc, char **argv)
{
    double secs = argc > 1 ? atof(argv[1]) : 3;
    int fd = shm_open(NANO7_RING_NAME, O_RDWR);
    Nano7AudioRing *r;
    uint32_t rate, frames, i, w;
    int during = 0;

    if (fd < 0) {
        perror("shm_open");
        return 1;
    }
    r = mmap(NULL, sizeof(*r) + NANO7_RING_BYTES, PROT_READ | PROT_WRITE,
             MAP_SHARED, fd, 0);
    if (r == MAP_FAILED) {
        perror("mmap");
        return 1;
    }
    AudioSessionInitialize(NULL, NULL, NULL, NULL);
    printf("before: other audio playing = %d\n", otherPlaying());
    rate = r->rate ? r->rate : 44100;
    frames = (uint32_t)(secs * rate);
    w = r->wr & ~3u;
    for (i = 0; i < frames; i++) {
        double f = i < frames / 2 ? 523.25 : 784.0;     /* C5, then G5 */
        double env = fmin(1.0, fmin(i, frames - i) / (0.02 * rate));
        int16_t s = (int16_t)(8000 * env * sin(2 * M_PI * f * i / rate));
        uint8_t *p = r->data;
        p[(w + 0) & (NANO7_RING_BYTES - 1)] = s & 0xff;
        p[(w + 1) & (NANO7_RING_BYTES - 1)] = s >> 8;
        p[(w + 2) & (NANO7_RING_BYTES - 1)] = s & 0xff;
        p[(w + 3) & (NANO7_RING_BYTES - 1)] = s >> 8;
        w += 4;
        if ((i & 1023) == 1023) {
            __atomic_store_n(&r->wr, w, __ATOMIC_RELEASE);
            usleep(1024 * 1000000ull / rate);
            if (i > frames / 2 && !during) {
                during = 1;
                printf("during: other audio playing = %d\n", otherPlaying());
            }
        }
    }
    __atomic_store_n(&r->wr, w, __ATOMIC_RELEASE);
    printf("wrote %u frames at %u Hz\n", frames, rate);
    return 0;
}
