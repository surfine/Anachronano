/*
 * nano6_i2c.c -- S5L8723 I2C0 controller, Dialog PMU (0x73), and audio codec
 * (0x4a) model for the iPod nano 6G.
 *
 * PMU register map (verified from osos.dec 0x08197b18, 0x0817f990, 0x08194a50):
 *   0x01..0x04  event status (W1C); GPIO 0x56 active-low while any unmasked
 *               event bit is pending (masks at 0x09..0x0c)
 *   0x05..0x08  input levels (read-only, 0 = pressed, 1 = released):
 *                 Sleep/Wake (0x8b): ev reg3 bit1 (0x02), lvl reg7 bit5 (0x20)
 *                 Volume Up  (0x8a): ev reg3 bit0 (0x01), lvl reg7 bit4 (0x10)
 *                 Volume Dn  (0x89): ev reg4 bit1 (0x02), lvl reg5 bit1 (0x02)
 *   0x24..0x26  backlight DAC (0x24<<1 | (0x25&1)) and enable (0x26 bit0)
 *   0x30..0x32  10-bit battery ADC (mV = 2500 + 2000 * raw / 1023)
 *   0x3c..0x3f  die temperature (driven from nano7_power_temp())
 *   0x40..0x43  u32 LE 1 Hz RTC counter (latched on read of 0x40)
 *   0x45..0x48  u32 LE RTC alarm counter; 0x49 bit0 enable -> reg1 bit2 (0x04)
 *   0x64..0x67  RTC validity tag "Vctr" (preset when rtc=host / unix)
 *   0x74..0x77  u32 LE persistent RTC offset (local_time = counter + offset)
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include <math.h>
#include "qemu/error-report.h"
#include "exec/memory.h"
#include "hw/core/cpu.h"
#include "target/arm/cpu.h"
#include "sysemu/reset.h"
#include "hw/irq.h"
#include "qemu/timer.h"
#include "ui/input.h"
#include "migration/vmstate.h"
#include "nano7_gpio.h"
#include "nano7_pmu.h"
#include "nano7_clock.h"
#include "nano6_link.h"
#include "nano7_power.h"
#include "nano6_lcd.h"
#include "nano6_i2c.h"

#define NANO6_I2C_BASE_SIZE  0x1000
#define NANO6_I2C_CON        0x00
#define NANO6_I2C_STAT       0x04
#define NANO6_I2C_ADD        0x08
#define NANO6_I2C_DS         0x0c
#define NANO6_I2C_CLC        0x10
#define NANO6_I2C_REG20      0x20

#define NANO6_PMU_ADDR       0x73
#define NANO6_CODEC_ADDR     0x4a

#define N6_PMU_MIN_HOLD_MS   200
#define N6_PMU_ALARM_BIT     0x04u  /* reg 1 bit 2 */
#define N6_RTC_INIT_OFFSET   0x60000000u

typedef struct N6PmuBtnSpec {
    const char *name;
    uint8_t ev_reg, ev_bit;
    uint8_t lvl_reg, lvl_bit;
} N6PmuBtnSpec;

static const N6PmuBtnSpec n6_btns[NANO7_BTN_COUNT] = {
    [NANO7_BTN_HOME]    = { NULL, 0, 0, 0, 0 },
    [NANO7_BTN_POWER]   = { "power",   3, 0x02, 7, 0x20 },
    [NANO7_BTN_PLAY]    = { NULL, 0, 0, 0, 0 },
    [NANO7_BTN_VOLUP]   = { "volup",   4, 0x02, 5, 0x02 },
    [NANO7_BTN_VOLDOWN] = { "voldown", 3, 0x01, 7, 0x10 },
};

typedef struct N6BtnKey {
    bool down;
    uint8_t todo;
    int64_t ns;
} N6BtnKey;

typedef struct Nano6I2C {
    MemoryRegion mmio;
    uint32_t regs[NANO6_I2C_BASE_SIZE / 4];
    uint8_t logged[NANO6_I2C_BASE_SIZE / 4];

    uint32_t con;
    uint32_t stat;
    uint32_t add;
    uint32_t ds;
    uint32_t clc;
    uint32_t reg20;

    bool busy;
    bool rx;
    bool rx_last;
    bool nack;
    bool ds_written;
    bool ds_read;
    bool ds_from_slave;
    bool cur_slave;
    uint8_t cur_kind;           /* 0 none, 1 PMU, 2 codec */
    uint8_t tr_addr;
    uint32_t fresh;
    qemu_irq irq;
    bool irq_state;

    /* nano6 PMU (0x73) */
    bool pmu_present;
    uint8_t pmu_regs[256];
    uint8_t pmu_ptr;
    bool pmu_have_ptr;
    bool adc_pending;
    int32_t adc_busy_left;
    int32_t adc_raw;
    uint8_t adc_ch;
    bool host_charging;
    bool host_ext_power;
    bool host_batt_set;

    /* RTC + alarm */
    int64_t rtc_base;           /* counter value at guest time 0 */
    int64_t rtc_alarm_from;     /* counter ms when alarm was armed */
    bool rtc_host;
    bool rtc_enabled;           /* true when rtc=host or explicit unix */
    bool rtc_resync;            /* re-anchor rtc_base after state load */
    QEMUTimer *alarm_timer;

    /* Buttons */
    N6BtnKey keys[NANO7_BTN_COUNT];
    int64_t level_ns[4];        /* guest ns of last read of regs 5..8 */
    QEMUTimer *release_timer[NANO7_BTN_COUNT];

    /* nano6 audio codec (0x4a) */
    bool codec_present;
    uint8_t codec_regs[256];
    uint8_t codec_ptr;
    bool codec_have_ptr;

    /* configuration */
    int cfg_adc_raw;
    int cfg_adc_busy_reads;
    uint8_t cfg_reg05;
    int64_t cfg_rtc_unix;

    bool trace_i2c;
    bool trace_pmu;
    bool trace_codec;
} Nano6I2C;

