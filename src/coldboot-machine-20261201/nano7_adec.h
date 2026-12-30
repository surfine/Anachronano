/*
 * nano7_adec.h -- AAC and Apple Lossless decoding for the media co-processor
 * model (nano7_adsp.c): one raw access unit in, its s16 PCM out, with the
 * AudioToolbox converter of the host (macOS, iOS 5). The library is loaded at
 * run time, so no build needs to link it; elsewhere nano7_adec_decode()
 * returns NANO7_ADEC_NONE.  And the other way for the nano's recorder
 * (NANO7_ADEC_ENC): 1024 frames of PCM in, an AAC access unit out; what is
 * counted in frames elsewhere is then its length in bytes, 0 for the first
 * units, which the encoder keeps back.
 *
 * NANO7_ADEC_REMOTE (the touch 4 emulator): the same functions hand the work
 * to a helper process, mediadec (tools/native-run/mediadec.c, built from this
 * file without that macro). The native-run engine keeps 0x38000000..0x39ffffff
 * for the guest's registers, where iOS 5 has part of its audio libraries, so
 * they cannot run inside the emulator.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef HW_ARM_NANO7_ADEC_H
#define HW_ARM_NANO7_ADEC_H

#include <stdbool.h>
#include <stdint.h>
#include <string.h>

#define NANO7_ADEC_MAX_FRAMES 4096      /* frames per access unit (ALAC) */
#define NANO7_ADEC_MAX_BYTES  (NANO7_ADEC_MAX_FRAMES * 4)   /* of an answer */
#define NANO7_ADEC_NONE       (-1)      /* this host has no such decoder */
#define NANO7_ADEC_BAD        (-2)      /* the access unit does not decode */
#define NANO7_ADEC_LATER      (-3)      /* no answer yet (nano7_adec_take) */

/* HEAAC: AAC with spectral band replication, twice the core's rate and frames */
enum { NANO7_ADEC_AAC = 1, NANO7_ADEC_ALAC, NANO7_ADEC_HEAAC, NANO7_ADEC_ENC };

typedef struct Nano7AdecCfg {
    int codec;                          /* 0: none */
    unsigned rate;                      /* of the PCM */
    unsigned channels;                  /* set from the access unit */
    unsigned depth, pb, mb, kb;         /* Apple Lossless */
    unsigned bits;                      /* per second, of what is encoded */
} Nano7AdecCfg;

typedef struct Nano7Adec {
    Nano7AdecCfg cfg;                   /* of the open converter */
    void *conv;
    const uint8_t *au;                  /* waiting input, NULL when taken */
    unsigned au_len;
    int32_t err;                        /* last AudioToolbox status */
    int64_t desc[2];                    /* AudioStreamPacketDescription */
} Nano7Adec;

/* bits [*pos, *pos + n) of the access unit, 0 past its end */
static inline unsigned nano7_adec_bits(const uint8_t *p, unsigned len,
                                       unsigned *pos, unsigned n)
{
    unsigned v = 0;

    for (; n; n--, (*pos)++) {
        v = v << 1 | (*pos / 8 < len ? p[*pos / 8] >> (7 - *pos % 8) & 1 : 0);
    }
    return v;
}

/*
 * Channels of an access unit, from its first channel element (0: none found).
 * Both formats start with 3-bit element tags, 0 = one channel, 1 = a pair;
 * AAC may put data stream (4) and fill (6) elements in front. HE-AAC v2 codes
 * one channel plus parametric stereo; the firmware takes it as mono (stereo
 * PCM would play at half speed), so the stereo part is not used.
 */
static inline unsigned nano7_adec_channels(int codec, const uint8_t *p,
                                           unsigned len)
{
    unsigned pos = 0, n;

    while (pos / 8 < len) {
        switch (nano7_adec_bits(p, len, &pos, 3)) {
        case 0:
            return 1;
        case 1:
            return 2;
        case 4:
            if (codec == NANO7_ADEC_ALAC) {
                return 0;
            }
            nano7_adec_bits(p, len, &pos, 4);
            if (nano7_adec_bits(p, len, &pos, 1)) {     /* byte aligned */
                n = nano7_adec_bits(p, len, &pos, 8);
                n += n == 255 ? nano7_adec_bits(p, len, &pos, 8) : 0;
                pos = (pos + 7) & ~7u;
            } else {
                n = nano7_adec_bits(p, len, &pos, 8);
                n += n == 255 ? nano7_adec_bits(p, len, &pos, 8) : 0;
            }
            pos += n * 8;
            break;
        case 6:
            if (codec == NANO7_ADEC_ALAC) {
                return 0;
            }
            n = nano7_adec_bits(p, len, &pos, 4);
            n += n == 15 ? nano7_adec_bits(p, len, &pos, 8) - 1 : 0;
            pos += n * 8;
            break;
        default:
            return 0;
        }
    }
    return 0;
}

