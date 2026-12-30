// SPDX-License-Identifier: MIT
/* nrprobe: one-question-per-run host checks for the native-run design.
 * Run each test in its own process under the watchdog (devrun.sh).
 *   nrprobe cost    signal round-trip cost (SIGILL, SIGSEGV)
 *   nrprobe enc     do 0xff00000a (ARM) / 0xde46 (Thumb) raise SIGILL?
 *   nrprobe vfp     is the VFP state in the signal frame?
 *   nrprobe map     fixed-address hints + drop LINKEDIT, then use libc
 *   nrprobe low     read inside __PAGEZERO (linked with a 1 MB page zero)
 *   nrprobe hi      fault kind for 0x88000000 / 0x3e000000 / exec faults
 *   nrprobe priv    user-mode behaviour of mrs/cps/cp15 barrier/wfi/p14
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <signal.h>
#include <pthread.h>
#include <unistd.h>
#include <sys/mman.h>
#include <sys/time.h>
#include <sys/ucontext.h>
#include <libkern/OSCacheControl.h>

static volatile unsigned nsig, lastsig, lastaddr, lastpc, skip = 4;
static unsigned vfpseen[8];

static void handler(int sig, siginfo_t *si, void *ucv)
{
    ucontext_t *uc = ucv;
    nsig++; lastsig = sig; lastaddr = (unsigned)si->si_addr;
    lastpc = uc->uc_mcontext->__ss.__pc;
    memcpy(vfpseen, &uc->uc_mcontext->__fs.__r[16], sizeof vfpseen); /* d8.. */
    uc->uc_mcontext->__ss.__pc += (uc->uc_mcontext->__ss.__cpsr & 0x20) ? 2 : skip;
}

static double now(void)
{
    struct timeval tv; gettimeofday(&tv, NULL);
    return tv.tv_sec + tv.tv_usec * 1e-6;
}

__attribute__((noinline, target("arm"))) static unsigned load(unsigned a)
{
    return *(volatile unsigned *)a;
}
__attribute__((noinline, target("arm"))) static void udf_arm(void)
{
    asm volatile(".word 0xe7f000f0");
}
__attribute__((noinline, target("arm"))) static void ff_arm(void)
{
    asm volatile(".word 0xff00000a");
}
__attribute__((noinline, target("thumb"))) static void udf_thumb(void)
{
    asm volatile(".short 0xde46\n nop");
}
__attribute__((noinline, target("arm"))) static unsigned mrs_cpsr(void)
{
    unsigned v; asm volatile("mrs %0, cpsr" : "=r"(v)); return v;
}

static void *thr(void *a) { return (void *)((long)a + 1); }

