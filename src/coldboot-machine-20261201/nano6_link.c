/*
 * nano6_link.c -- the nano 6 and the iOS app as one player.
 *
 * The same shared memory and the same words as the nano 7 (nano7_link.h), so
 * the app's side (ios/link.m) can be the same too.  What is different is
 * where the nano 6 keeps its own state: not in the OS's settings but in its
 * chips.  The volume is in the PMU's volume keys (8 per press, 0..256), the
 * brightness in the PMU's backlight registers (0x64..0x180).
 *
 * The app asks for one change at a time: it writes h_cmd and h_arg, then
 * h_seq (release); this side does it the way a user would (the keys), or,
 * for the brightness, by setting the level in the PMU, and then sets
 * g_ack = h_seq.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include "qemu/timer.h"
#include "qemu/error-report.h"
#include <sys/mman.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include "nano7_link.h"
#include "nano6_link.h"
#include "nano6_i2c.h"
#include "nano6_lcd.h"
#include "nano7_i2s.h"
#include "nano7_pmu.h"     /* the buttons: NANO7_BTN_* */

#define N6_LINK_POLL_MS    100
#define N6_LINK_VOL_STEP   8         /* the nano's own volume keys */
#define N6_LINK_VOL_MAX    256
#define N6_LINK_BRI_MIN    0x64u     /* the PMU's backlight codes */
#define N6_LINK_BRI_MAX    0x180u
#define N6_LINK_BRI_SPAN   (N6_LINK_BRI_MAX - N6_LINK_BRI_MIN)

static bool n6_trace;

static struct {
    Nano7Link *shm;
    QEMUTimer *timer;
    uint32_t seq, cmd, arg;
    unsigned volume;             /* the nano's volume, 0..256 */
    unsigned settle;             /* polls after a volume key */
    int hud;
    bool calibrated, correcting;
    unsigned target;
    unsigned raw, sample;        /* DAC writes can arrive one byte at a time */
    unsigned nominal;            /* the code the OS writes when it is not dim */
    bool nominal_valid;
    int forced;                  /* the level the app asked for, -1: the nano's */
    bool panel_off;              /* the app's shallow sleep */
    bool busy;
} n6 = { .forced = -1 };         /* also without a link: 0 would dim the panel */

/* the nano's brightness level (0..100) and the PMU's code for it */
static unsigned n6_dac(unsigned level)
{
    unsigned c = N6_LINK_BRI_MIN + (level * N6_LINK_BRI_SPAN) / 100;

    return MIN(c, N6_LINK_BRI_MAX);
}

static unsigned n6_inv_dac(unsigned code)
{
    unsigned level;

    if (code <= N6_LINK_BRI_MIN) {
        return 0;
    }
    level = ((code - N6_LINK_BRI_MIN) * 100 + N6_LINK_BRI_SPAN / 2) /
            N6_LINK_BRI_SPAN;
    return MIN(level, 100);
}

/* the app's level, the OS's own dimming: the OS writes 0x64 when it dims */
unsigned nano6_link_backlight(unsigned guest_code)
{
    n6.raw = guest_code;
    if (n6.forced >= 0) {
        if (guest_code <= N6_LINK_BRI_MIN) {
            return guest_code;   /* the OS dimmed it */
        }
        return n6_dac(n6.forced);
    }
    return guest_code;
}

/* A restored panel can start dim. Its first stable awake value is a
 * baseline, even when iOS already sent a level. Ignore split DAC writes
 * and dim/wake transitions until we see the same code on two polls. */
static void n6_sample_backlight(void)
{
    unsigned code = n6.raw;

    if (code != n6.sample) {
        n6.sample = code;
        return;
    }
    if (code <= N6_LINK_BRI_MIN || code == n6.nominal ||
        n6.panel_off || !nano6_pmu_panel_lit()) {
        return;
    }
    if (n6.nominal_valid) {
        n6.forced = -1;
    }
    n6.nominal = code;
    n6.nominal_valid = true;
    if (n6_trace) {
        fprintf(stderr, "[nano6-link] nominal=0x%x forced=%d\n", code, n6.forced);
    }
    nano6_pmu_refresh_backlight();
}

bool nano6_link_lit(bool guest_lit)
{
    return guest_lit && !n6.panel_off;
}

