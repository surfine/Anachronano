/*
 * nano7_gpio.c -- GPIO interrupt groups and modeled GPIO input levels for
 * the iPod nano 7G (S5L8740).
 *
 * Interrupt groups live inside the 0x39700000 block (whose low registers
 * are the power-gate controller, kept by the regfile underneath); RE'd from
 * IRAM 0x22001180/0x220011a4 and ISR 0x083a33be (Session 17):
 *   GPIO n: bank b = n >> 3, pin p = n & 7
 *   group g = b == 0 ? 0 : 1 + ((b - 1) >> 2)
 *   bit     = b == 0 ? p + 2 : p + 8 * ((b - 1) & 3)
 *   +0x80 + 4g polarity (0 low / falling), +0xa0 + 4g pending (W1C),
 *   +0xc0 + 4g mask, +0xe0 + 4g type (0 edge, 1 level)
 *   group -> VIC IRQ: g0 33, g1 32, g2 31, g3 3, g4 2
 * The ISR calls cb[g][bit] for pending & mask, then writes pending back.
 *
 * Type, as the OS sets it: level for the two lines that stay low until they
 * are served, the touch controller's (0x26) and the PMU's (0x56); edge for
 * TE, the volume buttons and the codec. Their callbacks mask the pin, the
 * thread serves the chip and then calls 0x083f6f4e: type, mask on, pending
 * cleared, in this order. So a level pin's pending bit has to follow the
 * line: taken as an edge, a line that fell between those last two writes
 * was forgotten, and touch or the buttons were dead until something made a
 * new edge.
 *
 * Input levels: GPIO n reads at 0x3cf00000 + b * 0x20 + 4, bit p. Only
 * pins driven by a model (nano7_gpio_model_pin) are overlaid, e.g. GPIO
 * 0x56 = PMU event line (0x3cf00144 bit 6), GPIO 14 = panel TE (0x3cf00024
 * bit 6); other bits of those words read back what was written, as the
 * regfile did. A falling edge latches pending (both edges for pins
 * modeled with nano7_gpio_model_pin_both_edges, e.g. the volume buttons,
 * whose ISR flips the polarity to see press and release).
 * NANO7_GPIO_TRACE=1 logs group-register accesses.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include "nano7_gpio.h"
#include "nano7_clock.h"
#include "hw/core/cpu.h"
#include "target/arm/cpu.h"
#include "migration/vmstate.h"

#define GPIO_GROUPS     8
#define GPIO_PINS       256
#define GPIO_BANK_WORDS 8

static const int gpio_group_irq[GPIO_GROUPS] = { 33, 32, 31, 3, 2, -1, -1, -1 };

typedef struct GpioBankWord {   /* overlay of one bank's level word */
    MemoryRegion mr;
    unsigned bank;
    uint32_t written;           /* value last written (unmodeled bits) */
    uint32_t model_mask;        /* bits driven by models */
    uint32_t level;             /* their levels */
    uint32_t both_edges;        /* pins whose rising edge also latches */
    uint32_t pulse;             /* pin that goes high again at pulse_end */
    int64_t pulse_end;
} GpioBankWord;

typedef struct Nano7GpioState {
    MemoryRegion irq_mr;        /* 0x39700080..0x397000ff */
    MemoryRegion *parent;
    uint32_t cfg[GPIO_GROUPS], pend[GPIO_GROUPS], mask[GPIO_GROUPS];
    uint32_t extra[GPIO_GROUPS];
    qemu_irq irq[GPIO_GROUPS];
    GpioBankWord banks[GPIO_BANK_WORDS];
    unsigned nbanks;
    uint8_t edge_logs[GPIO_PINS];
    bool trace;
    unsigned log_lines;
} Nano7GpioState;

static Nano7GpioState *gpio_singleton;

static void gpio_map(unsigned n, unsigned *g, unsigned *bit)
{
    unsigned b = n >> 3, p = n & 7;

    *g = b == 0 ? 0 : 1 + ((b - 1) >> 2);
    *bit = b == 0 ? p + 2 : p + 8 * ((b - 1) & 3);
}

static void gpio_update(Nano7GpioState *s)
{
    unsigned i, g;

    for (i = 0; i < s->nbanks; i++) {       /* level pins: as the line is */
        GpioBankWord *w = &s->banks[i];
        uint32_t pins;
        unsigned sh;

        gpio_map(w->bank << 3, &g, &sh);
        pins = (w->model_mask & 0xff) << sh & s->extra[g];
        s->pend[g] = (s->pend[g] & ~pins) |
                     (~((w->level & 0xff) << sh ^ s->cfg[g]) & pins);
    }
    for (g = 0; g < GPIO_GROUPS; g++) {
        if (s->irq[g]) {
            qemu_set_irq(s->irq[g], (s->pend[g] & s->mask[g]) != 0);
        }
    }
}

