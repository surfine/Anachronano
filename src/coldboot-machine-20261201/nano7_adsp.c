/*
 * nano7_adsp.c -- the media decode co-processor at 0x38500000 (VIC IRQ 18)
 * of the iPod nano 7G (S5L8740). The MeCCADecode thread hands it compressed
 * frames through an IRAM mailbox and reads PCM back.
 *
 * RE (Session 27, snap6):
 *   +0xc80  ID, must read 0x004e7309 or the decoder panics (-> power-off)
 *   +0x110  port state command: 4 = stop -> +0x114 & 7 reads 7 (polled by
 *           0x083f404a); 0x10 / 0x20 / 0x40 / 0x60 = run -> reads 0. The
 *           frame feed 0x0814959c / 0x084d47a4 only queues input while it
 *           reads 0 (a stuck 7 = no input at all, only doorbells)
 *   +0x100  input queue head: the descriptor address | 1 (system memory),
 *           24-byte descriptor {next, len << 16 | 0xf80, src, -, out, out}
 *           built by 0x084d4680 at [codec obj + 0x40e8]; src = the frame in
 *           DRAM (0x80000000 alias), one MP3 frame per feed
 *   +0x400  status (bits 1:0), +0x420 16-word command window
 *   +0x938..+0x97c  18 queue descriptors (stored)
 *   +0x984 / +0x988 / +0x99c job parameters, +0x98c = 1 start doorbell
 *   interrupt group 0: +0xa8c set-enable, +0xa90 clear-enable, +0xa94
 *           mask readback, +0xa98 pending (27 bits), +0xc48 ack (W1C);
 *           group 1 at +0xb0c..+0xb18, same layout
 *   pending bit 2 = command / frame done (callers 0x082ad07c, 0x082ad8d8
 *           poll it with the IRQ masked; the ISR 0x0815971d acks it and
 *           posts the decoder event, which has a 500 ms timeout);
 *   bit 12 = data request (ISR re-arms with +0x804 / +0x858) - never raised
 * Mailbox in IRAM: commands 0x2203ff00, status halfwords 0x2203ff28, input
 * 0x22038000, PCM output 0x22038100 (pointer struct 0x08811308).
 *
 * Result protocol (parser 0x082ad500, after the 500 ms semaphore wait in
 * DecodeFrame 0x082acca0): status halfwords at 0x2203ff28: h0 bit0 = 1 and
 * h1 = 0 = frame decoded (h1 = 2: MP3 needs more input); 7 empty results
 * in a row end playback. PCM descriptor at 0x22038000: h[1] mode (0 = two
 * buffers: entries 0 and 1 at +0xa/+0xc and +0xe/+0x10, samples at
 * 0x22038100 and 0x22038100 + cap*2, the parser flips idx after each
 * frame; 1 = single buffer at entry 0), h[2] capacity in halfwords, entry
 * ready flag +0xa, length (halfwords) +0xc. Nothing on the ARM side writes
 * the descriptor. The single buffer mode races the parser clearing the
 * ready flag against the next result and repeats a block (see
 * docs/NANO7-TOUCH4-AUDIO-2026-12-28.md), so mode 0 is the default.
 * Config jobs (+0x984 = 0) only wait for bit 2;
 * each frame is the input descriptor at +0x100 plus the +0x98c = 1
 * doorbell. +0x1000.. is the DRAM controller (periodic writes, stored).
 *
 * Model (host-side decode, HLE): a config job completes after 20 us of
 * guest time, a frame after ADSP_FRAME_NS or when it is decoded, and raises
 * pending bit 2. At a +0x98c doorbell the queued
 * frame is read from guest RAM and decoded with minimp3 (minimp3.h, CC0,
 * github.com/lieff/minimp3 @ ea99364f); the PCM goes to 0x22038100 with a
 * success status, or h1 = 2 ("need more input") while the decoder syncs /
 * fills its bit reservoir. Doorbells without input (or MP3 decoding off:
 * NANO7_ADSP_SILENT=1) return one MP3 frame of silence. The decoder is
 * reset on a config job and on a port stop.
 *
 * Codec (written by 0x082ad3f8 before each config job): halfword 0 of the
 * command mailbox, 1 = MP3, 7 = AAC (h3 = the MPEG-4 sample rate index),
 * 0x1f = Apple Lossless (h2 depth, h3 pb, h4 kb, h5 mb) or HE-AAC (h2:h3 =
 * the core's sample rate, half of the output's). All of them come as one raw
 * access unit per doorbell (the channels are only in the unit itself) and are
 * decoded by nano7_adec.h: 1024, 2048 or up to 4096 frames. Not done: 24-bit
 * Apple Lossless, which the firmware reads back as 32-bit samples; a frame of
 * those does not fit between MBOX_PCM and the end of IRAM, so how the real
 * part returns it is unknown. The firmware skips such a song.
 * An error status makes the firmware set the port up again and go on with the
 * next unit; length 0 with a good status would mean the end of the song.
 *
 * AAC encoder (the voice recorder, and Live Pause of the radio; object vtable
 * 0x087d99c0): after the config job 0x082ad844 writes codec 0x7f, h2 channels, h3:h4 sample rate,
 * h5:h6 bits per second and +0x988 = 0. 0x082ad958 copies 1024 frames of PCM
 * to MBOX_PCM (entry 0 of the descriptor, whose mode and capacity the part has
 * to fill in) and rings +0x98c. 0x082ad9dc wants status h0 bit 1, h1 = 0 and
 * h2 = the length in bits; the access unit is at MBOX_AAC in 24-bit words:
 * three bytes in every four, the high one first. nano7_adec.h encodes; until
 * there is any sound (there is no tuner) it is an access unit of silence.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include "nano7_adsp.h"
#if defined(__APPLE__) && defined(__arm__)
#define NANO7_ADEC_REMOTE               /* see nano7_adec.h */
#endif
#include "nano7_adec.h"
#include "nano7_clock.h"
#include "nano7_i2s.h"
#include "qemu/cutils.h"
#include "qemu/timer.h"
#include "exec/address-spaces.h"
#include "migration/vmstate.h"
#include "sysemu/runstate.h"

