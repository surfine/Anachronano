/*
 * nano7_i2s.c -- I2S controller 0 (0x3ca00000, audio out) of the iPod nano
 * 7G (S5L8740) with a PCM sink on the host.
 *
 * RE (Session 27, snap6; docs/research/audio-path.md):
 *   +0x00 ctrl     enable writes 1; shutdown 0x080bdf38 writes 0 and spins
 *                  until bit 1 is SET -> bit 1 always reads 1
 *   +0x04 format   (old & 0x780) | 0x0b000019 (+0x40 for 24-bit words);
 *                  start ORs 0x80          +0x30 = 0x1000 (stored)
 *   +0x08 TX ctrl  start |= 6, stop &= ~4
 *   +0x10 TX FIFO  fed by DMA engine 1 (request line 10): s16 halfwords,
 *                  L/R interleaved
 *   +0x34 RX ctrl  the same for the voice recorder
 *   +0x38 RX FIFO  read by DMA engine 1 channel 0, as the TX FIFO is fed
 *   +0x3c status   W1C; bit15 TX underrun, bit16 RX overrun -> reads 0
 *   +0x40 divisor  272 (0x110) = 44.1 kHz, 250 (0xfa) = 48 kHz, ... ~12 MHz /
 *                  divisor; start writes 0x96 first, the rate routine then
 *                  writes the real divisor
 * No IRQ; the DMA engine paces playback, so the divisor sets the DMA rate
 * (nano7_dma_set_fifo_rate, 4 bytes per frame).
 *
 * Sink (audio-out=FILE / run.sh --audio-out): every byte written to the TX
 * FIFO is appended: raw s16le stereo, a WAV header when the name ends in
 * ".wav" (sizes patched at exit), non-blocking for a FIFO (dropped when no
 * reader keeps up). The exit summary gives seconds and peak level, to tell
 * real music from silence.
 *
 * Shared ring (audio-out=shm:NAME, the touch 4 app): the stream goes into a
 * POSIX shared-memory ring (nano7_audioring.h) that the app plays through
 * an AudioQueue, so iOS routes it to the speaker, headphones, Bluetooth or
 * a Dock accessory. The writer never blocks and makes no system call per
 * sample; the guest's rate is in the ring header.
 *
 * Host audio (audiodev=ID, run.sh --audiodev, the macOS app): the same
 * stream also goes to a QEMU -audiodev (CoreAudio on macOS) through a ring
 * buffer. The guest's DMA paces the producer at the I2S rate and the host
 * device the consumer; whatever the ring holds beyond I2S_LAT_MAX_MS is
 * dropped (oldest first), so latency stays bounded if the two clocks
 * drift or the guest is fast-forwarded, and an empty ring plays silence
 * (pause, no music).
 *
 * Microphone (NANO7_MIC=shm:NAME, the touch 4 app): while the OS records, the
 * app fills another shared ring from iOS's microphone, one channel; both of
 * the nano's get it.  The microphone is the clock: a pass ends when its samples
 * are there, and is silent only when there is nothing for MIC_LATE_MS.  The
 * first ones take iOS a while.  NANO7_MIC=FILE, for tests: raw s16le, one
 * channel, again and again.  nano7_codec.c then has a plug with a microphone.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include "nano7_i2s.h"
#include "nano7_dma.h"
#include "nano7_audioring.h"
#include "nano7_clock.h"
#include <sys/mman.h>
#include "migration/vmstate.h"
#include "audio/audio.h"
#include "qemu/timer.h"
#include "qapi/error.h"
#include "exec/address-spaces.h"

#define I2S_SIZE        0x1000
#define I2S_TX_FIFO     0x10
#define I2S_RX_CTRL     0x34
#define I2S_RX_FIFO     0x38
#define RX_ON           4u
#define I2S_BUF         65536
#define I2S_RING        (512 * 1024)    /* 2.9 s at 44.1 kHz */
#define I2S_LAT_MAX_MS  250
#define I2S_LAT_KEEP_MS 80              /* what is left after a trim */
#define I2S_PRIME_MS    60              /* the DMA writes 4 KB (23 ms) bursts:
                                         * buffer more before playing */
