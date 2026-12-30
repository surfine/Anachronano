// SPDX-License-Identifier: MIT
/*
 * Frame rate of Pixo OS in the App on touch 4, action by action.
 *
 *   fps STEP..          with NanoOnTouch4 in front
 *
 *   tap:X,Y,MS          a tap on the nano's screen (its 240 x 432 pixels)
 *   pt:X,Y,MS           the same in points of the iOS screen
 *   swipe:X0,Y0,X1,Y1,MS   the finger is moving when it leaves the glass
 *   drag:X0,Y0,X1,Y1,MS    it stops first
 *   idle:MS             nothing, for this long
 *   win:MS              look for this long after the start of an action (2000)
 *   lab:NAME            a name for the next action
 *   wait:MS  sh:COMMAND between actions
 *
 * Two rates per action. "os": the frames that Pixo OS sends to its panel
 * (QEMU leaves the times behind the first surface it shares with the App,
 * nano7_sfb.c); at the end of a flick a list moves less than a pixel per
 * frame, so many of them look like the one before. "screen": the frames that
 * iOS puts on the glass, which are only the ones with a change. "new": the
 * frames of "os" that QEMU found to differ from the one before. A rate counts
 * the gaps between frames up to GAP ms; a longer one is a stop, not motion.
 *
 * For each gap of more than SLOW ms, who had the CPU: the threads of QEMU
 * and every other process, sampled every TICK ms. "(spare)" is QEMU's thread
 * of the lowest priority, which only keeps the clock up (nano7_sfb.c), and
 * "(idle)" the time that nobody wanted, in steps of 10 ms. GAPS=N: the N longest gaps
 * of an action (3); 0: no sampling. OF=screen: those of "screen", not of
 * "os". RAW=FILE: the times of all frames, and "refresh": a time at which the
 * screen was refreshed, as the App says, and how long that takes.
 * MACH=1: the start of each action in mach time (for the engine's trace).
 * SCREEN=0: without "screen". To ask for its count every 3 ms takes 5 % of the
 * processor from Pixo OS (this tool, SpringBoard and launchd together).
 * MOVE=1: how many pixels a list moves with each picture on the glass.
 *
 * Build: clang -target armv7-apple-ios5.1 -isysroot SDK -framework
 * CoreFoundation -framework CoreGraphics; run as root.
 */
#include <arm_neon.h>
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <dlfcn.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <unistd.h>

#define GAP     300.0
#define SLOW    40.0
#define TICK    15.0
#define NPROC   110
#define NTHR    24
#define NSAMP   800
#define NFRAME  4096

int proc_pidinfo(int, int, uint64_t, void *, int);

static double tb;                       /* mach time to ms */
static double now(void) { return mach_absolute_time() * tb; }

static void until(double t)
{
    double w;

    while ((w = t - now()) > 0) {
        usleep(w > 900 ? 900000 : w * 1000);
    }
}

/* ---------------------------------------------------------- touches --- */

#pragma pack(push, 4)
typedef struct {
    int type, subtype;
    CGPoint loc, wloc;
    int ctx;
    uint64_t ts;
    void *win;
    int flags;
    unsigned pid;
    int size;
} Rec;
typedef struct {
    unsigned char index, identity, prox, pad;
    float pressure, radius;
    CGPoint loc;
    void *win;
} Path;
typedef struct {
    int type;
    short dx, dy;
    float a, b, w, c, h, d;
    unsigned char e, e2, n, pad;
    Path p[1];
} Hand;
#pragma pack(pop)

static uint64_t (*gs_now)(void);
static void (*gs_send)(const Rec *, mach_port_t);
static mach_port_t port;

/* Convert guest pixels through the actual view. pt: is already in
 * screen points. Keep the same gestures and frame measurements. */
static float left, top, width, height;
static int guest;
static int fb_h = 432;

