/* ns_tags.c — ID3v2 / MP3 frame header / Xing+VBRI and MP4 (m4a/m4b) metadata.
 * Streaming: never needs a seek, only read + skip, so it works on the nano's
 * sequential file objects. Covers are located (offset/len) not copied. */
#include "ns_tags.h"
#include "ns_fs.h"
#include <string.h>

#define TAG_CAP (4u * 1024u * 1024u)

/* ---------------------------------------------------------------- text helpers */
static void put_utf8(char *out, size_t cap, size_t *o, uint32_t cp)
{
    char b[4]; int n = 0;
    if (cp < 0x80) { b[n++] = (char)cp; }
    else if (cp < 0x800) { b[n++] = (char)(0xC0 | (cp >> 6)); b[n++] = (char)(0x80 | (cp & 63)); }
    else if (cp < 0x10000) { b[n++] = (char)(0xE0 | (cp >> 12)); b[n++] = (char)(0x80 | ((cp >> 6) & 63)); b[n++] = (char)(0x80 | (cp & 63)); }
    else { b[n++] = (char)(0xF0 | (cp >> 18)); b[n++] = (char)(0x80 | ((cp >> 12) & 63)); b[n++] = (char)(0x80 | ((cp >> 6) & 63)); b[n++] = (char)(0x80 | (cp & 63)); }
    if (*o + n < cap) { memcpy(out + *o, b, n); *o += n; }
}

/* decode an ID3 text payload (encoding byte already consumed) into utf-8 */
static void decode_text(int enc, const uint8_t *p, size_t len, char *out, size_t cap)
{
    size_t o = 0;
    if (enc == 0) {                                   /* latin-1 */
        for (size_t i = 0; i < len && p[i]; i++) put_utf8(out, cap, &o, p[i]);
    } else if (enc == 3) {                            /* utf-8 */
        for (size_t i = 0; i < len && p[i] && o + 1 < cap; i++) out[o++] = (char)p[i];
    } else {                                          /* utf-16 (1: with BOM, 2: BE) */
        bool be = (enc == 2);
        size_t i = 0;
        if (len >= 2 && p[0] == 0xFF && p[1] == 0xFE) { be = false; i = 2; }
        else if (len >= 2 && p[0] == 0xFE && p[1] == 0xFF) { be = true; i = 2; }
        for (; i + 1 < len; i += 2) {
            uint32_t u = be ? (uint32_t)(p[i] << 8 | p[i+1]) : (uint32_t)(p[i+1] << 8 | p[i]);
            if (!u) break;
            if (u >= 0xD800 && u < 0xDC00 && i + 3 < len) {
                uint32_t lo = be ? (uint32_t)(p[i+2] << 8 | p[i+3]) : (uint32_t)(p[i+3] << 8 | p[i+2]);
                u = 0x10000 + ((u - 0xD800) << 10) + (lo - 0xDC00); i += 2;
            }
            put_utf8(out, cap, &o, u);
        }
    }
    out[o] = 0;
    while (o && (out[o-1] == ' ' || out[o-1] == '\n' || out[o-1] == '\r')) out[--o] = 0;
}

/* length in bytes of a terminated string in the given encoding (incl. terminator) */
static size_t term_len(int enc, const uint8_t *p, size_t len)
{
    if (enc == 1 || enc == 2) {
        for (size_t i = 0; i + 1 < len; i += 2) if (!p[i] && !p[i+1]) return i + 2;
        return len;
    }
    for (size_t i = 0; i < len; i++) if (!p[i]) return i + 1;
    return len;
}

