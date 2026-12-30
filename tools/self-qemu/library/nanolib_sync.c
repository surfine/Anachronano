/*
 * nanolib_sync.c: NanoSync's library builder (the nano7-untether music-sync
 * core) behind the nanolib API, and the whole "songs -> library NAND" step.
 */
#include "nanolib.h"

#include <errno.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>

#include "ns.h"
#include "ns_lib.h"

static nanolib_log_fn log_fn;
static void *log_ctx;

/* NanoSync's log sink */
void ns_log(const char *fmt, ...)
{
    char buf[160];
    va_list ap;

    va_start(ap, fmt);
    ns_vformat(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    if (log_fn) {
        log_fn(log_ctx, buf);
    }
}

static int mkdirs(const char *path)
{
    char p[1024];
    size_t n = strlen(path);

    if (n >= sizeof(p)) {
        return -1;
    }
    memcpy(p, path, n + 1);
    for (size_t i = 1; i <= n; i++) {
        if (p[i] == '/' || !p[i]) {
            char c = p[i];
            p[i] = 0;
            if (mkdir(p, 0755) < 0 && errno != EEXIST) {
                return -1;
            }
            p[i] = c;
        }
    }
    return 0;
}

int nanolib_make_library(const char *base_nand, const char *stage,
                         const char *out_nand, nanolib_log_fn fn, void *ctx,
                         int *tracks, char *err, size_t errlen)
{
    char guid[17], path[1024];
    ns_lib_stats st = { 0 };
    FILE *f;
    int n;

    if (err && errlen) {
        err[0] = 0;
    }
    if (nanolib_nand_guid(base_nand, guid)) {
        snprintf(err, errlen, "no FireWire GUID in %s", base_nand);
        return -1;
    }
    snprintf(path, sizeof(path), "%s/Apps/Data/NanoSync", stage);
    if (mkdirs(path) < 0) {
        snprintf(err, errlen, "cannot create %s: %s", path, strerror(errno));
        return -1;
    }
    snprintf(path, sizeof(path), "%s/Apps/Data/NanoSync/guid.txt", stage);
    if (!(f = fopen(path, "w")) || fputs(guid, f) < 0 || fclose(f)) {
        snprintf(err, errlen, "cannot write %s", path);
        return -1;
    }
    log_fn = fn;
    log_ctx = ctx;
    n = ns_lib_sync(stage, &st, true);
    log_fn = NULL;
    if (n < 0 && n != NS_LIB_UNCHANGED) {
        snprintf(err, errlen, "the library builder failed (%d)", n);
        return -1;
    }
    if (tracks) {
        *tracks = st.tracks;
    }
    return nanolib_nand_build(base_nand, stage, out_nand, err, errlen);
}
