/*
 * nano7_diskfs.c -- edits to the emulated iPod's FAT32 data volume, made as
 * an overlay of whole 4 KB blocks by FTL LBA (served like nand-patch=, see
 * nano7_fmc.c), never written to the disk image. Two edits, for
 * NanoEmu.app's music import:
 *
 *   app      lay a homebrew .hbapp over the clusters of an existing app file
 *            (e.g. /Apps/Executables/Nanosync.hbapp). The new file must not
 *            be larger; an HRL1 blob is padded inside its image section to
 *            the old size, so the directory entry and the FAT stay as they
 *            are (tools/disk_patch.py does the same).
 *   import   add every regular file of a host folder to a folder of the
 *            volume (e.g. /Apps/Data/Importar, where the NanoSync app
 *            imports MP3s from), with a long name and an 8.3 alias, on free
 *            clusters taken from the END of the volume, both FATs updated
 *            (tools/disk_import.py does the same). The OS's FAT cache in the
 *            RAM snapshot holds the sectors it used last; the end of the FAT
 *            is never among them. Files already in the folder are skipped.
 *
 * The volume: MBR in block 0 of the image, the first partition's start in
 * 4 KB blocks (63 on the snap6 device), 4 KB sectors.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include "qemu/bswap.h"
#include "nano7_diskfs.h"

#define BLK 4096

typedef struct Fs {
    nano7_diskfs_read_fn rd;
    void *opaque;
    int64_t lba0;               /* FTL LBA of the image's block 0 */
    uint64_t base;              /* partition start, bytes into the image */
    uint32_t bps, spc, csize, nfats, fatsz, root, nclus;
    uint64_t fat_off, data_off; /* bytes into the partition */
    GHashTable *out;            /* FTL LBA -> 4 KB block: the edits */
} Fs;

static uint64_t fs_lba(Fs *fs, uint64_t poff)
{
    return fs->lba0 + (fs->base + poff) / BLK;
}

/* the block at partition byte offset poff (4 KB aligned): edits first */
static bool fs_block(Fs *fs, uint64_t poff, uint8_t *blk)
{
    uint64_t lba = fs_lba(fs, poff);
    uint8_t *e = g_hash_table_lookup(fs->out, &lba);

    if (e) {
        memcpy(blk, e, BLK);
        return true;
    }
    return fs->rd(fs->opaque, lba, blk);
}

static void fs_put(Fs *fs, uint64_t poff, const uint8_t *blk)
{
    uint64_t *k = g_new(uint64_t, 1);

    *k = fs_lba(fs, poff);
    g_hash_table_replace(fs->out, k, g_memdup2(blk, BLK));
}

static bool fs_read(Fs *fs, uint64_t poff, void *buf, size_t len)
{
    uint8_t blk[BLK];
    uint8_t *p = buf;

    while (len) {
        uint64_t b = poff & ~(uint64_t)(BLK - 1);
        size_t o = poff - b, n = MIN(len, BLK - o);

        if (!fs_block(fs, b, blk)) {
            return false;
        }
        memcpy(p, blk + o, n);
        p += n;
        poff += n;
        len -= n;
    }
    return true;
}

static uint64_t fs_coff(Fs *fs, uint32_t c)
{
    return fs->data_off + (uint64_t)(c - 2) * fs->csize;
}

static uint32_t fat_get(Fs *fs, uint32_t c)
{
    uint8_t v[4];

    if (!fs_read(fs, fs->fat_off + 4ull * c, v, 4)) {
        return 0x0fffffff;
    }
    return ldl_le_p(v) & 0x0fffffff;
}

static void fat_set(Fs *fs, uint32_t c, uint32_t val)
{
    uint8_t blk[BLK];
    uint32_t k;

    for (k = 0; k < fs->nfats; k++) {
        uint64_t off = fs->fat_off + (uint64_t)k * fs->fatsz * fs->bps +
                       4ull * c;
        uint64_t b = off & ~(uint64_t)(BLK - 1);

        if (!fs_block(fs, b, blk)) {
            continue;
        }
        stl_le_p(blk + (off - b),
                 (ldl_le_p(blk + (off - b)) & 0xf0000000) | val);
        fs_put(fs, b, blk);
    }
}

static GArray *fs_chain(Fs *fs, uint32_t c)
{
    GArray *a = g_array_new(false, false, sizeof(uint32_t));

    while (c >= 2 && c < 0x0ffffff8 && a->len < fs->nclus) {
        g_array_append_val(a, c);
        c = fat_get(fs, c);
    }
    return a;
}

static bool fs_open(Fs *fs)
{
    uint8_t blk[BLK];
    uint32_t start, totsec, rsv;

    if (!fs->rd(fs->opaque, fs->lba0, blk) || lduw_le_p(blk + 510) != 0xaa55) {
        return false;
    }
    start = ldl_le_p(blk + 0x1c6);          /* partition 1, in 4 KB blocks */
    fs->base = (uint64_t)(start ? start : 63) * BLK;
    if (!fs_block(fs, 0, blk) || lduw_le_p(blk + 510) != 0xaa55) {
        return false;
    }
    fs->bps = lduw_le_p(blk + 11);
    fs->spc = blk[13];
    rsv = lduw_le_p(blk + 14);
    fs->nfats = blk[16];
    totsec = ldl_le_p(blk + 32);
    fs->fatsz = ldl_le_p(blk + 36);
    fs->root = ldl_le_p(blk + 44);
    if (fs->bps != BLK || !fs->spc || !fs->nfats || !fs->fatsz) {
        return false;
    }
    fs->csize = fs->spc * fs->bps;
    fs->fat_off = (uint64_t)rsv * fs->bps;
    fs->data_off = (uint64_t)(rsv + fs->nfats * fs->fatsz) * fs->bps;
    fs->nclus = (totsec - (rsv + fs->nfats * fs->fatsz)) / fs->spc + 2;
    return true;
}

