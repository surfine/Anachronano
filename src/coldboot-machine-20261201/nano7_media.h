/*
 * nano7_media.h -- the iOS media library on the nano's own disk
 * (NANO7_MEDIA=DIR, nano7_media.c).
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef NANO7_MEDIA_H
#define NANO7_MEDIA_H

#include <stdbool.h>
#include <stdint.h>
#include "nano7_share.h"

/* the places in the OS (RetailOS 1.1.2, all Thumb) where it is asked */
enum {
    NANO7_MEDIA_READ,           /* entry of the disk's read function */
    NANO7_MEDIA_READ_END,       /* its return */
    NANO7_MEDIA_WRITE,          /* entry of the write function */
    NANO7_MEDIA_POST,           /* entry of "a computer took the disk" */
    NANO7_MEDIA_UI,             /* the UI thread waits for a message */
    NANO7_MEDIA_PLAYED,         /* the OS counts a song: played to its end, */
    NANO7_MEDIA_SKIPPED,        /* skipped, */
    NANO7_MEDIA_RATED,          /* rated */
    NANO7_MEDIA_WINDOW,         /* entry of the function for small reads */
    NANO7_MEDIA_HEARD,          /* a podcast is played now: no longer new */
    NANO7_MEDIA_PLACE_AT,       /* where to go on from the next time */
    NANO7_MEDIA_STARS,          /* stars are given in the player's page */
    NANO7_MEDIA_FILM,           /* the H.264 driver starts with a picture, */
    NANO7_MEDIA_FILM_END,       /* and closes the film */
    NANO7_MEDIA_FILM_CLOCK,     /* which picture is due: by the sound */
    NANO7_MEDIA_SHARE,          /* the functions for files: nano7_share.h */
    NANO7_MEDIA_IDLE = NANO7_MEDIA_SHARE + NANO7_SHARE_PLACES,
                                /* entry of the I2C read function; the last */
    NANO7_MEDIA_PLACES
};
extern const uint32_t nano7_media_place[NANO7_MEDIA_PLACES];
extern const int nano7_media_places;

extern bool nano7_media_on;

/* Initialize (or refresh) NANO7_MEDIA state; safe to call both from the
 * constructor and explicitly inside nano_qemu_main() after setenv(). */
void nano7_media_init(void);

/* At place k with registers r[0..14]: true = go to r[14] (a return with r),
 * false = on with the instruction at the place, with r. */
bool nano7_media_hook(int k, uint32_t *r);

/* Let the OS play these songs (persistent ids) in this order, from song
 * `index` at `ms`; play false: paused there.  Then ask for the state: 1 =
 * being done, 0 = done, -1 = the OS would not. */
void nano7_media_song(const uint64_t *id, unsigned n, unsigned index,
                      uint32_t ms, uint32_t repeat, bool play);
int nano7_media_song_state(void);
/* pause, or go on, at once; false: not possible now.  cancel: if it has not
 * begun */
bool nano7_media_play(bool play);
void nano7_media_play_cancel(void);
/* the songs the OS plays now, in its order; their number (0: none) */
unsigned nano7_media_queue(uint64_t *id, unsigned max, unsigned *index,
                           unsigned *repeat);

/* something is asked of the OS's UI thread that it has not begun; it may
 * sleep: wake it at the next I2C read (nano7_osui_wake()) */
bool nano7_media_waits(void);
void nano7_media_wake(void);

/* nano7_pmu.c: tell the app (NANO7_STAT_*) */
void nano7_link_stat(uint64_t id, unsigned kind, unsigned n);
/* ms until the sound is heard, by the app (nano7_link.h) */
uint32_t nano7_link_late(void);

/* what a saved state needs of this: slot/media.bin */
bool nano7_media_save(const char *path);
bool nano7_media_load(const char *path);
void nano7_media_after_reboot(void);    /* keep disk overlay, drop in-flight RAM state */
void nano7_media_unsaved(void);         /* there will be no such state */

#endif
