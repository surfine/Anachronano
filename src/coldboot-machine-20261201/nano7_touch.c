/*
 * nano7_touch.c -- the iPod nano 7G multitouch controller as RetailOS sees
 * it: serial port 2 at 0x3d200000 (VIC IRQ 11) plus the report-ready line
 * GPIO 0x26 (group 1 bit 30, VIC IRQ 32). The host mouse drives it: press,
 * drag and release become touch reports (one contact).
 *
 * Driver (Session 21 RE, snap6; docs/research/touch-input.md): the ready
 * callback 0x08163ab1 masks GPIO 0x26 and wakes MultitouchTask (event
 * 0x43), which runs 0x0816b5d8: a 16-byte length query, then a fetch of
 * L + 5 bytes, then re-arms the line (0x083f6f3c(0x26, 1): mask bit set,
 * pending cleared). Each transfer is full duplex through 0x083f4ee8:
 *   +0x00 control   bits 2/3 = flush both FIFOs (driver spins on levels)
 *   +0x04 xfer ctl  read back; bit8 = START (cleared by the handler)
 *   +0x08 status    bit0 / bit22 done, bit1 TX wants data, bit5 RX has
 *                   data (W1C); bits 10:6 TX level, 15:11 RX level (live)
 *   +0x0c CS        bit1 clear = selected     +0x10 TX (word, low byte)
 *   +0x20 RX pop    +0x34 / +0x4c lengths (written, = transfer size)
 * Handler 0x08000fec: drains RX while the level is nonzero, fills TX on
 * bit1, signals event 0x44 on bit0/bit22, writes the status back.
 * Replies (by tx[2]): query (0) -> 16 bytes, LE16 L at 1, LE16 sum of
 * bytes 0..13 at 14 (L = 0: nothing to report); fetch (1) -> EA, 01, LE16
 * L, header checksum (bytes 0..4 sum to 0), payload (L - 2 bytes), LE16
 * payload sum. Payload: [0] 0x44, [2] record offset, [0x10] count, [0x11]
 * stride; record: id, state (3 down, 4 move, >= 5 up), type (1), 0, s16 X,
 * s16 Y raw. Pixels: x = (rawX + 75) * 239 / 2845, y = 431 - (rawY + 75) *
 * 431 / 5250 (inverted here). Down / move / up are separate reports, each
 * announced by GPIO 0x26 low (a level interrupt, see nano7_gpio.c).
 *
 * Loader protocol (Session 66; after a sleep / wake the OS restarts the
 * chip and uploads its firmware: 0x0801937c -> 0x0801f9dc -> probe
 * 0x08024988, upload 0x0802579c; failing 3 times panics at 0x08012b64 and
 * reboots - the wake crash). Frames are keyed by their first two bytes
 * (report frames start ea 01):
 *   19 c1 + 18 e1 x7   reset / enter loader            (status = 4bc1)
 *   1a a1 ...          status read: every 2 RX bytes = status, big endian;
 *                      the probe accepts 4bc1 (and a few other codes)
 *   18 e1 + data       firmware chunk, up to 0x1ff0 + 0x10 bytes, TX only
 *                                                      (status = 4bc1)
 *   1e 33 + 12 bytes   chip register write             (status = 4ad1)
 *   1f 01, 1d 53 ...   start the firmware / final setup (nothing checked)
 * The driver checks no checksum, only the status codes.
 * Model: a transfer is over with its last TX byte; the ready line is low
 * while a report is queued, and goes high when the chip select is released
 * after the transfer that served it.
 *
 * Over at once, not 20 us later by a timer, because the driver waits for its
 * event 0x44 for 100 ms only and never clears it. When the main loop, which
 * runs the timers, was held up for longer, the wait timed out, the late event
 * stayed set, and from then on each wait was over before its transfer. The
 * handler then wrote the reply where the driver's buffer had been on the
 * stack: a crash of the OS within a few swipes.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include "nano7_touch.h"
#include "nano7_gpio.h"
#include "qemu/timer.h"
#include "ui/input.h"
#include "exec/cpu-common.h"
#include "nano7_ui.h"
#include "migration/vmstate.h"
#include "nano7_clock.h"
#include "nano7_lcd.h"
#include <zlib.h>

#define TP_SIZE         0x1000
#define TP_MAX_XFER     0x200
#define TP_QUEUE        32
#define TP_POLL_NS      2000000         /* a release after a state load */
#define TP_PAYLOAD      0x22            /* one contact record */
#define TP_REC_OFF      0x12
#define TP_REC_STRIDE   0x10
#define TP_W            240
#define TP_H            432

