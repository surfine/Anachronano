/*
 * nano6_touch.h -- iPod nano 6G (S5L8723) SPI2 multitouch controller.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef NANO6_TOUCH_H
#define NANO6_TOUCH_H

#include "exec/memory.h"
#include "hw/irq.h"

#define NANO6_GPIO_TOUCH 0x55           /* port 10 bit 5, active-low level */
#define NANO6_IRQ_SPI2   11

void nano6_touch_attach(MemoryRegion *parent, hwaddr base, qemu_irq irq);

/* Direct 1- or 2-finger multitouch entry point (iOS in-process frontend):
 *   count: 0..2 active fingers
 *   x0, y0, x1, y1: panel coordinates in 0..239
 *   phase: >0 down/move, 0 up/cancel */
void nano6_touch_multitouch(int count, int x0, int y0, int x1, int y1,
                            int phase);

/* Lock-free SPI2 FIFO/status fast path for native-run (nano7_nrun.c). */
bool nano6_touch_fast(uint32_t off, bool wr, uint32_t *v);

#endif
