/*
 * nano7_apps_live.inc -- included by nano7_apps.c for the iPhone app.
 *
 * The emulator loads resident.hbapp into the OS's heap itself, so stock
 * firmware needs no bootstrap, and /Apps may change while the OS runs: the
 * resident reads the folder again on the UI thread.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "nano7_media.h"
#include "nano7_sfb.h"

#define L_HOME_VT       0x087cb9dcu
#define L_MSG           (L_HOME_VT + 0x40)
#define L_RAW           (L_HOME_VT + 0x188)
#define L_ACT           (L_HOME_VT + 0x190)
#define L_TMPL          0x087ab8a4u
#define L_MSG_OS        0x085b49adu
#define L_RAW_OS        0x081c4505u
#define L_ACT_OS        0x082ae8ddu
#define L_TMPL_OS       0x081e0a03u
#define L_HISTORY       0x08999418u     /* +0x10 top, +0x18 in transition */
#define L_HISTORY_VT    0x08797f54u
#define L_ALLOC         0x0842b440u     /* (size, 2) */
#define L_ATTR          0x083fa026u     /* (path, &byte, volume) */
#define L_APP           0x08812dfcu
#define L_GOTO          0x082aeb98u     /* "HandleGotoMainScreen" */
#define L_NOOP          0xdeadbeefu     /* the stock dispatcher does nothing */
#define L_LAUNCH        "apps/.autolaunch"
#define L_MAGIC         0x4e374c56u
#define L_FRAME         128             /* saved registers and scratch */

enum { L_OFF, L_WORK, L_DONE, L_AWAY, L_RESTART };
enum { L_IDLE, L_ASK, L_ASKED, L_GOT, L_ENTERED, L_SENT, L_SCAN };

static struct {
    uint8_t *file;
    uint32_t entry, image, span, nreloc, align, version, init_at, probe_at;
    int step, status, tries;
    bool fresh, scanned, rescan, keep_launch, stay, preboot, quiet, seen;
    uint32_t home, base;
    int64_t next, until, woke;
    char launch[32];
} lv;

static void l_scan_data(void);

static int64_t l_now(void)
{
    return g_get_monotonic_time() / 1000;
}

static uint32_t l_w(uint32_t at)
{
    return ldl_le_p(lv.file + at);
}

static uint32_t l_find(const char *s)
{
    uint8_t *img = lv.file + 24, *p = memmem(img, lv.image, s, strlen(s) + 1);

    return p ? (uint32_t)(p - img) : 0;
}

static bool l_relocated(uint32_t from, uint32_t len)
{
    for (uint32_t i = 0; i < lv.nreloc; i++) {
        uint32_t o = l_w(24 + lv.image + 4 * i);

        if (o + 4 > from && o < from + len) {
            return true;
        }
    }
    return false;
}

static bool l_parse(const char *path)
{
    g_autofree gchar *d = NULL;
    gsize n = 0;
    uint32_t h = 0x811c9dc5u, prior = 0;

    g_clear_pointer(&lv.file, g_free);
    if (!g_file_get_contents(path, &d, &n, NULL) || n < 48 || n > (2u << 20)) {
        return false;
    }
    lv.file = (uint8_t *)g_steal_pointer(&d);
    for (gsize i = 0; i < n - 4; i++) {
        h = (h ^ lv.file[i]) * 0x01000193u;
    }
    lv.entry = l_w(4);
    lv.image = l_w(8);
    lv.span = l_w(12);
    lv.nreloc = l_w(16);
    lv.align = l_w(20);
    if (l_w(0) != 0x314c5248u || h != l_w(n - 4) || lv.image < 256 ||
        lv.image > lv.span || lv.span > (1u << 20) || lv.entry >= lv.image ||
        (lv.entry & 1) || lv.nreloc > n / 4 || !lv.align || lv.align > 32 ||
        (lv.align & (lv.align - 1)) || 24 + lv.image + 4 * lv.nreloc + 20 != n ||
        l_w(n - 20) != 0x52564248u || l_w(n - 16) != 2 ||
        l_w(n - 12) != 0x10102 || !(lv.version = l_w(n - 8))) {
        goto bad;
    }
    for (uint32_t i = 0; i < lv.nreloc; i++) {
        uint32_t o = l_w(24 + lv.image + 4 * i);

        if ((o & 3) || o > lv.image - 4 || (i && o < prior + 4)) {
            goto bad;
        }
        prior = o;
    }
    lv.init_at = l_find("NanoAppsInitialize");
    if (!lv.init_at || !l_find("/Apps/.autolaunch") ||
        !l_find("HandleGotoMainScreen")) {
        goto bad;
    }
    /* code to know this resident by in memory */
    for (lv.probe_at = lv.entry & ~3u; lv.probe_at + 64 <= lv.image;
         lv.probe_at += 64) {
        if (!l_relocated(lv.probe_at, 64)) {
            return true;
        }
    }
bad:
    g_clear_pointer(&lv.file, g_free);
    return false;
}

