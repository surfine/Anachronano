/*
 * nano7_pmu.c -- the PMU on I2C1 (slave 0x73) as far as RetailOS needs it
 * for the buttons, plus button front-ends (keyboard, timed script).
 *
 * RE (Session 17, snap6 build):
 *   regs 1..4  event status, read then written back (W1C) by 0x08143208;
 *              packed LE into one word: reg3 bit0 Home, bit1 Power, bit3
 *              Play/Pause (translation 0x084d8536)
 *   regs 5..8  levels, sampled by 0x083a6f80: reg7 bit4 Home, bit5 Power,
 *              reg8 bit1 Play/Pause; 0 = pressed
 *   regs 0x7c..0x7f storage: iBoot copies the events that powered the SoC
 *              up there (from regs 1..4, same layout), and the OS reads the
 *              copy when it resumes from standby (0x08160290)
 *   GPIO 0x56 = event line, low while any status bit is pending; its
 *   callback 0x080fb268 wakes the button thread (entry 0x08567808), which
 *   loops status read + dispatch 0x080fb270 until the line is high.
 *   Events: 0x08408570(id, 1/0), id 1 home, 9 powerkey, 6 playpause.
 *   reg4 bit4 (word bit 28 -> event mask 0x2000 at 0x084d8590) is the
 *   accelerometer's interrupt: the dispatcher then drains the LIS3DH FIFO
 *   (Session 66; raised by nano7_accel.c through nano7_pmu_raise()).
 *   A Power hold > ~150 ms may run PressAndHold (shutdown): keep it short.
 * Battery / charger (Session 19 RE):
 *   0x30  ADC control: bits 3:0 channel, bit4 start/busy (the OS aborts if
 *         it is set before a start, polls it clear ~1 ms after); result is
 *         10 bits (0x32 << 2) | 0x31. Channel 4 = battery, mV = 2500 +
 *         raw * 2000 / 1023 (level 0..15 from table 0x0890c490; below
 *         level 2, ~3666 mV, the OS shows "Low Battery"); channel 1 =
 *         charger load %, must stay < 3. Conversions complete instantly.
 *   0x3c..0x3f temperature fields (0x0818a4e8): ~24 C
 *   0x05  bit6 external power, bit3 charger good (both = on USB power)
 *   0x29  bit2 + current-limit code bits 1:0 (2 = 500 mA)   0x0d bit3 = 0
 * Model: unplugged (0x05 = 0) with a battery that stays full (4190 mV,
 *   level 15 in all four temperature bands of the OS table), so long
 *   sessions never show "Low Battery"; on the touch 4 it is iOS's battery
 *   (link_battery()). It used to claim USB power, but the
 *   boot code leaves the input limit at 100 mA until USB enumeration or a
 *   charger is detected, and neither is modelled. At 100 mA the OS pins the
 *   backlight at level 40 (0x081cbcc2, 0x08003f78): its idle dimming after
 *   20 s changed nothing on screen, yet the next touch was still used up
 *   for un-dimming (0x0821aa86). NANO7_USB_POWER=1: the old state.
 *   Opt-out for
 *   power testing, NANO7_BATTERY_DRAIN=MIN (run.sh --battery-drain [MIN]):
 *   on battery (0x05 = 0) and the voltage falls linearly from 4100 mV to
 *   3450 mV over MIN minutes of guest time (default 30): the OS's own low
 *   battery warning, then its shutdown.
 * Backlight: 0x24 = DAC code >> 1, 0x25 = its low bit (level 0 = 0x64,
 *   40, the default, = 0x180, 100 = 0x1db; table at 0x0890c47c).
 *   0x26 bit 0 = light on: the OS clears it at every screen-off and sets it
 *   again after a wake, once the picture is back (inferred from the writes;
 *   bit 1 is set by the driver, so a boot loader's 0 is not taken as off).
 *   Going into standby the OS powers the panel for 120 ms with it clear.
 * Real-time clock (Session 20 RE; read 0x0801ed02, set path 0x08010b1c):
 *   0x40..0x43 u32 LE free-running 1 Hz counter (seconds since PMU power-
 *              up, never written by the OS; it polls it at boot)
 *   0x74..0x77 u32 LE persistent offset: Unix time (UTC) = counter + offset;
 *              the OS writes it when the time is set
 *   0x45..0x48 alarm (counter domain), 0x49 = 1 on: when the counter gets
 *              there, reg 1 bit 2 is set (event 4 of 0x080fb270). The OS sets
 *              it to the next of its alarms (seven at 0x08a6b808), once
 *              more right before standby. Awake it also counts by itself; in
 *              standby only this event wakes it for the Clock app's timer.
 * The OS also keeps a time-of-day cache (12 bytes at 0x08a6b7fc: u16 year,
 * u8 month, day, u16 yday, s8 tz (15 min), u8 dst, hour, min, sec, flags)
 * that it advances with uptime and only now and then refreshes from the
 * RTC, so an RTC that disagrees with it makes the status-bar clock jump.
 * Model: the counter runs on the virtual clock, started so that counter +
 * offset = the rtc= time: "snapshot" (default) = the cache's time at T0
 * (read on the first RTC read, taken as UTC), "host" = the host's local time, or
 * Unix seconds. The offset starts at the snapshot's 0x6a090928 (also cached by
 * the OS in RAM). Reading 0x40 latches the 4 counter bytes.
 * Other registers are a plain register file (0 at reset). Every register
 * touched is logged once.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include "target/arm/cpu.h"
#include <math.h>
#include "nano7_pmu.h"
#include "nano7_ui.h"
#include "nano7_lcd.h"
#include "nano7_gpio.h"
#include "nano7_link.h"
#include "nano7_accel.h"
#include "nano7_media.h"
#include "nano7_osui.h"
#include "qemu/timer.h"
#include "nano7_clock.h"
#include "ui/input.h"
#include "exec/address-spaces.h"
#include "migration/vmstate.h"
#include "sysemu/runstate.h"

#define PMU_ADDR        0x73
#define TRISTAR_ADDR    0x1a        /* the Lightning connector's chip */
#define PMU_HOLD_MS     100
#define PMU_MIN_HOLD_MS 200         /* shortest press with the panel off */
#define PMU_SCRIPT_MAX  32
#define PMU_BATT_MV     4190        /* full: level 15 in every temp band */
#define PMU_DRAIN_FROM  4100        /* --battery-drain: snap6's level 14 .. */
#define PMU_DRAIN_TO    3450        /* .. below level 0 (3550: empty) */
#define PMU_RTC_OFFSET  0x6a090928u /* snap6 offset (2026-05-17 00:17:44) */
#define PMU_TOD_CACHE   0x08a6b7fcu /* OS time-of-day cache (snap6 build) */

typedef struct PmuBtn {
    const char *name;
    uint8_t lvl_reg, lvl_bit, ev_bit;   /* ev_bit: in reg3 */
} PmuBtn;

static const PmuBtn pmu_btns[NANO7_BTN_COUNT] = {
    [NANO7_BTN_HOME]  = { "home",  7, 1u << 4, 1u << 0 },
    [NANO7_BTN_POWER] = { "power", 7, 1u << 5, 1u << 1 },
    [NANO7_BTN_PLAY]  = { "play",  8, 1u << 1, 1u << 3 },
    /* volume buttons are plain GPIOs (lvl_reg 0 = not on the PMU) */
    [NANO7_BTN_VOLUP]   = { "volup",   0, 0, 0 },
    [NANO7_BTN_VOLDOWN] = { "voldown", 0, 0, 0 },
};

typedef struct PmuEvent {
    int64_t at_ns;
    int btn;
    uint32_t hold_ms;
} PmuEvent;

typedef struct Nano7PmuState {
    uint8_t regs[256];
    uint8_t ptr;
    bool have_ptr;
    bool seen[256][2];          /* register logged (read / write) */
    unsigned trace_left;        /* log all accesses for a while after a press */
    bool trace;                 /* NANO7_PMU_TRACE: log every access */
    int64_t rtc_base;           /* counter value at virtual time 0 */
    bool rtc_from_snapshot;     /* rtc_base still to be set from the cache */
    bool rtc_host;              /* rtc=host: follow the host clock */
    bool rtc_resync;            /* rtc=host, state loaded: re-base on 0x40 */
    int64_t drain_ns, drain_t0; /* NANO7_BATTERY_DRAIN: span, start (guest) */
    PmuEvent script[PMU_SCRIPT_MAX];
    unsigned nscript, next;
    QEMUTimer *script_timer;
    QEMUTimer *release_timer[NANO7_BTN_COUNT];
    uint8_t ext_power;          /* reg 5 of this run, whatever a state says */
    QEMUTimer *power_timer;
} Nano7PmuState;

static Nano7PmuState *pmu_singleton;