#define I2S_STOP_MS     250             /* dry this long = stopped */
#define MIC_FIRST_MS    1500
#define MIC_LATE_MS     100
#define MIC_ASKS_MS     5000        /* it stops for 1 s when a memo begins */
#define MIC_KEPT_MS     1000

typedef struct Nano7I2sState {
    MemoryRegion mr;
    hwaddr base;
    uint32_t regs[I2S_SIZE / 4];
    uint32_t rate;              /* frames / s */
    bool nano6;
    int fd;
    bool wav, fifo;
    uint8_t buf[I2S_BUF];
    unsigned buf_len;
    uint64_t bytes, dropped;
    int peak;
    int64_t last_audible_ms;    /* realtime ms of last non-silent TX batch */
    /* host audio */
    QEMUSoundCard card;
    SWVoiceOut *voice;
    bool muted;                 /* host audio muted (menu) */
    uint8_t *ring;
    unsigned ring_rd, ring_fill;
    bool primed;                /* enough buffered: draining */
    int64_t dry_since;          /* realtime ms the ring ran empty, or 0 */
    uint64_t trimmed, underruns;
    Nano7AudioRing *shm;        /* audio-out=shm:NAME */
    Nano7AudioRing *mic;        /* NANO7_MIC=shm:NAME */
    uint32_t mic_rd;
    int64_t mic_asked;          /* realtime ms: the last pass */
    int64_t mic_dry;            /* realtime ms since when it is waited for */
    int64_t mic_kept;           /* realtime ms: the last of it was encoded */
    bool mic_heard;             /* there were samples since the start */
    char *mic_file;             /* NANO7_MIC=FILE */
    gsize mic_len, mic_pos;
} Nano7I2sState;

static Nano7I2sState *i2s_singleton;

static uint32_t i2s_rate_for(uint32_t div)
{
    static const uint32_t rates[] = { 8000, 11025, 12000, 16000, 22050, 24000,
                                      32000, 44100, 48000 };
    uint32_t r = div ? 12000000 / div : 44100, best = 44100, i;

    for (i = 0; i < ARRAY_SIZE(rates); i++) {   /* snap to a standard rate */
        if (abs((int)rates[i] - (int)r) < abs((int)best - (int)r)) {
            best = rates[i];
        }
    }
    return best;
}

static void i2s_wav_header(Nano7I2sState *s)
{
    uint8_t h[44];
    uint32_t data = s->bytes > 0xffffffd3u ? 0xffffffd3u : s->bytes;

    memcpy(h, "RIFF", 4);
    stl_le_p(h + 4, data + 36);
    memcpy(h + 8, "WAVEfmt ", 8);
    stl_le_p(h + 16, 16);
    stw_le_p(h + 20, 1);                /* PCM */
    stw_le_p(h + 22, 2);                /* stereo */
    stl_le_p(h + 24, s->rate);
    stl_le_p(h + 28, s->rate * 4);
    stw_le_p(h + 32, 4);
    stw_le_p(h + 34, 16);
    memcpy(h + 36, "data", 4);
    stl_le_p(h + 40, data);
    if (pwrite(s->fd, h, sizeof(h), 0) != sizeof(h)) {
        fprintf(stderr, "[nano7-i2s] WAV header write failed\n");
    }
}

static void i2s_flush(Nano7I2sState *s)
{
    ssize_t n;

    if (s->fd < 0 || !s->buf_len) {
        s->buf_len = 0;
        return;
    }
    n = write(s->fd, s->buf, s->buf_len);
    if (n < (ssize_t)s->buf_len) {
        s->dropped += s->buf_len - MAX(n, 0);
    }
    s->buf_len = 0;
}

/* ------------------------------------------------------- host audio --- */
static void i2s_ring_put(Nano7I2sState *s, uint8_t b)
{
    unsigned max = (uint64_t)s->rate * 4 * I2S_LAT_MAX_MS / 1000;

    if (s->ring_fill >= max) {          /* too far ahead: drop the oldest */
        unsigned keep = (uint64_t)s->rate * 4 * I2S_LAT_KEEP_MS / 1000 & ~3u;
        unsigned drop = s->ring_fill - keep;

        s->ring_rd = (s->ring_rd + drop) % I2S_RING;
        s->ring_fill = keep;
        s->trimmed += drop;
    }
    s->ring[(s->ring_rd + s->ring_fill) % I2S_RING] = b;
    s->ring_fill++;
}

