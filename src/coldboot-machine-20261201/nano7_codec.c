/*
 * nano7_codec.c -- serial port 0 (0x3c300000, VIC IRQ 9) with the audio
 * codec behind it, for the iPod nano 7G (S5L8740).
 *
 * SPI0 is the same synchronous serial port as port 2 (touch, see
 * nano7_touch.c for the register semantics): same transfer routine
 * 0x083f4ee8, handler 0x08000fec, flush +0x00 |= 0xc, lengths +0x34 / +0x4c,
 * START +0x04 bit8, status +0x08 (bit0/22 done, bit1 TX request, bit5 RX
 * data, W1C; RX level bits 15:11), CS +0x0c bit1. Init 0x08010bec also
 * writes +0x30/+0x38/+0x3c/+0x40/+0x44 (clock set-up, stored).
 *
 * Codec (driver table key 0x4281; Session 27 RE, spec in
 * docs/research/audio-path.md): 16-bit register address, 8-bit data.
 *   write   [0x6c, msb, lsb, 0x00, data]
 *   stereo  [0x6c, msb, lsb | 0x80, n - 1, d0, d1...] -> reg, reg + 1, ...
 *   read    [0x6d, msb, lsb, 0x00, x]  -> the data byte is rx[4]
 * The driver does read-modify-write through 0x08417e64, so every register
 * reads back; there is no chip-ID read. Status 0x002f: the stop sequence
 * 0x080d073e spins (no timeout) until bit 7 is SET -> it always reads 0x80.
 * 0x9901 (0xa5, 0x00) is an unlock; stored like the rest.
 *
 * Polled mode: 0x083f4ee8 also has a byte-at-a-time path (taken when its
 * svc 0x46 query says so, e.g. while the clock driver reprograms the PLL),
 * which never sets START: per byte it writes +0x34 = 1, the TX byte,
 * +0x4c = 1, then waits for the RX level (loop 0x083f50aa) and pops one
 * byte (receive-only: +0x04 bit0 set, no TX byte, the +0x34 write clocks
 * one byte in). Each such TX byte is a one-byte exchange here: the RX byte is there
 * at once (rx[4] of a read command once its fifth byte is out); the bytes
 * add up to one codec command, acted on at the next flush, START or CS
 * release. Before this, those TX bytes were dropped and the RX wait spun
 * forever. (The macOS machine, ~/n31-a2dp-emulator nano7_codec.c, handles
 * the same polled path for XNU's N31Peripherals the same way.)
 *
 * Headphone jack: the codec also detects the plug.  The OS task 0x0856719c
 * waits for GPIO 0x55 (active low), reads and thereby clears the events
 * 0x007b / 0x007c (masks 0x0079 / 0x007a, 1 = masked), then takes
 *   0x0077 bit7  a plug is in (0x0818716c)
 * and starts the codec's plug test (0x083fcf7c case 3: 0x0074 = 0x9e, then
 * mask 0x007a with bits 3 and 4 open), whose end is an event in 0x007c:
 * bit3 = with a microphone, bit4 alone = without; then
 *   0x0078 bit0  microphone contact shorted = plain headphones, type 1
 * (0x0813bad0; the meaning of these bits is inferred from its branches).
 * It then announces the output (event 0x60002).  With no output the OS pauses
 * the music when the display goes off (0x08264cc4), as after 60 s without a
 * touch.  The sound of this machine always goes somewhere, so a plug is in;
 * NANO7_HEADPHONES=0 takes it out.  The plug is reported JACK_REPORT_MS
 * after start or after loading a state, if that state had it otherwise.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include "nano7_codec.h"
#include "nano7_gpio.h"
#include "nano7_clock.h"
#include "qemu/timer.h"
#include "migration/vmstate.h"

#define SSP_SIZE        0x1000
#define SSP_MAX_XFER    64

#define ST_DONE         (1u << 0)
#define ST_TXREQ        (1u << 1)
#define ST_RXDATA       (1u << 5)
#define ST_DONE2        (1u << 22)

#define CODEC_STATUS    0x002f
#define CODEC_JACK      0x0077
#define CODEC_JACK_MIC  0x0078
#define CODEC_JACK_EV1  0x007b      /* read clears */
#define CODEC_JACK_EV2  0x007c      /* read clears */
#define JACK_IN         0x80
#define JACK_MIC_SHORT  0x01
#define JACK_EV_IN      0x40        /* the OS treats 0x40 and 0x20 alike */
#define JACK_EV_OUT     0x20
#define JACK_EV2_NO_MIC 0x10
#define JACK_REPORT_MS  300
#define CODEC_JACK_MODE 0x0074
#define CODEC_JACK_MSK2 0x007a

