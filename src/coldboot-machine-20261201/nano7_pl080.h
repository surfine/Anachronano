/* nano7_pl080.h -- PL080-style DMA controller at 0x38800000. See .c */
#ifndef NANO7_PL080_H
#define NANO7_PL080_H
#include "exec/memory.h"
#include "hw/irq.h"
#define NANO7_IRQ_PL080 29
void nano7_pl080_attach(MemoryRegion *parent, hwaddr base, qemu_irq irq);
void nano7_pl080_reset(void);
#endif
