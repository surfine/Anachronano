/*
 * nano7_dma.c -- the two 8-channel DMA engines of the iPod nano 7G
 * (S5L8740): engine 1 at 0x38200000 (VIC IRQ 16), engine 2 at 0x38700000
 * (IRQ 17).
 *
 * RE (Session 27, snap6; docs/research/audio-path.md): start routine
 * 0x080b1cb4 writes, per channel at base + 0x100 + 0x20 * n:
 *   +0x00 SRC   +0x04 DST   +0x08 NEXT (descriptor | 0x80000000 alias)
 *   +0x0c CFG   bit26 source increment, bit27 destination increment,
 *               bits 23:21 element size exponent (audio 0x84249000 = 16 bit)
 *   +0x14 COUNT elements (& 0x1fffffff), not bytes
 *   +0x10 CTRL  written last: 0x8001 | srcreq << 1 | dstreq << 6 | type
 *               (0x800 mem->periph, 0x1000 periph->mem, 0 mem->mem);
 *               bit0 = run; the stop routine 0x080ba2a4 clears it
 *   engine +0x04 completion status (bit n), +0x08 ack (write 1 clears)
 * In-memory descriptors are {SRC, DST, NEXT, CFG, COUNT}; NEXT is reloaded
 * when a pass ends (0 = stop). Audio: engine 1 channel 2, a one-descriptor
 * ring (NEXT = itself) of 4096-byte passes of s16 stereo to the I2S0 TX FIFO
 * 0x3ca00010; MeCCAOutputTask rewrites the descriptor during a pass and
 * waits for the per-channel event that the ISR 0x220010ee posts.
 *
 * Model: a pass moves its data through the address space (so peripheral
 * FIFOs see the writes) when it completes. Passes to a paced FIFO
 * (nano7_dma_set_fifo_rate: the I2S0 TX FIFO at the sample rate) take
 * bytes / rate of guest time (nano7_clock: pause / fast-forward apply), and
 * so do passes from one (the FM tuner's RX FIFO, same rate);
 * others complete after 20 us + 10 ns per byte. Then: status bit, IRQ
 * while status != 0, reload from NEXT or stop.
 *
 * FM: opening Radio starts engine 1 channel 1, a ring of 4096-byte passes
 * from 0x3d400038 (I2S controller 2, the BCM2076's tuner; I2S0 is set to
 * 32 kHz at the same time). It goes on after Home, as the radio does. No
 * tuner is modelled: the passes bring silence, at the sample rate. Unpaced
 * they ended every 60 us, and the mixer's threads took all of the CPU.
 *
 * Voice Memos: channel 0 of engine 1, a ring of 4096-byte passes from the I2S0
 * RX FIFO 0x3ca00038 to two buffers in turn; the samples come from
 * nano7_i2s.c, and a pass waits for them.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include "exec/memory.h"
#include "qemu/rcu.h"
#include "sysemu/reset.h"
#include "nano7_dma.h"
#include "nano7_i2s.h"
#include "nano7_i2s.h"
#include "nano7_clock.h"
#include "qemu/timer.h"
#include "exec/address-spaces.h"
#include "migration/vmstate.h"

#define DMA_SIZE        0x1000
#define DMA_NCH         8
#define DMA_MAX_FIFOS   4

typedef struct Nano7DmaState Nano7DmaState;

typedef struct DmaChan {
    Nano7DmaState *s;
    int n;
    uint32_t src, dst, next, cfg, ctrl, count;
    bool active;
    QEMUTimer *timer;
    uint64_t passes;
    int64_t due;                /* paced: when the current pass should end */
    unsigned hold;              /* paced: times put off for the guest */
    bool same_src;              /* paced: the guest keeps one source */
} DmaChan;

struct Nano7DmaState {
    MemoryRegion mr;
    int engine;
    uint32_t status;
    uint32_t regs[DMA_SIZE / 4];
    DmaChan ch[DMA_NCH];
    qemu_irq irq;
    unsigned log_lines;
    bool packed_count;
};

static struct {
    uint32_t addr, rate;
} dma_fifos[DMA_MAX_FIFOS];

