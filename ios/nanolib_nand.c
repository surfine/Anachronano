// SPDX-License-Identifier: MIT
/*
 * nanolib_nand.c: rebuild the music volume of a cold-boot nano 7 NAND store
 * (N7PG, hw/arm/nano7_fmc.c) with extra files, on the device.
 *
 * A C port of the volume and page layout of tools/coldboot/nandgen4.py, so
 * that the result is byte for byte what nandgen4.py writes for the merged
 * folder:
 *   - N7PG record: 0x80-byte header {u32 'N7PG', ce, addr, valid, then one
 *     16-byte meta per 4 KB sector} and 16 KB of data;
 *   - sftl data pages: 4 LBAs per page in LBA order, meta {1, 0, u16 seq lo,
 *     u32 seq hi, u32 lba, u32 seq hi}, vpage i of superblock s at vCAU i%4,
 *     MLC page i/4 of block s (the last page of each CAU left empty);
 *   - the music volume: FAT32 with 4 KB sectors at LBA 49216 + 64, 8 sectors
 *     per cluster, long names, every file contiguous, folders depth first in
 *     name order.
 * VFL pages and every LBA outside the volume are copied from the base NAND.
 */
#include "nanolib.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define SECT        4096
#define REC_HDR     0x80
#define REC_SIZE    (REC_HDR + 4 * SECT)
#define N7PG_MAGIC  0x4750374eu
#define DATA_LBA    49216u
#define DATA_BLOCKS (0x3b9acau - DATA_LBA)
#define VOL_START   64u
#define VOL_LBA     (DATA_LBA + VOL_START)
#define VOL_SECTS   (DATA_BLOCKS - VOL_START)
#define SB_VPAGES   1024
#define SPC         8
#define CSZ         (SECT * SPC)
#define RSVD        32
#define NFATS       2
#define FAT_END     0x0fffffffu

/* ------------------------------------------------------------ helpers --- */

typedef struct {
    char *msg;
    size_t len;
} Err;

static int fail(Err *e, const char *fmt, ...)
{
    if (e->msg && e->len) {
        va_list ap;
        va_start(ap, fmt);
        vsnprintf(e->msg, e->len, fmt, ap);
        va_end(ap);
    }
    return -1;
}

static void *xcalloc(size_t n, size_t sz)
{
    void *p = calloc(n ? n : 1, sz);
    if (!p) {
        abort();
    }
    return p;
}

static void *xrealloc(void *p, size_t sz)
{
    p = realloc(p, sz ? sz : 1);
    if (!p) {
        abort();
    }
    return p;
}

static char *xstrdup(const char *s)
{
    char *d = strdup(s);
    if (!d) {
        abort();
    }
    return d;
}

static void put16(uint8_t *p, uint16_t v) { p[0] = v; p[1] = v >> 8; }
static void put32(uint8_t *p, uint32_t v)
{
    p[0] = v; p[1] = v >> 8; p[2] = v >> 16; p[3] = v >> 24;
}
static uint16_t get16(const uint8_t *p) { return p[0] | p[1] << 8; }
static uint32_t get32(const uint8_t *p)
{
    return p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24;
}

static int pread_all(int fd, void *buf, size_t n, off_t off)
{
    uint8_t *b = buf;
    while (n) {
        ssize_t r = pread(fd, b, n, off);
        if (r <= 0) {
            return -1;
        }
        b += r; n -= r; off += r;
    }
    return 0;
}

static int write_all(int fd, const void *buf, size_t n)
{
    const uint8_t *b = buf;
    while (n) {
        ssize_t r = write(fd, b, n);
        if (r <= 0) {
            if (r < 0 && errno == EINTR) {
                continue;
            }
            return -1;
        }
        b += r; n -= r;
    }
    return 0;
}

/* next code point of UTF-8 s (advances *s); invalid bytes count as one */
static uint32_t utf8_next(const char **s)
{
    const uint8_t *p = (const uint8_t *)*s;
    uint32_t c = p[0];
    int n = 0;
    if (c >= 0xf0 && (p[1] & 0xc0) == 0x80 && (p[2] & 0xc0) == 0x80 &&
        (p[3] & 0xc0) == 0x80) {
        c = (c & 7) << 18 | (p[1] & 0x3f) << 12 | (p[2] & 0x3f) << 6 |
            (p[3] & 0x3f);
        n = 4;
    } else if (c >= 0xe0 && (p[1] & 0xc0) == 0x80 && (p[2] & 0xc0) == 0x80) {
        c = (c & 0xf) << 12 | (p[1] & 0x3f) << 6 | (p[2] & 0x3f);
        n = 3;
    } else if (c >= 0xc0 && (p[1] & 0xc0) == 0x80) {
        c = (c & 0x1f) << 6 | (p[1] & 0x3f);
        n = 2;
    } else {
        n = 1;
    }
    *s += n;
    return c;
}

/* ------------------------------------------------------------- the tree --- */

typedef struct Node Node;
struct Node {
    char *name;                 /* UTF-8; NULL for the root */
    int is_dir;
    Node **kids;
    int nkids, cap;
    uint64_t size;
    char *host;                 /* file from the host folder */
    uint32_t *src;              /* else: its clusters in the base volume */
    uint32_t nsrc;
    uint32_t src_first;         /* base volume's first cluster (lazy chain) */
    /* layout */
    uint32_t cl;
    uint8_t (*sfn)[11];         /* per kid */
    uint8_t *dir;               /* directory bytes */
    size_t dirlen;
    Node *parent;
};

static Node *node_new(const char *name, int is_dir)
{
    Node *n = xcalloc(1, sizeof(*n));
    n->name = name ? xstrdup(name) : NULL;
    n->is_dir = is_dir;
    return n;
}

static void node_free(Node *n)
{
    for (int i = 0; i < n->nkids; i++) {
        node_free(n->kids[i]);
    }
    free(n->kids);
    free(n->name);
    free(n->host);
    free(n->src);
    free(n->sfn);
    free(n->dir);
    free(n);
}

static Node *node_find(Node *d, const char *name)
{
    for (int i = 0; i < d->nkids; i++) {
        if (!strcmp(d->kids[i]->name, name)) {
            return d->kids[i];
        }
    }
    return NULL;
}

static void node_add(Node *d, Node *k)
{
    if (d->nkids == d->cap) {
        d->cap = d->cap ? d->cap * 2 : 8;
        d->kids = xrealloc(d->kids, d->cap * sizeof(*d->kids));
    }
    k->parent = d;
    d->kids[d->nkids++] = k;
}

static void node_replace(Node *d, Node *old, Node *k)
{
    for (int i = 0; i < d->nkids; i++) {
        if (d->kids[i] == old) {
            node_free(old);
            k->parent = d;
            d->kids[i] = k;
            return;
        }
    }
}

static int kid_cmp(const void *a, const void *b)
{
    return strcmp((*(Node *const *)a)->name, (*(Node *const *)b)->name);
}

/* ------------------------------------------------------- the base NAND --- */

typedef struct {
    int fd;
    off_t *lba_off;             /* file offset of each LBA's 4 KB, or -1 */
    uint32_t nlba;
    off_t *other;               /* non-data records, in file order */
    uint32_t nother;
    uint32_t nlbas_used;
    /* base volume geometry */
    uint32_t bpb_fatsz, bpb_data0;
    uint32_t *fat;
    uint32_t nfat;
} Base;

static void nand_addr(uint32_t vp, uint32_t *ce, uint32_t *addr)
{
    uint32_t sb = vp / (SB_VPAGES - 4), k = vp % (SB_VPAGES - 4);
    uint32_t v = k % 4;
    *ce = v / 2;
    *addr = (v % 2) << 19 | sb << 8 | k / 4;
}

