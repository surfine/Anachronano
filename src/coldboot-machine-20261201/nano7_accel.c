/*
 * nano7_accel.c -- the iPod nano 7G accelerometer: an ST LIS3DH on I2C1,
 * 7-bit address 0x18 (docs/research/accel.md: WHO_AM_I 0x0f = 0x33 probed
 * at 0x08147ff0; the OS's "Accelerometer" task samples it every 10 ms and
 * keeps the last sample, scaled to 1/65536 g, at 0x08a91e50, which apps
 * such as the Mario Kart 64 port read for tilt steering).
 *
 * How the OS reads it (Session 66 RE): the chip's interrupt reaches the CPU
 * through the PMU (event status reg4 bit4 -> mask 0x2000); the PMU event
 * thread then drains the FIFO (0x081838e4): FIFO_SRC (0x2f) bits 4:0 =
 * samples, and per sample 5 bytes from 0xa9 (auto-increment) of which it
 * keeps the high bytes OUT_X_H / Y_H / Z_H as signed 8-bit counts at +-4 g
 * (32 per g), minus calibration offsets, through the axis matrix (Z
 * negated in snap6), times 2048 into the sample at 0x08a91e50. Set-up:
 * CTRL1 0x57 (100 Hz), FIFO_CTRL 0x85 (stream, watermark 5), CTRL5 FIFO
 * enable; CTRL3 is not used.
 * Model: WHO_AM_I, STATUS (new data), OUT_X_L..OUT_Z_H (16-bit
 * left-justified, 1 g = 0x2000 at +-4 g) from the emulated orientation, a
 * FIFO filled at 100 Hz (up to 32 samples, all the current orientation)
 * whose FIFO_SRC counts them; reading OUT_Z_H pops one. Reaching the
 * watermark (5: every 50 ms) raises the PMU event, and the OS drains all
 * waiting samples (one event per sample cost ~16 % idle CPU). Sub-address bit 7 = auto-increment, as on the
 * chip (OUT wraps 0x2d -> 0x28).
 * FIFO depth: every sample is the current orientation (no history), so
 * samples past the watermark add nothing but I2C reads. On the touch 4 an
 * I2C byte costs milliseconds (the driver runs from IRAM under TCG), the
 * FIFO reached 32 before each drain, and the drain (160 bytes, ~1 s) ran
 * before the same PMU event thread read the button levels: Home was seen
 * held for 1.7-3.3 s and did nothing. The model holds at most the
 * watermark's count of samples; NANO7_ACCEL_FULL_FIFO=1 fills all 32.
 * Sample rate: while the orientation is steady, a new sample comes every
 * NANO7_ACCEL_IDLE_MS (default 1000 ms: a drain every ~5 s); any tilt
 * change (the arrow keys) goes back to the OS's 100 Hz at once and stays
 * there for that long after the last change. Why: on the touch 4 an I2C
 * register access takes 25-35 ms of wall time, the OS's drains kept bus 1 (shared with
 * the PMU: buttons, battery, RTC) busy most of the time at ~2 drains/s,
 * and with no accelerometer events Done->home and opening Music took half
 * as long. NANO7_ACCEL_IDLE_MS=0 keeps 100 Hz throughout.
 * Except when a program of the OS begins to listen (nano7_accel_wanted, from
 * the native engine): it gets a full FIFO at once, as it would from the chip
 * within 50 ms. Now Playing waits for the first sample, up to 1000 rounds of
 * its main thread's sleep, before it opens: 0.5-3 s with the idle rate.
 * The same when the chip is powered up: until the first sample after a wake,
 * Now Playing's knob showed what was in the memory of its picture.
 *
 * With the iOS app (nano7_link.h) the samples are the touch 4's own.  The
 * OS's axes (0x08182da8) are the screen's: upright y = -1 g like iOS's, but
 * x = +1 g with the left edge down (it turns a photo's top to the right edge
 * then, and a touch along with it) and so, the chip being right-handed and
 * its Z negated by the OS, z = +1 g face up, where the OS keeps the side it
 * has.  The chip thus has iOS's Y and Z and the opposite X.  Samples come at
 * the OS's rate while the device moves and for idle_ticks after that, five at
 * a time, and at the idle rate otherwise.
 *
 * Without the app: the device held in landscape, screen tilted 30 degrees
 * towards the player (gravity (-0.5, 0, 0.87) g as the OS sees it; the
 * chip's Z is the opposite), rotated
 * like a steering wheel by the tilt angle: Left / Right arrow held (outside
 * the F8 pad mode) ramps it to -/+ 30 degrees in 0.25 s and releasing
 * brings it back; NANO7_TILT=deg pins it (tests). NANO7_ACCEL=0 stops the
 * samples and their PMU events (the chip then answers but never has data,
 * as the old plain register file did). NANO7_ACCEL_TRACE=1 logs
 * the register traffic and the OS's sample once a second.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include <math.h>
#include "qemu/timer.h"
#include "migration/vmstate.h"
#include "exec/address-spaces.h"
#include "ui/input.h"
#include "nano7_accel.h"
#include "nano7_clock.h"
#include "nano7_lcd.h"
#include "nano7_pmu.h"

#define ACC_ADDR        0x18
#define ACC_TICK_NS     10000000LL      /* 10 ms */
#define ACC_MAX_DEG     35.0            /* MK64: full lock at ~0.45 g */
#define ACC_FIFO        32
#define ACC_RAMP_DEG    (ACC_MAX_DEG / 25)      /* per tick: 0.25 s */
#define ACC_PITCH_DEG   30.0
#define ACC_OS_SAMPLE   0x08a91e50u
#define ACC_CLIENTS     0x08a91e10u     /* 8 of {bit 0 used, 1 on; program} */
#define ACC_ROTATION    0x08157ec9u     /* these two take every other sample */
#define ACC_SHAKE       0x08157eedu
#define ACC_GLOSS       0x0824a20du     /* the knob in Now Playing */
#define ACC_STEP        256             /* 1/8192 g: the OS reads 1/32 g */
#define ACC_MOVED       (ACC_STEP * 3 / 4)

