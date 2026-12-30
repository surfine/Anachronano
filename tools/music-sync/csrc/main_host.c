/* main_host.c — run the nanosync core on a Mac / Linux box against a folder laid out like
 * the nano's volume (Music/, Audiobooks/, iPod_Control/). */
#include "ns.h"
#include "ns_lib.h"
#include <stdio.h>
#include <stdarg.h>
#include <stdlib.h>

void ns_log(const char *fmt, ...)
{
    char buf[160];                                   /* same formatter + line cap as the nano app */
    va_list ap; va_start(ap, fmt); ns_vformat(buf, sizeof buf, fmt, ap); va_end(ap);
    fprintf(stderr, "%s\n", buf);
}

#ifdef NS_SIM
void ns_sim_report(void);
uint32_t ns_heap_free_kb(void);
uint32_t ns_heap_largest_kb(void);
#endif
int main(int argc, char **argv)
{
    if (argc < 2) { fprintf(stderr, "usage: nanosync <volume root> [runs]\n"); return 2; }
    int runs = argc > 2 ? atoi(argv[2]) : 1, rc = 0;
    for (int r = 0; r < runs; r++) {
#ifdef NS_SIM
        ns_log("heap free %u KB, largest %u KB", ns_heap_free_kb(), ns_heap_largest_kb());
#endif
        ns_lib_stats st = {0};
        int n = ns_lib_sync(argv[1], &st, getenv("NS_FORCE") != NULL);
        if (n == NS_LIB_UNCHANGED) { printf("unchanged\n"); continue; }
        if (n < 0) { fprintf(stderr, "build failed\n"); rc = 1; }
        printf("tracks=%d covers=%d stats_carried=%d\n", st.tracks, st.covers, st.carried);
#ifdef NS_SIM
        ns_sim_report();
#endif
    }
    return rc;
}
