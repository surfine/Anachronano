/*
 * nano7_apps.c -- serve /Apps and /Library/resident.hbapp from a host folder
 * (NANO7_APPS=DIR) via Pixo OS's file-API entry points (nano7_share.h).
 *
 * Why file-API interception instead of a FAT32 block overlay (nano7_diskfs.c):
 *   1. Only disk_bootstrap and silver_resident (both via sdk/hb_fs.c) read
 *      /Library/resident.hbapp and /Apps, and every call goes through the
 *      exact 15 OS functions already hooked in nano7_share.h on both Mac TCG
 *      and touch 4 native-run (zero new nrun-sites.txt entries).
 *   2. nano7_media.c dynamically rewrites FAT32 clusters/directories for iOS
 *      music and photos; keeping external apps above the FAT32 layer avoids
 *      cluster/directory conflicts and stale OS FAT caches.
 *   3. Files are streamed read-only via pread() in 16 KB chunks, so large
 *      .hbapp executables (>500 KB) need no 64 KB limit and no full-file RAM
 *      buffer on the 256 MB touch 4.
 *   4. The host tree is latched once at startup (nano7_apps_init), so files
 *      never swap mid-session; changes take effect only after a reboot.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include <dirent.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#include "exec/cpu-common.h"
#include "nano7_guest.h"
#include "nano7_osui.h"
#include "nano7_share.h"
#include "nano7_apps.h"

#define APPS_SLOTS   8
#define NAME_LEN     64          /* with NUL; OS dir iterator holds 80 bytes */
#define READ_CHUNK   16384
#define MAX_DEPTH    3

#define OS_ONE       0x080010b8u /* movs r0, #1; pop {r4, pc} */
#define OS_PATH      0x084255d4u /* (path object, text): makes it */

typedef struct AppFile {
    char *host_path;
    uint64_t size;
    int64_t mtime;
} AppFile;

typedef struct AppSlot {
    uint32_t at;                 /* guest file/dir object address; 0 = free */
    uint64_t pos;                /* byte offset (file) or index (dir) */
    uint64_t size;               /* latched file size */
    int fd;                      /* >= 0 for open read-only file, -1 otherwise */
    GPtrArray *names;            /* borrowed from ap.dirs; NULL for file slot */
} AppSlot;

static struct {
    bool inited;
    bool has_apps;
    bool has_resident;
    uint64_t fp;                 /* 0 when inactive */
    char *dir;
    GHashTable *files;           /* lowercase relpath -> AppFile* */
    GHashTable *dirs;            /* lowercase relpath -> GPtrArray* of "d..."/"f..." */
    AppSlot slot[APPS_SLOTS];
    unsigned next;
} ap;

static uint64_t fnv_step(uint64_t h, const void *p, size_t n)
{
    const uint8_t *b = p;

    while (n--) {
        h = (h ^ *b++) * 1099511628211ull;
    }
    return h;
}

static uint64_t fnv_str(uint64_t h, const char *s)
{
    return fnv_step(h, s, strlen(s) + 1);
}

static uint64_t fnv_u64(uint64_t h, uint64_t v)
{
    return fnv_step(h, &v, sizeof(v));
}

static uint64_t fnv_file_contents(uint64_t h, const char *host_path)
{
    int fd = open(host_path, O_RDONLY);
    uint8_t buf[8192];
    ssize_t n;

    if (fd < 0) {
        return h;
    }
    while ((n = read(fd, buf, sizeof(buf))) > 0) {
        h = fnv_step(h, buf, (size_t)n);
    }
    close(fd);
    return h;
}

static void app_file_free(gpointer p)
{
    AppFile *f = p;

    g_free(f->host_path);
    g_free(f);
}

static void dir_list_free(gpointer p)
{
    g_ptr_array_unref((GPtrArray *)p);
}

