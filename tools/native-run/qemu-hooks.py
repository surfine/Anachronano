#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""qemu-hooks.py QEMU_TREE -- add the native-run hooks to a QEMU 8.2.7 tree
that already has the nano7 machine. Idempotent. The same edits are recorded
as qemu-hooks.patch for reading."""
import sys
from pathlib import Path

tree = Path(sys.argv[1])
DECL = 'nano7_nrun'

def edit(rel, pairs):
    p = tree / rel
    s = p.read_text()
    if DECL in s:
        print('already hooked:', rel)
        return
    for old, new in pairs:
        if s.count(old) != 1:
            sys.exit(f'{rel}: expected exactly one match for:\n{old}')
        s = s.replace(old, new)
    p.write_text(s)
    print('hooked:', rel)

edit('accel/tcg/cpu-exec.c', [
    ('''const void *HELPER(lookup_tb_ptr)(CPUArchState *env)
{''', '''/* nano7 native execution (hw/arm/nano7_nrun.c); NULL when it is off */
bool (*nano7_nrun_try_hook)(CPUState *cpu);
bool (*nano7_nrun_pc_hook)(CPUState *cpu, uint64_t pc);
void (*nano7_nrun_tbgen_hook)(void *host_pc, uint64_t ram_addr);
void (*nano7_nrun_kick_hook)(CPUState *cpu);

const void *HELPER(lookup_tb_ptr)(CPUArchState *env)
{'''),
    ('''    cflags = curr_cflags(cpu);
    if (check_for_breakpoints(cpu, pc, &cflags)) {
        cpu_loop_exit(cpu);
    }

    tb = tb_lookup(cpu, pc, cs_base, flags, cflags);
    if (tb == NULL) {
        return tcg_code_gen_epilogue;''', '''    cflags = curr_cflags(cpu);
    if (check_for_breakpoints(cpu, pc, &cflags)) {
        cpu_loop_exit(cpu);
    }

    /* natively executable: leave the TB chain, the main loop takes it */
    if (nano7_nrun_pc_hook && nano7_nrun_pc_hook(cpu, pc)) {
        return tcg_code_gen_epilogue;
    }

    tb = tb_lookup(cpu, pc, cs_base, flags, cflags);
    if (tb == NULL) {
        return tcg_code_gen_epilogue;'''),
    ('''            uint32_t flags, cflags;

            cpu_get_tb_cpu_state(cpu_env(cpu), &pc, &cs_base, &flags);

            /*
             * When requested, use an exact setting for cflags for the next''', '''            uint32_t flags, cflags;

            /* run natively as far as possible; true = state advanced */
            if (nano7_nrun_try_hook && cpu->cflags_next_tb == -1 &&
                nano7_nrun_try_hook(cpu)) {
                last_tb = NULL;
                continue;
            }

            cpu_get_tb_cpu_state(cpu_env(cpu), &pc, &cs_base, &flags);

            /*
             * When requested, use an exact setting for cflags for the next'''),
])
edit('accel/tcg/translate-all.c', [
    ('''    phys_pc = get_page_addr_code_hostp(env, pc, &host_pc);
''', '''    phys_pc = get_page_addr_code_hostp(env, pc, &host_pc);
    {
        extern void (*nano7_nrun_tbgen_hook)(void *host_pc, uint64_t ram_addr);
        if (nano7_nrun_tbgen_hook && phys_pc != -1 && host_pc) {
            nano7_nrun_tbgen_hook(host_pc, phys_pc);
        }
    }
'''),
])
edit('hw/core/cpu-common.c', [
    ('''    qatomic_set(&cpu->neg.icount_decr.u16.high, -1);
}
''', '''    qatomic_set(&cpu->neg.icount_decr.u16.high, -1);
    {
        extern void (*nano7_nrun_kick_hook)(CPUState *cpu);
        if (nano7_nrun_kick_hook) {
            nano7_nrun_kick_hook(cpu);
        }
    }
}
'''),
])
edit('system/main.c', [
    ('''int main(int argc, char **argv)
{
''', '''void nano7_nrun_early_init(void);

int main(int argc, char **argv)
{
    nano7_nrun_early_init();    /* before anything takes the addresses */
'''),
])
edit('hw/arm/nano7.c', [
    ('#include "nano7_pke.h"\n', '#include "nano7_pke.h"\n#include "nano7_nrun.h"\n'),
    ('''static void nano7_load_vrom(Nano7MachineState *s)
{
    uint8_t *buf = g_malloc(NANO7_VROM_SIZE);
''', '''/* RAM at its guest address when native execution is on */
static void nano7_init_ram(MemoryRegion *mr, const char *name, uint32_t base,
                           uint32_t size)
{
    void *p = nano7_nrun_ram(base, size);

    if (p) {
        memory_region_init_ram_ptr(mr, NULL, name, size, p);
    } else {
        memory_region_init_ram(mr, NULL, name, size, &error_fatal);
    }
}

static void nano7_load_vrom(Nano7MachineState *s)
{
    uint8_t *buf = nano7_nrun_ram(NANO7_VROM_BASE, NANO7_VROM_SIZE) ?:
                   g_malloc(NANO7_VROM_SIZE);
'''),
    ('''    memory_region_init_ram(&s->dram, NULL, "nano7.dram",
                           NANO7_DRAM_SIZE, &error_fatal);
''', '''    nano7_init_ram(&s->dram, "nano7.dram", NANO7_DRAM_BASE, NANO7_DRAM_SIZE);
'''),
    ('''    } else {
        memory_region_init_ram(&s->iram, NULL, "nano7.iram",
                               NANO7_IRAM_SIZE, &error_fatal);
''', '''    } else {
        nano7_init_ram(&s->iram, "nano7.iram", NANO7_IRAM_BASE,
                       NANO7_IRAM_SIZE);
'''),
])
edit('hw/arm/meson.build', [
    ("'nano7_skin.c'))", "'nano7_skin.c', 'nano7_nrun.c'))"),
])

# NAND page store: optional read-only base file with writes kept in memory
# (NANO7_NAND_OVERLAY=1), so a test run needs no writable copy of the image.
def edit_fmc():
    p = tree / 'hw/arm/nano7_fmc.c'
    s = p.read_text()
    if 'nand_pread' in s:
        print('already hooked: hw/arm/nano7_fmc.c')
        return
    helpers = r'''/* Overlay mode: the store file is opened read-only and every write lands
 * in 4 KiB blocks held in memory. */
#define NAND_OV_BLK 4096
static GHashTable *nand_ov;
static uint64_t nand_ov_bytes, nand_ov_end;

static ssize_t nand_pread(NandStore *n, void *buf, size_t len, off_t off)
{
    uint8_t *out = buf;
    size_t done = 0;

    if (!nand_ov) {
        return pread(n->fd, buf, len, off);
    }
    while (done < len) {
        uint64_t blk = (off + done) / NAND_OV_BLK;
        size_t in = (off + done) % NAND_OV_BLK;
        size_t part = MIN(len - done, NAND_OV_BLK - in);
        uint8_t *b = g_hash_table_lookup(nand_ov, &blk);

        if (b) {
            memcpy(out + done, b + in, part);
        } else {
            /* like a file: holes below the (grown) end read as zeros */
            ssize_t got = pread(n->fd, out + done, part, off + done);
            if (got < 0) {
                got = 0;
            }
            if ((size_t)got < part) {
                uint64_t end = MIN((uint64_t)off + done + part, nand_ov_end);
                uint64_t have = (uint64_t)off + done + got;
                if (end > have) {
                    memset(out + done + got, 0, end - have);
                    got += end - have;
                }
                if ((size_t)got < part) {
                    return done + got;
                }
            }
        }
        done += part;
    }
    return done;
}

static ssize_t nand_pwrite(NandStore *n, const void *buf, size_t len, off_t off)
{
    const uint8_t *in_buf = buf;
    size_t done = 0;

    if (!nand_ov) {
        return pwrite(n->fd, buf, len, off);
    }
    nand_ov_end = MAX(nand_ov_end, (uint64_t)off + len);
    while (done < len) {
        uint64_t blk = (off + done) / NAND_OV_BLK;
        size_t in = (off + done) % NAND_OV_BLK;
        size_t part = MIN(len - done, NAND_OV_BLK - in);
        uint8_t *b = g_hash_table_lookup(nand_ov, &blk);

        if (!b) {
            uint64_t *k = g_new(uint64_t, 1);
            ssize_t got;

            *k = blk;
            b = g_malloc0(NAND_OV_BLK);
            got = pread(n->fd, b, NAND_OV_BLK, (off_t)blk * NAND_OV_BLK);
            (void)got;
            g_hash_table_insert(nand_ov, k, b);
            nand_ov_bytes += NAND_OV_BLK;
            if ((nand_ov_bytes & (nand_ov_bytes - 1)) == 0 &&
                nand_ov_bytes >= (4u << 20)) {
                fprintf(stderr, "[nano7-fmc] NAND overlay holds %" PRIu64
                        " MiB in memory\n", nand_ov_bytes >> 20);
            }
        }
        memcpy(b + in, in_buf + done, part);
        done += part;
    }
    return done;
}

/* rebuild the page index from the record headers in the file */'''
    pairs = [
        ('/* rebuild the page index from the record headers in the file */', helpers),
        ('''        n->fd = open(path, O_RDWR | O_CREAT, 0644);''',
         '''        if (getenv("NANO7_NAND_OVERLAY")) {
            n->fd = open(path, O_RDONLY);
            nand_ov = g_hash_table_new_full(g_int64_hash, g_int64_equal,
                                            g_free, g_free);
            fprintf(stderr, "[nano7-fmc] nand-store %s opened read-only; "
                    "writes stay in memory\\n", path);
        } else {
            n->fd = open(path, O_RDWR | O_CREAT, 0644);
        }'''),
    ]
    # NANO7_NAND_CACHE=1: read the store through the page cache
    pairs.append(("    fcntl(n->fd, F_NOCACHE, 1);",
                  '    if (!getenv("NANO7_NAND_CACHE")) {\n'
                  '        fcntl(n->fd, F_NOCACHE, 1);\n    }'))
    for old, new in pairs:
        if s.count(old) != 1:
            sys.exit(f'nano7_fmc.c: expected exactly one match for:\n{old}')
        s = s.replace(old, new)
    head, tail = s.split('/* rebuild the page index from the record headers', 1)
    assert tail.count('pread(n->fd, ') == 3 and tail.count('pwrite(n->fd, ') == 2, \
        (tail.count('pread(n->fd, '), tail.count('pwrite(n->fd, '))
    tail = tail.replace('pread(n->fd, ', 'nand_pread(n, ').replace('pwrite(n->fd, ', 'nand_pwrite(n, ')
    p.write_text(head + '/* rebuild the page index from the record headers' + tail)
    print('hooked: hw/arm/nano7_fmc.c')

edit_fmc()

# Save states for the native-run tests: start from a state saved at the
# Language screen instead of booting for minutes each time.
#   <state-dir>/save.req   touch it -> the running VM saves slot0
#   NANO7_LOAD_STATE=1     load slot0 as soon as the VM starts
#   NANO7_STATE_GZ=1       gzip the RAM dumps (the device has little storage)
# With the NAND overlay, the slot's nand.bin holds only the overlay blocks.
def edit_ui():
    p = tree / 'hw/arm/nano7_ui.c'
    s = p.read_text()
    if 'NANO7_LOAD_STATE' in s:
        print('already hooked: hw/arm/nano7_ui.c')
        return
    pairs = [
        ('#include <math.h>\n', '''#include <math.h>
#include <zlib.h>

static bool ui_put_ram(const char *f, const void *p, size_t len)
{
    gzFile z;
    bool ok;

    if (!getenv("NANO7_STATE_GZ")) {
        return g_file_set_contents(f, p, len, NULL);
    }
    z = gzopen(f, "wb1");
    if (!z) {
        return false;
    }
    ok = gzwrite(z, p, len) == (int)len;
    return gzclose(z) == Z_OK && ok;
}

/* reads plain and gzip files alike */
static bool ui_get_ram(const char *f, void *p, size_t len)
{
    gzFile z = gzopen(f, "rb");
    char extra;
    bool ok;

    if (!z) {
        return false;
    }
    ok = gzread(z, p, len) == (int)len && gzread(z, &extra, 1) == 0;
    gzclose(z);
    return ok;
}
'''),
        ('''        ok = g_file_set_contents(f, memory_region_get_ram_ptr(ui->ram[i].mr),
                                 memory_region_size(ui->ram[i].mr), NULL);''',
         '''        ok = ui_put_ram(f, memory_region_get_ram_ptr(ui->ram[i].mr),
                        memory_region_size(ui->ram[i].mr));'''),
        ('''        g_autofree char *data = NULL;
        gsize len = 0;

        ok = g_file_get_contents(f, &data, &len, NULL) &&
             len == memory_region_size(ui->ram[i].mr);
        if (ok) {
            memcpy(memory_region_get_ram_ptr(ui->ram[i].mr), data, len);
        }''',
         '''        ok = ui_get_ram(f, memory_region_get_ram_ptr(ui->ram[i].mr),
                        memory_region_size(ui->ram[i].mr));'''),
        ('''/* first time the VM runs: snapshot the start state for F1 reset */
static void ui_vm_state(void *opaque, bool running, RunState state)
{''', '''static QEMUTimer *ui_req_timer;

/* <state-dir>/save.req appears: save slot0 */
static void ui_req_poll(void *opaque)
{
    g_autofree char *req = g_build_filename(ui->state_dir, "save.req", NULL);

    if (g_file_test(req, G_FILE_TEST_EXISTS) && ui->pending == UI_NONE &&
        runstate_is_running()) {
        unlink(req);
        ui_request(UI_SAVE);
    }
    timer_mod(ui_req_timer, qemu_clock_get_ms(QEMU_CLOCK_REALTIME) + 1000);
}

/* first time the VM runs: snapshot the start state for F1 reset */
static void ui_vm_state(void *opaque, bool running, RunState state)
{
    static bool env_loaded;

    if (running && !env_loaded && getenv("NANO7_LOAD_STATE") &&
        ui->pending == UI_NONE) {
        env_loaded = true;
        ui_request(UI_LOAD);
        return;
    }'''),
        ('''    ui->vmse = qemu_add_vm_change_state_handler(ui_vm_state, NULL);''',
         '''    ui->vmse = qemu_add_vm_change_state_handler(ui_vm_state, NULL);
    ui_req_timer = timer_new_ms(QEMU_CLOCK_REALTIME, ui_req_poll, NULL);
    timer_mod(ui_req_timer, qemu_clock_get_ms(QEMU_CLOCK_REALTIME) + 1000);'''),
    ]
    for old, new in pairs:
        if s.count(old) != 1:
            sys.exit(f'nano7_ui.c: expected exactly one match for:\n{old}')
        s = s.replace(old, new)
    p.write_text(s)
    print('hooked: hw/arm/nano7_ui.c')

def edit_fmc_state():
    p = tree / 'hw/arm/nano7_fmc.c'
    s = p.read_text()
    if 'nand_ov_save' in s:
        print('already hooked: hw/arm/nano7_fmc.c (state)')
        return
    helpers = r'''/* overlay mode: a slot's nand.bin holds only the overlay blocks */
static bool nand_ov_save(const char *path)
{
    FILE *f = fopen(path, "wb");
    GHashTableIter it;
    gpointer k, v;
    bool ok;

    if (!f) {
        return false;
    }
    ok = fwrite("N7OVL001", 8, 1, f) == 1 &&
         fwrite(&nand_ov_end, 8, 1, f) == 1;
    g_hash_table_iter_init(&it, nand_ov);
    while (ok && g_hash_table_iter_next(&it, &k, &v)) {
        ok = fwrite(k, 8, 1, f) == 1 && fwrite(v, NAND_OV_BLK, 1, f) == 1;
    }
    return fclose(f) == 0 && ok;
}

static bool nand_ov_load(Nano7FmcState *s, const char *path)
{
    FILE *f = fopen(path, "rb");
    char magic[8];
    uint64_t blk;
    bool ok;

    if (!f) {
        return false;
    }
    g_hash_table_remove_all(nand_ov);
    nand_ov_bytes = 0;
    ok = fread(magic, 8, 1, f) == 1 && !memcmp(magic, "N7OVL001", 8) &&
         fread(&nand_ov_end, 8, 1, f) == 1;
    while (ok && fread(&blk, 8, 1, f) == 1) {
        uint64_t *k = g_new(uint64_t, 1);
        uint8_t *b = g_malloc(NAND_OV_BLK);

        *k = blk;
        ok = fread(b, NAND_OV_BLK, 1, f) == 1;
        g_hash_table_insert(nand_ov, k, b);
        nand_ov_bytes += NAND_OV_BLK;
    }
    fclose(f);
    nand_reindex(&s->nand);
    return ok;
}

bool nano7_fmc_store_save(const char *path)
{'''
    pairs = [
        ('bool nano7_fmc_store_save(const char *path)\n{', helpers),
        ('''    fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) {
        return false;
    }
    ok = fmc_copy_fd(s->nand.fd, fd);''',
         '''    if (nand_ov) {
        return nand_ov_save(path);
    }
    fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) {
        return false;
    }
    ok = fmc_copy_fd(s->nand.fd, fd);'''),
        ('''    fd = open(path, O_RDONLY);
    if (fd < 0) {
        return false;
    }
    ok = ftruncate(s->nand.fd, 0) == 0 && fmc_copy_fd(fd, s->nand.fd);''',
         '''    if (nand_ov) {
        return nand_ov_load(s, path);
    }
    fd = open(path, O_RDONLY);
    if (fd < 0) {
        return false;
    }
    ok = ftruncate(s->nand.fd, 0) == 0 && fmc_copy_fd(fd, s->nand.fd);'''),
    ]
    pairs.append(("    off_t size = lseek(n->fd, 0, SEEK_END);\n",
                  "    off_t size = lseek(n->fd, 0, SEEK_END);\n\n"
                  "    if (nand_ov && (off_t)nand_ov_end > size) {\n"
                  "        size = nand_ov_end;     /* records added in memory */\n"
                  "    }\n"))
    for old, new in pairs:
        if s.count(old) != 1:
            sys.exit(f'nano7_fmc.c (state): expected exactly one match for:\n{old}')
        s = s.replace(old, new)
    p.write_text(s)
    print('hooked: hw/arm/nano7_fmc.c (state)')

edit_ui()
edit_fmc_state()

# Overlay mode: the store file never changes, so its record headers are read
# once. Reading the 14,700 headers takes the touch 4 many seconds, and a slot
# with a nand.bin used to read them all a second time.
#   NANO7_NAND_INDEX=FILE        keep the headers of the store file here, so
#                                that the next start does not scan it at all
#   NANO7_NAND_INDEX_CHECK=1     compare every quick index with a full scan
def edit_fmc_index():
    p = tree / 'hw/arm/nano7_fmc.c'
    s = p.read_text()
    if 'nand_base_scan' in s:
        print('already hooked: hw/arm/nano7_fmc.c (header index)')
        return
    helpers = r"""/* The record headers of the (read-only) store file in overlay mode. */
typedef struct NandBaseRec {
    uint32_t magic, ce, addr;
} NandBaseRec;

typedef struct NandIndexHdr {   /* NANO7_NAND_INDEX, then the records */
    char magic[8];
    uint64_t size, mtime, ino;  /* of the store file */
    uint32_t n, crc;
} NandIndexHdr;

static NandBaseRec *nand_base;
static uint32_t nand_base_n;

static bool nand_index_key(NandStore *n, NandIndexHdr *h)
{
    struct stat st;

    if (fstat(n->fd, &st) < 0) {
        return false;
    }
    memset(h, 0, sizeof(*h));
    memcpy(h->magic, "N7IDX001", 8);
    h->size = st.st_size;
    h->mtime = st.st_mtime;
    h->ino = st.st_ino;
    h->n = st.st_size / NAND_REC;
    return true;
}

/* read the headers of the store file, from the index file if it is this
 * store's */
static void nand_base_scan(NandStore *n)
{
    const char *path = getenv("NANO7_NAND_INDEX");
    int64_t t0 = g_get_monotonic_time();
    g_autofree char *data = NULL;
    NandIndexHdr h;
    size_t len;
    gsize got;
    uint32_t i;

    g_free(nand_base);
    nand_base = NULL;
    nand_base_n = 0;
    if (!nand_index_key(n, &h)) {
        return;
    }
    len = (size_t)h.n * sizeof(NandBaseRec);
    if (path && g_file_get_contents(path, &data, &got, NULL) &&
        got == sizeof(h) + len) {
        h.crc = crc32(0, (Bytef *)data + sizeof(h), len);
        if (!memcmp(data, &h, sizeof(h))) {
            nand_base = g_memdup2(data + sizeof(h), len);
            nand_base_n = h.n;
            fprintf(stderr, "[nano7-fmc] store headers from %s (%.0f ms)\n",
                    path, (g_get_monotonic_time() - t0) / 1e3);
            return;
        }
    }
    nand_base = g_new0(NandBaseRec, h.n);
    for (i = 0; i < h.n; i++) {
        if (pread(n->fd, &nand_base[i], sizeof(NandBaseRec),
                  (off_t)i * NAND_REC) != sizeof(NandBaseRec)) {
            /* no quick index: nand_reindex reads the headers itself */
            fprintf(stderr, "[nano7-fmc] store header %u: %s\n", i,
                    strerror(errno));
            g_free(nand_base);
            nand_base = NULL;
            return;
        }
    }
    nand_base_n = h.n;
    fprintf(stderr, "[nano7-fmc] store headers read from the store "
            "(%.0f ms)\n", (g_get_monotonic_time() - t0) / 1e3);
    if (path) {
        g_autofree char *out = g_malloc(sizeof(h) + len);

        h.crc = crc32(0, (Bytef *)nand_base, len);
        memcpy(out, &h, sizeof(h));
        memcpy(out + sizeof(h), nand_base, len);
        /* written to a temporary file and renamed */
        if (!g_file_set_contents(path, out, sizeof(h) + len, NULL)) {
            fprintf(stderr, "[nano7-fmc] cannot write %s\n", path);
        }
    }
}

/* a record's header: only blocks written in this machine can differ from
 * the store file (a header never crosses a block: both are 0x80-aligned) */
static bool nand_header(NandStore *n, uint32_t i, NandHdr *h)
{
    uint64_t blk = (uint64_t)i * NAND_REC / NAND_OV_BLK;

    if (nand_ov && i < nand_base_n && !g_hash_table_lookup(nand_ov, &blk)) {
        h->magic = nand_base[i].magic;
        h->ce = nand_base[i].ce;
        h->addr = nand_base[i].addr;
        return true;
    }
    return nand_pread(n, h, sizeof(*h), (off_t)i * NAND_REC) == sizeof(*h);
}

static void nand_index_check(NandStore *n, uint32_t count)
{
    uint32_t i, bad = 0;

    for (i = 0; i < count; i++) {
        NandHdr a = { 0 }, b = { 0 };
        bool ra = nand_header(n, i, &a);
        bool rb = nand_pread(n, &b, sizeof(b), (off_t)i * NAND_REC) ==
                  sizeof(b);

        bad += ra != rb || (rb && (a.magic != b.magic || a.ce != b.ce ||
                                   a.addr != b.addr));
    }
    fprintf(stderr, "[nano7-fmc] index check: %u records, %u differ\n",
            count, bad);
}

