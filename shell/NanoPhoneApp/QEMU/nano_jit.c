// JIT for the in-process emulator on a device.
//
// iOS with TXM lets no app make its own executable pages; a debugger attached
// to it can. StikDebug's universal script answers "brk #0xf00d": x16 = 1
// prepares the region at x0 (x1 bytes), x16 = 0 detaches. The whole buffer is
// prepared and checked before QEMU starts, so a failure falls back to the
// interpreter and the debugger is gone while the emulator runs. QEMU aliases
// a writable view onto those pages (tools/self-qemu/apply-ios.py).
#include "nano_jit.h"
#include "nano_devices.h"
#include "../../../../tools/self-qemu/nano7_iosapp.h"
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <sys/utsname.h>
#include <unistd.h>
#include <sys/sysctl.h>
#include <sys/proc.h>

/* Set NANO7_MEDIA before libnanoqemu's media_init() constructor runs.
 * If no manifest exists inside, nano7_media stays transparent and the
 * guest keeps reading the NAND's own library untouched. */
__attribute__((constructor(101)))
static void nano_qemu_media_env_ctor(void)
{
    const char *e = getenv("NANO7_MEDIA");
    const char *home = getenv("HOME");
    if ((e && *e) || !home || !*home) return;
    char p[PATH_MAX];
    snprintf(p, sizeof p, "%s/Documents/NanoQEMU", home);
    mkdir(p, 0700);
    snprintf(p, sizeof p, "%s/Documents/NanoQEMU/media", home);
    mkdir(p, 0700);
    setenv("NANO7_MEDIA", p, 1);
}

double nano_qemu_device_ppi(int nativeW, int nativeH, double nativeScale)
{
    struct utsname u;
    const char *model = (uname(&u) == 0) ? u.machine : "";
    return nano_device_ppi(model, nativeW, nativeH, nativeScale);
}


#include <CoreFoundation/CoreFoundation.h>
#include <TargetConditionals.h>
#include <arpa/inet.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <libkern/OSCacheControl.h>
#include <mach/mach.h>
#include <net/if.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <setjmp.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/ucontext.h>
#include <time.h>

// MARK: Log

static int log_fd = -1, log_orig = -1, log_pipe = -1;
static pthread_mutex_t log_lock = PTHREAD_MUTEX_INITIALIZER;
static size_t log_bytes;
static char log_stage_path[PATH_MAX];
static char log_died[128];
#define LOG_CAP (4u << 20)

static void log_write(const char *b, size_t n)
{
    pthread_mutex_lock(&log_lock);
    if (log_fd >= 0 && log_bytes < LOG_CAP) {
        if (write(log_fd, b, n) > 0) log_bytes += n;
        if (log_bytes >= LOG_CAP) (void)write(log_fd, "\n[log full]\n", 12);
    }
    pthread_mutex_unlock(&log_lock);
}

// Per-device traces ("[nano7-disp] ...") would fill the log in minutes:
// keep the first lines of each kind and anything that sounds like trouble.
static bool log_keep(const char *l, size_t n)
{
    static struct { char tag[32]; int seen; } kinds[64];
    if (n < 3 || l[0] != '[') return true;
    const char *e = memchr(l, ']', n < 31 ? n : 31);
    if (!e) return true;
    static const char *const loud[] = { "fail", "error", "Error", "cannot", "abort", "assert", "state" };
    for (size_t i = 0; i < sizeof loud / sizeof *loud; i++)
        if (strnstr(l, loud[i], n)) return true;
    size_t t = (size_t)(e - l);
    for (int i = 0; i < 64; i++) {
        if (!kinds[i].tag[0]) memcpy(kinds[i].tag, l, t);
        else if (strncmp(kinds[i].tag, l, t) || kinds[i].tag[t]) continue;
        return ++kinds[i].seen <= 40;
    }
    return true;
}

