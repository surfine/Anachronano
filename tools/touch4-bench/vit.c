// SPDX-License-Identifier: MIT
/*
 * vit -- one line of vital signs of the touch 4: free memory and disk, and
 * for the processes that belong to NanoOnTouch4 (and two of iOS's) resident
 * size, threads and processor time. iOS 5 has neither ps nor top.
 */
#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <time.h>
#include <sys/param.h>
#include <sys/mount.h>
#include <mach/mach.h>
#include <mach/mach_time.h>

struct taskinfo {                       /* struct proc_taskinfo */
    uint64_t virtual, resident, user, system, tuser, tsystem;
    int32_t policy, faults, pageins, cow, sent, received, mach, unix_, csw;
    int32_t threads, running, priority;
};

int proc_listpids(uint32_t type, uint32_t arg, void *buf, int size);
int proc_pidinfo(int pid, int flavor, uint64_t arg, void *buf, int size);
int proc_name(int pid, void *buf, uint32_t size);

int main(void)
{
    static const char *const want[] = {
        "qemu", "NanoOnTouch4", "mbxgpu", "mediadec", "pixosync",
        "SpringBoard", "mediaserverd",
    };
    static int pid[2048];
    int n = proc_listpids(1, 0, pid, sizeof(pid)) / sizeof(pid[0]);
    mach_msg_type_number_t count = HOST_VM_INFO_COUNT;
    mach_timebase_info_data_t tb;
    vm_statistics_data_t vm;
    struct statfs fs;
    time_t now = time(NULL);
    char clock[32];

    mach_timebase_info(&tb);
    strftime(clock, sizeof(clock), "%H:%M:%S", localtime(&now));
    statfs("/private/var", &fs);
    host_statistics(mach_host_self(), HOST_VM_INFO, (host_info_t)&vm, &count);
    printf("%s free %u+%u MB, wired %u, /var %llu MB |", clock,
           vm.free_count / 256, vm.inactive_count / 256, vm.wire_count / 256,
           (unsigned long long)fs.f_bavail * fs.f_bsize >> 20);
    for (unsigned w = 0; w < sizeof(want) / sizeof(want[0]); w++) {
        for (int i = 0; i < n; i++) {
            struct taskinfo t;
            char name[64] = "";

            if (!pid[i]) {
                continue;
            }
            proc_name(pid[i], name, sizeof(name));
            if (strncmp(name, want[w], strlen(want[w])) ||
                proc_pidinfo(pid[i], 4, 0, &t, sizeof(t)) < (int)sizeof(t)) {
                continue;
            }
            printf(" %.12s/%d %.1f MB %d threads %.0f s;", name, pid[i],
                   t.resident / 1048576., t.threads,
                   (double)(t.user + t.system) * tb.numer / tb.denom / 1e9);
        }
    }
    printf("\n");
    return 0;
}