/* the host device wants up to `avail` bytes */
static void i2s_audio_cb(void *opaque, int avail)
{
    Nano7I2sState *s = opaque;
    int64_t now = qemu_clock_get_ms(QEMU_CLOCK_REALTIME);

    /* nothing new since I2S_STOP_MS = the music stopped: prime again so the
     * next start does not stutter (an empty ring after a callback is
     * normal: QEMU's mixer buffers what it was given) */
    if (s->ring_fill >= 4) {
        s->dry_since = 0;
    } else if (!s->dry_since) {
        s->dry_since = now;
    } else if (s->primed && now - s->dry_since > I2S_STOP_MS) {
        s->primed = false;
        s->underruns++;
    }
    if (!s->primed) {
        if (s->ring_fill < (uint64_t)s->rate * 4 * I2S_PRIME_MS / 1000) {
            return;                     /* silence until primed */
        }
        s->primed = true;
    }
    while (avail > 0 && s->ring_fill >= 4) {
        unsigned n = MIN(MIN((unsigned)avail, s->ring_fill & ~3u),
                         I2S_RING - s->ring_rd);
        size_t done = AUD_write(s->voice, s->ring + s->ring_rd, n);

        if (!done) {
            break;
        }
        s->ring_rd = (s->ring_rd + done) % I2S_RING;
        s->ring_fill -= done;
        avail -= done;
    }
}

static void i2s_open_voice(Nano7I2sState *s)
{
    struct audsettings as = {
        .freq = s->rate, .nchannels = 2, .fmt = AUDIO_FORMAT_S16,
        .endianness = 0,
    };

    s->voice = AUD_open_out(&s->card, s->voice, "nano7.i2s0", s, i2s_audio_cb,
                            &as);
    if (s->voice) {
        AUD_set_active_out(s->voice, 1);
        AUD_set_volume_out(s->voice, s->muted, 255, 255);
    }
    s->ring_rd = s->ring_fill = 0;
    s->primed = false;
    s->dry_since = 0;
}

void nano7_i2s_set_mute(bool mute)
{
    Nano7I2sState *s = i2s_singleton;

    if (!s) {
        return;
    }
    s->muted = mute;
    if (s->voice) {
        AUD_set_volume_out(s->voice, mute, 255, 255);
    }
    fprintf(stderr, "[nano7-i2s] host audio %s\n", mute ? "muted" : "on");
}

bool nano7_i2s_muted(void)
{
    return i2s_singleton && i2s_singleton->muted;
}

static void i2s_summary(void)
{
    Nano7I2sState *s = i2s_singleton;

    if (!s) {
        return;
    }
    i2s_flush(s);
    if (s->fd >= 0 && s->wav) {
        i2s_wav_header(s);
    }
    fprintf(stderr, "[nano7-i2s] summary: %" PRIu64 " bytes = %.1f s of "
            "%u Hz s16 stereo, peak %d / 32767%s, %" PRIu64 " dropped\n",
            s->bytes, s->rate ? s->bytes / 4.0 / s->rate : 0, s->rate,
            s->peak, s->peak ? "" : " (silence)", s->dropped);
    if (s->voice) {
        fprintf(stderr, "[nano7-i2s] host audio: %" PRIu64 " bytes trimmed "
                "(latency cap), %" PRIu64 " stops\n", s->trimmed,
                s->underruns);
    }
}

static void i2s_set_rate(Nano7I2sState *s)
{
    /* Nano 6 programs 136. Model the clock as 6 MHz (nominal 44.1 kHz). */
    uint32_t r = i2s_rate_for(s->regs[0x40 / 4] * (s->nano6 ? 2 : 1));

    if (r != s->rate) {
        s->rate = r;
        fprintf(stderr, "[nano7-i2s] sample rate %u Hz (divisor %u)\n", r,
                s->regs[0x40 / 4]);
        if (s->fd >= 0 && s->wav) {
            i2s_wav_header(s);
        }
        if (s->voice) {
            i2s_open_voice(s);
        }
    }
    if (s->shm) {
        __atomic_store_n(&s->shm->rate, s->rate, __ATOMIC_RELEASE);
    }
    if (s->mic) {
        __atomic_store_n(&s->mic->rate, s->rate, __ATOMIC_RELEASE);
    }
    nano7_dma_set_fifo_rate(s->base + I2S_TX_FIFO, s->rate * 4);
    nano7_dma_set_fifo_rate(s->base + I2S_RX_FIFO, s->rate * 4);
    nano7_dma_set_fifo_rate(NANO7_FM_FIFO, s->rate * 4);
}

