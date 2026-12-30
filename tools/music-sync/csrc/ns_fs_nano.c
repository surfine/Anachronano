/* ns_fs_nano.c — ns_fs over the NanoApps SDK / firmware file objects.
 *
 * The OS file object (see sdk/hb_fs.c) is sequential: open, read n, write n, truncate,
 * sync, close. "Skip" is implemented by reading into a scratch buffer. Several objects
 * can be open at once; each needs its own 0x60-byte object and 0x1010-byte cache. */
#include "ns_fs.h"
#include "ns.h"
#include "hb_sdk.h"
#include "hb_heap.h"
#include "sqlite3.h"
#include <string.h>

#define FOBJ_SIZE        0x60
#define FOBJ_CACHE_BYTES 0x1010
#define FS_MAIN_VOLUME   0
#define FS_WRITE_CHUNK   0x40000u

typedef void (*fobj_open_fn) (void *o, const char *path, int a2, int a3, uint32_t a4, uint32_t a5, void *a6);
typedef void (*fobj_close_fn)(void *o);
typedef int  (*fobj_ready_fn)(void *o);
typedef int  (*fobj_read_fn) (void *o, uint32_t n, void *buf, uint32_t *got);
typedef int  (*fobj_write_fn)(void *o, uint32_t n, const void *buf, uint32_t *put);
typedef int  (*fobj_trunc_fn)(void *o, uint32_t len);
typedef int  (*fobj_sync_fn) (void *o);
#define FOBJ_OPEN  ((fobj_open_fn) (0x084137a8u | 1u))
#define FOBJ_CLOSE ((fobj_close_fn)(0x08423be0u | 1u))
#define FOBJ_READY ((fobj_ready_fn)(0x08417e18u | 1u))
#define FOBJ_READ  ((fobj_read_fn) (0x0841cddcu | 1u))
#define FOBJ_WRITE ((fobj_write_fn)(0x0841ba42u | 1u))
#define FOBJ_TRUNC ((fobj_trunc_fn)(0x0841b09eu | 1u))
#define FOBJ_SYNC  ((fobj_sync_fn) (0x0840718cu | 1u))
/* seek(obj, unused, int64 pos, whence 0=set 1=cur 2=end) -> 0 ok. Found via the firmware's
 * SQLite VFS xRead (0x0844b848 -> 0x081e5a18 -> here); same file objects as FOBJ_READ. */
typedef int (*fobj_seek_fn)(void *o, int unused, uint64_t pos, int whence);
#define FOBJ_SEEK  ((fobj_seek_fn) (0x0841448au | 1u))

typedef struct { uint8_t obj[FOBJ_SIZE] __attribute__((aligned(8))); uint8_t cache[FOBJ_CACHE_BYTES] __attribute__((aligned(32))); } fobj_mem;

struct ns_file  { fobj_mem *m; uint32_t pos; };
static uint8_t s_skip[16384];
#define WBUF (32u * 1024u)
struct ns_wfile { fobj_mem *m; uint32_t put, hash, nbuf; bool bad; uint8_t *buf; char path[NS_MAX_PATH]; };
static uint32_t fnv(uint32_t h, const uint8_t *p, uint32_t n) { while (n--) { h ^= *p++; h *= 16777619u; } return h; }

static fobj_mem *fobj_new(void) { fobj_mem *m = hb_os_alloc(sizeof *m); if (m) memset(m, 0, sizeof *m); return m; }

static bool fobj_open(fobj_mem *m, const char *path, bool write)
{
    FOBJ_OPEN(m->obj, path, write ? 0 : 1, FS_MAIN_VOLUME, 0x1000, 1, m->cache);
    if (FOBJ_READY(m->obj)) return true;
    FOBJ_CLOSE(m->obj);
    return false;
}

