// SPDX-License-Identifier: MIT
/*
 * watch.m -- the nano's stopwatch and the one of iOS's Clock app are one.
 *
 * The Clock app keeps it in its preferences and reads them when it starts:
 *
 *   TIMERRUNNING  yes or no
 *   STARTTIME     a date; only while it runs
 *   OFFSET        this lap's seconds up to then, LASTTIME the same
 *   LAPS          the seconds of the laps before, the first one first
 *
 * It writes them when it leaves the screen.  So iOS's is the one to go by
 * whenever the nano comes to the front, and what is done on the nano after
 * that is written there a moment later.
 *
 * MRC, iOS 5.1 APIs.
 */
#import <Foundation/Foundation.h>
#include <signal.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <math.h>
#import "watch.h"

#define CLOCK       CFSTR("com.apple.mobiletimer")
#define CLOCK_FILE  "/var/mobile/Library/Preferences/com.apple.mobiletimer.plist"

#define DRIFT_MS    250     /* a nano that stood still for a moment is late */
#define QUIET       2       /* ticks without a change before it is written */
#define LATE        16      /* ticks: the Clock app may save after we are up */

static Nano7Watch g_ios;            /* what iOS has */
static int g_known;                 /* .. is up to date */
static struct timespec g_file;      /* .. since then */
static int g_since;                 /* ticks since the nano came up */
static uint32_t g_seen;             /* g_wgen of the last one looked at */
static Nano7Watch g_new;            /* the nano's, not written yet */
static int g_wait;

static int64_t nowMs(void)
{
    return llrint((CFAbsoluteTimeGetCurrent() +
                   kCFAbsoluteTimeIntervalSince1970) * 1000);
}

int nano_app_signal(const char *name, int orphans, int sig)
{
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_UID, getuid() };
    struct kinfo_proc *p;
    size_t n = 0;
    int found = 0;

    if (sysctl(mib, 4, NULL, &n, NULL, 0) || !(p = malloc(n += 4096))) {
        return 0;
    }
    if (!sysctl(mib, 4, p, &n, NULL, 0)) {
        for (size_t i = 0; i < n / sizeof(*p); i++) {
            if (!strncmp(p[i].kp_proc.p_comm, name, strlen(name)) &&
                (!orphans || p[i].kp_eproc.e_ppid == 1)) {
                found += !kill(p[i].kp_proc.p_pid, sig);
            }
        }
    }
    free(p);
    return found;
}

void nano_app_end(const char *name)
{
    nano_app_signal(name, 0, SIGKILL);
}

static struct timespec fileTime(void)
{
    struct stat st;
    struct timespec t = { 0, 0 };

    if (!stat(CLOCK_FILE, &st)) {
        t = st.st_mtimespec;
        t.tv_nsec += st.st_ino;     /* the disk has whole seconds only */
    }
    return t;
}

static double number(id v)
{
    double d = [v isKindOfClass:[NSNumber class]] ? [v doubleValue] : 0;

    return d > 0 && d < 1e7 ? d : 0;
}

static id pref(CFStringRef key)
{
    return [(id)CFPreferencesCopyAppValue(key, CLOCK) autorelease];
}

static void fromIos(Nano7Watch *w)
{
    NSArray *laps;
    NSDate *start;
    double before = 0, lap;
    unsigned n, i;

    memset(w, 0, sizeof(*w));
    CFPreferencesAppSynchronize(CLOCK);
    start = pref(CFSTR("STARTTIME"));
    laps = pref(CFSTR("LAPS"));
    lap = number(pref(CFSTR("OFFSET")));
    n = [laps isKindOfClass:[NSArray class]] ? [laps count] : 0;
    for (i = 0; i < n; i++) {
        double t = number([laps objectAtIndex:i]);

        before += t;
        if (n - i <= NANO7_LINK_LAPS) {     /* more it cannot show */
            w->ms[w->laps++] = lrint(t * 1000);
        }
    }
    w->lap = llrint(lap * 1000);
    w->total = w->lap + llrint(before * 1000);
    if ([pref(CFSTR("TIMERRUNNING")) boolValue] &&
        [start isKindOfClass:[NSDate class]]) {
        int64_t at = MIN(llrint([start timeIntervalSince1970] * 1000), nowMs());

        w->state = NANO7_WATCH_RUNS;
        w->lap = at - w->lap;
        w->total = at - w->total;
    } else if (w->total) {
        w->state = NANO7_WATCH_STOPPED;
    }
}