static Nano6I2C nano6_i2c_state;
static bool nano6_i2c_attached;

static inline uint32_t nano6_cur_pc(void)
{
    return current_cpu ? ARM_CPU(current_cpu)->env.regs[15] : 0;
}

static inline uint32_t nano6_cur_lr(void)
{
    return current_cpu ? ARM_CPU(current_cpu)->env.regs[14] : 0;
}

static long nano6_env_long(const char *name, long def)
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
        warn_report("nano6: invalid %s='%s', using %ld", name, v, def);
        return def;
    }
    return n;
}

static struct tm *n6_localtime(const time_t *t)
{
    static char was[96];
    static int fixed = -1;
    char path[256], *name = NULL;
    ssize_t n;

    if (fixed < 0) {
        fixed = getenv("TZ") != NULL;
    }
    if (!fixed) {
        n = readlink("/var/db/timezone/localtime", path, sizeof(path) - 1);
        if (n <= 0) {
            n = readlink("/etc/localtime", path, sizeof(path) - 1);
        }
        if (n > 0) {
            path[n] = '\0';
            name = strstr(path, "zoneinfo/");
        }
        if (name && strcmp(name += 9, was) && strlen(name) < sizeof(was)) {
            strcpy(was, name);
            setenv("TZ", name, 1);
            tzset();
        }
    }
    return localtime(t);
}

static int64_t n6_rtc_host_base(Nano6I2C *s)
{
    time_t now = time(NULL);
    const char *tz_off = getenv("NANO6_TZ_OFFSET");
    int64_t gmtoff;
    int64_t local_sec;
    int64_t offset = (int64_t)(uint32_t)ldl_le_p(&s->pmu_regs[0x74]);

    if (tz_off && *tz_off) {
        gmtoff = strtoll(tz_off, NULL, 10);
    } else {
        gmtoff = n6_localtime(&now)->tm_gmtoff;
    }
    local_sec = (int64_t)now + gmtoff;
    return local_sec - offset - nano7_now_ns() / NANOSECONDS_PER_SECOND;
}

static int64_t n6_rtc_ms(Nano6I2C *s)
{
    return s->rtc_base * 1000LL + nano7_now_ns() / 1000000LL;
}

static void n6_pmu_line(Nano6I2C *s)
{
    uint8_t p1 = s->pmu_regs[1] & (uint8_t)~s->pmu_regs[9];
    uint8_t p2 = s->pmu_regs[2] & (uint8_t)~s->pmu_regs[10];
    uint8_t p3 = s->pmu_regs[3] & (uint8_t)~s->pmu_regs[11];
    uint8_t p4 = s->pmu_regs[4] & (uint8_t)~s->pmu_regs[12];
    bool pending = (p1 | p2 | p3 | p4) != 0;

    nano7_gpio_set_level(NANO7_GPIO_PMU_IRQ, !pending);
}

static void n6_pmu_backlight_sync(Nano6I2C *s)
{
    unsigned code = ((unsigned)s->pmu_regs[0x24] << 1) |
                    (s->pmu_regs[0x25] & 1u);
    bool on = (s->pmu_regs[0x26] & 3u) != 2u;

    /* the app's level of brightness, and the app's shallow sleep */
    code = nano6_link_backlight(code);
    nano6_lcd_set_backlight(code, nano6_link_lit(on));
}

/* the panel again, with the level the app may have asked for */
void nano6_pmu_refresh_backlight(void)
{
    n6_pmu_backlight_sync(&nano6_i2c_state);
}

/* is the panel lit?  the OS says, the app may blank it */
bool nano6_pmu_panel_lit(void)
{
    return (nano6_i2c_state.pmu_regs[0x26] & 3u) != 2u;
}

void nano6_pmu_set_host_battery(unsigned batt_pct_plus1, unsigned power_state)
{
    Nano6I2C *s = &nano6_i2c_state;
    static const uint16_t level_mv[] = {
        3670, 3703, 3727, 3740, 3756, 3780, 3802, 3832, 3871, 3916, 3966,
        4020, 4079, 4190
    };
    unsigned pct, level, mv, raw;
    bool ext, chg, was_ext;

    if (!nano6_i2c_attached || !batt_pct_plus1 || batt_pct_plus1 > 101) {
        return;
    }
    pct = batt_pct_plus1 - 1;
    level = MAX(((pct * 15) + 99) / 100, 2u);
    if (level > 15) {
        level = 15;
    }
    mv = level_mv[level - 2];
    raw = (mv - 2500) * 1023 / 2000;
    s->adc_raw = (int32_t)CLAMP(raw, 0u, 1023u);
    ext = (power_state != 0); /* NANO7_POWER_CHARGES or NANO7_POWER_FULL */
    chg = (power_state == 1); /* NANO7_POWER_CHARGES */
    was_ext = s->host_ext_power;
    s->host_ext_power = ext;
    s->host_charging = chg;
    if (!s->host_batt_set || ext != was_ext) {
        s->host_batt_set = true;
        /* Wall/external charger status bit 0x40 (preserve bit 1 Vol+ level
         * and avoid USB data-host lock). */
        if (ext) {
            s->pmu_regs[0x05] |= 0x40u;
            s->pmu_regs[0x01] |= 0x40u;
        } else {
            s->pmu_regs[0x05] &= (uint8_t)~0x40u;
            s->pmu_regs[0x01] |= 0x80u;
        }
        n6_pmu_line(s);
    }
}