static int base_open(Base *b, const char *path, Err *e)
{
    struct stat st;
    uint8_t hdr[REC_HDR];
    uint64_t nrec;
    uint32_t seq = 1, vp = 0;

    memset(b, 0, sizeof(*b));
    b->fd = open(path, O_RDONLY);
    if (b->fd < 0 || fstat(b->fd, &st) < 0) {
        return fail(e, "cannot open %s: %s", path, strerror(errno));
    }
    if (st.st_size % REC_SIZE) {
        return fail(e, "%s is not an N7PG store", path);
    }
    nrec = st.st_size / REC_SIZE;
    for (uint64_t r = 0; r < nrec; r++) {
        off_t off = (off_t)r * REC_SIZE;
        if (pread_all(b->fd, hdr, sizeof(hdr), off) < 0 ||
            get32(hdr) != N7PG_MAGIC) {
            return fail(e, "bad N7PG record %llu", (unsigned long long)r);
        }
        if (hdr[16] != 1 || hdr[17] != 0) {
            if (vp) {
                return fail(e, "base NAND was booted (record %llu after the "
                            "data pages); use a never-booted copy",
                            (unsigned long long)r);
            }
            b->other = xrealloc(b->other, (b->nother + 1) * sizeof(off_t));
            b->other[b->nother++] = off;
            continue;
        }
        uint32_t ce, addr;
        nand_addr(vp, &ce, &addr);
        if (get32(hdr + 4) != ce || get32(hdr + 8) != addr ||
            get32(hdr + 12) != 0xf) {
            return fail(e, "base NAND was booted (data page %u moved); use "
                        "a never-booted copy", vp);
        }
        for (int i = 0; i < 4; i++) {
            const uint8_t *m = hdr + 16 + 16 * i;
            if (m[0] != 1) {
                break;
            }
            if (get16(m + 2) != (seq & 0xffff) || get32(m + 4) != seq >> 16) {
                return fail(e, "base NAND was booted (sequence %u); use a "
                            "never-booted copy", seq);
            }
            uint32_t lba = get32(m + 8);
            if (lba >= b->nlba) {
                uint32_t n = lba + 1 > 2 * b->nlba ? lba + 1 : 2 * b->nlba;
                b->lba_off = xrealloc(b->lba_off, n * sizeof(off_t));
                for (uint32_t j = b->nlba; j < n; j++) {
                    b->lba_off[j] = -1;
                }
                b->nlba = n;
            }
            b->lba_off[lba] = off + REC_HDR + (off_t)i * SECT;
            b->nlbas_used++;
            seq++;
        }
        vp++;
    }
    if (!vp) {
        return fail(e, "base NAND has no data pages");
    }
    return 0;
}

static void base_close(Base *b)
{
    if (b->fd >= 0) {
        close(b->fd);
    }
    free(b->lba_off);
    free(b->other);
    free(b->fat);
}

static void base_read(Base *b, uint32_t lba, uint8_t *buf)
{
    if (lba < b->nlba && b->lba_off[lba] >= 0 &&
        !pread_all(b->fd, buf, SECT, b->lba_off[lba])) {
        return;
    }
    memset(buf, 0, SECT);
}

static void base_read_cluster(Base *b, uint32_t cl, uint8_t *buf)
{
    for (int i = 0; i < SPC; i++) {
        base_read(b, VOL_LBA + b->bpb_data0 + (cl - 2) * SPC + i,
                  buf + i * SECT);
    }
}

/* clusters of the chain from cl in the base volume */
static uint32_t *base_chain(Base *b, uint32_t cl, uint32_t *n)
{
    uint32_t *v = NULL, cap = 0;
    *n = 0;
    while (cl >= 2 && cl < b->nfat && cl < 0x0ffffff8u && *n <= b->nfat) {
        if (*n == cap) {
            cap = cap ? cap * 2 : 16;
            v = xrealloc(v, cap * sizeof(*v));
        }
        v[(*n)++] = cl;
        cl = b->fat[cl] & 0x0fffffff;
    }
    return v;
}

/* UTF-8 of an LFN run (entries in disk order, i.e. last part first) */
static char *lfn_name(uint8_t (*ents)[32], int n)
{
    static const int pos[13] = { 1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30 };
    uint16_t u[20 * 13 + 1];
    int nu = 0;
    char *out = xcalloc(4 * 20 * 13 + 1, 1), *o = out;

    for (int k = n - 1; k >= 0; k--) {
        for (int j = 0; j < 13; j++) {
            uint16_t c = get16(ents[k] + pos[j]);
            if (c == 0 || c == 0xffff) {
                k = -1;
                break;
            }
            u[nu++] = c;
        }
    }
    for (int i = 0; i < nu; i++) {
        uint32_t c = u[i];
        if (c >= 0xd800 && c < 0xdc00 && i + 1 < nu && u[i + 1] >= 0xdc00 &&
            u[i + 1] < 0xe000) {
            c = 0x10000 + ((c - 0xd800) << 10) + (u[++i] - 0xdc00);
        }
        if (c < 0x80) {
            *o++ = c;
        } else if (c < 0x800) {
            *o++ = 0xc0 | c >> 6; *o++ = 0x80 | (c & 0x3f);
        } else if (c < 0x10000) {
            *o++ = 0xe0 | c >> 12; *o++ = 0x80 | (c >> 6 & 0x3f);
            *o++ = 0x80 | (c & 0x3f);
        } else {
            *o++ = 0xf0 | c >> 18; *o++ = 0x80 | (c >> 12 & 0x3f);
            *o++ = 0x80 | (c >> 6 & 0x3f); *o++ = 0x80 | (c & 0x3f);
        }
    }
    return out;
}

static char *sfn_name(const uint8_t *e)
{
    char *s = xcalloc(13, 1), *o = s;
    int i;
    for (i = 0; i < 8 && e[i] != ' '; i++) {
        *o++ = e[i];
    }
    if (e[8] != ' ') {
        *o++ = '.';
        for (i = 8; i < 11 && e[i] != ' '; i++) {
            *o++ = e[i];
        }
    }
    return s;
}

static int base_read_dir(Base *b, Node *d, uint32_t cl, int depth, Err *e)
{
    uint32_t n;
    uint32_t *chain = base_chain(b, cl, &n);
    uint8_t *buf = xcalloc((size_t)n * CSZ, 1);
    uint8_t lfn[20][32];
    int nlfn = 0, rc = 0;

    if (depth > 64) {
        free(chain);
        free(buf);
        return fail(e, "base volume: folders nested too deep");
    }
    for (uint32_t i = 0; i < n; i++) {
        base_read_cluster(b, chain[i], buf + (size_t)i * CSZ);
    }
    free(chain);
    for (size_t off = 0; off + 32 <= (size_t)n * CSZ && !rc; off += 32) {
        uint8_t *ent = buf + off;
        if (ent[0] == 0) {
            break;
        }
        if (ent[0] == 0xe5) {
            nlfn = 0;
            continue;
        }
        if (ent[11] == 0x0f) {
            if (nlfn < 20) {
                memcpy(lfn[nlfn++], ent, 32);
            }
            continue;
        }
        if ((ent[11] & 0x08) || ent[0] == '.') {
            nlfn = 0;
            continue;
        }
        char *name = nlfn ? lfn_name(lfn, nlfn) : sfn_name(ent);
        nlfn = 0;
        uint32_t first = get16(ent + 20) << 16 | get16(ent + 26);
        Node *k = node_new(name, (ent[11] & 0x10) != 0);
        free(name);
        node_add(d, k);
        if (k->is_dir) {
            rc = base_read_dir(b, k, first, depth + 1, e);
        } else {
            k->size = get32(ent + 28);
            k->src_first = first;
        }
    }
    free(buf);
    return rc;
}

