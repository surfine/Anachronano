// SPDX-License-Identifier: MIT
/* tfp0 -- does this jailbreak give root the kernel task port? Reads one
 * word of kernel memory (the Mach-O magic at the kernel base); read only. */
#include <mach/mach.h>
#include <stdio.h>
kern_return_t mach_vm_read_overwrite(vm_map_t, mach_vm_address_t, mach_vm_size_t, mach_vm_address_t, mach_vm_size_t *);
int main(void)
{
    mach_port_t k = MACH_PORT_NULL;
    kern_return_t kr = task_for_pid(mach_task_self(), 0, &k);
    printf("task_for_pid(0): %d port 0x%x\n", kr, k);
    if (kr) return 1;
    for (unsigned base = 0x80000000u; base < 0x80400000u; base += 0x1000) {
        uint32_t w = 0; vm_size_t n = 0;
        if (vm_read_overwrite(k, base, 4, (vm_address_t)&w, &n) == KERN_SUCCESS && w == 0xfeedface) {
            printf("kernel Mach-O header at 0x%08x\n", base); return 0;
        }
    }
    printf("no kernel header found in 0x80000000..0x80400000\n");
    return 0;
}
