// SPDX-License-Identifier: MIT
/* lists.h -- the nano's own playlists, for iOS's library (lists.m) */
#ifndef NANO_LISTS_H
#define NANO_LISTS_H

#include <stdint.h>

/* main thread, four times a second: take what has changed */
void nano_lists_tick(void);

/* main thread: 1 if this song is in the library that the nano has now, 0 if it
 * is not, -1 if that is not known.  With another library NANO_LISTS changes. */
int nano_lists_song(uint64_t id);
#define NANO_LISTS  NANO_MEDIA_DIR "lists"

#endif
