/* ns_sim.c — the nano's memory, simulated on a host (build with -DNS_SIM).
 *
 * Every allocation the nano would make from the OS heap goes through a buddy-allocator
 * MODEL of that heap: 8 MB, with 811 KB already taken so that at app start it reports what
 * the device reports (free ~7.38 MB, largest block 4 MB). The model decides whether an
 * allocation would have succeeded on the iPod; the memory itself comes from malloc, so
 * AddressSanitizer still catches any out-of-bounds access. SQLite gets the same fixed
 * memsys5 arena it gets on the device. */
#include "ns.h"
#include "ns_fs.h"
#include "sqlite3.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MIN_ORDER 5
#define MAX_ORDER 23                       /* 8 MB */
typedef struct { uint32_t *v; int n, cap; } olist;
static olist s_free[MAX_ORDER + 1];
typedef struct { void *p; uint32_t off, size; int order; } rec;
static rec *s_recs; static int s_nrec, s_caprec;
static bool s_init;
static uint64_t s_used, s_peak_used; static uint32_t s_min_largest = 0xffffffffu;
static int s_failures;

static void ol_push(olist *l, uint32_t off)
{
    if (l->n == l->cap) { l->cap = l->cap ? l->cap * 2 : 16; l->v = realloc(l->v, l->cap * sizeof *l->v); }
    l->v[l->n++] = off;
}
static bool ol_remove(olist *l, uint32_t off)
{
    for (int i = 0; i < l->n; i++) if (l->v[i] == off) { l->v[i] = l->v[--l->n]; return true; }
    return false;
}
static bool ol_pop_lowest(olist *l, uint32_t *off)
{
    if (!l->n) return false;
    int best = 0;
    for (int i = 1; i < l->n; i++) if (l->v[i] < l->v[best]) best = i;
    *off = l->v[best]; l->v[best] = l->v[--l->n];
    return true;
}
static int order_for(uint32_t n) { int o = MIN_ORDER; while (o <= MAX_ORDER && (1u << o) < n) o++; return o; }
static bool model_alloc(uint32_t n, uint32_t *off, int *order)
{
    int want = order_for(n ? n : 1);
    if (want > MAX_ORDER) return false;
    int o = want;
    while (o <= MAX_ORDER && !s_free[o].n) o++;
    if (o > MAX_ORDER) return false;
    uint32_t base; ol_pop_lowest(&s_free[o], &base);
    while (o > want) { o--; ol_push(&s_free[o], base + (1u << o)); }
    *off = base; *order = want;
    return true;
}
static void model_free(uint32_t off, int order)
{
    while (order < MAX_ORDER) {
        uint32_t buddy = off ^ (1u << order);
        if (!ol_remove(&s_free[order], buddy)) break;
        if (buddy < off) off = buddy;
        order++;
    }
    ol_push(&s_free[order], off);
}
static uint32_t largest(void) { for (int o = MAX_ORDER; o >= MIN_ORDER; o--) if (s_free[o].n) return 1u << o; return 0; }
static uint64_t freebytes(void) { uint64_t t = 0; for (int o = MIN_ORDER; o <= MAX_ORDER; o++) t += (uint64_t)s_free[o].n << o; return t; }