/* ------------------------------------------------------- microphone --- */
/* the OS started or stopped the recorder, or a state was loaded */
static void mic_want(Nano7I2sState *s)
{
    int64_t kept = qemu_clock_get_ms(QEMU_CLOCK_REALTIME) - s->mic_kept;
    uint32_t on = !(s->regs[I2S_RX_CTRL / 4] & RX_ON) ? 0 :
                  s->mic_kept && kept < MIC_KEPT_MS ? 2 : 1;

    if (!s->mic || s->mic->want == on) {
        return;
    }
    if (!s->mic->want || !on) {
        s->mic_rd = __atomic_load_n(&s->mic->wr, __ATOMIC_ACQUIRE);
        s->mic_dry = 0;
        s->mic_heard = false;
        fprintf(stderr, "[nano7-i2s] microphone %s\n", on ? "on" : "off");
    }
    __atomic_store_n(&s->mic->want, on, __ATOMIC_RELEASE);
}

void nano7_i2s_kept(void)
{
    if (i2s_singleton) {
        i2s_singleton->mic_kept = qemu_clock_get_ms(QEMU_CLOCK_REALTIME);
    }
}

/* the OS leaves the receiver on, but takes nothing any more */
bool nano7_i2s_recording(void)
{
    Nano7I2sState *s = i2s_singleton;

    return s && (s->regs[I2S_RX_CTRL / 4] & RX_ON) && s->mic_asked &&
           qemu_clock_get_ms(QEMU_CLOCK_REALTIME) - s->mic_asked < MIC_ASKS_MS;
}

bool nano7_i2s_rx_waits(size_t bytes)
{
    Nano7I2sState *s = i2s_singleton;

    return s && s->mic && __atomic_load_n(&s->mic->wr, __ATOMIC_ACQUIRE) -
                          s->mic_rd >= bytes / 2;
}

bool nano7_i2s_rx_wait(size_t bytes)
{
    Nano7I2sState *s = i2s_singleton;
    int64_t now = qemu_clock_get_ms(QEMU_CLOCK_REALTIME);

    if (s) {
        s->mic_asked = now;
    }
    if (s && s->mic) {
        __atomic_store_n(&s->mic->asks, s->mic->asks + 1, __ATOMIC_RELEASE);
    }
    if (!s || !s->mic || nano7_i2s_rx_waits(bytes)) {
        if (s) {
            s->mic_dry = 0;
        }
        return false;
    }
    if (!s->mic_dry) {
        s->mic_dry = now;
    }
    /* once it has been too long there is only silence, until some comes */
    return now - s->mic_dry < (s->mic_heard ? MIC_LATE_MS : MIC_FIRST_MS);
}

void nano7_i2s_rx(void *samples, size_t bytes)
{
    Nano7I2sState *s = i2s_singleton;
    int16_t *out = samples;
    size_t n = bytes / 4, have = 0, i;

    if (s && s->mic) {
        const int16_t *in = (const int16_t *)s->mic->data;
        uint32_t wr = __atomic_load_n(&s->mic->wr, __ATOMIC_ACQUIRE);

        if (wr - s->mic_rd > NANO7_RING_BYTES * 3 / 4) {
            s->mic_rd = wr - NANO7_RING_BYTES / 2;  /* the guest stood still */
        }
        have = MIN(n, (wr - s->mic_rd) / 2);
        for (i = 0; i < have; i++) {
            out[2 * i] = out[2 * i + 1] =
                in[(s->mic_rd / 2 + i) & (NANO7_RING_BYTES / 2 - 1)];
        }
        s->mic_rd += have * 2;
        s->mic_heard |= have > 0;
        mic_want(s);                    /* is it still recorded? */
    } else if (s && s->mic_len) {
        for (; have < n; have++) {
            out[2 * have] = out[2 * have + 1] =
                lduw_le_p(s->mic_file + s->mic_pos);
            s->mic_pos = (s->mic_pos + 2) % s->mic_len;
        }
    }
    memset(out + 2 * have, 0, (n - have) * 4);
}