#define MINIMP3_IMPLEMENTATION
#define MINIMP3_ONLY_MP3
#include "minimp3.h"

#define ADSP_SIZE       0x2000
#define ADSP_ID         0x004e7309
#define ADSP_JOB_NS     20000
/* A frame (23 ms of sound or more) is ready after this; what the real part
 * takes is not known. The OS fills about a second of sound in advance when a
 * song starts, in a thread that goes before the one that draws: with frames
 * ready at once the picture stood still until it had them all. */
#define ADSP_FRAME_NS   6000000
#define ADSP_AGAIN_NS   1000000         /* not decoded by then: look again */
#define ADSP_LATE_NS    400000000       /* give up; the OS does after 500 ms */
#define PEND_DONE       (1u << 2)
#define PEND_MASK       0x07ffffffu

#define MBOX_CMD(s)      ((s)->mbox_base + 0xff00u)  /* codec and its parameters */
#define MBOX_STATUS(s)   ((s)->mbox_base + 0xff28u)  /* result halfwords */
#define MBOX_PCM_DESC(s) ((s)->mbox_base + 0x8000u)
#define MBOX_PCM(s)      ((s)->mbox_base + 0x8100u)
#define MBOX_AAC(s)      ((s)->mbox_base + 0xdd50u)  /* what the encoder made */
#define CODEC_AAC_ENC   0x7f
#define ENC_MIN         64      /* bytes in a unit of the voice recorder */
#define ENC_BITS        64000   /* a second of it; both channels are alike */
#define FRAME_HALFWORDS (1152 * 2)      /* one MP3 frame, s16 stereo */
#define IN_BUF          32768           /* compressed bytes awaiting decode */
#define DESC_CTRL_TAG   0xf80

typedef struct Nano7AdspState {
    MemoryRegion mr;
    hwaddr mbox_base;
    uint32_t regs[ADSP_SIZE / 4];
    uint32_t mask[2], pending[2];
    qemu_irq irq;
    QEMUTimer *job_timer;
    QEMUTimer *warm_timer;      /* NANO7_ADEC_REMOTE: starts the helper */
    uint64_t jobs, frames;
    unsigned log_lines;
    uint32_t port_state;        /* +0x114 & 7 */
    /* host-side MP3 decoder (not migrated: reset on load) */
    mp3dec_t dec;
    uint8_t in[IN_BUF];
    unsigned in_len;
    Nano7Adec adec;             /* AAC, Apple Lossless */
    bool asked;                 /* it has a unit; the answer is to come */
    bool sound;                 /* there was some to encode */
    int64_t asked_ns;
    unsigned au_len;
    Nano7AdecCfg au_cfg;
    int64_t frame_ns;           /* ADSP_FRAME_NS or NANO7_ADSP_FRAME_US */
    bool multi;                 /* two PCM slots, mode 0; NANO7_ADSP_SINGLE: old one */
    unsigned slot;              /* the PCM slot the next result goes to */
    bool silent, trace;        /* NANO7_ADSP_SILENT / NANO7_ADSP_TRACE */
    uint64_t decoded, starved, in_bytes;
    unsigned rate, channels;
} Nano7AdspState;