static void n6_pmu_temp_fill(Nano6I2C *s)
{
    float c = (float)nano7_power_temp();
    int r5 = 500 + (int)lrintf(MAX(c, 0.f) * 1.25f);

    r5 = MIN(r5, 1023);
    s->pmu_regs[0x3c] = (uint8_t)((r5 & 3) << 2);
    s->pmu_regs[0x3d] = (uint8_t)(r5 >> 2);
    s->pmu_regs[0x3e] = 0x7d;
    s->pmu_regs[0x3f] = 0x7d;
}

static void n6_alarm_due(void *opaque)
{
    Nano6I2C *s = opaque;
    int64_t at = (uint32_t)ldl_le_p(&s->pmu_regs[0x45]);
    int64_t now;

    if (!(s->pmu_regs[0x49] & 1u) || at * 1000LL <= s->rtc_alarm_from) {
        return;
    }
    if (s->rtc_resync) {
        s->rtc_resync = false;
        s->rtc_base = n6_rtc_host_base(s);
    }
    now = n6_rtc_ms(s);
    if (at * 1000LL > now) {
        int64_t wait_ms = MIN(at * 1000LL - now, 3600LL * 1000LL);
        timer_mod(s->alarm_timer,
                  qemu_clock_get_ms(QEMU_CLOCK_REALTIME) + wait_ms);
        return;
    }
    s->rtc_alarm_from = now;
    s->pmu_regs[1] |= N6_PMU_ALARM_BIT;
    n6_pmu_line(s);
    if (s->trace_pmu) {
        fprintf(stderr, "[nano6-pmu] t=%.3fs RTC alarm fired\n",
                nano7_now_ns() / 1e9);
    }
}

static void nano6_codec_reset(Nano6I2C *s)
{
    memset(s->codec_regs, 0, sizeof(s->codec_regs));
    s->codec_regs[0x33] = 0x92;
    s->codec_regs[0x34] = 0x40;
    s->codec_ptr = 0;
    s->codec_have_ptr = false;
}

static void nano6_pmu_reset(Nano6I2C *s)
{
    memset(s->pmu_regs, 0, sizeof(s->pmu_regs));
    /* Idle button levels: active-low (1 = released).
     *   reg 0x05 bit 1 = Vol+ released (preserve cfg_reg05 e.g. ext power)
     *   reg 0x07 bit 4 = Vol- released, bit 5 = Sleep/Wake released
     * Leave reg 0x08 = 0x00 (nano 6G has no Play/Pause button; setting bit 1
     * triggers headphone/FM antenna detection and probes an absent Si470x). */
    s->pmu_regs[0x05] = s->cfg_reg05 | 0x02u;
    s->pmu_regs[0x07] = 0x30u;
    s->pmu_regs[0x08] = 0x00u;
    s->pmu_regs[0x24] = 0xc0u; /* DAC 0x180 */
    s->pmu_regs[0x25] = 0x00u;
    s->pmu_regs[0x26] = 0x03u; /* backlight on */
    s->pmu_regs[0x29] = 0x06u;
    s->pmu_regs[0x30] = 0x40u;
    s->pmu_regs[0x31] = s->cfg_adc_raw & 0x03;
    s->pmu_regs[0x32] = (s->cfg_adc_raw >> 2) & 0xff;
    n6_pmu_temp_fill(s);
    if (s->rtc_enabled) {
        /* Mark PMU RTC valid ("Vctr") and preload offset + counter base so
         * osos displays local time immediately without resetting to 12:00 AM. */
        s->pmu_regs[0x64] = 'V';
        s->pmu_regs[0x65] = 'c';
        s->pmu_regs[0x66] = 't';
        s->pmu_regs[0x67] = 'r';
        stl_le_p(&s->pmu_regs[0x74], N6_RTC_INIT_OFFSET);
        if (s->rtc_host) {
            s->rtc_base = n6_rtc_host_base(s);
        } else {
            s->rtc_base = s->cfg_rtc_unix - (int64_t)N6_RTC_INIT_OFFSET;
        }
    } else {
        s->rtc_base = 0;
    }
    s->rtc_alarm_from = 0;
    s->rtc_resync = false;
    s->pmu_ptr = 0;
    s->pmu_have_ptr = false;
    s->adc_pending = false;
    s->adc_busy_left = 0;
    s->adc_raw = s->cfg_adc_raw;
    memset(s->keys, 0, sizeof(s->keys));
    memset(s->level_ns, 0, sizeof(s->level_ns));
    for (int i = 0; i < NANO7_BTN_COUNT; i++) {
        if (s->release_timer[i]) {
            timer_del(s->release_timer[i]);
        }
    }
    if (s->alarm_timer) {
        timer_del(s->alarm_timer);
    }
    n6_pmu_line(s);
}

static void nano6_i2c_reset_state(Nano6I2C *s)
{
    memset(s->regs, 0, sizeof(s->regs));
    memset(s->logged, 0, sizeof(s->logged));
    s->con = 0;
    s->stat = 0;
    s->add = 0;
    s->ds = 0;
    s->clc = 0;
    s->reg20 = 0;
    s->busy = false;
    s->rx = false;
    s->rx_last = false;
    s->nack = false;
    s->ds_written = false;
    s->ds_read = false;
    s->ds_from_slave = false;
    s->cur_slave = false;
    s->cur_kind = 0;
    s->tr_addr = 0;
    s->fresh = 0;
    s->irq_state = false;
    if (s->irq) {
        qemu_set_irq(s->irq, 0);
    }
    nano6_pmu_reset(s);
    nano6_codec_reset(s);
}