typedef struct Nano7AccelState {
    uint8_t regs[256];
    uint8_t ptr;
    bool have_ptr, autoinc;
    QEMUTimer *timer;
    int32_t tilt_mdeg;          /* current, 1/1000 degree */
    int keys;                   /* bit 0 left, bit 1 right */
    bool fixed, trace;
    bool irq_off;               /* NANO7_ACCEL=0: no samples, no events */
    bool full_fifo;             /* NANO7_ACCEL_FULL_FIFO=1: fill to 32 */
    bool wanted;                /* fill the FIFO now */
    unsigned idle_ticks;        /* NANO7_ACCEL_IDLE_MS / 10 ms (0 = off) */
    unsigned steady;            /* ticks since the orientation changed */
    unsigned skip;              /* ticks left out before the next one */
    unsigned ticks;
    uint8_t fifo;               /* unread samples */
    uint8_t head;               /* the oldest of them */
    int16_t q[ACC_FIFO][3];
    int16_t now[3];             /* X, Y, Z of the chip, 1/8192 g */
    Nano7Link *link;            /* the app's samples are in use */
    bool link_known;
    uint32_t link_n;            /* h_accs the last time */
    uint32_t link_pos;          /* the next sample, in 1/256 */
    int16_t ref[3];             /* when it last moved */
    int32_t calm[3];            /* the running mean, 1/16 of now's unit */
    uint32_t calm_n;            /* the last sample in it */
} Nano7AccelState;

static Nano7AccelState *acc;

/* OUT_X_L..OUT_Z_H: the oldest sample, or the current one */
static void acc_out(Nano7AccelState *s)
{
    const int16_t *v = s->fifo ? s->q[s->head] : s->now;
    int i;

    for (i = 0; i < 3; i++) {
        stw_le_p(&s->regs[0x28 + 2 * i], v[i]);
    }
}