static Nano7AdspState *adsp_singleton;

static void adsp_update(Nano7AdspState *s)
{
    qemu_set_irq(s->irq, ((s->pending[0] & s->mask[0]) |
                          (s->pending[1] & s->mask[1])) != 0);
}

/* NANO7_DIAG: the decode handshake in the log, to find where a block repeats */
static bool adsp_diag(void)
{
    static int d = -1;

    if (d < 0) {
        d = getenv("NANO7_DIAG") != NULL;
    }
    return d;
}

static uint32_t adsp_hash(const void *p, size_t n)
{
    const uint8_t *b = p;
    uint32_t h = 2166136261u;

    while (n--) {
        h = (h ^ *b++) * 16777619u;
    }
    return h;
}

static void adsp_diag_state(Nano7AdspState *s, const char *what)
{
    uint16_t st[2], dsc[8];

    address_space_read(&address_space_memory, MBOX_STATUS(s),
                       MEMTXATTRS_UNSPECIFIED, st, sizeof(st));
    address_space_read(&address_space_memory, MBOX_PCM_DESC(s),
                       MEMTXATTRS_UNSPECIFIED, dsc, sizeof(dsc));
    fprintf(stderr, "[adsp-diag] t=%.6f %s asked=%d pending=%08x mask=%08x "
            "status=%04x/%04x desc_mode=%u ready=%u len=%u inhead=%08x "
            "jobs=%" PRIu64 " frames=%" PRIu64 "\n",
            nano7_now_ns() / 1e9, what, s->asked, s->pending[0], s->mask[0],
            le16_to_cpu(st[0]), le16_to_cpu(st[1]), le16_to_cpu(dsc[1]),
            le16_to_cpu(dsc[5]), le16_to_cpu(dsc[6]), s->regs[0x100 / 4],
            s->jobs, s->frames);
}

static void adsp_iram_w16(hwaddr a, uint16_t v)
{
    uint16_t le = cpu_to_le16(v);

    address_space_write(&address_space_memory, a, MEMTXATTRS_UNSPECIFIED,
                        &le, 2);
}

/* nobody wants the unit in mediadec's hands any more */
static void adsp_forget(Nano7AdspState *s)
{
    if (s->asked) {
        if (adsp_diag()) {
            fprintf(stderr, "[adsp-diag] t=%.6f drop in-flight AU\n",
                    nano7_now_ns() / 1e9);
        }
        s->asked = false;
        nano7_adec_drop(&s->adec);
    }
}

static void adsp_dec_reset(Nano7AdspState *s)
{
    s->slot = 0;
    adsp_forget(s);
    mp3dec_init(&s->dec);
    nano7_adec_reset(&s->adec);
    s->in_len = 0;
    s->sound = false;
}