static gint cmp_entry(gconstpointer a, gconstpointer b)
{
    const char *x = *(const char *const *)a + 1;
    const char *y = *(const char *const *)b + 1;

    return g_ascii_strcasecmp(x, y);
}

static void slot_clear(AppSlot *s)
{
    if (s->fd >= 0) {
        close(s->fd);
    }
    s->at = 0;
    s->pos = 0;
    s->size = 0;
    s->fd = -1;
    s->names = NULL;
}

static void scan_dir(const char *host_dir, const char *rel_lower, int depth,
                     uint64_t *fp)
{
    DIR *d = opendir(host_dir);
    GPtrArray *entries;
    struct dirent *de;

    if (!d) {
        return;
    }
    entries = g_ptr_array_new_with_free_func(g_free);
    while ((de = readdir(d))) {
        if (de->d_name[0] == '.') {
            continue;
        }
        g_autofree char *child_host = g_build_filename(host_dir, de->d_name,
                                                       NULL);
        struct stat st;

        if (stat(child_host, &st) != 0) {
            continue;
        }
        if (S_ISDIR(st.st_mode)) {
            g_ptr_array_add(entries, g_strconcat("d", de->d_name, NULL));
        } else if (S_ISREG(st.st_mode)) {
            g_ptr_array_add(entries, g_strconcat("f", de->d_name, NULL));
        }
    }
    closedir(d);
    g_ptr_array_sort(entries, cmp_entry);
    g_hash_table_replace(ap.dirs, g_strdup(rel_lower), entries);
    *fp = fnv_str(*fp, rel_lower);
    *fp = fnv_u64(*fp, entries->len);

    for (guint i = 0; i < entries->len; i++) {
        const char *tag_name = g_ptr_array_index(entries, i);
        char kind = tag_name[0];
        const char *name = tag_name + 1;
        g_autofree char *child_host = g_build_filename(host_dir, name, NULL);
        g_autofree char *name_low = g_ascii_strdown(name, -1);
        g_autofree char *child_rel = g_strconcat(rel_lower, "/", name_low,
                                                 NULL);

        if (kind == 'd') {
            if (depth < MAX_DEPTH) {
                scan_dir(child_host, child_rel, depth + 1, fp);
            }
        } else {
            struct stat st;

            if (stat(child_host, &st) == 0 && S_ISREG(st.st_mode)) {
                AppFile *af = g_new0(AppFile, 1);

                af->host_path = g_strdup(child_host);
                af->size = (uint64_t)st.st_size;
                af->mtime = (int64_t)st.st_mtime;
                g_hash_table_replace(ap.files, g_strdup(child_rel), af);
                *fp = fnv_str(*fp, child_rel);
                *fp = fnv_u64(*fp, af->size);
                *fp = fnv_u64(*fp, (uint64_t)af->mtime);
                /* manifest.napp holds FNV-1a of app.hbapp and icon.bin */
                if (!strcmp(name_low, "manifest.napp")) {
                    *fp = fnv_file_contents(*fp, child_host);
                }
            }
        }
    }
}

