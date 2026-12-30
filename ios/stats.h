// SPDX-License-Identifier: MIT
/* stats.h -- the nano's play counts, for iOS's library (stats.m) */
#ifndef NANO_STATS_H
#define NANO_STATS_H

#include "coldboot-machine-20261201/nano7_link.h"

/* main thread, four times a second: take what the nano has counted */
void nano_stats_tick(Nano7Link *l);

#ifdef __OBJC__
#include "testhooks.h"
#ifdef NANO_TEST
#define NANO_MEDIA_DIR      TEST_DIR "media/"
#else
#define NANO_MEDIA_DIR      "/var/mobile/nanoontouch4/media/"
#endif
#define NANO_STATS_ALLOWED  NANO_MEDIA_DIR "stats-on"

/* iOS's music library, open for writing (nil: not now), its file, and the
 * queue on which it is used */
id nano_library(void);
NSString *nano_library_path(void);
dispatch_queue_t nano_library_queue(void);
#endif

#endif
