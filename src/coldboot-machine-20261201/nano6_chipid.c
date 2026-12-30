/*
 * nano6_chipid.c -- S5L8723 CHIPID block model at 0x3D100000 (bring-up).
 *
 * The DRAM-stage payload (UEFI-style DXE modules, e.g. the DiskIoDxe-style
 * init at 0x0bdd4580 / 0x0bdd4384 and the ChipId functions around
 * 0x0be7ef28..0x0be7f230) reads this block through plain 32-bit loads:
 *
 *   +0x00 bit0     CID_VALID: identity valid flag.  The DXE module init at
 *                  0xbdd4384 returns bit0 through the out pointer and
 *                  0xbdd45a0 aborts with EFI_NO_MAPPING (0x80000011) when it
 *                  is 0, so the DiskIo-style protocol is never installed.
 *   +0x04          CHIPIDL.  S5L8730 device reading 0x19000011 (bits 31:28
 *                  and 26:24 revision nibbles, bit4 variant flag).
 *   +0x08          CHIPIDH.  bits 31:16 = SoC number; bits 12:11, 10:4, 3:2
 *                  and bit1/bit0 are variant/clock fields.
 *   +0x0c / +0x10  DIEID low / high (nonzero, device unique on hardware).
 *   +0x14          ECID version (device reading 4).
 *
 * Register layout and field meanings follow the S5L8730 hardware notes
 * ($TMPDIR/nano6-ref/nano5g_hw_docs/chipid.md) and wInd3x cmd_spew.go
 * (Nano5 example values).  The nano 6 / S5L8723 values are NOT verified on
 * hardware: the high half of +0x08 is assumed to be the SoC number 0x8723
 * with the same low-bit pattern as the S5L8730 reading (0x000b), and the
 * die-ID words are synthetic nonzero constants.  Writes are ignored (no
 * fuse programming path is known).
 *
 * Env knobs (read once at machine init):
 *   NANO6_CHIPID_TRACE=1              log every access with PC/LR
 *   NANO6_CHIPID_VALID=<0|1>          +0x00 bit0 (default 1)
 *   NANO6_CHIPID_L=<value>            +0x04 CHIPIDL (default 0x19000011)
 *   NANO6_CHIPID_H=<value>            +0x08 CHIPIDH (default 0x8723000b)
 *   NANO6_CHIPID_DIEL=<value>         +0x0c (default 0x00000001)
 *   NANO6_CHIPID_DIEH=<value>         +0x10 (default 0x00000002)
 *   NANO6_CHIPID_ECID_VERSION=<value> +0x14 (default 4)
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include "qemu/error-report.h"
#include "exec/memory.h"
#include "hw/core/cpu.h"
#include "target/arm/cpu.h"
#include "sysemu/reset.h"
#include "nano6_chipid.h"

#define NANO6_CHIPID_SIZE   0x1000

typedef struct Nano6Chipid {
    MemoryRegion mmio;
    uint32_t valid;
    uint32_t chipidl;
    uint32_t chipidh;
    uint32_t dieidl;
    uint32_t dieidh;
    uint32_t ecid_version;
    bool trace;
} Nano6Chipid;

static Nano6Chipid nano6_chipid_state;

static inline uint32_t nano6_chipid_pc(void)
{
    return current_cpu ? ARM_CPU(current_cpu)->env.regs[15] : 0;
}

static inline uint32_t nano6_chipid_lr(void)
{
    return current_cpu ? ARM_CPU(current_cpu)->env.regs[14] : 0;
}

static long nano6_chipid_env_long(const char *name, long def)
{
    const char *v = getenv(name);
    char *end;
    long n;

    if (!v || !*v) {
        return def;
    }
    errno = 0;
    n = strtol(v, &end, 0);
    if (*end != '\0' || errno != 0) {
        warn_report("nano6: invalid %s='%s', using 0x%lx", name, v, def);
        return def;
    }
    return n;
}

static uint64_t nano6_chipid_read(void *opaque, hwaddr off, unsigned size)
{
    Nano6Chipid *s = opaque;
    uint32_t v = 0;

    switch (off) {
    case 0x00:
        v = s->valid & 1u;
        break;
    case 0x04:
        v = s->chipidl;
        break;
    case 0x08:
        v = s->chipidh;
        break;
    case 0x0c:
        v = s->dieidl;
        break;
    case 0x10:
        v = s->dieidh;
        break;
    case 0x14:
        v = s->ecid_version;
        break;
    default:
        v = 0;
        break;
    }
    if (s->trace) {
        fprintf(stderr, "[nano6-chipid] R%u +0x%03x -> 0x%08x pc=0x%08x "
                "lr=0x%08x\n", size, (unsigned)off, v, nano6_chipid_pc(),
                nano6_chipid_lr());
    }
    return v;
}

static void nano6_chipid_write(void *opaque, hwaddr off, uint64_t val,
                               unsigned size)
{
    Nano6Chipid *s = opaque;

    if (s->trace) {
        fprintf(stderr, "[nano6-chipid] W%u +0x%03x <- 0x%08x pc=0x%08x "
                "lr=0x%08x (ignored)\n", size, (unsigned)off, (uint32_t)val,
                nano6_chipid_pc(), nano6_chipid_lr());
    }
}

static const MemoryRegionOps nano6_chipid_ops = {
    .read = nano6_chipid_read,
    .write = nano6_chipid_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
    .valid.min_access_size = 4,
    .valid.max_access_size = 4,
    .impl.min_access_size = 4,
    .impl.max_access_size = 4,
};

void nano6_chipid_attach(MemoryRegion *parent, hwaddr base)
{
    Nano6Chipid *s = &nano6_chipid_state;

    s->trace = nano6_chipid_env_long("NANO6_CHIPID_TRACE", 0) != 0;
    s->valid = nano6_chipid_env_long("NANO6_CHIPID_VALID", 1) != 0;
    s->chipidl = (uint32_t)nano6_chipid_env_long("NANO6_CHIPID_L",
                                                 0x19000011);
    s->chipidh = (uint32_t)nano6_chipid_env_long("NANO6_CHIPID_H",
                                                 0x8723000b);
    s->dieidl = (uint32_t)nano6_chipid_env_long("NANO6_CHIPID_DIEL",
                                                0x00000001);
    s->dieidh = (uint32_t)nano6_chipid_env_long("NANO6_CHIPID_DIEH",
                                                0x00000002);
    s->ecid_version = (uint32_t)nano6_chipid_env_long(
        "NANO6_CHIPID_ECID_VERSION", 4);

    memory_region_init_io(&s->mmio, NULL, &nano6_chipid_ops, s,
                          "nano6.chipid", NANO6_CHIPID_SIZE);
    memory_region_add_subregion(parent, base, &s->mmio);

    fprintf(stderr, "[nano6-chipid] 0x%" PRIx64 " valid=%u L=0x%08x "
            "H=0x%08x die=0x%08x/0x%08x ecid=%u\n",
            (uint64_t)base, s->valid, s->chipidl, s->chipidh, s->dieidl,
            s->dieidh, s->ecid_version);
}