static void acc_update_out(Nano7AccelState *s)
{
    double t = s->tilt_mdeg / 1000.0 * M_PI / 180;
    double p = ACC_PITCH_DEG * M_PI / 180;
    double g[3] = { -sin(p), sin(t) * cos(p), -cos(t) * cos(p) };
    int i;

    for (i = 0; i < 3; i++) {
        s->now[i] = MAX(-32768, MIN(32767, lrint(g[i] * 8192)));
    }
    acc_out(s);
}

/*
 * A hand trembles: ~0.02 g, some ten times a second, about one step of what
 * the OS reads, and for each step it draws Now Playing again, for the light
 * on the volume knob. Programs that ask which way is down get the mean of
 * the last ~0.1 s, never more than 1 1/2 steps behind the device, and the
 * next step only when the mean is a quarter of a step past the edge.
 */
static void acc_calm(Nano7AccelState *s, uint32_t n)
{
    int32_t k = (int32_t)((n - s->calm_n) << 8) >> 8;   /* 24 bits */
    int i;

    if (k > 16 || k < -NANO7_LINK_ACCS) {       /* it has been away */
        k = 16;
    }
    for (; k > 0; k--) {
        const int16_t *h = s->link->h_acc[(n - k + 1) % NANO7_LINK_ACCS];

        for (i = 0; i < 3; i++) {
            int32_t v = (i == 0 ? -MAX(h[i], -32767) : h[i]) * 16;
            int32_t far = ACC_STEP * 3 / 2 * 16;

            s->calm[i] += (v - s->calm[i]) / 4;
            s->calm[i] = MIN(MAX(s->calm[i], v - far), v + far);
        }
        s->calm_n = n;
    }
    for (i = 0; i < 3; i++) {
        int v = s->calm[i] / 16, mid = (s->now[i] & -ACC_STEP) + ACC_STEP / 2;

        if (abs(v - mid) > ACC_STEP * 3 / 4) {
            s->now[i] = v;
        }
    }
}

/* the app's sample 10 ms after the last one; true if the device moved */
static bool acc_from_link(Nano7AccelState *s)
{
    Nano7Link *l = s->link;
    uint32_t end = __atomic_load_n(&l->h_accs, __ATOMIC_ACQUIRE) << 8;
    uint32_t rate = l->g_accel, step = (rate ? rate : 100) * 256 / 100;
    int32_t behind;
    bool moved = false;
    int i;

    s->link_pos += step;
    behind = end - 256 - s->link_pos;
    if (behind < 0) {
        s->link_pos = end - 256;            /* none yet: the newest again */
    } else if (behind > step * 16) {
        s->link_pos = end - 256 - step * 5;
    }
    if (rate == 50) {
        acc_calm(s, s->link_pos >> 8);
    }
    for (i = 0; i < 3; i++) {
        int v = l->h_acc[(s->link_pos >> 8) % NANO7_LINK_ACCS][i];

        if (rate != 50) {
            s->now[i] = i == 0 ? -MAX(v, -32767) : v;
        }
        moved |= abs(s->now[i] - s->ref[i]) >= ACC_MOVED ||
                 (rate == 50 && s->now[i] != s->ref[i]);
    }
    if (moved) {
        memcpy(s->ref, s->now, sizeof(s->ref));
        nano7_lcd_moved();              /* an app may follow it */
    }
    return moved;
}

/* FIFO_SRC: WTM 7, OVRN 6 (full), EMPTY 5, FSS 4:0 */
static void acc_fifo_src(Nano7AccelState *s)
{
    s->regs[0x2f] = MIN(s->fifo, 31) |
                    (s->fifo && s->fifo >= (s->regs[0x2e] & 0x1f) ? 0x80 : 0) |
                    (s->fifo == ACC_FIFO ? 0x40 : 0) | (s->fifo ? 0 : 0x20);
}