static const char *s_id3_genres[] = {
    "Blues","Classic Rock","Country","Dance","Disco","Funk","Grunge","Hip-Hop","Jazz","Metal","New Age","Oldies","Other","Pop","R&B","Rap","Reggae","Rock","Techno","Industrial",
    "Alternative","Ska","Death Metal","Pranks","Soundtrack","Euro-Techno","Ambient","Trip-Hop","Vocal","Jazz+Funk","Fusion","Trance","Classical","Instrumental","Acid","House","Game","Sound Clip","Gospel","Noise",
    "AlternRock","Bass","Soul","Punk","Space","Meditative","Instrumental Pop","Instrumental Rock","Ethnic","Gothic","Darkwave","Techno-Industrial","Electronic","Pop-Folk","Eurodance","Dream","Southern Rock","Comedy","Cult","Gangsta",
    "Top 40","Christian Rap","Pop/Funk","Jungle","Native American","Cabaret","New Wave","Psychadelic","Rave","Showtunes","Trailer","Lo-Fi","Tribal","Acid Punk","Acid Jazz","Polka","Retro","Musical","Rock & Roll","Hard Rock",
};
static void fix_genre(char *g)
{
    /* "(17)" / "17" / "(17)Rock" -> name */
    const char *p = g;
    if (*p == '(') p++;
    if (*p >= '0' && *p <= '9') {
        int n = ns_atoi(p);
        const char *q = p; while (*q >= '0' && *q <= '9') q++;
        if (*q == ')') q++;
        if (*q) { memmove(g, q, strlen(q) + 1); return; }
        if (n >= 0 && n < (int)(sizeof s_id3_genres / sizeof s_id3_genres[0])) ns_strlcpy(g, s_id3_genres[n], NS_MAX_STR);
    }
}

static void split_num(const char *s, int *a, int *b)
{
    *a = ns_atoi(s);
    const char *sl = strchr(s, '/');
    *b = sl ? ns_atoi(sl + 1) : 0;
}

/* ---------------------------------------------------------------- MP3 */
static uint32_t syncsafe(const uint8_t *p) { return (uint32_t)(p[0] & 0x7f) << 21 | (uint32_t)(p[1] & 0x7f) << 14 | (uint32_t)(p[2] & 0x7f) << 7 | (p[3] & 0x7f); }
static uint32_t be32(const uint8_t *p) { return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3]; }
static uint32_t be24(const uint8_t *p) { return (uint32_t)p[0] << 16 | (uint32_t)p[1] << 8 | p[2]; }

static size_t deunsync(uint8_t *p, size_t len)
{
    size_t o = 0;
    for (size_t i = 0; i < len; i++) {
        p[o++] = p[i];
        if (p[i] == 0xFF && i + 1 < len && p[i+1] == 0x00) i++;
    }
    return o;
}

static void id3_frame(ns_meta *t, const char *id, int enc, const uint8_t *d, size_t len, uint32_t file_off, size_t full_len)
{
    char tmp[NS_MAX_STR];
    #define TXT(dst) decode_text(enc, d, len, dst, sizeof tmp)
    if (!strcmp(id, "TIT2") || !strcmp(id, "TT2")) { TXT(t->title); }
    else if (!strcmp(id, "TPE1") || !strcmp(id, "TP1")) { TXT(t->artist); }
    else if (!strcmp(id, "TPE2") || !strcmp(id, "TP2")) { TXT(t->album_artist); }
    else if (!strcmp(id, "TALB") || !strcmp(id, "TAL")) { TXT(t->album); }
    else if (!strcmp(id, "TCOM") || !strcmp(id, "TCM")) { TXT(t->composer); }
    else if (!strcmp(id, "TCON") || !strcmp(id, "TCO")) { TXT(t->genre); fix_genre(t->genre); }
    else if (!strcmp(id, "TRCK") || !strcmp(id, "TRK")) { TXT(tmp); split_num(tmp, &t->track, &t->track_count); }
    else if (!strcmp(id, "TPOS") || !strcmp(id, "TPA")) { TXT(tmp); split_num(tmp, &t->disc, &t->disc_count); }
    else if (!strcmp(id, "TYER") || !strcmp(id, "TYE") || !strcmp(id, "TDRC") || !strcmp(id, "TDRL")) { TXT(tmp); if (!t->year) t->year = ns_atoi(tmp); }
    else if (!strcmp(id, "TCMP") || !strcmp(id, "TCP")) { TXT(tmp); t->compilation = ns_atoi(tmp) ? 1 : 0; }
    else if (!strcmp(id, "APIC") || !strcmp(id, "PIC")) {
        /* enc(1) mime(z) [v2.2: 3-char fmt] type(1) desc(z-in-enc) data */
        size_t i = 0;
        if (!strcmp(id, "PIC")) i = 3; else { while (i < len && d[i]) i++; i++; }
        if (i >= len) return;
        int ptype = d[i++];
        i += term_len(enc, d + i, len - i);
        if (i >= len) return;
        bool better = (t->cover_len == 0) || (ptype == 3);
        if (better && full_len > i) { t->cover_off = file_off + (uint32_t)i; t->cover_len = (uint32_t)(full_len - i); }
    }
    #undef TXT
}