static int base_read_volume(Base *b, Node *root, Err *e)
{
    uint8_t bs[SECT];

    base_read(b, VOL_LBA, bs);
    if (get16(bs + 11) != SECT || bs[13] != SPC || bs[510] != 0x55 ||
        memcmp(bs + 82, "FAT32   ", 8)) {
        return fail(e, "base NAND has no music volume at LBA %u", VOL_LBA);
    }
    uint32_t rsvd = get16(bs + 14), nfats = bs[16];
    b->bpb_fatsz = get32(bs + 36);
    b->bpb_data0 = rsvd + nfats * b->bpb_fatsz;
    b->nfat = b->bpb_fatsz * (SECT / 4);
    b->fat = xcalloc(b->nfat, 4);
    for (uint32_t i = 0; i < b->bpb_fatsz; i++) {
        uint8_t s[SECT];
        base_read(b, VOL_LBA + rsvd + i, s);
        for (int j = 0; j < SECT / 4; j++) {
            b->fat[i * (SECT / 4) + j] = get32(s + 4 * j);
        }
    }
    return base_read_dir(b, root, get32(bs + 44), 0, e);
}

/* ------------------------------------------------------ the host folder --- */

static int host_merge(Node *d, const char *path, int depth, Err *e)
{
    DIR *dir = opendir(path);
    struct dirent *de;
    int rc = 0;

    if (!dir) {
        return fail(e, "cannot open %s: %s", path, strerror(errno));
    }
    if (depth > 64) {
        closedir(dir);
        return fail(e, "%s: folders nested too deep", path);
    }
    while (!rc && (de = readdir(dir))) {
        struct stat st;
        char *full;
        if (de->d_name[0] == '.' || !strcmp(de->d_name, "__MACOSX")) {
            continue;
        }
        full = xcalloc(strlen(path) + strlen(de->d_name) + 2, 1);
        sprintf(full, "%s/%s", path, de->d_name);
        if (stat(full, &st) < 0) {
            rc = fail(e, "cannot read %s: %s", full, strerror(errno));
        } else {
            int is_dir = S_ISDIR(st.st_mode);
            Node *old = node_find(d, de->d_name), *k;
            if (old && old->is_dir && is_dir) {
                k = old;
            } else {
                k = node_new(de->d_name, is_dir);
                if (old) {
                    node_replace(d, old, k);
                } else {
                    node_add(d, k);
                }
            }
            if (is_dir) {
                rc = host_merge(k, full, depth + 1, e);
            } else {
                k->size = st.st_size;
                k->host = xstrdup(full);
            }
        }
        free(full);
    }
    closedir(dir);
    return rc;
}

/* Disk mode: junk the Finder / iOS leaves in a folder that came from or goes
 * to a FAT volume; everything else, dot files (like /iOS/.autoboot) included,
 * is part of the iPod's disk. */
static int host_junk(const char *n)
{
    return !strcmp(n, "__MACOSX") || !strcmp(n, ".DS_Store") ||
           !strncmp(n, "._", 2) || !strcmp(n, ".Trashes") ||
           !strcmp(n, ".fseventsd") || !strcmp(n, ".Spotlight-V100") ||
           !strcmp(n, ".TemporaryItems");
}

/* The tree of a host folder alone, with no base volume behind it: what the
 * folder holds is what the volume will hold. */
static int host_tree(Node *d, const char *path, int depth, Err *e)
{
    DIR *dir = opendir(path);
    struct dirent *de;
    int rc = 0;

    if (!dir) {
        return fail(e, "cannot open %s: %s", path, strerror(errno));
    }
    if (depth > 64) {
        closedir(dir);
        return fail(e, "%s: folders nested too deep", path);
    }
    while (!rc && (de = readdir(dir))) {
        struct stat st;
        char *full;

        if (!strcmp(de->d_name, ".") || !strcmp(de->d_name, "..") ||
            host_junk(de->d_name)) {
            continue;
        }
        full = xcalloc(strlen(path) + strlen(de->d_name) + 2, 1);
        sprintf(full, "%s/%s", path, de->d_name);
        if (strchr(de->d_name, '/')) {
            rc = fail(e, "%s: bad file name", path);
        } else if (lstat(full, &st) < 0) {
            rc = fail(e, "cannot read %s: %s", full, strerror(errno));
        } else {
            int is_dir = S_ISDIR(st.st_mode);
            Node *k = node_new(de->d_name, is_dir);
            node_add(d, k);
            if (is_dir) {
                rc = host_tree(k, full, depth + 1, e);
            } else if (!S_ISREG(st.st_mode)) {
                rc = fail(e, "%s is not a regular file", full);
            } else if ((uint64_t)st.st_size > 0xffffffffULL) {
                rc = fail(e, "%s is larger than the 4 GB FAT32 limit", full);
            } else {
                k->size = (uint64_t)st.st_size;
                k->host = xstrdup(full);
            }
        }
        free(full);
    }
    closedir(dir);
    return rc;
}

/* ---------------------------------------------------------- the layout --- */

typedef struct {
    uint32_t *fat;
    uint32_t nfat, cap;
    Node **owner;               /* per cluster */
    Node **order;               /* directories, in layout order */
    uint32_t norder, ocap;
} Layout;

static uint32_t alloc_cl(Layout *l, uint32_t n, Node *owner)
{
    uint32_t c0 = l->nfat;
    if (l->nfat + n > l->cap) {
        while (l->nfat + n > l->cap) {
            l->cap = l->cap ? l->cap * 2 : 1024;
        }
        l->fat = xrealloc(l->fat, l->cap * sizeof(*l->fat));
        l->owner = xrealloc(l->owner, l->cap * sizeof(*l->owner));
    }
    for (uint32_t i = 0; i < n; i++) {
        l->fat[l->nfat] = i < n - 1 ? c0 + i + 1 : FAT_END;
        l->owner[l->nfat++] = owner;
    }
    return c0;
}

