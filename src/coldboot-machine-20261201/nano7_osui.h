/*
 * nano7_osui.h -- things the OS's own UI thread does for the link with iOS:
 * the Clock app's timer and stopwatch, the settings (nano7_osui.c).
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef NANO7_OSUI_H
#define NANO7_OSUI_H

#include <stdbool.h>
#include <stdint.h>
#include "nano7_link.h"

/* one of the OS's models by its number, 0 = none of that class */
uint32_t nano7_os_model(uint32_t number, uint32_t vtable);

/* as they are now; false: the OS has none (yet) */
bool nano7_osui_timer(Nano7Timer *t);
bool nano7_osui_watch(Nano7Watch *w);
/* NANO7_SET_UNKNOWN for what is not there */
void nano7_osui_sets(int32_t set[NANO7_SETS]);

/* Make it this one (a timer with state NONE: its sound only; of the settings
 * those with a bit in the mask).  One job at a time: then ask for the state, 1
 * = being done, 0 = done, -1 = the OS would not.  cancel: if it has not begun */
void nano7_osui_timer_set(const Nano7Timer *t);
void nano7_osui_watch_set(const Nano7Watch *w);
void nano7_osui_sets_set(uint32_t mask, const int32_t set[NANO7_SETS]);
void nano7_osui_activity(void);
int nano7_osui_state(void);
void nano7_osui_cancel(void);
/* a job has been asked for and has not begun */
bool nano7_osui_asked(void);
/* the OS has gone, and a job with it */
void nano7_osui_forget(void);

/* nano7_media.c: at NANO7_MEDIA_UI with registers r[0..14].  hook true: they
 * are a call now.  running: one is, nothing else may be put in front. */
bool nano7_osui_hook(uint32_t *r);
bool nano7_osui_running(void);
/* r = fn(a0..a3, 0, s1, 0 ..), which comes back to the place; was = the
 * registers there */
void nano7_osui_call(uint32_t *r, const uint32_t *was, uint32_t fn,
                     const uint32_t a[4], uint32_t s1);
bool nano7_osui_call_ok(void);
/* the same on any thread, at any place (Thumb code) */
void nano7_os_call(uint32_t *r, const uint32_t *was, uint32_t fn,
                   const uint32_t a[4], uint32_t s1, uint32_t back);
/* on another thread, at the place `back`: true = r is a call now that wakes
 * the UI thread; false: it is not asleep */
bool nano7_osui_wake(uint32_t *r, const uint32_t *was, uint32_t back);

/* at each picture the OS sends to the panel, on the vCPU: the OS's timers get
 * the CPU also on a page that takes all of it */
void nano7_osui_timers(void);

#endif