void nano7_dma_set_fifo_rate(uint32_t fifo_addr, uint32_t bytes_per_sec)
{
    int i, free = -1;

    for (i = 0; i < DMA_MAX_FIFOS; i++) {
        if (dma_fifos[i].addr == fifo_addr) {
            dma_fifos[i].rate = bytes_per_sec;
            return;
        }
        if (!dma_fifos[i].addr && free < 0) {
            free = i;
        }
    }
    if (free >= 0) {
        dma_fifos[free].addr = fifo_addr;
        dma_fifos[free].rate = bytes_per_sec;
    }
}

static uint32_t dma_fifo_rate(uint32_t addr)
{
    int i;

    for (i = 0; i < DMA_MAX_FIFOS; i++) {
        if (dma_fifos[i].addr && dma_fifos[i].addr == addr) {
            return dma_fifos[i].rate;
        }
    }
    return 0;
}

/* the pace of a channel: that of the FIFO it writes to, or reads from */
static uint32_t dma_rate(DmaChan *c)
{
    uint32_t rate = dma_fifo_rate(c->dst & 0x7fffffff);

    return rate ? rate : dma_fifo_rate(c->src & 0x7fffffff);
}

static void dma_update(Nano7DmaState *s)
{
    qemu_set_irq(s->irq, s->status != 0);
}

static unsigned dma_esz(DmaChan *c)
{
    return 1u << ((c->cfg >> 21) & 7);
}

static uint64_t dma_bytes(DmaChan *c)
{
    return (uint64_t)(c->count & 0x1fffffff) * dma_esz(c);
}

/* A paced ring keeps the sample rate over time: a pass counts from when the
 * one before it was due, not from when its timer got to run (on the touch 4
 * ~2 ms later, which made music 8 % slow). Behind, a pass still takes 3/4 of
 * its time, for the guest to fill the next buffer; what is more than
 * DMA_LATE_MAX behind (pause, state load) is not made up for, except when the
 * microphone went on: what it has heard waits, and would be missing at the
 * end of the recording. */
#define DMA_LATE_MAX    (250 * SCALE_MS)

static bool from_mic(DmaChan *c)
{
    return (c->src & 0x7fffffff) == NANO7_MIC_FIFO;
}

/* schedule the end of the current pass; chained: it follows another one */
static void dma_arm(DmaChan *c, bool chained)
{
    uint64_t bytes = dma_bytes(c);
    uint32_t rate = dma_rate(c);

    if (rate) {
        int64_t now = nano7_now_ns(), late = now - c->due;
        int64_t len = muldiv64(bytes, NANOSECONDS_PER_SECOND, rate);

        if (!chained || late < 0 ||
            (late > DMA_LATE_MAX &&
             !(from_mic(c) && nano7_i2s_rx_waits(2 * bytes)))) {
            c->due = now;
        }
        c->due += len;
        nano7_timer_mod(c->timer, MAX(c->due, now + len * 3 / 4));
    } else {
        nano7_timer_mod(c->timer, nano7_now_ns() + 20000 + bytes * 10);
    }
}

/*
 * The OS plays from two buffers in turn with a single descriptor: in the
 * interrupt of a pass it writes the source of the pass after the next one
 * there. A guest that is held up for longer than a pass (the host was busy)
 * has not done so yet, and to go on with the old descriptor plays a buffer
 * twice, or leaves one out later. So a paced pass does not end before the
 * interrupt of the last one is acknowledged and the descriptor has another
 * source; dma_arm makes up for the time. A descriptor that is meant to stay
 * the same costs DMA_HOLD_MAX tries once (same_src).  Tries, not time: when
 * the whole emulator stands still, the guest had no chance to catch up.
 * The recorder does the same with the destination.
 */
#define DMA_HOLD_NS     (1 * SCALE_MS)
#define DMA_HOLD_MAX    200
#define DMA_MIC_NS      (5 * SCALE_MS)

static bool dma_hold(DmaChan *c)
{
    uint32_t next = c->next & 0x7fffffff, buf;
    bool mic = from_mic(c), unacked, same;

    if (mic && nano7_i2s_rx_wait(dma_bytes(c))) {
        nano7_timer_mod(c->timer, nano7_now_ns() + DMA_MIC_NS);
        return true;
    }
    if (!next || (!mic && !dma_fifo_rate(c->dst & 0x7fffffff))) {
        return false;
    }
    address_space_read(&address_space_memory, next + (mic ? 4 : 0),
                       MEMTXATTRS_UNSPECIFIED, &buf, sizeof(buf));
    unacked = c->s->status & (1u << c->n);
    same = le32_to_cpu(buf) == (mic ? c->dst : c->src);
    if (!same) {
        c->same_src = false;
    }
    if (!unacked && (!same || c->same_src)) {
        c->hold = 0;
        return false;
    }
    if (++c->hold > DMA_HOLD_MAX) {
        c->same_src = same;
        c->hold = 0;
        return false;
    }
    nano7_timer_mod(c->timer, nano7_now_ns() + DMA_HOLD_NS);
    return true;
}