ns_file *ns_fs_open(const char *path)
{
    fobj_mem *m = fobj_new(); if (!m) return NULL;
    if (!fobj_open(m, path, false)) { hb_os_free(m); return NULL; }
    ns_file *f = hb_os_alloc(sizeof *f); if (!f) { FOBJ_CLOSE(m->obj); hb_os_free(m); return NULL; }
    f->m = m; f->pos = 0;
    return f;
}
uint32_t ns_fs_read(ns_file *f, void *buf, uint32_t n)
{
    uint32_t total = 0; uint8_t *p = buf;
    while (n) {
        uint32_t chunk = n > FS_WRITE_CHUNK ? FS_WRITE_CHUNK : n, got = 0;
        if (FOBJ_READ(f->m->obj, chunk, p, &got) != 0 || got == 0) break;   /* short reads are normal: keep going until 0 */
        p += got; n -= got; total += got;
    }
    f->pos += total;
    return total;
}
bool ns_fs_seek(ns_file *f, uint32_t pos)
{
    if (FOBJ_SEEK(f->m->obj, 0, (uint64_t)pos, 0) != 0) return false;
    f->pos = pos;
    return true;
}
bool ns_fs_skip(ns_file *f, uint32_t n)
{
    if (!n) return true;
    if (ns_fs_seek(f, f->pos + n)) return true;
    while (n) {                                     /* fallback: read through */
        uint32_t chunk = n > sizeof s_skip ? sizeof s_skip : n;
        if (ns_fs_read(f, s_skip, chunk) != chunk) return false;
        n -= chunk;
    }
    return true;
}
uint32_t ns_fs_pos(ns_file *f) { return f->pos; }
void ns_fs_close(ns_file *f) { if (!f) return; FOBJ_CLOSE(f->m->obj); hb_os_free(f->m); hb_os_free(f); }

uint32_t ns_fs_size(const char *path) { return hb_fs_size(path); }
bool     ns_fs_exists(const char *path) { return hb_fs_exists(path); }
bool     ns_fs_mkdir(const char *path) { return hb_fs_mkdir(path); }
bool     ns_fs_remove(const char *path) { return hb_fs_remove(path); }
int64_t  ns_fs_mtime(const char *path) { (void)path; return 0; }

bool ns_fs_write(const char *path, const void *data, uint32_t len)
{
    ns_wfile *w = ns_fs_wopen(path);
    if (!w) return false;
    bool ok = ns_fs_wappend(w, data, len);
    return ns_fs_wclose(w) && ok;
}
ns_wfile *ns_fs_wopen(const char *path)
{
    if (hb_fs_exists(path)) hb_fs_remove(path);        /* truncation to a shorter length doesn't take: start fresh */
    fobj_mem *m = fobj_new(); if (!m) return NULL;
    if (!fobj_open(m, path, true)) { hb_os_free(m); return NULL; }
    ns_wfile *w = hb_os_alloc(sizeof *w); if (!w) { FOBJ_CLOSE(m->obj); hb_os_free(m); return NULL; }
    w->m = m; w->put = 0; w->hash = 2166136261u; w->nbuf = 0; w->bad = false; ns_strlcpy(w->path, path, sizeof w->path);
    w->buf = hb_os_alloc(WBUF);                       /* NULL: unbuffered fallback */
    return w;
}
static bool raw_write(ns_wfile *w, const uint8_t *p, uint32_t len)
{
    while (len) {
        uint32_t chunk = len > FS_WRITE_CHUNK ? FS_WRITE_CHUNK : len, put = 0;
        if (FOBJ_WRITE(w->m->obj, chunk, p, &put) != 0 || put != chunk) return false;
        p += chunk; len -= chunk;
    }
    return true;
}
static bool wflush(ns_wfile *w)
{
    if (!w->nbuf) return !w->bad;
    if (!raw_write(w, w->buf, w->nbuf)) w->bad = true;
    w->nbuf = 0;
    return !w->bad;
}
/* writes are batched into 32 KB: the firmware's file layer is slow per call (1 KB database pages) */
bool ns_fs_wappend(ns_wfile *w, const void *data, uint32_t len)
{
    const uint8_t *p = data;
    if (w->bad) return false;
    w->hash = fnv(w->hash, p, len); w->put += len;
    if (!w->buf) { if (!raw_write(w, p, len)) w->bad = true; return !w->bad; }
    while (len) {
        uint32_t k = WBUF - w->nbuf; if (k > len) k = len;
        memcpy(w->buf + w->nbuf, p, k); w->nbuf += k; p += k; len -= k;
        if (w->nbuf == WBUF && !wflush(w)) return false;
    }
    return true;
}
bool ns_fs_wclose(ns_wfile *w)
{
    if (!w) return false;
    bool flushed = wflush(w);
    if (w->buf) { hb_os_free(w->buf); w->buf = NULL; }
    FOBJ_TRUNC(w->m->obj, w->put);
    FOBJ_SYNC(w->m->obj);
    FOBJ_CLOSE(w->m->obj);
    hb_os_free(w->m);
    /* read back and compare: catches writes the file system lost or mangled */
    bool ok = false;
    uint32_t size = hb_fs_size(w->path), h = 2166136261u, got = 0;
    ns_file *r = ns_fs_open(w->path);
    if (r) {
        for (;;) { uint32_t n = ns_fs_read(r, s_skip, sizeof s_skip); if (!n) break; h = fnv(h, s_skip, n); got += n; }
        ns_fs_close(r);
        ok = flushed && got == w->put && size == w->put && h == w->hash;
    }
    if (!ok) ns_log("READBACK MISMATCH %s: wrote %u, size %u, read %u%s", w->path, w->put, size, got, h != w->hash ? ", content differs" : "");
    hb_os_free(w);
    return ok;
}