static void nano6_i2c_reset(void *opaque)
{
    Nano6I2C *s = opaque;

    nano6_i2c_reset_state(s);
    if (s->trace_i2c) {
        fprintf(stderr, "[nano6-i2c] reset\n");
    }
}

static void nano6_i2c_update_irq(Nano6I2C *s)
{
    bool asserted = (s->reg20 & s->con & 0x2100) != 0;

    if (asserted != s->irq_state) {
        s->irq_state = asserted;
        if (s->trace_i2c) {
            fprintf(stderr, "[nano6-i2c] irq -> %d (con=0x%08x status2=0x%08x "
                    "fresh=0x%08x)\n", asserted, s->con, s->reg20, s->fresh);
        }
    }
    if (s->irq) {
        qemu_set_irq(s->irq, asserted);
    }
}

static void nano6_i2c_kick(Nano6I2C *s, uint32_t bits)
{
    s->con |= 0x10;
    s->reg20 |= bits;
    s->fresh |= bits;
    nano6_i2c_update_irq(s);
}

static void nano6_pmu_start(Nano6I2C *s, bool rx)
{
    if (!rx) {
        s->pmu_have_ptr = false;
    }
    if (s->trace_pmu) {
        fprintf(stderr, "[nano6-pmu] start %s ptr=0x%02x have_ptr=%d "
                "pc=0x%08x lr=0x%08x\n",
                rx ? "read" : "write", s->pmu_ptr, s->pmu_have_ptr,
                nano6_cur_pc(), nano6_cur_lr());
    }
}

static void nano6_pmu_stop(Nano6I2C *s)
{
    if (s->trace_pmu) {
        fprintf(stderr, "[nano6-pmu] stop ptr=0x%02x\n", s->pmu_ptr);
    }
}

static void nano6_pmu_write_byte(Nano6I2C *s, uint8_t b)
{
    uint8_t reg, old;

    if (!s->pmu_have_ptr) {
        s->pmu_ptr = b;
        s->pmu_have_ptr = true;
        if (s->trace_pmu) {
            fprintf(stderr, "[nano6-pmu] pointer <- 0x%02x\n", b);
        }
        return;
    }

    reg = s->pmu_ptr++;
    old = s->pmu_regs[reg];
    if (s->trace_pmu) {
        fprintf(stderr, "[nano6-pmu] W reg 0x%02x: 0x%02x -> 0x%02x\n",
                reg, old, b);
    }

    if (reg >= 0x01 && reg <= 0x04) {
        /* Event status: write-1-to-clear */
        s->pmu_regs[reg] &= (uint8_t)~b;
        n6_pmu_line(s);
        return;
    }
    if (reg >= 0x05 && reg <= 0x08) {
        /* Hardware input level registers: read-only */
        return;
    }
    if (reg >= 0x3c && reg <= 0x43) {
        /* Temperature & RTC counter: read-only */
        return;
    }
    if (reg == 0x31) {
        b &= 0x03;
    }
    s->pmu_regs[reg] = b;

    if (reg >= 0x09 && reg <= 0x0c) {
        n6_pmu_line(s);
    } else if (reg == 0x24 || reg == 0x25 || reg == 0x26) {
        n6_pmu_backlight_sync(s);
    } else if (reg == 0x30) {
        s->adc_ch = b & 0x0fu;
        if (b & 0x10) {
            s->adc_pending = true;
            s->adc_busy_left = s->cfg_adc_busy_reads;
            if (s->trace_pmu) {
                fprintf(stderr, "[nano6-pmu] adc start ch=%u (raw=%d busy_reads=%d)\n",
                        s->adc_ch, s->adc_raw, s->cfg_adc_busy_reads);
            }
        } else {
            s->adc_pending = false;
        }
    } else if (reg == 0x77 && s->rtc_host && nano7_now_ns() < 20000000000LL) {
        /* Re-anchor host local time once if RetailOS adjusts its default
         * persistent RTC offset during first cold boot. */
        s->rtc_resync = true;
    } else if (reg >= 0x45 && reg <= 0x49) {
        s->rtc_alarm_from = n6_rtc_ms(s);
        if (s->alarm_timer) {
            timer_mod(s->alarm_timer,
                      qemu_clock_get_ms(QEMU_CLOCK_REALTIME) + 20);
        }
    } else if (reg == 0x0d && (b & 0x01) && !(old & 0x01)) {
        fprintf(stderr, "[nano6-pmu] shutdown request: reg 0x0d bit0 set "
                "pc=0x%08x lr=0x%08x\n", nano6_cur_pc(), nano6_cur_lr());
    }
}

static uint8_t nano6_pmu_read_byte(Nano6I2C *s)
{
    uint8_t reg = s->pmu_ptr++;
    uint8_t v;

    if (reg == 0x30 && s->adc_pending) {
        if (s->adc_busy_left != 0) {
            if (s->adc_busy_left > 0) {
                s->adc_busy_left--;
            }
            v = s->pmu_regs[0x30];
            if (s->trace_pmu) {
                fprintf(stderr, "[nano6-pmu] R reg 0x30 -> 0x%02x "
                        "(busy, left=%d)\n", v, s->adc_busy_left);
            }
            return v;
        }
        s->adc_pending = false;
        int32_t out_raw = (s->adc_ch == 1 && s->host_batt_set)
                              ? (s->host_charging ? 512 : 0)
                              : s->adc_raw;
        s->pmu_regs[0x30] = (uint8_t)(0x40u | (s->adc_ch & 0x0fu));
        s->pmu_regs[0x31] = out_raw & 0x03;
        s->pmu_regs[0x32] = (out_raw >> 2) & 0xff;
        if (s->trace_pmu) {
            fprintf(stderr, "[nano6-pmu] adc done ch=%u raw=%d mv=%d\n",
                    s->adc_ch, out_raw, 2500 + (2000 * out_raw) / 1023);
        }
    } else if (reg == 0x3c) {
        n6_pmu_temp_fill(s);
    } else if (reg == 0x40) {
        if (s->rtc_resync && s->rtc_host) {
            s->rtc_resync = false;
            s->rtc_base = n6_rtc_host_base(s);
        }
        stl_le_p(&s->pmu_regs[0x40],
                 (uint32_t)(s->rtc_base +
                            nano7_now_ns() / NANOSECONDS_PER_SECOND));
    } else if (reg >= 0x05 && reg <= 0x08) {
        s->level_ns[reg - 5] = nano7_now_ns();
    }

    v = s->pmu_regs[reg];
    if (s->trace_pmu) {
        fprintf(stderr, "[nano6-pmu] R reg 0x%02x -> 0x%02x\n", reg, v);
    }
    return v;
}

