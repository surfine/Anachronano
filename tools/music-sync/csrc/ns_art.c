/* ns_art.c — covers -> RGB565 thumbnails + ArtworkDB, mirroring nanoart.py byte for byte.
 *
 * JPEG covers (baseline or progressive) go through ns_jpeg, which decodes straight to a reduced
 * scale (>= 240 px on the long side) and needs ~1.3 MB for an 800x800 cover. PNG covers go
 * through stb_image with a pixel cap. Every decode allocates from one arena grabbed up front
 * (before anything else can fragment the heap) and reset after each cover. */
#include "ns_art.h"
#include "ns.h"
#include "ns_fs.h"
#include <string.h>
#include <stdlib.h>

#include "ns_jpeg.h"
#include "ns_png.h"
void *ns_art_arena_grab(uint32_t n);
void  ns_art_arena_release(void *p);
/* ---- decode arena: one big block grabbed up front, bump-allocated per cover. stb's frees are
 * no-ops; the arena is reset after each cover. Falls back to the general heap when absent. */
static uint8_t *s_arena; static uint32_t s_arena_size, s_arena_off;
static void *arena_alloc(uint32_t n)
{
    if (!s_arena) { uint32_t *h = ns_mem_alloc(n + 16); if (!h) return NULL; h[0] = n; return h + 4; }
    uint32_t off = (s_arena_off + 15) & ~15u;
    if (off + 16 + n > s_arena_size) { ns_log("  decode arena full (%u KB + %u KB)", off >> 10, n >> 10); return NULL; }
    uint32_t *h = (uint32_t *)(s_arena + off); h[0] = n; s_arena_off = off + 16 + n;
    return h + 4;
}
static void arena_free(void *p)
{
    if (!p) return;
    if (s_arena && (uint8_t *)p >= s_arena && (uint8_t *)p < s_arena + s_arena_size) return;
    ns_mem_free((uint32_t *)p - 4);
}
static void *arena_realloc(void *p, uint32_t n)
{
    void *q = arena_alloc(n);
    if (q && p) { uint32_t old = ((uint32_t *)p)[-4]; memcpy(q, p, old < n ? old : n); arena_free(p); }
    return q;
}
#define STB_IMAGE_IMPLEMENTATION
#define STBI_ONLY_PNG
#define STBI_NO_STDIO
#define STBI_NO_HDR
#define STBI_NO_LINEAR
#define STBI_NO_THREAD_LOCALS
#define STBI_ASSERT(x)
#define STBI_MALLOC(n) arena_alloc((uint32_t)(n))
#define STBI_REALLOC(p, n) arena_realloc(p, (uint32_t)(n))
#define STBI_FREE(p) arena_free(p)
#include "stb_image.h"

#ifndef NS_ART_MID
#define NS_ART_MID 320
#endif
#ifndef NS_ART_PNG_MAX_PIXELS
#define NS_ART_PNG_MAX_PIXELS (640 * 640)
#endif
#define FIRST_ID 100

static const struct { int fmt, size, stride; } FORMATS[4] = { {1010, 240, 240}, {1013, 50, 50}, {1015, 58, 58}, {1016, 57, 58} };

/* ---------------------------------------------------------------- intermediate image */
typedef struct {
    int w, h;                 /* intermediate dims */
    int sw, sh;               /* source dims */
    uint16_t *sum;            /* w*h*3 */
    uint16_t *cnt;            /* w*h */
    uint8_t  *rgb;            /* w*h*3, finished */
    bool      rgb_in_arena;   /* rgb came from the decode arena: don't free it */
} mid_t;