/* type 1 down, 2 moved, 6 up */
static void hand(int type, float x, float y)
{
    struct { Rec r; Hand h; } e;

    if (guest) {
        x = left + (x + 0.5f) * width / 240;
        y = top + (y + 0.5f) * height / fb_h;
    }
    memset(&e, 0, sizeof(e));
    e.r.type = 3001;
    e.r.loc = e.r.wloc = CGPointMake(x, y);
    e.r.ts = gs_now();
    e.r.size = sizeof(Hand);
    e.h.type = type;
    e.h.dx = 1;
    e.h.dy = type != 6;
    e.h.n = 1;
    e.h.p[0].index = 1;
    e.h.p[0].identity = 2;
    e.h.p[0].prox = type != 6 ? 3 : 0;
    e.h.p[0].loc = CGPointMake(x, y);
    gs_send(&e.r, port);
}

/* ----------------------------------------------------- frame times --- */

static uint32_t (*shown_count)(mach_port_t);
static double shown[NFRAME];
static volatile int nshown, quit;

static void *watch_screen(void *x)
{
    uint32_t a = shown_count(0), b;

    while (!quit) {
        b = shown_count(0);
        if (b != a) {
            a = b;
            if (nshown < NFRAME) {
                shown[nshown++] = now();
            }
        }
        usleep(3000);
    }
    return NULL;
}

/* the words behind the first surface: see nano7_sfb.c */
#define PIXELS  (240 * 432)
#define MAGIC   0x62663731
#define TIMES   512
#define NFB     4
static volatile uint32_t *sent;
static const uint32_t *face[NFB];

static void find_surface(void)
{
    int n = 0;

    void *h = dlopen("/System/Library/PrivateFrameworks/IOSurface.framework/"
                     "IOSurface", RTLD_LAZY);
    void *(*look)(uint32_t) = dlsym(h, "IOSurfaceLookup");
    void *(*base)(void *) = dlsym(h, "IOSurfaceGetBaseAddress");
    size_t (*bpr)(void *) = dlsym(h, "IOSurfaceGetBytesPerRow");
    size_t (*height)(void *) = dlsym(h, "IOSurfaceGetHeight");

    for (uint32_t id = 1; id < 4096 && n < NFB; id++) {
        void *s = look(id);

        if (!s) {
            continue;
        }
        size_t sh = height(s);
        if (bpr(s) == 960 && (sh == 432 || sh == 240) &&
            (n ? (int)sh == fb_h : ((uint32_t *)base(s))[240 * sh + 3] == MAGIC)) {
            if (!n) {
                fb_h = (int)sh;
            }
            face[n++] = base(s);                    /* keep the reference */
        } else {
            CFRelease(s);
        }
    }
    sent = n ? (uint32_t *)face[0] + 240 * fb_h : NULL;
}

/* MOVE=1: how far a list goes from one picture on the glass to the next, by
 * its text (below the title, right of the covers): -N up, +N down, "=" for
 * the same place (a cover came), "?" for something else */
#define TOP     30
#define ROWS    (432 - TOP)
static struct { double t; int by; } moves[NFRAME];
static volatile int nmoves;

static void row_sums(const uint32_t *px, int32_t *sum)
{
    int rows = fb_h - TOP;

    for (int y = 0; y < rows; y++) {
        const uint8_t *p = (const uint8_t *)(px + (y + TOP) * 240 + 64);
        uint32x4_t n = vdupq_n_u32(0);

        for (int x = 0; x < 512; x += 16) {
            n = vpadalq_u16(n, vpaddlq_u8(vld1q_u8(p + x)));
        }
        sum[y] = vgetq_lane_u32(n, 0) + vgetq_lane_u32(n, 1) +
                 vgetq_lane_u32(n, 2) + vgetq_lane_u32(n, 3);
    }
}

static int moved(const int32_t *a, const int32_t *b)
{
    int rows = fb_h - TOP;
    int lim = rows < 300 ? rows - 20 : 300;
    double best = 1e30, same = 1;
    int by = 0;

    for (int d = -lim; d <= lim; d++) {
        int from = d > 0 ? d : 0, to = d > 0 ? rows : rows + d;
        double x = 0;

        for (int y = from; y < to; y++) {
            x += abs(b[y] - a[y - d]);
        }
        x /= to - from;
        if (!d) {
            same = x;
        }
        if (x < best) {
            best = x;
            by = d;
        }
    }
    return same < 40 ? 0 : best < 700 ? by : 9999;
}

