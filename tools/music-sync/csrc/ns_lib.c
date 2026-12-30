/* ns_lib.c — scan the volume, build the five .itdb files in memory with SQLite,
 * sign Locations.itdb, write everything out. A line-for-line port of nanodb.py's
 * build(), so both tools produce the same library for the same folder. */
#include "ns.h"
#include "ns_fs.h"
#include "ns_tags.h"
#include "ns_lib.h"
#include "ns_art.h"
#include "ns_cache.h"
#include "ns_manifest.h"
#include "ns_playlist.h"
#include "ns_schema.h"
#include "ns_sha1.h"
#include "calcHashAB.h"
#include "sqlite3.h"
#include <string.h>
#include <stdlib.h>

/* ---------------------------------------------------------------- string pool */
#define POOL_SLOTS 16384
#define CHUNK_BYTES (64u * 1024u)
static const char **s_pool;     /* hash set of interned strings */
static char **s_chunks; static int s_nchunks; static uint32_t s_chunk_left; static char *s_chunk_ptr;
static uint32_t str_hash(const char *s) { uint32_t h = 2166136261u; while (*s) { h ^= (uint8_t)*s++; h *= 16777619u; } return h; }
static char *pool_bytes(uint32_t n)
{
    if (n > s_chunk_left) {
        if (s_nchunks >= 256) return NULL;
        char *c = ns_mem_alloc(CHUNK_BYTES);
        if (!c) return NULL;
        s_chunks[s_nchunks++] = c; s_chunk_ptr = c; s_chunk_left = CHUNK_BYTES;
    }
    char *r = s_chunk_ptr; s_chunk_ptr += n; s_chunk_left -= n;
    return r;
}
static bool pool_init(void)
{
    s_pool = ns_mem_alloc(POOL_SLOTS * sizeof *s_pool);
    s_chunks = ns_mem_alloc(256 * sizeof *s_chunks);
    if (!s_pool || !s_chunks) return false;
    memset(s_pool, 0, POOL_SLOTS * sizeof *s_pool);
    s_nchunks = 0; s_chunk_left = 0; s_chunk_ptr = NULL;
    return true;
}
static void pool_free(void)
{
    for (int i = 0; i < s_nchunks; i++) ns_mem_free(s_chunks[i]);
    if (s_chunks) ns_mem_free(s_chunks);
    if (s_pool) ns_mem_free((void *)s_pool);
    s_pool = NULL; s_chunks = NULL; s_nchunks = 0; s_chunk_left = 0;
}
static const char *intern(const char *s)
{
    uint32_t i = str_hash(s) & (POOL_SLOTS - 1);
    for (;;) {
        if (!s_pool[i]) {
            size_t n = strlen(s) + 1; char *c = pool_bytes((uint32_t)n);
            if (!c) return "";
            memcpy(c, s, n);
            s_pool[i] = c; return c;
        }
        if (!strcmp(s_pool[i], s)) return s_pool[i];
        i = (i + 1) & (POOL_SLOTS - 1);
    }
}
static const char *intern_key(const char *s) { char k[NS_MAX_STR]; ns_sort_key(s, k, sizeof k); return intern(k); }

void (*ns_progress_cb)(int phase, int i, int n);
static void progress(int phase, int i, int n) { if (ns_progress_cb) ns_progress_cb(phase, i, n); }

/* ---------------------------------------------------------------- scanning */
typedef struct { const char *root; const char *sub; int base; bool audiobook; ns_track *tracks; int n; int *order;
                 const ns_cache *cache; int reused, read; ns_manifest man; } scan_ctx;

static void meta_from_cache(ns_meta *m, const ns_cache_track *ct)
{
    memset(m, 0, sizeof *m);
    ns_strlcpy(m->title, ct->title, sizeof m->title); ns_strlcpy(m->artist, ct->artist, sizeof m->artist);
    ns_strlcpy(m->album_artist, ct->album_artist, sizeof m->album_artist); ns_strlcpy(m->album, ct->album, sizeof m->album);
    ns_strlcpy(m->composer, ct->composer, sizeof m->composer); ns_strlcpy(m->genre, ct->genre, sizeof m->genre);
    m->track = ct->track; m->track_count = ct->track_count; m->disc = ct->disc; m->disc_count = ct->disc_count;
    m->year = ct->year; m->compilation = ct->compilation; m->fmt = ct->fmt; m->channels = ct->channels;
    m->bitrate = ct->bitrate; m->ms = ct->ms; m->samplerate = ct->samplerate;
    m->cover_off = ct->cover_off; m->cover_len = ct->cover_len;
}

/* common non-audio files in music folders: never worth opening to sniff */
static bool is_known_other(const char *name)
{
    static const char *ext[] = {".jpg", ".jpeg", ".png", ".gif", ".bmp", ".txt", ".nfo", ".cue", ".log", ".m3u", ".m3u8", ".pdf", ".db", ".ini", ".url", ".sfv", ".md5", ".lrc"};
    for (size_t i = 0; i < sizeof ext / sizeof ext[0]; i++) if (ns_ends_with_ci(name, ext[i])) return true;
    return false;
}
static bool is_audio(const char *name)
{
    static const char *ext[] = {".mp3", ".m4a", ".m4b", ".aac", ".mp4", ".wav", ".aif", ".aiff"};
    const char *b = strrchr(name, '/'); b = b ? b + 1 : name;
    if (b[0] == '.') return false;
    for (size_t i = 0; i < sizeof ext / sizeof ext[0]; i++) if (ns_ends_with_ci(name, ext[i])) return true;
    return false;
}

static void stem_defaults(ns_meta *m, const char *rel, const char *folder_default)
{
    char tmp[NS_MAX_STR];
    const char *b = strrchr(rel, '/'); b = b ? b + 1 : rel;
    if (!m->title[0]) {
        ns_strlcpy(tmp, b, sizeof tmp);
        char *dot = strrchr(tmp, '.'); if (dot) *dot = 0;
        ns_strlcpy(m->title, tmp, sizeof m->title);
    }
    if (!m->album[0]) {
        const char *slash = strrchr(rel, '/');
        if (slash) {
            size_t n = (size_t)(slash - rel); const char *start = rel;
            for (const char *p = rel; p < slash; p++) if (*p == '/') start = p + 1;
            n = (size_t)(slash - start); if (n >= sizeof tmp) n = sizeof tmp - 1;
            memcpy(tmp, start, n); tmp[n] = 0;
            ns_strlcpy(m->album, tmp, sizeof m->album);
        } else ns_strlcpy(m->album, folder_default, sizeof m->album);
    }
    if (!m->artist[0]) ns_strlcpy(m->artist, m->album_artist[0] ? m->album_artist : "Unknown Artist", sizeof m->artist);
    if (!m->album_artist[0]) ns_strlcpy(m->album_artist, m->artist, sizeof m->album_artist);
}