/* move the pass's data: element by element through the address space */
static void dma_move(DmaChan *c)
{
    unsigned esz = dma_esz(c), i;
    uint32_t n = c->count & 0x1fffffff;
    uint32_t src = c->src & 0x7fffffff, dst = c->dst & 0x7fffffff;
    uint8_t buf[8];

    if (src == NANO7_FM_FIFO) {
        address_space_set(&address_space_memory, dst, 0, (hwaddr)n * esz,
                          MEMTXATTRS_UNSPECIFIED);
        return;
    }
    if (from_mic(c)) {
        int16_t pcm[2048];

        for (n *= esz; n; n -= i, dst += i) {
            i = MIN(n, sizeof(pcm));
            nano7_i2s_rx(pcm, i);
            address_space_write(&address_space_memory, dst,
                                MEMTXATTRS_UNSPECIFIED, pcm, i);
        }
        return;
    }
    if (esz > sizeof(buf)) {
        return;
    }
    {
        static int slow = -1;

        if (slow < 0) {
            slow = getenv("NANO7_DMA_SLOW") && atoi(getenv("NANO7_DMA_SLOW"));
        }
        if (!slow && n && (c->cfg & (1u << 26)) && !(c->cfg & (1u << 27)) &&
            esz <= 4) {
            hwaddr len = (hwaddr)n * esz, xlat, l = esz;
            const uint8_t *sp;
            MemoryRegion *mr;
            bool done = false;

            sp = address_space_map(&address_space_memory, src, &len, false,
                                   MEMTXATTRS_UNSPECIFIED);
            if (sp && len == (hwaddr)n * esz && (esz == 2 || esz == 4) &&
                nano7_i2s_tx(dst, sp, len)) {
                done = true;
            } else if (sp && len == (hwaddr)n * esz) {
                RCU_READ_LOCK_GUARD();
                mr = address_space_translate(&address_space_memory, dst, &xlat,
                                             &l, true, MEMTXATTRS_UNSPECIFIED);
                if (l >= esz && !memory_access_is_direct(mr, true)) {
                    MemOp op = size_memop(esz);   /* as flatview_write_continue */

                    for (i = 0; i < n; i++) {
                        memory_region_dispatch_write(mr, xlat,
                                                     ldn_he_p(sp + i * esz, esz),
                                                     op, MEMTXATTRS_UNSPECIFIED);
                    }
                    done = true;
                }
            }
            if (sp) {
                address_space_unmap(&address_space_memory, (void *)sp, len,
                                    false, 0);
            }
            if (done) {
                return;
            }
        }
    }
    for (i = 0; i < n; i++) {
        address_space_read(&address_space_memory, src, MEMTXATTRS_UNSPECIFIED,
                           buf, esz);
        address_space_write(&address_space_memory, dst,
                            MEMTXATTRS_UNSPECIFIED, buf, esz);
        if (c->cfg & (1u << 26)) {
            src += esz;
        }
        if (c->cfg & (1u << 27)) {
            dst += esz;
        }
    }
}

/* NANO7_DIAG: every paced pass, its source and a hash of what it moves */
static bool dma_diag(void)
{
    static int d = -1;

    if (d < 0) {
        d = getenv("NANO7_DIAG") != NULL;
    }
    return d;
}

static uint32_t dma_diag_hash(uint32_t addr, uint64_t len)
{
    uint8_t b[256];
    uint32_t h = 2166136261u;

    while (len) {
        uint32_t n = len > sizeof(b) ? sizeof(b) : len, i;

        address_space_read(&address_space_memory, addr,
                           MEMTXATTRS_UNSPECIFIED, b, n);
        for (i = 0; i < n; i++) {
            h = (h ^ b[i]) * 16777619u;
        }
        addr += n;
        len -= n;
    }
    return h;
}

