/*
 * nano7_touch.h -- multitouch controller on serial port 2 (0x3d200000,
 * IRQ 11) fed by the host mouse, for the iPod nano 7G machine. See
 * nano7_touch.c.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef NANO7_TOUCH_H
#define NANO7_TOUCH_H

#include "exec/memory.h"
#include "hw/irq.h"

#define NANO7_IRQ_TOUCH_SPI 11

/* needs nano7_gpio_attach() first (report-ready line = GPIO 0x26) */
void nano7_touch_attach(MemoryRegion *parent, hwaddr base, qemu_irq irq);

/* one whole transfer of the OS's driver (touch 4, nano7_nrun.c): 0 done,
 * -1 not possible now, nothing done. rx may be NULL. BQL held. */
int nano7_touch_xfer(const uint8_t *tx, uint8_t *rx, unsigned n);
/* since a finger was on the screen, or a very long time */
int64_t nano7_touch_idle_ms(void);
/* the OS files a touch (r: its registers there); true: go on at r[14] */
#define NANO7_TOUCH_FILE    0x0840480eu
#define NANO7_TOUCH_FILE_OP 0x79012902u     /* ldrb r1, [r0, #4]; cmp r1, #2 */
bool nano7_touch_file_hook(uint32_t *r);
/* its interface takes one */
#define NANO7_TOUCH_TAKE    0x0818a77cu
#define NANO7_TOUCH_TAKE_OP 0xe9d4ce04u     /* ldrd r12, lr, [r4, #16] */
void nano7_touch_take_hook(uint32_t *r);
/* for its self-check: control, transfer control, the two lengths, status,
 * crc of the last reply */
void nano7_touch_peek(uint32_t v[6]);

#endif
