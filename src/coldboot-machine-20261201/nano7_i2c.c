/*
 * nano7_i2c.c -- S3C-style I2C controllers for the iPod nano 7G (S5L8747):
 * bus 0 at 0x3c600000 (VIC IRQ 21), bus 1 at 0x3c900000 (VIC IRQ 22).
 *
 * Register use, as the RetailOS IRAM driver drives it (0x22000522..
 * 0x22001448, ISR 0x22001214; DRAM read xfer 0x083ff2a8; Session 17 RE):
 *   +0x00 IICCON   bit7 ACK enable, bit4 pending (write 0 = resume),
 *                  bit13/bit8 irq enables (init 0x181)
 *   +0x04 IICSTAT  bits7:6 mode (11 master TX, 10 master RX), bit4 enable,
 *                  write bit5 1 = START / 0 = STOP; read bit5 busy,
 *                  bit0 last ACK (0 = ACK)
 *   +0x08 IICADD   +0x0c IICDS (address/data byte)
 *   +0x20 status2  bit8 byte done, bit13 stop done (W1C)
 * Write xfer: IICSTAT 0xd0, IICDS = addr<<1, IICSTAT 0xf0, per IRQ write
 * IICDS + resume, STOP = IICSTAT 0xd0 with status2/IICCON bit13. Read xfer:
 * IICSTAT 0x90/0xb0, bytes read from IICDS, NACK the last (IICCON bit7 = 0).
 * A PMU register read is [reg] written + STOP, then a 1-byte read.
 *
 * Model: each byte (address, data out, data in) completes ~20 us after it
 * is started: IICCON bit4 + status2 bit8; a STOP sets status2 bit13. The
 * IRQ line is status2 & 0x2100. Absent slaves NACK their address.
 * For a driver that waits for the interrupts (RetailOS's: it is the one that
 * enables the one for the STOP; the boot loaders poll) a byte is over at
 * once. That driver gives a whole transfer 100 ms, and on a Mac that was
 * busy with other work the bytes, each a trip through the main loop, took
 * longer: a reading of the battery that failed so counts as an empty one,
 * and "Low Battery" stood on the screen until the next.
 *
 * Received bytes: the slave's read() runs when a byte is clocked, and the
 * value is the one the guest later takes from IICDS. Two resumes clock no
 * byte on a real bus, so they do not call read() (the slave's register
 * pointer, FIFO and press bookkeeping would move for a byte nobody gets):
 *  - the resume after the master NACKed the last byte (the IRAM driver's
 *    state 4 write at 0x2200137a, right before STOP; byte-done is still
 *    raised as before);
 *  - an IICCON rewrite with the pending bit still set (the iBoot-style
 *    resume) before the guest has read IICDS for the byte in flight (the
 *    driver's read-back/write-back at 0x22001414).
 * Seen on the touch 4 as a lost Home: the PMU counted the extra read of its
 * level register as "the OS saw the press" and released the button before
 * the real read. NANO7_I2C_LEGACY_RX=1 restores the old behaviour.
 * NANO7_I2C_RXLOG=ADDR (hex, e.g. 73) logs every byte that slave hands to
 * the guest through IICDS and every read() the model skipped.
 * NANO7_I2C_PHASELOG=ADDR records transaction and byte-timer durations.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include "nano7_i2c.h"
#include "qemu/timer.h"
#include "migration/vmstate.h"
#include "nano7_clock.h"
#include "hw/core/cpu.h"
#include "target/arm/cpu.h"
#include "exec/address-spaces.h"

#define I2C_SIZE        0x1000
#define I2C_BYTE_NS     20000
#define I2C_MAX_SLAVES  8

struct Nano7I2CBus {
    MemoryRegion mr;
    char *name;
    uint32_t regs[I2C_SIZE / 4];
    uint32_t con, stat, ds, st2;
    bool busy, nack, rx, rx_last, ds_written;
    bool ds_read;               /* guest read IICDS since the last byte */
    bool ds_from_slave;         /* IICDS holds a byte from the slave */
    bool by_irq;                /* the driver waits for the interrupts */
    unsigned fresh_kept;        /* such clears skipped */
    bool done_fresh;            /* byte-done raised since the last kick,
                                   not yet seen by a guest read */
    Nano7I2CSlave slaves[I2C_MAX_SLAVES];
    unsigned nslaves;
    Nano7I2CSlave *cur;
    int32_t cur_idx;            /* save state: index of cur (-1 = none) */
    QEMUTimer *timer;
    qemu_irq irq;
    uint64_t xfers;
    int phase_addr;
    struct {
        int64_t start, byte_start, timer_ns;
        unsigned tx_bytes, rx_bytes, done, irqs, first_tx;
        bool active, irq;
        /* NANO7_I2C_CALLER: guest state at the START of this transfer. The
         * read-xfer routine (DRAM 0x083ff2a8) has pushed six registers, so
         * its caller's return address is stack[5]. The layers above it are
         * 8 bytes (0x0814c134), 32 (0x08403424), then 16 bytes each for the
         * status getters 0x0803338a / 0x0802f968 / 0x08028354, so their
         * return addresses sit at stack[15], [19], [23] and [27]. */
        uint32_t pc, lr, sp;
        uint32_t stack[32];
    } phase;
};