static bool l_same(uint32_t at, const void *p, uint32_t n)
{
    uint8_t b[64];

    if (!in_ram(at, n)) {
        return false;
    }
    cpu_physical_memory_read(at & 0x7fffffff, b, n);
    return !memcmp(b, p, n);
}

static bool l_inside(uint32_t fn, uint32_t base)
{
    return (fn & 1) && (fn & ~1u) >= base && (fn & ~1u) - base < lv.image;
}

static bool l_ours(uint32_t base)
{
    return base && in_ram(base, lv.span) && l_inside(g32(L_ACT), base) &&
           l_inside(g32(L_RAW), base) && l_inside(g32(L_TMPL), base) &&
           l_same(base + lv.probe_at, lv.file + 24 + lv.probe_at, 64) &&
           l_same(base + lv.init_at, "NanoAppsInitialize", 19);
}

/* Where this resident is in memory, 0: nowhere. */
static uint32_t l_loaded(void)
{
    uint32_t fn = g32(L_ACT) & ~1u, from, len;
    g_autofree uint8_t *b = NULL;
    uint8_t *p, *end;

    if (l_ours(lv.base)) {
        return lv.base;
    }
    lv.base = 0;
    if (!in_ram(fn, 4) || fn < 0x08800000u) {
        return 0;
    }
    from = fn - lv.image;
    len = MIN(2 * lv.image, 0x0c000000u - from);
    b = g_malloc(len);
    cpu_physical_memory_read(from, b, len);
    end = b + len;
    for (p = b; (p = memmem(p, end - p, "NanoAppsInitialize", 19)); p++) {
        uint32_t base = from + (uint32_t)(p - b) - lv.init_at;

        if (l_ours(base)) {
            return lv.base = base;
        }
    }
    return 0;
}

static void l_end(int status)
{
    lv.step = L_IDLE;
    lv.status = status;
    if (status != L_AWAY) {
        lv.launch[0] = 0;
        lv.keep_launch = false;
    }
    fprintf(stderr, "[nano7-apps] live status %d\n", status);
}

static void l_arm(void)
{
    lv.step = L_ASK;
    lv.status = L_WORK;
    lv.tries = 0;
    lv.next = 0;
    lv.scanned = false;
}

/* /Apps/.autolaunch: one app to open once the list is there. */
static void l_take_launch(void)
{
    g_autofree char *p = g_build_filename(ap.dir, "Apps", ".autolaunch", NULL);
    g_autofree gchar *t = NULL;

    if (g_file_get_contents(p, &t, NULL, NULL)) {
        unlink(p);
        g_strlcpy(lv.launch, g_strstrip(t), sizeof(lv.launch));
        lv.keep_launch = true;
    }
}

/* Present while "Start iOS at Power On" in Files is off. */
static char *l_quiet_path(void)
{
    return g_build_filename(ap.dir, ".no-autoboot", NULL);
}

static void l_mount(const char *resident)
{
    g_autofree char *quiet = l_quiet_path();
    uint64_t h;

    if (!ap.has_apps || !resident || !l_parse(resident)) {
        return;
    }
    h = fnv_file_contents(fnv_str(14695981039346656037ull, "live"), resident);
    ap.fp = h ? h : 1;
    lv.quiet = g_file_test(quiet, G_FILE_TEST_EXISTS);
    l_scan_data();
    l_take_launch();
    l_arm();
}

static void l_rescan(void)
{
    AppFile *res = g_hash_table_lookup(ap.files, "library/resident.hbapp");
    AppFile *keep = g_new0(AppFile, 1);
    g_autofree char *apps = g_build_filename(ap.dir, "Apps", NULL);
    g_autofree char *quiet = l_quiet_path();
    uint64_t h = 0;

    lv.quiet = g_file_test(quiet, G_FILE_TEST_EXISTS);
    keep->host_path = g_strdup(res->host_path);
    keep->size = res->size;
    keep->mtime = res->mtime;
    for (int i = 0; i < APPS_SLOTS; i++) {
        if (ap.slot[i].fd < 0) {
            slot_clear(&ap.slot[i]);    /* open files stay readable */
        }
    }
    g_hash_table_remove_all(ap.files);
    g_hash_table_remove_all(ap.dirs);
    g_hash_table_replace(ap.files, g_strdup("library/resident.hbapp"), keep);
    scan_dir(apps, "apps", 0, &h);
    l_scan_data();
    l_take_launch();
    lv.rescan = false;
    l_arm();
    fprintf(stderr, "[nano7-apps] rescanned, %u files\n",
            g_hash_table_size(ap.files));
}