/* result: n halfwords of PCM at MBOX_PCM (0 with err 2 = need more input) */
static void adsp_result(Nano7AdspState *s, const int16_t *pcm, unsigned n,
                        uint16_t err)
{
    static FILE *dump;
    static int dump_tried;

    if (n) {                                    /* s16, little endian */
        if (!dump_tried) {
            const char *f = getenv("NANO7_DIAG_PCM");

            dump_tried = 1;
            if (f) {
                dump = fopen(f, "wb");
            }
        }
        if (dump) {
            fwrite(pcm, 1, (size_t)n * 2, dump);
            fflush(dump);
        }
    }
    uint16_t cap = MAX(n, FRAME_HALFWORDS);

    /* Two slots must end before MBOX_CMD: 2 * cap * 2 + n * 2 <= 0x7e00.
     * Only a 4096-frame stereo Apple Lossless unit (n = 8192 halfwords)
     * does not fit with disjoint slots; it gets a tighter stride (the last
     * 512 bytes of slot 0 then overlap the start of slot 1). */
    if (s->multi && (uint32_t)cap * 2 + (uint32_t)n * 2 > 0x7e00) {
        cap = 0x1f00;
    }

    if (s->multi) {
        if (n) {
            address_space_write(&address_space_memory,
                                MBOX_PCM(s) + s->slot * cap * 2,
                                MEMTXATTRS_UNSPECIFIED, pcm, n * 2);
        }
        adsp_iram_w16(MBOX_PCM_DESC(s) + 2, 0);            /* two buffers */
        adsp_iram_w16(MBOX_PCM_DESC(s) + 4, cap);
        adsp_iram_w16(MBOX_PCM_DESC(s) + 0xa + s->slot * 4, n != 0);
        adsp_iram_w16(MBOX_PCM_DESC(s) + 0xc + s->slot * 4, n);
        /* the firmware only parses (and flips idx) a good result */
        if (n && err == 0) {
            s->slot ^= 1;
        }
    } else {
        if (n) {
            address_space_write(&address_space_memory, MBOX_PCM(s),
                                MEMTXATTRS_UNSPECIFIED, pcm, n * 2);
        }
        adsp_iram_w16(MBOX_PCM_DESC(s) + 2, 1);            /* single buffer */
        adsp_iram_w16(MBOX_PCM_DESC(s) + 4, cap);
        adsp_iram_w16(MBOX_PCM_DESC(s) + 0xa, n != 0);     /* entry 0 ready */
        adsp_iram_w16(MBOX_PCM_DESC(s) + 0xc, n);
    }
    adsp_iram_w16(MBOX_STATUS(s), 1);                      /* valid */
    adsp_iram_w16(MBOX_STATUS(s) + 2, err);
}

/* append the queued input descriptor's bytes to the decoder buffer */
static bool adsp_take_input(Nano7AdspState *s)
{
    uint32_t head = s->regs[0x100 / 4], w[3], src, len;

    if (!(head & 1)) {
        return false;
    }
    s->regs[0x100 / 4] = 0;                     /* consumed */
    address_space_read(&address_space_memory, head & 0x7ffffffc,
                       MEMTXATTRS_UNSPECIFIED, w, sizeof(w));
    if ((le32_to_cpu(w[1]) & 0xffff) != DESC_CTRL_TAG) {
        return false;
    }
    len = le32_to_cpu(w[1]) >> 16;
    src = le32_to_cpu(w[2]) & 0x7fffffff;
    if (len > IN_BUF - s->in_len) {             /* resync on overflow */
        s->in_len = 0;
        len = MIN(len, IN_BUF);
    }
    address_space_read(&address_space_memory, src, MEMTXATTRS_UNSPECIFIED,
                       s->in + s->in_len, len);
    s->in_len += len;
    s->in_bytes += len;
    return true;
}

/* the codec the firmware asked for: true if nano7_adec.h decodes it */
static bool adsp_codec(Nano7AdspState *s, Nano7AdecCfg *c)
{
    static const unsigned rates[] = {
        96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000,
        11025, 8000,
    };
    uint16_t h[6];
    int i;

    address_space_read(&address_space_memory, MBOX_CMD(s),
                       MEMTXATTRS_UNSPECIFIED, h, sizeof(h));
    for (i = 0; i < 6; i++) {
        h[i] = le16_to_cpu(h[i]);
    }
    memset(c, 0, sizeof(*c));
    if (h[0] == 7 && h[3] < ARRAY_SIZE(rates)) {
        c->codec = NANO7_ADEC_AAC;
        c->rate = rates[h[3]];
    } else if (h[0] == 0x1f && h[2] == 16) {
        c->codec = NANO7_ADEC_ALAC;
        c->rate = 44100;                /* not passed on, no effect on PCM */
        c->depth = h[2];
        c->pb = h[3];
        c->kb = h[4];
        c->mb = h[5];
    } else if (h[0] == 0x1f && h[2] <= 1 && (h[2] || h[3])) {
        c->codec = NANO7_ADEC_HEAAC;
        c->rate = ((uint32_t)h[2] << 16 | h[3]) * 2;
    }
    return c->codec != 0;
}

/* frame doorbell for AAC and Apple Lossless: one access unit */
static void adsp_frame_au(Nano7AdspState *s, const Nano7AdecCfg *c)
{
    s->in_len = 0;
    if (!adsp_take_input(s)) {
        if (adsp_diag()) {
            fprintf(stderr, "[adsp-diag] t=%.6f no input\n",
                    nano7_now_ns() / 1e9);
        }
        adsp_result(s, NULL, 0, 1);
        return;
    }
    s->au_len = s->in_len;
    s->au_cfg = *c;
    s->in_len = 0;
    s->asked = nano7_adec_ask(&s->adec, c, s->in, s->au_len);
    s->asked_ns = nano7_now_ns();
    if (adsp_diag()) {
        fprintf(stderr, "[adsp-diag] t=%.6f ask codec=%d len=%u hash=%08x "
                "ok=%d\n", nano7_now_ns() / 1e9, c->codec, s->au_len,
                adsp_hash(s->in, s->au_len), s->asked);
    }
    if (!s->asked) {
        s->starved++;
        adsp_result(s, NULL, 0, 1);
    }
}

