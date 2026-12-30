// SPDX-License-Identifier: MIT
/* what nano7_diskfs.c and nano7_lists.c use of QEMU's; the two clocks are the
 * test's (nano.c) */
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#include <glib.h>
#include <glib/gstdio.h>
#define QEMU_PACKED __attribute__((packed))
#define DIV_ROUND_UP(n, d) (((n) + (d) - 1) / (d))
#define ARRAY_SIZE(x) ((int)(sizeof(x) / sizeof((x)[0])))
time_t test_time(time_t *t);
gint64 test_mono(void);
#ifndef REAL_TIME
#define time(x) test_time(x)
#define g_get_monotonic_time() test_mono()
#endif