static void l_unmount(void)
{
    nano7_apps_reset();
    g_clear_pointer(&ap.files, g_hash_table_unref);
    g_clear_pointer(&ap.dirs, g_hash_table_unref);
    g_clear_pointer(&ap.dir, g_free);
    g_clear_pointer(&lv.file, g_free);
    memset(&lv, 0, sizeof(lv));
    ap.inited = ap.has_apps = ap.has_resident = false;
    ap.fp = 0;
}

static void l_reset(void)
{
    if (!lv.file) {
        return;
    }
    if (!lv.keep_launch) {
        lv.launch[0] = 0;
    }
    lv.base = 0;
    lv.preboot = false;
    lv.seen = false;
    if (lv.rescan) {
        l_rescan();
    }
    l_arm();
}

static bool l_busy(void)
{
    return lv.step >= L_ASKED && lv.step <= L_SENT;
}

/* A state saved while iOS ran from power on never reaches the UI loop. */
static bool l_held(void)
{
    uint32_t b[4096];

    if (!l_loaded()) {
        return false;
    }
    for (uint32_t at = 0x08800000u; at < 0x0c000000u; at += sizeof(b)) {
        cpu_physical_memory_read(at, b, sizeof(b));
        for (unsigned i = 0; i < G_N_ELEMENTS(b); i++) {
            uint32_t sp = at + 4 * i - 60;

            if (le32_to_cpu(b[i]) == L_MAGIC && in_ram(sp, L_FRAME) &&
                g32(sp + 52) == sp + L_FRAME) {
                return true;
            }
        }
    }
    return false;
}

/* 0: take the folder NANO7_APPS names now. 1: how far that is.
 * 3: as 0, and stay on the iPod's Home Screen even with /iOS/.autoboot. */
int nano7_apps_live(int what);
int nano7_apps_live(int what)
{
    const char *e = getenv("NANO7_APPS");

    if (what == 0 || what == 3) {
        if (!e || !*e) {
            bool had = ap.fp != 0;

            l_unmount();
            return had ? L_RESTART : L_OFF;
        }
        if (lv.file && !strcmp(e, ap.dir)) {
            lv.launch[0] = 0;
            lv.keep_launch = false;
            lv.stay |= what == 3;
            if (what == 3 && !lv.preboot && lv.step == L_ASK && !lv.seen) {
                lv.seen = true;
                lv.preboot = l_held();
            }
            if (what == 3 && lv.preboot) {
                /* iOS holds the UI thread: only a restart gets back. */
                l_rescan();
                return L_RESTART;
            }
            if (l_busy()) {
                lv.rescan = true;
                return L_WORK;
            }
            l_rescan();
        } else {
            l_unmount();
            nano7_apps_init();
            if (!lv.file) {
                return ap.fp ? L_RESTART : -1;
            }
            lv.stay = what == 3;
        }
        nano7_boost(3000);
    }
    if (lv.file && lv.preboot) {
        return L_AWAY;
    }
    return lv.file ? (lv.rescan ? L_WORK : lv.status) : L_OFF;
}

/* The controller on top when that is Home and nothing moves. */
static uint32_t l_home(bool *away)
{
    uint32_t top, app = g32(L_APP);

    *away = false;
    if (g32(L_HISTORY) != L_HISTORY_VT || !in_ram(app, 0x800) ||
        g8(app + 0x7fd) != 42) {
        return 0;
    }
    top = g32(L_HISTORY + 0x10);
    if (!in_ram(top, 0x100) || (top & 3) || g8(L_HISTORY + 0x18)) {
        return 0;
    }
    if (g32(top) != L_HOME_VT) {
        *away = true;
        return 0;
    }
    return g8(top + 0x48) ? 0 : top;
}

static bool l_os_ok(void)
{
    return nano7_osui_call_ok() && g32(L_ALLOC) == 0x4605b570 &&
           g32(0x082ae8dc) == 0x41f0e92d && g32(0x083fa024) == 0xb57cbd3e &&
           l_same(L_GOTO, "HandleGotoMainScreen", 21);
}