static void *watch_moves(void *x)
{
    static int32_t sum[2][ROWS];
    uint32_t last = sent[0];
    int k = 0;

    row_sums(face[last & 3], sum[0]);
    while (!quit) {
        uint32_t f = sent[0];

        if (f != last && f < NFB && face[f]) {
            double t = now();

            last = f;
            k ^= 1;
            row_sums(face[f], sum[k]);
            if (nmoves < NFRAME) {
                moves[nmoves].t = t;
                moves[nmoves].by = moved(sum[!k], sum[k]);
                nmoves++;
            }
        }
        usleep(3000);
    }
    return NULL;
}

/* the frames sent since count from, in ms like now(); only: those that are
 * not like the one before */
static int sent_since(uint32_t from, double *t, int only)
{
    uint32_t to = sent ? sent[2] : from;
    double wrap = 4294967.296, n = now();
    int k = 0;

    if (to - from > TIMES) {
        from = to - TIMES;
    }
    for (; from != to && k < NFRAME; from++) {
        double x = sent[16 + from % TIMES] / 1000.0;

        if (!only || (sent[16 + from % TIMES] & 1)) {
            t[k++] = x + wrap * (long long)((n - x) / wrap);
        }
    }
    return k;
}

/* ------------------------------------------------- who has the CPU --- */

struct task { uint64_t vsize, rss, tu, ts, thu, ths; int32_t x[12]; };
struct thread {
    uint64_t user, sys;
    int32_t usage, policy, run, flags, sleep, cur, pri, max;
    char name[64];
};

static struct { int pid; char name[17]; } proc[NPROC];
static int nproc, qemu, app;
static struct { uint64_t id; int pri; } thr[NTHR];
static int nthr;
static struct sample {
    double t, idle, p[NPROC];
    uint32_t h[NTHR];
} samp[NSAMP];
static volatile int nsamp, sampling;

static void find_procs(void)
{
    static char buf[512 * 1024];
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 }, n;
    size_t l = sizeof(buf);
    struct kinfo_proc *k = (void *)buf;
    uint64_t id[NTHR];

    nproc = qemu = app = nthr = 0;
    if (sysctl(mib, 4, buf, &l, 0, 0)) {
        return;
    }
    n = l / sizeof(*k);
    for (int i = 0; i < n; i++) {
        if (!strncmp(k[i].kp_proc.p_comm, "NanoOnTouch4", 12)) {
            app = k[i].kp_proc.p_pid;
        }
    }
    for (int i = 0; i < n && nproc < NPROC; i++) {
        proc[nproc].pid = k[i].kp_proc.p_pid;
        strncpy(proc[nproc].name, k[i].kp_proc.p_pid ? k[i].kp_proc.p_comm :
                "kernel", 16);
        if (app && k[i].kp_eproc.e_ppid == app) {
            qemu = proc[nproc].pid;
            strcpy(proc[nproc].name, "qemu");
        }
        nproc++;
    }
    n = qemu ? proc_pidinfo(qemu, 6, 0, id, sizeof(id)) / 8 : 0;
    for (int i = 0; i < n; i++) {
        struct thread z;

        if (proc_pidinfo(qemu, 5, id[i], &z, sizeof(z)) > 0) {
            thr[nthr].id = id[i];
            thr[nthr++].pri = z.cur;
        }
    }
}

