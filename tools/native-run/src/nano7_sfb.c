/*
 * nano7_sfb.c -- the panel picture in surfaces shared with NanoOnTouch4.app.
 *
 * The app makes a few IOSurfaces, which Core Animation can show as they are,
 * and names them in the environment:
 *   NANO7_FB_SURF=ID,ID,...  global IOSurfaces, 240 x 432 BGRA,
 *                            write-combined; after the picture of the first
 *                            one the app writes the index of the surface on
 *                            display, and in the next word the index of the
 *                            one it is putting there. Behind them, for
 *                            tools: word 2 counts the frames the OS sent to
 *                            the panel, word 3 is SFB_MAGIC, and the
 *                            SFB_TIMES words from 16 on hold when (us, a
 *                            ring; bit 0: the picture has changed). Words 5
 *                            and 6 come from the app: a time (us) at which
 *                            the screen was refreshed and how long that takes
 *                            (ns; 0: not known).
 *   NANO7_FB_FD=N            the write end of a pipe: one byte per frame,
 *                            the index of the surface that holds it
 * A frame costs one copy (0.3 ms for the whole panel; less when the LCD
 * model, nano7_lcd.c, writes it here itself), instead of the VNC
 * server's compare, copies and pixel conversion, the socket, and the app's
 * own copies. VNC stays for the input, and for a client that asks for the
 * picture: nano7_ui.c brings the VNC surface up to date only then.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include "nano7_lcd.h"
#include "nano7_sfb.h"

#define SFB_MAX     4
#define SFB_PIXELS  (NANO7_LCD_W * NANO7_LCD_H)
#define SFB_MAGIC   0x62663731      /* "17fb" */
#define SFB_TIMES   512

static struct {
    int n;                          /* surfaces; 0: off */
    int fd;
    int last;                       /* the surface sent last, -1: none */
    unsigned h, pixels;             /* height (432 for nano 7, 240 for nano 6) */
    uint64_t seq;
    volatile uint32_t *shown;
    const uint32_t *lent_px;        /* sfb_lend: the frame, NULL: none */
    int lent;                       /* and its surface */
    struct {
        uint32_t *px;
        uint64_t seq;               /* when it was sent */
        unsigned y0, y1;            /* rows it lacks */
    } s[SFB_MAX];
} sfb = { .last = -1, .h = NANO7_LCD_H, .pixels = SFB_PIXELS };

bool nano7_sfb_hold;

bool nano7_sfb_on(void)
{
    return sfb.n > 0;
}

#if defined(__APPLE__) && defined(__arm__)
#include <arm_neon.h>
#include <dlfcn.h>
#include <mach/mach_time.h>

/* The surface for the next frame: the one that was sent the longest ago, but
 * not the one on display, the one the app is putting up at the moment, or the
 * last one sent, which it puts up next. Of four surfaces one is always free.
 * The second word is read first: if the app gets done in between, the first
 * one names the same surface. */
static int sfb_pick(void)
{
    uint32_t next = sfb.shown[1], shown = sfb.shown[0];
    int k, best = -1;

    for (k = 0; k < sfb.n; k++) {
        if (k != sfb.last && k != shown && k != next &&
            (best < 0 || sfb.s[k].seq < sfb.s[best].seq)) {
            best = k;
        }
    }
    return best >= 0 ? best : (sfb.last + 1) % sfb.n;
}

/* nano7_lcd_surface: the LCD model puts the next frame of px there itself */
static uint32_t *sfb_lend(const uint32_t *px)
{
    int k = sfb_pick();

    sfb.s[k].y0 = 0;                /* until it is sent */
    sfb.s[k].y1 = sfb.h;
    sfb.lent = k;
    sfb.lent_px = px;
    return sfb.s[k].px;
}

static uint64_t sfb_now_us(void)
{
    static mach_timebase_info_data_t tb;

    if (!tb.denom) {
        mach_timebase_info(&tb);
    }
    return mach_absolute_time() * tb.numer / tb.denom / 1000;
}

/* nano7_lcd_sent */
static void sfb_sent(void)
{
    static uint32_t n;

    sfb.shown[16 + n % SFB_TIMES] = sfb_now_us() & ~1ull;
    sfb.shown[2] = ++n;
}

void nano7_sfb_sent(void)
{
    if (sfb.n) {
        sfb_sent();
    }
}

/* nano7_lcd_refresh_in: the app looks twice a second. It is in front of all
 * others only if that is not long ago. */
static bool sfb_refresh_in(int64_t *next, int64_t *period)
{
    uint32_t ns = sfb.shown[6], ago = (uint32_t)sfb_now_us() - sfb.shown[5];

    if (ns < 10000000 || ns > 25000000 || ago > 5000000) {
        return false;
    }
    *period = ns;
    *next = ns - ago * 1000LL % ns;
    return true;
}