#define ST_DONE         (1u << 0)
#define ST_TXREQ        (1u << 1)
#define ST_RXDATA       (1u << 5)
#define ST_DONE2        (1u << 22)

typedef struct TouchReport {
    uint8_t state;
    int16_t x, y;                       /* raw controller coordinates */
} TouchReport;

typedef struct Nano7TouchState {
    MemoryRegion mr;
    uint32_t regs[TP_SIZE / 4];
    uint32_t flags;                     /* latched status bits */
    bool trace;                         /* NANO7_TOUCH_TRACE: log transfers */
    uint16_t ld_status;                 /* loader status (firmware upload) */
    unsigned ld_frames;                 /* loader frames seen (log a few) */
    qemu_irq irq;
    QEMUTimer *xfer_timer, *poll_timer;
    uint8_t tx[TP_MAX_XFER], rx[TP_MAX_XFER];
    unsigned tx_len, tx_want, rx_len, rx_pos;
    bool busy, served;                  /* transfer active / took a report */
    bool line_low;
    TouchReport q[TP_QUEUE];
    unsigned q_head, q_n;
    int px, py;                         /* pointer position, display px */
    int64_t abs_u, abs_v;               /* raw absolute pointer position */
    int last_px, last_py;               /* position of the last report */
    bool down;
    bool moved;
    uint64_t reports, fetches;
} Nano7TouchState;

static Nano7TouchState *touch;

static void tp_update(Nano7TouchState *s)
{
    qemu_set_irq(s->irq, (s->flags & (ST_DONE | ST_TXREQ | ST_RXDATA |
                                      ST_DONE2)) != 0);
}

static uint32_t tp_status(Nano7TouchState *s)
{
    unsigned rx_level = MIN(s->rx_len - s->rx_pos, 31u);

    return s->flags | rx_level << 11;   /* TX level always 0 */
}

/* drive the ready line low when a report waits */
static void tp_poll(void *opaque)
{
    Nano7TouchState *s = opaque;

    if (s->q_n && !s->line_low && !s->busy) {
        s->line_low = true;
        nano7_gpio_set_level(NANO7_GPIO_TOUCH, 0);
    }
}

static void tp_fill(TouchReport *r, uint8_t state, int px, int py)
{
    r->state = state;
    /* invert x = (rawX + 75) * 239 / 2845,
     *        y = 431 - (rawY + 75) * 431 / 5250 */
    r->x = (px * 2845 + 238) / 239 - 75;
    r->y = ((TP_H - 1 - py) * 5250 + 430) / 431 - 75;
}

static int64_t tp_touched;              /* us, monotonic; 0: never */

int64_t nano7_touch_idle_ms(void)
{
    int64_t t = qatomic_read_i64(&tp_touched);

    return t ? (g_get_monotonic_time() - t) / 1000 : INT64_MAX;
}