static bool mid_init(mid_t *m, int sw, int sh)
{
    if (sw <= 0 || sh <= 0 || sw > 4000 || sh > 4000) return false;
    m->sw = sw; m->sh = sh;
    if (sw > NS_ART_MID || sh > NS_ART_MID) {
        int big = sw > sh ? sw : sh;
        m->w = (sw * NS_ART_MID + big / 2) / big; m->h = (sh * NS_ART_MID + big / 2) / big;
        if (m->w < 1) m->w = 1; if (m->h < 1) m->h = 1;
    } else { m->w = sw; m->h = sh; }
    /* from the decode arena (the general heap is fragmented by the time covers are decoded) */
    m->sum = arena_alloc((uint32_t)(m->w * m->h * 3 * 2)); m->cnt = arena_alloc((uint32_t)(m->w * m->h * 2)); m->rgb = NULL;
    m->rgb_in_arena = s_arena != NULL;
    if (!m->sum || !m->cnt) return false;
    memset(m->sum, 0, (size_t)m->w * m->h * 6); memset(m->cnt, 0, (size_t)m->w * m->h * 2);
    return true;
}
static inline void mid_px(mid_t *m, int x, int y, uint8_t r, uint8_t g, uint8_t b)
{
    int dx = (int)((int64_t)x * m->w / m->sw), dy = (int)((int64_t)y * m->h / m->sh);
    if (dx >= m->w) dx = m->w - 1; if (dy >= m->h) dy = m->h - 1;
    int i = dy * m->w + dx;
    m->sum[3*i] += r; m->sum[3*i+1] += g; m->sum[3*i+2] += b; m->cnt[i]++;
}
static bool mid_finish(mid_t *m)
{
    m->rgb = arena_alloc((uint32_t)(m->w * m->h * 3));
    if (!m->rgb) return false;
    for (int i = 0; i < m->w * m->h; i++) {
        int c = m->cnt[i] ? m->cnt[i] : 1;
        m->rgb[3*i] = (uint8_t)(m->sum[3*i] / c); m->rgb[3*i+1] = (uint8_t)(m->sum[3*i+1] / c); m->rgb[3*i+2] = (uint8_t)(m->sum[3*i+2] / c);
    }
    if (!m->rgb_in_arena) { arena_free(m->sum); arena_free(m->cnt); }
    m->sum = NULL; m->cnt = NULL;
    return true;
}
static void mid_free(mid_t *m)
{
    if (!m->rgb_in_arena) { if (m->sum) arena_free(m->sum); if (m->cnt) arena_free(m->cnt); if (m->rgb) arena_free(m->rgb); }
    memset(m, 0, sizeof *m);
}

/* ---- JPEG: reduced-scale decode straight into the arena */
static void *arena_alloc_quiet(uint32_t n) { return arena_alloc(n); }
static bool decode_jpeg(const uint8_t *data, uint32_t len, mid_t *m)
{
    uint8_t *rgb = NULL; int w = 0, h = 0, sc = 0;
    uint32_t budget = s_arena ? s_arena_size - s_arena_off - 64 * 1024 : 16u << 20;
    if (!ns_jpeg_decode(data, len, 240, budget, arena_alloc_quiet, &rgb, &w, &h, &sc)) return false;
    m->w = w; m->h = h; m->sw = w; m->sh = h; m->rgb = rgb; m->rgb_in_arena = s_arena != NULL;
    return true;
}
/* ---- PNG: streamed row by row into the box-filter accumulator */
static void png_row(void *user, int y, const uint8_t *rgb)
{
    mid_t *m = user;
    for (int x = 0; x < m->sw; x++) mid_px(m, x, y, rgb[3 * x], rgb[3 * x + 1], rgb[3 * x + 2]);
}
static bool decode_png(const uint8_t *data, uint32_t len, mid_t *m)
{
    int w, h;
    if (!ns_png_info(data, len, &w, &h) || !mid_init(m, w, h)) return false;
    if (!ns_png_decode(data, len, arena_alloc_quiet, png_row, m)) return false;
    return mid_finish(m);
}
static bool decode_stb(const uint8_t *data, uint32_t len, mid_t *m)
{
    int w = 0, h = 0, comp = 0;
    if (!stbi_info_from_memory(data, (int)len, &w, &h, &comp)) return false;
    if ((int64_t)w * h > NS_ART_PNG_MAX_PIXELS) return false;
    uint8_t *px = stbi_load_from_memory(data, (int)len, &w, &h, &comp, 3);
    if (!px) return false;
    bool ok = mid_init(m, w, h);
    if (ok) {
        for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) { const uint8_t *q = px + 3 * (y * w + x); mid_px(m, x, y, q[0], q[1], q[2]); }
        ok = mid_finish(m);
    }
    stbi_image_free(px);
    return ok;
}

