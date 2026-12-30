// SPDX-License-Identifier: MIT
/* timer.h -- the nano's timer and the one of iOS's Clock app are one
 * (timer.m) */
#ifndef NANO_TIMER_H
#define NANO_TIMER_H

#include "coldboot-machine-20261201/nano7_link.h"

/* Main thread.  The app is in front: the nano takes the timer over.  leave:
 * iOS gets it.  hide, after leave: the nano plays on in the background.
 * tick: four times a second, while the nano answers. */
void nano_timer_enter(Nano7Link *l);
void nano_timer_leave(Nano7Link *l, int alive);
void nano_timer_hide(Nano7Link *l);
void nano_timer_tick(Nano7Link *l);

#endif