void nano7_apps_init(void)
{
    const char *e = getenv("NANO7_APPS");
    struct stat st;
    uint64_t h = 14695981039346656037ull;

    if (ap.inited) {
        return;
    }
#ifdef NANO_SELF_IOS
    if (!e || !*e || !g_file_test(e, G_FILE_TEST_IS_DIR)) {
        return;
    }
#endif
    ap.inited = true;
    for (int i = 0; i < APPS_SLOTS; i++) {
        ap.slot[i].fd = -1;
    }
    if (!e || !*e || !g_file_test(e, G_FILE_TEST_IS_DIR)) {
        return;
    }
    ap.dir = g_strdup(e);
    ap.files = g_hash_table_new_full(g_str_hash, g_str_equal, g_free,
                                     app_file_free);
    ap.dirs = g_hash_table_new_full(g_str_hash, g_str_equal, g_free,
                                    dir_list_free);

    g_autofree char *res_host = g_build_filename(ap.dir, "Library",
                                                 "resident.hbapp", NULL);
    if (stat(res_host, &st) == 0 && S_ISREG(st.st_mode) && st.st_size > 0) {
        AppFile *af = g_new0(AppFile, 1);

        af->host_path = g_strdup(res_host);
        af->size = (uint64_t)st.st_size;
        af->mtime = (int64_t)st.st_mtime;
        g_hash_table_replace(ap.files, g_strdup("library/resident.hbapp"), af);
        ap.has_resident = true;
        h = fnv_str(h, "library/resident.hbapp");
        h = fnv_u64(h, af->size);
        h = fnv_u64(h, (uint64_t)af->mtime);
        h = fnv_file_contents(h, res_host);
    }

    g_autofree char *apps_host = g_build_filename(ap.dir, "Apps", NULL);
    if (stat(apps_host, &st) == 0 && S_ISDIR(st.st_mode)) {
        ap.has_apps = true;
        scan_dir(apps_host, "apps", 0, &h);
    }

    if (ap.has_resident || ap.has_apps) {
        ap.fp = h ? h : 1;
        fprintf(stderr, "[nano7-apps] mounted %s (resident=%d apps=%d "
                "files=%u dirs=%u fp=%016" PRIx64 ")\n",
                ap.dir, ap.has_resident, ap.has_apps,
                g_hash_table_size(ap.files), g_hash_table_size(ap.dirs),
                ap.fp);
    } else {
        g_clear_pointer(&ap.files, g_hash_table_unref);
        g_clear_pointer(&ap.dirs, g_hash_table_unref);
        g_clear_pointer(&ap.dir, g_free);
    }
}

bool nano7_apps_active(void)
{
    return ap.fp != 0;
}

uint64_t nano7_apps_fp(void)
{
    return ap.fp;
}

uint64_t nano7_apps_read_fp(const char *slot_dir)
{
    g_autofree char *p = g_build_filename(slot_dir, "apps.fp", NULL);
    g_autofree char *t = NULL;
    unsigned long long v = 0;

    if (!g_file_get_contents(p, &t, NULL, NULL)) {
        return 0;
    }
    return sscanf(t, "N7APPS1 %llx", &v) == 1 ? (uint64_t)v : 0;
}

bool nano7_apps_write_fp(const char *slot_dir)
{
    g_autofree char *p = g_build_filename(slot_dir, "apps.fp", NULL);

    if (!ap.fp) {
        unlink(p);
        return true;
    }
    g_autofree char *t = g_strdup_printf("N7APPS1 %016" PRIx64 "\n", ap.fp);
    return g_file_set_contents(p, t, -1, NULL);
}

void nano7_apps_reset(void)
{
    for (int i = 0; i < APPS_SLOTS; i++) {
        slot_clear(&ap.slot[i]);
    }
}

/* Normalize a guest path into lowercase relative path without leading/trailing
 * slashes, returning NULL if outside our intercepted scope. */
static char *path_of(uint32_t at)
{
    char p[256];
    int n = 0;
    char *low;

    if (!at || !ap.fp) {
        return NULL;
    }
    do {
        if (!in_ram(at + n, 1)) {
            return NULL;
        }
        p[n] = (char)g8(at + n);
    } while (p[n++] && n < (int)sizeof(p));
    if (p[n - 1]) {
        return NULL;
    }
    n--;
    while (n > 1 && p[n - 1] == '/') {
        p[--n] = 0;
    }
    const char *s = p;
    while (*s == '/') {
        s++;
    }
    if (!*s) {
        return NULL;
    }
    /* Quick prefix rejection before allocation */
    if (!((s[0] == 'A' || s[0] == 'a') && (s[1] == 'P' || s[1] == 'p')) &&
        !((s[0] == 'L' || s[0] == 'l') && (s[1] == 'I' || s[1] == 'i'))) {
        return NULL;
    }
    low = g_ascii_strdown(s, -1);
    if (ap.has_resident && !strcmp(low, "library/resident.hbapp")) {
        return low;
    }
    if (ap.has_apps && (!strcmp(low, "apps") || g_str_has_prefix(low, "apps/"))) {
        if (strstr(low, "..")) {
            g_free(low);
            return NULL;
        }
        return low;
    }
    g_free(low);
    return NULL;
}