/* tools/coldboot/nandgen4.py _sfn_list: 8.3 names for a folder's names */
static void clean(const char *s, const char *end, char *out, size_t *n)
{
    *n = 0;
    while (s < end) {
        uint32_t c = utf8_next(&s);
        if (c < 0x80 && ((c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') ||
                         (c >= 'A' && c <= 'Z'))) {
            out[(*n)++] = (c >= 'a' && c <= 'z') ? c - 32 : c;
        } else {
            out[(*n)++] = '_';
        }
    }
}

static void make_sfns(Node *d)
{
    d->sfn = xcalloc(d->nkids, 11);
    for (int i = 0; i < d->nkids; i++) {
        const char *nm = d->kids[i]->name, *s = nm, *dot = NULL;
        size_t len = strlen(nm), nb, ne;
        char *b = xcalloc(4 * len + 2, 1), *ex = xcalloc(4 * len + 2, 1);
        uint8_t sfn[11];
        int ascii = 1;

        while (*s == '.') {
            s++;
        }
        if (strchr(s, '.')) {
            dot = strrchr(nm, '.');
        }
        clean(nm, dot ? dot : nm + len, b, &nb);
        if (dot) {
            clean(dot + 1, nm + len, ex, &ne);
        } else {
            ne = 0;
        }
        if (!nb) {
            b[0] = '_';
            nb = 1;
        }
        if (ne > 3) {
            ne = 3;
        }
        for (const char *p = nm; *p; p++) {
            ascii &= (uint8_t)*p < 0x80;
        }
        int ok = 0;
        if (nb <= 8 && ascii) {
            /* (b + '.' + e if e else b) == nm.upper() */
            char *t = xcalloc(nb + ne + 2, 1);
            memcpy(t, b, nb);
            if (ne) {
                t[nb] = '.';
                memcpy(t + nb + 1, ex, ne);
            }
            ok = strlen(t) == len;
            for (size_t j = 0; ok && j < len; j++) {
                char c = nm[j];
                ok = t[j] == ((c >= 'a' && c <= 'z') ? c - 32 : c);
            }
            free(t);
        }
        memset(sfn, ' ', 11);
        if (ok) {
            memcpy(sfn, b, nb);
            memcpy(sfn + 8, ex, ne);
            for (int j = 0; j < i; j++) {
                if (!memcmp(d->sfn[j], sfn, 11)) {
                    ok = 0;
                }
            }
        }
        if (!ok) {
            for (int k = 1; k < 100000; k++) {
                char t[8];
                int tl = snprintf(t, sizeof(t), "~%d", k), j;
                size_t keep = nb < (size_t)(8 - tl) ? nb : (size_t)(8 - tl);
                memset(sfn, ' ', 11);
                memcpy(sfn, b, keep);
                memcpy(sfn + keep, t, tl);
                memcpy(sfn + 8, ex, ne);
                for (j = 0; j < i && memcmp(d->sfn[j], sfn, 11); j++) {
                }
                if (j == i) {
                    break;
                }
            }
        }
        memcpy(d->sfn[i], sfn, 11);
        free(b);
        free(ex);
    }
}

/* UTF-16 units of a name; *n set; caller frees */
static uint16_t *utf16(const char *s, int *n)
{
    uint16_t *u = xcalloc(2 * strlen(s) + 2, 2);
    *n = 0;
    while (*s) {
        uint32_t c = utf8_next(&s);
        if (c >= 0x10000) {
            c -= 0x10000;
            u[(*n)++] = 0xd800 + (c >> 10);
            u[(*n)++] = 0xdc00 + (c & 0x3ff);
        } else {
            u[(*n)++] = c;
        }
    }
    return u;
}

static int lfn_count(const char *name)
{
    int n;
    free(utf16(name, &n));
    return (n + 12) / 13;
}

/* nandgen4.py _lfn_entries: appends the entries (disk order) to out */
static size_t lfn_entries(const char *name, const uint8_t *sfn, uint8_t *out)
{
    static const int pos[13] = { 1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30 };
    int nu, n;
    uint16_t *u = utf16(name, &nu);
    uint8_t csum = 0;

    for (int i = 0; i < 11; i++) {
        csum = (((csum & 1) << 7) + (csum >> 1) + sfn[i]) & 0xff;
    }
    n = (nu + 12) / 13;
    for (int k = 0; k < n; k++) {
        uint8_t *e = out + 32 * (n - 1 - k);
        memset(e, 0, 32);
        e[0] = (k + 1) | (k == n - 1 ? 0x40 : 0);
        e[11] = 0x0f;
        e[13] = csum;
        for (int j = 0; j < 13; j++) {
            int idx = k * 13 + j;
            uint16_t c = idx < nu ? u[idx] : idx == nu ? 0 : 0xffff;
            put16(e + pos[j], c);
        }
    }
    free(u);
    return 32 * (size_t)n;
}

static void plan(Layout *l, Node *d, int is_root)
{
    uint32_t ents = is_root ? 1 : 2;

    if (d->nkids > 1) {
        qsort(d->kids, d->nkids, sizeof(*d->kids), kid_cmp);
    }
    make_sfns(d);
    for (int i = 0; i < d->nkids; i++) {
        ents += 1 + lfn_count(d->kids[i]->name);
    }
    uint32_t need = ((ents + 1) * 32 + CSZ - 1) / CSZ;
    d->cl = alloc_cl(l, need ? need : 1, d);
    if (l->norder == l->ocap) {
        l->ocap = l->ocap ? l->ocap * 2 : 64;
        l->order = xrealloc(l->order, l->ocap * sizeof(*l->order));
    }
    l->order[l->norder++] = d;
    for (int i = 0; i < d->nkids; i++) {
        Node *k = d->kids[i];
        if (k->is_dir) {
            plan(l, k, 0);
        } else if (k->size) {
            k->cl = alloc_cl(l, (uint32_t)((k->size + CSZ - 1) / CSZ), k);
        }
    }
}

#define DATE (((2026 - 1980) << 9) | (12 << 5) | 1)

static void dirent(uint8_t *e, const uint8_t *sfn, uint8_t attr, uint32_t cl,
                   uint32_t size)
{
    memset(e, 0, 32);
    memcpy(e, sfn, 11);
    e[11] = attr;
    put16(e + 16, DATE);
    put16(e + 18, DATE);
    put16(e + 20, cl >> 16);
    put16(e + 24, DATE);
    put16(e + 26, cl & 0xffff);
    put32(e + 28, size);
}

static void build_dirs(Layout *l, Node *root)
{
    static const uint8_t label[12] = "IPOD       ";
    static const uint8_t dot[12] = ".          ", dotdot[12] = "..         ";

    for (uint32_t i = 0; i < l->norder; i++) {
        Node *d = l->order[i];
        size_t cap = 64, len = 0;
        uint8_t *buf;
        for (int k = 0; k < d->nkids; k++) {
            cap += 32 + 32 * (size_t)lfn_count(d->kids[k]->name);
        }
        buf = xcalloc(cap, 1);
        if (d == root) {
            dirent(buf, label, 0x08, 0, 0);
            len = 32;
        } else {
            dirent(buf, dot, 0x10, d->cl, 0);
            dirent(buf + 32, dotdot, 0x10,
                   d->parent == root ? 0 : d->parent->cl, 0);
            len = 64;
        }
        for (int k = 0; k < d->nkids; k++) {
            Node *c = d->kids[k];
            len += lfn_entries(c->name, d->sfn[k], buf + len);
            dirent(buf + len, d->sfn[k], c->is_dir ? 0x10 : 0x20, c->cl,
                   c->is_dir ? 0 : (uint32_t)c->size);
            len += 32;
        }
        d->dir = buf;
        d->dirlen = len;
    }
}

/* ------------------------------------------------------------- output --- */

typedef struct {
    int fd;
    uint8_t page[4 * SECT];
    uint8_t meta[4][16];
    int n;
    uint32_t seq, vp;
    /* progress (both 0: no callback) */
    nanolib_progress_fn progress;
    void *pctx;
    uint64_t total, done, reported;
} Out;

static void out_report(Out *o, int force)
{
    if (!o->progress || (!force && o->done - o->reported < (1u << 20))) {
        return;
    }
    o->reported = o->done;
    o->progress(o->pctx, o->done, o->total);
}

static int out_flush(Out *o)
{
    uint8_t hdr[REC_HDR];
    uint32_t ce, addr;

    if (!o->n) {
        return 0;
    }
    nand_addr(o->vp++, &ce, &addr);
    memset(hdr, 0, sizeof(hdr));
    put32(hdr, N7PG_MAGIC);
    put32(hdr + 4, ce);
    put32(hdr + 8, addr);
    put32(hdr + 12, 0xf);
    memcpy(hdr + 16, o->meta, 16 * o->n);
    memset(o->page + o->n * SECT, 0xff, (4 - o->n) * SECT);
    o->n = 0;
    if (write_all(o->fd, hdr, sizeof(hdr)) ||
        write_all(o->fd, o->page, sizeof(o->page))) {
        return -1;
    }
    o->done += REC_SIZE;
    out_report(o, 0);
    return 0;
}

/* the next LBA's sector goes in o->page + o->n * SECT; then out_lba() */
static uint8_t *out_slot(Out *o) { return o->page + o->n * SECT; }

static int out_lba(Out *o, uint32_t lba)
{
    uint8_t *m = o->meta[o->n];
    uint32_t seq = o->seq++;
    m[0] = 1;
    m[1] = 0;
    put16(m + 2, seq & 0xffff);
    put32(m + 4, seq >> 16);
    put32(m + 8, lba);
    put32(m + 12, seq >> 16);
    return ++o->n == 4 ? out_flush(o) : 0;
}

static int file_read(Base *b, Node *f, uint64_t off, uint8_t *buf, int *fd,
                     Node **open_node, Err *e)
{
    size_t n = SECT;
    memset(buf, 0, SECT);
    if (off >= f->size) {
        return 0;
    }
    if (f->size - off < n) {
        n = f->size - off;
    }
    if (f->host) {
        if (*open_node != f) {
            if (*fd >= 0) {
                close(*fd);
            }
            *fd = open(f->host, O_RDONLY);
            *open_node = f;
            if (*fd < 0) {
                return fail(e, "cannot open %s: %s", f->host, strerror(errno));
            }
        }
        if (pread_all(*fd, buf, n, off) < 0) {
            return fail(e, "cannot read %s", f->host);
        }
        return 0;
    }
    if (!f->src) {
        f->src = base_chain(b, f->src_first, &f->nsrc);
    }
    uint32_t k = off / CSZ, s = (off % CSZ) / SECT;
    if (k >= f->nsrc) {
        return fail(e, "base volume: %s is shorter than its size", f->name);
    }
    base_read(b, VOL_LBA + b->bpb_data0 + (f->src[k] - 2) * SPC + s, buf);
    if (n < SECT) {
        memset(buf + n, 0, SECT - n);
    }
    return 0;
}

static int build_nand(const char *base_nand, const char *root_folder, int replace,
                      const char *out_nand, int dry_run,
                      nanolib_progress_fn progress, void *pctx,
                      uint64_t *out_bytes, char *errbuf, size_t errlen)
{
    Err e = { errbuf, errlen };
    const int volume_only = replace == 2;
    const uint32_t sectors = volume_only ? 0xe5180u : VOL_SECTS;
    Base b = { .fd = -1 };
    Layout l = { 0 };
    Out o = { .fd = -1, .seq = 1, .progress = dry_run ? NULL : progress,
              .pctx = pctx };
    Node *root = node_new(NULL, 1), *open_node = NULL;
    uint8_t rec[REC_SIZE];
    int rc, hfd = -1;
    char *tmp = NULL;
    uint64_t nbytes = 0;

    if (errbuf && errlen) {
        errbuf[0] = 0;
    }
    rc = volume_only ? 0 : base_open(&b, base_nand, &e);
    if (!rc) {
        if (replace) {
            if (!root_folder || !root_folder[0]) {
                rc = fail(&e, "no disk folder");
            } else {
                rc = host_tree(root, root_folder, 0, &e);
            }
        } else {
            rc = base_read_volume(&b, root, &e);
            if (!rc && root_folder) {
                rc = host_merge(root, root_folder, 0, &e);
            }
        }
    }
    if (rc) {
        goto done;
    }

    /* layout: nandgen4.py fat32_volume */
    uint32_t fatsz = 1, clusters;
    for (;;) {
        clusters = (sectors - RSVD - NFATS * fatsz) / SPC;
        uint32_t need = (uint32_t)(((uint64_t)clusters + 2) * 4 + SECT - 1) / SECT;
        if (need <= fatsz) {
            break;
        }
        fatsz = need;
    }
    uint32_t data0 = RSVD + NFATS * fatsz;
    alloc_cl(&l, 2, NULL);
    l.fat[0] = 0x0ffffff8;
    l.fat[1] = 0x0fffffff;
    plan(&l, root, 1);
    if (l.nfat - 2 > clusters) {
        rc = fail(&e, "iPod volume full: %u clusters needed, %u available",
                  l.nfat - 2, clusters);
        goto done;
    }
    {
        uint32_t lim = VOL_LBA < b.nlba ? VOL_LBA : b.nlba;
        uint32_t n_le = 0, total = data0 + (l.nfat - 2) * SPC;
        for (uint32_t lba = 0; lba < lim; lba++) {
            if (b.lba_off[lba] >= 0) {
                n_le++;
            }
        }
        nbytes = ((uint64_t)b.nother + (n_le + total + 3) / 4) * REC_SIZE;
        o.total = nbytes;
    }
    if (out_bytes) {
        *out_bytes = nbytes;
    }
    if (dry_run) {
        goto done;
    }
    build_dirs(&l, root);

    tmp = xcalloc(strlen(out_nand) + 8, 1);
    sprintf(tmp, "%s.part", out_nand);
    o.fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (o.fd < 0) {
        rc = fail(&e, "cannot create %s: %s", tmp, strerror(errno));
        goto done;
    }
    /* VFL and other non-data records, as they were */
    for (uint32_t i = 0; i < b.nother; i++) {
        if (pread_all(b.fd, rec, REC_SIZE, b.other[i]) < 0 ||
            write_all(o.fd, rec, REC_SIZE) < 0) {
            rc = fail(&e, "cannot copy the VFL pages");
            goto done;
        }
        o.done += REC_SIZE;
        out_report(&o, 0);
    }
    /* LBAs before the volume (MBR, firmware partition, data MBR) */
    for (uint32_t lba = 0; lba < VOL_LBA && lba < b.nlba && !rc; lba++) {
        if (b.lba_off[lba] >= 0) {
            base_read(&b, lba, out_slot(&o));
            rc = out_lba(&o, lba);
        }
    }
    /* the volume */
    uint8_t bs[SECT], fsi[SECT];
    memset(bs, 0, SECT);
    bs[0] = 0xeb; bs[1] = 0x58; bs[2] = 0x90;
    memcpy(bs + 3, "MSWIN4.1", 8);
    put16(bs + 11, SECT); bs[13] = SPC; put16(bs + 14, RSVD); bs[16] = NFATS;
    bs[21] = 0xf8; put16(bs + 24, 63); put16(bs + 26, 255);
    put32(bs + 32, sectors);
    put32(bs + 36, fatsz); put32(bs + 44, 2); put16(bs + 48, 1);
    put16(bs + 50, 6);
    bs[64] = 0x80; bs[66] = 0x29; put32(bs + 67, 0x1d0a2007);
    if (volume_only) put32(bs + 52, data0 + (l.nfat - 2) * SPC);
    memcpy(bs + 71, "IPOD       ", 11); memcpy(bs + 82, "FAT32   ", 8);
    bs[510] = 0x55; bs[511] = 0xaa;
    memset(fsi, 0, SECT);
    put32(fsi, 0x41615252); put32(fsi + 484, 0x61417272);
    put32(fsi + 488, clusters - (l.nfat - 2)); put32(fsi + 492, l.nfat);
    fsi[510] = 0x55; fsi[511] = 0xaa;
    uint32_t total = data0 + (l.nfat - 2) * SPC;
    for (uint32_t s = 0; s < total && !rc; s++) {
        uint8_t *p = out_slot(&o);
        if (s < RSVD) {
            if (s == 0 || s == 6) {
                memcpy(p, bs, SECT);
            } else if (s == 1 || s == 7) {
                memcpy(p, fsi, SECT);
            } else {
                memset(p, 0, SECT);
            }
        } else if (s < data0) {
            uint32_t i = (s - RSVD) % fatsz;
            memset(p, 0, SECT);
            for (uint32_t j = 0; j < SECT / 4; j++) {
                uint32_t c = i * (SECT / 4) + j;
                if (c < l.nfat) {
                    put32(p + 4 * j, l.fat[c]);
                }
            }
        } else {
            uint32_t cl = 2 + (s - data0) / SPC;
            Node *n = l.owner[cl];
            uint64_t off = ((uint64_t)(cl - n->cl) * SPC + (s - data0) % SPC) * SECT;
            if (n->is_dir) {
                memset(p, 0, SECT);
                if (off < n->dirlen) {
                    size_t c = n->dirlen - off < SECT ? n->dirlen - off : SECT;
                    memcpy(p, n->dir + off, c);
                }
            } else {
                rc = file_read(&b, n, off, p, &hfd, &open_node, &e);
            }
        }
        if (!rc) {
            rc = volume_only ? write_all(o.fd, p, SECT) : out_lba(&o, VOL_LBA + s);
        }
    }
    if (!rc && !volume_only) {
        rc = out_flush(&o);
    }
    if (!rc) {
        out_report(&o, 1);
    }
    if (rc && !(errbuf && errbuf[0])) {
        fail(&e, "cannot write %s: %s", tmp, strerror(errno));
    }
    int flush_rc = rc ? -1 : fsync(o.fd);
    if ((close(o.fd) < 0 || flush_rc < 0) && !rc) {
        rc = fail(&e, "cannot write %s: %s", tmp, strerror(errno));
    }
    o.fd = -1;
    if (!rc && rename(tmp, out_nand) < 0) {
        rc = fail(&e, "cannot rename to %s: %s", out_nand, strerror(errno));
    }

done:
    if (o.fd >= 0) {
        close(o.fd);
    }
    if (tmp) {
        if (rc) {
            unlink(tmp);
        }
        free(tmp);
    }
    if (hfd >= 0) {
        close(hfd);
    }
    free(l.fat);
    free(l.owner);
    free(l.order);
    node_free(root);
    base_close(&b);
    return rc;
}

/* Compact FAT32 prefix. Sectors after the last allocated cluster read as zero. */
int nanolib_nano6_volume(const char *root, const char *out, char *err, size_t len)
{
    return build_nand(NULL, root, 2, out, 0, NULL, NULL, NULL, err, len);
}

int nanolib_nand_build(const char *base_nand, const char *add_root,
                       const char *out_nand, char *errbuf, size_t errlen)
{
    return build_nand(base_nand, add_root, 0, out_nand, 0, NULL, NULL, NULL,
                      errbuf, errlen);
}

int nanolib_nand_build_replace(const char *base_nand, const char *root,
                               const char *out_nand, nanolib_progress_fn progress,
                               void *ctx, char *errbuf, size_t errlen)
{
    return build_nand(base_nand, root, 1, out_nand, 0, progress, ctx, NULL,
                      errbuf, errlen);
}

int nanolib_nand_estimate(const char *base_nand, const char *root,
                          uint64_t *bytes, char *errbuf, size_t errlen)
{
    return build_nand(base_nand, root, 1, NULL, 1, NULL, NULL, bytes, errbuf,
                      errlen);
}

/* --------------------------------------------------------- disk mode --- */

typedef struct {
    uint64_t seq;               /* 0: no sector for this LBA */
    int64_t off;                /* file offset of its 4 KB sector */
} ExtLba;

typedef struct {
    int fd;
    ExtLba *map;
    uint32_t nmap;
    uint32_t rsvd, nfats, fatsz, data0, nfat, rootcl;
    uint32_t *fat;
    int overlay;
    uint64_t compact;
} Vol;

/* the newest copy of every data sector: the store may have been booted, and
 * then a page holds whichever write came last */
static int ext_scan(Vol *v, const char *path, Err *e)
{
    struct stat st;
    uint8_t hdr[REC_HDR];
    uint64_t nrec, r;

    v->fd = open(path, O_RDONLY);
    if (v->fd < 0 || fstat(v->fd, &st) < 0) {
        return fail(e, "cannot open %s: %s", path, strerror(errno));
    }
    if (st.st_size <= 0 || st.st_size % REC_SIZE) {
        return fail(e, "%s is not an N7PG store", path);
    }
    nrec = (uint64_t)st.st_size / REC_SIZE;
    for (r = 0; r < nrec; r++) {
        off_t off = (off_t)r * REC_SIZE;
        uint32_t valid;

        if (pread_all(v->fd, hdr, sizeof(hdr), off) < 0) {
            return fail(e, "cannot read %s", path);
        }
        if (get32(hdr) != N7PG_MAGIC) {
            continue;           /* an erased slot of the page store */
        }
        valid = get32(hdr + 12);
        for (int i = 0; i < 4; i++) {
            const uint8_t *m = hdr + 16 + 16 * i;
            uint32_t lba;
            uint64_t seq;

            if (!(valid >> i & 1) || m[0] != 1) {
                continue;
            }
            lba = get32(m + 8);
            seq = get16(m + 2) | (uint64_t)get32(m + 4) << 16;
            if (lba >= v->nmap) {
                uint32_t n = v->nmap ? v->nmap : 65536;
                while (n <= lba) {
                    n = n > 0x40000000u ? lba + 1 : n * 2;
                }
                v->map = xrealloc(v->map, (size_t)n * sizeof(*v->map));
                memset(v->map + v->nmap, 0, (size_t)(n - v->nmap) * sizeof(*v->map));
                v->nmap = n;
            }
            if (seq >= v->map[lba].seq) {
                v->map[lba].seq = seq;
                v->map[lba].off = off + REC_HDR + (off_t)i * SECT;
            }
        }
    }
    return 0;
}

static int ext_get(Vol *v, uint32_t lba, uint8_t *buf)
{
    if (v->compact && lba >= VOL_LBA) {
        uint32_t sector = lba - VOL_LBA;
        if (sector >= 0xe5180) return -1;
        if (v->map && v->map[sector / 2].seq) {
            off_t pos = v->map[sector / 2].off + (sector & 1) * 4308 + 63;
            for (int i = 0; i < 4; i++) {
                if (pread_all(v->overlay, buf + i * 1024, 1024, pos + i * 1077)) return -1;
            }
            return 0;
        }
        if ((uint64_t)sector * SECT >= v->compact) {
            /* Expanded clusters can have unwritten sectors. These are the
             * same sparse zeroes supplied by n6_volume_page. */
            memset(buf, 0, SECT);
            return 0;
        }
        return pread_all(v->fd, buf, SECT, (off_t)sector * SECT);
    }
    if (lba >= v->nmap || !v->map[lba].seq) {
        return -1;
    }
    return pread_all(v->fd, buf, SECT, (off_t)v->map[lba].off);
}

static int ext_volume(Vol *v, Err *e)
{
    uint8_t bs[SECT];

    if (ext_get(v, VOL_LBA, bs) < 0) {
        return fail(e, "NAND has no data volume at LBA %u", VOL_LBA);
    }
    if (get16(bs + 11) != SECT || bs[13] != SPC || bs[510] != 0x55 ||
        bs[511] != 0xaa || memcmp(bs + 82, "FAT32   ", 8)) {
        return fail(e, "the volume at LBA %u is not the expected FAT32 volume",
                    VOL_LBA);
    }
    if (v->compact && get32(bs+52) && (uint64_t)get32(bs+52)*SECT != v->compact)
        return fail(e, "truncated nano 6 volume");
    v->rsvd = get16(bs + 14);
    v->nfats = bs[16];
    v->fatsz = get32(bs + 36);
    v->data0 = v->rsvd + v->nfats * v->fatsz;
    v->rootcl = get32(bs + 44);
    v->nfat = v->fatsz * (SECT / 4);
    if (!v->rsvd || !v->nfats || !v->fatsz || v->nfat < 2 || v->fatsz > 4096) {
        return fail(e, "bad FAT32 geometry in the data volume");
    }
    v->fat = xcalloc(v->nfat, 4);
    for (uint32_t i = 0; i < v->fatsz; i++) {
        uint8_t s[SECT];
        if (ext_get(v, VOL_LBA + v->rsvd + i, s) < 0) {
            return fail(e, "the data volume is missing its FAT (LBA %u)",
                        VOL_LBA + v->rsvd + i);
        }
        for (int j = 0; j < SECT / 4; j++) {
            v->fat[i * (SECT / 4) + j] = get32(s + 4 * j);
        }
    }
    return 0;
}

static int ext_chain(Vol *v, uint32_t cl, uint32_t **out, uint32_t *n, Err *e)
{
    uint32_t *c = NULL, cap = 0;

    *out = NULL;
    *n = 0;
    while (cl >= 2 && cl < v->nfat && cl < 0x0ffffff8u) {
        uint32_t next;
        if (*n == cap) {
            cap = cap ? cap * 2 : 16;
            c = xrealloc(c, cap * sizeof(*c));
        }
        c[(*n)++] = cl;
        next = v->fat[cl] & 0x0fffffff;
        if (next == cl) {
            break;
        }
        cl = next;
    }
    if (cl >= 2 && cl < 0x0ffffff8u) {
        free(c);
        *n = 0;
        return fail(e, "FAT chain loops in the data volume");
    }
    *out = c;
    return 0;
}

static int ext_cluster(Vol *v, uint32_t cl, uint8_t *buf, Err *e)
{
    for (int i = 0; i < SPC; i++) {
        uint32_t lba = VOL_LBA + v->data0 + (cl - 2) * SPC + i;
        if (ext_get(v, lba, buf + i * SECT) < 0) {
            return fail(e, "the data volume is missing LBA %u (cluster %u)",
                        lba, cl);
        }
    }
    return 0;
}

/* The OS writes only the sectors a file touches; the rest of its last cluster
 * has no page in the store. Those read as zeros. */
static void ext_cluster_soft(Vol *v, uint32_t cl, uint8_t *buf)
{
    for (int i = 0; i < SPC; i++) {
        uint32_t lba = VOL_LBA + v->data0 + (cl - 2) * SPC + i;
        if (ext_get(v, lba, buf + i * SECT) < 0) {
            memset(buf + i * SECT, 0, SECT);
        }
    }
}

static int ext_file(Vol *v, uint32_t first, uint32_t size, const char *path,
                    Err *e)
{
    uint32_t *chain = NULL, nc = 0, i;
    uint8_t buf[CSZ];
    uint64_t left = size, need;
    int fd, rc;

    if (!size) {
        fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (fd < 0) {
            return fail(e, "cannot create %s: %s", path, strerror(errno));
        }
        return close(fd) < 0 ? fail(e, "cannot write %s: %s", path,
                                    strerror(errno)) : 0;
    }
    rc = ext_chain(v, first, &chain, &nc, e);
    if (rc) {
        return rc;
    }
    need = ((uint64_t)size + CSZ - 1) / CSZ;
    if (v->compact && need > nc) {
        free(chain);
        return fail(e, "incomplete file: %s", path);
    }
    fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) {
        free(chain);
        return fail(e, "cannot create %s: %s", path, strerror(errno));
    }
    for (i = 0; i < need && !rc; i++) {
        size_t n = left < CSZ ? (size_t)left : CSZ;
        if (i < nc) {
            if (v->compact) {
                if (ext_cluster(v, chain[i], buf, e)) {
                    rc = -1;
                    break;
                }
            } else ext_cluster_soft(v, chain[i], buf);
        } else {
            memset(buf, 0, sizeof buf);
        }
        if (write_all(fd, buf, n) < 0) {
            rc = fail(e, "cannot write %s: %s", path, strerror(errno));
        }
        left -= n;
    }
    (void)ext_cluster;
    free(chain);
    if (close(fd) < 0 && !rc) {
        rc = fail(e, "cannot write %s: %s", path, strerror(errno));
    }
    return rc;
}

