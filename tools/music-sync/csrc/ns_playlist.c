/* ns_playlist.c — .m3u / .m3u8 files in <root>/Playlists/ become user playlists.
 *
 * Format: one path per line, '#' lines are comments, UTF-8 (a BOM is fine) or plain ASCII.
 * Paths can be relative to the playlist's folder ("../Music/Artist/Album/01 Song.mp3"),
 * relative to the nano's root ("/Music/..."), file:// URLs, or a computer's full path to the
 * mounted nano ("/Volumes/IPOD/Music/...": cut at the first Music/, Audiobooks/ or
 * iPod_Control/ folder). Backslashes are accepted. Two extended-M3U lines are used:
 *   #PLAYLIST:<name>                  playlist name (else the file name without extension)
 *   #EXTINF:<seconds>,<artist> - <title>   describes the next path; used to find the song
 *                                          when the path doesn't match (see below)
 *
 * Matching a path to a song, first hit wins:
 *   1. the exact path, ignoring ASCII case;
 *   2. a "loose" path: lowercase letters and digits only, Latin accents folded (é = e, NFC and
 *      NFD alike), punctuation and other characters dropped — must match one song only;
 *   3. the same loose form of the file name alone (no folders, no extension) — one song only;
 *   4. the #EXTINF artist + title (or title alone) against the songs' tags — one song only, or
 *      one whose length is within 2 s of the #EXTINF seconds;
 *   5. the file name minus a leading track number ("03 - Song.mp3" → "song") against the
 *      songs' title tags — one song only.
 * Steps 4 and 5 are there because the firmware's folder listing can garble long names with
 * accents (bytes go missing), so the path we index for a song can differ from its real name;
 * tags are read from the file's contents and are never garbled. Lines that match nothing are
 * skipped (and logged); a song listed twice in one playlist is kept once. */
#include "ns_playlist.h"
#include "ns_fs.h"
#include <string.h>

static uint32_t fnv1(uint32_t h, uint8_t b) { h ^= b; return h * 16777619u; }
static char lower(char c) { return (c >= 'A' && c <= 'Z') ? (char)(c + 32) : c; }

/* U+00C0..U+017F -> base letter ('_' = drop) */
static const char s_latin[] =
    "aaaaaaaceeeeiiiidnooooo_ouuuuytsaaaaaaaceeeeiiiidnooooo_ouuuuyty"
    "aaaaaaccccccccddddeeeeeeeeeegggggggghhhhiiiiiiiiiiiijjkkkllllllllll"
    "nnnnnnnnnoooooooorrrrrrssssssssttttttuuuuuuuuuuuuwwyyyzzzzzzs";
typedef char s_latin_size_check[sizeof s_latin == 0x180 - 0xc0 + 1 ? 1 : -1];

/* Hash of the loose form of s[0..len): [a-z0-9/] only, Latin accents folded. */
static uint32_t loose_hash(const char *s, size_t len)
{
    uint32_t h = 2166136261u; size_t i = 0;
    while (i < len) {
        uint8_t c = (uint8_t)s[i];
        if (c < 0x80) {
            char l = lower((char)c);
            if ((l >= 'a' && l <= 'z') || (l >= '0' && l <= '9') || l == '/') h = fnv1(h, (uint8_t)l);
            i++; continue;
        }
        if ((c & 0xe0) == 0xc0 && i + 1 < len && ((uint8_t)s[i + 1] & 0xc0) == 0x80) {
            uint32_t cp = ((uint32_t)(c & 0x1f) << 6) | ((uint8_t)s[i + 1] & 0x3f);
            if (cp >= 0xc0 && cp < 0x180 && s_latin[cp - 0xc0] != '_') h = fnv1(h, (uint8_t)s_latin[cp - 0xc0]);
            i += 2; continue;                       /* combining marks (U+0300..036F) and the rest: dropped */
        }
        i++;                                         /* other multi-byte characters and stray bytes: dropped */
    }
    return h;
}
static uint32_t ci_hash(const char *s)
{
    uint32_t h = 2166136261u;
    while (*s) h = fnv1(h, (uint8_t)lower(*s++));
    return h;
}
static bool ci_equal(const char *a, const char *b)
{
    while (*a && *b) if (lower(*a++) != lower(*b++)) return false;
    return *a == *b;
}
static bool is_playlist(const char *rel)
{
    const char *b = strrchr(rel, '/'); b = b ? b + 1 : rel;
    return b[0] != '.' && (ns_ends_with_ci(b, ".m3u") || ns_ends_with_ci(b, ".m3u8"));
}