static bool parse_id3v2(ns_meta *t, uint8_t *tag, size_t len, int ver, int flags, uint32_t tag_data_off)
{
    size_t pos = 0;
    if (ver == 3 && (flags & 0x80)) len = deunsync(tag, len);          /* v2.3: whole tag unsynced; offsets become approximate (art skipped) */
    if (flags & 0x40) {                                                  /* extended header */
        if (len < 4) return false;
        uint32_t eh = (ver == 4) ? syncsafe(tag) : be32(tag) + 4;
        pos += eh;
    }
    bool offsets_valid = !(ver == 3 && (flags & 0x80));
    while (pos + 10 <= len) {
        char id[5] = {0}; uint32_t fsz; int fflags = 0; size_t hdr;
        if (ver == 2) {
            if (pos + 6 > len || !tag[pos]) break;
            memcpy(id, tag + pos, 3); fsz = be24(tag + pos + 3); hdr = 6;
        } else {
            if (!tag[pos]) break;
            memcpy(id, tag + pos, 4); fsz = (ver == 4) ? syncsafe(tag + pos + 4) : be32(tag + pos + 4);
            fflags = tag[pos + 8] << 8 | tag[pos + 9]; hdr = 10;
        }
        if (pos + hdr + fsz > len) break;
        uint8_t *d = tag + pos + hdr; size_t dl = fsz;
        bool frame_unsync = (ver == 4) && (fflags & 0x02);
        if (ver == 4 && (fflags & 0x01)) { d += 4; dl -= 4; }                  /* data length indicator */
        if (fflags & ((ver == 4) ? 0x0C : 0xC0)) { pos += hdr + fsz; continue; }   /* compressed/encrypted: skip */
        if (frame_unsync) dl = deunsync(d, dl);
        if (dl > 0) {
            int enc = d[0];
            bool is_text = id[0] == 'T';
            if (is_text || !strcmp(id, "APIC") || !strcmp(id, "PIC")) {
                if ((!strcmp(id, "APIC") || !strcmp(id, "PIC")) && (!offsets_valid || frame_unsync)) { /* can't map to file bytes */ }
                else id3_frame(t, id, enc, d + 1, dl - 1, tag_data_off + (uint32_t)(d + 1 - tag), dl - 1);
            }
        }
        pos += hdr + fsz;
    }
    return true;
}

static const int s_br_v1[3][16] = {
    {0,32,64,96,128,160,192,224,256,288,320,352,384,416,448,0},   /* L1 */
    {0,32,48,56,64,80,96,112,128,160,192,224,256,320,384,0},      /* L2 */
    {0,32,40,48,56,64,80,96,112,128,160,192,224,256,320,0}};      /* L3 */
static const int s_br_v2[3][16] = {
    {0,32,48,56,64,80,96,112,128,144,160,176,192,224,256,0},
    {0,8,16,24,32,40,48,56,64,80,96,112,128,144,160,0},
    {0,8,16,24,32,40,48,56,64,80,96,112,128,144,160,0}};
static const int s_sr[4][4] = {{11025,12000,8000,0},{0,0,0,0},{22050,24000,16000,0},{44100,48000,32000,0}};