/* ------------------------------------------------------------ directories */
typedef struct Dent {
    char *name;                 /* UTF-8 */
    uint32_t clus, size;
    uint8_t attr;
} Dent;

/* the raw bytes of a directory (all its clusters) */
static uint8_t *dir_load(Fs *fs, GArray *chain)
{
    uint8_t *d = g_malloc0((size_t)chain->len * fs->csize);
    guint i;

    for (i = 0; i < chain->len; i++) {
        fs_read(fs, fs_coff(fs, g_array_index(chain, uint32_t, i)),
                d + (size_t)i * fs->csize, fs->csize);
    }
    return d;
}

static void dent_free(gpointer p)
{
    Dent *e = p;

    g_free(e->name);
    g_free(e);
}

static GPtrArray *dir_list(Fs *fs, uint32_t dirc)
{
    GPtrArray *out = g_ptr_array_new_with_free_func(dent_free);
    g_autoptr(GArray) chain = fs_chain(fs, dirc);
    g_autofree uint8_t *d = dir_load(fs, chain);
    size_t len = (size_t)chain->len * fs->csize, i;
    gunichar2 lfn[20 * 13 + 1];
    int have = 0;

    memset(lfn, 0, sizeof(lfn));
    for (i = 0; i + 32 <= len; i += 32) {
        uint8_t *e = d + i;

        if (e[0] == 0) {
            break;
        }
        if (e[0] == 0xe5) {
            have = 0;
            continue;
        }
        if (e[11] == 0x0f) {
            int seq = (e[0] & 0x1f) - 1, k;
            static const int pos[13] = { 1, 3, 5, 7, 9, 14, 16, 18, 20, 22,
                                         24, 28, 30 };

            if (seq < 0 || seq >= 20) {
                continue;
            }
            if (e[0] & 0x40) {
                memset(lfn, 0, sizeof(lfn));
            }
            for (k = 0; k < 13; k++) {
                lfn[seq * 13 + k] = lduw_le_p(e + pos[k]);
            }
            have = 1;
            continue;
        }
        {
            Dent *de = g_new0(Dent, 1);
            int k;

            if (have) {
                for (k = 0; k < 20 * 13 && lfn[k] && lfn[k] != 0xffff; k++) {
                }
                lfn[k] = 0;
                de->name = g_utf16_to_utf8(lfn, -1, NULL, NULL, NULL);
            }
            if (!de->name) {
                char sh[13];
                int n = 0;

                for (k = 0; k < 8 && e[k] != ' '; k++) {
                    sh[n++] = e[k];
                }
                if (e[8] != ' ') {
                    sh[n++] = '.';
                    for (k = 8; k < 11 && e[k] != ' '; k++) {
                        sh[n++] = e[k];
                    }
                }
                sh[n] = 0;
                de->name = g_strdup(sh);
            }
            de->clus = lduw_le_p(e + 20) << 16 | lduw_le_p(e + 26);
            de->size = ldl_le_p(e + 28);
            de->attr = e[11];
            g_ptr_array_add(out, de);
            have = 0;
        }
    }
    return out;
}

static bool name_eq(const char *a, const char *b)
{
    g_autofree char *x = g_utf8_casefold(a, -1);
    g_autofree char *y = g_utf8_casefold(b, -1);

    return !strcmp(x, y);
}

static gint name_cmp(gconstpointer a, gconstpointer b)
{
    return g_strcmp0(*(char *const *)a, *(char *const *)b);
}

/* the entry at an absolute path (NULL: not found); dir: its directory */
static Dent *fs_lookup(Fs *fs, const char *path, uint32_t *dir)
{
    g_auto(GStrv) parts = g_strsplit(path, "/", -1);
    uint32_t c = fs->root;
    Dent *found = NULL;
    int i;

    for (i = 0; parts[i]; i++) {
        GPtrArray *l;
        guint k;

        if (!*parts[i]) {
            continue;
        }
        if (found) {
            if (!(found->attr & 0x10)) {
                dent_free(found);
                return NULL;
            }
            c = found->clus;
            dent_free(found);
            found = NULL;
        }
        l = dir_list(fs, c);
        for (k = 0; k < l->len; k++) {
            Dent *e = g_ptr_array_index(l, k);

            if (name_eq(e->name, parts[i])) {
                found = g_new(Dent, 1);
                *found = *e;
                found->name = g_strdup(e->name);
                break;
            }
        }
        g_ptr_array_unref(l);
        if (!found) {
            return NULL;
        }
        if (dir) {
            *dir = c;
        }
    }
    return found;
}

/* ------------------------------------------------------ a folder's files */
#define TEXT_MAX    (4 << 20)

static void text_free(gpointer p)
{
    Nano7DiskText *t = p;

    g_free(t->name);
    g_free(t->data);
    g_free(t);
}

typedef struct Ask {
    nano7_diskfs_read_fn rd;
    void *opaque;
    bool miss;
} Ask;

static bool ask_rd(void *opaque, uint64_t lba, uint8_t *blk)
{
    Ask *a = opaque;
    bool ok = a->rd(a->opaque, lba, blk);

    a->miss |= !ok;
    return ok;
}

static Fs dir_fs(Ask *ask, const Nano7DiskDir *dir)
{
    return (Fs) { .rd = ask_rd, .opaque = ask, .bps = BLK, .spc = dir->spc,
                  .csize = dir->spc * BLK, .nclus = dir->nclus,
                  .fat_off = (uint64_t)dir->fat * BLK,
                  .data_off = (uint64_t)dir->data * BLK };
}

