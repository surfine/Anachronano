/* ns_fs_host.c — POSIX back end for testing the core on a Mac / Linux box. */
#include "ns_fs.h"
#include "ns.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <dirent.h>
#include <sys/stat.h>
#include <time.h>
#include <errno.h>

#ifdef NS_SIM
void *ns_sim_fobj_alloc(void);
void  ns_sim_fobj_free(void *p);
#endif
struct ns_file { FILE *fp; uint32_t pos; void *sim; };

ns_file *ns_fs_open(const char *path)
{
    FILE *fp = fopen(path, "rb");
    if (!fp) return NULL;
    ns_file *f = calloc(1, sizeof *f);
    f->fp = fp;
#ifdef NS_SIM
    f->sim = ns_sim_fobj_alloc();
    if (!f->sim) { fclose(fp); free(f); return NULL; }
#endif
    return f;
}
uint32_t ns_fs_read(ns_file *f, void *buf, uint32_t n)
{
    size_t got = fread(buf, 1, n, f->fp);
    f->pos += (uint32_t)got;
    return (uint32_t)got;
}
bool ns_fs_seek(ns_file *f, uint32_t pos)
{
    if (fseek(f->fp, (long)pos, SEEK_SET) != 0) return false;
    f->pos = pos;
    return true;
}
bool ns_fs_skip(ns_file *f, uint32_t n) { return ns_fs_seek(f, f->pos + n); }
uint32_t ns_fs_pos(ns_file *f) { return f->pos; }
void ns_fs_close(ns_file *f)
{
    if (!f) return;
#ifdef NS_SIM
    ns_sim_fobj_free(f->sim);
#endif
    fclose(f->fp); free(f);
}

uint32_t ns_fs_size(const char *path)
{
    struct stat st;
    return stat(path, &st) == 0 ? (uint32_t)st.st_size : 0;
}
bool ns_fs_exists(const char *path) { struct stat st; return stat(path, &st) == 0; }

bool ns_fs_mkdir(const char *path)
{
    char tmp[1024]; snprintf(tmp, sizeof tmp, "%s", path);
    for (char *p = tmp + 1; *p; p++)
        if (*p == '/') { *p = 0; mkdir(tmp, 0777); *p = '/'; }
    return mkdir(tmp, 0777) == 0 || errno == EEXIST;
}
bool ns_fs_remove(const char *path) { return remove(path) == 0 || errno == ENOENT; }

bool ns_fs_write(const char *path, const void *data, uint32_t len)
{
    FILE *fp = fopen(path, "wb");
    if (!fp) return false;
    bool ok = fwrite(data, 1, len, fp) == len;
    fclose(fp);
    return ok;
}
struct ns_wfile { FILE *fp; void *sim; uint32_t put, hash; char path[1024]; };
static uint32_t fnv(uint32_t h, const uint8_t *p, uint32_t n) { while (n--) { h ^= *p++; h *= 16777619u; } return h; }
ns_wfile *ns_fs_wopen(const char *path)
{
    remove(path);
    FILE *fp = fopen(path, "wb");
    if (!fp) return NULL;
    ns_wfile *w = calloc(1, sizeof *w); w->fp = fp; w->hash = 2166136261u; snprintf(w->path, sizeof w->path, "%s", path);
#ifdef NS_SIM
    w->sim = ns_sim_fobj_alloc();
    if (!w->sim) { fclose(fp); free(w); return NULL; }
#endif
    return w;
}
bool ns_fs_wappend(ns_wfile *w, const void *data, uint32_t len)
{
    if (!w || fwrite(data, 1, len, w->fp) != len) return false;
    w->hash = fnv(w->hash, data, len); w->put += len;
    return true;
}
bool ns_fs_wclose(ns_wfile *w)
{
    if (!w) return false;
#ifdef NS_SIM
    ns_sim_fobj_free(w->sim);
#endif
    bool ok = fclose(w->fp) == 0;
    uint32_t h = 2166136261u, got = 0; uint8_t buf[16384];
    FILE *r = fopen(w->path, "rb");
    if (r) { size_t n; while ((n = fread(buf, 1, sizeof buf, r)) > 0) { h = fnv(h, buf, (uint32_t)n); got += (uint32_t)n; } fclose(r); }
    if (!r || got != w->put || h != w->hash) { ok = false; ns_log("READBACK MISMATCH %s", w->path); }
    free(w); return ok;
}

static void walk_rec(const char *base, const char *rel, ns_dir_cb cb, void *user)
{
    char full[2048];
    snprintf(full, sizeof full, "%s%s%s", base, *rel ? "/" : "", rel);
    DIR *d = opendir(full);
    if (!d) return;
    struct dirent *e;
    while ((e = readdir(d))) {
        if (e->d_name[0] == '.') continue;
        char r[1536]; snprintf(r, sizeof r, "%s%s%s", rel, *rel ? "/" : "", e->d_name);
        char p[2048]; snprintf(p, sizeof p, "%s/%s", base, r);
        struct stat st;
        if (stat(p, &st) != 0) continue;
        bool is_dir = S_ISDIR(st.st_mode);
        cb(r, is_dir, user);
        if (is_dir) walk_rec(base, r, cb, user);
    }
    closedir(d);
}
bool ns_fs_walk(const char *dir, ns_dir_cb cb, void *user)
{
    struct stat st;
    if (stat(dir, &st) != 0 || !S_ISDIR(st.st_mode)) return false;
    walk_rec(dir, "", cb, user);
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

#ifndef NS_SIM
void *ns_mem_alloc(uint32_t n) { return malloc(n ? n : 1); }
void *ns_mem_realloc(void *p, uint32_t n) { return realloc(p, n ? n : 1); }
void  ns_mem_free(void *p) { free(p); }
void *ns_art_arena_grab(uint32_t n) { return malloc(n); }
void  ns_art_arena_release(void *p) { free(p); }
#endif

int64_t ns_time_now(void) { return (int64_t)time(NULL); }

int64_t ns_fs_mtime(const char *path)
{
    struct stat st;
    return stat(path, &st) == 0 ? (int64_t)st.st_mtime : 0;
}

#ifndef NS_SIM
uint32_t ns_heap_free_kb(void) { return 0; }
#endif

#ifndef NS_SIM
bool ns_sqlite_setup(uint32_t n) { (void)n; return true; }
void ns_sqlite_teardown(void) {}
#endif

#include <sys/time.h>
uint32_t ns_time_ms(void) { struct timeval tv; gettimeofday(&tv, NULL); return (uint32_t)(tv.tv_sec * 1000 + tv.tv_usec / 1000); }