static void dma_pass_done(void *opaque)
{
    DmaChan *c = opaque;
    Nano7DmaState *s = c->s;
    uint32_t next;

    if (!c->active || dma_hold(c)) {
        return;
    }
    dma_move(c);
    if (dma_diag() && dma_rate(c)) {
        uint32_t src = c->src & 0x7fffffff;

        uint32_t rb, rrd, rwr, rsz;

        nano7_i2s_ring_info(&rb, &rrd, &rwr, &rsz);
        fprintf(stderr, "[dma-diag] t=%.6f eng=%d ch=%d src=0x%08x dst=0x%08x "
                "bytes=%" PRIu64 " hash=%08x next=0x%08x st=%08x "
                "rd=0x%08x wr=0x%08x roff=0x%x woff=0x%x\n",
                nano7_now_ns() / 1e9, s->engine, c->n, c->src, c->dst,
                dma_bytes(c),
                src < 0x38000000 ? dma_diag_hash(src, dma_bytes(c)) : 0,
                c->next, s->status,
                rrd, rwr, rsz ? (rrd - rb) % rsz : 0,
                rsz ? (rwr - rb) % rsz : 0);
    }
    c->passes++;
    if (s->log_lines < 16) {
        s->log_lines++;
        fprintf(stderr, "[nano7-dma] t=%.3f s engine %d ch %d pass done: "
                "0x%08x -> 0x%08x, %" PRIu64 " bytes, next 0x%08x\n",
                nano7_now_ns() / 1e9, s->engine, c->n, c->src, c->dst,
                dma_bytes(c), c->next);
    }
    s->status |= 1u << c->n;
    next = c->next & 0x7fffffff;
    if (next) {                 /* reload the next descriptor */
        uint32_t d[5];

        address_space_read(&address_space_memory, next,
                           MEMTXATTRS_UNSPECIFIED, d, s->packed_count ? 16 : sizeof(d));
        c->src = le32_to_cpu(d[0]);
        c->dst = le32_to_cpu(d[1]);
        c->next = le32_to_cpu(d[2]);
        c->cfg = le32_to_cpu(d[3]);
        c->count = s->packed_count ? c->cfg & 0xfff : le32_to_cpu(d[4]);
        dma_arm(c, true);
    } else {
        c->active = false;
        c->ctrl &= ~1u;
    }
    dma_update(s);
}

static uint64_t dma_read(void *opaque, hwaddr off, unsigned size)
{
    Nano7DmaState *s = opaque;

    if (off == 0x04) {
        return s->status;
    }
    if (off >= 0x100 && off < 0x100 + 0x20 * DMA_NCH) {
        DmaChan *c = &s->ch[(off - 0x100) / 0x20];

        switch ((off - 0x100) % 0x20) {
        case 0x00: return c->src;
        case 0x04: return c->dst;
        case 0x08: return c->next;
        case 0x0c: return c->cfg;
        case 0x10: return c->ctrl;
        case 0x14: return c->count;
        }
    }
    return s->regs[off / 4];
}

static void dma_write(void *opaque, hwaddr off, uint64_t v, unsigned size)
{
    Nano7DmaState *s = opaque;

    if (off == 0x08) {
        s->status &= ~(uint32_t)v;
        dma_update(s);
        return;
    }
    if (off >= 0x100 && off < 0x100 + 0x20 * DMA_NCH) {
        DmaChan *c = &s->ch[(off - 0x100) / 0x20];

        switch ((off - 0x100) % 0x20) {
        case 0x00: c->src = v; break;
        case 0x04: c->dst = v; break;
        case 0x08: c->next = v; break;
        case 0x0c:
            c->cfg = v;
            if (s->packed_count) {
                /* S5L8723 uses four-word descriptors with the element
                 * count in CFG[11:0] (guest 0x08197d20..0x08197d54). */
                c->count = v & 0xfff;
            }
            break;
        case 0x14: c->count = v; break;
        case 0x10:
            c->ctrl = v;
            if ((v & 1) && !c->active) {
                c->active = true;
                c->hold = 0;
                if (s->log_lines < 16) {
                    s->log_lines++;
                    fprintf(stderr, "[nano7-dma] t=%.3f s engine %d ch %d "
                            "start ctrl 0x%04x cfg 0x%08x 0x%08x -> 0x%08x "
                            "count %u next 0x%08x\n", nano7_now_ns() / 1e9,
                            s->engine, c->n, (uint32_t)v, c->cfg, c->src,
                            c->dst, c->count, c->next);
                }
                dma_arm(c, false);
            } else if (!(v & 1) && c->active) {
                c->active = false;      /* abort */
                timer_del(c->timer);
            }
            break;
        }
        return;
    }
    s->regs[off / 4] = v;
}