static uint64_t i2s_read(void *opaque, hwaddr off, unsigned size)
{
    Nano7I2sState *s = opaque;

    switch (off & ~3) {
    case 0x00:
        return s->regs[0] | 2;          /* idle / reset done */
    case 0x3c:
        return 0;                       /* no underrun / overrun */
    case I2S_TX_FIFO:
        return 0;
    default:
        return s->regs[off / 4];
    }
}

static void i2s_write(void *opaque, hwaddr off, uint64_t v, unsigned size)
{
    Nano7I2sState *s = opaque;
    unsigned i;

    if ((off & ~3) == I2S_TX_FIFO) {
        if (s->shm) {
            Nano7AudioRing *r = s->shm;
            uint32_t w = r->wr;

            for (i = 0; i < size; i++) {
                r->data[(w + i) & (NANO7_RING_BYTES - 1)] = v >> (8 * i);
            }
            __atomic_store_n(&r->wr, w + size, __ATOMIC_RELEASE);
        }
        for (i = 0; i < size; i++) {
            if (s->voice) {
                i2s_ring_put(s, v >> (8 * i));
            }
            if (s->fd < 0) {
                continue;
            }
            s->buf[s->buf_len++] = v >> (8 * i);
            if (s->buf_len == I2S_BUF) {
                i2s_flush(s);
            }
        }
        if (size == 2) {                /* track the level of real audio */
            int smp = abs((int16_t)v);

            s->peak = MAX(s->peak, smp);
        }
        s->bytes += size;
        return;
    }
    if (off == 0x3c) {
        return;                         /* W1C of always-clear bits */
    }
    s->regs[off / 4] = v;
    if (off == 0x40) {
        i2s_set_rate(s);
    } else if (off == I2S_RX_CTRL) {
        mic_want(s);
    }
}

/* NANO7_DIAG: a 1024-frame block (4096 B) that repeats bit-exact right after
 * itself at any 4-byte phase in the stream this writes to the shared ring */
static struct {
    uint8_t buf[32768];
    size_t fill, pos, hpos;
    uint64_t base, hcur, powb, hist[1024];
    int valid, have;
    uint64_t last_abs;
} i2s_d;

static bool i2s_diag_on(void)
{
    static int d = -1;

    if (d < 0) {
        d = getenv("NANO7_DIAG") != NULL;
    }
    return d;
}

static uint32_t i2s_ld32(const uint8_t *p)
{
    return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 |
           (uint32_t)p[3] << 24;
}

static uint32_t i2s_fnv(const uint8_t *p, size_t n)
{
    uint32_t h = 2166136261u;

    while (n--) {
        h = (h ^ *p++) * 16777619u;
    }
    return h;
}

#define I2S_RING_OBJ    0x08971b38u     /* what 0x08408e24 returns */

static void i2s_ring_hdr(uint8_t *h, size_t n)
{
    address_space_read(&address_space_memory, I2S_RING_OBJ,
                       MEMTXATTRS_UNSPECIFIED, h, n);
}

void nano7_i2s_ring_info(uint32_t *base, uint32_t *rd, uint32_t *wr,
                         uint32_t *size)
{
    uint8_t h[0x40];

    i2s_ring_hdr(h, sizeof(h));
    *base = i2s_ld32(h + 0);
    *rd = i2s_ld32(h + 12);
    *wr = i2s_ld32(h + 16);
    *size = i2s_ld32(h + 0x30);
}

/* NANO7_DIAG_RING: on a repeated block, write the ring object's header and
 * its whole sample buffer to a file, to see what the ring held then */
