/*
 * Host front end of nanolib, for testing against tools/coldboot/nandgen4.py.
 *   nanolib guid <nand> <out-file>          write the GUID to out-file
 *   nanolib build <base-nand> <folder> <out-nand>
 *   nanolib make <base-nand> <stage> <out-nand>   (with NanoSync linked in)
 *   nanolib extract <nand> <out-dir>        write the data volume to a folder
 *   nanolib replace <base-nand> <folder> <out-nand>   build the volume from folder
 *   nanolib estimate <base-nand> <folder>    bytes replace will write
 */
#include <stdio.h>
#include <string.h>

#include "nanolib.h"

#ifdef NANOLIB_WITH_SYNC
static void log_line(void *ctx, const char *line)
{
    (void)ctx;
    fprintf(stderr, "%s\n", line);
}
#endif

int main(int argc, char **argv)
{
    char err[512];

    if (argc == 4 && !strcmp(argv[1], "guid")) {
        char guid[17];
        FILE *f;
        if (nanolib_nand_guid(argv[2], guid) || !(f = fopen(argv[3], "w"))) {
            fprintf(stderr, "nanolib: no GUID in %s\n", argv[2]);
            return 1;
        }
        fputs(guid, f);
        return fclose(f) ? 1 : 0;
    }
    if (argc == 5 && !strcmp(argv[1], "build")) {
        if (nanolib_nand_build(argv[2], argv[3], argv[4], err, sizeof(err))) {
            fprintf(stderr, "nanolib: %s\n", err);
            return 1;
        }
        return 0;
    }
    if (argc == 4 && !strcmp(argv[1], "extract")) {
        if (nanolib_nand_extract(argv[2], argv[3], err, sizeof(err))) {
            fprintf(stderr, "nanolib: %s\n", err);
            return 1;
        }
        return 0;
    }
    if (argc == 5 && !strcmp(argv[1], "replace")) {
        if (nanolib_nand_build_replace(argv[2], argv[3], argv[4], NULL, NULL,
                                       err, sizeof(err))) {
            fprintf(stderr, "nanolib: %s\n", err);
            return 1;
        }
        return 0;
    }
    if (argc == 4 && !strcmp(argv[1], "estimate")) {
        uint64_t bytes = 0;
        if (nanolib_nand_estimate(argv[2], argv[3], &bytes, err, sizeof(err))) {
            fprintf(stderr, "nanolib: %s\n", err);
            return 1;
        }
        printf("%llu\n", (unsigned long long)bytes);
        return 0;
    }
#ifdef NANOLIB_WITH_SYNC
    if (argc == 5 && !strcmp(argv[1], "make")) {
        int tracks = 0;
        if (nanolib_make_library(argv[2], argv[3], argv[4], log_line, NULL,
                                 &tracks, err, sizeof(err))) {
            fprintf(stderr, "nanolib: %s\n", err);
            return 1;
        }
        printf("tracks=%d\n", tracks);
        return 0;
    }
#endif
    fprintf(stderr, "usage: nanolib guid <nand> <out-file>\n"
                    "       nanolib build <base-nand> <folder> <out-nand>\n"
                    "       nanolib extract <nand> <out-dir>\n"
                    "       nanolib replace <base-nand> <folder> <out-nand>\n"
                    "       nanolib estimate <base-nand> <folder>\n");
    return 2;
}