/* pass 1: list the files (path, size) and fingerprint them; nothing is opened */
static void walk_cb(const char *rel, bool is_dir, void *user)
{
    scan_ctx *c = user;
    if (is_dir || c->n >= NS_MAX_TRACKS) return;
    char path[NS_MAX_PATH];
    ns_strlcpy(path, c->root, sizeof path); strncat(path, "/", sizeof path - strlen(path) - 1);
    strncat(path, c->sub, sizeof path - strlen(path) - 1); strncat(path, "/", sizeof path - strlen(path) - 1);
    strncat(path, rel, sizeof path - strlen(path) - 1);
    if (!is_audio(rel)) {
        /* The firmware's folder listing garbles long names with accents/CJK/emoji (each 13-char
         * piece of the long name is placed as if it were 13 bytes), which can eat the ".mp3".
         * The garbled name still opens, so keep any file that is audio by content. */
        const char *b = strrchr(rel, '/'); b = b ? b + 1 : rel;
        if (b[0] == '.' || is_known_other(b) || ns_tags_sniff(path) == NS_SNIFF_NONE) return;
        ns_log("  kept by content (name garbled by the firmware): %s", rel);
    }
    uint32_t size = ns_fs_size(path);
    ns_manifest_add(&c->man, c->sub, rel, size);
    if (!size) { ns_log("  skip %s", rel); return; }
    ns_track *t = &c->tracks[c->n];
    memset(t, 0, sizeof *t);
    t->rel = intern(rel); t->path = intern(path); t->base = c->base; t->audiobook = c->audiobook; t->size = size;
    char b[16]; ns_itoa(b, c->base);
    t->pid = ns_pid("item", b, rel);
    c->n++;
    progress(0, c->n, 0);
}
/* pass 2: metadata from the cache (same path + size) or from the file's tags */
static bool fill_track(scan_ctx *c, ns_track *t)
{
    ns_meta m;
    const ns_cache_track *ct = c->cache ? ns_cache_find_track(c->cache, t->pid) : NULL;
    if (ct && ct->size == t->size && !strcmp(ct->rel, t->rel)) { meta_from_cache(&m, ct); c->reused++; }
    else {
        if (!ns_tags_read(t->path, t->size, &m)) { ns_log("  skip %s", t->rel); return false; }
        stem_defaults(&m, t->rel, t->audiobook ? "Audiobooks" : "Music");
        c->read++;
    }
    int64_t mt = ns_fs_mtime(t->path); t->mtime_cf = mt ? (int32_t)(mt - NS_CF_EPOCH) : (int32_t)(ns_time_now() - NS_CF_EPOCH);
    t->title = intern(m.title); t->artist = intern(m.artist); t->album_artist = intern(m.album_artist); t->album = intern(m.album);
    t->composer = intern(m.composer); t->genre = intern(m.genre);
    t->k_title = intern_key(m.title); t->k_artist = intern_key(m.artist); t->k_album_artist = intern_key(m.album_artist); t->k_album = intern_key(m.album);
    t->track = m.track; t->track_count = m.track_count; t->disc = m.disc ? m.disc : 1; t->disc_count = m.disc_count; t->year = m.year; t->compilation = m.compilation;
    t->ms = (double)(int64_t)m.ms; t->bitrate = m.bitrate; t->samplerate = m.samplerate > 0 ? m.samplerate : 44100; t->channels = m.channels; t->fmt = m.fmt;
    t->cover_off = m.cover_off; t->cover_len = m.cover_len;
    return true;
}

static int cmp_tracks(const void *a, const void *b)
{
    const ns_track *x = a, *y = b; int r;
    if (x->audiobook != y->audiobook) return x->audiobook - y->audiobook;
    if ((r = strcmp(x->k_album_artist, y->k_album_artist))) return r;
    if ((r = strcmp(x->k_album, y->k_album))) return r;
    if (x->disc != y->disc) return x->disc - y->disc;
    if (x->track != y->track) return x->track - y->track;
    if ((r = strcmp(x->k_title, y->k_title))) return r;
    return x->physical - y->physical;
}

/* ---------------------------------------------------------------- ranks (value -> rank*100) */
typedef struct { const char *key, *val; } kv;
static int cmp_kv(const void *a, const void *b)
{
    const kv *x = a, *y = b; int r = strcmp(x->key, y->key);
    return r ? r : strcmp(x->val, y->val);
}
typedef struct { kv *items; int n; } rankmap;
static void rank_add(rankmap *m, const char *val, const char *key)
{
    for (int i = 0; i < m->n; i++) if (m->items[i].val == val) return;      /* interned: pointer compare */
    m->items[m->n].key = key; m->items[m->n].val = val; m->n++;
}
static void rank_finish(rankmap *m) { qsort(m->items, (size_t)m->n, sizeof(kv), cmp_kv); }
static int rank_of(const rankmap *m, const char *val)
{
    for (int i = 0; i < m->n; i++) if (m->items[i].val == val) return (i + 1) * 100;
    return 0;
}
static int index_of(const rankmap *m, const char *val)     /* 1-based position, 0 if absent */
{
    for (int i = 0; i < m->n; i++) if (m->items[i].val == val) return i + 1;
    return 0;
}

/* ---------------------------------------------------------------- sqlite helpers */
static bool s_sql_failed;              /* any SQL error: write nothing more this run */
static bool ex(sqlite3 *db, const char *sql)
{
    char *err = NULL;
    if (sqlite3_exec(db, sql, NULL, NULL, &err) != SQLITE_OK) { ns_log("sql error: %s", err ? err : "?"); sqlite3_free(err); s_sql_failed = true; return false; }
    return true;
}
static sqlite3 *new_db(const char *schema, int page, int user_version)
{
    sqlite3 *db = NULL;
    if (sqlite3_open(":memory:", &db) != SQLITE_OK) return NULL;
    char sql[64];
    sqlite3_snprintf(sizeof sql, sql, "PRAGMA page_size=%d", page); ex(db, sql);
    ex(db, "PRAGMA auto_vacuum=FULL");
    ex(db, "PRAGMA journal_mode=OFF");
    if (!ex(db, schema)) { sqlite3_close(db); return NULL; }
    if (user_version) { sqlite3_snprintf(sizeof sql, sql, "PRAGMA user_version=%d", user_version); ex(db, sql); }
    ex(db, "BEGIN");
    return db;
}
static sqlite3_stmt *prep(sqlite3 *db, const char *sql);
/* Commit, then stream the database to `path` one page at a time (no second copy in memory).
 * If digests is set, also returns the SHA-1 of every page (= every 1024-byte block when the
 * page size is 1024), which is what Locations.itdb.cbk is built from. */