static void i2s_ring_dump(const char *tag)
{
    static int done;
    const char *f = getenv("NANO7_DIAG_RING");
    uint8_t h[0x300];
    uint32_t base, rd, wr, size;
    FILE *fp;
    uint8_t *buf;

    if (!f || done >= 4) {
        return;
    }
    done++;
    i2s_ring_hdr(h, sizeof(h));
    base = i2s_ld32(h + 0);
    rd = i2s_ld32(h + 12);
    wr = i2s_ld32(h + 16);
    size = i2s_ld32(h + 0x30);
    fprintf(stderr, "[i2s-ring] t=%.6f %s base=0x%08x rd=0x%08x wr=0x%08x "
            "size=0x%x roff=0x%x woff=0x%x avail=0x%x\n",
            nano7_now_ns() / 1e9, tag, base, rd, wr, size,
            size ? (rd - base) % size : 0, size ? (wr - base) % size : 0,
            size ? (wr - rd + size) % size : 0);
    fp = fopen(f, "ab");
    if (!fp) {
        return;
    }
    fwrite(h, 1, sizeof(h), fp);
    if (size && size <= (1u << 20)) {
        buf = g_malloc(size);
        address_space_read(&address_space_memory, base & 0x7fffffffu,
                           MEMTXATTRS_UNSPECIFIED, buf, size);
        fwrite(buf, 1, size, fp);
        g_free(buf);
    }
    fclose(fp);
}

static void i2s_diag_feed(const void *samples, size_t n)
{
    const uint8_t *data = samples;
    const uint64_t B = 0x100000001b3ULL;
    static FILE *dump;
    static int dump_tried;

    if (!dump_tried) {
        const char *f = getenv("NANO7_DIAG_STREAM");

        dump_tried = 1;
        if (f) {
            dump = fopen(f, "wb");
        }
    }
    if (dump) {
        fwrite(samples, 1, n, dump);
        fflush(dump);
    }
    if (!i2s_d.powb) {
        int i;

        for (i = 0; i < 1023; i++) {
            i2s_d.powb = (i2s_d.powb ? i2s_d.powb : 1) * B;
        }
    }
    while (n) {
        size_t chunk = MIN(n, sizeof(i2s_d.buf) - i2s_d.fill), i;

        if (!chunk) {
            size_t drop = (i2s_d.fill - 16384) & ~(size_t)3;

            memmove(i2s_d.buf, i2s_d.buf + drop, i2s_d.fill - drop);
            i2s_d.base += drop;
            i2s_d.fill -= drop;
            i2s_d.pos = 0;
            i2s_d.hpos = 0;
            i2s_d.valid = 0;
            chunk = MIN(n, sizeof(i2s_d.buf) - i2s_d.fill);
        }
        memcpy(i2s_d.buf + i2s_d.fill, data, chunk);
        i2s_d.fill += chunk;
        data += chunk;
        n -= chunk;
        if (!i2s_d.valid) {
            if (i2s_d.fill < 4096) {
                continue;
            }
            i2s_d.hcur = 0;
            for (i = 0; i < 1024; i++) {
                i2s_d.hcur = i2s_d.hcur * B + i2s_ld32(i2s_d.buf + i * 4);
            }
            i2s_d.hist[0] = i2s_d.hcur;
            i2s_d.hpos = 0;
            i2s_d.pos = 0;
            i2s_d.valid = 1;
        }
        while (i2s_d.hpos + 4 + 4096 <= i2s_d.fill) {
            size_t np = i2s_d.hpos + 4;
            uint32_t wout = i2s_ld32(i2s_d.buf + i2s_d.hpos);
            uint32_t win = i2s_ld32(i2s_d.buf + np + 4096 - 4);
            uint64_t h = (i2s_d.hcur - (uint64_t)wout * i2s_d.powb) * B + win;

            i2s_d.hcur = h;
            i2s_d.hpos = np;
            if (np >= 4096) {
                uint64_t prev = i2s_d.hist[((np - 4096) / 4) % 1024];

                if (h == prev) {
                    uint64_t absb = i2s_d.base + np - 4096;

                    if (!(i2s_d.have && absb < i2s_d.last_abs + 8192)) {
                        const uint8_t *x = i2s_d.buf + np - 4096;
                        bool zero = true;

                        for (i = 0; i < 4096; i++) {
                            if (x[i]) {
                                zero = false;
                                break;
                            }
                        }
                        if (!zero && !memcmp(x, x + 4096, 4096)) {
                            i2s_d.last_abs = absb;
                            i2s_d.have = 1;
                            i2s_ring_dump("dup");
                            fprintf(stderr, "[i2s-diag] t=%.6f off=%llu "
                                    "phase=%d fnv=%08x\n",
                                    nano7_now_ns() / 1e9,
                                    (unsigned long long)absb,
                                    (int)((absb / 4) % 1024),
                                    i2s_fnv(x, 4096));
                        }
                    }
                }
            }
            i2s_d.hist[(np / 4) % 1024] = h;
        }
    }
}

