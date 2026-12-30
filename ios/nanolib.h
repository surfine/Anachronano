// SPDX-License-Identifier: MIT
/*
 * nanolib: build the emulated nano 7's music volume on the device.
 * See README.md in this folder.
 */
#ifndef NANOLIB_H
#define NANOLIB_H

#include <stddef.h>
#include <stdint.h>

/*
 * The FireWire GUID the emulated nano reports (16 upper-case hex digits),
 * read from the syscfg page ('FwId') of a cold-boot NAND. 0 on success.
 */
int nanolib_nand_guid(const char *nand_path, char guid[17]);

/*
 * 0 if nand_path can be a base for nanolib_nand_build (an N7PG store as
 * nandgen4.py writes it, never booted); otherwise -1 and the reason in err.
 */
int nanolib_nand_check(const char *nand_path, char *err, size_t errlen);

/*
 * Write out_nand: base_nand (a NAND as tools/coldboot/nandgen4.py writes it,
 * never booted, or an earlier output of this function) with the files of the
 * host folder add_root merged into its music volume, laid out as nandgen4.py
 * would lay out the merged folder. Files in add_root replace files of the same
 * path. 0 on success; otherwise a message in err.
 */
int nanolib_nano6_export(const char *volume, const char *overlay,
                         const char *dest, char *errbuf, size_t len);
int nanolib_nano6_volume(const char *root, const char *out, char *err, size_t len);
int nanolib_sign_cbk(const char *locations_itdb, const char *out_cbk,
                     const uint8_t guid[8], char *errbuf, size_t errlen);
int nanolib_nand_build(const char *base_nand, const char *add_root,
                       const char *out_nand, char *err, size_t errlen);

/*
 * Rebuild out_nand like nanolib_nand_build, but the volume's files and
 * folders are taken from root alone: files of base_nand that are not in root
 * are dropped and folders that are not in root disappear (the iPod disk
 * mode). base_nand must still be a never-booted store; it supplies the
 * firmware partition and the VFL pages. progress, if given, receives the
 * bytes written of the output's total while the build runs. 0 on success.
 */
typedef void (*nanolib_progress_fn)(void *ctx, uint64_t done, uint64_t total);
int nanolib_nand_build_replace(const char *base_nand, const char *root,
                               const char *out_nand, nanolib_progress_fn progress,
                               void *ctx, char *err, size_t errlen);

/* Bytes that nanolib_nand_build_replace(base_nand, root, ...) will write. */
int nanolib_nand_estimate(const char *base_nand, const char *root,
                          uint64_t *bytes, char *err, size_t errlen);

/*
 * Write the data volume of nand_path into the host folder out_root (made if
 * it does not exist): every file and folder, empty ones included. nand_path
 * may be a never-booted store or one that has been booted; the copy of each
 * 4 KB sector with the highest sequence number is the one written. 0 on
 * success; otherwise a message in err.
 */
int nanolib_nand_extract(const char *nand_path, const char *out_root,
                         char *err, size_t errlen);

typedef void (*nanolib_log_fn)(void *ctx, const char *line);

/*
 * The whole step: the stage folder holds Music/ (songs, any layout). Writes
 * the GUID file NanoSync signs with, builds the library (iPod_Control/) in
 * the stage folder, then out_nand from base_nand plus the stage folder.
 * The builder's log lines go to fn. Not reentrant (NanoSync keeps globals).
 * 0 on success; *tracks = songs in the library.
 */
int nanolib_make_library(const char *base_nand, const char *stage,
                         const char *out_nand, nanolib_log_fn fn, void *ctx,
                         int *tracks, char *err, size_t errlen);

#endif