/* what goes over the socket: request, access unit -> reply, PCM */
typedef struct Nano7AdecReq {
    uint32_t len;                       /* 0: forget the stream, no reply */
    Nano7AdecCfg cfg;
} Nano7AdecReq;

typedef struct Nano7AdecRep {
    int32_t frames, err;
    uint32_t channels, bytes;           /* bytes: what follows */
} Nano7AdecRep;

/* the size of an answer */
static inline size_t nano7_adec_size(const Nano7AdecCfg *c, int frames)
{
    return frames <= 0 ? 0 : c->codec == NANO7_ADEC_ENC ? frames :
           (size_t)frames * 2 * c->channels;
}

#include <errno.h>
#include <unistd.h>

static inline bool nano7_adec_io(int fd, bool wr, void *p, size_t n)
{
    uint8_t *b = p;

    while (n) {
        ssize_t k = wr ? write(fd, b, n) : read(fd, b, n);

        if (k > 0) {
            b += k;
            n -= k;
        } else if (k == 0 || errno != EINTR) {
            return false;
        }
    }
    return true;
}

#ifdef NANO7_ADEC_REMOTE
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <sys/wait.h>
#include <mach-o/dyld.h>

extern char **environ;

static struct {
    int fd, starts;                     /* fd: 0 = not running */
    unsigned good;                      /* answers since the start */
    unsigned drop;                      /* answers to come that nobody wants */
    pid_t pid;
} nano7_mediadec;

static inline void nano7_adec_stop(const char *why)
{
    fprintf(stderr, "[nano7-adsp] mediadec: %s\n", why);
    if (nano7_mediadec.fd) {
        close(nano7_mediadec.fd);
        nano7_mediadec.fd = 0;
    }
    if (nano7_mediadec.pid > 0) {
        kill(nano7_mediadec.pid, SIGKILL);
        waitpid(nano7_mediadec.pid, NULL, 0);
        nano7_mediadec.pid = 0;
    }
    nano7_mediadec.drop = 0;
}

/* start mediadec (next to this executable, or NANO7_MEDIADEC) if it does not
 * run; it gets ready while the emulator runs on. It ends with the socket. */
static inline bool nano7_adec_init(void)
{
    char path[1100];
    uint32_t sz = 1024;
    const char *helper = getenv("NANO7_MEDIADEC");
    posix_spawn_file_actions_t fa;
    int sv[2], one = 1, room = 65536, i;
    char *argv[2], *slash;

    if (nano7_mediadec.fd) {
        return true;
    }
    if (nano7_mediadec.starts >= 3) {
        return false;
    }
    nano7_mediadec.starts++;
    nano7_mediadec.good = 0;
    if (!helper) {
        if (_NSGetExecutablePath(path, &sz) || !(slash = strrchr(path, '/'))) {
            return false;
        }
        strcpy(slash, "/mediadec");
        helper = path;
    }
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv)) {
        return false;
    }
    setsockopt(sv[0], SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    for (i = 0; i < 2; i++) {           /* a whole unit in one go */
        setsockopt(sv[i], SOL_SOCKET, SO_SNDBUF, &room, sizeof(room));
        setsockopt(sv[i], SOL_SOCKET, SO_RCVBUF, &room, sizeof(room));
    }
    fcntl(sv[0], F_SETFD, FD_CLOEXEC);
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_adddup2(&fa, sv[1], 3);
    argv[0] = (char *)helper;
    argv[1] = NULL;
    i = posix_spawn(&nano7_mediadec.pid, helper, &fa, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&fa);
    close(sv[1]);
    nano7_mediadec.fd = sv[0];
    if (i) {
        nano7_mediadec.pid = 0;
        nano7_adec_stop("cannot be started");
        return false;
    }
    return true;
}

static inline void nano7_adec_reset(Nano7Adec *d)
{
    Nano7AdecReq q = { .len = 0 };

    if (nano7_mediadec.fd &&
        !nano7_adec_io(nano7_mediadec.fd, true, &q, sizeof(q))) {
        nano7_adec_stop("gone");
    }
}