static int ext_dir(Vol *v, uint32_t cl, const char *path, int depth, Err *e)
{
    uint32_t *chain = NULL, nc = 0, i;
    uint8_t *buf, lfn[20][32];
    int nlfn = 0, rc;

    if (depth > 64) {
        return fail(e, "data volume: folders nested too deep");
    }
    rc = ext_chain(v, cl, &chain, &nc, e);
    if (rc) {
        return rc;
    }
    if (!nc) {
        free(chain);
        return fail(e, "%s: folder has no clusters", path);
    }
    buf = xcalloc((size_t)nc * CSZ, 1);
    for (i = 0; i < nc && !rc; i++) {
        rc = ext_cluster(v, chain[i], buf + (size_t)i * CSZ, e);
    }
    free(chain);
    for (size_t off = 0; off + 32 <= (size_t)nc * CSZ && !rc; off += 32) {
        uint8_t *ent = buf + off;
        char *name, *full;
        uint32_t first, size;
        int isdir;

        if (ent[0] == 0) {
            break;
        }
        if (ent[0] == 0xe5) {
            nlfn = 0;
            continue;
        }
        if (ent[11] == 0x0f) {
            if (nlfn < 20) {
                memcpy(lfn[nlfn++], ent, 32);
            }
            continue;
        }
        if ((ent[11] & 0x08) || ent[0] == '.') {
            nlfn = 0;               /* volume label, "." and ".." */
            continue;
        }
        name = nlfn ? lfn_name(lfn, nlfn) : sfn_name(ent);
        nlfn = 0;
        first = get16(ent + 20) << 16 | get16(ent + 26);
        size = get32(ent + 28);
        isdir = (ent[11] & 0x10) != 0;
        full = xcalloc(strlen(path) + strlen(name) + 2, 1);
        sprintf(full, "%s/%s", path, name);
        if (!name[0] || !strcmp(name,".") || !strcmp(name,"..") || strchr(name, '/')) {
            rc = fail(e, "data volume: bad file name");
        } else if (isdir) {
            if (mkdir(full, 0755) < 0 && errno != EEXIST) {
                rc = fail(e, "cannot create %s: %s", full, strerror(errno));
            } else {
                rc = ext_dir(v, first, full, depth + 1, e);
            }
        } else {
            rc = ext_file(v, first, size, full, e);
        }
        free(full);
        free(name);
    }
    free(buf);
    return rc;
}