bool ns_fs_walk(const char *dir, ns_dir_cb cb, void *user)
{
    if (!hb_fs_is_dir(dir)) return false;
    hb_dir_t *d = hb_os_alloc(sizeof *d);
    char name[NS_MAX_PATH]; bool is_dir;
    hb_fs_dir_open(d, dir, true);
    while (hb_fs_dir_next(d, name, sizeof name, &is_dir)) {
        const char *rel = name;
        while (*rel == '/') rel++;
        for (char *p = name; *p; p++) if (*p == '\\') *p = '/';
        cb(rel, is_dir, user);
    }
    hb_fs_dir_close(d);
    hb_os_free(d);
    return true;
}

void *ns_fs_read_all(const char *path, uint32_t *len, uint32_t cap)
{
    uint32_t sz = ns_fs_size(path);
    if (!sz || sz > cap) return NULL;
    void *buf = ns_mem_alloc(sz);
    if (!buf) return NULL;
    ns_file *f = ns_fs_open(path);
    if (!f) { ns_mem_free(buf); return NULL; }
    uint32_t got = ns_fs_read(f, buf, sz);
    ns_fs_close(f);
    if (got != sz) { ns_mem_free(buf); return NULL; }
    *len = sz;
    return buf;
}

/* Big buffers come straight from the OS heap; SQLite has its own arena (ns_port_nano.c). */
void *ns_mem_alloc(uint32_t n)
{
    void *p = hb_os_alloc(n ? n : 4);
    if (!p) ns_log("alloc %u KB failed (largest %u KB)", n >> 10, hb_os_heap_largest() >> 10);
    return p;
}
void *ns_mem_realloc(void *p, uint32_t n)
{
    /* no realloc in the OS allocator: used only by stb_image for small growth */
    void *q = hb_os_alloc(n ? n : 4);
    if (q && p) { memcpy(q, p, n); hb_os_free(p); }      /* over-copy is harmless: stb grows buffers */
    return q;
}
void ns_mem_free(void *p) { if (p) hb_os_free(p); }

int64_t ns_time_now(void)
{
    hb_rtc_time_t t; hb_rtc_read(&t);
    if (t.year < 2000 || t.month < 1 || t.month > 12) return 0;
    /* days from civil (Howard Hinnant) */
    int y = t.year, m = t.month, d = t.day_of_month;
    y -= m <= 2;
    int era = (y >= 0 ? y : y - 399) / 400;
    unsigned yoe = (unsigned)(y - era * 400);
    unsigned doy = (153u * (unsigned)(m + (m > 2 ? -3 : 9)) + 2) / 5 + (unsigned)d - 1;
    unsigned doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    int64_t days = (int64_t)era * 146097 + (int64_t)doe - 719468;
    return days * 86400 + t.hours * 3600 + t.minutes * 60 + t.seconds;
}

uint32_t ns_heap_free_kb(void) { return hb_os_heap_free() >> 10; }

void *ns_art_arena_grab(uint32_t n) { return hb_os_alloc(n); }
void  ns_art_arena_release(void *p) { hb_os_free(p); }

uint32_t ns_time_ms(void) { return hb_time_uptime_ms(); }
