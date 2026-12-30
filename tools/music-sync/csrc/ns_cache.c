/* ns_cache.c — see ns_cache.h */
#include "ns_cache.h"
#include "ns_fs.h"
#include <string.h>
#include <stdlib.h>

#define CACHE_MAGIC 0x3443534eu        /* 'NSC4': images carry their thumbnail set */
#define CACHE_MAX   (8u << 20)

static void cache_path(const char *root, char *p, size_t cap)
{
    ns_strlcpy(p, root, cap); strncat(p, "/Apps/Data/NanoSync/cache.bin", cap - strlen(p) - 1);
}

/* ---- reading: a bounds-checked cursor over the file */
typedef struct { uint8_t *p; uint32_t len, pos; bool bad; } rd;
static uint32_t r32(rd *r) { if (r->pos + 4 > r->len) { r->bad = true; return 0; } uint32_t v; memcpy(&v, r->p + r->pos, 4); r->pos += 4; return v; }
static int64_t r64(rd *r) { uint32_t lo = r32(r), hi = r32(r); return (int64_t)((uint64_t)hi << 32 | lo); }
static const char *rstr(rd *r)
{
    if (r->pos + 2 > r->len) { r->bad = true; return ""; }
    uint16_t n; memcpy(&n, r->p + r->pos, 2); r->pos += 2;
    if (r->pos + n + 1u > r->len || r->p[r->pos + n] != 0) { r->bad = true; return ""; }
    const char *s = (const char *)r->p + r->pos; r->pos += n + 1u;
    return s;
}
static int cmp_pid(const void *a, const void *b)
{
    int64_t x = ((const ns_cache_track *)a)->pid, y = ((const ns_cache_track *)b)->pid;
    return x < y ? -1 : x > y;
}

bool ns_cache_load(const char *root, ns_cache *c)
{
    memset(c, 0, sizeof *c);
    char p[NS_MAX_PATH]; cache_path(root, p, sizeof p);
    uint32_t len = 0;
    uint8_t *buf = ns_fs_read_all(p, &len, CACHE_MAX);
    if (!buf) return false;
    rd r = { buf, len, 0, false };
    if (r32(&r) != CACHE_MAGIC) { ns_mem_free(buf); return false; }
    int gen = (int)r32(&r), nt = (int)r32(&r), ni = (int)r32(&r);
    if (r.bad || nt < 0 || nt > NS_MAX_TRACKS || ni < 0 || ni > NS_MAX_ALBUMS || gen < 0 || gen > 9) { ns_mem_free(buf); return false; }
    c->tracks = nt ? ns_mem_alloc((uint32_t)nt * sizeof *c->tracks) : NULL;
    c->images = ni ? ns_mem_alloc((uint32_t)ni * sizeof *c->images) : NULL;
    if ((nt && !c->tracks) || (ni && !c->images)) goto fail;
    for (int i = 0; i < nt && !r.bad; i++) {
        ns_cache_track *t = &c->tracks[i];
        t->pid = r64(&r); t->size = r32(&r); t->cover_off = r32(&r); t->cover_len = r32(&r);
        t->track = (int32_t)r32(&r); t->track_count = (int32_t)r32(&r); t->disc = (int32_t)r32(&r); t->disc_count = (int32_t)r32(&r);
        t->year = (int32_t)r32(&r); t->compilation = (int32_t)r32(&r); t->fmt = (int32_t)r32(&r); t->channels = (int32_t)r32(&r);
        t->bitrate = (int32_t)r32(&r); t->ms = r32(&r); t->samplerate = r32(&r);
        t->rel = rstr(&r); t->title = rstr(&r); t->artist = rstr(&r); t->album_artist = rstr(&r);
        t->album = rstr(&r); t->composer = rstr(&r); t->genre = rstr(&r);
    }
    for (int i = 0; i < ni && !r.bad; i++) {
        ns_cache_image *im = &c->images[i];
        im->song = r64(&r); im->cover_len = r32(&r); im->file_size = r32(&r);
        uint32_t seg = r32(&r);
        for (int k = 0; k < 4; k++) {
            ns_thumb *th = &im->t[k];
            th->off = r32(&r);
            uint32_t a = r32(&r), b = r32(&r), d = r32(&r);
            th->fmt = (uint16_t)(a >> 16); th->size = (uint16_t)a;
            th->vpad = (uint16_t)(b >> 16); th->hpad = (uint16_t)b;
            th->h = (uint16_t)(d >> 16); th->w = (uint16_t)d; th->seg = (uint8_t)seg;
        }
        if (seg < 1 || seg > 9) r.bad = true;
    }
    if (r.bad) goto fail;
    if (nt) qsort(c->tracks, (size_t)nt, sizeof *c->tracks, cmp_pid);
    c->buf = buf; c->gen = gen; c->ntracks = nt; c->nimages = ni;
    return true;
fail:
    if (c->tracks) ns_mem_free(c->tracks);
    if (c->images) ns_mem_free(c->images);
    ns_mem_free(buf);
    memset(c, 0, sizeof *c);
    return false;
}

