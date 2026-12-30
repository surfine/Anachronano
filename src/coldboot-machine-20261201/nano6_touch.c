/*
 * nano6_touch.c -- iPod nano 6G (S5L8723) multitouch controller on SPI2
 * (0x3d200000, VIC IRQ 11) + active-low report-ready line GPIO 0x55
 * (port 10 bit 5, group 3, VIC IRQ 3).
 *
 * Supports QEMU mouse / MTT input, direct in-process 2-finger multitouch
 * (nano6_touch_multitouch for iOS), scripted test input (NANO6_AUTO_TOUCH),
 * nano7_clock time scaling (pause / fast-forward), and VMState save/load.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include <math.h>
#include "nano6_touch.h"
#include "nano7_gpio.h"
#include "nano7_clock.h"
#include "qemu/timer.h"
#include "ui/input.h"
#include "migration/vmstate.h"

#define N6_TP_SIZE       0x1000
#define N6_TP_MAX_XFER   0x200
#define N6_TP_QUEUE      64
#define N6_TP_REC_OFF    0x12
#define N6_TP_GRID_BYTES (6 * 6 * 2)
#define N6_TP_PAYLOAD    (N6_TP_REC_OFF + N6_TP_GRID_BYTES)
#define N6_TP_SAMPLE_NS  (16LL * 1000000LL)
#define N6_TP_W          240
#define N6_TP_H          240

#define ST_DONE          (1u << 0)
#define ST_TXREQ         (1u << 1)
#define ST_RXDATA        (1u << 5)
#define ST_DONE2         (1u << 22)

typedef struct N6TouchReport {
    uint8_t state;
    uint32_t stamp;
    int px, py, x2, y2;
    bool second;
} N6TouchReport;

typedef struct N6Slot {
    int x, y;
    int64_t id;
    bool active;
} N6Slot;

typedef struct N6AutoStep {
    int64_t at_ns;
    uint8_t state;
    int px, py;
} N6AutoStep;

typedef struct Nano6TouchState {
    MemoryRegion mr;
    uint32_t regs[N6_TP_SIZE / 4];
    uint32_t flags;
    bool trace;
    bool gpio_ready;
    uint16_t ld_status;
    qemu_irq irq;
    uint8_t tx[N6_TP_MAX_XFER], rx[N6_TP_MAX_XFER];
    uint32_t tx_len, tx_want, rx_len, rx_pos;
    bool busy, served, line_low;
    N6TouchReport q[N6_TP_QUEUE];
    unsigned q_head, q_n;
    int px, py, touch_x, touch_y;
    N6Slot slots[2];
    bool mt_dirty, second;
    bool down, contact;
    unsigned samples, tail;
    QEMUTimer *scan_timer;
    uint64_t reports, fetches;
    /* Scripted test sequence (NANO6_AUTO_TOUCH) */
    N6AutoStep *auto_steps;
    unsigned auto_count, auto_idx;
    QEMUTimer *auto_timer;
} Nano6TouchState;

static Nano6TouchState *touch_singleton;

static void n6tp_put_le16(uint8_t *p, unsigned v)
{
    p[0] = v & 0xff;
    p[1] = (v >> 8) & 0xff;
}

static void n6tp_put_be16(uint8_t *p, unsigned v)
{
    p[0] = (v >> 8) & 0xff;
    p[1] = v & 0xff;
}

static void n6tp_put_be32(uint8_t *p, uint32_t v)
{
    p[0] = (v >> 24) & 0xff;
    p[1] = (v >> 16) & 0xff;
    p[2] = (v >> 8) & 0xff;
    p[3] = v & 0xff;
}

static void n6tp_update_irq(Nano6TouchState *s)
{
    qemu_set_irq(s->irq, (s->flags & (ST_DONE | ST_TXREQ | ST_RXDATA |
                                      ST_DONE2)) != 0);
}

static uint32_t n6tp_status(Nano6TouchState *s)
{
    unsigned rx_level = MIN(s->rx_len - s->rx_pos, 31u);

    return s->flags | (rx_level << 11);
}

