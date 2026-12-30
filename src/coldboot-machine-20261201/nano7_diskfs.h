/*
 * nano7_diskfs.h -- edits to the emulated iPod's FAT32 data volume as an
 * overlay of 4 KB blocks (NanoEmu.app's music import). See nano7_diskfs.c.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef NANO7_DISKFS_H
#define NANO7_DISKFS_H

/* read the current 4 KB block at an FTL LBA (false: unreadable) */
typedef bool (*nano7_diskfs_read_fn)(void *opaque, uint64_t lba,
                                     uint8_t *blk);

/* build the overlay (FTL LBA -> 4 KB block, g_free'd keys and values):
 * lba0 = FTL LBA of the disk image's block 0; app_file is laid over the
 * existing app_path; every file of the host folder import_dir is added to
 * the volume's folder import_path. Either pair may be NULL. */
GHashTable *nano7_diskfs_build(nano7_diskfs_read_fn rd, void *opaque,
                               int64_t lba0, const char *app_path,
                               const char *app_file, const char *import_path,
                               const char *import_dir);

/* A media library laid into the volume without copying its files
 * (nano7_media.c).  drop: folders to take out first, with all they hold.
 * files: what to put in, in folders made as needed. */
typedef struct Nano7DiskFile {
    char *path;                 /* on the volume */
    uint64_t size;
    int64_t mtime;
    uint64_t lba;               /* out: its first 4 KB block (0: empty); the
                                 * rest follows in one piece */
} Nano7DiskFile;

/* Where a folder is: enough to find its files again without the rest of the
 * volume. */
typedef struct Nano7DiskDir {
    const char *path, *part;    /* in: the folder, and what is in the names
                                 * that matter */
    bool names;                 /* in: only their names do, not what is in
                                 * the files */
    bool make;                  /* in: nano7_diskfs_library() makes it */
    uint32_t spc;               /* 4 KB blocks in a cluster (0: no folder) */
    uint32_t fat, data;         /* FTL LBA of the FAT and of cluster 2 */
    uint32_t nclus, clus;       /* the clusters there are, the folder's first */
} Nano7DiskDir;

typedef struct Nano7DiskText {
    char *name;
    char *data;                 /* and a zero behind it */
    uint32_t size, clus;        /* clus: its first cluster (0: empty) */
} Nano7DiskText;

/* rd returns false for a block it does not have (yet): then the result is
 * false, and *need (uint32_t) has the blocks to get before the next try.
 * True: out is the overlay (GUINT_TO_POINTER(FTL LBA) -> 4 KB block); freed
 * (uint32_t pairs: FTL LBA, count) are the blocks that belong to nobody now.
 * False with *need empty: *err says why it cannot be done.  rd has been asked
 * for all blocks that matter to the ndir folders in dir. */
bool nano7_diskfs_library(nano7_diskfs_read_fn rd, void *opaque, int64_t lba0,
                          char **drop, GPtrArray *files, Nano7DiskDir *dir,
                          int ndir, GHashTable **out, GArray **freed,
                          GArray **need, char **err);

/* The files (Nano7DiskText) in dir; NULL: a block is not there. */
GPtrArray *nano7_diskfs_files(nano7_diskfs_read_fn rd, void *opaque,
                              const Nano7DiskDir *dir);

/* Where one of them is, block by block (uint32_t, FTL LBA); NULL: that cannot
 * be said, or there is less of it than its size. */
GArray *nano7_diskfs_blocks(nano7_diskfs_read_fn rd, void *opaque,
                            const Nano7DiskDir *dir, const Nano7DiskText *t);

#endif