static uint32_t s_t_mark;
static bool save_db(sqlite3 *db, const char *path, uint8_t **digests, uint32_t *ndig)
{
    uint32_t t_build = ns_time_ms() - s_t_mark;
    if (s_sql_failed) { ns_log("not writing %s: earlier SQL error", path); return false; }
    ex(db, "COMMIT");
    if (s_sql_failed) { ns_log("not writing %s: commit failed", path); return false; }
    int npages = 0;
    sqlite3_stmt *c = prep(db, "PRAGMA page_count");
    if (c && sqlite3_step(c) == SQLITE_ROW) npages = sqlite3_column_int(c, 0);
    sqlite3_finalize(c);
    sqlite3_stmt *st = prep(db, "SELECT data FROM sqlite_dbpage('main') ORDER BY pgno");
    if (!st || npages <= 0) { sqlite3_finalize(st); ns_log("page read failed: %s", path); return false; }
    if (!digests) {                                   /* already identical on disk? (schema-only DBs never change) */
        uint32_t have = ns_fs_size(path), want = 0;
        ns_file *r = have ? ns_fs_open(path) : NULL;
        bool same = r != NULL;
        static uint8_t cmpbuf[4096];
        while (same && sqlite3_step(st) == SQLITE_ROW) {
            int n = sqlite3_column_bytes(st, 0);
            want += (uint32_t)n;
            if (n > (int)sizeof cmpbuf || ns_fs_read(r, cmpbuf, (uint32_t)n) != (uint32_t)n || memcmp(cmpbuf, sqlite3_column_blob(st, 0), (size_t)n)) same = false;
        }
        if (r) ns_fs_close(r);
        sqlite3_reset(st);
        if (same && want == have) {
            const char *b = strrchr(path, '/');
            ns_log("  %s: unchanged, not rewritten", b ? b + 1 : path);
            sqlite3_finalize(st); s_t_mark = ns_time_ms();
            return true;
        }
    }
    ns_wfile *w = ns_fs_wopen(path);
    if (!w) { sqlite3_finalize(st); ns_log("open failed: %s", path); return false; }
    uint8_t *dig = digests ? ns_mem_alloc((uint32_t)npages * 20u) : NULL;
    bool ok = !digests || dig;
    int i = 0;
    while (ok && sqlite3_step(st) == SQLITE_ROW) {
        const void *pg = sqlite3_column_blob(st, 0); int n = sqlite3_column_bytes(st, 0);
        if (!ns_fs_wappend(w, pg, (uint32_t)n)) { ok = false; break; }
        if (dig && i < npages) { if (n == 1024) ns_sha1_digest(pg, 1024, dig + 20 * i); else ok = false; }
        i++;
    }
    sqlite3_finalize(st);
    ok = ns_fs_wclose(w) && ok && i == npages;
    if (!ok) { ns_log("write failed: %s", path); if (dig) ns_mem_free(dig); return false; }
    if (digests) { *digests = dig; *ndig = (uint32_t)npages; }
    const char *b = strrchr(path, '/');
    ns_log("  %s: %d pages, build %u ms, write+verify %u ms", b ? b + 1 : path, npages, t_build, ns_time_ms() - s_t_mark - t_build);
    s_t_mark = ns_time_ms();
    return true;
}
static sqlite3_stmt *prep(sqlite3 *db, const char *sql)
{
    sqlite3_stmt *st = NULL;
    if (sqlite3_prepare_v2(db, sql, -1, &st, NULL) != SQLITE_OK) { ns_log("prepare failed: %s", sqlite3_errmsg(db)); s_sql_failed = true; }
    return st;
}
static bool step_reset(sqlite3_stmt *st)
{
    int rc = sqlite3_step(st);
    sqlite3_reset(st); sqlite3_clear_bindings(st);
    if (rc != SQLITE_DONE) { if (!s_sql_failed) ns_log("insert failed: %s", sqlite3_errmsg(sqlite3_db_handle(st))); s_sql_failed = true; return false; }
    return true;
}
#define BI(st, i, v)  sqlite3_bind_int(st, i, v)
#define BI64(st, i, v) sqlite3_bind_int64(st, i, v)
#define BD(st, i, v)  sqlite3_bind_double(st, i, v)
#define BT(st, i, v)  sqlite3_bind_text(st, i, v, -1, SQLITE_STATIC)
#define BTN(st, i, v) ((v) && (v)[0] ? sqlite3_bind_text(st, i, v, -1, SQLITE_STATIC) : sqlite3_bind_null(st, i))

/* ---------------------------------------------------------------- cbk */
/* The signature is keyed to the nano's FireWireGUID (its USB serial). Each nano can name its
 * own in <root>/Apps/Data/NanoSync/guid.txt (16 hex digits); without it, NS_GUID_HEX. */