/* the touch 4's battery instead of one that is always full */
static struct {
    unsigned level;             /* the OS's, 2..15; 0 = not known */
    bool charges;
    bool told;                  /* the OS has been, in this run */
} pmu_batt;
static int64_t pmu_level_ns[4]; /* the OS's last read of button levels 5..8 */

/* the buttons: as the OS has them (since when), and the changes to come */
static struct {
    bool down;
    uint8_t todo;
    uint32_t hold_ms;               /* this press lasts so long at least */
    int64_t ns;
} pmu_keys[NANO7_BTN_COUNT];

static void pmu_line(Nano7PmuState *s)
{
    bool pending = s->regs[1] | s->regs[2] | s->regs[3] | s->regs[4];

    nano7_gpio_set_level(NANO7_GPIO_PMU_IRQ, !pending);
}

static void pmu_log(Nano7PmuState *s, uint8_t reg, bool wr, uint8_t v)
{
    if (s->trace || s->trace_left) {
        if (s->trace_left) {
            s->trace_left--;
        }
        fprintf(stderr, "[nano7-pmu] t=%.3f s pc=0x%08x lr=0x%08x %s reg 0x%02x "
                "%s 0x%02x\n", nano7_now_ns() / 1e9,
                current_cpu ? (uint32_t)((CPUARMState *)cpu_env(current_cpu))->regs[15] : 0u,
                current_cpu ? (uint32_t)((CPUARMState *)cpu_env(current_cpu))->regs[14] : 0u,
                wr ? "W" : "R", reg, wr ? "=" : "->", v);
        return;
    }
    if (!s->seen[reg][wr]) {
        s->seen[reg][wr] = true;
        fprintf(stderr, "[nano7-pmu] %s reg 0x%02x %s 0x%02x\n",
                wr ? "W" : "R", reg, wr ? "=" : "->", v);
    }
}

static void pmu_start(void *opaque, bool rx)
{
    Nano7PmuState *s = opaque;

    if (!rx) {
        s->have_ptr = false;
    }
}

/* ADC start: latch the channel, complete at once (bit4 reads clear) */
static void pmu_adc(Nano7PmuState *s, uint8_t v)
{
    unsigned raw = 0;

    s->regs[0x30] = v & ~0x10;
    if ((v & 0x10) && (v & 0xf) == 1 && pmu_batt.charges &&
        (s->regs[0x29] & 4) && !(s->regs[0x0d] & 8)) {
        raw = 512;          /* half of what it may take; the OS switches the
                             * charger off and waits until this is 0 */
    }
    if ((v & 0x10) && (v & 0xf) == 4) {
        /* in the middle of what is level 2, 3, .. 15 at 12 to 30 C */
        static const uint16_t level_mv[] = {
            3670, 3703, 3727, 3740, 3756, 3780, 3802, 3832, 3871, 3916, 3966,
            4020, 4079, PMU_BATT_MV
        };
        int mv = pmu_batt.level ? level_mv[pmu_batt.level - 2] : PMU_BATT_MV;

        if (s->drain_ns) {              /* --battery-drain */
            double f = MIN((double)(nano7_now_ns() - s->drain_t0) /
                           s->drain_ns, 1.0);

            mv = PMU_DRAIN_FROM - (int)(f * (PMU_DRAIN_FROM - PMU_DRAIN_TO));
        }
        raw = (mv - 2500) * 1023 / 2000;
    }
    if (v & 0x10) {
        s->regs[0x32] = raw >> 2;
        s->regs[0x31] = raw & 3;
    }
}

/*
 * The link with the iOS app (NANO7_LINK=NAME, nano7_link.h).  Addresses are
 * RetailOS 1.1.2's, like every other one in this file:
 *   0x088132f8  the media player object: vtable slot 0x1e8 = 0x081f71da, a
 *               getter of its byte 0x79 (1 playing, 2 paused); 0xe0 position
 *               in ms, 0x258 persistent id of the song
 *   0x08811488  volume, 0..256 (8 per button press)
 *   0x08812ae0  the integer settings: its word 0x50 is an array of 32-byte
 *               entries, "General.Brightness" (0..100, default 40) is the
 *               third, value at 0x48, default, least and most after it
 *   0x08812b08  the status bar's clock: +8 how long a reading is good for
 *               (60,000,000 us), +16 uptime of the reading before, +24 of
 *               the last one
 *   0x08971724  the brightness the OS took from there at the last change or
 *               wake
 *   0x08971734  the level in use (0x081cbcc2; lower while dimmed)
 *   0x0891424c  the charger task's: byte 2 the cable 0 = not looked at yet,
 *               1 = good, byte 4 1 = it goes to a charger
 */
#define LINK_PLAYER     0x088132f8u
#define LINK_GETTER     0x081f71dau
#define LINK_VOLUME     0x08811488u
#define LINK_CHARGER    0x0891424cu
#define LINK_VOL_GAIN   0x088114b8u
#define LINK_VOL_CODEC  0x08971f10u
#define LINK_SLIDER     0x08812ce0u
#define LINK_PREFS      0x08812ae0u
#define LINK_BRIGHT     0x08971724u
#define LINK_CLOCK      0x08812b08u
#define LINK_LEVEL      0x08971734u
#define LINK_POLL_MS    100
#define LINK_PRESS_MS   60          /* a button down, and then up */
#define LINK_WAIT       50          /* for the OS to act, x LINK_PRESS_MS */
#define LINK_NATIVE     16          /* about a second */
#define LINK_SONG_WAIT  170         /* 10 s; it may have to finish waking */
#define LINK_AGAIN      12          /* press again after so many LINK_POWER_MS */
#define LINK_POWER_MS   250         /* Sleep/Wake: see PMU_MIN_HOLD_MS */
#define LINK_JOB_WAIT   200         /* 20 s for the OS to take a timer .. */

static struct {
    Nano7Link *shm;
    QEMUTimer *timer;
    unsigned seq, cmd, arg;         /* the request being done */
    int btn, edges;                 /* button edges still to come */
    int tries;                  /* below 0: the OS was asked itself */
    unsigned last;
    bool panel_off;                 /* host shallow sleep, not OS standby */
    bool volume;                    /* set once since the start */
    bool (*job)(void);              /* the one of those below that waits for */
    unsigned waits;                 /* the OS's UI thread; how many ticks */
    int64_t known_at;               /* what the OS has may be told then */
    int64_t booted_at;              /* the OS started: it gets the time then */
} lnk;

/* for the PMU's alarm; on the host's clock, guest time stops in standby */
static QEMUTimer *pmu_alarm_timer;

static int64_t pmu_rtc_host_base(Nano7PmuState *s);
static struct tm *pmu_localtime(const time_t *t);

static uint32_t link_word(uint32_t a)
{
    return address_space_ldl_le(&address_space_memory, a,
                                MEMTXATTRS_UNSPECIFIED, NULL);
}

static void link_set_word(uint32_t a, uint32_t v)
{
    address_space_stl_le(&address_space_memory, a, v,
                         MEMTXATTRS_UNSPECIFIED, NULL);
}

/* the player object, once the OS has made it */
static uint32_t link_player(void)
{
    uint32_t o, vt;

    if (link_word(LINK_GETTER) != 0x0079f890 ||     /* ldrb.w r0,[r0,#0x79] */
        (link_word(LINK_GETTER + 4) & 0xffff) != 0x4770) {
        return 0;
    }
    o = link_word(LINK_PLAYER);
    if (o < 0x08000000 || o >= 0x0c000000 || (o & 3)) {
        return 0;
    }
    vt = link_word(o);
    if (vt < 0x08000000 || vt >= 0x0c000000 || (vt & 3) ||
        link_word(vt + 0x1e8) != (LINK_GETTER | 1)) {
        return 0;
    }
    return o;
}

/* the brightness setting's address, 0 = not there (yet) */
static uint32_t link_bright_pref(void)
{
    uint32_t a = link_word(LINK_PREFS);

    if (a < 0x08000000 || a >= 0x0c000000 || (a & 3)) {
        return 0;
    }
    a = link_word(a + 0x50) + 0x48;
    if (a < 0x08000000 || a >= 0x0c000000 || (a & 3) ||
        link_word(a) > 100 || link_word(a + 4) != 40 ||
        link_word(a + 8) != 0 || link_word(a + 12) != 100) {
        return 0;
    }
    return a;
}

/* the OS's table at 0x0890c47c: 0 = 0x64, 40 = 0x180, 100 = 0x1db */
static unsigned link_dac(unsigned level)
{
    return level <= 40 ? 100 + level * 284 / 40 : 475 - (100 - level) * 91 / 60;
}

static bool panel_lit(Nano7PmuState *s)
{
    return !lnk.panel_off && (s->regs[0x26] & 3) != 2;
}

