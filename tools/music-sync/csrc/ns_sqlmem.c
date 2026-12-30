/* ns_sqlmem.c — carve one memory block into SQLite's page cache + general heap.
 *
 * memsys5 rounds every allocation up to a power of two, so a 4 KB page plus its ~200-byte
 * cache header would take an 8 KB slot. A dedicated page cache with exact-size slots avoids
 * that. Shared by the nano (block from the OS heap) and the simulator. */
#include "sqlite3.h"
#include "ns.h"

bool ns_sqlmem_configure(void *block, uint32_t size)
{
    int hdr = 0;
    sqlite3_config(SQLITE_CONFIG_PCACHE_HDRSZ, &hdr);
    int slot = (4096 + hdr + 15) & ~15;
    uint32_t cache_bytes = size / 10 * 7;                  /* 70% pages, 30% everything else */
    int nslots = (int)(cache_bytes / (uint32_t)slot);
    cache_bytes = (uint32_t)nslots * (uint32_t)slot;
    uint8_t *p = block;
    int rc1 = sqlite3_config(SQLITE_CONFIG_PAGECACHE, p, slot, nslots);
    int rc2 = sqlite3_config(SQLITE_CONFIG_HEAP, p + cache_bytes, (int)(size - cache_bytes), 32);
    if (rc1 != SQLITE_OK || rc2 != SQLITE_OK) { ns_log("sqlite_config failed rc=%d/%d", rc1, rc2); return false; }
    if (sqlite3_initialize() != SQLITE_OK) { ns_log("sqlite init failed"); return false; }
    ns_log("sqlite %u KB: %d pages + %u KB heap", size >> 10, nslots, (size - cache_bytes) >> 10);
    return true;
}
void ns_sqlmem_report(void)
{
    sqlite3_int64 cur = 0, hi = 0, pc = 0, pchi = 0, of = 0, ofhi = 0;
    sqlite3_status64(SQLITE_STATUS_MEMORY_USED, &cur, &hi, 0);
    sqlite3_status64(SQLITE_STATUS_PAGECACHE_USED, &pc, &pchi, 0);
    sqlite3_status64(SQLITE_STATUS_PAGECACHE_OVERFLOW, &of, &ofhi, 0);
    ns_log("sqlite peak: heap %u KB, pages %d, page overflow %u KB", (unsigned)(hi >> 10), (int)pchi, (unsigned)(ofhi >> 10));
}