int nanolib_nand_extract(const char *nand_path, const char *out_root,
                         char *errbuf, size_t errlen)
{
    Err e = { errbuf, errlen };
    Vol v;
    int rc;

    if (errbuf && errlen) {
        errbuf[0] = 0;
    }
    memset(&v, 0, sizeof v);
    v.fd = -1;
    if (!out_root || !out_root[0]) {
        return fail(&e, "no output folder");
    }
    if (mkdir(out_root, 0755) < 0 && errno != EEXIST) {
        return fail(&e, "cannot create %s: %s", out_root, strerror(errno));
    }
    rc = ext_scan(&v, nand_path, &e);
    if (!rc) {
        rc = ext_volume(&v, &e);
    }
    if (!rc) {
        rc = ext_dir(&v, v.rootcl, out_root, 0, &e);
    }
    if (v.fd >= 0) {
        close(v.fd);
    }
    free(v.map);
    free(v.fat);
    return rc;
}

/* N6OV0001 uses 8 KB logical pages. Resolve equal update sequence
 * numbers in NAND programming order, not hash-table serialization order. */
static int n6_index(Vol *v, const char *overlay, Err *e)
{
    uint8_t head[22];
    struct stat st;
    v->overlay = open(overlay, O_RDONLY);
    if (v->overlay < 0 || fstat(v->overlay, &st) || pread_all(v->overlay, head, 16, 0) ||
        memcmp(head, "N6OV0001", 8)) return fail(e, "invalid nano 6 snapshot");
    off_t pos = 16 + (off_t)get32(head+8) * 8;
    uint32_t n = get32(head + 12);
    if (pos + (off_t)n * (12 + 16384) != st.st_size) return fail(e, "incomplete nano 6 snapshot");
    v->map = xcalloc(0xe5180 / 2, sizeof(ExtLba));
    for (uint32_t i = 0; i < n; i++, pos += 12 + 16384) {
        if (pread_all(v->overlay, head, sizeof(head), pos) || get32(head+8) != 16384)
            return fail(e, "invalid nano 6 NAND page");
        uint32_t lpn = get32(head+12), row = get32(head+4);
        if (get32(head) || head[21] != 0x40 || lpn < 0x6040 || lpn-0x6040 >= 0xe5180/2) continue;
        uint64_t seq = ((uint64_t)get32(head+16) << 32) |
            ((row & ~255u) | ((row & 127) << 1) | ((row >> 7) & 1));
        ExtLba *entry = &v->map[lpn-0x6040];
        if (seq >= entry->seq) {
            entry->seq = seq;
            entry->off = pos + 12;
        }
    }
    return 0;
}