static void pmu_backlight(Nano7PmuState *s)
{
    unsigned code = s->regs[0x24] << 1 | (s->regs[0x25] & 1);

    if (lnk.shm && lnk.shm->g_beat && lnk.shm->g_bright <= 100) {
        /* the touch 4's own backlight does the user's level; only what the
         * OS dims below that is left for the picture */
        code = MIN(code * 0x180 / link_dac(lnk.shm->g_bright) + 1, 0x180);
    }
    nano7_lcd_set_backlight(code, panel_lit(s));
}

static void link_brightness(Nano7PmuState *s, unsigned level)
{
    bool in_use = link_word(LINK_LEVEL) == link_word(LINK_BRIGHT);
    uint32_t pref = link_bright_pref();

    if (pref) {
        link_set_word(pref, level);
    }
    link_set_word(LINK_BRIGHT, level);
    if (in_use) {
        link_set_word(LINK_LEVEL, level);
        s->regs[0x24] = link_dac(level) >> 1;
        s->regs[0x25] = (s->regs[0x25] & ~1) | (link_dac(level) & 1);
    }
}

/* The volume at the start, when iOS's was changed in the meantime: a dozen
 * button presses would do it with the OS's overlay in the way of the first
 * touches.  The words are the mixer's, its gain below what the codec can do,
 * the codec driver's, and those of the overlay's slider (TVolumeControl, made
 * at boot), where the next press starts from.  And the two the OS goes back to
 * after an alarm: that of the preferences (0x08102692), and that of what is
 * being listened to, a std::map (0x0824b6ac). */
#define LINK_AUDIO      0x3280          /* model: 0x080329b4 reads the level */
#define LINK_AUDIO_VT   0x087e91a8u
#define LINK_ROUTES     0x08812cecu
#define LINK_ROUTES_VT  0x087a9f34u

static void link_volume_kept(unsigned v)
{
    uint32_t p = nano7_os_model(LINK_AUDIO, LINK_AUDIO_VT);
    uint32_t m = link_word(LINK_ROUTES), n;
    int8_t route, key;

    p = p ? link_word(link_word(link_word(p + 60) + 80) + 0xcec) : 0;
    if (p >= 0x08000000 && p < 0x0c000000 && !(p & 3) &&
        link_word(p + 12) <= 256) {
        link_set_word(p + 12, v);
        address_space_stb(&address_space_memory, p + 0xb94, 1,  /* save it */
                          MEMTXATTRS_UNSPECIFIED, NULL);
    }
    if (m < 0x08000000 || m >= 0x0c000000 || (m & 3) ||
        link_word(m) != LINK_ROUTES_VT) {
        return;
    }
    route = address_space_ldub(&address_space_memory, m + 45,
                               MEMTXATTRS_UNSPECIFIED, NULL);
    route = route < 0 ? 2 : route;
    m = link_word(link_word(m + 60 + 16) + 4);
    for (n = 0; n < 8 && m >= 0x08000000 && m < 0x0c000000 && !(m & 3); n++) {
        key = address_space_ldub(&address_space_memory, m + 16,
                                 MEMTXATTRS_UNSPECIFIED, NULL);
        if (key == route) {
            if (link_word(m + 24) <= 256) {
                link_set_word(m + 24, v);
            }
            return;
        }
        m = link_word(m + (route < key ? 8 : 12));
    }
}

static bool link_volume(unsigned v)
{
    uint32_t c = link_word(LINK_SLIDER), old = link_word(LINK_VOLUME);

    if (c < 0x08000000 || c >= 0x0c000000 || (c & 3) ||
        link_word(c + 0x60) != 0x087a0634 || link_word(c + 0x70) != 256 ||
        link_word(c + 0x6c) != old || link_word(c + 0xbc) != old ||
        link_word(LINK_VOL_CODEC) != old) {
        return false;
    }
    link_set_word(c + 0x6c, v);
    link_set_word(c + 0xbc, v);
    link_set_word(LINK_VOL_CODEC, v);
    link_set_word(LINK_VOL_GAIN, v ? 256 : 161);
    link_set_word(LINK_VOLUME, v);
    link_volume_kept(v);
    return true;
}

/* one step of the request; false = finished */
static bool link_step(Nano7PmuState *s, uint32_t player)
{
    unsigned play = address_space_ldub(&address_space_memory, player + 0x79,
                                       MEMTXATTRS_UNSPECIFIED, NULL);
    Nano7Link *l = lnk.shm;
    unsigned v;

    if (lnk.edges) {
        lnk.edges--;
        nano7_pmu_button(lnk.btn, lnk.edges & 1);
        return true;
    }
    switch (lnk.cmd) {
    case NANO7_LINK_PLAY:
        if ((play != NANO7_PLAY_PLAYING && play != NANO7_PLAY_PAUSED) ||
            (play == NANO7_PLAY_PLAYING) == (lnk.arg != 0)) {
            return false;
        }
        if (!lnk.tries && nano7_media_play(lnk.arg)) {
            lnk.tries = -LINK_NATIVE;   /* the button is for when it fails */
        }
        if (lnk.tries < 0) {
            if (++lnk.tries) {
                return true;
            }
            nano7_media_play_cancel();
        }
        if (lnk.tries++) {
            /* the OS waits for a second click, and longer with the screen
             * off: a request that comes before it acted must not see the
             * old state */
            return lnk.tries < LINK_WAIT;
        }
        lnk.btn = NANO7_BTN_PLAY;
        lnk.edges = 2;
        return true;
    case NANO7_LINK_SKIP:           /* two clicks: next; three: previous */
        if (lnk.tries++) {              /* the same song: back to its start */
            return lnk.tries < LINK_WAIT &&
                   link_word(player + 0x258) == lnk.last;
        }
        lnk.last = link_word(player + 0x258);
        lnk.btn = NANO7_BTN_PLAY;
        lnk.edges = lnk.arg ? 4 : 6;
        return true;
    case NANO7_LINK_VOLUME:
        v = link_word(LINK_VOLUME);
        if (v > 256 || abs((int)v - (int)MIN(lnk.arg, 256)) < 8) {
            lnk.volume = true;
            return false;
        }
        if (!lnk.volume) {
            lnk.volume = true;
            if (link_volume(MIN(lnk.arg, 256))) {
                return false;
            }
        }
        if (v == lnk.last && lnk.tries++ == 3) {
            return false;               /* the volume limit, or no answer */
        }
        if (v != lnk.last) {
            lnk.tries = 0;
        }
        lnk.last = v;
        lnk.btn = v < lnk.arg ? NANO7_BTN_VOLUP : NANO7_BTN_VOLDOWN;
        lnk.edges = 2;
        return true;
    case NANO7_LINK_BRIGHT:
        link_brightness(s, MIN(lnk.arg, 100));
        return false;
    case NANO7_LINK_ACTIVITY:
        if (!lnk.job && (s->regs[0x26] & 3) != 2) {
            nano7_osui_activity();
        }
        return false;
    case NANO7_LINK_SCREEN:
        /* Standby takes almost a second to leave on A4. Gate just the
         * emulated panel for shallow sleep. The firmware and its timers
         * keep running, and the LCD presents its current frame on wake. */
        if (lnk.arg == 2) {
            lnk.panel_off = true;
            return false;
        }
        /* Keep the panel blank across the handoff to standby. Otherwise
         * the old picture reappears until the guest handles Power. */
        if (lnk.arg == 1) {
            lnk.panel_off = false;
        }
        if (((s->regs[0x26] & 3) != 2) == (lnk.arg != 0) ||
            lnk.tries == 3 * LINK_AGAIN) {
            return false;
        }
        if (lnk.tries++ % LINK_AGAIN) {
            return true;    /* right after a state load a press can get lost */
        }
        lnk.btn = NANO7_BTN_POWER;
        lnk.edges = 2;
        return true;
    case NANO7_LINK_QUEUE:
        l->g_count = nano7_media_queue(l->g_song, NANO7_LINK_SONGS,
                                       &l->g_index, &l->g_repeat);
        return false;
    case NANO7_LINK_SONG:
        if (!lnk.tries++) {
            nano7_media_song(l->h_song, MIN(l->h_count, NANO7_LINK_SONGS),
                             l->h_index, l->h_ms, l->h_repeat, lnk.arg);
        }
        v = nano7_media_song_state();
        l->g_failed = v != 0;
        return v == 1 && lnk.tries < LINK_SONG_WAIT;
    }
    return false;
}

/* The clock is iOS's as well.  The OS reads the RTC once a minute of uptime;
 * after a state load, or when iOS's clock or time zone changes, the OS's own
 * "read it now" (0x081fbe98: the uptime of the last reading becomes the one at
 * +16) saves the wait.  On another day the status bar would still show the old
 * time for up to a minute (0x084a0510): it hears of the new date first, notes
 * the hour and minute along with it, and then finds that they did not change.
 * So it gets the date from here. */
