/*
 * nano7_media.c -- the iOS media library on the nano's own disk, without
 * copying the songs.
 *
 * NANO7_MEDIA=DIR.  Another program (tools/medialib) turns the iOS library
 * into the nano's five SQLite files and the artwork, in a folder of its own
 * below DIR, and then writes DIR/manifest:
 *
 *   N7MEDIA1 <id>                      another id = another library
 *   drop <path on the nano>            taken out first, with all it holds
 *   file <size> <mtime> <path on the nano>\t<file here>
 *                                      mtime 0: the file may have grown since
 *   sign <path on the nano>\t<Locations.itdb here>
 *                                      its .cbk, for this nano
 *   photos <size> 0 <path on the nano>\t<list here>
 *                                      pictures, made when they are read
 *                                      (nano7_photo.c)
 *   end
 *   list <time> <path on the nano>     a playlist of the nano's own that iOS
 *                                      has taken: goes as well, if nothing was
 *                                      done to it since (nano7_lists.c).  An
 *                                      older version stops reading at the end.
 *
 * DIR/Data, DIR/Data.edits: contacts, calendar, ...: nano7_share.c.
 *
 * The OS reads and writes its disk with two functions above its flash
 * translation layer, in 4 KB blocks.  Both are caught at their entry.  A
 * block is, in this order: one of ours in memory (folders, the FAT, the
 * signature, and what the OS wrote over any of our blocks), a piece of a
 * file here (read when asked, never written), or the OS's own business.
 *
 * A new library goes in the way a sync does.  The OS gets the message its
 * USB code sends when a computer takes the disk: it stops the music, closes
 * the database and lets go of the disk.  No computer is there, so it takes
 * the disk back at once, mounts it again and reads the database.  Before the
 * first block of that mount is served, the folders and the FAT are edited:
 * the OS's own read function fetches them as they are at that moment, so
 * whatever the OS has written since stays.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include <sys/mman.h>
#include <sys/stat.h>
#include <zlib.h>
#include "qemu/bswap.h"
#include "qemu/host-utils.h"
#include "qemu/thread.h"
#include "cpu.h"
#include "exec/cpu-common.h"
#include "nano7_guest.h"
#include "nano7_diskfs.h"
#include "nano7_fmc.h"
#include "nano7_i2s.h"
#include "nano7_media.h"
#include "nano7_link.h"
#include "nano7_lists.h"
#include "nano7_marks.h"
#include "nano7_vdec.h"
#include "nano7_osui.h"
#include "nano7_photo.h"
#include "nano7_touch.h"
#include "nano7_apps.h"
#include "hashab/calcHashAB.h"

#define BLK         4096
#define DATA_LBA    49216           /* the data partition's own MBR */
#define TOUCH_WAIT  30000           /* ms: a new library waits for this long */
#define STOP_WAIT   10000           /* without a touch and without a song, */
#define START_TIME  10000           /* but not in the first seconds */
#define WAIT_FIRST  60000           /* ms: when it could not go in, and then */
#define WAIT_LAST   3600000         /* twice as long each time, up to this */

const uint32_t nano7_media_place[NANO7_MEDIA_PLACES] = {
    [NANO7_MEDIA_READ]     = 0x0855048c,  /* (dev, block, count, buffer) */
    [NANO7_MEDIA_READ_END] = 0x08550550,  /* pop {r4-r8, pc}; r0 = 0: done */
    [NANO7_MEDIA_WRITE]    = 0x08550694,  /* as the read, one more on sp */
    [NANO7_MEDIA_POST]     = 0x081ebf78,  /* (plugin) */
    [NANO7_MEDIA_UI]       = 0x08005628,
    /* (song's numbers, date), (.., date), (.., stars * 20): called when it
     * happens; the database gets it up to 20 minutes later */
    [NANO7_MEDIA_PLAYED]   = 0x08490192,
    [NANO7_MEDIA_SKIPPED]  = 0x084901dc,
    [NANO7_MEDIA_RATED]    = 0x084901ba,
    [NANO7_MEDIA_WINDOW]   = 0x081d8248,  /* (window, to, block, count) */
    [NANO7_MEDIA_IDLE]     = 0x083ff2a8,
    [NANO7_MEDIA_HEARD]    = 0x0847de9a,  /* r4 = (vtable, -, pid) */
    [NANO7_MEDIA_PLACE_AT] = 0x0849026a,  /* (song's numbers, -, ms: double) */
    [NANO7_MEDIA_STARS]    = 0x08265c28,  /* r5 = page */
    [NANO7_MEDIA_FILM]     = 0x082328f8,  /* r0 = driver */
    [NANO7_MEDIA_FILM_END] = 0x08232f44,
    [NANO7_MEDIA_FILM_CLOCK] = 0x080bff42,
#define X(name, at) [NANO7_MEDIA_SHARE + NANO7_SHARE_##name] = at,
    NANO7_SHARE_LIST(X)
#undef X
};
const int nano7_media_places = NANO7_MEDIA_PLACES;

/* the music application's object and what it holds */
#define OS_APP          0x08812dfcu
#define APP_PLUGIN      952
#define APP_DB_OPEN     0x40d
#define APP_STATE       0x7fd       /* 42 as always, 43..47 disk mode */
#define APP_RELOAD      47
#define PLUGIN_VT       0x087ac154u
#define OS_PLAYER       0x088132f8u
#define OS_RUN          0x08814224u /* -> +8 the run that is on or being set up,
                                     * 0: none */
#define OS_NUMBER       0x089143d8u /* the OS's own: its length, 8; its bytes */
#define SYSCFG_IN       0x0ba00000u /* another one may be in here */

bool nano7_media_on;

typedef struct MExt {               /* blocks that are a file here */
    uint32_t lba, n, file;
} MExt;

#define PHOTOS      "photos:"       /* before the path of a list of them */

typedef struct MFile {
    char *path;
    uint64_t size;
    int64_t mtime;
    int fd;                         /* -1: not open, -2: gone or changed */
    Nano7Photos *photos;
    const Nano7Small *small;        /* a film too large for the nano */
} MFile;

typedef struct Chain {              /* a call of the read function */
    uint32_t sp, lr;                /* as it was entered; sp 0: free */
    uint32_t lba, n, buf;           /* what the OS asked for */
    uint32_t at, cnt;               /* what the function reads now */
    uint8_t edit;                   /* it fetches blocks for the edit */
    uint8_t enter;                  /* on its way back to the entry; 2: with
                                     * the call as it was */
    uint8_t single;                 /* a longer read failed: one by one up */
    uint8_t pad;                    /* to `upto` */
    uint32_t upto;
} Chain;

static struct {
    char *dir, *id, *saved_id;      /* id: the library that is in */
    char *was_id;                   /* saved_id before the last save */
    bool told;                      /* .. which has put its own there */
    GHashTable *ov;                 /* GUINT_TO_POINTER(lba) -> block */
    GArray *ext;                    /* MExt by lba */
    GPtrArray *files;               /* MFile */
    /* a new one */
    char *new_id;
    char **drop;
    GPtrArray *nfiles, *nhost;      /* Nano7DiskFile, char * (here) */
    GPtrArray *nlists;              /* "<time> <path>" */
    char *sign_path, *sign_host;
    uint8_t *sig;
    gsize sig_len;
    struct timespec seen;           /* the manifest that was read last */
    bool waits;                     /* came while the OS was in use */
    int64_t look, posted;           /* ms */
    int64_t later, wait;            /* ms: not before, and for how long */
    int64_t began, stopped;         /* the OS; the song (0: one plays) */
    bool played;                    /* there was one since */
    unsigned tries;
    GHashTable *live;               /* blocks the OS's function fetched */
    GArray *need;
    unsigned need_at, rounds;
    bool recs;                      /* the edit has looked for recordings */
    int64_t t0;
    /* a call put in front of another one */
    struct { uint32_t r[15], stage; } inj;
    Chain chain[4];
    uint64_t rd_mem, rd_file, rd_bad;
    Nano7DiskDir at[NANO7_ATS];     /* the folders with the nano's own lists,
                                     * the voice memos and the workouts */
    int64_t lists;                  /* ms: one has been written; 0: none */
} m = {
    .at = { { .path = NANO7_LISTS_DIR, .part = NANO7_LISTS_PRE },
            { .path = NANO7_MEMOS_DIR, .part = "", .names = true,
              .make = true },
            { .path = NANO7_RUNS_DIR "/nikeinternal/latest", .part = "",
              .names = true, .make = true },
            { .path = NANO7_RUNS_DIR "/pedometer/latest", .part = "",
              .names = true, .make = true } }
};

/* the functions are the ones this knows */
static bool code_ok(void)
{
    static int ok;

    if (!ok) {
        ok = g32(0x08550490) == 0x4f31460e && g32(0x08550494) == 0x24002014 &&
             g32(0x0855054c) == 0x2017b115 && g32(0x08550554) == 0xe7fb2000 &&
             g32(0x08550698) == 0x4f36460e && g32(0x0855069c) == 0x24002014 ?
             1 : -1;
        if (ok < 0 && !g32(0x08550490)) {
            ok = 0;                 /* the OS is not there yet */
            return false;
        }
        if (ok < 0) {
            fprintf(stderr, "[nano7-media] another OS: left alone\n");
        }
    }
    return ok > 0;
}

/* ------------------------------------------------------------- blocks */
static const MExt *ext_of(uint32_t lba)
{
    int lo = 0, hi = m.ext->len - 1;

    while (lo <= hi) {
        int mid = (lo + hi) / 2;
        const MExt *e = &g_array_index(m.ext, MExt, mid);

        if (lba < e->lba) {
            hi = mid - 1;
        } else if (lba >= e->lba + e->n) {
            lo = mid + 1;
        } else {
            return e;
        }
    }
    return NULL;
}

static bool ours(uint32_t lba)
{
    return g_hash_table_contains(m.ov, GUINT_TO_POINTER(lba)) || ext_of(lba);
}

/* len bytes of a file here; zeros behind its end; false: it is not the file
 * the library was made with */
static bool file_read(MFile *f, uint64_t off, uint8_t *b, size_t len)
{
    size_t got = 0;

    if (g_str_has_prefix(f->path, PHOTOS)) {
        if (!f->photos) {
            f->photos = nano7_photos_open(f->path + strlen(PHOTOS));
        }
        nano7_photos_read(f->photos, off, b, len);
        return true;
    }
    if (g_str_has_suffix(f->path, "/F1005_1.ithmb")) {
        nano7_photos_soon();
    }
    if (f->fd == -1) {
        struct stat st;

        f->fd = open(f->path, O_RDONLY);
        if (f->fd < 0 || fstat(f->fd, &st) || st.st_size < f->size ||
            (f->mtime && (st.st_size != f->size ||
                          st.st_mtime != f->mtime))) {
            fprintf(stderr, "[nano7-media] gone, or not the same any more "
                    "(%s): %s\n", f->fd < 0 ? strerror(errno) : "changed",
                    f->path);
            if (f->fd >= 0) {
                close(f->fd);
            }
            f->fd = -2;
        }
        f->small = nano7_vdec_small(m.dir, f->path);
    }
    if (f->fd < 0) {
        return false;
    }
    while (got < len && off + got < f->size) {
        ssize_t n = pread(f->fd, b + got, len - got, off + got);

        if (n < 0 && errno == EINTR) {
            continue;
        }
        if (n <= 0) {
            return false;
        }
        got += n;
    }
    memset(b + got, 0, len - got);
    if (f->small) {
        nano7_vdec_seen(f->small, off, b, len);
    }
    return true;
}

/* few files are read at a time: keep the last ones open only */
static void file_trim(uint32_t keep)
{
    static uint32_t last[8];
    static unsigned k;

    for (unsigned i = 0; i < ARRAY_SIZE(last); i++) {
        if (last[i] == keep + 1) {
            return;
        }
    }
    if (last[k] && last[k] - 1 < m.files->len) {
        MFile *f = g_ptr_array_index(m.files, last[k] - 1);

        if (f->fd >= 0) {
            close(f->fd);
            f->fd = -1;
        }
    }
    last[k] = keep + 1;
    k = (k + 1) % ARRAY_SIZE(last);
}

/* those of the blocks that are ours, into the guest's buffer */
static bool serve(uint32_t lba, uint32_t n, uint32_t buf)
{
    static uint8_t t[16 * BLK];
    bool ok = true;

    while (n) {
        const uint8_t *b = g_hash_table_lookup(m.ov, GUINT_TO_POINTER(lba));
        const MExt *e;
        uint32_t k = 1;

        if (b) {
            cpu_physical_memory_write(buf & 0x7fffffff, b, BLK);
            m.rd_mem++;
        } else if ((e = ext_of(lba))) {
            while (k < n && k < 16 && lba + k < e->lba + e->n &&
                   !g_hash_table_contains(m.ov, GUINT_TO_POINTER(lba + k))) {
                k++;
            }
            file_trim(e->file);
            if (file_read(g_ptr_array_index(m.files, e->file),
                          (uint64_t)(lba - e->lba) * BLK, t, k * BLK)) {
                cpu_physical_memory_write(buf & 0x7fffffff, t, k * BLK);
                m.rd_file += k;
            } else {
                ok = false;
                m.rd_bad += k;
            }
        }
        lba += k;
        buf += k * BLK;
        n -= k;
    }
    return ok;
}

/*
 * All but the first 2 MB of them are in a file without a name.  Two hours of a
 * voice memo are 68 MB: iOS ends a program that has that much of its own, but
 * what is in a file it can write out.
 */
#define OV_RUN      256             /* blocks taken at a time */

static struct {
    int fd;
    uint32_t runs, n;               /* n: blocks in the file */
    uint8_t *last;                  /* the run in the file taken last */
    GPtrArray *free;
} ovf = { .fd = -1 };

static void ov_free(gpointer b)
{
    g_ptr_array_add(ovf.free, b);
}