/* The registers of the interrupted loop stay on its stack, so a state saved
 * in the middle of a call comes back whole. */
static uint32_t l_scratch(const uint32_t *was)
{
    return was[13] + 64;
}

static bool l_call(uint32_t *r, const uint32_t *was, int step, uint32_t fn,
                   uint32_t a0, uint32_t a1, uint32_t a2)
{
    const uint32_t a[4] = { a0, a1, a2, 0 };

    lv.step = step;
    nano7_osui_call(r, was, fn, a, 0);
    return true;
}

static bool l_send(uint32_t *r, const uint32_t *was)
{
    lv.scanned = false;
    lv.preboot = false;
    return l_call(r, was, L_SENT, g32(L_ACT) & ~1u, lv.home,
                  lv.fresh ? lv.base + lv.init_at : L_GOTO, L_NOOP);
}

static bool l_back(uint32_t *r, uint32_t sp)
{
    for (int i = 0; i < 15; i++) {
        r[i] = g32(sp + 4 * i);
    }
    p32(sp + 60, 0);
    if (lv.rescan) {
        l_rescan();
    }
    return false;
}

static void l_place(uint32_t base)
{
    g_autofree uint8_t *m = g_malloc0(lv.span);

    memcpy(m, lv.file + 24, lv.image);
    for (uint32_t i = 0; i < lv.nreloc; i++) {
        uint8_t *w = m + l_w(24 + lv.image + 4 * i);

        stl_le_p(w, ldl_le_p(w) + base);
    }
    cpu_physical_memory_write(base & 0x7fffffff, m, lv.span);
}

bool nano7_apps_live_busy(void);
bool nano7_apps_live_busy(void)
{
    return l_busy();
}

bool nano7_apps_live_hook(uint32_t *r);
bool nano7_apps_live_hook(uint32_t *r)
{
    uint32_t sp = r[13], r0 = r[0], was[15], act;
    int64_t now;
    bool away;

    if (in_ram(sp, L_FRAME) && g32(sp + 60) == L_MAGIC &&
        g32(sp + 52) == sp + L_FRAME) {
        memcpy(was, r, sizeof(was));
        switch (lv.file ? lv.step : L_IDLE) {
        case L_ASKED:
            if (r0 || !(g8(l_scratch(was) + 24) & 1)) {
                lv.step = L_ASK;
                lv.next = l_now() + 1000;
                return l_back(r, sp);
            }
            return l_call(r, was, L_GOT, L_ALLOC, lv.span + lv.align, 2, 0);
        case L_GOT:
            if (!in_ram(r0, lv.span + lv.align)) {
                l_end(-1);
                return l_back(r, sp);
            }
            lv.base = (r0 + lv.align - 1) & ~(lv.align - 1);
            l_place(lv.base);
            return l_call(r, was, L_ENTERED, lv.base + lv.entry, lv.base,
                          lv.span, lv.version);
        case L_ENTERED:
            if (!l_ours(lv.base)) {
                p32(L_MSG, L_MSG_OS);
                p32(L_RAW, L_RAW_OS);
                p32(L_ACT, L_ACT_OS);
                p32(L_TMPL, L_TMPL_OS);
                l_end(-1);
                return l_back(r, sp);
            }
            fprintf(stderr, "[nano7-apps] resident at %08x\n", lv.base);
            lv.fresh = true;
            return l_send(r, was);
        case L_SENT:
            lv.preboot = lv.stay = false;
            lv.step = L_SCAN;
            lv.until = l_now() + (lv.scanned ? 400 : 2500);
            nano7_boost(2000);
            return l_back(r, sp);
        default:
            return l_back(r, sp);
        }
    }
    if (!lv.file || (lv.step != L_ASK && lv.step != L_SCAN)) {
        return false;
    }
    now = l_now();
    lv.seen = true;
    lv.preboot = false;
    if (lv.step == L_SCAN) {
        if (now < lv.until) {
            return false;
        }
        if (lv.scanned && !lv.launch[0]) {
            l_end(L_DONE);
            return false;
        }
        if (++lv.tries > 4) {
            l_end(lv.scanned ? L_DONE : L_AWAY);
            return false;
        }
        lv.step = L_ASK;
    }
    if (now < lv.next) {
        return false;
    }
    if (!l_os_ok()) {
        l_end(-1);
        return false;
    }
    lv.home = l_home(&away);
    if (!lv.home) {
        lv.status = away ? L_AWAY : L_WORK;
        lv.next = now + 200;
        return false;
    }
    lv.status = L_WORK;
    act = g32(L_ACT);
    if (!l_loaded() && act != L_ACT_OS &&
        !(act >= 0x086c9000u && act < 0x086ca000u)) {
        l_end(L_RESTART);               /* another resident is running */
        return false;
    }
    sp -= L_FRAME;
    for (int i = 0; i < 15; i++) {
        p32(sp + 4 * i, r[i]);
    }
    p32(sp + 60, L_MAGIC);
    memcpy(was, r, sizeof(was));
    was[13] = sp;
    if (lv.base) {
        lv.fresh = false;
        return l_send(r, was);
    }
    cpu_physical_memory_write(l_scratch(was) & 0x7fffffff, "/iPod_Control", 14);
    p32(l_scratch(was) + 24, 0);
    return l_call(r, was, L_ASKED, L_ATTR, l_scratch(was),
                  l_scratch(was) + 24, 0);
}

