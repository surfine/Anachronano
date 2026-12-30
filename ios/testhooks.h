// SPDX-License-Identifier: MIT
/*
 * testhooks.h -- what a test build of the app (NANO_TEST, made by
 * tools/touch4-bench/bench.sh) does differently.  Files in rt/ap/ on the
 * touch 4 stand in for what a test cannot do to the device:
 *
 *   nounity   neither takes a song from iOS's Music nor gives one back
 *   batt      PERCENT 0|1|2: battery, on battery / charges / full; -1 unknown
 *   accel     FREQ AX AY AZ [BX BY BZ]: the accelerometer, in g: A sin(FREQ)
 *             added to B, or to what the device has
 *
 * Play counts and stars wait in rt/media/; with rt/media/stats-on they go into
 * a copy of iOS's library, rt/mlc/.  Without NANO_TEST nothing of this is in
 * the app.
 */
#ifndef NANO_TESTHOOKS_H
#define NANO_TESTHOOKS_H
#ifdef NANO_TEST
#include <stdio.h>
#include <unistd.h>

#define TEST_DIR        "/var/mobile/nanoontouch4/rt/"
#define NANO_STATS_DB   TEST_DIR "mlc/MediaLibrary.sqlitedb"

static inline int test_alone(void)
{
    return access(TEST_DIR "ap/nounity", F_OK) == 0;
}

/* the numbers in rt/ap/NAME; how many there are */
static inline int test_read(const char *name, double *v, int max)
{
    char path[128];
    FILE *f;
    int n = 0;

    snprintf(path, sizeof(path), TEST_DIR "ap/%s", name);
    f = fopen(path, "r");
    if (f) {
        while (n < max && fscanf(f, "%lf", &v[n]) == 1) {
            n++;
        }
        fclose(f);
    }
    return n;
}
#endif
#endif