static uint8_t *ov_new(void)
{
    if (!ovf.free->len) {
        static const uint8_t none[BLK];
        off_t at = (off_t)ovf.n * BLK;
        uint8_t *p = MAP_FAILED;
        int i = 0;

        if (ovf.fd < 0 && ovf.runs >= 2) {
            g_autofree char *t = g_build_filename(m.dir, "blocks.XXXXXX", NULL);

            ovf.fd = mkstemp(t);
            if (ovf.fd >= 0) {
                unlink(t);
            }
        }
        /* written, so that a full disk is found out here */
        while (ovf.fd >= 0 && i < OV_RUN &&
               pwrite(ovf.fd, none, BLK, at + i * BLK) == BLK) {
            i++;
        }
        if (i == OV_RUN) {
            p = mmap(NULL, OV_RUN * BLK, PROT_READ | PROT_WRITE, MAP_SHARED,
                     ovf.fd, at);
        }
        if (p == MAP_FAILED) {
            p = g_malloc(OV_RUN * BLK);
        } else {
            ovf.n += OV_RUN;
            if (ovf.last) {             /* full: the file is enough of it */
                msync(ovf.last, OV_RUN * BLK, MS_ASYNC);
                madvise(ovf.last, OV_RUN * BLK, MADV_DONTNEED);
            }
            ovf.last = p;
        }
        ovf.runs++;
        for (i = OV_RUN - 1; i >= 0; i--) {
            ov_free(p + i * BLK);
        }
    }
    return g_ptr_array_remove_index_fast(ovf.free, ovf.free->len - 1);
}

static void put_block(uint32_t lba, const uint8_t *b)
{
    uint8_t *to = g_hash_table_lookup(m.ov, GUINT_TO_POINTER(lba));

    if (!to) {
        to = ov_new();
        g_hash_table_insert(m.ov, GUINT_TO_POINTER(lba), to);
    }
    memcpy(to, b, BLK);
}

/*
 * The rest of the data partition.  The OS writes its files there in pieces of
 * 512 bytes; for each it reads 32 KB and writes a block, and its translation
 * layer needs 2 to 8 ms for that on a slow host: leaving Radio was 64 times
 * that, and the first look at Settings with homebrew on the disk 140.  So
 * what the OS writes stays in memory like what it writes over our blocks, and
 * the blocks it has read last are kept.
 */
#define DC_MAX      256
#define DC_RUN      16              /* longer reads are not kept */

static struct {
    GHashTable *at;                 /* block -> entry + 1 */
    uint32_t lba[DC_MAX], used[DC_MAX], clock;
    uint8_t *b[DC_MAX];
    uint64_t hits;
} dc;

static const uint8_t *dc_find(uint32_t lba)
{
    unsigned i = !dc.at ? 0 : GPOINTER_TO_UINT(
        g_hash_table_lookup(dc.at, GUINT_TO_POINTER(lba)));

    if (!i) {
        return NULL;
    }
    dc.used[i - 1] = ++dc.clock;
    return dc.b[i - 1];
}

/* the OS has read these; what is in m.ov counts before them */
static void dc_put(uint32_t lba, uint32_t n, uint32_t buf)
{
    if (!dc.at) {
        dc.at = g_hash_table_new(NULL, NULL);
    }
    for (; n; n--, lba++, buf += BLK) {
        unsigned i = GPOINTER_TO_UINT(
            g_hash_table_lookup(dc.at, GUINT_TO_POINTER(lba)));

        if (!i) {
            for (unsigned k = 1; k < DC_MAX; k++) {
                i = (int32_t)(dc.used[k] - dc.used[i]) < 0 ? k : i;
            }
            if (!dc.b[i]) {
                dc.b[i] = g_malloc(BLK);
            } else if (dc.lba[i]) {
                g_hash_table_remove(dc.at, GUINT_TO_POINTER(dc.lba[i]));
            }
            dc.lba[i] = lba;
            g_hash_table_insert(dc.at, GUINT_TO_POINTER(lba),
                                GUINT_TO_POINTER(++i));
        }
        dc.used[i - 1] = ++dc.clock;
        cpu_physical_memory_read(buf & 0x7fffffff, dc.b[i - 1], BLK);
    }
}

static void dc_clear(void)
{
    g_clear_pointer(&dc.at, g_hash_table_unref);
    memset(dc.lba, 0, sizeof(dc.lba));
}

/* those of up to 64 blocks that are kept and not ours */
static uint64_t dc_have(uint32_t lba, uint32_t n)
{
    uint64_t had = 0;

    for (uint32_t i = 0; lba >= DATA_LBA && n <= 64 && i < n; i++) {
        had |= (uint64_t)(!ours(lba + i) && dc_find(lba + i)) << i;
    }
    return had;
}

static void dc_out(uint32_t lba, uint64_t had, uint32_t buf)
{
    for (; had; had &= had - 1) {
        unsigned i = ctz64(had);

        cpu_physical_memory_write((buf + i * BLK) & 0x7fffffff,
                                  dc_find(lba + i), BLK);
        dc.hits++;
    }
}

/*
 * The library's own small files (its databases, the small covers): read once,
 * so that the kernel has them in its cache.  The OS asks for a piece of them
 * in the middle of a list, and 32 KB from the flash take 2-4 ms.
 */
#define WARM_MAX    (4 << 20)
#define WARM_BUF    (256 << 10)

static void *warm_read(void *opaque)
{
    g_auto(GStrv) paths = opaque;
    g_autofree char *b = g_malloc(WARM_BUF);

    for (int i = 0; paths[i]; i++) {
        int fd = open(paths[i], O_RDONLY);

        while (fd >= 0 && read(fd, b, WARM_BUF) > 0) {
        }
        if (fd >= 0) {
            close(fd);
        }
    }
    return NULL;
}

static void warm(void)
{
    GPtrArray *a = g_ptr_array_new();
    QemuThread t;

    for (guint i = 0; i < m.files->len; i++) {
        MFile *f = g_ptr_array_index(m.files, i);

        if (g_str_has_prefix(f->path, m.dir) && f->size <= WARM_MAX) {
            g_ptr_array_add(a, g_strdup(f->path));
        }
    }
    g_ptr_array_add(a, NULL);
    qemu_thread_create(&t, "warm", warm_read, g_ptr_array_free(a, false),
                       QEMU_THREAD_DETACHED);
}

/* ------------------------------------------------------- a new library */
static void new_clear(void)
{
    g_clear_pointer(&m.new_id, g_free);
    g_clear_pointer(&m.drop, g_strfreev);
    g_clear_pointer(&m.nfiles, g_ptr_array_unref);
    g_clear_pointer(&m.nhost, g_ptr_array_unref);
    g_clear_pointer(&m.nlists, g_ptr_array_unref);
    g_clear_pointer(&m.sign_path, g_free);
    g_clear_pointer(&m.sign_host, g_free);
    g_clear_pointer(&m.sig, g_free);
    m.sig_len = 0;
    g_clear_pointer(&m.live, g_hash_table_unref);
    if (m.need) {
        g_array_set_size(m.need, 0);
    }
    m.need_at = m.rounds = 0;
    m.recs = false;
}

static void dfile_free(gpointer p)
{
    g_free(((Nano7DiskFile *)p)->path);
    g_free(p);
}

static bool new_parse(char *text)
{
    g_auto(GStrv) lines = g_strsplit(text, "\n", -1);
    g_autoptr(GPtrArray) drop = g_ptr_array_new();
    int i;

    if (!lines[0] || !g_str_has_prefix(lines[0], "N7MEDIA1 ") ||
        !lines[0][9]) {
        return false;
    }
    if (!g_strcmp0(m.id, lines[0] + 9) && m.at[1].spc &&
        m.at[NANO7_AT_WALKS].spc) {
        return true;                /* it is in already; by a version that did
                                     * not know those folders: once more */
    }
    m.nfiles = g_ptr_array_new_with_free_func(dfile_free);
    m.nhost = g_ptr_array_new_with_free_func(g_free);
    m.nlists = g_ptr_array_new_with_free_func(g_free);
    for (i = 1; lines[i] && strcmp(lines[i], "end"); i++) {
        char *s = lines[i], *tab = strchr(s, '\t');

        if (g_str_has_prefix(s, "drop ")) {
            g_ptr_array_add(drop, g_strdup(s + 5));
        } else if (g_str_has_prefix(s, "sign ") && tab) {
            *tab = 0;
            m.sign_path = g_strdup(s + 5);
            m.sign_host = g_strdup(tab + 1);
        } else if ((g_str_has_prefix(s, "file ") ||
                    g_str_has_prefix(s, "photos ")) && tab) {
            Nano7DiskFile *f = g_new0(Nano7DiskFile, 1);
            const char *pre = *s == 'p' ? PHOTOS : "";

            f->size = g_ascii_strtoull(strchr(s, ' '), &s, 10);
            f->mtime = g_ascii_strtoll(s, &s, 10);
            *tab = 0;
            f->path = g_strdup(*s ? s + 1 : s);
            g_ptr_array_add(m.nfiles, f);
            g_ptr_array_add(m.nhost, g_strconcat(pre, tab + 1, NULL));
        } else {
            break;
        }
    }
    g_ptr_array_add(drop, NULL);
    m.drop = g_strdupv((char **)drop->pdata);
    g_ptr_array_set_size(drop, drop->len - 1);
    g_ptr_array_set_free_func(drop, g_free);
    if (!lines[i] || strcmp(lines[i], "end")) {     /* cut short, or worse */
        return false;
    }
    while (lines[++i]) {
        if (g_str_has_prefix(lines[i], "list ") && strchr(lines[i] + 5, ' ')) {
            g_ptr_array_add(m.nlists, g_strdup(lines[i] + 5));
        }
    }
    m.new_id = g_strdup(lines[0] + 9);
    return true;
}

/* is there another library than the one that is in? */
static void look(void)
{
    g_autofree char *p = g_build_filename(m.dir, "manifest", NULL);
    g_autofree char *text = NULL;
    struct stat st;
    struct timespec t;

    if (stat(p, &st)) {
        return;
    }
#ifdef __APPLE__
    t = st.st_mtimespec;
#else
    t = st.st_mtim;
#endif
    t.tv_nsec += st.st_ino;         /* iOS 5's disk has whole seconds only */
    if (t.tv_sec == m.seen.tv_sec && t.tv_nsec == m.seen.tv_nsec) {
        return;
    }
    if (!g_file_get_contents(p, &text, NULL, NULL)) {
        return;
    }
    m.waits = m.seen.tv_sec && (m.waits || !m.new_id);
    m.seen = t;
    m.tries = 0;
    new_clear();
    if (!new_parse(text)) {
        fprintf(stderr, "[nano7-media] manifest: not understood\n");
        new_clear();
    } else if (!m.new_id) {
        new_clear();
    } else {
        fprintf(stderr, "[nano7-media] another library: %u files\n",
                m.nfiles->len);
    }
}

/* The nano's number; Apple's begin with 000A27.  The OS has it for itself.
 * What it read it from, {"FwId", 0, low, high, 0}, stays in memory that it has
 * given back: only until a picture or something else gets that. */
static bool number(uint8_t *guid)
{
    uint8_t ram[4096 + 12];

    cpu_physical_memory_read(OS_NUMBER, ram, 12);
    if (ldl_le_p(ram) == 8 && ldl_be_p(ram + 4) >> 8 == 0x000a27) {
        memcpy(guid, ram + 4, 8);
        return true;
    }
    for (uint32_t at = SYSCFG_IN; at < 0x0c000000; at += 4096) {
        memset(ram + 4096, 0, 12);
        cpu_physical_memory_read(at, ram, MIN(sizeof(ram), 0x0c000000 - at));
        for (int i = 0; i < 4096; i += 4) {
            if (ldl_le_p(ram + i) == 0x46774964 &&
                ldl_le_p(ram + i + 12) >> 8 == 0x000a27) {
                stl_be_p(guid, ldl_le_p(ram + i + 12));
                stl_be_p(guid + 4, ldl_le_p(ram + i + 8));
                return true;
            }
        }
    }
    return false;
}

/* Locations.itdb.cbk: the signature, the SHA-1 of the SHA-1s, those of each
 * 1024 bytes.  The nano checks it with its own number, which its SysCfg
 * has; it goes nowhere else. */
static uint8_t *signature(const char *host, gsize *len)
{
    static const uint8_t rnd[23] = "ABCDEFGHIJKLMNOPQRSTUVW";
    g_autofree char *d = NULL;
    uint8_t guid[8], *r, block[1024];
    gsize n, dl = 20;
    uint32_t nb;

    if (!number(guid) || !g_file_get_contents(host, &d, &n, NULL)) {
        return NULL;
    }
    nb = (n + 1023) / 1024;
    *len = 57 + 20 + 20 * (gsize)nb;
    r = g_malloc0(*len);
    for (uint32_t k = 0; k <= nb; k++) {
        GChecksum *c = g_checksum_new(G_CHECKSUM_SHA1);

        if (k < nb) {
            memset(block, 0, sizeof(block));
            memcpy(block, d + k * 1024, MIN(1024, n - k * 1024));
            g_checksum_update(c, block, 1024);
            g_checksum_get_digest(c, r + 77 + 20 * k, &dl);
        } else {
            g_checksum_update(c, r + 77, 20 * nb);
            g_checksum_get_digest(c, r + 57, &dl);
        }
        g_checksum_free(c);
        dl = 20;
    }
    calcHashAB(r, r + 57, guid, rnd);
    return r;
}

static int disk_mode(void);

