/*
 * nano6_chipid.h -- S5L8723 CHIPID block (0x3D100000) for nano6 bring-up.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef NANO6_CHIPID_H
#define NANO6_CHIPID_H

#include "exec/memory.h"

void nano6_chipid_attach(MemoryRegion *parent, hwaddr base);

#endif /* NANO6_CHIPID_H */