#define LINK_BAR        0x9b00
#define LINK_BAR_VT     0x087e9078u     /* +118 s, m, h, day, month, -, year */

static void link_clock(Nano7PmuState *s)
{
    uint32_t bar;
    int64_t base;
    time_t now;
    struct tm *t;

    if (!s->rtc_host || link_word(LINK_CLOCK + 8) != 60000000 ||
        link_word(LINK_CLOCK + 12)) {
        return;
    }
    base = pmu_rtc_host_base(s);
    if (!s->rtc_resync && llabs(base - s->rtc_base) < 3) {
        return;
    }
    s->rtc_resync = false;
    s->rtc_base = base;
    timer_mod(pmu_alarm_timer, qemu_clock_get_ms(QEMU_CLOCK_REALTIME));
    /* the zone the OS thinks it is in, for the world clock */
    now = time(NULL);
    t = pmu_localtime(&now);
    address_space_stb(&address_space_memory, PMU_TOD_CACHE + 6,
                      t->tm_gmtoff / 900, MEMTXATTRS_UNSPECIFIED, NULL);
    bar = nano7_os_model(LINK_BAR, LINK_BAR_VT);
    if (bar) {
        uint8_t day[5] = { t->tm_mday, t->tm_mon + 1, 0,
                           (t->tm_year + 1900) & 0xff,
                           (t->tm_year + 1900) >> 8 };

        address_space_write(&address_space_memory, bar + 121,
                            MEMTXATTRS_UNSPECIFIED, day, sizeof(day));
    }
    link_set_word(LINK_CLOCK + 24, link_word(LINK_CLOCK + 16));
    link_set_word(LINK_CLOCK + 28, link_word(LINK_CLOCK + 20));
}

static bool link_timer(void);

/* What the UI thread was asked for (nano7_osui.h), by whom: 1 = being done, 0 =
 * done, -1 = the OS would not.  In standby it gets to it after the wake; but a
 * timer may be over by then, it stays iOS's. */
static int link_job(bool (*who)(void))
{
    int state = nano7_osui_state();

    if (state == 1 && ((who != link_timer && !runstate_is_running()) ||
                       ++lnk.waits < LINK_JOB_WAIT)) {
        lnk.job = who;
        return 1;
    }
    nano7_osui_cancel();
    lnk.job = NULL;
    lnk.waits = 0;
    return state ? -1 : 0;
}

/* The timer: the nano's for the app, and what the app says of iOS's.  This one
 * and the next two: false = that is still being done. */
static bool link_timer(void)
{
    Nano7Link *l = lnk.shm;
    Nano7Timer t, want;
    uint32_t seq = __atomic_load_n(&l->h_tseq, __ATOMIC_ACQUIRE);
    int state = 0;

    if (!nano7_osui_timer(&t)) {
        t = (Nano7Timer) { .sound = NANO7_TIMER_SAME };
    }
    l->g_tstate = t.state;
    l->g_tend = t.end;
    l->g_tleft = t.left;
    l->g_tsound = t.sound;
    if (seq == l->g_tack) {
        return true;
    }
    if (!lnk.job) {
        want = (Nano7Timer) { .state = l->h_tstate, .end = l->h_tend,
                              .left = l->h_tleft, .sound = l->h_tsound };
        if (want.state == NANO7_TIMER_OVER ?
            t.state != NANO7_TIMER_RUNS && t.state != NANO7_TIMER_PAUSED :
            want.state == t.state &&
            (t.state != NANO7_TIMER_RUNS || llabs((int64_t)t.end - want.end) < 3) &&
            (t.state != NANO7_TIMER_PAUSED ||
             llabs((int64_t)t.left - want.left) < 3)) {
            want.state = NANO7_TIMER_NONE;      /* it is that one */
        }
        if (want.state != NANO7_TIMER_NONE ||
            (want.sound != NANO7_TIMER_SAME && want.sound != t.sound)) {
            nano7_osui_timer_set(&want);
            state = 1;
        }
    }
    if (lnk.job || state) {
        state = link_job(link_timer);
        if (state == 1) {
            return false;
        }
    }
    l->g_tfailed = state != 0;
    __atomic_store_n(&l->g_tack, seq, __ATOMIC_RELEASE);
    return true;
}

/* the same stopwatch, but for the ms it takes to look at one that runs */
static bool link_watch_same(const Nano7Watch *a, const Nano7Watch *b, int ms)
{
    return a->state == b->state && (a->state == NANO7_WATCH_NONE ||
           (a->laps == b->laps && a->laps <= NANO7_LINK_LAPS &&
            llabs(a->total - b->total) <= ms && llabs(a->lap - b->lap) <= ms &&
            !memcmp(a->ms, b->ms, a->laps * sizeof(a->ms[0]))));
}

static bool link_watch(void)
{
    Nano7Link *l = lnk.shm;
    static Nano7Watch w;
    uint32_t seq = __atomic_load_n(&l->h_wseq, __ATOMIC_ACQUIRE);
    int state = 0;

    if (!nano7_osui_watch(&w)) {
        l->g_wgen = 0;
        memset(&w, 0, sizeof(w));
    } else if (!l->g_wgen || !link_watch_same(&w, &l->g_watch, 20)) {
        __atomic_store_n(&l->g_wgen, l->g_wgen | 1, __ATOMIC_SEQ_CST);
        l->g_watch = w;
        __atomic_store_n(&l->g_wgen, l->g_wgen + 1 ? l->g_wgen + 1 : 2,
                         __ATOMIC_SEQ_CST);
    }
    if (seq == l->g_wack) {
        return true;
    }
    if (!lnk.job && !link_watch_same(&w, &l->h_watch, 100)) {
        nano7_osui_watch_set(&l->h_watch);
        state = 1;
    }
    if (lnk.job || state) {
        state = link_job(link_watch);
        if (state == 1) {
            return false;
        }
    }
    l->g_wfailed = state != 0;
    __atomic_store_n(&l->g_wack, seq, __ATOMIC_RELEASE);
    return true;
}

static uint32_t link_sets_differ(uint32_t mask)
{
    Nano7Link *l = lnk.shm;

    for (int i = 0; i < NANO7_SETS; i++) {
        if (l->g_set[i] == l->h_set[i]) {
            mask &= ~(1u << i);
        }
    }
    return mask & ((1u << NANO7_SETS) - 1);
}

static bool link_sets(void)
{
    Nano7Link *l = lnk.shm;
    uint32_t seq = __atomic_load_n(&l->h_sseq, __ATOMIC_ACQUIRE), mask;
    int32_t now[NANO7_SETS];
    int state = 0;

    nano7_osui_sets(now);
    memcpy(l->g_set, now, sizeof(now));
    if (seq == l->g_sack) {
        return true;
    }
    mask = link_sets_differ(l->h_smask);
    if (!lnk.job && mask) {
        nano7_osui_sets_set(mask, l->h_set);
        state = 1;
    }
    if (lnk.job || state) {
        if (link_job(link_sets) == 1) {
            return false;
        }
        nano7_osui_sets(now);
        memcpy(l->g_set, now, sizeof(now));
    }
    l->g_sfailed = link_sets_differ(l->h_smask);
    __atomic_store_n(&l->g_sack, seq, __ATOMIC_RELEASE);
    return true;
}

/* No OS yet: the app may not take what is left of the last one for something
 * that the user did.  It looks four times a second: long enough for that. */
#define LINK_UNKNOWN_MS 1000

static void link_unknown(Nano7Link *l)
{
    lnk.known_at = qemu_clock_get_ms(QEMU_CLOCK_REALTIME) + LINK_UNKNOWN_MS;
    __atomic_store_n(&l->g_wgen, 0, __ATOMIC_SEQ_CST);
    for (int i = 0; i < NANO7_SETS; i++) {
        l->g_set[i] = NANO7_SET_UNKNOWN;
    }
}

/* What the last OS had not done yet.  The timer and the stopwatch are asked for
 * again when this one is there; settings only by the app, once it has seen that
 * all of them are new. */
static void link_forget(Nano7Link *l)
{
    uint32_t seq = __atomic_load_n(&l->h_sseq, __ATOMIC_ACQUIRE);

    nano7_osui_forget();
    lnk.job = NULL;
    lnk.waits = 0;
    if (seq != l->g_sack) {
        l->g_sfailed = l->h_smask;
        __atomic_store_n(&l->g_sack, seq, __ATOMIC_RELEASE);
    }
}

/* iOS rings, or has not said yet what became of the timer: this alarm of the
 * PMU (its time as the OS's, local seconds since 1970) has to wait */
