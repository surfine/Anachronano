// SPDX-License-Identifier: MIT
/* fstest.c IMAGE MANIFEST -- nano7_diskfs_library on a disk image (its block 0
 * is the data partition's MBR), with every block withheld once, as the
 * emulator does it; the result is written into the image, the files too. */
#include <assert.h>
#include <fcntl.h>
#include <glib.h>
#include <inttypes.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include "nano7_diskfs.h"
#define LBA0 49216
static int fd;
static GHashTable *have;
static bool rd(void *o, uint64_t lba, uint8_t *b)
{
    if (!g_hash_table_contains(have, GUINT_TO_POINTER((guint)lba))) return false;
    memset(b, 0, 4096);
    return pread(fd, b, 4096, (off_t)(lba - LBA0) * 4096) >= 0;
}
int main(int c, char **v)
{
    g_autofree char *text = NULL; char *err; GHashTable *out; GArray *freed, *need; GHashTableIter it; gpointer k, b; int rounds = 0; bool ok;
    GPtrArray *drop = g_ptr_array_new(), *files = g_ptr_array_new(), *host = g_ptr_array_new();
    fd = open(v[1], O_RDWR); assert(fd >= 0 && g_file_get_contents(v[2], &text, NULL, NULL));
    have = g_hash_table_new(NULL, NULL);
    char **l = g_strsplit(text, "\n", -1);
    for (int i = 1; l[i]; i++) {
        char *t = strchr(l[i], '\t'), *s = l[i];
        if (g_str_has_prefix(s, "drop ")) g_ptr_array_add(drop, s + 5);
        if (g_str_has_prefix(s, "file ")) {
            Nano7DiskFile *f = g_new0(Nano7DiskFile, 1);
            f->size = strtoull(s + 5, &s, 10); f->mtime = strtoll(s, &s, 10); *t = 0; f->path = s + 1;
            g_ptr_array_add(files, f); g_ptr_array_add(host, t + 1);
        }
    }
    g_ptr_array_add(drop, NULL);
    gint64 t0 = g_get_monotonic_time();
    while (!(ok = nano7_diskfs_library(rd, NULL, LBA0, (char **)drop->pdata, files, NULL, 0, &out, &freed, &need, &err)) && need->len) {
        for (guint i = 0; i < need->len; i++) g_hash_table_add(have, GUINT_TO_POINTER(g_array_index(need, uint32_t, i)));
        rounds++;
    }
    if (!ok) { printf("failed: %s\n", err); return 1; }
    printf("%u files, %u blocks changed, %u ranges freed, %d rounds, %.0f ms\n", files->len, g_hash_table_size(out), freed->len / 2, rounds, (g_get_monotonic_time() - t0) / 1e3);
    g_hash_table_iter_init(&it, out);
    while (g_hash_table_iter_next(&it, &k, &b)) assert(pwrite(fd, b, 4096, (off_t)(GPOINTER_TO_UINT(k) - LBA0) * 4096) == 4096);
    for (guint i = 0; i < files->len; i++) {
        Nano7DiskFile *f = files->pdata[i]; g_autofree char *d = NULL; gsize n;
        assert(g_file_get_contents(host->pdata[i], &d, &n, NULL) && n == f->size);
        assert(!n || pwrite(fd, d, n, (off_t)(f->lba - LBA0) * 4096) == (ssize_t)n);
    }
    return 0;
}