typedef struct I2CRegfileSlave {
    uint8_t regs[256];
    uint8_t ptr;
    bool have_ptr;
    uint8_t (*read)(const uint8_t *regs, uint8_t reg);
} I2CRegfileSlave;

static int i2c_legacy_rx = -1;     /* NANO7_I2C_LEGACY_RX */
static int i2c_rxlog_addr = -2;    /* NANO7_I2C_RXLOG slave, -1 = off */
static unsigned i2c_rxlog_lines;
static int i2c_caller = -1;        /* NANO7_I2C_CALLER */
static int i2c_caller_reg = -2;    /* NANO7_I2C_CALLER_REG, hex */

/* NANO7_I2C_TRACE: read once; getenv() walks the environment and these
 * paths run on every byte */
static bool i2c_trace(void)
{
    static int on = -1;

    if (on < 0) {
        on = getenv("NANO7_I2C_TRACE") != NULL;
    }
    return on;
}

static bool i2c_caller_log(void)
{
    if (i2c_caller < 0) {
        const char *e = getenv("NANO7_I2C_CALLER");

        i2c_caller = e && *e && strcmp(e, "0") != 0;
    }
    return i2c_caller > 0;
}

/* NANO7_I2C_CALLER_REG=10 restricts the log to that register's write
 * transfer (the register-select transaction carries the number). */
static bool i2c_caller_wanted(uint32_t reg, bool rx)
{
    if (!i2c_caller_log()) {
        return false;
    }
    if (i2c_caller_reg == -2) {
        const char *e = getenv("NANO7_I2C_CALLER_REG");

        i2c_caller_reg = e && *e ? (int)strtol(e, NULL, 16) : -1;
    }
    return i2c_caller_reg < 0 || (!rx && (uint32_t)i2c_caller_reg == reg);
}

static bool i2c_rxlog(Nano7I2CBus *b)
{
    if (i2c_rxlog_addr == -2) {
        const char *e = getenv("NANO7_I2C_RXLOG");

        i2c_rxlog_addr = e ? (int)strtol(e, NULL, 16) : -1;
    }
    return i2c_rxlog_addr >= 0 && b->cur && b->cur->addr == i2c_rxlog_addr &&
           i2c_rxlog_lines++ < 20000;
}

static uint32_t i2c_guest_pc(void)
{
    return current_cpu ?
           (uint32_t)((CPUARMState *)cpu_env(current_cpu))->regs[15] : 0u;
}

static void i2c_update(Nano7I2CBus *b)
{
    bool asserted = (b->st2 & 0x2100) != 0;

    if (b->phase.active) {
        b->phase.irqs += asserted && !b->phase.irq;
        b->phase.irq = asserted;
    }
    qemu_set_irq(b->irq, asserted);
}

