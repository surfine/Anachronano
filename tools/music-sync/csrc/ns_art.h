#ifndef NS_ART_H
#define NS_ART_H
#include <stdint.h>
#include <stdbool.h>
/* Album artwork: ArtworkDB + F1010/F1013/F1015/F1016_1.ithmb under artdir.
 * Usage: begin(); for each album: lookup/add/remember; end(). */
typedef struct { uint32_t off; uint16_t fmt, size, vpad, hpad, h, w; uint8_t seg, pad; } ns_thumb;   /* one thumbnail in F<fmt>_<seg>.ithmb */
/* new covers go into set new_seg (1..9): F10xx_<new_seg>.ithmb */
void ns_art_begin(const char *artdir, int new_seg);
void ns_art_seg_path(char *p, const char *dir, int fmt, int seg);
int  ns_art_lookup(int64_t album_pid);                 /* -1 unknown, 0 no art, else cache id */
void ns_art_remember(int64_t album_pid, int id);
int  ns_art_add(int64_t album_pid, int64_t song_pid, const void *cover, uint32_t len);  /* returns cache id or 0 */
int  ns_art_add_copy(int64_t album_pid, int64_t song_pid, uint32_t cover_len, const ns_thumb old[4]);  /* copy into the new set */
int  ns_art_add_ref(int64_t album_pid, int64_t song_pid, uint32_t cover_len, const ns_thumb old[4]);   /* keep in place */
uint32_t ns_art_used_mask(void);                       /* bit n = set n referenced */
void ns_art_remove_unused(const char *artdir, uint32_t keep_mask);
int  ns_art_end(void);                                 /* finishes the ithmb files, returns cover count */
bool ns_art_write_db(void);                            /* writes ArtworkDB (call after the library succeeded) */
int  ns_art_image_count(void);                         /* valid after ns_art_end, until ns_art_release */
void ns_art_image(int i, int64_t *song, uint32_t *cover_len, const ns_thumb **thumbs);
void ns_art_release(void);                             /* free tables + decode arena */
void ns_art_remove_seg(const char *artdir, int seg);   /* delete F10xx_<seg>.ithmb */
#endif