void nano7_sfb_init(void)
{
    const char *ids = getenv("NANO7_FB_SURF"), *fd = getenv("NANO7_FB_FD");
    void *(*lookup)(uint32_t), *(*base)(void *);
    size_t (*bpr)(void *), (*size)(void *), (*ht)(void *);
    void *h;
    int n = 0;
    unsigned sh = NANO7_LCD_H;

    if (sfb.n || !ids || !fd || fcntl(atoi(fd), F_GETFD) < 0) {
        return;
    }
    h = dlopen("/System/Library/PrivateFrameworks/IOSurface.framework/"
               "IOSurface", RTLD_LAZY);
    if (!h) {
        return;
    }
    lookup = dlsym(h, "IOSurfaceLookup");
    base = dlsym(h, "IOSurfaceGetBaseAddress");
    bpr = dlsym(h, "IOSurfaceGetBytesPerRow");
    size = dlsym(h, "IOSurfaceGetAllocSize");
    ht = dlsym(h, "IOSurfaceGetHeight");
    if (!lookup || !base || !bpr || !size) {
        return;
    }
    while (n < SFB_MAX && *ids) {
        char *end;
        void *s = lookup(strtoul(ids, &end, 10));
        unsigned cur_h = (s && ht) ? (unsigned)ht(s) : NANO7_LCD_H;

        if (n == 0) {
            sh = cur_h;
        }
        if (end == ids || !s || bpr(s) != NANO7_LCD_W * 4 ||
            (sh != NANO7_LCD_H && sh != 240) || cur_h != sh ||
            size(s) < NANO7_LCD_W * sh * 4 + 4096) {
            fprintf(stderr, "[nano7-sfb] surface %d of \"%s\" is not usable\n",
                    n, getenv("NANO7_FB_SURF"));
            return;
        }
        sfb.s[n].px = base(s);
        sfb.s[n].y0 = 0;
        sfb.s[n].y1 = sh;
        n++;
        ids = *end == ',' ? end + 1 : end;
    }
    if (n < 2) {
        return;
    }
    sfb.h = sh;
    sfb.pixels = NANO7_LCD_W * sh;
    sfb.shown = sfb.s[0].px + sfb.pixels;
    sfb.fd = atoi(fd);
    fcntl(sfb.fd, F_SETFL, O_NONBLOCK);
    fcntl(sfb.fd, F_SETFD, FD_CLOEXEC);
    sfb.n = n;
    nano7_lcd_surface = sfb_lend;
    nano7_lcd_sent = sfb_sent;
    nano7_lcd_refresh_in = sfb_refresh_in;
    sfb.shown[2] = 0;
    sfb.shown[3] = SFB_MAGIC;
    fprintf(stderr, "[nano7-sfb] %d surfaces (%ux%u) shared with the app\n",
            n, NANO7_LCD_W, sh);
}

/* rows of XRGB to BGRA memory: the same bytes, opaque */
static void sfb_copy(uint32_t *d, const uint32_t *p, unsigned n)
{
    const uint32x4_t a = vdupq_n_u32(0xff000000);
    unsigned i;

    if (!p) {
        for (i = 0; i < n; i += 4) {
            vst1q_u32(d + i, a);
        }
        return;
    }
    for (i = 0; i < n; i += 16) {
        uint32x4_t x = vld1q_u32(p + i), y = vld1q_u32(p + i + 4);
        uint32x4_t z = vld1q_u32(p + i + 8), w = vld1q_u32(p + i + 12);

        __builtin_prefetch(p + i + 64);
        vst1q_u32(d + i, vorrq_u32(x, a));
        vst1q_u32(d + i + 4, vorrq_u32(y, a));
        vst1q_u32(d + i + 8, vorrq_u32(z, a));
        vst1q_u32(d + i + 12, vorrq_u32(w, a));
    }
}

void nano7_sfb_frame(const uint32_t *px, unsigned y0, unsigned y1)
{
    uint8_t b;
    int k;

    if (!sfb.n || y0 >= y1) {
        return;
    }
    for (k = 0; k < sfb.n; k++) {
        if (sfb.s[k].y0 >= sfb.s[k].y1) {
            sfb.s[k].y0 = y0;
            sfb.s[k].y1 = y1;
        } else {
            sfb.s[k].y0 = MIN(sfb.s[k].y0, y0);
            sfb.s[k].y1 = MAX(sfb.s[k].y1, y1);
        }
    }
    if (nano7_sfb_hold) {
        sfb.lent_px = NULL;
        return;
    }
    if (px && px == sfb.lent_px && y0 == 0 && y1 == sfb.h) {
        k = sfb.lent;
    } else {
        k = sfb_pick();
        y0 = sfb.s[k].y0;
        nano7_lcd_gram();
        sfb_copy(sfb.s[k].px + y0 * NANO7_LCD_W,
                 px ? px + y0 * NANO7_LCD_W : NULL,
                 (sfb.s[k].y1 - y0) * NANO7_LCD_W);
    }
    sfb.lent_px = NULL;
    sfb.s[k].y0 = sfb.s[k].y1 = 0;
    sfb.s[k].seq = ++sfb.seq;
    sfb.last = k;
    smp_mb();                       /* the picture before the message */
    b = k;
    while (write(sfb.fd, &b, 1) < 0 && errno == EINTR) {
        /* again */
    }
    if (sfb.shown[2]) {             /* that one was not like the one before */
        sfb.shown[16 + (sfb.shown[2] - 1) % SFB_TIMES] |= 1;
    }
}

