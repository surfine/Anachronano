/*
 * nano6.c -- QEMU machine model for the Apple iPod nano 6G (S5L8723, ARM1176).
 *
 * Full-parity NanoEmu machine:
 *   + DRAM 64 MB at 0x08000000, IRAM 256 KB at 0x22000000, VROM 256 KB at 0x20000000
 *   + Standalone cold boot (auto-applies the 2-byte osos bring-up patch at
 *     0x0801ebce when osos begins executing; zero GDB dependency)
 *   + Dual PL192 VIC, GPIO groups, 8-ch timer, Synopsys DWC2 DFU host, SHA-1,
 *     RNG, I2C0 + PMU (buttons, RTC, alarm, backlight, temp) + audio codec,
 *     mmap+COW FMSS NAND, CHIPID, DMA1 + I2S0 audio, PL080, 2D blitter,
 *     PowerVR MBX 3D GPU, 240x240 RGB LCD + fb.shm / IOSurface, SPI2 multitouch
 *   + nano7_clock (soft pause, 1x/2x/4x fast-forward), nano7_power (clock
 *     profiles STOCK/SAFE/MAX + thermal model), and crash-safe LZ4 save/load
 *     state slots (slot0) with sparse NAND overlays
 *
 * Machine properties (each also falls back to legacy NANO6_* env vars):
 *   bootrom=<file>     VROM image loaded at 0x20000000
 *   dfu-image=<file>   decrypted bootloader uploaded over scripted DFU
 *   nand-store=<file>  N6ND0001 NAND page image (mmap read-only + COW overlay)
 *   state-dir=<dir>    save-state slots directory (default "state")
 *   screens-dir=<dir>  screenshots directory (default "screens")
 *   rtc=<mode>         "host", "0"/"fixed", or Unix seconds
 *   audio-out=<sink>   "file:<path>", "shm:<name>", WAV/raw path
 *   audiodev=<id>      QEMU -audiodev backend id
 *   fb-shm=<path>      desktop zero-copy shared framebuffer + HUD telemetry
 *   entry=<addr>       reset PC (default 0x20000000)
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include <fcntl.h>
#include "qemu/units.h"
#include "qapi/error.h"
#include "qapi/qapi-commands-migration.h"
#include "qemu/error-report.h"
#include "qemu/main-loop.h"
#include "qemu/seqlock.h"
#include "exec/address-spaces.h"
#include "exec/exec-all.h"
#include "exec/tb-flush.h"
#include "hw/boards.h"
#include "hw/core/cpu.h"
#include "io/channel-file.h"
#include "migration/migration.h"
#include "migration/qemu-file.h"
#include "migration/savevm.h"
#include "migration/vmstate.h"
#include "sysemu/cpus.h"
#include "sysemu/cpu-timers-internal.h"
#include "sysemu/reset.h"
#include "sysemu/runstate.h"
#include "sysemu/sysemu.h"
#include "qapi/visitor.h"
#include "qemu/timer.h"
#include "qemu/guest-random.h"
#include "ui/input.h"
#include "target/arm/cpu.h"
#include "target/arm/internals.h"
#include "nano6.h"
#include "nano7_vic.h"
#include "nano6_i2c.h"
#include "nano6_link.h"
#include "nano6_fmss.h"
#include "nano6_chipid.h"
#include "nano6_lcd.h"
#include "nano7_lcd.h"
#include "nano6_touch.h"
#include "nano7_adsp.h"
#include "nano7_pl080.h"
#include "nano7_disp.h"
#include "nano7_mbx.h"
#include "nano7_gpio.h"
#include "nano7_i2s.h"
#include "nano7_dma.h"
#include "nano7_clock.h"
#include "nano7_power.h"
#include "nano7_lz.h"

#define NANO6_DRAM_BASE  0x08000000u
#define NANO6_DRAM_SIZE  (64 * MiB)
#define NANO6_VROM_BASE  0x20000000u
#define NANO6_VROM_SIZE  (256 * KiB)
#define NANO6_IRAM_BASE  0x22000000u
#define NANO6_IRAM_SIZE  (256 * KiB)
#define NANO6_STUB_INSN  0xeafffffe /* ARM "b ." infinite loop */

#define TYPE_NANO6_MACHINE MACHINE_TYPE_NAME("nano6")
OBJECT_DECLARE_SIMPLE_TYPE(Nano6MachineState, NANO6_MACHINE)

struct Nano6UsbReq;

typedef enum Nano6Action {
    N6_ACT_NONE = 0,
    N6_ACT_MANUAL_SAVE, N6_ACT_MANUAL_LOAD,
    N6_ACT_SAVE,
    N6_ACT_LOAD,
    N6_ACT_RESET,
    N6_ACT_PAUSE,
} Nano6Action;

typedef struct Nano6TmrChan {
    struct Nano6MachineState *s;
    int32_t n;
    uint32_t con, cmd, data0, data1, pre;
    int64_t start_ns;
    QEMUTimer *timer;
} Nano6TmrChan;

struct Nano6MachineState {
    MachineState parent_obj;

    ARMCPU *cpu;
    MemoryRegion dram;
    MemoryRegion vrom;
    MemoryRegion iram;
    char *bootrom;
    char *dfu_image;
    char *nand_store;
    char *state_dir;
    char *screens_dir;
    char *rtc;
    char *audio_out;
    char *audiodev;
    char *fb_shm;
    uint64_t entry;

    bool no_patch;
    bool osos_patched;
    uint32_t saved_dacr_s;
    uint32_t saved_dacr_ns;

    MemoryRegion clk;
    uint32_t clk_regs[0x1000 / 4];
    MemoryRegion tmr;
    uint32_t tmr_regs[0x1000 / 4];
    Nano6TmrChan tmr_ch[8];
    uint32_t tmr_tstat;
    qemu_irq tmr_irq;

    MemoryRegion dsi;
    uint32_t dsi_regs[0x1000 / 4];
    uint8_t dsi_rx_words;

    MemoryRegion rng;
    bool rng_armed;
    unsigned rng_log;

    MemoryRegion blk[6];
    uint32_t blk_regs[6][0x1000 / 4];
    uint32_t blk_base[6];

    qemu_irq *vic_in;
    MemoryRegion vec;

    /* 0x38400000 Synopsys USB OTG device core (DWC2) + scripted host. */
    MemoryRegion usb;
    uint32_t usb_regs[0x1000 / 4];
    uint32_t usb_gintsts;
    uint32_t usb_gotgint;
    uint32_t usb_diepint0;
    uint32_t usb_doepint0;
    int32_t usb_host;
    int32_t usb_req;
    bool usb_arm_unread;
    int32_t usb_arm_host;
    int32_t usb_arm_req;
    uint32_t usb_in_left;
    uint32_t usb_out_off;
    uint32_t usb_out_left;
    const uint8_t *usb_out_data;
    QEMUTimer *usb_timer;
    struct Nano6UsbReq *host_reqs;
    int host_n;
    uint8_t *usb_image;

    /* 0x38000000 SHA-1 engine */
    MemoryRegion sha;
    uint32_t sha_config;
    uint32_t sha_memory_start;
    uint32_t sha_memory_mode;
    uint32_t sha_insize;
    uint8_t *sha_buf;
    uint32_t sha_buf_ind;
    uint32_t sha_hw[16];
    bool sha_hw_dirty;
    bool sha_computed;
    uint8_t sha_hashout[20];

    /* Unmapped catch-all + trap logger */
    MemoryRegion unm;
    MemoryRegion trap;
    struct {
        uint32_t addr, pc, count, val;
        uint8_t wr, size;
    } unm_log[512];
    int unm_n;
    QEMUTimer *heartbeat;

    /* Optional IRQ injection */
    QEMUTimer *inj_timer;
    int inj_irq;
    int inj_level;
    int inj_period_ms;
    int inj_width_ms;
    uint64_t inj_pulses;

    /* Panel TE timer (GPIO 15 by default) */
    QEMUTimer *te_timer;
    int te_pin;
    int64_t te_beat;
    int64_t te_at;
    int64_t te_last_ns;
    int64_t te_ready_at;
    int64_t te_wait_at;
    int64_t te_others;
    unsigned te_quiet;
    bool te_ready;
    bool te_waiting;
    bool te_held;
    bool te_sent;

    /* NanoEmu control & save/load state */
    QEMUBH *bh;
    Nano6Action pending;
    bool paused;
    int ff_speed;
    bool load_failed;
    bool loaded_state;
    VMChangeStateEntry *vmse;
};

static Nano6MachineState *nano6_singleton;
static bool trace_mmio;

bool nano6_is_active(void)
{
    return nano6_singleton != NULL;
}

static inline uint32_t nano6_cur_pc(void)
{
    return current_cpu ? ARM_CPU(current_cpu)->env.regs[15] : 0;
}

/* Auto-apply the 2-byte osos bring-up patch (0x0801ebce: 05 34 -> 06 34,
 * changing movs r4,#255; adds r4,#5 -> adds r4,#6) once the bootloader has
 * loaded osos into DRAM and jumped to it. Removes all GDB boot dependency. */
static void nano6_try_patch_osos(Nano6MachineState *s)
{
    uint32_t pc, w0, w1;

    if (likely(s->osos_patched) || s->no_patch) {
        return;
    }
    pc = nano6_cur_pc();
    if (pc < NANO6_DRAM_BASE || pc >= NANO6_DRAM_BASE + 0x00800000u) {
        return;
    }
    w0 = address_space_ldl_le(&address_space_memory, 0x0801ebccu,
                              MEMTXATTRS_UNSPECIFIED, NULL);
    w1 = address_space_ldl_le(&address_space_memory, 0x0801ebd0u,
                              MEMTXATTRS_UNSPECIFIED, NULL);
    if (w0 == 0x340624ffu && w1 == 0xfbb8f001u) {
        s->osos_patched = true;
        return;
    }
    if (w0 == 0x340524ffu && w1 == 0xfbb8f001u) {
        address_space_stw_le(&address_space_memory, 0x0801ebceu, 0x3406u,
                             MEMTXATTRS_UNSPECIFIED, NULL);
        /* The modified code may already be in a translated block (the guest
         * writes through the device model, which does not trigger SMC
         * detection). Flush so every run executes the patched instruction;
         * without this the UI sometimes never starts (~7% of boots). */
        if (first_cpu) {
            tb_flush(first_cpu);
        }
        s->osos_patched = true;
        info_report("nano6: auto-patched osos @0x0801ebce (0x3405 -> 0x3406) "
                    "at pc=0x%08x", pc);
    } else if (w0 == 0x340624ffu) {
        s->osos_patched = true;
    }
}

struct Nano6Blk {
    Nano6MachineState *s;
    int idx;
};

static uint64_t nano6_blk_read(void *opaque, hwaddr off, unsigned size)
{
    struct Nano6Blk *b = opaque;
    Nano6MachineState *s = b->s;
    uint32_t v = 0;

    if (off + size <= 0x1000) {
        v = s->blk_regs[b->idx][off / 4];
    }
    if (s->blk_base[b->idx] == 0x3E700000 && off == 8) {
        v |= 4;
    }
    if (s->blk_base[b->idx] == 0x38C00000 && off == 0x0C) {
        v |= 1;
    }
    if (s->blk_base[b->idx] == 0x3D700000) {
        if (off == 0x140) {
            v = 2;
        } else if (off == 0x144) {
            v = 3;
        }
    }
    if (s->blk_base[b->idx] == 0x3C400000 && off == 0x28) {
        v |= 0x21;
    }
    if (trace_mmio) {
        fprintf(stderr, "[nano6] R%d 0x%08x +0x%03" PRIx64 " -> 0x%08x pc=0x%08x\n",
                size, s->blk_base[b->idx], off, v, nano6_cur_pc());
    }
    return v;
}

