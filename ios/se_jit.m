// SPDX-License-Identifier: MIT
/*
 * se_jit.m -- NanoOnSE JIT acquisition.
 *
 * Ideas reimplemented from public StikDebug / TrollStore practice:
 * CS_DEBUGGED + P_TRACED checks, universal.js brk #0xf00d, a ptrace
 * helper that sets CS_DEBUGGED, rotating logs, and a safe start after a
 * crash during JIT bring-up. MRC to match ios/.
 */
#if defined(__aarch64__)

#import "se_jit.h"
#include "../tools/se/nano7_iosapp.h"
#import <UIKit/UIKit.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <libkern/OSCacheControl.h>
#include <mach-o/dyld.h>
#include <mach/mach.h>
#include <pthread.h>
#include <setjmp.h>
#include <signal.h>
#include <spawn.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/proc.h>
#include <sys/types.h>
#include <sys/ucontext.h>
#include <sys/wait.h>
#include <unistd.h>
#include <crt_externs.h>
#include <limits.h>

extern int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);
extern int ptrace(int request, pid_t pid, caddr_t addr, int data);
extern char **environ;

#define NANO_CS_OPS_STATUS            0u
#define NANO_CS_OPS_ENTITLEMENTS_BLOB 7u
#define NANO_CS_DEBUGGED              0x10000000u
#define NANO_P_TRACED                 0x00000800
#define NANO_PT_DETACH                11
#define NANO_PT_ATTACHEXC             14
#define NANO_BRK_F00D                 0xD43E01A0u
#define NANO_NO_ANSWER                ((uintptr_t)0x6e616e6f)
#define NANO_HELPER_ARG               "--nano-jit-helper"
#define NANO_STAGE_TAG                "nano-stage v1"
#define NANO_STAGE_OK                 "launch ok"
#define NANO_TXM_POOL                 (32u << 20)

static int g_safeStart;
static int g_iosMajor = -1;
static int g_csDebugged;
static int g_traced;
static int g_dynCs = -1;
static int g_taskAllow = -1;
static int g_txmReady;
static int g_logFd = -1;
static void *g_rx;
static size_t g_rxSize;
static char g_docs[1024];
static char g_stagePath[1100];
static char g_status[192] = "jit: not started";
static struct sigaction g_oldTrap;

static int ios_major(void)
{
    if (g_iosMajor >= 0) return g_iosMajor;
    char v[32] = {0};
    size_t n = sizeof v - 1;
    if (sysctlbyname("kern.osproductversion", v, &n, NULL, 0) != 0) {
        g_iosMajor = 0;
        return 0;
    }
    g_iosMajor = atoi(v);
    return g_iosMajor;
}

int nano_se_jit_ios_major(void) { return ios_major(); }
int nano_se_jit_needs_txm(void) { return ios_major() >= 26; }
int nano_se_jit_safe_start(void) { return g_safeStart; }
int nano_se_jit_livecontainer(void) { return getenv("LC_HOME_PATH") != NULL; }

static int read_cs_debugged(void)
{
    uint32_t flags = 0;
    if (csops(getpid(), NANO_CS_OPS_STATUS, &flags, sizeof flags) != 0) return 0;
    return (flags & NANO_CS_DEBUGGED) != 0;
}

static int read_traced(void)
{
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid() };
    struct kinfo_proc kp;
    size_t n = sizeof kp;
    memset(&kp, 0, sizeof kp);
    if (sysctl(mib, 4, &kp, &n, NULL, 0) != 0) return 0;
    return (kp.kp_proc.p_flag & NANO_P_TRACED) != 0;
}

int nano_se_jit_cs_debugged(void)
{
    g_csDebugged = read_cs_debugged();
    return g_csDebugged;
}

int nano_se_jit_traced(void)
{
    g_traced = read_traced();
    return g_traced;
}

static int entitlement_has(const char *key)
{
    struct {
        uint32_t magic;
        uint32_t length;
        char xml[16384];
    } blob;
    memset(&blob, 0, sizeof blob);
    if (csops(getpid(), NANO_CS_OPS_ENTITLEMENTS_BLOB, &blob, sizeof blob - 1) != 0)
        return 0;
    blob.xml[sizeof blob.xml - 1] = '\0';
    return strstr(blob.xml, key) != NULL;
}