typedef struct Nano7CodecState {
    MemoryRegion mr;
    uint32_t regs[SSP_SIZE / 4];
    uint32_t flags;
    qemu_irq irq;
    QEMUTimer *xfer_timer;
    QEMUTimer *jack_timer;      /* not migrated: codec_post_load arms it */
    uint8_t tx[SSP_MAX_XFER], rx[SSP_MAX_XFER];
    uint32_t tx_len, tx_want, rx_len, rx_pos;
    bool busy;
    uint8_t ptx[SSP_MAX_XFER];  /* polled mode: the command so far */
    uint32_t ptx_len;
    uint8_t creg[0x10000];      /* codec register file */
    uint64_t writes, reads;
    unsigned log_lines;
} Nano7CodecState;

static void ssp_update(Nano7CodecState *s)
{
    qemu_set_irq(s->irq, (s->flags & (ST_DONE | ST_TXREQ | ST_RXDATA |
                                      ST_DONE2)) != 0);
}

static uint8_t codec_read(Nano7CodecState *s, uint16_t reg)
{
    uint8_t v = s->creg[reg];

    if (reg == CODEC_JACK_EV1 || reg == CODEC_JACK_EV2) {
        s->creg[reg] = 0;
        if (!s->creg[CODEC_JACK_EV1] && !s->creg[CODEC_JACK_EV2]) {
            nano7_gpio_set_level(NANO7_GPIO_CODEC_IRQ, 1);
        }
    }
    return reg == CODEC_STATUS ? v | 0x80 : v;
}

static void codec_jack_report(void *opaque)
{
    Nano7CodecState *s = opaque;
    const char *e = getenv("NANO7_HEADPHONES"), *m = getenv("NANO7_MIC");
    bool in = !e || strcmp(e, "0") != 0, mic = m && *m;

    nano7_gpio_set_level(NANO7_GPIO_CODEC_IRQ, 1);
    if (in != !!(s->creg[CODEC_JACK] & JACK_IN) ||
        (in && mic != !(s->creg[CODEC_JACK_MIC] & JACK_MIC_SHORT))) {
        s->creg[CODEC_JACK] = in ? mic ? JACK_IN | 0x12 : JACK_IN : 0;
        s->creg[CODEC_JACK_MIC] = in ? mic ? 0x42 : JACK_MIC_SHORT : 0;
        s->creg[CODEC_JACK_EV1] |= in ? JACK_EV_IN : JACK_EV_OUT;
        fprintf(stderr, "[nano7-codec] headphones %s\n", in ? "in" : "out");
    }
    if (s->creg[CODEC_JACK_EV1] || s->creg[CODEC_JACK_EV2]) {
        nano7_gpio_set_level(NANO7_GPIO_CODEC_IRQ, 0);
    }
}

/* the OS opened the mask for the end of the plug test: it ends */
static void codec_jack_test(Nano7CodecState *s, uint16_t reg)
{
    if (reg == CODEC_JACK_MSK2 && (s->creg[CODEC_JACK] & JACK_IN) &&
        (s->creg[CODEC_JACK_MODE] & 0x86) == 0x86 &&
        !(s->creg[reg] & JACK_EV2_NO_MIC)) {
        s->creg[CODEC_JACK_EV2] |= s->creg[CODEC_JACK_MIC] & JACK_MIC_SHORT ?
                                   JACK_EV2_NO_MIC : 0x08;
        nano7_gpio_set_level(NANO7_GPIO_CODEC_IRQ, 0);
    }
}

static void codec_jack_arm(Nano7CodecState *s)
{
    /* host time: a state load moves the virtual clock, and the list of
     * timers moved with it (nano7_clock_track) is part of the state */
    timer_mod(s->jack_timer, qemu_clock_get_ms(QEMU_CLOCK_REALTIME) +
              JACK_REPORT_MS);
}

static void codec_log(Nano7CodecState *s, const char *what, uint16_t reg,
                      uint8_t v)
{
    if (s->log_lines++ < 64) {
        fprintf(stderr, "[nano7-codec] t=%.3f s %s 0x%04x %s 0x%02x\n",
                nano7_now_ns() / 1e9, what, reg,
                what[0] == 'R' ? "->" : "=", v);
    }
}