static void nano6_blk_write(void *opaque, hwaddr off, uint64_t val, unsigned size)
{
    struct Nano6Blk *b = opaque;
    Nano6MachineState *s = b->s;

    if (unlikely(!s->osos_patched)) {
        nano6_try_patch_osos(s);
    }
    if (off + size <= 0x1000) {
        s->blk_regs[b->idx][off / 4] = (uint32_t)val;
    }
    if (s->blk_base[b->idx] == 0x38C00000 && off == 0x08) {
        s->blk_regs[b->idx][off / 4] &= ~(uint32_t)val;
    }
    if (s->blk_base[b->idx] == 0x39700000 && (off == 0x0c || off == 0x10)) {
        uint32_t m = (uint32_t)val & 0xffffu;
        uint32_t st = s->blk_regs[b->idx][0x14 / 4];

        st |= m;
        if (off == 0x10) {
            st |= m << 16;
        } else {
            st &= ~(m << 16);
        }
        s->blk_regs[b->idx][0x14 / 4] = st;
        s->blk_regs[b->idx][0x08 / 4] = st;
    }
    if (trace_mmio) {
        fprintf(stderr, "[nano6] W%d 0x%08x +0x%03" PRIx64 " <- 0x%08x pc=0x%08x\n",
                size, s->blk_base[b->idx], off, (uint32_t)val, nano6_cur_pc());
    }
}

static const MemoryRegionOps nano6_blk_ops = {
    .read = nano6_blk_read,
    .write = nano6_blk_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
};

/* ------------------------------------------------------------------ *
 * 0x38400000: Synopsys USB OTG device core ("usb-synopsys") + DFU host.
 */
#define NANO6_USB_IRQ          0x13
#define U_GINT_USBRESET        (1u << 12)
#define U_GINT_ENUMDONE        (1u << 13)
#define U_GINT_INEP            (1u << 18)
#define U_GINT_OEP             (1u << 19)
#define U_EP_ENA               (1u << 31)
#define U_EP_CNAK              (1u << 26)

#define USB_GOTGCTL    (0x000 / 4)
#define USB_GOTGINT    (0x004 / 4)
#define USB_GRSTCTL    (0x010 / 4)
#define USB_GINTSTS    (0x014 / 4)
#define USB_GINTMSK    (0x018 / 4)
#define USB_DCFG       (0x800 / 4)
#define USB_DCTL       (0x804 / 4)
#define USB_DSTS       (0x808 / 4)
#define USB_DIEPMSK    (0x810 / 4)
#define USB_DOEPMSK    (0x814 / 4)
#define USB_DAINT      (0x818 / 4)
#define USB_DAINTMSK   (0x81C / 4)
#define USB_DIEPCTL0   (0x900 / 4)
#define USB_DIEPINT0   (0x908 / 4)
#define USB_DIEPTSIZ0  (0x910 / 4)
#define USB_DIEPDMA0   (0x914 / 4)
#define USB_DOEPCTL0   (0xB00 / 4)
#define USB_DOEPINT0   (0xB08 / 4)
#define USB_DOEPTSIZ0  (0xB10 / 4)
#define USB_DOEPDMA0   (0xB14 / 4)

enum {
    H_IDLE = 0,
    H_RESET_PEND,
    H_SETUP_PEND,
    H_IN_DATA,
    H_IN_STATUS,
    H_IN_OTHER,
    H_OUT_DATA,
    H_OUT_STATUS,
    H_DONE,
};

static const uint8_t nano6_upload_stub[4] = { 0xfe, 0xff, 0xff, 0xea };

struct Nano6UsbReq {
    uint8_t setup[8];
    const char *name;
    const uint8_t *payload;
};

static void nano6_usb_add_req(Nano6MachineState *s, int *cap,
                              uint8_t bm, uint8_t br, uint16_t wv,
                              uint16_t wi, uint16_t wl, const char *name,
                              const uint8_t *payload)
{
    struct Nano6UsbReq *rq;

    if (s->host_n >= *cap) {
        *cap = *cap ? *cap * 2 : 32;
        s->host_reqs = g_renew(struct Nano6UsbReq, s->host_reqs, *cap);
    }
    rq = &s->host_reqs[s->host_n++];
    rq->setup[0] = bm;
    rq->setup[1] = br;
    rq->setup[2] = wv & 0xff;
    rq->setup[3] = wv >> 8;
    rq->setup[4] = wi & 0xff;
    rq->setup[5] = wi >> 8;
    rq->setup[6] = wl & 0xff;
    rq->setup[7] = wl >> 8;
    rq->name = name;
    rq->payload = payload;
}

static void nano6_usb_build_script(Nano6MachineState *s)
{
    const char *img = (s->dfu_image && *s->dfu_image) ?
                      s->dfu_image : getenv("NANO6_DFU_IMAGE");
    int cap = 0;
    const uint8_t *stub = nano6_upload_stub;

    g_free(s->host_reqs);
    s->host_reqs = NULL;
    s->host_n = 0;
    g_free(s->usb_image);
    s->usb_image = NULL;

    nano6_usb_add_req(s, &cap, 0x80, 0x06, 0x0100, 0, 64,  "GET_DESC_DEV",  NULL);
    nano6_usb_add_req(s, &cap, 0x00, 0x05, 0x0001, 0, 0,   "SET_ADDR",      NULL);
    nano6_usb_add_req(s, &cap, 0x80, 0x06, 0x0100, 0, 64,  "GET_DESC_DEV2", NULL);
    nano6_usb_add_req(s, &cap, 0x80, 0x06, 0x0200, 0, 9,   "GET_DESC_CFG9", NULL);
    nano6_usb_add_req(s, &cap, 0x80, 0x06, 0x0200, 0, 255, "GET_DESC_CFG",  NULL);
    nano6_usb_add_req(s, &cap, 0x00, 0x09, 0x0001, 0, 0,   "SET_CONFIG",    NULL);

    if (img && *img) {
        gchar *data = NULL;
        gsize len = 0;

        if (g_file_get_contents(img, &data, &len, NULL) && len > 0) {
            gsize off = 0;
            unsigned block = 0;

            s->usb_image = (uint8_t *)data;
            while (off < len) {
                gsize n = MIN((gsize)0x800, len - off);

                nano6_usb_add_req(s, &cap, 0x21, 0x01,
                                  block == 0 ? 0 : (block & 0xffff), 0,
                                  (uint16_t)n, "DFU_DNLOAD",
                                  s->usb_image + off);
                nano6_usb_add_req(s, &cap, 0xA1, 0x03, 0x0000, 0, 6,
                                  "DFU_GETSTATUS", NULL);
                off += n;
                block++;
            }
            nano6_usb_add_req(s, &cap, 0x21, 0x01, block ? block : 1, 0, 0,
                              "DFU_MANIFEST", NULL);
            nano6_usb_add_req(s, &cap, 0xA1, 0x03, 0x0000, 0, 6,
                              "DFU_GETSTATUS2", NULL);
            info_report("nano6: DFU host script uploads %" G_GSIZE_FORMAT
                        " bytes from %s in %u blocks", len, img, block);
            return;
        }
        warn_report("nano6: cannot read dfu-image '%s', using stub", img);
    }
    nano6_usb_add_req(s, &cap, 0x21, 0x01, 0x0000, 0, 4, "DFU_DNLOAD", stub);
    nano6_usb_add_req(s, &cap, 0xA1, 0x03, 0x0000, 0, 6, "DFU_GETSTATUS", NULL);
    nano6_usb_add_req(s, &cap, 0x21, 0x01, 0x0001, 0, 0, "DFU_MANIFEST", NULL);
    nano6_usb_add_req(s, &cap, 0xA1, 0x03, 0x0000, 0, 6, "DFU_GETSTATUS2", NULL);
}

static bool trace_usb;

static const char *usb_host_name(int h)
{
    static const char * const n[] = { "idle", "reset", "setup", "in-data",
                                      "in-status", "in-other", "out-data",
                                      "out-status", "done" };
    return (h >= 0 && h < (int)G_N_ELEMENTS(n)) ? n[h] : "?";
}

static void nano6_usb_irq(Nano6MachineState *s)
{
    if (s->vic_in) {
        qemu_set_irq(s->vic_in[NANO6_USB_IRQ],
                     (s->usb_gintsts & s->usb_regs[USB_GINTMSK]) != 0);
    }
}

static void nano6_usb_raise(Nano6MachineState *s, uint32_t bits)
{
    s->usb_gintsts |= bits;
    if (trace_usb) {
        fprintf(stderr, "[nano6-usb] raise 0x%08x -> gintsts 0x%08x host=%s\n",
                bits, s->usb_gintsts, usb_host_name(s->usb_host));
    }
    nano6_usb_irq(s);
}

static void nano6_usb_host_step(void *opaque);

static void nano6_usb_sched(Nano6MachineState *s, int host, uint64_t us)
{
    s->usb_host = host;
    nano7_timer_mod(s->usb_timer, nano7_now_ns() + (int64_t)us * 1000LL);
}

static void nano6_usb_arm_out(Nano6MachineState *s)
{
    switch (s->usb_host) {
    case H_IDLE:
    case H_RESET_PEND:
        s->usb_arm_host = H_RESET_PEND;
        s->usb_arm_req = s->usb_req;
        s->usb_arm_unread = true;
        nano6_usb_sched(s, H_RESET_PEND, 200);
        break;
    case H_SETUP_PEND:
    case H_OUT_DATA:
    case H_OUT_STATUS:
        s->usb_arm_host = s->usb_host;
        s->usb_arm_req = s->usb_req;
        s->usb_arm_unread = true;
        nano6_usb_sched(s, s->usb_host, 50);
        break;
    default:
        break;
    }
}

static void nano6_usb_arm_in(Nano6MachineState *s)
{
    switch (s->usb_host) {
    case H_IN_DATA:
    case H_IN_STATUS:
        nano6_usb_sched(s, s->usb_host, 50);
        break;
    default:
        nano6_usb_sched(s, H_IN_OTHER, 50);
        break;
    }
}

static uint32_t nano6_usb_daint(Nano6MachineState *s)
{
    uint32_t v = 0;

    if (s->usb_diepint0 & s->usb_regs[USB_DIEPMSK]) {
        v |= 1u;
    }
    if (s->usb_doepint0 & s->usb_regs[USB_DOEPMSK]) {
        v |= 1u << 16;
    }
    return v;
}

static void nano6_usb_host_step(void *opaque)
{
    Nano6MachineState *s = opaque;
    uint32_t tsiz, len, dma, i;

    switch (s->usb_host) {
    case H_RESET_PEND:
        nano6_usb_raise(s, U_GINT_USBRESET | U_GINT_ENUMDONE);
        s->usb_host = H_SETUP_PEND;
        break;

    case H_SETUP_PEND: {
        const struct Nano6UsbReq *rq = &s->host_reqs[s->usb_req];
        const uint8_t *p = rq->setup;
        uint32_t wl = p[6] | ((uint32_t)p[7] << 8);

        dma = s->usb_regs[USB_DOEPDMA0];
        address_space_write(&address_space_memory, dma,
                            MEMTXATTRS_UNSPECIFIED, p, 8);
        s->usb_regs[USB_DOEPCTL0] &= ~U_EP_ENA;
        s->usb_doepint0 |= 0x9;
        nano6_usb_raise(s, U_GINT_OEP);
        if (p[0] & 0x80) {
            if (wl) {
                s->usb_in_left = wl;
                s->usb_host = H_IN_DATA;
            } else {
                s->usb_host = H_IN_STATUS;
            }
        } else if (wl && rq->payload) {
            s->usb_out_data = rq->payload;
            s->usb_out_off = 0;
            s->usb_out_left = wl;
            s->usb_host = H_OUT_DATA;
        } else {
            s->usb_host = H_IN_STATUS;
        }
        break;
    }

    case H_OUT_DATA: {
        tsiz = s->usb_regs[USB_DOEPTSIZ0];
        len = tsiz & 0x7f;
        dma = s->usb_regs[USB_DOEPDMA0];
        if (len > s->usb_out_left) {
            len = s->usb_out_left;
        }
        if (len && s->usb_out_data) {
            address_space_write(&address_space_memory, dma,
                                MEMTXATTRS_UNSPECIFIED,
                                s->usb_out_data + s->usb_out_off, len);
        }
        s->usb_out_off += len;
        s->usb_out_left -= len;
        s->usb_regs[USB_DOEPCTL0] &= ~U_EP_ENA;
        s->usb_doepint0 |= 0x1;
        nano6_usb_raise(s, U_GINT_OEP);
        if (s->usb_out_left == 0) {
            s->usb_host = H_IN_STATUS;
        }
        break;
    }

    case H_IN_DATA:
    case H_IN_STATUS:
    case H_IN_OTHER: {
        int kind = s->usb_host;
        tsiz = s->usb_regs[USB_DIEPTSIZ0];
        len = tsiz & 0x7f;
        dma = s->usb_regs[USB_DIEPDMA0];
        if (trace_usb) {
            fprintf(stderr, "[nano6-usb] IN %s len=%u tsiz=0x%08x:",
                    usb_host_name(kind), len, tsiz);
            for (i = 0; i < len && i < 32; i++) {
                uint8_t c = 0;
                cpu_memory_rw_debug(CPU(s->cpu), dma + i, &c, 1, false);
                fprintf(stderr, " %02x", c);
            }
            fputc('\n', stderr);
        }
        s->usb_regs[USB_DIEPCTL0] &= ~U_EP_ENA;
        s->usb_diepint0 |= 0x1;
        nano6_usb_raise(s, U_GINT_INEP);
        if (kind == H_IN_DATA) {
            if (len >= s->usb_in_left || len < 64) {
                s->usb_in_left = 0;
                s->usb_host = H_OUT_STATUS;
                if (s->usb_regs[USB_DOEPCTL0] & U_EP_ENA) {
                    nano6_usb_sched(s, H_OUT_STATUS, 50);
                }
            }
        } else if (kind == H_IN_STATUS) {
            if (++s->usb_req >= (int)s->host_n) {
                s->usb_host = H_DONE;
            } else {
                s->usb_host = H_SETUP_PEND;
                if (s->usb_regs[USB_DOEPCTL0] & U_EP_ENA) {
                    nano6_usb_sched(s, H_SETUP_PEND, 50);
                }
            }
        }
        break;
    }

    case H_OUT_STATUS:
        s->usb_regs[USB_DOEPCTL0] &= ~U_EP_ENA;
        s->usb_doepint0 |= 0x1;
        nano6_usb_raise(s, U_GINT_OEP);
        if (++s->usb_req >= (int)s->host_n) {
            s->usb_host = H_DONE;
        } else {
            s->usb_host = H_SETUP_PEND;
        }
        break;

    default:
        break;
    }
}