/* What is not in memory is as it is in the image. */
static bool live_rd(void *opaque, uint64_t lba, uint8_t *blk)
{
    const uint8_t *b = g_hash_table_lookup(m.ov, GUINT_TO_POINTER((uint32_t)
                                                                  lba));
    const MExt *e;

    if (!b) {
        e = ext_of(lba);
        if (e) {
            return file_read(g_ptr_array_index(m.files, e->file),
                             (lba - e->lba) * BLK, blk, BLK) ||
                   (memset(blk, 0, BLK), true);
        }
        b = m.live ? g_hash_table_lookup(m.live, GUINT_TO_POINTER(
                                         (uint32_t)lba)) : dc_find(lba);
    }
    if (b) {
        memcpy(blk, b, BLK);
    }
    return b || ((disk_mode() & 1) && nano7_fmc_lba_read(lba, 1, 0, blk));
}

/* as live_rd, for what may be looked at again later */
static bool keep_rd(void *opaque, uint64_t lba, uint8_t *blk)
{
    if (!live_rd(opaque, lba, blk)) {
        return false;
    }
    if (!ours(lba)) {
        put_block(lba, blk);
    }
    return true;
}

/* ------------------------------------------- what the OS has recorded --- */
/*
 * With iOS's microphone (nano7_i2s.c) the OS records voice memos, and with its
 * accelerometer workouts.  Each goes to DIR/rec/<name> when it is whole, and
 * from there to iOS (ios/memos.m), which notes it in DIR/memos.own.  As long as
 * the OS records, a voice memo has no size yet, or one its parts do not reach.
 * A pause does not end that: the recorder cannot be left without a Stop, and
 * goes on listening.  One that is not whole a while after that never will be:
 * the OS was restarted.
 */
#define RUNS        "/Workouts/"    /* <folder>/<name>, for pixosync */
#define REC_STEP    16              /* blocks at a time */
#define REC_OPEN    60              /* s: for one that is not whole */
#define REC_LATER   30000           /* ms: there was no room */

static struct {                     /* the one that is being copied */
    GArray *at;                     /* its blocks */
    guint i;
    uint32_t size, clus;
    char *name, *path;
    FILE *f;
    bool left, memo;                /* there are some that are not there yet,
                                     * one is a voice memo */
    int open;                       /* s: one is not whole, and may be so for
                                     * that long; -1: all are */
    int64_t last;                   /* ms: a step */
} rec = { .open = -1 };

/* the voice memos and the workouts.  NULL: there is no such folder, or it
 * cannot be read now */
static GPtrArray *recs_files(nano7_diskfs_read_fn rd)
{
    GPtrArray *all = NULL;

    for (int i = 1; i < ARRAY_SIZE(m.at); i++) {
        GPtrArray *a = m.at[i].spc ? nano7_diskfs_files(rd, NULL, &m.at[i]) :
                                     NULL;

        if (!a && m.at[i].spc) {
            g_clear_pointer(&all, g_ptr_array_unref);
            break;
        }
        if (a && all) {
            for (guint k = 0; k < a->len; k++) {
                g_ptr_array_add(all, g_ptr_array_index(a, k));
            }
            g_ptr_array_set_free_func(a, NULL);
            g_ptr_array_unref(a);
        } else if (a) {
            all = a;
        }
    }
    return all;
}

static bool same_key(const char *a, const char *b)
{
    int key = nano7_rec_key(a);

    return key && !strncmp(a, b, key);
}

/* It is of the library.  Not when it was written over: a new one may be where
 * one was deleted. */
static bool rec_ios(const Nano7DiskText *t)
{
    uint32_t lba = m.at[1].data + (t->clus - 2) * m.at[1].spc;

    return t->clus && !g_hash_table_contains(m.ov, GUINT_TO_POINTER(lba)) &&
           ext_of(lba);
}

static bool is_run(const Nano7DiskText *t)
{
    return t->name[4] == '-';
}

#define SUM_INIT    2166136261u

static uint32_t sum_add(uint32_t h, const void *data, gsize n)  /* FNV-1a */
{
    const uint8_t *b = data;

    while (n--) {
        h = (h ^ *b++) * 16777619;
    }
    return h;
}

/* A workout's size and content, as ios/memos.m notes them: one that has ended
 * twice, the second time from an older state, can be as large as before. */
static char *run_sum(const Nano7DiskText *t)
{
    g_autoptr(GArray) at = t->clus && t->size ?
                           nano7_diskfs_blocks(live_rd, NULL, &m.at[1], t) :
                           NULL;
    uint32_t h = SUM_INIT;
    uint8_t b[BLK];

    for (guint i = 0; at && i < at->len; i++) {
        if (!live_rd(NULL, g_array_index(at, uint32_t, i), b)) {
            return NULL;
        }
        h = sum_add(h, b, MIN(BLK, t->size - i * BLK));
    }
    return at ? g_strdup_printf("%u.%08x", t->size, h) : NULL;
}

static char *file_sum(const char *host)
{
    g_autofree char *d = NULL;
    gsize n;

    return g_file_get_contents(host, &d, &n, NULL) ?
           g_strdup_printf("%lu.%08x", (unsigned long)n,
                           sum_add(SUM_INIT, d, n)) : NULL;
}

/* what is noted there of the voice memo or workout: the parts of its line */
static char **rec_line(const Nano7DiskText *t, const char *gen,
                       const char *name)
{
    g_autofree char *path = g_build_filename(m.dir, gen, name, NULL);
    g_autofree char *key = g_strdup_printf("\nmemo %.*s",
                                           nano7_rec_key(t->name), t->name);
    g_autofree char *text = NULL;
    const char *l = g_file_get_contents(path, &text, NULL, NULL) ?
                    strstr(text, key) : NULL;
    g_autofree char *line = l ? g_strndup(l + 1, strcspn(l + 1, "\n")) : NULL;

    return line ? g_strsplit(line, "\t", 0) : NULL;
}

/* That line is of t as it is now.  By the size, too: with the clock set back
 * there can be two of one name.  has: not one that iOS could not take, which
 * has no time */
static bool line_fits(char **f, const Nano7DiskText *t, bool has)
{
    guint n = f ? g_strv_length(f) : 0;

    if (n < 3 || (has && g_str_has_suffix(f[1], " 0"))) {
        return false;
    }
    if (is_run(t)) {                    /* iOS may have it in another form */
        g_autofree char *is = run_sum(t);
        g_autofree char *was = n > 4 ? g_strdup(f[4]) : file_sum(f[2]);

        if (was) {
            return is && !strcmp(is, was);
        }
    }
    return g_ascii_strtoull(f[1], NULL, 10) == t->size;
}

static bool rec_noted(const Nano7DiskText *t, const char *gen, const char *name,
                      bool has)
{
    g_auto(GStrv) f = rec_line(t, gen, name);

    return line_fits(f, t, has);
}

/* in the library, brought to iOS, or on its way there */
static bool rec_there(const Nano7DiskText *t)
{
    g_autofree char *dir = g_build_filename(m.dir, "rec", NULL);
    g_autofree char *gen = g_strdup_printf("gen-%s", m.id ? m.id : "");
    GDir *d = g_dir_open(dir, 0, NULL);
    const char *f;
    bool yes = false;

    while (d && !yes && (f = g_dir_read_name(d))) {
        g_autofree char *p = g_build_filename(dir, f, NULL);
        struct stat st;

        yes = same_key(t->name, f) && !stat(p, &st) && st.st_size == t->size;
        if (yes && is_run(t)) {
            g_autofree char *is = run_sum(t), *was = file_sum(p);

            yes = is && !g_strcmp0(is, was);
        }
    }
    if (d) {
        g_dir_close(d);
    }
    return yes || rec_noted(t, ".", "memos.own", false) ||
           rec_noted(t, gen, "memos", false);
}

/* a workout ends with this */
static bool run_whole(GArray *at, uint32_t size)
{
    static const char end[] = "</sportsData>";
    uint32_t k = (size - 1) / BLK, n = MIN(size, 32);
    uint8_t b[2 * BLK];

    return (!k || live_rd(NULL, g_array_index(at, uint32_t, k - 1), b)) &&
           live_rd(NULL, g_array_index(at, uint32_t, k), b + BLK) &&
           memmem(b + BLK + size - k * BLK - n, n, end, strlen(end));
}

/* a voice memo is made of parts which end where it does */
static bool rec_whole(GArray *at, uint32_t size)
{
    bool moov = false;
    uint64_t off = 0;

    while (off + 8 <= size) {
        uint8_t b[2 * BLK], *h = b + off % BLK;
        uint32_t k = off / BLK;

        if (!live_rd(NULL, g_array_index(at, uint32_t, k), b) ||
            (k + 1 < at->len &&
             !live_rd(NULL, g_array_index(at, uint32_t, k + 1), b + BLK)) ||
            ldl_be_p(h) < 8) {
            return false;
        }
        moov |= !memcmp(h + 4, "moov", 4);
        off += ldl_be_p(h);
    }
    return moov && off == size;
}

static void rec_end(void)
{
    if (rec.f) {
        fclose(rec.f);
        unlink(rec.path);
    }
    g_clear_pointer(&rec.at, g_array_unref);
    g_clear_pointer(&rec.name, g_free);
    g_clear_pointer(&rec.path, g_free);
    rec.f = NULL;
}

/* files: recs_files().  False: one of them needs another try */
static bool recs_look(GPtrArray *files)
{
    bool ok = true;

    rec.left = rec.memo = false;
    rec.open = -1;
    for (guint i = 0; files && i < files->len; i++) {
        Nano7DiskText *t = g_ptr_array_index(files, i);
        g_autoptr(GArray) at = NULL;
        g_autofree char *dir = NULL;

        if (!nano7_rec_key(t->name) || strchr(t->name, '/') || rec_ios(t) ||
            rec_there(t)) {
            continue;                   /* iOS has it */
        }
        at = t->clus && t->size ?
             nano7_diskfs_blocks(live_rd, NULL, &m.at[1], t) : NULL;
        if (!at || !(is_run(t) ? run_whole : rec_whole)(at, t->size)) {
            rec.open = REC_OPEN;
            continue;
        }
        rec.left = true;
        rec.memo |= !is_run(t);
        if (rec.f) {
            continue;
        }
        dir = g_build_filename(m.dir, "rec", NULL);
        mkdir(dir, 0755);
        rec.path = g_build_filename(dir, ".part", NULL);
        rec.f = fopen(rec.path, "wb");
        rec.name = g_strdup(t->name);
        rec.at = g_steal_pointer(&at);
        rec.i = 0;
        rec.size = t->size;
        rec.clus = t->clus;
        if (!rec.f) {
            rec_end();
            ok = false;
        }
    }
    return ok;
}

/* the next blocks of it; at the end it must still be the same file.  False:
 * that did not work */
static bool rec_step(guint n)
{
    g_autofree char *to = NULL;
    GPtrArray *a;
    bool ok = true, same = false;
    uint8_t b[BLK];

    for (; ok && n-- && rec.i < rec.at->len; rec.i++) {
        ok = live_rd(NULL, g_array_index(rec.at, uint32_t, rec.i), b) &&
             fwrite(b, MIN(BLK, rec.size - rec.i * BLK), 1, rec.f) == 1;
    }
    if (ok && rec.i < rec.at->len) {
        return true;
    }
    ok = !fflush(rec.f) && ok;
    a = ok ? recs_files(live_rd) : NULL;
    for (guint i = 0; a && i < a->len; i++) {
        Nano7DiskText *t = g_ptr_array_index(a, i);

        same |= t->clus == rec.clus && t->size == rec.size &&
                same_key(rec.name, t->name);
    }
    g_clear_pointer(&a, g_ptr_array_unref);
    to = g_build_filename(m.dir, "rec", rec.name, NULL);
    if (ok && same && !rename(rec.path, to)) {
        fprintf(stderr, "[nano7-media] a %s of %u KB is in iOS's hands\n",
                rec.name[4] == '-' ? "workout" : "recording", rec.size / 1024);
        fclose(rec.f);
        rec.f = NULL;
    }
    rec_end();
    /* are there more?  No room: try it again later */
    m.lists = g_get_monotonic_time() / 1000 + (ok ? 0 : REC_LATER);
    return ok;
}

/* Before the first library, and after a state from before there was one, it is
 * not known where the folders of the voice memos and the workouts are: this
 * finds out.  False: *need has blocks to get first. */
static bool places(GArray **need)
{
    for (int i = NANO7_AT_MEMOS; i < NANO7_ATS; i++) {
        Nano7DiskDir at = m.at[i];
        g_autoptr(GPtrArray) none = g_ptr_array_new();
        g_autoptr(GHashTable) out = NULL;
        g_autoptr(GArray) freed = NULL, blocks = NULL;
        g_autofree char *err = NULL;
        GPtrArray *a = nano7_diskfs_files(keep_rd, NULL, &at);

        if (a) {
            g_ptr_array_unref(a);
            continue;
        }
        at.make = false;
        nano7_diskfs_library(live_rd, NULL, DATA_LBA, NULL, none, &at, 1, &out,
                             &freed, &blocks, &err);
        if (blocks->len) {
            if (need) {
                *need = g_steal_pointer(&blocks);
            }
            return false;
        }
        at.make = true;
        m.at[i] = at;
    }
    return true;
}

/* with a save, or without: all of them, whatever time it takes */
static void recs_save(void)
{
    if (!m.at[NANO7_AT_MEMOS].spc) {
        places(NULL);
    }
    for (int i = 0; i < 100; i++) {
        if (!rec.f) {
            GPtrArray *a = recs_files(live_rd);

            recs_look(a);
            g_clear_pointer(&a, g_ptr_array_unref);
        }
        if (!rec.f || !rec_step(rec.at->len)) {
            break;
        }
    }
}

/* the library may not be changed now */
static bool recs_busy(void)
{
    return rec.f || rec.left || nano7_i2s_recording() || rec.open > 0;
}

/* When it is about to be: the OS has just ended a walk for that, and begins
 * another one afterwards.  Workouts stay where they are, and go to iOS then. */
static bool memos_busy(void)
{
    return (rec.f && rec.name[4] != '-') || rec.memo ||
           nano7_i2s_recording() || rec.open > 0;
}

/* What the OS writes stays in m.ov, so all there is about its own playlists,
 * the voice memos and the workouts can be found there. */