static void mp3_audio_info(ns_meta *t, const uint8_t *p, size_t len, uint32_t audio_bytes)
{
    for (size_t i = 0; i + 4 <= len; i++) {
        if (p[i] != 0xFF || (p[i+1] & 0xE0) != 0xE0) continue;
        int ver = (p[i+1] >> 3) & 3, layer = (p[i+1] >> 1) & 3, bri = p[i+2] >> 4, sri = (p[i+2] >> 2) & 3, chan = p[i+3] >> 6;
        if (ver == 1 || layer == 0 || bri == 0 || bri == 15 || sri == 3) continue;
        int sr = s_sr[ver][sri]; if (!sr) continue;
        int lay = 3 - layer;                      /* 0 = L1, 1 = L2, 2 = L3 */
        int br = (ver == 3) ? s_br_v1[lay][bri] : s_br_v2[lay][bri];
        if (!br) continue;
        int spf = (lay == 0) ? 384 : (lay == 1) ? 1152 : (ver == 3 ? 1152 : 576);
        t->samplerate = sr; t->channels = (chan == 3) ? 1 : 2; t->bitrate = br;
        /* Xing / Info / VBRI */
        size_t xo = i + 4 + ((ver == 3) ? (chan == 3 ? 17 : 32) : (chan == 3 ? 9 : 17));
        uint32_t frames = 0, bytes = 0;
        if (xo + 16 <= len && (!memcmp(p + xo, "Xing", 4) || !memcmp(p + xo, "Info", 4))) {
            uint32_t fl = be32(p + xo + 4); size_t q = xo + 8;
            if (fl & 1) { frames = be32(p + q); q += 4; }
            if (fl & 2) { bytes = be32(p + q); }
        } else if (i + 4 + 32 + 26 <= len && !memcmp(p + i + 4 + 32, "VBRI", 4)) {
            bytes = be32(p + i + 4 + 32 + 10); frames = be32(p + i + 4 + 32 + 14);
        }
        if (frames) {
            double samples = (double)frames * spf;
            /* LAME/Lavc tag after the Xing header: encoder delay + padding (12 bits each) */
            size_t lo = xo + 120;
            if (lo + 24 <= len && (!memcmp(p + lo, "LAME", 4) || !memcmp(p + lo, "Lavc", 4) || !memcmp(p + lo, "Lavf", 4))) {
                int delay = (p[lo + 21] << 4) | (p[lo + 22] >> 4), pad = ((p[lo + 22] & 15) << 8) | p[lo + 23];
                if (delay + pad < samples) samples -= delay + pad;
            }
            t->ms = samples * 1000.0 / sr;
            if (bytes && t->ms > 0) t->bitrate = (int)((double)bytes * 8.0 / t->ms + 0.5);
        } else {
            t->ms = (double)audio_bytes * 8.0 / br;
        }
        return;
    }
}

/* Stream the ID3v2 frames: text frames are read (capped at 4 KB), APIC/PIC only up to the
 * start of the picture bytes, everything else is skipped. Never holds more than ~5 KB. */
static bool stream_id3(ns_file *f, ns_meta *t, int ver, int flags, uint32_t size)
{
    uint8_t buf[4096 + 16];
    uint32_t end = 10 + size;
    if (flags & 0x40) {                                   /* extended header */
        uint8_t e[4];
        if (ns_fs_read(f, e, 4) != 4) return false;
        uint32_t eh = (ver == 4) ? syncsafe(e) : be32(e) + 4;
        if (eh < 4 || !ns_fs_skip(f, eh - 4)) return false;
    }
    int hdr = ver == 2 ? 6 : 10;
    while (ns_fs_pos(f) + (uint32_t)hdr <= end) {
        uint8_t h[10];
        if (ns_fs_read(f, h, (uint32_t)hdr) != (uint32_t)hdr) return false;
        if (!h[0]) break;                                 /* padding */
        char id[5] = {0}; uint32_t fsz; int fflags = 0;
        if (ver == 2) { memcpy(id, h, 3); fsz = be24(h + 3); }
        else { memcpy(id, h, 4); fsz = (ver == 4) ? syncsafe(h + 4) : be32(h + 4); fflags = h[8] << 8 | h[9]; }
        uint32_t data_off = ns_fs_pos(f);
        if (data_off + fsz > end) break;
        bool pic = !strcmp(id, "APIC") || !strcmp(id, "PIC");
        bool skip_kind = (fflags & ((ver == 4) ? 0x0C : 0xC0)) || (ver == 4 && (fflags & 0x02) && pic);
        if ((id[0] == 'T' || pic) && !skip_kind && fsz > 1) {
            uint32_t want = fsz > (pic ? 1024u : 4096u) ? (pic ? 1024u : 4096u) : fsz;
            if (ns_fs_read(f, buf, want) != want) return false;
            uint8_t *d = buf; size_t dl = want, full = fsz; uint32_t off = data_off;
            if (ver == 4 && (fflags & 0x01)) { if (dl < 4) goto next; d += 4; dl -= 4; full -= 4; off += 4; }
            if (ver == 4 && (fflags & 0x02)) dl = deunsync(d, dl);            /* text only (pic excluded above) */
            if (dl > 1) id3_frame(t, id, d[0], d + 1, dl - 1, off + 1, full - 1);
            if (!ns_fs_skip(f, fsz - want)) return false;
            continue;
        }
    next:
        if (!ns_fs_skip(f, data_off + fsz - ns_fs_pos(f))) return false;
    }
    return ns_fs_pos(f) < end ? ns_fs_skip(f, end - ns_fs_pos(f)) : true;
}