/* the byte in flight finished */
static void i2c_byte_done(void *opaque)
{
    Nano7I2CBus *b = opaque;

    if (i2c_trace()) {
        fprintf(stderr, "[i2c] %s byte done (busy=%d nack=%d ds=0x%02x)\n",
                b->name, b->busy, b->nack, b->ds);
    }
    if (b->phase.active) {
        b->phase.done++;
        b->phase.timer_ns += qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL) -
                             b->phase.byte_start;
    }
    b->con |= 0x10;
    b->st2 |= 0x100;
    b->done_fresh = true;
    i2c_update(b);
}

static void i2c_kick(Nano7I2CBus *b)
{
    int64_t now = qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL);

    b->done_fresh = false;
    if (b->phase.active) {
        b->phase.byte_start = now;
    }
    if (nano7_at_once() || b->by_irq) {
        /* The IRAM driver allows it: its state is set before the START, the
         * handler's later writes for the old byte leave the new byte-done
         * alone (see the status clear in i2c_write), and the waiting thread
         * checks the state before each wait. */
        i2c_byte_done(b);
        return;
    }
    timer_mod_ns(b->timer, now + I2C_BYTE_NS);
    if (i2c_trace()) {
        fprintf(stderr, "[i2c] %s kick at %" PRId64 " deadline +%d\n",
                b->name, now, I2C_BYTE_NS);
    }
}

/* NANO7_I2C_CLEAR_FRESH=1: a status W1C clears a byte-done the guest has not
 * seen yet (the timing before 2026-12-20) */
static bool i2c_keep_fresh_done(void)
{
    static int on = -1;

    if (on < 0) {
        const char *e = getenv("NANO7_I2C_CLEAR_FRESH");

        on = !(e && *e && strcmp(e, "0") != 0);
    }
    return on;
}

static Nano7I2CSlave *i2c_find(Nano7I2CBus *b, uint8_t addr)
{
    unsigned i;

    for (i = 0; i < b->nslaves; i++) {
        if (b->slaves[i].addr == addr) {
            return &b->slaves[i];
        }
    }
    return NULL;
}

/* The byte in flight is over when its time is, not when the main loop gets to
 * its timer. iBoot polls for the end of every byte: on the touch 4 each took
 * 1 ms, 0.35 s in every wake from standby. */
static void i2c_due(Nano7I2CBus *b)
{
    if (timer_pending(b->timer) &&
        timer_expired(b->timer, qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL))) {
        timer_del(b->timer);
        i2c_byte_done(b);
    }
}

static uint64_t i2c_read(void *opaque, hwaddr off, unsigned size)
{
    Nano7I2CBus *b = opaque;

    i2c_due(b);
    b->done_fresh = false;
    switch (off) {
    case 0x00: return b->con;
    case 0x04: return (b->stat & ~0x21u) | (b->busy ? 0x20 : 0) |
                      (b->nack ? 1 : 0);
    case 0x0c:
        if (b->phase.active && b->rx && !b->ds_read && b->ds_from_slave) {
            b->phase.rx_bytes++;
        }
        if (b->busy && b->rx && !b->ds_read && b->ds_from_slave &&
            i2c_rxlog(b)) {
            fprintf(stderr, "[i2c] t=%.3f s %s slave 0x%02x IICDS -> 0x%02x "
                    "(guest took it, pc=0x%08x)\n", nano7_now_ns() / 1e9,
                    b->name, b->cur->addr, b->ds, i2c_guest_pc());
        }
        b->ds_read = true;
        return b->ds;
    case 0x20: return b->st2;
    default:   return b->regs[off / 4];
    }
}

