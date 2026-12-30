// SPDX-License-Identifier: MIT
/* nano.c IMAGE DIR CMD.. -- the emulator's side of the write-back with the real
 * nano7_diskfs.c and nano7_lists.c; what is between them is as in nano7_media.c
 * (drops, edit_try, lists_look, save, load).  The OS is played by write and
 * delete.
 *
 *   now SECONDS        the date from here on
 *   library            the library of DIR/manifest goes in
 *   write PATH FILE, delete PATH
 *   glance             one look at the lists and memos
 *   look               as many as the emulator would take
 *   ls FOLDER
 *   save FILE, load FILE   (and a look at once)
 */
#define REAL_TIME
#include "qemu/osdep.h"
#include "nano7_diskfs.h"
#include "nano7_lists.h"
#include <assert.h>

#define LBA0 49216

static int fd;
static int64_t fake, mono = 1000000;
static char *id;
static const char *dir;
static Nano7DiskDir at[NANO7_ATS] = {
    { .path = NANO7_LISTS_DIR, .part = NANO7_LISTS_PRE },
    { .path = NANO7_MEMOS_DIR, .part = "", .names = true },
};

time_t test_time(time_t *t)
{
    return fake ? fake : time(t);
}

gint64 test_mono(void)
{
    return mono += 1000;
}

static bool rd(void *o, uint64_t lba, uint8_t *b)
{
    memset(b, 0, 4096);
    return pread(fd, b, 4096, (off_t)(lba - LBA0) * 4096) >= 0;
}

static bool glance(bool fresh)
{
    GPtrArray *a = nano7_diskfs_files(rd, NULL, &at[0]);
    bool again = false;

    if (a) {
        again = nano7_lists_look(dir, id, a, fresh);
        g_ptr_array_unref(a);
    }
    a = nano7_diskfs_files(rd, NULL, &at[1]);
    if (a || (fresh && !at[1].spc)) {
        again |= nano7_memos_look(dir, id, a, fresh);
        g_clear_pointer(&a, g_ptr_array_unref);
    }
    return again;
}

static void edit(char **drop, GPtrArray *files, GPtrArray *host,
                 Nano7DiskDir *d, int nd)
{
    GHashTable *out;
    GArray *freed, *need;
    GHashTableIter it;
    gpointer k, b;
    char *err;

    if (!nano7_diskfs_library(rd, NULL, LBA0, drop, files, d, nd, &out, &freed,
                              &need, &err)) {
        printf("library: %s\n", err);
        exit(1);
    }
    g_hash_table_iter_init(&it, out);
    while (g_hash_table_iter_next(&it, &k, &b)) {
        assert(pwrite(fd, b, 4096, (off_t)(GPOINTER_TO_UINT(k) - LBA0) * 4096)
               == 4096);
    }
    for (guint i = 0; i < files->len; i++) {
        Nano7DiskFile *f = files->pdata[i];
        g_autofree char *x = NULL;
        gsize n;

        if (g_file_get_contents(host->pdata[i], &x, &n, NULL) && f->size) {
            assert(pwrite(fd, x, MIN(n, f->size), (off_t)(f->lba - LBA0) * 4096)
                   > 0);
        }
    }
    g_hash_table_unref(out);
    g_array_unref(freed);
    g_array_unref(need);
}

static void library(void)
{
    g_autofree char *p = g_build_filename(dir, "manifest", NULL), *text = NULL;
    GPtrArray *drop = g_ptr_array_new(), *files = g_ptr_array_new();
    GPtrArray *host = g_ptr_array_new();
    bool end = false;
    char **l;

    assert(g_file_get_contents(p, &text, NULL, NULL));
    l = g_strsplit(text, "\n", -1);
    id = g_strdup(l[0] + 9);
    for (int i = 1; l[i]; i++) {
        char *s = l[i], *t = strchr(s, '\t');

        end |= !strcmp(s, "end");
        if (g_str_has_prefix(s, "drop ")) {
            g_ptr_array_add(drop, s + 5);
        } else if (g_str_has_prefix(s, "file ")) {
            Nano7DiskFile *f = g_new0(Nano7DiskFile, 1);

            f->size = strtoull(s + 5, &s, 10);
            f->mtime = strtoll(s, &s, 10);
            *t = 0;
            f->path = s + 1;
            g_ptr_array_add(files, f);
            g_ptr_array_add(host, t + 1);
        } else if (end && g_str_has_prefix(s, "list ")) {
            char *q;
            int64_t tm = g_ascii_strtoll(s + 5, &q, 10);
            const char *f = nano7_lists_old(q + 1, tm);

            if (f) {
                printf("  goes with the new library: %s\n", f);
                g_ptr_array_add(drop, (char *)f);
            }
        }
    }
    g_ptr_array_add(drop, NULL);
    edit((char **)drop->pdata, files, host, at, 2);
    glance(true);
}

static void os(const char *path, const char *hostfile)
{
    char *drop[2] = { (char *)path, NULL };
    GPtrArray *files = g_ptr_array_new(), *host = g_ptr_array_new();

    if (hostfile) {
        Nano7DiskFile *f = g_new0(Nano7DiskFile, 1);
        struct stat st;

        assert(!stat(hostfile, &st));
        f->path = (char *)path;
        f->size = st.st_size;
        f->mtime = 1798000000;
        g_ptr_array_add(files, f);
        g_ptr_array_add(host, (char *)hostfile);
    }
    edit(drop, files, host, NULL, 0);
}

int main(int c, char **v)
{
    fd = open(v[1], O_RDWR);
    dir = v[2];
    assert(fd >= 0);
    for (int i = 3; i < c; i++) {
        char b[64] = "";
        FILE *f;

        if (!strcmp(v[i], "library")) {
            library();
        } else if (!strcmp(v[i], "glance")) {
            glance(false);
        } else if (!strcmp(v[i], "look")) {
            int n = 0;

            while (glance(false) && n++ < 100) {
                mono += NANO7_LISTS_AGAIN * 1000;
                fake += fake ? NANO7_LISTS_AGAIN / 1000 : 0;
            }
            assert(n < 100);
        } else if (!strcmp(v[i], "now")) {
            fake = atoll(v[++i]);
        } else if (!strcmp(v[i], "write")) {
            os(v[i + 1], v[i + 2]);
            i += 2;
        } else if (!strcmp(v[i], "delete")) {
            os(v[++i], NULL);
        } else if (!strcmp(v[i], "ls")) {
            Nano7DiskDir d = { .path = v[++i], .part = "", .names = true };
            GPtrArray *none = g_ptr_array_new(), *a;
            char *drop[1] = { NULL };

            edit(drop, none, none, &d, 1);
            a = nano7_diskfs_files(rd, NULL, &d);
            for (guint k = 0; a && k < a->len; k++) {
                puts(((Nano7DiskText *)a->pdata[k])->name);
            }
        } else if (!strcmp(v[i], "save")) {
            f = fopen(v[++i], "wb");
            fprintf(f, "%-63s", id);
            assert(nano7_lists_save(f, at));
            fclose(f);
        } else if (!strcmp(v[i], "load")) {
            f = fopen(v[++i], "rb");
            assert(fread(b, 63, 1, f) == 1);
            id = g_strdup(g_strstrip(b));
            nano7_lists_load(f, at);
            fclose(f);
            for (int k = 0; k < 2; k++) {
                g_autofree char *p = g_build_filename(dir, k ? "memos" :
                                                      "lists", NULL);

                if (!at[k].spc) {
                    unlink(p);
                }
            }
            glance(false);
        } else {
            printf("? %s\n", v[i]);
            return 2;
        }
    }
    return 0;
}