static bool read_mp3(const char *path, uint32_t fsize, ns_meta *t)
{
    ns_file *f = ns_fs_open(path);
    if (!f) return false;
    uint8_t h[10];
    uint32_t tag_total = 0;
    if (ns_fs_read(f, h, 10) == 10 && !memcmp(h, "ID3", 3) && h[3] < 0xFF && h[4] < 0xFF) {
        int ver = h[3], flags = h[5];
        uint32_t size = syncsafe(h + 6);
        tag_total = 10 + size + ((flags & 0x10) ? 10 : 0);
        if (ver == 3 && (flags & 0x80)) {
            /* whole-tag unsynchronisation (rare): buffer it, text only, no art */
            uint32_t want = size > (1u << 20) ? (1u << 20) : size;
            uint8_t *tag = ns_mem_alloc(want + 1);
            if (tag) {
                uint32_t got = ns_fs_read(f, tag, want);
                parse_id3v2(t, tag, got, ver, flags, 10);
                ns_mem_free(tag);
            } else ns_fs_skip(f, want);
            if (size > want) ns_fs_skip(f, size - want);
        } else if (ver >= 2 && ver <= 4) {
            if (!stream_id3(f, t, ver, flags, size)) { ns_fs_close(f); f = ns_fs_open(path); if (!f) return false; ns_fs_skip(f, tag_total < fsize ? tag_total - ((flags & 0x10) ? 10 : 0) : 0); }
        } else ns_fs_skip(f, size);
        if (flags & 0x10) ns_fs_skip(f, 10);
    } else {
        ns_fs_close(f); f = ns_fs_open(path);
        if (!f) return false;
    }
    uint8_t buf[8192];
    uint32_t n = ns_fs_read(f, buf, sizeof buf);
    ns_fs_close(f);
    t->fmt = NS_FMT_MP3;
    mp3_audio_info(t, buf, n, fsize > tag_total ? fsize - tag_total : 0);
    return true;
}

/* ---------------------------------------------------------------- MP4 */
typedef struct { ns_file *f; uint32_t pos; } mp4rd;

static bool rd(mp4rd *r, void *b, uint32_t n) { uint32_t g = ns_fs_read(r->f, b, n); r->pos += g; return g == n; }
static bool sk(mp4rd *r, uint32_t n) { if (!n) return true; if (!ns_fs_skip(r->f, n)) return false; r->pos += n; return true; }