static void take(struct sample *s)
{
    host_cpu_load_info_data_t l;
    mach_msg_type_number_t c = HOST_CPU_LOAD_INFO_COUNT;

    s->t = now();
    host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, (host_info_t)&l, &c);
    s->idle = l.cpu_ticks[CPU_STATE_IDLE] * 10.0;
    for (int i = 0; i < nproc; i++) {
        struct task z;

        s->p[i] = proc_pidinfo(proc[i].pid, 4, 0, &z, sizeof(z)) ==
                  sizeof(z) ? (z.tu + z.ts) * tb : 0;
    }
    for (int i = 0; i < nthr; i++) {
        struct thread z;

        /* the kernel computes these ns in 32 bits */
        s->h[i] = proc_pidinfo(qemu, 5, thr[i].id, &z, sizeof(z)) > 0 ?
                  (uint32_t)z.user + (uint32_t)z.sys : 0;
    }
}

static void *watch_cpu(void *x)
{
    while (!quit) {
        if (sampling && nsamp < NSAMP) {
            double t = now();

            take(&samp[nsamp]);
            nsamp++;
            until(t + TICK);
        } else {
            usleep(5000);
        }
    }
    return NULL;
}

/* CPU ms of everything between two samples, the biggest first */
static void who(const struct sample *a, const struct sample *b, double min)
{
    static double v[NPROC + NTHR];
    double len = b->t - a->t, all = 0;
    int n = nproc + nthr, most = -1;

    for (int i = 0; i < nproc; i++) {
        v[i] = b->p[i] - a->p[i];
        if (v[i] < 0 || v[i] > len * 1.5) {
            v[i] = 0;                   /* started or ended meanwhile */
        }
        if (proc[i].pid == qemu) {
            all = v[i];
            v[i] = 0;                   /* by thread */
        }
        if (proc[i].pid == 0) {         /* it has the idle time as well */
            v[i] -= b->idle - a->idle;
            v[i] = v[i] < 0 ? 0 : v[i];
        }
    }
    for (int i = 0; i < nthr; i++) {
        v[nproc + i] = (uint32_t)(b->h[i] - a->h[i]) / 1e6;
        all -= v[nproc + i];
        /* the kernel has lowered it the most: it ran the most */
        if (thr[i].pri >= 5 && (most < 0 || thr[i].pri < thr[most].pri)) {
            most = i;
        }
    }
    for (; most >= 0 && all > 2147; all -= 4294.967) {
        v[nproc + most] += 4294.967;    /* went round */
    }
    for (;;) {
        int m = 0;

        for (int i = 1; i < n; i++) {
            if (v[i] > v[m]) {
                m = i;
            }
        }
        if (v[m] < min) {
            break;
        }
        if (m < nproc) {
            printf(" %s %.0f", proc[m].name, v[m]);
        } else if (thr[m - nproc].pri < 5) {
            printf(" (spare) %.0f", v[m]);      /* the boost thread */
        } else {
            printf(" qemu:%d %.0f", thr[m - nproc].pri, v[m]);
        }
        v[m] = 0;
    }
    printf(" (idle) %.0f of %.0f", b->idle - a->idle, len);
}

/* ---------------------------------------------------------- report --- */

static int up(const void *a, const void *b)
{
    double x = *(double *)a - *(double *)b;

    return x < 0 ? -1 : x > 0;
}

static void rate(const char *name, const double *t, int n, double t0)
{
    static double g[NFRAME];
    double act = 0, slow = 0, stop = 0;
    int ng = 0;

    for (int i = 1; i < n; i++) {
        double x = t[i] - t[i - 1];

        if (x > stop) {
            stop = x;
        }
        if (x <= GAP) {
            g[ng++] = x;
            act += x;
            slow += x > 34.5 ? x : 0;
        }
    }
    qsort(g, ng, sizeof(*g), up);
    printf(" | %s %3d in %4.0f-%4.0f fps %4.1f p95 %3.0f gap %4.0f slow %2.0f%%",
           name, n, n ? t[0] - t0 : 0, n ? t[n - 1] - t0 : 0,
           act ? ng * 1000 / act : 0, ng ? g[(int)(ng * .95)] : 0, stop,
           act ? slow * 100 / act : 0);
}