/* group-register accesses, logged (capped) to follow the button path */
static void gpio_trace(Nano7GpioState *s, bool wr, hwaddr off, uint32_t v)
{
    if (s->trace && s->log_lines++ < 2000) {
        fprintf(stderr, "[nano7-gpio] pc=0x%08x %s 0x%08x %s 0x%08x\n",
                current_cpu ? ARM_CPU(current_cpu)->env.regs[15] : 0,
                wr ? "W" : "R", (uint32_t)(0x39700080 + off), wr ? "=" : "->",
                v);
    }
}

static uint64_t gpio_irq_read(void *opaque, hwaddr off, unsigned size)
{
    Nano7GpioState *s = opaque;
    unsigned g = (off & 0x1f) / 4;
    uint32_t v;

    switch (off & ~0x1f) {
    case 0x00: v = s->cfg[g]; break;
    case 0x20: v = s->pend[g]; break;
    case 0x40: v = s->mask[g]; break;
    default:   v = s->extra[g]; break;
    }
    gpio_trace(s, false, off, v);
    return v;
}

static void gpio_irq_write(void *opaque, hwaddr off, uint64_t v,
                           unsigned size)
{
    Nano7GpioState *s = opaque;
    unsigned g = (off & 0x1f) / 4;

    gpio_trace(s, true, off, v);
    switch (off & ~0x1f) {
    case 0x00: s->cfg[g] = v; break;
    case 0x20: s->pend[g] &= ~(uint32_t)v; break;
    case 0x40: s->mask[g] = v; break;
    default:   s->extra[g] = v; break;
    }
    gpio_update(s);
}

/* native-run's stubs: where a register of the interrupt groups is kept that
 * an access only loads from. NULL: the access does more. */
uint32_t *nano7_gpio_field(uint32_t off, bool wr);
uint32_t *nano7_gpio_field(uint32_t off, bool wr)
{
    Nano7GpioState *s = gpio_singleton;
    unsigned g = (off & 0x1f) / 4;

    if (!s || s->trace || wr || off >= 0x80) {
        return NULL;
    }
    return off < 0x20 ? &s->cfg[g] : off < 0x40 ? &s->pend[g] :
           off < 0x60 ? &s->mask[g] : &s->extra[g];
}

static const MemoryRegionOps gpio_irq_ops = {
    .read = gpio_irq_read,
    .write = gpio_irq_write,
    .endianness = DEVICE_NATIVE_ENDIAN,
    .valid = { .min_access_size = 4, .max_access_size = 4 },
    .impl = { .min_access_size = 4, .max_access_size = 4 },
};

static void gpio_pulse_check(GpioBankWord *w)
{
    if (w->pulse && nano7_now_ns() >= w->pulse_end) {
        w->level |= w->pulse;
        w->pulse = 0;
    }
}

static uint64_t gpio_lvl_read(void *opaque, hwaddr off, unsigned size)
{
    GpioBankWord *w = opaque;

    gpio_pulse_check(w);
    return (w->written & ~w->model_mask) | (w->level & w->model_mask);
}

static void gpio_lvl_write(void *opaque, hwaddr off, uint64_t v,
                           unsigned size)
{
    GpioBankWord *w = opaque;

    w->written = v;
}

static const MemoryRegionOps gpio_lvl_ops = {
    .read = gpio_lvl_read,
    .write = gpio_lvl_write,
    .endianness = DEVICE_NATIVE_ENDIAN,
    .valid = { .min_access_size = 4, .max_access_size = 4 },
    .impl = { .min_access_size = 4, .max_access_size = 4 },
};

static GpioBankWord *gpio_bank(Nano7GpioState *s, unsigned bank)
{
    unsigned i;

    for (i = 0; i < s->nbanks; i++) {
        if (s->banks[i].bank == bank) {
            return &s->banks[i];
        }
    }
    return NULL;
}

bool nano7_gpio_lvl_fast(unsigned bank, uint32_t *v)
{
    Nano7GpioState *s = gpio_singleton;
    GpioBankWord *w = s ? gpio_bank(s, bank) : NULL;

    if (!w || qatomic_read(&w->pulse)) {
        return false;
    }
    *v = (w->written & ~w->model_mask) | (w->level & w->model_mask);
    return true;
}

bool nano7_gpio_bank_modeled(unsigned bank)
{
    Nano7GpioState *s = gpio_singleton;

    return s && gpio_bank(s, bank) != NULL;
}

void nano7_gpio_model_pin_both_edges(unsigned n, int level)
{
    Nano7GpioState *s = gpio_singleton;
    GpioBankWord *w;

    nano7_gpio_model_pin(n, level);
    w = s && n < GPIO_PINS ? gpio_bank(s, n >> 3) : NULL;
    if (w) {
        w->both_edges |= 1u << (n & 7);
    }
}

void nano7_gpio_model_pin(unsigned n, int level)
{
    Nano7GpioState *s = gpio_singleton;
    GpioBankWord *w;

    if (!s || n >= GPIO_PINS) {
        return;
    }
    w = gpio_bank(s, n >> 3);
    if (!w) {
        g_autofree char *name = g_strdup_printf("nano7.gpio-lvl%u", n >> 3);

        assert(s->nbanks < GPIO_BANK_WORDS);
        w = &s->banks[s->nbanks++];
        w->bank = n >> 3;
        memory_region_init_io(&w->mr, NULL, &gpio_lvl_ops, w, name, 4);
        memory_region_add_subregion_overlap(s->parent,
                                            0x3cf00000 + w->bank * 0x20 + 4,
                                            &w->mr, 1);
    }
    w->model_mask |= 1u << (n & 7);
    w->level = (w->level & ~(1u << (n & 7))) | (level ? 1u << (n & 7) : 0);
}

