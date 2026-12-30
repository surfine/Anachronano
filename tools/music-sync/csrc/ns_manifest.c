/* ns_manifest.c — see ns_manifest.h */
#include "ns_manifest.h"
#include "ns.h"
#include "ns_fs.h"
#include <string.h>

#define MANIFEST_MAGIC 0x464e4d4eu   /* 'NMNF' */
typedef struct { const char *root; const char *sub; ns_manifest *m; } walk_ctx;

static uint32_t fnv(uint32_t h, const void *p, uint32_t n) { const uint8_t *b = p; while (n--) { h ^= *b++; h *= 16777619u; } return h; }
static bool is_audio(const char *name)
{
    static const char *ext[] = {".mp3", ".m4a", ".m4b", ".aac", ".mp4", ".wav", ".aif", ".aiff"};
    const char *b = strrchr(name, '/'); b = b ? b + 1 : name;
    if (b[0] == '.') return false;
    for (size_t i = 0; i < sizeof ext / sizeof ext[0]; i++) if (ns_ends_with_ci(name, ext[i])) return true;
    return false;
}
void ns_manifest_add(ns_manifest *m, const char *sub, const char *rel, uint32_t size)
{
    /* order-independent: sum of per-file hashes, so directory iteration order can't matter */
    uint32_t h = fnv(2166136261u, sub, (uint32_t)strlen(sub));
    h = fnv(h, rel, (uint32_t)strlen(rel) + 1);
    h = fnv(h, &size, sizeof size);
    m->magic = MANIFEST_MAGIC;
    m->hash += h; m->count++; m->size_lo += size;
}
static void cb(const char *rel, bool is_dir, void *user)
{
    walk_ctx *c = user;
    if (is_dir || !is_audio(rel)) return;
    char path[NS_MAX_PATH];
    ns_strlcpy(path, c->root, sizeof path); strncat(path, "/", sizeof path - strlen(path) - 1);
    strncat(path, c->sub, sizeof path - strlen(path) - 1); strncat(path, "/", sizeof path - strlen(path) - 1);
    strncat(path, rel, sizeof path - strlen(path) - 1);
    ns_manifest_add(c->m, c->sub, rel, ns_fs_size(path));
}
void ns_manifest_compute(const char *root, ns_manifest *m)
{
    memset(m, 0, sizeof *m);
    m->magic = MANIFEST_MAGIC;
    static const char *subs[] = { "iPod_Control/Music", "Music", "Audiobooks" };
    for (int i = 0; i < 3; i++) {
        char p[NS_MAX_PATH]; ns_strlcpy(p, root, sizeof p); strncat(p, "/", sizeof p - strlen(p) - 1); strncat(p, subs[i], sizeof p - strlen(p) - 1);
        walk_ctx c = { root, subs[i], m };
        ns_fs_walk(p, cb, &c);
    }
}
static void mpath(const char *root, char *p, size_t cap) { ns_strlcpy(p, root, cap); strncat(p, "/Apps/Data/NanoSync/manifest.bin", cap - strlen(p) - 1); }
bool ns_manifest_load(const char *root, ns_manifest *m)
{
    char p[NS_MAX_PATH]; mpath(root, p, sizeof p);
    ns_file *f = ns_fs_open(p);
    if (!f) return false;
    bool ok = ns_fs_read(f, m, sizeof *m) == sizeof *m && m->magic == MANIFEST_MAGIC;
    ns_fs_close(f);
    return ok;
}
bool ns_manifest_save(const char *root, const ns_manifest *m)
{
    char d[NS_MAX_PATH]; ns_strlcpy(d, root, sizeof d); strncat(d, "/Apps/Data/NanoSync", sizeof d - strlen(d) - 1);
    ns_fs_mkdir(d);
    char p[NS_MAX_PATH]; mpath(root, p, sizeof p);
    return ns_fs_write(p, m, sizeof *m);
}
bool ns_manifest_equal(const ns_manifest *a, const ns_manifest *b)
{
    return a->magic == b->magic && a->hash == b->hash && a->count == b->count && a->size_lo == b->size_lo;
}
