/*
 * nano6.h -- public hooks for the iPod nano 6G (S5L8723) machine model.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef NANO6_H
#define NANO6_H

#include <stdbool.h>
#include <stdint.h>

/* True when the running QEMU machine is "nano6". */
bool nano6_is_active(void);

/* Fast-path timer & plain-register hooks for native execution on ARMv7 hosts (nano7_nrun.c). */
bool nano6_timer_fast_read(uint32_t offset, uint32_t *v);
bool nano6_timer_write_locked(uint32_t offset, uint32_t val);
uint32_t **nano6_timer_fields(uint32_t *base, unsigned *nwords);
uint32_t *nano6_clk_field(uint32_t off, bool wr);
uint32_t *nano6_blk_field(uint32_t base, uint32_t off, bool wr);
uint32_t *nano6_dsi_field(uint32_t off, bool wr);

/* Adaptive TE pacing hooks for native execution (mirroring nano7_lcd.c). */
extern bool nano6_lcd_te_waits;
extern bool nano6_lcd_te_idle;
void nano6_lcd_ready(void);
void nano6_lcd_waiting(void);
void nano6_lcd_idle(void);
void nano6_te_on_present(void);

/* Save-state hooks (matching nano7_ui_save_now / nano7_ui_save_sync). */
void nano6_save_state_async(void);
bool nano6_save_state_sync(bool pause_after);
void nano6_load_state_async(void);
bool nano6_checkpoint(bool load);
/* Live hot-switch of nano 6 boot mode (osos/disk/diag) or FAT32 volume. */
bool nano6_hot_reboot(bool reload_volume, bool try_warm_load);

#endif /* NANO6_H */