static void tp_queue(Nano7TouchState *s, uint8_t state, int px, int py)
{
    TouchReport *r;

    qatomic_set_i64(&tp_touched, g_get_monotonic_time());
    nano7_lcd_touched();
    px = MAX(0, MIN(px, TP_W - 1));
    py = MAX(0, MIN(py, TP_H - 1));
    if (state == 4 && s->q_n) {         /* coalesce queued moves */
        TouchReport *last = &s->q[(s->q_head + s->q_n - 1) % TP_QUEUE];

        if (last->state == 4) {
            r = last;
            goto fill;
        }
    }
    if (s->q_n == TP_QUEUE) {
        return;
    }
    r = &s->q[(s->q_head + s->q_n++) % TP_QUEUE];
fill:
    tp_fill(r, state, px, py);
    if (s->reports++ < 64) {
        fprintf(stderr, "[nano7-touch] t=%.3f s %s at (%d, %d) raw (%d, %d)\n",
                qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL) / 1e9,
                state == 3 ? "down" : state == 4 ? "move" : "up", px, py,
                r->x, r->y);
    }
    tp_poll(s);
}

static void tp_put16(uint8_t *p, unsigned v)
{
    p[0] = v;
    p[1] = v >> 8;
}

/* all TX bytes are in: build the full-duplex reply */
static void tp_reply(Nano7TouchState *s)
{
    unsigned n = MIN(s->tx_want, TP_MAX_XFER), i, sum = 0;
    uint8_t *r = s->rx;
    uint16_t cmd = n >= 2 ? s->tx[0] << 8 | s->tx[1] : 0;

    memset(r, 0, n);
    s->served = false;
    if (cmd != 0xea01) {                /* loader protocol (see the top) */
        switch (cmd) {
        case 0x1aa1:                    /* status read */
            for (i = 0; i + 1 < n; i += 2) {
                r[i] = s->ld_status >> 8;
                r[i + 1] = s->ld_status;
            }
            break;
        case 0x19c1:                    /* reset */
        case 0x18e1:                    /* firmware chunk */
            s->ld_status = 0x4bc1;
            break;
        case 0x1e33:                    /* register write */
            s->ld_status = 0x4ad1;
            break;
        default:
            break;
        }
        if (s->ld_frames++ < 4 || cmd == 0x1f01) {
            fprintf(stderr, "[nano7-touch] t=%.3f s loader frame %04x, %u "
                    "bytes (status %04x)\n", nano7_now_ns() / 1e9, cmd,
                    s->tx_want, s->ld_status);
        }
    } else if (n >= 3 && s->tx[2] == 0 && n >= 16) {    /* length query */
        r[0] = 0xea;
        tp_put16(r + 1, s->q_n ? TP_PAYLOAD + 2 : 0);
        for (i = 0; i < 14; i++) {
            sum += r[i];
        }
        tp_put16(r + 14, sum);
    } else if (n >= 3 && s->tx[2] == 1 && s->q_n &&
               n == TP_PAYLOAD + 2 + 5) {               /* fetch */
        TouchReport *rep = &s->q[s->q_head];
        uint8_t *p = r + 5;

        r[0] = 0xea;
        r[1] = 0x01;
        tp_put16(r + 2, TP_PAYLOAD + 2);
        r[4] = -(r[0] + r[1] + r[2] + r[3]);
        p[0] = 0x44;
        p[2] = TP_REC_OFF;
        p[0x10] = 1;
        p[0x11] = TP_REC_STRIDE;
        p[TP_REC_OFF + 0] = 1;                          /* contact id */
        p[TP_REC_OFF + 1] = rep->state;
        p[TP_REC_OFF + 2] = 1;                          /* type: finger */
        tp_put16(p + TP_REC_OFF + 4, (uint16_t)rep->x);
        tp_put16(p + TP_REC_OFF + 6, (uint16_t)rep->y);
        for (i = 0; i < TP_PAYLOAD; i++) {
            sum += p[i];
        }
        tp_put16(r + 5 + TP_PAYLOAD, sum);
        s->q_head = (s->q_head + 1) % TP_QUEUE;
        s->q_n--;
        s->served = true;
        s->fetches++;
    }
    s->rx_len = n;
    s->rx_pos = 0;
    if (s->trace) {                     /* NANO7_TOUCH_TRACE=1 */
        fprintf(stderr, "[nano7-touch] t=%.3f s xfer %u: tx",
                nano7_now_ns() / 1e9, n);
        for (i = 0; i < MIN(n, 24u); i++) {
            fprintf(stderr, " %02x", s->tx[i]);
        }
        fprintf(stderr, "%s / rx", n > 24 ? " ..." : "");
        for (i = 0; i < MIN(n, 8u); i++) {
            fprintf(stderr, " %02x", r[i]);
        }
        fprintf(stderr, "\n");
    }
}