/* the firmware set the AAC encoder up */
static bool adsp_encoder(Nano7AdspState *s, Nano7AdecCfg *c)
{
    uint16_t h[7];
    int i;

    address_space_read(&address_space_memory, MBOX_CMD(s),
                       MEMTXATTRS_UNSPECIFIED, h, sizeof(h));
    for (i = 0; i < 7; i++) {
        h[i] = le16_to_cpu(h[i]);
    }
    memset(c, 0, sizeof(*c));
    c->codec = NANO7_ADEC_ENC;
    c->channels = h[2] == 1 ? 1 : 2;
    c->rate = (uint32_t)h[3] << 16 | h[4];
    c->bits = (uint32_t)h[5] << 16 | h[6];
    if (h[0] == CODEC_AAC_ENC && nano7_i2s_recording()) {
        c->bits = MIN(c->bits, ENC_BITS);
        nano7_i2s_kept();
    }
    return h[0] == CODEC_AAC_ENC;
}

/* The access unit au of n bytes with a fill element before its end (three bits
 * set, and none up to the next byte), so that it has about ENC_MIN, in to. */
static int adsp_enc_fill(const uint8_t *au, int n, uint8_t *to)
{
    int end = n * 8, count, i;

    while (end && !(au[(end - 1) / 8] & (0x80 >> (end - 1) % 8))) {
        end--;
    }
    end -= 3;                           /* ID_END */
    count = ENC_MIN - (end + 25) / 8;
    memset(to, 0, ENC_MIN);
    memcpy(to, au, MIN(n, ENC_MIN));
    if (end < 0 || count < 14) {
        return n;
    }
    /* ID_FIL 110, count 1111 and 8 bits more, the bytes; ID_END */
    for (i = 0; i < 15; i++) {
        uint32_t v = 6u << 12 | 15u << 8 | (count - 14);

        to[(end + i) / 8] &= ~(0x80 >> (end + i) % 8);
        to[(end + i) / 8] |= (v >> (14 - i) & 1) * (0x80 >> (end + i) % 8);
    }
    end += 15 + 8 * count;
    for (i = 0; i < 3; i++, end++) {
        to[end / 8] |= 0x80 >> end % 8;
    }
    return DIV_ROUND_UP(end, 8);
}

/* an access unit of n bytes; none: one of silence */
static void adsp_enc_result(Nano7AdspState *s, unsigned channels,
                            const uint8_t *au, int n)
{
    static const uint8_t mono[] = { 0, 0, 0, 7 };
    static const uint8_t stereo[] = { 0x21, 0, 0, 0, 0, 0x1c };
    uint8_t w[8192] = { 0 }, fill[ENC_MIN];
    int i;

    if (n <= 0 || n > sizeof(w) / 4 * 3 || MBOX_AAC(s) + n / 3 * 4 + 4 > MBOX_CMD(s)) {
        au = channels == 1 ? mono : stereo;
        n = channels == 1 ? sizeof(mono) : sizeof(stereo);
    }
    if (n < ENC_MIN && nano7_i2s_recording()) {
        n = adsp_enc_fill(au, n, fill);
        au = fill;
    }
    for (i = 0; i < n; i++) {
        w[i / 3 * 4 + 2 - i % 3] = au[i];
    }
    address_space_write(&address_space_memory, MBOX_AAC(s),
                        MEMTXATTRS_UNSPECIFIED, w, DIV_ROUND_UP(n, 3) * 4);
    adsp_iram_w16(MBOX_PCM_DESC(s) + 0xa, 0);              /* PCM taken */
    adsp_iram_w16(MBOX_STATUS(s) + 2, 0);
    adsp_iram_w16(MBOX_STATUS(s) + 4, n * 8);
    adsp_iram_w16(MBOX_STATUS(s), 2);
}