static bool link_timer_lent(uint32_t at)
{
    Nano7Link *l = lnk.shm;
    Nano7Timer t;
    time_t end;

    if (!l || (!l->h_tlent && l->h_tseq == l->g_tack) ||
        !nano7_osui_timer(&t) || t.state != NANO7_TIMER_RUNS) {
        return false;
    }
    end = t.end;
    return llabs((int64_t)t.end + pmu_localtime(&end)->tm_gmtoff - at) < 3;
}

/* The Lightning connector's chip, as far as the OS's charger task (0x08017600)
 * asks it: status 0x0c, bits 0..2 = 3 when power comes in */
static uint8_t tristar_read(const uint8_t *regs, uint8_t reg)
{
    return reg == 0x0c && pmu_batt.level && pmu_singleton->regs[0x05] ? 3 :
           regs[reg];
}

/* A cable is plugged in or pulled out.  What it goes to the OS finds out by
 * itself; with no voltage on the data lines that is a charger, no computer. */
static void pmu_power(Nano7PmuState *s, bool on)
{
    bool was = s->regs[0x05] != 0;

    s->ext_power = s->regs[0x05] = on ? 0x48 : 0;
    if (on) {               /* the chip in the plug has been checked */
        address_space_stb(&address_space_memory, LINK_CHARGER + 2, 1,
                          MEMTXATTRS_UNSPECIFIED, NULL);
    }
    if (on != was) {
        nano7_pmu_raise(1, on ? 0xc8 : 0x80);
        if (!on) {
            nano7_pmu_raise(3, 0x14);
        }
    }
}

/* iOS's battery is the nano's.  The OS measures every 10 s and believes in a
 * lower level the second time, in a higher one the 13th time, or at once with
 * a charger.  In a state that was just loaded it has the level of that time:
 * then it gets one next to the right one, and hears of a cable, after which
 * it measures twice.  Below level 2 it says "Low Battery" and goes off; iOS
 * warns long before that. */
#define LINK_BATTERY    0x0890c070u     /* +12 the level */

static void link_battery(Nano7PmuState *s)
{
    Nano7Link *l = lnk.shm;
    unsigned batt = __atomic_load_n(&l->h_batt, __ATOMIC_ACQUIRE);
    bool on = l->h_power != NANO7_POWER_BATTERY;

    if (!batt || batt > 101 || s->drain_ns || !runstate_is_running()) {
        return;
    }
    pmu_batt.level = MAX(((batt - 1) * 15 + 99) / 100, 2);
    pmu_batt.charges = l->h_power == NANO7_POWER_CHARGES;
    if (pmu_batt.told) {
        if (on != (s->regs[0x05] != 0)) {
            pmu_power(s, on);
        }
        return;
    }
    pmu_batt.told = true;
    pmu_power(s, on);
    if (link_word(LINK_BATTERY + 12) != pmu_batt.level) {
        link_set_word(LINK_BATTERY + 12, pmu_batt.level + (on ? -1 : 1));
        address_space_stb(&address_space_memory, LINK_CHARGER + 4, 1,
                          MEMTXATTRS_UNSPECIFIED, NULL);
    }
    if (on) {
        nano7_pmu_raise(1, 0x48);
    } else if (link_word(LINK_CHARGER + 4) & 0xff) {
        nano7_pmu_raise(3, 0x14);   /* it takes a cable for plugged in */
    }
}

/*
 * Where the song is.  The player's own word is what it last told the screen,
 * once a second; the audio engine counts every buffer it has sent out (its
 * reader is 0x0840399c).  With a new song, or another place in it, the two do
 * not belong together for a moment: then the player's.
 */
#define LINK_ENGINE_MS  (0x08971b38u + 0x14c)

static uint32_t link_position(uint32_t p)
{
    uint32_t told = link_word(p + 0xe0), ms = link_word(LINK_ENGINE_MS);

    if (told == INT32_MAX) {            /* nothing said yet of this song */
        told = 0;
    }
    return ms - told < 1500 ? ms : told;
}

/* The OS's UI thread sleeps while there is nothing to show, with the screen
 * off for many seconds.  An event without a cause brings the OS's PMU thread
 * to its registers, and that one wakes it. */
static void link_wake(Nano7PmuState *s)
{
    static unsigned n;

    if (n % 10 == 3) {
        pmu_line(s);
    }
    if (!nano7_media_waits()) {
        n = 0;
    } else if (n++ % 10 == 2) {
        nano7_media_wake();
        nano7_gpio_set_level(NANO7_GPIO_PMU_IRQ, 0);
    }
}

static void link_tick(void *opaque)
{
    Nano7PmuState *s = opaque;
    Nano7Link *l = lnk.shm;
    uint32_t p = link_player(), v;
    bool busy = false;

    if (p) {
        unsigned seq = __atomic_load_n(&l->h_seq, __ATOMIC_ACQUIRE);

        /* A timer that is over in iOS goes before the OS gets to know how late
         * it is: its page would ring. */
        if ((!lnk.job || lnk.job()) && link_timer()) {
            /* While it starts, the OS moves the RTC's offset for its time zone
             * and goes on showing the time from before that. */
            if (lnk.booted_at &&
                qemu_clock_get_ms(QEMU_CLOCK_REALTIME) >= lnk.booted_at) {
                lnk.booted_at = 0;
                s->rtc_resync |= s->rtc_host;
            }
            link_clock(s);
            if (qemu_clock_get_ms(QEMU_CLOCK_REALTIME) >= lnk.known_at &&
                link_watch()) {
                link_sets();
            }
        }
        link_battery(s);
        nano7_accel_link(l);
        if (seq != lnk.seq) {
            lnk.seq = seq;
            lnk.cmd = l->h_cmd;
            lnk.arg = l->h_arg;
            lnk.edges = lnk.tries = 0;
            lnk.last = -1;
        }
        if (lnk.cmd) {
            busy = link_step(s, p);
            if (!busy) {
                lnk.cmd = 0;
            }
        }
        v = address_space_ldub(&address_space_memory, p + 0x79,
                               MEMTXATTRS_UNSPECIFIED, NULL);
        l->g_play = v <= NANO7_PLAY_PAUSED ? v : NANO7_PLAY_NONE;
        l->g_pos_ms = link_position(p);
        l->g_id_lo = link_word(p + 0x258);
        l->g_id_hi = link_word(p + 0x25c);
        l->g_volume = link_word(LINK_VOLUME);
        v = link_bright_pref();
        l->g_bright = link_word(v ? v : LINK_BRIGHT);
        l->g_screen = panel_lit(s);
        l->g_film = nano7_lcd_film();
        l->g_beat = l->g_beat + 1 ? l->g_beat + 1 : 1;
        if (!busy) {
            __atomic_store_n(&l->g_ack, lnk.seq, __ATOMIC_RELEASE);
        }
        link_wake(s);
        pmu_backlight(s);
    }
    if (!p) {
        pmu_batt.told = false;      /* the OS starts */
        lnk.booted_at = qemu_clock_get_ms(QEMU_CLOCK_REALTIME) + 5000;
        link_unknown(l);
        link_forget(l);
    }
    timer_mod(lnk.timer, qemu_clock_get_ms(QEMU_CLOCK_REALTIME) +
              (!busy ? LINK_POLL_MS : lnk.cmd == NANO7_LINK_SCREEN ?
               LINK_POWER_MS : LINK_PRESS_MS));
}

uint32_t nano7_link_late(void)
{
    Nano7Link *l = lnk.shm;

    return l && l->h_late < 2000 ? l->h_late : 0;
}

void nano7_link_stat(uint64_t id, unsigned kind, unsigned n)
{
    Nano7Link *l = lnk.shm;
    uint32_t i;

    if (!l || l->g_stats - l->h_stats >= NANO7_LINK_STATS) {
        return;
    }
    i = l->g_stats;
    l->g_stat[i % NANO7_LINK_STATS] = (Nano7Stat) {
        .id = id, .kind = kind, .n = n, .date = time(NULL) };
    __atomic_store_n(&l->g_stats, i + 1, __ATOMIC_RELEASE);
}