const ns_cache_track *ns_cache_find_track(const ns_cache *c, int64_t pid)
{
    int lo = 0, hi = c->ntracks - 1;
    while (lo <= hi) {
        int mid = (lo + hi) / 2;
        int64_t v = c->tracks[mid].pid;
        if (v == pid) return &c->tracks[mid];
        if (v < pid) lo = mid + 1; else hi = mid - 1;
    }
    return NULL;
}
const ns_cache_image *ns_cache_find_image(const ns_cache *c, int64_t song, uint32_t cover_len, uint32_t file_size)
{
    for (int i = 0; i < c->nimages; i++)
        if (c->images[i].song == song && c->images[i].cover_len == cover_len && c->images[i].file_size == file_size) return &c->images[i];
    return NULL;
}
void ns_cache_free(ns_cache *c)
{
    if (c->tracks) ns_mem_free(c->tracks);
    if (c->images) ns_mem_free(c->images);
    if (c->buf) ns_mem_free(c->buf);
    memset(c, 0, sizeof *c);
}

/* ---- writing: buffered appends to a stream */
typedef struct { ns_wfile *w; uint8_t buf[4096]; uint32_t n; bool bad; } wr;
static void wflush(wr *o) { if (o->n && !ns_fs_wappend(o->w, o->buf, o->n)) o->bad = true; o->n = 0; }
static void wbytes(wr *o, const void *p, uint32_t n)
{
    const uint8_t *b = p;
    while (n) { uint32_t k = sizeof o->buf - o->n; if (k > n) k = n; memcpy(o->buf + o->n, b, k); o->n += k; b += k; n -= k; if (o->n == sizeof o->buf) wflush(o); }
}
static void w32(wr *o, uint32_t v) { wbytes(o, &v, 4); }
static void w64(wr *o, int64_t v) { w32(o, (uint32_t)(uint64_t)v); w32(o, (uint32_t)((uint64_t)v >> 32)); }
static void wstr(wr *o, const char *s)
{
    size_t n = s ? strlen(s) : 0; if (n > 65535) n = 65535;
    uint16_t l = (uint16_t)n; wbytes(o, &l, 2); if (n) wbytes(o, s, (uint32_t)n); uint8_t z = 0; wbytes(o, &z, 1);
}

bool ns_cache_save(const char *root, int gen, const ns_track *tracks, int nt)
{
    char p[NS_MAX_PATH]; cache_path(root, p, sizeof p);
    wr *o = ns_mem_alloc(sizeof *o);
    if (!o) return false;
    o->n = 0; o->bad = false;
    o->w = ns_fs_wopen(p);
    if (!o->w) { ns_mem_free(o); return false; }
    int ni = ns_art_image_count();
    w32(o, CACHE_MAGIC); w32(o, (uint32_t)gen); w32(o, (uint32_t)nt); w32(o, (uint32_t)ni);
    for (int i = 0; i < nt; i++) {
        const ns_track *t = &tracks[i];
        w64(o, t->pid); w32(o, t->size); w32(o, t->cover_off); w32(o, t->cover_len);
        w32(o, (uint32_t)t->track); w32(o, (uint32_t)t->track_count); w32(o, (uint32_t)t->disc); w32(o, (uint32_t)t->disc_count);
        w32(o, (uint32_t)t->year); w32(o, (uint32_t)t->compilation); w32(o, (uint32_t)t->fmt); w32(o, (uint32_t)t->channels);
        w32(o, (uint32_t)t->bitrate); w32(o, (uint32_t)t->ms); w32(o, (uint32_t)t->samplerate);
        wstr(o, t->rel); wstr(o, t->title); wstr(o, t->artist); wstr(o, t->album_artist);
        wstr(o, t->album); wstr(o, t->composer); wstr(o, t->genre);
    }
    for (int i = 0; i < ni; i++) {
        int64_t song; uint32_t cover_len; const ns_thumb *th;
        ns_art_image(i, &song, &cover_len, &th);
        uint32_t fsz = 0;
        for (int k = 0; k < nt; k++) if (tracks[k].pid == song) { fsz = tracks[k].size; break; }
        w64(o, song); w32(o, cover_len); w32(o, fsz); w32(o, th[0].seg);
        for (int k = 0; k < 4; k++) {
            w32(o, th[k].off);
            w32(o, (uint32_t)th[k].fmt << 16 | th[k].size);
            w32(o, (uint32_t)th[k].vpad << 16 | th[k].hpad);
            w32(o, (uint32_t)th[k].h << 16 | th[k].w);
        }
    }
    wflush(o);
    bool ok = ns_fs_wclose(o->w) && !o->bad;
    ns_mem_free(o);
    return ok;
}
