#ifndef NS_CACHE_H
#define NS_CACHE_H
/* ns_cache — what the last sync learned, so the next one only reads what changed.
 *
 * <root>/Apps/Data/NanoSync/cache.bin:
 *   header  'NSC4', last new thumbnail set, ntracks, nimages
 *   tracks  pid, size, cover off/len, numbers, 7 strings (rel, title, artist, album artist,
 *           album, composer, genre) — exactly what the tag reader produced (after defaults)
 *   images  source track pid + cover length -> where its 4 thumbnails sit in that
 *           generation's F10xx_<gen>.ithmb files
 * A track is reused when its pid (base + relative path) and size match; a thumbnail is
 * reused when its album's cover still comes from the same track with the same cover length. */
#include "ns.h"
#include "ns_art.h"

typedef struct {
    int64_t pid; uint32_t size, cover_off, cover_len;
    int32_t track, track_count, disc, disc_count, year, compilation, fmt, channels, bitrate;
    uint32_t ms, samplerate;
    const char *rel, *title, *artist, *album_artist, *album, *composer, *genre;
} ns_cache_track;

typedef struct { int64_t song; uint32_t cover_len, file_size; ns_thumb t[4]; } ns_cache_image;

typedef struct {
    uint8_t *buf;                       /* whole file; strings point into it */
    int gen;                            /* ithmb generation the images refer to (0 = none) */
    ns_cache_track *tracks; int ntracks;
    ns_cache_image *images; int nimages;
} ns_cache;

bool ns_cache_load(const char *root, ns_cache *c);           /* false = no usable cache (c zeroed) */
const ns_cache_track *ns_cache_find_track(const ns_cache *c, int64_t pid);
const ns_cache_image *ns_cache_find_image(const ns_cache *c, int64_t song, uint32_t cover_len, uint32_t file_size);
void ns_cache_free(ns_cache *c);
bool ns_cache_save(const char *root, int gen, const ns_track *tracks, int ntracks);   /* images from ns_art */
#endif