/*
 * In two steps, so that the emulator does not stand still meanwhile: ask with
 * one access unit, then take (its frames, or NANO7_ADEC_LATER: call again).
 * Whoever does not want the answer any more says so with nano7_adec_drop().
 */
static inline bool nano7_adec_ask(Nano7Adec *d, const Nano7AdecCfg *want,
                                  const uint8_t *au, unsigned len)
{
    Nano7AdecReq q = { .len = len, .cfg = *want };
    struct iovec v[2] = { { &q, sizeof(q) }, { (void *)au, len } };
    ssize_t k;

    /* a new one may still be loading, beside a busy emulator */
    if (nano7_mediadec.drop > (nano7_mediadec.good ? 1 : 4)) {
        nano7_adec_stop("does not answer");
    }
    if (!len || !nano7_adec_init()) {
        return false;
    }
    do {
        k = writev(nano7_mediadec.fd, v, 2);
    } while (k < 0 && errno == EINTR);
    if (k < (ssize_t)sizeof(q) ||
        !nano7_adec_io(nano7_mediadec.fd, true, (uint8_t *)au + k - sizeof(q),
                       len + sizeof(q) - k)) {
        nano7_adec_stop("gone");
        return false;
    }
    return true;
}

static inline void nano7_adec_drop(Nano7Adec *d)
{
    nano7_mediadec.drop++;
}

static inline int nano7_adec_take(Nano7Adec *d, int16_t *pcm, int wait_ms)
{
    Nano7AdecRep a;
    size_t want, got;
    ssize_t k;

    for (;;) {
        struct pollfd p = { .fd = nano7_mediadec.fd, .events = POLLIN };
        /* the answer in one go, unless another one may be behind it */
        struct iovec v[2] = {
            { &a, sizeof(a) }, { pcm, NANO7_ADEC_MAX_BYTES },
        };
        struct msghdr m = { .msg_iov = v, .msg_iovlen = nano7_mediadec.drop ? 1 : 2 };

        if (!nano7_mediadec.fd) {
            return NANO7_ADEC_NONE;
        }
        k = recvmsg(nano7_mediadec.fd, &m, MSG_DONTWAIT);
        if (k < 0 && errno == EINTR) {
            continue;
        }
        if (k < 0 && errno == EAGAIN) {
            if (wait_ms && poll(&p, 1, wait_ms) > 0) {
                continue;
            }
            return NANO7_ADEC_LATER;
        }
        if (k <= 0 || (k < (ssize_t)sizeof(a) &&
                       !nano7_adec_io(nano7_mediadec.fd, false,
                                      (uint8_t *)&a + k, sizeof(a) - k)) ||
            a.frames > NANO7_ADEC_MAX_BYTES || a.channels > 2 ||
            a.bytes > NANO7_ADEC_MAX_BYTES) {
            break;
        }
        got = k > (ssize_t)sizeof(a) ? k - sizeof(a) : 0;
        want = a.bytes;
        if (got > want ||
            !nano7_adec_io(nano7_mediadec.fd, false, (uint8_t *)pcm + got,
                           want - got)) {
            break;
        }
        if (nano7_mediadec.drop) {
            nano7_mediadec.drop--;
            continue;
        }
        if (++nano7_mediadec.good == 100) {
            nano7_mediadec.starts = 1;      /* it works: may fail again */
        }
        d->cfg.channels = a.channels;
        d->err = a.err;
        return a.frames;
    }
    nano7_adec_stop("gone");
    return NANO7_ADEC_NONE;
}
#elif defined(__APPLE__)
#include <dlfcn.h>

/* the few AudioToolbox declarations needed (AudioConverter.h, CoreAudioTypes.h) */
typedef struct {
    double rate;
    uint32_t id, flags, packet_bytes, packet_frames, frame_bytes, channels;
    uint32_t bits, reserved;
} Nano7Asbd;
typedef struct {
    uint32_t count;
    struct {
        uint32_t channels, bytes;
        void *data;
    } b[1];
} Nano7Abl;
typedef struct {
    int64_t start;
    uint32_t frames, bytes;
} Nano7Aspd;
typedef struct {
    uint32_t type, subtype, maker;
} Nano7Acd;
typedef int32_t Nano7AdecInput(void *, uint32_t *, Nano7Abl *, Nano7Aspd **,
                               void *);

