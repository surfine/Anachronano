/*
 * nano7_iosglue.c -- stub hostpad / macmenu / timer-tick hooks for headless,
 * macOS desktop, and iOS builds.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include "nano7_hostpad.h"
#include "nano7_macmenu.h"

void nano7_hostpad_init(void) {}
void nano7_macmenu_init(void) {}

void nano7_tick_ahead(void);
void nano7_tick_back(void);
__attribute__((weak)) void nano7_tick_ahead(void) {}
__attribute__((weak)) void nano7_tick_back(void) {}