static void i2c_write(void *opaque, hwaddr off, uint64_t value,
                      unsigned size)
{
    Nano7I2CBus *b = opaque;
    uint32_t v = value;

    if (i2c_trace()) {
        fprintf(stderr, "[i2c] %s W 0x%02x <- 0x%08x\n", b->name,
                (unsigned)off, v);
    }
    switch (off) {
    case 0x00: {
        bool resume = (b->con & 0x10) && !(v & 0x10);

        b->con = v;
        b->by_irq |= (v & 0x2000) != 0;
        if (i2c_legacy_rx < 0) {
            const char *e = getenv("NANO7_I2C_LEGACY_RX");

            i2c_legacy_rx = e && strcmp(e, "0") != 0;
        }
        if (!resume && b->busy &&
            (b->ds_written ||
             (b->rx && (i2c_legacy_rx || b->ds_read || !b->ds_from_slave)))) {
            /* iBoot (VROM stage) re-writes IICCON with the pending bit still
             * set to clock the next byte; treat that as a resume too. For a
             * receive, only once the guest has taken the byte in flight; with
             * no slave byte in flight (right after the address of a read
             * transfer) the rewrite clocks the first byte: iBoot waits for
             * it in its I2C1 poll (0x22004acc), and a cold boot stopped there
             * from 2026-12-05 until this was allowed. */
            resume = true;
        }
        if (i2c_trace()) {
            fprintf(stderr, "[i2c] %s resume=%d busy=%d rx=%d rx_last=%d "
                    "ds_written=%d ds=0x%02x\n", b->name, resume, b->busy,
                    b->rx, b->rx_last, b->ds_written, b->ds);
        }
        if (!resume || !b->busy) {
            break;
        }
        if (!b->rx && b->ds_written) {
            if (b->phase.active) {
                if (!b->phase.tx_bytes) {
                    b->phase.first_tx = b->ds;
                }
                b->phase.tx_bytes++;
            }
            b->ds_written = false;
            b->nack = !(b->cur && b->cur->write(b->cur->opaque, b->ds));
            i2c_kick(b);
        } else if (b->rx && !timer_pending(b->timer)) {
            /* ACK controls the byte on the wire. Only STOP ends the
             * transfer, and each resume must raise byte-done. After a
             * NACKed byte no further byte is clocked: no slave read. */
            if (b->rx_last && !i2c_legacy_rx) {
                if (i2c_rxlog(b)) {
                    fprintf(stderr, "[i2c] t=%.3f s %s slave 0x%02x resume "
                            "after the NACKed byte: no read (pc=0x%08x)\n",
                            nano7_now_ns() / 1e9, b->name, b->cur->addr,
                            i2c_guest_pc());
                }
                b->ds = 0xff;
                b->ds_from_slave = false;
            } else {
                b->ds = b->cur ? b->cur->read(b->cur->opaque) : 0xff;
                b->ds_from_slave = b->cur != NULL;
                b->rx_last = !(v & 0x80);
                if (i2c_rxlog(b)) {
                    fprintf(stderr, "[i2c] t=%.3f s %s slave 0x%02x clocks a "
                            "byte -> 0x%02x (pc=0x%08x, con 0x%02x)\n",
                            nano7_now_ns() / 1e9, b->name, b->cur->addr,
                            b->ds, i2c_guest_pc(), (unsigned)v);
                }
            }
            b->ds_read = false;
            i2c_kick(b);
        }
        break;
    }
    case 0x04:
        b->stat = v;
        if ((v & 0x30) == 0x30 && !b->busy) {          /* START */
            b->busy = true;
            b->rx = b->ds & 1;
            b->rx_last = false;
            b->ds_written = false;
            b->ds_read = false;
            b->ds_from_slave = false;
            b->cur = i2c_find(b, b->ds >> 1);
            b->nack = !b->cur;
            if (b->cur && b->cur->start) {
                b->cur->start(b->cur->opaque, b->rx);
            }
            if (b->cur && b->cur->addr == b->phase_addr) {
                memset(&b->phase, 0, sizeof(b->phase));
                b->phase.active = true;
                b->phase.irq = (b->st2 & 0x2100) != 0;
                b->phase.start = nano7_now_ns();
                if (i2c_caller_log() && current_cpu) {
                    CPUARMState *env = (CPUARMState *)cpu_env(current_cpu);

                    b->phase.pc = env->regs[15];
                    b->phase.lr = env->regs[14];
                    b->phase.sp = env->regs[13];
                    address_space_read(&address_space_memory, b->phase.sp,
                                       MEMTXATTRS_UNSPECIFIED, b->phase.stack,
                                       sizeof(b->phase.stack));
                }
            }
            b->xfers++;
            i2c_kick(b);
        } else if (!(v & 0x20) && b->busy) {           /* STOP */
            b->busy = false;
            timer_del(b->timer);
            if (b->cur && b->cur->stop) {
                b->cur->stop(b->cur->opaque);
            }
            b->st2 |= 0x2000;
            if (b->phase.active) {
                int64_t end = nano7_now_ns();
                fprintf(stderr, "[i2c-phase] start=%" PRId64 " end=%" PRId64
                        " bus=%s slave=%02x rx=%d reg=%02x tx_bytes=%u rx_bytes=%u"
                        " unread=%u done=%u irqs=%u timer_ns=%" PRId64 "\n",
                        b->phase.start, end, b->name, (unsigned)b->phase_addr, b->rx,
                        b->phase.first_tx, b->phase.tx_bytes, b->phase.rx_bytes,
                        b->rx && b->ds_from_slave && !b->ds_read,
                        b->phase.done, b->phase.irqs + !b->phase.irq, b->phase.timer_ns);
                if (b->phase.pc &&
                    i2c_caller_wanted(b->phase.first_tx, b->rx)) {
                    unsigned i;

                    fprintf(stderr, "[i2c-caller] t=%.3f bus=%s slave=%02x "
                            "reg=%02x rx=%d pc=0x%08x lr=0x%08x sp=0x%08x "
                            "stk=", nano7_now_ns() / 1e9, b->name,
                            (unsigned)b->phase_addr, b->phase.first_tx, b->rx,
                            b->phase.pc, b->phase.lr, b->phase.sp);
                    for (i = 0; i < ARRAY_SIZE(b->phase.stack); i++) {
                        fprintf(stderr, " 0x%08x", b->phase.stack[i]);
                    }
                    fprintf(stderr, "\n");
                }
                b->phase.active = false;
            }
            b->cur = NULL;
        }
        break;
    case 0x0c:
        b->ds = v & 0xff;
        b->ds_written = true;
        break;
    case 0x20:
        if ((v & 0x100) && b->done_fresh && i2c_keep_fresh_done()) {
            /* The handler clears the byte-done that brought it here, after
             * its resume. On the hardware the new byte cannot end before
             * that write (it takes ~22 us; the handler's writes, under a
             * microsecond), so a byte-done raised after the last resume and
             * not yet read by the guest is not the one being cleared. On the
             * touch 4 each trapped write costs ~20 us and the new byte ended
             * first: clearing it lost its interrupt, and the OS's first PMU
             * transaction after a cold boot waited forever (2026-12-20). */
            v &= ~0x100u;
            if (!b->fresh_kept++ || i2c_trace()) {
                fprintf(stderr, "[i2c] %s status clear left the new byte-done "
                        "set (the guest has not seen it yet; %u so far)\n",
                        b->name, b->fresh_kept);
            }
        }
        b->st2 &= ~v;
        break;
    default:
        b->regs[off / 4] = v;
        break;
    }
    i2c_update(b);
}