static struct {
    bool tried;
    int32_t (*create)(const Nano7Asbd *, const Nano7Asbd *, void **);
    int32_t (*one)(const Nano7Asbd *, const Nano7Asbd *, uint32_t,
                   const Nano7Acd *, void **);
    int32_t (*dispose)(void *);
    int32_t (*reset)(void *);
    int32_t (*set)(void *, uint32_t, uint32_t, const void *);
    int32_t (*fill)(void *, Nano7AdecInput *, void *, uint32_t *, Nano7Abl *,
                    Nano7Aspd *);
} nano7_at;

#define NANO7_ADEC_DRY 0x6e376472       /* "no more input yet", ours */

/* call it on the main thread first: iOS 5 stops a process (SIGTRAP) that
 * loads CoreFoundation on another one */
static bool nano7_adec_init(void)
{
    if (!nano7_at.tried) {
        void *h = dlopen("/System/Library/Frameworks/AudioToolbox.framework/"
                         "AudioToolbox", RTLD_LAZY);

        nano7_at.tried = true;
        if (h) {
            nano7_at.create = dlsym(h, "AudioConverterNew");
            nano7_at.one = dlsym(h, "AudioConverterNewSpecific");
            nano7_at.dispose = dlsym(h, "AudioConverterDispose");
            nano7_at.reset = dlsym(h, "AudioConverterReset");
            nano7_at.set = dlsym(h, "AudioConverterSetProperty");
            nano7_at.fill = dlsym(h, "AudioConverterFillComplexBuffer");
        }
    }
    return nano7_at.create && nano7_at.dispose && nano7_at.reset &&
           nano7_at.set && nano7_at.fill;
}

static int32_t nano7_adec_input(void *conv, uint32_t *packets, Nano7Abl *abl,
                                Nano7Aspd **desc, void *opaque)
{
    Nano7Adec *d = opaque;
    Nano7Aspd *pd = (Nano7Aspd *)d->desc;

    if (!d->au) {
        *packets = 0;
        return NANO7_ADEC_DRY;
    }
    if (d->cfg.codec == NANO7_ADEC_ENC) {
        uint32_t frame = 2 * d->cfg.channels, n = d->au_len / frame;

        *packets = n < *packets ? n : *packets;
        abl->b[0].channels = d->cfg.channels;
        abl->b[0].bytes = *packets * frame;
        abl->b[0].data = (void *)d->au;
        d->au_len -= *packets * frame;
        d->au = d->au_len >= frame ? d->au + *packets * frame : NULL;
        return 0;
    }
    *packets = 1;
    abl->b[0].channels = d->cfg.channels;
    abl->b[0].bytes = d->au_len;
    abl->b[0].data = (void *)d->au;
    if (desc) {
        pd->start = 0;
        pd->frames = 0;
        pd->bytes = d->au_len;
        *desc = pd;
    }
    d->au = NULL;
    return 0;
}

static inline void nano7_adec_reset(Nano7Adec *d)
{
    if (d->conv) {
        nano7_at.reset(d->conv);
    }
}