/* ---------------- Hardware buttons (Sleep/Wake, Vol+, Vol-) ---------------- */

static void n6_btn_step(Nano6I2C *s, int btn)
{
    const N6PmuBtnSpec *b = &n6_btns[btn];
    N6BtnKey *k = &s->keys[btn];
    bool lit = (s->pmu_regs[0x26] & 3u) != 2u;
    bool pressed = !k->down;
    int64_t now = nano7_now_ns(), t;

    if (!b->name || !k->todo) {
        return;
    }
    if (k->ns > now) {
        k->ns = 0;
    }
    t = k->ns + (pressed ? 40LL : (lit ? 60LL : (int64_t)N6_PMU_MIN_HOLD_MS)) *
                1000000LL;
    if (now >= t && s->level_ns[b->lvl_reg - 5] <= k->ns &&
        now - k->ns < 3000000000LL) {
        t = now + 10000000LL;
    }
    if (now < t) {
        nano7_timer_mod(s->release_timer[btn], t);
        return;
    }
    if (pressed) {
        /* the nano's volume keys: the app's link counts them */
        if (btn == NANO7_BTN_VOLUP) {
            nano6_link_volume(1);
        } else if (btn == NANO7_BTN_VOLDOWN) {
            nano6_link_volume(-1);
        }
    }
    k->down = pressed;
    k->ns = now;
    k->todo--;
    if (k->todo) {
        nano7_timer_mod(s->release_timer[btn], now + 40000000LL);
    }
    if (pressed) {
        s->pmu_regs[b->lvl_reg] &= (uint8_t)~b->lvl_bit;
    } else {
        s->pmu_regs[b->lvl_reg] |= b->lvl_bit;
    }
    s->pmu_regs[b->ev_reg] |= b->ev_bit;
    fprintf(stderr, "[nano6-pmu] t=%.3fs button %s %s\n",
            now / 1e9, b->name, pressed ? "pressed" : "released");
    n6_pmu_line(s);
}

static void n6_step_power(void *o)   { n6_btn_step(o, NANO7_BTN_POWER); }
static void n6_step_volup(void *o)   { n6_btn_step(o, NANO7_BTN_VOLUP); }
static void n6_step_voldown(void *o) { n6_btn_step(o, NANO7_BTN_VOLDOWN); }

bool nano6_pmu_volume_busy(void)
{
    Nano6I2C *s = &nano6_i2c_state;
    N6BtnKey *up = &s->keys[NANO7_BTN_VOLUP];
    N6BtnKey *down = &s->keys[NANO7_BTN_VOLDOWN];

    return up->todo || down->todo || up->down || down->down;
}

void nano6_pmu_button(int btn, bool pressed)
{
    Nano6I2C *s = &nano6_i2c_state;

    if (!nano6_i2c_attached || btn < 0 || btn >= NANO7_BTN_COUNT ||
        !n6_btns[btn].name) {
        return;
    }
    if (pressed == (s->keys[btn].down ^ ((s->keys[btn].todo & 1) != 0))) {
        return;
    }
    if (++s->keys[btn].todo > 6) {
        s->keys[btn].todo -= 2;
    }
    n6_btn_step(s, btn);
}

bool nano6_pmu_key(int qcode, bool down)
{
    int btn;

    switch (qcode) {
    case Q_KEY_CODE_P:           btn = NANO7_BTN_POWER;   break;
    case Q_KEY_CODE_UP:
    case Q_KEY_CODE_EQUAL:
    case Q_KEY_CODE_KP_ADD:      btn = NANO7_BTN_VOLUP;   break;
    case Q_KEY_CODE_DOWN:
    case Q_KEY_CODE_MINUS:
    case Q_KEY_CODE_KP_SUBTRACT: btn = NANO7_BTN_VOLDOWN; break;
    default:                     return false;
    }
    nano6_pmu_button(btn, down);
    return true;
}

/* ---------------- Audio codec (0x4a) ---------------- */

static void nano6_codec_start(Nano6I2C *s, bool rx)
{
    if (!rx) {
        s->codec_have_ptr = false;
    }
    if (s->trace_codec) {
        fprintf(stderr, "[nano6-codec] start %s ptr=0x%02x have_ptr=%d "
                "pc=0x%08x lr=0x%08x\n",
                rx ? "read" : "write", s->codec_ptr, s->codec_have_ptr,
                nano6_cur_pc(), nano6_cur_lr());
    }
}

static void nano6_codec_stop(Nano6I2C *s)
{
    if (s->trace_codec) {
        fprintf(stderr, "[nano6-codec] stop ptr=0x%02x\n", s->codec_ptr);
    }
}