static void n6tp_poll(Nano6TouchState *s)
{
    if (s->gpio_ready && s->q_n && !s->line_low && !s->busy) {
        s->line_low = true;
        nano7_gpio_set_level(NANO6_GPIO_TOUCH, 0);
    }
}

static void n6tp_scan(void *opaque)
{
    Nano6TouchState *s = opaque;
    int64_t now_ns = nano7_now_ns();
    bool active = s->contact || s->samples < 5;

    if (s->q_n < N6_TP_QUEUE) {
        N6TouchReport *r = &s->q[(s->q_head + s->q_n++) % N6_TP_QUEUE];
        r->stamp = (uint32_t)(now_ns / 1000000LL);
        r->second = s->second;
        r->x2 = s->slots[1].x;
        r->y2 = s->slots[1].y;
        r->px = s->touch_x;
        r->py = s->touch_y;
        r->state = active ? (s->samples ? 4 : 3) : 5;
        if (active) {
            s->samples++;
            s->tail = 4;
        } else {
            s->second = false;
            s->tail--;
        }
        n6tp_poll(s);
    }
    if (active || s->tail) {
        nano7_timer_mod(s->scan_timer, now_ns + N6_TP_SAMPLE_NS);
    }
}

static void n6tp_contact(Nano6TouchState *s, bool down, int x, int y)
{
    s->touch_x = CLAMP(x, 0, N6_TP_W - 1);
    s->touch_y = CLAMP(y, 0, N6_TP_H - 1);
    if (down == s->contact) {
        return;
    }
    s->contact = down;
    if (s->trace || s->reports++ < 32) {
        fprintf(stderr, "[nano6-touch] t=%.3fs %s at (%d,%d)\n",
                nano7_now_ns() / 1e9,
                down ? "down" : "up", s->touch_x, s->touch_y);
    }
    if (down) {
        s->samples = 0;
        n6tp_scan(s);
    }
}

void nano6_touch_multitouch(int count, int x0, int y0, int x1, int y1,
                            int phase)
{
    Nano6TouchState *s = touch_singleton;

    if (!s) {
        return;
    }
    if (phase <= 0 || count <= 0) {
        s->slots[0].active = false;
        s->slots[1].active = false;
        /* Keep s->second intact until n6tp_scan emits lift-off so short
         * 2-finger releases finish their debounce window cleanly. */
        n6tp_contact(s, false, s->touch_x, s->touch_y);
        return;
    }
    s->slots[0].active = true;
    s->slots[0].x = CLAMP(x0, 0, N6_TP_W - 1);
    s->slots[0].y = CLAMP(y0, 0, N6_TP_H - 1);
    if (count >= 2) {
        s->slots[1].active = true;
        s->slots[1].x = CLAMP(x1, 0, N6_TP_W - 1);
        s->slots[1].y = CLAMP(y1, 0, N6_TP_H - 1);
        s->second = true;
    } else {
        s->slots[1].active = false;
        s->second = false;
    }
    n6tp_contact(s, true, s->slots[0].x, s->slots[0].y);
}

static void n6tp_grid(uint8_t *grid, const N6TouchReport *rep)
{
    static const uint8_t split[2][2][2] = {
        { {13, 12}, {15, 14} }, { {19, 18}, {17, 16} }
    };
    int signal[20] = { 0 };

    if (rep->state == 5) {
        return;
    }
    for (int k = 0; k <= (int)rep->second; k++) {
        double pos[2] = {
            2.5 + (119.5 - (k ? rep->y2 : rep->py)) / 48.0,
            2.5 + (119.5 - (k ? rep->x2 : rep->px)) / 48.0,
        };
        for (int axis = 0; axis < 2; axis++) {
            double w = CLAMP(pos[1 - axis] - 2.0, 0.0, 1.0);
            for (int j = 0; j < 6; j++) {
                double d = j - pos[axis];
                int v = round(350.0 * exp(-1.2 * d * d));
                signal[axis ? 11 - j : j] += v;
                if (j == 1 || j == 4) {
                    const uint8_t *pair = split[axis][j / 3];
                    signal[pair[0]] += round(v * (1 - w) / 2);
                    signal[pair[1]] += round(v * w / 2);
                }
            }
        }
    }
    for (int i = 0; i < ARRAY_SIZE(signal); i++) {
        n6tp_put_be16(grid + 2 * i, signal[i] + 6);
    }
}