static void toIos(const Nano7Watch *w)
{
    BOOL runs = w->state == NANO7_WATCH_RUNS;
    int64_t now = nowMs();
    NSNumber *lap = [NSNumber numberWithDouble:
        w->state == NANO7_WATCH_NONE ? 0 :
        MAX(runs ? now - w->lap : w->lap, 0) / 1000.0];
    NSMutableArray *laps = [NSMutableArray array];

    for (unsigned i = 0; w->state != NANO7_WATCH_NONE && i < w->laps; i++) {
        [laps addObject:[NSNumber numberWithDouble:w->ms[i] / 1000.0]];
    }
    nano_app_end("MobileTimer");
    CFPreferencesSetAppValue(CFSTR("TIMERRUNNING"),
                             runs ? kCFBooleanTrue : kCFBooleanFalse, CLOCK);
    CFPreferencesSetAppValue(CFSTR("STARTTIME"), runs ?
        [NSDate dateWithTimeIntervalSince1970:now / 1000.0] : nil, CLOCK);
    CFPreferencesSetAppValue(CFSTR("OFFSET"), lap, CLOCK);
    CFPreferencesSetAppValue(CFSTR("LASTTIME"), lap, CLOCK);
    CFPreferencesSetAppValue(CFSTR("LAPS"), laps, CLOCK);
    CFPreferencesAppSynchronize(CLOCK);
    g_ios = *w;
    g_file = fileTime();
}

/* the same but for the time a running one began */
static BOOL sameButTime(const Nano7Watch *a, const Nano7Watch *b)
{
    return a->state == b->state && a->laps == b->laps &&
           (a->state == NANO7_WATCH_NONE ||
            ((a->state == NANO7_WATCH_RUNS || llabs(a->total - b->total) < 100) &&
             !memcmp(a->ms, b->ms, a->laps * sizeof(a->ms[0]))));
}

static void toNano(Nano7Link *l)
{
    l->h_watch = g_ios;
    __atomic_store_n(&l->h_wseq, l->h_wseq + 1, __ATOMIC_RELEASE);
}

void nano_watch_enter(Nano7Link *l)
{
    if (!l) {
        return;
    }
    fromIos(&g_ios);
    g_file = fileTime();
    g_known = 1;
    g_since = g_wait = 0;
    g_seen = 0;
    toNano(l);
}

void nano_watch_tick(Nano7Link *l)
{
    uint32_t gen = __atomic_load_n(&l->g_wgen, __ATOMIC_ACQUIRE);
    struct timespec t;
    Nano7Watch w;

    if (!g_known || __atomic_load_n(&l->g_wack, __ATOMIC_ACQUIRE) != l->h_wseq) {
        return;                             /* it is still getting ours */
    }
    if (!gen && g_seen) {                   /* the OS starts again */
        nano_watch_enter(l);
        return;
    }
    if (l->g_wfailed) {                     /* it will not have ours */
        g_known = 0;
        return;
    }
    if (g_since < LATE && ++g_since % 4 == 0 && !g_wait) {
        t = fileTime();
        if (t.tv_sec != g_file.tv_sec || t.tv_nsec != g_file.tv_nsec) {
            nano_watch_enter(l);
            g_since = LATE;
            return;
        }
    }
    if (gen && !(gen & 1) && gen != g_seen) {
        w = l->g_watch;
        if (__atomic_load_n(&l->g_wgen, __ATOMIC_ACQUIRE) != gen) {
            return;
        }
        g_seen = gen;
        if (!sameButTime(&w, &g_ios)) {
            g_new = w;
            g_wait = QUIET;
        } else {
            g_wait = 0;
            if (w.state == NANO7_WATCH_RUNS &&
                llabs(w.total - g_ios.total) > DRIFT_MS) {
                toNano(l);
            }
        }
    } else if (g_wait && !--g_wait) {
        toIos(&g_new);
    }
}

void nano_watch_leave(Nano7Link *l, int alive)
{
    if (l && alive) {
        nano_watch_tick(l);
        if (g_wait) {
            toIos(&g_new);
        }
    }
    g_known = g_wait = 0;
}