/* On the idle thread: whether to wake the UI thread now. */
bool nano7_apps_live_wake(void);
bool nano7_apps_live_wake(void)
{
    int64_t now;

    if (!lv.file || (lv.step != L_ASK && lv.step != L_SCAN)) {
        return false;
    }
    now = l_now();
    if (now - lv.woke < (lv.status == L_AWAY ? 1000 : 300)) {
        return false;
    }
    if (lv.status == L_AWAY) {
        bool away;

        if (!l_home(&away)) {
            lv.woke = now;
            return false;
        }
    }
    lv.woke = now;
    return true;
}

static void l_listed(void)
{
    if (lv.file && (lv.step == L_SENT || lv.step == L_SCAN)) {
        lv.scanned = true;
        lv.until = l_now() + (lv.launch[0] ? 2000 : 500);
    }
}

/* /Apps/.autolaunch lives in memory only. */
static bool l_launch_path(int k, uint32_t *r, const char *path)
{
    if (!lv.file || strcmp(path, L_LAUNCH)) {
        return false;
    }
    switch (k) {
    case NANO7_SHARE_EXISTS:
        r[0] = lv.launch[0] != 0;
        return true;
    case NANO7_SHARE_REMOVE:
        r[0] = lv.launch[0] ? 0 : 2;
        lv.launch[0] = 0;
        lv.keep_launch = false;
        lv.until = l_now() + 300;
        return true;
    }
    return false;
}

static bool l_launch_open(AppSlot *s, const char *path)
{
    size_t n = strlen(lv.launch);
    FILE *f;

    if (!lv.file || !n || strcmp(path, L_LAUNCH) || !(f = tmpfile())) {
        return false;
    }
    if (fwrite(lv.launch, 1, n, f) == n && !fflush(f)) {
        s->fd = dup(fileno(f));
        s->size = n;
    }
    fclose(f);
    return true;
}

/* /iOS/.autoboot makes the resident start iOS before it shows Home. */
static bool l_autoboot(int k, uint32_t *r)
{
    static const char path[] = "/iOS/.autoboot";
    bool fresh = lv.step == L_SENT && lv.fresh;

    if (!lv.file || (!fresh && !lv.quiet)) {
        return false;
    }
    if (k == NANO7_SHARE_EXISTS && !r[1] && l_same(r[0], path, sizeof(path))) {
        if (lv.quiet || lv.stay || lv.launch[0]) {
            fprintf(stderr, "[nano7-apps] staying on Home\n");
            r[0] = 0;
            return true;
        }
    } else if (k == NANO7_SHARE_OPEN && !r[3] &&
               l_same(r[1], path, sizeof(path))) {
        if (r[2]) {
            lv.preboot = fresh;         /* this call may not come back */
        } else if (lv.quiet) {
            g_autofree char *quiet = l_quiet_path();

            unlink(quiet);              /* chosen inside the iOS app */
            lv.quiet = false;
        }
    }
    return false;
}

/* /Data/<name> that came in an app's package. Only what the package holds is
 * served; everything else under /Data stays on the disk. */
static void l_scan_data(void)
{
    g_autofree char *data = g_build_filename(ap.dir, "Data", NULL);
    uint64_t h = 0;

    scan_dir(data, "data", -4, &h);
}

static bool l_data(const char *low)
{
    return lv.file && g_str_has_prefix(low, "data/") &&
           (g_hash_table_contains(ap.files, low) ||
            g_hash_table_contains(ap.dirs, low));
}