static uint64_t nano6_usb_read(void *opaque, hwaddr off, unsigned size)
{
    Nano6MachineState *s = opaque;
    uint32_t idx = off / 4;
    uint32_t v = 0;

    if (off + size > 0x1000) {
        return 0;
    }
    switch (off) {
    case 0x000: v = s->usb_regs[USB_GOTGCTL] | (1u << 19); break;
    case 0x004: v = s->usb_gotgint; break;
    case 0x010: v = (s->usb_regs[USB_GRSTCTL] & ~0x3fu) | 0x80000000u; break;
    case 0x014:
        s->usb_arm_unread = false;
        v = s->usb_gintsts & ~1u;
        break;
    case 0x808: v = 0x2; break;
    case 0x818: v = nano6_usb_daint(s); break;
    case 0x900:
    case 0xB00: v = s->usb_regs[idx] & ~U_EP_CNAK; break;
    case 0x908: v = s->usb_diepint0; break;
    case 0xB08: v = s->usb_doepint0; break;
    default:    v = s->usb_regs[idx]; break;
    }
    return v;
}

static void nano6_usb_write(void *opaque, hwaddr off, uint64_t val,
                            unsigned size)
{
    Nano6MachineState *s = opaque;
    uint32_t idx = off / 4;
    uint32_t v = (uint32_t)val;

    if (off + size > 0x1000) {
        return;
    }
    switch (off) {
    case 0x004:
        s->usb_gotgint &= ~v;
        break;
    case 0x010:
        s->usb_regs[idx] = v & ~0x3fu;
        break;
    case 0x014:
        s->usb_gintsts &= ~v;
        nano6_usb_irq(s);
        /* BootROM 0x20009fd0 enables DOEPCTL0 at 0x2000a020 and then clears
         * GINTSTS with 0xffffffff at 0x2000a048. Under a slow interpreter
         * (TCTI), usb_timer can fire in between and get wiped before the
         * polling loop ever reads GINTSTS. Replay cleanly after the clear. */
        if (v == 0xffffffffu && s->usb_arm_unread) {
            s->usb_arm_unread = false;
            s->usb_host = s->usb_arm_host;
            s->usb_req = s->usb_arm_req;
            s->usb_doepint0 = 0;
            s->usb_diepint0 = 0;
            s->usb_regs[USB_DOEPCTL0] |= U_EP_ENA;
            nano6_usb_sched(s, s->usb_host,
                            s->usb_host == H_RESET_PEND ? 200 : 50);
        }
        break;
    case 0x018:
        s->usb_regs[idx] = v;
        nano6_usb_irq(s);
        break;
    case 0x900:
        s->usb_regs[idx] = v & ~U_EP_CNAK;
        if (v & U_EP_ENA) {
            nano6_usb_arm_in(s);
        }
        break;
    case 0x908:
        s->usb_diepint0 &= ~v;
        break;
    case 0xB00:
        s->usb_regs[idx] = v & ~U_EP_CNAK;
        if (v & U_EP_ENA) {
            nano6_usb_arm_out(s);
        }
        break;
    case 0xB08:
        s->usb_doepint0 &= ~v;
        break;
    default:
        s->usb_regs[idx] = v;
        break;
    }
}

static const MemoryRegionOps nano6_usb_ops = {
    .read = nano6_usb_read,
    .write = nano6_usb_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
};

/* ------------------------------------------------------------------ *
 * 0x38000000: SHA-1 engine
 */
#define NANO6_SHA_BUF_SIZE (1024 * 1024)

static void nano6_sha_reset(Nano6MachineState *s)
{
    s->sha_config = 0;
    s->sha_memory_start = 0;
    s->sha_memory_mode = 0;
    s->sha_insize = 0;
    memset(s->sha_buf, 0, NANO6_SHA_BUF_SIZE);
    memset(s->sha_hw, 0, sizeof(s->sha_hw));
    s->sha_buf_ind = 0;
    memset(s->sha_hashout, 0, sizeof(s->sha_hashout));
    s->sha_hw_dirty = false;
    s->sha_computed = false;
}

static void nano6_sha_flush(Nano6MachineState *s)
{
    if (s->sha_buf_ind + 0x40 <= NANO6_SHA_BUF_SIZE) {
        memcpy(s->sha_buf + s->sha_buf_ind, s->sha_hw, 0x40);
        s->sha_buf_ind += 0x40;
    }
    memset(s->sha_hw, 0, sizeof(s->sha_hw));
    s->sha_hw_dirty = false;
}

static uint64_t nano6_sha_read(void *opaque, hwaddr off, unsigned size)
{
    Nano6MachineState *s = opaque;
    uint64_t v = 0;

    switch (off) {
    case 0x00:
        v = s->sha_config;
        break;
    case 0x04:
    case 0x10:
        v = 0;
        break;
    case 0x20 ... 0x34:
        if (!s->sha_computed && s->sha_buf_ind >= 8) {
            uint64_t last, datalen;
            GChecksum *ck;
            gsize dl = 20;

            memcpy(&last, s->sha_buf + s->sha_buf_ind - 8, 8);
            datalen = GUINT64_FROM_BE(last) / 8;
            if (datalen > s->sha_buf_ind) {
                datalen = s->sha_buf_ind;
            }
            ck = g_checksum_new(G_CHECKSUM_SHA1);
            g_checksum_update(ck, s->sha_buf, (gssize)datalen);
            g_checksum_get_digest(ck, s->sha_hashout, &dl);
            g_checksum_free(ck);
            s->sha_computed = true;
        }
        v = ldl_le_p(s->sha_hashout + (off - 0x20));
        break;
    case 0x80: v = s->sha_memory_mode; break;
    case 0x84: v = s->sha_memory_start; break;
    case 0x8c: v = s->sha_insize; break;
    default: break;
    }
    return v;
}

static void nano6_sha_write(void *opaque, hwaddr off, uint64_t val,
                            unsigned size)
{
    Nano6MachineState *s = opaque;
    uint32_t v = (uint32_t)val;

    switch (off) {
    case 0x00:
        if (v & 0x2u) {
            if (s->sha_hw_dirty) {
                nano6_sha_flush(s);
            }
            if (s->sha_memory_mode) {
                uint32_t n = (s->sha_insize / 0x40) * 0x40;
                if (n > NANO6_SHA_BUF_SIZE - s->sha_buf_ind) {
                    n = (NANO6_SHA_BUF_SIZE - s->sha_buf_ind) & ~0x3fu;
                }
                if (n) {
                    uint32_t addr = s->sha_memory_start;
                    /* RetailOS maps 0x88000000..0x8bffffff as the uncached
                     * alias of 64 MiB DRAM at 0x08000000..0x0bffffff. */
                    if (addr >= (NANO6_DRAM_BASE | 0x80000000u) &&
                        addr < (NANO6_DRAM_BASE | 0x80000000u) + NANO6_DRAM_SIZE) {
                        addr &= 0x7fffffffu;
                    }
                    cpu_physical_memory_read(addr,
                                             s->sha_buf + s->sha_buf_ind, n);
                    s->sha_buf_ind += n;
                }
                s->sha_insize = 0;
            }
            s->sha_computed = false;
            s->sha_config = v & ~0x3u;
        } else {
            s->sha_config = v & ~0x1u;
        }
        break;
    case 0x04: nano6_sha_reset(s); break;
    case 0x80: s->sha_memory_mode = v; break;
    case 0x84: s->sha_memory_start = v; break;
    case 0x8c: s->sha_insize = v; break;
    case 0x40 ... 0x7c: {
        uint32_t idx = (off - 0x40) / 4;
        s->sha_hw[idx] |= v;
        s->sha_hw_dirty = true;
        break;
    }
    default: break;
    }
}

static const MemoryRegionOps nano6_sha_ops = {
    .read = nano6_sha_read,
    .write = nano6_sha_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
};

static uint64_t nano6_clk_read(void *opaque, hwaddr off, unsigned size)
{
    Nano6MachineState *s = opaque;
    uint32_t v;

    if (off + size > sizeof(s->clk_regs)) {
        return 0;
    }
    /* nano6's CLKCON layout differs from nano7's; returning the nano7-encoded
     * profile words (0x40009001 / 0xe0010000) here makes the firmware read a
     * bogus clock config and hang in boot. Keep guest-written values. */
    v = s->clk_regs[off / 4];
    if (off == 0x40) {
        v = 0xfu;
    }
    return v;
}

static void nano6_clk_write(void *opaque, hwaddr off, uint64_t val, unsigned size)
{
    Nano6MachineState *s = opaque;

    if (unlikely(!s->osos_patched)) {
        nano6_try_patch_osos(s);
    }
    if (off + size <= sizeof(s->clk_regs)) {
        s->clk_regs[off / 4] = (uint32_t)val;
    }
    if (off == 0x50 && ((uint32_t)val & 0xff) == 0xa5 &&
        (size == 1 || (uint32_t)val == 0xa5)) {
        info_report("nano6: software reset (clk+0x50=0xa5) pc=0x%08x",
                    nano6_cur_pc());
        qemu_system_reset_request(SHUTDOWN_CAUSE_GUEST_RESET);
    }
}

static uint64_t nano6_rng_read(void *opaque, hwaddr off, unsigned size)
{
    Nano6MachineState *s = opaque;
    uint32_t v = 0;

    if (off == 0x04) {
        qemu_guest_getrandom_nofail(&v, sizeof(v));
        return v;
    }
    return off == 0x00 && s->rng_armed ? 0x7 : 0;
}

static void nano6_rng_write(void *opaque, hwaddr off, uint64_t val,
                            unsigned size)
{
    Nano6MachineState *s = opaque;

    if (off == 0x00) {
        s->rng_armed = true;
    }
}

static const MemoryRegionOps nano6_rng_ops = {
    .read = nano6_rng_read,
    .write = nano6_rng_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
};

static const MemoryRegionOps nano6_clk_ops = {
    .read = nano6_clk_read,
    .write = nano6_clk_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
};

/* ------------------------------------------------------------------ *
 * 0x3C700000: 8-channel timer block on nano7_clock time base
 */
#define NANO6_TMR_SRC_HZ 24000000
#define NANO6_IRQ_TIMER  8
#define NANO6_IRQ_FMSS   54