int nano_se_jit_has_dynamic_codesigning(void)
{
    if (g_dynCs < 0) g_dynCs = entitlement_has("dynamic-codesigning");
    return g_dynCs;
}

int nano_se_jit_has_get_task_allow(void)
{
    if (g_taskAllow < 0) g_taskAllow = entitlement_has("get-task-allow");
    return g_taskAllow;
}

int nano_se_jit_skip_jit(void)
{
    if (g_safeStart) return 1;
    if (getenv("NANO_FORCE_TCTI")) return 1;
    return 0;
}

const char *nano_se_jit_status_line(void) { return g_status; }

static void stage(const char *s);

void nano_se_jit_mark_trying(void)
{
    stage("jit: probe");
}

void nano_se_jit_mark_launch_ok(void)
{
    stage(NANO_STAGE_OK);
}

static void docs_dir(void)
{
    if (g_docs[0]) return;
    const char *home = getenv("HOME");
    if (!home || !*home) home = "/var/mobile";
    snprintf(g_docs, sizeof g_docs, "%s/Documents", home);
    mkdir(g_docs, 0755);
}

void nano_se_jit_log(const char *fmt, ...)
{
    char line[512];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(line, sizeof line - 2, fmt, ap);
    va_end(ap);
    if (n < 0) return;
    if (n > (int)sizeof line - 2) n = (int)sizeof line - 2;
    line[n++] = '\n';
    line[n] = 0;
    if (g_logFd >= 0) write(g_logFd, line, (size_t)n);
    else write(STDERR_FILENO, line, (size_t)n);
}

static void stage(const char *s)
{
    if (!g_stagePath[0] || !s) return;
    int fd = open(g_stagePath, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) return;
    write(fd, s, strlen(s));
    write(fd, "\n", 1);
    close(fd);
}

static void rotate_logs(void)
{
    docs_dir();
    char cur[1100], prev[1100];
    snprintf(cur, sizeof cur, "%s/run.log", g_docs);
    snprintf(prev, sizeof prev, "%s/run.prev.log", g_docs);
    rename(cur, prev);
    g_logFd = open(cur, O_WRONLY | O_CREAT | O_TRUNC, 0644);
}

static void stage_begin(void)
{
    docs_dir();
    snprintf(g_stagePath, sizeof g_stagePath, "%s/stage.log", g_docs);
    char prevPath[1100];
    snprintf(prevPath, sizeof prevPath, "%s/stage.prev.log", g_docs);
    FILE *f = fopen(g_stagePath, "r");
    char buf[4096];
    size_t n = 0;
    buf[0] = 0;
    if (f) {
        n = fread(buf, 1, sizeof buf - 1, f);
        buf[n] = 0;
        fclose(f);
    }
    while (n && (buf[n - 1] == '\n' || buf[n - 1] == '\r')) buf[--n] = 0;
    const char *last = strrchr(buf, '\n');
    last = last ? last + 1 : buf;
    int tagged = strncmp(buf, NANO_STAGE_TAG, strlen(NANO_STAGE_TAG)) == 0;
    /* Only a launch that died inside a risky step counts. */
    g_safeStart = tagged && (strncmp(last, "jit: probe", 10) == 0 ||
                             strncmp(last, "jit txm: prepare", 16) == 0 ||
                             strncmp(last, "self-jit: spawn", 15) == 0);
    if (g_safeStart) {
        rename(g_stagePath, prevPath);
    } else {
        unlink(g_stagePath);
    }
    stage(NANO_STAGE_TAG);
    if (g_safeStart) stage("safe start: previous launch died during JIT bring-up");
}

static sigjmp_buf g_guardJmp;
static volatile sig_atomic_t g_guardArmed;
static pthread_t g_guardThread;