/* act on a codec command t[0..n); rx (n bytes) gets the full-duplex reply */
static void codec_cmd(Nano7CodecState *s, const uint8_t *t, unsigned n,
                      uint8_t *rx)
{
    unsigned i;

    if (rx) {
        memset(rx, 0, n);
    }
    if (n >= 5 && (t[0] == 0x6c || t[0] == 0x6d)) {
        bool multi = t[0] == 0x6c && (t[2] & 0x80) && t[3];
        uint16_t reg = t[1] << 8 | (multi ? t[2] & 0x7f : t[2]);

        if (t[0] == 0x6d) {
            uint8_t v = codec_read(s, reg);

            if (rx) {
                rx[4] = v;
            }
            s->reads++;
            codec_log(s, "R", reg, v);
        } else if (multi) {
            for (i = 0; i <= t[3] && 4 + i < n; i++) {
                s->creg[(uint16_t)(reg + i)] = t[4 + i];
                codec_log(s, "W", reg + i, t[4 + i]);
            }
            s->writes++;
        } else {
            s->creg[reg] = t[4];
            s->writes++;
            codec_jack_test(s, reg);
            codec_log(s, "W", reg, t[4]);
        }
    }
}

/* all TX bytes are in: act on the codec command, build the full-duplex RX */
static void codec_xfer(Nano7CodecState *s)
{
    codec_cmd(s, s->tx, s->tx_want, s->rx);
    s->rx_len = s->tx_want;
    s->rx_pos = 0;
}

/* polled mode: the bytes so far are one command (reads were answered as
 * their data byte went out) */
static void codec_polled_end(Nano7CodecState *s)
{
    if (s->ptx_len) {
        if (s->ptx[0] == 0x6c) {
            codec_cmd(s, s->ptx, s->ptx_len, NULL);
        }
        s->ptx_len = 0;
    }
}

/* polled mode: one TX byte out, one RX byte in */
static void codec_polled_byte(Nano7CodecState *s, uint8_t v)
{
    uint8_t r = 0;

    if (s->ptx_len < SSP_MAX_XFER) {
        s->ptx[s->ptx_len++] = v;
    }
    if (s->ptx_len == 5 && s->ptx[0] == 0x6d) {
        uint8_t rx[5];

        codec_cmd(s, s->ptx, 5, rx);
        r = rx[4];
    }
    if (s->rx_pos == s->rx_len) {
        s->rx_pos = s->rx_len = 0;
    }
    if (s->rx_len < SSP_MAX_XFER) {
        s->rx[s->rx_len++] = r;
    }
}

static void ssp_xfer_done(void *opaque)
{
    Nano7CodecState *s = opaque;

    codec_xfer(s);
    s->busy = false;
    s->flags |= ST_DONE | ST_DONE2 | ST_RXDATA;
    ssp_update(s);
}

/* a state from before transfers were over at once can have one under way */
static void ssp_catch_up(Nano7CodecState *s)
{
    if (s->busy && timer_pending(s->xfer_timer) &&
        timer_expire_time_ns(s->xfer_timer) <=
        qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL)) {
        timer_del(s->xfer_timer);
        ssp_xfer_done(s);
    }
}

static uint64_t ssp_read(void *opaque, hwaddr off, unsigned size)
{
    Nano7CodecState *s = opaque;

    switch (off) {
    case 0x08:
        ssp_catch_up(s);
        return s->flags | MIN(s->rx_len - s->rx_pos, 31u) << 11;
    case 0x20:
        return s->rx_pos < s->rx_len ? s->rx[s->rx_pos++] : 0;
    default:
        return s->regs[off / 4];
    }
}

