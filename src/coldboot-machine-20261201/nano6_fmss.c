/*
 * nano6_fmss.c -- FMSS (flash memory / NAND) controller model at 0x38A00000.
 *
 * Modelled from the nano6 microcode (0x088875a8 READ/READID), the nano5G
 * FMSS/ECC register notes (same generation block) and the parameters the osos
 * FIL driver writes: FMC local sector/parity buffers, ECC slot engine,
 * dedicated DMA, an mmap-backed NAND page store with sparse copy-on-write
 * dirty/erased overlay, and the M2 sequencer.
 *
 * Performance architecture:
 *   - Base NAND image (N6ND0001) is mapped read-only via mmap() with a
 *     sorted sidecar index (<path>.idx, N6IX0001) validated by size+mtime.
 *     Clean file-backed pages are faulted lazily and stay evictable (low RSS).
 *   - Runtime writes go into a sparse dirty hash table (copy-on-write from
 *     base); erases record erased base keys without mutating the base file.
 *   - Save states persist only the sparse dirty/erased overlay (N6OV0001).
 *   - FMC NAND transfers, FMC DMA transfers, and M2 sequencer instruction
 *     fetches operate in bulk instead of byte-by-byte hash/MMIO loops.
 *
 * Env knobs:
 *   NANO6_FMSS_TRACE=1     log register accesses (CPU accesses only)
 *   NANO6_FMSS_VMTRACE=1   log sequencer MMIO accesses
 *   NANO6_FMSS_ID=<hex>    override the 4-byte CE0 ID (little endian word)
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include <zlib.h>
#include "qemu/error-report.h"
#include "exec/memory.h"
#include "exec/address-spaces.h"
#include "hw/core/cpu.h"
#include "target/arm/cpu.h"
#include "hw/irq.h"
#include "sysemu/reset.h"
#include "qemu/timer.h"
#include "migration/vmstate.h"
#include "nano7_clock.h"
#include "nano6_fmss.h"
#include <sys/mman.h>
#include <sys/stat.h>
#include <fcntl.h>

#define FMSS_SIZE        0x1000
#define FMSS_NUM_CE      1
#define FMSS_MAX_STEPS   200000

/* Raw NAND page stream size (data + spare, generously padded). */
#define NAND_RAW_MAX     0x4000
/* Geometry record 0x85f0b90 row 2 (ID 0x32940945): 128 pages/block */
#define NAND_PAGES_BLOCK 128

/* FMC registers */
#define FMC_CTRL0        0x000
#define FMC_CTRL1        0x004
#define FMC_CMD          0x008
#define FMC_ADDR0        0x00c
#define FMC_ADDR1        0x010
#define FMC_DATA_SEL     0x014
#define FMC_18           0x018
#define FMC_1C           0x01c
#define FMC_24           0x024
#define FMC_28           0x028
#define FMC_ANUM         0x02c
#define FMC_DNUM         0x030
#define FMC_DMA_ADDR     0x034
#define FMC_DMA_CTRL     0x038
#define FMC_FIFO_CMD     0x040
#define FMC_IRQ_EN       0x044
#define FMC_STATUS       0x048
#define FMC_NSTAT        0x04c
#define FMC_58           0x058
#define FMC_5C           0x05c
#define FMC_FIFO0        0x060
#define FMC_FIFO1        0x064
#define FMC_FIFO2        0x068
#define FMC_FIFO_WIN     0x080
/* Transfer buffers hold DNUM+1 bytes (13-bit DNUM: up to 8192). */
#define FMC_BUF_MAX      8192
#define FMC_1E4          0x1e4
#define FMC_1E8          0x1e8

/* ECC registers */
#define ECC_CTRL         0x804
#define ECC_808          0x808
#define ECC_RESULT       0x80c
#define ECC_STATUS       0x810
#define ECC_14           0x814
#define ECC_18           0x818
#define ECC_RESET        0x81c
#define ECC_820          0x820
#define ECC_PARITY       0x840

/* FMC status bits */
#define FMC_ST_CMD       (1u << 1)
#define FMC_ST_ADDR      (1u << 2)
#define FMC_ST_DATA      (1u << 3)
#define FMC_ST_DMA       (1u << 20)
#define FMC_ST_READY     (1u << 23)
#define FMC_IDLE_STATUS  0x000c3000u

/* FMSS registers */
#define FMSS_CTRL        0xc00
#define FMSS_PROG        0xc04
#define FMSS_STATE       0xc08
#define FMSS_CS_IRQ      0xc0c
#define FMSS_C10         0xc10
#define FMSS_R(n)        (0xc18 + 4 * (n))
#define FMSS_PC          0xc38
#define FMSS_FAULT_VEC   0xc4c
#define FMSS_HD          0xc60
#define FMSS_HD_ACK      0xc64
#define FMSS_HD_MODE     0xc6c

#define FMSS_CS_DONE     1u
#define FMSS_CS_ERR      4u

#define NAND_P0(ce, row) (((uint64_t)(uint32_t)(ce) << 32) | (uint32_t)(row))

#define NAND_IMG_MAGIC   "N6ND0001"
#define NAND_IDX_MAGIC   "N6IX0001"
#define NAND_OV_MAGIC    "N6OV0001"

typedef struct N6NandEntry {
    uint64_t key;
    uint64_t off;
    uint32_t len;
    uint32_t seq;
} N6NandEntry;

typedef struct N6IdxHdr {
    char magic[8];
    uint64_t file_size;
    int64_t file_mtime;
    uint32_t count;
    uint32_t pad;
} N6IdxHdr;

typedef struct Nano6FMSS {
    MemoryRegion mmio;
    uint32_t regs[FMSS_SIZE / 4];
    bool written[FMSS_SIZE / 4];

    /* FMC */
    int32_t ce;
    uint32_t ctrl0, ctrl1, addr0, addr1, data_sel;
    uint32_t reg18, reg1c, reg24, reg28, anum, dnum;
    uint32_t dma_addr, dma_ctrl, irq_en, status, nstat, fifo_cmd;
    uint32_t fifo_words[3];
    uint8_t meta_in[12];
    uint8_t meta_latch[12];
    bool meta_valid;

    /* ECC engine */
    uint32_t ecc_ctrl, ecc_808, ecc_result, ecc_status, ecc_14, ecc_18;
    uint32_t ecc_820;
    uint32_t ecc_parity[8];

    /* local buffers */
    uint8_t dbuf[2][FMC_BUF_MAX];
    uint8_t pbuf[2][128];
    int32_t last_data, last_parity;

    /* CPU FIFO window (0x080) */
    bool fifo_win_armed;
    int32_t fifo_win_buf;
    uint32_t fifo_win_pos;

    /* NAND bus state */
    uint8_t last_cmd;
    bool read_active, prog_pending, erase_pending;
    uint32_t pend_row, pend_col, read_row, read_pos, write_pos;

    /* Read-only mmap'd base NAND + sorted index + sparse dirty/erased overlay */
    bool packed;
    uint8_t unpacked[NAND_RAW_MAX];
    struct {
        uint64_t off;
        uint32_t lru;
        bool valid;
    } zcache[16];
    uint8_t (*zcache_buf)[NAND_RAW_MAX];
    uint32_t zcache_tick;
    const uint8_t *base_map;
    size_t base_size;
    N6NandEntry *base_idx;
    uint32_t base_count;
    int volume_fd;
    uint64_t volume_size;
    uint8_t volume_page[NAND_RAW_MAX];
    GHashTable *pages;   /* gint64* key -> uint8_t[NAND_RAW_MAX] (dirty COW) */
    GHashTable *erased;  /* gint64* key -> GINT_TO_POINTER(1) (erased base) */

    /* FMSS sequencer */
    uint32_t cs_status;
    uint32_t fmss_pc;
    bool in_vm;
    qemu_irq irq;
    bool trace;
    bool trace_vm;
    bool runlog;
    bool dbg;
    uint64_t dbg_from;
    uint64_t vm_log;
    uint32_t vm_pc;
    uint8_t id[8];
    uint64_t runs;

    char *dump_path;
    char *load_path;
    uint64_t dump_run;
} Nano6FMSS;

static Nano6FMSS nano6_fmss_state;

static inline uint32_t fmss_pc_val(void)
{
    return current_cpu ? ARM_CPU(current_cpu)->env.regs[15] : 0;
}

static inline uint32_t fmss_lr_val(void)
{
    return current_cpu ? ARM_CPU(current_cpu)->env.regs[14] : 0;
}

static long fmss_env_long(const char *name, long def)
{
    const char *v = getenv(name);
    char *end;
    long n;

    if (!v || !*v) {
        return def;
    }
    errno = 0;
    n = strtol(v, &end, 0);
    if (*end != '\0' || errno != 0) {
        warn_report("nano6: invalid %s='%s', using %ld", name, v, def);
        return def;
    }
    return n;
}

static void fmss_update_irq(Nano6FMSS *s)
{
    if (s->irq) {
        qemu_set_irq(s->irq, (s->cs_status & 0xd) &&
                             (s->regs[FMSS_C10 / 4] & 1));
    }
}

/* ---------------- mmap base NAND + sorted index + COW overlay ---------------- */

static int nand_entry_cmp(const void *a, const void *b)
{
    const N6NandEntry *ea = a;
    const N6NandEntry *eb = b;

    if (ea->key < eb->key) {
        return -1;
    }
    if (ea->key > eb->key) {
        return 1;
    }
    if (ea->seq < eb->seq) {
        return -1;
    }
    if (ea->seq > eb->seq) {
        return 1;
    }
    return 0;
}