void nano6_link_volume(int delta)
{
    int v = (int)n6.volume + delta * N6_LINK_VOL_STEP;

    /* Only calibrate the initial estimate. A HUD already on screen can
     * lag a rapid series of presses by several steps. */
    n6.settle = n6.calibrated ? 0 : 12;
    n6.hud = -1;
    n6.volume = v < 0 ? 0 : (v > N6_LINK_VOL_MAX ? N6_LINK_VOL_MAX : (unsigned)v);
}

/* one volume key, the way a user does it */
static void n6_volume_key(int up)
{
    nano6_pmu_button(up ? NANO7_BTN_VOLUP : NANO7_BTN_VOLDOWN, true);
    nano6_pmu_button(up ? NANO7_BTN_VOLUP : NANO7_BTN_VOLDOWN, false);
}

/* Setup screens can swallow keys, and a restored session need not start
 * at half volume. Check two settled frames after a burst. Correct at most
 * once, never feed intermediate steps back to the host. */
static bool n6_volume_ready(void)
{
    int diff = (int)n6.target - (int)n6.volume;

    /* RetailOS must consume both edges before another press or ack. */
    if (nano6_pmu_volume_busy()) {
        return false;
    }
    if ((n6.cmd == NANO7_LINK_VOLUME || n6.correcting) &&
        abs(diff) > N6_LINK_VOL_STEP / 2) {
        if (n6_trace) {
            fprintf(stderr, "[nano6-link] seq=%u key=%s volume=%u target=%u\n",
                    n6.seq, diff > 0 ? "up" : "down", n6.volume, n6.target);
        }
        n6_volume_key(diff > 0);
        return false;
    }
    if (n6.settle) {
        int hud;

        if (--n6.settle > 4) {
            return false;
        }
        hud = nano6_lcd_volume_hud();

        /* On the touch 4 the overlay may take several polls to fade in. */
        if (n6.settle && (hud < 0 || hud != n6.hud)) {
            n6.hud = hud;
            return false;
        }
        n6.settle = 0;
        if (n6_trace) {
            fprintf(stderr, "[nano6-link] hud=%d prev=%d volume=%u correcting=%d\n",
                    hud, n6.hud, n6.volume, n6.correcting);
        }
        n6.calibrated = hud >= 0 && hud == n6.hud;
        if (n6.calibrated && (unsigned)hud != n6.volume) {
            n6.target = n6.volume;
            n6.volume = hud;
            n6.correcting = true;
            return false;
        }
    }
    n6.correcting = false;
    return true;
}