static void log_lines(const char *b, size_t n)
{
    static char line[1024];
    static size_t len;
    for (size_t i = 0; i < n; i++) {
        line[len++] = b[i];
        if (b[i] == '\n' || len == sizeof line - 1) {
            line[len] = 0;
            if (log_keep(line, len)) log_write(line, len);
            len = 0;
        }
    }
}

static void *log_pump(void *arg)
{
    (void)arg;
    char b[4096];
    for (;;) {
        ssize_t n = read(log_pipe, b, sizeof b);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return NULL;
        log_lines(b, (size_t)n);
        if (log_orig >= 0) (void)write(log_orig, b, (size_t)n);
    }
}

static void logf_(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void logf_(const char *fmt, ...)
{
    char b[600];
    time_t now = time(NULL);
    struct tm tm;
    localtime_r(&now, &tm);
    size_t n = strftime(b, sizeof b, "%H:%M:%S ", &tm);
    va_list ap;
    va_start(ap, fmt);
    int m = vsnprintf(b + n, sizeof b - n - 1, fmt, ap);
    va_end(ap);
    if (m < 0) return;
    n += (size_t)m < sizeof b - n - 1 ? (size_t)m : sizeof b - n - 2;
    b[n++] = '\n';
    log_write(b, n);
    int out = log_orig >= 0 ? log_orig : (log_fd < 0 ? 2 : -1);
    if (out >= 0) (void)write(out, b, n);
}

void nano_log(const char *line) { logf_("%s", line); }

void nano_log_stage(const char *stage)
{
    if (!log_stage_path[0]) return;
    if (!stage) { unlink(log_stage_path); return; }
    logf_("stage: %s", stage);
    int fd = open(log_stage_path, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (fd >= 0) { (void)write(fd, stage, strlen(stage)); close(fd); }
}

const char *nano_log_open(const char *dir)
{
    if (log_fd >= 0) return log_died[0] ? log_died : NULL;
    char cur[PATH_MAX], prev[PATH_MAX];
    mkdir(dir, 0700);
    snprintf(cur, sizeof cur, "%s/run.log", dir);
    snprintf(prev, sizeof prev, "%s/run.prev.log", dir);
    snprintf(log_stage_path, sizeof log_stage_path, "%s/stage", dir);
    int s = open(log_stage_path, O_RDONLY);
    if (s >= 0) {
        ssize_t n = read(s, log_died, sizeof log_died - 1);
        log_died[n > 0 ? n : 0] = 0;
        close(s);
        unlink(log_stage_path);
    }
    rename(cur, prev);
    log_fd = open(cur, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND, 0600);
    if (log_fd < 0) return log_died[0] ? log_died : NULL;
    int p[2];
    if (pipe(p) == 0) {
        log_orig = dup(2);
        log_pipe = p[0];
        pthread_t t;
        if (pthread_create(&t, NULL, log_pump, NULL) == 0) {
            pthread_detach(t);
            dup2(p[1], 2);
            setvbuf(stderr, NULL, _IONBF, 0);
        } else {
            close(p[0]);
            close(log_orig);
            log_orig = log_pipe = -1;
        }
        close(p[1]);
    }
    struct utsname u = {0};
    uname(&u);
    char os[32] = "";
    size_t len = sizeof os - 1;
    sysctlbyname("kern.osproductversion", os, &len, NULL, 0);
    logf_("%s, iOS %s", u.machine, os);
    if (log_died[0]) logf_("last run ended during: %s", log_died);
    return log_died[0] ? log_died : NULL;
}

// MARK: State

#define CS_OPS_STATUS 0
#define CS_GET_TASK_ALLOW 0x4
#define CS_DEBUGGED 0x10000000
extern int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);

static unsigned int cs_flags(void)
{
    unsigned int flags = 0;
    return csops(getpid(), CS_OPS_STATUS, &flags, sizeof(flags)) == 0 ? flags : 0;
}

static bool traced(void)
{
    struct kinfo_proc info = {0};
    size_t size = sizeof(info);
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid() };
    return sysctl(mib, 4, &info, &size, NULL, 0) == 0 && (info.kp_proc.p_flag & P_TRACED) != 0;
}