/* ---- thumbs: fit into size x size on black, rows padded to stride px, RGB565 LE */
static void make_thumb(const mid_t *m, int size, int stride, uint8_t *out, int *nh, int *nw, int *vpad, int *hpad)
{
    int big = m->w > m->h ? m->w : m->h;
    int w = (m->w * size + big / 2) / big, h = (m->h * size + big / 2) / big;
    if (w < 1) w = 1; if (h < 1) h = 1;
    int x0 = (size - w) / 2, y0 = (size - h) / 2;
    memset(out, 0, (size_t)stride * size * 2);
    for (int y = 0; y < h; y++) {
        int sy0 = y * m->h / h, sy1 = (y + 1) * m->h / h; if (sy1 <= sy0) sy1 = sy0 + 1; if (sy1 > m->h) sy1 = m->h;
        for (int x = 0; x < w; x++) {
            int sx0 = x * m->w / w, sx1 = (x + 1) * m->w / w; if (sx1 <= sx0) sx1 = sx0 + 1; if (sx1 > m->w) sx1 = m->w;
            uint32_t r = 0, g = 0, b = 0, n = 0;
            for (int sy = sy0; sy < sy1; sy++) for (int sx = sx0; sx < sx1; sx++) { const uint8_t *q = m->rgb + 3 * (sy * m->w + sx); r += q[0]; g += q[1]; b += q[2]; n++; }
            r /= n; g /= n; b /= n;
            uint16_t v = (uint16_t)(((r >> 3) << 11) | ((g >> 2) << 5) | (b >> 3));
            int o = 2 * ((y0 + y) * stride + x0 + x);
            out[o] = (uint8_t)v; out[o + 1] = (uint8_t)(v >> 8);
        }
    }
    *nh = h; *nw = w; *vpad = y0; *hpad = x0;
}

/* ---------------------------------------------------------------- ArtworkDB */
typedef ns_thumb thumbinfo;   /* size: 1010's 115200 doesn't fit u16, the writer special-cases it */
typedef struct { int64_t song; uint32_t src_size; int id; thumbinfo t[4]; } imginfo;
typedef struct { int64_t album; int id; } albmap;

static char s_artdir[NS_MAX_PATH];
/* Thumbnails live in numbered sets F10xx_<seg>.ithmb, seg 1..9 (one digit keeps every mhod name
 * the same length). A sync references unchanged thumbnails where they are and writes only new
 * ones into a fresh set; the builder compacts everything into one set when old sets are
 * mostly dead space. */
static ns_wfile *s_big, *s_tmp;         /* new set: F1010 stream + temp stream for the 3 small thumbs */
static int s_new_seg, s_nnew;           /* images written into the new set */
static bool s_streams_open;
static ns_file *s_old[10][4];           /* read handles into existing sets (copies when compacting) */
static uint32_t s_offsets[4];
#define SMALL_BYTES (50 * 50 * 2 + 58 * 58 * 2 + 58 * 57 * 2)   /* 18340: one cover's small thumbs */
void ns_art_seg_path(char *p, const char *dir, int fmt, int seg)
{
    char num[8], g[8]; ns_itoa(num, fmt); ns_itoa(g, seg);
    ns_strlcpy(p, dir, NS_MAX_PATH); strcat(p, "/F"); strcat(p, num); strcat(p, "_"); strcat(p, g); strcat(p, ".ithmb");
}
static void fmt_path(char *p, int fmt) { ns_art_seg_path(p, s_artdir, fmt, s_new_seg); }
static char s_tmp_path[NS_MAX_PATH];
static const char *tmp_path(void) { return s_tmp_path; }
static imginfo *s_images; static int s_nimg;
static albmap *s_albums; static int s_nalb;
static uint8_t *s_thumbbuf;              /* 240*240*2 */

static void put32(uint8_t *p, uint32_t v) { p[0] = (uint8_t)v; p[1] = (uint8_t)(v >> 8); p[2] = (uint8_t)(v >> 16); p[3] = (uint8_t)(v >> 24); }
static void put16(uint8_t *p, uint16_t v) { p[0] = (uint8_t)v; p[1] = (uint8_t)(v >> 8); }
static void put64(uint8_t *p, int64_t v) { put32(p, (uint32_t)(uint64_t)v); put32(p + 4, (uint32_t)((uint64_t)v >> 32)); }