bool nano7_i2s_tx(hwaddr addr, const void *samples, size_t bytes)
{
    Nano7I2sState *s = i2s_singleton;
    const uint8_t *p = samples;
    const int16_t *smp = samples;
    int peak;

    if (!s || addr != s->base + I2S_TX_FIFO || (bytes & 1) ||
        ((uintptr_t)p & 1) || bytes > NANO7_RING_BYTES / 2) {
        return false;
    }
    if (s->shm) {
        Nano7AudioRing *r = s->shm;
        uint32_t w = r->wr & (NANO7_RING_BYTES - 1);
        size_t n = MIN(bytes, NANO7_RING_BYTES - w);

        memcpy(r->data + w, p, n);
        memcpy(r->data, p + n, bytes - n);
        __atomic_store_n(&r->wr, r->wr + bytes, __ATOMIC_RELEASE);
        if (i2s_diag_on()) {
            i2s_diag_feed(p, bytes);
        }
    }
    if (s->voice || s->fd >= 0) {
        for (size_t i = 0; i < bytes; i++) {
            if (s->voice) {
                i2s_ring_put(s, p[i]);
            }
            if (s->fd < 0) {
                continue;
            }
            s->buf[s->buf_len++] = p[i];
            if (s->buf_len == I2S_BUF) {
                i2s_flush(s);
            }
        }
    }
    int bpeak = 0;
    peak = s->peak;
    for (size_t i = 0; i < bytes / 2; i++) {
        int v = smp[i] < 0 ? -smp[i] : smp[i];

        bpeak = MAX(bpeak, v);
        peak = MAX(peak, v);
    }
    if (bpeak > 32) {
        s->last_audible_ms = qemu_clock_get_ms(QEMU_CLOCK_REALTIME);
    }
    s->peak = peak;
    s->bytes += bytes;
    return true;
}

bool nano7_i2s_playing(void)
{
    Nano7I2sState *s = i2s_singleton;

    if (!s || !s->last_audible_ms) {
        return false;
    }
    return qemu_clock_get_ms(QEMU_CLOCK_REALTIME) - s->last_audible_ms < 750;
}

static const MemoryRegionOps i2s_ops = {
    .read = i2s_read,
    .write = i2s_write,
    .endianness = DEVICE_NATIVE_ENDIAN,
    .valid = { .min_access_size = 1, .max_access_size = 4 },
    .impl = { .min_access_size = 1, .max_access_size = 4 },
};

static int i2s_post_load(void *opaque, int version_id)
{
    i2s_set_rate(opaque);
    mic_want(opaque);
    return 0;
}

static const VMStateDescription vmstate_i2s = {
    .name = "nano7-i2s",
    .version_id = 1,
    .minimum_version_id = 1,
    .post_load = i2s_post_load,
    .fields = (const VMStateField[]) {
        VMSTATE_UINT32_ARRAY(regs, Nano7I2sState, I2S_SIZE / 4),
        VMSTATE_END_OF_LIST()
    }
};

/* a ring in shared memory, "shm:NAME" or "file:PATH"; NULL: that cannot be done */
static Nano7AudioRing *ring_make(const char *what, const char *arg,
                                 uint32_t rate)
{
    size_t len = sizeof(Nano7AudioRing) + NANO7_RING_BYTES;
    mode_t um = umask(0);   /* root (ssh) and mobile (app) runs share it */
    int fd =
        g_str_has_prefix(arg, "file:") ? open(arg + 5, O_RDWR | O_CREAT, 0600) :
        shm_open(arg + 4, O_RDWR | O_CREAT, 0666);
    Nano7AudioRing *r = MAP_FAILED;

    umask(um);
    /* Darwin: ftruncate works once, on a new object; a reused one
     * already has the size */
    if (fd >= 0 && (ftruncate(fd, len) == 0 || errno == EINVAL)) {
        r = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    }
    if (fd >= 0) {
        close(fd);
    }
    if (r == MAP_FAILED) {
        fprintf(stderr, "[nano7-i2s] %s %s: %s (no audio)\n", what, arg,
                strerror(errno));
        return NULL;
    }
    r->size = NANO7_RING_BYTES;
    r->rate = rate;
    r->wr = 0;              /* frames start at 4-byte boundaries */
    r->want = 0;
    r->gen++;
    __atomic_store_n(&r->magic, NANO7_RING_MAGIC, __ATOMIC_RELEASE);
    fprintf(stderr, "[nano7-i2s] %s %s (shared ring, %u KB)\n", what, arg,
            NANO7_RING_BYTES / 1024);
    return r;
}

