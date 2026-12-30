// SPDX-License-Identifier: MIT
/*
 * settle [SECONDS] -- write copied files out, then wait until the processor of
 * the touch 4 is idle: twice in a row half a second of which 92 % is idle, or
 * SECONDS (25) are over.
 */
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <mach/mach.h>
#include <mach/mach_time.h>

int main(int argc, char **argv)
{
    int max = argc > 1 ? atoi(argv[1]) : 25, quiet = 0;
    mach_timebase_info_data_t tb;
    double ms, start, now, last = 0, idle, last_idle = -1;

    mach_timebase_info(&tb);
    ms = (double)tb.numer / tb.denom / 1e6;
    start = mach_absolute_time() * ms;
    sync();
    for (;;) {
        host_cpu_load_info_data_t load;
        mach_msg_type_number_t n = HOST_CPU_LOAD_INFO_COUNT;

        now = mach_absolute_time() * ms;
        host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO,
                        (host_info_t)&load, &n);
        idle = load.cpu_ticks[CPU_STATE_IDLE] * 10.0;       /* 100 Hz */
        if (last_idle >= 0) {
            quiet = (idle - last_idle) / (now - last) > .92 ? quiet + 1 : 0;
        }
        last_idle = idle;
        last = now;
        if (quiet >= 2 || now - start > max * 1000) {
            break;
        }
        usleep(500000);
    }
    printf("settled after %.1f s\n", (now - start) / 1000);
    return 0;
}