static uint64_t nano6_usec(void)
{
    return (uint64_t)nano7_now_ns() / 1000u;
}

static uint32_t nano6_tmr_hz(Nano6TmrChan *c)
{
    static const uint8_t shift[8] = { 1, 2, 4, 6, 2, 2, 2, 2 };
    static uint32_t src;

    if (!src) {
        const char *e = getenv("NANO6_TIMER_SRC");
        src = e ? MAX(atoi(e), 1000000) : NANO6_TMR_SRC_HZ;
    }
    return src >> shift[(c->con >> 8) & 7];
}

static int64_t nano6_tmr_period_ns(Nano6TmrChan *c)
{
    uint64_t ticks = (uint64_t)MAX(c->data0, 1) * ((uint64_t)c->pre + 1);
    int64_t ns = muldiv64(ticks, NANOSECONDS_PER_SECOND, nano6_tmr_hz(c));

    return MAX(ns, 10000);
}

static void nano6_tmr_update(Nano6MachineState *s)
{
    bool level = s->tmr_tstat != 0;
    int n;

    for (n = 0; n < 4; n++) {
        level |= (s->tmr_ch[n].con & 0x70000) != 0;
    }
    if (s->tmr_irq) {
        qemu_set_irq(s->tmr_irq, level);
    }
}

static void nano6_tmr_expire(void *opaque)
{
    Nano6TmrChan *c = opaque;
    Nano6MachineState *s = c->s;
    uint32_t en = (c->con >> 12) & 7;
    int64_t p, now;

    if (c->n < 4) {
        c->con |= en << 16;
    } else {
        s->tmr_tstat |= en << ((7 - c->n) * 8);
    }
    now = nano7_now_ns();
    p = nano6_tmr_period_ns(c);
    c->start_ns += p;
    if (c->start_ns + p < now) {
        c->start_ns = now;
    }
    nano7_timer_mod(c->timer, c->start_ns + p);
    nano6_tmr_update(s);
}

static int nano6_tmr_chan_of(hwaddr off, hwaddr *reg)
{
    if (off < 0x80) {
        *reg = off & 0x1f;
        return off >> 5;
    }
    if (off >= 0xa0 && off < 0x120) {
        *reg = (off - 0xa0) & 0x1f;
        return 4 + ((off - 0xa0) >> 5);
    }
    return -1;
}

static uint32_t *nano6_tmr_field[0x120 / 4];

bool nano6_timer_fast_read(uint32_t offset, uint32_t *v)
{
    Nano6MachineState *s = nano6_singleton;
    hwaddr reg;
    int n;

    if (!s) {
        return false;
    }
    if (offset == 0x84 || offset == 0xb4) {
        *v = (uint32_t)nano6_usec();
        return true;
    }
    if (offset == 0x80) {
        *v = (uint32_t)(nano6_usec() >> 32);
        return true;
    }
    if (offset == 0x118) {
        *v = qatomic_read(&s->tmr_tstat);
        return true;
    }
    n = nano6_tmr_chan_of(offset, &reg);
    if (n >= 0 && reg == 0) {
        *v = qatomic_read(&s->tmr_ch[n].con);
        return true;
    }
    return false;
}

bool nano6_timer_write_locked(uint32_t offset, uint32_t val)
{
    Nano6MachineState *s = nano6_singleton;
    hwaddr reg;
    int n;

    if (!s) {
        return false;
    }
    if (offset == 0x118) {
        s->tmr_tstat &= ~val;
        nano6_tmr_update(s);
        return true;
    }
    n = nano6_tmr_chan_of(offset, &reg);
    if (n >= 0 && reg == 0) {
        Nano6TmrChan *c = &s->tmr_ch[n];
        if (n < 4) {
            uint32_t pend = c->con & 0x70000u & ~val;
            c->con = (val & ~0x70000u) | pend;
        } else {
            c->con = val;
        }
        nano6_tmr_update(s);
        return true;
    }
    return false;
}

uint32_t **nano6_timer_fields(uint32_t *base, unsigned *nwords)
{
    Nano6MachineState *s = nano6_singleton;

    if (!s) {
        return NULL;
    }
    for (int n = 0; n < 8; n++) {
        uint32_t **f = &nano6_tmr_field[(n < 4 ? n * 0x20 : 0xa0 + (n - 4) * 0x20) / 4];
        f[0] = &s->tmr_ch[n].con;
        f[1] = &s->tmr_ch[n].cmd;
        f[2] = &s->tmr_ch[n].data0;
        f[3] = &s->tmr_ch[n].data1;
        f[4] = &s->tmr_ch[n].pre;
    }
    nano6_tmr_field[0x118 / 4] = &s->tmr_tstat;
    *base = 0x3C700000u;
    *nwords = ARRAY_SIZE(nano6_tmr_field);
    return nano6_tmr_field;
}

uint32_t *nano6_clk_field(uint32_t off, bool wr)
{
    Nano6MachineState *s = nano6_singleton;

    if (!s || off >= sizeof(s->clk_regs) || (off & 3)) {
        return NULL;
    }
    if (!s->osos_patched) {
        nano6_try_patch_osos(s);
        if (!s->osos_patched) {
            return NULL;
        }
    }
    if ((!wr && off == 0x40) || (wr && off == 0x50)) {
        return NULL;
    }
    return &s->clk_regs[off / 4];
}

uint32_t *nano6_blk_field(uint32_t base, uint32_t off, bool wr)
{
    Nano6MachineState *s = nano6_singleton;

    if (!s || off >= 0x1000 || (off & 3) || trace_mmio) {
        return NULL;
    }
    if (!s->osos_patched) {
        nano6_try_patch_osos(s);
        if (!s->osos_patched) {
            return NULL;
        }
    }
    for (int i = 0; i < 6; i++) {
        if (s->blk_base[i] == base) {
            if (base == 0x39700000u &&
                ((off >= 0x80 && off < 0x100) || (wr && (off == 0x0c || off == 0x10)))) {
                return NULL;
            }
            if (base == 0x3CF00000u && (off & 0x1fu) == 4u &&
                nano7_gpio_bank_modeled(off >> 5)) {
                return NULL;    /* GPIO bank level overlays (TE, touch, buttons) */
            }
            if ((base == 0x3E700000u && !wr && off == 8) ||
                (base == 0x38C00000u && (off == 0x0c || (wr && off == 0x08))) ||
                (base == 0x3D700000u && !wr && (off == 0x140 || off == 0x144)) ||
                (base == 0x3C400000u && !wr && off == 0x28)) {
                return NULL;
            }
            return &s->blk_regs[i][off / 4];
        }
    }
    return NULL;
}

static uint64_t nano6_tmr_read(void *opaque, hwaddr off, unsigned size)
{
    Nano6MachineState *s = opaque;
    uint32_t v = 0;
    hwaddr reg;
    int n;

    if (off + size <= sizeof(s->tmr_regs)) {
        v = s->tmr_regs[off / 4];
    }
    if (off == 0x84 || off == 0xb4) {
        v = (uint32_t)nano6_usec();
    } else if (off == 0x80) {
        v = (uint32_t)(nano6_usec() >> 32);
    } else if (off == 0x118) {
        v = s->tmr_tstat;
    } else if ((n = nano6_tmr_chan_of(off, &reg)) >= 0) {
        Nano6TmrChan *c = &s->tmr_ch[n];

        switch (reg) {
        case 0x00: v = c->con; break;
        case 0x04: v = c->cmd; break;
        case 0x08: v = c->data0; break;
        case 0x0c: v = c->data1; break;
        case 0x10: v = c->pre; break;
        case 0x14:
            if (c->cmd & 1) {
                int64_t el = nano7_now_ns() - c->start_ns;
                v = muldiv64(MAX(el, 0), nano6_tmr_hz(c),
                             NANOSECONDS_PER_SECOND * ((uint64_t)c->pre + 1));
            } else {
                v = 0;
            }
            break;
        default:
            break;
        }
    }
    return v;
}

static void nano6_tmr_write(void *opaque, hwaddr off, uint64_t val, unsigned size)
{
    Nano6MachineState *s = opaque;
    uint32_t v = val;
    hwaddr reg;
    int n;

    if (unlikely(!s->osos_patched)) {
        nano6_try_patch_osos(s);
    }
    if (off == 0x118) {
        s->tmr_tstat &= ~v;
        nano6_tmr_update(s);
        return;
    }
    n = nano6_tmr_chan_of(off, &reg);
    if (n >= 0) {
        Nano6TmrChan *c = &s->tmr_ch[n];

        switch (reg) {
        case 0x00:
            if (n < 4) {
                uint32_t pend = c->con & 0x70000u & ~v;
                c->con = (v & ~0x70000u) | pend;
            } else {
                c->con = v;
            }
            break;
        case 0x04: {
            int64_t now = nano7_now_ns();

            if (v & 2) {
                c->start_ns = now;
            }
            if ((v & 1) && !(c->cmd & 1)) {
                c->start_ns = now;
            }
            c->cmd = v & ~2u;
            if (c->cmd & 1) {
                nano7_timer_mod(c->timer, c->start_ns + nano6_tmr_period_ns(c));
            } else {
                timer_del(c->timer);
            }
            break;
        }
        case 0x08: c->data0 = v; break;
        case 0x0c: c->data1 = v; break;
        case 0x10: c->pre = v; break;
        default:
            if (off + size <= sizeof(s->tmr_regs)) {
                s->tmr_regs[off / 4] = v;
            }
            break;
        }
        nano6_tmr_update(s);
        return;
    }
    if (off + size <= sizeof(s->tmr_regs)) {
        s->tmr_regs[off / 4] = v;
    }
}

static const MemoryRegionOps nano6_tmr_ops = {
    .read = nano6_tmr_read,
    .write = nano6_tmr_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
};

/* ------------------------------------------------------------------ *
 * 0x3D800000: MIPI DSI controller
 */
static void nano6_dsi_norm(Nano6MachineState *s)
{
    s->dsi_regs[0x00 / 4] |= 0x0010010fu;
    s->dsi_regs[0x44 / 4] = (s->dsi_regs[0x44 / 4] | (1u << 22) | (1u << 20)) &
                            ~(1u << 21);
}

uint32_t *nano6_dsi_field(uint32_t off, bool wr)
{
    Nano6MachineState *s = nano6_singleton;

    if (!s || off >= sizeof(s->dsi_regs) || (off & 3) || off == 0x3c) {
        return NULL;
    }
    if (wr && (off == 0x00 || off == 0x2c || off == 0x34 ||
               off == 0x44 || off == 0x4c || off == 0x50)) {
        return NULL;
    }
    if (!s->osos_patched) {
        nano6_try_patch_osos(s);
        if (!s->osos_patched) {
            return NULL;
        }
    }
    return &s->dsi_regs[off / 4];
}

static uint64_t nano6_dsi_read(void *opaque, hwaddr off, unsigned size)
{
    Nano6MachineState *s = opaque;
    uint32_t v = 0;

    if (off + size <= sizeof(s->dsi_regs)) {
        v = s->dsi_regs[off / 4];
    }
    switch (off) {
    case 0x00:
        v |= 0x0010010fu;
        break;
    case 0x44:
        v = (v | (1u << 22) | (1u << 20)) & ~(1u << 21);
        break;
    case 0x3c:
        if (s->dsi_rx_words == 2) {
            s->dsi_rx_words--;
            v = 0x041c;
        } else if (s->dsi_rx_words == 1) {
            s->dsi_rx_words--;
            v = 0x112ba4b1;
        } else {
            v = 0;
        }
        break;
    default:
        break;
    }
    return v;
}

static void nano6_dsi_write(void *opaque, hwaddr off, uint64_t val,
                            unsigned size)
{
    Nano6MachineState *s = opaque;
    uint32_t v = val;

    if (unlikely(!s->osos_patched)) {
        nano6_try_patch_osos(s);
    }
    if (off + size <= sizeof(s->dsi_regs)) {
        if (off == 0x2c) {
            s->dsi_regs[off / 4] &= ~v;
        } else if (off == 0x44) {
            s->dsi_regs[off / 4] = (v | (1u << 22) | (1u << 20)) &
                                   ~(1u << 21);
        } else if (off == 0x34) {
            uint32_t type = v & 0x3f;
            uint32_t len = (v >> 8) & 0xffff;

            s->dsi_regs[off / 4] = v;
            if (type == 0x06 && len == 0xa1) {
                s->dsi_rx_words = 2;
                s->dsi_regs[0x2c / 4] |= 1u << 18;
            }
        } else {
            s->dsi_regs[off / 4] = v;
            if (off == 0x4c || off == 0x50) {
                s->dsi_regs[0x2c / 4] |= 0x80000000u;
            }
        }
        nano6_dsi_norm(s);
    }
}