/* ---------------------------------------------------------------- listing */
typedef struct { const char *root; ns_playlist_files *f; ns_manifest *man; } list_ctx;
static void list_cb(const char *rel, bool is_dir, void *user)
{
    list_ctx *c = user;
    if (is_dir || !is_playlist(rel) || c->f->n >= NS_MAX_PLAYLISTS || strlen(rel) >= sizeof c->f->rel[0]) return;
    char p[NS_MAX_PATH]; uint32_t len = 0;
    ns_strlcpy(p, c->root, sizeof p); strncat(p, "/Playlists/", sizeof p - strlen(p) - 1); strncat(p, rel, sizeof p - strlen(p) - 1);
    uint32_t h = 2166136261u;                      /* content hash: an edit that keeps the size still counts */
    uint8_t *b = ns_fs_read_all(p, &len, 1u << 20);
    if (b) { for (uint32_t i = 0; i < len; i++) h = fnv1(h, b[i]); ns_mem_free(b); }
    ns_manifest_add(c->man, "Playlists", rel, h);
    ns_strlcpy(c->f->rel[c->f->n++], rel, sizeof c->f->rel[0]);
}
void ns_playlist_list(const char *root, ns_playlist_files *f, ns_manifest *man)
{
    f->n = 0;
    char p[NS_MAX_PATH]; ns_strlcpy(p, root, sizeof p); strncat(p, "/Playlists", sizeof p - strlen(p) - 1);
    list_ctx c = { root, f, man };
    ns_fs_walk(p, list_cb, &c);
}