#define MHOD3_LEN(fname_chars) (24 + 12 + 2 * (fname_chars))
#define MHNI_LEN  (76 + MHOD3_LEN(14))         /* 140 */
#define MHOD2_LEN (24 + MHNI_LEN)              /* 164 */
#define MHOD6_LEN 120
#define MHII_LEN  (152 + 4 * MHOD2_LEN + MHOD6_LEN)   /* 928 */

static uint8_t *w_mhod3(uint8_t *p, const char *s)
{
    size_t n = strlen(s);
    memset(p, 0, MHOD3_LEN(n)); memcpy(p, "mhod", 4); put32(p + 4, 24); put32(p + 8, (uint32_t)MHOD3_LEN(n)); put16(p + 12, 3);
    put32(p + 24, (uint32_t)(2 * n)); put32(p + 28, 2); put32(p + 32, 0);
    for (size_t i = 0; i < n; i++) put16(p + 36 + 2 * i, (uint8_t)s[i]);
    return p + MHOD3_LEN(n);
}
static uint8_t *w_mhni(uint8_t *p, const thumbinfo *t)
{
    char fname[32];
    { char num[8], g[8]; ns_itoa(num, t->fmt); ns_itoa(g, t->seg); strcpy(fname, ":F"); strcat(fname, num); strcat(fname, "_"); strcat(fname, g); strcat(fname, ".ithmb"); }
    memset(p, 0, 76); memcpy(p, "mhni", 4); put32(p + 4, 76); put32(p + 8, MHNI_LEN); put32(p + 12, 1); put32(p + 16, (uint32_t)t->fmt);
    uint32_t sz = t->fmt == 1010 ? 115200u : t->size;
    put32(p + 20, t->off); put32(p + 24, sz); put16(p + 28, t->vpad); put16(p + 30, t->hpad);
    put16(p + 32, t->h); put16(p + 34, t->w); put32(p + 36, 0); put32(p + 40, sz);
    return w_mhod3(p + 76, fname);
}
static uint8_t *w_mhod2(uint8_t *p, const thumbinfo *t)
{
    memset(p, 0, 24); memcpy(p, "mhod", 4); put32(p + 4, 24); put32(p + 8, MHOD2_LEN); put16(p + 12, 2);
    return w_mhni(p + 24, t);
}
static uint8_t *w_mhod6(uint8_t *p)
{
    memset(p, 0, MHOD6_LEN); memcpy(p, "mhod", 4); put32(p + 4, 24); put32(p + 8, MHOD6_LEN); put16(p + 12, 6);
    memcpy(p + 24, "mhaf", 4); put32(p + 28, 0x60); put32(p + 32, 0x3c);
    return p + MHOD6_LEN;
}
static uint8_t *w_mhii(uint8_t *p, const imginfo *im)
{
    memset(p, 0, 152); memcpy(p, "mhii", 4); put32(p + 4, 152); put32(p + 8, MHII_LEN); put32(p + 12, 5); put32(p + 16, (uint32_t)im->id);
    put64(p + 20, im->song); put32(p + 48, im->src_size);
    put32(p + 56, 1); put32(p + 60, 1);
    static const uint8_t nan[8] = { 0, 0, 0, 0, 0, 0, 0xf8, 0x7f };
    memcpy(p + 72, nan, 8); memcpy(p + 80, nan, 8);
    p += 152;
    for (int i = 0; i < 4; i++) p = w_mhod2(p, &im->t[i]);
    return w_mhod6(p);
}