static const MemoryRegionOps nano6_dsi_ops = {
    .read = nano6_dsi_read,
    .write = nano6_dsi_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
};

static void nano6_unm_add(Nano6MachineState *s, uint64_t addr, unsigned size,
                          bool wr, uint32_t val)
{
    uint32_t pc = nano6_cur_pc();
    int i;

    for (i = 0; i < s->unm_n; i++) {
        if (s->unm_log[i].addr == addr && s->unm_log[i].wr == wr) {
            s->unm_log[i].count++;
            s->unm_log[i].val = val;
            return;
        }
    }
    if (s->unm_n < (int)G_N_ELEMENTS(s->unm_log)) {
        s->unm_log[s->unm_n].addr = addr;
        s->unm_log[s->unm_n].pc = pc;
        s->unm_log[s->unm_n].count = 1;
        s->unm_log[s->unm_n].val = val;
        s->unm_log[s->unm_n].wr = wr;
        s->unm_log[s->unm_n].size = size;
        s->unm_n++;
    }
}

static uint64_t nano6_unm_read(void *opaque, hwaddr addr, unsigned size)
{
    Nano6MachineState *s = opaque;
    nano6_unm_add(s, addr, size, false, 0);
    return 0;
}

static void nano6_unm_write(void *opaque, hwaddr addr, uint64_t val,
                            unsigned size)
{
    Nano6MachineState *s = opaque;
    nano6_unm_add(s, addr, size, true, (uint32_t)val);
}

static const MemoryRegionOps nano6_unm_ops = {
    .read = nano6_unm_read,
    .write = nano6_unm_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
};

static uint64_t nano6_trap_read(void *opaque, hwaddr off, unsigned size)
{
    return 0;
}

static void nano6_trap_write(void *opaque, hwaddr off, uint64_t val,
                             unsigned size)
{
    CPUARMState *env = current_cpu ? &ARM_CPU(current_cpu)->env : NULL;

    if (!env) {
        return;
    }
    fprintf(stderr, "[nano6] TRAP write 0xbad0%04" PRIx64 " = 0x%08x "
            "pc=0x%08x lr=0x%08x sp=0x%08x cpsr=%08x "
            "r0=%08x r1=%08x r2=%08x r3=%08x\n",
            off, (uint32_t)val, env->regs[15], env->regs[14], env->regs[13],
            env->uncached_cpsr, env->regs[0], env->regs[1], env->regs[2],
            env->regs[3]);
}

static const MemoryRegionOps nano6_trap_ops = {
    .read = nano6_trap_read,
    .write = nano6_trap_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
};

bool nano6_lcd_te_waits;
bool nano6_lcd_te_idle;

#define N6_TE_PERIOD     16666667LL
#define N6_TE_GAP        11500000LL     /* > 10 ms drop threshold in osos TE ISR */
#define N6_TE_WAIT       (2 * N6_TE_PERIOD)
#define N6_TE_STILL      100000000LL
#define N6_TE_QUIET      15u
#define N6_TE_SOON       1500000LL
#define N6_TE_OTHERS     3000000LL
#define N6_TE_OTHERS_MAX 8000000LL

static void nano6_te_pulse(Nano6MachineState *s)
{
    int64_t now = nano7_now_ns();
    int64_t next;

    s->te_held = s->te_waiting = s->te_ready = nano6_lcd_te_idle = false;
    s->te_last_ns = now;
    nano7_gpio_low_until(s->te_pin, now + 1000000LL);
    s->te_quiet = s->te_sent ? 0 : s->te_quiet + 1;
    s->te_sent = false;
    if (nano6_lcd_is_on()) {
        int64_t period = N6_TE_PERIOD, rnext;

        if (now < s->te_beat ||
            now - s->te_beat >= (nano6_lcd_te_waits ? N6_TE_WAIT : period)) {
            s->te_beat = now;
        }
        if (nano7_lcd_refresh_in && nano7_lcd_refresh_in(&rnext, &period)) {
            int64_t at = s->te_beat + period;
            int64_t e = (at - (now + rnext + 2000000LL)) % period;
            e += e < 0 ? period : 0;
            s->te_beat = at - (e > period / 2 ? e - period : e);
        } else {
            s->te_beat += period;
        }
        next = MAX(s->te_beat, now + N6_TE_GAP);
    } else {
        s->te_beat = 0;
        next = now + N6_TE_STILL;
    }
    s->te_at = next;
    nano7_timer_mod(s->te_timer, next);
}

static void nano6_te_tick(void *opaque)
{
    Nano6MachineState *s = opaque;
    int64_t now = nano7_now_ns();

    if (nano6_lcd_is_on() && nano6_lcd_te_waits) {
        if (!s->te_waiting) {
            if (s->te_ready && now - s->te_ready_at < N6_TE_SOON) {
                nano7_timer_mod(s->te_timer, s->te_ready_at + N6_TE_SOON);
                return;
            }
            if (!s->te_ready && !s->te_held &&
                (s->te_sent || s->te_quiet >= N6_TE_QUIET)) {
                s->te_held = true;
                nano7_timer_mod(s->te_timer,
                                now + (s->te_sent ? N6_TE_WAIT : N6_TE_STILL));
                return;
            }
        }
        if (nano6_lcd_te_idle) {
            s->te_others = MIN(MAX(s->te_others * 2, N6_TE_OTHERS),
                               N6_TE_OTHERS_MAX);
        } else if ((s->te_waiting || s->te_ready) && first_cpu &&
                   !first_cpu->halted) {
            int64_t ref = s->te_waiting ? s->te_wait_at : s->te_ready_at;
            int64_t lim = ref + MAX(s->te_others, N6_TE_OTHERS);
            if (now < lim) {
                nano6_lcd_te_idle = true;
                nano7_timer_mod(s->te_timer, lim);
                return;
            }
        }
    }
    nano6_te_pulse(s);
}

void nano6_lcd_ready(void)
{
    Nano6MachineState *s = nano6_singleton;

    if (s) {
        int64_t now = nano7_now_ns();
        s->te_ready = true;
        s->te_ready_at = now;
        if (s->te_held) {
            int64_t t = MAX(now + N6_TE_SOON, s->te_last_ns + N6_TE_GAP);
            nano7_timer_mod(s->te_timer, t);
        }
    }
}

void nano6_lcd_waiting(void)
{
    Nano6MachineState *s = nano6_singleton;

    if (s) {
        int64_t now = nano7_now_ns();
        s->te_waiting = true;
        s->te_wait_at = now;
        s->te_others = MIN(MAX(s->te_others, N6_TE_OTHERS), N6_TE_OTHERS_MAX);
        if (now >= s->te_at && now >= s->te_last_ns + N6_TE_GAP) {
            nano6_lcd_te_idle = true;
            nano7_timer_mod(s->te_timer, now + s->te_others);
        }
    }
}

void nano6_lcd_idle(void)
{
    Nano6MachineState *s = nano6_singleton;

    if (s && nano6_lcd_te_idle &&
        nano7_now_ns() >= s->te_last_ns + N6_TE_GAP) {
        s->te_others = N6_TE_OTHERS;
        nano6_te_pulse(s);
    }
}

void nano6_te_on_present(void)
{
    Nano6MachineState *s = nano6_singleton;

    if (s) {
        s->te_sent = true;
    }
}

static void nano6_inj_tick(void *opaque)
{
    Nano6MachineState *s = opaque;
    int64_t now = nano7_now_ns();
    int64_t next;

    if (s->inj_level) {
        qemu_set_irq(s->vic_in[s->inj_irq], 0);
        s->inj_level = 0;
        next = (int64_t)MAX(s->inj_period_ms - s->inj_width_ms, 1) * 1000000LL;
    } else {
        qemu_set_irq(s->vic_in[s->inj_irq], 1);
        s->inj_level = 1;
        s->inj_pulses++;
        next = (int64_t)MAX(s->inj_width_ms, 1) * 1000000LL;
    }
    nano7_timer_mod(s->inj_timer, now + next);
}

static void nano6_heartbeat(void *opaque)
{
    Nano6MachineState *s = opaque;
    CPUARMState *env = &s->cpu->env;

    fprintf(stderr, "[nano6] hb t=%" PRIu64 "us pc=0x%08x unm=%d\n",
            nano6_usec(), env->regs[15], s->unm_n);
    timer_mod(s->heartbeat,
              qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL) + NANOSECONDS_PER_SECOND);
}

/* ------------------------------------------------------------------ *
 * VMState for nano6 SoC state
 */
static const VMStateDescription vmstate_nano6_tmr_chan = {
    .name = "nano6-tmr-chan",
    .version_id = 1,
    .minimum_version_id = 1,
    .fields = (const VMStateField[]) {
        VMSTATE_UINT32(con, Nano6TmrChan),
        VMSTATE_UINT32(cmd, Nano6TmrChan),
        VMSTATE_UINT32(data0, Nano6TmrChan),
        VMSTATE_UINT32(data1, Nano6TmrChan),
        VMSTATE_UINT32(pre, Nano6TmrChan),
        VMSTATE_INT64(start_ns, Nano6TmrChan),
        VMSTATE_TIMER_PTR(timer, Nano6TmrChan),
        VMSTATE_END_OF_LIST()
    }
};

static int nano6_soc_pre_save(void *opaque)
{
    Nano6MachineState *s = opaque;

    if (s->cpu) {
        s->saved_dacr_s = s->cpu->env.cp15.dacr_s;
        s->saved_dacr_ns = s->cpu->env.cp15.dacr_ns;
    }
    return 0;
}

static int nano6_soc_post_load(void *opaque, int version_id)
{
    Nano6MachineState *s = opaque;

    s->usb_out_data = NULL;
    if (s->cpu) {
        /* QEMU 8.2.7 arm1176 defines DACR with CP_ANY wildcards in
         * not_v8_cp_reginfo[], so vmstate_arm_cpu omits dacr_s/dacr_ns. */
        s->cpu->env.cp15.dacr_s = s->saved_dacr_s;
        s->cpu->env.cp15.dacr_ns = s->saved_dacr_ns;
        tlb_flush(CPU(s->cpu));
    }
    nano6_dsi_norm(s);
    s->te_beat = s->te_at = s->te_last_ns = 0;
    s->te_others = N6_TE_OTHERS;
    s->te_quiet = 0;
    s->te_ready = s->te_waiting = s->te_held = s->te_sent = false;
    nano6_lcd_te_idle = false;
    nano6_tmr_update(s);
    nano6_usb_irq(s);
    return 0;
}

static const VMStateDescription vmstate_nano6_soc = {
    .name = "nano6-soc",
    .version_id = 1,
    .minimum_version_id = 1,
    .pre_save = nano6_soc_pre_save,
    .post_load = nano6_soc_post_load,
    .fields = (const VMStateField[]) {
        VMSTATE_BOOL(osos_patched, Nano6MachineState),
        VMSTATE_UINT32(saved_dacr_s, Nano6MachineState),
        VMSTATE_UINT32(saved_dacr_ns, Nano6MachineState),
        VMSTATE_UINT32_ARRAY(clk_regs, Nano6MachineState, 0x1000 / 4),
        VMSTATE_UINT32_ARRAY(tmr_regs, Nano6MachineState, 0x1000 / 4),
        VMSTATE_STRUCT_ARRAY(tmr_ch, Nano6MachineState, 8, 1,
                             vmstate_nano6_tmr_chan, Nano6TmrChan),
        VMSTATE_UINT32(tmr_tstat, Nano6MachineState),
        VMSTATE_UINT32_ARRAY(dsi_regs, Nano6MachineState, 0x1000 / 4),
        VMSTATE_UINT8(dsi_rx_words, Nano6MachineState),
        VMSTATE_BOOL(rng_armed, Nano6MachineState),
        VMSTATE_UINT32_2DARRAY(blk_regs, Nano6MachineState, 6, 0x1000 / 4),
        VMSTATE_UINT32_ARRAY(usb_regs, Nano6MachineState, 0x1000 / 4),
        VMSTATE_UINT32(usb_gintsts, Nano6MachineState),
        VMSTATE_UINT32(usb_gotgint, Nano6MachineState),
        VMSTATE_UINT32(usb_diepint0, Nano6MachineState),
        VMSTATE_UINT32(usb_doepint0, Nano6MachineState),
        VMSTATE_INT32(usb_host, Nano6MachineState),
        VMSTATE_INT32(usb_req, Nano6MachineState),
        VMSTATE_UINT32(usb_in_left, Nano6MachineState),
        VMSTATE_UINT32(usb_out_off, Nano6MachineState),
        VMSTATE_UINT32(usb_out_left, Nano6MachineState),
        VMSTATE_TIMER_PTR(usb_timer, Nano6MachineState),
        VMSTATE_TIMER_PTR(te_timer, Nano6MachineState),
        VMSTATE_END_OF_LIST()
    }
};