// A debugger must be attached now (P_TRACED), not only have been.
bool nano_jit_debugger_attached(void)
{
    return (cs_flags() & CS_DEBUGGED) && traced();
}

bool nano_jit_allowed(void)
{
#if TARGET_OS_SIMULATOR
    return true;
#else
    return (cs_flags() & CS_GET_TASK_ALLOW) != 0;
#endif
}

int nano_jit_txm(void)
{
#if TARGET_OS_SIMULATOR
    return -1;
#else
    void *io = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
    if (!io) return -1;
    mach_port_t (*from)(mach_port_t, const char *) = dlsym(io, "IORegistryEntryFromPath");
    CFTypeRef (*prop)(mach_port_t, CFStringRef, CFAllocatorRef, uint32_t) = dlsym(io, "IORegistryEntryCreateCFProperty");
    kern_return_t (*rel)(mach_port_t) = dlsym(io, "IOObjectRelease");
    if (!from || !prop || !rel) return -1;
    mach_port_t e = from(MACH_PORT_NULL, "IODeviceTree:/chosen/memory-map");
    if (!e) return -1;
    CFTypeRef keys = prop(e, CFSTR("IORegistryEntryPropertyKeys"), kCFAllocatorDefault, 0);
    rel(e);
    if (!keys) return -1;
    int r = -1;
    if (CFGetTypeID(keys) == CFArrayGetTypeID())
        r = CFArrayContainsValue(keys, CFRangeMake(0, CFArrayGetCount(keys)), CFSTR("TXM")) ? 1 : 0;
    CFRelease(keys);
    return r;
#endif
}

// MARK: Network

bool nano_jit_vpn_up(void)
{
    struct ifaddrs *all, *i;
    bool up = false;
    if (getifaddrs(&all) != 0) return false;
    for (i = all; i; i = i->ifa_next) {
        if (!i->ifa_addr || i->ifa_addr->sa_family != AF_INET || strncmp(i->ifa_name, "utun", 4)) continue;
        uint32_t a = ntohl(((struct sockaddr_in *)i->ifa_addr)->sin_addr.s_addr);
        if ((a >> 16) == 0x0a07) up = true;   // 10.7.x.x
    }
    freeifaddrs(all);
    return up;
}

bool nano_jit_reachable(const char *host, int port, int ms)
{
    struct sockaddr_in a = { .sin_len = sizeof a, .sin_family = AF_INET, .sin_port = htons(port) };
    if (inet_pton(AF_INET, host, &a.sin_addr) != 1) return false;
    int s = socket(AF_INET, SOCK_STREAM, 0);
    if (s < 0) return false;
    fcntl(s, F_SETFL, O_NONBLOCK);
    bool ok = connect(s, (struct sockaddr *)&a, sizeof a) == 0;
    if (!ok && errno == EINPROGRESS) {
        struct pollfd p = { .fd = s, .events = POLLOUT };
        int err = 0;
        socklen_t n = sizeof err;
        ok = poll(&p, 1, ms) == 1 && getsockopt(s, SOL_SOCKET, SO_ERROR, &err, &n) == 0 && err == 0;
    }
    close(s);
    return ok;
}

// MARK: Memory

#define PAGE 16384u
#define BRK_F00D 0xd43e01a0u
#define NO_ANSWER ((uintptr_t)0x6e616e6f)

__attribute__((noinline, optnone, naked))
static uintptr_t jit26_call(uintptr_t addr, size_t len, uintptr_t cmd)
{
    __asm__("mov x16, x2\n"
            "brk #0xf00d\n"
            "ret");
}

static const int guard_sigs[] = { SIGTRAP, SIGBUS, SIGSEGV, SIGILL };
#define NGUARD 4
static struct sigaction guard_old[NGUARD];
static sigjmp_buf guard_jmp;
static volatile sig_atomic_t guard_armed;
static pthread_t guard_thread;