void ns_art_begin(const char *artdir, int new_seg)
{
    ns_strlcpy(s_artdir, artdir, sizeof s_artdir);
    s_new_seg = new_seg; s_nnew = 0; s_streams_open = false; s_big = s_tmp = NULL;
    memset(s_old, 0, sizeof s_old);
    ns_fs_mkdir(artdir);
    s_images = ns_mem_alloc(NS_MAX_ALBUMS * sizeof *s_images); s_nimg = 0;
    s_albums = ns_mem_alloc(NS_MAX_ALBUMS * sizeof *s_albums); s_nalb = 0;
    if (!s_images || !s_albums) ns_log("art tables alloc failed");
    s_thumbbuf = ns_mem_alloc(240 * 240 * 2);
    for (int i = 0; i < 4; i++) s_offsets[i] = 0;
    s_arena_off = 0;
    ns_strlcpy(s_tmp_path, s_artdir, sizeof s_tmp_path); strcat(s_tmp_path, "/thumbs.tmp");
}
static bool open_new_set(void)                   /* lazily: a sync with no new covers writes no files */
{
    if (s_streams_open) return s_big && s_tmp;
    s_streams_open = true;
    char p[NS_MAX_PATH]; fmt_path(p, 1010);
    s_big = ns_fs_wopen(p); if (!s_big) ns_log("art: open failed %s", p);
    s_tmp = ns_fs_wopen(tmp_path()); if (!s_tmp) ns_log("art: open failed %s", tmp_path());
    return s_big && s_tmp;
}
static void grab_arena(void)
{
    for (uint32_t want = 4u << 20; want >= (1u << 20) && !s_arena; want -= 512u << 10) { s_arena = ns_art_arena_grab(want); if (s_arena) s_arena_size = want; }
}
int ns_art_lookup(int64_t album_pid)
{
    for (int i = 0; s_albums && i < s_nalb; i++) if (s_albums[i].album == album_pid) return s_albums[i].id;
    return -1;
}
void ns_art_remember(int64_t album_pid, int id)
{
    if (s_albums && s_nalb < NS_MAX_ALBUMS) { s_albums[s_nalb].album = album_pid; s_albums[s_nalb].id = id; s_nalb++; }
}
int ns_art_add(int64_t album_pid, int64_t song_pid, const void *cover, uint32_t len)
{
    (void)album_pid;
    if (!s_images || s_nimg >= NS_MAX_ALBUMS || !s_thumbbuf || !open_new_set()) return 0;
    grab_arena();
    const uint8_t *d = cover;
    mid_t m; memset(&m, 0, sizeof m);
    bool ok = false;
    s_arena_off = 0;                                     /* fresh arena for every cover */
    bool is_jpeg = len > 3 && d[0] == 0xFF && d[1] == 0xD8;
    if (is_jpeg) ok = decode_jpeg(d, len, &m);
    else {
        ok = decode_png(d, len, &m);                       /* streaming, any size */
        if (!ok) { mid_free(&m); s_arena_off = 0; ok = decode_stb(d, len, &m); }   /* interlaced etc., size-capped */
    }
    if (!ok) { mid_free(&m); ns_log("  decode failed (%u bytes, %s)", len, is_jpeg ? "jpeg" : "other"); return 0; }
    imginfo *im = &s_images[s_nimg];
    im->id = FIRST_ID + s_nimg; im->song = song_pid; im->src_size = len;
    bool wrote = true;
    for (int i = 0; i < 4; i++) {
        int size = FORMATS[i].size, stride = FORMATS[i].stride, bytes = stride * size * 2;
        thumbinfo *t = &im->t[i];
        int th, tw, tv, tp; make_thumb(&m, size, stride, s_thumbbuf, &th, &tw, &tv, &tp); t->h = (uint16_t)th; t->w = (uint16_t)tw; t->vpad = (uint16_t)tv; t->hpad = (uint16_t)tp;
        t->fmt = (uint16_t)FORMATS[i].fmt; t->off = s_offsets[i]; t->size = (uint16_t)(bytes > 65535 ? 0 : bytes); t->seg = (uint8_t)s_new_seg;
        ns_wfile *w = (i == 0) ? s_big : s_tmp;
        if (!ns_fs_wappend(w, s_thumbbuf, (uint32_t)bytes)) { ns_log("  thumb write failed (%d)", FORMATS[i].fmt); wrote = false; break; }
        s_offsets[i] += (uint32_t)bytes;
    }
    mid_free(&m);
    if (!wrote) return 0;
    s_nimg++; s_nnew++;
    return im->id;
}
/* compaction: copy existing thumbnails into the new set */
int ns_art_add_copy(int64_t album_pid, int64_t song_pid, uint32_t cover_len, const ns_thumb old[4])
{
    (void)album_pid;
    if (!s_images || s_nimg >= NS_MAX_ALBUMS || !s_thumbbuf || !open_new_set()) return 0;
    imginfo *im = &s_images[s_nimg];
    for (int i = 0; i < 4; i++) {
        int bytes = FORMATS[i].stride * FORMATS[i].size * 2, seg = old[i].seg;
        if (seg < 1 || seg > 9 || old[i].fmt != FORMATS[i].fmt) return 0;
        if (!s_old[seg][i]) { char p[NS_MAX_PATH]; ns_art_seg_path(p, s_artdir, FORMATS[i].fmt, seg); s_old[seg][i] = ns_fs_open(p); }
        if (!s_old[seg][i] || !ns_fs_seek(s_old[seg][i], old[i].off) ||
            ns_fs_read(s_old[seg][i], s_thumbbuf, (uint32_t)bytes) != (uint32_t)bytes) return 0;   /* caller decodes instead */
        ns_wfile *w = (i == 0) ? s_big : s_tmp;
        if (!ns_fs_wappend(w, s_thumbbuf, (uint32_t)bytes)) { ns_log("  thumb write failed (%d)", FORMATS[i].fmt); return 0; }
        im->t[i] = old[i];
        im->t[i].off = s_offsets[i]; im->t[i].seg = (uint8_t)s_new_seg;
        s_offsets[i] += (uint32_t)bytes;
    }
    im->id = FIRST_ID + s_nimg; im->song = song_pid; im->src_size = cover_len;
    s_nimg++; s_nnew++;
    return im->id;
}
/* incremental: keep an existing thumbnail exactly where it is */
int ns_art_add_ref(int64_t album_pid, int64_t song_pid, uint32_t cover_len, const ns_thumb old[4])
{
    (void)album_pid;
    if (!s_images || s_nimg >= NS_MAX_ALBUMS) return 0;
    for (int i = 0; i < 4; i++) if (old[i].seg < 1 || old[i].seg > 9 || old[i].fmt != FORMATS[i].fmt) return 0;
    imginfo *im = &s_images[s_nimg];
    for (int i = 0; i < 4; i++) im->t[i] = old[i];
    im->id = FIRST_ID + s_nimg; im->song = song_pid; im->src_size = cover_len;
    s_nimg++;
    return im->id;
}
uint32_t ns_art_used_mask(void)
{
    uint32_t m = 0;
    for (int i = 0; i < s_nimg; i++) m |= 1u << s_images[i].t[0].seg;
    return m;
}
void ns_art_remove_unused(const char *artdir, uint32_t keep_mask)
{
    for (int seg = 1; seg <= 9; seg++) {
        if (keep_mask & (1u << seg)) continue;
        for (int i = 0; i < 4; i++) { char p[NS_MAX_PATH]; ns_art_seg_path(p, artdir, FORMATS[i].fmt, seg); if (ns_fs_exists(p)) ns_fs_remove(p); }
    }
}
int ns_art_image_count(void) { return s_images ? s_nimg : 0; }
void ns_art_image(int i, int64_t *song, uint32_t *cover_len, const ns_thumb **thumbs)
{
    *song = s_images[i].song; *cover_len = s_images[i].src_size; *thumbs = s_images[i].t;
}
void ns_art_remove_seg(const char *artdir, int seg)
{
    for (int i = 0; i < 4; i++) { char p[NS_MAX_PATH]; ns_art_seg_path(p, artdir, FORMATS[i].fmt, seg); if (ns_fs_exists(p)) ns_fs_remove(p); }
}
void ns_art_release(void)
{
    if (s_arena) { ns_art_arena_release(s_arena); s_arena = NULL; s_arena_size = 0; }
    if (s_images) ns_mem_free(s_images);
    if (s_albums) ns_mem_free(s_albums);
    if (s_thumbbuf) ns_mem_free(s_thumbbuf);
    s_images = NULL; s_albums = NULL; s_thumbbuf = NULL; s_nimg = s_nalb = 0;
}
int ns_art_end(void)
{
    for (int g = 0; g < 10; g++) for (int i = 0; i < 4; i++) if (s_old[g][i]) { ns_fs_close(s_old[g][i]); s_old[g][i] = NULL; }
    if (s_big) ns_fs_wclose(s_big);
    if (s_tmp) ns_fs_wclose(s_tmp);
    s_big = s_tmp = NULL;
    /* fan the new set's temp stream out into its three small ithmb files */
    for (int i = 1; i < 4 && s_nnew; i++) {
        char p[NS_MAX_PATH]; fmt_path(p, FORMATS[i].fmt);
        int bytes = FORMATS[i].stride * FORMATS[i].size * 2;
        ns_file *r = ns_fs_open(tmp_path()); ns_wfile *w = ns_fs_wopen(p);
        if (!r || !w) { ns_log("art: fan-out open failed (%d)", FORMATS[i].fmt); if (r) ns_fs_close(r); if (w) ns_fs_wclose(w); continue; }
        for (int k = 0; k < s_nnew; k++) {
            uint32_t skip_before = (uint32_t)(i == 1 ? 0 : i == 2 ? 5000 : 5000 + 6728), skip_after = (uint32_t)SMALL_BYTES - skip_before - (uint32_t)bytes;
            if (!ns_fs_skip(r, skip_before) || ns_fs_read(r, s_thumbbuf, (uint32_t)bytes) != (uint32_t)bytes || !ns_fs_wappend(w, s_thumbbuf, (uint32_t)bytes) || !ns_fs_skip(r, skip_after)) { ns_log("art: fan-out failed (%d)", FORMATS[i].fmt); break; }
        }
        ns_fs_close(r); ns_fs_wclose(w);
    }
    if (s_streams_open) ns_fs_remove(tmp_path());
    if (s_streams_open && !s_nnew) ns_art_remove_seg(s_artdir, s_new_seg);
    if (s_arena) { ns_art_arena_release(s_arena); s_arena = NULL; s_arena_size = 0; }
    return s_nimg;
}