/* ------------------------------------------------------------------ *
 * Save / Load State (crash-safe slot0 with LZ4 RAM + sparse NAND overlay)
 */
static void n6_slot_remove(const char *dir)
{
    GDir *d = g_dir_open(dir, 0, NULL);
    const char *name;

    if (!d) {
        return;
    }
    while ((name = g_dir_read_name(d))) {
        g_autofree char *f = g_build_filename(dir, name, NULL);
        unlink(f);
    }
    g_dir_close(d);
    rmdir(dir);
}

static bool n6_sync_path(const char *path)
{
    int fd = open(path, O_RDONLY);
    bool ok;

    if (fd < 0) {
        return false;
    }
#ifdef F_FULLFSYNC
    ok = fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0;
#else
    ok = fsync(fd) == 0;
#endif
    close(fd);
    return ok;
}

static bool n6_slot_commit(const char *dir)
{
    g_autofree char *fresh = g_strconcat(dir, ".new", NULL);
    g_autofree char *old = g_strconcat(dir, ".old", NULL);
    GDir *d = g_dir_open(fresh, 0, NULL);
    const char *name;
    bool ok = d != NULL;

    while (ok && (name = g_dir_read_name(d))) {
        g_autofree char *f = g_build_filename(fresh, name, NULL);
        ok = n6_sync_path(f);
    }
    if (d) {
        g_dir_close(d);
    }
    if (!ok) {
        return false;
    }
    n6_slot_remove(old);
    if (rename(dir, old) < 0 && errno != ENOENT) {
        return false;
    }
    if (rename(fresh, dir) < 0) {
        rename(old, dir);
        return false;
    }
    n6_slot_remove(old);
    return true;
}

static void n6_slot_recover(const char *dir)
{
    g_autofree char *fresh = g_strconcat(dir, ".new", NULL);
    g_autofree char *old = g_strconcat(dir, ".old", NULL);

    if (!g_file_test(dir, G_FILE_TEST_EXISTS) &&
        g_file_test(old, G_FILE_TEST_EXISTS)) {
        bool ok = rename(fresh, dir) == 0 || rename(old, dir) == 0;
        fprintf(stderr, "[nano6-state] %s: interrupted save %s\n", dir,
                ok ? "finished" : "NOT recovered");
    }
}

static void n6_set_paused(Nano6MachineState *s, bool on)
{
    if (on) {
        pause_all_vcpus();
        qemu_clock_enable(QEMU_CLOCK_VIRTUAL, true);
        nano7_clock_set_speed(0);
    } else {
        nano7_clock_set_speed(s->ff_speed);
        resume_all_vcpus();
    }
    s->paused = on;
    nano6_lcd_set_status(s->paused, s->ff_speed, nano7_i2s_muted(), false);
}

static bool n6_save_state(Nano6MachineState *s, const char *slot,
                          bool pause_after)
{
    const char *base = (s->state_dir && *s->state_dir) ? s->state_dir : "state";
    g_autofree char *final = g_build_filename(base, slot, NULL);
    g_autofree char *dir = g_strconcat(final, ".new", NULL);
    g_autofree char *dram_f = g_build_filename(dir, "ram-dram.bin", NULL);
    g_autofree char *iram_f = g_build_filename(dir, "ram-iram.bin", NULL);
    g_autofree char *dev_f = g_build_filename(dir, "devices.vmstate", NULL);
    g_autofree char *nand_f = g_build_filename(dir, "nand.n6ov", NULL);
    bool running = runstate_is_running();
    bool ok = true;
    Error *err = NULL;
    int64_t t0 = g_get_monotonic_time();

    n6_slot_recover(final);
    n6_slot_remove(dir);
    if (g_mkdir_with_parents(dir, 0755) < 0) {
        fprintf(stderr, "[nano6-state] cannot create %s\n", dir);
        return false;
    }
    vm_stop(RUN_STATE_SAVE_VM);
    n7lz_stop = NULL;
    ok = n7lz_save(dram_f, memory_region_get_ram_ptr(&s->dram),
                   memory_region_size(&s->dram));
    if (ok) {
        ok = n7lz_save(iram_f, memory_region_get_ram_ptr(&s->iram),
                       memory_region_size(&s->iram));
    }
    if (ok) {
        qmp_xen_save_devices_state(dev_f, true, false, &err);
        if (err) {
            error_report_err(err);
            ok = false;
        }
    }
    if (ok) {
        ok = nano6_fmss_save_overlay(nand_f);
    }
    ok = ok && n6_slot_commit(final);
    if (!ok) {
        n6_slot_remove(dir);
    }
    if (pause_after) {
        vm_stop(RUN_STATE_PAUSED);
    } else if (running) {
        vm_start();
        if (s->paused) {
            n6_set_paused(s, true);
        }
    }
    if (ok) {
        nano6_lcd_set_status(s->paused, s->ff_speed, nano7_i2s_muted(), true);
    }
    fprintf(stderr, "[nano6-state] save '%s' -> %s: %s (%.0f ms)\n", slot,
            final, ok ? "ok" : "FAILED", (g_get_monotonic_time() - t0) / 1e3);
    return ok;
}

static bool n6_load_devices(const char *path)
{
    Error *err = NULL;
    QIOChannelFile *ioc = qio_channel_file_new_path(path, O_RDONLY, 0, &err);
    QEMUFile *f;
    int ret;

    if (!ioc) {
        error_report_err(err);
        return false;
    }
    f = qemu_file_new_input(QIO_CHANNEL(ioc));
    object_unref(OBJECT(ioc));
    ret = qemu_loadvm_state(f);
    qemu_loadvm_state_cleanup();
    qemu_fclose(f);
    if (ret < 0) {
        fprintf(stderr, "[nano6-state] device state %s: load failed (%d)\n",
                path, ret);
    }
    return ret >= 0;
}

static bool n6_load_state(Nano6MachineState *s, const char *slot)
{
    const char *base = (s->state_dir && *s->state_dir) ? s->state_dir : "state";
    g_autofree char *dir = g_build_filename(base, slot, NULL);
    g_autofree char *dram_f = g_build_filename(dir, "ram-dram.bin", NULL);
    g_autofree char *iram_f = g_build_filename(dir, "ram-iram.bin", NULL);
    g_autofree char *dev_f = g_build_filename(dir, "devices.vmstate", NULL);
    g_autofree char *nand_f = g_build_filename(dir, "nand.n6ov", NULL);
    int64_t v_before, delta, t0 = g_get_monotonic_time();
    bool ok = true;

    n6_slot_recover(dir);
    if (!g_file_test(dev_f, G_FILE_TEST_EXISTS)) {
        fprintf(stderr, "[nano6-state] no saved state '%s' (%s)\n", slot, dir);
        if (first_cpu) {
            first_cpu->halted = 0;
            qemu_cpu_kick(first_cpu);
        }
        return false;
    }

    vm_stop(RUN_STATE_RESTORE_VM);
    v_before = qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL);
    ok = n7lz_load(dram_f, memory_region_get_ram_ptr(&s->dram),
                   memory_region_size(&s->dram)) == 1;
    if (ok) {
        ok = n7lz_load(iram_f, memory_region_get_ram_ptr(&s->iram),
                       memory_region_size(&s->iram)) == 1;
    }
    if (ok) {
        ok = nano6_fmss_load_overlay(nand_f);
    }
    if (ok) {
        object_property_set_bool(OBJECT(migrate_get_current()),
                                 "send-configuration", false, &error_abort);
        ok = n6_load_devices(dev_f);
    }
    if (first_cpu) {
        tb_flush(first_cpu);
    }
    if (ok) {
        delta = v_before - qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL);
        seqlock_write_lock(&timers_state.vm_clock_seqlock,
                           &timers_state.vm_clock_lock);
        timers_state.cpu_clock_offset += delta;
        seqlock_write_unlock(&timers_state.vm_clock_seqlock,
                             &timers_state.vm_clock_lock);
        nano7_clock_after_load(delta);
        nano6_lcd_refresh();
        s->loaded_state = true;
        s->load_failed = false;
        vm_start();
        if (s->paused) {
            n6_set_paused(s, true);
        }
        nano6_lcd_set_status(s->paused, s->ff_speed, nano7_i2s_muted(), true);
    } else {
        s->load_failed = true;
    }
    fprintf(stderr, "[nano6-state] load '%s' <- %s: %s (%.0f ms)\n", slot,
            dir, ok ? "ok" : "FAILED", (g_get_monotonic_time() - t0) / 1e3);
    return ok;
}

static void n6_bh_fn(void *opaque)
{
    Nano6MachineState *s = opaque;
    Nano6Action act = s->pending;

    s->pending = N6_ACT_NONE;
    switch (act) {
    case N6_ACT_MANUAL_SAVE:
    case N6_ACT_MANUAL_LOAD:
        nano6_checkpoint(act == N6_ACT_MANUAL_LOAD);
        break;
    case N6_ACT_SAVE:
        n6_save_state(s, "slot0", false);
        break;
    case N6_ACT_LOAD:
        n6_load_state(s, "slot0");
        break;
    case N6_ACT_RESET:
        qemu_system_reset_request(SHUTDOWN_CAUSE_GUEST_RESET);
        break;
    case N6_ACT_PAUSE:
        if (runstate_is_running()) {
            n6_set_paused(s, !s->paused);
            fprintf(stderr, "[nano6] %s\n", s->paused ? "paused" : "resumed");
        }
        break;
    default:
        break;
    }
}

static void n6_request(Nano6MachineState *s, Nano6Action act)
{
    s->pending = act;
    qemu_bh_schedule(s->bh);
}

void nano6_save_state_async(void)
{
    if (nano6_singleton) {
        n6_request(nano6_singleton, N6_ACT_SAVE);
    }
}

bool nano6_save_state_sync(bool pause_after)
{
    if (!nano6_singleton) {
        return false;
    }
    return n6_save_state(nano6_singleton, "slot0", pause_after);
}

bool nano6_checkpoint(bool load)
{
    Nano6MachineState *s = nano6_singleton;
    if (!s || s->pending != N6_ACT_NONE || !runstate_is_running()) {
        return false;
    }
    return load ? n6_load_state(s, "manual") : n6_save_state(s, "manual", false);
}

bool nano6_hot_reboot(bool reload_volume, bool try_warm_load)
{
    Nano6MachineState *s = nano6_singleton;
    const char *dfu_env;
    const char *state_env;

    if (!s) {
        return false;
    }
    if (!reload_volume && (s->osos_patched || s->loaded_state) &&
        !s->load_failed) {
        n6_save_state(s, "slot0", false);
    }
    dfu_env = getenv("NANO6_DFU_IMAGE");
    if (dfu_env && *dfu_env) {
        g_free(s->dfu_image);
        s->dfu_image = g_strdup(dfu_env);
    }
    nano6_usb_build_script(s);

    state_env = getenv("NANO6_STATE_DIR");
    if (state_env && *state_env) {
        g_free(s->state_dir);
        s->state_dir = g_strdup(state_env);
        g_mkdir_with_parents(s->state_dir, 0755);
    }

    if (reload_volume) {
        if (!nano6_fmss_reload_volume()) {
            return false;
        }
    }

    if (try_warm_load && !reload_volume && s->state_dir && *s->state_dir) {
        g_autofree char *dev_f = g_build_filename(s->state_dir, "slot0",
                                                  "devices.vmstate", NULL);
        if (g_file_test(dev_f, G_FILE_TEST_EXISTS)) {
            if (n6_load_state(s, "slot0")) {
                return true;
            }
        }
    }

    s->loaded_state = false;
    s->load_failed = false;
    s->osos_patched = false;
    s->paused = false;
    if (!runstate_is_running()) {
        vm_start();
    }
    qemu_system_reset_request(SHUTDOWN_CAUSE_GUEST_RESET);
    return true;
}

