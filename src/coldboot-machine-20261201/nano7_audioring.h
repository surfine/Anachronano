/*
 * nano7_audioring.h -- the PCM ring QEMU shares with the iOS app
 * (audio-out=shm:NAME, nano7_i2s.c; consumer ios/main.m).
 *
 * POSIX shared memory: a 64-byte header, then NANO7_RING_BYTES of raw s16le
 * stereo. One writer (QEMU, the guest's I2S TX FIFO), one reader (the app's
 * AudioQueue). The writer never waits: `wr` counts every byte ever written
 * and the reader, which keeps its own position, skips ahead when it falls
 * more than the ring behind. No locks, no system calls per sample.
 *
 * The same the other way for the nano's voice recorder (NANO7_MIC=shm:NAME):
 * one channel, written by the app (ios/mic.m), read by QEMU, which makes it and
 * sets rate, want and asks.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef NANO7_AUDIORING_H
#define NANO7_AUDIORING_H

#include <stdint.h>

#define NANO7_RING_MAGIC  0x4e374152u   /* "RA7N" */
#define NANO7_RING_BYTES  (256 * 1024)  /* 1.49 s at 44.1 kHz; power of 2 */
#define NANO7_RING_NAME   "/nano7.audio"
#define NANO7_MIC_NAME    "/nano7.mic"

typedef struct Nano7AudioRing {
    uint32_t magic;
    uint32_t rate;              /* frames / s, set by the guest */
    uint32_t size;              /* NANO7_RING_BYTES */
    uint32_t gen;               /* +1 on every QEMU start: the reader resyncs */
    uint32_t wr;                /* bytes written mod 2^32 (release store);
                                 * use unsigned differences */
    uint32_t want;              /* the microphone's: 1 the nano listens, for
                                 * its level meter, 2 and records it, */
    uint32_t asks;              /* as long as this goes on */
    uint8_t pad[36];
    uint8_t data[];
} Nano7AudioRing;

#endif