static void lists_look(bool fresh)
{
    nano7_diskfs_read_fn rd = fresh ? keep_rd : live_rd;
    GPtrArray *a = nano7_diskfs_files(rd, NULL, &m.at[0]);
    bool again = false, ok;

    if (a) {
        again = nano7_lists_look(m.dir, m.id, a, fresh);
        g_ptr_array_unref(a);
    }
    if (!fresh && !m.at[NANO7_AT_MEMOS].spc) {
        places(NULL);
    }
    a = recs_files(rd);
    ok = recs_look(a);
    if (a || (fresh && !m.at[1].spc)) {
        again |= nano7_memos_look(m.dir, m.id, a, fresh);
        g_clear_pointer(&a, g_ptr_array_unref);
    }
    m.lists = again || !ok ? g_get_monotonic_time() / 1000 +
                             (again ? NANO7_LISTS_AGAIN : REC_LATER) : 0;
}

/* what goes before the new library comes; to be freed, the strings not */
static char **drops(void)
{
    GPtrArray *a = g_ptr_array_new();

    for (int i = 0; m.drop[i]; i++) {
        g_ptr_array_add(a, m.drop[i]);
    }
    for (guint i = 0; i < m.nlists->len; i++) {
        char *p;
        int64_t t = g_ascii_strtoll(g_ptr_array_index(m.nlists, i), &p, 10);
        const char *f = *p == ' ' ? nano7_lists_old(p + 1, t) : NULL;

        if (f) {
            g_ptr_array_add(a, (char *)f);
        }
    }
    g_ptr_array_add(a, NULL);
    return (char **)g_ptr_array_free(a, false);
}

static void mfile_free(gpointer p)
{
    MFile *f = p;

    if (f->fd >= 0) {
        close(f->fd);
    }
    nano7_photos_close(f->photos);
    g_free(f->path);
    g_free(f);
}

static gint ext_cmp(gconstpointer a, gconstpointer b)
{
    uint32_t x = ((const MExt *)a)->lba, y = ((const MExt *)b)->lba;

    return x < y ? -1 : x > y;
}

/* is it what iOS's file has, and in one piece? */
static bool rec_same(GArray *at, MFile *h)
{
    uint8_t f[BLK];

    for (guint i = 0; i < at->len; i++) {
        uint32_t lba = g_array_index(at, uint32_t, i);
        const uint8_t *b = g_hash_table_lookup(m.ov, GUINT_TO_POINTER(lba));

        if (!b || ext_of(lba) || lba != g_array_index(at, uint32_t, 0) + i ||
            !file_read(h, (uint64_t)i * BLK, f, BLK) ||
            memcmp(b, f, MIN(BLK, h->size - (uint64_t)i * BLK))) {
            return false;
        }
    }
    return at->len;
}

/* with a save, too: those that iOS has are read there from now on.  An hour has
 * 34 MB, and they would be in every state. */
static void recs_give(void)
{
    g_autofree char *own = g_build_filename(m.dir, "memos.own", NULL);
    g_autofree char *text = NULL;
    GPtrArray *a = m.at[1].spc && g_file_get_contents(own, &text, NULL, NULL) ?
                   nano7_diskfs_files(live_rd, NULL, &m.at[1]) : NULL;

    for (guint i = 0; a && i < a->len; i++) {
        Nano7DiskText *t = g_ptr_array_index(a, i);
        g_autofree char *key = g_strdup_printf("\nmemo %.*s",
                                               nano7_rec_key(t->name), t->name);
        const char *line = strstr(text, key);
        g_auto(GStrv) l = line ? g_strsplit(line + 1, "\n", 2) : NULL;
        g_auto(GStrv) f = l ? g_strsplit(l[0], "\t", 0) : NULL;
        g_autoptr(GArray) at = NULL;
        MFile *h;

        if (!f || g_strv_length(f) < 3 || !nano7_rec_key(t->name)) {
            continue;
        }
        h = g_new0(MFile, 1);
        h->fd = -1;
        h->path = g_strdup(f[2]);
        if (sscanf(f[1], "%" SCNu64 " %" SCNd64, &h->size, &h->mtime) == 2 &&
            t->clus && t->size == h->size) {
            at = nano7_diskfs_blocks(live_rd, NULL, &m.at[1], t);
        }
        if (at && rec_same(at, h)) {
            MExt e = { g_array_index(at, uint32_t, 0), at->len, m.files->len };

            g_ptr_array_add(m.files, h);
            g_array_append_val(m.ext, e);
            g_array_sort(m.ext, ext_cmp);
            for (uint32_t k = 0; k < e.n; k++) {
                g_hash_table_remove(m.ov, GUINT_TO_POINTER(e.lba + k));
            }
        } else {
            mfile_free(h);
        }
    }
    g_clear_pointer(&a, g_ptr_array_unref);
}

/* DIR/inuse: the libraries whose files are needed, by the state that was
 * saved or loaded last and by the OS now */
static void say_in_use(bool saved)
{
    g_autofree char *p = g_build_filename(m.dir, "inuse", NULL);
    g_autofree char *t = NULL;

    if (saved) {
        g_free(m.saved_id);
        m.saved_id = g_strdup(m.id);
    }
    t = g_strdup_printf("%s\n%s\n", m.saved_id ? m.saved_id : "",
                        m.id ? m.id : "");
    g_file_set_contents(p, t, -1, NULL);
}

/* the pictures do not have to be there */
static bool without_photos(void)
{
    guint n = m.nhost->len;

    for (guint i = n; i-- > 0;) {
        Nano7DiskFile *f = g_ptr_array_index(m.nfiles, i);

        if (g_str_has_prefix(f->path, "/Photos/")) {
            g_ptr_array_remove_index(m.nfiles, i);
            g_ptr_array_remove_index(m.nhost, i);
        }
    }
    return m.nhost->len < n;
}

/* iOS has the workout of that line as it was given then.  One that it has sent
 * to Nike is in another folder. */
static bool run_given(char **f)
{
    char *l = strstr(f[2], "/latest/");
    g_autofree char *sent = l ? g_strdup_printf("%.*s/synched/%s",
                                                (int)(l - f[2]), f[2], l + 8) :
                                NULL;
    g_autofree char *is = NULL;
    struct stat st;

    if (stat(f[2], &st) && (!sent || stat(sent, &st))) {
        return false;
    }
    is = g_strdup_printf("%lld %ld", (long long)st.st_size, (long)st.st_mtime);
    return !strcmp(is, f[1]);
}

/* What becomes of the nano's workout t.  -1: it goes, as the library has it, or
 * iOS has deleted it.  Else it stays, and that file of the library goes, or
 * none, -2: iOS has not got it yet, or what iOS 5 can read of it (ios/memos.m)
 * and that is as it was, or the library is from before iOS got it. */
static int run_stays(const Nano7DiskText *t, const char *gen)
{
    g_auto(GStrv) f = rec_line(t, ".", "memos.own");
    bool noted = line_fits(f, t, true), late = noted && run_given(f);

    if (!noted && rec_noted(t, gen, "memos", true)) {
        return -1;
    }
    for (guint i = 0; i < m.nfiles->len; i++) {
        Nano7DiskFile *n = g_ptr_array_index(m.nfiles, i);

        if (g_str_has_prefix(n->path, RUNS) &&
            !strcmp(strrchr(n->path, '/') + 1, t->name)) {
            return !noted || (g_strv_length(f) == 5 &&  /* 6: iOS's lasted
                                                         * longer */
                              (late || n->size == g_ascii_strtoull(f[1], NULL,
                                                                   10))) ?
                   i : -1;
        }
    }
    return noted && !late ? -1 : -2;
}

/* The workouts in the library go where the nano has its own ones.  Of those
 * there only what iOS has, or had, makes way, and not for a part of itself. */
static void edit_runs(void)
{
    GPtrArray *files = recs_files(live_rd), *drop = g_ptr_array_new();
    g_autofree char *gen = g_strdup_printf("gen-%s", m.id ? m.id : "");

    for (char **d = m.drop; *d; d++) {
        g_ptr_array_add(drop, *d);
    }
    for (guint i = files ? files->len : 0; i-- > 0;) {
        Nano7DiskText *t = g_ptr_array_index(files, i);
        int k = nano7_rec_key(t->name) && is_run(t) && !rec_ios(t) ?
                run_stays(t, gen) : -1;

        if (k != -1) {
            g_ptr_array_remove_index(files, i);
        }
        if (k >= 0) {
            g_ptr_array_remove_index(m.nfiles, k);
            g_ptr_array_remove_index(m.nhost, k);
        }
    }
    for (guint i = 0; i < m.nfiles->len; i++) {
        Nano7DiskFile *f = g_ptr_array_index(m.nfiles, i);
        g_auto(GStrv) part = g_strsplit(f->path, "/", 4);

        if (g_str_has_prefix(f->path, RUNS) && g_strv_length(part) == 4) {
            g_free(f->path);
            f->path = g_strdup_printf(NANO7_RUNS_DIR "/%s/latest/%s", part[2],
                                      part[3]);
            g_ptr_array_add(drop, g_strdup(f->path));
        }
    }
    for (guint i = 0; files && i < files->len; i++) {
        Nano7DiskText *t = g_ptr_array_index(files, i);

        for (int k = NANO7_AT_RUNS; k < NANO7_ATS && nano7_rec_key(t->name) &&
             is_run(t); k++) {
            g_ptr_array_add(drop, g_build_filename(m.at[k].path, t->name,
                                                   NULL));
        }
    }
    g_clear_pointer(&files, g_ptr_array_unref);
    g_ptr_array_add(drop, NULL);
    g_free(m.drop);
    m.drop = (char **)g_ptr_array_free(drop, false);
}

/* The edit takes the folder /Recordings away.  False: *need has blocks to get
 * first. */
static bool edit_recs(GArray **need)
{
    GPtrArray *a;
    int open = rec.open;

    if (!places(need)) {
        return false;
    }
    a = recs_files(keep_rd);
    if (!recs_look(a)) {
        m.lists = g_get_monotonic_time() / 1000 + REC_LATER;
    }
    if (open >= 0 && rec.open >= 0) {   /* it is not any younger for that */
        rec.open = open;
    }
    g_clear_pointer(&a, g_ptr_array_unref);
    return true;
}

/* blocks in memory that belong to no file any more */
static void ov_tidy(void)
{
    const Nano7DiskDir *d = &m.at[m.at[0].spc ? 0 : 1];
    uint32_t known = 0;
    uint8_t fat[BLK];
    GHashTableIter it;
    gpointer k;

    g_hash_table_iter_init(&it, m.ov);
    while (d->spc && g_hash_table_iter_next(&it, &k, NULL)) {
        uint32_t lba = GPOINTER_TO_UINT(k), c, at;

        if (lba < d->data) {
            continue;
        }
        c = (lba - d->data) / d->spc + 2;
        at = d->fat + c / (BLK / 4);
        if (c < d->nclus && (at == known || live_rd(NULL, at, fat))) {
            known = at;
            if (!(ldl_le_p(fat + c % (BLK / 4) * 4) & 0x0fffffff)) {
                g_hash_table_iter_remove(&it);
            }
        } else {
            known = 0;
        }
    }
}