static void i2s_attach(MemoryRegion *parent, hwaddr base,
                       const char *audio_out, const char *audiodev,
                       bool nano6)
{
    Nano7I2sState *s = g_new0(Nano7I2sState, 1);
    const char *mic = getenv("NANO7_MIC");
    struct stat st;

    s->nano6 = nano6;
    s->base = base;
    s->fd = -1;
    s->rate = 44100;
    if (audio_out && (g_str_has_prefix(audio_out, "shm:")
                      || g_str_has_prefix(audio_out, "file:")
                      )) {
        s->shm = ring_make("audio-out", audio_out, s->rate);
        audio_out = NULL;
    }
    if (mic && g_str_has_prefix(mic, "shm:")) {
        s->mic = ring_make("microphone", mic, s->rate);
    } else if (mic && *mic) {
        g_file_get_contents(mic, &s->mic_file, &s->mic_len, NULL);
        s->mic_len &= ~(gsize)1;
    }
    if (audio_out) {
        s->fifo = stat(audio_out, &st) == 0 && S_ISFIFO(st.st_mode);
        /* O_RDWR on a FIFO never blocks waiting for a reader */
        s->fd = open(audio_out, s->fifo ? O_RDWR | O_NONBLOCK :
                     O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (s->fd < 0) {
            fprintf(stderr, "[nano7-i2s] audio-out %s: %s\n", audio_out,
                    strerror(errno));
            exit(1);
        }
        s->wav = !s->fifo && g_str_has_suffix(audio_out, ".wav");
        if (s->wav) {
            i2s_wav_header(s);
            lseek(s->fd, 44, SEEK_SET);
        }
        fprintf(stderr, "[nano7-i2s] audio-out %s (%s)\n", audio_out,
                s->fifo ? "FIFO, raw s16le stereo" : s->wav ? "WAV" :
                "raw s16le stereo");
    }
    if (audiodev) {
        Error *err = NULL;

        s->card.state = audio_state_by_name(audiodev, &err);
        if (!s->card.state || !AUD_register_card("nano7.i2s", &s->card,
                                                 &err)) {
            error_reportf_err(err, "nano7: audiodev %s: ", audiodev);
            exit(1);
        }
        s->ring = g_malloc(I2S_RING);
        i2s_open_voice(s);
        fprintf(stderr, "[nano7-i2s] host audio via audiodev '%s'%s\n",
                audiodev, s->voice ? "" : ": cannot open a voice");
    }
    i2s_singleton = s;
    atexit(i2s_summary);
    nano7_dma_set_fifo_rate(base + I2S_TX_FIFO, s->rate * 4);
    nano7_dma_set_fifo_rate(base + I2S_RX_FIFO, s->rate * 4);
    nano7_dma_set_fifo_rate(NANO7_FM_FIFO, s->rate * 4);
    vmstate_register_any(NULL, &vmstate_i2s, s);
    memory_region_init_io(&s->mr, NULL, &i2s_ops, s, "nano7.i2s0", I2S_SIZE);
    memory_region_add_subregion_overlap(parent, base, &s->mr, 0);
}

void nano7_i2s_attach(MemoryRegion *parent, hwaddr base,
                      const char *audio_out, const char *audiodev)
{
    i2s_attach(parent, base, audio_out, audiodev, false);
}

void nano6_i2s_attach(MemoryRegion *parent, hwaddr base,
                      const char *audio_out, const char *audiodev)
{
    i2s_attach(parent, base, audio_out, audiodev, true);
}