/* what became of that unit; false: not decoded yet */
static bool adsp_answer(Nano7AdspState *s, int wait_ms)
{
    static int16_t pcm[NANO7_ADEC_MAX_BYTES / 2];
    static bool warned;
    const Nano7AdecCfg *c = &s->au_cfg;
    int n = nano7_adec_take(&s->adec, pcm, wait_ms);

    if (adsp_diag() && n != NANO7_ADEC_LATER) {
        fprintf(stderr, "[adsp-diag] t=%.6f answer codec=%d n=%d err=%d "
                "ch=%u hash=%08x\n", nano7_now_ns() / 1e9, c->codec, n,
                (int)s->adec.err, s->adec.cfg.channels,
                n > 0 ? adsp_hash(pcm, (size_t)n * s->adec.cfg.channels * 2) : 0);
    }
    if (n == NANO7_ADEC_LATER) {
        if (!wait_ms && nano7_now_ns() - s->asked_ns < ADSP_LATE_NS) {
            return false;
        }
        nano7_adec_drop(&s->adec);
    }
    s->asked = false;
    if (c->codec == NANO7_ADEC_ENC) {
        adsp_enc_result(s, c->channels, (uint8_t *)pcm, n);
        return true;
    }
    if (n > 0) {
        if (s->rate != c->rate || s->channels != s->adec.cfg.channels) {
            s->rate = c->rate;
            s->channels = s->adec.cfg.channels;
            fprintf(stderr, "[nano7-adsp] %s %u Hz, %u ch\n",
                    c->codec == NANO7_ADEC_ALAC ? "Apple Lossless" :
                    c->codec == NANO7_ADEC_AAC ? "AAC" : "HE-AAC",
                    s->rate, s->channels);
        }
        s->decoded++;
        if (s->silent) {
            memset(pcm, 0, sizeof(pcm));
        }
        adsp_result(s, pcm, n * s->adec.cfg.channels, 0);
    } else {
        if (!warned) {
            warned = true;
            fprintf(stderr, "[nano7-adsp] access unit of %u bytes not decoded "
                    "(%d, status %d, rate %u)\n", s->au_len, n,
                    (int)s->adec.err, c->rate);
        }
        s->starved++;
        adsp_result(s, NULL, 0, 1);
    }
    return true;
}

static void adsp_job_done(void *opaque)
{
    Nano7AdspState *s = opaque;

    if (s->asked && !adsp_answer(s, 0)) {
        nano7_timer_mod(s->job_timer, nano7_now_ns() + ADSP_AGAIN_NS);
        return;
    }
    if (adsp_diag()) {
        adsp_diag_state(s, "done");
    }
    s->pending[0] |= PEND_DONE;
    adsp_update(s);
}

/* what is saved has no unit in mediadec's hands */
static void adsp_vm_state(void *opaque, bool running, RunState state)
{
    Nano7AdspState *s = opaque;

    if (!running && s->asked) {
        adsp_answer(s, ADSP_LATE_NS / 1000000);
    }
}

/* frame doorbell for the encoder: 1024 frames of PCM */
static void adsp_frame_enc(Nano7AdspState *s, const Nano7AdecCfg *c)
{
    int16_t pcm[1024 * 2];
    unsigned n = 1024 * 2 * c->channels;

    address_space_read(&address_space_memory, MBOX_PCM(s), MEMTXATTRS_UNSPECIFIED,
                       pcm, n);
    if (!s->sound && !buffer_is_zero(pcm, n)) {
        s->sound = true;
        fprintf(stderr, "[nano7-adsp] AAC encoder: %u Hz, %u ch, %u bit/s\n",
                c->rate, c->channels, c->bits);
    }
    if (s->sound && nano7_adec_ask(&s->adec, c, (uint8_t *)pcm, n)) {
        s->au_cfg = *c;
        s->asked = true;
        s->asked_ns = nano7_now_ns();
    } else {
        adsp_enc_result(s, c->channels, NULL, 0);
    }
}