/* one try at the edit; true: it is over, in or not */
static bool edit_try(void)
{
    g_autofree char *err = NULL;
    g_autofree char **drop = NULL;
    GHashTable *out = NULL;
    GArray *freed = NULL, *need = NULL;
    GHashTableIter it;
    gpointer k, v;
    Nano7DiskFile *sf = NULL;
    Nano7DiskDir at[ARRAY_SIZE(m.at)];
    gsize sl = 0;
    bool ok;

    m.rounds++;
    if (m.sign_path && !m.sig &&
        !(m.sig = signature(m.sign_host, &m.sig_len))) {
        fprintf(stderr, "[nano7-media] the library did not go in: no "
                "signature\n");
        new_clear();
        m.posted = 0;
        return true;
    }
    if (!m.recs) {
        if (!edit_recs(&need)) {
            if (m.rounds < 200) {
                g_array_unref(m.need);
                m.need = need;
                m.need_at = 0;
                return false;
            }
            g_array_unref(need);
        }
        m.recs = true;
        if (memos_busy()) {
            fprintf(stderr, "[nano7-media] a recording is not in iOS yet: the "
                    "library waits\n");
            /* the screen is black each time */
            m.wait = MIN(MAX(m.wait * 2, WAIT_FIRST), WAIT_LAST);
            m.later = g_get_monotonic_time() / 1000 + m.wait;
            new_clear();
            memset(&m.seen, 0, sizeof(m.seen));
            m.posted = 0;
            return true;
        }
        nano7_memos_keep(m.dir, m.nfiles, m.nhost);
        edit_runs();
    }
    drop = drops();
    if (m.sign_path) {
        sl = m.sig_len;
        sf = g_new0(Nano7DiskFile, 1);
        sf->path = g_strdup(m.sign_path);
        sf->size = sl;
        sf->mtime = time(NULL);
        g_ptr_array_add(m.nfiles, sf);
    }
    memcpy(at, m.at, sizeof(at));
    ok = nano7_diskfs_library(live_rd, NULL, DATA_LBA, drop, m.nfiles, at,
                              ARRAY_SIZE(at), &out, &freed, &need, &err);
    if (!ok && need->len && m.rounds < 200) {
        if (sf) {
            g_ptr_array_set_size(m.nfiles, m.nfiles->len - 1);
        }
        g_array_unref(m.need);
        m.need = need;
        m.need_at = 0;
        g_array_unref(freed);
        return false;
    }
    if (!ok && err && !need->len) {
        if (sf) {
            g_ptr_array_set_size(m.nfiles, m.nfiles->len - 1);
            sf = NULL;
        }
        if (without_photos()) {
            fprintf(stderr, "[nano7-media] %s: without the photos, then\n",
                    err);
            g_array_set_size(m.need, 0);
            m.need_at = 0;
            g_array_unref(freed);
            g_array_unref(need);
            return false;
        }
    }
    if (!ok) {
        fprintf(stderr, "[nano7-media] the library did not go in: %s\n",
                err ? err : "the disk cannot be read");
    } else {
        memcpy(m.at, at, sizeof(at));       /* it is another disk from here */
        m.wait = 0;
        g_array_set_size(m.ext, 0);
        dc_clear();
        for (guint i = 0; i < freed->len; i += 2) {
            uint32_t *p = &g_array_index(freed, uint32_t, i);

            for (uint32_t j = 0; j < p[1]; j++) {
                g_hash_table_remove(m.ov, GUINT_TO_POINTER(p[0] + j));
            }
        }
        g_ptr_array_set_size(m.files, 0);
        for (guint i = 0; i < m.nfiles->len; i++) {
            Nano7DiskFile *f = g_ptr_array_index(m.nfiles, i);
            uint32_t n = DIV_ROUND_UP(f->size, 8 * BLK) * 8;

            if (f == sf) {
                uint8_t b[BLK];

                for (uint32_t j = 0; j < n; j++) {
                    memset(b, 0, BLK);
                    if ((gsize)j * BLK < sl) {
                        memcpy(b, m.sig + j * BLK, MIN(BLK, sl - j * BLK));
                    }
                    put_block(f->lba + j, b);
                }
            } else {
                MFile *h = g_new0(MFile, 1);

                h->path = g_strdup(g_ptr_array_index(m.nhost, i));
                h->size = f->size;
                h->mtime = f->mtime;
                h->fd = -1;
                g_ptr_array_add(m.files, h);
                if (n) {
                    MExt e = { f->lba, n, m.files->len - 1 };

                    g_array_append_val(m.ext, e);
                }
            }
        }
        g_array_sort(m.ext, ext_cmp);
        g_hash_table_iter_init(&it, m.ov);  /* files that are gone were there */
        while (g_hash_table_iter_next(&it, &k, NULL)) {
            if (ext_of(GPOINTER_TO_UINT(k))) {
                g_hash_table_iter_remove(&it);
            }
        }
        g_hash_table_iter_init(&it, out);
        while (g_hash_table_iter_next(&it, &k, &v)) {
            put_block(GPOINTER_TO_UINT(k), v);
        }
        ov_tidy();
        g_free(m.id);
        m.id = g_strdup(m.new_id);
        nano7_marks_clear();
        lists_look(true);
        say_in_use(false);
        warm();
        fprintf(stderr, "[nano7-media] library in: %u files, %u blocks in "
                "memory, %u tries, %.0f ms\n", m.files->len,
                g_hash_table_size(m.ov), m.rounds,
                (g_get_monotonic_time() - m.t0) / 1e3);
    }
    if (out) {
        g_hash_table_unref(out);
    }
    g_array_unref(freed);
    g_array_unref(need);
    new_clear();
    m.posted = 0;               /* one that comes now is for the next time */
    return true;
}

/* ------------------------------------------- calls of the read function */
/* not saved: after a load these blocks are read again */
static struct {
    uint64_t had;                   /* blocks it had from dc at the start */
    bool plain;                     /* nothing is ours: only to keep it */
} chain_x[ARRAY_SIZE(m.chain)];

static bool chain_skip(const Chain *c, uint32_t lba)
{
    uint64_t had = chain_x[c - m.chain].had;

    return ours(lba) || (lba - c->lba < 64 && (had >> (lba - c->lba) & 1));
}

static Chain *chain_of(uint32_t sp)
{
    for (int i = 0; i < ARRAY_SIZE(m.chain); i++) {
        if (m.chain[i].sp == sp) {
            return &m.chain[i];
        }
    }
    return NULL;
}

/* the next piece the OS's own function is to read; false: none is left */
static bool chain_next(Chain *c)
{
    if (c->edit) {
        while (m.new_id) {
            uint32_t a, k = 1, max = MIN(c->n, 64);

            if (c->single && c->at + 1 < c->upto) {
                c->at++;
                c->cnt = 1;
                return true;
            }
            c->single = 0;
            if (m.need_at < m.need->len) {
                a = g_array_index(m.need, uint32_t, m.need_at++);
                while (k < max && m.need_at < m.need->len &&
                       g_array_index(m.need, uint32_t, m.need_at) == a + k) {
                    k++;
                    m.need_at++;
                }
                c->at = a;
                c->cnt = k;
                return true;
            }
            if (edit_try()) {
                break;
            }
        }
        c->edit = 0;
        c->at = c->lba;
        c->cnt = 0;
    }
    if (c->single && c->at + 1 < c->upto) {
        c->at++;
        c->cnt = 1;
        return true;
    }
    c->single = 0;
    for (c->at += c->cnt; c->at < c->lba + c->n && chain_skip(c, c->at);
         c->at++) {
    }
    for (c->cnt = 0; c->at + c->cnt < c->lba + c->n &&
         !chain_skip(c, c->at + c->cnt); c->cnt++) {
    }
    return c->cnt;
}

static void chain_regs(Chain *c, uint32_t *r)
{
    r[0] = 0;
    r[1] = c->at;
    r[2] = c->cnt;
    r[3] = c->edit ? c->buf : c->buf + (c->at - c->lba) * BLK;
}

/* A photo that has to be made first takes up to 0.3 s on the touch 4.  The
 * thread that wants it sleeps meanwhile and then calls the read function
 * again, so that the others can go on: "pop {r4-r6, lr}; b.w 0x0842b1dc",
 * which is sleep(ms in r0, r1). */
#define OS_SLEEP    0x08145f46

/* 0: all there, else ms */
static unsigned photos_wait(uint32_t lba, uint32_t n)
{
    unsigned ms = 0;
    const MExt *e;

    for (uint32_t k = 1; n && !ms; lba += k, n -= k, k = 1) {
        MFile *f;

        if (g_hash_table_contains(m.ov, GUINT_TO_POINTER(lba)) ||
            !(e = ext_of(lba))) {
            continue;
        }
        f = g_ptr_array_index(m.files, e->file);
        k = MIN(n, e->lba + e->n - lba);
        if (g_str_has_prefix(f->path, PHOTOS)) {
            if (!f->photos) {
                f->photos = nano7_photos_open(f->path + strlen(PHOTOS));
            }
            ms = nano7_photos_wait(f->photos, (uint64_t)(lba - e->lba) * BLK,
                                   (size_t)k * BLK);
        }
    }
    return ms;
}

static bool read_later(uint32_t *r, unsigned ms)
{
    uint32_t sp = r[13] - 16;
    Chain *c = chain_of(0);

    if (!c || g32(OS_SLEEP) != 0x4070e8bd || g32(OS_SLEEP + 4) != 0xb947f2e5) {
        return false;
    }
    *c = (Chain) { .sp = r[13], .lr = r[14], .lba = r[1], .n = r[2],
                   .buf = r[3], .enter = 2 };
    chain_x[c - m.chain].had = chain_x[c - m.chain].plain = 0;
    p32(sp, r[4]);
    p32(sp + 4, r[5]);
    p32(sp + 8, r[6]);
    p32(sp + 12, nano7_media_place[NANO7_MEDIA_READ] | 1);
    r[0] = ms;
    r[1] = 0;
    r[13] = sp;
    r[14] = OS_SLEEP | 1;
    return true;
}

/*
 * Blocks that are not ours.  NANO7_DISK=0: the OS reads them itself; =check:
 * it does, and what it got is compared.
 */
static struct {
    uint32_t sp, lba, n, buf, at;
} dchk[8];
static uint32_t dchk_at;            /* writes so far */
static unsigned dchk_n, dchk_known, dchk_bad;
static GHashTable *dchk_last;       /* what each block of the data partition
                                     * held when it was read or written last */
typedef struct DchkLast {
    uint32_t at;
    uint8_t b[BLK];
} DchkLast;

static void dchk_note(uint32_t lba, const uint8_t *b, uint32_t at)
{
    DchkLast *o = g_new(DchkLast, 1);

    if (!dchk_last) {
        dchk_last = g_hash_table_new_full(NULL, NULL, NULL, g_free);
    }
    o->at = at;
    memcpy(o->b, b, BLK);
    g_hash_table_replace(dchk_last, GUINT_TO_POINTER(lba), o);
}

static int disk_mode(void)
{
    static int mode = -1;

    if (mode < 0) {
        const char *e = getenv("NANO7_DISK");

        mode = !e ? 1 : *e == 'c' ? 2 : *e == 'l' ? 3 : atoi(e) != 0;
    }
    return mode;
}

static bool disk_read(uint32_t *r)
{
    int mode = disk_mode();

    if ((mode & 1) && nano7_fmc_lba_read(r[1], r[2], r[3], NULL)) {
        r[0] = 0;
        return true;
    }
    if (mode == 2) {
        unsigned i;

        for (i = 0; i < ARRAY_SIZE(dchk) - 1 && dchk[i].sp &&
             dchk[i].sp != r[13]; i++) {
        }
        dchk[i].sp = r[13];
        dchk[i].lba = r[1];
        dchk[i].n = r[2];
        dchk[i].buf = r[3];
        dchk[i].at = dchk_at;
    }
    return false;
}

static void disk_check(uint32_t sp, uint32_t res)
{
    for (unsigned i = 0; i < ARRAY_SIZE(dchk); i++) {
        if (sp && dchk[i].sp == sp) {
            size_t len = dchk[i].n * BLK;
            g_autofree uint8_t *a = g_malloc(len), *b = g_malloc(len);

            dchk[i].sp = 0;
            if (res) {
                return;
            }
            cpu_physical_memory_read(dchk[i].buf & 0x7fffffff, b, len);
            for (unsigned k = 0; k < dchk[i].n && dchk[i].lba >= DATA_LBA;
                 k++) {
                const DchkLast *o = !dchk_last ? NULL : g_hash_table_lookup(
                    dchk_last, GUINT_TO_POINTER(dchk[i].lba + k));

                if (o && o->at <= dchk[i].at) {
                    memcpy(a + k * BLK, o->b, BLK);
                    dchk_known++;
                } else {            /* new, or written while it was read */
                    memcpy(a + k * BLK, b + k * BLK, BLK);
                }
                if (!o) {
                    dchk_note(dchk[i].lba + k, b + k * BLK, dchk[i].at);
                }
            }
            if (dchk[i].lba < DATA_LBA &&
                !nano7_fmc_lba_read(dchk[i].lba, dchk[i].n, 0, a)) {
                return;
            }
            dchk_n += dchk[i].n;
            if (memcmp(a, b, len)) {
                dchk_bad++;
                fprintf(stderr, "[nano7-media] disk check: block %u, %u of "
                        "them: not the same\n", dchk[i].lba, dchk[i].n);
            }
            return;
        }
    }
}

static bool hook_read(uint32_t *r)
{
    Chain *c = chain_of(r[13]);
    uint32_t k = 0;
    uint64_t had = 0;
    bool edit;

    if (c && c->enter == 2) {
        r[0] = 0;
        r[1] = c->lba;
        r[2] = c->n;
        r[3] = c->buf;
        r[14] = c->lr;
        c->sp = 0;
        c = NULL;
    }
    if (c && c->enter) {
        c->enter = 0;
        chain_regs(c, r);
        r[14] = c->lr;
        return false;
    }
    if (c) {
        c->sp = 0;                  /* it never came back */
    }
    if (r[0] || !r[2] || r[2] > 4096 || !in_ram(r[3], r[2] * BLK)) {
        return false;
    }
    edit = m.new_id && m.posted && g8(g32(OS_APP) + APP_STATE) == APP_RELOAD;
    if (!edit) {
        for (uint32_t i = 0; i < r[2]; i++) {
            k += ours(r[1] + i);
        }
        if (disk_mode() & 1) {
            had = dc_have(r[1], r[2]);
        }
        if (!k && !had) {
            if (disk_read(r)) {
                return true;
            }
            if (r[1] < DATA_LBA || r[2] > DC_RUN || !(disk_mode() & 1)) {
                return false;
            }
        }
        if (k + ctpop64(had) == r[2]) {
            unsigned ms = k ? photos_wait(r[1], r[2]) : 0;

            if (ms && read_later(r, ms)) {
                return true;
            }
            dc_out(r[1], had, r[3]);
            r[0] = !k || serve(r[1], r[2], r[3]) ? 0 : 0x17;
            return true;
        }
    }
    c = chain_of(0);
    if (!edit && !k) {              /* only to keep it: leave one free */
        unsigned room = 0;

        for (int i = 0; i < ARRAY_SIZE(m.chain); i++) {
            room += !m.chain[i].sp;
        }
        if (room < 2) {
            return false;
        }
    }
    if (!c) {
        fprintf(stderr, "[nano7-media] too many reads at a time\n");
        return false;
    }
    *c = (Chain) { .sp = r[13], .lr = r[14], .lba = r[1], .n = r[2],
                   .buf = r[3], .at = r[1], .edit = edit };
    chain_x[c - m.chain].had = had;
    chain_x[c - m.chain].plain = !edit && !k;
    dc_out(r[1], had, r[3]);
    if (edit) {
        m.t0 = g_get_monotonic_time();
        m.live = g_hash_table_new_full(NULL, NULL, NULL, g_free);
        g_array_set_size(m.need, 0);
        m.need_at = m.rounds = 0;
    }
    if (chain_next(c)) {
        chain_regs(c, r);
        return false;
    }
    r[0] = serve(c->lba, c->n, c->buf) ? 0 : 0x17;
    c->sp = 0;
    return true;
}

static bool hook_read_log(uint32_t *r)
{
    int64_t t0 = g_get_monotonic_time();
    uint32_t lba = r[1], n = r[2], buf = r[3];
    bool own = ours(lba), done = hook_read(r);

    fprintf(stderr, "[nano7-media] read t=%.1f %u +%u to %08x: %s, %u us\n",
            t0 / 1e3, lba, n, buf, !done ? "the OS" : own ? "library" :
            "by number", (unsigned)(g_get_monotonic_time() - t0));
    return done;
}