static void skip_jit_brk(int sig, siginfo_t *si, void *ctx)
{
    (void)si;
    ucontext_t *uc = (ucontext_t *)ctx;
    int mine = pthread_equal(pthread_self(), g_guardThread);
    if (mine && g_guardArmed) siglongjmp(g_guardJmp, sig);
    if (uc && sig == SIGTRAP) {
        uint64_t pc = uc->uc_mcontext->__ss.__pc;
        if (pc && *(const uint32_t *)(uintptr_t)pc == NANO_BRK_F00D) {
            uc->uc_mcontext->__ss.__x[0] = NANO_NO_ANSWER;
            uc->uc_mcontext->__ss.__pc = pc + 4;
            return;
        }
    }
    if (sig == SIGTRAP && (g_oldTrap.sa_flags & SA_SIGINFO) && g_oldTrap.sa_sigaction) {
        g_oldTrap.sa_sigaction(sig, si, ctx);
        return;
    }
    if (sig == SIGTRAP && g_oldTrap.sa_handler && g_oldTrap.sa_handler != SIG_DFL &&
        g_oldTrap.sa_handler != SIG_IGN) {
        g_oldTrap.sa_handler(sig);
        return;
    }
    signal(sig, SIG_DFL);
    raise(sig);
}

static void install_trap_guard(void)
{
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = skip_jit_brk;
    sa.sa_flags = SA_SIGINFO;
    sigemptyset(&sa.sa_mask);
    g_guardThread = pthread_self();
    sigaction(SIGTRAP, &sa, &g_oldTrap);
}

static const int g_faults[3] = { SIGBUS, SIGSEGV, SIGILL };
static struct sigaction g_oldFaults[3];

/* Faults are caught only while the stub runs. */
static void fault_guard(int on)
{
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = skip_jit_brk;
    sa.sa_flags = SA_SIGINFO;
    sigemptyset(&sa.sa_mask);
    for (int i = 0; i < 3; i++) {
        if (on) sigaction(g_faults[i], &sa, &g_oldFaults[i]);
        else sigaction(g_faults[i], &g_oldFaults[i], NULL);
    }
}

#if defined(__aarch64__)
__attribute__((noinline, optnone, naked))
static uintptr_t jit26_call(uintptr_t addr, size_t len, uintptr_t cmd)
{
    __asm__("mov x16, x2\n"
            "brk #0xf00d\n"
            "ret");
}
#endif

/* universal.js writes nine hex digits of an address: stay below 64 GB.
 * Hint without MAP_FIXED; accept the mapping only when the kernel placed it there. */
static void *map_rx_below_64g(size_t size)
{
    const uintptr_t limit = 0x1000000000ULL;
    vm_address_t cur = 0x100000000ULL;
    while (cur + size <= limit) {
        vm_address_t ra = cur;
        vm_size_t rs = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t obj = MACH_PORT_NULL;
        kern_return_t kr = vm_region_64(mach_task_self(), &ra, &rs, VM_REGION_BASIC_INFO_64,
                                        (vm_region_info_t)&info, &cnt, &obj);
        if (kr != KERN_SUCCESS || ra > limit) ra = (vm_address_t)limit;
        if (ra > cur && ra - cur >= size) {
            void *p = mmap((void *)(uintptr_t)cur, size, PROT_READ | PROT_EXEC,
                           MAP_PRIVATE | MAP_ANON, -1, 0);
            if (p == (void *)(uintptr_t)cur) return p;
            if (p != MAP_FAILED) munmap(p, size);
        }
        if (kr != KERN_SUCCESS || ra == limit) break;
        cur = ra + rs;
    }
    return NULL;
}

static void *alias_rw(void *rx, size_t size)
{
    vm_address_t rw = 0;
    vm_prot_t cur = 0, max = 0;
    kern_return_t kr = vm_remap(mach_task_self(), &rw, size, 0, VM_FLAGS_ANYWHERE,
                                mach_task_self(), (vm_address_t)rx, FALSE,
                                &cur, &max, VM_INHERIT_NONE);
    if (kr != KERN_SUCCESS) return NULL;
    if (vm_protect(mach_task_self(), rw, size, FALSE, VM_PROT_READ | VM_PROT_WRITE) != KERN_SUCCESS) {
        munmap((void *)rw, size);
        return NULL;
    }
    return (void *)rw;
}