static void n6tp_reply(Nano6TouchState *s)
{
    unsigned n = MIN(s->tx_want, (unsigned)N6_TP_MAX_XFER), i, sum = 0;
    uint8_t *r = s->rx;

    memset(r, 0, n);
    s->served = false;
    if (n >= 3 && s->tx[0] == 0xeb && s->tx[2] == 0x00 && n >= 16) {
        unsigned L = s->q_n ? (N6_TP_PAYLOAD + 2) : 0;

        r[0] = 0xea;
        n6tp_put_le16(r + 1, L);
        for (i = 0; i < 14; i++) {
            sum += r[i];
        }
        n6tp_put_le16(r + 14, sum);
    } else if (n >= 3 && s->tx[0] == 0xeb && s->tx[2] == 0x01 && s->q_n &&
               n == N6_TP_PAYLOAD + 2 + 5) {
        N6TouchReport *rep = &s->q[s->q_head];
        uint8_t *p = r + 5;

        r[0] = 0xea;
        r[1] = s->tx[1];
        n6tp_put_le16(r + 2, N6_TP_PAYLOAD + 2);
        r[4] = (uint8_t)(-(r[0] + r[1] + r[2] + r[3]));
        p[0] = 0x43;
        p[1] = s->fetches;
        p[2] = N6_TP_REC_OFF;
        n6tp_put_be32(p + 4, rep->stamp);
        n6tp_put_be16(p + 14, N6_TP_GRID_BYTES);
        n6tp_grid(p + N6_TP_REC_OFF, rep);
        for (i = 0; i < N6_TP_PAYLOAD; i++) {
            sum += p[i];
        }
        n6tp_put_be16(r + 5 + N6_TP_PAYLOAD, sum);
        s->q_head = (s->q_head + 1) % N6_TP_QUEUE;
        s->q_n--;
        s->served = true;
        s->fetches++;
    } else if (n >= 2) {
        uint16_t cmd = ((uint16_t)s->tx[0] << 8) | s->tx[1];

        switch (cmd) {
        case 0x1aa1:
            for (i = 0; i + 1 < n; i += 2) {
                r[i] = s->ld_status >> 8;
                r[i + 1] = s->ld_status & 0xff;
            }
            break;
        case 0x19c1:
        case 0x18e1:
            s->ld_status = 0x4bc1;
            break;
        case 0x1e33:
            s->ld_status = 0x4ad1;
            break;
        default:
            break;
        }
    }
    s->rx_len = n;
    s->rx_pos = 0;
    if (s->trace) {
        fprintf(stderr, "[nano6-touch] t=%.3fs xfer %u: tx",
                nano7_now_ns() / 1e9, n);
        for (i = 0; i < MIN(n, 16u); i++) {
            fprintf(stderr, " %02x", s->tx[i]);
        }
        fprintf(stderr, " / rx");
        for (i = 0; i < MIN(n, 16u); i++) {
            fprintf(stderr, " %02x", r[i]);
        }
        fprintf(stderr, "\n");
    }
}

static void n6tp_xfer_done(Nano6TouchState *s)
{
    n6tp_reply(s);
    s->busy = false;
    s->flags |= ST_DONE | ST_DONE2 | ST_RXDATA;
    n6tp_update_irq(s);
    n6tp_poll(s);
}

static uint64_t n6tp_read(void *opaque, hwaddr off, unsigned size)
{
    Nano6TouchState *s = opaque;

    switch (off) {
    case 0x08:
        return n6tp_status(s);
    case 0x20:
        return s->rx_pos < s->rx_len ? s->rx[s->rx_pos++] : 0;
    default:
        return s->regs[off / 4];
    }
}