int nanolib_nano6_export(const char *volume, const char *overlay,
                         const char *dest, char *errbuf, size_t len)
{
    Err e = { errbuf, len };
    Vol v = { .fd = open(volume, O_RDONLY), .overlay = -1 };
    struct stat st;
    int rc = 0;
    if (v.fd < 0 || fstat(v.fd, &st) || !S_ISREG(st.st_mode) ||
        st.st_size < 32*SECT || st.st_size % SECT || st.st_size > 0xe5180LL * SECT) {
        rc = fail(&e, "missing or invalid nano 6 FAT32 volume");
    } else {
        v.compact = st.st_size;
        if (overlay) rc = n6_index(&v, overlay, &e);
        if (!rc) rc = ext_volume(&v, &e);
        if (!rc && mkdir(dest, 0755)) rc = fail(&e, "choose a new folder: %s", dest);
        if (!rc) rc = ext_dir(&v, v.rootcl, dest, 0, &e);
    }
    if (v.fd >= 0) close(v.fd);
    if (v.overlay >= 0) close(v.overlay);
    free(v.map);
    free(v.fat);
    return rc;
}

int nanolib_nand_check(const char *nand_path, char *errbuf, size_t errlen)
{
    Err e = { errbuf, errlen };
    Base b;
    int rc;

    if (errbuf && errlen) {
        errbuf[0] = 0;
    }
    rc = base_open(&b, nand_path, &e);
    base_close(&b);
    return rc;
}