static const MemoryRegionOps i2c_ops = {
    .read = i2c_read,
    .write = i2c_write,
    .endianness = DEVICE_NATIVE_ENDIAN,
    .valid = { .min_access_size = 4, .max_access_size = 4 },
    .impl = { .min_access_size = 4, .max_access_size = 4 },
};

static int i2c_pre_save(void *opaque)
{
    Nano7I2CBus *b = opaque;

    b->cur_idx = b->cur ? b->cur - b->slaves : -1;
    return 0;
}

static int i2c_post_load(void *opaque, int version_id)
{
    Nano7I2CBus *b = opaque;

    b->phase.active = false;
    b->by_irq = false;          /* also: the power-on state, a boot loader */
    b->cur = b->cur_idx >= 0 && b->cur_idx < b->nslaves ?
             &b->slaves[b->cur_idx] : NULL;
    i2c_update(b);
    return 0;
}

static const VMStateDescription vmstate_i2c = {
    .name = "nano7-i2c",
    .version_id = 1,
    .minimum_version_id = 1,
    .pre_save = i2c_pre_save,
    .post_load = i2c_post_load,
    .fields = (const VMStateField[]) {
        VMSTATE_UINT32_ARRAY(regs, Nano7I2CBus, I2C_SIZE / 4),
        VMSTATE_UINT32(con, Nano7I2CBus),
        VMSTATE_UINT32(stat, Nano7I2CBus),
        VMSTATE_UINT32(ds, Nano7I2CBus),
        VMSTATE_UINT32(st2, Nano7I2CBus),
        VMSTATE_BOOL(busy, Nano7I2CBus),
        VMSTATE_BOOL(nack, Nano7I2CBus),
        VMSTATE_BOOL(rx, Nano7I2CBus),
        VMSTATE_BOOL(rx_last, Nano7I2CBus),
        VMSTATE_BOOL(ds_written, Nano7I2CBus),
        VMSTATE_INT32(cur_idx, Nano7I2CBus),
        VMSTATE_TIMER_PTR(timer, Nano7I2CBus),
        VMSTATE_UINT64(xfers, Nano7I2CBus),
        VMSTATE_END_OF_LIST()
    }
};

