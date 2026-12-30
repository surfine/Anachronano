/*
 * mediadec.c -- decodes AAC and Apple Lossless for the touch 4 emulator with
 * the iOS audio converter, and encodes AAC for the nano's recorder; why it is a process of its own and the protocol:
 * src/coldboot-machine-20261201/nano7_adec.h. Socket on descriptor 3.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include <poll.h>
#include <pthread.h>
#include <sys/uio.h>
#include <mach/mach.h>
#include "nano7_adec.h"

static thread_t me;

static void importance(int v)
{
    thread_precedence_policy_data_t p = { v };

    thread_policy_set(me, THREAD_PRECEDENCE_POLICY, (thread_policy_t)&p,
                      THREAD_PRECEDENCE_POLICY_COUNT);
}

static void *asked(void *opaque)
{
    struct pollfd f = { .fd = 3, .events = POLLIN };

    poll(&f, 1, -1);
    importance(0);
    return NULL;
}

/* The emulator starts this program before a song needs it. Loading Apple's
 * decoders takes 0.3 s: do it now, with a silent unit, behind everything else
 * that wants to run, until the first request comes. */
static void warm(Nano7Adec *d, int16_t *pcm)
{
    static const uint8_t quiet[] = {
        0x21, 0x00, 0x49, 0x90, 0x02, 0x19, 0x00, 0x23, 0x80,
    };
    const Nano7AdecCfg c = { .codec = NANO7_ADEC_AAC, .rate = 44100 };
    pthread_t t;

    me = mach_thread_self();
    importance(-20);
    if (!pthread_create(&t, NULL, asked, NULL)) {
        pthread_detach(t);
    }
    nano7_adec_init();
    nano7_adec_decode(d, &c, quiet, sizeof(quiet), pcm);
    nano7_adec_reset(d);
    importance(0);
}

/* in one go: the emulator takes what it finds and does not wait */
static bool answer(Nano7AdecRep *a, int16_t *pcm, size_t n)
{
    struct iovec v[2] = { { a, sizeof(*a) }, { pcm, n } };
    ssize_t k;

    do {
        k = writev(3, v, 2);
    } while (k < 0 && errno == EINTR);
    return k >= (ssize_t)sizeof(*a) &&
           nano7_adec_io(3, true, (uint8_t *)pcm + k - sizeof(*a),
                         n + sizeof(*a) - k);
}

int main(void)
{
    static int16_t pcm[NANO7_ADEC_MAX_BYTES / 2];
    static uint8_t au[65536];
    static Nano7Adec d;
    Nano7AdecReq q;
    Nano7AdecRep a;

    warm(&d, pcm);
    while (nano7_adec_io(3, false, &q, sizeof(q))) {
        if (!q.len) {
            nano7_adec_reset(&d);
            continue;
        }
        if (q.len > sizeof(au) || !nano7_adec_io(3, false, au, q.len)) {
            break;
        }
        a.frames = nano7_adec_decode(&d, &q.cfg, au, q.len, pcm);
        a.err = d.err;
        a.channels = d.cfg.channels;
        a.bytes = nano7_adec_size(&d.cfg, a.frames);
        if (!answer(&a, pcm, a.bytes)) {
            break;
        }
    }
    return 0;
}