static void guard_handler(int sig, siginfo_t *si, void *ctx)
{
    ucontext_t *uc = ctx;
    bool mine = pthread_equal(pthread_self(), guard_thread);
    if (mine && guard_armed) siglongjmp(guard_jmp, sig);
    if (mine && sig == SIGTRAP) {
        uintptr_t pc = (uintptr_t)__darwin_arm_thread_state64_get_pc(uc->uc_mcontext->__ss);
        if (*(const uint32_t *)pc == BRK_F00D) {
            uc->uc_mcontext->__ss.__x[0] = NO_ANSWER;
            __darwin_arm_thread_state64_set_pc_fptr(uc->uc_mcontext->__ss, (void *)(pc + 4));
            return;
        }
    }
    for (int i = 0; i < NGUARD; i++) {
        if (guard_sigs[i] != sig) continue;
        struct sigaction *o = &guard_old[i];
        if ((o->sa_flags & SA_SIGINFO) && o->sa_sigaction) { o->sa_sigaction(sig, si, ctx); return; }
        if (o->sa_handler != SIG_DFL && o->sa_handler != SIG_IGN && o->sa_handler) { o->sa_handler(sig); return; }
        signal(sig, SIG_DFL);
        return;
    }
}

static void guard_on(void)
{
    struct sigaction sa = {0};
    sa.sa_sigaction = guard_handler;
    sa.sa_flags = SA_SIGINFO;
    sigemptyset(&sa.sa_mask);
    guard_thread = pthread_self();
    for (int i = 0; i < NGUARD; i++) sigaction(guard_sigs[i], &sa, &guard_old[i]);
}

static void guard_off(void)
{
    for (int i = 0; i < NGUARD; i++) sigaction(guard_sigs[i], &guard_old[i], NULL);
}

static char *jit_rx;
static size_t jit_size;
static bool jit_given;

static void *jit_take(size_t size)
{
    if (!jit_rx || jit_given || size > jit_size) {
        logf_("jit: QEMU asked for %zu bytes, %zu prepared", size, jit_size);
        return NULL;
    }
    jit_given = true;
    logf_("jit: QEMU uses %zu MB at %p", size >> 20, jit_rx);
    return jit_rx;
}

bool nano_jit_ready(void) { return jit_rx != NULL; }

// StikDebug writes nine hex digits of an address: stay below 64 GB.
static char *map_low(size_t size)
{
    const vm_address_t limit = 0x1000000000ull;
    vm_address_t cur = 0x100000000ull;
    while (cur + size <= limit) {
        vm_address_t ra = cur;
        vm_size_t rs = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t obj = MACH_PORT_NULL;
        kern_return_t kr = vm_region_64(mach_task_self(), &ra, &rs, VM_REGION_BASIC_INFO_64,
                                        (vm_region_info_t)&info, &cnt, &obj);
        if (kr != KERN_SUCCESS || ra > limit) ra = limit;
        if (ra > cur && ra - cur >= size) {
            void *p = mmap((void *)cur, size, PROT_READ | PROT_EXEC, MAP_PRIVATE | MAP_ANON, -1, 0);
            if (p == (void *)cur) return p;
            if (p != MAP_FAILED) munmap(p, size);
        }
        if (kr != KERN_SUCCESS || ra == limit) break;
        cur = ra + rs;
    }
    return NULL;
}

static char *alias(char *rx, size_t size)
{
    vm_address_t w = 0;
    vm_prot_t cur, max;
    kern_return_t kr = vm_remap(mach_task_self(), &w, size, 0, VM_FLAGS_ANYWHERE, mach_task_self(),
                                (vm_address_t)rx, FALSE, &cur, &max, VM_INHERIT_NONE);
    if (kr != KERN_SUCCESS) { logf_("jit: remap failed %d", kr); return NULL; }
    kr = vm_protect(mach_task_self(), w, size, FALSE, VM_PROT_READ | VM_PROT_WRITE);
    if (kr != KERN_SUCCESS) { logf_("jit: protect failed %d", kr); munmap((void *)w, size); return NULL; }
    return (char *)w;
}

