/*
 * nano7_busy.h -- the OS's notes of what it is busy with (nano7_busy.c).
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef NANO7_BUSY_H
#define NANO7_BUSY_H

#include <stdbool.h>
#include <stdint.h>

#define NANO7_BUSY_BEGIN    0x08035cd2u
#define NANO7_BUSY_BEGIN_OP 0x20009000u     /* movs r0, #0; str r0, [sp] */
#define NANO7_BUSY_END      0x08055d4cu
#define NANO7_BUSY_END_OP   0xb5302500u     /* push {r4, r5, lr}; movs r5, #0 */

/* at BEGIN or END with registers r[0..14]; true: go to r[14] */
bool nano7_busy_hook(uint32_t *r, bool begin);

#endif