static void nano6_codec_write_byte(Nano6I2C *s, uint8_t b)
{
    uint8_t reg;

    if (!s->codec_have_ptr) {
        s->codec_ptr = b;
        s->codec_have_ptr = true;
        if (s->trace_codec) {
            fprintf(stderr, "[nano6-codec] pointer <- 0x%02x\n", b);
        }
        return;
    }
    reg = s->codec_ptr++;
    s->codec_regs[reg] = b;
    if (s->trace_codec) {
        fprintf(stderr, "[nano6-codec] W reg 0x%02x <- 0x%02x\n", reg, b);
    }
}

static uint8_t nano6_codec_read_byte(Nano6I2C *s)
{
    uint8_t reg = s->codec_ptr++;
    uint8_t v = s->codec_regs[reg];

    if (s->trace_codec) {
        fprintf(stderr, "[nano6-codec] R reg 0x%02x -> 0x%02x\n", reg, v);
    }
    return v;
}

static bool nano6_i2c_known_off(hwaddr off)
{
    return off == 0x14 || off == 0x18 || off == 0x28;
}

static uint64_t nano6_i2c_read(void *opaque, hwaddr off, unsigned size)
{
    Nano6I2C *s = opaque;
    uint32_t v = 0;

    switch (off) {
    case NANO6_I2C_CON:
        v = s->con;
        break;
    case NANO6_I2C_STAT:
        v = (s->stat & ~0x21u) | (s->busy ? 0x20u : 0u) |
            (s->nack ? 1u : 0u);
        break;
    case NANO6_I2C_ADD:
        v = s->add & 0xff;
        break;
    case NANO6_I2C_DS:
        s->ds_read = true;
        v = s->ds & 0xff;
        break;
    case NANO6_I2C_CLC:
        v = 0;
        break;
    case NANO6_I2C_REG20:
        v = s->reg20;
        s->fresh = 0;
        break;
    default:
        if (off < NANO6_I2C_BASE_SIZE) {
            v = s->regs[off / 4];
            if (!nano6_i2c_known_off(off) && !(s->logged[off / 4] & 1)) {
                s->logged[off / 4] |= 1;
                fprintf(stderr, "[nano6-i2c] unexpected R%u +0x%03x -> "
                        "0x%08x pc=0x%08x lr=0x%08x\n", size,
                        (unsigned)off, v, nano6_cur_pc(), nano6_cur_lr());
            }
        }
        break;
    }
    if (s->trace_i2c) {
        fprintf(stderr, "[nano6-i2c] R%u +0x%03x -> 0x%08x pc=0x%08x lr=0x%08x\n",
                size, (unsigned)off, v, nano6_cur_pc(), nano6_cur_lr());
    }
    return v;
}

static void nano6_i2c_write(void *opaque, hwaddr off, uint64_t val,
                            unsigned size)
{
    Nano6I2C *s = opaque;
    uint32_t v = (uint32_t)val;

    if (s->trace_i2c) {
        fprintf(stderr, "[nano6-i2c] W%u +0x%03x <- 0x%08x pc=0x%08x lr=0x%08x\n",
                size, (unsigned)off, v, nano6_cur_pc(), nano6_cur_lr());
    }

    switch (off) {
    case NANO6_I2C_CON: {
        bool resume = (s->con & 0x10) && !(v & 0x10);

        s->con = v;
        if (!resume && s->busy &&
            (s->ds_written || (s->rx && (s->ds_read || !s->ds_from_slave)))) {
            resume = true;
        }
        if (!resume || !s->busy) {
            nano6_i2c_update_irq(s);
            break;
        }
        if (!s->rx) {
            if (!s->ds_written) {
                nano6_i2c_update_irq(s);
                break;
            }
            s->ds_written = false;
            if (s->cur_kind == 1) {
                nano6_pmu_write_byte(s, s->ds & 0xff);
                s->nack = false;
            } else if (s->cur_kind == 2) {
                nano6_codec_write_byte(s, s->ds & 0xff);
                s->nack = false;
            } else {
                s->nack = true;
            }
            nano6_i2c_kick(s, 0x100);
        } else {
            if (s->rx_last) {
                s->ds = 0xff;
                s->ds_from_slave = false;
            } else {
                if (s->cur_kind == 1) {
                    s->ds = nano6_pmu_read_byte(s);
                } else if (s->cur_kind == 2) {
                    s->ds = nano6_codec_read_byte(s);
                } else {
                    s->ds = 0xff;
                }
                s->ds_from_slave = s->cur_kind != 0;
                s->rx_last = !(v & 0x80);
            }
            s->ds_read = false;
            nano6_i2c_kick(s, 0x100);
        }
        break;
    }
    case NANO6_I2C_STAT: {
        int mode = (v >> 6) & 3;
        bool is_start = ((v & 0x30) == 0x30) && (mode == 2 || mode == 3);
        bool is_stop = ((v & 0x30) == 0x10) && (mode == 2 || mode == 3);

        if (!s->busy && is_start) {
            uint8_t addr_byte = s->ds & 0xff;

            s->stat = v;
            s->busy = true;
            s->rx = (mode == 2);
            s->rx_last = false;
            s->ds_written = false;
            s->ds_read = false;
            s->ds_from_slave = false;
            s->tr_addr = addr_byte >> 1;
            if (s->tr_addr == NANO6_PMU_ADDR && s->pmu_present) {
                s->cur_kind = 1;
            } else if (s->tr_addr == NANO6_CODEC_ADDR && s->codec_present) {
                s->cur_kind = 2;
            } else {
                s->cur_kind = 0;
            }
            s->cur_slave = s->cur_kind != 0;
            s->nack = !s->cur_slave;
            if (s->cur_kind == 1) {
                nano6_pmu_start(s, s->rx);
            } else if (s->cur_kind == 2) {
                nano6_codec_start(s, s->rx);
            }
            nano6_i2c_kick(s, 0x100);
        } else if (s->busy && is_stop) {
            s->stat = v;
            s->busy = false;
            s->rx = false;
            s->rx_last = false;
            s->nack = false;
            s->ds_written = false;
            s->ds_read = false;
            s->ds_from_slave = false;
            if (s->cur_kind == 1) {
                nano6_pmu_stop(s);
            } else if (s->cur_kind == 2) {
                nano6_codec_stop(s);
            }
            s->cur_slave = false;
            s->cur_kind = 0;
            s->reg20 |= 0x2000;
            s->fresh |= 0x2000;
            nano6_i2c_update_irq(s);
        } else {
            s->stat = v;
        }
        break;
    }
    case NANO6_I2C_ADD:
        s->add = v & 0xff;
        break;
    case NANO6_I2C_DS:
        s->ds = v & 0xff;
        s->ds_written = true;
        break;
    case NANO6_I2C_CLC:
        s->clc = v;
        break;
    case NANO6_I2C_REG20: {
        uint32_t w = v;

        if (s->fresh & w) {
            w &= ~s->fresh;
        }
        s->reg20 &= ~w;
        nano6_i2c_update_irq(s);
        break;
    }
    default:
        if (off < NANO6_I2C_BASE_SIZE) {
            s->regs[off / 4] = v;
            if (!nano6_i2c_known_off(off) && !(s->logged[off / 4] & 2)) {
                s->logged[off / 4] |= 2;
                fprintf(stderr, "[nano6-i2c] unexpected W%u +0x%03x <- "
                        "0x%08x pc=0x%08x lr=0x%08x\n", size,
                        (unsigned)off, v, nano6_cur_pc(), nano6_cur_lr());
            }
        }
        break;
    }
}