static const N6NandEntry *nand_base_find(const Nano6FMSS *s, uint64_t key)
{
    uint32_t lo = 0, hi = s->base_count;

    while (lo < hi) {
        uint32_t mid = lo + ((hi - lo) >> 1);
        uint64_t mk = s->base_idx[mid].key;
        if (mk < key) {
            lo = mid + 1;
        } else if (mk > key) {
            hi = mid;
        } else {
            return &s->base_idx[mid];
        }
    }
    return NULL;
}

static uint32_t nand_base_lower_bound(const Nano6FMSS *s, uint64_t key)
{
    uint32_t lo = 0, hi = s->base_count;

    while (lo < hi) {
        uint32_t mid = lo + ((hi - lo) >> 1);
        if (s->base_idx[mid].key < key) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return lo;
}

/* N20 nand-full2: CE0, logical blocks start three blocks after the boot
 * area. Odd logical pages are in the upper half of each physical block.
 * Volume writes always enter the normal snapshot overlay. */
static bool n6_volume_page(Nano6FMSS *s, int ce, uint32_t row, uint8_t *dst)
{
    if (s->volume_fd < 0 || ce != 0 || row < 0x6300 || row >= 0x78c00) {
        return false;
    }
    uint32_t lpn = ((row & ~255u) - 0x300) | ((row & 127) << 1) | ((row >> 7) & 1);
    if (lpn < 0x6040 || lpn - 0x6040 >= 0xe5180 / 2) {
        return false;
    }
    uint64_t off = (uint64_t)(lpn - 0x6040) * 8192;
    uint8_t data[8192] = { 0 };
    if (off < s->volume_size) {
        size_t n = MIN(s->volume_size - off, sizeof(data));
        if (pread(s->volume_fd, data, n, off) != n) {
            error_report("nano6: cannot read volume at LPN %x", lpn);
            memset(dst, 0xff, NAND_RAW_MAX);
            return true;
        }
    }
    memset(dst, 0, NAND_RAW_MAX);
    for (int j = 0; j < 8; j++) {
        uint8_t *header = dst + (j ? 10 + j * 1077 : 0);
        stl_le_p(header, lpn);
        stl_le_p(header + 4, 0x33);
        header[8] = 0xff;
        header[9] = 0x40;
        memcpy(dst + 63 + j * 1077, data + j * 1024, 1024);
    }
    return true;
}

static void n6_open_volume(Nano6FMSS *s)
{
    const char *path = getenv("NANO6_VOLUME");
    uint8_t b[512];
    struct stat st;
    s->volume_fd = -1;
    s->volume_size = 0;
    if (!path || !*path) {
        return;
    }
    int fd = open(path, O_RDONLY);
    if (fd < 0 || fstat(fd, &st) || !S_ISREG(st.st_mode) ||
        st.st_size < 32 * 4096 || st.st_size % 4096 ||
        st.st_size > 0xe5180ULL * 4096 || pread(fd, b, sizeof(b), 0) != sizeof(b) ||
        lduw_le_p(b + 11) != 4096 || b[13] != 8 || ldl_le_p(b + 32) != 0xe5180 ||
        memcmp(b + 82, "FAT32   ", 8) || lduw_le_p(b + 510) != 0xaa55) {
        if (fd >= 0) {
            close(fd);
        }
        error_report("nano6: invalid compact FAT32 volume %s", path);
        exit(1);
    }
    s->volume_size = st.st_size;
    s->volume_fd = fd;
    fprintf(stderr, "[nano6] FAT32 %s (%" PRIu64 " bytes)\n", path, s->volume_size);
}

bool nano6_fmss_reload_volume(void)
{
    Nano6FMSS *s = &nano6_fmss_state;
    const char *path = getenv("NANO6_VOLUME");
    int new_fd = -1;
    uint64_t new_size = 0;

    if (path && *path) {
        uint8_t b[512];
        struct stat st;
        int fd = open(path, O_RDONLY);
        if (fd < 0 || fstat(fd, &st) || !S_ISREG(st.st_mode) ||
            st.st_size < 32 * 4096 || st.st_size % 4096 ||
            st.st_size > 0xe5180ULL * 4096 || pread(fd, b, sizeof(b), 0) != sizeof(b) ||
            lduw_le_p(b + 11) != 4096 || b[13] != 8 || ldl_le_p(b + 32) != 0xe5180 ||
            memcmp(b + 82, "FAT32   ", 8) || lduw_le_p(b + 510) != 0xaa55) {
            if (fd >= 0) {
                close(fd);
            }
            error_report("nano6: reload invalid FAT32 volume %s", path);
            return false;
        }
        new_fd = fd;
        new_size = st.st_size;
    }
    if (s->volume_fd >= 0) {
        close(s->volume_fd);
    }
    s->volume_fd = new_fd;
    s->volume_size = new_size;
    if (s->pages) {
        g_hash_table_remove_all(s->pages);
    }
    if (s->erased) {
        g_hash_table_remove_all(s->erased);
    }
    fprintf(stderr, "[nano6] hot-reloaded volume: %s (%" PRIu64 " bytes)\n",
            (path && *path) ? path : "<stock NAND>", s->volume_size);
    return true;
}

/* N6NZ0001 adds a little-endian compressed length before each zlib page.
 * The controller reads a page in 8-16 sector chunks, so cache the last 16
 * decompressed pages (256 KiB) to avoid re-inflating the same page per sector. */
static const uint8_t *nand_base_data(Nano6FMSS *s, const N6NandEntry *e)
{
    const uint8_t *p = s->base_map + e->off;
    int victim = 0;
    uint8_t *dst;

    if (!s->packed) {
        return p;
    }
    if (!s->zcache_buf) {
        s->zcache_buf = g_malloc(sizeof(*s->zcache_buf) * ARRAY_SIZE(s->zcache));
        memset(s->zcache, 0, sizeof(s->zcache));
    }
    for (int i = 0; i < (int)ARRAY_SIZE(s->zcache); i++) {
        if (s->zcache[i].valid && s->zcache[i].off == e->off) {
            s->zcache[i].lru = ++s->zcache_tick;
            return s->zcache_buf[i];
        }
        if (!s->zcache[i].valid) {
            victim = i;
        } else if (s->zcache[victim].valid &&
                   s->zcache[i].lru < s->zcache[victim].lru) {
            victim = i;
        }
    }
    dst = s->zcache_buf[victim];
    uLongf size = e->len;
    if (ldl_le_p(p) > s->base_size - e->off - 4 ||
        uncompress(dst, &size, p + 4, ldl_le_p(p)) != Z_OK ||
        size != e->len) {
        error_report("nano6: corrupt compressed NAND page at %" PRIu64,
                     (uint64_t)e->off);
        memset(dst, 0xff, NAND_RAW_MAX);
        s->zcache[victim].valid = false;
        return dst;
    }
    s->zcache[victim].off = e->off;
    s->zcache[victim].lru = ++s->zcache_tick;
    s->zcache[victim].valid = true;
    return dst;
}

static const uint8_t *nand_page_find_ro(Nano6FMSS *s, int ce, uint32_t row,
                                        uint32_t *out_len)
{
    gint64 k = (gint64)NAND_P0(ce, row);
    uint8_t *dirty = g_hash_table_lookup(s->pages, &k);

    if (dirty) {
        *out_len = NAND_RAW_MAX;
        return dirty;
    }
    if (g_hash_table_contains(s->erased, &k)) {
        *out_len = 0;
        return NULL;
    }
    if (n6_volume_page(s, ce, row, s->volume_page)) {
        *out_len = NAND_RAW_MAX;
        return s->volume_page;
    }
    if (s->base_count) {
        const N6NandEntry *e = nand_base_find(s, (uint64_t)k);
        if (e) {
            *out_len = e->len;
            return nand_base_data(s, e);
        }
    }
    *out_len = 0;
    return NULL;
}

static uint8_t *nand_page_get_rw(Nano6FMSS *s, int ce, uint32_t row)
{
    gint64 k = (gint64)NAND_P0(ce, row);
    uint8_t *p = g_hash_table_lookup(s->pages, &k);

    if (p) {
        return p;
    }
    p = g_malloc(NAND_RAW_MAX);
    if (g_hash_table_remove(s->erased, &k)) {
        memset(p, 0xff, NAND_RAW_MAX);
    } else if (!n6_volume_page(s, ce, row, p)) {
        const N6NandEntry *e = s->base_count ?
                               nand_base_find(s, (uint64_t)k) : NULL;
        if (e) {
            uint32_t n = MIN(e->len, (uint32_t)NAND_RAW_MAX);
            memcpy(p, nand_base_data(s, e), n);
            if (n < NAND_RAW_MAX) {
                memset(p + n, 0xff, NAND_RAW_MAX - n);
            }
        } else {
            memset(p, 0xff, NAND_RAW_MAX);
        }
    }
    {
        gint64 *kp = g_new(gint64, 1);
        *kp = k;
        g_hash_table_insert(s->pages, kp, p);
    }
    return p;
}

static void nand_erase_block(Nano6FMSS *s, int ce, uint32_t row)
{
    uint32_t blk = row / NAND_PAGES_BLOCK;
    uint32_t r0 = blk * NAND_PAGES_BLOCK;
    uint32_t r1 = r0 + NAND_PAGES_BLOCK;
    GHashTableIter it;
    gpointer key, val;

    g_hash_table_iter_init(&it, s->pages);
    while (g_hash_table_iter_next(&it, &key, &val)) {
        uint64_t k = (uint64_t)*(gint64 *)key;
        int pce = (int)(k >> 32);
        uint32_t prow = (uint32_t)k;
        if (pce == ce && prow >= r0 && prow < r1) {
            g_hash_table_iter_remove(&it);
        }
    }
    if (s->volume_fd >= 0 && ce == 0 && r0 >= 0x6300 && r0 < 0x78c00) {
        for (uint32_t row = r0; row < r1; row++) {
            gint64 *key = g_new(gint64, 1);
            *key = NAND_P0(ce, row);
            g_hash_table_replace(s->erased, key, GINT_TO_POINTER(1));
        }
    }
    if (s->base_count) {
        uint64_t k0 = NAND_P0(ce, r0);
        uint64_t k1 = NAND_P0(ce, r1);
        uint32_t idx = nand_base_lower_bound(s, k0);
        while (idx < s->base_count && s->base_idx[idx].key < k1) {
            gint64 ek = (gint64)s->base_idx[idx].key;
            if (!g_hash_table_contains(s->erased, &ek)) {
                gint64 *kp = g_new(gint64, 1);
                *kp = ek;
                g_hash_table_insert(s->erased, kp, GINT_TO_POINTER(1));
            }
            idx++;
        }
    }
}

static bool nand_try_load_index(Nano6FMSS *s, const char *idx_path,
                                uint64_t fsize, int64_t fmtime)
{
    int fd = open(idx_path, O_RDONLY);
    struct stat st;
    N6IdxHdr hdr;
    size_t body;
    N6NandEntry *arr;

    if (fd < 0) {
        return false;
    }
    if (fstat(fd, &st) < 0 || (size_t)st.st_size < sizeof(hdr) ||
        read(fd, &hdr, sizeof(hdr)) != (ssize_t)sizeof(hdr)) {
        close(fd);
        return false;
    }
    if (memcmp(hdr.magic, NAND_IDX_MAGIC, 8) != 0 ||
        hdr.file_size != fsize || hdr.file_mtime != fmtime) {
        close(fd);
        return false;
    }
    if (hdr.count > (SIZE_MAX - sizeof(hdr)) / sizeof(N6NandEntry)) {
        close(fd);
        return false;
    }
    body = (size_t)hdr.count * sizeof(N6NandEntry);
    if ((size_t)st.st_size != sizeof(hdr) + body) {
        close(fd);
        return false;
    }
    arr = g_malloc(body ? body : 1);
    if (body) {
        size_t got = 0;
        while (got < body) {
            ssize_t r = read(fd, (uint8_t *)arr + got, body - got);
            if (r <= 0) {
                g_free(arr);
                close(fd);
                return false;
            }
            got += (size_t)r;
        }
    }
    close(fd);
    for (size_t i = 0; i < hdr.count; i++) {
        if (arr[i].len > NAND_RAW_MAX || arr[i].off > fsize ||
            (s->packed ? 4 : arr[i].len) > fsize - arr[i].off) {
            g_free(arr);
            return false;
        }
    }
    s->base_idx = arr;
    s->base_count = hdr.count;
    return true;
}

static void nand_save_index(const Nano6FMSS *s, const char *idx_path,
                            uint64_t fsize, int64_t fmtime)
{
    g_autofree char *tmp = g_strconcat(idx_path, ".tmp", NULL);
    int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    N6IdxHdr hdr;
    size_t body = (size_t)s->base_count * sizeof(N6NandEntry);
    const uint8_t *p;
    size_t left;

    if (fd < 0) {
        return;
    }
    memset(&hdr, 0, sizeof(hdr));
    memcpy(hdr.magic, NAND_IDX_MAGIC, 8);
    hdr.file_size = fsize;
    hdr.file_mtime = fmtime;
    hdr.count = s->base_count;
    if (write(fd, &hdr, sizeof(hdr)) != (ssize_t)sizeof(hdr)) {
        close(fd);
        unlink(tmp);
        return;
    }
    p = (const uint8_t *)s->base_idx;
    left = body;
    while (left > 0) {
        ssize_t w = write(fd, p, left);
        if (w <= 0) {
            close(fd);
            unlink(tmp);
            return;
        }
        p += w;
        left -= (size_t)w;
    }
    close(fd);
    if (rename(tmp, idx_path) < 0) {
        unlink(tmp);
    }
}

static void nano6_fmss_load_nand(Nano6FMSS *s)
{
    int64_t t0 = g_get_monotonic_time();
    int fd;
    struct stat st;
    void *m;
    uint32_t count, i, out = 0;
    size_t off;
    g_autofree char *idx_path = NULL;
    bool from_idx = false;

    if (!s->load_path || !*s->load_path) {
        return;
    }
    fd = open(s->load_path, O_RDONLY);
    if (fd < 0) {
        warn_report("nano6: cannot read NAND image '%s'", s->load_path);
        return;
    }
    if (fstat(fd, &st) < 0 || st.st_size < 12) {
        warn_report("nano6: bad NAND image '%s'", s->load_path);
        close(fd);
        return;
    }
    m = mmap(NULL, (size_t)st.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
    close(fd);
    if (m == MAP_FAILED) {
        warn_report("nano6: cannot mmap NAND image '%s': %s", s->load_path,
                    strerror(errno));
        return;
    }
    s->packed = memcmp(m, "N6NZ0001", 8) == 0;
    if (!s->packed && memcmp(m, NAND_IMG_MAGIC, 8) != 0) {
        warn_report("nano6: bad NAND magic in '%s'", s->load_path);
        munmap(m, (size_t)st.st_size);
        return;
    }
    s->base_map = (const uint8_t *)m;
    s->base_size = (size_t)st.st_size;

    idx_path = g_strconcat(s->load_path, ".idx", NULL);
    if (nand_try_load_index(s, idx_path, (uint64_t)st.st_size,
                            (int64_t)st.st_mtime)) {
        from_idx = true;
    } else {
        count = ldl_le_p(s->base_map + 8);
        if (count > (s->base_size - 12) / 12) {
            warn_report("nano6: invalid NAND count");
            return;
        }
        s->base_idx = g_new(N6NandEntry, count ? count : 1);
        off = 12;
        for (i = 0; i < count; i++) {
            uint32_t ce, row, len;
            if (off + 12 > s->base_size) {
                warn_report("nano6: truncated NAND image at page %u", i);
                break;
            }
            ce = ldl_le_p(s->base_map + off);
            row = ldl_le_p(s->base_map + off + 4);
            len = ldl_le_p(s->base_map + off + 8);
            off += 12;
            size_t stored = len;
            if (s->packed) {
                if (s->base_size - off < 4 ||
                    ldl_le_p(s->base_map + off) > s->base_size - off - 4) {
                    warn_report("nano6: truncated compressed NAND page %u", i);
                    return;
                }
                stored = 4 + ldl_le_p(s->base_map + off);
            }
            if (len > NAND_RAW_MAX || stored > s->base_size - off) {
                warn_report("nano6: truncated NAND image data at page %u", i);
                break;
            }
            s->base_idx[out].key = NAND_P0(ce, row);
            s->base_idx[out].off = off;
            s->base_idx[out].len = len;
            s->base_idx[out].seq = i;
            out++;
            off += stored;
        }
        if (out > 1) {
            uint32_t w = 0;
            qsort(s->base_idx, out, sizeof(N6NandEntry), nand_entry_cmp);
            for (i = 0; i < out; i++) {
                /* keep last entry for duplicate keys (matches hash insert) */
                if (w > 0 && s->base_idx[w - 1].key == s->base_idx[i].key) {
                    s->base_idx[w - 1] = s->base_idx[i];
                } else {
                    s->base_idx[w++] = s->base_idx[i];
                }
            }
            out = w;
        }
        s->base_count = out;
        nand_save_index(s, idx_path, (uint64_t)st.st_size,
                        (int64_t)st.st_mtime);
    }
    fprintf(stderr, "[nano6-fmss] NAND mmap: %u pages from %s (%s, %.1f ms)\n",
            s->base_count, s->load_path,
            from_idx ? "sidecar .idx" : "indexed",
            (g_get_monotonic_time() - t0) / 1e3);
}

/* Write every effective page (base - erased + dirty) in N6ND0001 format. */
static void nano6_fmss_dump_nand(Nano6FMSS *s)
{
    GHashTableIter it;
    gpointer key, val;
    uint32_t count = 0, len = NAND_RAW_MAX, i;
    FILE *f;

    if (!s->dump_path || !*s->dump_path) {
        return;
    }
    for (i = 0; i < s->base_count; i++) {
        gint64 k = (gint64)s->base_idx[i].key;
        if (!g_hash_table_contains(s->erased, &k) &&
            !g_hash_table_contains(s->pages, &k)) {
            count++;
        }
    }
    count += (uint32_t)g_hash_table_size(s->pages);
    if (count == 0) {
        return;
    }
    f = fopen(s->dump_path, "wb");
    if (!f) {
        warn_report("nano6: cannot write NAND dump '%s'", s->dump_path);
        return;
    }
    fwrite(NAND_IMG_MAGIC, 1, 8, f);
    fwrite(&count, 4, 1, f);
    for (i = 0; i < s->base_count; i++) {
        gint64 k = (gint64)s->base_idx[i].key;
        if (!g_hash_table_contains(s->erased, &k) &&
            !g_hash_table_contains(s->pages, &k)) {
            uint32_t ce = (uint32_t)(s->base_idx[i].key >> 32);
            uint32_t row = (uint32_t)s->base_idx[i].key;
            uint32_t blen = s->base_idx[i].len;
            fwrite(&ce, 4, 1, f);
            fwrite(&row, 4, 1, f);
            fwrite(&blen, 4, 1, f);
            fwrite(nand_base_data(s, &s->base_idx[i]), 1, blen, f);
        }
    }
    g_hash_table_iter_init(&it, s->pages);
    while (g_hash_table_iter_next(&it, &key, &val)) {
        uint64_t k = (uint64_t)*(gint64 *)key;
        uint32_t ce = (uint32_t)(k >> 32);
        uint32_t row = (uint32_t)k;
        fwrite(&ce, 4, 1, f);
        fwrite(&row, 4, 1, f);
        fwrite(&len, 4, 1, f);
        fwrite(val, 1, NAND_RAW_MAX, f);
    }
    fclose(f);
    fprintf(stderr, "[nano6-fmss] NAND dump: %u pages -> %s (runs=%" PRIu64 ")\n",
            count, s->dump_path, s->runs);
}

bool nano6_fmss_save_overlay(const char *path)
{
    Nano6FMSS *s = &nano6_fmss_state;
    FILE *f;
    uint32_t n_erased, n_dirty;
    GHashTableIter it;
    gpointer key, val;

    if (!s->pages || !s->erased) {
        return true;
    }
    f = fopen(path, "wb");
    if (!f) {
        warn_report("nano6: cannot write NAND overlay '%s'", path);
        return false;
    }
    n_erased = (uint32_t)g_hash_table_size(s->erased);
    n_dirty = (uint32_t)g_hash_table_size(s->pages);
    if (fwrite(NAND_OV_MAGIC, 1, 8, f) != 8 ||
        fwrite(&n_erased, 4, 1, f) != 1 ||
        fwrite(&n_dirty, 4, 1, f) != 1) {
        fclose(f);
        return false;
    }
    g_hash_table_iter_init(&it, s->erased);
    while (g_hash_table_iter_next(&it, &key, &val)) {
        uint64_t k = (uint64_t)*(gint64 *)key;
        if (fwrite(&k, 8, 1, f) != 1) {
            fclose(f);
            return false;
        }
    }
    g_hash_table_iter_init(&it, s->pages);
    while (g_hash_table_iter_next(&it, &key, &val)) {
        uint64_t k = (uint64_t)*(gint64 *)key;
        uint32_t ce = (uint32_t)(k >> 32);
        uint32_t row = (uint32_t)k;
        uint32_t len = NAND_RAW_MAX;
        if (fwrite(&ce, 4, 1, f) != 1 ||
            fwrite(&row, 4, 1, f) != 1 ||
            fwrite(&len, 4, 1, f) != 1 ||
            fwrite(val, 1, NAND_RAW_MAX, f) != NAND_RAW_MAX) {
            fclose(f);
            return false;
        }
    }
    if (fclose(f) != 0) {
        return false;
    }
    return true;
}

bool nano6_fmss_load_overlay(const char *path)
{
    Nano6FMSS *s = &nano6_fmss_state;
    FILE *f;
    char magic[8];
    uint32_t n_erased, n_dirty, i;

    if (!s->pages || !s->erased) {
        return true;
    }
    g_hash_table_remove_all(s->pages);
    g_hash_table_remove_all(s->erased);
    if (!g_file_test(path, G_FILE_TEST_EXISTS)) {
        return true;
    }
    f = fopen(path, "rb");
    if (!f) {
        return false;
    }
    if (fread(magic, 1, 8, f) != 8 || memcmp(magic, NAND_OV_MAGIC, 8) != 0 ||
        fread(&n_erased, 4, 1, f) != 1 || fread(&n_dirty, 4, 1, f) != 1) {
        fclose(f);
        return false;
    }
    for (i = 0; i < n_erased; i++) {
        uint64_t k;
        gint64 *kp;
        if (fread(&k, 8, 1, f) != 1) {
            fclose(f);
            return false;
        }
        kp = g_new(gint64, 1);
        *kp = (gint64)k;
        g_hash_table_insert(s->erased, kp, GINT_TO_POINTER(1));
    }
    for (i = 0; i < n_dirty; i++) {
        uint32_t ce, row, len;
        uint8_t *p;
        gint64 *kp;
        if (fread(&ce, 4, 1, f) != 1 || fread(&row, 4, 1, f) != 1 ||
            fread(&len, 4, 1, f) != 1 || len > NAND_RAW_MAX) {
            fclose(f);
            return false;
        }
        p = g_malloc(NAND_RAW_MAX);
        if (len && fread(p, 1, len, f) != len) {
            g_free(p);
            fclose(f);
            return false;
        }
        if (len < NAND_RAW_MAX) {
            memset(p + len, 0xff, NAND_RAW_MAX - len);
        }
        kp = g_new(gint64, 1);
        *kp = (gint64)NAND_P0(ce, row);
        g_hash_table_insert(s->pages, kp, p);
    }
    fclose(f);
    return true;
}

void nano6_fmss_clear_overlay(void)
{
    Nano6FMSS *s = &nano6_fmss_state;

    if (s->pages) {
        g_hash_table_remove_all(s->pages);
    }
    if (s->erased) {
        g_hash_table_remove_all(s->erased);
    }
}

/* ---------------- FMC data phases (vectorized) ---------------- */

static inline bool fmss_dbg_on(const Nano6FMSS *s)
{
    return s->dbg && s->runs >= s->dbg_from;
}

static void fmss_dbg_hex(const Nano6FMSS *s, const char *what, const uint8_t *p,
                         unsigned n)
{
    unsigned i, m = n < 16 ? n : 16;

    if (!fmss_dbg_on(s)) {
        return;
    }
    fprintf(stderr, "[fmssdbg] run=%" PRIu64 " %s:", s->runs, what);
    for (i = 0; i < m; i++) {
        fprintf(stderr, " %02x", p[i]);
    }
    fprintf(stderr, "\n");
}

static uint8_t *buffer_for_fill(Nano6FMSS *s, bool data_kind, unsigned *cap)
{
    unsigned sel = s->data_sel & 0xff;

    if (data_kind) {
        if (sel == 1) {
            s->last_data = 0;
            *cap = sizeof(s->dbuf[0]);
            return s->dbuf[0];
        }
        if (sel == 2) {
            s->last_data = 1;
            *cap = sizeof(s->dbuf[1]);
            return s->dbuf[1];
        }
    } else {
        if (sel == 0x10) {
            s->last_parity = 0;
            *cap = sizeof(s->pbuf[0]);
            return s->pbuf[0];
        }
        if (sel == 0x20) {
            s->last_parity = 1;
            *cap = sizeof(s->pbuf[1]);
            return s->pbuf[1];
        }
    }
    *cap = 0;
    return NULL;
}

static uint8_t *buffer_for_drain(Nano6FMSS *s, bool data_kind, unsigned *cap)
{
    uint32_t sel = s->data_sel;
    uint8_t *b = NULL;

    if (data_kind) {
        if (sel & 0x100) {
            b = s->dbuf[0];
        } else if (sel & 0x200) {
            b = s->dbuf[1];
        } else if ((sel & 0xff) == 1) {
            b = s->dbuf[0];
        } else if ((sel & 0xff) == 2) {
            b = s->dbuf[1];
        }
        *cap = b ? sizeof(s->dbuf[0]) : 0;
    } else {
        if (sel & 0x1000) {
            b = s->pbuf[0];
        } else if (sel & 0x2000) {
            b = s->pbuf[1];
        } else if ((sel & 0xff) == 0x10) {
            b = s->pbuf[0];
        } else if ((sel & 0xff) == 0x20) {
            b = s->pbuf[1];
        }
        *cap = b ? sizeof(s->pbuf[0]) : 0;
    }
    return b;
}

static void fmc_nand_data_in(Nano6FMSS *s, bool data_kind)
{
    unsigned n = (s->dnum & 0x1fff) + 1;
    unsigned cap = 0;
    uint8_t *dst = buffer_for_fill(s, data_kind, &cap);
    uint32_t pos0 = s->read_pos;
    int ce = s->ce >= 0 ? s->ce : 0;

    if (dst && cap) {
        unsigned want = MIN(n, cap);
        uint32_t plen = 0;
        const uint8_t *pg = nand_page_find_ro(s, ce, s->read_row, &plen);

        if (pg && pos0 < plen) {
            unsigned avail = MIN(want, (unsigned)(plen - pos0));
            memcpy(dst, pg + pos0, avail);
            if (avail < want) {
                memset(dst + avail, 0xff, want - avail);
            }
        } else {
            memset(dst, 0xff, want);
        }
    }
    s->read_pos = pos0 + n;

    if (fmss_dbg_on(s)) {
        fprintf(stderr, "[fmssdbg] t=%" PRId64 " run=%" PRIu64 " nand_in kind=%s sel=%03x "
                "n=%u row=%x pos=%x..%x dst=%s\n",
                nano7_now_ns() / NANOSECONDS_PER_SECOND, s->runs,
                data_kind ? "data" : "par", s->data_sel & 0xfff, n,
                s->read_row, pos0, s->read_pos,
                dst ? (data_kind ? (s->last_data ? "dbuf1" : "dbuf0")
                                 : (s->last_parity ? "pbuf1" : "pbuf0"))
                    : "NONE");
        if (dst && cap) {
            fmss_dbg_hex(s, data_kind ? "  din_data" : "  din_par", dst,
                         cap < n ? cap : n);
        }
    }
    s->status |= FMC_ST_DATA;
}

static void fmc_nand_data_out(Nano6FMSS *s, bool data_kind)
{
    unsigned n = (s->dnum & 0x1fff) + 1;
    unsigned cap = 0;
    uint8_t *src = buffer_for_drain(s, data_kind, &cap);
    uint32_t pos0 = s->write_pos;
    int ce = s->ce >= 0 ? s->ce : 0;

    if (fmss_dbg_on(s)) {
        fprintf(stderr, "[fmssdbg] run=%" PRIu64 " nand_out kind=%s sel=%03x "
                "n=%u row=%x pos=%x..%x src=%s\n", s->runs,
                data_kind ? "data" : "par", s->data_sel & 0xfff, n,
                s->read_row, pos0, pos0 + n,
                src ? ((src == s->dbuf[0] || src == s->pbuf[0]) ? "buf0"
                                                                 : "buf1")
                    : "NONE");
        if (src && cap) {
            fmss_dbg_hex(s, data_kind ? "  dout_data" : "  dout_par", src,
                         cap < n ? cap : n);
        }
    }
    if (pos0 < NAND_RAW_MAX) {
        unsigned avail = MIN(n, (unsigned)(NAND_RAW_MAX - pos0));
        uint8_t *pg = nand_page_get_rw(s, ce, s->read_row);
        if (src && cap) {
            unsigned copy = MIN(avail, cap);
            memcpy(pg + pos0, src, copy);
            if (copy < avail) {
                memset(pg + pos0 + copy, 0xff, avail - copy);
            }
        } else {
            memset(pg + pos0, 0xff, avail);
        }
    }
    s->write_pos = pos0 + n;
    s->status |= FMC_ST_DATA;
}

static void fmc_dma_out(Nano6FMSS *s)
{
    unsigned cap = 0;
    uint8_t *src = buffer_for_drain(s, true, &cap);
    uint32_t addr = s->dma_addr & 0x7fffffffu & ~3u;
    unsigned n = (s->dnum & 0x1fff) + 1;

    if (fmss_dbg_on(s)) {
        fprintf(stderr, "[fmssdbg] run=%" PRIu64 " dma_out addr=%x sel=%03x "
                "n=%u src=%s\n", s->runs, s->dma_addr, s->data_sel & 0xfff,
                n, src ? ((src == s->dbuf[0]) ? "dbuf0" : "dbuf1") : "NONE");
        if (src) {
            fmss_dbg_hex(s, "  dma_out_data", src, n);
        }
    }
    if (src && cap) {
        unsigned copy = MIN(n, cap);
        address_space_write(&address_space_memory, addr,
                            MEMTXATTRS_UNSPECIFIED, src, copy);
        if (copy < n) {
            address_space_set(&address_space_memory, addr + copy, 0, n - copy,
                              MEMTXATTRS_UNSPECIFIED);
        }
    } else {
        address_space_set(&address_space_memory, addr, 0, n,
                          MEMTXATTRS_UNSPECIFIED);
    }
    s->dma_addr += n;
    s->status |= FMC_ST_DMA;
    if (s->trace && !s->in_vm) {
        fprintf(stderr, "[nano6-fmss] DMA out $%08x dsel=%x src=%s\n",
                addr, s->data_sel, src ? "buf" : "zero");
    }
}

static void fmc_dma_in(Nano6FMSS *s, bool data_kind)
{
    unsigned cap = 0;
    uint8_t *dst = buffer_for_fill(s, data_kind, &cap);
    uint32_t addr = s->dma_addr & 0x7fffffffu & ~3u;
    unsigned n = (s->dnum & 0x1fff) + 1;

    if (dst && cap) {
        unsigned copy = MIN(n, cap);
        address_space_read(&address_space_memory, addr,
                           MEMTXATTRS_UNSPECIFIED, dst, copy);
    }
    if (fmss_dbg_on(s)) {
        fprintf(stderr, "[fmssdbg] run=%" PRIu64 " dma_in addr=%x sel=%03x "
                "n=%u dst=%s\n", s->runs, s->dma_addr, s->data_sel & 0xfff,
                n, dst ? ((dst == s->dbuf[0]) ? "dbuf0" : "dbuf1") : "NONE");
        if (dst && cap) {
            fmss_dbg_hex(s, "  dma_in_data", dst, MIN(n, 16u));
        }
    }
    s->dma_addr += n;
    s->status |= FMC_ST_DMA;
}

static void fmc_latch_address(Nano6FMSS *s)
{
    uint32_t anum = s->anum & 7;

    if (fmss_dbg_on(s)) {
        fprintf(stderr, "[fmssdbg] run=%" PRIu64 " latch anum=%x a0=%x a1=%x "
                "prog=%d erase=%d\n", s->runs, s->anum, s->addr0, s->addr1,
                (int)s->prog_pending, (int)s->erase_pending);
    }

    if (anum <= 2) {
        s->pend_row = s->addr0;
        s->pend_col = 0;
    } else {
        s->pend_col = s->addr0 & 0xffff;
        s->pend_row = ((s->addr0 >> 16) & 0xffff) |
                      ((s->addr1 & 0xff) << 16);
    }
    s->status |= FMC_ST_ADDR;
    if (s->prog_pending) {
        s->read_row = s->pend_row;
        s->write_pos = s->pend_col;
    }
}

static void fmc_latch_id(Nano6FMSS *s);

static void fmc_do_cmd(Nano6FMSS *s, uint8_t cmd)
{
    if (fmss_dbg_on(s)) {
        fprintf(stderr, "[fmssdbg] t=%" PRId64 " run=%" PRIu64 " cmd=%02x row=%x col=%x "
                "rrow=%x wpos=%x rpos=%x\n",
                nano7_now_ns() / NANOSECONDS_PER_SECOND, s->runs, cmd,
                s->pend_row, s->pend_col, s->read_row, s->write_pos, s->read_pos);
    }
    s->last_cmd = cmd;
    switch (cmd) {
    case 0x00:
        break;
    case 0x30:
        s->read_row = s->pend_row;
        s->read_pos = s->pend_col;
        s->read_active = true;
        break;
    case 0x80:
        s->prog_pending = true;
        break;
    case 0x10:
        s->prog_pending = false;
        break;
    case 0x60:
        s->erase_pending = true;
        break;
    case 0xd0:
        if (s->erase_pending) {
            int ce = s->ce >= 0 ? s->ce : 0;
            nand_erase_block(s, ce, s->pend_row);
        }
        s->erase_pending = false;
        break;
    case 0x90:
        fmc_latch_id(s);
        break;
    case 0x70:
    case 0xff:
        break;
    default:
        break;
    }
    s->status |= FMC_ST_CMD;
}

static bool buf_all_ff(const uint8_t *p, unsigned n)
{
    unsigned i = 0;

    for (; i + 8 <= n; i += 8) {
        uint64_t v;
        memcpy(&v, p + i, 8);
        if (v != UINT64_MAX) {
            return false;
        }
    }
    for (; i < n; i++) {
        if (p[i] != 0xff) {
            return false;
        }
    }
    return true;
}

static void fmc_do_ecc(Nano6FMSS *s, uint32_t v)
{
    s->ecc_ctrl = v;
    if (v & 1) {
        int p = s->last_parity;
        int d = s->last_data;
        bool erased;

        memcpy(s->meta_latch, s->pbuf[p], 10);
        s->meta_valid = true;
        erased = buf_all_ff(s->dbuf[d], 512) &&
                 buf_all_ff(s->pbuf[p], sizeof(s->pbuf[p]));
        s->ecc_result = erased ? 0x8u : 0u;
        s->ecc_status = 0x10u;
        s->status |= (1u << 27);
    } else if (v & 2) {
        int k;
        for (k = 0; k < 2; k++) {
            memcpy(s->pbuf[k], s->meta_in, 10);
            memset(s->pbuf[k] + 10, 0, sizeof(s->pbuf[k]) - 10);
        }
        s->ecc_result = 0;
        s->ecc_status = 0x13u;
    }
}

static void fmc_ctrl1_write(Nano6FMSS *s, uint32_t v)
{
    if (v == 0x800u) {
        s->ctrl1 = 0x40000800u;
        return;
    }
    if (v == 0x80000000u) {
        s->ctrl1 = 0;
        return;
    }
    s->ctrl1 = v;
    switch (v) {
    case 0x01:
    case 0xe1:
        fmc_latch_address(s);
        break;
    case 0x12:
    case 0x32:
    case 0x100f2:
        fmc_nand_data_in(s, false);
        break;
    case 0x42:
    case 0xe2:
    case 0x22:
    case 0x02:
        fmc_nand_data_in(s, true);
        break;
    case 0xe4:
        fmc_nand_data_out(s, true);
        break;
    case 0x34:
        fmc_nand_data_out(s, false);
        break;
    case 0x2e0:
        fmc_dma_in(s, true);
        break;
    case 0x2e4:
        fmc_dma_in(s, true);
        fmc_nand_data_out(s, true);
        break;
    case 0x100:
    case 0x180:
    case 0x1a0:
        fmc_dma_out(s);
        break;
    case 0x1e0:
        if (s->data_sel & 0x100) {
            s->fifo_win_buf = 0;
        } else if (s->data_sel & 0x200) {
            s->fifo_win_buf = 1;
        } else if (s->data_sel & 0x1000) {
            s->fifo_win_buf = 2;
        } else if (s->data_sel & 0x2000) {
            s->fifo_win_buf = 3;
        } else {
            s->fifo_win_buf = -1;
        }
        s->fifo_win_pos = 0;
        s->fifo_win_armed = true;
        break;
    case 0xca:
        s->nstat = 0xe0u;
        s->status |= FMC_ST_READY;
        break;
    case 0xea:
    case 0x20:
        s->nstat = 0xe0u;
        s->status |= FMC_ST_READY;
        s->status &= ~(1u << 24);
        break;
    default:
        break;
    }
}

static void fmc_latch_id(Nano6FMSS *s)
{
    if (s->ce >= 0 && s->ce < FMSS_NUM_CE) {
        s->fifo_words[0] = (uint32_t)s->id[0] | ((uint32_t)s->id[1] << 8) |
                           ((uint32_t)s->id[2] << 16) | ((uint32_t)s->id[3] << 24);
        s->fifo_words[1] = 0;
        s->fifo_words[2] = 0xffff0000u;
    } else {
        s->fifo_words[0] = 0xffffffffu;
        s->fifo_words[1] = 0xffffffffu;
        s->fifo_words[2] = 0xffffffffu;
    }
}

static void fmc_fifo_cmd(Nano6FMSS *s, uint32_t v)
{
    s->fifo_cmd = v & 0xffff;
    switch (v & 0xff) {
    case 0x52:
    case 0x82:
        fmc_latch_id(s);
        break;
    case 0xc2:
    case 0xa2:
        s->fifo_words[0] = (uint32_t)s->meta_latch[0] |
                           ((uint32_t)s->meta_latch[1] << 8) |
                           ((uint32_t)s->meta_latch[2] << 16) |
                           ((uint32_t)s->meta_latch[3] << 24);
        s->fifo_words[1] = (uint32_t)s->meta_latch[4] |
                           ((uint32_t)s->meta_latch[5] << 8) |
                           ((uint32_t)s->meta_latch[6] << 16) |
                           ((uint32_t)s->meta_latch[7] << 24);
        s->fifo_words[2] = 0xffff0000u | (uint32_t)s->meta_latch[8] |
                           ((uint32_t)s->meta_latch[9] << 8);
        break;
    case 0xc1:
    case 0xa1:
        s->meta_in[0] = s->fifo_words[0] & 0xff;
        s->meta_in[1] = (s->fifo_words[0] >> 8) & 0xff;
        s->meta_in[2] = (s->fifo_words[0] >> 16) & 0xff;
        s->meta_in[3] = (s->fifo_words[0] >> 24) & 0xff;
        s->meta_in[4] = s->fifo_words[1] & 0xff;
        s->meta_in[5] = (s->fifo_words[1] >> 8) & 0xff;
        s->meta_in[6] = (s->fifo_words[1] >> 16) & 0xff;
        s->meta_in[7] = (s->fifo_words[1] >> 24) & 0xff;
        s->meta_in[8] = s->fifo_words[2] & 0xff;
        s->meta_in[9] = (s->fifo_words[2] >> 8) & 0xff;
        s->meta_in[10] = 0xff;
        s->meta_in[11] = 0xff;
        s->meta_valid = true;
        break;
    default:
        break;
    }
}

static void fmss_run(Nano6FMSS *s);

static uint64_t nano6_fmss_read(void *opaque, hwaddr off, unsigned size)
{
    Nano6FMSS *s = opaque;
    uint32_t idx = off >> 2;
    uint32_t v = 0;

    switch (off & ~3) {
    case FMC_CTRL0: v = s->ctrl0; break;
    case FMC_CTRL1: v = s->ctrl1; break;
    case FMC_CMD: v = s->last_cmd; break;
    case FMC_ADDR0: v = s->addr0; break;
    case FMC_ADDR1: v = s->addr1; break;
    case FMC_DATA_SEL: v = s->data_sel; break;
    case FMC_18: v = s->reg18; break;
    case FMC_1C: v = s->reg1c; break;
    case FMC_24: v = s->reg24; break;
    case FMC_28: v = s->reg28; break;
    case FMC_ANUM: v = s->anum; break;
    case FMC_DNUM: v = s->dnum; break;
    case FMC_DMA_ADDR: v = s->dma_addr; break;
    case FMC_DMA_CTRL: v = s->dma_ctrl; break;
    case FMC_FIFO_CMD: v = s->fifo_cmd & ~3u; break;
    case FMC_IRQ_EN: v = s->irq_en; break;
    case FMC_STATUS: v = s->status; break;
    case FMC_NSTAT: v = s->nstat; break;
    case FMC_58: v = s->data_sel & 0xff; break;
    case FMC_5C: v = s->data_sel & 0xff00; break;
    case FMC_FIFO0: v = s->fifo_words[0]; break;
    case FMC_FIFO1: v = s->fifo_words[1]; break;
    case FMC_FIFO2: v = s->fifo_words[2]; break;
    case FMC_FIFO_WIN: {
        uint8_t *src = NULL;
        unsigned pos = s->fifo_win_pos;
        unsigned lim = 0;

        if (s->fifo_win_armed && s->fifo_win_buf >= 0) {
            if (s->fifo_win_buf < 2) {
                src = s->dbuf[s->fifo_win_buf];
                lim = sizeof(s->dbuf[0]);
            } else {
                src = s->pbuf[s->fifo_win_buf - 2];
                lim = sizeof(s->pbuf[0]);
            }
        }
        if (src && pos + 4 <= lim) {
            v = ldl_le_p(src + pos);
        } else {
            for (int b = 0; b < 4; b++) {
                uint8_t byte = (src && pos + b < lim) ? src[pos + b] : 0xff;
                v |= (uint32_t)byte << (8 * b);
            }
        }
        s->fifo_win_pos = pos + 4;
        s->reg28 = (s->reg28 + 4) & 0x1ff;
        break;
    }
    case ECC_CTRL: v = s->ecc_ctrl; break;
    case ECC_808: v = s->ecc_808; break;
    case ECC_RESULT: v = s->ecc_result; break;
    case ECC_STATUS: v = s->ecc_status; break;
    case ECC_14: v = s->ecc_14; break;
    case ECC_18: v = s->ecc_18; break;
    case ECC_820: v = s->ecc_820; break;
    case FMSS_CS_IRQ: v = s->cs_status; break;
    case FMSS_STATE: v = 0; break;
    case FMSS_PC: v = s->fmss_pc; break;
    default:
        if (off >= ECC_PARITY && off < ECC_PARITY + 32) {
            v = s->ecc_parity[(off - ECC_PARITY) >> 2];
        } else if (off >= 0xd80 && off < 0xe00) {
            v = 0;
        } else if (off < FMSS_SIZE) {
            v = s->written[idx] ? s->regs[idx] : 0;
        } else {
            v = 0;
        }
        break;
    }
    if (s->trace && !s->in_vm && (off & ~3) != FMC_28 &&
        (off & ~3) != FMC_FIFO_WIN) {
        fprintf(stderr, "[nano6-fmss] R%u +0x%03x -> 0x%08x pc=0x%08x lr=0x%08x\n",
                size, (unsigned)off, v, fmss_pc_val(), fmss_lr_val());
    }
    if (s->trace_vm && s->in_vm && s->vm_log < 40000) {
        fprintf(stderr, "[vm] pc=%04x R +0x%03x -> 0x%08x\n", s->vm_pc,
                (unsigned)off, v);
        s->vm_log++;
    }
    return v;
}

static void nano6_fmss_write(void *opaque, hwaddr off, uint64_t val,
                             unsigned size)
{
    Nano6FMSS *s = opaque;
    uint32_t idx = off >> 2;
    uint32_t v = (uint32_t)val;

    if (s->trace && !s->in_vm) {
        fprintf(stderr, "[nano6-fmss] W%u +0x%03x <- 0x%08x pc=0x%08x lr=0x%08x\n",
                size, (unsigned)off, v, fmss_pc_val(), fmss_lr_val());
    }
    if (s->trace_vm && s->in_vm && s->vm_log < 40000) {
        fprintf(stderr, "[vm] pc=%04x W +0x%03x <- 0x%08x\n", s->vm_pc,
                (unsigned)off, v);
        s->vm_log++;
    }
    if (off >= FMSS_SIZE) {
        return;
    }

    switch (off & ~3) {
    case FMC_CTRL0: {
        uint32_t mask = (v >> 1) & 0xff;
        s->ctrl0 = v;
        s->ce = mask ? ctz32(mask) : -1;
        break;
    }
    case FMC_CTRL1:
        if (fmss_dbg_on(s)) {
            fprintf(stderr, "[fmssdbg] run=%" PRIu64 " ctrl1=%x dsel=%x "
                    "dnum=%x anum=%x ce=%d\n", s->runs, v, s->data_sel,
                    s->dnum, s->anum, s->ce);
        }
        fmc_ctrl1_write(s, v);
        return;
    case FMC_CMD:
        fmc_do_cmd(s, v & 0xff);
        return;
    case FMC_ADDR0:
        s->addr0 = v;
        break;
    case FMC_ADDR1:
        s->addr1 = v;
        break;
    case FMC_DATA_SEL:
        s->data_sel = v;
        break;
    case FMC_18:
        s->reg18 = v & 0xf;
        break;
    case FMC_1C:
        s->reg1c = v & 1;
        break;
    case FMC_24:
        s->reg24 = v;
        break;
    case FMC_28:
        s->reg28 = v & 0x1ff;
        break;
    case FMC_ANUM:
        s->anum = v;
        break;
    case FMC_DNUM:
        s->dnum = v & 0x1fff;
        break;
    case FMC_DMA_ADDR:
        s->dma_addr = v;
        break;
    case FMC_DMA_CTRL:
        s->dma_ctrl = v & 0x1fff;
        break;
    case FMC_FIFO_CMD:
        fmc_fifo_cmd(s, v);
        return;
    case FMC_IRQ_EN:
        s->irq_en = v & 0xffff;
        break;
    case FMC_STATUS:
        s->status &= ~v;
        break;
    case FMC_58:
        s->data_sel = (s->data_sel & ~0xffu) | (v & 0xff);
        break;
    case FMC_5C:
        s->data_sel = (s->data_sel & ~0xff00u) | (v & 0xff00);
        break;
    case FMC_FIFO0:
        s->fifo_words[0] = v;
        break;
    case FMC_FIFO1:
        s->fifo_words[1] = v;
        break;
    case FMC_FIFO2:
        s->fifo_words[2] = v;
        break;
    case ECC_CTRL:
        fmc_do_ecc(s, v);
        return;
    case ECC_808:
        s->ecc_808 = v;
        break;
    case ECC_STATUS:
        s->ecc_status &= ~v;
        s->ecc_status |= 0x10;
        break;
    case ECC_14:
        s->ecc_14 = v;
        break;
    case ECC_18:
        s->ecc_18 = v;
        break;
    case ECC_RESET:
        if (v & 1) {
            s->ecc_status = 0x10;
            s->ecc_result = 0;
            s->meta_valid = false;
            memset(s->meta_latch, 0xff, sizeof(s->meta_latch));
        }
        break;
    case ECC_820:
        s->ecc_820 = v;
        break;
    case FMSS_CTRL:
        s->regs[idx] = v;
        s->written[idx] = true;
        if (v == 8 && !s->written[FMSS_PROG / 4]) {
            s->regs[FMSS_STATE / 4] = 0;
            s->written[FMSS_STATE / 4] = true;
            s->cs_status = 0;
            fmss_update_irq(s);
        } else if (v == 0xfff5 || v == 0xffb5) {
            if (s->written[FMSS_PROG / 4]) {
                s->regs[idx] = v & ~1u;
                fmss_run(s);
            } else if (v == 0xffb5) {
                s->cs_status |= FMSS_CS_DONE;
                fmss_update_irq(s);
                s->regs[idx] = v & ~1u;
            }
        }
        return;
    case FMSS_CS_IRQ:
        s->cs_status &= ~v;
        fmss_update_irq(s);
        return;
    case FMSS_HD:
        s->regs[idx] = v;
        s->written[idx] = true;
        s->regs[FMSS_HD_ACK / 4] = (v == 1) ? 1 : 0;
        s->written[FMSS_HD_ACK / 4] = true;
        return;
    case FMSS_HD_ACK:
    case FMSS_HD_MODE:
        break;
    default:
        if (off >= ECC_PARITY && off < ECC_PARITY + 32) {
            s->ecc_parity[(off - ECC_PARITY) >> 2] = v;
            return;
        }
        if (off >= 0xd80 && off < 0xe00) {
            return;
        }
        break;
    }
    s->regs[idx] = v;
    s->written[idx] = true;
}

static uint32_t fmss_ld(Nano6FMSS *s, uint32_t addr)
{
    return address_space_ldl_le(&address_space_memory, addr,
                                MEMTXATTRS_UNSPECIFIED, NULL);
}

static void fmss_st(Nano6FMSS *s, uint32_t addr, uint32_t v)
{
    address_space_stl_le(&address_space_memory, addr & ~3u, v,
                         MEMTXATTRS_UNSPECIFIED, NULL);
}

static void fmss_run(Nano6FMSS *s)
{
    uint32_t base = s->regs[FMSS_PROG / 4];
    uint32_t r[16] = { 0 };
    uint32_t pc = 0, steps = 0;
    bool halted = false, fault = false;
    uint32_t init_len = s->written[FMSS_FAULT_VEC / 4] ?
                        s->regs[FMSS_FAULT_VEC / 4] : 0x1350;
    hwaddr map_len = MIN(init_len, 0x10000u);
    const uint8_t *seq_ptr = NULL;
    int i;

    s->runs++;
    if (s->dump_run && s->runs == s->dump_run) {
        nano6_fmss_dump_nand(s);
    }
    if (!s->written[FMSS_PROG / 4]) {
        s->cs_status |= FMSS_CS_ERR;
        fmss_update_irq(s);
        return;
    }
    if (map_len >= 8) {
        hwaddr got = map_len;
        seq_ptr = address_space_map(&address_space_memory, base, &got, false,
                                    MEMTXATTRS_UNSPECIFIED);
        if (seq_ptr && got < map_len) {
            address_space_unmap(&address_space_memory, (void *)seq_ptr, got,
                                false, 0);
            seq_ptr = NULL;
        }
    }
    for (i = 0; i < 8; i++) {
        r[i] = s->written[(FMSS_R(i)) / 4] ? s->regs[FMSS_R(i) / 4] : 0;
    }
    s->in_vm = true;
    s->fmss_pc = 0;
    while (!halted && steps++ < FMSS_MAX_STEPS) {
        uint32_t len = s->written[FMSS_FAULT_VEC / 4] ?
                       s->regs[FMSS_FAULT_VEC / 4] : 0x1350;
        uint32_t w0, w1, op, d, imm16, sr, a, b, v = 0, npc;

        if (pc >= len || pc >= 0x10000) {
            break;
        }
        s->vm_pc = pc;
        if (seq_ptr && pc + 8 <= map_len) {
            w0 = ldl_le_p(seq_ptr + pc);
            w1 = ldl_le_p(seq_ptr + pc + 4);
        } else {
            w0 = fmss_ld(s, base + pc);
            w1 = fmss_ld(s, base + pc + 4);
        }
        op = w0 >> 24;
        d = (w0 >> 16) & 0xf;
        imm16 = w0 & 0xffff;
        sr = w0 & 0xf;
        npc = pc + 8;
        r[8] = pc;
        a = w1 ? r[sr] : r[d];
        b = w1 ? w1 : r[sr];
        switch (op) {
        case 0x00:
            halted = true;
            break;
        case 0x01:
            nano6_fmss_write(s, imm16, w1, 4);
            break;
        case 0x02:
            nano6_fmss_write(s, imm16, r[d], 4);
            break;
        case 0x03:
            v = fmss_ld(s, r[sr] & ~3u);
            r[d] = v;
            break;
        case 0x04:
            v = (uint32_t)nano6_fmss_read(s, imm16, 4) & w1;
            r[d] = v;
            break;
        case 0x05:
            r[d] = w1;
            break;
        case 0x06:
            r[d] = r[sr];
            break;
        case 0x07:
        case 0x08:
        case 0x09:
        case 0xff:
            break;
        case 0x0a: r[d] = a & b; break;
        case 0x0b: r[d] = a | b; break;
        case 0x0c: r[d] = a + b; break;
        case 0x0d: r[d] = a - b; break;
        case 0x13: r[d] = b >= 32 ? 0 : a << b; break;
        case 0x14: r[d] = b >= 32 ? 0 : a >> b; break;
        case 0x0e:
            if (r[d]) {
                npc = w1;
            }
            break;
        case 0x17:
            if (!r[d]) {
                npc = w1;
            }
            break;
        case 0x11:
            fmss_st(s, r[sr], r[d]);
            break;
        case 0x18: {
            uint32_t addr = r[sr] & 0xfff;
            if ((addr & 3) == 0) {
                v = (uint32_t)nano6_fmss_read(s, addr, 4);
                r[d] = v;
            }
            break;
        }
        case 0x19: {
            uint32_t addr = r[sr] & 0xfff;
            if ((addr & 3) == 0) {
                nano6_fmss_write(s, addr, r[d], 4);
            }
            break;
        }
        case 0x12:
            v = (uint32_t)nano6_fmss_read(s, 0xd20, 4);
            r[d] = v;
            break;
        default:
            fault = true;
            halted = true;
            break;
        }
        if (npc & 7) {
            npc &= ~7u;
        }
        pc = npc;
    }
    if (seq_ptr) {
        address_space_unmap(&address_space_memory, (void *)seq_ptr, map_len,
                            false, 0);
    }
    s->in_vm = false;
    s->fmss_pc = pc;
    for (i = 0; i < 8; i++) {
        s->regs[FMSS_R(i) / 4] = r[i];
        s->written[FMSS_R(i) / 4] = true;
    }
    if (fault || steps >= FMSS_MAX_STEPS) {
        s->cs_status |= FMSS_CS_ERR;
    } else {
        s->cs_status |= FMSS_CS_DONE;
    }
    if (s->trace || s->runlog) {
        fprintf(stderr, "[nano6-fmss] run #%" PRIu64 " seq=0x%08x steps=%u "
                "%s pc=0x%x cs=0x%x r6=0x%08x\n", s->runs, base, steps,
                fault ? "FAULT" : (steps >= FMSS_MAX_STEPS ? "RUNAWAY" : "ok"),
                pc, s->cs_status, r[6]);
    }
    fmss_update_irq(s);
}

static const MemoryRegionOps nano6_fmss_ops = {
    .read = nano6_fmss_read,
    .write = nano6_fmss_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
    .valid.min_access_size = 4,
    .valid.max_access_size = 4,
    .impl.min_access_size = 4,
    .impl.max_access_size = 4,
};

static int fmss_post_load(void *opaque, int version_id)
{
    Nano6FMSS *s = opaque;
    s->in_vm = false;
    fmss_update_irq(s);
    return 0;
}

static const VMStateDescription vmstate_nano6_fmss = {
    .name = "nano6-fmss",
    .version_id = 1,
    .minimum_version_id = 1,
    .post_load = fmss_post_load,
    .fields = (const VMStateField[]) {
        VMSTATE_UINT32_ARRAY(regs, Nano6FMSS, FMSS_SIZE / 4),
        VMSTATE_BOOL_ARRAY(written, Nano6FMSS, FMSS_SIZE / 4),
        VMSTATE_INT32(ce, Nano6FMSS),
        VMSTATE_UINT32(ctrl0, Nano6FMSS),
        VMSTATE_UINT32(ctrl1, Nano6FMSS),
        VMSTATE_UINT32(addr0, Nano6FMSS),
        VMSTATE_UINT32(addr1, Nano6FMSS),
        VMSTATE_UINT32(data_sel, Nano6FMSS),
        VMSTATE_UINT32(reg18, Nano6FMSS),
        VMSTATE_UINT32(reg1c, Nano6FMSS),
        VMSTATE_UINT32(reg24, Nano6FMSS),
        VMSTATE_UINT32(reg28, Nano6FMSS),
        VMSTATE_UINT32(anum, Nano6FMSS),
        VMSTATE_UINT32(dnum, Nano6FMSS),
        VMSTATE_UINT32(dma_addr, Nano6FMSS),
        VMSTATE_UINT32(dma_ctrl, Nano6FMSS),
        VMSTATE_UINT32(irq_en, Nano6FMSS),
        VMSTATE_UINT32(status, Nano6FMSS),
        VMSTATE_UINT32(nstat, Nano6FMSS),
        VMSTATE_UINT32(fifo_cmd, Nano6FMSS),
        VMSTATE_UINT32_ARRAY(fifo_words, Nano6FMSS, 3),
        VMSTATE_UINT8_ARRAY(meta_in, Nano6FMSS, 12),
        VMSTATE_UINT8_ARRAY(meta_latch, Nano6FMSS, 12),
        VMSTATE_BOOL(meta_valid, Nano6FMSS),
        VMSTATE_UINT32(ecc_ctrl, Nano6FMSS),
        VMSTATE_UINT32(ecc_808, Nano6FMSS),
        VMSTATE_UINT32(ecc_result, Nano6FMSS),
        VMSTATE_UINT32(ecc_status, Nano6FMSS),
        VMSTATE_UINT32(ecc_14, Nano6FMSS),
        VMSTATE_UINT32(ecc_18, Nano6FMSS),
        VMSTATE_UINT32(ecc_820, Nano6FMSS),
        VMSTATE_UINT32_ARRAY(ecc_parity, Nano6FMSS, 8),
        VMSTATE_UINT8_2DARRAY(dbuf, Nano6FMSS, 2, FMC_BUF_MAX),
        VMSTATE_UINT8_2DARRAY(pbuf, Nano6FMSS, 2, 128),
        VMSTATE_INT32(last_data, Nano6FMSS),
        VMSTATE_INT32(last_parity, Nano6FMSS),
        VMSTATE_BOOL(fifo_win_armed, Nano6FMSS),
        VMSTATE_INT32(fifo_win_buf, Nano6FMSS),
        VMSTATE_UINT32(fifo_win_pos, Nano6FMSS),
        VMSTATE_UINT8(last_cmd, Nano6FMSS),
        VMSTATE_BOOL(read_active, Nano6FMSS),
        VMSTATE_BOOL(prog_pending, Nano6FMSS),
        VMSTATE_BOOL(erase_pending, Nano6FMSS),
        VMSTATE_UINT32(pend_row, Nano6FMSS),
        VMSTATE_UINT32(pend_col, Nano6FMSS),
        VMSTATE_UINT32(read_row, Nano6FMSS),
        VMSTATE_UINT32(read_pos, Nano6FMSS),
        VMSTATE_UINT32(write_pos, Nano6FMSS),
        VMSTATE_UINT32(cs_status, Nano6FMSS),
        VMSTATE_UINT32(fmss_pc, Nano6FMSS),
        VMSTATE_UINT64(runs, Nano6FMSS),
        VMSTATE_END_OF_LIST()
    }
};

static void nano6_fmss_reset_state(Nano6FMSS *s)
{
    memset(s->regs, 0, sizeof(s->regs));
    memset(s->written, 0, sizeof(s->written));
    s->ce = -1;
    s->ctrl0 = s->ctrl1 = 0;
    s->addr0 = s->addr1 = 0;
    s->data_sel = 0;
    s->reg18 = s->reg1c = s->reg24 = s->reg28 = 0;
    s->anum = s->dnum = 0;
    s->dma_addr = 0;
    s->dma_ctrl = 0;
    s->irq_en = 0;
    s->status = FMC_IDLE_STATUS;
    s->nstat = 0xe0;
    s->fifo_cmd = 0;
    memset(s->fifo_words, 0, sizeof(s->fifo_words));
    memset(s->meta_in, 0xff, sizeof(s->meta_in));
    memset(s->meta_latch, 0xff, sizeof(s->meta_latch));
    s->meta_valid = false;
    memset(s->dbuf, 0xff, sizeof(s->dbuf));
    memset(s->pbuf, 0xff, sizeof(s->pbuf));
    s->last_data = 0;
    s->last_parity = 0;
    s->fifo_win_armed = false;
    s->fifo_win_buf = -1;
    s->fifo_win_pos = 0;
    s->ecc_ctrl = s->ecc_808 = s->ecc_result = 0;
    s->ecc_status = 0x10;
    s->ecc_14 = s->ecc_18 = s->ecc_820 = 0;
    memset(s->ecc_parity, 0, sizeof(s->ecc_parity));
    s->last_cmd = 0;
    s->read_active = s->prog_pending = s->erase_pending = false;
    s->pend_row = s->pend_col = s->read_row = s->read_pos = s->write_pos = 0;
    s->cs_status = 0;
    s->fmss_pc = 0;
    s->in_vm = false;
    s->runs = 0;
}

static void nano6_fmss_reset(void *opaque)
{
    Nano6FMSS *s = opaque;

    nano6_fmss_dump_nand(s);
    nano6_fmss_reset_state(s);
    if (s->trace) {
        fprintf(stderr, "[nano6-fmss] reset\n");
    }
}

void nano6_fmss_attach_path(MemoryRegion *parent, hwaddr base, qemu_irq irq,
                            const char *nand_path)
{
    Nano6FMSS *s = &nano6_fmss_state;
    long id = fmss_env_long("NANO6_FMSS_ID", 0x32940945);
    const char *lp = (nand_path && *nand_path) ? nand_path :
                     g_getenv("NANO6_FMSS_LOAD");

    memset(s, 0, sizeof(*s));
    s->irq = irq;
    s->trace = fmss_env_long("NANO6_FMSS_TRACE", 0) != 0;
    s->trace_vm = fmss_env_long("NANO6_FMSS_VMTRACE", 0) != 0;
    s->runlog = fmss_env_long("NANO6_FMSS_RUNLOG", 0) != 0;
    s->dbg_from = (uint64_t)fmss_env_long("NANO6_FMSS_DBG", 0);
    s->dbg = s->dbg_from != 0;
    s->dump_path = g_strdup(g_getenv("NANO6_FMSS_DUMP"));
    s->load_path = g_strdup(lp);
    s->dump_run = (uint64_t)fmss_env_long("NANO6_FMSS_DUMP_RUN", 0);
    s->pages = g_hash_table_new_full(g_int64_hash, g_int64_equal,
                                     g_free, g_free);
    s->erased = g_hash_table_new_full(g_int64_hash, g_int64_equal,
                                      g_free, NULL);
    s->id[0] = id & 0xff;
    s->id[1] = (id >> 8) & 0xff;
    s->id[2] = (id >> 16) & 0xff;
    s->id[3] = (id >> 24) & 0xff;

    nano6_fmss_reset_state(s);
    nano6_fmss_load_nand(s);
    n6_open_volume(s);

    vmstate_register_any(NULL, &vmstate_nano6_fmss, s);
    memory_region_init_io(&s->mmio, NULL, &nano6_fmss_ops, s, "nano6.fmss",
                          FMSS_SIZE);
    memory_region_add_subregion(parent, base, &s->mmio);
    qemu_register_reset(nano6_fmss_reset, s);

    fprintf(stderr, "[nano6-fmss] 0x%" PRIx64 " model: mmap+COW + sequencer, "
            "CE0 id=%02x%02x%02x%02x, irq wired, trace=%d\n",
            (uint64_t)base, s->id[0], s->id[1], s->id[2], s->id[3],
            s->trace);
}

void nano6_fmss_attach(MemoryRegion *parent, hwaddr base, qemu_irq irq)
{
    nano6_fmss_attach_path(parent, base, irq, NULL);
}