static void acc_push(Nano7AccelState *s, unsigned max)
{
    if (s->fifo >= max) {               /* the oldest makes room */
        s->head = (s->head + 1) % ACC_FIFO;
        s->fifo--;
    }
    memcpy(s->q[(s->head + s->fifo++) % ACC_FIFO], s->now, sizeof(s->now));
}

/* powered (CTRL1 ODR), FIFO enabled and not in bypass */
static bool acc_on(Nano7AccelState *s)
{
    return !s->irq_off && (s->regs[0x20] & 0xf0) && (s->regs[0x24] & 0x40) &&
           (s->regs[0x2e] & 0xc0);
}

/* the device in the hand: the samples of the time until the OS reads them */
static void acc_tick_link(Nano7AccelState *s)
{
    unsigned wtm = MAX(1, s->regs[0x2e] & 0x1f), i;
    bool moved = false;

    for (i = 0; i < wtm; i++) {
        moved |= acc_from_link(s);
        if (acc_on(s)) {
            acc_push(s, s->full_fifo ? ACC_FIFO : wtm);
        }
    }
    s->wanted = false;
    s->steady = moved ? 0 : s->steady + wtm;
    acc_fifo_src(s);
    acc_out(s);
    if (s->fifo >= wtm) {
        nano7_pmu_raise(4, 1u << 4);
    }
    s->skip = s->idle_ticks >= 2 && s->steady >= s->idle_ticks ?
              s->idle_ticks * wtm - 1 : wtm - 1;
    nano7_timer_mod(s->timer, nano7_now_ns() + (s->skip + 1) * ACC_TICK_NS);
}

static void acc_tick(void *opaque)
{
    Nano7AccelState *s = opaque;
    int target = (s->keys & 1 ? -1 : 0) + (s->keys & 2 ? 1 : 0);
    int32_t want = target * (int32_t)(ACC_MAX_DEG * 1000);
    int32_t step = ACC_RAMP_DEG * 1000;

    if (s->link) {
        acc_tick_link(s);
        return;
    }
    s->steady += s->skip;
    s->skip = 0;
    if (!s->fixed && s->tilt_mdeg != want) {
        s->tilt_mdeg = s->tilt_mdeg < want ? MIN(want, s->tilt_mdeg + step)
                                           : MAX(want, s->tilt_mdeg - step);
        acc_update_out(s);
        s->steady = 0;
        nano7_lcd_touched();
    } else if (s->steady < UINT_MAX) {
        s->steady++;
    }
    if (acc_on(s) &&                    /* a new sample */
        (s->wanted || s->idle_ticks < 2 || s->steady < s->idle_ticks ||
         s->steady % s->idle_ticks == 0)) {
        unsigned wtm = MAX(1, s->regs[0x2e] & 0x1f);

        do {
            acc_push(s, s->full_fifo ? ACC_FIFO : MAX(wtm, s->fifo));
        } while (s->wanted && s->fifo < wtm);
        s->wanted = false;
        acc_fifo_src(s);
        acc_out(s);
        if (s->fifo >= wtm) {
            nano7_pmu_raise(4, 1u << 4);  /* watermark: INT -> PMU 0x2000 */
        }
    }
    if (s->trace && ++s->ticks % 100 == 0) {
        int32_t v[3];
        int i;

        for (i = 0; i < 3; i++) {
            v[i] = address_space_ldl_le(&address_space_memory,
                                        ACC_OS_SAMPLE + 4 * i,
                                        MEMTXATTRS_UNSPECIFIED, NULL);
        }
        fprintf(stderr, "[nano7-accel] tilt %.1f deg, OS sample %d %d %d "
                "(%.3f %.3f %.3f g)\n", s->tilt_mdeg / 1000.0, v[0], v[1],
                v[2], v[0] / 65536.0, v[1] / 65536.0, v[2] / 65536.0);
    }
    /* nothing to do before the next idle sample: sleep until then */
    if (s->idle_ticks >= 2 && s->steady >= s->idle_ticks && !s->trace &&
        s->steady < UINT_MAX / 2) {
        s->skip = s->idle_ticks - 1 - s->steady % s->idle_ticks;
    }
    nano7_timer_mod(s->timer, nano7_now_ns() + (s->skip + 1) * ACC_TICK_NS);
}