bool nano6_touch_fast(uint32_t off, bool wr, uint32_t *v)
{
    Nano6TouchState *s = touch_singleton;

    if (!s || s->trace) {
        return false;
    }
    if (!wr) {
        if (off == 0x08) {
            *v = n6tp_status(s);
            return true;
        }
        if (off == 0x20) {
            *v = s->rx_pos < s->rx_len ? s->rx[s->rx_pos++] : 0;
            return true;
        }
        return false;
    }
    if (off == 0x10 && s->busy && s->tx_len + 1 < s->tx_want) {
        if (s->tx_len < N6_TP_MAX_XFER) {
            s->tx[s->tx_len] = (uint8_t)*v;
        }
        s->tx_len++;
        s->regs[0x10 / 4] = *v;
        return true;
    }
    return false;
}

static void n6tp_write(void *opaque, hwaddr off, uint64_t value, unsigned size)
{
    Nano6TouchState *s = opaque;
    uint32_t v = (uint32_t)value;
    uint32_t old = s->regs[off / 4];

    switch (off) {
    case 0x00:
        if (v & 0xc) {
            s->rx_len = s->rx_pos = 0;
        }
        break;
    case 0x04:
        if ((v & 0x100) && !(old & 0x100)) {
            s->tx_want = MIN(MAX(s->regs[0x4c / 4], s->regs[0x34 / 4]),
                             0x10000u);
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
            s->line_low = false;
            if (s->gpio_ready) {
                nano7_gpio_set_level(NANO6_GPIO_TOUCH, 1);
            }
            s->served = false;
            n6tp_poll(s);
        }
        break;
    case 0x10:
        if (s->busy && s->tx_len < s->tx_want) {
            if (s->tx_len < N6_TP_MAX_XFER) {
                s->tx[s->tx_len] = (uint8_t)v;
            }
            s->tx_len++;
            if (s->tx_len == s->tx_want) {
                s->flags &= ~ST_TXREQ;
                n6tp_xfer_done(s);
            }
        }
        break;
    }
    s->regs[off / 4] = v;
    n6tp_update_irq(s);
}

static const MemoryRegionOps n6tp_ops = {
    .read = n6tp_read,
    .write = n6tp_write,
    .endianness = DEVICE_NATIVE_ENDIAN,
    .valid = { .min_access_size = 4, .max_access_size = 4 },
    .impl = { .min_access_size = 4, .max_access_size = 4 },
};

static void n6tp_input_event(DeviceState *dev, QemuConsole *src,
                             InputEvent *evt)
{
    Nano6TouchState *s = (Nano6TouchState *)dev;

    switch (evt->type) {
    case INPUT_EVENT_KIND_MTT: {
        InputMultiTouchEvent *m = evt->u.mtt.data;
        N6Slot *slot;
        if (m->slot < 0 || m->slot >= 2) {
            break;
        }
        slot = &s->slots[m->slot];
        if (m->type == INPUT_MULTI_TOUCH_TYPE_BEGIN) {
            *slot = (N6Slot){ .active = true, .id = m->tracking_id };
        } else if (!slot->active || slot->id != m->tracking_id) {
            break;
        } else if (m->type == INPUT_MULTI_TOUCH_TYPE_END ||
                   m->type == INPUT_MULTI_TOUCH_TYPE_CANCEL) {
            slot->active = false;
        } else if (m->type == INPUT_MULTI_TOUCH_TYPE_DATA) {
            int value = CLAMP(m->value, INPUT_EVENT_ABS_MIN, INPUT_EVENT_ABS_MAX);
            int px = (value - INPUT_EVENT_ABS_MIN) * N6_TP_W /
                     (INPUT_EVENT_ABS_MAX - INPUT_EVENT_ABS_MIN + 1);
            if (m->axis == INPUT_AXIS_X) {
                slot->x = px;
            } else if (m->axis == INPUT_AXIS_Y) {
                slot->y = px;
            }
        }
        s->mt_dirty = true;
        break;
    }
    case INPUT_EVENT_KIND_ABS: {
        InputMoveEvent *m = evt->u.abs.data;
        int64_t v = m->value - INPUT_EVENT_ABS_MIN;
        int64_t range = INPUT_EVENT_ABS_MAX - INPUT_EVENT_ABS_MIN + 1;

        if (m->axis == INPUT_AXIS_X) {
            s->px = (int)MAX(0, MIN(N6_TP_W - 1, (v * N6_TP_W) / range));
        } else if (m->axis == INPUT_AXIS_Y) {
            s->py = (int)MAX(0, MIN(N6_TP_H - 1, (v * N6_TP_H) / range));
        }
        break;
    }
    case INPUT_EVENT_KIND_BTN: {
        InputBtnEvent *b = evt->u.btn.data;

        if (b->button != INPUT_BUTTON_LEFT || b->down == s->down) {
            break;
        }
        s->down = b->down;
        break;
    }
    default:
        break;
    }
}