int nanolib_nand_guid(const char *nand_path, char guid[17])
{
    Err e = { NULL, 0 };
    Base b;
    uint8_t rec[REC_SIZE];
    int rc = -1;

    if (base_open(&b, nand_path, &e) < 0) {
        base_close(&b);
        return -1;
    }
    for (uint32_t i = 0; i < b.nother && rc; i++) {
        /* VFL special page: 0x80-byte special header, then the payload */
        const uint8_t *scfg = rec + REC_HDR + 0x80;
        if (pread_all(b.fd, rec, REC_SIZE, b.other[i]) < 0 ||
            memcmp(scfg, "gfCS", 4)) {
            continue;
        }
        uint32_t n = get32(scfg + 0x14);
        for (uint32_t k = 0; k < n && 0x18 + 20 * (k + 1) <= 0x2000; k++) {
            const uint8_t *ent = scfg + 0x18 + 20 * k;
            if (!memcmp(ent, "dIwF", 4)) {
                for (int j = 0; j < 8; j++) {
                    snprintf(guid + 2 * j, 3, "%02X", ent[4 + 4 + 7 - j]);
                }
                rc = 0;
                break;
            }
        }
    }
    base_close(&b);
    return rc;
}

/* ----------------------------------------------------- cbk signing --- */

extern void calcHashAB(uint8_t *target, const uint8_t *sha1,
                       const uint8_t *uuid, const uint8_t *rnd_bytes);

static uint32_t nl_rol32(uint32_t v, unsigned n)
{
    return (v << n) | (v >> (32u - n));
}

static void nl_sha1_block(uint32_t h[5], const uint8_t blk[64])
{
    uint32_t w[80], a, b, c, d, e;
    for (int i = 0; i < 16; i++) {
        w[i] = ((uint32_t)blk[i * 4] << 24) | ((uint32_t)blk[i * 4 + 1] << 16) |
               ((uint32_t)blk[i * 4 + 2] << 8) | (uint32_t)blk[i * 4 + 3];
    }
    for (int i = 16; i < 80; i++) {
        w[i] = nl_rol32(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1);
    }
    a = h[0]; b = h[1]; c = h[2]; d = h[3]; e = h[4];
    for (int i = 0; i < 80; i++) {
        uint32_t f, k;
        if (i < 20)      { f = (b & c) | ((~b) & d); k = 0x5a827999u; }
        else if (i < 40) { f = b ^ c ^ d;            k = 0x6ed9eba1u; }
        else if (i < 60) { f = (b & c) | (b & d) | (c & d); k = 0x8f1bbcdcu; }
        else             { f = b ^ c ^ d;            k = 0xca62c1d6u; }
        uint32_t t = nl_rol32(a, 5) + f + e + k + w[i];
        e = d; d = c; c = nl_rol32(b, 30); b = a; a = t;
    }
    h[0] += a; h[1] += b; h[2] += c; h[3] += d; h[4] += e;
}

static void nl_sha1(const uint8_t *data, size_t len, uint8_t out[20])
{
    uint32_t h[5] = {
        0x67452301u, 0xefcdab89u, 0x98badcfeu, 0x10325476u, 0xc3d2e1f0u
    };
    uint8_t tail[128];
    size_t off = 0;
    while (off + 64 <= len) {
        nl_sha1_block(h, data + off);
        off += 64;
    }
    size_t rem = len - off;
    memset(tail, 0, sizeof(tail));
    if (rem) memcpy(tail, data + off, rem);
    tail[rem] = 0x80;
    size_t pad = (rem + 1 <= 56) ? 64 : 128;
    uint64_t bits = (uint64_t)len * 8u;
    for (int i = 0; i < 8; i++) {
        tail[pad - 1 - i] = (uint8_t)(bits >> (i * 8));
    }
    nl_sha1_block(h, tail);
    if (pad == 128) nl_sha1_block(h, tail + 64);
    for (int i = 0; i < 5; i++) {
        out[i * 4 + 0] = (uint8_t)(h[i] >> 24);
        out[i * 4 + 1] = (uint8_t)(h[i] >> 16);
        out[i * 4 + 2] = (uint8_t)(h[i] >> 8);
        out[i * 4 + 3] = (uint8_t)(h[i]);
    }
}

int nanolib_sign_cbk(const char *locations_itdb, const char *out_cbk,
                     const uint8_t guid[8], char *errbuf, size_t errlen)
{
    Err e = { errbuf, errlen };
    struct stat st;
    int in_fd = -1, out_fd = -1, rc = -1;
    uint8_t *pages = NULL;
    uint8_t page[1024], master[20], sig[57], zero8[8] = {0}, zero23[23] = {0};

    if (errbuf && errlen) errbuf[0] = 0;
    in_fd = open(locations_itdb, O_RDONLY);
    if (in_fd < 0 || fstat(in_fd, &st) < 0 || !S_ISREG(st.st_mode)) {
        fail(&e, "cannot open %s: %s", locations_itdb, strerror(errno));
        goto done;
    }
    if (st.st_size <= 0 || st.st_size > 64LL * 1024 * 1024) {
        fail(&e, "invalid Locations.itdb size");
        goto done;
    }
    size_t sz = (size_t)st.st_size;
    size_t nb = (sz + 1023u) / 1024u;
    pages = malloc(nb * 20u);
    if (!pages) {
        fail(&e, "out of memory");
        goto done;
    }
    for (size_t i = 0; i < nb; i++) {
        size_t want = (sz - i * 1024u > 1024u) ? 1024u : (sz - i * 1024u);
        if (pread_all(in_fd, page, want, (off_t)(i * 1024u)) < 0) {
            fail(&e, "cannot read %s", locations_itdb);
            goto done;
        }
        nl_sha1(page, want, pages + i * 20u);
    }
    nl_sha1(pages, nb * 20u, master);
    calcHashAB(sig, master, guid ? guid : zero8, zero23);

    out_fd = open(out_cbk, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (out_fd < 0) {
        fail(&e, "cannot create %s: %s", out_cbk, strerror(errno));
        goto done;
    }
    if (write_all(out_fd, sig, sizeof(sig)) < 0 ||
        write_all(out_fd, master, sizeof(master)) < 0 ||
        write_all(out_fd, pages, nb * 20u) < 0) {
        fail(&e, "cannot write %s: %s", out_cbk, strerror(errno));
        goto done;
    }
    rc = 0;
done:
    if (in_fd >= 0) close(in_fd);
    if (out_fd >= 0 && close(out_fd) < 0 && rc == 0) {
        rc = fail(&e, "cannot close %s: %s", out_cbk, strerror(errno));
    }
    free(pages);
    return rc;
}