static void acc_start(void *opaque, bool rx)
{
    Nano7AccelState *s = opaque;

    if (!rx) {
        s->have_ptr = false;
    }
}

static bool acc_write(void *opaque, uint8_t v)
{
    Nano7AccelState *s = opaque;

    if (!s->have_ptr) {
        s->ptr = v & 0x7f;
        s->autoinc = v & 0x80;
        s->have_ptr = true;
    } else {
        if (s->trace) {
            fprintf(stderr, "[nano7-accel] write reg 0x%02x = 0x%02x\n",
                    s->ptr, v);
        }
        if (s->ptr == 0x20 && (v & 0xf0) && !(s->regs[0x20] & 0xf0)) {
            nano7_accel_wanted();       /* powered up: the OS was asleep */
        }
        if (s->ptr != 0x0f && (s->ptr < 0x27 || s->ptr > 0x2d)) {
            s->regs[s->ptr] = v;        /* read-only registers keep */
        }
        if (s->autoinc) {
            s->ptr = (s->ptr + 1) & 0x7f;
        }
    }
    return true;
}

static uint8_t acc_read(void *opaque)
{
    Nano7AccelState *s = opaque;
    uint8_t v = s->regs[s->ptr];

    if (s->trace && (s->ptr < 0x28 || s->ptr > 0x2d)) {
        fprintf(stderr, "[nano7-accel] read reg 0x%02x = 0x%02x\n", s->ptr,
                v);
    }
    if (s->ptr == 0x2d && s->fifo) {    /* one sample read */
        s->head = (s->head + 1) % ACC_FIFO;
        s->fifo--;
        acc_fifo_src(s);
        acc_out(s);
    }
    if (s->autoinc) {
        s->ptr = s->ptr == 0x2d ? 0x28 : (s->ptr + 1) & 0x7f;
    }
    return v;
}

bool nano7_accel_key(int qcode, bool down)
{
    int bit = qcode == Q_KEY_CODE_LEFT ? 1 : qcode == Q_KEY_CODE_RIGHT ? 2 : 0;

    if (!acc || !bit) {
        return false;
    }
    acc->keys = down ? acc->keys | bit : acc->keys & ~bit;
    if (acc->skip) {
        acc->skip = 0;
        nano7_timer_mod(acc->timer, nano7_now_ns() + ACC_TICK_NS);
    }
    return true;
}

void nano7_accel_wanted(void)
{
    if (acc && !acc->irq_off) {
        acc->wanted = true;
        acc->skip = 0;
        nano7_timer_mod(acc->timer, nano7_now_ns() + ACC_TICK_NS / 10);
    }
}

void nano7_accel_link(Nano7Link *l)
{
    Nano7AccelState *s = acc;
    uint32_t n = __atomic_load_n(&l->h_accs, __ATOMIC_ACQUIRE), rate = 0;
    bool fresh;
    int i;

    if (!s || s->fixed) {
        return;
    }
    for (i = 0; i < 8 && acc_on(s); i++) {
        uint32_t c[2];

        address_space_read(&address_space_memory, ACC_CLIENTS + 8 * i,
                           MEMTXATTRS_UNSPECIFIED, c, sizeof(c));
        if ((c[0] & 3) == 3) {
            rate = MAX(rate, c[1] == ACC_ROTATION || c[1] == ACC_SHAKE ||
                             c[1] == ACC_GLOSS ? 50 : 100);
        }
    }
    l->g_accel = rate;
    fresh = s->link_known && n != s->link_n;
    s->link_known = true;
    s->link_n = n;
    if (!fresh) {
        return;                         /* no app, or it has not begun */
    }
    if (!s->link || (s->idle_ticks >= 2 && s->steady >= s->idle_ticks)) {
        s->link = l;
        s->link_pos = (n - 1) << 8;
        if (acc_from_link(s)) {
            s->steady = 0;              /* it moves: the OS's rate, now */
            s->link_pos = (n - 6) << 8;
            nano7_timer_mod(s->timer, nano7_now_ns() + ACC_TICK_NS / 10);
        }
    }
}