static bool hook_read_end(uint32_t *r)
{
    Chain *c = chain_of(r[13] + 24);
    uint32_t res = r[0], buf;

    disk_check(r[13] + 24, res);
    if (!r[13] || !c || c->enter) {
        return false;
    }
    buf = c->edit ? c->buf : c->buf + (c->at - c->lba) * BLK;
    if (!res && !c->edit && c->at >= DATA_LBA && c->cnt <= DC_RUN &&
        (disk_mode() & 1)) {
        dc_put(c->at, c->cnt, buf);
    }
    if (res && chain_x[c - m.chain].plain) {
        c->sp = 0;                  /* as the OS has it */
        return false;
    }
    if (res && c->cnt > 1) {        /* find out which one it is */
        c->upto = c->at + c->cnt;
        c->single = 1;
        c->at--;
    } else {
        if (res) {                  /* a block nobody ever wrote */
            uint8_t z[BLK] = { 0 };

            cpu_physical_memory_write(buf & 0x7fffffff, z, BLK);
        }
        for (uint32_t i = 0; c->edit && m.live && i < c->cnt; i++) {
            uint8_t *b = g_malloc(BLK);

            cpu_physical_memory_read((buf + i * BLK) & 0x7fffffff, b, BLK);
            g_hash_table_replace(m.live, GUINT_TO_POINTER(c->at + i), b);
        }
    }
    /* what the instruction here does: pop {r4-r8, pc} */
    for (int i = 0; i < 5; i++) {
        r[4 + i] = g32(r[13] + 4 * i);
    }
    r[13] += 24;
    if (chain_next(c)) {
        chain_regs(c, r);
        c->enter = 1;
        r[14] = nano7_media_place[NANO7_MEDIA_READ] | 1;
        return true;
    }
    r[14] = c->lr;
    r[0] = serve(c->lba, c->n, c->buf) ? 0 : 0x17;
    c->sp = 0;
    return true;
}

/* ------------------------------------------- blocks that stay in memory */
/*
 * A list of Chinese names needs the outline of another character for almost
 * every letter, from all over the 15 MB of a font, and a phone's flash takes
 * 1 to 3 ms for each.  The blocks the OS has read through its small window
 * (hook_window) stay in memory, and in a file, NANO7_KEEP, that the next
 * start reads in one go: after the head a block for each entry.  Only blocks
 * that nobody has written since the OS was installed.
 */
#define KEEP_MAX    1024
#define KEEP_HEAD   (3 * BLK)
#define KEEP_JOB    64              /* blocks that are written in one go */

typedef struct KeepHead {
    char magic[8];                  /* N7KEEP01 */
    uint64_t store[2];              /* nano7_fmc_store_id */
    uint32_t n, runs;
    NandRun run[NANO7_NAND_RUNS];
    struct {
        uint32_t lba, sum;          /* lba 0: not there */
    } b[KEEP_MAX];
} KeepHead;
QEMU_BUILD_BUG_ON(sizeof(KeepHead) > KEEP_HEAD);

typedef struct KeepJob {
    KeepHead h;
    unsigned n;
    uint16_t at[KEEP_JOB];
    uint8_t b[KEEP_JOB][BLK];
} KeepJob;

static struct {
    enum { KEEP_NONE, KEEP_READS, KEEP_READ, KEEP_IN } state;
    const char *path;
    KeepHead h;
    uint16_t at[NANO7_NAND_FIXED];  /* the block's entry + 1 */
    const uint8_t *b[KEEP_MAX];
    uint32_t used[KEEP_MAX], clock;
    bool mine[KEEP_MAX];            /* from g_malloc, not the file's */
    bool dirty[KEEP_MAX];
    unsigned ndirty;
    int busy;                       /* a job is written */
    uint64_t hits;
} keep;