static const VMStateDescription vmstate_i2c_regfile = {
    .name = "nano7-i2c-regfile",
    .version_id = 1,
    .minimum_version_id = 1,
    .fields = (const VMStateField[]) {
        VMSTATE_UINT8_ARRAY(regs, I2CRegfileSlave, 256),
        VMSTATE_UINT8(ptr, I2CRegfileSlave),
        VMSTATE_BOOL(have_ptr, I2CRegfileSlave),
        VMSTATE_END_OF_LIST()
    }
};

static Nano7I2CBus *i2c_bus[2];

/* The slave gets what the driver's bytes would give it, in the same order:
 * start, the bytes, stop. The controller ends as the driver and its handler
 * leave it: IICCON with ACK on, nothing pending and both interrupt enables
 * off (the driver keeps those in a variable of its own between transfers),
 * IICSTAT as at the STOP, status2 empty, no interrupt. A master receiver
 * does not acknowledge the last byte, and the resume after that clocks
 * nothing (see above): len bytes are len reads. */
int nano7_i2c_xfer(unsigned bus, uint8_t addr, bool rx, uint8_t *buf,
                   unsigned len, unsigned *n)
{
    Nano7I2CBus *b = bus < ARRAY_SIZE(i2c_bus) ? i2c_bus[bus] : NULL;
    static int diag = -1;
    bool nack = false;

    if (diag < 0) {
        diag = getenv("NANO7_I2C_TRACE") || getenv("NANO7_I2C_RXLOG") ||
               getenv("NANO7_I2C_PHASELOG") || getenv("NANO7_I2C_LEGACY_RX");
    }
    if (!b || diag || !len || !nano7_at_once() || b->busy ||
        timer_pending(b->timer) || ((b->st2 | b->con) & 0x2100) ||
        !i2c_find(b, addr)) {
        return -1;
    }
    b->cur = i2c_find(b, addr);
    b->rx = rx;
    if (b->cur->start) {
        b->cur->start(b->cur->opaque, rx);
    }
    for (*n = 0; *n < len && !nack; (*n)++) {
        if (rx) {
            buf[*n] = b->cur->read(b->cur->opaque);
        } else {
            nack = !b->cur->write(b->cur->opaque, buf[*n]);
        }
    }
    if (b->cur->stop) {
        b->cur->stop(b->cur->opaque);
    }
    b->ds = rx ? 0xff : buf[*n - 1];
    b->con = (b->con | 0x80) & ~0x2110u;
    b->stat = rx ? 0x90 : 0xd0;
    b->nack = nack;
    b->rx_last = rx;
    b->ds_written = b->ds_read = b->ds_from_slave = b->done_fresh = false;
    b->cur = NULL;
    b->xfers++;
    return nack && *n < len;    /* the driver looks before a next byte only */
}

