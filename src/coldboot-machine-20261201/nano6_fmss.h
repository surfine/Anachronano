/*
 * nano6_fmss.h -- FMSS (NAND controller) model for the iPod nano 6G machine.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef NANO6_FMSS_H
#define NANO6_FMSS_H

#include "exec/memory.h"
#include "hw/irq.h"

void nano6_fmss_attach(MemoryRegion *parent, hwaddr base, qemu_irq irq);
void nano6_fmss_attach_path(MemoryRegion *parent, hwaddr base, qemu_irq irq,
                            const char *nand_path);

/* Sparse dirty/erased NAND overlay persistence for save states. */
bool nano6_fmss_save_overlay(const char *path);
bool nano6_fmss_load_overlay(const char *path);
void nano6_fmss_clear_overlay(void);
/* Live reload of NANO6_VOLUME (or unset to return to base NAND) + clear COW overlay. */
bool nano6_fmss_reload_volume(void);

#endif /* NANO6_FMSS_H */
