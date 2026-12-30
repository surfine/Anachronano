// SPDX-License-Identifier: MIT
/* memos.h -- the nano's voice memos and iOS's (memos.m) */
#ifndef NANO_MEMOS_H
#define NANO_MEMOS_H

/* main thread, four times a second: take what has been done to them */
void nano_memos_tick(void);

/* not the main thread, the nano is saved: give iOS what was recorded last; it
 * may take minutes, while iOS's own app is open */
void nano_memos_leave(void);

/* the app as its own helper; 1: that was all, end with *status */
int nano_memos_main(int argc, char **argv, int *status);

#endif