static void ssp_write(void *opaque, hwaddr off, uint64_t value, unsigned size)
{
    Nano7CodecState *s = opaque;
    uint32_t v = value, old = s->regs[off / 4];

    switch (off) {
    case 0x00:
        if (v & 0xc) {                  /* flush FIFOs */
            codec_polled_end(s);
            s->rx_len = s->rx_pos = 0;
        }
        break;
    case 0x0c:
        if ((v & 2) && !(old & 2)) {    /* CS released */
            codec_polled_end(s);
        }
        break;
    case 0x04:
        if ((v & 0x100) && !(old & 0x100) && !s->busy) {    /* START */
            codec_polled_end(s);
            s->tx_want = MIN(s->regs[0x4c / 4] ? s->regs[0x4c / 4] :
                             s->regs[0x34 / 4], SSP_MAX_XFER);
            s->tx_len = 0;
            s->busy = true;
            s->flags |= ST_TXREQ;
        }
        break;
    case 0x08:
        s->flags &= ~v;
        break;
    case 0x34:
        if (!s->busy && v == 1 && (s->regs[0x04 / 4] & 1)) {
            codec_polled_byte(s, 0);    /* receive-only polled byte */
        }
        break;
    case 0x10:
        if (!s->busy) {
            codec_polled_byte(s, v);
        } else if (s->tx_len < s->tx_want) {
            s->tx[s->tx_len++] = v;
            if (s->tx_len == s->tx_want) {
                s->flags &= ~ST_TXREQ;
                /* at once: a late end is a crash (see nano7_touch.c) */
                ssp_xfer_done(s);
            }
        }
        break;
    }
    s->regs[off / 4] = v;
    ssp_update(s);
}

static const MemoryRegionOps ssp_ops = {
    .read = ssp_read,
    .write = ssp_write,
    .endianness = DEVICE_NATIVE_ENDIAN,
    .valid = { .min_access_size = 4, .max_access_size = 4 },
    .impl = { .min_access_size = 4, .max_access_size = 4 },
};

static int codec_post_load(void *opaque, int version_id)
{
    ssp_update(opaque);
    codec_jack_arm(opaque);
    return 0;
}

static bool codec_polled_needed(void *opaque)
{
    return ((Nano7CodecState *)opaque)->ptx_len != 0;
}

/* only while a polled command is under way: older states load unchanged */
static const VMStateDescription vmstate_codec_polled = {
    .name = "nano7-codec/polled",
    .version_id = 1,
    .minimum_version_id = 1,
    .needed = codec_polled_needed,
    .fields = (const VMStateField[]) {
        VMSTATE_UINT8_ARRAY(ptx, Nano7CodecState, SSP_MAX_XFER),
        VMSTATE_UINT32(ptx_len, Nano7CodecState),
        VMSTATE_END_OF_LIST()
    }
};

static const VMStateDescription vmstate_codec = {
    .name = "nano7-codec",
    .version_id = 1,
    .minimum_version_id = 1,
    .post_load = codec_post_load,
    .subsections = (const VMStateDescription * const []) {
        &vmstate_codec_polled,
        NULL
    },
    .fields = (const VMStateField[]) {
        VMSTATE_UINT32_ARRAY(regs, Nano7CodecState, SSP_SIZE / 4),
        VMSTATE_UINT32(flags, Nano7CodecState),
        VMSTATE_TIMER_PTR(xfer_timer, Nano7CodecState),
        VMSTATE_UINT8_ARRAY(tx, Nano7CodecState, SSP_MAX_XFER),
        VMSTATE_UINT8_ARRAY(rx, Nano7CodecState, SSP_MAX_XFER),
        VMSTATE_UINT32(tx_len, Nano7CodecState),
        VMSTATE_UINT32(tx_want, Nano7CodecState),
        VMSTATE_UINT32(rx_len, Nano7CodecState),
        VMSTATE_UINT32(rx_pos, Nano7CodecState),
        VMSTATE_BOOL(busy, Nano7CodecState),
        VMSTATE_BUFFER(creg, Nano7CodecState),
        VMSTATE_END_OF_LIST()
    }
};

void nano7_codec_attach(MemoryRegion *parent, hwaddr base, qemu_irq irq)
{
    Nano7CodecState *s = g_new0(Nano7CodecState, 1);

    s->irq = irq;
    s->xfer_timer = timer_new_ns(QEMU_CLOCK_VIRTUAL, ssp_xfer_done, s);
    nano7_clock_track(s->xfer_timer, false);
    s->jack_timer = timer_new_ms(QEMU_CLOCK_REALTIME, codec_jack_report, s);
    nano7_gpio_model_pin(NANO7_GPIO_CODEC_IRQ, 1);
    codec_jack_arm(s);
    vmstate_register_any(NULL, &vmstate_codec, s);
    memory_region_init_io(&s->mr, NULL, &ssp_ops, s, "nano7.spi0-codec",
                          SSP_SIZE);
    memory_region_add_subregion_overlap(parent, base, &s->mr, 0);
}