static void *keep_read(void *opaque)
{
    uint64_t store[2];
    struct stat st;
    KeepHead *h = NULL;
    int fd = nano7_fmc_store_id(store) ? open(keep.path, O_RDONLY) : -1;

    if (fd >= 0 && !fstat(fd, &st) && st.st_size >= KEEP_HEAD) {
        h = mmap(NULL, st.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
        h = h == MAP_FAILED ? NULL : h;
    }
    if (h && !memcmp(h->magic, "N7KEEP01", 8) && h->n <= KEEP_MAX &&
        !memcmp(h->store, store, sizeof(store)) &&
        st.st_size >= KEEP_HEAD + (off_t)h->n * BLK) {
        keep.h = *h;
        for (unsigned i = 0; i < h->n; i++) {
            uint32_t lba = h->b[i].lba;

            keep.b[i] = (const uint8_t *)h + KEEP_HEAD + i * BLK;
            if (lba && lba < NANO7_NAND_FIXED && !keep.at[lba] &&
                crc32(0, keep.b[i], BLK) == h->b[i].sum) {
                keep.at[lba] = i + 1;
            } else {
                keep.h.b[i].lba = 0;
            }
        }
    } else {
        memcpy(keep.h.magic, "N7KEEP01", 8);
        if (!nano7_fmc_store_id(keep.h.store)) {
            keep.path = NULL;       /* a store that changes: in memory only */
        }
    }
    if (fd >= 0) {
        close(fd);
    }
    qatomic_store_release(&keep.state, KEEP_READ);
    return NULL;
}

/* a block that is kept, or NULL */
static const uint8_t *keep_find(uint32_t lba)
{
    unsigned i;

    if (keep.state != KEEP_IN) {
        if (keep.state == KEEP_NONE) {
            QemuThread t;

            keep.path = getenv("NANO7_KEEP");
            keep.state = KEEP_READS;
            qemu_thread_create(&t, "keep", keep_read, NULL,
                               QEMU_THREAD_DETACHED);
        }
        if (qatomic_load_acquire(&keep.state) != KEEP_READ) {
            return NULL;
        }
        nano7_fmc_lba_runs(keep.h.run, &keep.h.runs, true);
        keep.state = KEEP_IN;
    }
    i = keep.at[lba];
    if (!i || !nano7_fmc_lba_fixed(lba)) {
        return NULL;
    }
    keep.used[i - 1] = ++keep.clock;
    keep.hits++;
    return keep.b[i - 1];
}

static void keep_add(uint32_t lba, const uint8_t *b)
{
    unsigned i = keep.h.n;

    if (keep.state != KEEP_IN || keep.at[lba]) {
        return;
    }
    if (i < KEEP_MAX) {
        keep.h.n++;
    } else {
        i = 0;
        for (unsigned k = 1; k < KEEP_MAX; k++) {
            i = (int32_t)(keep.used[k] - keep.used[i]) < 0 ? k : i;
        }
        keep.at[keep.h.b[i].lba] = 0;
        if (keep.mine[i]) {
            g_free((void *)keep.b[i]);
        }
    }
    keep.b[i] = g_memdup2(b, BLK);
    keep.mine[i] = true;
    keep.h.b[i].lba = lba;
    keep.at[lba] = i + 1;
    keep.used[i] = ++keep.clock;
    keep.ndirty += !keep.dirty[i];
    keep.dirty[i] = true;
}

static void *keep_write(void *opaque)
{
    g_autofree KeepJob *j = opaque;
    int fd = open(keep.path, O_WRONLY | O_CREAT, 0644);
    bool ok = fd >= 0;

    for (unsigned i = 0; ok && i < j->n; i++) {
        ok = pwrite(fd, j->b[i], BLK, KEEP_HEAD + (off_t)j->at[i] * BLK) ==
             BLK;
    }
    /* last: an entry whose block did not get there has a wrong sum */
    ok = ok && pwrite(fd, &j->h, sizeof(j->h), 0) == sizeof(j->h);
    if (fd >= 0) {
        close(fd);
    }
    if (!ok) {
        fprintf(stderr, "[nano7-media] %s: %s\n", keep.path, strerror(errno));
    }
    qatomic_store_release(&keep.busy, 0);
    return NULL;
}

/* a part of what is new, to be written */
static KeepJob *keep_job(void)
{
    KeepJob *j = g_new0(KeepJob, 1);

    nano7_fmc_lba_runs(keep.h.run, &keep.h.runs, false);
    j->h = keep.h;
    for (unsigned i = 0; i < keep.h.n; i++) {
        if (!keep.dirty[i]) {
            continue;
        }
        if (j->n == KEEP_JOB) {
            j->h.b[i].lba = 0;      /* next time */
            continue;
        }
        memcpy(j->b[j->n], keep.b[i], BLK);
        keep.h.b[i].sum = j->h.b[i].sum = crc32(0, keep.b[i], BLK);
        j->at[j->n++] = i;
        keep.dirty[i] = false;
        keep.ndirty--;
    }
    keep.busy = 1;
    return j;
}

/* once a second, when the OS rests, and with a save (all of it) */
static void keep_save(bool all)
{
    QemuThread t;

    if (!keep.path) {
        return;
    }
    while (all && qatomic_load_acquire(&keep.busy)) {
        g_usleep(1000);
    }
    while (all && keep.ndirty) {
        keep_write(keep_job());
    }
    if (keep.ndirty && !qatomic_load_acquire(&keep.busy) &&
        nano7_touch_idle_ms() >= 3000) {
        qemu_thread_create(&t, "keep", keep_write, keep_job(),
                           QEMU_THREAD_DETACHED);
    }
}

/*
 * The OS reads small pieces of a file through a window of 32 KB (+4: the
 * partition, +24 there: the disk, +100 there: its block size, +32: the
 * partition's first block); 1: done.  A glyph of a font takes a block of the
 * font's index and one or two of its outlines.  They lie far apart, so each
 * of them moves the window: a request to another thread, 32 KB out of the
 * CPU's caches, 32 KB copied.  Chinese has a new glyph with each letter, and
 * the OS reads them twice.  Here it gets the blocks it asks for, those of
 * the library's files as well.
 */
static bool hook_window(uint32_t *r)
{
    uint32_t part = in_ram(r[0], 8) ? g32(r[0] + 4) : 0;
    uint32_t disk = in_ram(part, 36) ? g32(part + 24) : 0;
    uint32_t lba, n = r[3], i;
    uint64_t had;

    if (!(disk_mode() & 1) || !in_ram(disk, 104) || g32(disk + 100) != BLK ||
        !n || n > 8 || !in_ram(r[1], n * BLK)) {
        return false;
    }
    lba = g32(part + 32) + r[2];
    had = dc_have(lba, n);
    for (i = 0; i < n; i++) {
        if (lba + i >= NANO7_NAND_FIXED && !(had >> i & 1) &&
            !ours(lba + i)) {
            return false;
        }
    }
    if (lba >= NANO7_NAND_FIXED) {
        if ((m.new_id && m.posted) || photos_wait(lba, n) ||
            !serve(lba, n, r[1])) {
            return false;
        }
        dc_out(lba, had, r[1]);
        r[0] = 1;
        return true;
    }
    for (i = 0; i < n; i++) {
        const uint8_t *p = keep_find(lba + i);
        uint8_t b[BLK];

        if (!p) {
            if (!nano7_fmc_lba_one(lba + i, b)) {
                return false;
            }
            keep_add(lba + i, b);
            p = b;
        }
        cpu_physical_memory_write((r[1] + i * BLK) & 0x7fffffff, p, BLK);
    }
    r[0] = 1;
    return true;
}

static bool hook_window_log(uint32_t *r)
{
    int64_t t0 = g_get_monotonic_time();
    uint32_t lba = r[2], n = r[3], buf = r[1];
    bool done = hook_window(r);

    fprintf(stderr, "[nano7-media] read t=%.1f %u +%u to %08x: window%s, "
            "%u us\n", t0 / 1e3, lba, n, buf, done ? "" : " (the OS)",
            (unsigned)(g_get_monotonic_time() - t0));
    return done;
}

static bool hook_write(uint32_t *r)
{
    uint32_t k = 0;
    uint8_t b[BLK];

    if (r[0] || !r[2] || r[2] > 4096 || !in_ram(r[3], r[2] * BLK)) {
        return false;
    }
    for (uint32_t i = 0; i < r[2]; i++) {
        bool own = ours(r[1] + i);

        if (own || (r[1] + i >= DATA_LBA && disk_mode())) {
            cpu_physical_memory_read((r[3] + i * BLK) & 0x7fffffff, b, BLK);
            if (own || (disk_mode() & 1)) {
                put_block(r[1] + i, b);
                if (m.lists || nano7_lists_block(b)) {
                    m.lists = g_get_monotonic_time() / 1000;
                }
                k++;
            } else {
                dchk_note(r[1] + i, b, ++dchk_at);
            }
        }
    }
    if (k == r[2]) {
        r[0] = 0;
        return true;
    }
    nano7_fmc_lba_written(r[1], r[2]);
    return false;       /* the rest is the OS's; ours it writes for nothing */
}

/* ------------------------------------------------------------ messages */
static unsigned playing(void)               /* 0 no song, 1 plays, 2 paused */
{
    uint32_t pl = g32(OS_PLAYER);

    return in_ram(pl, 0x100) ? g8(pl + 0x79) : 1;
}

/* The OS ends a run when it gets a library.  A walk, too, but that can be on
 * all day, and the next one begins by itself. */
static bool running(void)
{
    uint32_t a = g32(OS_RUN);

    return in_ram(a, 12) && g32(a + 8);
}

static bool quiet(int64_t now)
{
    uint32_t app = g32(OS_APP);
    unsigned play = playing();

    /* a song that has just been paused may go on in a moment, between two
     * songs none plays for a moment, and the next one would be gone */
    if (play == 1) {
        m.stopped = 0;
        m.played = true;
    } else if (!m.stopped) {
        m.stopped = now;
    }
    /* afterwards the OS is at its home screen: not under a finger, unless
     * the library was there when it was started, just now */
    if ((m.waits || now - m.began >= START_TIME) &&
        nano7_touch_idle_ms() < TOUCH_WAIT) {
        return false;
    }
    return in_ram(app, 0x800) && g8(app + APP_STATE) == 42 &&
           g8(app + APP_DB_OPEN) == 1 &&
           in_ram(g32(app + APP_PLUGIN), 64) &&
           g32(g32(app + APP_PLUGIN)) == PLUGIN_VT &&
           play != 1 && !running() &&
           ((play != 2 && !m.played) || now - m.stopped >= STOP_WAIT);
}

static bool ui_wake;                        /* nano7_osui_wake() is due */

/* At a function the OS calls all the time: first call another one. */
static bool hook_idle(uint32_t *r)
{
    int64_t now;

    if (m.inj.stage) {
        if (m.inj.stage == 2 && r[13] == m.inj.r[13]) {
            memcpy(r, m.inj.r, sizeof(m.inj.r));
            m.inj.stage = 0;
        }
        return false;
    }
    if (qatomic_read(&ui_wake)) {
        qatomic_set(&ui_wake, false);
        memcpy(m.inj.r, r, sizeof(m.inj.r));
        if (nano7_media_waits() &&
            nano7_osui_wake(r, m.inj.r, nano7_media_place[NANO7_MEDIA_IDLE])) {
            m.inj.stage = 2;
            return true;
        }
    }
#ifdef NANO_SELF_IOS
    if (!m.dir) {
        return false;
    }
#endif
    now = g_get_monotonic_time() / 1000;
    if (!m.began) {
        m.began = now;
    }
    if (now - m.look >= 1000 || !m.look) {
        keep_save(false);
        m.look = now;
        m.played |= playing() == 1;
        look();
        nano7_marks_look(m.dir, m.id);
        if (m.lists && now - m.lists >= 1000) {     /* it is all written */
            lists_look(false);
        }
        if (rec.open >= 0) {
            rec.open = nano7_i2s_recording() ? REC_OPEN : MAX(rec.open - 1, 0);
        }
    }
    if (rec.f) {                    /* more if nothing moves: 9 KB a second */
        rec_step(now - rec.last < 50 ? REC_STEP : 8 * REC_STEP);
        rec.last = g_get_monotonic_time() / 1000;
    }
    /* m.lists: what was written last is still to be looked at */
    if (!m.new_id || !quiet(now) || m.lists || recs_busy() || m.tries >= 3 ||
        now < m.later || (m.posted && now - m.posted < 30000)) {
        return false;
    }
    m.posted = now;
    m.tries++;
    memcpy(m.inj.r, r, sizeof(m.inj.r));
    m.inj.stage = 1;
    r[0] = g32(g32(OS_APP) + APP_PLUGIN);
    r[14] = nano7_media_place[NANO7_MEDIA_POST] | 1;
    return true;
}

static bool hook_post(uint32_t *r)
{
    if (m.inj.stage == 1 && r[13] == m.inj.r[13]) {
        m.inj.stage = 2;
        r[14] = nano7_media_place[NANO7_MEDIA_IDLE] | 1;
    }
    return false;
}

/* ------------------------------------------------------ songs from iOS */
/*
 * What a tap on a song does, for a list the OS has not got: its player takes
 * a list object and asks it, through its vtable, whether it is a playlist of
 * the library (no), how many songs it has, and for the id of each.  The
 * object is put together from functions the OS has.  All of it is called on
 * the UI thread between two messages, as a tap would be, one call after the
 * other; each one returns to the place it was put in at.  A state saved in
 * between is no harm: the thread's own registers are on its stack or were
 * kept by the functions, and r0 there only says "another message".
 */
#define SONG_NEW        0x0842d694u /* (bytes) */
#define SONG_FREE       0x0842ce24u
#define SONG_LOAD       0x083ffdcau /* (player, list, index, 0, 0, 3, 0) */
#define SONG_START      0x084b662cu /* (player + 28, -1, 0, ms, 0, 0, 0) */
#define SONG_PAUSE      0x081f8e4cu /* (player, 0) */
#define SONG_RESUME     0x081f8f18u /* (player) */
#define SONG_REPEAT     0x081f738cu /* (player, 0 off, 1 one, 2 all) */
#define LIST_VT         0x087e8e70u
#define LIST_NO         0x08000a2eu /* movs r0, #0; bx lr */
#define LIST_COUNT      0x080e86eeu /* ldr r0, [r0, #28]; bx lr */
#define LIST_ID         0x0847a260u /* the r1-th 64-bit word of [[r0+44]] */
#define LIST_VT_WORDS   28
#define BIG_ARRAY_VT    0x087e9028u

enum { SONG_IDLE, SONG_ASKED, SONG_MEM, SONG_LOADED, SONG_STARTED,
       SONG_REPEATS, SONG_PAUSED, SONG_FREED };

static struct {
    int stage;                  /* the call that is under way */
    int result;
    uint32_t r[15], mem, index, ms, repeat;
    bool play, failed;
    bool only;                  /* no new song: pause, or go on */
    unsigned n;
    uint64_t *id;
} song;

static bool song_code_ok(void)
{
    return nano7_osui_call_ok() &&
           g32(LIST_NO) == 0x47702000 && g32(LIST_COUNT) == 0x477069c0 &&
           g32(LIST_ID) == 0x68006ac0 && g32(SONG_LOAD) == 0x4ff0e92d &&
           g32(SONG_START) == 0x4ff0e92d &&
           g32(SONG_REPEAT) == 0x000cb570 && g32(SONG_PAUSE) == 0x4604b530 &&
           g32(SONG_RESUME) == 0x4604b510;
}

static bool song_call(uint32_t *r, uint32_t fn, uint32_t a0, uint32_t a1,
                      uint32_t a2, uint32_t a3, uint32_t s1)
{
    const uint32_t a[4] = { a0, a1, a2, a3 };

    nano7_osui_call(r, song.r, fn, a, s1);
    return true;
}

static void song_list(uint32_t mem)
{
    uint32_t vt = mem + 0x40, ids = mem + 0x100;

    for (int i = 0; i < 0x40; i += 4) {
        p32(mem + i, 0);
    }
    for (int i = 0; i < LIST_VT_WORDS; i++) {
        p32(vt + 4 * i, g32(LIST_VT + 4 * i));
    }
    p32(vt + 0x14, LIST_NO | 1);
    p32(vt + 0x20, LIST_COUNT | 1);
    p32(vt + 0x58, LIST_ID | 1);
    p32(mem, vt);
    p32(mem + 28, song.n);
    p32(mem + 44, mem + 48);
    p32(mem + 48, ids);
    for (unsigned i = 0; i < song.n; i++) {
        p32(ids + 8 * i, song.id[i]);
        p32(ids + 8 * i + 4, song.id[i] >> 32);
    }
}

static int id_cmp(const void *a, const void *b)
{
    uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;

    return x < y ? -1 : x > y;
}

/* Only songs of the library that is in now: the OS restarts when it is to
 * play an id that it cannot find. */
static bool song_known(void)
{
    g_autofree char *p = g_strdup_printf("%s/gen-%s/ids", m.dir,
                                         m.id ? m.id : "");
    g_autofree char *d = NULL;
    unsigned n = 0, index = song.n;
    gsize len;

    if (!m.id || !g_file_get_contents(p, &d, &len, NULL)) {
        return false;
    }
    for (unsigned i = 0; i < song.n; i++) {
        if (bsearch(&song.id[i], d, len / 8, 8, id_cmp)) {
            if (i == song.index) {
                index = n;
            }
            song.id[n++] = song.id[i];
        }
    }
    song.n = n;
    song.index = index;
    return index < n;
}

static void song_end(int result)
{
    song.result = result;
    qatomic_store_release(&song.stage, SONG_IDLE);
}

bool nano7_media_waits(void)
{
    return qatomic_read(&song.stage) == SONG_ASKED || nano7_osui_asked();
}

void nano7_media_wake(void)
{
    qatomic_set(&ui_wake, true);
}

static bool hook_ui(uint32_t *r)
{
    int stage = qatomic_load_acquire(&song.stage);
    uint32_t app, pl = g32(OS_PLAYER), r0 = r[0];

    if (nano7_osui_running()) {
        return nano7_osui_hook(r);
    }
    if (nano7_marks_running()) {
        return nano7_marks_hook(r);
    }
    if (stage <= SONG_ASKED && nano7_osui_hook(r)) {
        return true;
    }
#ifdef NANO_SELF_IOS
    if (!m.dir) {
        return false;
    }
#endif
    if (stage <= SONG_ASKED) {
        app = g32(OS_APP);
        if (!in_ram(pl, 0x300) || !in_ram(g32(pl + 0x70), 0x40) ||
            !in_ram(app, 0x800) || g8(app + APP_STATE) != 42 ||
            g8(app + APP_DB_OPEN) != 1) {
            return false;               /* not now: at a later message */
        }
        if (nano7_marks_hook(r)) {
            return true;
        }
    }
    if (stage == SONG_IDLE) {
        return false;
    }
    if (stage == SONG_ASKED) {
        if (!song_code_ok() || (!song.only && !song_known())) {
            song_end(-1);
            return false;
        }
        memcpy(song.r, r, sizeof(song.r));
        song.failed = false;
        if (song.only) {
            song.stage = SONG_FREED;
            return song_call(r, song.play ? SONG_RESUME : SONG_PAUSE, pl, 0,
                             0, 0, 0);
        }
        song.stage = SONG_MEM;
        return song_call(r, SONG_NEW, 0x100 + 8 * song.n, 0, 0, 0, 0);
    }
    if (r[13] != song.r[13]) {
        return false;                   /* a loop inside a call */
    }
    switch (stage) {
    case SONG_MEM:
        if (!in_ram(r0, 0x100 + 8 * song.n)) {
            break;
        }
        song.mem = r0;
        song_list(r0);
        song.stage = SONG_LOADED;
        return song_call(r, SONG_LOAD, pl, r0, song.index, 0, 3);
    case SONG_LOADED:
        if (r0) {
            song.stage = SONG_STARTED;
            return song_call(r, SONG_START, pl + 28, -1, 0, song.ms, 0);
        }
        song.failed = true;
        song.stage = SONG_FREED;
        return song_call(r, SONG_FREE, song.mem, 0, 0, 0, 0);
    case SONG_STARTED:
        song.failed = !r0;
        if (r0 && song.repeat <= 2) {
            song.stage = SONG_REPEATS;
            return song_call(r, SONG_REPEAT, pl, song.repeat, 0, 0, 0);
        }
        /* fall through */
    case SONG_REPEATS:
        if (!song.failed && !song.play) {
            song.stage = SONG_PAUSED;
            return song_call(r, SONG_PAUSE, pl, 0, 0, 0, 0);
        }
        /* fall through */
    case SONG_PAUSED:
        song.stage = SONG_FREED;
        return song_call(r, SONG_FREE, song.mem, 0, 0, 0, 0);
    case SONG_FREED:
        memcpy(r, song.r, sizeof(song.r));
        song_end(song.failed ? -1 : 0);
        return false;
    }
    memcpy(r, song.r, sizeof(song.r));
    song_end(-1);
    return false;
}

void nano7_media_song(const uint64_t *id, unsigned n, unsigned index,
                      uint32_t ms, uint32_t repeat, bool play)
{
    if (qatomic_load_acquire(&song.stage) > SONG_ASKED) {
        return;                         /* the one before it still runs */
    }
    qatomic_set(&song.stage, SONG_IDLE);
    if (!nano7_media_on || !n || index >= n) {
        song.result = -1;
        return;
    }
    g_free(song.id);
    song.id = g_memdup2(id, 8 * (size_t)n);
    song.n = n;
    song.index = index;
    song.ms = ms;
    song.repeat = repeat;
    song.play = play;
    song.only = false;
    song.result = 1;
    qatomic_store_release(&song.stage, SONG_ASKED);
}

bool nano7_media_play(bool play)
{
    if (!nano7_media_on || qatomic_load_acquire(&song.stage)) {
        return false;
    }
    song.play = play;
    song.only = true;
    song.result = 1;
    qatomic_store_release(&song.stage, SONG_ASKED);
    return true;
}

void nano7_media_play_cancel(void)
{
    qatomic_cmpxchg(&song.stage, SONG_ASKED, SONG_IDLE);
}

int nano7_media_song_state(void)
{
    return qatomic_load_acquire(&song.stage) ? 1 : song.result;
}

/* The player's queue is a list object as well (+20: the shuffled order), its
 * songs a TBigArray of ids. */
unsigned nano7_media_queue(uint64_t *id, unsigned max, unsigned *index,
                           unsigned *repeat)
{
    static const uint16_t way[] = { 0x70, 8, 0x1c, 0x28, 0 };
    uint32_t a = g32(OS_PLAYER), q, order = 0, n, ids;

    if (!in_ram(a, 0x300)) {
        return 0;
    }
    q = g32(a + 0x70);
    for (int i = 0; i < ARRAY_SIZE(way); i++) {
        a = g32(a + way[i]);
        if (!in_ram(a, 0x40)) {
            return 0;
        }
    }
    n = g32(a + 16);
    ids = g32(a + 24);
    if (g32(a) != BIG_ARRAY_VT || !n || n > max || !in_ram(ids, 8 * n)) {
        return 0;
    }
    *index = g32(q + 28);
    *repeat = g8(q + 4);
    order = g32(q + 20);
    if (in_ram(order, 12) && g32(order + 8)) {
        order = g32(order);
        if (!in_ram(order, 4 * n)) {
            return 0;
        }
    } else {
        order = 0;
    }
    for (unsigned i = 0; i < n; i++) {
        uint32_t at = order ? g32(order + 4 * i) : i;

        if (at >= n) {
            return 0;
        }
        id[i] = g32(ids + 8 * at) | (uint64_t)g32(ids + 8 * at + 4) << 32;
    }
    return *index < n ? n : 0;
}

static void hook_stat(int k, uint32_t *r)
{
    uint64_t id;
    uint32_t n;

    /* a song that goes because iOS brings another: who plays it to its end
     * counts it */
    if (!in_ram(r[0], 172) || (song.stage && !song.only)) {
        return;
    }
    id = g64(r[0] + 144);
    if (k == NANO7_MEDIA_RATED) {
        n = MIN(r[1], 100);
        if (nano7_marks_said(id, NANO7_MARK_STARS, n)) {
            nano7_link_stat(id, NANO7_STAT_RATED, n);
        }
    } else {
        nano7_link_stat(id, k == NANO7_MEDIA_PLAYED ? NANO7_STAT_PLAYED :
                        NANO7_STAT_SKIPPED, 1);
    }
}

static bool hook_heard(uint32_t *r)
{
    uint64_t id;

    if (nano7_marks_unheard(r)) {
        return true;
    }
    if (in_ram(r[4], 16)) {
        id = g64(r[4] + 8);
        if (nano7_marks_said(id, NANO7_MARK_HEARD, 1)) {
            nano7_link_stat(id, NANO7_STAT_HEARD, 1);
        }
    }
    return false;
}

static void hook_place(uint32_t *r)
{
    uint64_t bits = r[2] | (uint64_t)r[3] << 32, id;
    double ms;

    memcpy(&ms, &bits, sizeof(ms));
    if (song.stage && !song.only) {
        return;                         /* as above: iOS knows better */
    }
    if (in_ram(r[0], 172) && ms >= 0 && ms < INT32_MAX) {
        id = g64(r[0] + 144);
        if (nano7_marks_said(id, NANO7_MARK_PLACE, ms)) {
            nano7_link_stat(id, NANO7_STAT_PLACE, ms);
        }
    }
}

/*
 * The film player shows the picture whose time its clock has reached.  The
 * clock is where the sound is, less how late it is heard: the OS knows that
 * for headphones without a wire and has it in r0 here.  What the app's queue
 * and iOS add to it comes on top.
 */
static bool hook_film_clock(uint32_t *r)
{
    uint32_t q = r[4], late = nano7_link_late();
    int32_t at;

    if (!late || !in_ram(q, 160) || g32(q + 156) != 2) {    /* no sound */
        return false;
    }
    r[1] = g32(q + 52);
    at = r[1] - r[0];
    r[0] = at > (int32_t)late ? at - late : MIN(at, 0);
    r[14] = 0x080bff46 | 1;
    return true;
}

bool nano7_media_hook(int k, uint32_t *r)
{
    if (!nano7_media_on || !code_ok()) {
        return false;
    }
    if (k >= NANO7_MEDIA_SHARE && k < NANO7_MEDIA_IDLE) {
        return nano7_apps_hook(k - NANO7_MEDIA_SHARE, r) ||
               (m.dir && nano7_share_hook(k - NANO7_MEDIA_SHARE, m.dir, r));
    }
    if (!m.dir) {
#ifdef NANO_SELF_IOS
        switch (k) {
        case NANO7_MEDIA_UI:
            return hook_ui(r);
        case NANO7_MEDIA_IDLE:
            return hook_idle(r);
        case NANO7_MEDIA_FILM:
            nano7_vdec_picture(r[0]);
            return false;
        case NANO7_MEDIA_FILM_END:
            nano7_vdec_close();
            return false;
        case NANO7_MEDIA_FILM_CLOCK:
            return hook_film_clock(r);
        default:
            return false;
        }
#endif
        return false;
    }
    switch (k) {
    case NANO7_MEDIA_READ:
        return disk_mode() == 3 ? hook_read_log(r) : hook_read(r);
    case NANO7_MEDIA_READ_END:
        return hook_read_end(r);
    case NANO7_MEDIA_WRITE:
        if (disk_mode() == 3) {
            fprintf(stderr, "[nano7-media] write t=%.1f %u +%u from %08x\n",
                    g_get_monotonic_time() / 1e3, r[1], r[2], r[3]);
        }
        return hook_write(r);
    case NANO7_MEDIA_POST:
        return hook_post(r);
    case NANO7_MEDIA_UI:
        return hook_ui(r);
    case NANO7_MEDIA_PLAYED:
    case NANO7_MEDIA_SKIPPED:
    case NANO7_MEDIA_RATED:
        hook_stat(k, r);
        return false;
    case NANO7_MEDIA_WINDOW:
        return disk_mode() == 3 ? hook_window_log(r) : hook_window(r);
    case NANO7_MEDIA_IDLE:
        return hook_idle(r);
    case NANO7_MEDIA_HEARD:
        return hook_heard(r);
    case NANO7_MEDIA_PLACE_AT:
        hook_place(r);
        return false;
    case NANO7_MEDIA_STARS:
        nano7_marks_page(in_ram(r[5], 236) ? r[5] : 0);
        return false;
    case NANO7_MEDIA_FILM:
        nano7_vdec_picture(r[0]);
        return false;
    case NANO7_MEDIA_FILM_END:
        nano7_vdec_close();
        return false;
    case NANO7_MEDIA_FILM_CLOCK:
        return hook_film_clock(r);
    default:
        return false;
    }
    return false;
}

/* --------------------------------------------------------------- saves */
/*
 * media.bin: "N7MEDS01", the id, the files, the extents, the blocks, and the
 * calls that were under way.  An edit starts over after a load.
 */
static bool put_str(FILE *f, const char *s)
{
    uint32_t n = s ? strlen(s) : 0;

    return fwrite(&n, 4, 1, f) == 1 && (!n || fwrite(s, n, 1, f) == 1);
}

static char *get_str(FILE *f)
{
    uint32_t n;
    char *s;

    if (fread(&n, 4, 1, f) != 1 || n > 65536) {
        return NULL;
    }
    s = g_malloc0(n + 1);
    if (n && fread(s, n, 1, f) != 1) {
        g_clear_pointer(&s, g_free);
    }
    return s;
}


bool nano7_media_save(const char *path)
{
    GHashTableIter it;
    gpointer k, v;
    uint32_t n[3];
    bool ok;
    FILE *f;

    if (!nano7_media_on || !m.dir) {
        return true;
    }
    m.told = false;
    keep_save(true);
    recs_save();
    recs_give();
    f = fopen(path, "wb");
    if (!f) {
        return false;
    }
    n[0] = m.files->len;
    n[1] = m.ext->len;
    n[2] = g_hash_table_size(m.ov);
    ok = fwrite("N7MEDS01", 8, 1, f) == 1 && put_str(f, m.id) &&
         fwrite(n, sizeof(n), 1, f) == 1 &&
         fwrite(&m.inj, sizeof(m.inj), 1, f) == 1 &&
         fwrite(m.chain, sizeof(m.chain), 1, f) == 1;
    for (guint i = 0; ok && i < m.files->len; i++) {
        MFile *h = g_ptr_array_index(m.files, i);

        ok = put_str(f, h->path) && fwrite(&h->size, 8, 1, f) == 1 &&
             fwrite(&h->mtime, 8, 1, f) == 1;
    }
    ok = ok && (!n[1] || fwrite(m.ext->data, sizeof(MExt), n[1], f) == n[1]);
    g_hash_table_iter_init(&it, m.ov);
    while (ok && g_hash_table_iter_next(&it, &k, &v)) {
        uint32_t lba = GPOINTER_TO_UINT(k);

        ok = fwrite(&lba, 4, 1, f) == 1 && fwrite(v, BLK, 1, f) == 1;
    }
    ok = ok && nano7_marks_save(f) && nano7_lists_save(f, m.at) &&
         nano7_share_save(f) && nano7_vdec_save(f);
    ok = fclose(f) == 0 && ok;
    if (ok) {
        g_free(m.was_id);
        m.was_id = g_strdup(m.saved_id);
        m.told = true;
        say_in_use(true);
    }
    return ok;
}

void nano7_media_unsaved(void)
{
    if (nano7_media_on && m.dir) {
        recs_save();
        if (m.told) {               /* the slot still needs that library */
            m.told = false;
            g_free(m.saved_id);
            m.saved_id = g_steal_pointer(&m.was_id);
            say_in_use(false);
        }
    }
}

bool nano7_media_load(const char *path)
{
    char magic[8];
    uint32_t n[3];
    bool ok;
    FILE *f;

    if (!nano7_media_on || !m.dir) {
        return true;
    }
    new_clear();
    memset(&m.seen, 0, sizeof(m.seen));
    m.look = m.posted = m.began = m.stopped = m.tries = 0;
    m.later = m.wait = 0;
    m.played = false;
    memset(&m.inj, 0, sizeof(m.inj));
    memset(m.chain, 0, sizeof(m.chain));
    g_clear_pointer(&m.id, g_free);
    nano7_marks_clear();
    nano7_lists_load(NULL, m.at);
    nano7_share_load(NULL);
    m.lists = 0;
    rec_end();
    rec.left = rec.memo = false;
    rec.open = -1;
    g_hash_table_remove_all(m.ov);
    dc_clear();
    memset(chain_x, 0, sizeof(chain_x));
    g_array_set_size(m.ext, 0);
    g_ptr_array_set_size(m.files, 0);
    f = fopen(path, "rb");
    if (!f) {
        nano7_vdec_load(NULL);
        return true;                /* a state from before there was one */
    }
    ok = fread(magic, 8, 1, f) == 1 && !memcmp(magic, "N7MEDS01", 8) &&
         (m.id = get_str(f)) && fread(n, sizeof(n), 1, f) == 1 &&
         fread(&m.inj, sizeof(m.inj), 1, f) == 1 &&
         fread(m.chain, sizeof(m.chain), 1, f) == 1;
    for (uint32_t i = 0; ok && i < n[0]; i++) {
        MFile *h = g_new0(MFile, 1);

        h->fd = -1;
        h->path = get_str(f);
        ok = h->path && fread(&h->size, 8, 1, f) == 1 &&
             fread(&h->mtime, 8, 1, f) == 1;
        g_ptr_array_add(m.files, h);
    }
    for (uint32_t i = 0; ok && i < n[1]; i++) {
        MExt e;

        ok = fread(&e, sizeof(e), 1, f) == 1 && e.file < m.files->len;
        g_array_append_val(m.ext, e);
    }
    for (uint32_t i = 0; ok && i < n[2]; i++) {
        uint8_t b[BLK];
        uint32_t lba;

        ok = fread(&lba, 4, 1, f) == 1 && fread(b, BLK, 1, f) == 1;
        if (ok) {
            put_block(lba, b);
        }
    }
    if (ok) {
        nano7_marks_load(f);
        nano7_lists_load(f, m.at);
        nano7_share_load(f);
        /* the files in DIR may be of another state */
        for (int i = 0; i < 2; i++) {
            if (m.at[i].spc) {      /* it may be in the middle of writing */
                m.lists = g_get_monotonic_time() / 1000;
            } else {
                g_autofree char *p = g_build_filename(m.dir, i ? "memos" :
                                                      "lists", NULL);

                unlink(p);
            }
        }
    }
    if (m.dir) {
        nano7_vdec_small(m.dir, "");    /* an open film may be one of those */
    }
    nano7_vdec_load(ok ? f : NULL);
    fclose(f);
    if (ok) {
        say_in_use(true);
        warm();
        for (int i = 0; i < ARRAY_SIZE(m.chain); i++) {
            if (m.chain[i].sp && m.chain[i].edit) {
                look();             /* what the edit was about */
                m.posted = g_get_monotonic_time() / 1000;
                m.live = g_hash_table_new_full(NULL, NULL, NULL, g_free);
                m.t0 = g_get_monotonic_time();
            }
        }
    }
    return ok;
}

void nano7_media_after_reboot(void)
{
    if (!nano7_media_on || !m.dir) {
        return;
    }
    memset(&m.inj, 0, sizeof(m.inj));
    memset(m.chain, 0, sizeof(m.chain));
    memset(chain_x, 0, sizeof(chain_x));
    g_clear_pointer(&m.live, g_hash_table_unref);
    m.posted = m.lists = m.began = m.stopped = m.tries = 0;
    m.later = m.wait = 0;
    rec_end();
    nano7_vdec_load(NULL);
}

static void media_end(void)
{
    if (keep.h.n) {
        fprintf(stderr, "[nano7-media] font blocks kept: %u, found %" PRIu64
                " times\n", keep.h.n, keep.hits);
    }
    if (dchk_n) {
        fprintf(stderr, "[nano7-media] disk check: %u blocks (%u of the data "
                "partition seen before), %u reads not the same\n", dchk_n,
                dchk_known, dchk_bad);
    }
    if (m.rd_mem || m.rd_file || m.rd_bad || dc.hits) {
        fprintf(stderr, "[nano7-media] blocks read: %" PRIu64 " from memory, %"
                PRIu64 " kept, %" PRIu64 " from files, %" PRIu64 " failed; %u "
                "in memory\n", m.rd_mem, dc.hits, m.rd_file, m.rd_bad,
                g_hash_table_size(m.ov));
    }
}

void nano7_media_init(void)
{
    const char *e = getenv("NANO7_MEDIA");

    nano7_apps_init();
    if (nano7_apps_active()) {
        nano7_media_on = true;
    }
    if (!e || !*e) {
        return;
    }
    if (m.dir) {
        if (strcmp(m.dir, e) != 0) {
            g_free(m.dir);
            m.dir = g_strdup(e);
        }
        nano7_media_on = true;
        return;
    }
    m.dir = g_strdup(e);
    ovf.free = g_ptr_array_new();
    m.ov = g_hash_table_new_full(NULL, NULL, NULL, ov_free);
    m.ext = g_array_new(false, false, sizeof(MExt));
    m.files = g_ptr_array_new_with_free_func(mfile_free);
    m.need = g_array_new(false, false, sizeof(uint32_t));
    nano7_media_on = true;
    atexit(media_end);
}

static void __attribute__((constructor)) media_init(void)
{
    nano7_media_init();
}