static void link_open(Nano7PmuState *s)
{
    const char *name = getenv("NANO7_LINK");
    int fd;
    void *p;

    if (!name || !*name) {
        return;
    }
#ifdef NANO_SELF_IOS
    if (strncmp(name, "file:", 5) == 0) {
        fd = open(name + 5, O_RDWR | O_CREAT, 0600);
    } else
#endif
    {
        fd = shm_open(name, O_RDWR | O_CREAT, 0666);
    }
    if (fd < 0) {
        fprintf(stderr, "[nano7-link] %s: %s\n", name, strerror(errno));
        return;
    }
    /* macOS and iOS let a POSIX object be sized once: a second time fails,
     * and the size is right already */
    if (ftruncate(fd, sizeof(Nano7Link)) < 0) {
        struct stat st;

        if (fstat(fd, &st) < 0 || st.st_size < sizeof(Nano7Link)) {
            fprintf(stderr, "[nano7-link] %s: size\n", name);
            close(fd);
            return;
        }
    }
    p = mmap(NULL, sizeof(Nano7Link), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (p == MAP_FAILED) {
        return;
    }
    lnk.shm = p;
    lnk.shm->g_beat = 0;
    lnk.seq = lnk.shm->h_seq;           /* a request to an earlier QEMU */
    lnk.shm->g_ack = lnk.seq;
    link_unknown(lnk.shm);
    lnk.shm->gen++;
    __atomic_store_n(&lnk.shm->magic, NANO7_LINK_MAGIC, __ATOMIC_RELEASE);
    lnk.timer = timer_new_ms(QEMU_CLOCK_REALTIME, link_tick, s);
    timer_mod(lnk.timer, qemu_clock_get_ms(QEMU_CLOCK_REALTIME) + LINK_POLL_MS);
}

static void pmu_rtc_sync(Nano7PmuState *s);

#define PMU_ALARM       0x04        /* reg 1 */

/* guest ns since the clocks started, standby included */
static int64_t pmu_rtc_ns(void)
{
    return nano7_now_ns();
}

static void pmu_alarm_event(Nano7PmuState *s)
{
    nano7_pmu_raise(1, PMU_ALARM);
}

/* The event comes when the counter gets to the alarm, not while it is past
 * it: the OS leaves an old alarm switched on.  pmu_alarm_from = the counter
 * (ms) when the OS set it, or when the loaded state was saved. */
static int64_t pmu_alarm_from;

static int64_t pmu_rtc_ms(Nano7PmuState *s)
{
    return s->rtc_base * 1000 + pmu_rtc_ns() / 1000000;
}

static void pmu_alarm_due(void *opaque)
{
    Nano7PmuState *s = opaque;
    int64_t at = ldl_le_p(&s->regs[0x45]) & 0xffffffffll, now;

    if (!(s->regs[0x49] & 1) || at * 1000 <= pmu_alarm_from) {
        return;
    }
    if (link_timer_lent(at + ldl_le_p(&s->regs[0x74]))) {
        timer_mod(pmu_alarm_timer, qemu_clock_get_ms(QEMU_CLOCK_REALTIME) +
                  LINK_POLL_MS);
        return;
    }
    pmu_rtc_sync(s);
    now = pmu_rtc_ms(s);
    if (at * 1000 > now) {
        timer_mod(pmu_alarm_timer, qemu_clock_get_ms(QEMU_CLOCK_REALTIME) +
                  MIN(at * 1000 - now, 3600 * 1000));
        return;
    }
    fprintf(stderr, "[nano7-pmu] t=%.3f s alarm, %.1f s ago\n",
            nano7_now_ns() / 1e9, now / 1e3 - at);
    pmu_alarm_from = now;
    pmu_alarm_event(s);
}

static bool pmu_write(void *opaque, uint8_t v)
{
    Nano7PmuState *s = opaque;
    uint8_t r;

    if (!s->have_ptr) {
        s->ptr = v;
        s->have_ptr = true;
        return true;
    }
    r = s->ptr++;
    pmu_log(s, r, true, v);
    if (r >= 1 && r <= 4) {
        s->regs[r] &= ~v;               /* event status: W1C */
        pmu_line(s);
    } else if (r >= 5 && r <= 8) {
        /* levels are inputs */
    } else if (r >= 0x31 && r <= 0x32) {
        /* ADC result: read-only */
    } else if (r >= 0x3c && r <= 0x3f) {
        /* temperature measurement: read-only */
    } else if (r >= 0x40 && r <= 0x43) {
        /* RTC counter: read-only */
    } else if (r == 0x30) {
        pmu_adc(s, v);
    } else if (r == 0x10) {
        /* display power rails (0x68 on; 0x00 when the OS goes to sleep,
         * 0x08 / 0x28 / 0x68 while waking): black screen while off */
        s->regs[r] = v;
        nano7_ui_set_display(v != 0);
    } else {
        s->regs[r] = v;
        if (r >= 0x45 && r <= 0x49) {
            pmu_alarm_from = pmu_rtc_ms(s);
            timer_mod(pmu_alarm_timer,      /* when the last one is in */
                      qemu_clock_get_ms(QEMU_CLOCK_REALTIME) + 20);
        }
        /* A tap can arrive before the next link poll. Publish the
         * backlight transition as soon as the OS commits it. */
        if (r == 0x26 && lnk.shm) {
            lnk.shm->g_screen = panel_lit(s);
        }
        if (r == 0x25 || r == 0x26) {   /* the OS writes 0x24 first */
            pmu_backlight(s);
        }
    }
    return true;
}

/* rtc=snapshot: start the RTC at the OS's cached time of day (taken as
 * UTC, the way the status bar shows RTC time), so both clock sources agree */
static void pmu_rtc_from_snapshot(Nano7PmuState *s)
{
    uint8_t c[12];
    GDateTime *dt;

    s->rtc_from_snapshot = false;
    address_space_read(&address_space_memory, PMU_TOD_CACHE,
                       MEMTXATTRS_UNSPECIFIED, c, sizeof(c));
    dt = g_date_time_new_utc(c[0] | c[1] << 8, c[2], c[3], c[8], c[9], c[10]);
    if (!dt) {
        fprintf(stderr, "[nano7-pmu] RTC: no valid time-of-day cache at "
                "0x%08x, keeping unix %" PRId64 "\n", PMU_TOD_CACHE,
                s->rtc_base + PMU_RTC_OFFSET);
        return;
    }
    s->rtc_base = g_date_time_to_unix(dt) - PMU_RTC_OFFSET;
    fprintf(stderr, "[nano7-pmu] RTC: snapshot time %04u-%02u-%02u %02u:%02u:"
            "%02u -> unix %" PRId64 "\n", c[0] | c[1] << 8, c[2], c[3], c[8],
            c[9], c[10], g_date_time_to_unix(dt));
    g_date_time_unref(dt);
}

/*
 * The host's time zone is a link that is deleted and made again when the user
 * picks another one.  iOS 5's libc looks at it when it hears of a change; when
 * that is in between it goes to UTC, and stays there.  So it gets the name
 * from here.
 */
static struct tm *pmu_localtime(const time_t *t)
{
    static char was[96];
    static int fixed = -1;              /* the user has set TZ */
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

/* rtc=host: the counter base for the host's local time (the OS keeps local
 * time in the RTC and shifts it when the user picks another time zone) */
static int64_t pmu_rtc_host_base(Nano7PmuState *s)
{
    time_t now = time(NULL);

    return (int64_t)now + pmu_localtime(&now)->tm_gmtoff -
           (int64_t)ldl_le_p(&s->regs[0x74]) -
           pmu_rtc_ns() / NANOSECONDS_PER_SECOND;
}

/* the counter's base, if it is still to be found */
static void pmu_rtc_sync(Nano7PmuState *s)
{
    if (s->rtc_from_snapshot) {
        pmu_rtc_from_snapshot(s);
    }
    if (s->rtc_resync) {
        /* rtc=host after a state load: the saved base would bring back the
         * time of the save; put the RTC on the host's clock again, keeping
         * the OS's own offset (0x74) */
        s->rtc_resync = false;
        s->rtc_base = pmu_rtc_host_base(s);
        fprintf(stderr, "[nano7-pmu] RTC back on the host clock after a "
                "state load (unix %" PRId64 ")\n", (int64_t)time(NULL));
    }
}

static uint8_t pmu_read(void *opaque)
{
    Nano7PmuState *s = opaque;
    uint8_t r = s->ptr++;

    if (r == 0x40) {        /* latch the RTC counter for 0x40..0x43 */
        pmu_rtc_sync(s);
        stl_le_p(&s->regs[0x40], s->rtc_base + nano7_now_ns() /
                                 NANOSECONDS_PER_SECOND);
    }
    if (r >= 5 && r <= 8) {
        pmu_level_ns[r - 5] = nano7_now_ns();
    }
    pmu_log(s, r, false, s->regs[r]);
    return s->regs[r];
}

void nano7_pmu_raise(unsigned reg, uint8_t bits)
{
    Nano7PmuState *s = pmu_singleton;

    if (s && reg >= 1 && reg <= 4 && (s->regs[reg] & bits) != bits) {
        s->regs[reg] |= bits;
        pmu_line(s);
    }
}

void nano7_pmu_set_temp(float celsius)
{
    Nano7PmuState *s = pmu_singleton;
    int r5 = 500 + (int)lrintf(MAX(celsius, 0.f) * 1.25f);

    if (!s) {
        return;
    }
    r5 = MIN(r5, 1023);
    /* 0x3c: bits 3:2 = r5 low bits (r6 / a low bits 0), 0x3d = r5 >> 2,
     * 0x3e = r6 >> 2 = 125, 0x3f = a >> 2 = 125 */
    s->regs[0x3c] = (r5 & 3) << 2;
    s->regs[0x3d] = r5 >> 2;
    s->regs[0x3e] = 0x7d;
    s->regs[0x3f] = 0x7d;
}

/*
 * One change of a button, once the OS has seen the change before it: on a
 * slow host its event task reads the levels 300-500 ms after the event, and
 * a press that was over by then never happened. So the changes queue, and
 * two quick clicks stay two. Nothing tells when the volume keys' task has
 * looked (it debounces for 10 ms), so these get a fixed time. With the panel
 * off a press lasts PMU_MIN_HOLD_MS: the OS misses shorter ones when it has
 * to come out of deep sleep first. After 3 s nobody is waited for.
 */
static void pmu_btn_step(Nano7PmuState *s, int btn)
{
    const PmuBtn *b = &pmu_btns[btn];
    typeof(&pmu_keys[0]) k = &pmu_keys[btn];
    bool vol = !b->lvl_reg, lit = (s->regs[0x26] & 3) != 2;
    bool pressed = !k->down;
    int64_t now = nano7_now_ns(), t;

    if (!k->todo) {
        return;
    }
    if (k->ns > now) {                  /* the clock started over */
        k->ns = 0;
    }
    t = k->ns + (pressed ? (vol ? 60 : 40) :
                 MAX(k->hold_ms, vol ? 100 : lit ? 40 : PMU_MIN_HOLD_MS)) *
                1000000LL;
    if (now >= t && !vol && pmu_level_ns[b->lvl_reg - 5] <= k->ns &&
        now - k->ns < 3000000000LL) {
        t = now + 10000000LL;
    }
    if (now < t) {
        nano7_timer_mod(s->release_timer[btn], t);
        return;
    }
    k->down = pressed;
    k->ns = now;
    k->todo--;
    if (!pressed) {
        k->hold_ms = 0;
    }
    if (k->todo) {
        nano7_timer_mod(s->release_timer[btn], now + 40000000LL);
    }
    if (vol) {
        /* GPIOButtonManagerTask (0x080de2cc): both edges, 10 ms debounce,
         * emits 0x08408570(8 up / 7 down, 1/0) */
        nano7_gpio_set_level(btn == NANO7_BTN_VOLUP ? NANO7_GPIO_VOL_UP :
                             NANO7_GPIO_VOL_DOWN, !pressed);
        fprintf(stderr, "[nano7-pmu] t=%.3f s button %s %s\n",
                now / 1e9, b->name, pressed ? "pressed" : "released");
        return;
    }
    if (pressed) {
        s->regs[b->lvl_reg] &= ~b->lvl_bit;
    } else {
        s->regs[b->lvl_reg] |= b->lvl_bit;
    }
    s->regs[3] |= b->ev_bit;
    s->trace_left = 64;
    fprintf(stderr, "[nano7-pmu] t=%.3f s button %s %s\n",
            now / 1e9, b->name, pressed ? "pressed" : "released");
    pmu_line(s);
}

void nano7_pmu_button(int btn, bool pressed)
{
    Nano7PmuState *s = pmu_singleton;

    if (!s || btn < 0 || btn >= NANO7_BTN_COUNT ||
        pressed == (pmu_keys[btn].down ^ (pmu_keys[btn].todo & 1))) {
        return;
    }
    nano7_lcd_touched();
    if (++pmu_keys[btn].todo > 6) {
        pmu_keys[btn].todo -= 2;        /* one click too many */
    }
    pmu_btn_step(s, btn);
}

/* after a state load: a button that was down when the state was saved, and
 * that nobody holds now */
static QEMUTimer *pmu_btn_loaded_timer;

static void pmu_btn_loaded(void *opaque)
{
    Nano7PmuState *s = opaque;
    int i;

    for (i = 0; i < NANO7_BTN_COUNT; i++) {
        const PmuBtn *b = &pmu_btns[i];

        if (pmu_keys[i].down) {
            continue;
        }
        if (!b->lvl_reg) {
            nano7_gpio_set_level(i == NANO7_BTN_VOLUP ? NANO7_GPIO_VOL_UP :
                                 NANO7_GPIO_VOL_DOWN, 1);
        } else if (!(s->regs[b->lvl_reg] & b->lvl_bit)) {
            s->regs[b->lvl_reg] |= b->lvl_bit;
            nano7_pmu_raise(3, b->ev_bit);
        }
    }
}

static void pmu_step_home(void *o)  { pmu_btn_step(o, NANO7_BTN_HOME); }
static void pmu_step_power(void *o) { pmu_btn_step(o, NANO7_BTN_POWER); }
static void pmu_step_play(void *o)  { pmu_btn_step(o, NANO7_BTN_PLAY); }
static void pmu_step_volup(void *o) { pmu_btn_step(o, NANO7_BTN_VOLUP); }
static void pmu_step_voldown(void *o) { pmu_btn_step(o, NANO7_BTN_VOLDOWN); }

static void pmu_tap(int btn, uint32_t hold_ms)
{
    pmu_keys[btn].hold_ms = hold_ms;
    nano7_pmu_button(btn, true);
    nano7_pmu_button(btn, false);
}

/* NANO7_GUEST_WATCH=ADDR:LEN[,ADDR:LEN...] (hex): sample these guest RAM
 * ranges every 5 ms of guest time and log each change, with the time, so
 * button presses can be followed past the PMU (e.g. the OS's button event
 * table 0x089a549c, 24 bytes per id, Home = id 1 at 0x089a54b4). Read-only
 * diagnostics; off unless set. */
#define WATCH_MAX 8
static struct { uint32_t addr, len; uint8_t last[64]; bool primed; }
    watch[WATCH_MAX];
static unsigned nwatch, watch_lines;
static QEMUTimer *watch_timer;

static void pmu_watch_tick(void *opaque)
{
    unsigned i, j;

    for (i = 0; i < nwatch; i++) {
        uint8_t cur[64];

        address_space_read(&address_space_memory, watch[i].addr,
                           MEMTXATTRS_UNSPECIFIED, cur, watch[i].len);
        if (watch[i].primed && !memcmp(cur, watch[i].last, watch[i].len)) {
            continue;
        }
        if (watch_lines++ < 5000) {
            char hex[64 * 3 + 1];

            for (j = 0; j < watch[i].len; j++) {
                sprintf(hex + 3 * j, "%02x%c", cur[j],
                        watch[i].primed && cur[j] != watch[i].last[j] ? '*' : ' ');
            }
            fprintf(stderr, "[nano7-watch] t=%.3f s 0x%08x: %s\n",
                    nano7_now_ns() / 1e9, watch[i].addr, hex);
        }
        memcpy(watch[i].last, cur, watch[i].len);
        watch[i].primed = true;
    }
    timer_mod_ns(watch_timer, nano7_deadline(nano7_now_ns() + 5000000LL));
}

static void pmu_watch_init(void)
{
    const char *e = getenv("NANO7_GUEST_WATCH");
    g_auto(GStrv) items = NULL;
    unsigned i;

    if (!e || !*e) {
        return;
    }
    items = g_strsplit(e, ",", WATCH_MAX);
    for (i = 0; items[i] && nwatch < WATCH_MAX; i++) {
        char *colon = strchr(items[i], ':');
        uint32_t len = colon ? strtoul(colon + 1, NULL, 16) : 4;

        watch[nwatch].addr = strtoul(items[i], NULL, 16);
        watch[nwatch].len = MAX(1, MIN(len, 64));
        nwatch++;
    }
    watch_timer = timer_new_ns(QEMU_CLOCK_VIRTUAL, pmu_watch_tick, NULL);
    timer_mod_ns(watch_timer, nano7_deadline(nano7_now_ns() + 5000000LL));
}

static void pmu_script_tick(void *opaque)
{
    Nano7PmuState *s = opaque;
    int64_t now = nano7_now_ns();

    while (s->next < s->nscript && s->script[s->next].at_ns <= now) {
        pmu_tap(s->script[s->next].btn, s->script[s->next].hold_ms);
        s->next++;
    }
    if (s->next < s->nscript) {
        nano7_timer_mod(s->script_timer, s->script[s->next].at_ns);
    }
}

static void pmu_parse_script(Nano7PmuState *s, const char *script)
{
    g_auto(GStrv) items = g_strsplit_set(script, "/;", -1);
    int i, b;

    for (i = 0; items[i] && s->nscript < PMU_SCRIPT_MAX; i++) {
        g_auto(GStrv) f = g_strsplit(items[i], ":", 3);
        PmuEvent *e = &s->script[s->nscript];

        if (!f[0] || !f[1]) {
            fprintf(stderr, "[nano7-pmu] bad buttons item '%s'\n", items[i]);
            exit(1);
        }
        e->btn = -1;
        for (b = 0; b < NANO7_BTN_COUNT; b++) {
            if (!strcmp(f[1], pmu_btns[b].name)) {
                e->btn = b;
            }
        }
        if (e->btn < 0) {
            fprintf(stderr, "[nano7-pmu] unknown button '%s' (home, power, "
                    "play, volup, voldown)\n", f[1]);
            exit(1);
        }
        e->at_ns = (int64_t)(g_ascii_strtod(f[0], NULL) * 1e9);
        e->hold_ms = f[2] ? atoi(f[2]) : PMU_HOLD_MS;
        s->nscript++;
    }
    if (s->nscript) {
        nano7_timer_mod(s->script_timer, s->script[0].at_ns);
    }
}

/* keyboard (VNC / display window / monitor `sendkey`): h / Esc / Home home,
 * p power, space play, Up / = / keypad + volume up, Down / - / keypad -
 * volume down */
bool nano7_pmu_key(int qcode, bool down)
{
    int btn;

    switch (qcode) {
    case Q_KEY_CODE_H:
    case Q_KEY_CODE_ESC:
    case Q_KEY_CODE_HOME:  btn = NANO7_BTN_HOME;  break;
    case Q_KEY_CODE_P:     btn = NANO7_BTN_POWER; break;
    case Q_KEY_CODE_SPC:   btn = NANO7_BTN_PLAY;  break;
    case Q_KEY_CODE_UP:
    case Q_KEY_CODE_EQUAL:
    case Q_KEY_CODE_KP_ADD:   btn = NANO7_BTN_VOLUP;   break;
    case Q_KEY_CODE_DOWN:
    case Q_KEY_CODE_MINUS:
    case Q_KEY_CODE_KP_SUBTRACT: btn = NANO7_BTN_VOLDOWN; break;
    default:               return false;
    }
    nano7_pmu_button(btn, down);
    return true;
}

/* a state saved with other external power: the OS learns of the change from
 * the PMU event it gets when a cable is pulled or plugged (reg 1 bit 7) */
static void pmu_power_changed(void *opaque)
{
    nano7_pmu_raise(1, 0x80);
}


static int pmu_post_load(void *opaque, int version_id)
{
    Nano7PmuState *s = opaque;

    if (s->regs[0x05] != s->ext_power) {
        if (!lnk.shm || !lnk.shm->h_batt) {     /* otherwise link_battery() */
            s->regs[0x05] = s->ext_power;
            timer_mod(s->power_timer,
                      qemu_clock_get_ms(QEMU_CLOCK_REALTIME) + 200);
        }
    }
    pmu_batt.told = false;
    timer_mod(pmu_btn_loaded_timer, qemu_clock_get_ms(QEMU_CLOCK_REALTIME) + 300);
    timer_mod(pmu_alarm_timer, qemu_clock_get_ms(QEMU_CLOCK_REALTIME) + 500);
    pmu_backlight(s);
    s->rtc_resync = s->rtc_host;
    return 0;
}

static const VMStateDescription vmstate_pmu = {
    .name = "nano7-pmu",
    .version_id = 1,
    .minimum_version_id = 1,
    .post_load = pmu_post_load,
    .fields = (const VMStateField[]) {
        VMSTATE_UINT8_ARRAY(regs, Nano7PmuState, 256),
        VMSTATE_UINT8(ptr, Nano7PmuState),
        VMSTATE_BOOL(have_ptr, Nano7PmuState),
        VMSTATE_INT64(rtc_base, Nano7PmuState),
        VMSTATE_BOOL(rtc_from_snapshot, Nano7PmuState),
        VMSTATE_UINT32(next, Nano7PmuState),
        VMSTATE_TIMER_PTR(script_timer, Nano7PmuState),
        VMSTATE_TIMER_PTR_ARRAY(release_timer, Nano7PmuState,
                                NANO7_BTN_COUNT),
        VMSTATE_END_OF_LIST()
    }
};

void nano7_pmu_attach(Nano7I2CBus *bus, const char *script, const char *rtc)
{
    int i;
    Nano7PmuState *s = g_new0(Nano7PmuState, 1);
    Nano7I2CSlave sl = {
        .addr = PMU_ADDR, .opaque = s,
        .start = pmu_start, .write = pmu_write, .read = pmu_read,
    };

    nano7_gpio_model_pin(NANO7_GPIO_PMU_IRQ, 1);   /* event line idle high */
    s->trace = getenv("NANO7_PMU_TRACE") != NULL;
    s->regs[7] = 0x30;      /* home, power released */
    s->regs[8] = 0x02;      /* play/pause released */
    if (getenv("NANO7_USB_POWER")) {
        s->regs[0x05] = 0x48;   /* external power present, charger good */
    }
    if (getenv("NANO7_BATTERY_DRAIN")) {
        double min = atof(getenv("NANO7_BATTERY_DRAIN"));

        s->drain_ns = (int64_t)((min > 0 ? min : 30) * 60e9);
        s->drain_t0 = nano7_now_ns();
        s->regs[0x05] = 0x00;           /* on battery */
        fprintf(stderr, "[nano7-pmu] battery drain: %.0f -> %.0f mV over "
                "%.1f guest minutes, no external power\n",
                (double)PMU_DRAIN_FROM, (double)PMU_DRAIN_TO,
                s->drain_ns / 60e9);
    }
    s->ext_power = s->regs[0x05];
    s->power_timer = timer_new_ms(QEMU_CLOCK_REALTIME, pmu_power_changed, s);
    pmu_btn_loaded_timer = timer_new_ms(QEMU_CLOCK_REALTIME, pmu_btn_loaded, s);
    pmu_alarm_timer = timer_new_ms(QEMU_CLOCK_REALTIME, pmu_alarm_due, s);
    s->regs[0x29] = 0x06;   /* charger enabled, 500 mA input limit */
    s->regs[0x3c] = 0x08;   /* temperature fields: A 500, r5 530, r6 500 */
    s->regs[0x3d] = 0x84;
    s->regs[0x3e] = 0x7d;
    s->regs[0x3f] = 0x7d;
    {
        bool snap = !rtc || !strcmp(rtc, "snapshot");
        int64_t now = (snap || !strcmp(rtc, "host")) ? (int64_t)time(NULL) :
                      g_ascii_strtoll(rtc, NULL, 0);

        s->rtc_from_snapshot = snap;
        s->rtc_host = rtc && !strcmp(rtc, "host");

        stl_le_p(&s->regs[0x74], PMU_RTC_OFFSET);
        s->rtc_base = now - PMU_RTC_OFFSET;
        if (!snap) {
            fprintf(stderr, "[nano7-pmu] RTC: unix %" PRId64 " (counter %"
                    PRId64 " + offset 0x%08x)\n", now, s->rtc_base,
                    PMU_RTC_OFFSET);
        }
    }
    pmu_singleton = s;
    vmstate_register_any(NULL, &vmstate_pmu, s);
    link_open(s);
    s->script_timer = timer_new_ns(QEMU_CLOCK_VIRTUAL, pmu_script_tick, s);
    s->release_timer[NANO7_BTN_HOME] =
        timer_new_ns(QEMU_CLOCK_VIRTUAL, pmu_step_home, s);
    s->release_timer[NANO7_BTN_POWER] =
        timer_new_ns(QEMU_CLOCK_VIRTUAL, pmu_step_power, s);
    s->release_timer[NANO7_BTN_PLAY] =
        timer_new_ns(QEMU_CLOCK_VIRTUAL, pmu_step_play, s);
    s->release_timer[NANO7_BTN_VOLUP] =
        timer_new_ns(QEMU_CLOCK_VIRTUAL, pmu_step_volup, s);
    s->release_timer[NANO7_BTN_VOLDOWN] =
        timer_new_ns(QEMU_CLOCK_VIRTUAL, pmu_step_voldown, s);
    nano7_clock_track(s->script_timer, true);
    pmu_watch_init();
    for (i = 0; i < NANO7_BTN_COUNT; i++) {
        nano7_clock_track(s->release_timer[i], true);
    }
    nano7_gpio_model_pin_both_edges(NANO7_GPIO_VOL_UP, 1);     /* idle high */
    nano7_gpio_model_pin_both_edges(NANO7_GPIO_VOL_DOWN, 1);
    nano7_i2c_add_slave(bus, &sl);
    nano7_i2c_regfile_read(bus, TRISTAR_ADDR, tristar_read);
    if (script) {
        pmu_parse_script(s, script);
    }
}
