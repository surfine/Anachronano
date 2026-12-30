/*
 * nano6_link.h -- the nano 6's own state for the link with the iOS app
 * (nano6_link.c; the app's side is ios/link.m).
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef NANO6_LINK_H
#define NANO6_LINK_H

#include <stdbool.h>

/* Start the link: the shared memory (NANO6_LINK), the poll timer. */
void nano6_link_init(void);

/* The code the panel is to show: the OS wrote one, the app may have a level
 * of its own. */
unsigned nano6_link_backlight(unsigned guest_code);

/* Whether the panel is lit: the OS says, the app may blank it. */
bool nano6_link_lit(bool guest_lit);

/* A volume key was pressed (the nano's own, or the app's buttons). */
void nano6_link_volume(int delta);

#endif /* NANO6_LINK_H */
