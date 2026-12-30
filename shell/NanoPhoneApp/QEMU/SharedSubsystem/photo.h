/* photo.h -- iOS's photos for the nano: "Photo Database" and the pictures */
#ifndef PHOTO_H
#define PHOTO_H
#include <stdint.h>
#include <stdio.h>

/* The nano's two sizes, raw RGB565.  The large ones are not kept: the
 * emulator (nano7_photo.c) asks for one when the nano looks at the photo.  In
 * the nano's file they stand PHOTO_STEP bytes apart. */
#define PHOTO_W         480
#define PHOTO_H_        864
#define PHOTO_BYTES     (PHOTO_W * PHOTO_H_ * 2)
#define PHOTO_STEP      (26 * 32768)
#define PHOTO_SMALL     (80 * 80 * 2)
#define PHOTO_MAX       5000        /* one file may have 4 GB */

typedef struct Photo {
    char *path;
    int64_t date;                   /* seconds since 1970, UTC */
    int w, h;                       /* its size inside a large frame */
    int slot;                       /* its frame in the small file */
} Photo;

typedef struct PhotoAlbum {
    char *name;
    int n, *photo;                  /* numbers in the list of photos */
} PhotoAlbum;

/* the size in a large frame, and the middle of it as 80 x 80; 0: done */
int photo_render(const char *path, int *w, int *h, uint8_t small[PHOTO_SMALL]);

/* the large one, w x h of it in the middle of black; 0: done, else black;
 * path NULL: any picture, so that the next one goes faster */
int photo_frame(const char *path, int w, int h, uint8_t px[PHOTO_BYTES]);

/* a JPEG of w x h in the file `to`, from which photo_frame() is much faster;
 * 0: done, 1: it would not be, -1: failed */
int photo_copy(const char *path, int w, int h, const char *to);

/* The nano 6 has formats of its own (1093 and 1092) and a square frame. */
#define PHOTO6_SIDE     512
#define PHOTO6_BYTES    (PHOTO6_SIDE * PHOTO6_SIDE * 2)
void photo_for_six(int on);

/* the database: all photos, then the albums; 0: done */
int photo_db(FILE *f, int n, const Photo *p, int albums, const PhotoAlbum *a);
#endif