GArray *nano7_diskfs_blocks(nano7_diskfs_read_fn rd, void *opaque,
                            const Nano7DiskDir *dir, const Nano7DiskText *t)
{
    Ask ask = { rd, opaque, false };
    Fs fs = dir_fs(&ask, dir);
    g_autoptr(GHashTable) none = g_hash_table_new(g_int64_hash,
                                                  g_int64_equal);
    g_autoptr(GArray) chain = NULL;
    GArray *out;

    fs.out = none;
    chain = fs_chain(&fs, t->clus);
    if (ask.miss || t->size > (uint64_t)chain->len * fs.csize) {
        return NULL;
    }
    out = g_array_new(false, false, sizeof(uint32_t));
    for (uint32_t at = 0; at < DIV_ROUND_UP(t->size, BLK); at++) {
        uint32_t c = g_array_index(chain, uint32_t, at / fs.spc);
        uint32_t lba = fs_coff(&fs, c) / BLK + at % fs.spc;

        g_array_append_val(out, lba);
    }
    return out;
}

GPtrArray *nano7_diskfs_files(nano7_diskfs_read_fn rd, void *opaque,
                              const Nano7DiskDir *dir)
{
    Ask ask = { rd, opaque, false };
    Fs fs = dir_fs(&ask, dir);
    g_autoptr(GHashTable) none = g_hash_table_new(g_int64_hash,
                                                  g_int64_equal);
    g_autoptr(GPtrArray) all = NULL;
    GPtrArray *out = NULL;
    uint8_t blk[BLK];
    bool ok = true;

    fs.out = none;
    if (!dir->spc || !fs_block(&fs, fs_coff(&fs, dir->clus), blk)) {
        return NULL;
    }
    all = dir_list(&fs, dir->clus);
    out = g_ptr_array_new_with_free_func(text_free);
    for (guint i = 0; i < all->len; i++) {
        Dent *e = g_ptr_array_index(all, i);
        g_autoptr(GArray) chain = NULL;
        Nano7DiskText *t;

        if ((e->attr & 0x18) || (!dir->names && e->size > TEXT_MAX) ||
            !strstr(e->name, dir->part)) {
            continue;
        }
        if (dir->names) {
            t = g_new0(Nano7DiskText, 1);
            t->name = g_strdup(e->name);
            t->size = e->size;
            t->clus = e->clus;
            g_ptr_array_add(out, t);
            continue;
        }
        chain = fs_chain(&fs, e->clus);
        if (e->size > (uint64_t)chain->len * fs.csize) {
            ok = false;
            continue;
        }
        t = g_new0(Nano7DiskText, 1);
        t->name = g_strdup(e->name);
        t->size = e->size;
        t->data = g_malloc0((size_t)chain->len * fs.csize + 1);
        g_ptr_array_add(out, t);
        for (uint32_t at = 0; at < e->size; at += BLK) {
            ok &= fs_block(&fs, fs_coff(&fs, g_array_index(chain, uint32_t,
                                                           at / fs.csize)) +
                           at % fs.csize, (uint8_t *)t->data + at);
        }
        t->data[e->size] = 0;
    }
    if (!ok || ask.miss) {              /* a folder with a hole looks like one
                                         * with fewer files */
        g_ptr_array_unref(out);
        out = NULL;
    }
    return out;
}

/* ------------------------------------------------------------------ app */
/* grow an HRL1 blob {magic, entry, image_size, span, nrelocs, align} to
 * exactly size bytes with zeros at the end of its image section */
static bool hrl1_pad(GByteArray *b, uint32_t size)
{
    uint32_t image, span, extra = size - b->len;
    static const uint8_t zero[256];

    if (b->len < 24 || memcmp(b->data, "HRL1", 4) || extra % 4) {
        return false;
    }
    image = ldl_le_p(b->data + 8);
    span = ldl_le_p(b->data + 12);
    if (24 + (uint64_t)image > b->len) {
        return false;
    }
    stl_le_p(b->data + 8, image + extra);
    stl_le_p(b->data + 12, MAX(span, image + extra));
    {
        GByteArray *n = g_byte_array_sized_new(size);
        uint32_t left = extra;

        g_byte_array_append(n, b->data, 24 + image);
        while (left) {
            uint32_t k = MIN(left, sizeof(zero));

            g_byte_array_append(n, zero, k);
            left -= k;
        }
        g_byte_array_append(n, b->data + 24 + image, b->len - 24 - image);
        g_byte_array_set_size(b, 0);
        g_byte_array_append(b, n->data, n->len);
        g_byte_array_unref(n);
    }
    return true;
}

static void fs_install_app(Fs *fs, const char *path, const char *local)
{
    g_autofree char *data = NULL;
    gsize len;
    Dent *e = fs_lookup(fs, path, NULL);
    GByteArray *b;
    g_autoptr(GArray) chain = NULL;
    uint32_t i;
    uint8_t blk[BLK];

    if (!e || (e->attr & 0x10)) {
        fprintf(stderr, "[nano7-diskfs] app %s: not on the disk\n", path);
        goto out;
    }
    if (!g_file_get_contents(local, &data, &len, NULL)) {
        fprintf(stderr, "[nano7-diskfs] app %s: cannot read\n", local);
        goto out;
    }
    if (len > e->size) {
        fprintf(stderr, "[nano7-diskfs] app %s: %zu bytes > %s (%u bytes)\n",
                local, (size_t)len, path, e->size);
        goto out;
    }
    b = g_byte_array_new();
    g_byte_array_append(b, (uint8_t *)data, len);
    if (len < e->size && !hrl1_pad(b, e->size)) {
        uint32_t k = e->size - b->len;

        while (k--) {
            g_byte_array_append(b, (const uint8_t *)"", 1);
        }
    }
    chain = fs_chain(fs, e->clus);
    for (i = 0; i < e->size; i += BLK) {
        uint32_t ci = i / fs->csize, n = MIN(BLK, e->size - i);
        uint64_t off;

        if (ci >= chain->len) {
            break;
        }
        off = fs_coff(fs, g_array_index(chain, uint32_t, ci)) +
              i % fs->csize;
        fs_block(fs, off, blk);            /* keeps the slack after EOF */
        memcpy(blk, b->data + i, n);
        fs_put(fs, off, blk);
    }
    fprintf(stderr, "[nano7-diskfs] app %s <- %s (%zu bytes)\n", path, local,
            (size_t)len);
    g_byte_array_unref(b);
out:
    if (e) {
        dent_free(e);
    }
}

