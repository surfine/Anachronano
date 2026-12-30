/*
 * nano7_fmc.h -- minimal stateful PPN NAND flash controller (FMC) model
 * for the iPod nano 7G machine. See nano7_fmc.c.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef NANO7_FMC_H
#define NANO7_FMC_H

#include "exec/memory.h"
#include "hw/irq.h"

void nano7_fmc_attach(MemoryRegion *parent, hwaddr base, qemu_irq irq);
/* ctx resume: mark the sequence in flight at capture time as finished */
void nano7_fmc_fmss_resume_done(void);
/* ctx resume: the next kick with no sequence base (armed before capture)
 * completes successfully */
void nano7_fmc_fmss_resume_kick(void);

/* NAND page store: store = backing file (NULL: temp file), miss =
 * "blank"|"oracle", disk = 4 KB-sector disk image for oracle misses,
 * disk_off = FTL LBA of its sector 0 (a disk-mode dd of the iPod is the
 * data volume only: MBR + FAT32 partition; the image starts at FTL LBA
 * 49216 (0xc040) on the snap6 device) */
/* patch = N7PATCH1 file of whole 4 KB blocks by FTL LBA (tools/disk_patch.py:
 * replace files on the emulated disk without touching the image), served
 * first. rsrc = "FILE[@LBA]": the resource partition (the firmware MSE's rsrc
 * img1 blob, see tools/extract_rsrc.py) for oracle misses from FTL LBA
 * 0x3f2 on; the OS reads UI images (Resources/UI/SilverImagesDB) there */
void nano7_fmc_nand_config(const char *store, const char *miss,
                           const char *disk, const char *disk_off,
                           const char *rsrc, const char *patch);

/* NanoEmu.app's music import: lay app_file over the existing app_path
 * (a homebrew .hbapp) and add every file of the host folder import_dir to
 * the volume folder import_path, as an overlay served before nand-patch=
 * (nano7_diskfs.c). Needs nand-disk=. nano7_fmc_disk_rebuild() rescans the
 * folder (call it before reloading the boot state). */
void nano7_fmc_disk_extras(const char *app_path, const char *app_file,
                           const char *import_path, const char *import_dir);
void nano7_fmc_disk_rebuild(void);
const char *nano7_fmc_import_dir(void);

/* count 4 KB blocks of the disk from lba on, as the OS's flash translation
 * layer numbers them, to guest RAM (or to buf) without that layer: only from
 * the partitions that are never written; false: not possible, ask the OS */
#define NANO7_NAND_FIXED    49216       /* from here on the data partition */
bool nano7_fmc_lba_read(uint32_t lba, uint32_t count, uint32_t dram,
                        uint8_t *buf);
bool nano7_fmc_lba_one(uint32_t lba, uint8_t *buf);
void nano7_fmc_lba_written(uint32_t lba, uint32_t count);
/* the block is as it was when the OS was installed */
bool nano7_fmc_lba_fixed(uint32_t lba);

/* what is known about where the blocks lie, for the next start */
#define NANO7_NAND_RUNS     128
typedef struct NandRun {
    uint32_t lba;                       /* first block of the page */
    int32_t slot, step;                 /* pages on by, 0: not known yet */
} NandRun;
void nano7_fmc_lba_runs(NandRun *run, uint32_t *n, bool set);
/* the store file: size, date; false: it is written to */
bool nano7_fmc_store_id(uint64_t id[2]);

/* save state: copy the NAND page store out to / back in from a file */
bool nano7_fmc_store_save(const char *path);
bool nano7_fmc_store_load(const char *path);
/* live reload of nand.n7pg after an in-app Disk Mode rebuild */
bool nano7_fmc_reload_store(const char *path);

#endif