static void mp4_ilst(ns_meta *t, const uint8_t *p, size_t len, uint32_t file_off)
{
    size_t i = 0;
    while (i + 8 <= len) {
        uint32_t sz = be32(p + i); const uint8_t *name = p + i + 4;
        if (sz < 8 || i + sz > len) break;
        /* child 'data' atom */
        const uint8_t *d = p + i + 8; size_t dl = sz - 8;
        if (dl >= 16 && !memcmp(d + 4, "data", 4)) {
            uint32_t dsz = be32(d); uint32_t dtype = be32(d + 8);
            const uint8_t *v = d + 16; size_t vl = (dsz >= 16 && dsz <= dl) ? dsz - 16 : 0;
            char tmp[NS_MAX_STR];
            #define S(dst) decode_text(3, v, vl, dst, NS_MAX_STR)
            if (!memcmp(name, "\xa9" "nam", 4)) S(t->title);
            else if (!memcmp(name, "\xa9" "ART", 4)) S(t->artist);
            else if (!memcmp(name, "aART", 4)) S(t->album_artist);
            else if (!memcmp(name, "\xa9" "alb", 4)) S(t->album);
            else if (!memcmp(name, "\xa9" "wrt", 4)) S(t->composer);
            else if (!memcmp(name, "\xa9" "gen", 4)) S(t->genre);
            else if (!memcmp(name, "gnre", 4) && vl >= 2) { int g = (v[0] << 8 | v[1]) - 1; if (g >= 0 && g < (int)(sizeof s_id3_genres / sizeof s_id3_genres[0])) ns_strlcpy(t->genre, s_id3_genres[g], NS_MAX_STR); }
            else if (!memcmp(name, "\xa9" "day", 4)) { S(tmp); t->year = ns_atoi(tmp); }
            else if (!memcmp(name, "trkn", 4) && vl >= 6) { t->track = v[2] << 8 | v[3]; t->track_count = v[4] << 8 | v[5]; }
            else if (!memcmp(name, "disk", 4) && vl >= 6) { t->disc = v[2] << 8 | v[3]; t->disc_count = v[4] << 8 | v[5]; }
            else if (!memcmp(name, "cpil", 4) && vl >= 1) t->compilation = v[0] ? 1 : 0;
            else if (!memcmp(name, "covr", 4) && vl > 0 && (dtype == 13 || dtype == 14)) { t->cover_off = file_off + (uint32_t)(v - p); t->cover_len = (uint32_t)vl; }
            #undef S
        }
        i += sz;
    }
}

/* walk a container atom in memory, recursively */
static void mp4_moov(ns_meta *t, const uint8_t *p, size_t len, uint32_t file_off, int depth)
{
    size_t i = 0;
    while (i + 8 <= len) {
        uint32_t sz = be32(p + i); const uint8_t *type = p + i + 4;
        if (sz == 0) sz = (uint32_t)(len - i);
        if (sz < 8 || i + sz > len) break;
        const uint8_t *body = p + i + 8; size_t bl = sz - 8;
        if (!memcmp(type, "mvhd", 4) && bl >= 20) {
            int v = body[0];
            uint32_t ts = v == 1 ? be32(body + 20) : be32(body + 12);
            uint64_t dur = v == 1 ? ((uint64_t)be32(body + 24) << 32 | be32(body + 28)) : be32(body + 16);
            if (ts) t->ms = (double)dur * 1000.0 / ts;
        } else if (!memcmp(type, "stsd", 4) && bl >= 16) {
            const uint8_t *e = body + 8;        /* first sample entry */
            if (bl >= 8 + 36) {
                if (!memcmp(e + 4, "alac", 4) || !memcmp(e + 4, "mp4a", 4)) {
                    t->channels = e[24] << 8 | e[25];
                    t->samplerate = (double)(e[32] << 8 | e[33]);
                    t->fmt = NS_FMT_AAC;
                }
            }
        } else if (!memcmp(type, "meta", 4) && bl >= 4) {
            mp4_moov(t, body + 4, bl - 4, file_off + (uint32_t)(i + 12), depth + 1);
        } else if (!memcmp(type, "ilst", 4)) {
            mp4_ilst(t, body, bl, file_off + (uint32_t)(i + 8));
        } else if (!memcmp(type, "trak", 4) || !memcmp(type, "mdia", 4) || !memcmp(type, "minf", 4) || !memcmp(type, "stbl", 4) || !memcmp(type, "udta", 4)) {
            if (depth < 8) mp4_moov(t, body, bl, file_off + (uint32_t)(i + 8), depth + 1);
        }
        i += sz;
    }
}