/* --------------------------------------------------------------- import */
static uint32_t alloc_from_end(Fs *fs, uint32_t *next)
{
    while (*next >= 2) {
        uint32_t c = (*next)--;

        if (fat_get(fs, c) == 0) {
            return c;
        }
    }
    return 0;
}

static uint8_t lfn_sum(const uint8_t *s)
{
    uint8_t v = 0;
    int i;

    for (i = 0; i < 11; i++) {
        v = ((v & 1) << 7) + (v >> 1) + s[i];
    }
    return v;
}

static void dos_time(time_t t, uint16_t *tm, uint16_t *dt)
{
    struct tm lt;

    localtime_r(&t, &lt);
    *dt = (lt.tm_year - 80) << 9 | (lt.tm_mon + 1) << 5 | lt.tm_mday;
    *tm = lt.tm_hour << 11 | lt.tm_min << 5 | lt.tm_sec / 2;
}

/* write the directory bytes back (all clusters of its chain) */
static void dir_store(Fs *fs, GArray *chain, const uint8_t *d)
{
    guint i;
    uint32_t j;

    for (i = 0; i < chain->len; i++) {
        uint64_t off = fs_coff(fs, g_array_index(chain, uint32_t, i));

        for (j = 0; j < fs->csize; j += BLK) {
            fs_put(fs, off + j, d + (size_t)i * fs->csize + j);
        }
    }
}

static void fs_import(Fs *fs, const char *path, const char *local)
{
    Dent *de = fs_lookup(fs, path, NULL);
    g_autoptr(GDir) gd = NULL;
    GPtrArray *names, *have;
    GArray *chain;
    uint8_t *d;
    uint32_t next = fs->nclus - 1, nadd = 0;
    uint16_t tm, dt;
    guint i, k;
    uint8_t blk[BLK];

    if (!de || !(de->attr & 0x10)) {
        fprintf(stderr, "[nano7-diskfs] import: folder %s not on the disk\n",
                path);
        if (de) {
            dent_free(de);
        }
        return;
    }
    gd = g_dir_open(local, 0, NULL);
    if (!gd) {
        dent_free(de);
        return;
    }
    names = g_ptr_array_new_with_free_func(g_free);
    for (const char *n; (n = g_dir_read_name(gd)); ) {
        g_autofree char *p = g_build_filename(local, n, NULL);

        if (n[0] != '.' && g_file_test(p, G_FILE_TEST_IS_REGULAR)) {
            g_ptr_array_add(names, g_strdup(n));
        }
    }
    g_ptr_array_sort(names, name_cmp);
    have = dir_list(fs, de->clus);
    chain = fs_chain(fs, de->clus);
    d = dir_load(fs, chain);
    dos_time(time(NULL), &tm, &dt);

    for (i = 0; i < names->len; i++) {
        const char *name = g_ptr_array_index(names, i);
        g_autofree char *p = g_build_filename(local, name, NULL);
        g_autofree char *data = NULL;
        g_autofree gunichar2 *u = NULL;
        glong ulen = 0;
        gsize len;
        uint32_t ncl, first = 0, prev = 0, c, j, nlfn, need, run, pos;
        uint8_t sh[11];
        const char *dot;
        bool dup = false, ok = true;
        size_t off;

        for (k = 0; k < have->len; k++) {
            if (name_eq(((Dent *)g_ptr_array_index(have, k))->name, name)) {
                dup = true;
            }
        }
        u = g_utf8_to_utf16(name, -1, NULL, &ulen, NULL);
        if (dup || !u || ulen > 255 ||
            !g_file_get_contents(p, &data, &len, NULL) || len > 0xffffffffu) {
            continue;
        }
        /* clusters, from the end of the volume, ascending in the chain */
        ncl = MAX(1, (len + fs->csize - 1) / fs->csize);
        {
            g_autofree uint32_t *cl = g_new(uint32_t, ncl);

            for (j = 0; j < ncl && ok; j++) {
                cl[ncl - 1 - j] = c = alloc_from_end(fs, &next);
                ok = c != 0;
                if (ok) {
                    fat_set(fs, c, 0x0fffffff);     /* taken */
                }
            }
            if (!ok) {
                fprintf(stderr, "[nano7-diskfs] import: disk full at %s\n",
                        name);
                break;
            }
            for (j = 0; j < ncl; j++) {
                uint32_t b;

                c = cl[j];
                if (prev) {
                    fat_set(fs, prev, c);
                } else {
                    first = c;
                }
                prev = c;
                for (b = 0; b < fs->csize; b += BLK) {
                    size_t o = (size_t)j * fs->csize + b;

                    memset(blk, 0, BLK);
                    if (o < len) {
                        memcpy(blk, data + o, MIN(BLK, len - o));
                    }
                    fs_put(fs, fs_coff(fs, c) + b, blk);
                }
            }
            fat_set(fs, prev, 0x0fffffff);
        }
        /* 8.3 alias NSIMnnnn.EXT, unique in the folder */
        dot = strrchr(name, '.');
        for (j = 0; j < 10000; j++) {
            char base[9];
            bool used = false;

            snprintf(base, sizeof(base), "NSIM%04u", j);
            memcpy(sh, base, 8);
            memset(sh + 8, ' ', 3);
            for (k = 0; dot && dot[1 + k] && k < 3; k++) {
                sh[8 + k] = g_ascii_toupper(dot[1 + k]);
            }
            for (off = 0; off + 32 <= (size_t)chain->len * fs->csize;
                 off += 32) {
                if (d[off] && d[off] != 0xe5 && d[off + 11] != 0x0f &&
                    !memcmp(d + off, sh, 11)) {
                    used = true;
                }
            }
            if (!used) {
                break;
            }
        }
        /* a run of free entries for the long name pieces + the alias */
        nlfn = (ulen + 12) / 13;
        need = nlfn + 1;
        run = 0;
        pos = UINT32_MAX;
        for (off = 0; off + 32 <= (size_t)chain->len * fs->csize; off += 32) {
            if (d[off] == 0 || d[off] == 0xe5) {
                if (++run == need) {
                    pos = off - (need - 1) * 32;
                    break;
                }
            } else {
                run = 0;
            }
        }
        if (pos == UINT32_MAX) {            /* grow the folder by a cluster */
            uint32_t nc = alloc_from_end(fs, &next);
            size_t old = (size_t)chain->len * fs->csize;

            if (!nc) {
                break;
            }
            fat_set(fs, g_array_index(chain, uint32_t, chain->len - 1), nc);
            fat_set(fs, nc, 0x0fffffff);
            g_array_append_val(chain, nc);
            d = g_realloc(d, old + fs->csize);
            memset(d + old, 0, fs->csize);
            for (off = old; off > 0 && (d[off - 32] == 0); off -= 32) {
            }
            pos = off;
        }
        {
            bool end_used = d[pos + (need - 1) * 32] == 0;
            uint8_t sum = lfn_sum(sh);
            uint32_t s;
            static const int lpos[13] = { 1, 3, 5, 7, 9, 14, 16, 18, 20, 22,
                                          24, 28, 30 };

            for (s = nlfn; s >= 1; s--) {          /* last piece first */
                uint8_t *e = d + pos + (nlfn - s) * 32;

                memset(e, 0, 32);
                e[0] = s | (s == nlfn ? 0x40 : 0);
                e[11] = 0x0f;
                e[13] = sum;
                for (j = 0; j < 13; j++) {
                    glong ci = (glong)(s - 1) * 13 + j;
                    uint16_t ch = ci < ulen ? u[ci] : ci == ulen ? 0 : 0xffff;

                    stw_le_p(e + lpos[j], ch);
                }
            }
            {
                uint8_t *e = d + pos + nlfn * 32;

                memset(e, 0, 32);
                memcpy(e, sh, 11);
                e[11] = 0x20;
                stw_le_p(e + 14, tm);
                stw_le_p(e + 16, dt);
                stw_le_p(e + 18, dt);
                stw_le_p(e + 20, first >> 16);
                stw_le_p(e + 22, tm);
                stw_le_p(e + 24, dt);
                stw_le_p(e + 26, first & 0xffff);
                stl_le_p(e + 28, len);
            }
            if (end_used && pos + need * 32 < (size_t)chain->len * fs->csize) {
                d[pos + need * 32] = 0;            /* keep an end marker */
            }
        }
        {
            Dent *n = g_new0(Dent, 1);

            n->name = g_strdup(name);
            g_ptr_array_add(have, n);
        }
        nadd++;
        fprintf(stderr, "[nano7-diskfs] import %s/%s (%zu bytes)\n", path,
                name, (size_t)len);
    }
    dir_store(fs, chain, d);
    fprintf(stderr, "[nano7-diskfs] import: %u file(s) from %s\n", nadd,
            local);
    g_free(d);
    g_array_unref(chain);
    g_ptr_array_unref(have);
    g_ptr_array_unref(names);
    dent_free(de);
}