void nano6_load_state_async(void)
{
    if (nano6_singleton) {
        n6_request(nano6_singleton, N6_ACT_LOAD);
    }
}

static void n6_vm_state(void *opaque, bool running, RunState state)
{
    Nano6MachineState *s = opaque;
    static bool env_checked;

    if (running && !env_checked && getenv("NANO6_LOAD_STATE")) {
        const char *base = (s->state_dir && *s->state_dir) ?
                           s->state_dir : "state";
        g_autofree char *dev_f = g_build_filename(base, "slot0",
                                                  "devices.vmstate", NULL);
        env_checked = true;
        if (g_file_test(dev_f, G_FILE_TEST_EXISTS)) {
            if (first_cpu) {
                first_cpu->halted = 1;
            }
            n6_request(s, N6_ACT_LOAD);
        }
    }
}

static void n6_save_on_exit(Notifier *n, void *data)
{
    Nano6MachineState *s = nano6_singleton;
    ShutdownCause cause = *(ShutdownCause *)data;

    if (!s) {
        return;
    }
    if (cause == SHUTDOWN_CAUSE_HOST_SIGNAL ||
        cause == SHUTDOWN_CAUSE_HOST_QMP_QUIT ||
        cause == SHUTDOWN_CAUSE_HOST_UI) {
        if ((s->osos_patched || s->loaded_state) && !s->load_failed &&
            s->pending != N6_ACT_LOAD) {
            n6_save_state(s, "slot0", false);
        }
    }
}
static Notifier n6_exit_notifier = { .notify = n6_save_on_exit };

static void n6_key_event(DeviceState *dev, QemuConsole *src, InputEvent *evt)
{
    Nano6MachineState *s = nano6_singleton;
    InputKeyEvent *key = evt->u.key.data;
    int qcode = qemu_input_key_value_to_qcode(key->key);

    if (!s || qcode < 0 || qcode >= Q_KEY_CODE__MAX) {
        return;
    }
    if (nano6_pmu_key(qcode, key->down)) {
        return;
    }
    if (qcode == Q_KEY_CODE_TAB) {
        if (!s->paused) {
            nano7_clock_set_speed(key->down ? 4 : s->ff_speed);
            nano6_lcd_set_status(s->paused, nano7_clock_speed(),
                                 nano7_i2s_muted(), false);
        }
        return;
    }
    if (!key->down) {
        return;
    }
    switch (qcode) {
    case Q_KEY_CODE_F1:
        n6_request(s, N6_ACT_RESET);
        break;
    case Q_KEY_CODE_F13:
    case Q_KEY_CODE_F14:
        n6_request(s, qcode == Q_KEY_CODE_F13 ? N6_ACT_MANUAL_SAVE : N6_ACT_MANUAL_LOAD);
        break;
    case Q_KEY_CODE_F2:
        n6_request(s, N6_ACT_SAVE);
        break;
    case Q_KEY_CODE_F4:
        n6_request(s, N6_ACT_LOAD);
        break;
    case Q_KEY_CODE_F5:
    case Q_KEY_CODE_PAUSE:
        n6_request(s, N6_ACT_PAUSE);
        break;
    case Q_KEY_CODE_F6:
        s->ff_speed = s->ff_speed >= 4 ? 1 : s->ff_speed * 2;
        if (!s->paused) {
            nano7_clock_set_speed(s->ff_speed);
        }
        nano6_lcd_set_status(s->paused, s->ff_speed, nano7_i2s_muted(), false);
        fprintf(stderr, "[nano6] speed %dx\n", s->ff_speed);
        break;
    case Q_KEY_CODE_F8:
        nano7_i2s_set_mute(!nano7_i2s_muted());
        nano6_lcd_set_status(s->paused, s->ff_speed, nano7_i2s_muted(), false);
        break;
    case Q_KEY_CODE_F11:
        nano7_power_cycle_profile();
        nano6_lcd_set_status(s->paused, s->ff_speed, nano7_i2s_muted(), false);
        break;
    default:
        break;
    }
}

static const QemuInputHandler n6_key_handler = {
    .name  = "nano6 keys",
    .mask  = INPUT_EVENT_MASK_KEY,
    .event = n6_key_event,
};

/* ------------------------------------------------------------------ *
 * Reset & VROM
 */
static void nano6_cpu_reset(void *opaque)
{
    Nano6MachineState *s = opaque;
    CPUState *cs = CPU(s->cpu);
    CPUARMState *env = &s->cpu->env;

    cpu_reset(cs);
    cpu_set_pc(cs, s->entry);
    arm_rebuild_hflags(env);
    info_report("nano6: reset, PC=0x%08" PRIx64, s->entry);
}

static void nano6_reset(void *opaque)
{
    Nano6MachineState *s = opaque;
    int i;

    s->osos_patched = false;
    for (i = 0; i < 8; i++) {
        Nano6TmrChan *c = &s->tmr_ch[i];
        timer_del(c->timer);
        c->con = c->cmd = c->data0 = c->data1 = c->pre = 0;
        c->start_ns = 0;
    }
    memset(s->tmr_regs, 0, sizeof(s->tmr_regs));
    s->tmr_tstat = 0;
    nano6_tmr_update(s);

    timer_del(s->usb_timer);
    memset(s->usb_regs, 0, sizeof(s->usb_regs));
    s->usb_gintsts = 0;
    s->usb_gotgint = 0;
    s->usb_diepint0 = 0;
    s->usb_doepint0 = 0;
    s->usb_host = H_IDLE;
    s->usb_req = 0;
    s->usb_arm_unread = false;
    s->usb_arm_host = H_IDLE;
    s->usb_arm_req = 0;
    s->usb_in_left = 0;
    s->usb_out_off = 0;
    s->usb_out_left = 0;
    s->usb_out_data = NULL;
    nano6_usb_irq(s);

    memset(s->clk_regs, 0, sizeof(s->clk_regs));
    memset(s->dsi_regs, 0, sizeof(s->dsi_regs));
    nano6_dsi_norm(s);
    s->dsi_rx_words = 0;
    s->te_beat = s->te_at = s->te_last_ns = 0;
    s->te_others = N6_TE_OTHERS;
    s->te_quiet = 0;
    s->te_ready = s->te_waiting = s->te_held = s->te_sent = false;
    nano6_lcd_te_idle = false;
    memset(s->blk_regs, 0, sizeof(s->blk_regs));

    nano6_sha_reset(s);
    nano6_lcd_reset();
    nano6_aux_reset();
    nano7_adsp_reset();
    nano7_vic_reset();
    nano7_pl080_reset();
    if (s->cpu) {
        tb_flush(CPU(s->cpu));
    }
    if (s->te_timer) {
        nano7_timer_mod(s->te_timer, nano7_now_ns() + 20000000LL);
    }
    info_report("nano6: peripheral reset (NAND page store kept)");
}

static const uint32_t nano6_memcpy_cave[] = {
    0xe92d4030, 0xe3520000, 0x0a00000c, 0xe1500001,
    0x3a000006, 0xe0813002, 0xe0804002, 0xe5735001,
    0xe5645001, 0xe2522001, 0x1afffffb, 0xea000003,
    0xe4d15001, 0xe4c05001, 0xe2522001, 0x1afffffb,
    0xe3a00000, 0xe8bd8030,
};
#define NANO6_CAVE_ADDR 0x20030000u

static void nano6_patch_bootrom(uint8_t *buf, gsize len)
{
    int i;

    if (len < 0x6000) {
        warn_report("nano6: bootrom too small to patch (%" G_GSIZE_FORMAT
                    " bytes)", len);
        return;
    }
    stl_le_p(buf + 0x630, 0xe3a00001);
    stl_le_p(buf + 0x634, 0xe12fff1e);
    stl_le_p(buf + 0x54e4, 0xe3a00001);
    stl_le_p(buf + 0x54e8, 0xe12fff1e);
    stl_le_p(buf + 0x8f4, 0xe59ff000);
    stl_le_p(buf + 0x8f8, 0);
    stl_le_p(buf + 0x8fc, NANO6_CAVE_ADDR);
    for (i = 0; i < (int)G_N_ELEMENTS(nano6_memcpy_cave); i++) {
        stl_le_p(buf + 0x30000 + i * 4, nano6_memcpy_cave[i]);
    }
    info_report("nano6: bootrom patched (verify @0x20000630 & 0x200054e4, "
                "DMA copy @0x200008f4 -> 0x%x)", NANO6_CAVE_ADDR);
}

static void nano6_load_vrom(Nano6MachineState *s)
{
    uint8_t *buf = g_malloc(NANO6_VROM_SIZE);
    gchar *data = NULL;
    gsize len = 0;
    int i;

    for (i = 0; i < NANO6_VROM_SIZE; i += 4) {
        stl_le_p(buf + i, NANO6_STUB_INSN);
    }
    if (s->bootrom && *s->bootrom) {
        if (g_file_get_contents(s->bootrom, &data, &len, NULL)) {
            memcpy(buf, data, MIN(len, (gsize)NANO6_VROM_SIZE));
            if (!s->no_patch) {
                nano6_patch_bootrom(buf, MIN(len, (gsize)NANO6_VROM_SIZE));
            }
            g_free(data);
            info_report("nano6: bootrom '%s' (%" G_GSIZE_FORMAT
                        " bytes) at 0x%08x", s->bootrom, len, NANO6_VROM_BASE);
        } else {
            warn_report("nano6: cannot read bootrom '%s', using loop stub",
                        s->bootrom);
        }
    }

    memory_region_init_ram_ptr(&s->vrom, NULL, "nano6.vrom",
                               NANO6_VROM_SIZE, buf);
    memory_region_set_readonly(&s->vrom, true);
    memory_region_add_subregion(get_system_memory(), NANO6_VROM_BASE,
                                &s->vrom);
}

static bool env_enabled_default_on(const char *name)
{
    const char *e = getenv(name);
    return !(e && e[0] == '0' && e[1] == '\0');
}