/* rebuild the page index from the record headers in the file */"""
    pairs = [
        ('/* rebuild the page index from the record headers in the file */', helpers),
        ("""        if (nand_pread(n, &h, sizeof(h), (off_t)i * NAND_REC) != sizeof(h)) {
            continue;
        }
        if (h.magic == NAND_MAGIC) {""",
         """        if (!nand_header(n, i, &h)) {
            continue;
        }
        if (h.magic == NAND_MAGIC) {"""),
        ("""    n->slots = size / NAND_REC;
}
""", """    n->slots = size / NAND_REC;
    if (nand_ov && getenv("NANO7_NAND_INDEX_CHECK")) {
        nand_index_check(n, n->slots);
    }
}
"""),
        ("""    nand_reindex(n);
    if (path) {
        fprintf(stderr, "[nano7-fmc] nand-store %s: %u pages\\n", path,""",
         """    if (nand_ov) {
        nand_base_scan(n);
    }
    nand_reindex(n);
    if (path) {
        fprintf(stderr, "[nano7-fmc] nand-store %s: %u pages\\n", path,"""),
    ]
    for old, new in pairs:
        if s.count(old) != 1:
            sys.exit(f'nano7_fmc.c (header index): expected exactly one match for:\n{old}')
        s = s.replace(old, new)
    first = s.index('#include ')
    s = s[:first] + '#include "qemu/osdep.h"\n#include <sys/stat.h>\n#include <zlib.h>\n' + s[first:].replace('#include "qemu/osdep.h"\n', '', 1)
    p.write_text(s)
    print('hooked: hw/arm/nano7_fmc.c (header index)')

edit_fmc_index()


def edit_touch():
    """NANO7_KEEPAWAKE=SECS: while the OS listens for touches and nothing
    has touched the screen for SECS seconds, tap the status bar.  RetailOS
    can turn the display off during unattended benchmarks. The app uses
    the PMU Sleep/Wake key instead."""
    p = tree / 'hw/arm/nano7_touch.c'
    s = p.read_text()
    if 'NANO7_KEEPAWAKE' in s:
        print('already hooked: hw/arm/nano7_touch.c')
        return
    pairs = [
        ('''static void tp_fill(TouchReport *r, uint8_t state, int px, int py)
''', '''static int64_t tp_last_touch_ns, tp_keep_ns;
static QEMUTimer *tp_keep_timer;
static bool tp_keep_down;
static uint32_t tp_keep_taps;

static void tp_fill(TouchReport *r, uint8_t state, int px, int py)
'''),
        ('''    px = MAX(0, MIN(px, TP_W - 1));
    py = MAX(0, MIN(py, TP_H - 1));
''', '''    px = MAX(0, MIN(px, TP_W - 1));
    py = MAX(0, MIN(py, TP_H - 1));
    tp_last_touch_ns = qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL);
'''),
        ('''/* host mouse (absolute: VNC, GTK, SDL) -> touch reports */
''', '''static void tp_keepawake(void *opaque)
{
    Nano7TouchState *s = opaque;
    int64_t now = qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL);
    int64_t next = now + 1000000000LL;

    if (tp_keep_down) {
        tp_keep_down = false;
        if (!s->down) {
            tp_queue(s, 5, 120, 5);
        }
    } else if (!s->down && !s->q_n && now - tp_last_touch_ns >= tp_keep_ns &&
               nano7_gpio_irq_armed(NANO7_GPIO_TOUCH)) {
        tp_keep_down = true;
        tp_queue(s, 3, 120, 5);
        next = now + 60000000LL;
        if (tp_keep_taps++ < 3) {
            fprintf(stderr, "[nano7-touch] t=%.3f s keep-awake tap on the "
                    "status bar\\n", now / 1e9);
        }
    }
    timer_mod_ns(tp_keep_timer, next);
}

/* host mouse (absolute: VNC, GTK, SDL) -> touch reports */
'''),
        ('''    s->trace = getenv("NANO7_TOUCH_TRACE") != NULL;
''', '''    s->trace = getenv("NANO7_TOUCH_TRACE") != NULL;
    if (getenv("NANO7_KEEPAWAKE")) {
        tp_keep_ns = MAX(5, atoi(getenv("NANO7_KEEPAWAKE"))) * 1000000000LL;
        tp_keep_timer = timer_new_ns(QEMU_CLOCK_VIRTUAL, tp_keepawake, s);
        timer_mod_ns(tp_keep_timer, 1000000000LL);
    }
'''),
    ]
    for a, b in pairs:
        if s.count(a) != 1:
            raise SystemExit('hw/arm/nano7_touch.c: anchor not found: ' + a[:50])
        s = s.replace(a, b)
    p.write_text(s)
    print('hooked: hw/arm/nano7_touch.c')

edit_touch()


# Block erase.  PPN erase is cmd 0x6a (more blocks follow) / 0x67 (last) with a
# 3-byte block address.  Without it the pages of a block the FTL erased and
# reused stay in the store, and the next boot's scan finds them
# (WMR_PANIC "weaveSeq exceeds block maximum" in s_cxt_scan_diff).
def edit_fmc_erase():
    p = tree / 'hw/arm/nano7_fmc.c'
    s = p.read_text()
    if 'nand_erase_block' in s:
        print('already hooked: hw/arm/nano7_fmc.c (erase)')
        return
    pairs = [
        ("""/* rebuild the page index from the record headers in the file */
""",
         """/* slots of erased pages, reused by later programs so the file stays small */
static uint32_t *nand_free;
static uint32_t nand_free_n, nand_free_cap, nand_erased;

static void nand_free_push(uint32_t slot)
{
    if (nand_free_n == nand_free_cap) {
        nand_free_cap = nand_free_cap ? nand_free_cap * 2 : 1024;
        nand_free = g_renew(uint32_t, nand_free, nand_free_cap);
    }
    nand_free[nand_free_n++] = slot;
}

static void nand_erase_block(Nano7FmcState *s, uint32_t addr)
{
    NandStore *n = &s->nand;
    uint32_t pg, npg, dead = NAND_DEAD;

    if (getenv("NANO7_NAND_NOERASE")) {
        return;
    }
    /* pages per block: 256 with the real PPN geometry, else 128 */
    npg = getenv("NANO7_PPN_GEOM") && !strcmp(getenv("NANO7_PPN_GEOM"), "real")
          ? 256 : 128;
    addr &= ~(npg - 1);
    for (pg = 0; pg < npg; pg++) {
        uint64_t k = (uint64_t)s->ce << 32 | (addr | pg);
        int64_t slot = nand_lookup(n, s->ce, addr | pg);

        if (slot < 0) {
            continue;
        }
        if (nand_pwrite(n, &dead, 4, slot * NAND_REC) != 4) {
            fmc_log(s, "NAND store erase failed: %s", strerror(errno));
        }
        g_hash_table_remove(n->idx, &k);
        nand_free_push(slot);
        nand_erased++;
    }
    n->slot = -1;
}

/* rebuild the page index from the record headers in the file */
"""),
        ("""    g_hash_table_remove_all(n->idx);
    for (i = 0; i < size / NAND_REC; i++) {
        if (nand_pread(n, &h, sizeof(h), (off_t)i * NAND_REC) == sizeof(h) &&
            h.magic == NAND_MAGIC) {
            nand_insert(n, h.ce, h.addr, i);
        }
    }
""",
         """    g_hash_table_remove_all(n->idx);
    nand_free_n = 0;
    for (i = 0; i < size / NAND_REC; i++) {
        if (nand_pread(n, &h, sizeof(h), (off_t)i * NAND_REC) != sizeof(h)) {
            continue;
        }
        if (h.magic == NAND_MAGIC) {
            nand_insert(n, h.ce, h.addr, i);
        } else if (h.magic == NAND_DEAD) {
            nand_free_push(i);
        }
    }
"""),
        ("""    if (slot < 0) {
        slot = nand_insert(n, s->ce, addr, n->slots++);
    }
""",
         """    if (slot < 0) {
        slot = nand_insert(n, s->ce, addr,
                           nand_free_n ? nand_free[--nand_free_n] : n->slots++);
    }
"""),
        ("""    if (present && (n == 3 || n == 4) &&
        (s->last_cmd == 0x8a || s->last_cmd == 0x87)) {
""",
         """    if (present && n == 3 && (s->last_cmd == 0x6a || s->last_cmd == 0x67)) {
        nand_erase_block(s, s->regs[0x0c / 4] & 0xffffffu);
    }
    if (present && (n == 3 || n == 4) &&
        (s->last_cmd == 0x8a || s->last_cmd == 0x87)) {
"""),
        ("""/* ------------------------------------------------- NAND page store --- */
""",
         """/* ------------------------------------------------- NAND page store --- */
#define NAND_DEAD 0x44414544u       /* header magic of an erased page's slot */
"""),
    ]
    for old, new in pairs:
        if s.count(old) != 1:
            sys.exit(f'nano7_fmc.c (erase): expected exactly one match for:\n{old}')
        s = s.replace(old, new)
    p.write_text(s)
    print('hooked: hw/arm/nano7_fmc.c (erase)')

edit_fmc_erase()


# Touch serial transfers on a slow host: the model ignored a START while a
# transfer was still active (busy), e.g. after the OS gave up waiting and
# began again; MultitouchTask then waits for a completion that never comes,
# never re-arms the ready line, and the touch screen is dead for the rest
# of the session (seen on the touch 4 after a few swipes, never on the Mac).
# Restart the transfer on a new START, log it, and log the transfer state
# with "poll blocked".
def edit_touch_restart():
    p = tree / 'hw/arm/nano7_touch.c'
    s = p.read_text()
    if 'tp_restarts' in s:
        print('already hooked: hw/arm/nano7_touch.c (restart)')
        return
    pairs = [
        ("""        if ((v & 0x100) && !(old & 0x100) && !s->busy) {    /* START */
""",
         """    {
        static unsigned tp_restarts, tp_restart_logs;

        if ((v & 0x100) && (old & 0x100) && !s->busy &&
            tp_restart_logs++ < 50) {
            fprintf(stderr, "[nano7-touch] t=%.3f s START written while "
                    "still set, no transfer active (ignored)\\n",
                    nano7_now_ns() / 1e9);
        }
        if ((v & 0x100) && !(old & 0x100) && s->busy) {
            if (tp_restarts++ < 50) {
                fprintf(stderr, "[nano7-touch] t=%.3f s START with a "
                        "transfer active (tx %u/%u, xfer timer %d): "
                        "restarting it (#%u)\\n", nano7_now_ns() / 1e9,
                        s->tx_len, s->tx_want, timer_pending(s->xfer_timer),
                        tp_restarts);
            }
            timer_del(s->xfer_timer);
            s->busy = false;
        }
    }
        if ((v & 0x100) && !(old & 0x100) && !s->busy) {    /* START */
"""),
        ("""            fprintf(stderr, "[nano7-touch] t=%.3f s poll blocked: q_n=%u line_low=%d busy=%d armed=%d\\n",
                    now / 1e9, s->q_n, s->line_low, s->busy,
                    nano7_gpio_irq_armed(NANO7_GPIO_TOUCH));""",
         """            fprintf(stderr, "[nano7-touch] t=%.3f s poll blocked: q_n=%u line_low=%d busy=%d armed=%d tx %u/%u xfer %d flags 0x%x ctl 0x%x\\n",
                    now / 1e9, s->q_n, s->line_low, s->busy,
                    nano7_gpio_irq_armed(NANO7_GPIO_TOUCH), s->tx_len,
                    s->tx_want, timer_pending(s->xfer_timer), s->flags,
                    s->regs[0x04 / 4]);"""),
    ]
    # the "poll blocked" log line was in an older copy of tp_poll() only
    if 'poll blocked' not in s:
        pairs = pairs[:1]
    for old, new in pairs:
        if s.count(old) != 1:
            sys.exit(f'nano7_touch.c (restart): expected exactly one match for:\n{old}')
        s = s.replace(old, new)
    p.write_text(s)
    print('hooked: hw/arm/nano7_touch.c (restart)')

edit_touch_restart()


# Thermal model vs. a slow host: the die temperature follows the CPU busy
# share, and on the touch 4 (or a slow Mac cold boot) the guest is busy
# because the host is slow, so it climbs past ~34 C, where the OS's battery
# table reads the full battery as low ("Low Battery", seen on both).  The
# run scripts pin it (NANO7_TEMP=24, as run.sh --temp); a pinned value was
# only written at start, so a state saved while hot kept its temperature
# registers.  Re-publish the pinned value on every thermal step.
def edit_power_pinned_temp():
    p = tree / 'hw/arm/nano7_power.c'
    s = p.read_text()
    if 'pinned: publish' in s:
        print('already hooked: hw/arm/nano7_power.c (pinned temperature)')
        return
    old = """        pwr.temp_c += (target - pwr.temp_c) * (1.0 - exp(-dt / PWR_TAU_S));
        nano7_pmu_set_temp(pwr.temp_c);
    }
"""
    new = """        pwr.temp_c += (target - pwr.temp_c) * (1.0 - exp(-dt / PWR_TAU_S));
        nano7_pmu_set_temp(pwr.temp_c);
    } else if (pwr.temp_fixed) {
        nano7_pmu_set_temp(pwr.temp_c);     /* pinned: publish (state loads) */
    }
"""
    if s.count(old) != 1:
        sys.exit('nano7_power.c (pinned temperature): anchor not found')
    p.write_text(s.replace(old, new))
    print('hooked: hw/arm/nano7_power.c (pinned temperature)')

edit_power_pinned_temp()


def edit_keepawake_off():
    """NANO7_KEEPAWAKE=0 turns the keep-awake tap off.  The tap lands at
    (120, 5): the status bar on the home screen, but on full-screen apps such
    as Clock it is a tap on the app (Clock opens its face picker, 1 of 6)."""
    p = tree / 'hw/arm/nano7_touch.c'
    s = p.read_text()
    if 'KEEPAWAKE=0: off' in s:
        print('already hooked: hw/arm/nano7_touch.c (keep-awake off)')
        return
    old = """    if (getenv("NANO7_KEEPAWAKE")) {
"""
    new = """    if (getenv("NANO7_KEEPAWAKE") &&
        atoi(getenv("NANO7_KEEPAWAKE")) > 0) {     /* KEEPAWAKE=0: off */
"""
    if s.count(old) != 1:
        sys.exit('nano7_touch.c (keep-awake off): anchor not found')
    p.write_text(s.replace(old, new))
    print('hooked: hw/arm/nano7_touch.c (keep-awake off)')

edit_keepawake_off()


def edit_keepawake_at():
    """NANO7_KEEPAWAKE_AT=X,Y: where the keep-awake tap lands, in pixels,
    not clamped to the screen (default 120,5).  A point below the screen
    keeps RetailOS awake without tapping the app under (120, 5)."""
    p = tree / 'hw/arm/nano7_touch.c'
    s = p.read_text()
    if 'tp_keep_x' in s:
        print('already hooked: hw/arm/nano7_touch.c (keep-awake position)')
        return
    pairs = [
        ("""static bool tp_keep_down;
""", """static bool tp_keep_down;
static int tp_keep_x = 120, tp_keep_y = 5;

static void tp_fill(TouchReport *r, uint8_t state, int px, int py);

/* the keep-awake report: like tp_queue, without clamping to the screen */
static void tp_keep_queue(Nano7TouchState *s, uint8_t state)
{
    if (s->q_n < TP_QUEUE) {
        tp_fill(&s->q[(s->q_head + s->q_n++) % TP_QUEUE], state,
                tp_keep_x, tp_keep_y);
    }
}
"""),
        ("""            tp_queue(s, 5, 120, 5);
""", """            tp_keep_queue(s, 5);
"""),
        ("""        tp_queue(s, 3, 120, 5);
""", """        tp_keep_queue(s, 3);
"""),
        ("""        tp_keep_timer = timer_new_ns(QEMU_CLOCK_VIRTUAL, tp_keepawake, s);
""", """        tp_keep_timer = timer_new_ns(QEMU_CLOCK_VIRTUAL, tp_keepawake, s);
        if (getenv("NANO7_KEEPAWAKE_AT")) {
            sscanf(getenv("NANO7_KEEPAWAKE_AT"), "%d,%d", &tp_keep_x,
                   &tp_keep_y);
        }
"""),
    ]
    for a, b in pairs:
        if s.count(a) != 1:
            sys.exit('nano7_touch.c (keep-awake position): anchor not found: ' + a[:40])
        s = s.replace(a, b)
    p.write_text(s)
    print('hooked: hw/arm/nano7_touch.c (keep-awake position)')

edit_keepawake_at()


def edit_keepawake_collision():
    """A real touch that goes down while the keep-awake tap is still down
    (the 60 ms between its down and up) used to lose the tap's up: the timer
    skips it while a finger is down, so RetailOS saw down (keep-awake), down
    (real), up and took the real tap as a drag from the status bar (Dismiss
    lost in accel-ab2/D-03).  Send the keep-awake up first."""
    p = tree / 'hw/arm/nano7_touch.c'
    s = p.read_text()
    if 'finish the keep-awake tap first' in s:
        print('already hooked: hw/arm/nano7_touch.c (keep-awake collision)')
        return
    old = """        s->down = b->down;
        tp_queue(s, b->down ? 3 : 5, s->px, s->py);
"""
    new = """        if (b->down && tp_keep_down) {  /* finish the keep-awake tap first */
            tp_keep_down = false;
            tp_keep_queue(s, 5);
            fprintf(stderr, "[nano7-touch] t=%.3f s keep-awake up sent "
                    "before a real touch\\n",
                    qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL) / 1e9);
        }
        s->down = b->down;
        tp_queue(s, b->down ? 3 : 5, s->px, s->py);
"""
    if s.count(old) != 1:
        sys.exit('nano7_touch.c (keep-awake collision): anchor not found')
    p.write_text(s.replace(old, new))
    print('hooked: hw/arm/nano7_touch.c (keep-awake collision)')

edit_keepawake_collision()



def edit_timer_fast_read():
    """nano7_timer_fast_read: the usec counter (0x80 / 0x84 / 0xb4) is a pure
    function of the virtual clock, so the native-run engine reads it without
    the iothread lock (it is about 37% of all device reads on the touch 4)."""
    p = tree / 'hw/arm/nano7_timer.c'
    s = p.read_text()
    if 'nano7_timer_fast_read' in s:
        print('already hooked: hw/arm/nano7_timer.c (fast read)')
        return
    old = """static uint64_t tmr_read(void *opaque, hwaddr offset, unsigned size)
{"""
    new = """static Nano7TimerState *tmr_singleton;

/* no lock needed: usec_base only changes on a state load */
bool nano7_timer_fast_read(uint32_t offset, uint32_t *v);
bool nano7_timer_fast_read(uint32_t offset, uint32_t *v)
{
    if (!tmr_singleton) {
        return false;
    }
    if (offset == 0x84 || offset == 0xb4) {
        *v = (uint32_t)tmr_usec(tmr_singleton);
        return true;
    }
    if (offset == 0x80) {
        *v = (uint32_t)(tmr_usec(tmr_singleton) >> 32);
        return true;
    }
    return false;
}

static uint64_t tmr_read(void *opaque, hwaddr offset, unsigned size)
{"""
    old2 = """    s->usec_base = usec_base;
    for (n = 0; n < TMR_NCH; n++) {"""
    new2 = """    s->usec_base = usec_base;
    tmr_singleton = s;
    for (n = 0; n < TMR_NCH; n++) {"""
    for a in (old, old2):
        if s.count(a) != 1:
            sys.exit('nano7_timer.c (fast read): anchor not found')
    p.write_text(s.replace(old, new).replace(old2, new2))
    print('hooked: hw/arm/nano7_timer.c (fast read)')

edit_timer_fast_read()

def edit_timer_lvgl():
    """The usec counter at +0x484 too: homebrew built on LVGL reads its time
    there (NanoApps sdk/hb_lv_surface.c).  With 0xffffffff for an answer its
    timers and its touch input stood still.  RetailOS does not use it."""
    p = tree / 'hw/arm/nano7_timer.c'
    s = p.read_text()
    if '0x484' in s:
        print('already hooked: hw/arm/nano7_timer.c (counter at 0x484)')
        return
    old = """    if (offset == 0x84 || offset == 0xb4) {
        return (uint32_t)tmr_usec(s);"""
    if s.count(old) != 1:
        sys.exit('nano7_timer.c (counter at 0x484): anchor not found')
    p.write_text(s.replace(old, old.replace('0xb4', '0xb4 || offset == 0x484')))
    print('hooked: hw/arm/nano7_timer.c (counter at 0x484)')

edit_timer_lvgl()

def edit_timer_fast_con():
    """nano7_timer_fast_read, part 2: the timer IRQ handler polls the CON word
    of all eight channels (and TSTAT) on every tick, about 311k locked reads
    in 180 s.  Each is one 32-bit word: read without the lock it is at worst
    the value from just before a concurrent expiry, the same as if the read
    had come a moment earlier (the IRQ itself reaches the guest through a
    thread suspend, a full barrier, so a delivered IRQ's bit is visible)."""
    p = tree / 'hw/arm/nano7_timer.c'
    s = p.read_text()
    if 'fast read, part 2' in s:
        print('already hooked: hw/arm/nano7_timer.c (fast con)')
        return
    old = """    if (offset == 0x80) {
        *v = (uint32_t)(tmr_usec(tmr_singleton) >> 32);
        return true;
    }
    return false;"""
    new = """    if (offset == 0x80) {
        *v = (uint32_t)(tmr_usec(tmr_singleton) >> 32);
        return true;
    }
    /* fast read, part 2: single words the IRQ handler polls */
    if (offset == TMR_TSTAT) {
        *v = qatomic_read(&tmr_singleton->tstat);
        return true;
    }
    {
        hwaddr reg;
        int n = tmr_chan_of(offset, &reg);

        if (n >= 0 && reg == 0) {
            *v = qatomic_read(&tmr_singleton->ch[n].con);
            return true;
        }
    }
    return false;"""
    if s.count(old) != 1:
        sys.exit('nano7_timer.c (fast con): anchor not found')
    p.write_text(s.replace(old, new))
    print('hooked: hw/arm/nano7_timer.c (fast con)')

edit_timer_fast_con()

def edit_timer_fields():
    """nano7_timer_fields: the address of each plain word (CON, CMD, DATA0,
    DATA1, PRE of every channel, and TSTAT) by offset / 4, so code that the
    native-run engine generates can load them itself, the way
    nano7_timer_fast_read does in C, without a trap."""
    p = tree / 'hw/arm/nano7_timer.c'
    s = p.read_text()
    if 'nano7_timer_fields' in s:
        print('already hooked: hw/arm/nano7_timer.c (fields)')
        return
    old = """static uint64_t tmr_read(void *opaque, hwaddr offset, unsigned size)
{"""
    new = """static uint32_t *tmr_field[TMR_TSTAT / 4 + 1];

uint32_t **nano7_timer_fields(uint32_t *base, unsigned *nwords);
uint32_t **nano7_timer_fields(uint32_t *base, unsigned *nwords)
{
    if (!tmr_singleton) {
        return NULL;
    }
    *base = tmr_singleton->base;
    *nwords = ARRAY_SIZE(tmr_field);
    return tmr_field;
}

static uint64_t tmr_read(void *opaque, hwaddr offset, unsigned size)
{"""
    old2 = """    tmr_singleton = s;
"""
    new2 = """    tmr_singleton = s;
    for (n = 0; n < TMR_NCH; n++) {
        uint32_t **f = &tmr_field[(n < 4 ? n * 0x20 : 0xa0 + (n - 4) * 0x20) / 4];

        f[0] = &s->ch[n].con;
        f[1] = &s->ch[n].cmd;
        f[2] = &s->ch[n].data0;
        f[3] = &s->ch[n].data1;
        f[4] = &s->ch[n].pre;
    }
    tmr_field[TMR_TSTAT / 4] = &s->tstat;
"""
    for a in (old, old2):
        if s.count(a) != 1:
            sys.exit('nano7_timer.c (fields): anchor not found')
    p.write_text(s.replace(old, new).replace(old2, new2))
    print('hooked: hw/arm/nano7_timer.c (fields)')

edit_timer_fields()

# nano7_vic_fast: the interrupt controller is plain state.  Only the guest
# writes enable / select / soft interrupts / vectors / priorities and the
# edge-clear glue; device models change the input levels from the iothread
# (vic_set_irq).  On the touch 4 the locked path costs 4-9 us per access
# (memory dispatch, the clock reads it used to make, the lock), and the OS
# reads IRQSTATUS on every interrupt and clears the edge after every
# handler.  Reads go straight to the model without the iothread lock: a read
# is a snapshot of single words (a level bit can be one interrupt older than
# in the locked path, as it can be on the hardware).  So do writes to the
# glue registers, which only store the word.  Writes to the bank registers
# re-drive the CPU IRQ line (vic_update -> cpu_interrupt) and keep the
# lock.  Other sizes and the accesses the model logs take the locked path.
def edit_vic_fast():
    p = tree / 'hw/arm/nano7_vic.c'
    s = p.read_text()
    if 'nano7_vic_fast' in s:
        eoi_old = """    if (wr) {
        return false;           /* the bank registers re-drive the IRQ line */
    }"""
        eoi_new = """    if (wr) {
        return r == 0xf00;      /* EOI write is a no-op; bank regs re-drive IRQ */
    }"""
        if 'return r == 0xf00;' not in s and eoi_old in s:
            p.write_text(s.replace(eoi_old, eoi_new, 1))
            print('hooked: hw/arm/nano7_vic.c (fast EOI)')
        else:
            print('already hooked: hw/arm/nano7_vic.c (fast path)')
        return
    old = """static const MemoryRegionOps vic_ops = {
    .read = vic_read,"""
    new = """static Nano7VicState *vic_singleton;

/* The native-run engine (nano7_nrun.c) makes one word-aligned 4-byte access
 * without the iothread lock through this.  True = done; false = the caller
 * takes the locked path.  Reads of registers the model handles silently,
 * writes to the edge-clear glue, and EOI (0xf00) no-op writes. */
bool nano7_vic_fast(uint32_t offset, uint32_t *v, bool wr);
bool nano7_vic_fast(uint32_t offset, uint32_t *v, bool wr)
{
    Nano7VicState *s = vic_singleton;
    hwaddr r = offset & 0xfff;

    if (!s || offset >= VIC_SIZE || (offset & 3)) {
        return false;
    }
    if (offset >> 12 == 2) {
        if (wr) {
            s->glue[r >> 2] = *v;
        } else {
            *v = s->glue[r >> 2];
        }
        return true;
    }
    if (wr) {
        return r == 0xf00;      /* EOI write is a no-op; bank regs re-drive IRQ */
    }
    switch (r) {
    case 0x000: case 0x004: case 0x008: case 0x00c: case 0x010: case 0x018:
    case 0x020: case 0x024: case 0x028: case 0xf00:
        break;
    default:
        if (!(r >= 0x100 && r < 0x280 || r >= 0xfe0)) {
            return false;       /* the model logs it */
        }
    }
    *v = vic_read(s, offset, 4);
    return true;
}

static const MemoryRegionOps vic_ops = {
    .read = vic_read,"""
    old2 = """    vmstate_register_any(NULL, &vmstate_vic, s);
    memory_region_init_io(&s->mr, NULL, &vic_ops, s, "nano7.vic", VIC_SIZE);"""
    new2 = """    vic_singleton = s;
    vmstate_register_any(NULL, &vmstate_vic, s);
    memory_region_init_io(&s->mr, NULL, &vic_ops, s, "nano7.vic", VIC_SIZE);"""
    for a in (old, old2):
        if s.count(a) != 1:
            sys.exit('nano7_vic.c (fast path): anchor not found')
    p.write_text(s.replace(old, new).replace(old2, new2))
    print('hooked: hw/arm/nano7_vic.c (fast path)')

edit_vic_fast()

# Fixed nano7 MMIO map: use the same device callbacks under the iothread
# lock for the IRQ handler's aligned word stores. Also patch existing trees
# that already have the read-only fast paths.
def edit_irq_writes():
    for device, prefix in [('vic', 'vic'), ('timer', 'tmr'), ('disp', 'disp')]:
        p = tree / f'hw/arm/nano7_{device}.c'
        s = p.read_text()
        name = f'nano7_{device}_write_locked'
        if name in s:
            continue
        anchor = f'static const MemoryRegionOps {prefix}_ops = {{'
        if s.count(anchor) != 1:
            sys.exit(f'{p}: IRQ write anchor not found')
        sig = f'bool {name}(uint32_t offset, uint32_t value)'
        wrapper = f"""
{sig};
{sig}
{{
    if (!{prefix}_singleton) {{
        return false;
    }}
    {prefix}_write({prefix}_singleton, offset, value, 4);
    return true;
}}

"""
        p.write_text(s.replace(anchor, wrapper + anchor))
        print(f'hooked: {p.name} (IRQ writes)')

edit_irq_writes()

# Timer register writes: only CMD uses the time, but every write read the
# virtual clock first, a system call on the touch 4 (about 2 us), and the IRQ
# handler acknowledges CON and TSTAT on every tick.  Read it in the CMD case.
# The guest sees the same registers, deadlines and counts: the value was
# never used for the other registers.  (With NANO7_FASTCLOCK=N the stepped
# clock would count fewer calls; nothing on the touch 4 sets it.)
def edit_timer_write_clock():
    p = tree / 'hw/arm/nano7_timer.c'
    s = p.read_text()
    if 'fast write: only CMD' in s:
        print('already hooked: hw/arm/nano7_timer.c (write clock)')
        return
    old = """    Nano7TimerChan *c = &s->ch[n];
    int64_t now = nano7_now_ns();
"""
    new = """    Nano7TimerChan *c = &s->ch[n];
    int64_t now = 0;

    if (reg == 0x04) {          /* fast write: only CMD uses the time */
        now = nano7_now_ns();
    }
"""
    if s.count(old) != 1:
        sys.exit('nano7_timer.c (write clock): anchor not found')
    p.write_text(s.replace(old, new))
    print('hooked: hw/arm/nano7_timer.c (write clock)')

edit_timer_write_clock()


# Snapshots as the app's normal start (2026-12-04): a factory state made once
# from a cold boot, then every launch loads the last state, like a VM.
#   NANO7_SAVE_NO_NAND=1  a save holds RAM and devices only; the NAND stays
#                         the store file as it is (making the factory state:
#                         the 243 MB store does not fit twice on the device)
#   NANO7_SAVE_QUIT=1     exit right after the save, with the VM still
#                         stopped, so the NAND file ends at the saved moment
# A slot without nand.bin loads with the NAND as on disk (overlay empty).
# Saves put the guest's own instructions back over native-run patches first.
# Also fixes the panel-lit line that sat after a return.
def edit_ui_snap():
    p = tree / 'hw/arm/nano7_ui.c'
    s = p.read_text()
    if 'NANO7_SAVE_QUIT' in s:
        print('already hooked: hw/arm/nano7_ui.c (snapshots)')
        return
    pairs = [
        ('#include <math.h>\n', '#include <math.h>\n#include "nano7_nrun.h"\n'),
        ("""        return false;
    /* a loaded state starts with the panel lit (the PMU's display-power
     * write that put it to sleep is not replayed) */
    nano7_ui_set_display(true);
    }
""", """        return false;
    }
    /* a loaded state starts with the panel lit (the PMU's display-power
     * write that put it to sleep is not replayed) */
    nano7_ui_set_display(true);
"""),
        ("""    vm_stop(RUN_STATE_SAVE_VM);
    for (i = 0; i < ui->nram && ok; i++) {""",
         """    vm_stop(RUN_STATE_SAVE_VM);
    nano7_nrun_set_pristine(true);
    for (i = 0; i < ui->nram && ok; i++) {"""),
        ("""    ok = ok && nano7_fmc_store_save(nand);
    if (running) {""",
         """    nano7_nrun_set_pristine(false);
    if (getenv("NANO7_SAVE_NO_NAND")) {
        unlink(nand);       /* the slot goes with the store file as it is */
    } else {
        ok = ok && nano7_fmc_store_save(nand);
    }
    if (getenv("NANO7_SAVE_QUIT")) {
        fprintf(stderr, "[nano7-ui] save state '%s' -> %s: %s (%.0f ms), "
                "quitting with the VM stopped\\n", slot, dir,
                ok ? "ok" : "FAILED", (g_get_monotonic_time() - t0) / 1e3);
        fflush(stderr);
        sync();
        _exit(ok ? 0 : 1);
    }
    if (running) {"""),
        ("""    ok = ok && nano7_fmc_store_load(nand);
    if (ok) {
        /* the device-state stream""",
         """    if (ok && g_file_test(nand, G_FILE_TEST_EXISTS)) {
        ok = nano7_fmc_store_load(nand);
    } else if (ok) {
        fprintf(stderr, "[nano7-ui] slot '%s' has no nand.bin: NAND as on "
                "disk\\n", slot);
    }
    if (ok) {
        /* the device-state stream"""),
    ]
    for old, new in pairs:
        if 'nano7_ui_set_display(true)' in new and s.count(new) == 1 and old not in s:
            # The shared machine already wakes the panel after the early return.
            continue
        if s.count(old) != 1:
            sys.exit(f'nano7_ui.c: expected exactly one match for:\n{old}')
        s = s.replace(old, new)
    p.write_text(s)
    print('hooked: hw/arm/nano7_ui.c (snapshots)')

edit_ui_snap()

# NANO7_SAVE_ON_EXIT=1: when the host asks QEMU to quit (the app's SIGTERM
# when it goes to the background), save slot0 first, so the next launch
# resumes where this one stopped. Not on a shutdown the guest asked for.
def edit_ui_exit():
    p = tree / 'hw/arm/nano7_ui.c'
    s = p.read_text()
    if 'NANO7_SAVE_ON_EXIT' in s:
        print('already hooked: hw/arm/nano7_ui.c (save on exit)')
        return
    pairs = [
        ('static QEMUTimer *ui_req_timer;\n',
         'static QEMUTimer *ui_req_timer;\n'
         '\n'
         'static void ui_save_on_exit(Notifier *n, void *data)\n'
         '{\n'
         '    ShutdownCause cause = *(ShutdownCause *)data;\n'
         '\n'
         '    if (cause == SHUTDOWN_CAUSE_HOST_SIGNAL ||\n'
         '        cause == SHUTDOWN_CAUSE_HOST_QMP_QUIT ||\n'
         '        cause == SHUTDOWN_CAUSE_HOST_UI) {\n'
         '        ui_save_state("slot0");\n'
         '    }\n'
         '}\n'
         'static Notifier ui_exit_notifier = { .notify = ui_save_on_exit };\n'),
        ('    ui_req_timer = timer_new_ms(QEMU_CLOCK_REALTIME, ui_req_poll, NULL);',
         '    if (getenv("NANO7_SAVE_ON_EXIT")) {\n'
         '        qemu_register_shutdown_notifier(&ui_exit_notifier);\n'
         '    }\n'
         '    ui_req_timer = timer_new_ms(QEMU_CLOCK_REALTIME, ui_req_poll, NULL);'),
    ]
    for old, new in pairs:
        if s.count(old) != 1:
            sys.exit(f'nano7_ui.c: expected exactly one match for:\n{old}')
        s = s.replace(old, new)
    p.write_text(s)
    print('hooked: hw/arm/nano7_ui.c (save on exit)')

edit_ui_exit()

# No save on exit once the guest has asked for a reboot (clkcon+0x50 = 0xa5,
# RetailOS's reset routine 0x08417c9c). The touch 4 runs without a "boot"
# slot (NANO7_SKIP_BOOT_STATE), so the reboot never happens: the guest spins
# in the reset routine, and a state saved then reboots again at every later
# load, a frozen screen for good (the app's slot0 of 2026-12-19 12:16). The
# flag lives outside vmstate, so only a request made in this run counts; the
# previous slot0 stays.
def edit_reboot_nosave():
    p = tree / 'hw/arm/nano7_regfile.c'
    s = p.read_text()
    if 'nano7_guest_reboot_requested' in s:
        print('already hooked: hw/arm/nano7_regfile.c (reboot flag)')
    else:
        pairs = [
            ('static void nano7_regfile_write(',
             '/* the guest asked for a reboot in this run (not in vmstate) */\n'
             'bool nano7_guest_reboot_requested;\n'
             '\n'
             'static void nano7_regfile_write('),
            ('        nano7_ui_reset();\n    }\n}\n',
             '        nano7_guest_reboot_requested = true;\n'
             '        nano7_ui_reset();\n    }\n}\n'),
        ]
        for old, new in pairs:
            if s.count(old) != 1:
                sys.exit(f'nano7_regfile.c: expected exactly one match for:\n{old}')
            s = s.replace(old, new)
        p.write_text(s)
        print('hooked: hw/arm/nano7_regfile.c (reboot flag)')
    p = tree / 'hw/arm/nano7_ui.c'
    s = p.read_text()
    if 'nano7_guest_reboot_requested' in s:
        print('already hooked: hw/arm/nano7_ui.c (no save after a reboot request)')
        return
    old = '        ui_save_state("slot0");\n    }\n}\nstatic Notifier ui_exit_notifier'
    new = ('        if (nano7_guest_reboot_requested) {\n'
           '            fprintf(stderr, "[nano7-ui] not saving slot0 on exit: the guest "\n'
           '                    "rebooted in this run (NAND unverified); the "\n'
           '                    "previous slot0 stays\\n");\n'
           '            return;\n'
           '        }\n'
           '        ui_save_state("slot0");\n    }\n}\nstatic Notifier ui_exit_notifier')
    if s.count(old) != 1:
        sys.exit(f'nano7_ui.c: expected exactly one match for:\n{old}')
    s = s.replace(old, new)
    old = 'static void ui_save_on_exit(Notifier *n, void *data)\n'
    if s.count(old) != 1:
        sys.exit(f'nano7_ui.c: expected exactly one match for:\n{old}')
    s = s.replace(old, 'extern bool nano7_guest_reboot_requested;   /* nano7_regfile.c */\n\n' + old)
    p.write_text(s)
    print('hooked: hw/arm/nano7_ui.c (no save after a reboot request)')

edit_reboot_nosave()

# After a load: let native-run repair the CPU state (nano7_nrun_after_load).
def edit_ui_after_load():
    p = tree / 'hw/arm/nano7_ui.c'
    s = p.read_text()
    if 'nano7_nrun_after_load' in s:
        print('already hooked: hw/arm/nano7_ui.c (after load)')
        return
    old = '        ok = ui_load_devices(dev);\n'
    if s.count(old) != 1:
        sys.exit(f'nano7_ui.c: expected exactly one match for:\n{old}')
    s = s.replace(old, old + '        if (ok) {\n            nano7_nrun_after_load();\n        }\n')
    p.write_text(s)
    print('hooked: hw/arm/nano7_ui.c (after load)')

edit_ui_after_load()

def edit_ui_cp15():
    p = tree / 'hw/arm/nano7_ui.c'
    s = p.read_text()
    if 'nano7_nrun_save_cp15' in s:
        print('already hooked: hw/arm/nano7_ui.c (cp15)')
        return
    old = '    nano7_nrun_set_pristine(false);\n'
    if s.count(old) != 1:
        sys.exit(f'nano7_ui.c: expected exactly one match for:\n{old}')
    s = s.replace(old, '    if (ok) {\n        nano7_nrun_save_cp15(dir);\n    }\n' + old)
    old = '            nano7_nrun_after_load();\n'
    if s.count(old) != 1:
        sys.exit(f'nano7_ui.c: expected exactly one match for:\n{old}')
    s = s.replace(old, '            nano7_nrun_load_cp15(dir);\n' + old)
    p.write_text(s)
    print('hooked: hw/arm/nano7_ui.c (cp15)')

edit_ui_cp15()

# Before a load: native run-time pages are read-only (nano7_nrun_before_load).
def edit_ui_before_load():
    p = tree / 'hw/arm/nano7_ui.c'
    s = p.read_text()
    if 'nano7_nrun_before_load' in s:
        print('already hooked: hw/arm/nano7_ui.c (before load)')
        return
    old = '    vm_stop(RUN_STATE_RESTORE_VM);\n    v_before ='
    if s.count(old) != 1:
        sys.exit(f'nano7_ui.c: expected exactly one match for:\n{old}')
    s = s.replace(old, old.replace('    v_before =', '    nano7_nrun_before_load();\n    v_before ='))
    p.write_text(s)
    print('hooked: hw/arm/nano7_ui.c (before load)')

edit_ui_before_load()

# Sub-millisecond main-loop waits. iOS 5 has no ppoll, so qemu_poll_ns()
# falls back to g_poll() with a millisecond timeout rounded up: every
# device-model timer due in under 1 ms (display blit 20 us, DMA, MBX TA,
# ADSP, codec) fires at least 1 ms late. select() takes microseconds and
# still wakes on QEMU's notifier fds. Ported from NanoEmu's
# emulator/machine/patches/darwin-poll-ns.patch (watchOS-but-on-iPod-nano).
# NANO7_POLL_MS=1 restores the g_poll() path for A/B runs.
def edit_poll_ns():
    p = tree / 'util/qemu-timer.c'
    s = p.read_text()
    if 'NANO7_POLL_MS' in s:
        print('already hooked: util/qemu-timer.c (poll ns)')
        return
    old = ('#else\n'
           '    return g_poll(fds, nfds, qemu_timeout_ns_to_ms(timeout));\n'
           '#endif\n')
    new = r'''#else
    static int use_ms = -1;

    if (use_ms < 0) {
        const char *e = getenv("NANO7_POLL_MS");
        use_ms = e && atoi(e) != 0;
    }
    if (!use_ms && timeout >= 0 && timeout < 10 * SCALE_MS) {
        fd_set rd, wr, ex;
        struct timeval tv = {
            .tv_sec = 0,
            .tv_usec = (timeout + SCALE_US - 1) / SCALE_US,
        };
        int maxfd = -1, ret;
        guint i;

        FD_ZERO(&rd);
        FD_ZERO(&wr);
        FD_ZERO(&ex);
        for (i = 0; i < nfds; i++) {
            if (fds[i].fd < 0 || fds[i].fd >= FD_SETSIZE) {
                goto fallback;
            }
            if (fds[i].events & (G_IO_IN | G_IO_HUP | G_IO_ERR)) {
                FD_SET(fds[i].fd, &rd);
            }
            if (fds[i].events & G_IO_OUT) {
                FD_SET(fds[i].fd, &wr);
            }
            if (fds[i].events & G_IO_PRI) {
                FD_SET(fds[i].fd, &ex);
            }
            maxfd = MAX(maxfd, fds[i].fd);
        }
        ret = select(maxfd + 1, &rd, &wr, &ex, &tv);
        if (ret <= 0) {
            return ret;
        }
        ret = 0;
        for (i = 0; i < nfds; i++) {
            fds[i].revents = 0;
            if (fds[i].fd < 0) {
                continue;
            }
            if (FD_ISSET(fds[i].fd, &rd)) {
                fds[i].revents |= fds[i].events & (G_IO_IN | G_IO_HUP |
                                                   G_IO_ERR);
                if (!fds[i].revents) {
                    fds[i].revents = G_IO_IN;
                }
            }
            if (FD_ISSET(fds[i].fd, &wr)) {
                fds[i].revents |= G_IO_OUT;
            }
            if (FD_ISSET(fds[i].fd, &ex)) {
                fds[i].revents |= G_IO_PRI;
            }
            ret += fds[i].revents != 0;
        }
        return ret;
    }
fallback:
    return g_poll(fds, nfds, qemu_timeout_ns_to_ms(timeout));
#endif
'''
    if s.count(old) != 1:
        sys.exit(f'qemu-timer.c: expected exactly one match for:\n{old}')
    s = s.replace(old, new)
    if '#include <sys/select.h>' not in s:
        s = s.replace('#include "qemu/osdep.h"\n', '#include "qemu/osdep.h"\n#include <sys/select.h>\n', 1)
    p.write_text(s)
    print('hooked: util/qemu-timer.c (poll ns)')

edit_poll_ns()

# Exception entry without the PMU's per-exception bookkeeping and, for the
# SVCs native-run emulates, without the BQL. RetailOS leaves the PMU off
# (PMCR.E = 0; nrun.stats prints PMCR). Then no counter counts, and the
# el-change hooks (the PMU's are the only ones on this CPU) only rebase
# counter deltas that every reader and writer rebases first
# (pmu_op_start); each rebase reads QEMU_CLOCK_VIRTUAL, a system call on
# iOS 5. Without the PMU nothing in the AArch32 exception entry touches a
# device, so the BQL only guarded cs->interrupt_request: clear EXITTB
# atomically instead. NANO7_PMU_LAZY=0 restores the stock path for A/B runs.
def edit_pmu_lazy():
    p = tree / 'target/arm/helper.c'
    s = p.read_text()
    if 'nano7_pmu_lazy' in s:
        print('already hooked: target/arm/helper.c (pmu lazy)')
        return
    pairs = [
        ('void pmu_pre_el_change(ARMCPU *cpu, void *ignored)\n{\n'
         '    pmu_op_start(&cpu->env);\n}\n',
         'static bool nano7_pmu_lazy(CPUARMState *env)\n{\n'
         '    static int on = -1;\n\n'
         '    if (on < 0) {\n'
         '        const char *e = getenv("NANO7_PMU_LAZY");\n'
         '        on = !e || atoi(e) != 0;\n'
         '    }\n'
         '    return on && !(env->cp15.c9_pmcr & PMCRE);\n}\n\n'
         'void pmu_pre_el_change(ARMCPU *cpu, void *ignored)\n{\n'
         '    if (nano7_pmu_lazy(&cpu->env)) {\n        return;\n    }\n'
         '    pmu_op_start(&cpu->env);\n}\n'),
        ('void pmu_post_el_change(ARMCPU *cpu, void *ignored)\n{\n'
         '    pmu_op_finish(&cpu->env);\n}\n',
         'void pmu_post_el_change(ARMCPU *cpu, void *ignored)\n{\n'
         '    if (nano7_pmu_lazy(&cpu->env)) {\n        return;\n    }\n'
         '    pmu_op_finish(&cpu->env);\n}\n'),
        ('uint64_t arm_sctlr(CPUARMState *env, int el)\n',
         '/* nano7 native-run: arm_cpu_do_interrupt() for an AArch32 exception\n'
         ' * (not to Hyp) without the BQL, when nano7_pmu_lazy() holds; false = take\n'
         ' * the locked path. */\n'
         'bool nano7_do_interrupt_nolock(CPUState *cs);\n'
         'bool nano7_do_interrupt_nolock(CPUState *cs)\n{\n'
         '    ARMCPU *cpu = ARM_CPU(cs);\n'
         '    CPUARMState *env = &cpu->env;\n\n'
         '    if (!nano7_pmu_lazy(env) || env->exception.target_el == 2 ||\n'
         '        arm_el_is_aa64(env, env->exception.target_el) ||\n'
         '        qemu_loglevel_mask(CPU_LOG_INT) ||\n'
         '        arm_is_psci_call(cpu, cs->exception_index) ||\n'
         '        excp_is_internal(cs->exception_index)) {\n'
         '        return false;\n    }\n'
         '    arm_cpu_do_interrupt_aarch32(cs);\n'
         '    qatomic_and(&cs->interrupt_request, ~CPU_INTERRUPT_EXITTB);\n'
         '    return true;\n}\n\n'
         'uint64_t arm_sctlr(CPUARMState *env, int el)\n'),
    ]
    for old, new in pairs:
        if s.count(old) != 1:
            sys.exit(f'helper.c: expected exactly one match for:\n{old}')
        s = s.replace(old, new)
    p.write_text(s)
    print('hooked: target/arm/helper.c (pmu lazy)')

edit_pmu_lazy()


# The thermal model's CPU busy share came from a 1 ms QEMU_CLOCK_VIRTUAL timer
# that looked at first_cpu->halted.  On the touch 4 that timer was the most
# frequent one (about 455 calls a second): each call wakes the main loop,
# which costs a select() and a switch away from the vCPU on the A4's single
# core.  Count the time the round-robin vCPU thread waits idle instead
# (rr_wait_io_event), and take the busy share from it at each 100 ms thermal
# step.  NANO7_PWR_SAMPLER=1 brings back the 1 ms sampler (A/B).
def edit_power_halt_ns():
    p = tree / 'hw/arm/nano7_power.c'
    s = p.read_text()
    if 'nano7_power_add_halt' in s:
        print('already hooked: hw/arm/nano7_power.c (halt time)')
    else:
        edits = [
            ("static void pwr_sample(void *opaque)\n{",
             "static bool pwr_use_sampler;\n"
             "static int64_t pwr_halt_ns, pwr_t_halt_ns, pwr_t_host;\n\n"
             "/* the round-robin vCPU thread waited idle for NS (tcg-accel-ops-rr.c) */\n"
             "void nano7_power_add_halt(int64_t ns);\n"
             "void nano7_power_add_halt(int64_t ns)\n"
             "{\n"
             "    pwr_halt_ns += ns;\n"
             "}\n\n"
             "static void pwr_sample(void *opaque)\n{"),
            ("        uint64_t ds = pwr.samples - pwr.t_samples;\n"
             "        double cpu = ds ? 1.0 - (double)(pwr.halted - pwr.t_halted) / ds : 0;\n",
             "        uint64_t ds = pwr.samples - pwr.t_samples;\n"
             "        double cpu = ds ? 1.0 - (double)(pwr.halted - pwr.t_halted) / ds : 0;\n"
             "        int64_t host = get_clock();\n\n"
             "        if (!pwr_use_sampler) {\n"
             "            double span = host - pwr_t_host;\n\n"
             "            cpu = span > 0 ? 1.0 - (pwr_halt_ns - pwr_t_halt_ns) / span : 0;\n"
             "            cpu = cpu < 0 ? 0 : cpu > 1 ? 1 : cpu;\n"
             "        }\n"
             "        pwr_t_host = host;\n"
             "        pwr_t_halt_ns = pwr_halt_ns;\n"),
            ("    pwr.sampler = timer_new_ns(QEMU_CLOCK_VIRTUAL, pwr_sample, NULL);\n"
             "    timer_mod_ns(pwr.sampler,\n"
             "                 qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL) + PWR_SAMPLE_NS);\n",
             "    pwr.sampler = timer_new_ns(QEMU_CLOCK_VIRTUAL, pwr_sample, NULL);\n"
             "    pwr_use_sampler = getenv(\"NANO7_PWR_SAMPLER\") &&\n"
             "                      atoi(getenv(\"NANO7_PWR_SAMPLER\"));\n"
             "    pwr_t_host = get_clock();\n"
             "    if (pwr_use_sampler) {\n"
             "        timer_mod_ns(pwr.sampler,\n"
             "                     qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL) + PWR_SAMPLE_NS);\n"
             "    }\n"),
        ]
        for old, new in edits:
            if s.count(old) != 1:
                sys.exit('nano7_power.c (halt time): anchor not found: ' + old[:50])
            s = s.replace(old, new)
        p.write_text(s)
        print('hooked: hw/arm/nano7_power.c (halt time)')
    p = tree / 'accel/tcg/tcg-accel-ops-rr.c'
    s = p.read_text()
    if 'nano7_power_add_halt' in s:
        print('already hooked: accel/tcg/tcg-accel-ops-rr.c (halt time)')
        return
    old = ("static void rr_wait_io_event(void)\n{\n    CPUState *cpu;\n\n"
           "    while (all_cpu_threads_idle()) {\n"
           "        rr_stop_kick_timer();\n"
           "        qemu_cond_wait_iothread(first_cpu->halt_cond);\n"
           "    }\n")
    new = ("void nano7_power_add_halt(int64_t ns);     /* hw/arm/nano7_power.c */\n\n"
           "static void rr_wait_io_event(void)\n{\n    CPUState *cpu;\n"
           "    int64_t t0 = 0;\n\n"
           "    while (all_cpu_threads_idle()) {\n"
           "        if (!t0) {\n"
           "            t0 = get_clock();\n"
           "        }\n"
           "        rr_stop_kick_timer();\n"
           "        qemu_cond_wait_iothread(first_cpu->halt_cond);\n"
           "    }\n"
           "    if (t0) {\n"
           "        nano7_power_add_halt(get_clock() - t0);\n"
           "    }\n")
    if s.count(old) != 1:
        sys.exit('tcg-accel-ops-rr.c (halt time): anchor not found')
    p.write_text(s.replace(old, new))
    print('hooked: accel/tcg/tcg-accel-ops-rr.c (halt time)')

edit_power_halt_ns()


# Audio DMA: every 4 KB pass moved element by element through
# address_space_read/address_space_write (two flatview lookups and a bounce
# per 16-bit sample): 7 ms of main-loop time per pass, about 230 ms a second
# on the touch 4 while the guest plays silence.  When the source is RAM and
# increments and the destination is one fixed device register, map the
# source once, resolve the register's MemoryRegion once and call
# memory_region_dispatch_write per element: the same device callback with the
# same values in the same order.  NANO7_DMA_SLOW=1 keeps the old loop (A/B).
def edit_dma_fast_move():
    p = tree / 'hw/arm/nano7_dma.c'
    s = p.read_text()
    if 'NANO7_DMA_SLOW' in s:
        print('already hooked: hw/arm/nano7_dma.c (fast move)')
        return
    old = """    if (esz > sizeof(buf)) {
        return;
    }
    for (i = 0; i < n; i++) {
        address_space_read("""
    new = """    if (esz > sizeof(buf)) {
        return;
    }
    {
        static int slow = -1;

        if (slow < 0) {
            slow = getenv("NANO7_DMA_SLOW") && atoi(getenv("NANO7_DMA_SLOW"));
        }
        if (!slow && n && (c->cfg & (1u << 26)) && !(c->cfg & (1u << 27)) &&
            esz <= 4) {
            hwaddr len = (hwaddr)n * esz, xlat, l = esz;
            const uint8_t *sp;
            MemoryRegion *mr;
            bool done = false;

            sp = address_space_map(&address_space_memory, src, &len, false,
                                   MEMTXATTRS_UNSPECIFIED);
            if (sp && len == (hwaddr)n * esz) {
                RCU_READ_LOCK_GUARD();
                mr = address_space_translate(&address_space_memory, dst, &xlat,
                                             &l, true, MEMTXATTRS_UNSPECIFIED);
                if (l >= esz && !memory_access_is_direct(mr, true)) {
                    MemOp op = size_memop(esz);   /* as flatview_write_continue */

                    for (i = 0; i < n; i++) {
                        memory_region_dispatch_write(mr, xlat,
                                                     ldn_he_p(sp + i * esz, esz),
                                                     op, MEMTXATTRS_UNSPECIFIED);
                    }
                    done = true;
                }
            }
            if (sp) {
                address_space_unmap(&address_space_memory, (void *)sp, len,
                                    false, 0);
            }
            if (done) {
                return;
            }
        }
    }
    for (i = 0; i < n; i++) {
        address_space_read("""
    if s.count(old) != 1:
        sys.exit('nano7_dma.c (fast move): anchor not found')
    s = s.replace(old, new)
    if '#include "exec/memory.h"' not in s:
        s = s.replace('#include "qemu/osdep.h"\n', '#include "qemu/osdep.h"\n#include "exec/memory.h"\n#include "qemu/rcu.h"\n', 1)
    p.write_text(s)
    print('hooked: hw/arm/nano7_dma.c (fast move)')

edit_dma_fast_move()

# A guest reboot (clkcon+0x50 = 0xa5) with no "boot" slot to go back to
# (NANO7_SKIP_BOOT_STATE, the touch 4) is a real cold boot, as a chip reset
# on the device: every device and the CPU go back to power-on, so the bootrom
# runs iBoot and iBoot the OS again, while RAM and the NAND keep what the
# guest left there. Most models have no reset handler (a regfile keeps what
# the OS wrote, and the bootrom then skips iBoot's signature check), so the
# power-on state is the device state captured when the machine first runs
# (devices only, kept in memory: no RAM, and the NAND page store is not
# device state) and loaded back. Native execution steps aside for the
# bootrom and iBoot and comes back once the OS is loaded again
# (nano7_nrun_guest_reset). A first boot that panics on the touch 4 (an
# assert, handler 0x083a3180) asks for this too, so a cold boot cannot get
# past it otherwise (2026-12-20).
def edit_guest_cold_reboot():
    p = tree / 'hw/arm/nano7_ui.c'
    s = p.read_text()
    if 'UI_POWERON' in s:
        print('already hooked: hw/arm/nano7_ui.c (power-on device state)')
    else:
        block = (
            '/* ------------------------------------------------- power-on state --- */\n'
            '/* The device state when the machine first runs, before any state load\n'
            ' * or guest code: devices and CPU only (no RAM; the NAND page store is\n'
            ' * not device state). Loading it back is the guest\'s reboot as a real\n'
            ' * cold boot, with RAM and NAND as the guest left them (the touch 4 has\n'
            ' * no "boot" slot: NANO7_SKIP_BOOT_STATE). */\n'
            'extern bool nano7_guest_reboot_requested;   /* nano7_regfile.c */\n'
            'static uint8_t *ui_po_data;\n'
            'static size_t ui_po_len;\n'
            '\n'
            'static void ui_poweron_capture(void)\n'
            '{\n'
            '    QIOChannelBuffer *bioc = qio_channel_buffer_new(256 * 1024);\n'
            '    QEMUFile *f = qemu_file_new_output(QIO_CHANNEL(bioc));\n'
            '    int ret;\n'
            '\n'
            '    global_state_store_running();   /* its run state, as a save has */\n'
            '    ret = qemu_save_device_state(f);\n'
            '\n'
            '    qemu_fflush(f);\n'
            '    if (ret == 0 && !qemu_file_get_error(f)) {\n'
            '        ui_po_len = bioc->usage;\n'
            '        ui_po_data = g_memdup2(bioc->data, ui_po_len);\n'
            '    }\n'
            '    qemu_fclose(f);\n'
            '    object_unref(OBJECT(bioc));\n'
            '    fprintf(stderr, "[nano7-ui] power-on device state: %s (%zu bytes)\\n",\n'
            '            ui_po_data ? "kept" : "FAILED", ui_po_len);\n'
            '}\n'
            '\n'
            'static void ui_poweron_load(void)\n'
            '{\n'
            '    bool running = runstate_is_running();\n'
            '    int64_t t0 = g_get_monotonic_time(), v_before, delta;\n'
            '    QIOChannelBuffer *bioc;\n'
            '    QEMUFile *f;\n'
            '    int ret;\n'
            '\n'
            '    vm_stop(RUN_STATE_RESTORE_VM);\n'
            '    nano7_nrun_guest_reset();\n'
            '    /* state outside vmstate goes back through the reset handlers\n'
            '     * (the boot-flash block\'s read offset, nano7.c); the stream\n'
            '     * below then sets everything it holds */\n'
            '    qemu_devices_reset(SHUTDOWN_CAUSE_GUEST_RESET);\n'
            '    v_before = qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL);\n'
            '    bioc = qio_channel_buffer_new(ui_po_len);\n'
            '    memcpy(bioc->data, ui_po_data, ui_po_len);\n'
            '    bioc->usage = ui_po_len;\n'
            '    f = qemu_file_new_input(QIO_CHANNEL(bioc));\n'
            '    object_unref(OBJECT(bioc));\n'
            '    /* the device-state stream has no configuration section */\n'
            '    object_property_set_bool(OBJECT(migrate_get_current()),\n'
            '                             "send-configuration", false, &error_abort);\n'
            '    ret = qemu_loadvm_state(f);\n'
            '    qemu_loadvm_state_cleanup();\n'
            '    qemu_fclose(f);\n'
            '    if (first_cpu) {\n'
            '        tb_flush(first_cpu);\n'
            '    }\n'
            '    if (ret < 0) {\n'
            '        fprintf(stderr, "[nano7-ui] guest reboot: power-on device state "\n'
            '                "did not load (%d); VM left stopped\\n", ret);\n'
            '        return;\n'
            '    }\n'
            '    /* QEMU put back the virtual time of the capture: move it forward\n'
            '     * again and shift the device timers, as a state load does */\n'
            '    delta = v_before - qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL);\n'
            '    seqlock_write_lock(&timers_state.vm_clock_seqlock,\n'
            '                       &timers_state.vm_clock_lock);\n'
            '    timers_state.cpu_clock_offset += delta;\n'
            '    seqlock_write_unlock(&timers_state.vm_clock_seqlock,\n'
            '                         &timers_state.vm_clock_lock);\n'
            '    nano7_clock_after_load(delta);\n'
            '    /* nano7_guest_reboot_requested stays set: the NAND the second\n'
            '     * boot runs on is unverified (a reused NAND still panics the OS,\n'
            '     * docs/COLDBOOT-REBOOT-2026-12-20.md), so exit keeps the last\n'
            '     * good slot0 instead of saving this run */\n'
            '    if (running) {\n'
            '        vm_start();\n'
            '        if (ui->paused) {\n'
            '            ui_set_paused(true);\n'
            '        }\n'
            '    }\n'
            '    fprintf(stderr, "[nano7-ui] guest reboot: devices and CPU at power-on, "\n'
            '            "RAM and NAND kept (%.0f ms)\\n",\n'
            '            (g_get_monotonic_time() - t0) / 1e3);\n'
            '}\n'
            '\n'
            'bool nano7_ui_poweron(void);   /* nano7_regfile.c */\n'
            'bool nano7_ui_poweron(void)\n'
            '{\n'
            '    if (!ui || !ui_po_data) {\n'
            '        return false;\n'
            '    }\n'
            '    ui_request(UI_POWERON);\n'
            '    return true;\n'
            '}\n'
            '\n')
        pairs = [
            ('    UI_NONE, UI_SAVE, UI_LOAD, UI_RESET, UI_BOOT_SAVE, UI_SHOT, UI_PAUSE,\n} UiAction;',
             '    UI_NONE, UI_SAVE, UI_LOAD, UI_RESET, UI_BOOT_SAVE, UI_SHOT, UI_PAUSE,\n'
             '    UI_POWERON,\n} UiAction;'),
            ('#include "io/channel-file.h"\n',
             '#include "io/channel-file.h"\n#include "io/channel-buffer.h"\n'
             '#include "migration/global_state.h"\n#include "sysemu/reset.h"\n'),
            ('static QEMUTimer *ui_req_timer;\n',
             block + 'static QEMUTimer *ui_req_timer;\n'),
            ('/* -------------------------------------------------------------- actions --- */\n',
             '/* -------------------------------------------------------------- actions --- */\n'
             'static void ui_poweron_load(void);\n'),
            ('    case UI_SHOT:\n        ui_screenshot();\n        break;\n',
             '    case UI_SHOT:\n        ui_screenshot();\n        break;\n'
             '    case UI_POWERON:\n        ui_poweron_load();\n        break;\n'),
            ('    static bool env_loaded;\n\n',
             '    static bool env_loaded;\n\n'
             '    if (running && !ui_po_data && getenv("NANO7_SKIP_BOOT_STATE")) {\n'
             '        ui_poweron_capture();       /* before any load or guest code */\n'
             '    }\n'),
            ('extern bool nano7_guest_reboot_requested;   /* nano7_regfile.c */\n\nstatic void ui_save_on_exit',
             'static void ui_save_on_exit'),
        ]
        for old, new in pairs:
            if s.count(old) != 1:
                sys.exit(f'nano7_ui.c: expected exactly one match for:\n{old}')
            s = s.replace(old, new)
        p.write_text(s)
        print('hooked: hw/arm/nano7_ui.c (power-on device state)')
    # a host reset (QMP system_reset) with no boot slot: the same. And the
    # boot-flash block (0x38000000) back to power-on at a reset: its read
    # offset for the iBoot body is outside vmstate, and a second boot read
    # the body from where the first one ended (SHA-1 mismatch, no signature
    # check, the bootrom asks the watchdog for a reset: 0x20003ae0)
    p = tree / 'hw/arm/nano7.c'
    s = p.read_text()
    if 'nano7_ui_poweron' in s:
        print('already hooked: hw/arm/nano7.c (host reset to power-on)')
    else:
        old = 'static const MemoryRegionOps nano7_nandc_ops = {\n'
        new = ('static void nano7_nandc_reset(void *opaque)\n'
               '{\n'
               '    Nano7NandcState *s = opaque;\n'
               '\n'
               '    memset(s->regs, 0, sizeof(s->regs));\n'
               '    s->body_off = 0;\n'
               '    s->sha_len = 0;\n'
               '}\n'
               '\n' + old)
        if s.count(old) != 1:
            sys.exit(f'nano7.c: expected exactly one match for:\n{old}')
        s = s.replace(old, new)
        old = ('    memory_region_add_subregion(get_system_memory(), 0x38000000,\n'
               '                                &nano7_nandc.iomem);\n')
        if s.count(old) != 1:
            sys.exit(f'nano7.c: expected exactly one match for:\n{old}')
        s = s.replace(old, old + '    qemu_register_reset(nano7_nandc_reset, &nano7_nandc);\n')
        old = ('         reason == SHUTDOWN_CAUSE_HOST_UI) && nano7_ui_reset()) {\n')
        new = ('         reason == SHUTDOWN_CAUSE_HOST_UI) &&\n'
               '        (nano7_ui_reset() || nano7_ui_poweron())) {\n')
        if s.count(old) != 1:
            sys.exit(f'nano7.c: expected exactly one match for:\n{old}')
        s = s.replace(old, new)
        old = 'static void nano7_machine_reset(MachineState *ms, ShutdownCause reason)\n'
        if s.count(old) != 1:
            sys.exit(f'nano7.c: expected exactly one match for:\n{old}')
        s = s.replace(old, '/* no boot slot: devices and CPU back to power-on, RAM and NAND kept\n'
                      ' * (nano7_ui.c) */\nbool nano7_ui_poweron(void);\n\n' + old)
        p.write_text(s)
        print('hooked: hw/arm/nano7.c (host reset to power-on)')
    p = tree / 'hw/arm/nano7_regfile.c'
    s = p.read_text()
    if 'nano7_ui_poweron' in s:
        print('already hooked: hw/arm/nano7_regfile.c (cold reboot)')
        return
    pairs = [
        ('static void nano7_regfile_write(',
         'bool nano7_ui_poweron(void);   /* nano7_ui.c */\n\n'
         'static void nano7_regfile_write('),
        ('        nano7_guest_reboot_requested = true;\n'
         '        nano7_ui_reset();\n    }\n}\n',
         '        nano7_guest_reboot_requested = true;\n'
         '        if (!nano7_ui_reset()) {\n'
         '            /* no boot state: a real cold boot (nano7_ui.c) */\n'
         '            if (!nano7_ui_poweron()) {\n'
         '                fprintf(stderr, "[nano7-pmgr] guest reboot: no power-on "\n'
         '                        "device state to go back to\\n");\n'
         '            }\n'
         '        }\n    }\n}\n'),
    ]
    for old, new in pairs:
        if s.count(old) != 1:
            sys.exit(f'nano7_regfile.c: expected exactly one match for:\n{old}')
        s = s.replace(old, new)
    p.write_text(s)
    print('hooked: hw/arm/nano7_regfile.c (cold reboot)')

edit_guest_cold_reboot()

# RetailOS drops bit 3 of PMU 0x10 on panel power-down. In the factory state
# other bits stay set (0x38 -> 0x30). Do not leave the last VNC frame
# clickable while the guest is asleep.
def edit_panel_sleep():
    for device, pairs in [
        ('pmu', [
            ("""        /* display power rails (0x68 on; 0x00 when the OS goes to sleep,
         * 0x08 / 0x28 / 0x68 while waking): black screen while off */
        s->regs[r] = v;
        nano7_ui_set_display(v != 0);""",
             """        /* Both 0x68 -> 0x00 and 0x38 -> 0x30 switch the panel off. */
        s->regs[r] = v;
        nano7_ui_set_display((v & 8) != 0);"""),
            ("""    s->rtc_resync = s->rtc_host;""",
             """    s->rtc_resync = s->rtc_host;
    nano7_ui_set_display((s->regs[0x10] & 8) != 0);"""),
        ]),
        ('ui', [
            ("""    if (!ui || !ui->skin) {
        return false;
    }
    if (!down) {""",
             """    if (!ui || !ui->skin) {
        /* Suppress new VNC touches until wake. Keys are separate and
         * releases of existing contacts still reach the touch model. */
        return ui && ui->dark && down;
    }
    if (!down) {"""),
        ]),
    ]:
        p = tree / f'hw/arm/nano7_{device}.c'
        s = p.read_text()
        for old, new in pairs:
            if new in s:
                continue
            if s.count(old) != 1:
                sys.exit(f'{p}: panel sleep anchor not found: {old[:40]}')
            s = s.replace(old, new)
        if s != p.read_text():
            p.write_text(s)
            print(f'hooked: {p.name} (panel sleep)')

edit_panel_sleep()

# Suspend to RAM. About 150 s after the last activity RetailOS writes a
# 'hibe' header at the start of DRAM, sets bit 1 of PMU 0x0d from IRAM and
# spins with interrupts off until the PMU cuts the SoC's power (0x22000206).
# Nothing cut it, so the guest spun there for good: black panel, and neither
# touches nor buttons ever worked again. Now the VM stops there, and a button
# powers the SoC up again as the PMU does: devices and CPU at power-on, DRAM
# and the PMU's own registers kept, PMU register 2 bit 7 = "resumed from
# standby". iBoot reads that bit, takes its S3 path (boot mode 0x11) and jumps
# to the resume function named in the header.
def edit_standby():
    for device, pairs in [
        ('pmu', [
            ("""static void pmu_rtc_sync(Nano7PmuState *s);
""", """#define PMU_STANDBY     0x02        /* 0x0d: cut the SoC's power */
#define PMU_RESUMED     0x80        /* 0x02: power-up from standby */

void nano7_ui_standby(void);        /* nano7_ui.c */
bool nano7_ui_standby_wake(void);
void nano7_pmu_standby_resumed(void);

static bool pmu_standby, pmu_waking;
static int64_t pmu_standby_ns;      /* host time the clocks stopped */
static uint8_t pmu_kept[256];

/* the OS's request, not a stray value (0x0d has read 0xdf in old states):
 * its header is in place, as iBoot checks it */
static bool pmu_standby_asked(uint8_t v)
{
    uint32_t h[2] = { 0, 0 };

    if (!(v & PMU_STANDBY)) {
        return false;
    }
    address_space_read(&address_space_memory, 0x08000000,
                       MEMTXATTRS_UNSPECIFIED, h, sizeof(h));
    return le32_to_cpu(h[0]) == 0x68696265 && le32_to_cpu(h[1]) == 1;
}

static void pmu_enter_standby(void)
{
    pmu_standby = true;
    pmu_standby_ns = qemu_clock_get_ns(QEMU_CLOCK_HOST);
    fprintf(stderr, "[nano7-pmu] t=%.3f s standby: SoC power off, DRAM kept\\n",
            nano7_now_ns() / 1e9);
    nano7_ui_standby();
}

static bool pmu_kept_snap;
static int pmu_wake_btn, pmu_wake_early = -1;   /* pressed before the cut */
static QEMUTimer *pmu_standby_timer;

/* The SoC runs on for a moment after the request, and the OS relies on it:
 * the task that made the I2C write still finishes its bookkeeping. Cutting
 * at the write left locks held, and the resumed OS deadlocked on them. */
static void pmu_standby_arm(int ms)
{
    timer_mod(pmu_standby_timer, qemu_clock_get_ms(QEMU_CLOCK_REALTIME) + ms);
}

static void pmu_wake(Nano7PmuState *s, int btn)
{
    if (!nano7_ui_standby_wake()) {
        return;
    }
    pmu_standby = false;
    pmu_waking = true;
    s->regs[0x0d] &= ~PMU_STANDBY;      /* done: iBoot writes the rest back */
    s->regs[2] |= PMU_RESUMED;
    pmu_wake_btn = btn;
    pmu_kept_snap = s->rtc_from_snapshot;
    memcpy(pmu_kept, s->regs, sizeof(pmu_kept));
}

/* the SoC is at power-on again and the clocks are about to run */
void nano7_pmu_standby_resumed(void)
{
    Nano7PmuState *s = pmu_singleton;

    /* guest time starts over with the SoC; the RTC does not */
    s->rtc_base = pmu_kept_rtc - nano7_now_ns() / NANOSECONDS_PER_SECOND;
    s->rtc_from_snapshot = pmu_kept_snap;
    if (pmu_wake_btn < NANO7_BTN_COUNT) {
        pmu_keys[pmu_wake_btn].ns = nano7_now_ns();
    }
    memset(pmu_level_ns, 0, sizeof(pmu_level_ns));
    pmu_line(s);
}

static void pmu_rtc_sync(Nano7PmuState *s);
"""),
            ("""    return nano7_now_ns();
}

static void pmu_alarm_event(Nano7PmuState *s)
{
    nano7_pmu_raise(1, PMU_ALARM);
}
""", """    return nano7_now_ns() +
           (pmu_standby ? qemu_clock_get_ns(QEMU_CLOCK_HOST) - pmu_standby_ns : 0);
}

static void pmu_alarm_event(Nano7PmuState *s)
{
    s->regs[1] |= PMU_ALARM;
    if (pmu_standby) {
        pmu_wake(s, NANO7_BTN_COUNT);
    } else if (timer_pending(pmu_standby_timer)) {
        pmu_wake_early = NANO7_BTN_COUNT;
    }
    pmu_line(s);
}
"""),
            ("""        if (r == 0x25 || r == 0x26) {   /* the OS writes 0x24 first */
            pmu_backlight(s);
        }
""", """        if (r == 0x25 || r == 0x26) {   /* the OS writes 0x24 first */
            pmu_backlight(s);
        } else if (r == 0x0d && pmu_standby_asked(v)) {
            pmu_wake_early = -1;
            pmu_standby_arm(100);
        }
"""),
            ("""    s->regs[3] |= b->ev_bit;
    s->trace_left = 64;
""", """    s->regs[3] |= b->ev_bit;
    if (pressed && pmu_standby) {
        pmu_wake(s, btn);
    } else if (pressed && timer_pending(pmu_standby_timer)) {
        pmu_wake_early = btn;
    }
    s->trace_left = 64;
"""),
            ("""static void pmu_power_changed(void *opaque)
{
    nano7_pmu_raise(1, 0x80);
}
""", """static void pmu_power_changed(void *opaque)
{
    nano7_pmu_raise(1, 0x80);
}

static void pmu_standby_due(void *opaque)
{
    Nano7PmuState *s = opaque;

    if (!pmu_standby && !pmu_waking && pmu_standby_asked(s->regs[0x0d])) {
        pmu_enter_standby();
        if (pmu_wake_early >= 0) {
            pmu_wake(s, pmu_wake_early);
        }
    }
    pmu_wake_early = -1;
}
"""),
            ("""    Nano7PmuState *s = opaque;

    if (s->regs[0x05] != s->ext_power) {
""", """    Nano7PmuState *s = opaque;

    if (pmu_waking) {                   /* the PMU never lost its power */
        pmu_waking = false;
        memcpy(s->regs, pmu_kept, sizeof(pmu_kept));
        nano7_ui_set_display((s->regs[0x10] & 8) != 0);
        pmu_backlight(s);
        return 0;
    }
    pmu_standby = false;
    /* a state saved in standby, or stuck there before it was modelled */
    pmu_standby_arm(300);
    if (s->regs[0x05] != s->ext_power) {
"""),
            ("""static uint8_t pmu_kept[256];
""", """static uint8_t pmu_kept[256];
static int64_t pmu_kept_rtc;        /* the counter, not its base */
"""),
            ("""    memcpy(pmu_kept, s->regs, sizeof(pmu_kept));
}
""", """    memcpy(pmu_kept, s->regs, sizeof(pmu_kept));
    pmu_kept_rtc = s->rtc_base + (nano7_now_ns() +
                                  qemu_clock_get_ns(QEMU_CLOCK_HOST) -
                                  pmu_standby_ns) / NANOSECONDS_PER_SECOND;
}
"""),
            ("""    s->power_timer = timer_new_ms(QEMU_CLOCK_REALTIME, pmu_power_changed, s);
""", """    s->power_timer = timer_new_ms(QEMU_CLOCK_REALTIME, pmu_power_changed, s);
    pmu_standby_timer = timer_new_ms(QEMU_CLOCK_REALTIME, pmu_standby_due, s);
"""),
        ]),
        ('ui', [
            ("""    UI_POWERON,
""", """    UI_POWERON, UI_STANDBY, UI_WAKE,
"""),
            ("""static void ui_poweron_load(void);
static void ui_bh""", """static void ui_poweron_load(bool wake);
static void ui_bh"""),
            ("""    case UI_POWERON:
        ui_poweron_load();
        break;
""", """    case UI_POWERON:
        ui_poweron_load(false);
        break;
    case UI_STANDBY:
        vm_stop(RUN_STATE_SUSPENDED);   /* this state still takes keys */
        break;
    case UI_WAKE:
        ui_poweron_load(true);
        break;
"""),
            ("""static void ui_poweron_load(void)
{
    bool running = runstate_is_running();
""", """void nano7_ui_standby(void);            /* nano7_pmu.c */
bool nano7_ui_standby_wake(void);
void nano7_pmu_standby_resumed(void);

void nano7_ui_standby(void)
{
    ui_request(UI_STANDBY);
}

bool nano7_ui_standby_wake(void)
{
    if (!ui || !ui_po_data) {
        fprintf(stderr, "[nano7-ui] standby: no power-on device state\\n");
        return false;
    }
    ui_request(UI_WAKE);
    return true;
}

static void ui_poweron_load(bool wake)
{
    bool running = wake || runstate_is_running();
"""),
            ("""    nano7_clock_after_load(delta);
    /* nano7_guest""", """    /* the capture ran with the clock enabled, so the stream holds its raw
     * offset: the devices' deadlines count from the time it showed */
    nano7_clock_after_load(v_before - ui_po_virt);
    if (wake) {
        nano7_pmu_standby_resumed();
    }
    /* nano7_guest"""),
            ("""    fprintf(stderr, "[nano7-ui] guest reboot: devices and CPU at power-on, "
            "RAM and NAND kept (%.0f ms)\\n",
""", """    fprintf(stderr, "[nano7-ui] %s: devices and CPU at power-on, "
            "RAM and NAND kept (%.0f ms)\\n",
            wake ? "wake from standby" : "guest reboot",
"""),
            ("""static size_t ui_po_len;
""", """static size_t ui_po_len;
static int64_t ui_po_virt;          /* virtual time at the capture */
"""),
            ("""    global_state_store_running();   /* its run state, as a save has */
    ret = qemu_save""", """    global_state_store_running();   /* its run state, as a save has */
    ui_po_virt = qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL);
    ret = qemu_save"""),
        ]),
    ]:
        p = tree / f'hw/arm/nano7_{device}.c'
        s = p.read_text()
        if 'nano7_ui_standby' in s:
            print(f'already hooked: {p.name} (standby)')
            continue
        for old, new in pairs:
            if s.count(old) != 1:
                sys.exit(f'{p}: standby anchor not found once: {old[:60]}')
            s = s.replace(old, new)
        p.write_text(s)
        print(f'hooked: {p.name} (standby)')

edit_standby()

# A pushed panel frame should not have to wait for the VNC idle backoff.
# Only reschedule the normal refresh, which still respects the client's
# outstanding request, encoding, output queue and display lock.
def edit_panel_refresh():
    for rel, old, new in [
        ('ui/vnc.c', """    vnc_set_area_dirty(s->dirty, vd, x, y, w, h);
""", """    vnc_set_area_dirty(s->dirty, vd, x, y, w, h);
    if (!QTAILQ_EMPTY(&vd->clients) && dcl->ds && !nano7_panel_old()) {
        update_displaychangelistener(dcl, 1);
    }
"""),
        ('hw/arm/nano7_ui.c', """    for (y = 0; y < lh * ui->zoom; y++) {
        uint32_t *row = ui->out + y * w;
""", """    /* Native 1:1 VNC surface. The HUD, if any, was drawn above. */
    if (!ui->rot && ui->zoom == 1 && ui->frame && !nano7_panel_old()) {
        memcpy(ui->out, ui->frame, (size_t)w * lh * sizeof(*ui->out));
        dpy_gfx_update_full(ui->con);
        return;
    }
    for (y = 0; y < lh * ui->zoom; y++) {
        uint32_t *row = ui->out + y * w;
"""),
    ]:
        p = tree / rel
        s = p.read_text()
        if new in s or 'nano7_lcd_shown_rows' in s:     # edit_panel_rows
            continue
        if s.count(old) != 1:
            sys.exit(f'{p}: panel refresh anchor not found')
        # Use one shared option, set once before the machine starts.
        decl = '#include "qemu/osdep.h"'
        if s.count(decl) != 1:
            sys.exit(f'{p}: missing osdep header')
        p.write_text(s.replace(decl, decl + '\nbool nano7_panel_old(void);')
                      .replace(old, new))
        print(f'hooked: {rel} (panel refresh)')

edit_panel_refresh()

# Raw updates for a 32-bit little-endian client (the app): convert a row at a
# time instead of calling two functions per pixel, and compare the 16-pixel
# cells without libc's memcmp (byte by byte on iOS 5). A full 240 x 432 frame
# took ~10 ms from the panel to the socket on the touch 4. The update
# statistics only serve lossy tight encoding, which no client here asks for.
def edit_vnc_raw():
    p = tree / 'ui/vnc.c'
    s = p.read_text()
    if 'nano7_cell_same' in s:
        print('already hooked: vnc.c (raw rows)')
        return
    for old, new in [
        ("""        n = size >> 2;
        for (i = 0; i < n; i++) {
            vnc_convert_pixel(vs, buf, pixels[i]);
""", """        n = size >> 2;
        if (vs->client_pf.bytes_per_pixel == 4 && !vs->client_be &&
            vs->client_pf.rbits == 8 && vs->client_pf.gbits == 8 &&
            vs->client_pf.bbits == 8 && vs->client_pf.rshift == 0 &&
            vs->client_pf.gshift == 8 && vs->client_pf.bshift == 16 &&
            !(vs->output.offset & 3)) {
            uint32_t *out;

            buffer_reserve(&vs->output, size);
            out = (uint32_t *)buffer_end(&vs->output);
            for (i = 0; i < n; i++) {
                uint32_t v = pixels[i];

                out[i] = (v >> 16 & 0xff) | (v & 0xff00) | (v & 0xff) << 16;
            }
            vs->output.offset += size;
            return;
        }
        for (i = 0; i < n; i++) {
            vnc_convert_pixel(vs, buf, pixels[i]);
"""),
        ("""static int vnc_refresh_server_surface(VncDisplay *vd)
{
""", """static bool nano7_cell_same(const uint8_t *a, const uint8_t *b, int n)
{
    const uint32_t *x = (const uint32_t *)a, *y = (const uint32_t *)b;
    uint32_t d = 0;
    int i;

    if (n != 64) {
        return !memcmp(a, b, n);
    }
    for (i = 0; i < 16; i++) {
        d |= x[i] ^ y[i];
    }
    return !d;
}

static int vnc_refresh_server_surface(VncDisplay *vd)
{
"""),
        ("            if (memcmp(server_ptr, guest_ptr, _cmp_bytes) == 0) {\n",
         "            if (nano7_cell_same(server_ptr, guest_ptr, _cmp_bytes)) {\n"),
        ("""    vd->non_adaptive = qemu_opt_get_bool(opts, "non-adaptive", false);""",
         """    vd->non_adaptive = qemu_opt_get_bool(opts, "non-adaptive", true);"""),
    ]:
        if s.count(old) != 1:
            sys.exit(f'{p}: raw-row anchor not found once: {old[:60]}')
        s = s.replace(old, new)
    p.write_text(s)
    print('hooked: vnc.c (raw rows)')

edit_vnc_raw()

# Leave at once after the save on exit. With the app's VNC client connected
# the rest of QEMU's teardown never ended (stuck in monitor_cleanup), so the
# app killed QEMU 30 s later, and coming back to the app waited for that. The
# slot is complete at this point and nothing after it is kept.
def edit_ui_exit_now():
    p = tree / 'hw/arm/nano7_ui.c'
    s = p.read_text()
    if 'leaving without QEMU' in s:
        print('already hooked: hw/arm/nano7_ui.c (leave after the save)')
        return
    pairs = [
        ('                    "previous slot0 stays\\n");\n'
         '            return;\n'
         '        }\n'
         '        ui_save_state("slot0");\n',
         '                    "previous slot0 stays\\n");\n'
         '        } else {\n'
         '            ui_save_state("slot0");\n'
         '        }\n'
         '        /* leaving without QEMU\'s teardown: it can hang */\n'
         '        fflush(NULL);\n'
         '        _exit(0);\n'),
    ]
    for old, new in pairs:
        if s.count(old) != 1:
            sys.exit(f'nano7_ui.c (leave after the save): expected exactly one match for:\n{old}')
        s = s.replace(old, new)
    p.write_text(s)
    print('hooked: hw/arm/nano7_ui.c (leave after the save)')

edit_ui_exit_now()

# A save never touches the slot until it is complete: it is written to
# <slot>.new, flushed, and swapped in by renames (<slot> -> <slot>.old,
# <slot>.new -> <slot>). QEMU can be killed or the device can restart at any
# point. <slot>.old without <slot> means that it stopped between the two
# renames, with a complete <slot>.new: the next load finishes the swap. (The
# app's qemu-native.sh leaves such a slot alone too.) After a load that
# failed, the save on exit is skipped, so that it does not replace the slot.
def edit_ui_atomic():
    p = tree / 'hw/arm/nano7_ui.c'
    s = p.read_text()
    if 'ui_slot_commit' in s:
        print('already hooked: hw/arm/nano7_ui.c (atomic save)')
        return
    helpers = r"""static bool ui_load_failed;     /* the last load left no usable machine */

static void ui_slot_remove(const char *dir)
{
    GDir *d = g_dir_open(dir, 0, NULL);
    const char *name;

    if (!d) {
        return;
    }
    while ((name = g_dir_read_name(d))) {
        g_autofree char *f = g_build_filename(dir, name, NULL);

        unlink(f);
    }
    g_dir_close(d);
    rmdir(dir);
}

static bool ui_sync_path(const char *path)
{
    int fd = open(path, O_RDONLY);
    bool ok;

    if (fd < 0) {
        return false;
    }
#ifdef F_FULLFSYNC
    ok = fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0;
#else
    ok = fsync(fd) == 0;
#endif
    close(fd);
    return ok;
}

/* <slot>.new is complete: put it in the slot's place */
static bool ui_slot_commit(const char *dir)
{
    g_autofree char *fresh = g_strconcat(dir, ".new", NULL);
    g_autofree char *old = g_strconcat(dir, ".old", NULL);
    GDir *d = g_dir_open(fresh, 0, NULL);
    const char *name;
    bool ok = d != NULL;

    while (ok && (name = g_dir_read_name(d))) {
        g_autofree char *f = g_build_filename(fresh, name, NULL);

        ok = ui_sync_path(f);
    }
    if (d) {
        g_dir_close(d);
    }
    if (!ok) {
        return false;
    }
    ui_slot_remove(old);
    if (rename(dir, old) < 0 && errno != ENOENT) {
        return false;
    }
    if (rename(fresh, dir) < 0) {
        rename(old, dir);
        return false;
    }
    ui_slot_remove(old);
    return true;
}

/* finish a swap that stopped between its two renames */
static void ui_slot_recover(const char *dir)
{
    g_autofree char *fresh = g_strconcat(dir, ".new", NULL);
    g_autofree char *old = g_strconcat(dir, ".old", NULL);

    if (!g_file_test(dir, G_FILE_TEST_EXISTS) &&
        g_file_test(old, G_FILE_TEST_EXISTS)) {
        bool ok = rename(fresh, dir) == 0 || rename(old, dir) == 0;

        fprintf(stderr, "[nano7-ui] %s: interrupted save %s\n", dir,
                ok ? "finished" : "NOT recovered");
    }
}

static bool ui_save_state(const char *slot)
{
    g_autofree char *final = ui_slot_dir(slot);
    g_autofree char *dir = g_strconcat(final, ".new", NULL);
"""
    pairs = [
        ('static bool ui_save_state(const char *slot)\n{\n'
         '    g_autofree char *dir = ui_slot_dir(slot);\n', helpers),
        ('    if (g_mkdir_with_parents(dir, 0755) < 0) {\n'
         '        fprintf(stderr, "[nano7-ui] cannot create %s\\n", dir);\n'
         '        return false;\n    }\n    vm_stop(RUN_STATE_SAVE_VM);\n',
         '    ui_slot_recover(final);     /* first: this may need <slot>.new */\n'
         '    ui_slot_remove(dir);        /* the rest of a save cut short */\n'
         '    if (g_mkdir_with_parents(dir, 0755) < 0) {\n'
         '        fprintf(stderr, "[nano7-ui] cannot create %s\\n", dir);\n'
         '        return false;\n    }\n    vm_stop(RUN_STATE_SAVE_VM);\n'),
        ('        nano7_nrun_save_cp15(dir);\n',
         '        ok = nano7_nrun_save_cp15(dir);\n'),
        ('        ok = ok && nano7_fmc_store_save(nand);\n    }\n',
         '        ok = ok && nano7_fmc_store_save(nand);\n    }\n'
         '    ok = ok && ui_slot_commit(final);\n'
         '    if (!ok) {\n'
         '        ui_slot_remove(dir);    /* the slot stays as it was */\n'
         '    }\n'),
        ('"quitting with the VM stopped\\n", slot, dir,',
         '"quitting with the VM stopped\\n", slot, final,'),
        ('(%.0f ms)\\n", slot,\n            dir, ok',
         '(%.0f ms)\\n", slot,\n            final, ok'),
        ('    if (!g_file_test(dev, G_FILE_TEST_EXISTS)) {\n'
         '        fprintf(stderr, "[nano7-ui] no saved state',
         '    ui_slot_recover(dir);\n'
         '    if (!g_file_test(dev, G_FILE_TEST_EXISTS)) {\n'
         '        fprintf(stderr, "[nano7-ui] no saved state'),
        ('    fprintf(stderr, "[nano7-ui] load state \'%s\' <- %s',
         '    ui_load_failed = !ok;\n'
         '    fprintf(stderr, "[nano7-ui] load state \'%s\' <- %s'),
        ('                    "previous slot0 stays\\n");\n'
         '        } else {\n',
         '                    "previous slot0 stays\\n");\n'
         '        } else if (ui_load_failed) {\n'
         '            fprintf(stderr, "[nano7-ui] not saving slot0 on exit: it "\n'
         '                    "failed to load\\n");\n'
         '        } else {\n'),
    ]
    for old, new in pairs:
        if s.count(old) != 1:
            sys.exit(f'nano7_ui.c (atomic save): expected exactly one match for:\n{old}')
        s = s.replace(old, new)
    p.write_text(s)
    print('hooked: hw/arm/nano7_ui.c (atomic save)')

edit_ui_atomic()

# A DMA pass to the audio FIFO in one call instead of one call through the
# memory API per sample (4 KB every 23 ms, 1.6 ms each on the touch 4).
def edit_dma_audio():
    p = tree / 'hw/arm/nano7_dma.c'
    s = p.read_text()
    if 'nano7_i2s_tx' in s:
        print('already hooked: hw/arm/nano7_dma.c (audio)')
        return
    for old, new in [
        ("""            if (sp && len == (hwaddr)n * esz) {
                RCU_READ_LOCK_GUARD();
""", """            if (sp && len == (hwaddr)n * esz && esz == 2 &&
                nano7_i2s_tx(dst, sp, len)) {
                done = true;
            } else if (sp && len == (hwaddr)n * esz) {
                RCU_READ_LOCK_GUARD();
"""),
        ('#include "nano7_dma.h"\n', '#include "nano7_dma.h"\n#include "nano7_i2s.h"\n'),
    ]:
        if s.count(old) != 1:
            sys.exit(f'{p}: audio anchor not found once: {old[:60]}')
        s = s.replace(old, new)
    p.write_text(s)
    print('hooked: hw/arm/nano7_dma.c (audio)')

edit_dma_audio()

# Pass on only the rows the LCD model saw change (nano7_lcd_shown_rows). Any
# other redraw (display off, rotation, HUD, another frame buffer) is a full
# one.
def edit_panel_rows():
    p = tree / 'hw/arm/nano7_ui.c'
    s = p.read_text()
    if 'nano7_lcd_shown_rows' in s:
        print('already hooked: hw/arm/nano7_ui.c (panel rows)')
        return
    for old, new in [
        ("""static void ui_render_panel(void)
{
""", """static bool ui_from_lcd;                /* ui_render() is for a new LCD frame */

static void ui_render_panel(void)
{
    static const uint32_t *last;        /* the frame ui->out holds */
"""),
        ("""        memcpy(ui->out, ui->frame, (size_t)w * lh * sizeof(*ui->out));
        dpy_gfx_update_full(ui->con);
        return;
    }
""", """        unsigned y0 = 0, y1 = lh;

        if (ui_from_lcd && !hh && last == ui->frame) {
            nano7_lcd_shown_rows(&y0, &y1);
        }
        last = ui->frame;
        memcpy(ui->out + y0 * w, ui->frame + y0 * w,
               (size_t)w * (y1 - y0) * sizeof(*ui->out));
        dpy_gfx_update(ui->con, 0, y0, w, hh ? h - y0 : y1 - y0);
        return;
    }
    last = NULL;
"""),
        ("""        g_free(old);
    }
    if (hh) {
        g_autofree uint32_t *strip = g_new(uint32_t, lw * hh);
""", """        g_free(old);
        last = NULL;
    }
    if (hh) {
        g_autofree uint32_t *strip = g_new(uint32_t, lw * hh);
"""),
        ("""        nano7_hud_lcd_frame();
        ui_render();
""", """        nano7_hud_lcd_frame();
        ui_from_lcd = true;
        ui_render();
        ui_from_lcd = false;
"""),
    ]:
        if s.count(old) != 1:
            sys.exit(f'{p}: panel rows anchor not found once: {old[:60]}')
        s = s.replace(old, new)
    p.write_text(s)
    print('hooked: hw/arm/nano7_ui.c (panel rows)')

edit_panel_rows()

# The OS counts its 1000 Hz scheduler ticks: sleeps, timeouts. On the touch 4
# the interrupt is often late by more than a period (a render, a commit, a
# long critical section), and the model dropped those ticks, as a device that
# was that slow would: a third of them during an animation, so every sleep
# took half as long again. Give them to the guest one by one as it takes the
# earlier ones, as KVM does for the PIT ("reinject"); at most 0.5 s' worth.
# NANO7_TICKS_LOST=1: drop them as before.
def edit_timer_owed():
    p = tree / 'hw/arm/nano7_timer.c'
    s = p.read_text()
    if 'NANO7_TICKS_LOST' in s:
        print('already hooked: hw/arm/nano7_timer.c (owed ticks)')
        return
    for old, new in [
        ("""    uint64_t expiries;
} Nano7TimerChan;
""", """    uint64_t expiries;
    unsigned owed;          /* A..D: periods the guest has not seen yet */
    uint64_t late;
} Nano7TimerChan;
"""),
        ("""static void tmr_expire(void *opaque)
{
""", """static unsigned tmr_owed_max(Nano7TimerChan *c)
{
    static int lost = -1;

    if (lost < 0) {
        const char *e = getenv("NANO7_TICKS_LOST");

        lost = e && atoi(e);
    }
    return lost || c->n >= 4 ? 0 : 500000000 / tmr_period_ns(c);
}

static void tmr_expire(void *opaque)
{
"""),
        ("""    if (c->n < 4) {
        c->con |= en << 16;
    } else {
""", """    if (c->n < 4) {
        int64_t now = nano7_now_ns(), p = tmr_period_ns(c);
        unsigned max = tmr_owed_max(c);

        if (max && en) {
            int64_t n = now > c->start_ns + p ? (now - c->start_ns) / p - 1 : 0;

            c->start_ns += n * p;
            n += (c->con & en << 16) != 0;      /* the last one is not taken */
            c->late += n;
            c->owed = MIN(c->owed + n, max);
        }
        c->con |= en << 16;
    } else {
"""),
        ("""            c->con = (v & ~0x70000u) | (c->con & 0x70000u & ~v);
""", """            uint32_t en = (v >> 12) & 7;

            c->con = (v & ~0x70000u) | (c->con & 0x70000u & ~v);
            if (c->owed && en && (c->cmd & 1) && !(c->con & 0x70000)) {
                c->owed--;
                c->con |= en << 16;
            }
"""),
        ("""        if (c->cmd & 1) {
            nano7_timer_mod(""", """        c->owed = 0;
        if (c->cmd & 1) {
            nano7_timer_mod("""),
    ]:
        if s.count(old) != 1:
            sys.exit(f'{p}: owed ticks anchor not found once: {old[:60]}')
        s = s.replace(old, new)
    p.write_text(s)
    print('hooked: hw/arm/nano7_timer.c (owed ticks)')

edit_timer_owed()

# Timers on the touch 4 (iOS 5.1, one core), measured there:
#  - every timed wait (select, a condition, mach_wait_until, setitimer) ends
#    an eighth later than asked: the kernel moves timers together. Ask for
#    8/9 of it (nano7_wait_ns);
#  - a turn of the main loop costs 70 us besides the callbacks, most of it in
#    GLib, 800 times a second: when nothing but a timer was due, run it and
#    sleep again (os_host_main_loop_wait);
#  - a timer armed by the main loop itself woke it once more for nothing
#    (qemu_timer_notify_cb);
#  - a halted vCPU waited for the main loop to run the timer, to finish its
#    turn and to sleep again, 0.17 ms each time: it now runs the guest's
#    device timers itself (rr_wait_io_event), and the main loop leaves it
#    those for a moment (timerlist_deadline_ns).
# NANO7_IDLE_OLD=1: the main loop does it all, as before.
def edit_idle_timers():
    def sub(f, done, reps):
        p = tree / f
        s = p.read_text()
        if done in s:
            print(f'already hooked: {f} (idle timers)')
            return
        for old, new in reps:
            if s.count(old) != 1:
                sys.exit(f'{p}: idle timers anchor not found once: {old[:70]}')
            s = s.replace(old, new)
        p.write_text(s)
        print(f'hooked: {f} (idle timers)')

    sub('include/qemu/timer.h', 'NANO7_TIMER_VCPU', [
        ("""#define QEMU_TIMER_ATTR_ALL      0xffffffff
""", """#define QEMU_TIMER_ATTR_ALL      0xffffffff
#ifndef NANO7_TIMER_VCPU
#define NANO7_TIMER_VCPU         ((int)BIT(8))  /* see nano7_clock.h */
#endif

/* nano7: a halted vCPU thread runs such timers itself (BQL held) */
bool nano7_idle_old(void);
int64_t nano7_wait_ns(int64_t ns);
int64_t nano7_vcpu_timer_wait(void);
void nano7_vcpu_timer_done(void);
void nano7_vcpu_run_timers(void);
"""),
    ])
    sub('util/qemu-timer.c', 'nano7_wait_ns', [
        ("""int64_t timerlist_deadline_ns(QEMUTimerList *timer_list)
{
    int64_t delta;
""", """/* the expiry time of the timer that the halted vCPU waits for, or -1 */
static int64_t nano7_vcpu_serves = -1;

#define NANO7_BACKUP_NS 300000  /* the main loop's delay behind it */

bool nano7_idle_old(void)
{
    static int old = -1;

    if (old < 0) {
        const char *e = getenv("NANO7_IDLE_OLD");
        old = e && atoi(e) != 0;
    }
    return old;
}

/* how long to ask for so that a wait of ns ends in time on iOS 5 */
int64_t nano7_wait_ns(int64_t ns)
{
    return ns > 50000 ? (ns - 50000) * 8 / 9 : 0;
}

/* ns until the first timer, if that is one for the vCPU; else -1 */
int64_t nano7_vcpu_timer_wait(void)
{
    QEMUTimerList *tl = main_loop_tlg.tl[QEMU_CLOCK_VIRTUAL];
    int64_t at = -1, now;

    if (nano7_idle_old() || !tl->clock->enabled) {
        return -1;
    }
    WITH_QEMU_LOCK_GUARD(&tl->active_timers_lock) {
        if (tl->active_timers &&
            (tl->active_timers->attributes & NANO7_TIMER_VCPU)) {
            at = tl->active_timers->expire_time;
        }
    }
    if (at < 0) {
        return -1;
    }
    nano7_vcpu_serves = at;
    now = qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL);
    return at > now ? at - now : 0;
}

void nano7_vcpu_timer_done(void)
{
    nano7_vcpu_serves = -1;
}

void nano7_vcpu_run_timers(void)
{
    QEMUTimerList *tl = main_loop_tlg.tl[QEMU_CLOCK_VIRTUAL];
    int64_t now = qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL);
    QEMUTimer *ts;

    for (;;) {
        qemu_mutex_lock(&tl->active_timers_lock);
        ts = tl->active_timers;
        if (!ts || ts->expire_time > now ||
            !(ts->attributes & NANO7_TIMER_VCPU)) {
            qemu_mutex_unlock(&tl->active_timers_lock);
            return;
        }
        tl->active_timers = ts->next;
        ts->next = NULL;
        ts->expire_time = -1;
        qemu_mutex_unlock(&tl->active_timers_lock);
        ts->cb(ts->opaque);
    }
}

int64_t timerlist_deadline_ns(QEMUTimerList *timer_list)
{
    int64_t delta;
"""),
        ("""    delta = expire_time - qemu_clock_get_ns(timer_list->clock->type);

    if (delta <= 0) {
        return 0;
    }

    return delta;
}
""", """    delta = expire_time - qemu_clock_get_ns(timer_list->clock->type);
    if (expire_time == nano7_vcpu_serves &&
        timer_list == main_loop_tlg.tl[QEMU_CLOCK_VIRTUAL]) {
        delta += NANO7_BACKUP_NS;
    }

    if (delta <= 0) {
        return 0;
    }

    return delta;
}
"""),
        ("""    if (!use_ms && timeout >= 0 && timeout < 10 * SCALE_MS) {
""", """    if (!use_ms && timeout >= 0 &&
        timeout < (nano7_idle_old() ? 10 : 900) * SCALE_MS) {
"""),
        ("""            .tv_usec = (timeout + SCALE_US - 1) / SCALE_US,
""", """            .tv_usec = nano7_idle_old() ? (timeout + SCALE_US - 1) / SCALE_US :
                       nano7_wait_ns(timeout) / SCALE_US,
"""),
    ])
    sub('util/main-loop.c', 'nano7_nonblocking', [
        ("""static int os_host_main_loop_wait(int64_t timeout)
{
    GMainContext *context = g_main_context_default();
    int ret;

    g_main_context_acquire(context);

    glib_pollfds_fill(&timeout);

    qemu_mutex_unlock_iothread();
    replay_mutex_unlock();

    ret = qemu_poll_ns((GPollFD *)gpollfds->data, gpollfds->len, timeout);

    replay_mutex_lock();
    qemu_mutex_lock_iothread();

    glib_pollfds_poll();
""", """static bool nano7_nonblocking;

static int os_host_main_loop_wait(int64_t timeout)
{
    GMainContext *context = g_main_context_default();
    int ret;
    int64_t glib_ns = -1, glib_at;

    g_main_context_acquire(context);

    glib_pollfds_fill(&glib_ns);
    glib_at = glib_ns < 0 ? INT64_MAX : get_clock() + glib_ns;
    timeout = qemu_soonest_timeout(timeout, glib_ns);

    for (;;) {
        qemu_mutex_unlock_iothread();
        replay_mutex_unlock();

        ret = qemu_poll_ns((GPollFD *)gpollfds->data, gpollfds->len, timeout);

        replay_mutex_lock();
        qemu_mutex_lock_iothread();

        /* Only a timer: run it and sleep again. Whatever needs the whole
         * turn (a bottom half, a request to stop) signals a descriptor. */
        if (ret || nano7_nonblocking || nano7_idle_old() ||
            (glib_at != INT64_MAX && glib_at <= get_clock())) {
            break;
        }
        qemu_clock_run_all_timers();
        timeout = timerlistgroup_deadline_ns(&main_loop_tlg);
        if (glib_at != INT64_MAX) {
            timeout = qemu_soonest_timeout(timeout,
                                           MAX(glib_at - get_clock(), 0));
        }
    }

    glib_pollfds_poll();
"""),
        ("""    if (nonblocking) {
        mlpoll.timeout = 0;
    }
""", """    if (nonblocking) {
        mlpoll.timeout = 0;
    }
    nano7_nonblocking = nonblocking;
    nano7_main_loop_thread = pthread_self();
"""),
        ("""void qemu_notify_event(void)
{
""", """static pthread_t nano7_main_loop_thread;

/* the main loop looks at its timers again anyway before it sleeps */
bool nano7_in_main_loop(void);
bool nano7_in_main_loop(void)
{
    return nano7_main_loop_thread &&
           pthread_equal(pthread_self(), nano7_main_loop_thread);
}

void qemu_notify_event(void)
{
"""),
    ])
    sub('system/cpu-timers.c', 'nano7_in_main_loop', [
        ("""void qemu_timer_notify_cb(void *opaque, QEMUClockType type)
{
    if (!icount_enabled() || type != QEMU_CLOCK_VIRTUAL) {
""", """bool nano7_in_main_loop(void);

void qemu_timer_notify_cb(void *opaque, QEMUClockType type)
{
    if (nano7_in_main_loop() && !nano7_idle_old()) {
        return;
    }
    if (!icount_enabled() || type != QEMU_CLOCK_VIRTUAL) {
"""),
    ])
    sub('system/cpus.c', 'nano7_cond_wait_ns', [
        ("""void qemu_cond_timedwait_iothread(QemuCond *cond, int ms)
{
""", """/* the C library's absolute waits read the time of day first */
void nano7_cond_wait_ns(QemuCond *cond, int64_t ns);
void nano7_cond_wait_ns(QemuCond *cond, int64_t ns)
{
#ifdef __APPLE__
    struct timespec ts = { ns / 1000000000, ns % 1000000000 };

    pthread_cond_timedwait_relative_np(&cond->cond, &qemu_global_mutex.lock,
                                       &ts);
#else
    qemu_cond_timedwait(cond, &qemu_global_mutex, ns / 1000000 + 1);
#endif
}

void qemu_cond_timedwait_iothread(QemuCond *cond, int ms)
{
"""),
    ])
    sub('accel/tcg/tcg-accel-ops-rr.c', 'nano7_cond_wait_ns', [
        ("""static void rr_wait_io_event(void)
{
""", """void nano7_cond_wait_ns(QemuCond *cond, int64_t ns);        /* cpus.c */

/* The guest is idle: wait for work, running its device timers on the way. */
static void nano7_halt_wait(void)
{
    int64_t ns = nano7_vcpu_timer_wait();

    if (ns < 0) {
        qemu_cond_wait_iothread(first_cpu->halt_cond);
    } else if (ns == 0) {
        nano7_vcpu_run_timers();
    } else if (ns < 60000) {            /* less than a sleep takes */
        int64_t end = get_clock() + ns;

        qemu_mutex_unlock_iothread();
        while (get_clock() < end) {
        }
        qemu_mutex_lock_iothread();
    } else {
        nano7_cond_wait_ns(first_cpu->halt_cond, nano7_wait_ns(ns));
    }
    nano7_vcpu_timer_done();
}

static void rr_wait_io_event(void)
{
"""),
        ("""        qemu_cond_wait_iothread(first_cpu->halt_cond);
    }
    if (t0) {
""", """        nano7_halt_wait();
    }
    if (t0) {
"""),
    ])
    for f, t in (('timer', 's->ch[n].timer'), ('dma', 's->ch[n].timer'),
                 ('mbx', 's->ta_timer'), ('mbx', 's->job_timer')):
        sub(f'hw/arm/nano7_{f}.c', f'nano7_clock_vcpu({t})', [
            (f'nano7_clock_track({t}, true);',
             f'nano7_clock_track(nano7_clock_vcpu({t}), true);'),
        ])

edit_idle_timers()

# Reading the clock: QEMU's get_clock went through a clock_gettime made from
# mach_absolute_time, with mach_timebase_info (a call into the kernel) and
# three 64-bit divisions each time, several times what the clock itself
# costs. The device models read it thousands of times a second. Same
# origin, same value; the A4 counts at 24 MHz (125/3 ns).
def edit_fast_clock():
    p = tree / 'include/qemu/timer.h'
    s = p.read_text()
    if 'nano7_mach_ns' in s:
        print('already hooked: timer.h (clock)')
    else:
        old = """static inline int64_t get_clock(void)
{
    if (use_rt_clock) {
"""
        if s.count(old) != 1:
            sys.exit(f'{p}: clock anchor not found once')
        p.write_text(s.replace(old, """#if defined(__APPLE__) && defined(__arm__)
int64_t nano7_mach_ns(void);
#endif

static inline int64_t get_clock(void)
{
#if defined(__APPLE__) && defined(__arm__)
    return nano7_mach_ns();
#endif
    if (use_rt_clock) {
"""))
        print('hooked: timer.h (clock)')
    p = tree / 'util/qemu-timer-common.c'
    s = p.read_text()
    if 'nano7_mach_ns' in s:
        print('already hooked: qemu-timer-common.c (clock)')
        return
    old = """#include <mach/mach_time.h>
"""
    if s.count(old) != 1:
        sys.exit(f'{p}: clock anchor not found once')
    p.write_text(s.replace(old, old + """
/* the high word of a 64 x 64 bit product */
static inline uint64_t nano7_mulh(uint64_t a, uint64_t b)
{
    uint32_t al = a, ah = a >> 32, bl = b, bh = b >> 32;
    uint64_t m = (uint64_t)ah * bl + ((uint64_t)al * bl >> 32);
    uint64_t n = (uint64_t)al * bh + (uint32_t)m;

    return (uint64_t)ah * bh + (m >> 32) + (n >> 32);
}

int64_t nano7_mach_ns(void)
{
    static mach_timebase_info_data_t info;
    uint64_t t = mach_absolute_time();

    if (unlikely(!info.denom)) {
        mach_timebase_info(&info);
    }
    if (likely(info.numer == 125 && info.denom == 3)) {
        /* t * 125 / 3 = 41 t + 2 t / 3 */
        return t * 41 + (nano7_mulh(2 * t, 0xaaaaaaaaaaaaaaabull) >> 1);
    }
    return muldiv64(t, info.numer, info.denom);
}
"""))
    print('hooked: qemu-timer-common.c (clock)')

edit_fast_clock()

# Soft timers (M. Aron, P. Druschel, "Soft timers: efficient microsecond
# software timer support for network processing", SOSP 1999). While the
# guest runs natively its vCPU thread is in C code 6000 to 16000 times a
# second anyway. It looks at the clock there (nano7_vcpu_poll, called by
# nano7_nrun.c) and runs the device timers that are due, first of all the
# guest's 1000 Hz tick. Each of those had meant a turn of the main loop: two
# thread switches, a select, a fight for the lock, often a kick, 0.25 ms in
# all. The main loop is now only the backup, 10 ms behind such a timer; and
# whoever arms a timer wakes it only if it sleeps too long for that timer.
# NANO7_SOFT_OLD=1 (or NANO7_IDLE_OLD=1): the main loop runs them on time.
def edit_soft_timers():
    def sub(f, done, reps):
        p = tree / f
        s = p.read_text()
        if done in s:
            print(f'already hooked: {f} (soft timers)')
            return
        for old, new in reps:
            if s.count(old) != 1:
                sys.exit(f'{p}: soft timers anchor not found once: {old[:70]}')
            s = s.replace(old, new)
        p.write_text(s)
        print(f'hooked: {f} (soft timers)')

    sub('include/qemu/timer.h', 'nano7_vcpu_poll', [
        ("""void nano7_vcpu_run_timers(void);
""", """void nano7_vcpu_run_timers(void);
/* the running vCPU thread (BQL not held): run its device timers that are
 * due; ns until the next one; *now: the clock */
int64_t nano7_vcpu_poll(int64_t *now);
extern bool nano7_vcpu_polls;   /* it calls that now */
void nano7_main_sleeps(int64_t ns);     /* -1: for ever, -2: awake */
"""),
    ])
    sub('util/qemu-timer.c', 'nano7_main_wake', [
        ("""#define NANO7_BACKUP_NS 300000  /* the main loop's delay behind it */
""", """#define NANO7_BACKUP_NS 300000  /* the main loop's delay behind it */

/* and behind the vCPU's timers while that thread polls them */
#define NANO7_SOFT_NS   10000000
bool nano7_vcpu_polls;
static int64_t nano7_main_wake = INT64_MIN;     /* when it wakes; INT64_MIN:
                                                 * it is awake (BQL) */

static bool nano7_soft(void)
{
    static int old = -1;

    if (old < 0) {
        const char *e = getenv("NANO7_SOFT_OLD");
        old = (e && atoi(e) != 0) || nano7_idle_old();
    }
    return !old && qatomic_read(&nano7_vcpu_polls);
}

/* when the main loop has to see to a timer */
static int64_t nano7_main_at(QEMUTimer *ts, int64_t at)
{
    if (ts->attributes & NANO7_TIMER_VCPU) {
        at += at == nano7_vcpu_serves ? NANO7_BACKUP_NS :
              nano7_soft() ? NANO7_SOFT_NS : 0;
    }
    return at;
}

void nano7_main_sleeps(int64_t ns)
{
    nano7_main_wake = ns == -2 ? INT64_MIN : ns < 0 ? INT64_MAX :
                      qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL) + ns;
}
"""),
        ("""int64_t timerlist_deadline_ns(QEMUTimerList *timer_list)
{
    int64_t delta;
""", """int64_t nano7_vcpu_poll(int64_t *now)
{
    QEMUTimerList *tl = main_loop_tlg.tl[QEMU_CLOCK_VIRTUAL];

    for (int k = 0; ; k++) {
        /* a hint, read without the list's lock: checked again with it */
        QEMUTimer *ts = qatomic_read(&tl->active_timers);
        int64_t at = ts && nano7_soft() ? ts->expire_time : -1;

        *now = qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL);
        if (at < 0 || !(ts->attributes & NANO7_TIMER_VCPU)) {
            return 1000000;
        }
        if (at > *now) {
            return at - *now;
        }
        if (k) {
            return 0;
        }
        qemu_mutex_lock_iothread();
        nano7_vcpu_run_timers();
        qemu_mutex_unlock_iothread();
    }
}

int64_t timerlist_deadline_ns(QEMUTimerList *timer_list)
{
    int64_t delta;
"""),
        ("""        expire_time = timer_list->active_timers->expire_time;
    }

    delta = expire_time - qemu_clock_get_ns(timer_list->clock->type);
    if (expire_time == nano7_vcpu_serves &&
        timer_list == main_loop_tlg.tl[QEMU_CLOCK_VIRTUAL]) {
        delta += NANO7_BACKUP_NS;
    }
""", """        expire_time = timer_list->active_timers->expire_time;
        if (timer_list == main_loop_tlg.tl[QEMU_CLOCK_VIRTUAL]) {
            /* the vCPU's timers can wait, one behind them maybe not */
            int64_t min = INT64_MAX;

            for (QEMUTimer *ts = timer_list->active_timers;
                 ts && ts->expire_time < min; ts = ts->next) {
                min = MIN(min, nano7_main_at(ts, ts->expire_time));
            }
            expire_time = min;
        }
    }

    delta = expire_time - qemu_clock_get_ns(timer_list->clock->type);
"""),
        ("""static void timerlist_rearm(QEMUTimerList *timer_list)
{
""", """/* a timer was armed: does the main loop have to be told? */
static bool nano7_tell_main(QEMUTimerList *tl, QEMUTimer *ts, int64_t at,
                            bool first)
{
    if (nano7_idle_old() || tl != main_loop_tlg.tl[QEMU_CLOCK_VIRTUAL]) {
        return first;
    }
    return nano7_main_at(ts, at) < nano7_main_wake;
}

static void timerlist_rearm(QEMUTimerList *timer_list)
{
"""),
        ("""    rearm = timer_mod_ns_locked(timer_list, ts, expire_time);
    qemu_mutex_unlock(&timer_list->active_timers_lock);

    if (rearm) {
""", """    rearm = timer_mod_ns_locked(timer_list, ts, expire_time);
    qemu_mutex_unlock(&timer_list->active_timers_lock);

    if (nano7_tell_main(timer_list, ts, expire_time, rearm)) {
"""),
        ("""        } else {
            rearm = false;
        }
    }
    if (rearm) {
""", """            rearm = nano7_tell_main(timer_list, ts, expire_time, rearm);
        } else {
            rearm = false;
        }
    }
    if (rearm) {
"""),
    ])
    sub('util/main-loop.c', 'nano7_main_sleeps', [
        ("""    for (;;) {
        qemu_mutex_unlock_iothread();
        replay_mutex_unlock();

        ret = qemu_poll_ns((GPollFD *)gpollfds->data, gpollfds->len, timeout);

        replay_mutex_lock();
        qemu_mutex_lock_iothread();
""", """    for (;;) {
        nano7_main_sleeps(timeout);
        qemu_mutex_unlock_iothread();
        replay_mutex_unlock();

        ret = qemu_poll_ns((GPollFD *)gpollfds->data, gpollfds->len, timeout);

        replay_mutex_lock();
        qemu_mutex_lock_iothread();
        nano7_main_sleeps(-2);
"""),
    ])

edit_soft_timers()

# The main loop still woke 170 to 290 times a second: for each timer behind
# the first one, which the halted vCPU serves as well when its turn comes; when
# the first one was not one of the vCPU's; as the backup of each of them; and
# when a timer was armed on the way into or out of a halt. Now the halted vCPU
# serves all timers of its kind, the main loop is the backup for all of them,
# NANO7_SOFT_NS late, and it is only told of one that it would run later than
# twice that. A timer that the main loop itself arms for a time when the vCPU
# still sleeps is the main loop's, on time.
def edit_vcpu_timers():
    def sub(f, done, reps):
        p = tree / f
        s = p.read_text()
        if done in s:
            print(f'already hooked: {f} (vCPU timers)')
            return
        for old, new in reps:
            if s.count(old) != 1:
                sys.exit(f'{p}: vCPU timers anchor not found once: {old[:70]}')
            s = s.replace(old, new)
        p.write_text(s)
        print(f'hooked: {f} (vCPU timers)')

    sub('util/qemu-timer.c', 'nano7_vcpu_wakes', [
        ("""/* the expiry time of the timer that the halted vCPU waits for, or -1 */
static int64_t nano7_vcpu_serves = -1;

#define NANO7_BACKUP_NS 300000  /* the main loop's delay behind it */

/* and behind the vCPU's timers while that thread polls them */
#define NANO7_SOFT_NS   10000000
""", """/* when the halted vCPU wakes to run its next timer (BQL); INT64_MIN: it is
 * not halted */
static int64_t nano7_vcpu_wakes = INT64_MIN;

/* how far the main loop is behind the timers that the vCPU runs */
#define NANO7_SOFT_NS   20000000
"""),
        ("""    if (ts->attributes & NANO7_TIMER_VCPU) {
        at += at == nano7_vcpu_serves ? NANO7_BACKUP_NS :
              nano7_soft() ? NANO7_SOFT_NS : 0;
    }
    return at;
""", """    if ((ts->attributes & NANO7_TIMER_VCPU) &&
        (nano7_vcpu_wakes == INT64_MIN ? nano7_soft() : at >= nano7_vcpu_wakes)) {
        at += NANO7_SOFT_NS;
    }
    return at;
"""),
        ("""/* ns until the first timer, if that is one for the vCPU; else -1 */
int64_t nano7_vcpu_timer_wait(void)
{
    QEMUTimerList *tl = main_loop_tlg.tl[QEMU_CLOCK_VIRTUAL];
    int64_t at = -1, now;

    if (nano7_idle_old() || !tl->clock->enabled) {
        return -1;
    }
    WITH_QEMU_LOCK_GUARD(&tl->active_timers_lock) {
        if (tl->active_timers &&
            (tl->active_timers->attributes & NANO7_TIMER_VCPU)) {
            at = tl->active_timers->expire_time;
        }
    }
    if (at < 0) {
        return -1;
    }
    nano7_vcpu_serves = at;
    now = qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL);
    return at > now ? at - now : 0;
}

void nano7_vcpu_timer_done(void)
{
    nano7_vcpu_serves = -1;
}
""", """/* the vCPU's first timer; the list is locked */
static QEMUTimer **nano7_vcpu_first(QEMUTimerList *tl)
{
    QEMUTimer **pt = &tl->active_timers;

    while (*pt && !((*pt)->attributes & NANO7_TIMER_VCPU)) {
        pt = &(*pt)->next;
    }
    return pt;
}

/* the vCPU is about to halt: ns until its first timer, -1 without one */
int64_t nano7_vcpu_timer_wait(void)
{
    QEMUTimerList *tl = main_loop_tlg.tl[QEMU_CLOCK_VIRTUAL];
    int64_t now;

    nano7_vcpu_wakes = INT64_MAX;
    if (nano7_idle_old() || !tl->clock->enabled) {
        return -1;
    }
    WITH_QEMU_LOCK_GUARD(&tl->active_timers_lock) {
        QEMUTimer *ts = *nano7_vcpu_first(tl);

        if (!ts) {
            return -1;
        }
        nano7_vcpu_wakes = ts->expire_time;
    }
    now = qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL);
    return MAX(nano7_vcpu_wakes - now, 0);
}

void nano7_vcpu_timer_done(void)
{
    nano7_vcpu_wakes = INT64_MIN;
}
"""),
        ("""    QEMUTimer *ts;

    for (;;) {
        qemu_mutex_lock(&tl->active_timers_lock);
        ts = tl->active_timers;
        if (!ts || ts->expire_time > now ||
            !(ts->attributes & NANO7_TIMER_VCPU)) {
            qemu_mutex_unlock(&tl->active_timers_lock);
            return;
        }
        tl->active_timers = ts->next;
""", """    QEMUTimer *ts, **pt;

    for (;;) {
        qemu_mutex_lock(&tl->active_timers_lock);
        pt = nano7_vcpu_first(tl);
        ts = *pt;
        if (!ts || ts->expire_time > now) {
            qemu_mutex_unlock(&tl->active_timers_lock);
            return;
        }
        qatomic_set(pt, ts->next);
"""),
        ("""    return nano7_main_at(ts, at) < nano7_main_wake;
""", """    if (nano7_main_at(ts, at) > at) {
        at += 2 * NANO7_SOFT_NS;
    }
    return at < nano7_main_wake;
"""),
    ])

edit_vcpu_timers()

# The app shows the panel from surfaces it shares with this process
# (nano7_sfb.c), so a frame does not go through VNC: the VNC surface is only
# brought up to date, compared and sent when a client asks for the picture.
def edit_shared_fb():
    def sub(f, done, reps):
        p = tree / f
        s = p.read_text()
        if done in s:
            print(f'already hooked: {f} (shared picture)')
            return
        for old, new in reps:
            if s.count(old) != 1:
                sys.exit(f'{p}: shared picture anchor not found once: {old[:70]}')
            s = s.replace(old, new)
        p.write_text(s)
        print(f'hooked: {f} (shared picture)')

    sub('hw/arm/meson.build', 'nano7_sfb.c', [
        ("'nano7_nrun.c'))", "'nano7_nrun.c', 'nano7_sfb.c'))"),
    ])
    sub('hw/arm/nano7_ui.c', 'nano7_sfb.h', [
        ('#include "nano7_nrun.h"\n', '#include "nano7_nrun.h"\n#include "nano7_sfb.h"\n'),
        ("""static bool ui_from_lcd;                /* ui_render() is for a new LCD frame */
""", """static bool ui_from_lcd;                /* ui_render() is for a new LCD frame */
static unsigned ui_stale0, ui_stale1;   /* rows of ui->out to bring up to date */
"""),
        ("""        last = ui->frame;
        memcpy(ui->out + y0 * w, ui->frame + y0 * w,
""", """        last = ui->frame;
        if (nano7_sfb_on()) {
            nano7_sfb_frame(ui->frame, y0, y1);
            if (ui_stale1) {
                y0 = MIN(y0, ui_stale0);
                y1 = MAX(y1, ui_stale1);
            }
            ui_stale0 = y0;
            ui_stale1 = nano7_vnc_wanted() ? 0 : y1;
            if (ui_stale1) {
                return;                 /* ui_gfx_update() copies them */
            }
        }
        memcpy(ui->out + y0 * w, ui->frame + y0 * w,
"""),
        ("""    last = NULL;
    for (y = 0; y < lh * ui->zoom; y++) {
""", """    last = NULL;
    ui_stale1 = 0;
    if (ui->lcd) {
        nano7_sfb_frame(ui->frame, 0, NANO7_LCD_H);
    }
    for (y = 0; y < lh * ui->zoom; y++) {
"""),
        ("""    /* frames are pushed by the LCD model (nano7_ui_frame) */
""", """    /* frames are pushed by the LCD model (nano7_ui_frame), except the rows
     * that no VNC client had asked for */
    unsigned y0 = ui_stale0, y1 = ui_stale1;

    if (y1 && ui->frame) {
        ui_stale1 = 0;
        memcpy(ui->out + y0 * ui->out_w, ui->frame + y0 * ui->out_w,
               (size_t)ui->out_w * (y1 - y0) * sizeof(*ui->out));
        dpy_gfx_update(ui->con, 0, y0, ui->out_w, y1 - y0);
    }
"""),
        ("""    ui = g_new0(Nano7UiState, 1);
""", """    nano7_sfb_init();                   /* done already with nrun */
    ui = g_new0(Nano7UiState, 1);
"""),
    ])
    sub('ui/vnc.c', 'nano7_sfb.h', [
        ("""static int vnc_refresh_server_surface(VncDisplay *vd);
""", """static int vnc_refresh_server_surface(VncDisplay *vd);

#include "hw/arm/nano7_sfb.h"

bool nano7_vnc_wanted(void)
{
    VncDisplay *vd;
    VncState *vs;

    QTAILQ_FOREACH(vd, &vnc_displays, next) {
        QTAILQ_FOREACH(vs, &vd->clients, next) {
            if (vs->update != VNC_STATE_UPDATE_NONE || vs->disconnecting) {
                return true;
            }
        }
    }
    return false;
}
"""),
        ("""    graphic_hw_update(vd->dcl.con);

    if (vnc_trylock_display(vd)) {
""", """    if (nano7_sfb_on() && !nano7_vnc_wanted()) {
        update_displaychangelistener(&vd->dcl, VNC_REFRESH_INTERVAL_MAX);
        return;
    }
    graphic_hw_update(vd->dcl.con);

    if (vnc_trylock_display(vd)) {
"""),
        ("""        vnc_set_area_dirty(vs->dirty, vs->vd, x, y, w, h);
        if (vnc_has_feature(vs, VNC_FEATURE_RESIZE_EXT)) {
            vnc_desktop_resize_ext(vs, 0);
        }
    }
}
""", """        vnc_set_area_dirty(vs->dirty, vs->vd, x, y, w, h);
        if (vnc_has_feature(vs, VNC_FEATURE_RESIZE_EXT)) {
            vnc_desktop_resize_ext(vs, 0);
        }
    }
    if (nano7_sfb_on()) {               /* vnc_refresh() may have slept */
        update_displaychangelistener(&vs->vd->dcl, 1);
    }
}
"""),
    ])

edit_shared_fb()

# The picture may only be in the OS's buffer and on the screen yet: whoever
# reads the panel's memory brings it up to date first (nano7_lcd.c).
def edit_late_gram():
    p = tree / 'hw/arm/nano7_ui.c'
    s = p.read_text()
    if 'nano7_lcd_gram' in s:
        print('already hooked: hw/arm/nano7_ui.c (late GRAM)')
        return
    for old, new in [
        ("""        for (y = 0; y < NANO7_LCD_H * z; y++) {
            const uint32_t *src = ui->frame + (y / z) * NANO7_LCD_W;
""", """        nano7_lcd_gram();
        for (y = 0; y < NANO7_LCD_H * z; y++) {
            const uint32_t *src = ui->frame + (y / z) * NANO7_LCD_W;
"""),
        ("""    nano7_skin_draw(ui->canvas, z, ui->frame, pressed);
""", """    nano7_lcd_gram();
    nano7_skin_draw(ui->canvas, z, ui->frame, pressed);
"""),
        ("""        memcpy(ui->out + y0 * w, ui->frame + y0 * w,
""", """        nano7_lcd_gram();
        memcpy(ui->out + y0 * w, ui->frame + y0 * w,
"""),
        ("""    last = NULL;
    ui_stale1 = 0;
""", """    last = NULL;
    ui_stale1 = 0;
    nano7_lcd_gram();
"""),
        ("""    if (y1 && ui->frame) {
        ui_stale1 = 0;
""", """    if (y1 && ui->frame) {
        ui_stale1 = 0;
        nano7_lcd_gram();
"""),
        ("""        fprintf(stderr, "[nano7-ui] screenshot: no frame yet\\n");
        return;
    }
""", """        fprintf(stderr, "[nano7-ui] screenshot: no frame yet\\n");
        return;
    }
    nano7_lcd_gram();
"""),
    ]:
        if s.count(old) != 1:
            sys.exit(f'{p}: late GRAM anchor not found once: {old[:70]}')
        s = s.replace(old, new)
    p.write_text(s)
    print('hooked: hw/arm/nano7_ui.c (late GRAM)')

edit_late_gram()

def sub_file(f, done, what, reps):
    p = tree / f
    s = p.read_text()
    if done in s:
        print(f'already hooked: {f} ({what})')
        return
    for old, new in reps:
        if s.count(old) != 1:
            sys.exit(f'{p}: {what}: anchor not found once: {old[:70]}')
        s = s.replace(old, new)
    p.write_text(s)
    print(f'hooked: {f} ({what})')

# The RAM images of the save states in nano7_lz.h's format (NANO7_STATE_GZ=1;
# =zlib: gzip as before).  On the touch 4, 64 MB of DRAM: gzip -1 5.9 s and
# gunzip 1.3 s against 0.5 s and 0.28 s, and the zero pages (two thirds) take
# no memory after a load.  Plain and gzip files still load.
def edit_state_lz():
    sub_file('hw/arm/nano7_ui.c', 'nano7_lz.h', 'fast save states', [
        ("""#include <zlib.h>

static bool ui_put_ram(""", """#include <zlib.h>
#include "nano7_lz.h"

static bool ui_put_ram("""),
        ("""    if (!getenv("NANO7_STATE_GZ")) {
        return g_file_set_contents(f, p, len, NULL);
    }
""", """    if (!getenv("NANO7_STATE_GZ")) {
        return g_file_set_contents(f, p, len, NULL);
    }
    if (strcmp(getenv("NANO7_STATE_GZ"), "zlib")) {
        return n7lz_save(f, p, len);
    }
"""),
        ("""/* reads plain and gzip files alike */
static bool ui_get_ram(const char *f, void *p, size_t len)
{
    gzFile z = gzopen(f, "rb");
    char extra;
    bool ok;

    if (!z) {
        return false;
    }
""", """/* reads nano7_lz.h's format, plain and gzip files alike */
static bool ui_get_ram(const char *f, void *p, size_t len)
{
    int lz = n7lz_load(f, p, len);
    gzFile z;
    char extra;
    bool ok;

    if (lz >= 0) {
        return lz;
    }
    z = gzopen(f, "rb");
    if (!z) {
        return false;
    }
"""),
    ])

edit_state_lz()

# Plain and gzip images (the factory state is one) wrote all 64 MB: 39 MB of
# zeros took memory, and with Settings and Music behind it iOS ended the app.
def edit_state_zeros():
    sub_file('hw/arm/nano7_ui.c', 'gzbuffer', 'save states: zero pages', [
        ("""    gzFile z;
    char extra;
    bool ok;

    if (lz >= 0) {""", """    uint32_t page[N7LZ_PAGE / 4], sh = 0, n;
    char *seen;
    gzFile z;
    bool ok = true;

    if (lz >= 0) {"""),
        ("""    ok = gzread(z, p, len) == (int)len && gzread(z, &extra, 1) == 0;
    gzclose(z);
    return ok;
""", """    gzbuffer(z, N7LZ_BLK);
    seen = n7lz_touched(p, len, &sh);
    for (size_t at = 0; ok && at < len; at += n) {
        uint8_t *to = (uint8_t *)p + at;

        n = MIN(len - at, sizeof(page));
        ok = gzread(z, page, n) == (int)n;
        if (ok && !n7lz_zero((uint8_t *)page, n)) {
            memcpy(to, page, n);
        } else if (ok && (!seen || seen[at >> sh]) && !n7lz_zero(to, n)) {
            memset(to, 0, n);
        }
    }
    ok = ok && gzread(z, page, 1) == 0;
    gzclose(z);
    free(seen);
    return ok;
"""),
    ])

edit_state_zeros()

# A shorter start (the app shows the nano's picture after 1.3 s, it was 3.1):
#  - integer arrays go through the device-state stream in one piece instead of
#    one value per call.  The bytes are the same.  The power-on state that
#    every start keeps for a guest reboot took 0.22 s.  NANO7_VMS_SLOW=1: as
#    before.
#  - the memory map is built once after the board is complete, not after each
#    of its 60 devices.
#  - loading an empty NAND overlay over an empty one leaves the page index.
def edit_fast_start():
    sub_file('migration/vmstate.c', 'vmstate_bulk', 'bulk arrays', [
        ("""int vmstate_load_state(QEMUFile *f, const VMStateDescription *vmsd,
                       void *opaque, int version_id)
{
""", """/* the element size if field is a plain array of unsigned integers, else 0 */
static int vmstate_bulk(const VMStateField *field, int size, int n)
{
    static int slow = -1;

    if (slow < 0) {
        slow = getenv("NANO7_VMS_SLOW") != NULL;
    }
    if (slow || n < 2 || (field->flags & (VMS_ARRAY_OF_POINTER | VMS_STRUCT |
                                          VMS_VSTRUCT))) {
        return 0;
    }
    if ((field->info == &vmstate_info_uint8 && size == 1) ||
        (field->info == &vmstate_info_uint16 && size == 2) ||
        (field->info == &vmstate_info_uint32 && size == 4) ||
        (field->info == &vmstate_info_uint64 && size == 8)) {
        return size;
    }
    return 0;
}

/* n values between host order (at p) and the stream's big-endian (at q) */
static void vmstate_bulk_swap(void *q, const void *p, int size, size_t n)
{
    size_t i;

    if (size == 2) {
        for (i = 0; i < n; i++) {
            ((uint16_t *)q)[i] = cpu_to_be16(((const uint16_t *)p)[i]);
        }
    } else if (size == 4) {
        for (i = 0; i < n; i++) {
            ((uint32_t *)q)[i] = cpu_to_be32(((const uint32_t *)p)[i]);
        }
    } else if (size == 8) {
        for (i = 0; i < n; i++) {
            ((uint64_t *)q)[i] = cpu_to_be64(((const uint64_t *)p)[i]);
        }
    }
}

static void vmstate_bulk_put(QEMUFile *f, const void *p, int size, size_t n)
{
    uint64_t buf[512];
    size_t at, k;

    if (size == 1) {
        qemu_put_buffer(f, p, n);
        return;
    }
    for (at = 0; at < n; at += k) {
        k = MIN(n - at, sizeof(buf) / size);
        vmstate_bulk_swap(buf, p + at * size, size, k);
        qemu_put_buffer(f, (const uint8_t *)buf, k * size);
    }
}

static int vmstate_bulk_get(QEMUFile *f, void *p, int size, size_t n)
{
    int ret;

    if (qemu_get_buffer(f, p, n * size) != n * size) {
        ret = qemu_file_get_error(f);
        return ret ? ret : -EIO;
    }
    vmstate_bulk_swap(p, p, size, n);
    return qemu_file_get_error(f);
}

int vmstate_load_state(QEMUFile *f, const VMStateDescription *vmsd,
                       void *opaque, int version_id)
{
"""),
        ("""                first_elem = *(void **)first_elem;
                assert(first_elem || !n_elems || !size);
            }
            for (i = 0; i < n_elems; i++) {
                void *curr_elem = first_elem + size * i;

                if (field->flags & VMS_ARRAY_OF_POINTER) {
                    curr_elem = *(void **)curr_elem;
                }
""", """                first_elem = *(void **)first_elem;
                assert(first_elem || !n_elems || !size);
            }
            if (vmstate_bulk(field, size, n_elems)) {
                ret = vmstate_bulk_get(f, first_elem, size, n_elems);
                if (ret < 0) {
                    qemu_file_set_error(f, ret);
                    error_report("Failed to load %s:%s", vmsd->name,
                                 field->name);
                    return ret;
                }
                n_elems = 0;            /* done */
            }
            for (i = 0; i < n_elems; i++) {
                void *curr_elem = first_elem + size * i;

                if (field->flags & VMS_ARRAY_OF_POINTER) {
                    curr_elem = *(void **)curr_elem;
                }
"""),
        ("""                first_elem = *(void **)first_elem;
                assert(first_elem || !n_elems || !size);
            }
            for (i = 0; i < n_elems; i++) {
                void *curr_elem = first_elem + size * i;

                vmsd_desc_field_start(""", """                first_elem = *(void **)first_elem;
                assert(first_elem || !n_elems || !size);
            }
            if (!vmdesc && vmstate_bulk(field, size, n_elems)) {
                vmstate_bulk_put(f, first_elem, size, n_elems);
                n_elems = 0;            /* done */
            }
            for (i = 0; i < n_elems; i++) {
                void *curr_elem = first_elem + size * i;

                vmsd_desc_field_start("""),
    ])
    sub_file('system/vl.c', 'one memory map', 'one memory map', [
        ("""    qemu_init_board();
""", """    memory_region_transaction_begin();  /* one memory map at the end */
    qemu_init_board();
    memory_region_transaction_commit();
"""),
    ])
    sub_file('hw/arm/nano7_fmc.c', 'bool had =', 'empty overlay', [
        ("""    g_hash_table_remove_all(nand_ov);
    nand_ov_bytes = 0;
    ok = fread(magic, 8, 1, f) == 1 && !memcmp(magic, "N7OVL001", 8) &&
""", """    bool had = g_hash_table_size(nand_ov) != 0;

    g_hash_table_remove_all(nand_ov);
    nand_ov_bytes = 0;
    ok = fread(magic, 8, 1, f) == 1 && !memcmp(magic, "N7OVL001", 8) &&
"""),
        ("""        nand_ov_bytes += NAND_OV_BLK;
    }
    fclose(f);
    nand_reindex(&s->nand);
    return ok;
""", """        nand_ov_bytes += NAND_OV_BLK;
    }
    fclose(f);
    if (had || nand_ov_bytes) {         /* else the index is as it was */
        nand_reindex(&s->nand);
    }
    return ok;
"""),
    ])

edit_fast_start()

# The guest's 1000 Hz tick mostly just counts (nano7_nrun.c, "The guest's
# 1000 Hz tick without its interrupt"). Such ticks are counted here: at their
# time if the guest is at a site then, before the interrupt is taken if it
# came another way, and while the guest waits in its idle loop only when
# something wakes it, so the timer is set for the first tick that does more.
def edit_tick():
    sub_file('hw/arm/nano7_timer.c', 'tmr_count', 'plain ticks', [
        ('#include "nano7_clock.h"\n', '#include "nano7_clock.h"\n#include "nano7_nrun.h"\n'),
        ("""    uint64_t late;
} Nano7TimerChan;
""", """    uint64_t late;
    bool ahead;             /* its timer is set for a later tick */
} Nano7TimerChan;
"""),
        ("""static void tmr_expire(void *opaque)
{
""", """bool nano7_vic_fast(uint32_t offset, uint32_t *v, bool wr);

/* c is the OS's tick and its interrupt is on */
static bool tmr_is_tick(Nano7TimerChan *c)
{
    uint32_t en = 0, fiq = 0;

    return c->n == 1 && (c->cmd & 1) && (c->con & 0x7000) == 0x1000 &&
           nano7_vic_fast(0x010, &en, false) &&
           nano7_vic_fast(0x00c, &fiq, false) && (en & ~fiq & 1u << 8);
}

/* n periods have passed: count them as far as the OS would do no more */
static bool tmr_count(Nano7TimerChan *c, int64_t n)
{
    unsigned k = nano7_nrun_tick_room();

    k = MIN(n, k);
    if (k) {
        nano7_nrun_tick_count(k);
        c->start_ns += k * tmr_period_ns(c);
        c->expiries += k;
    }
    return k == n;
}

static void tmr_expire(void *opaque)
{
"""),
        ("""    uint32_t en = (c->con >> 12) & 7;

    if (c->expiries++ == 0) {
""", """    uint32_t en = (c->con >> 12) & 7;

    c->ahead = false;
    if (!c->owed && !(c->con & 0x70000) && tmr_is_tick(c) &&
        tmr_count(c, MAX((nano7_now_ns() - c->start_ns) / tmr_period_ns(c), 1))) {
        nano7_timer_mod(c->timer, c->start_ns + tmr_period_ns(c));
        return;
    }
    if (c->expiries++ == 0) {
"""),
        ("""static uint32_t *tmr_field[TMR_TSTAT / 4 + 1];
""", """bool nano7_tick_wait;

void nano7_tick_ahead(void)
{
    Nano7TimerChan *c = tmr_singleton ? &tmr_singleton->ch[1] : NULL;
    unsigned k;

    nano7_tick_wait = true;
    if (!c || first_cpu->stop || first_cpu->stopped || c->owed ||
        (c->con & 0x70000) || !tmr_is_tick(c)) {
        return;
    }
    k = nano7_nrun_tick_room();
    if (k) {
        nano7_timer_mod(c->timer, c->start_ns + (k + 1) * tmr_period_ns(c));
        c->ahead = true;
    }
}

void nano7_tick_back(void)
{
    Nano7TimerChan *c = tmr_singleton ? &tmr_singleton->ch[1] : NULL;

    if (c && c->ahead) {
        int64_t n = (nano7_now_ns() - c->start_ns) / tmr_period_ns(c);

        c->ahead = false;
        if (n > 0) {
            tmr_count(c, n);
        }
        nano7_timer_mod(c->timer, c->start_ns + tmr_period_ns(c));
    }
    nano7_tick_wait = false;
}

bool nano7_tick_due(void)
{
    Nano7TimerState *s = tmr_singleton;
    Nano7TimerChan *c = &s->ch[1];
    unsigned n = c->owed + 1, k;

    if (!(c->con & 0x10000) || !tmr_is_tick(c) || s->tstat ||
        ((s->ch[0].con | s->ch[2].con | s->ch[3].con) & 0x70000)) {
        return false;
    }
    k = MIN(nano7_nrun_tick_room(), n);
    if (k) {
        nano7_nrun_tick_count(k);
    }
    if (k < n) {
        c->owed -= k;
        return false;
    }
    c->owed = 0;
    c->con &= ~0x70000u;
    tmr_update(s);
    return true;
}

static uint32_t *tmr_field[TMR_TSTAT / 4 + 1];
"""),
    ])
    sub_file('accel/tcg/tcg-accel-ops-rr.c', 'nano7_tick_ahead', 'plain ticks', [
        ("""    int64_t ns = nano7_vcpu_timer_wait();

    if (ns < 0) {
        qemu_cond_wait_iothread(first_cpu->halt_cond);
""", """    int64_t ns;

    nano7_tick_ahead();
    ns = nano7_vcpu_timer_wait();
    if (ns < 0) {
        qemu_cond_wait_iothread(first_cpu->halt_cond);
"""),
        ("""    nano7_vcpu_timer_done();
}
""", """    nano7_vcpu_timer_done();
    nano7_tick_back();
}
"""),
        ("""void nano7_cond_wait_ns(QemuCond *cond, int64_t ns);        /* cpus.c */
""", """void nano7_cond_wait_ns(QemuCond *cond, int64_t ns);        /* cpus.c */
void nano7_tick_ahead(void);            /* hw/arm/nano7_timer.c */
void nano7_tick_back(void);
"""),
    ])

edit_tick()


# Keep the CPU at its high clock while the user touches the screen, while the
# picture moves and during the save on exit: nano7_boost() in nano7_sfb.c.
def edit_boost():
    sub_file('ui/vnc.c', 'nano7_boost_input', 'clock', [
        ("""        key_event(vs, read_u8(data, 1), read_u32(data, 4));
""", """        nano7_boost_input();
        key_event(vs, read_u8(data, 1), read_u32(data, 4));
"""),
        ("""        pointer_event(vs, read_u8(data, 1), read_u16(data, 2), read_u16(data, 4));
""", """        nano7_boost_input();
        pointer_event(vs, read_u8(data, 1), read_u16(data, 2), read_u16(data, 4));
"""),
    ])
    sub_file('hw/arm/nano7_ui.c', 'nano7_boost', 'clock', [
        ("""        ui->lcd = frame;
        ui->frame = ui->dark ? NULL : frame;
        nano7_hud_lcd_frame();
""", """        ui->lcd = frame;
        ui->frame = ui->dark ? NULL : frame;
        nano7_boost_frame();
        nano7_hud_lcd_frame();
"""),
        ("""    ShutdownCause cause = *(ShutdownCause *)data;

    if (cause == SHUTDOWN_CAUSE_HOST_SIGNAL ||
""", """    ShutdownCause cause = *(ShutdownCause *)data;

    nano7_boost(10000);
    if (cause == SHUTDOWN_CAUSE_HOST_SIGNAL ||
"""),
    ])


edit_boost()


# NAND reads: the last 64 pages of the store file stay in memory, a page is
# read whole and the next ones the OS is likely to want are read ahead.
# Before, each page was read in about seven pieces, and with F_NOCACHE every
# piece that the kernel did not happen to hold was a flash read of its own
# (1 ms): the reads of opening Done, Music and going Home once took 1.1 s on
# the touch 4, now 0.1 s (build/perf-nanoemu/phase6/nd.c).
# NANO7_NAND_RC=0: as before; =check: compare every sector with the file.
def edit_nand_cache():
    sub_file('hw/arm/nano7_fmc.c', 'nand_rec(', 'page cache', [
        ("""        size_t part = MIN(len - done, NAND_OV_BLK - in);
        uint8_t *b = g_hash_table_lookup(nand_ov, &blk);

        if (b) {
""", """        size_t part = MIN(len - done, NAND_OV_BLK - in);
        uint8_t *b = g_hash_table_lookup(nand_ov, &blk);

        while (!b && done + part < len) {   /* one read up to the next */
            blk++;
            if (g_hash_table_lookup(nand_ov, &blk)) {
                break;
            }
            part = MIN(len - done, part + NAND_OV_BLK);
        }
        if (b) {
"""),
        ("""static ssize_t nand_pwrite(NandStore *n, const void *buf, size_t len, off_t off)
{
    const uint8_t *in_buf = buf;
    size_t done = 0;

""", """/* The records used last, whole. */
#define NAND_RC 64
static struct NandRc {
    int64_t slot;                   /* + 1; 0: none */
    uint32_t used, len;
    uint8_t *data;
} nand_rc[NAND_RC];
static uint32_t nand_rc_clock;

/* the records first to last change */
static void nand_rc_drop(int64_t first, int64_t last)
{
    unsigned i;

    for (i = 0; i < NAND_RC; i++) {
        if (nand_rc[i].slot > first && nand_rc[i].slot <= last + 1) {
            nand_rc[i].slot = 0;
        }
    }
}

static struct NandRc *nand_rc_find(int64_t slot)
{
    static unsigned last;
    unsigned i;

    if (nand_rc[last].slot == slot + 1) {
        return &nand_rc[last];
    }
    for (i = 0; i < NAND_RC; i++) {
        if (nand_rc[i].slot == slot + 1) {
            last = i;
            return &nand_rc[i];
        }
    }
    return NULL;
}

static int nand_rc_mode(void)       /* 0: off, 1: on, 2: check */
{
    static int mode = -1;

    if (mode < 0) {
        const char *e = getenv("NANO7_NAND_RC");
        mode = !e ? 1 : *e == 'c' ? 2 : atoi(e) != 0;
    }
    return mode;
}

/* The OS reads its files down the store in steps of four records (as they
 * lie in the image): have the kernel fetch the next ones meanwhile. */
static void nand_rc_ahead(NandStore *n, int64_t slot)
{
#ifdef F_RDADVISE
    static int64_t asked[16], prev;
    static unsigned at;
    int k, i;

    /* only within a sequence: asking for a page takes 1.4 ms itself */
    for (k = 1; k <= 2 && slot == prev - 4; k++) {
        int64_t next = slot - 4 * k;
        struct radvisory ra = { next * NAND_REC, NAND_REC };

        for (i = 0; i < ARRAY_SIZE(asked) && asked[i] != next + 1; i++) {
        }
        if (next >= 0 && i == ARRAY_SIZE(asked) && !nand_rc_find(next)) {
            fcntl(n->fd, F_RDADVISE, &ra);
            asked[at++ % ARRAY_SIZE(asked)] = next + 1;
        }
    }
    prev = slot;
#endif
}

/* len bytes at off in a record, or NULL */
static const uint8_t *nand_rec(NandStore *n, int64_t slot, size_t off,
                               size_t len)
{
    struct NandRc *r = nand_rc_find(slot);

    if (!r) {
        ssize_t got;
        unsigned i;

        for (r = nand_rc, i = 1; i < NAND_RC && r->slot; i++) {
            if (!nand_rc[i].slot || (int32_t)(nand_rc[i].used - r->used) < 0) {
                r = &nand_rc[i];
            }
        }
        if (!r->data) {
            r->data = g_malloc(NAND_REC);
        }
        got = nand_pread(n, r->data, NAND_REC, slot * NAND_REC);
        r->len = MAX(got, 0);
        r->slot = slot + 1;
        nand_rc_ahead(n, slot);
    }
    r->used = ++nand_rc_clock;
    return off + len <= r->len ? r->data + off : NULL;
}

static void nand_rc_check(NandStore *n, const uint8_t *p, size_t len,
                          off_t off)
{
    static unsigned done, bad;
    g_autofree uint8_t *b = g_malloc(len);
    bool ok = nand_pread(n, b, len, off) == len;

    bad += ok != (p != NULL) || (ok && memcmp(b, p, len));
    if (++done % 200 == 0 || bad == 1) {
        fprintf(stderr, "[nano7-fmc] page cache: %u sectors read, %u differ "
                "from the store\\n", done, bad);
    }
}

static ssize_t nand_pwrite(NandStore *n, const void *buf, size_t len, off_t off)
{
    const uint8_t *in_buf = buf;
    size_t done = 0;

    nand_rc_drop(off / NAND_REC, (off + len - 1) / NAND_REC);
"""),
        ("""    n->slot = nand_lookup(n, s->ce, r.addr);
    if (n->slot < 0 || nand_pread(n, &n->cur, sizeof(n->cur),
                             n->slot * NAND_REC) != sizeof(n->cur) ||
        n->cur.magic != NAND_MAGIC) {
""", """    n->slot = nand_lookup(n, s->ce, r.addr);
    if (n->slot >= 0 && nand_rc_mode()) {
        const uint8_t *p = nand_rec(n, n->slot, 0, sizeof(n->cur));

        if (p) {
            memcpy(&n->cur, p, sizeof(n->cur));
        } else {
            n->slot = -1;
        }
    } else if (n->slot >= 0 && nand_pread(n, &n->cur, sizeof(n->cur),
                             n->slot * NAND_REC) != sizeof(n->cur)) {
        n->slot = -1;
    }
    if (n->slot < 0 || n->cur.magic != NAND_MAGIC) {
"""),
        ("""    if (nand_hit(n) && nand_pread(n, buf, len, off) == len) {
        /* data from the store */
    } else {
""", """    if (nand_hit(n) && nand_rc_mode()) {
        const uint8_t *p = nand_rec(n, n->slot, off - n->slot * NAND_REC, len);

        if (nand_rc_mode() == 2) {
            nand_rc_check(n, p, len, off);
        }
        if (p) {
            address_space_write(&address_space_memory, dram,
                                MEMTXATTRS_UNSPECIFIED, p, len);
            s->dma_in += len;
            return true;
        }
    }
    if (nand_hit(n) && nand_pread(n, buf, len, off) == len) {
        /* data from the store */
    } else {
"""),
        ("""    static uint8_t rec[NAND_REC];

    return nand_pread(n, rec, NAND_REC, slot * NAND_REC) == NAND_REC ?
           rec : NULL;
""", """    return nand_rec(n, slot, 0, NAND_REC);
"""),
        ("""    bool had = g_hash_table_size(nand_ov) != 0;

""", """    bool had = g_hash_table_size(nand_ov) != 0;

    nand_rc_drop(0, INT64_MAX - 1);
"""),
        ("""    n->idx = g_hash_table_new_full(g_int64_hash, g_int64_equal, g_free, NULL);
    n->slots = 0;
""", """    n->idx = g_hash_table_new_full(g_int64_hash, g_int64_equal, g_free, NULL);
    nand_rc_drop(0, INT64_MAX - 1);
    n->slots = 0;
"""),
    ])


edit_nand_cache()


# A wake from standby and a guest reboot run the boot ROM. It starts a count
# at 0x3970006c (length 0x39700070) and reads 0x3970007c until bit 0 is set or
# it has read 65,536 times. The bit was never set: 1 s of every wake on the
# touch 4. The ROM (0x20000108-0x20000164) does not look at which of the two
# it was, and nothing else uses these registers.
def edit_boot_count():
    sub_file('hw/arm/nano7_regfile.c', 'offset == 0x7c', 'boot ROM count', [
        ("""        if (s->done_mask & (1ULL << idx)) {
            return 0x80000000;
        }
""", """        if (s->done_mask & (1ULL << idx)) {
            return 0x80000000;
        }
        if (s->pgate && offset == 0x7c && s->written[0x6c] &&
            (s->regs[0x6c] & 1)) {
            return 1;                   /* the boot ROM's count is over */
        }
"""),
    ])


edit_boot_count()


# Every access to a device ends its block since QEMU 8.2 ("accel/tcg: Always
# require can_do_io"), for devices that change the memory map: the block is
# left, looked up again for that one instruction and again for the rest. The
# boot ROM's RSA check does that ~6,800 times with the operands of the public
# key engine. It is only memory, so it does not need that.
def edit_pke_io():
    sub_file('accel/tcg/cputlb.c', 'nano7_plain_io', 'plain I/O', [
        ("""static MemoryRegionSection *
io_prepare(hwaddr *out_offset, CPUState *cpu, hwaddr xlat,
""", """MemoryRegion *nano7_plain_io;

static MemoryRegionSection *
io_prepare(hwaddr *out_offset, CPUState *cpu, hwaddr xlat,
"""),
        ("""    if (!cpu->neg.can_do_io) {
        cpu_io_recompile(cpu, retaddr);
    }
""", """    if (!cpu->neg.can_do_io && section->mr != nano7_plain_io) {
        cpu_io_recompile(cpu, retaddr);
    }
"""),
    ])
    sub_file('hw/arm/nano7_pke.c', 'nano7_plain_io', 'plain I/O (PKE)', [
        ("""void nano7_pke_attach(MemoryRegion *parent, hwaddr base)
{
""", """extern MemoryRegion *nano7_plain_io;    /* accel/tcg/cputlb.c */

void nano7_pke_attach(MemoryRegion *parent, hwaddr base)
{
"""),
        ("""                          PKE_SIZE);
    memory_region_add_subregion(parent, base, &pke.mr);
""", """                          PKE_SIZE);
    if (!getenv("NANO7_PKE_OLDIO")) {
        nano7_plain_io = &pke.mr;
    }
    memory_region_add_subregion(parent, base, &pke.mr);
"""),
    ])


edit_pke_io()

# A start that loads a saved state. The bottom half that loads it had to wait
# about 100 ms for a CPU that was busy with the boot ROM, for nothing: the CPU
# stays halted until the state is there. And the app got a black picture to
# show until then, in place of the last one: no picture before the state's.
# NANO7_LOAD_LATE=1: as before.
def edit_load_first():
    sub_file('hw/arm/nano7_ui.c', 'NANO7_LOAD_LATE', 'nothing before the load', [
        ('static bool ui_load_failed;',
         'static bool ui_load_first;      /* CPU and picture wait for the load */\n'
         'static bool ui_load_failed;'),
        ('        env_loaded = true;\n',
         '        env_loaded = true;\n'
         '        ui_load_first = !getenv("NANO7_LOAD_LATE");\n'
         '        first_cpu->halted = ui_load_first;\n'
         '        nano7_sfb_hold = ui_load_first;\n'),
        ("""        fprintf(stderr, "[nano7-ui] no saved state '%s' (%s)\\n", slot, dir);\n""",
         """        fprintf(stderr, "[nano7-ui] no saved state '%s' (%s)\\n", slot, dir);\n"""
         '        nano7_sfb_hold = false;\n'
         '        if (ui_load_first) {\n'
         '            first_cpu->halted = 0;\n'
         '            qemu_cpu_kick(first_cpu);\n'
         '        }\n'),
        ('        tb_flush(first_cpu);    /* RAM changed under translated code */\n'
         '    }\n'
         '    if (ok) {\n'
         '        /* QEMU restored',
         '        tb_flush(first_cpu);    /* RAM changed under translated code */\n'
         '    }\n'
         '    nano7_sfb_hold = false;\n'
         '    if (ok) {\n'
         '        /* QEMU restored'),
    ])

edit_load_first()

# SIGTERM (the app's Home button) between the installed signal handler and the
# load of the saved state, some ten milliseconds of each start: the save on
# exit wrote the still empty machine over slot0. Until the load has run there
# is nothing to save.
def edit_exit_before_load():
    sub_file('hw/arm/nano7_ui.c', 'not loaded yet', 'no save before the load', [
        ('        } else if (ui_load_failed) {\n',
         '        } else if (ui->pending == UI_LOAD) {\n'
         '            fprintf(stderr, "[nano7-ui] not saving slot0 on exit: it "\n'
         '                    "is not loaded yet\\n");\n'
         '        } else if (ui_load_failed) {\n'),
    ])

edit_exit_before_load()

# A saved state that did not load left the VM stopped behind a black picture,
# and so did every later start. Now QEMU ends, and the app starts it again.
# When it fails a second time the state is put aside (slot0.bad), and the next
# start has the factory state (qemu-native.sh).
def edit_load_check():
    sub_file('hw/arm/nano7_ui.c', 'ui_load_check', 'a state that does not load', [
        ('static void ui_bh(void *opaque)\n{\n',
         """/* After the load at the start, in a session that saves when it ends.  When
 * it failed: the first time may be chance, so only note it. */
static void ui_load_check(void)
{
    g_autofree char *dir = ui_slot_dir("slot0");
    g_autofree char *mark = g_build_filename(dir, "failed", NULL);
    g_autofree char *bad = g_strconcat(dir, ".bad", NULL);
    bool again = unlink(mark) == 0;

    if (!ui_load_failed) {
        return;
    }
    if (again) {
        ui_slot_remove(bad);
        fprintf(stderr, "[nano7-ui] %s: put aside%s\\n", dir,
                rename(dir, bad) ? ": failed" : "");
    } else {
        g_file_set_contents(mark, "", 0, NULL);
    }
    fflush(NULL);
    _exit(1);
}

static void ui_bh(void *opaque)
{
"""),
        ('    case UI_LOAD:\n'
         '        ui_load_state("slot0");\n',
         '    case UI_LOAD:\n'
         '        ui_load_state("slot0");\n'
         '        if (ui_load_first && getenv("NANO7_SAVE_ON_EXIT")) {\n'
         '            ui_load_check();\n'
         '        }\n'
         '        ui_load_first = false;\n'),
    ])

edit_load_check()

# The two blocks the boot ROM checks iBoot's signature with (public key engine,
# SHA-1 / boot flash) had no saved state. A save while the guest wakes from
# standby or restarts, loaded by a new process, failed that check for good.
# States without these sections still load: the blocks are at power-on then.
def edit_boot_check_state():
    sub_file('hw/arm/nano7_pke.c', 'vmstate_pke', 'saved state (PKE)', [
        ('#include "hw/core/cpu.h"\n',
         '#include "hw/core/cpu.h"\n#include "migration/vmstate.h"\n'),
        ('static void pke_summary(void)\n',
         'static const VMStateDescription vmstate_pke = {\n'
         '    .name = "nano7-pke",\n'
         '    .version_id = 1,\n'
         '    .minimum_version_id = 1,\n'
         '    .fields = (const VMStateField[]) {\n'
         '        VMSTATE_UINT32_ARRAY(regs, Nano7PkeState, PKE_MEM / 4),\n'
         '        VMSTATE_UINT32_ARRAY(mem, Nano7PkeState, PKE_MEM / 4),\n'
         '        VMSTATE_END_OF_LIST()\n'
         '    }\n'
         '};\n\n'
         'static void pke_summary(void)\n'),
        ('    atexit(pke_summary);\n',
         '    atexit(pke_summary);\n'
         '    vmstate_register_any(NULL, &vmstate_pke, &pke);\n'),
    ])
    sub_file('hw/arm/nano7.c', 'vmstate_nandc', 'saved state (boot flash, SHA-1)', [
        ('#include "nano7_pke.h"\n',
         '#include "nano7_pke.h"\n#include "migration/vmstate.h"\n'),
        ('static const MemoryRegionOps nano7_nandc_ops = {\n',
         'static const VMStateDescription vmstate_nandc = {\n'
         '    .name = "nano7-nandc",\n'
         '    .version_id = 1,\n'
         '    .minimum_version_id = 1,\n'
         '    .fields = (const VMStateField[]) {\n'
         '        VMSTATE_UINT32_ARRAY(regs, Nano7NandcState, 0x100 / 4),\n'
         '        VMSTATE_INT64(body_off, Nano7NandcState),\n'
         '        VMSTATE_UINT32(sha_len, Nano7NandcState),\n'
         '        VMSTATE_END_OF_LIST()\n'
         '    }\n'
         '};\n\n'
         'static const MemoryRegionOps nano7_nandc_ops = {\n'),
        ('    qemu_register_reset(nano7_nandc_reset, &nano7_nandc);\n',
         '    qemu_register_reset(nano7_nandc_reset, &nano7_nandc);\n'
         '    vmstate_register_any(NULL, &vmstate_nandc, &nano7_nandc);\n'),
    ])

edit_boot_check_state()

# The memory-to-memory DMA (nano7_pl080.c) got its interrupt: a tree made
# before that still attaches it without one.
sub_file('hw/arm/nano7.c', 'NANO7_IRQ_PL080', 'PL080 interrupt', [
    ('    nano7_pl080_attach(get_system_memory(), 0x38800000);\n',
     '    nano7_pl080_attach(get_system_memory(), 0x38800000,\n'
     '                       s->vic_in[NANO7_IRQ_PL080]);\n'),
])

# The iOS media library on the nano's disk (nano7_media.c): its places in the
# OS while TCG runs it, its part of a saved state, its files in the build.
def edit_media():
    sub_file('hw/arm/meson.build', 'nano6_link.c', 'the nano 6 link', [
        ("'nano6_touch.c'", "'nano6_touch.c', 'nano6_link.c'"),
    ])
    sub_file('hw/arm/meson.build', 'nano7_media.c', 'media library', [
        ("'nano7_diskfs.c', ",
         "'nano7_diskfs.c', 'nano7_media.c', "
         "'hashab/calcHashAB.c', 'hashab/cipher.c', "
         "'hashab/cipher_tables.c', 'hashab/edonr.c', 'hashab/expand.c', "
         "'hashab/hash.c', 'hashab/reduce.c', "),
    ])
    sub_file('hw/arm/meson.build', 'nano7_photo.c', 'photos', [
        ("'nano7_media.c', ", "'nano7_media.c', 'nano7_photo.c', "),
    ])
    sub_file('hw/arm/meson.build', 'nano7_vdec.c', 'videos', [
        ("'nano7_media.c', ", "'nano7_media.c', 'nano7_vdec.c', "),
    ])
    sub_file('hw/arm/nano7.c', 'nano7_vdec.h', 'videos (the decoder)', [
        ('#include "nano7_pke.h"\n',
         '#include "nano7_pke.h"\n#include "nano7_vdec.h"\n'),
        ('    nano7_uart3_attach(get_system_memory());\n',
         '    nano7_vdec_attach(get_system_memory(), 0x38f00000,\n'
         '                      s->vic_in[NANO7_IRQ_H264]);\n'
         '    nano7_uart3_attach(get_system_memory());\n'),
    ])
    sub_file('hw/arm/meson.build', 'nano7_osui.c', 'timer, settings', [
        ("'nano7_media.c', ", "'nano7_media.c', 'nano7_osui.c', "),
    ])
    sub_file('hw/arm/meson.build', 'nano7_picmem.c', 'picture memory', [
        ("'nano7_osui.c', ", "'nano7_osui.c', 'nano7_picmem.c', "),
    ])
    sub_file('hw/arm/meson.build', 'nano7_busy.c', 'notes of work', [
        ("'nano7_picmem.c', ", "'nano7_picmem.c', 'nano7_busy.c', "),
    ])
    sub_file('hw/arm/meson.build', 'nano7_marks.c', 'stars, places', [
        ("'nano7_osui.c', ", "'nano7_osui.c', 'nano7_marks.c', "),
    ])
    sub_file('hw/arm/meson.build', 'nano7_lists.c', 'playlists', [
        ("'nano7_marks.c', ", "'nano7_marks.c', 'nano7_lists.c', "),
    ])
    sub_file('hw/arm/meson.build', 'nano7_share.c', 'contacts, notes', [
        ("'nano7_lists.c', ", "'nano7_lists.c', 'nano7_share.c', "),
    ])
    sub_file('hw/arm/nano7_ui.c', 'nano7_media.h', 'media library (states)', [
        ('#include "nano7_nrun.h"\n',
         '#include "nano7_nrun.h"\n#include "nano7_media.h"\n'),
        ('    ok = ok && ui_slot_commit(final);\n',
         '    if (ok) {\n'
         '        g_autofree char *med = g_build_filename(dir, "media.bin", '
         'NULL);\n\n'
         '        ok = nano7_media_save(med);\n'
         '    }\n'
         '    ok = ok && ui_slot_commit(final);\n'),
        ('    if (ok) {\n'
         '        /* the device-state stream has no configuration section */\n',
         '    if (ok) {\n'
         '        g_autofree char *med = g_build_filename(dir, "media.bin", '
         'NULL);\n\n'
         '        ok = nano7_media_load(med);\n'
         '    }\n'
         '    if (ok) {\n'
         '        /* the device-state stream has no configuration section */\n'),
    ])
    sub_file('hw/arm/nano7_ui.c', 'nano7_media_unsaved', 'no state: voice memos',
             [('        ui_slot_remove(dir);    /* the slot stays as it was */\n',
               '        ui_slot_remove(dir);    /* the slot stays as it was */\n'
               '        nano7_media_unsaved();\n')])
    sub_file('target/arm/helper.h', 'nano7_media', 'media library (helper)', [
        ('DEF_HELPER_2(wfi, void, env, i32)\n',
         'DEF_HELPER_2(wfi, void, env, i32)\n'
         'DEF_HELPER_2(nano7_media, void, env, i32)\n'),
    ])
    sub_file('target/arm/tcg/op_helper.c', 'nano7_media', 'media library (TCG)', [
        ('void HELPER(wfi)(CPUARMState *env, uint32_t insn_len)\n',
         '/* hw/arm/nano7_media.c: a place in the OS where it is asked */\n'
         'bool nano7_media_hook(int k, uint32_t *r);\n'
         'void HELPER(nano7_media)(CPUARMState *env, uint32_t k)\n'
         '{\n'
         '    if (nano7_media_hook(k, env->regs)) {\n'
         '        env->thumb = env->regs[14] & 1;\n'
         '        env->regs[15] = env->regs[14] & ~1u;\n'
         '        env_cpu(env)->exception_index = -1;\n'
         '        cpu_loop_exit(env_cpu(env));\n'
         '    }\n'
         '}\n\n'
         'void HELPER(wfi)(CPUARMState *env, uint32_t insn_len)\n'),
    ])
    sub_file('target/arm/tcg/translate.c', 'nano7_media', 'media library (TCG)', [
        ('static void thumb_tr_translate_insn(DisasContextBase *dcbase, '
         'CPUState *cpu)\n{\n',
         'extern bool nano7_media_on;\n'
         'extern const uint32_t nano7_media_place[10];\n\n'
         'static void thumb_tr_translate_insn(DisasContextBase *dcbase, '
         'CPUState *cpu)\n{\n'),
        ('    dc->pc_curr = pc;\n'
         '    insn = arm_lduw_code(env, &dc->base, pc, dc->sctlr_b);\n'
         '    is_16bit = thumb_insn_is_16bit(dc, dc->base.pc_next, insn);\n',
         '    dc->pc_curr = pc;\n'
         '    for (int k = 0; nano7_media_on && k < 10; k++) {\n'
         '        if (pc == nano7_media_place[k]) {\n'
         '            gen_helper_nano7_media(tcg_env, tcg_constant_i32(k));\n'
         '        }\n'
         '    }\n'
         '    insn = arm_lduw_code(env, &dc->base, pc, dc->sctlr_b);\n'
         '    is_16bit = thumb_insn_is_16bit(dc, dc->base.pc_next, insn);\n'),
    ])

edit_media()
# The same way for the places where the OS files a touch and takes it out
# (nano7_touch.c).
def edit_touch_file():
    sub_file('target/arm/tcg/op_helper.c', 'nano7_touch_file_hook',
             'touches (TCG)', [
        ('bool nano7_media_hook(int k, uint32_t *r);\n',
         'bool nano7_media_hook(int k, uint32_t *r);\n'
         'bool nano7_touch_file_hook(uint32_t *r);\n'
         'void nano7_touch_take_hook(uint32_t *r);\n'),
        ('    if (nano7_media_hook(k, env->regs)) {\n',
         '    if (k == 98) {\n'
         '        nano7_touch_take_hook(env->regs);\n'
         '        return;\n'
         '    }\n'
         '    if (k == 99 ? nano7_touch_file_hook(env->regs) :\n'
         '        nano7_media_hook(k, env->regs)) {\n'),
    ])
    sub_file('target/arm/tcg/translate.c', '0x0840480e', 'touches (TCG)', [
        ('    for (int k = 0; nano7_media_on && k < 10; k++) {\n',
         '    if (pc == 0x0840480e &&\n'
         '        arm_ldl_code(env, &dc->base, pc, dc->sctlr_b) == '
         '0x29027901) {\n'
         '        gen_helper_nano7_media(tcg_env, tcg_constant_i32(99));\n'
         '    }\n'
         '    if (pc == 0x0818a77c &&\n'
         '        arm_ldl_code(env, &dc->base, pc, dc->sctlr_b) == '
         '0xce04e9d4) {\n'
         '        gen_helper_nano7_media(tcg_env, tcg_constant_i32(98));\n'
         '    }\n'
         '    for (int k = 0; nano7_media_on && k < 10; k++) {\n'),
    ])

edit_touch_file()
# There are more places than the ten there were at first.
def edit_media_places():
    sub_file('target/arm/tcg/translate.c', 'nano7_media_places',
             'media library (how many places)', [
        ('extern const uint32_t nano7_media_place[10];\n',
         'extern const uint32_t nano7_media_place[];\n'
         'extern const int nano7_media_places;\n'),
        ('    for (int k = 0; nano7_media_on && k < 10; k++) {\n',
         '    for (int k = 0; nano7_media_on && k < nano7_media_places; k++) '
         '{\n'),
    ])

edit_media_places()
# And the place where the OS has no memory left for a picture (nano7_picmem.c).
def edit_picmem():
    sub_file('target/arm/tcg/op_helper.c', 'nano7_picmem_hook',
             'picture memory (TCG)', [
        ('bool nano7_touch_file_hook(uint32_t *r);\n',
         'bool nano7_touch_file_hook(uint32_t *r);\n'
         'bool nano7_picmem_hook(uint32_t *r);\n'),
        ('    if (k == 99 ? nano7_touch_file_hook(env->regs) :\n',
         '    if (k == 99 ? nano7_touch_file_hook(env->regs) :\n'
         '        k == 97 ? nano7_picmem_hook(env->regs) :\n'),
    ])
    sub_file('target/arm/tcg/translate.c', '0x08075214',
             'picture memory (TCG)', [
        ('    if (pc == 0x0818a77c &&\n',
         '    if (pc == 0x08075214 &&\n'
         '        arm_ldl_code(env, &dc->base, pc, dc->sctlr_b) == '
         '0x00004770) {\n'
         '        gen_helper_nano7_media(tcg_env, tcg_constant_i32(97));\n'
         '    }\n'
         '    if (pc == 0x0818a77c &&\n'),
    ])

edit_picmem()
# And where the OS works off its queue of drawing operations (nano7_disp.c).
def edit_disp_queue():
    sub_file('target/arm/tcg/op_helper.c', 'nano7_disp_queue_hook',
             'drawing queue (TCG)', [
        ('bool nano7_picmem_hook(uint32_t *r);\n',
         'bool nano7_picmem_hook(uint32_t *r);\n'
         'bool nano7_disp_queue_hook(uint32_t *r);\n'),
        ('        k == 97 ? nano7_picmem_hook(env->regs) :\n',
         '        k == 97 ? nano7_picmem_hook(env->regs) :\n'
         '        k == 96 ? nano7_disp_queue_hook(env->regs) :\n'),
    ])
    sub_file('target/arm/tcg/translate.c', '0x081baafe',
             'drawing queue (TCG)', [
        ('    if (pc == 0x08075214 &&\n',
         '    if (pc == 0x081baafe &&\n'
         '        arm_ldl_code(env, &dc->base, pc, dc->sctlr_b) == '
         '0x260068a8) {\n'
         '        gen_helper_nano7_media(tcg_env, tcg_constant_i32(96));\n'
         '    }\n'
         '    if (pc == 0x08075214 &&\n'),
    ])

edit_disp_queue()
# And where the OS notes that it is busy, or no longer is (nano7_busy.c).
def edit_busy():
    sub_file('target/arm/tcg/op_helper.c', 'nano7_busy_hook',
             'notes of work (TCG)', [
        ('bool nano7_disp_queue_hook(uint32_t *r);\n',
         'bool nano7_disp_queue_hook(uint32_t *r);\n'
         'bool nano7_busy_hook(uint32_t *r, bool begin);\n'),
        ('        k == 96 ? nano7_disp_queue_hook(env->regs) :\n',
         '        k == 96 ? nano7_disp_queue_hook(env->regs) :\n'
         '        k == 95 || k == 94 ? nano7_busy_hook(env->regs, k == 95) '
         ':\n'),
    ])
    sub_file('target/arm/tcg/translate.c', '0x08035cd2',
             'notes of work (TCG)', [
        ('    if (pc == 0x08075214 &&\n',
         '    if (pc == 0x08035cd2 &&\n'
         '        arm_ldl_code(env, &dc->base, pc, dc->sctlr_b) == '
         '0x90002000) {\n'
         '        gen_helper_nano7_media(tcg_env, tcg_constant_i32(95));\n'
         '    }\n'
         '    if (pc == 0x08055d4c &&\n'
         '        arm_ldl_code(env, &dc->base, pc, dc->sctlr_b) == '
         '0x2500b530) {\n'
         '        gen_helper_nano7_media(tcg_env, tcg_constant_i32(94));\n'
         '    }\n'
         '    if (pc == 0x08075214 &&\n'),
    ])

edit_busy()
# Clock and power gates: most accesses only store or load a word, and each
# picture has some 20 of them. For native-run's stubs (nr_regs) the words are
# as they read: what was never written holds the value that it reads as.
def edit_regfile_field():
    sub_file('hw/arm/nano7_regfile.c', 'nano7_regfile_field',
             'clock gates (stubs)', [
        ('    uint8_t *written;       /* per byte: ever written (read-back vs '
         'fill) */\n',
         '    uint8_t *written;       /* per byte: ever written (read-back vs '
         'fill) */\n'
         '    bool plain;             /* no byte that reads other than kept */'
         '\n'),
        ('static const VMStateDescription vmstate_regfile = {\n',
         'static int nano7_regfile_post_load(void *opaque, int version_id)\n'
         '{\n'
         '    Nano7RegfileState *s = opaque;\n\n'
         '    for (uint32_t i = 0; s->plain && i < s->size; i++) {\n'
         '        if (!s->written[i]) {\n'
         '            s->regs[i] = s->fill;\n'
         '            s->written[i] = 1;\n'
         '        }\n'
         '    }\n'
         '    return 0;\n'
         '}\n\n'
         'static const VMStateDescription vmstate_regfile = {\n'
         '    .post_load = nano7_regfile_post_load,\n'),
        ('unsigned nano7_regfile_peek(const char *name, hwaddr off, '
         'uint32_t *val)\n',
         "/* native-run's stubs: where a register is kept that an access only "
         'loads\n'
         ' * from or stores to. NULL: the access does more. */\n'
         'uint32_t *nano7_regfile_field(const char *name, uint32_t off, '
         'bool wr);\n'
         'uint32_t *nano7_regfile_field(const char *name, uint32_t off, '
         'bool wr)\n'
         '{\n'
         '    Nano7RegfileState *s = regfile_find(name);\n\n'
         '    if (!s || off + 4 > s->size || (s->pgate && (wr || off == 0x7c))'
         ' ||\n'
         '        (off < 256 && ((s->counter_mask | s->ones_mask | '
         's->done_mask) >>\n'
         '                       (off >> 2) & 1)) ||\n'
         '        (wr && off == 0x50 && !strcmp(name, "clkcon"))) {\n'
         '        return NULL;                    /* 0x50: the reboot */\n'
         '    }\n'
         '    if (!s->plain) {\n'
         '        s->plain = true;\n'
         '        nano7_regfile_post_load(s, 1);\n'
         '    }\n'
         '    return (uint32_t *)(s->regs + off);\n'
         '}\n\n'
         'unsigned nano7_regfile_peek(const char *name, hwaddr off, '
         'uint32_t *val)\n'),
    ])

edit_regfile_field()
# The OS's record of its own crash goes into the log and into NANO7_CRASH_LOG.
# The tree's file is an older one with hooks, so take the function from ours.
def edit_crash_note():
    s = (Path(__file__).resolve().parents[2] /
         'src/coldboot-machine-20261201/nano7_regfile.c').read_text()
    fn = s[s.index('/*\n * What the OS noted of its own end'):
           s.index('static void nano7_regfile_write(')]
    flag = '/* the guest asked for a reboot in this run (not in vmstate) */\n'
    old = '        if (cs) {   /* likely return addresses on the stack: the caller */\n'
    sub_file('hw/arm/nano7_regfile.c', 'regfile_crash_note',
             "the OS's crash record", [
        (flag, fn + flag),
        (old, '        regfile_crash_note(mode);\n' + old),
    ])

edit_crash_note()

# Home: save like the key does, then stop the whole process (native execution
# and the boost thread too) until the app sends SIGCONT; the app waits with
# WUNTRACED.  h_park holds this pid while the app wants that.  The app takes it
# back when it is opened again, and the save is dropped; just before the new
# slot gets its name QEMU takes it, and the app has to wait for the stop.
sub_file('hw/arm/nano7_pmu.c', 'nano7_ui_park', 'Home request', [
    ('    lnk.shm->g_beat = 0;', '''    lnk.shm->h_park = lnk.shm->g_saved = 0;
    lnk.shm->g_pid = getpid();
    lnk_parent = getppid();
    lnk.shm->g_beat = 0;'''),
    ('static void link_tick(void *opaque)', '''void nano7_ui_park(Nano7Link *l, bool *resync);     /* nano7_ui.c */
static pid_t lnk_parent;

static void link_tick(void *opaque)'''),
    ('    timer_mod(lnk.timer, qemu_clock_get_ms(QEMU_CLOCK_REALTIME) +\n',
     '''    if (__atomic_load_n(&l->h_park, __ATOMIC_ACQUIRE) == getpid()) {
        nano7_ui_park(l, &s->rtc_resync);
    }
    if (lnk_parent > 1 && getppid() == 1) {     /* the app is gone */
        lnk_parent = 0;
        kill(getpid(), SIGTERM);                /* saves, then ends */
    }
    timer_mod(lnk.timer, qemu_clock_get_ms(QEMU_CLOCK_REALTIME) +
'''),
])
sub_file('hw/arm/nano7_ui.c', 'nano7_ui_park', 'stop after commit', [
    ('#include "nano7_sfb.h"', '''#include "nano7_sfb.h"
#include "nano7_link.h"

static Nano7Link *ui_parking;           /* this save is for Home */
static bool *ui_resync, ui_back;        /* .. and the app is open again */
void nano7_ui_park(Nano7Link *l, bool *resync);

static bool ui_dropped(void)
{
    if (ui_parking &&
        __atomic_load_n(&ui_parking->h_park, __ATOMIC_ACQUIRE) != getpid()) {
        ui_back = true;
    }
    return ui_back;
}'''),
    ('        ok = ui_sync_path(f);\n',
     '        ok = !ui_dropped() && ui_sync_path(f);\n'),
    ('''    ui_slot_remove(old);
    if (rename(dir, old) < 0 && errno != ENOENT) {''',
     '''    if (ui_parking) {
        uint32_t me = getpid();

        if (!__atomic_compare_exchange_n(&ui_parking->h_park, &me, 0, false,
                                         __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
            ui_back = true;
            return false;
        }
    }
    ui_slot_remove(old);
    if (rename(dir, old) < 0 && errno != ENOENT) {'''),
    ('    vm_stop(RUN_STATE_SAVE_VM);\n', '''    vm_stop(RUN_STATE_SAVE_VM);
    n7lz_stop = ui_dropped;
'''),
    ('        ok = ok && nano7_fmc_store_save(nand);\n',
     '        ok = ok && !ui_dropped() && nano7_fmc_store_save(nand);\n'),
    ('        ok = nano7_media_save(med);\n',
     '        ok = !ui_dropped() && nano7_media_save(med);\n'),
    ('    if (getenv("NANO7_SAVE_QUIT")) {', '''    if (ui_parking && ok && running) {
        __atomic_store_n(&ui_parking->g_saved, getpid(), __ATOMIC_RELEASE);
        if (getppid() != 1) {
            kill(getpid(), SIGSTOP);
        }
        if (getppid() == 1) {
            _exit(0);   /* the app is gone (main.m, spawnQemu); all is saved */
        }
        ui_parking->g_saved = 0;
    }
    if (ui_parking) {
        *ui_resync = true;
        nano7_boost(500);
    }
    if (getenv("NANO7_SAVE_QUIT")) {'''),
    ('    case UI_SAVE:\n        ui_save_state("slot0");', '''    case UI_SAVE:
        if (!ui_save_state("slot0") && ui_parking && !ui_back) {
            _exit(1);   /* the app starts a new one from the slot before */
        }
        ui_parking = NULL;
        ui_back = false;'''),
    ('static QEMUTimer *ui_req_timer;', '''void nano7_ui_park(Nano7Link *l, bool *resync)
{
    if (!ui || ui->pending != UI_NONE || ui_load_first || ui_load_failed ||
        nano7_guest_reboot_requested || !runstate_is_running() ||
        !getenv("NANO7_SAVE_ON_EXIT")) {
        return;
    }
    ui_parking = l;
    ui_resync = resync;
    nano7_boost(10000);
    ui_request(UI_SAVE);
}

static QEMUTimer *ui_req_timer;'''),
])

# External NanoApps folder (NANO7_APPS=DIR -> nano7_apps.c): serve /Apps and
# /Library/resident.hbapp from host files, record the latched fingerprint in
# slot0/apps.fp, and when a saved slot's fingerprint differs from the current
# folder, cold-boot with the slot's NAND overlay preserved so the new resident
# loads cleanly without losing user settings or /Data saves.
def edit_apps():
    sub_file('hw/arm/meson.build', 'nano7_apps.c', 'external apps', [
        ("'nano7_share.c', ", "'nano7_share.c', 'nano7_apps.c', "),
    ])
    sub_file('hw/arm/nano7_ui.c', 'nano7_apps.h', 'external apps (states & reboot)', [
        ('#include "nano7_media.h"\n',
         '#include "nano7_media.h"\n#include "nano7_apps.h"\n'
         'static uint8_t *ui_po_data;\n'
         'static void ui_poweron_load(bool wake);\n'),
        ('        ok = !ui_dropped() && nano7_media_save(med);\n    }\n',
         '        ok = !ui_dropped() && nano7_media_save(med);\n    }\n'
         '    if (ok) {\n'
         '        ok = !ui_dropped() && nano7_apps_write_fp(dir);\n'
         '    }\n'),
        ('    /* a loaded state starts with the panel lit (the PMU\'s display-power\n',
         '    {\n'
         '        uint64_t saved_fp = nano7_apps_read_fp(dir);\n'
         '        uint64_t cur_fp = nano7_apps_fp();\n'
         '\n'
         '        g_autofree char *med = g_build_filename(dir, "media.bin", NULL);\n'
         '\n'
         '        /* The factory state (nothing written to the disk, no library) has\n'
         '         * not loaded a resident yet: it takes the new one by itself. */\n'
         '        if (saved_fp != cur_fp && (g_file_test(nand, G_FILE_TEST_EXISTS) ||\n'
         '                                   g_file_test(med, G_FILE_TEST_EXISTS))) {\n'
         '\n'
         '            fprintf(stderr, "[nano7-ui] apps changed (saved %016" PRIx64\n'
         '                    " -> %016" PRIx64 "): rebooting with preserved NAND "\n'
         '                    "and media overlay\\n", saved_fp, cur_fp);\n'
         '            nano7_ui_set_display(true);\n'
         '            vm_stop(RUN_STATE_RESTORE_VM);\n'
         '            nano7_apps_reset();\n'
         '            if (g_file_test(nand, G_FILE_TEST_EXISTS)) {\n'
         '                ok = nano7_fmc_store_load(nand);\n'
         '            }\n'
         '            if (ok) {\n'
         '                ok = nano7_media_load(med);\n'
         '                if (ok) {\n'
         '                    nano7_media_after_reboot();\n'
         '                }\n'
         '            }\n'
         '            if (ok && !ui_load_first && ui_po_data) {\n'
         '                for (i = 0; i < ui->nram; i++) {\n'
         '                    memset(memory_region_get_ram_ptr(ui->ram[i].mr), 0,\n'
         '                           memory_region_size(ui->ram[i].mr));\n'
         '                }\n'
         '                ui_poweron_load(false);\n'
         '                return true;\n'
         '            }\n'
         '            nano7_sfb_hold = false;\n'
         '            first_cpu->halted = 0;\n'
         '            ui_load_failed = !ok;\n'
         '            if (ok) {\n'
         '                nano7_boost(10000);\n'
         '                vm_start();\n'
         '                if (ui->paused) {\n'
         '                    ui_set_paused(true);\n'
         '                }\n'
         '            }\n'
         '            return ok;\n'
         '        }\n'
         '    }\n'
         '    nano7_apps_reset();\n'
         '    /* a loaded state starts with the panel lit (the PMU\'s display-power\n'),
        ('    nano7_nrun_guest_reset();\n',
         '    nano7_nrun_guest_reset();\n    nano7_apps_reset();\n'),
    ])

edit_apps()

# The touch 4 deliberately skips a disk-backed boot snapshot. F1 must
# restore its in-memory power-on state in that configuration.
p = tree / 'hw/arm/nano7_ui.c'
s = p.read_text()
if 'UI_MANUAL_SAVE' not in s:
    for old,new in [
        ('UI_POWERON, UI_STANDBY, UI_WAKE,','UI_POWERON, UI_STANDBY, UI_WAKE, UI_MANUAL_SAVE, UI_MANUAL_LOAD,'),
        ('    case UI_LOAD:\n        ui_load_state("slot0");','''    case UI_MANUAL_SAVE:
        ui_save_state("manual");
        break;
    case UI_MANUAL_LOAD:
        ui_load_state("manual");
        break;
    case UI_LOAD:
        ui_load_state("slot0");'''),
        ('    case Q_KEY_CODE_F1:\n        ui_request(UI_RESET);','''    case Q_KEY_CODE_F1:
        ui_request(ui_po_data && !ui->boot_saved ? UI_POWERON : UI_RESET);
        break;
    case Q_KEY_CODE_F13:
        ui_request(UI_MANUAL_SAVE);
        break;
    case Q_KEY_CODE_F14:
        ui_request(UI_MANUAL_LOAD);''')]:
        if s.count(old)!=1: sys.exit('manual control anchor changed: '+old)
        s=s.replace(old,new)
    p.write_text(s)

# Native execution hooks for nano6.c: guest RAM at fixed addresses, pristine
# sites + cp15 around save/load state, and guest reset teardown.
def edit_nano6_nrun():
    p = tree / 'hw/arm/nano6.c'
    if not p.exists():
        return
    s = p.read_text()
    if 'nano7_nrun.h' in s:
        print('already hooked: hw/arm/nano6.c (nrun)')
        return
    pairs = [
        ('#include "nano7_lz.h"\n',
         '#include "nano7_lz.h"\n#include "nano7_nrun.h"\n'),
        ('''static void nano6_load_vrom(Nano6MachineState *s)
{
    uint8_t *buf = g_malloc(NANO6_VROM_SIZE);''',
         '''static void nano6_init_ram(MemoryRegion *mr, const char *name, uint32_t base,
                           uint32_t size)
{
    void *p = nano7_nrun_ram(base, size);

    if (p) {
        memory_region_init_ram_ptr(mr, NULL, name, size, p);
    } else {
        memory_region_init_ram(mr, NULL, name, size, &error_fatal);
    }
}

static void nano6_load_vrom(Nano6MachineState *s)
{
    uint8_t *buf = nano7_nrun_ram(NANO6_VROM_BASE, NANO6_VROM_SIZE) ?:
                   g_malloc(NANO6_VROM_SIZE);'''),
        ('''    memory_region_init_ram(&s->dram, NULL, "nano6.dram",
                           NANO6_DRAM_SIZE, &error_fatal);
    memory_region_add_subregion(sysmem, NANO6_DRAM_BASE, &s->dram);

    memory_region_init_ram(&s->iram, NULL, "nano6.iram",
                           NANO6_IRAM_SIZE, &error_fatal);''',
         '''    nano6_init_ram(&s->dram, "nano6.dram", NANO6_DRAM_BASE, NANO6_DRAM_SIZE);
    memory_region_add_subregion(sysmem, NANO6_DRAM_BASE, &s->dram);

    nano6_init_ram(&s->iram, "nano6.iram", NANO6_IRAM_BASE, NANO6_IRAM_SIZE);'''),
        ('''    if (s->cpu) {
        tb_flush(CPU(s->cpu));
    }''',
         '''    nano7_nrun_guest_reset();
    if (s->cpu) {
        tb_flush(CPU(s->cpu));
    }'''),
        ('''    vm_stop(RUN_STATE_SAVE_VM);
    n7lz_stop = NULL;
    ok = n7lz_save(dram_f, memory_region_get_ram_ptr(&s->dram),''',
         '''    vm_stop(RUN_STATE_SAVE_VM);
    nano7_nrun_set_pristine(true);
    n7lz_stop = NULL;
    ok = n7lz_save(dram_f, memory_region_get_ram_ptr(&s->dram),'''),
        ('''    if (ok) {
        ok = nano6_fmss_save_overlay(nand_f);
    }
    ok = ok && n6_slot_commit(final);''',
         '''    if (ok) {
        ok = nano6_fmss_save_overlay(nand_f);
    }
    if (ok) {
        ok = nano7_nrun_save_cp15(dir);
    }
    nano7_nrun_set_pristine(false);
    ok = ok && n6_slot_commit(final);'''),
        ('''            n6_save_state(s, "slot0", false);
        }
    }
}
static Notifier n6_exit_notifier''',
         '''#ifdef NANO_SELF_IOS
            n6_save_state(s, "slot0", false);
#else
            bool exiting = cause == SHUTDOWN_CAUSE_HOST_SIGNAL;
            /* Let a pending native IRQ finish before capturing its return
             * frame. Bound the wait when the guest is busy or paused. */
            if (exiting) {
                for (int i = 0; i < 100 && first_cpu && !first_cpu->halted &&
                     runstate_is_running(); ++i) {
                    qemu_mutex_unlock_iothread();
                    g_usleep(1000);
                    qemu_mutex_lock_iothread();
                }
            }
            bool saved = n6_save_state(s, "slot0", exiting);

            /* On touch 4 the generic teardown can crash in a coroutine
             * switch. The app and watchdog send SIGTERM. Keep the VM
             * stopped and leave only after the synchronous slot commit. */
            if (exiting) {
                fflush(stderr);
                _exit(saved ? EXIT_SUCCESS : EXIT_FAILURE);
            }
        } else if (cause == SHUTDOWN_CAUSE_HOST_SIGNAL) {
            /* Never replace a slot while restoring it or after a bad load. */
            fprintf(stderr, "[nano6-state] exit without saving; keeping slot0\\n");
            fflush(stderr);
            _exit(EXIT_FAILURE);
#endif
        }
    }
}
static Notifier n6_exit_notifier'''),
        ('''    vm_stop(RUN_STATE_RESTORE_VM);
    v_before = qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL);''',
         '''    vm_stop(RUN_STATE_RESTORE_VM);
    nano7_nrun_before_load();
    v_before = qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL);'''),
        ('''        ok = n6_load_devices(dev_f);
    }
    if (first_cpu) {''',
         '''        ok = n6_load_devices(dev_f);
        if (ok) {
            nano7_nrun_load_cp15(dir);
            nano7_nrun_after_load();
        }
    }
    if (first_cpu) {'''),
    ]
    for old, new in pairs:
        if s.count(old) != 1:
            sys.exit(f'nano6.c (nrun): anchor count {s.count(old)} for: {old[:60]!r}')
        s = s.replace(old, new)
    p.write_text(s)
    print('hooked: hw/arm/nano6.c (nrun)')

edit_nano6_nrun()

def edit_nano6_sfb():
    sub_file('hw/arm/nano6_lcd.c', 'nano7_sfb.h', 'shared picture + boost', [
        ('#include "nano6_lcd.h"\n',
         '#include "nano6_lcd.h"\n#include "nano7_sfb.h"\n'),
        ('''static void nano6_lcd_push_frame(Nano6DispLcdState *s)
{
    if (s->con) {
        dpy_gfx_update_full(s->con);
    }''',
         '''static void nano6_lcd_push_frame(Nano6DispLcdState *s)
{
    static uint64_t prev_h0, prev_h1;
    static bool prev_valid, prev_off;
    bool changed;

    nano7_boost_frame();
    if (nano7_sfb_on()) {
        nano7_sfb_sent();
        if (s->bl_off) {
            changed = !prev_valid || !prev_off;
        } else {
            const uint64_t *p = (const uint64_t *)s->fb;
            size_t n = sizeof(s->fb) / sizeof(uint64_t);
            uint64_t h0 = 0xcbf29ce484222325ULL, h1 = 0x9e3779b97f4a7c15ULL;
            for (size_t i = 0; i < n; i += 2) {
                uint64_t a = p[i], b = p[i + 1];
                h0 = (h0 ^ a) * 0x100000001b3ULL;
                h1 = ((h1 << 7) | (h1 >> 57)) ^ (b + 0x9e3779b97f4a7c15ULL);
            }
            changed = !prev_valid || prev_off || h0 != prev_h0 || h1 != prev_h1;
            if (changed && !nano7_sfb_hold) {
                prev_h0 = h0;
                prev_h1 = h1;
            }
        }
        if (changed && !nano7_sfb_hold) {
            prev_off = s->bl_off;
            prev_valid = true;
            nano7_sfb_frame(s->bl_off ? NULL : s->fb, 0, NANO6_PANEL_H);
        } else if (nano7_sfb_hold) {
            prev_valid = false;
            nano7_sfb_frame(s->bl_off ? NULL : s->fb, 0, NANO6_PANEL_H);
        }
        if (s->con && nano7_vnc_wanted()) {
            dpy_gfx_update_full(s->con);
        }
    } else if (s->con) {
        dpy_gfx_update_full(s->con);
    }'''),
        ('''    memset(s, 0, sizeof(*s));
    s->attached = true;''',
         '''    nano7_sfb_init();
    memset(s, 0, sizeof(*s));
    s->attached = true;'''),
    ])
    sub_file('hw/arm/nano6.c', 'nano7_sfb.h', 'boost + sfb hold', [
        ('#include "nano7_nrun.h"\n',
         '#include "nano7_nrun.h"\n#include "nano7_sfb.h"\n'),
        ('''    vm_stop(RUN_STATE_SAVE_VM);
    nano7_nrun_set_pristine(true);''',
         '''    nano7_boost(10000);
    vm_stop(RUN_STATE_SAVE_VM);
    nano7_nrun_set_pristine(true);'''),
        ('''    vm_stop(RUN_STATE_RESTORE_VM);
    nano7_nrun_before_load();''',
         '''    nano7_boost(10000);
    nano7_sfb_hold = true;
    vm_stop(RUN_STATE_RESTORE_VM);
    nano7_nrun_before_load();'''),
        ('''        nano7_clock_after_load(delta);
        nano6_lcd_refresh();''',
         '''        nano7_clock_after_load(delta);
        nano7_sfb_hold = false;
        nano6_lcd_refresh();'''),
        ('''    } else {
        s->load_failed = true;
    }''',
         '''    } else {
        nano7_sfb_hold = false;
        s->load_failed = true;
    }'''),
    ])

edit_nano6_sfb()