GHashTable *nano7_diskfs_build(nano7_diskfs_read_fn rd, void *opaque,
                               int64_t lba0, const char *app_path,
                               const char *app_file, const char *import_path,
                               const char *import_dir)
{
    Fs fs = { .rd = rd, .opaque = opaque, .lba0 = lba0 };

    fs.out = g_hash_table_new_full(g_int64_hash, g_int64_equal, g_free,
                                   g_free);
    if (!fs_open(&fs)) {
        fprintf(stderr, "[nano7-diskfs] no FAT32 volume with 4 KB sectors "
                "on the disk image\n");
        return fs.out;
    }
    if (app_path && app_file) {
        fs_install_app(&fs, app_path, app_file);
    }
    if (import_path && import_dir) {
        fs_import(&fs, import_path, import_dir);
    }
    return fs.out;
}

/* ------------------------------------------------------------- library */
/*
 * The same volume, edited as a whole: the FAT and each folder touched are
 * read into memory once, changed there, and what differs comes out as
 * blocks.  Every read goes through lib_rd, which notes the blocks that are
 * not there; the caller gets them (from the running OS) and starts again.
 */
typedef struct LibDir {
    uint32_t clus;
    GByteArray *b;              /* all of its clusters */
    uint32_t end;               /* offset of the first never-used entry */
    bool dirty;
} LibDir;

typedef struct Lib {
    Fs fs;
    nano7_diskfs_read_fn rd;
    void *opaque;
    GArray *need;
    uint32_t *fat, *fat0;       /* as it is to be, as it was */
    uint32_t hint;              /* free clusters are looked for downwards */
    GHashTable *dirs;           /* first cluster -> LibDir */
    GArray *freed;
    const char *err;
} Lib;

static bool lib_rd(void *opaque, uint64_t lba, uint8_t *blk)
{
    Lib *l = opaque;
    uint32_t v = lba;

    if (l->rd(l->opaque, lba, blk)) {
        return true;
    }
    g_array_append_val(l->need, v);
    memset(blk, 0, BLK);
    return false;
}

static void lib_dir_free(gpointer p)
{
    LibDir *d = p;

    g_byte_array_unref(d->b);
    g_free(d);
}

static uint32_t lib_next(Lib *l, uint32_t c)
{
    c = c >= 2 && c < l->fs.nclus ? l->fat[c] & 0x0fffffff : 0x0fffffff;
    return c >= 2 && c < l->fs.nclus ? c : 0;
}