static bool read_mp4(const char *path, uint32_t fsize, ns_meta *t)
{
    ns_file *f = ns_fs_open(path);
    if (!f) return false;
    mp4rd r = { f, 0 };
    bool ok = false; uint32_t mdat = 0;
    for (;;) {
        uint8_t h[16];
        if (!rd(&r, h, 8)) break;
        uint64_t sz = be32(h); uint32_t hl = 8;
        if (sz == 1) { if (!rd(&r, h + 8, 8)) break; sz = (uint64_t)be32(h + 8) << 32 | be32(h + 12); hl = 16; }
        if (sz == 0) sz = (uint64_t)fsize - (r.pos - hl);
        if (sz < hl) break;
        uint32_t body = (uint32_t)(sz - hl);
        if (!memcmp(h + 4, "moov", 4)) {
            if (body > TAG_CAP) break;
            uint8_t *m = ns_mem_alloc(body);
            if (!m) break;
            uint32_t off = r.pos;
            if (rd(&r, m, body)) { mp4_moov(t, m, body, off, 0); ok = true; }
            ns_mem_free(m);
            if (mdat) break;                      /* already know the audio size */
        } else {
            if (!memcmp(h + 4, "mdat", 4)) mdat = body;
            if (!sk(&r, body)) break;
            if (ok && mdat) break;
        }
    }
    ns_fs_close(f);
    if (!ok) return false;
    if (!t->fmt) t->fmt = NS_FMT_AAC;
    if (t->ms > 0) t->bitrate = (int)((double)(mdat ? mdat : fsize) * 8.0 / t->ms + 0.5);
    return true;
}

/* What a file holds, from its first bytes: for names whose ending the firmware garbled. */
int ns_tags_sniff(const char *path)
{
    ns_file *f = ns_fs_open(path);
    if (!f) return NS_SNIFF_NONE;
    uint8_t h[12] = {0};
    uint32_t n = ns_fs_read(f, h, sizeof h);
    ns_fs_close(f);
    if (n < 4) return NS_SNIFF_NONE;
    if (!memcmp(h, "ID3", 3)) return NS_SNIFF_MP3;
    if (n >= 8 && !memcmp(h + 4, "ftyp", 4)) return NS_SNIFF_MP4;
    if (h[0] == 0xFF && (h[1] & 0xE0) == 0xE0 && (h[1] & 0x06) != 0 && (h[2] & 0xF0) != 0xF0 && (h[2] & 0x0C) != 0x0C) return NS_SNIFF_MP3;
    return NS_SNIFF_NONE;
}

bool ns_tags_read(const char *path, uint32_t size, ns_meta *t)
{
    memset(t, 0, sizeof *t);
    t->fmt = -1;
    t->disc = 1;
    if (ns_ends_with_ci(path, ".mp3")) return read_mp3(path, size, t);
    if (ns_ends_with_ci(path, ".m4a") || ns_ends_with_ci(path, ".m4b") || ns_ends_with_ci(path, ".mp4") || ns_ends_with_ci(path, ".aac"))
        return read_mp4(path, size, t);
    if (!ns_ends_with_ci(path, ".wav") && !ns_ends_with_ci(path, ".aif") && !ns_ends_with_ci(path, ".aiff")) {
        int k = ns_tags_sniff(path);
        if (k == NS_SNIFF_MP3) return read_mp3(path, size, t);
        if (k == NS_SNIFF_MP4) return read_mp4(path, size, t);
        return false;
    }
    if (ns_ends_with_ci(path, ".wav") || ns_ends_with_ci(path, ".aif") || ns_ends_with_ci(path, ".aiff")) {
        t->fmt = NS_FMT_PCM; t->samplerate = 44100; t->channels = 2; t->bitrate = 1411;
        t->ms = (double)size * 8.0 / 1411.0;
        return true;
    }
    return false;
}

void *ns_tags_read_cover(const char *path, uint32_t cover_off, uint32_t cover_len, uint32_t *len)
{
    if (!cover_len || cover_len > NS_MAX_COVER) return NULL;
    ns_file *f = ns_fs_open(path);
    if (!f) return NULL;
    void *buf = NULL;
    if (ns_fs_skip(f, cover_off)) {
        buf = ns_mem_alloc(cover_len);
        if (buf && ns_fs_read(f, buf, cover_len) != cover_len) { ns_mem_free(buf); buf = NULL; }
    }
    ns_fs_close(f);
    if (buf) *len = cover_len;
    return buf;
}
