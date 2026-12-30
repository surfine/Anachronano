/* ns.h — nanosync: build the iPod nano 7G music library on-device (or on a host for testing).
 *
 * Portable core (no libc assumptions beyond string.h/stdlib.h-level helpers that
 * ns_port.h provides). All I/O goes through ns_fs.h.
 */
#ifndef NS_H
#define NS_H

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

#define NS_MAX_PATH   512
#define NS_MAX_STR    256
#define NS_MAX_TRACKS 2500
#define NS_MAX_ALBUMS 800
#define NS_MAX_COVER  (3u * 1024u * 1024u)   /* embedded covers bigger than this are ignored */

#define NS_GUID_HEX   "0000000000000000"      /* placeholder: each nano's FireWireGUID comes from guid.txt */
#define NS_CF_EPOCH   978307200               /* seconds between 1970 and 2001-01-01 */

#define NS_LIBRARY_CONTAINER  8017845573367250220LL
#define NS_IPOD_CONTAINER    (-6617884403383250778LL)
#define NS_DB_PID             157777808517414330LL

enum { NS_FMT_MP3 = 301, NS_FMT_AAC = 502, NS_FMT_PCM = 0 };

/* What the tag parser fills (fixed buffers, lives on the stack / one at a time). */
typedef struct {
    char title[NS_MAX_STR], artist[NS_MAX_STR], album_artist[NS_MAX_STR], album[NS_MAX_STR];
    char composer[NS_MAX_STR], genre[NS_MAX_STR];
    int  track, track_count, disc, disc_count, year, compilation;
    double   ms;                   /* duration */
    int      bitrate;              /* kbps */
    double   samplerate;
    int      channels;
    int      fmt;                  /* NS_FMT_* */
    uint32_t cover_off, cover_len; /* cover bytes inside the file (0 len = none) */
} ns_meta;

/* One library entry: strings are interned in a pool, so thousands fit in RAM. */
typedef struct {
    const char *rel;               /* path relative to the base location, '/' separated */
    const char *path;              /* full path on the volume ("/Music/..." style) */
    int      base;                 /* base_location id: 1 iPod_Control/Music, 2 Music, 3 Audiobooks */
    bool     audiobook;
    uint32_t size;
    int32_t  mtime_cf;             /* file mtime in CF epoch seconds (0 if unknown) */

    const char *title, *artist, *album_artist, *album, *composer, *genre;
    const char *k_title, *k_artist, *k_album_artist, *k_album;   /* sort keys */
    int  track, track_count, disc, disc_count, year, compilation;
    double   ms;
    int      bitrate;
    double   samplerate;
    int      channels;
    int      fmt;
    uint32_t cover_off, cover_len;

    /* assigned while building */
    int64_t pid, album_pid, artist_pid;
    int     ta_pid, genre_id, composer_pid, physical, art_id;
} ns_track;

/* ---- progress hook (optional): phase 0 scan, 1 covers, 2 database; i of n (n=0: unknown) */
extern void (*ns_progress_cb)(int phase, int i, int n);

/* ---- logging hook (app shows it on screen, host prints) ---- */
void ns_log(const char *fmt, ...);

/* ---- helpers (ns_util.c) ---- */
int64_t  ns_pid(const char *a, const char *b, const char *c);   /* sha1("a\x1fb\x1fc") -> int64 */
int64_t  ns_pid2(const char *a, const char *b);
void     ns_sort_key(const char *s, char *out, size_t cap);      /* casefold + strip articles */
void     ns_strlcpy(char *dst, const char *src, size_t cap);
int      ns_atoi(const char *s);
char    *ns_itoa(char *buf, int64_t v);
bool     ns_ends_with_ci(const char *s, const char *suffix);
int      ns_hexval(char c);
#include <stdarg.h>
int      ns_vformat(char *out, size_t cap, const char *fmt, va_list ap);

#endif
