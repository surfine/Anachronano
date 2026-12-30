// SPDX-License-Identifier: MIT
/*
 * watch.h -- one stopwatch in the nano and in iOS's Clock app (watch.m).
 */
#ifndef NANO_WATCH_H
#define NANO_WATCH_H

#include "coldboot-machine-20261201/nano7_link.h"

/* the nano comes to the front, or starts there: it gets iOS's */
void nano_watch_enter(Nano7Link *l);
/* the app leaves the screen */
void nano_watch_leave(Nano7Link *l, int alive);
/* four times a second while the nano runs */
void nano_watch_tick(Nano7Link *l);

/* Another app of iOS that is not on the screen: end it.  It has saved what it
 * has when it went, reads it again when it is opened, and would put its old
 * copy over what we write if it lived on. */
void nano_app_end(const char *name);
/* the user's processes whose names begin like this get the signal (0: none);
 * orphans: only those that are nobody's child any more.  How many there are */
int nano_app_signal(const char *name, int orphans, int sig);

#endif