int main(int argc, char **argv)
{
    const char *t = argc > 1 ? argv[1] : "";
    static char altstack[65536];
    stack_t ss = { .ss_sp = altstack, .ss_size = sizeof altstack };
    struct sigaction sa; memset(&sa, 0, sizeof sa);
    sigaltstack(&ss, NULL);
    sa.sa_sigaction = handler; sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sigaction(SIGSEGV, &sa, NULL); sigaction(SIGBUS, &sa, NULL);
    sigaction(SIGILL, &sa, NULL); sigaction(SIGSYS, &sa, NULL);
    setvbuf(stdout, NULL, _IONBF, 0);

    if (!strcmp(t, "cost")) {
        int n = 20000; double a = now();
        for (int i = 0; i < n; i++) udf_arm();
        double b = now();
        for (int i = 0; i < n; i++) load(0x3c700000);
        double c = now();
        printf("SIGILL %.2f us/trap, SIGSEGV %.2f us/trap (n=%u, %u signals)\n",
               (b - a) / n * 1e6, (c - b) / n * 1e6, n, nsig);
        /* baseline: a getpid syscall and an empty call */
        a = now(); for (int i = 0; i < 200000; i++) getppid(); b = now();
        printf("syscall %.2f us\n", (b - a) / 200000 * 1e6);
    } else if (!strcmp(t, "enc")) {
        nsig = 0; ff_arm();
        printf("0xff00000a: %u signal(s), sig %u pc %08x\n", nsig, lastsig, lastpc);
        nsig = 0; udf_thumb();
        printf("0xde46:     %u signal(s), sig %u pc %08x\n", nsig, lastsig, lastpc);
    } else if (!strcmp(t, "vfp")) {
        volatile double d = 1234.5;
        asm volatile("vldr d8, [%0]\n .word 0xe7f000f0" : : "r"(&d) : "d8");
        double got; memcpy(&got, vfpseen, 8);
        printf("frame d8 = %g (want 1234.5), sizeof mcontext %u\n", got,
               (unsigned)sizeof(*((ucontext_t *)0)->uc_mcontext));
    } else if (!strcmp(t, "map")) {
        static const struct { unsigned a, len; } want[] = {
            { 0x08000000, 0x04000000 }, { 0x20000000, 0x40000 },
            { 0x22000000, 0x40000 }, { 0x07f00000, 0x100000 },
            { 0x21f00000, 0x10000 } };
        for (unsigned i = 0; i < sizeof want / sizeof want[0]; i++) {
            void *p = mmap((void *)want[i].a, want[i].len,
                           PROT_READ | PROT_WRITE | PROT_EXEC,
                           MAP_PRIVATE | MAP_ANON, -1, 0);
            printf("want %08x len %08x -> %p %s\n", want[i].a, want[i].len, p,
                   p == (void *)want[i].a ? "ok" : "MOVED");
            if (p == (void *)want[i].a) {
                ((unsigned *)p)[0] = 0xe12fff1e;          /* bx lr */
                sys_icache_invalidate(p, 4);
                ((void (*)(void))p)();
            }
        }
        printf("exec in mapped regions ok; munmap LINKEDIT part...\n");
        int r = munmap((void *)0x38000000, 0x02000000);
        printf("munmap -> %d\n", r);
        nsig = 0; load(0x38900000);
        printf("read 0x38900000: %u signal(s) addr %08x\n", nsig, lastaddr);
        /* libc after the unmap */
        char *m = malloc(8 << 20); memset(m, 1, 8 << 20);
        pthread_t th; void *rv = 0;
        pthread_create(&th, NULL, thr, (void *)41); pthread_join(th, &rv);
        FILE *f = fopen("probe.tmp", "w"); fprintf(f, "x%d\n", 5); fclose(f);
        char buf[64]; snprintf(buf, sizeof buf, "%f %s", 3.25, getenv("HOME"));
        printf("libc ok: malloc %p thread %ld snprintf '%s'\n", m, (long)rv, buf);
        usleep(1000); unlink("probe.tmp");
        printf("done\n");
    } else if (!strcmp(t, "low")) {
        nsig = 0; unsigned v = load(0x00008000);
        printf("read 0x8000: %u signal(s) addr %08x sig %u val %08x\n",
               nsig, lastaddr, lastsig, v);
        printf("main at %p\n", (void *)main);
    } else if (!strcmp(t, "hi")) {
        nsig = 0; load(0x88000010);
        printf("read 0x88000010: %u signal(s) sig %u addr %08x\n", nsig, lastsig, lastaddr);
        nsig = 0; unsigned v = load(0x3e000000);
        printf("read 0x3e000000: %u signal(s) val %08x\n", nsig, v);
        nsig = 0; v = load(0x3a000000);
        printf("read 0x3a000000: %u signal(s) val %08x\n", nsig, v);
        nsig = 0; v = load(0x3a600000);
        printf("read 0x3a600000: %u signal(s) val %08x\n", nsig, v);
        /* exec fault: jump to a readable, non-executable page */
        unsigned *p = mmap(0, 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
        p[0] = 0xe12fff1e; p[1] = 0xe12fff1e;
        nsig = 0; skip = 0;
        /* handler cannot skip; make page executable on first fault instead */
        printf("exec fault test at %p (expect 1 signal then loop -> watchdog)\n", p);
    } else if (!strcmp(t, "priv")) {
        printf("mrs cpsr = %08x\n", mrs_cpsr());
        nsig = 0; asm volatile(".word 0xf10c0080");      /* cpsid i (ARM) */
        printf("cpsid i: %u signal(s); cpsr after = %08x\n", nsig, mrs_cpsr());
        nsig = 0; asm volatile("mcr p15, 0, r0, c7, c10, 4");
        printf("cp15 dsb: %u signal(s)\n", nsig);
        nsig = 0; asm volatile("mcr p15, 0, r0, c7, c5, 4");
        printf("cp15 isb: %u signal(s)\n", nsig);
        nsig = 0; asm volatile("mcr p15, 0, r0, c7, c14, 1");
        printf("cp15 dccimvac: %u signal(s)\n", nsig);
        nsig = 0; asm volatile("mrc p14, 0, r3, c0, c1, 0" : : : "r3");
        printf("p14 dscr read: %u signal(s)\n", nsig);
        nsig = 0; asm volatile("mrc p15, 0, r3, c1, c0, 0" : : : "r3");
        printf("sctlr read: %u signal(s)\n", nsig);
        nsig = 0; asm volatile(".word 0xeef83a10" : : : "r3"); /* vmrs r3, fpexc */
        printf("vmrs fpexc: %u signal(s)\n", nsig);
        nsig = 0; asm volatile(".word 0xe14f3000" : : : "r3"); /* mrs r3, spsr */
        printf("mrs spsr: %u signal(s)\n", nsig);
        nsig = 0; asm volatile(".word 0xe321f093");            /* msr cpsr_c,#0x93 */
        printf("msr cpsr_c: %u signal(s); cpsr after = %08x\n", nsig, mrs_cpsr());
        nsig = 0; double a = now(); asm volatile(".word 0xe320f003"); /* wfi */
        printf("wfi: %u signal(s), %.3f s\n", nsig, now() - a);
    } else {
        printf("usage: nrprobe cost|enc|vfp|map|low|hi|priv\n");
    }
    return 0;
}