static void tp_xfer_done(void *opaque)
{
    Nano7TouchState *s = opaque;

    tp_reply(s);
    s->busy = false;
    s->flags |= ST_DONE | ST_DONE2 | ST_RXDATA;
    tp_update(s);
    tp_poll(s);
}

/* a state from before transfers were over at once can have one under way */
static void tp_catch_up(Nano7TouchState *s)
{
    if (s->busy && timer_pending(s->xfer_timer) &&
        timer_expire_time_ns(s->xfer_timer) <=
        qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL)) {
        timer_del(s->xfer_timer);
        tp_xfer_done(s);
    }
}

static uint64_t tp_read(void *opaque, hwaddr off, unsigned size)
{
    Nano7TouchState *s = opaque;

    switch (off) {
    case 0x08:
        tp_catch_up(s);
        return tp_status(s);
    case 0x20:
        return s->rx_pos < s->rx_len ? s->rx[s->rx_pos++] : 0;
    default:
        return s->regs[off / 4];
    }
}

static void tp_write(void *opaque, hwaddr off, uint64_t value, unsigned size)
{
    Nano7TouchState *s = opaque;
    uint32_t v = value, old = s->regs[off / 4];

    switch (off) {
    case 0x00:
        if (v & 0xc) {                  /* flush FIFOs */
            s->rx_len = s->rx_pos = 0;
        }
        break;
    case 0x04:
        if ((v & 0x100) && !(old & 0x100) && !s->busy) {    /* START */
            /* firmware chunks are ~8 KB: count every byte, keep the
             * first TP_MAX_XFER (all a reply needs) */
            s->tx_want = MIN(MAX(s->regs[0x4c / 4], s->regs[0x34 / 4]),
                             0x10000);
            s->tx_len = 0;
            s->busy = true;
            s->flags |= ST_TXREQ;
        }
        break;
    case 0x08:
        s->flags &= ~v;
        break;
    case 0x0c:
        if ((v & 2) && !(old & 2) && s->line_low && s->served) {
            s->line_low = false;        /* report delivered: line idle */
            nano7_gpio_set_level(NANO7_GPIO_TOUCH, 1);
            s->served = false;
            tp_poll(s);
        }
        break;
    case 0x10:
        if (s->busy && s->tx_len < s->tx_want) {
            if (s->tx_len < TP_MAX_XFER) {
                s->tx[s->tx_len] = v;
            }
            s->tx_len++;
            if (s->tx_len == s->tx_want) {
                s->flags &= ~ST_TXREQ;
                tp_xfer_done(s);
            }
        }
        break;
    }
    s->regs[off / 4] = v;
    tp_update(s);
}

/*
 * What the driver's transfer function 0x083f4ee8 and its handler do to the
 * port, in one go: flush, mode bits, lengths, all TX bytes, the reply, all
 * RX bytes, status cleared. Without rx the reply stays in the FIFO, as there.
 */
