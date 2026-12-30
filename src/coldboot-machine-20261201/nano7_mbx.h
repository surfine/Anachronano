/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef NANO7_MBX_H
#define NANO7_MBX_H

#include "exec/memory.h"
#include "hw/irq.h"

#define TYPE_NANO7_MBX "nano7-mbx"
#define NANO7_IRQ_MBX 53

/* Maps all seven apertures at their fixed SoC addresses. */
void nano7_mbx_attach(MemoryRegion *parent, qemu_irq irq);
/* nano 6 variant: w5_sync_400 reports a W5 sync barrier with status bit 10
 * (0x400) instead of the shared 0x420 event. */
void nano7_mbx_attach_nano6(MemoryRegion *parent, qemu_irq irq,
                            bool w5_sync_400);

/* the renderer's cumulative workload counters (zeros before attach) */
struct MbxrStats;
void nano7_mbx_stats(struct MbxrStats *st);

/* lock-free fast path for nano 6 MBX 2D (W5, 0x3ba00000) non-sync writes */
bool nano7_mbx_w5_fast(uint32_t v);
/* lock-free read of MBX core status / FIFO occupancy (+0x12c) */
bool nano7_mbx_status_fast(uint32_t *v);

#endif
