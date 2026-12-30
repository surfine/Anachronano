/*
 * nano7_photo.h -- iOS's photos as pixels for the nano, made when it reads
 * them. See nano7_photo.c.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef NANO7_PHOTO_HEADER
#define NANO7_PHOTO_HEADER

#define NANO7_PHOTO_W       480
#define NANO7_PHOTO_H       864
#define NANO7_PHOTO_BYTES   (NANO7_PHOTO_W * NANO7_PHOTO_H * 2)
/* from one to the next: whole clusters of the nano's disk, so that a read of
 * one photo does not want the end of the one before */
#define NANO7_PHOTO_STEP    (26 * 32768)

typedef struct Nano7Photos Nano7Photos;

/* list: the text file of tools/medialib; never NULL (then all is black) */
Nano7Photos *nano7_photos_open(const char *list);
/* the OS shows the small ones: get the helper going, it takes a while */
void nano7_photos_soon(void);
/* 0: nano7_photos_read() of this part will not wait.  Else the picture is
 * being made now: ask again in so many ms. */
unsigned nano7_photos_wait(Nano7Photos *p, uint64_t off, size_t len);
/* len bytes at off, as if the frames stood in a file, STEP bytes apart.
 * Waits for the picture if it has to be made first. */
void nano7_photos_read(Nano7Photos *p, uint64_t off, uint8_t *b, size_t len);
void nano7_photos_close(Nano7Photos *p);

#endif