static inline bool nano7_adec_open(Nano7Adec *d, const Nano7AdecCfg *c)
{
    bool alac = c->codec == NANO7_ADEC_ALAC, he = c->codec == NANO7_ADEC_HEAAC;
    bool enc = c->codec == NANO7_ADEC_ENC;
    Nano7Asbd in = {
        .rate = c->rate, .id = alac ? 0x616c6163 /* alac */ :
            he ? 0x61616368 /* aach */ :
            0x61616320 /* aac */,
        .flags = alac ? (c->depth == 24 ? 3 : c->depth == 20 ? 2 : 1) : 0,
        .packet_frames = alac ? NANO7_ADEC_MAX_FRAMES : he ? 2048 : 1024,
        .channels = c->channels,
    }, out = {
        .rate = c->rate, .id = 0x6c70636d, .flags = 4 | 8,  /* s16, packed */
        .packet_bytes = 2 * c->channels, .packet_frames = 1,
        .frame_bytes = 2 * c->channels, .channels = c->channels, .bits = 16,
    };

    if (d->conv) {
        nano7_at.dispose(d->conv);
        d->conv = NULL;
    }
    d->cfg = *c;
    if (!nano7_adec_init()) {
        return false;
    }
    if (enc && nano7_at.one) {          /* iOS 5's first choice is a chip that
                                         * not everybody gets */
        static const Nano7Acd own = { 0x61656e63 /* aenc */,
                                      0x61616320 /* aac */,
                                      0x6170706c /* appl */ };

        d->err = nano7_at.one(&out, &in, 1, &own, &d->conv);
    }
    if (!enc || !nano7_at.one || d->err) {
        d->err = nano7_at.create(enc ? &out : &in, enc ? &in : &out,
                                 &d->conv);
    }
    if (d->err) {
        d->conv = NULL;
        if (enc) {                      /* the next unit tries it again */
            d->cfg.channels = 0;
        }
        return false;
    }
    if (enc && c->bits) {               /* else its own idea of it */
        nano7_at.set(d->conv, 0x62726174 /* brat */, sizeof(c->bits), &c->bits);
    }
    if (alac) {                         /* ALACSpecificConfig, big endian */
        uint8_t ck[24] = {
            0, 0, NANO7_ADEC_MAX_FRAMES >> 8, 0, 0, c->depth, c->pb, c->mb,
            c->kb, c->channels, 0, 255, 0, 0, 0, 0, 0, 0, 0, 0,
            c->rate >> 24, c->rate >> 16, c->rate >> 8, c->rate,
        };

        d->err = nano7_at.set(d->conv, 0x646d6763 /* dmgc */, sizeof(ck), ck);
        if (d->err) {
            nano7_at.dispose(d->conv);
            d->conv = NULL;
            return false;
        }
    }
    return true;
}

/*
 * Decode one access unit into pcm (room for NANO7_ADEC_MAX_FRAMES frames of
 * two channels). Returns the frames, or NANO7_ADEC_NONE / NANO7_ADEC_BAD.
 */
static inline int nano7_adec_decode(Nano7Adec *d, const Nano7AdecCfg *want,
                                    const uint8_t *au, unsigned len,
                                    int16_t *pcm)
{
    Nano7AdecCfg c = *want;
    Nano7Abl abl = { .count = 1 };
    bool enc = c.codec == NANO7_ADEC_ENC;
    uint32_t n = enc ? 1 : NANO7_ADEC_MAX_FRAMES;
    Nano7Aspd one = { 0 };

    if (!enc) {
        c.channels = nano7_adec_channels(c.codec, au, len);
    }
    if (!c.channels) {
        return NANO7_ADEC_BAD;
    }
    if (memcmp(&c, &d->cfg, sizeof(c)) && !nano7_adec_open(d, &c)) {
        return NANO7_ADEC_NONE;
    }
    if (!d->conv) {
        return NANO7_ADEC_NONE;
    }
    abl.b[0].channels = c.channels;
    abl.b[0].bytes = enc ? NANO7_ADEC_MAX_BYTES : n * 2 * c.channels;
    abl.b[0].data = pcm;
    d->au = au;
    d->au_len = len;
    d->err = nano7_at.fill(d->conv, nano7_adec_input, d, &n, &abl,
                           enc ? &one : NULL);
    d->au = NULL;
    if (d->err && d->err != NANO7_ADEC_DRY) {
        nano7_at.reset(d->conv);
        return NANO7_ADEC_BAD;
    }
    return enc ? n * one.bytes : n;
}
#else
static inline bool nano7_adec_init(void)
{
    return false;
}

static inline void nano7_adec_reset(Nano7Adec *d)
{
}

static inline int nano7_adec_decode(Nano7Adec *d, const Nano7AdecCfg *want,
                                    const uint8_t *au, unsigned len,
                                    int16_t *pcm)
{
    return NANO7_ADEC_NONE;
}
#endif

#ifndef NANO7_ADEC_REMOTE
/* the same two steps where the decoder is in this process */
static int16_t nano7_adec_pcm[NANO7_ADEC_MAX_BYTES / 2];
static int nano7_adec_got;

static inline bool nano7_adec_ask(Nano7Adec *d, const Nano7AdecCfg *want,
                                  const uint8_t *au, unsigned len)
{
    nano7_adec_got = nano7_adec_decode(d, want, au, len, nano7_adec_pcm);
    return true;
}

static inline void nano7_adec_drop(Nano7Adec *d)
{
}

static inline int nano7_adec_take(Nano7Adec *d, int16_t *pcm, int wait_ms)
{
    memcpy(pcm, nano7_adec_pcm, nano7_adec_size(&d->cfg, nano7_adec_got));
    return nano7_adec_got;
}
#endif

#endif /* HW_ARM_NANO7_ADEC_H */
