/*
 * nano7_marks.h -- what iOS's library says of single items: stars, "played",
 * the place to go on from (nano7_marks.c; for nano7_media.c only).
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef NANO7_MARKS_H
#define NANO7_MARKS_H

#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>

enum { NANO7_MARK_STARS, NANO7_MARK_HEARD, NANO7_MARK_PLACE, NANO7_MARKS };

/* DIR/marks, if it is new and for the library `id` */
void nano7_marks_look(const char *dir, const char *id);
/* the nano has another library now: what was known is in there */
void nano7_marks_clear(void);
/* The nano sets one itself.  false: it does so because iOS did. */
bool nano7_marks_said(uint64_t id, int what, int32_t value);

/* At NANO7_MEDIA_UI with registers r[0..14]: true = they are a call now.
 * running: one is, nothing else may be put in front. */
bool nano7_marks_hook(uint32_t *r);
/* stars were given in this page: to be taken at the next hook above */
void nano7_marks_page(uint32_t page);
/* "played" is about to be written down: is it not to be?  true: go on at
 * r[14] */
bool nano7_marks_unheard(uint32_t *r);
bool nano7_marks_running(void);

/* a part of slot/media.bin, its last */
bool nano7_marks_save(FILE *f);
void nano7_marks_load(FILE *f);

#endif
