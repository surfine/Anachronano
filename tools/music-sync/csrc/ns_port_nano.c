/* ns_port_nano.c — SQLite on the nano: no OS, no files. The databases are built in
 * memory and serialized, so the VFS only has to provide randomness, sleep and time. */
#include "sqlite3.h"
#include "ns.h"
#include "ns_fs.h"
#include "hb_sdk.h"
#include "hb_heap.h"
#include <string.h>

/* ---- stub VFS ---- */
static int vfs_open(sqlite3_vfs *v, const char *name, sqlite3_file *f, int flags, int *out)
{ (void)v; (void)name; (void)f; (void)flags; (void)out; return SQLITE_CANTOPEN; }
static int vfs_delete(sqlite3_vfs *v, const char *name, int sync) { (void)v; (void)name; (void)sync; return SQLITE_OK; }
static int vfs_access(sqlite3_vfs *v, const char *name, int flags, int *res) { (void)v; (void)name; (void)flags; *res = 0; return SQLITE_OK; }
static int vfs_fullpath(sqlite3_vfs *v, const char *name, int n, char *out) { (void)v; sqlite3_snprintf(n, out, "%s", name); return SQLITE_OK; }
static int vfs_randomness(sqlite3_vfs *v, int n, char *out)
{
    (void)v;
    static uint32_t seed = 0x9e3779b9u;
    seed ^= hb_time_uptime_us();
    for (int i = 0; i < n; i++) { seed = seed * 1103515245u + 12345u; out[i] = (char)(seed >> 16); }
    return n;
}
static int vfs_sleep(sqlite3_vfs *v, int us) { (void)v; (void)us; return 0; }
static int vfs_curtime64(sqlite3_vfs *v, sqlite3_int64 *out)
{
    (void)v;
    *out = (sqlite3_int64)(ns_time_now() + 210866760000LL) * 1000;   /* unix -> julian day ms */
    return SQLITE_OK;
}
static int vfs_curtime(sqlite3_vfs *v, double *out) { sqlite3_int64 t; vfs_curtime64(v, &t); *out = (double)t / 86400000.0; return SQLITE_OK; }
static int vfs_lasterr(sqlite3_vfs *v, int n, char *out) { (void)v; if (n > 0) out[0] = 0; return 0; }

static sqlite3_vfs s_vfs = {
    .iVersion = 2, .szOsFile = 0, .mxPathname = 512, .zName = "nano",
    .xOpen = vfs_open, .xDelete = vfs_delete, .xAccess = vfs_access, .xFullPathname = vfs_fullpath,
    .xRandomness = vfs_randomness, .xSleep = vfs_sleep, .xCurrentTime = vfs_curtime,
    .xGetLastError = vfs_lasterr, .xCurrentTimeInt64 = vfs_curtime64,
};
int sqlite3_os_init(void) { return sqlite3_vfs_register(&s_vfs, 1); }
int sqlite3_os_end(void) { return SQLITE_OK; }

/* ---- heap: one arena from the OS heap, memsys5 inside it ---- */
static void *s_arena;
bool ns_sqlmem_configure(void *block, uint32_t size);
void ns_sqlmem_report(void);
bool ns_sqlite_setup(uint32_t ntracks)
{
    uint32_t big = hb_os_heap_largest(), total = (uint32_t)hb_os_heap_free();
    uint32_t size = (1u << 20) + ntracks * 2048u;           /* measured in the simulator: see tests/README */
    if (size > big) size = big;
    if (total < size + (1u << 20)) size = total > (2u << 20) ? total - (1u << 20) : 0;
    if (size > big) size = big;
    if (size < (1u << 20)) { ns_log("heap too small for sqlite: largest %u KB", big >> 10); return false; }
    /* measured: ~0.2 pages of 4 KB per track + ~60 schema pages, in the 70% page-cache share */
    uint32_t need = (((60u + ntracks / 5u) * 4400u) / 7u) * 10u;
    if (size < need) { ns_log("not enough memory for %u tracks: need %u KB, have %u KB; library left as it was", ntracks, need >> 10, size >> 10); return false; }
    s_arena = hb_os_alloc(size);
    if (!s_arena) { ns_log("sqlite block alloc failed (%u KB)", size >> 10); return false; }
    if (ns_sqlmem_configure(s_arena, size)) return true;
    sqlite3_shutdown(); hb_os_free(s_arena); s_arena = NULL;
    return false;
}
void ns_sqlite_teardown(void)
{
    ns_sqlmem_report();
    sqlite3_shutdown();
    if (s_arena) { hb_os_free(s_arena); s_arena = NULL; }
}