static void n6tp_input_sync(DeviceState *dev)
{
    Nano6TouchState *s = (Nano6TouchState *)dev;

    if (s->mt_dirty) {
        N6Slot *a = &s->slots[0], *b = &s->slots[1];
        N6Slot *first = a->active ? a : b;

        s->mt_dirty = false;
        if (first->active) {
            s->second = a->active && b->active;
        }
        n6tp_contact(s, first->active, first->active ? first->x : s->touch_x,
                     first->active ? first->y : s->touch_y);
    } else if (!s->slots[0].active && !s->slots[1].active &&
               (s->down || s->contact)) {
        s->second = false;
        n6tp_contact(s, s->down, s->px, s->py);
    }
}

static const QemuInputHandler n6tp_input_handler = {
    .name  = "nano6 touchscreen",
    .mask  = INPUT_EVENT_MASK_BTN | INPUT_EVENT_MASK_ABS | INPUT_EVENT_MASK_MTT,
    .event = n6tp_input_event,
    .sync  = n6tp_input_sync,
};

static int n6tp_step_cmp(const void *a, const void *b)
{
    const N6AutoStep *sa = a, *sb = b;

    if (sa->at_ns < sb->at_ns) {
        return -1;
    }
    if (sa->at_ns > sb->at_ns) {
        return 1;
    }
    return 0;
}

static void n6tp_auto_add(Nano6TouchState *s, unsigned *cap,
                          int64_t at_ms, uint8_t state, int px, int py)
{
    if (s->auto_count == *cap) {
        *cap = *cap ? (*cap * 2) : 32;
        s->auto_steps = g_renew(N6AutoStep, s->auto_steps, *cap);
    }
    s->auto_steps[s->auto_count].at_ns = at_ms * 1000000LL;
    s->auto_steps[s->auto_count].state = state;
    s->auto_steps[s->auto_count].px = px;
    s->auto_steps[s->auto_count].py = py;
    s->auto_count++;
}

static void n6tp_auto_tick(void *opaque)
{
    Nano6TouchState *s = opaque;
    int64_t now = nano7_now_ns();

    while (s->auto_idx < s->auto_count &&
           s->auto_steps[s->auto_idx].at_ns <= now) {
        N6AutoStep *st = &s->auto_steps[s->auto_idx++];
        n6tp_contact(s, st->state != 5, st->px, st->py);
    }
    if (s->auto_idx < s->auto_count) {
        nano7_timer_mod(s->auto_timer, s->auto_steps[s->auto_idx].at_ns);
    }
}

static void n6tp_parse_auto(Nano6TouchState *s, const char *spec)
{
    gchar **parts = g_strsplit(spec, ";", -1);
    unsigned cap = 0;
    int i;

    for (i = 0; parts[i]; i++) {
        const char *p = parts[i];
        int ms, x0, y0, x1, y1, dur;

        while (*p == ' ' || *p == '\t') {
            p++;
        }
        if (!*p) {
            continue;
        }
        if (sscanf(p, "swipe:%d,%d,%d,%d,%d,%d",
                   &ms, &x0, &y0, &x1, &y1, &dur) == 6) {
            int steps = MAX(4, MIN(24, dur / 25));
            int k;

            n6tp_auto_add(s, &cap, ms, 3, x0, y0);
            for (k = 1; k <= steps; k++) {
                int x = x0 + (x1 - x0) * k / steps;
                int y = y0 + (y1 - y0) * k / steps;
                n6tp_auto_add(s, &cap, ms + (int64_t)dur * k / steps, 4, x, y);
            }
            n6tp_auto_add(s, &cap, ms + dur + 30, 5, x1, y1);
        } else if (sscanf(p, "tap:%d,%d,%d", &ms, &x0, &y0) == 3 ||
                   sscanf(p, "%d,%d,%d", &ms, &x0, &y0) == 3) {
            n6tp_auto_add(s, &cap, ms, 3, x0, y0);
            n6tp_auto_add(s, &cap, (int64_t)ms + 112, 5, x0, y0);
        }
    }
    g_strfreev(parts);
    if (s->auto_count) {
        qsort(s->auto_steps, s->auto_count, sizeof(N6AutoStep), n6tp_step_cmp);
        s->auto_timer = timer_new_ns(QEMU_CLOCK_VIRTUAL, n6tp_auto_tick, s);
        nano7_clock_track(s->auto_timer, true);
        nano7_timer_mod(s->auto_timer, s->auto_steps[0].at_ns);
        fprintf(stderr, "[nano6-touch] armed %u scripted touch steps\n",
                s->auto_count);
    }
}