/* Pages the debugger never wrote. Looks without running anything. */
static size_t unprepared_pages(void *rx, void *rw, size_t size)
{
    size_t page = (size_t)getpagesize();
    size_t n = size / page, missing = 0;
    char *v = calloc(n, 1);
    if (!v) return n;
    if (mincore(rx, size, v) != 0) memset(v, 0, n);
    for (size_t i = 0; i < n; i++) {
        if (!(v[i] & (MINCORE_INCORE | MINCORE_PAGED_OUT)) &&
            ((volatile char *)rw)[i * page] != 0x69)
            missing++;
    }
    free(v);
    return missing;
}

static int run_stub(void *rx, void *rw, int k)
{
    uint32_t code[2] = { 0x52800000u | ((uint32_t)k << 5), 0xd65f03c0u };
    int r;
    int sig = sigsetjmp(g_guardJmp, 1);
    if (sig == 0) {
        g_guardArmed = 1;
        memcpy(rw, code, sizeof code);
        sys_icache_invalidate(rx, sizeof code);
        r = ((int (*)(void))rx)();
        memset(rw, 0, sizeof code);
    } else {
        r = -sig;
    }
    g_guardArmed = 0;
    return r;
}

static int region_runs(void *rx, void *rw, size_t size)
{
    size_t page = (size_t)getpagesize();
    size_t last = size - page;
    fault_guard(1);
    int a = run_stub(rx, rw, 7);
    int b = (a == 7) ? run_stub((char *)rx + last, (char *)rw + last, 9) : 0;
    fault_guard(0);
    nano_se_jit_log("jit: check %d %d", a, b);
    return a == 7 && b == 9;
}

static void txm_detach(void)
{
    if (!nano_se_jit_traced()) return;
    jit26_call(0, 0, 0);
    for (int i = 0; i < 60 && nano_se_jit_traced(); i++) usleep(50000);
    nano_se_jit_log(nano_se_jit_traced() ? "jit: debugger still attached" : "jit: debugger detached");
}

void *nano_se_jit_rx_region(size_t size)
{
    if (!g_txmReady || !g_rx) return NULL;
    if (size > g_rxSize) return NULL;
    return g_rx;
}

int nano_se_jit_prepare_txm(size_t bytes)
{
    if (!nano_se_jit_needs_txm()) return 0;
    if (g_txmReady) return 1;
    if (nano_se_jit_skip_jit()) {
        snprintf(g_status, sizeof g_status, "jit: skipped (safe start)");
        return 0;
    }
    if (!nano_se_jit_traced() || !nano_se_jit_cs_debugged()) {
        snprintf(g_status, sizeof g_status, "jit: waiting for StikDebug (need P_TRACED)");
        return 0;
    }
    stage("jit txm: prepare");
    usleep(200000);
    size_t size = bytes ? bytes : NANO_TXM_POOL;
    size_t page = (size_t)getpagesize();
    size = (size + page - 1) & ~(page - 1);
    g_guardThread = pthread_self();
    void *rx = map_rx_below_64g(size);
    int own = rx != NULL;
    uintptr_t answered;
    if (own) {
        answered = jit26_call((uintptr_t)rx, size, 1);
        if (answered == NANO_NO_ANSWER) {
            munmap(rx, size);
            snprintf(g_status, sizeof g_status, "jit: debugger did not answer prepare");
            stage(g_status);
            return 0;
        }
        if (answered && answered != (uintptr_t)rx)
            nano_se_jit_log("jit: prepare answered 0x%lx", (unsigned long)answered);
    } else {
        answered = jit26_call(0, size, 1);
        if (answered == NANO_NO_ANSWER || answered == 0) {
            snprintf(g_status, sizeof g_status, "jit: debugger could not map RX");
            stage(g_status);
            return 0;
        }
        rx = (void *)answered;
    }
    void *rw = alias_rw(rx, size);
    if (!rw) {
        munmap(rx, size);
        txm_detach();
        snprintf(g_status, sizeof g_status, "jit: RW alias failed");
        stage(g_status);
        return 0;
    }
    size_t missing = unprepared_pages(rx, rw, size);
    for (int i = 0; i < 2 && missing && nano_se_jit_traced(); i++) {
        nano_se_jit_log("jit: %zu pages not prepared, asking again", missing);
        jit26_call((uintptr_t)rx, size, 1);
        missing = unprepared_pages(rx, rw, size);
    }
    /* Run the stub after detach: a fault under the debugger would hang. */
    txm_detach();
    int ok = 0;
    if (missing) {
        snprintf(g_status, sizeof g_status, "jit: %zu pages not prepared", missing);
    } else if (!region_runs(rx, rw, size)) {
        snprintf(g_status, sizeof g_status, "jit: prepared region did not run code");
    } else {
        ok = 1;
    }
    munmap(rw, size);
    if (!ok) {
        munmap(rx, size);
        stage(g_status);
        return 0;
    }
    g_rx = rx;
    g_rxSize = size;
    g_txmReady = 1;
#ifndef NANO_TCTI_ONLY
    /* TCTI archives export nanotcti_jit_rx_alloc; iOS 27 links only that library. */
    nano_jit_rx_alloc = nano_se_jit_rx_region;
#endif
    snprintf(g_status, sizeof g_status, "jit: TXM region ready (%zu bytes)", size);
    stage(g_status);
    return 1;
}

