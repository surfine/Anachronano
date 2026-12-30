/*
 * nano7_lists.h -- the playlists made, changed and deleted on the nano, its
 * voice memos and its workouts; see nano7_lists.c.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef NANO7_LISTS_H
#define NANO7_LISTS_H

#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "nano7_diskfs.h"

#define NANO7_LISTS_DIR "/iPod_Control/iTunes"
#define NANO7_LISTS_PRE "Playlist_"     /* GeniusPlaylist_, too */
#define NANO7_MEMOS_DIR "/Recordings"
/* the workouts: RUNS_DIR "/nikeinternal/latest", walks in "pedometer" */
#define NANO7_RUNS_DIR  "/iPod_Control/Device/Trainer/Workouts/Empeds"
enum { NANO7_AT_LISTS, NANO7_AT_MEMOS, NANO7_AT_RUNS, NANO7_AT_WALKS,
       NANO7_ATS };

/* A voice memo is "YYYYMMDD HHMMSS[ <label>].m4a", a workout
 * "YYYY-MM-DD HH;MM;SS.xml": how much of the name says when it was, and by
 * that which one it is; 0: it is neither.  At each full hour the OS writes what
 * there is of a walk: that has ".xml.wtmp". */
static inline int nano7_rec_key(const char *name)
{
    static const char *const form[] = { "00000000 000000",
                                        "0000-00-00 00;00;00" };
    int i;

    for (int k = 0; k < 2; k++) {
        for (i = 0; form[k][i]; i++) {
            if (form[k][i] == '0' ? name[i] < '0' || name[i] > '9' :
                                    name[i] != form[k][i]) {
                break;
            }
        }
        if (!form[k][i]) {
            return k && strcmp(name + i, ".xml") ? 0 : i;
        }
    }
    return 0;
}

/* a 4 KB block the OS writes: is it a part of what this is about? */
bool nano7_lists_block(const uint8_t *b);

/* files: those in the folder now (Nano7DiskText), id: the library they lie
 * over.  fresh: that library is a new one; a file that is gone went with the
 * old one, nobody deleted it.  Writes dir/lists if that says something else.
 * true: look again in NANO7_LISTS_AGAIN ms */
bool nano7_lists_look(const char *dir, const char *id, GPtrArray *files,
                      bool fresh);
#define NANO7_LISTS_AGAIN 5000

/* the same for the voice memos and the workouts: writes dir/memos.  files NULL:
 * there is no such folder. */
bool nano7_memos_look(const char *dir, const char *id, GPtrArray *files,
                      bool fresh);

/* A new library is to go in: what was done on the nano to those in files
 * (Nano7DiskFile, host has a line for each), and iOS has not seen to, stays. */
void nano7_memos_keep(const char *dir, GPtrArray *files, GPtrArray *host);

/* path: Playlist_<pid in hex>.plist.  The file this list is in now, if what it
 * says is no newer than time; else NULL. */
const char *nano7_lists_old(const char *path, int64_t time);

/* a part of slot/media.bin, behind the marks; at: where the folders are, all
 * NANO7_ATS */
bool nano7_lists_save(FILE *f, const Nano7DiskDir *at);
void nano7_lists_load(FILE *f, Nano7DiskDir *at);

#endif