static void lib_set(Lib *l, uint32_t c, uint32_t v)
{
    l->fat[c] = (l->fat[c] & 0xf0000000) | v;
}

static LibDir *lib_dir(Lib *l, uint32_t clus)
{
    LibDir *d = g_hash_table_lookup(l->dirs, GUINT_TO_POINTER(clus));
    uint32_t c, n = 0;

    if (d) {
        return d;
    }
    d = g_new0(LibDir, 1);
    d->clus = clus;
    d->b = g_byte_array_new();
    for (c = clus; c && n < 4096; c = lib_next(l, c), n++) {
        guint at = d->b->len;

        g_byte_array_set_size(d->b, at + l->fs.csize);
        for (uint32_t k = 0; k < l->fs.csize; k += BLK) {
            fs_block(&l->fs, fs_coff(&l->fs, c) + k, d->b->data + at + k);
        }
    }
    for (d->end = 0; d->end < d->b->len && d->b->data[d->end]; d->end += 32) {
    }
    g_hash_table_insert(l->dirs, GUINT_TO_POINTER(clus), d);
    return d;
}

/* n clusters in one piece (0: there is no such room), chained */
static uint32_t lib_alloc(Lib *l, uint32_t n)
{
    uint32_t run = 0, c;

    for (c = l->hint; c >= 2; c--) {
        run = l->fat[c] & 0x0fffffff ? 0 : run + 1;
        if (run == n) {
            for (uint32_t k = 0; k < n; k++) {
                lib_set(l, c + k, k + 1 < n ? c + k + 1 : 0x0fffffff);
            }
            if (c + n - 1 == l->hint) {
                l->hint = c - 1;
            }
            return c;
        }
    }
    l->err = "no room on the volume";
    return 0;
}

typedef struct LibEnt {
    uint32_t off, len;          /* with its long-name pieces */
    uint32_t clus;
    uint8_t attr;
} LibEnt;

/* the entry called name in d; name NULL: the next one from *off on */
static bool lib_find(LibDir *d, const char *name, uint32_t *off, LibEnt *r)
{
    static const int pos[13] = { 1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28,
                                 30 };
    gunichar2 lfn[20 * 13 + 1] = { 0 };
    uint32_t i, first = UINT32_MAX;

    for (i = off ? *off : 0; i < d->end; i += 32) {
        uint8_t *e = d->b->data + i;
        char sh[13];
        int n = 0, k;

        if (e[0] == 0xe5) {
            first = UINT32_MAX;
            continue;
        }
        if (e[11] == 0x0f) {
            int seq = (e[0] & 0x1f) - 1;

            if (first == UINT32_MAX || (e[0] & 0x40)) {
                first = i;
                memset(lfn, 0, sizeof(lfn));
            }
            for (k = 0; k < 13 && seq >= 0 && seq < 20; k++) {
                lfn[seq * 13 + k] = lduw_le_p(e + pos[k]);
            }
            continue;
        }
        r->off = first == UINT32_MAX ? i : first;
        r->len = i + 32 - r->off;
        r->clus = lduw_le_p(e + 20) << 16 | lduw_le_p(e + 26);
        r->attr = e[11];
        if (!name) {
            *off = i + 32;
            if (e[0] == '.' || (e[11] & 8)) {   /* ".", "..", the label */
                first = UINT32_MAX;
                continue;
            }
            return true;
        }
        for (k = 0; k < 8 && e[k] != ' '; k++) {
            sh[n++] = e[k];
        }
        for (k = 8; k < 11 && e[k] != ' '; k++) {
            if (k == 8) {
                sh[n++] = '.';
            }
            sh[n++] = e[k];
        }
        sh[n] = 0;
        if (first != UINT32_MAX) {
            g_autofree char *u = NULL;

            for (k = 0; k < 20 * 13 && lfn[k] && lfn[k] != 0xffff; k++) {
            }
            u = g_utf16_to_utf8(lfn, k, NULL, NULL, NULL);
            if (u && name_eq(u, name)) {
                return true;
            }
        }
        if (g_utf8_validate(sh, -1, NULL) && name_eq(sh, name)) {
            return true;
        }
        first = UINT32_MAX;
    }
    return false;
}

static void lib_free_chain(Lib *l, uint32_t c)
{
    while (c >= 2 && c < l->fs.nclus) {
        uint32_t next = lib_next(l, c), v[2];

        v[0] = fs_lba(&l->fs, fs_coff(&l->fs, c));
        v[1] = l->fs.spc;
        lib_set(l, c, 0);
        if (l->freed->len >= 2) {
            uint32_t *p = &g_array_index(l->freed, uint32_t,
                                         l->freed->len - 2);

            if (p[0] + p[1] == v[0]) {
                p[1] += v[1];
                c = next;
                continue;
            }
        }
        g_array_append_vals(l->freed, v, 2);
        c = next;
    }
}

static void lib_drop_tree(Lib *l, uint32_t clus, int depth)
{
    LibDir *d = lib_dir(l, clus);
    uint32_t off = 0;
    LibEnt e;

    while (lib_find(d, NULL, &off, &e)) {
        if ((e.attr & 0x10) && e.clus && depth < 16) {
            lib_drop_tree(l, e.clus, depth + 1);
        }
        lib_free_chain(l, e.clus);
    }
    g_hash_table_remove(l->dirs, GUINT_TO_POINTER(clus));
}

