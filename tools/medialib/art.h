// SPDX-License-Identifier: MIT
/* art.h -- cover pictures for the nano: four sizes in RGB565, ArtworkDB */
#ifndef ART_H
#define ART_H
#include <stdint.h>
#include <stdio.h>

#define ART_SIZES 4
extern const struct art_size { int id, w, h, bytes; } art_size[ART_SIZES];

/* The picture (JPEG, PNG) in all four sizes, one after the other; 0: done */
int art_render(const void *img, size_t len, uint8_t *out);
#define ART_BYTES (115200 + 5000 + 6728 + 6612)

/* the first picture inside an MPEG-4 file (malloc), or NULL */
void *art_from_m4a(const char *path, size_t *len);

/* ArtworkDB for n songs: song[i] uses frame slot[i] of the .ithmb files and
 * gets the picture number ART_FIRST + i; 0: done */
#define ART_FIRST 101
int art_db(FILE *f, int n, const int64_t *song, const int *slot);
#endif
