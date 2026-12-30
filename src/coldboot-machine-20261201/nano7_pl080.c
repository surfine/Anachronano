/*
 * nano7_pl080.c -- the ARM PL080-style DMA controller at 0x38800000 of the
 * iPod nano 7G (S5L8740), which copies memory. Two users: the VROM moves the
 * verified bootloader body to its link address (0x20000970 ->
 * 0x20009c40/0x20009ecc) and polls; the OS copies a photo's pixels (0x2200105c,
 * called at 0x0819fa4c) in pieces of 0xff00 bytes and sleeps until the
 * interrupt (ISR 0x22001136, IRQ 29) after each.
 *   +0x00 IntStatus  +0x04 IntTCStatus  +0x08 IntTCClear  +0x1c EnbldChns
 *   +0x30 Configuration (bit0 enable)
 *   +0x100 + 0x20 n: SrcAddr, DestAddr, LLI, Control, Configuration
 *   Control bits 15:0 = byte count. The OS sets bits 16 and 17 as well, the
 *   VROM does not; both addresses go up in either case, so what the bits
 *   mean is not known. LLI: the VROM writes 0, the OS 1, and only the OS
 *   gets the interrupt. Configuration bit0 = enable: setting it moves the
 *   block at once and clears it.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include "nano7_pl080.h"
#include "exec/address-spaces.h"
#include "migration/vmstate.h"

#define PL080_NCH 8

typedef struct Nano7Pl080State {
    MemoryRegion mr;
    qemu_irq irq;
    uint32_t regs[0x200 / 4];
    uint32_t tc, enbld;
    uint64_t moved;
} Nano7Pl080State;

static Nano7Pl080State pl080;

static uint32_t pl080_int(Nano7Pl080State *s)
{
    uint32_t v = 0;

    for (unsigned ch = 0; ch < PL080_NCH; ch++) {
        v |= (s->regs[(0x108 + 0x20 * ch) / 4] & 1) << ch;
    }
    return v & s->tc;
}

static void pl080_run(Nano7Pl080State *s, unsigned ch)
{
    uint32_t *c = &s->regs[(0x100 + 0x20 * ch) / 4];
    uint32_t bytes = c[3] & 0xffff;
    g_autofree uint8_t *blk = g_malloc(bytes ? bytes : 1);

    address_space_read(&address_space_memory, c[0] & 0x7fffffff,
                       MEMTXATTRS_UNSPECIFIED, blk, bytes);
    address_space_write(&address_space_memory, c[1] & 0x7fffffff,
                        MEMTXATTRS_UNSPECIFIED, blk, bytes);
    s->moved += bytes;
    c[4] &= ~1u;                     /* channel done: enable clears */
    s->tc |= 1u << ch;
    s->enbld &= ~(1u << ch);
    qemu_set_irq(s->irq, pl080_int(s) != 0);
}

static uint64_t pl080_read(void *opaque, hwaddr off, unsigned size)
{
    Nano7Pl080State *s = opaque;

    switch (off) {
    case 0x00:
        return pl080_int(s);
    case 0x04:
    case 0x14:
        return s->tc;
    case 0x1c:
        return s->enbld;
    default:
        return off < sizeof(s->regs) ? s->regs[off / 4] : 0;
    }
}

static void pl080_write(void *opaque, hwaddr off, uint64_t v, unsigned size)
{
    Nano7Pl080State *s = opaque;

    if (getenv("NANO7_PL080_TRACE")) {
        fprintf(stderr, "[nano7-pl080] W +0x%03x = 0x%08x\n", (unsigned)off,
                (uint32_t)v);
    }
    if (off >= sizeof(s->regs)) {
        return;
    }
    if (off == 0x08) {
        s->tc &= ~v;
        qemu_set_irq(s->irq, pl080_int(s) != 0);
        return;
    }
    s->regs[off / 4] = v;
    if (off >= 0x100 && (off & 0x1f) == 0x10 && (v & 1)) {
        unsigned ch = (off - 0x100) / 0x20;

        if (ch < PL080_NCH) {
            s->enbld |= 1u << ch;
            pl080_run(s, ch);
        }
    }
}

static const MemoryRegionOps pl080_ops = {
    .read = pl080_read,
    .write = pl080_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
    .valid = { .min_access_size = 4, .max_access_size = 4 },
};

/* only while the OS has yet to take a block's interrupt */
static bool pl080_needed(void *opaque)
{
    return pl080_int(opaque) != 0;
}

static const VMStateDescription vmstate_pl080 = {
    .name = "nano7-pl080",
    .version_id = 1,
    .minimum_version_id = 1,
    .needed = pl080_needed,
    .fields = (VMStateField[]) {
        VMSTATE_UINT32_ARRAY(regs, Nano7Pl080State, 0x200 / 4),
        VMSTATE_UINT32(tc, Nano7Pl080State),
        VMSTATE_END_OF_LIST()
    }
};

void nano7_pl080_reset(void)
{
    memset(pl080.regs, 0, sizeof(pl080.regs));
    pl080.tc = 0;
    pl080.enbld = 0;
    pl080.moved = 0;
    if (pl080.irq) {
        qemu_set_irq(pl080.irq, 0);
    }
}

void nano7_pl080_attach(MemoryRegion *parent, hwaddr base, qemu_irq irq)
{
    pl080.irq = irq;
    memory_region_init_io(&pl080.mr, NULL, &pl080_ops, &pl080, "nano7.pl080",
                          0x1000);
    memory_region_add_subregion(parent, base, &pl080.mr);
    vmstate_register_any(NULL, &vmstate_pl080, &pl080);
}
