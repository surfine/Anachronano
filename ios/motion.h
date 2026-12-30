// SPDX-License-Identifier: MIT
/* motion.h -- the touch 4's accelerometer for the nano (motion.m) */
#ifndef NANO_MOTION_H
#define NANO_MOTION_H

#include "coldboot-machine-20261201/nano7_link.h"

/* main thread, a few times a second; NULL = the nano is not running */
void nano_motion_tick(Nano7Link *l);

#endif