bool nano7_gpio_irq_armed(unsigned n)
{
    Nano7GpioState *s = gpio_singleton;
    unsigned g, bit;

    if (!s) {
        return false;
    }
    gpio_map(n, &g, &bit);
    return g < GPIO_GROUPS && (s->mask[g] >> bit & 1);
}

void nano7_gpio_set_level(unsigned n, int level)
{
    Nano7GpioState *s = gpio_singleton;
    GpioBankWord *w = s && n < GPIO_PINS ? gpio_bank(s, n >> 3) : NULL;
    uint32_t bit = 1u << (n & 7), was;
    unsigned g, gbit;

    if (!w || !(w->model_mask & bit)) {
        return;
    }
    was = w->level & bit;
    w->level = level ? w->level | bit : w->level & ~bit;
    gpio_map(n, &g, &gbit);
    if ((was && !level) || ((w->both_edges & bit) && !was && level)) {
        s->pend[g] |= 1u << gbit;
        if (s->edge_logs[n] < 8) {
            s->edge_logs[n]++;
            fprintf(stderr, "[nano7-gpio] GPIO 0x%x %s edge -> group %u "
                    "bit %u pending (mask 0x%08x, IRQ %d)%s\n", n,
                    level ? "rising" : "falling", g, gbit,
                    s->mask[g], gpio_group_irq[g],
                    s->edge_logs[n] == 8 ? " (further edges not logged)" : "");
        }
        gpio_update(s);
    } else if (s->extra[g] >> gbit & 1) {
        gpio_update(s);
    }
}

void nano7_gpio_low_until(unsigned n, int64_t t)
{
    Nano7GpioState *s = gpio_singleton;
    GpioBankWord *w = s && n < GPIO_PINS ? gpio_bank(s, n >> 3) : NULL;

    if (w) {
        if (w->pulse) {                 /* the last pulse is over */
            w->level |= w->pulse;
            w->pulse = 0;
        }
        nano7_gpio_set_level(n, 0);
        w->pulse = 1u << (n & 7);
        w->pulse_end = t;
    }
}

static int gpio_bank_pre_save(void *opaque)
{
    GpioBankWord *w = opaque;

    w->level |= w->pulse;       /* the pulse's end is not in the state */
    w->pulse = 0;
    return 0;
}

static const VMStateDescription vmstate_gpio_bank = {
    .name = "nano7-gpio-bank",
    .version_id = 1,
    .minimum_version_id = 1,
    .pre_save = gpio_bank_pre_save,
    .fields = (const VMStateField[]) {
        VMSTATE_UINT32(written, GpioBankWord),
        VMSTATE_UINT32(level, GpioBankWord),
        VMSTATE_END_OF_LIST()
    }
};

static int gpio_post_load(void *opaque, int version_id)
{
    gpio_update(opaque);
    return 0;
}

static const VMStateDescription vmstate_gpio = {
    .name = "nano7-gpio",
    .version_id = 1,
    .minimum_version_id = 1,
    .post_load = gpio_post_load,
    .fields = (const VMStateField[]) {
        VMSTATE_UINT32_ARRAY(cfg, Nano7GpioState, GPIO_GROUPS),
        VMSTATE_UINT32_ARRAY(pend, Nano7GpioState, GPIO_GROUPS),
        VMSTATE_UINT32_ARRAY(mask, Nano7GpioState, GPIO_GROUPS),
        VMSTATE_UINT32_ARRAY(extra, Nano7GpioState, GPIO_GROUPS),
        /* bank overlays are created at init in a fixed order */
        VMSTATE_STRUCT_ARRAY(banks, Nano7GpioState, GPIO_BANK_WORDS, 1,
                             vmstate_gpio_bank, GpioBankWord),
        VMSTATE_END_OF_LIST()
    }
};

void nano7_gpio_attach(MemoryRegion *parent, qemu_irq *vic_in)
{
    Nano7GpioState *s = g_new0(Nano7GpioState, 1);
    int g;

    for (g = 0; g < GPIO_GROUPS; g++) {
        if (gpio_group_irq[g] >= 0) {
            s->irq[g] = vic_in[gpio_group_irq[g]];
        }
    }
    s->parent = parent;
    s->trace = getenv("NANO7_GPIO_TRACE") != NULL;
    gpio_singleton = s;
    vmstate_register_any(NULL, &vmstate_gpio, s);
    memory_region_init_io(&s->irq_mr, NULL, &gpio_irq_ops, s,
                          "nano7.gpio-irq", 0x80);
    memory_region_add_subregion_overlap(parent, 0x39700080, &s->irq_mr, 1);
}