[[noreturn]] static void helper_main(pid_t target)
{
    if (ptrace(NANO_PT_ATTACHEXC, target, NULL, 0) != 0) _exit(errno ? errno : 1);
    for (int i = 0; i < 100; i++) {
        if (ptrace(NANO_PT_DETACH, target, NULL, 0) == 0) {
            kill(target, SIGCONT);
            _exit(0);
        }
        usleep(20000);
    }
    _exit(2);
}

int nano_se_jit_helper_main(int argc, char **argv)
{
    if (argc == 3 && argv && argv[1] && strcmp(argv[1], NANO_HELPER_ARG) == 0) {
        helper_main((pid_t)atoi(argv[2]));
    }
    return 0;
}

static int spawn_helper(void)
{
    char exe[PATH_MAX];
    uint32_t n = sizeof exe;
    if (_NSGetExecutablePath(exe, &n) != 0) return -1;
    char pid[16];
    snprintf(pid, sizeof pid, "%d", getpid());
    char *argv[] = { exe, (char *)NANO_HELPER_ARG, pid, NULL };
    pid_t child = 0;
    int rc = posix_spawn(&child, exe, NULL, NULL, argv, environ);
    if (rc != 0) return rc;
    int st = 0;
    for (int i = 0; i < 50; i++) {
        pid_t r = waitpid(child, &st, WNOHANG);
        if (r == child) return WIFEXITED(st) ? WEXITSTATUS(st) : -1;
        if (r < 0 && errno != EINTR) return -1;
        usleep(100000);
    }
    kill(child, SIGKILL);
    waitpid(child, &st, 0);
    return -1;
}

static void try_self_jit(void)
{
    if (nano_se_jit_needs_txm()) {
        snprintf(g_status, sizeof g_status, "self-jit: skipped on iOS 26+");
        stage(g_status);
        return;
    }
    if (nano_se_jit_traced() || nano_se_jit_cs_debugged()) {
        snprintf(g_status, sizeof g_status, "self-jit: already CS_DEBUGGED or traced");
        stage(g_status);
        return;
    }
    /* Only the SE_SELFJIT package carries the keys the helper needs. */
    if (!entitlement_has("task_for_pid-allow")) {
        snprintf(g_status, sizeof g_status, "self-jit: not in this package");
        return;
    }
    stage("self-jit: spawn");
    int rc = spawn_helper();
    nano_se_jit_cs_debugged();
    snprintf(g_status, sizeof g_status, "self-jit: helper rc=%d cs_debugged=%d",
             rc, g_csDebugged);
    stage(g_status);
}