/* ---- the CPU's clock ----
 *
 * The A4 drops to about 500 MHz, with slower caches and memory, as soon as
 * the CPU goes idle, even for 1 ms, and returns to 800 MHz only after 10 ms
 * of work without a pause (measured: build/perf-nanoemu/phase6/ramp.c). The
 * guest OS pauses many times in every animation, so most of the work for one
 * was done at the low clock. No power assertion of iOS 5.1 changes this.
 * So for a short time after input, and as long as frames follow each other,
 * a thread of the lowest priority keeps the CPU from going idle. It only
 * gets the time that nothing else wants. Phones do the same on input with
 * the clock itself (Android: drivers/cpufreq/cpu-boost.c). It stops 10 s
 * after the last input, also if the picture still moves.
 * NANO7_BOOST=0: off.
 */
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/thread_policy.h>
#include "qemu/thread.h"
#include "qemu/timer.h"

#define BOOST_INPUT     400         /* ms after a touch or a key */
#define BOOST_FRAME     100         /* ms after a frame that followed one */
#define BOOST_LAST      10000       /* ms after the last input: no more */

static struct {
    int on;                         /* 0: not started, -1: off */
    volatile uint32_t end;          /* ms, boost_now() */
    volatile bool sleeps;
    uint32_t input, frame;
    semaphore_t sem;
} boost;

static uint32_t boost_now(void)
{
    return get_clock() / SCALE_MS;
}

static void *boost_thread(void *opaque)
{
    thread_precedence_policy_data_t prec = { -31 };

    thread_policy_set(mach_thread_self(), THREAD_PRECEDENCE_POLICY,
                      (thread_policy_t)&prec, THREAD_PRECEDENCE_POLICY_COUNT);
    for (;;) {
        while ((int32_t)(boost.end - boost_now()) > 0) {
            unsigned n = 40000;     /* 0.1 ms, no memory access */

            __asm__ volatile("1: subs %0, %0, #1\n bne 1b" : "+r"(n) : : "cc");
        }
        boost.sleeps = true;
        smp_mb();
        if ((int32_t)(boost.end - boost_now()) <= 0) {
            semaphore_wait(boost.sem);
        }
        boost.sleeps = false;
    }
    return NULL;
}

void nano7_boost(unsigned ms)
{
    uint32_t end = boost_now() + ms;

    if (!boost.on) {
        const char *e = getenv("NANO7_BOOST");
        QemuThread t;

        boost.on = -1;
        if ((e && e[0] == '0') ||
            semaphore_create(mach_task_self(), &boost.sem, SYNC_POLICY_FIFO,
                             0) != KERN_SUCCESS) {
            return;
        }
        boost.on = 1;
        boost.end = end;
        boost.input = boost_now();
        qemu_thread_create(&t, "boost", boost_thread, NULL,
                           QEMU_THREAD_DETACHED);
        return;
    }
    if (boost.on > 0 && (int32_t)(end - boost.end) > 0) {
        boost.end = end;
        smp_mb();
        if (boost.sleeps) {
            boost.sleeps = false;
            semaphore_signal(boost.sem);
        }
    }
}

void nano7_boost_input(void)
{
    boost.input = boost_now();
    nano7_boost(BOOST_INPUT);
}

void nano7_boost_frame(void)
{
    uint32_t now = boost_now();

    if (now - boost.frame < BOOST_FRAME && now - boost.input < BOOST_LAST) {
        nano7_boost(BOOST_FRAME);
    }
    boost.frame = now;
}
#else
void nano7_boost(unsigned ms)
{
}

void nano7_boost_input(void)
{
}

void nano7_boost_frame(void)
{
}

void nano7_sfb_init(void)
{
}

void nano7_sfb_frame(const uint32_t *px, unsigned y0, unsigned y1)
{
}

void nano7_sfb_sent(void)
{
}
#endif

#ifndef CONFIG_VNC                      /* ui/vnc.c has the real one */
bool nano7_vnc_wanted(void)
{
    return true;
}
#endif