static void gaps(const double *t, int n, double t0, int max)
{
    static char used[NFRAME];

    memset(used, 0, sizeof(used));
    while (max--) {
        int m = 0, a = 0, b;

        for (int i = 1; i < n; i++) {
            if (!used[i] && t[i] - t[i - 1] > SLOW &&
                (!m || t[i] - t[i - 1] > t[m] - t[m - 1])) {
                m = i;
            }
        }
        if (!m) {
            return;
        }
        used[m] = 1;
        while (a + 1 < nsamp && samp[a + 1].t <= t[m - 1]) {
            a++;
        }
        for (b = a; b + 1 < nsamp && samp[b].t < t[m]; b++) {
        }
        printf("      gap %4.0f at %4.0f:", t[m] - t[m - 1], t[m - 1] - t0);
        who(&samp[a], &samp[b], 2);
        printf("\n");
    }
}

int main(int argc, char **argv)
{
    static double os[NFRAME], fresh[NFRAME];
    mach_timebase_info_data_t tbi;
    void *g = dlopen("/System/Library/PrivateFrameworks/GraphicsServices."
                     "framework/GraphicsServices", RTLD_LAZY);
    void *q = dlopen("/System/Library/Frameworks/QuartzCore.framework/"
                     "QuartzCore", RTLD_LAZY);
    mach_port_t (*named)(const char *) = dlsym(g, "GSCopyPurpleNamedPort");
    struct sched_param sp = { 47 };
    FILE *raw = getenv("RAW") ? fopen(getenv("RAW"), "a") : NULL;
    int ngap = getenv("GAPS") ? atoi(getenv("GAPS")) : 3;
    int of = getenv("OF") != NULL;
    double win = 2000;
    char lab[64] = "";
    pthread_t th;

    mach_timebase_info(&tbi);
    tb = (double)tbi.numer / tbi.denom / 1e6;
    setvbuf(stdout, NULL, _IOLBF, 0);
    gs_now = dlsym(g, "GSCurrentEventTimestamp");
    gs_send = dlsym(g, "GSSendEvent");
    shown_count = dlsym(q, "CARenderServerGetFrameCounter");
    port = named("me.aaron.nanoontouch4");
    if (!port) {
        puts("the App is not running");
        return 1;
    }
    const char *gstr = getenv("GLASS");
    if (gstr && sscanf(gstr, "%f%*[ ,]%f%*[ ,]%f%*[ ,]%f",
                       &left, &top, &width, &height) == 4 &&
        width > 0 && height > 0) {
        /* from GLASS="left top width height" */
    } else {
        FILE *glass = fopen(gstr && *gstr ? gstr : "/var/mobile/nanoontouch4/rt/ap/glass", "r");
        if (!glass || fscanf(glass, "%f%f%f%f", &left, &top, &width, &height) != 4 ||
            width <= 0 || height <= 0) {
            fprintf(stderr, "missing nano screen geometry\n");
            return 1;
        }
        fclose(glass);
    }
    find_surface();
    if (!sent) {
        puts("(no frame times from QEMU: only what the screen shows)");
    }
    if (!sent || !getenv("SCREEN") || atoi(getenv("SCREEN"))) {
        pthread_create(&th, NULL, watch_screen, NULL);
        pthread_setschedparam(th, SCHED_RR, &sp);
    }
    if (getenv("MOVE") && sent) {
        pthread_create(&th, NULL, watch_moves, NULL);
        pthread_setschedparam(th, SCHED_RR, &sp);
    }
    pthread_create(&th, NULL, watch_cpu, NULL);
    pthread_setschedparam(th, SCHED_RR, &sp);

    for (int k = 1; k < argc; k++) {
        const char *v = argv[k], *s = strchr(v, ':');
        int a = 0, b = 0, c = 0, d = 0, ms = 0, n, nnew;
        struct sample *first, *last;
        double t0, end;
        uint32_t from;

        if (!s++) {
            printf("? %s\n", v);
            continue;
        }
#define IS(x) (!strncmp(v, x ":", sizeof(x)))
        if (IS("wait")) {
            until(now() + atoi(s));
            continue;
        } else if (IS("win")) {
            win = atoi(s);
            continue;
        } else if (IS("lab")) {
            strncpy(lab, s, sizeof(lab) - 1);
            continue;
        } else if (IS("sh")) {
            system(s);
            continue;
        }
        find_procs();
        nsamp = 0;
        take(&samp[0]);
        nsamp = 1;
        sampling = ngap > 0;
        nshown = nmoves = 0;
        from = sent ? sent[2] : 0;
        t0 = now();
        end = t0 + win;
        if (IS("tap") || IS("pt")) {
            sscanf(s, "%d,%d,%d", &a, &b, &ms);
            guest = IS("tap");
            hand(1, a, b);
            until(t0 + (ms ? ms : 80));
            hand(6, a, b);
        } else if (IS("swipe") || IS("drag")) {
            int steps;

            sscanf(s, "%d,%d,%d,%d,%d", &a, &b, &c, &d, &ms);
            guest = 1;
            steps = ms / 17 < 2 ? 2 : ms / 17;
            hand(1, a, b);
            for (int j = 1; j <= steps; j++) {
                until(t0 + ms * (double)j / steps);
                hand(2, a + (c - a) * (float)j / steps,
                     b + (d - b) * (float)j / steps);
            }
            if (IS("drag")) {
                usleep(150000);
            }
            hand(6, c, d);
        } else if (IS("idle")) {
            end = t0 + atoi(s);
        } else {
            printf("? %s\n", v);
            continue;
        }
        until(end);
        sampling = 0;
        usleep(TICK * 1000);
        first = &samp[0];
        last = &samp[nsamp < NSAMP ? nsamp : NSAMP - 1];
        take(last);
        n = sent_since(from, os, 0);
        nnew = sent_since(from, fresh, 1);
        printf("%-12s %-22s", lab, v);
        if (sent) {
            rate("os", os, n, t0);
        }
        rate("screen", shown, nshown, t0);
        if (sent) {
            rate("new", fresh, nnew, t0);
        }
        printf("\n      cpu:");
        who(first, last, 12);
        printf("\n");
        nsamp++;
        if (ngap > 0) {
            gaps(of ? shown : sent ? os : shown, of || !sent ? nshown : n, t0,
                 ngap);
        }
        if (nmoves) {
            int far = 0;

            printf("      moves:");
            for (int j = 0; j < nmoves; j++) {
                int by = moves[j].by;

                printf(by == 9999 ? " %.0f?" : by ? " %.0f:%+d" : " %.0f=",
                       moves[j].t - t0, by);
                far += by == 9999 ? 0 : by;
            }
            printf(" (%+d)\n", far);
        }
        if (getenv("MACH")) {
            printf("%s%s%s mach %llu sent 0 first %.0f last %.0f\n", lab,
                   *lab ? "=" : "", v, (unsigned long long)(t0 / tb),
                   nshown ? shown[0] - t0 : 0,
                   nshown > 1 ? shown[nshown - 1] - t0 : win);
        }
        if (raw) {
            fprintf(raw, "%s %s os", *lab ? lab : "-", v);
            for (int j = 0; j < n; j++) {
                fprintf(raw, " %.2f", os[j] - t0);
            }
            fprintf(raw, " new");
            for (int j = 0; j < nnew; j++) {
                fprintf(raw, " %.2f", fresh[j] - t0);
            }
            fprintf(raw, " screen");
            for (int j = 0; j < nshown; j++) {
                fprintf(raw, " %.2f", shown[j] - t0);
            }
            if (sent && sent[6]) {
                double t = now();
                uint32_t ago = (uint32_t)(uint64_t)(t * 1000) - sent[5];

                fprintf(raw, " refresh %.3f %.6f", t - ago / 1000. - t0,
                        sent[6] / 1e6);
            }
            fprintf(raw, "\n");
            fflush(raw);
        }
        lab[0] = 0;
    }
    quit = 1;
    return 0;
}