void nano7_i2c_peek(unsigned bus, uint32_t v[5])
{
    Nano7I2CBus *b = i2c_bus[bus];

    v[0] = b->con;
    v[1] = b->stat;
    v[2] = b->ds;
    v[3] = b->st2;
    v[4] = b->busy | b->nack << 1 | b->rx_last << 2 | (b->cur != NULL) << 3 |
           b->rx << 4 | timer_pending(b->timer) << 5;
}

Nano7I2CBus *nano7_i2c_attach(MemoryRegion *parent, hwaddr base,
                              qemu_irq irq, const char *name)
{
    Nano7I2CBus *b = g_new0(Nano7I2CBus, 1);
    g_autofree char *mrname = g_strdup_printf("nano7.%s", name);

    const char *phase = getenv("NANO7_I2C_PHASELOG");

    b->phase_addr = phase && *phase ? (int)strtol(phase, NULL, 16) : -1;
    b->name = g_strdup(name);
    b->irq = irq;
    b->timer = timer_new_ns(QEMU_CLOCK_VIRTUAL, i2c_byte_done, b);
    nano7_clock_track(nano7_clock_vcpu(b->timer), false);
    vmstate_register_any(NULL, &vmstate_i2c, b);
    memory_region_init_io(&b->mr, NULL, &i2c_ops, b, mrname, I2C_SIZE);
    memory_region_add_subregion_overlap(parent, base, &b->mr, 0);
    i2c_bus[base != 0x3c600000] = b;
    return b;
}

void nano7_i2c_add_slave(Nano7I2CBus *b, const Nano7I2CSlave *slave)
{
    assert(b->nslaves < I2C_MAX_SLAVES);
    b->slaves[b->nslaves++] = *slave;
}

static void rf_start(void *opaque, bool rx)
{
    I2CRegfileSlave *r = opaque;

    if (!rx) {
        r->have_ptr = false;
    }
}

static bool rf_write(void *opaque, uint8_t v)
{
    I2CRegfileSlave *r = opaque;

    if (!r->have_ptr) {
        r->ptr = v;
        r->have_ptr = true;
    } else {
        r->regs[r->ptr++] = v;
    }
    return true;
}

static uint8_t rf_read(void *opaque)
{
    I2CRegfileSlave *r = opaque;
    uint8_t reg = r->ptr++;

    return r->read ? r->read(r->regs, reg) : r->regs[reg];
}

void nano7_i2c_add_regfile_slave(Nano7I2CBus *b, uint8_t addr)
{
    Nano7I2CSlave sl = {
        .addr = addr, .opaque = g_new0(I2CRegfileSlave, 1),
        .start = rf_start, .write = rf_write, .read = rf_read,
    };

    vmstate_register_any(NULL, &vmstate_i2c_regfile, sl.opaque);

    nano7_i2c_add_slave(b, &sl);
}

void nano7_i2c_regfile_read(Nano7I2CBus *b, uint8_t addr,
                            uint8_t (*read)(const uint8_t *regs, uint8_t reg))
{
    unsigned i;

    for (i = 0; i < b->nslaves; i++) {
        if (b->slaves[i].addr == addr && b->slaves[i].read == rf_read) {
            ((I2CRegfileSlave *)b->slaves[i].opaque)->read = read;
        }
    }
}