int nano7_touch_xfer(const uint8_t *tx, uint8_t *rx, unsigned n)
{
    Nano7TouchState *s = touch;
    uint32_t ctl;

    if (!s || !nano7_at_once() || s->busy || !n || n > 0x10000 ||
        (rx && n > TP_MAX_XFER)) {
        return -1;
    }
    ctl = s->regs[0x04 / 4];
    if (!(ctl & 0x60)) {
        ctl |= 0x20;                    /* interrupt mode */
    }
    s->regs[0x00 / 4] |= 0xc;
    s->regs[0x04 / 4] = ctl & ~0x00201181u;
    s->regs[0x10 / 4] = tx[n - 1];
    s->regs[0x34 / 4] = rx ? n : 0;
    s->regs[0x4c / 4] = n;
    memcpy(s->tx, tx, MIN(n, TP_MAX_XFER));
    s->tx_want = s->tx_len = n;
    tp_reply(s);
    if (rx) {
        memcpy(rx, s->rx, n);
        s->rx_pos = n;
    }
    s->flags = 0;
    tp_update(s);
    return 0;
}

void nano7_touch_peek(uint32_t v[6])
{
    Nano7TouchState *s = touch;

    v[0] = s->regs[0x00 / 4];
    v[1] = s->regs[0x04 / 4];
    v[2] = s->regs[0x34 / 4];
    v[3] = s->regs[0x4c / 4];
    v[4] = tp_status(s);
    v[5] = crc32(0, s->rx, s->rx_len);
}

/*
 * The OS keeps the touches its interface has not come to yet in a list, one
 * for each finger. If the last one there is a move, the next touch takes its
 * place. When the interface is busy during a flick (0.2 s while it loads
 * something), it hears of "down" and "up" only, and nothing scrolls. "Up" as
 * one more touch is not enough: a list goes along by the whole way at the
 * first move that leaves the spot, and counts from there afterwards
 * (0x82804f0), so with all moves in one it jumps back at "up" and flies off
 * to the wrong side.
 *
 * So here, at the question for a move, "up" and the first two moves away
 * from the spot go on to the branch that adds to the list. r0: the last
 * touch, +4 its kind, +44 how many moves it stands for besides itself; r4:
 * the finger; r5: the kind of the new one; r6: its x and y. An empty list has
 * got a move with -1 at +44 just before, only to be overwritten.
 *
 * The time since the report before goes to +24, which the OS leaves alone. It
 * takes that time from two tables when the interface asks for a touch, right
 * only if no other touch has come meanwhile: nano7_touch_take_hook.
 */
#define TOUCH_BEFORE    0x089a5398u     /* a finger's report before the last */
#define TOUCH_LAST      0x089a5358u     /* and its last one, us */
#define TOUCH_SPOT      16              /* px */
enum { TOUCH_DOWN, TOUCH_UP, TOUCH_MOVE };

bool nano7_touch_file_hook(uint32_t *r)
{
    static struct {
        int32_t x, y;
        int away;
    } finger[8], *f;
    int32_t p[2] = { 0 }, more = -1;
    uint64_t t = 0, before = 0;
    uint8_t kind = 0;
    bool waits, away, add;

    if (r[4] >= ARRAY_SIZE(finger)) {
        return false;
    }
    f = &finger[r[4]];
    cpu_physical_memory_read(r[0] + 4, &kind, sizeof(kind));
    cpu_physical_memory_read(r[0] + 44, &more, sizeof(more));
    cpu_physical_memory_read(r[6], p, sizeof(p));
    cpu_physical_memory_read(TOUCH_LAST + 8 * r[4], &t, sizeof(t));
    cpu_physical_memory_read(TOUCH_BEFORE + 8 * r[4], &before, sizeof(before));
    if (r[5] == TOUCH_DOWN) {
        f->x = p[0];
        f->y = p[1];
        f->away = 0;
    }
    waits = kind == TOUCH_MOVE && more >= 0;
    away = r[5] == TOUCH_MOVE &&
           MAX(abs(p[0] - f->x), abs(p[1] - f->y)) > TOUCH_SPOT;
    add = waits && (r[5] == TOUCH_UP || (away && f->away < 2));
    if (away && (add || !waits)) {
        f->away++;
    }
    t -= before;
    /* a new one is made at sp, then copied */
    cpu_physical_memory_write((add || kind != TOUCH_MOVE ? r[13] : r[0]) + 24,
                              &t, sizeof(t));
    if (!add) {
        return false;
    }
    r[14] = (NANO7_TOUCH_FILE + 6) | 1;
    return true;
}