static AppSlot *slot_at(uint32_t at)
{
    for (int i = 0; i < APPS_SLOTS && at; i++) {
        if (ap.slot[i].at == at) {
            return &ap.slot[i];
        }
    }
    return NULL;
}

static AppSlot *slot_new(uint32_t at)
{
    AppSlot *s = slot_at(at);

    for (int i = 0; i < APPS_SLOTS && !s; i++) {
        s = ap.slot[i].at ? NULL : &ap.slot[i];
    }
    if (!s) {
        s = &ap.slot[ap.next++ % APPS_SLOTS];
    }
    slot_clear(s);
    s->at = at;
    return s;
}

static bool done(uint32_t *r, uint32_t result)
{
    r[0] = result;
    return true;
}

static bool os_ok(void)
{
    static int ok;

    if (!ok) {
        ok = nano7_osui_call_ok() && g32(OS_ONE) == 0xbd102001 &&
             g32(OS_PATH) == 0xf001b510 ? 1 : -1;
        if (ok < 0) {
            fprintf(stderr, "[nano7-apps] another OS: left alone\n");
        }
    }
    return ok > 0;
}

static bool f_open(uint32_t *r)
{
    g_autofree char *path = r[3] ? NULL : path_of(r[1]);
    AppSlot *s = slot_at(r[0]);

    if (s) {
        slot_clear(s);
    }
    if (!path) {
        return false;
    }
    s = slot_new(r[0]);
    if (r[2]) {
        AppFile *af = g_hash_table_lookup(ap.files, path);

        if (af) {
            s->fd = open(af->host_path, O_RDONLY);
            s->size = s->fd >= 0 ? af->size : 0;
            if (s->fd >= 0 && !strcmp(path, "library/resident.hbapp")) {
                fprintf(stderr, "[nano7-apps] open %s (%llu bytes)\n",
                        path, (unsigned long long)s->size);
            }
        }
    }
    return done(r, r[0]);
}

static bool f_read(uint32_t *r, AppSlot *s)
{
    uint32_t got = 0;

    if (s->fd >= 0) {
        uint64_t rem = s->pos < s->size ? s->size - s->pos : 0;
        uint32_t want = (uint32_t)MIN((uint64_t)r[1], rem);
        uint8_t buf[READ_CHUNK];

        if (!in_ram(r[2], want)) {
            if (in_ram(r[3], 4)) {
                p32(r[3], 0);
            }
            return done(r, 1);
        }
        while (got < want) {
            uint32_t chunk = MIN((uint32_t)sizeof(buf), want - got);
            ssize_t k = pread(s->fd, buf, chunk, (off_t)(s->pos + got));

            if (k <= 0) {
                break;
            }
            cpu_physical_memory_write((r[2] + got) & 0x7fffffff, buf, (size_t)k);
            got += (uint32_t)k;
        }
        s->pos += got;
    }
    if (in_ram(r[3], 4)) {
        p32(r[3], got);
    }
    return done(r, s->fd >= 0 ? 0 : 1);
}