static char s_guid[17] = NS_GUID_HEX;
static void load_guid(const char *root)
{
    char p[NS_MAX_PATH]; uint32_t len = 0;
    ns_strlcpy(p, root, sizeof p); strncat(p, "/Apps/Data/NanoSync/guid.txt", sizeof p - strlen(p) - 1);
    ns_strlcpy(s_guid, NS_GUID_HEX, sizeof s_guid);
    char *b = ns_fs_read_all(p, &len, 64);
    if (!b) return;
    int n = 0; char g[17];
    for (uint32_t i = 0; i < len && n < 16; i++) {
        char c = b[i];
        if ((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')) g[n++] = c;
        else if (c != ' ' && c != '\r' && c != '\n') break;
    }
    ns_mem_free(b);
    if (n == 16) { g[16] = 0; ns_strlcpy(s_guid, g, sizeof s_guid); }
    else ns_log("guid.txt ignored (need 16 hex digits)");
}
static void make_cbk(const uint8_t *digests, uint32_t nblk, uint8_t *out, uint32_t *out_len)
{
    memcpy(out + 77, digests, 20 * nblk);
    uint8_t final[20]; ns_sha1_digest(out + 77, 20 * nblk, final);
    uint8_t rnd[23]; uint8_t uuid[8];
    for (int i = 0; i < 8; i++) uuid[i] = (uint8_t)(ns_hexval(s_guid[2*i]) << 4 | ns_hexval(s_guid[2*i+1]));
    uint32_t seed = (uint32_t)ns_time_now() ^ (uint32_t)(uintptr_t)out ^ nblk;
    for (int i = 0; i < 23; i++) { seed = seed * 1103515245u + 12345u; rnd[i] = (uint8_t)(seed >> 16); }
    calcHashAB(out, final, uuid, rnd);
    memcpy(out + 57, final, 20);
    *out_len = 77 + 20 * nblk;
}

/* ---------------------------------------------------------------- build */
#define IMG_BYTES (240u * 240u * 2u + 50u * 50u * 2u + 58u * 58u * 2u + 58u * 57u * 2u)   /* 133540 per cover */
int ns_lib_build(const char *root, ns_lib_stats *stats) { return ns_lib_sync(root, stats, true); }

/* Find this track in the import table: by "Music/<rel>" first, then by file size (the nano's
 * firmware garbles long non-ASCII names when listing a folder, so the path from the walk can
 * differ from the real name the table was made with; sizes of whole audio files are as good as
 * unique). f = play_count, date_played, skip_count, date_skipped. Columns:
 * music_rel, itunes_path, play_count, date_played, skip_count, date_skipped[, size] */
static int64_t parse_i64(const char **q, const char *end)
{
    int64_t v = 0; bool neg = false;
    if (*q < end && **q == '-') { neg = true; (*q)++; }
    while (*q < end && **q >= '0' && **q <= '9') { v = v * 10 + (**q - '0'); (*q)++; }
    return neg ? -v : v;
}
static bool import_row(const char *line, const char *nl, int64_t f[4], int64_t *size)
{
    const char *tab = memchr(line, '\t', (size_t)(nl - line)); if (!tab) return false;
    const char *q = memchr(tab + 1, '\t', (size_t)(nl - tab - 1)); if (!q) return false;   /* skip itunes_path */
    for (int k = 0; k < 4; k++) { q++; f[k] = parse_i64(&q, nl); if (k < 3 && (q >= nl || *q != '\t')) return false; }
    *size = -1;
    if (q < nl && *q == '\t') { q++; *size = parse_i64(&q, nl); }
    return true;
}
static bool import_lookup(const char *buf, uint32_t len, const char *root, const char *path, uint32_t fsize, bool size_ok, int64_t f[4])
{
    size_t rl = strlen(root);
    const char *want = NULL; size_t wl = 0;
    if (!strncmp(path, root, rl) && path[rl] == '/' && !strncmp(path + rl + 1, "Music/", 6)) { want = path + rl + 7; wl = strlen(want); }
    const char *end = buf + len, *line = buf;
    int by_size = 0; int64_t sf[4] = {0};
    while (line < end) {
        const char *nl = memchr(line, '\n', (size_t)(end - line)); if (!nl) nl = end;
        const char *tab = memchr(line, '\t', (size_t)(nl - line));
        int64_t rf[4], rs;
        if (tab && import_row(line, nl, rf, &rs)) {
            if (want && (size_t)(tab - line) == wl && !memcmp(line, want, wl)) { memcpy(f, rf, sizeof rf); return true; }
            if (size_ok && rs > 0 && rs == (int64_t)fsize) { if (!by_size++) memcpy(sf, rf, sizeof sf); }
        }
        line = nl + 1;
    }
    if (by_size == 1) { memcpy(f, sf, sizeof sf); return true; }   /* only an unambiguous size match */
    return false;
}

/* playlists of this run (ns_playlist.c): listed with the files, matched once tracks are sorted */
static ns_playlist_files s_plfiles;
static ns_playlist *s_pls; static int s_npl;
static int *s_plent; static int s_nplent;
static void pl_release(void)
{
    if (s_pls) ns_mem_free(s_pls);
    if (s_plent) ns_mem_free(s_plent);
    s_pls = NULL; s_plent = NULL; s_npl = 0; s_nplent = 0;
}

int ns_lib_sync(const char *root, ns_lib_stats *stats, bool force)
{
    char itlp[NS_MAX_PATH], artdir[NS_MAX_PATH], p[NS_MAX_PATH];
    sqlite3_snprintf(sizeof itlp, itlp, "%s/iPod_Control/iTunes/iTunes Library.itlp", root);
    sqlite3_snprintf(sizeof artdir, artdir, "%s/iPod_Control/Artwork", root);
    load_guid(root);

    if (!pool_init()) { ns_log("out of memory (pool)"); pool_free(); return -1; }
    uint32_t t_start = ns_time_ms();
    ns_track *tracks = ns_mem_alloc(NS_MAX_TRACKS * sizeof *tracks);
    if (!tracks) { ns_log("out of memory"); pool_free(); return -1; }
    scan_ctx c; memset(&c, 0, sizeof c);
    c.root = root; c.tracks = tracks;
    static const struct { const char *sub; int base; bool ab; } roots[] = { {"iPod_Control/Music", 1, false}, {"Music", 2, false}, {"Audiobooks", 3, true} };
    for (size_t i = 0; i < 3; i++) {
        c.sub = roots[i].sub; c.base = roots[i].base; c.audiobook = roots[i].ab;
        sqlite3_snprintf(sizeof p, p, "%s/%s", root, roots[i].sub);
        ns_fs_walk(p, walk_cb, &c);
    }
    pl_release();
    ns_playlist_list(root, &s_plfiles, &c.man);              /* playlist edits change the fingerprint too */
    ns_manifest last;
    bool have_last = ns_manifest_load(root, &last);
    c.man.magic = NS_MANIFEST_MAGIC;
    ns_log("%u files listed in %u ms (%s)", c.man.count, ns_time_ms() - t_start,
           have_last ? (ns_manifest_equal(&c.man, &last) ? "unchanged" : "changed") : "no previous");
    if (!force && have_last && ns_manifest_equal(&c.man, &last)) { ns_mem_free(tracks); pool_free(); return NS_LIB_UNCHANGED; }

    ns_cache cache;
    bool have_cache = ns_cache_load(root, &cache);
    c.cache = have_cache ? &cache : NULL;
    int n = 0;
    for (int i = 0; i < c.n; i++) if (fill_track(&c, &tracks[i])) { if (n != i) tracks[n] = tracks[i]; n++; }
    if (have_cache) {
        ns_mem_free(cache.buf); cache.buf = NULL;
        if (cache.tracks) { ns_mem_free(cache.tracks); cache.tracks = NULL; cache.ntracks = 0; }
    }
    uint32_t t_scan = ns_time_ms();
    ns_log("%d tracks (%d read, %d from cache) in %u ms, %u KB free", n, c.read, c.reused, t_scan - t_start, ns_heap_free_kb());
    /* n == 0 (every song deleted) still writes a library: an empty one, so the old songs go */
    qsort(tracks, (size_t)n, sizeof *tracks, cmp_tracks);

    /* ids */
    for (int i = 0; i < n; i++) {
        ns_track *t = &tracks[i];
        t->physical = i;
        t->album_pid = ns_pid("album", t->compilation ? "" : t->album_artist, t->album);
        t->artist_pid = ns_pid("artist", t->album_artist, NULL);
    }
    /* ranks */
    kv *kvbuf = ns_mem_alloc((uint32_t)(8 * n + 1) * sizeof(kv));
    rankmap title_r = { kvbuf, 0 }, artist_r = { kvbuf + 2 * n, 0 }, album_r = { kvbuf + 4 * n, 0 }, genre_r = { kvbuf + 5 * n, 0 }, comp_r = { kvbuf + 6 * n, 0 }, ta_r = { kvbuf + 7 * n, 0 };
    for (int i = 0; i < n; i++) {
        ns_track *t = &tracks[i];
        rank_add(&title_r, t->title, t->k_title);
        rank_add(&artist_r, t->album_artist, t->k_album_artist); rank_add(&artist_r, t->artist, t->k_artist);
        rank_add(&album_r, t->album, t->k_album);
        if (t->genre[0]) rank_add(&genre_r, t->genre, intern_key(t->genre));
        if (t->composer[0]) rank_add(&comp_r, t->composer, intern_key(t->composer));
        rank_add(&ta_r, t->artist, t->k_artist);
    }
    rank_finish(&title_r); rank_finish(&artist_r); rank_finish(&album_r); rank_finish(&genre_r); rank_finish(&comp_r); rank_finish(&ta_r);
    int unknown_genre = genre_r.n + 1; bool need_unknown = false;
    for (int i = 0; i < n; i++) {
        ns_track *t = &tracks[i];
        t->genre_id = t->genre[0] ? index_of(&genre_r, t->genre) : unknown_genre;
        if (!t->genre[0]) need_unknown = true;
        t->composer_pid = t->composer[0] ? index_of(&comp_r, t->composer) + 1 : 1;
        t->ta_pid = index_of(&ta_r, t->artist);
    }
    int64_t now = ns_time_now() - NS_CF_EPOCH;

    /* ---- artwork: one cover per album (from its first track that has one), shared by its tracks.
     * Plan first: which albums keep their existing thumbnail (cache hit + its set still on disk),
     * which need decoding; then decide whether to compact all sets into one. */
    uint32_t cache_mask = 0;                              /* sets the live ArtworkDB uses */
    for (int i = 0; have_cache && i < cache.nimages; i++) cache_mask |= 1u << cache.images[i].t[0].seg;
    uint32_t present = 0;                                 /* sets whose F1010 file exists */
    for (int g = 1; g <= 9; g++) { ns_art_seg_path(p, artdir, 1010, g); if (ns_fs_exists(p)) present |= 1u << g; }
    const ns_cache_image **plan = ns_mem_alloc((uint32_t)(n + 1) * sizeof *plan);
    ns_track **plan_src = ns_mem_alloc((uint32_t)(n + 1) * sizeof *plan_src);
    if (!plan || !plan_src) { ns_log("out of memory (art plan)"); if (plan) ns_mem_free(plan); if (plan_src) ns_mem_free(plan_src); ns_mem_free(tracks); ns_cache_free(&cache); pool_free(); return -1; }
    uint64_t live = 0;
    for (int i = 0; i < n; i++) {
        plan[i] = NULL; plan_src[i] = NULL;
        bool first = true;
        for (int k = 0; k < i && first; k++) if (tracks[k].album_pid == tracks[i].album_pid) first = false;
        if (!first) continue;
        for (int k = i; k < n && !plan_src[i]; k++) if (tracks[k].album_pid == tracks[i].album_pid && tracks[k].cover_len) plan_src[i] = &tracks[k];
        if (!plan_src[i] || !have_cache) continue;
        const ns_cache_image *ci = ns_cache_find_image(&cache, plan_src[i]->pid, plan_src[i]->cover_len, plan_src[i]->size);
        if (ci && (present & (1u << ci->t[0].seg))) { plan[i] = ci; live += IMG_BYTES; }
    }
    uint64_t on_disk = 0;
    for (int g = 1; g <= 9; g++) if (cache_mask & (1u << g)) for (int f = 0; f < 4; f++) {
        static const int fmts[4] = { 1010, 1013, 1015, 1016 };
        ns_art_seg_path(p, artdir, fmts[f], g); on_disk += ns_fs_size(p);
    }
    int nsets = 0; for (int g = 1; g <= 9; g++) if (cache_mask & (1u << g)) nsets++;
    int new_seg = 0;
    for (int g = 1; g <= 9 && !new_seg; g++) if (!(cache_mask & (1u << g)) && !(have_cache ? 0 : (present & (1u << g)))) new_seg = g;
    if (!new_seg) for (int g = 1; g <= 9 && !new_seg; g++) if (!(cache_mask & (1u << g))) new_seg = g;   /* stale leftovers only */
    bool compact = !have_cache || nsets >= 6 || (on_disk && live * 2 < on_disk);
    ns_log("covers: %u KB live of %u KB in %d set(s); new set %d%s", (unsigned)(live >> 10), (unsigned)(on_disk >> 10), nsets, new_seg, compact ? ", compacting" : "");

    int covers = 0, copied = 0, albums_done = 0;
    ns_art_begin(artdir, new_seg);
    for (int i = 0; i < n; i++) {
        ns_track *t = &tracks[i];
        int id = ns_art_lookup(t->album_pid);
        if (id < 0) {                                   /* album not seen yet */
            id = 0;
            ns_track *src = plan_src[i];
            if (src) {
                if (plan[i]) { id = compact ? ns_art_add_copy(t->album_pid, src->pid, src->cover_len, plan[i]->t)
                                            : ns_art_add_ref(t->album_pid, src->pid, src->cover_len, plan[i]->t); if (id) copied++; }
                if (!id) {
                    uint32_t len = 0; void *cov = ns_tags_read_cover(src->path, src->cover_off, src->cover_len, &len);
                    if (cov) { id = ns_art_add(t->album_pid, src->pid, cov, len); ns_mem_free(cov); }
                    if (!id) ns_log("  no art: %s (%u@%u %s)", t->album, src->cover_len, src->cover_off, cov ? "decode" : "read");
                }
                if (id) covers++;
            }
            ns_art_remember(t->album_pid, id);
            progress(1, ++albums_done, 0);
        }
        t->art_id = id;
    }
    ns_mem_free(plan); ns_mem_free(plan_src);
    uint32_t t_art = ns_time_ms();
    ns_log("%d covers (%d reused) in %u ms", covers, copied, t_art - t_scan);
    uint32_t t_end = ns_time_ms();
    int art_written = ns_art_end();
    ns_log("  thumbnail files finished in %u ms", ns_time_ms() - t_end);
    ns_log("after art: %u KB free", ns_heap_free_kb());
    progress(2, 0, n);
    if (s_plfiles.n) {
        s_pls = ns_mem_alloc((uint32_t)s_plfiles.n * sizeof *s_pls);
        s_npl = s_pls ? ns_playlist_build(root, &s_plfiles, tracks, n, s_pls, &s_plent, &s_nplent) : -1;
        if (s_npl < 0) { ns_log("playlists skipped (out of memory)"); pl_release(); }
    }
    s_sql_failed = false;
    if (!ns_sqlite_setup((uint32_t)(n + s_nplent / 8))) { pl_release(); ns_art_remove_seg(artdir, new_seg); ns_mem_free(kvbuf); ns_mem_free(tracks); ns_art_release(); ns_cache_free(&cache); pool_free(); return -1; }

    s_t_mark = ns_time_ms();
    /* ---- Library.itdb */
    sqlite3 *L = new_db(NS_SQL_LIBRARY, 4096, 26);
    if (!L) { ns_log("sqlite: cannot create %s", "Library.itdb"); pl_release(); ns_sqlite_teardown(); ns_mem_free(kvbuf); ns_mem_free(tracks); ns_art_release(); ns_cache_free(&cache); pool_free(); return -1; }
    ex(L, NS_SQL_SEED_LIBRARY);
    ex(L, "delete from location_kind_map");
    ex(L, "insert into location_kind_map (id,kind) values (1,'Archivo de audio MPEG'),(2,'Archivo de audio AAC'),(3,'Archivo de audio')");
    {
        sqlite3_stmt *st = prep(L, "insert into db_info (pid,primary_container_pid,media_folder_url,audio_language,subtitle_language,genius_cuid,bib,rib) values (?,?,NULL,-1,-1,NULL,NULL,NULL)");
        BI64(st, 1, NS_DB_PID); BI64(st, 2, NS_LIBRARY_CONTAINER); step_reset(st); sqlite3_finalize(st);
    }
    {
        sqlite3_stmt *st = prep(L, "insert into composer (pid,name,name_order,sort_name,is_unknown,has_music) values (?,?,?,?,0,?)");
        for (int i = 0; i < comp_r.n; i++) {
            int music = 0; for (int k = 0; k < n && !music; k++) if (!tracks[k].audiobook && tracks[k].composer_pid == i + 2) music = 1;
            BI(st, 1, i + 2); BT(st, 2, comp_r.items[i].val); BI(st, 3, (i + 2) * 100); BT(st, 4, comp_r.items[i].val); BI(st, 5, music); step_reset(st);
        }
        sqlite3_finalize(st);
    }
    {
        sqlite3_stmt *st = prep(L, "insert into genre_map (id,genre,genre_order,is_unknown,has_music,artist_count_calc,album_count_calc,compilation_count_calc,album_artist_count_calc) values (?,?,?,?,?,?,?,?,?)");
        for (int g = 1; g <= genre_r.n + (need_unknown ? 1 : 0); g++) {
            int music = 0; for (int k = 0; k < n && !music; k++) if (!tracks[k].audiobook && tracks[k].genre_id == g) music = 1;
            bool unk = g > genre_r.n;
            /* counts over tracks with this genre */
            int64_t arts[256]; int na = 0; int64_t albs[256]; int nb = 0; int64_t calbs[256]; int nc = 0; const char *aas[256]; int nd = 0;
            for (int i = 0; i < n; i++) {
                ns_track *t = &tracks[i]; if (t->genre_id != g) continue;
                int k; for (k = 0; k < na; k++) if (arts[k] == t->artist_pid) break; if (k == na && na < 256) arts[na++] = t->artist_pid;
                for (k = 0; k < nb; k++) if (albs[k] == t->album_pid) break; if (k == nb && nb < 256) albs[nb++] = t->album_pid;
                if (t->compilation) { for (k = 0; k < nc; k++) if (calbs[k] == t->album_pid) break; if (k == nc && nc < 256) calbs[nc++] = t->album_pid; }
                for (k = 0; k < nd; k++) if (aas[k] == t->album_artist) break; if (k == nd && nd < 256) aas[nd++] = t->album_artist;
            }
            BI(st, 1, g); BT(st, 2, unk ? "Unknown Genre" : genre_r.items[g - 1].val);
            if (unk) BI64(st, 3, 4294967295LL); else BI(st, 3, g);
            BI(st, 4, unk ? 1 : 0); BI(st, 5, music); BI(st, 6, na); BI(st, 7, nb); BI(st, 8, nc); BI(st, 9, nd);
            step_reset(st);
        }
        sqlite3_finalize(st);
    }
    {
        sqlite3_stmt *st = prep(L, "insert into track_artist (pid,name,name_order,sort_name,has_songs,has_music_videos,has_non_compilation_tracks,is_unknown,album_count) values (?,?,?,?,?,0,?,0,?)");
        for (int a = 0; a < ta_r.n; a++) {
            const char *name = ta_r.items[a].val; int has_nc = 0, music = 0; int64_t albs[512]; int nb = 0;
            for (int i = 0; i < n; i++) if (tracks[i].artist == name) {
                if (!tracks[i].compilation) has_nc = 1;
                if (!tracks[i].audiobook) music = 1;
                if (tracks[i].audiobook) continue;                       /* music albums only */
                int k; for (k = 0; k < nb; k++) if (albs[k] == tracks[i].album_pid) break; if (k == nb && nb < 512) albs[nb++] = tracks[i].album_pid;
            }
            BI(st, 1, a + 1); BT(st, 2, name); BI(st, 3, rank_of(&artist_r, name)); BT(st, 4, name); BI(st, 5, music); BI(st, 6, has_nc); BI(st, 7, nb); step_reset(st);
        }
        sqlite3_finalize(st);
    }
    {
        sqlite3_stmt *sa = prep(L, "insert into artist (pid,kind,artwork_status,artwork_album_pid,name,name_order,sort_name,is_unknown,has_songs,has_music_videos,has_non_compilation_tracks,album_count) values (?,2,?,?,?,?,?,0,?,0,1,?)");
        sqlite3_stmt *sb = prep(L, "insert into album (pid,kind,artwork_status,artwork_item_pid,artist_pid,user_rating,name,name_order,all_compilations,feed_url,season_number,is_unknown,has_songs,has_music_videos,sort_order,artist_order,has_any_compilations,sort_name,artist_count_calc,has_movies,item_count,min_volume_normalization_energy) values (?,2,0,?,?,0,?,?,?,NULL,0,0,?,0,?,?,?,?,?,0,?,0)");
        for (int i = 0; i < n; i++) {
            ns_track *t = &tracks[i]; int j;
            for (j = 0; j < i; j++) if (tracks[j].artist_pid == t->artist_pid) break;
            if (j == i) {
                int64_t albs[512]; int nb = 0, music = 0;
                for (int k = 0; k < n; k++) if (tracks[k].artist_pid == t->artist_pid && !tracks[k].audiobook) music = 1;
                for (int k = 0; k < n; k++) if (tracks[k].artist_pid == t->artist_pid && !tracks[k].audiobook) { int q;   /* music albums only */ for (q = 0; q < nb; q++) if (albs[q] == tracks[k].album_pid) break; if (q == nb && nb < 512) albs[nb++] = tracks[k].album_pid; }
                /* the artist's picture: the cover of their first music album that has one */
                int64_t art_album = 0;
                for (int k = 0; k < n && !art_album; k++) if (tracks[k].artist_pid == t->artist_pid && !tracks[k].audiobook && tracks[k].art_id) art_album = tracks[k].album_pid;
                BI64(sa, 1, t->artist_pid); BI(sa, 2, art_album ? 1 : 0); BI64(sa, 3, art_album); BT(sa, 4, t->album_artist); BI(sa, 5, rank_of(&artist_r, t->album_artist)); BT(sa, 6, t->album_artist); BI(sa, 7, music); BI(sa, 8, nb); step_reset(sa);
            }
            for (j = 0; j < i; j++) if (tracks[j].album_pid == t->album_pid) break;
            if (j == i) {
                int items = 0, nart = 0, music = 0; const char *arts[256]; int64_t art_item = t->pid; bool have_art = false;
                for (int k = 0; k < n; k++) if (tracks[k].album_pid == t->album_pid) {
                    items++; if (!tracks[k].audiobook) music = 1;
                    int q; for (q = 0; q < nart; q++) if (arts[q] == tracks[k].artist) break; if (q == nart && nart < 256) arts[nart++] = tracks[k].artist;
                    if (!have_art && tracks[k].art_id && tracks[k].cover_len) { art_item = tracks[k].pid; have_art = true; }
                }
                BI64(sb, 1, t->album_pid); BI64(sb, 2, art_item); BI64(sb, 3, t->artist_pid); BT(sb, 4, t->album); BI(sb, 5, rank_of(&album_r, t->album));
                BI(sb, 6, t->compilation); BI(sb, 7, music); BI(sb, 8, rank_of(&album_r, t->album)); BI(sb, 9, rank_of(&artist_r, t->album_artist)); BI(sb, 10, t->compilation);
                BT(sb, 11, t->album); BI(sb, 12, nart); BI(sb, 13, items); step_reset(sb);
            }
        }
        sqlite3_finalize(sa); sqlite3_finalize(sb);
    }
    {
        sqlite3_stmt *si = prep(L,
            "insert into item (pid,revision_level,media_kind,is_song,is_audio_book,is_music_video,is_movie,is_tv_show,is_home_video,is_ringtone,is_tone,is_voice_memo,is_book,is_rental,is_itunes_u,is_digital_booklet,is_podcast,date_modified,year,content_rating,content_rating_level,is_compilation,is_user_disabled,remember_bookmark,exclude_from_shuffle,part_of_gapless_album,chosen_by_auto_fill,artwork_status,artwork_cache_id,start_time_ms,stop_time_ms,total_time_ms,total_burn_time_ms,track_number,track_count,disc_number,disc_count,bpm,relative_volume,eq_preset,radio_stream_status,genius_id,genre_id,category_id,album_pid,artist_pid,composer_pid,title,artist,album,album_artist,composer,sort_title,sort_artist,sort_album,sort_album_artist,sort_composer,title_order,artist_order,album_order,genre_order,composer_order,album_artist_order,album_by_artist_order,series_name_order,comment,grouping,description,description_long,collection_description,copyright,track_artist_pid,physical_order,has_lyrics,date_released) "
            "values (?1,NULL,?2,?3,?4,0,0,0,0,0,0,0,0,0,0,0,0,?5,?6,0,0,?7,0,?8,?9,0,0,?10,?11,0.0,0.0,?12,NULL,?13,?14,?15,?16,0,0,NULL,NULL,0,?17,0,?18,?19,?20,?21,?22,?23,?24,?25,?26,?27,?28,?29,?30,?31,?32,?33,?34,?35,?36,NULL,100,NULL,NULL,NULL,NULL,NULL,NULL,?37,?38,0,0)");
        sqlite3_stmt *sv = prep(L, "insert into avformat_info (item_pid,sub_id,audio_format,bit_rate,channels,sample_rate,duration,gapless_heuristic_info,gapless_encoding_delay,gapless_encoding_drain,gapless_last_frame_resynch,analysis_inhibit_flags,audio_fingerprint,volume_normalization_energy) values (?,0,?,?,?,?,?,0,0,0,0,0,0,0)");
        sqlite3_stmt *sc = prep(L, "insert into item_to_container (item_pid,container_pid,physical_order) values (?,?,?)");
        for (int i = 0; i < n; i++) {
            ns_track *t = &tracks[i];
            int ab = t->audiobook ? 1 : 0;
            BI64(si, 1, t->pid); BI(si, 2, ab ? 8 : 1); BI(si, 3, ab ? 0 : 1); BI(si, 4, ab); BI(si, 5, t->mtime_cf); BI(si, 6, t->year); BI(si, 7, t->compilation);
            BI(si, 8, ab); BI(si, 9, ab); BI(si, 10, t->art_id ? 1 : 0); BI(si, 11, t->art_id); BD(si, 12, t->ms);
            BI(si, 13, t->track); BI(si, 14, t->track_count); BI(si, 15, t->disc); BI(si, 16, t->disc_count); BI(si, 17, t->genre_id);
            BI64(si, 18, t->album_pid); BI64(si, 19, t->artist_pid); BI(si, 20, t->composer_pid);
            BT(si, 21, t->title); BT(si, 22, t->artist); BT(si, 23, t->album); BT(si, 24, t->album_artist); BTN(si, 25, t->composer);
            BT(si, 26, t->title); BT(si, 27, t->artist); BT(si, 28, t->album); BT(si, 29, t->album_artist); BTN(si, 30, t->composer);
            BI(si, 31, rank_of(&title_r, t->title)); BI(si, 32, rank_of(&artist_r, t->artist)); BI(si, 33, rank_of(&album_r, t->album));
            BI(si, 34, t->genre_id * 100); BI(si, 35, t->composer_pid * 100); BI(si, 36, rank_of(&artist_r, t->album_artist));
            BI(si, 37, t->ta_pid); BI(si, 38, t->physical);
            step_reset(si);
            BI64(sv, 1, t->pid); BI(sv, 2, t->fmt); BI(sv, 3, t->bitrate); BI(sv, 4, t->channels); BD(sv, 5, t->samplerate); BI64(sv, 6, (int64_t)(t->ms / 1000.0 * t->samplerate)); step_reset(sv);
            BI64(sc, 1, t->pid); BI64(sc, 2, NS_LIBRARY_CONTAINER); BI(sc, 3, t->physical); step_reset(sc);
            BI64(sc, 1, t->pid); BI64(sc, 2, NS_IPOD_CONTAINER); BI(sc, 3, t->physical); step_reset(sc);
        }
        sqlite3_finalize(si); sqlite3_finalize(sv); sqlite3_finalize(sc);
    }
    {
        int64_t total = 0; for (int i = 0; i < n; i++) total += tracks[i].size;
        sqlite3_stmt *st = prep(L, "update track_size_calc set size=? where kind='audio'"); BI64(st, 1, total); step_reset(st); sqlite3_finalize(st);
        st = prep(L, "update container set date_modified=? where pid in (?,?)"); BI64(st, 1, now); BI64(st, 2, NS_LIBRARY_CONTAINER); BI64(st, 3, NS_IPOD_CONTAINER); step_reset(st); sqlite3_finalize(st);
    }
    if (s_npl > 0) {
        /* user playlists: rows shaped like Apple's own "iPod" playlist (a plain, visible, non-smart
         * container under the root), items in file order */
        sqlite3_stmt *pc = prep(L, "insert or ignore into container (pid,distinguished_kind,date_created,date_modified,name,name_order,parent_pid,media_kinds,workout_template_id,is_hidden,smart_is_folder) values (?,0,?,?,?,0,0,1,0,0,0)");
        sqlite3_stmt *pi = prep(L, "insert into item_to_container (item_pid,container_pid,physical_order) values (?,?,?)");
        for (int k = 0; k < s_npl; k++) {
            ns_playlist *pl = &s_pls[k];
            BI64(pc, 1, pl->pid); BI(pc, 2, pl->date_cf); BI(pc, 3, pl->date_cf); BT(pc, 4, pl->name); step_reset(pc);
            for (int j = 0; j < pl->count; j++) { BI64(pi, 1, tracks[s_plent[pl->first + j]].pid); BI64(pi, 2, pl->pid); BI(pi, 3, j); step_reset(pi); }
        }
        sqlite3_finalize(pc); sqlite3_finalize(pi);
        /* name_order over all containers, like Apple's: the master playlist first, then by name */
        int64_t cpid[NS_MAX_PLAYLISTS + 16]; const char *ckey[NS_MAX_PLAYLISTS + 16]; int nc = 0;
        sqlite3_stmt *q = prep(L, "select pid,name from container where pid<>?"); BI64(q, 1, NS_LIBRARY_CONTAINER);
        while (q && sqlite3_step(q) == SQLITE_ROW && nc < NS_MAX_PLAYLISTS + 16) {
            const char *nm = (const char *)sqlite3_column_text(q, 1);
            cpid[nc] = sqlite3_column_int64(q, 0); ckey[nc] = intern_key(nm ? nm : ""); nc++;
        }
        sqlite3_finalize(q);
        for (int a = 1; a < nc; a++) for (int b = a; b > 0 && strcmp(ckey[b - 1], ckey[b]) > 0; b--) {
            int64_t tp = cpid[b]; cpid[b] = cpid[b - 1]; cpid[b - 1] = tp;
            const char *tk = ckey[b]; ckey[b] = ckey[b - 1]; ckey[b - 1] = tk;
        }
        sqlite3_stmt *u = prep(L, "update container set name_order=? where pid=?");
        for (int a = 0; a < nc; a++) { BI(u, 1, (a + 2) * 100); BI64(u, 2, cpid[a]); step_reset(u); }
        sqlite3_finalize(u);
        ns_log("  %d playlists, %d songs in them", s_npl, s_nplent);
    }
    ns_fs_mkdir(itlp);
    sqlite3_snprintf(sizeof p, p, "%s/Library.itdb", itlp);
    bool ok = save_db(L, p, NULL, NULL); sqlite3_close(L);

    /* ---- Locations.itdb + cbk */
    sqlite3 *Lo = new_db(NS_SQL_LOCATIONS, 1024, 0);
    if (!Lo) { ns_log("sqlite: cannot create %s", "Locations.itdb"); pl_release(); ns_sqlite_teardown(); ns_mem_free(kvbuf); ns_mem_free(tracks); ns_art_release(); ns_cache_free(&cache); pool_free(); return -1; }
    ex(Lo, NS_SQL_SEED_LOCATIONS);
    ex(Lo, "insert or ignore into base_location (id,path) values (2,'Music')");
    ex(Lo, "insert or ignore into base_location (id,path) values (3,'Audiobooks')");
    {
        sqlite3_stmt *st = prep(Lo, "insert into location (item_pid,sub_id,base_location_id,location_type,location,extension,kind_id,date_created,file_size,file_creator,file_type,num_dir_levels_file,num_dir_levels_lib) values (?,0,?,1179208773,?,1297101600,?,?,?,NULL,NULL,NULL,NULL)");
        for (int i = 0; i < n; i++) {
            ns_track *t = &tracks[i];
            BI64(st, 1, t->pid); BI(st, 2, t->base); BT(st, 3, t->rel); BI(st, 4, t->fmt == NS_FMT_MP3 ? 1 : t->fmt == NS_FMT_AAC ? 2 : 3); BI(st, 5, t->mtime_cf); BI64(st, 6, t->size);
            step_reset(st);
        }
        sqlite3_finalize(st);
    }
    uint8_t *dig = NULL; uint32_t ndig = 0;
    sqlite3_snprintf(sizeof p, p, "%s/Locations.itdb", itlp);
    ok = save_db(Lo, p, &dig, &ndig) && ok; sqlite3_close(Lo);
    if (dig) {
        uint8_t *cbk = ns_mem_alloc(77 + 20 * ndig); uint32_t cl = 0;
        if (cbk) {
            make_cbk(dig, ndig, cbk, &cl);
            sqlite3_snprintf(sizeof p, p, "%s/Locations.itdb.cbk", itlp);
            ok = ns_fs_write(p, cbk, cl) && ok;
            ns_mem_free(cbk);
        } else ok = false;
        ns_mem_free(dig);
    } else ok = false;

    /* ---- play counts imported from an old iTunes library, for songs with no history here yet:
     * <root>/Apps/Data/NanoSync/import_stats.tsv, header line then
     * music_rel \t itunes_path \t play_count \t date_played \t skip_count \t date_skipped
     * (music_rel is relative to the Music folder). */
    char *imp = NULL; uint32_t imp_len = 0; int imported = 0;
    {
        char ip[NS_MAX_PATH];
        sqlite3_snprintf(sizeof ip, ip, "%s/Apps/Data/NanoSync/import_stats.tsv", root);
        imp = ns_fs_read_all(ip, &imp_len, 1u << 20);
    }
    /* ---- Dynamic.itdb (stats carried over by pid from the old file) */
    sqlite3 *old = NULL; sqlite3_stmt *sel = NULL;
    sqlite3_snprintf(sizeof p, p, "%s/Dynamic.itdb", itlp);
    {
        uint32_t olen = 0; void *oimg = ns_fs_read_all(p, &olen, 8u << 20);
        if (oimg && sqlite3_open(":memory:", &old) == SQLITE_OK) {
            unsigned char *copy = sqlite3_malloc64(olen);
            if (copy) memcpy(copy, oimg, olen);
            if (copy && sqlite3_deserialize(old, "main", copy, olen, olen, SQLITE_DESERIALIZE_FREEONCLOSE | SQLITE_DESERIALIZE_READONLY) == SQLITE_OK)
                sel = prep(old, "select has_been_played,date_played,play_count_user,play_count_recent,date_skipped,skip_count_user,skip_count_recent,bookmark_time_ms,bookmark_time_ms_common,user_rating,user_rating_common,rental_expired,play_count_user_original,skip_count_user_original,genius_id,audio_language,subtitle_language,audio_track_id,subtitle_track_id from item_stats where item_pid=?");
        }
        if (oimg) ns_mem_free(oimg);
    }
    sqlite3 *D = new_db(NS_SQL_DYNAMIC, 1024, 0);
    if (!D) { ns_log("sqlite: cannot create %s", "Dynamic.itdb"); pl_release(); ns_sqlite_teardown(); ns_mem_free(kvbuf); ns_mem_free(tracks); ns_art_release(); ns_cache_free(&cache); pool_free(); return -1; }
    ex(D, NS_SQL_SEED_DYNAMIC);
    if (s_npl > 0) {
        sqlite3_stmt *st = prep(D, "insert or ignore into container_ui (container_pid,play_order,is_reversed,album_field_order,repeat_mode,shuffle_items,has_been_shuffled) values (?,1,0,1,0,0,0)");
        for (int k = 0; k < s_npl; k++) { BI64(st, 1, s_pls[k].pid); step_reset(st); }
        sqlite3_finalize(st);
    }
    {
        sqlite3_stmt *st = prep(D, "insert into item_stats (item_pid,has_been_played,date_played,play_count_user,play_count_recent,date_skipped,skip_count_user,skip_count_recent,bookmark_time_ms,bookmark_time_ms_common,user_rating,user_rating_common,rental_expired,play_count_user_original,skip_count_user_original,genius_id,audio_language,subtitle_language,audio_track_id,subtitle_track_id) values (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)");
        int carried = 0;
        for (int i = 0; i < n; i++) {
            ns_track *t = &tracks[i];
            BI64(st, 1, t->pid);
            bool have = false;
            bool size_ok = false;                       /* size match only for a size no other song has */
            if (imp) { size_ok = true; for (int k = 0; k < n && size_ok; k++) if (k != i && tracks[k].size == t->size) size_ok = false; }
            if (sel) {
                BI64(sel, 1, t->pid);
                if (sqlite3_step(sel) == SQLITE_ROW) {
                    for (int k = 0; k < 19; k++) sqlite3_bind_value(st, 2 + k, sqlite3_column_value(sel, k));
                    have = true; carried++;
                    /* never played here and never imported: the import can still fill it in */
                    int64_t f[4];
                    if (imp && sqlite3_column_int(sel, 0) == 0 && sqlite3_column_int64(sel, 2) == 0 &&
                        sqlite3_column_int64(sel, 5) == 0 && import_lookup(imp, imp_len, root, t->path, t->size, size_ok, f) && f[0] > 0) {
                        BI(st, 2, 1); BI64(st, 3, f[1]); BI64(st, 4, f[0]); BI64(st, 6, f[3]); BI64(st, 7, f[2]);
                        imported++;
                    }
                }
                sqlite3_reset(sel);
            }
            if (!have) {
                for (int k = 2; k <= 16; k++) BI(st, k, 0);
                BD(st, 9, 0.0); BD(st, 10, 0.0);
                for (int k = 17; k <= 20; k++) sqlite3_bind_null(st, k);
                int64_t f[4];
                if (imp && import_lookup(imp, imp_len, root, t->path, t->size, size_ok, f)) {
                    BI(st, 2, f[0] > 0); BI64(st, 3, f[1]); BI64(st, 4, f[0]); BI64(st, 6, f[3]); BI64(st, 7, f[2]);
                    imported++;
                }
            }
            step_reset(st);
        }
        sqlite3_finalize(st);
        if (stats) stats->carried = carried;
        if (imp) ns_log("  play counts imported for %d songs", imported);
    }
    if (imp) ns_mem_free(imp);
    if (sel) sqlite3_finalize(sel);
    if (old) sqlite3_close(old);
    ok = save_db(D, p, NULL, NULL) && ok; sqlite3_close(D);

    /* ---- Extras / Genius (schema only) */
    sqlite3 *E = new_db(NS_SQL_EXTRAS, 4096, 0); sqlite3_snprintf(sizeof p, p, "%s/Extras.itdb", itlp);
    if (E) { ok = save_db(E, p, NULL, NULL) && ok; sqlite3_close(E); } else ok = false;
    sqlite3 *G = new_db(NS_SQL_GENIUS, 4096, 2); sqlite3_snprintf(sizeof p, p, "%s/Genius.itdb", itlp);
    if (G) { ok = save_db(G, p, NULL, NULL) && ok; sqlite3_close(G); } else ok = false;

    ns_sqlite_teardown();
    uint32_t t_a = ns_time_ms();
    if (ok && !ns_art_write_db()) { ns_log("ArtworkDB write failed"); ok = false; }
    ns_log("  ArtworkDB %u ms", ns_time_ms() - t_a); t_a = ns_time_ms();
    if (ok) {
        if (!ns_cache_save(root, new_seg, tracks, n)) ns_log("cache save failed");
        if (!ns_manifest_save(root, &c.man)) ns_log("manifest save failed");
        ns_log("  cache + manifest %u ms", ns_time_ms() - t_a); t_a = ns_time_ms();
        ns_art_remove_unused(artdir, ns_art_used_mask());             /* sets no longer referenced */
        ns_log("  unused thumbnail sets removed %u ms", ns_time_ms() - t_a);
    } else if (!(cache_mask & (1u << new_seg))) ns_art_remove_seg(artdir, new_seg);   /* keep the old, consistent sets */
    ns_art_release();
    ns_cache_free(&cache);
    ns_log("database + cache in %u ms (total %u ms)", ns_time_ms() - t_art, ns_time_ms() - t_start);
    if (stats) { stats->tracks = n; stats->covers = art_written; }
    pl_release();
    ns_mem_free(kvbuf); ns_mem_free(tracks); pool_free();
    return ok ? n : -1;
}