static int n6tp_post_load(void *opaque, int version_id)
{
    Nano6TouchState *s = opaque;

    s->down = false;
    s->contact = false;
    s->mt_dirty = false;
    s->second = false;
    s->slots[0].active = false;
    s->slots[1].active = false;
    s->q_head = s->q_n = 0;
    s->samples = s->tail = 0;
    timer_del(s->scan_timer);
    if (s->gpio_ready) {
        nano7_gpio_set_level(NANO6_GPIO_TOUCH, s->line_low ? 0 : 1);
    }
    n6tp_update_irq(s);
    return 0;
}

static const VMStateDescription vmstate_nano6_touch = {
    .name = "nano6-touch",
    .version_id = 1,
    .minimum_version_id = 1,
    .post_load = n6tp_post_load,
    .fields = (const VMStateField[]) {
        VMSTATE_UINT32_ARRAY(regs, Nano6TouchState, N6_TP_SIZE / 4),
        VMSTATE_UINT32(flags, Nano6TouchState),
        VMSTATE_UINT16(ld_status, Nano6TouchState),
        VMSTATE_UINT8_ARRAY(tx, Nano6TouchState, N6_TP_MAX_XFER),
        VMSTATE_UINT8_ARRAY(rx, Nano6TouchState, N6_TP_MAX_XFER),
        VMSTATE_UINT32(tx_len, Nano6TouchState),
        VMSTATE_UINT32(tx_want, Nano6TouchState),
        VMSTATE_UINT32(rx_len, Nano6TouchState),
        VMSTATE_UINT32(rx_pos, Nano6TouchState),
        VMSTATE_BOOL(busy, Nano6TouchState),
        VMSTATE_BOOL(served, Nano6TouchState),
        VMSTATE_BOOL(line_low, Nano6TouchState),
        VMSTATE_UINT64(fetches, Nano6TouchState),
        VMSTATE_END_OF_LIST()
    }
};

void nano6_touch_attach(MemoryRegion *parent, hwaddr base, qemu_irq irq)
{
    Nano6TouchState *s = g_new0(Nano6TouchState, 1);
    QemuInputHandlerState *hs;
    const char *auto_spec = getenv("NANO6_AUTO_TOUCH");
    const char *gpio_env = getenv("NANO6_GPIO");

    s->trace = getenv("NANO6_TOUCH_TRACE") != NULL;
    s->gpio_ready = !(gpio_env && gpio_env[0] == '0' && gpio_env[1] == '\0');
    s->ld_status = 0x4bc1;
    s->irq = irq;
    s->scan_timer = timer_new_ns(QEMU_CLOCK_VIRTUAL, n6tp_scan, s);
    nano7_clock_track(s->scan_timer, true);
    touch_singleton = s;
    vmstate_register_any(NULL, &vmstate_nano6_touch, s);
    memory_region_init_io(&s->mr, NULL, &n6tp_ops, s, "nano6.touch",
                          N6_TP_SIZE);
    memory_region_add_subregion_overlap(parent, base, &s->mr, 0);
    hs = qemu_input_handler_register((DeviceState *)s, &n6tp_input_handler);
    qemu_input_handler_activate(hs);
    if (auto_spec && *auto_spec) {
        n6tp_parse_auto(s, auto_spec);
    }
}