/* the interface gets a touch: r4 its copy, r5 the finger */
void nano7_touch_take_hook(uint32_t *r)
{
    uint64_t t[2] = { 0 };              /* +16: when; +24: as above */

    cpu_physical_memory_read(r[4] + 16, t, sizeof(t));
    if (r[5] < 8 && t[1] < 10000000) {
        t[0] -= t[1];
        cpu_physical_memory_write(TOUCH_BEFORE + 8 * r[5], t, sizeof(t[0]));
    }
}

static const MemoryRegionOps tp_ops = {
    .read = tp_read,
    .write = tp_write,
    .endianness = DEVICE_NATIVE_ENDIAN,
    .valid = { .min_access_size = 4, .max_access_size = 4 },
    .impl = { .min_access_size = 4, .max_access_size = 4 },
};

/* host mouse (absolute: VNC, GTK, SDL) -> touch reports */
static void tp_input_event(DeviceState *dev, QemuConsole *src,
                           InputEvent *evt)
{
    Nano7TouchState *s = (Nano7TouchState *)dev;

    switch (evt->type) {
    case INPUT_EVENT_KIND_ABS: {
        InputMoveEvent *m = evt->u.abs.data;
        int64_t v = m->value - INPUT_EVENT_ABS_MIN;
        int64_t range = INPUT_EVENT_ABS_MAX - INPUT_EVENT_ABS_MIN + 1;

        if (m->axis == INPUT_AXIS_X) {
            s->abs_u = v;
        } else if (m->axis == INPUT_AXIS_Y) {
            s->abs_v = v;
        }
        /* the console may be rotated / zoomed (nano7_ui.c) */
        nano7_ui_map_touch(s->abs_u, s->abs_v, range, &s->px, &s->py);
        s->moved = true;
        break;
    }
    case INPUT_EVENT_KIND_BTN: {
        InputBtnEvent *b = evt->u.btn.data;

        if (b->button != INPUT_BUTTON_LEFT) {
            break;
        }
        /* not touching: the front end may take it (a button drawn on the
         * device frame; that press's release comes here too) */
        if (!s->down && nano7_ui_pointer_button(b->down)) {
            break;
        }
        if (b->down == s->down) {
            break;
        }
        s->down = b->down;
        tp_queue(s, b->down ? 3 : 5, s->px, s->py);
        s->last_px = s->px;
        s->last_py = s->py;
        s->moved = false;
        break;
    }
    default:
        break;
    }
}

static void tp_input_sync(DeviceState *dev)
{
    Nano7TouchState *s = (Nano7TouchState *)dev;

    if (s->down && s->moved &&
        (s->px != s->last_px || s->py != s->last_py)) {
        tp_queue(s, 4, s->px, s->py);
        s->last_px = s->px;
        s->last_py = s->py;
    }
    s->moved = false;
}

static const QemuInputHandler tp_input_handler = {
    .name  = "nano7 touchscreen",
    .mask  = INPUT_EVENT_MASK_BTN | INPUT_EVENT_MASK_ABS,
    .event = tp_input_event,
    .sync  = tp_input_sync,
};

static int tp_post_load(void *opaque, int version_id)
{
    tp_update(opaque);
    return 0;
}

static bool tp_finger_needed(void *opaque)
{
    return true;
}

/* The guest saw a press with no release yet when the state was saved: the
 * host pointer is not part of the state, so release the finger where the
 * guest last saw it (else the touch sticks, and the host's next release is
 * dropped as a repeat). Delivered through the poll timer once every device
 * is loaded. */