static void lib_name83(LibDir *d, const char *name, uint8_t sh[11])
{
    const char *dot = strrchr(name, '.');
    uint32_t h = 5381;
    int n = 0, k;

    for (const char *p = name; *p; p++) {
        h = h * 33 + (uint8_t)*p;
    }
    for (;; h++) {
        bool used = false;

        memset(sh, ' ', 11);
        for (n = 0, k = 0; name[k] && name + k != dot && n < 2; k++) {
            if (g_ascii_isalnum(name[k])) {
                sh[n++] = g_ascii_toupper(name[k]);
            }
        }
        for (k = 0; k < 4; k++) {
            sh[n++] = "0123456789ABCDEF"[h >> (4 * k) & 15];
        }
        sh[n++] = '~';
        sh[n] = '1';
        for (n = 8, k = 1; dot && dot[k] && n < 11; k++) {
            if (g_ascii_isalnum(dot[k])) {
                sh[n++] = g_ascii_toupper(dot[k]);
            }
        }
        for (uint32_t i = 0; i < d->end && !used; i += 32) {
            used = d->b->data[i] != 0xe5 && d->b->data[i + 11] != 0x0f &&
                   !memcmp(d->b->data + i, sh, 11);
        }
        if (!used) {
            return;
        }
    }
}

static void lib_entry(uint8_t *e, const uint8_t *sh, uint8_t attr,
                      uint32_t clus, uint32_t size, time_t t)
{
    uint16_t tm, dt;

    dos_time(t, &tm, &dt);
    memset(e, 0, 32);
    memcpy(e, sh, 11);
    e[11] = attr;
    stw_le_p(e + 14, tm);
    stw_le_p(e + 16, dt);
    stw_le_p(e + 18, dt);
    stw_le_p(e + 20, clus >> 16);
    stw_le_p(e + 22, tm);
    stw_le_p(e + 24, dt);
    stw_le_p(e + 26, clus & 0xffff);
    stl_le_p(e + 28, size);
}

static bool lib_add(Lib *l, LibDir *d, const char *name, uint8_t attr,
                    uint32_t clus, uint32_t size, time_t t)
{
    static const int lpos[13] = { 1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28,
                                  30 };
    g_autofree gunichar2 *u = NULL;
    glong ulen = 0;
    uint8_t sh[11], sum;
    uint32_t nlfn, need;

    u = g_utf8_to_utf16(name, -1, NULL, &ulen, NULL);
    if (!u || !ulen || ulen > 255) {
        l->err = "bad file name";
        return false;
    }
    lib_name83(d, name, sh);
    nlfn = (ulen + 12) / 13;
    need = (nlfn + 1) * 32;
    if (d->end + need > d->b->len) {        /* one more cluster */
        uint32_t c = d->clus, nc = lib_alloc(l, 1), next;
        guint at = d->b->len;

        if (!nc) {
            return false;
        }
        while ((next = lib_next(l, c))) {
            c = next;
        }
        lib_set(l, c, nc);
        g_byte_array_set_size(d->b, at + l->fs.csize);
        memset(d->b->data + at, 0, l->fs.csize);
    }
    sum = lfn_sum(sh);
    for (uint32_t s = nlfn; s; s--) {
        uint8_t *e = d->b->data + d->end;

        memset(e, 0, 32);
        e[0] = s | (s == nlfn ? 0x40 : 0);
        e[11] = 0x0f;
        e[13] = sum;
        for (int j = 0; j < 13; j++) {
            glong ci = (glong)(s - 1) * 13 + j;

            stw_le_p(e + lpos[j], ci < ulen ? u[ci] : ci == ulen ? 0 : 0xffff);
        }
        d->end += 32;
    }
    lib_entry(d->b->data + d->end, sh, attr, clus, size, t);
    d->end += 32;
    d->dirty = true;
    return true;
}

/* the folder at path; made if it is not there (mk), else NULL */
static LibDir *lib_path(Lib *l, const char *path, bool mk)
{
    g_auto(GStrv) parts = g_strsplit(path, "/", -1);
    LibDir *d = lib_dir(l, l->fs.root);
    LibEnt e;

    for (int i = 0; parts[i]; i++) {
        uint32_t c;

        if (!*parts[i]) {
            continue;
        }
        if (lib_find(d, parts[i], NULL, &e)) {
            if (!(e.attr & 0x10) || !e.clus) {
                l->err = "a file where a folder should be";
                return NULL;
            }
            d = lib_dir(l, e.clus);
            continue;
        }
        if (!mk || l->need->len) {      /* not all of it is known yet */
            return NULL;
        }
        c = lib_alloc(l, 1);
        if (!c || !lib_add(l, d, parts[i], 0x10, c, 0, time(NULL))) {
            return NULL;
        }
        {
            LibDir *n = g_new0(LibDir, 1);
            uint32_t up = d->clus == l->fs.root ? 0 : d->clus;

            n->clus = c;
            n->b = g_byte_array_new();
            g_byte_array_set_size(n->b, l->fs.csize);
            memset(n->b->data, 0, l->fs.csize);
            lib_entry(n->b->data, (uint8_t *)".          ", 0x10, c, 0,
                      time(NULL));
            lib_entry(n->b->data + 32, (uint8_t *)"..         ", 0x10, up, 0,
                      time(NULL));
            n->end = 64;
            n->dirty = true;
            g_hash_table_insert(l->dirs, GUINT_TO_POINTER(c), n);
            d = n;
        }
    }
    return d;
}

static void lib_put(Lib *l, GHashTable *out, uint64_t poff, const void *b)
{
    g_hash_table_replace(out, GUINT_TO_POINTER((uint32_t)fs_lba(&l->fs, poff)),
                         g_memdup2(b, BLK));
}

/* where the folder is now */
static void lib_where(Lib *l, Nano7DiskDir *dir)
{
    LibDir *d = lib_path(l, dir->path, false);

    dir->spc = d ? l->fs.spc : 0;
    dir->fat = fs_lba(&l->fs, l->fs.fat_off);
    dir->data = fs_lba(&l->fs, l->fs.data_off);
    dir->nclus = l->fs.nclus;
    dir->clus = d ? d->clus : 0;
}

