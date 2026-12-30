/*
 * nano7_picmem.h -- more memory for the OS's pictures (nano7_picmem.c).
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef NANO7_PICMEM_H
#define NANO7_PICMEM_H

#include <stdbool.h>
#include <stdint.h>

#define NANO7_PICMEM_PLACE  0x08075214u
#define NANO7_PICMEM_OP     0x47700000u     /* bx lr; - */

/* at PLACE with registers r[0..14]; true: go to r[14] */
bool nano7_picmem_hook(uint32_t *r);

#endif