// Pages the debugger never wrote. Looks without running anything.
static size_t unprepared(char *rx, char *rw, size_t size)
{
    size_t n = size / PAGE, missing = 0;
    char *v = calloc(n, 1);
    if (!v) return 0;
    if (mincore(rx, size, v) != 0) memset(v, 0, n);
    for (size_t i = 0; i < n; i++)
        if (!(v[i] & (MINCORE_INCORE | MINCORE_PAGED_OUT)) && rw[i * PAGE] != 0x69) missing++;
    free(v);
    return missing;
}

static int run_stub(char *rx, char *rw, int k)
{
    uint32_t code[2] = { 0x52800000u | ((uint32_t)k << 5), 0xd65f03c0u };
    volatile int r;
    int sig = sigsetjmp(guard_jmp, 1);
    if (sig == 0) {
        guard_armed = 1;
        memcpy(rw, code, sizeof code);
        sys_icache_invalidate(rx, sizeof code);
        r = ((int (*)(void))(void *)rx)();
        memset(rw, 0, sizeof code);
    } else {
        r = -sig;
    }
    guard_armed = 0;
    return r;
}

static bool runs(char *rx, char *rw, size_t size)
{
    size_t last = size - PAGE;
    int a = run_stub(rx, rw, 7);
    int b = a == 7 ? run_stub(rx + last, rw + last, 9) : 0;
    logf_("jit: check %d %d", a, b);
    return a == 7 && b == 9;
}

static void detach(void)
{
    if (!traced()) return;
    jit26_call(0, 0, 0);
    for (int i = 0; i < 60 && traced(); i++) usleep(50000);
    logf_(traced() ? "jit: debugger still attached" : "jit: debugger detached");
}

static int prepare(size_t size)
{
    if (!nano_jit_debugger_attached()) return NANO_JIT_NO_DEBUGGER;
    usleep(200000);
    char *rx = map_low(size);
    bool own = rx != NULL;
    if (own) {
        // universal.js writes the address back; anything else leaves x1's mark.
        uintptr_t r = jit26_call((uintptr_t)rx, size, 1);
        if (r == NO_ANSWER) { munmap(rx, size); return NANO_JIT_NO_ANSWER; }
        if (r != (uintptr_t)rx) logf_("jit: prepare answered 0x%lx", (unsigned long)r);
    } else {
        uintptr_t r = jit26_call(0, size, 1);
        if (r == NO_ANSWER) return NANO_JIT_NO_ANSWER;
        if (!r) return NANO_JIT_NO_MEMORY;
        rx = (char *)r;
    }
    logf_("jit: %zu MB at %p", size >> 20, rx);
    char *rw = alias(rx, size);
    if (!rw) { munmap(rx, size); detach(); return NANO_JIT_NO_MEMORY; }

    size_t missing = unprepared(rx, rw, size);
    for (int i = 0; i < 2 && missing && traced(); i++) {
        logf_("jit: %zu pages not prepared, asking again", missing);
        jit26_call((uintptr_t)rx, size, 1);
        missing = unprepared(rx, rw, size);
    }
    // Run the check with the debugger gone: under it a fault would hang.
    detach();
    int res = NANO_JIT_OK;
    if (missing) { logf_("jit: %zu pages not prepared", missing); res = NANO_JIT_REFUSED; }
    else if (!runs(rx, rw, size)) res = NANO_JIT_NO_RUN;
    munmap(rw, size);
    if (res != NANO_JIT_OK) { munmap(rx, size); return res; }
    jit_rx = rx;
    jit_size = size;
    nano_jit_rx_alloc = jit_take;
    return NANO_JIT_OK;
}

int nano_jit_prepare(size_t size)
{
    if (jit_rx) return NANO_JIT_OK;
    nano_log_stage("jit");
    guard_on();
    int r = prepare(size);
    guard_off();
    nano_log_stage(NULL);
    logf_("jit: prepare result %d", r);
    return r;
}