static int tp_finger_post_load(void *opaque, int version_id)
{
    Nano7TouchState *s = opaque;

    if (s->down) {
        fprintf(stderr, "[nano7-touch] state load: finger was down at "
                "(%d, %d), releasing it\n", s->last_px, s->last_py);
        s->down = false;
        s->moved = false;
        if (s->q_n < TP_QUEUE) {
            tp_fill(&s->q[(s->q_head + s->q_n++) % TP_QUEUE], 5,
                    s->last_px, s->last_py);
        }
        timer_mod_ns(s->poll_timer, qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL) +
                     TP_POLL_NS);
    }
    return 0;
}

static const VMStateDescription vmstate_touch_finger = {
    .name = "nano7-touch/finger",
    .version_id = 1,
    .minimum_version_id = 1,
    .needed = tp_finger_needed,
    .post_load = tp_finger_post_load,
    .fields = (const VMStateField[]) {
        VMSTATE_BOOL(down, Nano7TouchState),
        VMSTATE_INT32(last_px, Nano7TouchState),
        VMSTATE_INT32(last_py, Nano7TouchState),
        VMSTATE_END_OF_LIST()
    }
};

static const VMStateDescription vmstate_touch = {
    .name = "nano7-touch",
    .version_id = 1,
    .minimum_version_id = 1,
    .post_load = tp_post_load,
    .fields = (const VMStateField[]) {
        VMSTATE_UINT32_ARRAY(regs, Nano7TouchState, TP_SIZE / 4),
        VMSTATE_UINT32(flags, Nano7TouchState),
        VMSTATE_TIMER_PTR(xfer_timer, Nano7TouchState),
        VMSTATE_TIMER_PTR(poll_timer, Nano7TouchState),
        VMSTATE_UINT8_ARRAY(tx, Nano7TouchState, TP_MAX_XFER),
        VMSTATE_UINT8_ARRAY(rx, Nano7TouchState, TP_MAX_XFER),
        VMSTATE_UINT32(tx_len, Nano7TouchState),
        VMSTATE_UINT32(tx_want, Nano7TouchState),
        VMSTATE_UINT32(rx_len, Nano7TouchState),
        VMSTATE_UINT32(rx_pos, Nano7TouchState),
        VMSTATE_BOOL(busy, Nano7TouchState),
        VMSTATE_BOOL(served, Nano7TouchState),
        VMSTATE_BOOL(line_low, Nano7TouchState),
        VMSTATE_BUFFER_UNSAFE(q, Nano7TouchState, 1,
                              sizeof(TouchReport) * TP_QUEUE),
        VMSTATE_UINT32(q_head, Nano7TouchState),
        VMSTATE_UINT32(q_n, Nano7TouchState),
        VMSTATE_END_OF_LIST()
    },
    .subsections = (const VMStateDescription * const []) {
        &vmstate_touch_finger,
        NULL
    }
};

void nano7_touch_attach(MemoryRegion *parent, hwaddr base, qemu_irq irq)
{
    Nano7TouchState *s = g_new0(Nano7TouchState, 1);
    QemuInputHandlerState *hs;

    touch = s;
    s->trace = getenv("NANO7_TOUCH_TRACE") != NULL;
    s->ld_status = 0x4bc1;
    s->irq = irq;
    s->xfer_timer = timer_new_ns(QEMU_CLOCK_VIRTUAL, tp_xfer_done, s);
    s->poll_timer = timer_new_ns(QEMU_CLOCK_VIRTUAL, tp_poll, s);
    nano7_clock_track(nano7_clock_vcpu(s->xfer_timer), false);
    nano7_clock_track(nano7_clock_vcpu(s->poll_timer), false);
    nano7_gpio_model_pin(NANO7_GPIO_TOUCH, 1);
    vmstate_register_any(NULL, &vmstate_touch, s);
    memory_region_init_io(&s->mr, NULL, &tp_ops, s, "nano7.touch", TP_SIZE);
    memory_region_add_subregion_overlap(parent, base, &s->mr, 0);
    /* the handler only uses dev as an opaque cookie */
    hs = qemu_input_handler_register((DeviceState *)s, &tp_input_handler);
    qemu_input_handler_activate(hs);
}
