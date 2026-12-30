/*
 * nano7_pke.h -- public key engine (0x3d000000) for the iPod nano 7G.
 * See nano7_pke.c.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef NANO7_PKE_H
#define NANO7_PKE_H

#include "exec/memory.h"

void nano7_pke_attach(MemoryRegion *parent, hwaddr base);

#endif