/* frame doorbell: decode the queued frame (or return silence) */
static void adsp_frame(Nano7AdspState *s)
{
    static const int16_t zeros[FRAME_HALFWORDS];
    int16_t pcm[MINIMP3_MAX_SAMPLES_PER_FRAME];
    mp3dec_frame_info_t info;
    Nano7AdecCfg cfg;
    int samples;

    s->frames++;
    if (adsp_diag()) {
        adsp_diag_state(s, "doorbell");
    }
    adsp_forget(s);
    if (adsp_encoder(s, &cfg)) {
        adsp_frame_enc(s, &cfg);
        return;
    }
    if (adsp_codec(s, &cfg)) {
        adsp_frame_au(s, &cfg);
        return;
    }
    if (!adsp_take_input(s) || s->silent) {
        adsp_result(s, zeros, FRAME_HALFWORDS, 0);
        return;
    }
    samples = mp3dec_decode_frame(&s->dec, s->in, s->in_len, pcm, &info);
    if (info.frame_bytes > 0) {
        s->in_len -= MIN((unsigned)info.frame_bytes, s->in_len);
        memmove(s->in, s->in + info.frame_bytes, s->in_len);
    }
    if (samples <= 0) {                 /* syncing / bit reservoir / ID3 */
        s->starved++;
        adsp_result(s, NULL, 0, 2);
        return;
    }
    if (info.hz != (int)s->rate || info.channels != (int)s->channels) {
        s->rate = info.hz;
        s->channels = info.channels;
        fprintf(stderr, "[nano7-adsp] MP3 %d Hz, %d ch, %d kbps\n",
                info.hz, info.channels, info.bitrate_kbps);
    }
    s->decoded++;
    adsp_result(s, pcm, samples * info.channels, 0);
}

static void adsp_job(Nano7AdspState *s, hwaddr off, uint32_t v)
{
    s->jobs++;
    if (s->log_lines < 16) {
        s->log_lines++;
        fprintf(stderr, "[nano7-adsp] t=%.3f s job #%" PRIu64 " (+0x%03x = "
                "0x%x)\n", nano7_now_ns() / 1e9, s->jobs, (unsigned)off, v);
    }
    nano7_timer_mod(s->job_timer, nano7_now_ns() +
                    (off == 0x98c ? s->frame_ns : ADSP_JOB_NS));
}

static uint64_t adsp_read(void *opaque, hwaddr off, unsigned size)
{
    Nano7AdspState *s = opaque;

    switch (off) {
    case 0xc80:
        return ADSP_ID;
    case 0x114:
        return s->port_state;
    case 0xa94:
        return s->mask[0];
    case 0xa98:
        return s->pending[0];
    case 0xb14:
        return s->mask[1];
    case 0xb18:
        return s->pending[1];
    default:
        return s->regs[off / 4];
    }
}

static void adsp_write(void *opaque, hwaddr off, uint64_t value,
                       unsigned size)
{
    Nano7AdspState *s = opaque;
    uint32_t v = value;

    if (s->trace && s->frames < 4) {    /* first frames' register writes */
        fprintf(stderr, "[nano7-adsp] t=%.6f W +0x%03x = 0x%08x\n",
                nano7_now_ns() / 1e9, (unsigned)off, v);
    }
    switch (off) {
    case 0xa8c:
        s->mask[0] |= v & PEND_MASK;
        break;
    case 0xa90:
        s->mask[0] &= ~v;
        break;
    case 0xb0c:
        s->mask[1] |= v & PEND_MASK;
        break;
    case 0xb10:
        s->mask[1] &= ~v;
        break;
    case 0xc48:
        if (adsp_diag()) {
            fprintf(stderr, "[adsp-diag] t=%.6f ack %08x pending %08x -> %08x\n",
                    nano7_now_ns() / 1e9, v, s->pending[0], s->pending[0] & ~v);
        }
        s->pending[0] &= ~v;
        break;
    case 0x110:                         /* port command: 4 = stop */
        s->port_state = v == 4 ? 7 : 0;
        if (v == 4) {
            if (s->asked) {
                adsp_result(s, NULL, 0, 1);
            }
            adsp_dec_reset(s);
        }
        break;
    case 0x984:                         /* config job: new stream */
        adsp_dec_reset(s);
#ifdef NANO7_ADEC_REMOTE
        {
            Nano7AdecCfg cfg;

            /* gets ready before the first unit */
            if (adsp_codec(s, &cfg) || adsp_encoder(s, &cfg)) {
                nano7_adec_init();
            }
        }
#endif
        adsp_job(s, off, v);
        break;
    case 0x988:
        {
            Nano7AdecCfg cfg;

            if (adsp_encoder(s, &cfg)) {           /* ready for PCM */
                adsp_iram_w16(MBOX_PCM_DESC(s) + 2, 1);
                adsp_iram_w16(MBOX_PCM_DESC(s) + 4, FRAME_HALFWORDS);
            }
        }
        break;
    case 0x98c:
        if (v & 1) {
            adsp_frame(s);
            adsp_job(s, off, v);
        }
        break;
    }
    s->regs[off / 4] = v;
    adsp_update(s);
}

