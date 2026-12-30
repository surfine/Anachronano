// SPDX-License-Identifier: MIT
/*
 * settings.h -- the settings that iOS and the nano both have (settings.m).
 */
#ifndef NANO_SETTINGS_H
#define NANO_SETTINGS_H

#include "coldboot-machine-20261201/nano7_link.h"

/* another QEMU: iOS's again */
void nano_settings_reset(void);
/* iOS's may have changed: the app was not in front */
void nano_settings_look(void);
/* four times a second while the nano runs */
void nano_settings_tick(Nano7Link *l);

#endif