/* ---------------------------------------------------------------- paths */
static int hexv(char c) { return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F') ? ns_hexval(c) : -1; }
/* Turn one playlist line into a path relative to the volume root ("Music/..."), in place. */
static void resolve(char *line, const char *pl_dir, char *out, size_t cap)
{
    char tmp[NS_MAX_PATH];
    if (!strncmp(line, "file://", 7)) {                       /* URL: drop scheme/host, decode %XX */
        char *s = line + 7, *d = tmp;
        if (!strncmp(s, "localhost", 9)) s += 9;
        while (*s && d < tmp + sizeof tmp - 1) {
            if (*s == '%' && hexv(s[1]) >= 0 && hexv(s[2]) >= 0) { *d++ = (char)(hexv(s[1]) << 4 | hexv(s[2])); s += 3; }
            else *d++ = *s++;
        }
        *d = 0;
    } else ns_strlcpy(tmp, line, sizeof tmp);
    for (char *q = tmp; *q; q++) if (*q == '\\') *q = '/';
    char *s = tmp;
    if (((s[0] >= 'A' && s[0] <= 'Z') || (s[0] >= 'a' && s[0] <= 'z')) && s[1] == ':') s += 2;   /* "E:/Music/..." */
    char joined[NS_MAX_PATH];
    if (*s == '/') ns_strlcpy(joined, s + 1, sizeof joined);
    else { ns_strlcpy(joined, pl_dir, sizeof joined); strncat(joined, "/", sizeof joined - strlen(joined) - 1); strncat(joined, s, sizeof joined - strlen(joined) - 1); }
    /* a computer's path to the mounted nano: keep from the library folder on */
    static const char *tops[] = { "iPod_Control/", "Music/", "Audiobooks/" };
    bool top = false;
    for (int i = 0; i < 3 && !top; i++) if (!strncmp(joined, tops[i], strlen(tops[i]))) top = true;
    if (!top) {
        char *best = NULL;
        for (int i = 0; i < 3; i++) {
            char pat[24]; pat[0] = '/'; ns_strlcpy(pat + 1, tops[i], sizeof pat - 1);
            char *hit = strstr(joined, pat);
            if (hit && (!best || hit < best)) best = hit;
        }
        if (best) memmove(joined, best + 1, strlen(best + 1) + 1);
    }
    /* "." and ".." segments */
    size_t o = 0; out[0] = 0;
    char *seg = joined;
    while (seg && *seg) {
        char *sl = strchr(seg, '/'); size_t l = sl ? (size_t)(sl - seg) : strlen(seg);
        if (l == 0 || (l == 1 && seg[0] == '.')) {}
        else if (l == 2 && seg[0] == '.' && seg[1] == '.') { while (o > 0 && out[o - 1] != '/') o--; if (o > 0) o--; out[o] = 0; }
        else if (o + l + 2 < cap) { if (o) out[o++] = '/'; memcpy(out + o, seg, l); o += l; out[o] = 0; }
        seg = sl ? sl + 1 : NULL;
    }
}
static const char *base_of(const char *p) { const char *b = strrchr(p, '/'); return b ? b + 1 : p; }
static size_t stem_len(const char *b) { const char *d = strrchr(b, '.'); return d ? (size_t)(d - b) : strlen(b); }

/* ---------------------------------------------------------------- matching */
typedef struct {
    const ns_track *t; int n; size_t rootlen;
    int32_t *table; uint32_t mask;                  /* exact (case-insensitive) path -> index+1 */
    uint32_t *hp, *hb, *hat, *ht;                   /* loose: path, file name, artist+title, title */
} matcher;

static const char *track_rel(const matcher *m, int i)
{
    const char *p = m->t[i].path + m->rootlen;
    while (*p == '/') p++;
    return p;
}
static uint32_t at_hash(const char *artist, size_t al, const char *title, size_t tl)
{
    char buf[2 * NS_MAX_STR + 2]; size_t o = 0;
    if (al > NS_MAX_STR) al = NS_MAX_STR;
    if (tl > NS_MAX_STR) tl = NS_MAX_STR;
    memcpy(buf, artist, al); o = al; buf[o++] = '\n'; memcpy(buf + o, title, tl); o += tl;
    return loose_hash(buf, o);                      /* '\n' is dropped: artist and title just run together */
}
static bool matcher_init(matcher *m, const char *root, const ns_track *t, int n)
{
    memset(m, 0, sizeof *m);
    m->t = t; m->n = n; m->rootlen = strlen(root);
    uint32_t sz = 16; while (sz < (uint32_t)n * 2u + 2u) sz <<= 1;
    m->mask = sz - 1;
    m->table = ns_mem_alloc(sz * sizeof *m->table);
    m->hp = ns_mem_alloc((uint32_t)(n + 1) * 4u * sizeof(uint32_t));
    if (!m->table || !m->hp) return false;
    m->hb = m->hp + n + 1; m->hat = m->hb + n + 1; m->ht = m->hat + n + 1;
    memset(m->table, 0, sz * sizeof *m->table);
    for (int i = 0; i < n; i++) {
        const char *r = track_rel(m, i);
        uint32_t k = ci_hash(r) & m->mask;
        while (m->table[k]) k = (k + 1) & m->mask;
        m->table[k] = i + 1;
        m->hp[i] = loose_hash(r, strlen(r));
        const char *b = base_of(r); m->hb[i] = loose_hash(b, stem_len(b));
        m->hat[i] = at_hash(t[i].artist, strlen(t[i].artist), t[i].title, strlen(t[i].title));
        m->ht[i] = loose_hash(t[i].title, strlen(t[i].title));
    }
    return true;
}
static void matcher_free(matcher *m)
{
    if (m->table) ns_mem_free(m->table);
    if (m->hp) ns_mem_free(m->hp);
}
/* the one song with this hash; ties broken by length (dur > 0); -1 none / ambiguous */
static int unique(const matcher *m, const uint32_t *hs, uint32_t h, int dur)
{
    int hit = -1, nhit = 0, near = -1, nnear = 0;
    for (int i = 0; i < m->n; i++) if (hs[i] == h) {
        if (!nhit++) hit = i;
        if (dur > 0) { double d = m->t[i].ms / 1000.0 - dur; if (d < 0) d = -d; if (d <= 2.0) { if (!nnear++) near = i; } }
    }
    if (nhit == 1) return hit;
    if (nhit > 1 && nnear == 1) return near;
    return -1;
}
static uint32_t s_empty_hash;
static int match(const matcher *m, const char *rel, const char *ext_artist, size_t eal, const char *ext_title, size_t etl, int dur, int *how)
{
    *how = 1;
    for (uint32_t k = ci_hash(rel) & m->mask; m->table[k]; k = (k + 1) & m->mask)
        if (ci_equal(track_rel(m, m->table[k] - 1), rel)) return m->table[k] - 1;
    int i;
    *how = 2; if ((i = unique(m, m->hp, loose_hash(rel, strlen(rel)), dur)) >= 0) return i;
    const char *b = base_of(rel); size_t bl = stem_len(b);
    uint32_t hb = loose_hash(b, bl);
    *how = 3; if (hb != s_empty_hash && (i = unique(m, m->hb, hb, dur)) >= 0) return i;
    *how = 4;
    if (etl && eal && (i = unique(m, m->hat, at_hash(ext_artist, eal, ext_title, etl), dur)) >= 0) return i;
    if (etl) { uint32_t h = loose_hash(ext_title, etl); if (h != s_empty_hash && (i = unique(m, m->ht, h, dur)) >= 0) return i; }
    *how = 5;
    size_t s = 0;
    while (s < bl && ((b[s] >= '0' && b[s] <= '9') || b[s] == ' ' || b[s] == '-' || b[s] == '.' || b[s] == '_')) s++;
    if (s < bl) { uint32_t h = loose_hash(b + s, bl - s); if (h != s_empty_hash && (i = unique(m, m->ht, h, dur)) >= 0) return i; }
    return -1;
}

/* ---------------------------------------------------------------- build */
static bool push(int **e, int *n, int *cap, int v)
{
    if (*n >= *cap) {
        int nc = *cap ? *cap * 2 : 256;
        int *ne = ns_mem_alloc((uint32_t)nc * sizeof(int));     /* no real realloc on the nano */
        if (!ne) return false;
        if (*e) { memcpy(ne, *e, (size_t)*n * sizeof(int)); ns_mem_free(*e); }
        *e = ne; *cap = nc;
    }
    (*e)[(*n)++] = v;
    return true;
}
static void trim(char **s, char **end)
{
    while (*s < *end && (**s == ' ' || **s == '\t')) (*s)++;
    while (*end > *s && ((*end)[-1] == ' ' || (*end)[-1] == '\t' || (*end)[-1] == '\r')) (*end)--;
}

int ns_playlist_build(const char *root, const ns_playlist_files *f, const ns_track *tracks, int n,
                      ns_playlist *out, int **entries, int *nentries)
{
    *entries = NULL; *nentries = 0;
    if (!f->n) return 0;
    s_empty_hash = loose_hash("", 0);
    matcher m;
    if (!matcher_init(&m, root, tracks, n)) { matcher_free(&m); ns_log("out of memory (playlists)"); return -1; }
    int cap = 0, np = 0;
    for (int pi = 0; pi < f->n; pi++) {
        const char *rel = f->rel[pi];
        char p[NS_MAX_PATH]; uint32_t len = 0;
        ns_strlcpy(p, root, sizeof p); strncat(p, "/Playlists/", sizeof p - strlen(p) - 1); strncat(p, rel, sizeof p - strlen(p) - 1);
        char *buf = ns_fs_read_all(p, &len, 1u << 20);
        ns_playlist *pl = &out[np];
        memset(pl, 0, sizeof *pl);
        const char *b = base_of(rel); size_t bl = stem_len(b);
        if (bl >= sizeof pl->name) bl = sizeof pl->name - 1;
        memcpy(pl->name, b, bl); pl->name[bl] = 0;
        pl->pid = ns_pid("playlist", rel, NULL);
        int64_t mt = ns_fs_mtime(p); pl->date_cf = mt ? (int32_t)(mt - NS_CF_EPOCH) : (int32_t)(ns_time_now() - NS_CF_EPOCH);
        pl->first = *nentries;
        char dir[NS_MAX_PATH]; ns_strlcpy(dir, "Playlists/", sizeof dir); strncat(dir, rel, sizeof dir - strlen(dir) - 1);
        *strrchr(dir, '/') = 0;
        int lines = 0, by[6] = {0}, logged = 0;
        const char *ea = NULL, *et = NULL; size_t eal = 0, etl = 0; int dur = 0;
        char *q = buf, *end = buf ? buf + len : NULL;
        if (q && len >= 3 && (uint8_t)q[0] == 0xef && (uint8_t)q[1] == 0xbb && (uint8_t)q[2] == 0xbf) q += 3;
        while (q && q < end) {
            char *nl = memchr(q, '\n', (size_t)(end - q)); if (!nl) nl = end;
            char *s = q, *e = nl; q = nl + 1;
            trim(&s, &e);
            if (s == e) continue;
            if (*s == '#') {
                if (e - s > 10 && !strncmp(s, "#PLAYLIST:", 10)) {
                    char *v = s + 10; trim(&v, &e);
                    size_t l = (size_t)(e - v); if (l >= sizeof pl->name) l = sizeof pl->name - 1;
                    if (l) { memcpy(pl->name, v, l); pl->name[l] = 0; }
                } else if (e - s > 8 && !strncmp(s, "#EXTINF:", 8)) {
                    char *v = s + 8; dur = 0; bool neg = *v == '-';
                    if (neg) v++;
                    while (v < e && *v >= '0' && *v <= '9') dur = dur * 10 + (*v++ - '0');
                    if (neg) dur = 0;
                    char *comma = memchr(v, ',', (size_t)(e - v));
                    ea = et = NULL; eal = etl = 0;
                    if (comma) {
                        char *t = comma + 1, *te = e; trim(&t, &te);
                        char *sep = NULL;
                        for (char *x = t; x + 3 <= te; x++) if (x[0] == ' ' && x[1] == '-' && x[2] == ' ') { sep = x; break; }
                        if (sep) { ea = t; eal = (size_t)(sep - t); et = sep + 3; etl = (size_t)(te - et); }
                        else { et = t; etl = (size_t)(te - t); }
                    }
                }
                continue;
            }
            char line[NS_MAX_PATH], want[NS_MAX_PATH];
            size_t l = (size_t)(e - s); if (l >= sizeof line) l = sizeof line - 1;
            memcpy(line, s, l); line[l] = 0;
            resolve(line, dir, want, sizeof want);
            lines++;
            int how = 0, i = match(&m, want, ea, eal, et, etl, dur, &how);
            ea = et = NULL; eal = etl = 0; dur = 0;
            if (i < 0) { if (logged++ < 5) ns_log("  playlist %s: no song for %s", pl->name, want); continue; }
            bool dup = false;
            for (int k = pl->first; k < *nentries && !dup; k++) if ((*entries)[k] == i) dup = true;
            if (dup) continue;
            if (!push(entries, nentries, &cap, i)) { if (buf) ns_mem_free(buf); matcher_free(&m); ns_log("out of memory (playlist entries)"); return -1; }
            by[how]++;
        }
        if (buf) ns_mem_free(buf);
        pl->count = *nentries - pl->first;
        ns_log("  playlist %s: %d songs from %d lines (path %d, loose %d, name %d, tags %d, title %d)",
               pl->name, pl->count, lines, by[1], by[2], by[3], by[4], by[5]);
        np++;
    }
    matcher_free(&m);
    return np;
}