/* the index the firmware reads; written only once the library itself was written */
bool ns_art_write_db(void)
{
    uint32_t mhli = 92 + (uint32_t)s_nimg * MHII_LEN, mhsd1 = 96 + mhli, mhsd2 = 96 + 92, mhlf = 92 + 4 * 124, mhsd3 = 96 + mhlf;
    uint32_t total = 132 + mhsd1 + mhsd2 + mhsd3;
    uint8_t *db = ns_mem_alloc(total); if (!db) return false;
    memset(db, 0, total);
    uint8_t *p = db;
    memcpy(p, "mhfd", 4); put32(p + 4, 132); put32(p + 8, total); put32(p + 12, 0); put32(p + 16, 6); put32(p + 20, 3); put32(p + 24, 0); put32(p + 28, (uint32_t)(FIRST_ID + s_nimg));
    static const uint8_t ids1[16] = { 0xa3,0x40,0x6e,0x74,0x48,0x3a,0x64,0x7e,0x8d,0xab,0x7a,0x63,0x2a,0x62,0x3b,0x52 };
    static const uint8_t ids2[8] = { 0xb8,0x99,0x6e,0xef,0xb7,0xee,0x60,0xe8 };
    memcpy(p + 32, ids1, 16); put32(p + 48, 1); memcpy(p + 60, ids2, 8);
    p += 132;
    memcpy(p, "mhsd", 4); put32(p + 4, 96); put32(p + 8, mhsd1); put32(p + 12, 1); p += 96;
    memcpy(p, "mhli", 4); put32(p + 4, 92); put32(p + 8, (uint32_t)s_nimg); p += 92;
    for (int i = 0; i < s_nimg; i++) p = w_mhii(p, &s_images[i]);
    memcpy(p, "mhsd", 4); put32(p + 4, 96); put32(p + 8, mhsd2); put32(p + 12, 2); p += 96;
    memcpy(p, "mhla", 4); put32(p + 4, 92); put32(p + 8, 0); p += 92;
    memcpy(p, "mhsd", 4); put32(p + 4, 96); put32(p + 8, mhsd3); put32(p + 12, 3); p += 96;
    memcpy(p, "mhlf", 4); put32(p + 4, 92); put32(p + 8, 4); p += 92;
    for (int i = 0; i < 4; i++) { memcpy(p, "mhif", 4); put32(p + 4, 124); put32(p + 8, 124); put32(p + 12, 0); put32(p + 16, (uint32_t)FORMATS[i].fmt); put32(p + 20, (uint32_t)(FORMATS[i].stride * FORMATS[i].size * 2)); p += 124; }
    char path[NS_MAX_PATH]; ns_strlcpy(path, s_artdir, sizeof path); strcat(path, "/ArtworkDB");
    bool ok = ns_fs_write(path, db, total);
    ns_mem_free(db);
    return ok;
}