static void sim_init(void)
{
    if (s_init) return;
    s_init = true;
    ol_push(&s_free[MAX_ORDER], 0);
    static const uint32_t os_blocks[] = { 512u << 10, 256u << 10, 32u << 10, 8u << 10, 2u << 10, 1u << 10 };
    for (size_t i = 0; i < sizeof os_blocks / sizeof os_blocks[0]; i++) { uint32_t off; int o; model_alloc(os_blocks[i], &off, &o); }
}
static void *sim_alloc(uint32_t n, bool loud)
{
    sim_init();
    uint32_t off; int order;
    if (!model_alloc(n, &off, &order)) {
        s_failures++;
        if (loud) ns_log("alloc %u KB failed (largest %u KB)", n >> 10, largest() >> 10);
        return NULL;
    }
    void *p = malloc(n ? n : 1);
    if (s_nrec == s_caprec) { s_caprec = s_caprec ? s_caprec * 2 : 256; s_recs = realloc(s_recs, s_caprec * sizeof *s_recs); }
    s_recs[s_nrec++] = (rec){ p, off, n, order };
    s_used += 1u << order;
    if (s_used > s_peak_used) s_peak_used = s_used;
    uint32_t l = largest(); if (l < s_min_largest) s_min_largest = l;
    return p;
}
static rec *find(void *p) { for (int i = s_nrec - 1; i >= 0; i--) if (s_recs[i].p == p) return &s_recs[i]; return NULL; }
static void sim_free(void *p)
{
    if (!p) return;
    rec *r = find(p);
    if (!r) { fprintf(stderr, "SIM: free of unknown pointer %p\n", p); abort(); }
    model_free(r->off, r->order);
    s_used -= 1u << r->order;
    free(r->p);
    *r = s_recs[--s_nrec];
}

void *ns_mem_alloc(uint32_t n) { return sim_alloc(n, true); }
void  ns_mem_free(void *p) { sim_free(p); }
void *ns_mem_realloc(void *p, uint32_t n)
{
    void *q = sim_alloc(n, true);
    if (q && p) { rec *r = find(p); memcpy(q, p, r->size < n ? r->size : n); sim_free(p); }
    return q;
}
void *ns_art_arena_grab(uint32_t n) { return sim_alloc(n, false); }
void  ns_art_arena_release(void *p) { sim_free(p); }
uint32_t ns_heap_free_kb(void) { sim_init(); return (uint32_t)(freebytes() >> 10); }
uint32_t ns_heap_largest_kb(void) { sim_init(); return largest() >> 10; }

/* the file objects the nano allocates per open file (0x60 object + 0x1010 cache, + handle) */
void *ns_sim_fobj_alloc(void) { return sim_alloc(0x60 + 0x1010, true); }
void  ns_sim_fobj_free(void *p) { sim_free(p); }

/* ---- SQLite: same sizing rule and memsys5 arena as ns_port_nano.c */
static void *s_arena;
bool ns_sqlmem_configure(void *block, uint32_t size);
void ns_sqlmem_report(void);
bool ns_sqlite_setup(uint32_t ntracks)
{
    uint32_t big = largest(), total = (uint32_t)freebytes();
    uint32_t size = (1u << 20) + ntracks * 2048u;           /* measured in the simulator: see tests/README */
    if (size > big) size = big;
    if (total < size + (1u << 20)) size = total > (2u << 20) ? total - (1u << 20) : 0;
    if (size > big) size = big;
    if (size < (1u << 20)) { ns_log("heap too small for sqlite: largest %u KB", big >> 10); return false; }
    /* measured: ~0.2 pages of 4 KB per track + ~60 schema pages, in the 70% page-cache share */
    uint32_t need = (((60u + ntracks / 5u) * 4400u) / 7u) * 10u;
    if (size < need) { ns_log("not enough memory for %u tracks: need %u KB, have %u KB; library left as it was", ntracks, need >> 10, size >> 10); return false; }
    s_arena = sim_alloc(size, true);
    if (!s_arena) { ns_log("sqlite block alloc failed (%u KB)", size >> 10); return false; }
    if (ns_sqlmem_configure(s_arena, size)) return true;
    sqlite3_shutdown(); sim_free(s_arena); s_arena = NULL;
    return false;
}
void ns_sqlite_teardown(void)
{
    ns_sqlmem_report();
    sqlite3_shutdown();
    if (s_arena) { sim_free(s_arena); s_arena = NULL; }
}

void ns_sim_report(void)
{
    fprintf(stderr, "SIM: peak OS-heap use %llu KB, smallest largest-block %u KB, failed allocations %d, still allocated %d\n",
            (unsigned long long)(s_peak_used >> 10), s_min_largest >> 10, s_failures, s_nrec);
}