static bool f_path(int k, uint32_t *r)
{
    g_autofree char *path = r[k == NANO7_SHARE_SIZE ||
                              k == NANO7_SHARE_ATTR ? 2 : 1] ? NULL :
                            path_of(r[0]);
    AppFile *af;
    bool is_dir;

    if (!path) {
        return false;
    }
    af = g_hash_table_lookup(ap.files, path);
    is_dir = !af && g_hash_table_contains(ap.dirs, path);
    switch (k) {
    case NANO7_SHARE_EXISTS:
        r[0] = (af || is_dir) ? 1 : 0;
        break;
    case NANO7_SHARE_ATTR:
        if ((af || is_dir) && in_ram(r[1], 1)) {
            uint8_t v = is_dir ? 1 : 0;

            cpu_physical_memory_write(r[1] & 0x7fffffff, &v, 1);
        }
        r[0] = (af || is_dir) ? 0 : 2;
        break;
    case NANO7_SHARE_SIZE:
        if (af && in_ram(r[1], 8)) {
            p32(r[1], (uint32_t)af->size);
            p32(r[1] + 4, (uint32_t)(af->size >> 32));
        }
        r[0] = af ? 0 : 2;
        break;
    case NANO7_SHARE_REMOVE:
        r[0] = (af || is_dir) ? 5 : 2;
        break;
    case NANO7_SHARE_MKDIR:
        r[0] = is_dir ? 13 : 3;
        break;
    }
    return true;
}

static bool f_list(uint32_t *r)
{
    g_autofree char *path = r[3] ? NULL : path_of(r[1]);
    AppSlot *s = slot_at(r[0]);

    if (s) {
        slot_clear(s);
    }
    if (!path) {
        return false;
    }
    s = slot_new(r[0]);
    s->names = g_hash_table_lookup(ap.dirs, path);
    return done(r, r[0]);
}

static bool f_next(uint32_t *r, AppSlot *s)
{
    uint32_t was[15], sp = r[13] - 56, at = r[0];
    const uint32_t a[4] = { r[1], at };
    const char *name;
    uint8_t dir;

    if (!s->names || s->pos >= s->names->len || !in_ram(at, NAME_LEN)) {
        return done(r, 0);
    }
    name = g_ptr_array_index(s->names, (guint)s->pos++);
    dir = *name++ == 'd';
    if (strlen(name) + 1 > NAME_LEN) {
        return done(r, 0);
    }
    cpu_physical_memory_write(at & 0x7fffffff, name, strlen(name) + 1);
    if (in_ram(r[2], 1)) {
        cpu_physical_memory_write(r[2] & 0x7fffffff, &dir, 1);
    }
    p32(sp + 48, r[4]);
    p32(sp + 52, r[14]);
    memcpy(was, r, sizeof(was));
    was[13] = sp + 48;
    nano7_os_call(r, was, OS_PATH, a, 0, OS_ONE);
    return true;
}

bool nano7_apps_hook(int k, uint32_t *r)
{
    AppSlot *s;

    if (!ap.fp) {
        return false;
    }
    switch (k) {
    case NANO7_SHARE_OPEN:
        return os_ok() && f_open(r);
    case NANO7_SHARE_LIST:
        return os_ok() && f_list(r);
    case NANO7_SHARE_EXISTS:
    case NANO7_SHARE_REMOVE:
    case NANO7_SHARE_MKDIR:
    case NANO7_SHARE_SIZE:
    case NANO7_SHARE_ATTR:
        return os_ok() && f_path(k, r);
    }
    s = slot_at(r[0]);
    if (!s) {
        return false;
    }
    switch (k) {
    case NANO7_SHARE_READY:
        return done(r, s->fd >= 0 ? 1 : 0);
    case NANO7_SHARE_READ:
        return f_read(r, s);
    case NANO7_SHARE_WRITE:
        if (in_ram(r[3], 4)) {
            p32(r[3], 0);
        }
        return done(r, 1);
    case NANO7_SHARE_CUT:
        return done(r, 1);
    case NANO7_SHARE_FLUSH:
        return done(r, 0);
    case NANO7_SHARE_CLOSE:
        slot_clear(s);
        return done(r, 0);
    case NANO7_SHARE_NEXT:
        return f_next(r, s);
    case NANO7_SHARE_LISTED:
        slot_clear(s);
        return done(r, r[0]);
    }
    return false;
}