static int acc_post_load(void *opaque, int version_id)
{
    Nano7AccelState *s = opaque;
    int i;

    acc_update_out(s);
    s->fifo = MIN(s->fifo, ACC_FIFO);
    s->head = 0;
    for (i = 0; i < s->fifo; i++) {
        memcpy(s->q[i], s->now, sizeof(s->now));
    }
    return 0;
}

static const VMStateDescription vmstate_accel = {
    .name = "nano7-accel",
    .version_id = 1,
    .minimum_version_id = 1,
    .post_load = acc_post_load,
    .fields = (const VMStateField[]) {
        VMSTATE_UINT8_ARRAY(regs, Nano7AccelState, 256),
        VMSTATE_UINT8(ptr, Nano7AccelState),
        VMSTATE_BOOL(have_ptr, Nano7AccelState),
        VMSTATE_BOOL(autoinc, Nano7AccelState),
        VMSTATE_INT32(tilt_mdeg, Nano7AccelState),
        VMSTATE_UINT8(fifo, Nano7AccelState),
        VMSTATE_TIMER_PTR(timer, Nano7AccelState),
        VMSTATE_END_OF_LIST()
    }
};

void nano7_accel_attach(Nano7I2CBus *bus)
{
    Nano7AccelState *s = g_new0(Nano7AccelState, 1);
    Nano7I2CSlave sl = {
        .addr = ACC_ADDR, .opaque = s,
        .start = acc_start, .write = acc_write, .read = acc_read,
    };
    const char *t = getenv("NANO7_TILT");

    s->regs[0x0f] = 0x33;       /* WHO_AM_I: LIS3DH */
    s->regs[0x27] = 0x0f;       /* STATUS: ZYXDA + X / Y / Z new data */
    s->regs[0x2f] = 0x20;       /* FIFO_SRC: empty */
    /* as the OS left the chip before the snapshot (a snapshot resume never
     * re-runs its set-up, 0x0815fbdc): 100 Hz, +-4 g, FIFO stream mode,
     * watermark 5 */
    s->regs[0x20] = 0x57;
    s->regs[0x23] = 0x10;
    s->regs[0x24] = 0x40;
    s->regs[0x2e] = 0x85;
    s->irq_off = getenv("NANO7_ACCEL") && !strcmp(getenv("NANO7_ACCEL"), "0");
    s->full_fifo = getenv("NANO7_ACCEL_FULL_FIFO") &&
                   strcmp(getenv("NANO7_ACCEL_FULL_FIFO"), "0");
    s->idle_ticks = getenv("NANO7_ACCEL_IDLE_MS") ?
                    atoi(getenv("NANO7_ACCEL_IDLE_MS")) / 10 : 100;
    s->trace = getenv("NANO7_ACCEL_TRACE") &&
               strcmp(getenv("NANO7_ACCEL_TRACE"), "0");
    if (t && *t) {
        s->fixed = true;
        s->tilt_mdeg = lrint(g_ascii_strtod(t, NULL) * 1000);
    }
    acc_update_out(s);
    s->timer = timer_new_ns(QEMU_CLOCK_VIRTUAL, acc_tick, s);
    nano7_clock_track(nano7_clock_vcpu(s->timer), true);
    nano7_timer_mod(s->timer, nano7_now_ns() + ACC_TICK_NS);
    vmstate_register_any(NULL, &vmstate_accel, s);
    nano7_i2c_add_slave(bus, &sl);
    acc = s;
}