static void n6_link_tick(void *opaque)
{
    Nano7Link *l = n6.shm;
    unsigned seq;
    bool ready;

    if (!l) {
        return;
    }
    n6_sample_backlight();
    seq = __atomic_load_n(&l->h_seq, __ATOMIC_ACQUIRE);
    if (seq != n6.seq) {
        n6.seq = seq;
        n6.cmd = l->h_cmd;
        n6.arg = l->h_arg;
        if (n6_trace) {
            fprintf(stderr, "[nano6-link] seq=%u cmd=%u h_arg=%u volume=%u busy=%d\n",
                    seq, n6.cmd, n6.arg, n6.volume, nano6_pmu_volume_busy());
        }
        if (n6.cmd == NANO7_LINK_VOLUME) {
            n6.target = MIN(n6.arg, N6_LINK_VOL_MAX);
            n6.correcting = false;
        }
    }
    ready = n6_volume_ready();

    if (ready) {
        l->g_volume = n6.volume;
    }
    switch (n6.cmd) {
    case NANO7_LINK_VOLUME:
        if (ready) {
            n6.cmd = 0;
        }
        break;
    case NANO7_LINK_BRIGHT:
        n6.forced = MIN(n6.arg, 100);
        nano6_pmu_refresh_backlight();
        n6.cmd = 0;
        break;
    case NANO7_LINK_SCREEN:
        /* the app's shallow sleep: the panel is blank, the OS keeps running */
        n6.panel_off = n6.arg == 2;
        nano6_pmu_refresh_backlight();
        n6.cmd = 0;
        break;
    case NANO7_LINK_ACTIVITY:
        /* the nano 6's OS has no way to be told: it only sleeps when nobody
         * touches it.  The app's own touches reach it anyway. */
        n6.cmd = 0;
        break;
    default:
        n6.cmd = 0;
        break;
    }
    l->g_bright = n6.forced >= 0 ? (unsigned)n6.forced :
                  (n6.nominal_valid ? n6_inv_dac(n6.nominal) : 0);
    if (n6_trace) {
        static unsigned last_vol = ~0u, last_bri = ~0u;

        if (last_vol != l->g_volume || last_bri != l->g_bright) {
            fprintf(stderr, "[nano6-link] t=%.3fs volume=%u bright=%u "
                    "(forced=%d code=0x%x)\n",
                    qemu_clock_get_ns(QEMU_CLOCK_REALTIME) / 1e9,
                    l->g_volume, l->g_bright, n6.forced, n6.nominal);
            last_vol = l->g_volume;
            last_bri = l->g_bright;
        }
    }
    l->g_screen = nano6_link_lit(nano6_pmu_panel_lit());
    l->g_play = nano7_i2s_playing() ? NANO7_PLAY_PLAYING : NANO7_PLAY_NONE;
    {
        unsigned batt = __atomic_load_n(&l->h_batt, __ATOMIC_ACQUIRE);
        if (batt && batt <= 101) {
            nano6_pmu_set_host_battery(batt, l->h_power);
        }
    }
    l->g_beat = l->g_beat + 1 ? l->g_beat + 1 : 1;
    /* the answer comes when the request is done, not one tick later */
    n6.busy = n6.cmd != 0;
    if (!n6.busy) {
        __atomic_store_n(&l->g_ack, n6.seq, __ATOMIC_RELEASE);
    }
    timer_mod(n6.timer, qemu_clock_get_ms(QEMU_CLOCK_REALTIME) + N6_LINK_POLL_MS);
}

void nano6_link_init(void)
{
    const char *name = getenv("NANO6_LINK");
    int fd;
    void *p;

    if (!name || !*name) {
        return;
    }
#ifdef NANO_SELF_IOS
    if (strncmp(name, "file:", 5)) {
        return;
    }
    fd = open(name + 5, O_RDWR | O_CREAT, 0600);
#else
    fd = shm_open(name, O_RDWR | O_CREAT, 0666);
#endif
    if (fd < 0) {
        fprintf(stderr, "[nano6-link] %s: %s\n", name, strerror(errno));
        return;
    }
    /* the app sizes it once: a second time fails, and the size is right */
    if (ftruncate(fd, sizeof(Nano7Link)) < 0) {
        struct stat st;

        if (fstat(fd, &st) < 0 || st.st_size < sizeof(Nano7Link)) {
            fprintf(stderr, "[nano6-link] %s: size\n", name);
            close(fd);
            return;
        }
    }
    p = mmap(NULL, sizeof(Nano7Link), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (p == MAP_FAILED) {
        return;
    }
    n6_trace = getenv("NANO6_LINK_TRACE") != NULL;
    if (n6_trace) {
        struct stat st;
#ifdef NANO_SELF_IOS
        int f = open(name + 5, O_RDONLY);
#else
        int f = shm_open(name, O_RDONLY, 0666);
#endif

        if (f >= 0) {
            if (fstat(f, &st) < 0) {
                memset(&st, 0, sizeof(st));
            }
            fprintf(stderr, "[nano6-link] shm %s dev=%u ino=%u\n", name,
                    (unsigned)st.st_dev, (unsigned)st.st_ino);
            close(f);
        } else {
            fprintf(stderr, "[nano6-link] shm %s: %s\n", name, strerror(errno));
        }
    }
    n6.shm = p;
    n6.shm->g_beat = 0;
    n6.seq = n6.shm->h_seq;
    n6.shm->g_ack = n6.seq;
    n6.shm->gen++;
    n6.volume = 128;              /* the nano's own middle */
    n6.forced = -1;
    __atomic_store_n(&n6.shm->magic, NANO7_LINK_MAGIC, __ATOMIC_RELEASE);
    n6.timer = timer_new_ms(QEMU_CLOCK_REALTIME, n6_link_tick, NULL);
    timer_mod(n6.timer, qemu_clock_get_ms(QEMU_CLOCK_REALTIME) + N6_LINK_POLL_MS);
}