static const MemoryRegionOps nano6_i2c_ops = {
    .read = nano6_i2c_read,
    .write = nano6_i2c_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
    .valid.min_access_size = 4,
    .valid.max_access_size = 4,
    .impl.min_access_size = 4,
    .impl.max_access_size = 4,
};

static int n6_i2c_post_load(void *opaque, int version_id)
{
    Nano6I2C *s = opaque;

    memset(s->keys, 0, sizeof(s->keys));
    /* Ensure no button stays stuck pressed after state restore */
    s->pmu_regs[0x05] |= 0x02u;
    s->pmu_regs[0x07] |= 0x30u;
    s->rtc_resync = s->rtc_host;
    nano6_i2c_update_irq(s);
    n6_pmu_line(s);
    n6_pmu_backlight_sync(s);
    if (s->alarm_timer) {
        timer_mod(s->alarm_timer, qemu_clock_get_ms(QEMU_CLOCK_REALTIME) + 500);
    }
    return 0;
}

static const VMStateDescription vmstate_nano6_i2c = {
    .name = "nano6-i2c",
    .version_id = 1,
    .minimum_version_id = 1,
    .post_load = n6_i2c_post_load,
    .fields = (const VMStateField[]) {
        VMSTATE_UINT32_ARRAY(regs, Nano6I2C, NANO6_I2C_BASE_SIZE / 4),
        VMSTATE_UINT32(con, Nano6I2C),
        VMSTATE_UINT32(stat, Nano6I2C),
        VMSTATE_UINT32(add, Nano6I2C),
        VMSTATE_UINT32(ds, Nano6I2C),
        VMSTATE_UINT32(clc, Nano6I2C),
        VMSTATE_UINT32(reg20, Nano6I2C),
        VMSTATE_BOOL(busy, Nano6I2C),
        VMSTATE_BOOL(rx, Nano6I2C),
        VMSTATE_BOOL(rx_last, Nano6I2C),
        VMSTATE_BOOL(nack, Nano6I2C),
        VMSTATE_BOOL(ds_written, Nano6I2C),
        VMSTATE_BOOL(ds_read, Nano6I2C),
        VMSTATE_BOOL(ds_from_slave, Nano6I2C),
        VMSTATE_BOOL(cur_slave, Nano6I2C),
        VMSTATE_UINT8(cur_kind, Nano6I2C),
        VMSTATE_UINT8(tr_addr, Nano6I2C),
        VMSTATE_UINT32(fresh, Nano6I2C),
        VMSTATE_UINT8_ARRAY(pmu_regs, Nano6I2C, 256),
        VMSTATE_UINT8(pmu_ptr, Nano6I2C),
        VMSTATE_BOOL(pmu_have_ptr, Nano6I2C),
        VMSTATE_BOOL(adc_pending, Nano6I2C),
        VMSTATE_INT32(adc_busy_left, Nano6I2C),
        VMSTATE_INT32(adc_raw, Nano6I2C),
        VMSTATE_INT64(rtc_base, Nano6I2C),
        VMSTATE_INT64(rtc_alarm_from, Nano6I2C),
        VMSTATE_UINT8_ARRAY(codec_regs, Nano6I2C, 256),
        VMSTATE_UINT8(codec_ptr, Nano6I2C),
        VMSTATE_BOOL(codec_have_ptr, Nano6I2C),
        VMSTATE_END_OF_LIST()
    }
};