static const MemoryRegionOps dma_ops = {
    .read = dma_read,
    .write = dma_write,
    .endianness = DEVICE_NATIVE_ENDIAN,
    .valid = { .min_access_size = 4, .max_access_size = 4 },
    .impl = { .min_access_size = 4, .max_access_size = 4 },
};

static const VMStateDescription vmstate_dma_chan = {
    .name = "nano7-dma-chan",
    .version_id = 1,
    .minimum_version_id = 1,
    .fields = (const VMStateField[]) {
        VMSTATE_UINT32(src, DmaChan),
        VMSTATE_UINT32(dst, DmaChan),
        VMSTATE_UINT32(next, DmaChan),
        VMSTATE_UINT32(cfg, DmaChan),
        VMSTATE_UINT32(ctrl, DmaChan),
        VMSTATE_UINT32(count, DmaChan),
        VMSTATE_BOOL(active, DmaChan),
        VMSTATE_TIMER_PTR(timer, DmaChan),
        VMSTATE_UINT64(passes, DmaChan),
        VMSTATE_END_OF_LIST()
    }
};

static int dma_post_load(void *opaque, int version_id)
{
    dma_update(opaque);
    return 0;
}

static const VMStateDescription vmstate_dma = {
    .name = "nano7-dma",
    .version_id = 1,
    .minimum_version_id = 1,
    .post_load = dma_post_load,
    .fields = (const VMStateField[]) {
        VMSTATE_UINT32(status, Nano7DmaState),
        VMSTATE_UINT32_ARRAY(regs, Nano7DmaState, DMA_SIZE / 4),
        VMSTATE_STRUCT_ARRAY(ch, Nano7DmaState, DMA_NCH, 1, vmstate_dma_chan,
                             DmaChan),
        VMSTATE_END_OF_LIST()
    }
};

/* A nano 6 software reset reuses IRAM for boot code. Leaving the old
 * audio chain alive would send that memory to I2S as full-scale noise. */
static void nano6_dma_reset(void *opaque)
{
    Nano7DmaState *s = opaque;

    for (int i = 0; i < DMA_NCH; i++) {
        DmaChan *c = &s->ch[i];

        timer_del(c->timer);
        c->active = c->same_src = false;
        c->src = c->dst = c->next = c->cfg = c->ctrl = c->count = 0;
        c->due = c->hold = 0;
    }
    memset(s->regs, 0, sizeof(s->regs));
    s->status = 0;
    dma_update(s);
}

static void dma_attach(MemoryRegion *parent, hwaddr base, int engine,
                       qemu_irq irq, bool packed_count)
{
    Nano7DmaState *s = g_new0(Nano7DmaState, 1);
    g_autofree char *name = g_strdup_printf("nano7.dma%d", engine);
    int n;

    s->packed_count = packed_count;
    s->engine = engine;
    s->irq = irq;
    for (n = 0; n < DMA_NCH; n++) {
        s->ch[n].s = s;
        s->ch[n].n = n;
        s->ch[n].timer = timer_new_ns(QEMU_CLOCK_VIRTUAL, dma_pass_done,
                                      &s->ch[n]);
        nano7_clock_track(nano7_clock_vcpu(s->ch[n].timer), true);
    }
    if (packed_count) {
        qemu_register_reset(nano6_dma_reset, s);
    }
    vmstate_register_any(NULL, &vmstate_dma, s);
    memory_region_init_io(&s->mr, NULL, &dma_ops, s, name, DMA_SIZE);
    memory_region_add_subregion_overlap(parent, base, &s->mr, 0);
}

void nano7_dma_attach(MemoryRegion *parent, hwaddr base, int engine,
                      qemu_irq irq)
{
    dma_attach(parent, base, engine, irq, false);
}

void nano6_dma_attach(MemoryRegion *parent, hwaddr base, qemu_irq irq)
{
    dma_attach(parent, base, 1, irq, true);
}