static bool lib_run(Lib *l, char **drop, GPtrArray *files, Nano7DiskDir *dir,
                    int ndir, GHashTable *out)
{
    Fs *fs = &l->fs;
    uint32_t nblk, used = 0, i;
    uint8_t blk[BLK];
    GHashTableIter it;
    gpointer v;

    if (!fs_open(fs)) {
        l->err = "no FAT32 volume with 4 KB sectors";
        return false;
    }
    nblk = MIN(fs->fatsz, (fs->nclus + 1023) / 1024);
    l->fat = g_malloc((size_t)nblk * BLK);
    for (i = 0; i < nblk; i++) {
        fs_block(fs, fs->fat_off + (uint64_t)i * BLK,
                 (uint8_t *)l->fat + (size_t)i * BLK);
    }
    if (l->need->len) {
        return false;
    }
    l->fat0 = g_memdup2(l->fat, (size_t)nblk * BLK);
    l->hint = fs->nclus - 1;

    for (i = 0; i < ndir; i++) {        /* get them, if they are not there */
        lib_where(l, &dir[i]);
        if (dir[i].spc && !l->need->len) {
            GPtrArray *a = nano7_diskfs_files(lib_rd, l, &dir[i]);

            if (a) {
                g_ptr_array_unref(a);
            }
        }
    }
    for (i = 0; drop && drop[i]; i++) {
        g_autofree char *up = g_path_get_dirname(drop[i]);
        g_autofree char *name = g_path_get_basename(drop[i]);
        LibDir *d = lib_path(l, up, false);
        LibEnt e;

        if (d && lib_find(d, name, NULL, &e)) {
            if ((e.attr & 0x10) && e.clus) {
                lib_drop_tree(l, e.clus, 0);
            }
            lib_free_chain(l, e.clus);
            for (uint32_t k = 0; k < e.len; k += 32) {
                d->b->data[e.off + k] = 0xe5;
            }
            d->dirty = true;
        }
    }
    for (i = 0; i < files->len && !l->err; i++) {
        Nano7DiskFile *f = g_ptr_array_index(files, i);
        g_autofree char *up = g_path_get_dirname(f->path);
        g_autofree char *name = g_path_get_basename(f->path);
        LibDir *d = lib_path(l, up, true);
        uint32_t c = 0;

        if (!d) {
            if (l->need->len) {         /* look at the others' folders too */
                continue;
            }
            return false;
        }
        if (l->need->len) {
            continue;
        }
        if (f->size > 0xffffffffu) {
            l->err = "a file over 4 GB";
            return false;
        }
        if (f->size && !(c = lib_alloc(l, (f->size + fs->csize - 1) /
                                           fs->csize))) {
            return false;
        }
        f->lba = c ? fs_lba(fs, fs_coff(fs, c)) : 0;
        if (!lib_add(l, d, name, 0x20, c, f->size,
                     f->mtime ? f->mtime : time(NULL))) {
            return false;
        }
    }
    if (l->err || l->need->len) {
        return false;
    }
    for (i = 0; i < ndir; i++) {
        if (dir[i].make && !lib_path(l, dir[i].path, true)) {
            return false;
        }
        lib_where(l, &dir[i]);
    }
    /* the free count in FSInfo */
    for (i = 2; i < fs->nclus; i++) {
        used += (l->fat[i] & 0x0fffffff) != 0;
    }
    if (!fs_block(fs, BLK, blk)) {
        return false;
    }
    if (ldl_le_p(blk) == 0x41615252) {
        stl_le_p(blk + 488, fs->nclus - 2 - used);
        lib_put(l, out, BLK, blk);
    }
    for (i = 0; i < nblk; i++) {
        uint8_t *n = (uint8_t *)l->fat + (size_t)i * BLK;

        for (uint32_t k = 0; k < fs->nfats &&
             memcmp(n, (uint8_t *)l->fat0 + (size_t)i * BLK, BLK); k++) {
            lib_put(l, out, fs->fat_off + (uint64_t)(k * fs->fatsz + i) * BLK,
                    n);
        }
    }
    g_hash_table_iter_init(&it, l->dirs);
    while (g_hash_table_iter_next(&it, NULL, &v)) {
        LibDir *d = v;
        uint32_t at = 0;

        for (uint32_t c = d->dirty ? d->clus : 0; c; c = lib_next(l, c)) {
            for (uint32_t k = 0; k < fs->csize; k += BLK, at += BLK) {
                lib_put(l, out, fs_coff(fs, c) + k, d->b->data + at);
            }
        }
    }
    return true;
}

bool nano7_diskfs_library(nano7_diskfs_read_fn rd, void *opaque, int64_t lba0,
                          char **drop, GPtrArray *files, Nano7DiskDir *dir,
                          int ndir, GHashTable **out, GArray **freed,
                          GArray **need, char **err)
{
    Lib l = { .rd = rd, .opaque = opaque };
    bool ok;

    l.fs.rd = lib_rd;
    l.fs.opaque = &l;
    l.fs.lba0 = lba0;
    l.fs.out = g_hash_table_new_full(g_int64_hash, g_int64_equal, g_free,
                                     g_free);
    l.need = g_array_new(false, false, sizeof(uint32_t));
    l.freed = g_array_new(false, false, sizeof(uint32_t));
    l.dirs = g_hash_table_new_full(NULL, NULL, NULL, lib_dir_free);
    *out = g_hash_table_new_full(NULL, NULL, NULL, g_free);
    ok = lib_run(&l, drop, files, dir, ndir, *out);
    if (l.need->len) {
        l.err = NULL;           /* what went wrong came of the holes */
    }
    *err = l.err ? g_strdup(l.err) : NULL;
    if (!ok) {
        g_hash_table_unref(*out);
        *out = NULL;
    }
    *freed = l.freed;
    *need = l.need;
    g_hash_table_unref(l.dirs);
    g_hash_table_unref(l.fs.out);
    g_free(l.fat);
    g_free(l.fat0);
    return ok;
}