static const MemoryRegionOps adsp_ops = {
    .read = adsp_read,
    .write = adsp_write,
    .endianness = DEVICE_NATIVE_ENDIAN,
    .valid = { .min_access_size = 4, .max_access_size = 4 },
    .impl = { .min_access_size = 4, .max_access_size = 4 },
};

static void adsp_summary(void)
{
    if (adsp_singleton && adsp_singleton->jobs) {
        Nano7AdspState *s = adsp_singleton;

        fprintf(stderr, "[nano7-adsp] summary: %" PRIu64 " jobs, %" PRIu64
                " frame doorbells: %" PRIu64 " frames decoded from %"
                PRIu64 " input bytes, %" PRIu64 " without output%s\n",
                s->jobs, s->frames, s->decoded, s->in_bytes, s->starved,
                s->silent ? " (NANO7_ADSP_SILENT)" : "");
    }
}

#ifdef NANO7_ADEC_REMOTE
/* mediadec needs 0.3 s until it decodes. The first song would wait for that,
 * and the OS with it. */
#define ADSP_WARM_MS    2500

static void adsp_warm(void *opaque)
{
    nano7_adec_init();
}
#endif

static int adsp_post_load(void *opaque, int version_id)
{
    adsp_dec_reset(opaque);
    adsp_update(opaque);
    return 0;
}

static const VMStateDescription vmstate_adsp = {
    .name = "nano7-adsp",
    .version_id = 1,
    .minimum_version_id = 1,
    .post_load = adsp_post_load,
    .fields = (const VMStateField[]) {
        VMSTATE_UINT32_ARRAY(regs, Nano7AdspState, ADSP_SIZE / 4),
        VMSTATE_UINT32_ARRAY(mask, Nano7AdspState, 2),
        VMSTATE_UINT32_ARRAY(pending, Nano7AdspState, 2),
        VMSTATE_TIMER_PTR(job_timer, Nano7AdspState),
        VMSTATE_UINT64(jobs, Nano7AdspState),
        VMSTATE_UINT64(frames, Nano7AdspState),
        VMSTATE_UINT32(port_state, Nano7AdspState),
        VMSTATE_END_OF_LIST()
    }
};

void nano7_adsp_reset(void)
{
    Nano7AdspState *s = adsp_singleton;
    if (!s) {
        return;
    }
    timer_del(s->job_timer);
    memset(s->regs, 0, sizeof(s->regs));
    s->mask[0] = s->mask[1] = 0;
    s->pending[0] = s->pending[1] = 0;
    s->port_state = 0;
    adsp_dec_reset(s);
    adsp_update(s);
}

void nano7_adsp_attach_mbox(MemoryRegion *parent, hwaddr base, qemu_irq irq,
                            hwaddr mbox_base)
{
    Nano7AdspState *s = g_new0(Nano7AdspState, 1);

    s->mbox_base = mbox_base;
    s->irq = irq;
    s->silent = getenv("NANO7_ADSP_SILENT") != NULL;
    s->trace = getenv("NANO7_ADSP_TRACE") != NULL;
    s->multi = getenv("NANO7_ADSP_SINGLE") == NULL;
    s->frame_ns = getenv("NANO7_ADSP_FRAME_US") ?
                  atoi(getenv("NANO7_ADSP_FRAME_US")) * 1000LL : ADSP_FRAME_NS;
    adsp_dec_reset(s);
#ifndef NANO7_ADEC_REMOTE
    nano7_adec_init();
#endif
    s->job_timer = timer_new_ns(QEMU_CLOCK_VIRTUAL, adsp_job_done, s);
#ifdef NANO7_ADEC_REMOTE
    s->warm_timer = timer_new_ms(QEMU_CLOCK_VIRTUAL, adsp_warm, s);
    timer_mod(s->warm_timer, ADSP_WARM_MS);
#endif
    nano7_clock_track(nano7_clock_vcpu(s->job_timer), true);
    qemu_add_vm_change_state_handler(adsp_vm_state, s);
    adsp_singleton = s;
    atexit(adsp_summary);
    vmstate_register_any(NULL, &vmstate_adsp, s);
    memory_region_init_io(&s->mr, NULL, &adsp_ops, s, "nano7.adsp",
                          ADSP_SIZE);
    memory_region_add_subregion_overlap(parent, base, &s->mr, 0);
}

void nano7_adsp_attach(MemoryRegion *parent, hwaddr base, qemu_irq irq)
{
    nano7_adsp_attach_mbox(parent, base, irq, 0x22030000u);
}
