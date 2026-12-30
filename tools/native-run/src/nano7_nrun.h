/*
 * nano7_nrun.h -- native execution of RetailOS code on an ARMv7 host
 * (iPod touch 4, iOS 5). See nano7_nrun.c.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef HW_ARM_NANO7_NRUN_H
#define HW_ARM_NANO7_NRUN_H

/* main(), before anything allocates: reserve the guest's fixed addresses
 * and drop the part of the dyld shared cache that covers nano MMIO.
 * Does nothing unless NANO7_NRUN is set in the environment. */
void nano7_nrun_early_init(void);

/* Host memory for a guest RAM region at its guest address, or NULL when
 * native execution is off (the caller then allocates as before). */
void *nano7_nrun_ram(uint32_t base, uint32_t size);

/* Save states (nano7_ui.c), with the VM stopped: pristine=true puts the
 * guest's own instructions back over every patched site, so the RAM dump
 * is what a machine without native execution would hold; false patches
 * them again. A state loaded before native execution starts needs
 * nothing: activation patches the loaded RAM. */
void nano7_nrun_set_pristine(bool pristine);

/* Before one is read into RAM, with the VM stopped. */
void nano7_nrun_before_load(void);

/* After a save state is loaded (nano7_ui.c).  A state saved with the MMU on
 * can come back with DACR 0 (all domains no access; cause not found yet),
 * and then every access faults.  Like NanoEmu's snapshot resume (nano7.c,
 * "flat VA=PA via the snapshot's L1 table, all domains manager"), set all
 * domains to manager; RetailOS's L1 table maps VA=PA. */
void nano7_nrun_after_load(void);
/* The guest asked for a reboot that is done as a real cold boot
 * (nano7.c, VM stopped): put the guest's code back and stay off. */
void nano7_nrun_guest_reset(void);
/* QEMU's cpreg list keeps stale values for some secure-bank AArch32 cp15
 * registers (DACR_S has no AArch64 twin), so a saved state loses them.
 * Keep a raw copy of env->cp15 next to devices.vmstate and put it back
 * after the device load.  Same binary only (checked by size). */
bool nano7_nrun_save_cp15(const char *dir);
bool nano7_nrun_load_cp15(const char *dir);

/* Ticks of the guest's OS that would only count (BQL held): how many from
 * now on, and count n of them. For nano7_timer.c, whose side of it follows:
 * the vCPU thread waits for work (from _ahead to _back), and the tick that
 * is pending was counted. */
unsigned nano7_nrun_tick_room(void);
void nano7_nrun_tick_count(unsigned n);
extern bool nano7_tick_wait;
void nano7_tick_ahead(void);
void nano7_tick_back(void);
bool nano7_tick_due(void);

/* Hooks called from accel/tcg (function pointers live there so common
 * code does not depend on this file). */
struct CPUState;
extern bool (*nano7_nrun_try_hook)(struct CPUState *cpu);
extern bool (*nano7_nrun_pc_hook)(struct CPUState *cpu, uint64_t pc);
extern void (*nano7_nrun_tbgen_hook)(void *host_pc, uint64_t ram_addr);
extern void (*nano7_nrun_kick_hook)(struct CPUState *cpu);

#endif