static void nano6_init(MachineState *machine)
{
    Nano6MachineState *s = NANO6_MACHINE(machine);
    MemoryRegion *sysmem = get_system_memory();
    const char *audio_out = (s->audio_out && *s->audio_out) ?
                            s->audio_out : getenv("NANO6_AUDIO_OUT");
    const char *audiodev = (s->audiodev && *s->audiodev) ?
                           s->audiodev : getenv("NANO6_AUDIODEV");
    QemuInputHandlerState *hs;

    nano6_singleton = s;
    s->no_patch = getenv("NANO6_NO_PATCH") != NULL;
    s->ff_speed = 1;
    if (!s->state_dir) {
        const char *sd = getenv("NANO6_STATE_DIR");
        s->state_dir = g_strdup((sd && *sd) ? sd : "state");
    }
    if (!s->screens_dir) {
        s->screens_dir = g_strdup("screens");
    }

    /* Register nano7_clock VMState early in fixed order */
    nano7_clock_set_speed(1);

    memory_region_init_ram(&s->dram, NULL, "nano6.dram",
                           NANO6_DRAM_SIZE, &error_fatal);
    memory_region_add_subregion(sysmem, NANO6_DRAM_BASE, &s->dram);

    memory_region_init_ram(&s->iram, NULL, "nano6.iram",
                           NANO6_IRAM_SIZE, &error_fatal);
    memory_region_add_subregion(sysmem, NANO6_IRAM_BASE, &s->iram);

    nano6_load_vrom(s);

    memory_region_init_alias(&s->vec, NULL, "nano6.vec", &s->vrom, 0, 0x1000);
    memory_region_add_subregion_overlap(sysmem, 0, &s->vec, 1);

    trace_mmio = getenv("NANO6_TRACE_MMIO") != NULL;
    memory_region_init_io(&s->clk, NULL, &nano6_clk_ops, s, "nano6.clk", 0x1000);
    memory_region_add_subregion(sysmem, 0x3C500000, &s->clk);

    for (int n = 0; n < 8; n++) {
        s->tmr_ch[n].s = s;
        s->tmr_ch[n].n = n;
        s->tmr_ch[n].timer = timer_new_ns(QEMU_CLOCK_VIRTUAL,
                                          nano6_tmr_expire, &s->tmr_ch[n]);
        nano7_clock_track(nano7_clock_vcpu(s->tmr_ch[n].timer), true);
    }
    memory_region_init_io(&s->tmr, NULL, &nano6_tmr_ops, s, "nano6.tmr", 0x1000);
    memory_region_add_subregion(sysmem, 0x3C700000, &s->tmr);
    memory_region_init_io(&s->dsi, NULL, &nano6_dsi_ops, s, "nano6.dsi", 0x1000);
    memory_region_add_subregion(sysmem, 0x3D800000, &s->dsi);
    memory_region_init_io(&s->rng, NULL, &nano6_rng_ops, s, "nano6.rng", 0x1000);
    memory_region_add_subregion(sysmem, 0x3C100000, &s->rng);

    memory_region_init_io(&s->unm, NULL, &nano6_unm_ops, s, "nano6.unm",
                          0x02000000);
    memory_region_add_subregion_overlap(sysmem, 0x38000000, &s->unm, -1);
    memory_region_init_io(&s->trap, NULL, &nano6_trap_ops, s, "nano6.trap",
                          0x10000);
    memory_region_add_subregion(sysmem, 0xbad00000, &s->trap);

    if (getenv("NANO6_HEARTBEAT")) {
        s->heartbeat = timer_new_ns(QEMU_CLOCK_VIRTUAL, nano6_heartbeat, s);
        timer_mod(s->heartbeat,
                  qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL) + NANOSECONDS_PER_SECOND);
    }

    {
        static const uint32_t bases[6] = { 0x39700000, 0x3CF00000,
                                           0x3E700000, 0x38C00000, 0x3C400000,
                                           0x3D700000 };
        static struct Nano6Blk b[6];
        for (int i = 0; i < 6; i++) {
            s->blk_base[i] = bases[i];
            b[i].s = s;
            b[i].idx = i;
            memory_region_init_io(&s->blk[i], NULL, &nano6_blk_ops, &b[i],
                                  "nano6.blk", 0x1000);
            memory_region_add_subregion(sysmem, bases[i], &s->blk[i]);
        }
    }

    s->sha_buf = g_malloc0(NANO6_SHA_BUF_SIZE);
    nano6_sha_reset(s);
    memory_region_init_io(&s->sha, NULL, &nano6_sha_ops, s, "nano6.sha1",
                          0x100);
    memory_region_add_subregion(sysmem, 0x38000000, &s->sha);

    s->cpu = ARM_CPU(object_new(machine->cpu_type));
    qdev_realize(DEVICE(s->cpu), NULL, &error_fatal);
    qemu_register_reset(nano6_cpu_reset, s);
    qemu_register_reset(nano6_reset, s);

    s->vic_in = nano7_vic_attach(sysmem, 0x38E00000,
                                 qdev_get_gpio_in(DEVICE(s->cpu), ARM_CPU_IRQ),
                                 qdev_get_gpio_in(DEVICE(s->cpu), ARM_CPU_FIQ));

    /* GPIO + active-low IRQ lines + 60 Hz panel TE on GPIO 15 are on by default */
    s->te_timer = timer_new_ns(QEMU_CLOCK_VIRTUAL, nano6_te_tick, s);
    nano7_clock_track(s->te_timer, true);
    if (env_enabled_default_on("NANO6_GPIO")) {
        const char *tp = getenv("NANO6_TE_PIN");

        s->te_pin = (tp && *tp) ? atoi(tp) : 15;
        nano7_gpio_attach(sysmem, s->vic_in);
        nano7_gpio_model_pin(s->te_pin, 1);
        if (!getenv("NANO6_NO_IRQ_IDLE_HIGH")) {
            nano7_gpio_model_pin(0x4f, 1);
            nano7_gpio_model_pin(0x55, 1);
            nano7_gpio_model_pin(0x56, 1);
        }
        if (env_enabled_default_on("NANO6_TE")) {
            nano7_timer_mod(s->te_timer, nano7_now_ns() + 20000000LL);
        }
    }

    s->tmr_irq = s->vic_in[NANO6_IRQ_TIMER];

    s->inj_irq = -1;
    {
        const char *e = getenv("NANO6_INJECT_IRQ");
        if (e && *e) {
            int irq = -1, start_s = 24, period_ms = 1000, width_ms = 5;
            if (sscanf(e, "%d,%d,%d,%d", &irq, &start_s, &period_ms,
                       &width_ms) >= 1 && irq >= 0 && irq < 64) {
                s->inj_irq = irq;
                s->inj_period_ms = period_ms;
                s->inj_width_ms = width_ms;
                s->inj_timer = timer_new_ns(QEMU_CLOCK_VIRTUAL,
                                            nano6_inj_tick, s);
                nano7_clock_track(s->inj_timer, true);
                nano7_timer_mod(s->inj_timer,
                                nano7_now_ns() +
                                (int64_t)start_s * 1000000000LL);
            }
        }
    }

    trace_usb = getenv("NANO6_USB_LOG") != NULL;
    memory_region_init_io(&s->usb, NULL, &nano6_usb_ops, s, "nano6.usb",
                          0x1000);
    memory_region_add_subregion(sysmem, 0x38400000, &s->usb);
    s->usb_timer = timer_new_ns(QEMU_CLOCK_VIRTUAL, nano6_usb_host_step, s);
    nano7_clock_track(s->usb_timer, true);
    nano6_usb_build_script(s);

    vmstate_register_any(NULL, &vmstate_nano6_soc, s);

    /* Clock profiles & thermal model (drives MBX GPU clock & PMU die temp) */
    nano7_power_init();

    /* Peripherals */
    nano6_i2c_attach_rtc(sysmem, 0x3C600000, s->vic_in[21], s->rtc);
    /* the link with the iOS app (nano6_link.c) */
    nano6_link_init();
    nano6_fmss_attach_path(sysmem, 0x38A00000, s->vic_in[NANO6_IRQ_FMSS],
                           s->nand_store);
    nano6_chipid_attach(sysmem, 0x3D100000);
    nano6_dma_attach(sysmem, 0x38200000, s->vic_in[NANO7_IRQ_DMA1]);
    nano6_i2s_attach(sysmem, 0x3ca00000, audio_out, audiodev);
    nano7_pl080_attach(sysmem, 0x38800000, s->vic_in[29]);
    nano7_disp_attach(sysmem, 0x39000000, s->vic_in[NANO7_IRQ_DISP]);
    {
        const char *e = getenv("NANO6_MBX_W5_SYNC_400");
        bool w5_400 = !(e && e[0] == '0' && e[1] == '\0');
        nano7_mbx_attach_nano6(sysmem, s->vic_in[NANO7_IRQ_MBX], w5_400);
    }
    nano6_lcd_attach(sysmem, 0x38300000);
    nano6_disp_lcd_attach_shm(sysmem, 0x38900000, s->fb_shm);
    nano7_adsp_attach_mbox(sysmem, 0x38500000, s->vic_in[NANO7_IRQ_ADSP],
                           0x22020000u);
    nano6_aux_attach(sysmem, 0x38501000);
    nano6_touch_attach(sysmem, 0x3D200000, s->vic_in[NANO6_IRQ_SPI2]);

    s->bh = qemu_bh_new(n6_bh_fn, s);
    s->vmse = qemu_add_vm_change_state_handler(n6_vm_state, s);
    if (getenv("NANO6_SAVE_ON_EXIT")) {
        qemu_register_shutdown_notifier(&n6_exit_notifier);
    }
    hs = qemu_input_handler_register(NULL, &n6_key_handler);
    qemu_input_handler_activate(hs);
}

#define DEFINE_NANO6_STR_PROP(prop, field)                                  \
static char *nano6_get_##prop(Object *obj, Error **errp)                    \
{                                                                           \
    return g_strdup(NANO6_MACHINE(obj)->field);                             \
}                                                                           \
static void nano6_set_##prop(Object *obj, const char *value, Error **errp)  \
{                                                                           \
    Nano6MachineState *s = NANO6_MACHINE(obj);                              \
    g_free(s->field);                                                       \
    s->field = g_strdup(value);                                             \
}

DEFINE_NANO6_STR_PROP(bootrom, bootrom)
DEFINE_NANO6_STR_PROP(dfu_image, dfu_image)
DEFINE_NANO6_STR_PROP(nand_store, nand_store)
DEFINE_NANO6_STR_PROP(state_dir, state_dir)
DEFINE_NANO6_STR_PROP(screens_dir, screens_dir)
DEFINE_NANO6_STR_PROP(rtc, rtc)
DEFINE_NANO6_STR_PROP(audio_out, audio_out)
DEFINE_NANO6_STR_PROP(audiodev, audiodev)
DEFINE_NANO6_STR_PROP(fb_shm, fb_shm)

static void nano6_get_entry(Object *obj, Visitor *v, const char *name,
                            void *opaque, Error **errp)
{
    uint64_t value = NANO6_MACHINE(obj)->entry;
    visit_type_uint64(v, name, &value, errp);
}

static void nano6_set_entry(Object *obj, Visitor *v, const char *name,
                            void *opaque, Error **errp)
{
    visit_type_uint64(v, name, &NANO6_MACHINE(obj)->entry, errp);
}

static void nano6_instance_init(Object *obj)
{
    Nano6MachineState *s = NANO6_MACHINE(obj);
    s->entry = NANO6_VROM_BASE;
}

static void nano6_machine_class_init(ObjectClass *oc, void *data)
{
    MachineClass *mc = MACHINE_CLASS(oc);
    static const char * const valid_cpu_types[] = {
        ARM_CPU_TYPE_NAME("arm1176"),
        NULL
    };

    mc->desc = "Apple iPod nano 6G (S5L8723, ARM1176)";
    mc->init = nano6_init;
    mc->default_cpus = 1;
    mc->min_cpus = 1;
    mc->max_cpus = 1;
    mc->valid_cpu_types = valid_cpu_types;
    mc->default_cpu_type = ARM_CPU_TYPE_NAME("arm1176");
    mc->ignore_memory_transaction_failures = true;
    mc->default_ram_size = NANO6_DRAM_SIZE;

    object_class_property_add_str(oc, "bootrom",
                                  nano6_get_bootrom, nano6_set_bootrom);
    object_class_property_add_str(oc, "dfu-image",
                                  nano6_get_dfu_image, nano6_set_dfu_image);
    object_class_property_add_str(oc, "nand-store",
                                  nano6_get_nand_store, nano6_set_nand_store);
    object_class_property_add_str(oc, "state-dir",
                                  nano6_get_state_dir, nano6_set_state_dir);
    object_class_property_add_str(oc, "screens-dir",
                                  nano6_get_screens_dir, nano6_set_screens_dir);
    object_class_property_add_str(oc, "rtc",
                                  nano6_get_rtc, nano6_set_rtc);
    object_class_property_add_str(oc, "audio-out",
                                  nano6_get_audio_out, nano6_set_audio_out);
    object_class_property_add_str(oc, "audiodev",
                                  nano6_get_audiodev, nano6_set_audiodev);
    object_class_property_add_str(oc, "fb-shm",
                                  nano6_get_fb_shm, nano6_set_fb_shm);
    object_class_property_add(oc, "entry", "uint64",
                              nano6_get_entry, nano6_set_entry, NULL, NULL);
}

static const TypeInfo nano6_machine_info = {
    .name          = TYPE_NANO6_MACHINE,
    .parent        = TYPE_MACHINE,
    .instance_size = sizeof(Nano6MachineState),
    .instance_init = nano6_instance_init,
    .class_init    = nano6_machine_class_init,
};

static void nano6_machine_register_types(void)
{
    type_register_static(&nano6_machine_info);
}

type_init(nano6_machine_register_types)
