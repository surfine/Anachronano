/*
 * nano7_share.h -- folders of the nano's disk that are iOS's contacts,
 * calendar, reminders and notes; see nano7_share.c.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef NANO7_SHARE_H
#define NANO7_SHARE_H

#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>

/* the OS's functions for files, at their entry: X(name, address) in the order
 * of nr_hle[] in nano7_nrun.c */
#define NANO7_SHARE_LIST(X)                                                 \
    X(OPEN,   0x084137a8)   /* (file, path, only to read, volume, ..) */    \
    X(READY,  0x08417e18)   /* (file): 1 = it is open */                    \
    X(READ,   0x0841cddc)   /* (file, bytes, to, &got): 0 = done */         \
    X(WRITE,  0x0841ba42)   /* (file, bytes, from, &put): 0 = done */       \
    X(CUT,    0x0841b09e)   /* (file, length) */                            \
    X(FLUSH,  0x0840718c)   /* (file) */                                    \
    X(CLOSE,  0x08423be0)   /* (file) */                                    \
    X(EXISTS, 0x0841bb7c)   /* (path, volume) */                            \
    X(REMOVE, 0x0840ad9c)   /* (path, volume): 0 = done */                  \
    X(MKDIR,  0x083fbf22)   /* (path, volume): 0 = done, 13 = was there */  \
    X(SIZE,   0x08049598)   /* (path, &64 bits, volume): 0 = done */        \
    X(ATTR,   0x083fa026)   /* (path, &byte, volume); bit 0: a folder */    \
    X(LIST,   0x08417b94)   /* (list, path, recursive, volume) */           \
    X(NEXT,   0x08417392)   /* (list, &path object, &a folder?): bool */    \
    X(LISTED, 0x084178a8)   /* (list) */

enum {
#define X(name, at) NANO7_SHARE_##name,
    NANO7_SHARE_LIST(X)
#undef X
    NANO7_SHARE_PLACES
};

/* As nano7_media_hook: true = go to r[14] with r, false = the OS's own way.
 * dir: NANO7_MEDIA */
bool nano7_share_hook(int k, const char *dir, uint32_t *r);

/* a part of slot/media.bin, behind the voice memos; f NULL: forget all */
bool nano7_share_save(FILE *f);
void nano7_share_load(FILE *f);

#endif