void nano6_i2c_attach_rtc(MemoryRegion *parent, hwaddr base, qemu_irq irq,
                          const char *rtc)
{
    Nano6I2C *s = &nano6_i2c_state;
    const char *rtc_arg = (rtc && *rtc) ? rtc : getenv("NANO6_RTC");
    long raw;

    memset(s, 0, sizeof(*s));
    s->irq = irq;

    s->trace_i2c = nano6_env_long("NANO6_I2C_TRACE", 0) != 0;
    s->trace_pmu = nano6_env_long("NANO6_PMU_TRACE", 0) != 0;
    s->pmu_present = nano6_env_long("NANO6_PMU_ABSENT", 0) == 0;
    s->codec_present = nano6_env_long("NANO6_CODEC_ABSENT", 0) == 0;
    s->trace_codec = nano6_env_long("NANO6_CODEC_TRACE", 0) != 0;

    /* Default raw=864 -> 4190 mV (full battery level 15 in osos). */
    raw = nano6_env_long("NANO6_PMU_ADC_RAW", 864);
    if (raw < 0 || raw > 1023) {
        raw = CLAMP(raw, 0, 1023);
    }
    s->cfg_adc_raw = (int)raw;
    s->cfg_adc_busy_reads = (int)nano6_env_long("NANO6_PMU_ADC_BUSY_READS", 1);
    s->cfg_reg05 = (uint8_t)(nano6_env_long("NANO6_PMU_REG05", 0) & 0xff);

    if (rtc_arg && *rtc_arg && strcmp(rtc_arg, "0") != 0 &&
        strcmp(rtc_arg, "fixed") != 0 && strcmp(rtc_arg, "snapshot") != 0) {
        s->rtc_enabled = true;
        if (strcmp(rtc_arg, "host") == 0) {
            s->rtc_host = true;
        } else {
            s->cfg_rtc_unix = g_ascii_strtoll(rtc_arg, NULL, 0);
        }
    }

    s->alarm_timer = timer_new_ms(QEMU_CLOCK_REALTIME, n6_alarm_due, s);
    s->release_timer[NANO7_BTN_POWER] =
        timer_new_ns(QEMU_CLOCK_VIRTUAL, n6_step_power, s);
    s->release_timer[NANO7_BTN_VOLUP] =
        timer_new_ns(QEMU_CLOCK_VIRTUAL, n6_step_volup, s);
    s->release_timer[NANO7_BTN_VOLDOWN] =
        timer_new_ns(QEMU_CLOCK_VIRTUAL, n6_step_voldown, s);
    nano7_clock_track(s->release_timer[NANO7_BTN_POWER], true);
    nano7_clock_track(s->release_timer[NANO7_BTN_VOLUP], true);
    nano7_clock_track(s->release_timer[NANO7_BTN_VOLDOWN], true);

    nano6_i2c_attached = true;
    nano6_i2c_reset_state(s);

    vmstate_register_any(NULL, &vmstate_nano6_i2c, s);
    memory_region_init_io(&s->mmio, NULL, &nano6_i2c_ops, s, "nano6.i2c0",
                          NANO6_I2C_BASE_SIZE);
    memory_region_add_subregion(parent, base, &s->mmio);
    qemu_register_reset(nano6_i2c_reset, s);

    fprintf(stderr, "[nano6-i2c] 0x%" PRIx64 " I2C0 + nano6-pmu@0x%02x%s "
            "nano6-codec@0x%02x%s adc_raw=%d rtc=%s irq=%s\n",
            (uint64_t)base, NANO6_PMU_ADDR, s->pmu_present ? "" : " (absent)",
            NANO6_CODEC_ADDR, s->codec_present ? "" : " (absent)",
            s->cfg_adc_raw,
            s->rtc_host ? "host" : (s->rtc_enabled ? "unix" : "fixed"),
            irq ? "VIC21" : "none");
}

void nano6_i2c_attach(MemoryRegion *parent, hwaddr base, qemu_irq irq)
{
    nano6_i2c_attach_rtc(parent, base, irq, NULL);
}

int nano6_i2c_xfer(uint8_t addr, bool rx, uint8_t *buf, unsigned len,
                   unsigned *done)
{
    Nano6I2C *s = &nano6_i2c_state;
    uint8_t kind = 0;

    if (!nano6_i2c_attached || s->trace_i2c || !len || s->busy ||
        (s->reg20 & 0x2100u)) {
        return -1;
    }
    if (addr == NANO6_PMU_ADDR && s->pmu_present) {
        kind = 1;
    } else if (addr == NANO6_CODEC_ADDR && s->codec_present) {
        kind = 2;
    }
    s->tr_addr = addr;
    if (kind == 1) {
        nano6_pmu_start(s, rx);
        for (unsigned i = 0; i < len; i++) {
            if (rx) {
                buf[i] = nano6_pmu_read_byte(s);
            } else {
                nano6_pmu_write_byte(s, buf[i]);
            }
        }
        nano6_pmu_stop(s);
        *done = len;
    } else if (kind == 2) {
        nano6_codec_start(s, rx);
        for (unsigned i = 0; i < len; i++) {
            if (rx) {
                buf[i] = nano6_codec_read_byte(s);
            } else {
                nano6_codec_write_byte(s, buf[i]);
            }
        }
        nano6_codec_stop(s);
        *done = len;
    } else {
        *done = 0;
    }
    s->ds = rx ? 0xffu : (*done ? buf[*done - 1] : (uint32_t)((addr << 1) | rx));
    s->con = (s->con | 0x80u) & ~0x2010u;
    s->stat = rx ? 0x90u : 0xd0u;
    s->reg20 = 0;
    s->fresh = 0;
    s->busy = false;
    s->rx = false;
    s->rx_last = false;
    s->nack = false;
    s->ds_written = false;
    s->ds_read = false;
    s->ds_from_slave = false;
    s->cur_slave = false;
    s->cur_kind = 0;
    nano6_i2c_update_irq(s);
    return kind ? 0 : 1;
}