static NSString *jit_bundle_id(void)
{
    if (getenv("LC_HOME_PATH")) {
        char exe[1024];
        uint32_t n = sizeof exe;
        if (_NSGetExecutablePath(exe, &n) == 0) {
            NSString *dir = [[NSString stringWithUTF8String:exe] stringByDeletingLastPathComponent];
            NSString *bid = [NSBundle bundleWithPath:dir].bundleIdentifier;
            if (bid.length) return bid;
        }
    }
    return [[NSBundle mainBundle] bundleIdentifier];
}

int nano_se_jit_stikdebug_available(void)
{
    NSURL *u = [NSURL URLWithString:@"stikdebug://enable-jit"];
    return [[UIApplication sharedApplication] canOpenURL:u] ? 1 : 0;
}

static void open_or_fetch(NSString *url, NSString *fallback)
{
    [[UIApplication sharedApplication] openURL:[NSURL URLWithString:url] options:@{}
        completionHandler:^(BOOL ok) {
            if (!ok) [[UIApplication sharedApplication] openURL:[NSURL URLWithString:fallback]
                options:@{} completionHandler:nil];
        }];
}

int nano_se_jit_open_stikdebug(void)
{
    NSString *bid = jit_bundle_id();
    if (!bid.length) return 0;
    /* The script is needed on iOS 26+ only; before that an attach is enough. */
    NSString *s = [NSString stringWithFormat:
        @"stikdebug://enable-jit?bundle-id=%@&pid=%d%@",
        bid, getpid(), nano_se_jit_needs_txm() ? @"&script-name=universal.js" : @""];
    nano_se_jit_log("stikdebug url %s", [s UTF8String]);
    open_or_fetch(s, @"https://github.com/StikDebug/StikDebug/releases");
    return 1;
}

int nano_se_jit_open_localdevvpn(void)
{
    nano_se_jit_log("localdevvpn url localdevvpn://enable?scheme=nanoonse");
    open_or_fetch(@"localdevvpn://enable?scheme=nanoonse", @"https://apps.apple.com/app/id6755608044");
    return 1;
}

__attribute__((constructor(0)))
static void nano_se_jit_ctor(void)
{
    int argc = *_NSGetArgc();
    char **argv = *_NSGetArgv();
    if (argc == 3 && argv && argv[1] && strcmp(argv[1], NANO_HELPER_ARG) == 0)
        helper_main((pid_t)atoi(argv[2]));
    if (argc == 3 && argv && argv[1] && strcmp(argv[1], "--backlight-guard") == 0) return;

    /* Jailbreak .deb install has no data container. */
    const char *home = getenv("HOME");
    if (home && strcmp(home, "/var/mobile") == 0) {
        mkdir("/var/mobile/Library/NanoOnSE", 0755);
        mkdir("/var/mobile/Library/NanoOnSE/Documents", 0755);
        mkdir("/var/mobile/Library/NanoOnSE/Library", 0755);
        mkdir("/var/mobile/Library/NanoOnSE/tmp", 0755);
        setenv("HOME", "/var/mobile/Library/NanoOnSE", 1);
        setenv("CFFIXED_USER_HOME", "/var/mobile/Library/NanoOnSE", 1);
        setenv("TMPDIR", "/var/mobile/Library/NanoOnSE/tmp/", 1);
    }

    stage_begin();
    rotate_logs();
    install_trap_guard();
    nano_se_jit_log("NanoOnSE launch pid=%d ios=%d safe_start=%d livecontainer=%d",
                    getpid(), ios_major(), g_safeStart, nano_se_jit_livecontainer());
    if (!g_safeStart) {
#ifndef NANO_TCTI_ONLY
        try_self_jit();
#endif
    } else {
        snprintf(g_status, sizeof g_status, "jit: safe start, interpreter this launch");
        stage(g_status);
    }
    nano_se_jit_cs_debugged();
    nano_se_jit_traced();
    nano_se_jit_log("%s cs_debugged=%d traced=%d dyn_cs=%d get_task_allow=%d",
                    g_status, g_csDebugged, g_traced,
                    nano_se_jit_has_dynamic_codesigning(),
                    nano_se_jit_has_get_task_allow());
}

#endif /* __aarch64__ */
