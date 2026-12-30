/*
 * nano7_apps.h -- serve /Apps and /Library/resident.hbapp from a host folder
 * (NANO7_APPS=DIR) at the Pixo OS file-API layer, without touching the NAND
 * image or conflicting with nano7_media's FAT32 overlay.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef NANO7_APPS_H
#define NANO7_APPS_H

#include <stdbool.h>
#include <stdint.h>

/* Scan NANO7_APPS once at startup and latch its directory tree & fingerprint. */
void nano7_apps_init(void);

/* True when NANO7_APPS is configured and provides Apps/ or Library/resident.hbapp. */
bool nano7_apps_active(void);

/* 64-bit FNV-1a fingerprint of the latched NANO7_APPS tree (0 when inactive). */
uint64_t nano7_apps_fp(void);

/* Read saved fingerprint from <slot_dir>/apps.fp (returns 0 if absent). */
uint64_t nano7_apps_read_fp(const char *slot_dir);

/* Write latched fingerprint to <slot_dir>/apps.fp (omits file when fp == 0). */
bool nano7_apps_write_fp(const char *slot_dir);

/* Close any open guest file/dir slots (called on state load or reboot). */
void nano7_apps_reset(void);

/* Hook Pixo OS file functions (NANO7_SHARE_* enum) for /Apps and
 * /Library/resident.hbapp. Returns true if handled (return to r[14] with r). */
bool nano7_apps_hook(int k, uint32_t *r);

#endif
