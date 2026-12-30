/*
 * nano7_nrun.c -- run RetailOS code natively on an ARMv7 host CPU.
 *
 * Host: iPod touch 4 (A4 / Cortex-A8, iOS 5.1), inside the cold-boot QEMU.
 * The guest's DRAM / IRAM / VROM are mapped at their guest addresses, so the
 * OS image runs directly on the CPU in host user mode. Only what cannot run
 * there is intercepted:
 *
 *   - privileged / mode-sensitive instructions (cps, mrs, msr, svc,
 *     exception returns, cp15, FPEXC, wfi)
 *   - hardware register accesses (they fault: nothing is mapped there)
 *
 * Two ways in ("tiers"):
 *   S  signal: the instruction faults (or was replaced by an undefined
 *      encoding); the handler saves the context and returns to the
 *      dispatcher. About 45-50 us on the A4.
 *   D  direct: the instruction is replaced by a branch to a per-site veneer
 *      that saves the registers and calls the C handler on the host stack,
 *      never entering the kernel.
 *
 * Everything else (bootrom, iBoot, IRAM code, the low vector page, anything
 * the fast paths do not know) stays on TCG: cpu_exec_loop() calls
 * nrun_try() before each block; when the PC is native-executable it runs
 * natively until something has to go back to the loop. A single instruction
 * can be handed to TCG with its original bytes restored.
 *
 * Fixed host layout (see nano7_nrun_early_init):
 *   0x00000000  1 MB    __PAGEZERO (guest VA 0 aliases IRAM: faults)
 *   0x07c00000  4 MB    blob, veneers, relocated instructions
 *   0x08000000  64 MB   DRAM            0x20000000 VROM   0x22000000 IRAM
 *   0x38000000..0x3a000000 unmapped (dyld shared cache LINKEDIT dropped)
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include <math.h>
#include "nano7_media.h"
#include "nano7_nrun.h"
#include "nano6.h"
#include "nano7_picmem.h"
#include "nano7_busy.h"
#include "nano7_vdec.h"
#include "nano7_sfb.h"

#if defined(__arm__) && defined(__APPLE__)

#include "nano7_clock.h"
#include "qemu/main-loop.h"
#include "qemu/error-report.h"
#include "cpu.h"
#include "target/arm/internals.h"
#include "target/arm/cpregs.h"
#include "target/arm/syndrome.h"
#include "exec/exec-all.h"
#include "exec/tb-flush.h"
#include "tcg/tcg.h"
#include "exec/address-spaces.h"
#include "exec/cpu-common.h"
#include "hw/core/cpu.h"
#include <sys/mman.h>
#include <sys/ucontext.h>
#include <mach/mach.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <pthread.h>
#include <signal.h>
#include <mach/mach_time.h>
#include <libkern/OSCacheControl.h>
#include <zlib.h>
#include "nano7_i2c.h"
#include "nano7_touch.h"
#include "nano7_lcd.h"
#include "nano7_accel.h"

#define DRAM_BASE   0x08000000u
#define DRAM_SIZE   0x04000000u
#define VROM_BASE   0x20000000u
#define VROM_SIZE   0x00040000u
#define IRAM_BASE   0x22000000u
#define IRAM_SIZE   0x00040000u
#define STUB_BASE   0x07c00000u
#define STUB_SIZE   0x00400000u
#define V_BASE      (STUB_BASE + 0x00010000u)   /* veneers, 16 bytes each */
#define V_PAGES     64
#define F_BASE      (STUB_BASE + 0x00050000u)   /* inline fast-path stubs */
#define F_SIZE      0x000b0000u
#define G_BASE      (STUB_BASE + 0x00100000u)   /* relocated guest insns */
#define G_SIZE      0x00100000u
/* IRAM code is ~420 MB from the stubs above, out of branch range: its
 * relocated instructions, svc pads and far-jump stubs go here instead
 * (guest addresses 0x21f00000.. are unimplemented, nothing maps them) */
#define N_BASE      0x21f00000u
#define N_SIZE      0x00010000u
#define MMIO_LO     0x38000000u
#define MMIO_HI     0x40000000u
#define KICK_SIG    SIGXCPU

/* blob data slots (byte offsets) */
enum { B_ENVREGS = 0, B_VFP = 4, B_HOSTSP = 8, B_SCR0 = 12, B_APSR = 16,
       B_FPSCR = 20, B_CFN = 24, B_VBASE = 28, B_KICK = 32, B_GUEST = 36,
       B_CODE = 64 };
/* nrun_enter() return values */
enum { R_KICK = 1, R_FAULT = 2, R_HELPER = 3 };
/* what the dispatcher does after a handler */
enum { A_RESUME = 0, A_LOOP, A_TCG, A_HALT };
enum { P_ENTER = 0, P_LOOP, P_TCG, P_HALT };

enum { K_MEM = 0, K_SVC, K_MRS, K_MSR, K_CPS, K_ERET, K_LDM_USER, K_LDM_ERET,
       K_FPEXC, K_WFI, K_NOP, K_TCG, K_CP15, K_HLE,
       K_ISLE,          /* no instruction: room that nr_patch_isle made */
       K_NKIND };
static const char *const kind_name[K_NKIND] = {
    "mmio", "svc", "mrs", "msr", "cps", "eret", "ldm-user", "ldm-eret",
    "fpexc", "wfi", "nop", "tcg-step", "cp15", "hle", "island" };

enum { TIER_NONE = 0, TIER_S, TIER_D };

typedef struct NrSite {
    uint32_t addr;          /* the sensitive instruction */
    uint32_t enc;           /* thumb16: hw; thumb32: hw1<<16|hw2; arm: word */
    uint8_t len, thumb, kind, tier;
    uint8_t patched, pending, nopatch, src;
    uint8_t pre_mem, post_mem;      /* neighbour emulated in C (16-bit memop) */
    uint16_t pre_enc, post_enc;     /* (post_enc of the second island half:
                                     * the site that jumps there, + 1) */
    uint32_t patch_addr;
    uint8_t patch_len;
    uint8_t saved[4], patch[4];
    uint32_t resume_pc;     /* where native execution continues */
    uint32_t ret_lr;        /* svc: return address handed to the guest */
    uint32_t vidx;
    uint64_t hits_s, hits_d;
    uint8_t fr_done;        /* device-read stub decided (nr_fastrd_learn) */
    uint8_t fr_tries;
    uint8_t alias;          /* its stub does the DRAM mirror itself */
    uint32_t lt_ok, lt_fail;    /* light calls (nr_light_c) */
} NrSite;

#define MAX_SITES 8192
#define HASH_SIZE 32768     /* power of two, > 2 * MAX_SITES */

static struct {
    bool enabled, active, identity, thread_init, native_dirty, do_halt;
    bool nano6;                     /* M nano6 in sites file (S5L8723 / ARM1176) */
    bool va0_iram, tier_s_only, vfp_ok, verbose, tpage_overflow, reset_seen;
    bool iram_mmio_signal;         /* diagnose relocation without IRAM MMIO veneers */
    int promote_after;
    volatile int in_run;
    pthread_t thread;
    CPUState *cs;
    uint32_t *blob;
    uint32_t off_resume, off_resume_end, off_trap, off_exit;
    uint32_t off_exitv;             /* exit that first saves the guest VFP
                                     * registers still live in hardware */
    bool panel_old;                /* NANO7_NRUN_PANEL_OLD=1 */
    bool dispatch_old;             /* NANO7_NRUN_DISPATCH_OLD=1 */
    bool kick_old;                  /* NANO7_NRUN_KICKOLD=1: always suspend */
    bool nofuse;                    /* NANO7_NRUN_NOFUSE=1: no g_back sites */
    bool alias_old;                 /* NANO7_NRUN_ALIASOLD=1: page walk for
                                     * every DRAM-mirror access */
    bool exc_old;                   /* NANO7_NRUN_EXCOLD=1: EXCEPTION_DEFAULT,
                                     * VFP read with thread_get_state */
    int (*enter)(void);
    uint32_t exec_lo, exec_hi;      /* the OS image in DRAM */
    uint32_t iram_lo, iram_hi;      /* RetailOS code in IRAM (0: none) */
    uint32_t mmu_sctlr, mmu_ttbr0;
    bool mmu_valid;
    int fault_sig;
    uint32_t fault_addr;
    int exit_action;
    uint32_t fpscr_slot_valid;
    /* sites */
    NrSite *sites;
    int nsites;
    int32_t *hash_site;     /* insn addr -> site */
    int32_t *hash_occ;      /* patched halfword addr -> site */
    uint16_t *vsite;        /* veneer idx -> site */
    uint32_t g_next, n_next, f_next;
    uint32_t g_run, n_run;      /* copies made after the activation: from here */
    NrSite *repatch[16];
    int nrepatch;
    int npending;
    uint32_t held_page[8];
    int nheld;
    /* hints */
    uint8_t *hint_start, *hint_target;
    uint32_t hint_lo, hint_hi;
    uint8_t *ihint_start, *ihint_target;    /* second block: IRAM code */
    uint32_t ihint_lo, ihint_hi;
    /* RetailOS lazy VFP switch */
    uint32_t iram_copy;     /* where the OS keeps IRAM during standby */
    uint32_t vfp_fn, vfp_cur_ptr, vfp_off_area, vfp_off_en;
    uint32_t vfp_owner_ptr;     /* 0: owner unknown, always inject */
    bool vfp_same_slow;
    bool vfp_same_ok;           /* owner known and not _SLOW: for the eret stubs */
    uint32_t vfp_last_pc, vfp_last_enter, progress;
    int vfp_repeat;
    /* TCG code pages inside natively writable RAM */
    struct { void *host; uint64_t ram; uint8_t *copy; } tpage[64];
    int ntpage;
    /* spin guard */
    uint32_t last_loop_pc;
    int loop_repeat;
    /* statistics */
    struct {
        uint64_t enters, sig_kick, sig_mmio, sig_ill, sig_exec, sig_other;
        uint64_t d_calls[K_NKIND], s_calls[K_NKIND];
        uint64_t tcg_steps, tcg_trans, irq_exits, leave_g, leave_bad, vfp_inject, vec_hle;
        uint64_t vfp_same, eret_c[4];
        uint64_t promoted, mmio_r, mmio_w, mmio_fast, mmio_vic, tpage_inval;
        uint64_t exc_nolock;
        uint64_t alias_fast;        /* DRAM-mirror accesses answered by the TLB */
        uint32_t alias_stub;    /* NANO7_NRUN_PROF: done in the site's stub */
        uint32_t fn[4][2];      /* fill, twiddle, over: left to the guest, done */
        uint32_t dyn_in, dyn_out, dyn_no, dyn_off;  /* run-time pages: made
                                 * native, taken back, refused, given up */
        uint32_t dyn_mem, dyn_svc;  /* traps in them */
        uint32_t code_sync;     /* ranges of code the guest wrote */
        uint32_t reg_stub;      /* the same, plain device registers */
        uint64_t isles;
        uint64_t fused;             /* sites reached from a neighbour's copy */
        uint64_t apart;             /* neighbours left alone (nr_goes_on_at) */
        uint64_t exc_kicked;        /* exceptions a kick had already answered */
        uint64_t t_sig, t_d[K_NKIND], n_d_timed[K_NKIND];
        uint64_t t_start, t_last_dump;
    } st;
    mach_timebase_info_data_t tb;
    const char *stats_path;
    uint64_t phase_next;             /* NANO7_NRUN_PHASELOG, wall-clock ns */
} nr;

/* breadcrumbs in a shared file mapping: they survive a kill -9 */
enum { C_ENTERS, C_ENTER_PC, C_SITE, C_SIG, C_SIG_PC, C_SIG_STAGE, C_SIG_ADDR,
       C_SIG_CPSR, C_SIG_LR, C_SIG_SP, C_STAGE, C_N = 16 };
static uint32_t crumb_dummy[C_N];
static volatile uint32_t *crumb = crumb_dummy;

/* last events, printed when something goes wrong */
#define RING 48
static struct { uint32_t what, pc, a, b; } ring[RING];
static unsigned ring_n;
static inline void ring_add(uint32_t what, uint32_t pc, uint32_t a, uint32_t b)
{
    unsigned i = ring_n++ % RING;
    ring[i].what = what; ring[i].pc = pc; ring[i].a = a; ring[i].b = b;
}
static void ring_dump(void)
{
    for (unsigned i = ring_n > RING ? ring_n - RING : 0; i < ring_n; i++) {
        fprintf(stderr, "[nrun]   %c pc 0x%08x  0x%08x 0x%08x\n",
                (int)ring[i % RING].what, ring[i % RING].pc,
                ring[i % RING].a, ring[i % RING].b);
    }
}

#define NRLOG(fmt, ...) fprintf(stderr, "[nrun] " fmt "\n", ## __VA_ARGS__)

static void nr_dump_stats(bool final);

/* ------------------------------------------------------------------ */
/* small helpers                                                      */

static inline uint64_t nr_now(void)     /* ns */
{
    return mach_absolute_time() * nr.tb.numer / nr.tb.denom;
}

/* where do the slow paths happen? per-pc counters, dumped with the stats */
enum { PH_OTHER, PH_EXEC, PH_STEP, PH_TCGPG, PH_MMIO, PH_N };
#define PH_SLOTS 4096
static struct { uint32_t pc, n; } pc_hist[PH_N][PH_SLOTS];
static uint32_t pc_hist_lost[PH_N];

static void pc_hist_add(int kind, uint32_t pc)
{
    uint32_t h = (pc * 2654435761u) >> 20;

    for (int i = 0; i < 16; i++) {
        typeof(&pc_hist[0][0]) e = &pc_hist[kind][(h + i) & (PH_SLOTS - 1)];
        if (e->pc == pc || !e->n) {
            e->pc = pc;
            e->n++;
            return;
        }
    }
    pc_hist_lost[kind]++;
}

static inline bool in_os_image(uint32_t pc)
{
    return pc - nr.exec_lo < nr.exec_hi - nr.exec_lo;
}

static inline bool in_exec(uint32_t pc)
{
    return in_os_image(pc) || pc - nr.iram_lo < nr.iram_hi - nr.iram_lo;
}

static inline bool in_g(uint32_t pc)
{
    return pc - G_BASE < G_SIZE || pc - N_BASE < N_SIZE;
}

static bool page_held(uint32_t pc)
{
    for (int i = 0; i < nr.nheld; i++) {
        if (nr.held_page[i] == (pc & ~0xfffu)) {
            return true;
        }
    }
    return false;
}

/* pages of code that the guest loaded into DRAM at run time: see
 * nr_dyn_enter */
#define DYN_SVC_MAX 8
typedef struct {
    uint8_t rx;                 /* checked, mapped r-x: runs natively */
    uint8_t flips;              /* times a write took that back */
    uint8_t nsvc;               /* count of svc 0x46 replaced in it */
    uint16_t wait, next;        /* entries on TCG before the next look at it */
    uint16_t svc[DYN_SVC_MAX];  /* offsets of svc 0x46 replaced in it */
} NrDyn;
static NrDyn nr_dyn[DRAM_SIZE >> 12];
static bool nr_dyn_on;

static inline NrDyn *dyn_page(uint32_t a)
{
    return a - DRAM_BASE < DRAM_SIZE ? &nr_dyn[(a - DRAM_BASE) >> 12] : NULL;
}

static inline bool dyn_native(uint32_t pc)
{
    return pc - DRAM_BASE < DRAM_SIZE && nr_dyn[(pc - DRAM_BASE) >> 12].rx;
}

static inline bool eligible(uint32_t pc)
{
    return (in_exec(pc) && !(nr.nheld && page_held(pc))) || in_g(pc) ||
           dyn_native(pc);
}

static inline bool ram_native(uint32_t va, unsigned len)
{
    return va - DRAM_BASE <= DRAM_SIZE - len || va - IRAM_BASE <= IRAM_SIZE - len;
}

static inline uint16_t rd16(uint32_t a) { uint16_t v; memcpy(&v, (void *)a, 2); return v; }
static inline uint32_t rd32(uint32_t a) { uint32_t v; memcpy(&v, (void *)a, 4); return v; }

static inline uint32_t hash_fn(uint32_t a) { return ((a >> 1) * 2654435761u) >> 17; }

static int hash_get(int32_t *h, uint32_t addr)
{
    uint32_t i = hash_fn(addr) & (HASH_SIZE - 1);

    while (h[i] >= 0) {
        NrSite *s = &nr.sites[h[i] & 0xffff];
        uint32_t key = (h == nr.hash_site) ? s->addr
                       : s->patch_addr + 2 * (h[i] >> 16);
        if (key == addr) {
            return h[i] & 0xffff;
        }
        i = (i + 1) & (HASH_SIZE - 1);
    }
    return -1;
}

static void hash_put(int32_t *h, uint32_t addr, int32_t val)
{
    uint32_t i = hash_fn(addr) & (HASH_SIZE - 1);

    while (h[i] >= 0) {
        i = (i + 1) & (HASH_SIZE - 1);
    }
    h[i] = val;
}

static NrSite *site_at(uint32_t addr)
{
    int i = hash_get(nr.hash_site, addr);
    return i < 0 ? NULL : &nr.sites[i];
}

/* nr_prepare only needs interior halfwords. A collision costs the usual
 * lookup, never a missed patch. As with hash_occ, keep bits on unpatch. */
static uint32_t nr_interior[128];

static bool may_be_interior(uint32_t pc)
{
    unsigned h = hash_fn(pc) & 4095;
    return nr_interior[h >> 5] & (1u << (h & 31));
}

/* site whose patch covers the halfword at addr */
static NrSite *occ_at(uint32_t addr)
{
    int i = hash_get(nr.hash_occ, addr);
    return i < 0 ? NULL : &nr.sites[i];
}

static bool hint_bit(const uint8_t *bm, uint32_t a)
{
    uint32_t i;

    if (bm && a - nr.ihint_lo < nr.ihint_hi - nr.ihint_lo) {
        bm = bm == nr.hint_start ? nr.ihint_start : nr.ihint_target;
        i = (a - nr.ihint_lo) >> 1;
        return bm && bm[i >> 3] >> (i & 7) & 1;
    }
    if (!bm || a < nr.hint_lo || a >= nr.hint_hi) {
        return false;
    }
    i = (a - nr.hint_lo) >> 1;
    return bm[i >> 3] >> (i & 7) & 1;
}

static inline void flags_to_env(CPUARMState *env, uint32_t apsr)
{
    env->NF = apsr;
    env->ZF = !(apsr & (1u << 30));
    env->CF = (apsr >> 29) & 1;
    env->VF = (apsr << 3) & 0x80000000u;
    env->QF = (apsr >> 27) & 1;
    env->GE = (apsr >> 16) & 0xf;
}

static inline uint32_t flags_from_env(CPUARMState *env)
{
    return (env->NF & 0x80000000u) | ((env->ZF == 0) << 30) | (env->CF << 29) |
           ((env->VF & 0x80000000u) >> 3) | (env->QF << 27) | (env->GE << 16);
}

static bool cond_pass(unsigned cond, uint32_t apsr)
{
    bool n = apsr >> 31, z = (apsr >> 30) & 1, c = (apsr >> 29) & 1,
         v = (apsr >> 28) & 1, r;

    switch (cond >> 1) {
    case 0: r = z; break;
    case 1: r = c; break;
    case 2: r = n; break;
    case 3: r = v; break;
    case 4: r = c && !z; break;
    case 5: r = n == v; break;
    case 6: r = n == v && !z; break;
    default: return true;
    }
    return (cond & 1) ? !r : r;
}

/* ------------------------------------------------------------------ */
/* guest memory                                                       */

bool nano7_timer_fast_read(uint32_t offset, uint32_t *v);   /* nano7_timer.c */
uint32_t **nano7_timer_fields(uint32_t *base, unsigned *nwords);   /* same */
static uint32_t nr_fastrd_hits;     /* device reads done in stubs */
static uint64_t nr_light_ok, nr_light_fail, nr_light_off;
bool nano7_vic_fast(uint32_t offset, uint32_t *v, bool wr); /* nano7_vic.c */

bool nano7_panel_old(void);
bool nano7_panel_old(void)
{
    return nr.panel_old || !nr.enabled;
}

bool nano7_disp_write_locked(uint32_t offset, uint32_t value);
bool nano7_vic_write_locked(uint32_t offset, uint32_t value);
bool nano7_timer_write_locked(uint32_t offset, uint32_t value);

/* Timing.  Reading the clock is a system call on iOS 5 (about 2 us on the
 * A4), so nothing on the hot paths reads it except sampled calls, and those
 * in raw ticks (no 64-bit multiply and divide per read).  The interval
 * between two reads holds one whole read for every read made in it, the
 * first one included (nr_clk_calibrate measures one); the stats take them
 * out again. */
static uint64_t nr_clk_cost;         /* ticks: one clock read */
#define HB 40                         /* histogram bucket b: ns below 2^b */
static bool nr_timed_mm;             /* the direct call being timed is mmio */
static unsigned nr_mm_clk_in;        /* clock reads inside its emulation */
static uint64_t nr_mm_lock, nr_mm_rw;    /* ns: its locked access, if any */
static bool nr_mm_locked;
static uint32_t nr_mm_pa, nr_mm_wr;
static uint64_t nr_ts[8];            /* NANO7_NRUN_TSCAN: the timed call's timestamps */
static uint64_t mb_sn;               /* locked accesses that were timed */
static uint32_t mm_hist[HB];         /* timed mmio calls: handler time */
static uint64_t mm_by_n[2], mm_by_ns[2], mm_lk_ns, mm_rw_ns;    /* [0] no lock, [1] locked */
static inline uint64_t nr_ticks(void)
{
    return mach_absolute_time();
}

static inline uint64_t nr_tick_ns(uint64_t t)
{
    return t * nr.tb.numer / nr.tb.denom;
}

/* the work in an interval: its ticks less the clock reads it holds */
static inline uint64_t nr_work_ns(uint64_t ticks, unsigned reads)
{
    return ticks > reads * nr_clk_cost ? nr_tick_ns(ticks - reads * nr_clk_cost) : 0;
}

static void nr_clk_calibrate(void)
{
    uint64_t best = ~0ull;

    for (int i = 0; i < 256; i++) {
        uint64_t t0 = nr_ticks(), t1 = nr_ticks();

        if (t1 - t0 < best) {
            best = t1 - t0;
        }
    }
    nr_clk_cost = best;
}

/* MMIO cost breakdown (stats): bus lock wait and device models by page
 * (sampled), and for the timed mmio direct calls the emulation and
 * nr_prepare parts */
static uint64_t mb_lock_ns, mb_rw_ns, mb_n, mm_emul_ns, mm_prep_ns, mm_n;
static uint64_t xl_n, xl_ns, xl_ram, win_n;
static struct {
    uint32_t page, n, sn;             /* accesses, sampled ones */
    uint64_t ns, max;                 /* device time of the samples */
    uint32_t lk[HB], rw[HB];          /* lock wait / device time */
} dev_cost[64];
static uint32_t tmr_off_n[1024];
static bool nr_bus_prof;     /* NANO7_NRUN_PROF: per-page device cost */
static int nr_tscan;         /* NANO7_NRUN_TSCAN=1: log each timed call with a
                             * timestamp at every step (2: only first and last) */

static void hadd(uint32_t *h, uint64_t ns)
{
    unsigned b = ns ? 64 - __builtin_clzll(ns) : 0;

    h[b < HB ? b : HB - 1]++;
}

/* upper bound (ns) of the bucket that holds the given percentage */
static uint64_t h_pct(const uint32_t *h, unsigned pct)
{
    uint64_t n = 0, seen = 0;

    for (int b = 0; b < HB; b++) {
        n += h[b];
    }
    for (int b = 0; b < HB; b++) {
        seen += h[b];
        if (seen * 100 >= n * pct) {
            return 1ull << b;
        }
    }
    return 0;
}

static bool nr_bus(CPUState *cs, uint32_t pa, void *buf, unsigned len, bool wr)
{
    MemTxResult r;

    if (!nr.nano6 && wr && pa == 0x3c500050 && !nr.reset_seen) {
        CPUARMState *env = cpu_env(cs);
        uint32_t sp = env->regs[13];

        /* the OS is resetting the machine: say who asked */
        nr.reset_seen = true;
        fprintf(stderr, "[nrun] guest reset requested at pc 0x%08x lr 0x%08x "
                "cpsr 0x%08x; r0-r3 %08x %08x %08x %08x; code addresses on "
                "the stack:\n[nrun]  ", (uint32_t)env->regs[15],
                (uint32_t)env->regs[14], (unsigned)cpsr_read(env),
                (uint32_t)env->regs[0], (uint32_t)env->regs[1],
                (uint32_t)env->regs[2], (uint32_t)env->regs[3]);
        for (int i = 0, n = 0; i < 1024 && n < 40; i++) {
            uint32_t a = sp + 4 * i, w;
            if (!ram_native(a, 4)) {
                break;
            }
            w = rd32(a);
            if (in_exec(w)) {
                fprintf(stderr, " %08x", w);
                n++;
            }
        }
        fprintf(stderr, "\n");
        /* strings the stack points at: a panic leaves its format and
         * arguments there */
        for (int i = 0, n = 0; i < 2048 && n < 40; i++) {
            uint32_t a = sp + 4 * i, w;
            char buf[121];
            int k = 0;
            if (!ram_native(a, 4)) {
                break;
            }
            w = rd32(a);
            if (!ram_native(w, 1)) {
                continue;
            }
            while (k < 120 && ram_native(w + k, 1)) {
                char c = *(const char *)(uintptr_t)(w + k);
                if (c == 0 || ((unsigned char)c < 0x20 && c != '\n') || (unsigned char)c > 0x7e) {
                    break;
                }
                buf[k++] = c == '\n' ? '|' : c;
            }
            buf[k] = 0;
            if (k >= 6 && (*(const char *)(uintptr_t)(w + k) == 0)) {
                fprintf(stderr, "[nrun]  sp+0x%03x -> 0x%08x \"%s\"\n", 4 * i, w, buf);
                n++;
            }
        }
        ring_dump();
    }
    if (!wr && len == 4 && pa - 0x3c700000u < 0x120) {
        uint32_t v;

        /* the offset in the block: 0x100 (channel H CON) is not 0x00 */
        if (nr.nano6 ? nano6_timer_fast_read(pa - 0x3c700000u, &v)
                     : nano7_timer_fast_read(pa - 0x3c700000u, &v)) {     /* no lock */
            memcpy(buf, &v, 4);
            nr.st.mmio_fast++;
            return true;
        }
    }
    if (len == 4 && !(pa & 3) && pa - 0x38e00000u < 0x3000) {
        uint32_t v;

        /* interrupt controller: plain state, no lock needed */
        memcpy(&v, buf, 4);
        if (nano7_vic_fast(pa - 0x38e00000u, &v, wr)) {
            if (!wr) {
                memcpy(buf, &v, 4);
            }
            nr.st.mmio_vic++;
            return true;
        }
    }
    uint64_t b0 = 0, b1 = 0, b2 = 0;
    uint32_t pg = (pa & ~0xfffu) | (wr ? 1 : 0);

    if (nr_timed_mm) {
        nr_mm_locked = true;
        nr_mm_pa = pa;
        nr_mm_wr = wr;
    }
    /* sampled (1 in 64 under NANO7_NRUN_PROF; under NANO7_NRUN_TSCAN=1 on
     * the timed direct call as well): time the lock and the device.  Nothing
     * else reads the clock here. */
    if ((nr_timed_mm && nr_tscan == 1) || (nr_bus_prof && !(mb_n & 63))) {
        b0 = nr_ticks();
        if (nr_timed_mm) {
            nr_ts[2] = b0;
        }
    }
    qemu_mutex_lock_iothread();
    if (b0) {
        b1 = nr_ticks();
        if (nr_timed_mm) {
            nr_ts[3] = b1;
        }
    }
    /* The fixed nano7 map has little-endian 32-bit registers here.
     * Keep the lock and the model's IRQ updates. Never replay a store. */
    bool done = false;
    if (!nr.dispatch_old && wr && len == 4) {
        uint32_t off = pa - 0x3c700000u;
        if (pa == 0x38e00f00u || pa == 0x38e01f00u) {
            done = nano7_vic_write_locked(pa - 0x38e00000u, ldl_le_p(buf));
        } else if (off == 0x118 || (off < 0x120 && off != 0x80 && !(off & 31))) {
            done = nr.nano6 ? nano6_timer_write_locked(off, ldl_le_p(buf))
                            : nano7_timer_write_locked(off, ldl_le_p(buf));
        }
    }
    if (!nr.panel_old && wr && len == 4 && !(pa & 3) &&
        pa - 0x39000000u < 0x1000) {
        done = nano7_disp_write_locked(pa - 0x39000000u, ldl_le_p(buf));
    }
    r = done ? MEMTX_OK :
        address_space_rw(cs->as, pa, MEMTXATTRS_UNSPECIFIED, buf, len, wr);
    if (b0) {
        b2 = nr_ticks();
        if (nr_timed_mm) {
            nr_ts[4] = b2;
        }
    }
    qemu_mutex_unlock_iothread();
    mb_n++;
    if (nr_bus_prof) {
        for (int i = 0; i < 64; i++) {
            if (dev_cost[i].page == pg || !dev_cost[i].n) {
                dev_cost[i].page = pg;
                dev_cost[i].n++;
                break;
            }
        }
    }
    if (b0) {
        /* each interval holds one clock read of its own */
        uint64_t lk = nr_work_ns(b1 - b0, 1), rw = nr_work_ns(b2 - b1, 1);

        mb_sn++;
        mb_lock_ns += lk;
        mb_rw_ns += rw;
        for (int i = 0; i < 64; i++) {
            if (dev_cost[i].page == pg || !dev_cost[i].n) {
                dev_cost[i].page = pg;
                dev_cost[i].sn++;
                dev_cost[i].ns += rw;
                hadd(dev_cost[i].lk, lk);
                hadd(dev_cost[i].rw, rw);
                if (rw > dev_cost[i].max) {
                    dev_cost[i].max = rw;
                }
                break;
            }
        }
        if (nr_timed_mm) {
            nr_mm_lock = lk;
            nr_mm_rw = rw;
            nr_mm_clk_in += nr_tscan == 1 ? 4 : 3;    /* b0, b1, b2 (b4) */
        }
    }
    if (nr_bus_prof && !wr && pa - 0x3c700000u < 0x1000) {
        tmr_off_n[(pa & 0xfff) >> 2]++;
    }
    if (b0 && nr_tscan == 1 && nr_timed_mm) {
        nr_ts[5] = nr_ticks();
    }
    if (wr) {
        nr.st.mmio_w++;
    } else {
        nr.st.mmio_r++;
    }
    pc_hist_add(PH_MMIO, (pa & ~0xfffu) | (wr ? 1 : 0));
    return r == MEMTX_OK;
}

static bool nr_mem(CPUState *cs, uint32_t va, void *buf, unsigned len, bool wr)
{
    MemTxAttrs attrs;
    hwaddr pa;

    if (ram_native(va, len)) {
        if (wr) {
            memcpy((void *)va, buf, len);
        } else {
            memcpy(buf, (void *)va, len);
        }
        return true;
    }
    if (va >= MMIO_LO && va <= MMIO_HI - len) {
        win_n++;
        return nr_bus(cs, va, buf, len, wr);
    }
    if ((va & ~TARGET_PAGE_MASK) + len > TARGET_PAGE_SIZE) {
        return false;
    }
    /* RetailOS reaches DRAM through an uncached mirror (va 0x8xxxxxxx ->
     * pa 0x0xxxxxxx), which the host cannot map (its user space ends at
     * 0x80000000). QEMU's TLB answers those without a page walk: it fills on
     * a miss and is flushed with the guest's own TLB maintenance. Plain RAM
     * only (no MMIO, no pages with translated code). */
    if (!nr.alias_old) {
        void *host = NULL;
        CPUARMState *env = cpu_env(cs);
        int fl = probe_access_flags(env, va, len,
                                    wr ? MMU_DATA_STORE : MMU_DATA_LOAD,
                                    cpu_mmu_index(env, false), true, &host, 0);

        if (fl == 0 && host && ram_native((uint32_t)host, len)) {
            nr.st.alias_fast++;
            if (wr) {
                memcpy(host, buf, len);
            } else {
                memcpy(buf, host, len);
            }
            return true;
        }
    }
    /* the clock is a system call on iOS 5 (1.9 us): time 1 walk in 64 */
    bool xt = (xl_n & 63) == 0;
    uint64_t x0 = xt ? nr_now() : 0;
    pa = cpu_get_phys_page_attrs_debug(cs, va & ~0xfffu, &attrs);
    if (xt) {
        xl_ns += (nr_now() - x0) * 64;
    }
    xl_n++;
    if (pa == -1) {
        return false;
    }
    if (ram_native(pa + (va & 0xfff), len)) {
        uint32_t p = pa + (va & 0xfff);
        xl_ram++;
        static uint32_t seen[8];
        static int nseen;
        uint32_t vmb = va & ~0xfffffu;
        int i;
        for (i = 0; i < nseen; i++) {
            if (seen[i] == vmb) {
                break;
            }
        }
        if (i == nseen && nseen < 8) {
            seen[nseen++] = vmb;
            NRLOG("dram alias: va 0x%08x -> pa 0x%08x", va, p);
        }
        if (wr) {
            memcpy((void *)p, buf, len);
        } else {
            memcpy(buf, (void *)p, len);
        }
        return true;
    }
    return nr_bus(cs, pa + (va & 0xfff), buf, len, wr);
}

/* ------------------------------------------------------------------ */
/* load/store decoding                                                */

typedef struct NrMemOp {
    bool load, sign, wb;
    uint8_t size;           /* 1, 2, 4, 8 (two words), 0: ldm/stm */
    uint8_t rt, rt2, rn;
    uint16_t list;          /* ldm/stm: registers, lowest at ea */
    uint32_t ea, wbval;
} NrMemOp;

/* ldm/stm with base rn, list, before/increment; no pc, no user bank */
static bool memop_multi(NrMemOp *m, const uint32_t *regs, unsigned rn,
                        unsigned list, bool load, bool p, bool u, bool w)
{
    unsigned n = ctpop32(list);

    if (!list || rn == 15 || (list & 0x8000) || (load && (list & 0x2000)) ||
        (w && (list & (1u << rn)))) {
        return false;
    }
    m->size = 0;
    m->load = load;
    m->rn = rn;
    m->list = list;
    m->ea = u ? regs[rn] + (p ? 4 : 0) : regs[rn] - 4 * n + (p ? 0 : 4);
    m->wb = w;
    m->wbval = u ? regs[rn] + 4 * n : regs[rn] - 4 * n;
    return true;
}

static uint32_t arm_shift(uint32_t v, unsigned type, unsigned n, bool *ok)
{
    switch (type) {
    case 0: return v << n;
    case 1: return n ? v >> n : 0;
    case 2: return n ? (uint32_t)((int32_t)v >> n) : (uint32_t)((int32_t)v >> 31);
    default:
        if (!n) {
            *ok = false;        /* RRX */
            return 0;
        }
        return (v >> n) | (v << (32 - n));
    }
}

/* enc as stored in NrSite; regs = guest registers, pc = insn address */
static bool memop_decode(uint32_t enc, bool thumb, unsigned len,
                         const uint32_t *regs, uint32_t pc, NrMemOp *m)
{
    memset(m, 0, sizeof(*m));
    if (thumb && len == 2) {
        unsigned hw = enc, op = hw >> 12;

        if (op == 5) {
            static const uint8_t sz[8] = { 4, 2, 1, 1, 4, 2, 1, 2 };
            unsigned b = (hw >> 9) & 7;

            m->size = sz[b];
            m->load = b >= 3;
            m->sign = b == 3 || b == 7;
            m->rn = (hw >> 3) & 7;
            m->rt = hw & 7;
            m->ea = regs[m->rn] + regs[(hw >> 6) & 7];
            return true;
        }
        if (op == 6 || op == 7 || op == 8) {
            unsigned imm5 = (hw >> 6) & 31;

            m->size = op == 6 ? 4 : op == 7 ? 1 : 2;
            m->load = (hw >> 11) & 1;
            m->rn = (hw >> 3) & 7;
            m->rt = hw & 7;
            m->ea = regs[m->rn] + imm5 * m->size;
            return true;
        }
        if (op == 12) {                         /* stmia / ldmia rn! */
            unsigned rn = (hw >> 8) & 7, l = (hw >> 11) & 1;

            return memop_multi(m, regs, rn, hw & 0xff, l, false, true,
                               !(l && (hw & (1u << rn))));
        }
        if (op == 9) {
            m->size = 4;
            m->load = (hw >> 11) & 1;
            m->rn = 13;
            m->rt = (hw >> 8) & 7;
            m->ea = regs[13] + (hw & 0xff) * 4;
            return true;
        }
        return false;
    }
    if (thumb) {
        unsigned hw1 = enc >> 16, hw2 = enc & 0xffff;

        if ((hw1 & 0xfe00) == 0xf800) {
            unsigned size = (hw1 >> 5) & 3;

            m->sign = (hw1 >> 8) & 1;
            m->load = (hw1 >> 4) & 1;
            m->rn = hw1 & 15;
            m->rt = hw2 >> 12;
            if (size == 3 || m->rn == 15 || m->rt == 13 || m->rt == 15 ||
                (m->sign && !m->load)) {
                return false;
            }
            m->size = 1 << size;
            if (hw1 & 0x80) {
                m->ea = regs[m->rn] + (hw2 & 0xfff);
                return true;
            }
            if (hw2 & 0x800) {
                bool p = hw2 & 0x400, u = hw2 & 0x200, w = hw2 & 0x100;
                uint32_t off = hw2 & 0xff, full;

                if (!p && !w) {
                    return false;
                }
                full = u ? regs[m->rn] + off : regs[m->rn] - off;
                m->ea = p ? full : regs[m->rn];
                m->wb = w;
                m->wbval = full;
                return !(w && m->rn == m->rt);
            }
            if ((hw2 & 0x0fc0) == 0) {
                unsigned rm = hw2 & 15;

                if (rm >= 13) {
                    return false;
                }
                m->ea = regs[m->rn] + (regs[rm] << ((hw2 >> 4) & 3));
                return true;
            }
            return false;
        }
        if ((hw1 & 0xfe50) == 0xe810 || (hw1 & 0xfe50) == 0xe800) {
            /* ldm.w / stm.w: ia (01) or db (10) */
            unsigned op = (hw1 >> 7) & 3;

            if (op == 1 || op == 2) {
                return memop_multi(m, regs, hw1 & 15, hw2, (hw1 >> 4) & 1,
                                   op == 2, op == 1, (hw1 >> 5) & 1);
            }
            return false;
        }
        if ((hw1 & 0xfe40) == 0xe840 && (hw1 & 0x0120)) {    /* ldrd/strd */
            bool p = hw1 & 0x100, u = hw1 & 0x80, w = hw1 & 0x20;
            uint32_t off = (hw2 & 0xff) * 4, full;

            m->load = (hw1 >> 4) & 1;
            m->rn = hw1 & 15;
            m->rt = hw2 >> 12;
            m->rt2 = (hw2 >> 8) & 15;
            if (m->rn == 15 || m->rt >= 13 || m->rt2 >= 13 || (!p && !w)) {
                return false;
            }
            m->size = 8;
            full = u ? regs[m->rn] + off : regs[m->rn] - off;
            m->ea = p ? full : regs[m->rn];
            m->wb = w;
            m->wbval = full;
            return true;
        }
        return false;
    }
    /* ARM */
    if ((enc >> 28) == 0xf) {
        return false;
    }
    if ((enc & 0x0e400000) == 0x08000000) {    /* ldm / stm, no ^ */
        return memop_multi(m, regs, (enc >> 16) & 15, enc & 0xffff,
                           (enc >> 20) & 1, (enc >> 24) & 1, (enc >> 23) & 1,
                           (enc >> 21) & 1);
    }
    if ((enc & 0x0c000000) == 0x04000000) {
        bool i = enc & (1u << 25), p = enc & (1u << 24), u = enc & (1u << 23);
        bool b = enc & (1u << 22), w = enc & (1u << 21), ok = true;
        uint32_t base, off, full;

        if (i && (enc & 0x10)) {
            return false;
        }
        m->load = (enc >> 20) & 1;
        m->rn = (enc >> 16) & 15;
        m->rt = (enc >> 12) & 15;
        if (m->rt == 15) {
            return false;
        }
        m->size = b ? 1 : 4;
        base = m->rn == 15 ? pc + 8 : regs[m->rn];
        if (i) {
            unsigned rm = enc & 15;

            if (rm == 15) {
                return false;
            }
            off = arm_shift(regs[rm], (enc >> 5) & 3, (enc >> 7) & 31, &ok);
            if (!ok) {
                return false;
            }
        } else {
            off = enc & 0xfff;
        }
        full = u ? base + off : base - off;
        m->ea = p ? full : base;
        m->wb = !p || w;
        m->wbval = full;
        if (m->wb && (m->rn == 15 || m->rn == m->rt)) {
            return false;
        }
        return true;
    }
    if ((enc & 0x0e000090) == 0x00000090 && (enc & 0x60)) {
        bool p = enc & (1u << 24), u = enc & (1u << 23), imm = enc & (1u << 22);
        bool w = enc & (1u << 21), l = enc & (1u << 20);
        unsigned sh = (enc >> 5) & 3;
        uint32_t base, off, full;

        m->rn = (enc >> 16) & 15;
        m->rt = (enc >> 12) & 15;
        if (m->rn == 15 || m->rt >= 14) {
            return false;
        }
        if (l) {
            m->load = true;
            m->size = sh == 2 ? 1 : 2;
            m->sign = sh >= 2;
        } else if (sh == 1) {
            m->size = 2;
        } else {
            m->size = 8;
            m->load = sh == 2;
            m->rt2 = m->rt + 1;
            if (m->rt & 1) {
                return false;
            }
        }
        if (imm) {
            off = ((enc >> 4) & 0xf0) | (enc & 0xf);
        } else {
            if ((enc & 15) == 15) {
                return false;
            }
            off = regs[enc & 15];
        }
        base = regs[m->rn];
        full = u ? base + off : base - off;
        m->ea = p ? full : base;
        m->wb = !p || w;
        m->wbval = full;
        if (m->wb && (m->rn == m->rt || (m->size == 8 && m->rn == m->rt2))) {
            return false;
        }
        return true;
    }
    return false;
}

static bool memop_exec(CPUState *cs, uint32_t enc, bool thumb, unsigned len,
                       uint32_t pc)
{
    CPUARMState *env = cpu_env(cs);
    NrMemOp m;
    uint32_t v[2];

    /* the device models log env->regs[15] as the accessing pc */
    env->regs[15] = pc;
    if (!memop_decode(enc, thumb, len, env->regs, pc, &m)) {
        return false;
    }
    if (m.size == 0) {
        uint32_t w[16], a = m.ea;
        int n = 0;

        /* every word must be reachable before the first side effect: a
         * failure here falls back to TCG, which repeats the whole insn */
        for (unsigned r = 0; r < 16; r++) {
            if (m.list & (1u << r)) {
                uint32_t wa = a + 4 * n++;
                MemTxAttrs at;
                if (!ram_native(wa, 4) && !(wa >= MMIO_LO && wa <= MMIO_HI - 4) &&
                    ((wa & 3) ||
                     cpu_get_phys_page_attrs_debug(cs, wa & ~0xfffu, &at) == -1)) {
                    return false;
                }
            }
        }
        n = 0;
        for (unsigned r = 0; r < 16; r++) {
            if (!(m.list & (1u << r))) {
                continue;
            }
            if (m.load) {
                w[r] = 0;
                if (!nr_mem(cs, a + 4 * n, &w[r], 4, false)) {
                    return false;
                }
            } else {
                w[r] = env->regs[r];
                if (!nr_mem(cs, a + 4 * n, &w[r], 4, true)) {
                    return false;
                }
            }
            n++;
        }
        if (m.load) {
            for (unsigned r = 0; r < 16; r++) {
                if (m.list & (1u << r)) {
                    env->regs[r] = w[r];
                }
            }
        }
        if (m.wb) {
            env->regs[m.rn] = m.wbval;
        }
        return true;
    }
    if (m.size == 8) {
        if (m.load) {
            if (!nr_mem(cs, m.ea, &v[0], 4, false) ||
                !nr_mem(cs, m.ea + 4, &v[1], 4, false)) {
                return false;
            }
            env->regs[m.rt] = v[0];
            env->regs[m.rt2] = v[1];
        } else {
            v[0] = env->regs[m.rt];
            v[1] = env->regs[m.rt2];
            if (!nr_mem(cs, m.ea, &v[0], 4, true) ||
                !nr_mem(cs, m.ea + 4, &v[1], 4, true)) {
                return false;
            }
        }
    } else if (m.load) {
        v[0] = 0;
        if (!nr_mem(cs, m.ea, &v[0], m.size, false)) {
            return false;
        }
        if (m.sign) {
            v[0] = m.size == 1 ? (uint32_t)(int8_t)v[0] : (uint32_t)(int16_t)v[0];
        }
        env->regs[m.rt] = v[0];
    } else {
        v[0] = env->regs[m.rt];
        if (!nr_mem(cs, m.ea, &v[0], m.size, true)) {
            return false;
        }
    }
    if (m.wb) {
        env->regs[m.rn] = m.wbval;
    }
    return true;
}

/* ------------------------------------------------------------------ */
/* instruction classification                                         */

/* mcr/mrc p15 that do not touch the MMU, caches or TLBs: ID registers,
 * CSSELR/CCSIDR (c0), performance monitors (c9), thread ID (c13).  The
 * body of a coprocessor insn is the same in A32 and T32 (low 28 bits). */
static bool cp15_c_ok(uint32_t body)
{
    unsigned crn = (body >> 16) & 15, rt = (body >> 12) & 15;
    unsigned opc1 = (body >> 21) & 7, opc2 = (body >> 5) & 7, crm = body & 15;
    bool rd = (body >> 20) & 1;

    if ((body & 0x0f000f10) != 0x0e000f10 || rt == 15) {
        return false;
    }
    if (crn == 0 || crn == 9 || crn == 13) {
        return true;
    }
    if (nr.nano6 && crn == 1 && crm == 0 && opc1 == 0 && opc2 == 2) {
        return true;            /* CPACR: lazy VFP enable/disable */
    }
    if (nr.nano6 && rd && crn == 7 && crm == 10 && opc1 == 0 && opc2 == 6) {
        return true;            /* ARM1176 Cache Dirty Status Register (RAZ) */
    }
    return false;
}

#ifndef NR_HELPERS_DECLARED
uint32_t helper_get_cp_reg(CPUARMState *env, const void *rip);
void helper_set_cp_reg(CPUARMState *env, const void *rip, uint32_t value);
#endif

static bool cp15_exec(CPUARMState *env, uint32_t body)
{
    ARMCPU *cpu = env_archcpu(env);
    unsigned crn = (body >> 16) & 15, rt = (body >> 12) & 15;
    unsigned opc1 = (body >> 21) & 7, opc2 = (body >> 5) & 7, crm = body & 15;
    bool rd = (body >> 20) & 1;
    uint32_t key = ENCODE_CP_REG(15, 0, !arm_is_secure(env), crn, crm, opc1, opc2);
    const ARMCPRegInfo *ri = get_arm_cp_reginfo(cpu->cp_regs, key);

    if (!ri || (ri->type & (ARM_CP_SPECIAL_MASK | ARM_CP_IO))) {
        return false;
    }
    /* As TCG (do_coproc_insn): a register without readfn / writefn is
     * the 32-bit word at fieldoffset (TPIDRPRW, TPIDRURO, ...); the
     * helpers would call the NULL function pointer. */
    if (!(ri->type & ARM_CP_CONST) && !(rd ? ri->readfn : ri->writefn)) {
        static int nlog;
        if (nlog++ < 4) {
            fprintf(stderr, "[nrun] cp15 %s %s by field (no %s)\n",
                    rd ? "read" : "write", ri->name, rd ? "readfn" : "writefn");
        }
    }
    if (rd) {
        if (ri->type & ARM_CP_CONST) {
            env->regs[rt] = ri->resetvalue;
        } else if (ri->readfn) {
            env->regs[rt] = helper_get_cp_reg(env, ri);
        } else {
            env->regs[rt] = *(uint32_t *)((char *)env + ri->fieldoffset);
        }
    } else if (!(ri->type & ARM_CP_CONST)) {
        if (ri->writefn) {
            helper_set_cp_reg(env, ri, env->regs[rt]);
        } else {
            *(uint32_t *)((char *)env + ri->fieldoffset) = env->regs[rt];
        }
    }
    return true;
}

static int classify(uint32_t enc, bool thumb, unsigned len)
{
    NrMemOp m;
    uint32_t dummy[16] = { 0 };

    if (thumb && len == 2) {
        if (nr.nano6 && enc == 0xdfabu) {
            return K_TCG;       /* Thumb ARM semihosting */
        }
        if ((enc & 0xff00) == 0xdf00) {
            return K_SVC;
        }
        if ((enc & 0xffe8) == 0xb660) {
            return K_CPS;
        }
        return memop_decode(enc, true, 2, dummy, 0, &m) ? K_MEM : K_TCG;
    }
    if (thumb) {
        unsigned hw1 = enc >> 16, hw2 = enc & 0xffff;

        if ((hw1 & 0xffef) == 0xf3ef && (hw2 & 0xf0ff) == 0x8000) {
            return K_MRS;
        }
        if ((hw1 & 0xffe0) == 0xf380 && (hw2 & 0xf0ff) == 0x8000) {
            return K_MSR;
        }
        if (hw1 == 0xf3af && (hw2 & 0xf800) == 0x8000 && (hw2 & 0x0700)) {
            return K_CPS;
        }
        if (hw1 == 0xf3de && (hw2 & 0xff00) == 0x8f00) {
            return K_ERET;
        }
        if ((enc & 0xffef0fff) == 0xeee80a10) {
            return K_FPEXC;
        }
        if ((enc & 0xff100f10) == 0xee000f10 && ((enc >> 16) & 15) == 7) {
            return K_NOP;       /* mcr p15, c7: cache maintenance, barriers */
        }
        if ((enc >> 28) == 0xe && cp15_c_ok(enc)) {
            return K_CP15;
        }
        return memop_decode(enc, true, 4, dummy, 0, &m) ? K_MEM : K_TCG;
    }
    if ((enc >> 28) == 0xf) {
        return (enc & 0xfff1fe20) == 0xf1000000 ? K_CPS : K_TCG;
    }
    if ((enc & 0x0f000000) == 0x0f000000) {
        return (nr.nano6 && enc == 0xef123456u) ? K_TCG : K_SVC;
    }
    if ((enc & 0x0fffffff) == 0x0320f003 || (enc & 0x0fff0fff) == 0x0e070f90) {
        return K_WFI;           /* ARMv7 WFI or ARMv6 mcr p15,0,rd,c7,c0,4 */
    }
    if ((enc & 0x0fbf0fff) == 0x010f0000) {
        return K_MRS;
    }
    if ((enc & 0x0fb0fff0) == 0x0120f000 ||
        ((enc & 0x0fb0f000) == 0x0320f000 && (enc & 0x000f0000))) {
        return K_MSR;
    }
    if ((enc & 0x0ffffff0) == 0x01b0f000 || (enc & 0x0ffff000) == 0x025ef000) {
        return K_ERET;
    }
    if ((enc & 0x0e500000) == 0x08500000) {
        return (enc & 0x8000) ? K_LDM_ERET : K_LDM_USER;
    }
    if ((enc & 0x0fef0fff) == 0x0ee80a10) {
        return K_FPEXC;
    }
    if ((enc & 0x0f100f10) == 0x0e000f10 && ((enc >> 16) & 15) == 7) {
        return K_NOP;
    }
    if ((enc >> 28) == 0xe && cp15_c_ok(enc)) {
        return K_CP15;
    }
    return memop_decode(enc, false, 4, dummy, 0, &m) ? K_MEM : K_TCG;
}

/* Thumb 16-bit instruction that can run unchanged at another address */
static bool t16_relocatable(unsigned hw)
{
    if (hw >= 0xe000) {
        return false;                       /* b, 32-bit prefixes */
    }
    switch (hw >> 12) {
    case 4:
        if (hw >= 0x4800) {
            return false;                   /* ldr literal */
        }
        if (hw >= 0x4700) {
            return false;                   /* bx / blx */
        }
        if (hw >= 0x4400) {                 /* hi-register add / cmp / mov */
            unsigned rd = ((hw >> 4) & 8) | (hw & 7), rm = (hw >> 3) & 15;
            return rd != 15 && rm != 15;
        }
        return true;
    case 0xa:
        return hw >= 0xa800;                /* adr is pc-relative */
    case 0xb:
        switch ((hw >> 8) & 0xf) {
        case 0: case 2: case 4: case 5: case 0xa: case 0xc:
            return true;
        case 0xf:
            return hw == 0xbf00;
        default:
            return false;                   /* cbz, cps, pop {pc}, bkpt, it */
        }
    case 0xd:
        return false;                       /* b<cond>, svc, udf */
    default:
        return true;
    }
}

static bool t16_is_memop(unsigned hw)
{
    unsigned op = hw >> 12;
    return op >= 5 && op <= 8;
}

/* Is the instruction at addr inside an IT block? Uses the traced
 * instruction starts; unknown territory counts as "yes". */
static bool in_it_block(uint32_t addr)
{
    for (uint32_t a = addr - 2; a >= addr - 16; a -= 2) {
        unsigned hw, n;
        uint32_t p;

        if (!hint_bit(nr.hint_start, a) || occ_at(a)) {
            continue;           /* (an it is never moved for a patch) */
        }
        hw = rd16(a);
        if ((hw & 0xff00) != 0xbf00 || !(hw & 0xf)) {
            continue;
        }
        n = 4 - ctz32(hw & 0xf);
        p = a + 2;
        while (n--) {
            if (p == addr) {
                return true;
            }
            p += rd16(p) >= 0xe800 ? 4 : 2;
        }
    }
    return !hint_bit(nr.hint_start, addr);
}

/* ------------------------------------------------------------------ */
/* code generation: blob, veneers, patches                            */

static void nr_flush(uint32_t addr, unsigned len)
{
    sys_icache_invalidate((void *)addr, len);
}

static uint32_t enc_ldr_pc(unsigned word_index, int rt, unsigned slot, bool store)
{
    int off = (int)slot - (int)(word_index * 4 + 8);
    uint32_t base = store ? 0xe50f0000u : 0xe51f0000u;

    return off >= 0 ? (base | 0x00800000u | (rt << 12) | off)
                    : (base | (rt << 12) | -off);
}

static uint32_t enc_arm_b(uint32_t from, uint32_t to, unsigned cond)
{
    g_assert(to - (from + 8) + 0x02000000u < 0x04000000u);  /* +-32 MB */
    return (cond << 28) | 0x0a000000u | (((to - (from + 8)) >> 2) & 0x00ffffffu);
}

static void put_thumb_bw(uint8_t *dst, uint32_t from, uint32_t to)
{
    uint32_t off = to - (from + 4);

    g_assert(off + 0x01000000u < 0x02000000u);      /* +-16 MB */
    unsigned s = (off >> 24) & 1, i1 = (off >> 23) & 1, i2 = (off >> 22) & 1;
    uint16_t hw1 = 0xf000 | (s << 10) | ((off >> 12) & 0x3ff);
    uint16_t hw2 = 0x9000 | ((~(i1 ^ s) & 1) << 13) | ((~(i2 ^ s) & 1) << 11) |
                   ((off >> 1) & 0x7ff);

    memcpy(dst, &hw1, 2);
    memcpy(dst + 2, &hw2, 2);
}

static void nr_build_blob(CPUARMState *env, void *cfn)
{
    uint32_t *b = nr.blob;
    unsigned p = B_CODE / 4, fix_kick, fix_beq, exit_w, kick_w;

#define E(w)        (b[p] = (w), p++)
#define LDR(rt, s)  E(enc_ldr_pc(p, rt, s, false))
#define STR(rt, s)  E(enc_ldr_pc(p, rt, s, true))
    b[B_ENVREGS / 4] = (uint32_t)&env->regs[0];
    b[B_VFP / 4] = (uint32_t)&env->vfp.zregs[0];
    b[B_CFN / 4] = (uint32_t)cfn;
    b[B_VBASE / 4] = V_BASE;

    /* int nrun_enter(void) */
    E(0xe92d4ff0);              /* push {r4-r11, lr} */
    E(0xed2d8b10);              /* vpush {d8-d15} */
    STR(13, B_HOSTSP);
    nr.off_resume = p * 4;
    /* B_GUEST first, then B_KICK: nr_kick sets B_KICK and then reads
     * B_GUEST, so one of the two sides always sees the other */
    E(0xe3a02001);              /* mov r2, #1 */
    STR(2, B_GUEST);
    LDR(2, B_KICK);
    E(0xe3520000);              /* cmp r2, #0 */
    fix_kick = p; E(0);         /* bne exit_kick (clears B_GUEST) */
    LDR(1, B_VFP);
    E(0xecb10b20);              /* vldmia r1!, {d0-d15} */
    E(0xecd10b20);              /* vldmia r1, {d16-d31} */
    LDR(2, B_FPSCR);
    E(0xeee12a10);              /* vmsr fpscr, r2 */
    LDR(2, B_APSR);
    E(0xe12cf002);              /* msr apsr_nzcvqg, r2 */
    LDR(0, B_ENVREGS);
    E(0xe890ffff);              /* ldm r0, {r0-r15} */
    nr.off_resume_end = p * 4;

    /* trap: ip = veneer index, guest ip in the veneer page's first word */
    nr.off_trap = p * 4;
    STR(0, B_SCR0);
    E(0xe3a00000);              /* mov r0, #0 */
    STR(0, B_GUEST);
    LDR(0, B_ENVREGS);
    E(0xe9800ffe);              /* stmib r0, {r1-r11} */
    LDR(1, B_SCR0);
    E(0xe5801000);              /* str r1, [r0] */
    E(0xe580d034);              /* str sp, [r0, #52] */
    E(0xe580e038);              /* str lr, [r0, #56] */
    E(0xe10f1000);              /* mrs r1, apsr */
    STR(1, B_APSR);
    LDR(3, B_VBASE);
    E(0xe1a0442c);              /* mov r4, ip, lsr #8 */
    E(0xe7935604);              /* ldr r5, [r3, r4, lsl #12] */
    E(0xe5805030);              /* str r5, [r0, #48] */
    LDR(1, B_VFP);
    E(0xeca10b20);              /* vstmia r1!, {d0-d15} */
    E(0xecc10b20);              /* vstmia r1, {d16-d31} */
    E(0xeef12a10);              /* vmrs r2, fpscr */
    STR(2, B_FPSCR);
    LDR(13, B_HOSTSP);
    E(0xe1a0000c);              /* mov r0, ip */
    LDR(3, B_CFN);
    E(0xe12fff33);              /* blx r3 */
    E(0xe3500000);              /* cmp r0, #0 */
    fix_beq = p; E(0);          /* beq resume */

    exit_w = p;
    nr.off_exit = p * 4;
    LDR(13, B_HOSTSP);
    E(0xecbd8b10);              /* vpop {d8-d15} */
    E(0xe8bd8ff0);              /* pop {r4-r11, pc} */
    kick_w = p;
    E(0xe3a00000);              /* mov r0, #0 */
    STR(0, B_GUEST);
    E(0xe3a00000 | R_KICK);     /* mov r0, #R_KICK */
    E(enc_arm_b((uint32_t)&b[p], (uint32_t)&b[exit_w], 0xe));
    /* exitv: a trap or kick taken in guest code left the guest's VFP
     * registers in the hardware (nr_save_context did not read them) */
    nr.off_exitv = p * 4;
    LDR(1, B_VFP);
    E(0xeca10b20);              /* vstmia r1!, {d0-d15} */
    E(0xecc10b20);              /* vstmia r1, {d16-d31} */
    E(0xeef12a10);              /* vmrs r2, fpscr */
    STR(2, B_FPSCR);
    E(enc_arm_b((uint32_t)&b[p], (uint32_t)&b[exit_w], 0xe));
    b[fix_kick] = enc_arm_b((uint32_t)&b[fix_kick], (uint32_t)&b[kick_w], 0x1);
    b[fix_beq] = enc_arm_b((uint32_t)&b[fix_beq],
                           (uint32_t)b + nr.off_resume, 0x0);
#undef E
#undef LDR
#undef STR
    nr_flush((uint32_t)b, p * 4);
    nr.enter = (int (*)(void))((uint32_t)b + B_CODE);
}

/* veneer i: Thumb entry at v (bx pc; nop), ARM entry at v + 4 */
static uint32_t veneer_addr(uint32_t vidx)
{
    return V_BASE + ((vidx >> 8) << 12) + (vidx & 0xff) * 16;
}

static uint32_t nr_make_veneer(int site_index)
{
    uint32_t vidx = ((site_index / 255) << 8) | (site_index % 255 + 1);
    uint32_t v = veneer_addr(vidx), slot = vidx & 0xff;
    uint32_t w[4];

    g_assert((vidx >> 8) < V_PAGES);
    w[0] = 0x46c04778;                          /* bx pc ; nop */
    w[1] = 0xe50fc000 | (slot * 16 + 12);       /* str ip, [page word 0] */
    w[2] = 0xe300c000 | ((vidx >> 12) << 16) | (vidx & 0xfff);  /* movw ip */
    w[3] = enc_arm_b(v + 12, (uint32_t)nr.blob + nr.off_trap, 0xe);
    memcpy((void *)v, w, 16);
    nr_flush(v, 16);
    nr.vsite[vidx] = site_index;
    return vidx;
}

/* Room for two more stubs (none is over 2 KB)? Without it a site stays with
 * its veneer: slower, with the same result. */
static bool f_room(void)
{
    static bool told;

    if (nr.f_next + 0x1000 <= F_BASE + F_SIZE) {
        return true;
    }
    if (!told) {
        told = true;
        NRLOG("stub area full: other sites stay with their veneers");
    }
    return false;
}

static uint32_t f_alloc(unsigned bytes)
{
    uint32_t a = nr.f_next;

    nr.f_next = (a + bytes + 3) & ~3u;
    g_assert(nr.f_next <= F_BASE + F_SIZE);
    return a;
}

static volatile int nr_masked;
static uint32_t cpsr_valid(CPUARMState *env);
static uint32_t nr_hf_dirty;
static uint32_t nr_make_msr_stub(NrSite *s);
static uint32_t nr_make_ret_stub(NrSite *s);
static uint32_t nr_make_ldm_eret_stub(NrSite *s);
static uint32_t nr_make_svc_stub(NrSite *s);
static uint32_t nr_make_cpsie_stub(NrSite *s);
static uint32_t nr_make_hle_stub(NrSite *s);
static uint32_t nr_make_arm_stub(NrSite *s);
static uint32_t nr_svc_pad(NrSite *s, uint32_t back, uint32_t reloc,
                           unsigned reloc_len);
static uint32_t nr_eret_done;   /* see nr_make_ret_stub */
static uint32_t ror32i(uint32_t v, unsigned n);

/* Build a zero-C-call inline stub in F_BASE for 32-bit K_FPEXC, K_MRS,
 * disable-only K_CPS (cpsid i) and register K_MSR. Returns 0 if the site
 * needs the full veneer. */
static uint32_t nr_make_fast_stub(NrSite *s)
{
    CPUARMState *env = cpu_env(nr.cs);
    uint32_t enc = s->enc, f, w[24], d[8];
    struct { int ci, di; bool is_str; } fix[24];
    int p = 0, nf = 0, nd = 0;

    if (s->kind != K_HLE && !f_room()) {
        return 0;
    }
    if (s->kind == K_MSR) {
        return nr_make_msr_stub(s);
    }
    if (s->kind == K_ERET || s->kind == K_LDM_USER) {
        return nr_make_ret_stub(s);
    }
    if (s->kind == K_LDM_ERET && nr.nano6 && !s->thumb &&
        s->enc == 0xe8fddfffu) {
        return nr_make_ldm_eret_stub(s);
    }
    if (s->kind == K_SVC) {
        return nr_make_svc_stub(s);
    }
    if (s->kind == K_HLE) {
        return s->thumb ? nr_make_hle_stub(s) : nr_make_arm_stub(s);
    }
    if (s->kind == K_CPS && s->len == 4 &&
        (s->thumb ? s->enc == 0xf3af8440u : s->enc == 0xf1080080u)) {
        return nr_make_cpsie_stub(s);           /* cpsie i */
    }

    if (s->len != 4 || (!nr.nano6 && (s->addr - IRAM_BASE < IRAM_SIZE))) {
        return 0;
    }
    if (s->kind == K_FPEXC) {
        unsigned rt = (enc >> 12) & 15;
        bool is_read = (enc >> 20) & 1;

        if (rt == 13 || rt == 15) {
            return 0;
        }
        if (s->thumb) {
            w[p++] = 0x46c04778u;               /* bx pc ; nop */
        }
        int scr0 = nd; d[nd++] = 0;
        int scr1 = is_read ? -1 : nd;
        if (!is_read) {
            d[nd++] = 0;
        }
        int ptr = nd; d[nd++] = (uint32_t)&env->vfp.xregs[ARM_VFP_FPEXC];
        int ret = nd; d[nd++] = (s->addr + 4) | (s->thumb ? 1 : 0);

        fix[nf++] = (typeof(fix[0])){ p, scr0, true };
        w[p++] = 0xe58f0000u;                   /* str r0, scr0 */
        if (is_read) {
            fix[nf++] = (typeof(fix[0])){ p, ptr, false };
            w[p++] = 0xe59f0000u;               /* ldr r0, ptr */
            w[p++] = 0xe5900000u;               /* ldr r0, [r0] */
            if (rt != 0) {
                w[p++] = 0xe1a00000u | (rt << 12); /* mov rt, r0 */
                fix[nf++] = (typeof(fix[0])){ p, scr0, false };
                w[p++] = 0xe59f0000u;           /* ldr r0, scr0 */
            }
        } else {
            fix[nf++] = (typeof(fix[0])){ p, scr1, true };
            w[p++] = 0xe58f1000u;               /* str r1, scr1 */
            if (rt != 0) {
                w[p++] = 0xe1a00000u | rt;      /* mov r0, rt */
            }
            w[p++] = 0xe2000101u;               /* and r0, r0, #0x40000000 */
            fix[nf++] = (typeof(fix[0])){ p, ptr, false };
            w[p++] = 0xe59f1000u;               /* ldr r1, ptr */
            w[p++] = 0xe5810000u;               /* str r0, [r1] */
            fix[nf++] = (typeof(fix[0])){ p, scr0, false };
            w[p++] = 0xe59f0000u;               /* ldr r0, scr0 */
            fix[nf++] = (typeof(fix[0])){ p, scr1, false };
            w[p++] = 0xe59f1000u;               /* ldr r1, scr1 */
        }
        fix[nf++] = (typeof(fix[0])){ p, ret, false };
        w[p++] = 0xe59ff000u;                   /* ldr pc, ret */
    } else if (s->kind == K_CP15 && nr.nano6 && !s->thumb &&
               (enc & 0x0fef0fffu) == 0x0e010f50u) {
        /* ARM1176 Secure CPACR read/write (lazy VFP enable/disable) */
        unsigned rt = (enc >> 12) & 15;
        bool is_read = (enc >> 20) & 1;

        if (rt == 13 || rt == 15) {
            return 0;
        }
        int scr0 = nd; d[nd++] = 0;
        int scr1 = is_read ? -1 : nd;
        if (!is_read) {
            d[nd++] = 0;
        }
        int ptr = nd; d[nd++] = (uint32_t)&env->cp15.cpacr_el1;
        int p_dirty = is_read ? -1 : nd;
        if (!is_read) {
            d[nd++] = (uint32_t)&nr_hf_dirty;
        }
        int ret = nd; d[nd++] = s->addr + 4;

        fix[nf++] = (typeof(fix[0])){ p, scr0, true };
        w[p++] = 0xe58f0000u;                   /* str r0, scr0 */
        if (is_read) {
            fix[nf++] = (typeof(fix[0])){ p, ptr, false };
            w[p++] = 0xe59f0000u;               /* ldr r0, ptr */
            w[p++] = 0xe5900000u;               /* ldr r0, [r0] */
            if (rt != 0) {
                w[p++] = 0xe1a00000u | (rt << 12); /* mov rt, r0 */
                fix[nf++] = (typeof(fix[0])){ p, scr0, false };
                w[p++] = 0xe59f0000u;           /* ldr r0, scr0 */
            }
        } else {
            fix[nf++] = (typeof(fix[0])){ p, scr1, true };
            w[p++] = 0xe58f1000u;               /* str r1, scr1 */
            if (rt != 0) {
                w[p++] = 0xe1a00000u | rt;      /* mov r0, rt */
            }
            w[p++] = 0xe200060fu;               /* and r0, r0, #0x00f00000 */
            w[p++] = 0xe3800103u;               /* orr r0, r0, #0xc0000000 */
            fix[nf++] = (typeof(fix[0])){ p, ptr, false };
            w[p++] = 0xe59f1000u;               /* ldr r1, ptr */
            w[p++] = 0xe5810000u;               /* str r0, [r1] */
            fix[nf++] = (typeof(fix[0])){ p, p_dirty, false };
            w[p++] = 0xe59f1000u;               /* ldr r1, p_dirty */
            w[p++] = 0xe3a00001u;               /* mov r0, #1 */
            w[p++] = 0xe5810000u;               /* str r0, [r1] */
            fix[nf++] = (typeof(fix[0])){ p, scr0, false };
            w[p++] = 0xe59f0000u;               /* ldr r0, scr0 */
            fix[nf++] = (typeof(fix[0])){ p, scr1, false };
            w[p++] = 0xe59f1000u;               /* ldr r1, scr1 */
        }
        fix[nf++] = (typeof(fix[0])){ p, ret, false };
        w[p++] = 0xe59ff000u;                   /* ldr pc, ret */
    } else if (s->kind == K_MRS) {
        bool spsr = s->thumb ? (enc >> 20) & 1 : (enc >> 22) & 1;
        unsigned rd = s->thumb ? (enc >> 8) & 15 : (enc >> 12) & 15;

        if (rd == 13 || rd == 15) {
            return 0;
        }
        if (s->thumb) {
            w[p++] = 0x46c04778u;               /* bx pc ; nop */
        }
        int scr0 = nd; d[nd++] = 0;
        int ret = nd; d[nd++] = (s->addr + 4) | (s->thumb ? 1 : 0);
        if (spsr) {
            int ptr = nd; d[nd++] = (uint32_t)&env->spsr;
            fix[nf++] = (typeof(fix[0])){ p, scr0, true };
            w[p++] = 0xe58f0000u;               /* str r0, scr0 */
            fix[nf++] = (typeof(fix[0])){ p, ptr, false };
            w[p++] = 0xe59f0000u;               /* ldr r0, ptr */
            w[p++] = 0xe5900000u;               /* ldr r0, [r0] */
            if (rd != 0) {
                w[p++] = 0xe1a00000u | (rd << 12);
                fix[nf++] = (typeof(fix[0])){ p, scr0, false };
                w[p++] = 0xe59f0000u;
            }
            fix[nf++] = (typeof(fix[0])){ p, ret, false };
            w[p++] = 0xe59ff000u;
        } else {
            int scr1 = nd; d[nd++] = 0;
            int p_uc = nd; d[nd++] = (uint32_t)&env->uncached_cpsr;
            int p_daif = nd; d[nd++] = (uint32_t)&env->daif;
            int m_apsr = nd; d[nd++] = 0xf80f0000u;
            fix[nf++] = (typeof(fix[0])){ p, scr0, true };
            w[p++] = 0xe58f0000u;               /* str r0, scr0 */
            fix[nf++] = (typeof(fix[0])){ p, scr1, true };
            w[p++] = 0xe58f1000u;               /* str r1, scr1 */
            w[p++] = 0xe10f0000u;               /* mrs r0, apsr */
            fix[nf++] = (typeof(fix[0])){ p, m_apsr, false };
            w[p++] = 0xe59f1000u;               /* ldr r1, m_apsr */
            w[p++] = 0xe0000001u;               /* and r0, r0, r1 */
            fix[nf++] = (typeof(fix[0])){ p, p_uc, false };
            w[p++] = 0xe59f1000u;               /* ldr r1, p_uc */
            w[p++] = 0xe5911000u;               /* ldr r1, [r1] */
            w[p++] = 0xe1800001u;               /* orr r0, r0, r1 */
            fix[nf++] = (typeof(fix[0])){ p, p_daif, false };
            w[p++] = 0xe59f1000u;               /* ldr r1, p_daif */
            w[p++] = 0xe5911000u;               /* ldr r1, [r1] */
            w[p++] = 0xe2011f70u;               /* and r1, r1, #0x1c0 */
            w[p++] = 0xe1800001u;               /* orr r0, r0, r1 */
            /* T, IT and J read as zero (cpsr_read & ~CPSR_EXEC in nr_trap) */
            if (rd != 0) {
                w[p++] = 0xe1a00000u | (rd << 12);
                fix[nf++] = (typeof(fix[0])){ p, scr0, false };
                w[p++] = 0xe59f0000u;
            }
            /* mrs r1: the result is in r1 now; restoring the saved r1
             * would hand the guest its old r1 instead of the CPSR */
            if (rd != 1) {
                fix[nf++] = (typeof(fix[0])){ p, scr1, false };
                w[p++] = 0xe59f1000u;           /* ldr r1, scr1 */
            }
            fix[nf++] = (typeof(fix[0])){ p, ret, false };
            w[p++] = 0xe59ff000u;               /* ldr pc, ret */
        }
    } else if (s->kind == K_CPS) {
        unsigned imod = s->thumb ? (enc >> 9) & 3 : (enc >> 18) & 3;
        unsigned m = s->thumb ? (enc >> 8) & 1 : (enc >> 17) & 1;
        unsigned aif = s->thumb ? (enc >> 5) & 7 : (enc >> 6) & 7;

        if (m || imod != 3 || (aif & 4)) {
            return 0;
        }
        uint32_t mask = ((aif & 2) ? CPSR_I : 0) | ((aif & 1) ? CPSR_F : 0);
        if (!mask) {
            return 0;
        }
        if (s->thumb) {
            w[p++] = 0x46c04778u;               /* bx pc ; nop */
        }
        int scr0 = nd; d[nd++] = 0;
        int scr1 = nd; d[nd++] = 0;
        int scrf = nd; d[nd++] = 0;
        int p_uc = nd; d[nd++] = (uint32_t)&env->uncached_cpsr;
        int p_daif = nd; d[nd++] = (uint32_t)&env->daif;
        int ret = nd; d[nd++] = (s->addr + 4) | (s->thumb ? 1 : 0);

        fix[nf++] = (typeof(fix[0])){ p, scr0, true };
        w[p++] = 0xe58f0000u;                   /* str r0, scr0 */
        fix[nf++] = (typeof(fix[0])){ p, scr1, true };
        w[p++] = 0xe58f1000u;                   /* str r1, scr1 */
        w[p++] = 0xe10f0000u;                   /* mrs r0, apsr */
        fix[nf++] = (typeof(fix[0])){ p, scrf, true };
        w[p++] = 0xe58f0000u;                   /* str r0, scrf */
        fix[nf++] = (typeof(fix[0])){ p, p_uc, false };
        w[p++] = 0xe59f0000u;                   /* ldr r0, p_uc */
        w[p++] = 0xe5900000u;                   /* ldr r0, [r0] */
        w[p++] = 0xe200001fu;                   /* and r0, r0, #0x1f */
        w[p++] = 0xe3500010u;                   /* cmp r0, #0x10 */
        w[p++] = 0x0a000003u;                   /* beq +4 (skip 3 insns) */
        fix[nf++] = (typeof(fix[0])){ p, p_daif, false };
        w[p++] = 0xe59f1000u;                   /* ldr r1, p_daif */
        w[p++] = 0xe5910000u;                   /* ldr r0, [r1] */
        w[p++] = 0xe3800000u | mask;            /* orr r0, r0, #mask */
        w[p++] = 0xe5810000u;                   /* str r0, [r1] */
        fix[nf++] = (typeof(fix[0])){ p, scrf, false };
        w[p++] = 0xe59f0000u;                   /* ldr r0, scrf */
        w[p++] = 0xe128f000u;                   /* msr apsr_nzcvq, r0 */
        fix[nf++] = (typeof(fix[0])){ p, scr0, false };
        w[p++] = 0xe59f0000u;                   /* ldr r0, scr0 */
        fix[nf++] = (typeof(fix[0])){ p, scr1, false };
        w[p++] = 0xe59f1000u;                   /* ldr r1, scr1 */
        fix[nf++] = (typeof(fix[0])){ p, ret, false };
        w[p++] = 0xe59ff000u;                   /* ldr pc, ret */
    } else {
        return 0;
    }
    for (int i = 0; i < nf; i++) {
        uint32_t off = (uint32_t)((p + fix[i].di - fix[i].ci - 2) * 4);
        w[fix[i].ci] |= off;
    }
    for (int i = 0; i < nd; i++) {
        w[p + i] = d[i];
    }
    f = f_alloc((p + nd) * 4);
    memcpy((void *)f, w, (p + nd) * 4);
    nr_flush(f, (p + nd) * 4);
    return f;
}

/*
 * msr <cpsr|spsr>_<fields>, <rN|#imm> (32-bit) without the C path.
 *
 * spsr: env->spsr = (spsr & ~K) | (value & K), always.
 * cpsr: when the current and the new mode are both SVC, ABT, UND, IRQ or
 *   SYS (one exception level, so hflags stay valid; not USR or FIQ) and the
 *   write changes nothing else but NZCVQ, GE and I. A mode change swaps
 *   r13, r14 and the SPSR with env's banks as switch_mode() does (the
 *   guest's r13 and r14 are the host's while it runs natively). Flags go
 *   to the host APSR, I to env->daif. When I ends clear, the C path takes
 *   over if anything is pending (interrupt_request, exit_request, B_KICK;
 *   checked again after nr_masked = 0, as nr_prepare orders it) or if
 *   nr_prepare might inject the lazy-VFP exception (SYS mode, guest
 *   FPEXC.EN clear): the first stub (phase 2, section 3) skipped that check
 *   and swipes stopped being recognised.
 * Every other case goes to the site's veneer, which emulates the msr in C.
 * Whatever the stub changed by then (mode and banks) is what the msr sets,
 * so doing it again gives the same state.
 * NANO7_NRUN_MSR_SLOW=1: veneer only; NANO7_NRUN_MSR_NOSWITCH=1: mode
 * changes to the veneer.
 */
#define X 0xff
static const uint8_t nr_msr_bank[32] = {   /* QEMU's bank_number(), or X */
    X, X, X, X, X, X, X, X, X, X, X, X, X, X, X, X,
    X, X, 4 /* IRQ */, 1 /* SVC */, X, X, X, 2 /* ABT */,
    X, X, X, 3 /* UND */, X, X, X, 0 /* SYS */,
};
#undef X

/* the same with USR in the USR/SYS bank: for the eret and svc stubs, which
 * may cross between EL0 and EL1 (they set nr_hf_dirty) */
#define X 0xff
static const uint8_t nr_ret_bank[32] = {
    X, X, X, X, X, X, X, X, X, X, X, X, X, X, X, X,
    0 /* USR */, X, 4 /* IRQ */, 1 /* SVC */, X, X, X, 2 /* ABT */,
    X, X, X, 3 /* UND */, X, X, X, 0 /* SYS */,
};
#undef X

/* A stub changed the mode between USR and a privileged mode without
 * arm_rebuild_hflags(): every way from native code back into C (the
 * veneer's nr_site_c, the return of nr.enter()) rebuilds them first. */
static uint32_t nr_hf_dirty;

static inline void nr_hf_fix(CPUARMState *env)
{
    if (nr_hf_dirty) {
        nr_hf_dirty = 0;
        arm_rebuild_hflags(env);
    }
}

static uint32_t nr_make_msr_stub(NrSite *s)
{
    CPUARMState *env = cpu_env(nr.cs);
    CPUState *cs = nr.cs;
    uint32_t enc = s->enc, w[192], d[40], f, v, val = 0;
    struct { int ci, di; } fix[96];
    struct { int ci, lab; } br[32];
    int lab[8], p = 0, nf = 0, nd = 0, nb = 0, sv[5];
    unsigned rn = 0, fm, scr[5], a, b, c, e, rv;
    bool spsr, imm = false;
    static int slow = -1, noswitch = -1;

    if (slow < 0) {
        const char *ev = getenv("NANO7_NRUN_MSR_SLOW");
        slow = ev && ev[0] == '1';
        ev = getenv("NANO7_NRUN_MSR_NOSWITCH");
        noswitch = ev && ev[0] == '1';
    }
    if (slow || s->len != 4 || (!nr.nano6 && s->addr - IRAM_BASE < IRAM_SIZE)) {
        return 0;
    }
    if (s->thumb) {
        if ((enc & 0xffe0f0ff) != 0xf3808000) {
            return 0;
        }
        spsr = (enc >> 20) & 1;
        fm = (enc >> 8) & 15;
        rn = (enc >> 16) & 15;
    } else if ((enc & 0x0fb0fff0) == 0x0120f000) {
        spsr = (enc >> 22) & 1;
        fm = (enc >> 16) & 15;
        rn = enc & 15;
    } else if ((enc & 0x0fb0f000) == 0x0320f000) {
        spsr = (enc >> 22) & 1;
        fm = (enc >> 16) & 15;
        imm = true;
        val = ror32i(enc & 0xff, 2 * ((enc >> 8) & 15));
    } else {
        return 0;
    }
    if ((!imm && rn >= 13) || !fm) {
        return 0;
    }
    for (unsigned r = 0, n = 0; n < 5; r++) {
        if (imm || r != rn) {
            scr[n++] = r;
        }
    }
    a = scr[0]; b = scr[1]; c = scr[2]; e = scr[3];
    rv = imm ? scr[4] : rn;
    uint32_t mask = ((fm & 1) ? 0xffu : 0) | ((fm & 2) ? 0xff00u : 0) |
                    ((fm & 4) ? 0xff0000u : 0) | ((fm & 8) ? 0xff000000u : 0);
    mask &= cpsr_valid(env);
    if (!spsr && imm && (mask & CPSR_M) && nr_msr_bank[val & 0x1f] == 0xff) {
        return 0;               /* to a mode the stub never handles */
    }

    /* the veneer, for everything the stub does not do */
    s->vidx = nr_make_veneer(s - nr.sites);
    v = veneer_addr(s->vidx) + 4;               /* its ARM entry */

#define LIT(x) (d[nd] = (x), nd++)
#define LDRL(r, di) (fix[nf++] = (typeof(fix[0])){ p, di }, w[p++] = 0xe59f0000u | (r) << 12)
#define STRL(r, di) (fix[nf++] = (typeof(fix[0])){ p, di }, w[p++] = 0xe58f0000u | (r) << 12)
#define BR(cond, l) (br[nb++] = (typeof(br[0])){ p, l }, w[p++] = (uint32_t)(cond) << 28 | 0x0a000000u)
#define LABEL(l) (lab[l] = p)
#define LDR(rt, rn_) (w[p++] = 0xe5900000u | (rn_) << 16 | (rt) << 12)
#define STR(rt, rn_) (w[p++] = 0xe5800000u | (rn_) << 16 | (rt) << 12)
    enum { L_BAIL, L_UNMASK, L_FLAGS, L_VFPOK, L_NOSW };
    int nsv = imm ? 5 : 4;
    int scrf = LIT(0), ret = LIT((s->addr + 4) | (s->thumb ? 1 : 0));
    int vent = LIT(v), lval = LIT(val);

    for (int i = 0; i < nsv; i++) {
        sv[i] = LIT(0);
    }
    if (s->thumb) {
        w[p++] = 0x46c04778u;                   /* bx pc ; nop */
    }
    for (int i = 0; i < nsv; i++) {
        STRL(scr[i], sv[i]);
    }
    if (imm) {
        LDRL(rv, lval);
    }
    if (spsr) {
        int p_spsr = LIT((uint32_t)&env->spsr), k = LIT(mask);

        LDRL(a, p_spsr);
        LDR(b, a);                                      /* b = spsr */
        w[p++] = 0xe0200000u | b << 16 | c << 12 | rv;  /* eor c, b, rv */
        LDRL(e, k);
        w[p++] = 0xe0000000u | c << 16 | c << 12 | e;   /* and c, c, e */
        w[p++] = 0xe0200000u | b << 16 | b << 12 | c;   /* eor b, b, c */
        STR(b, a);
        for (int i = 0; i < nsv; i++) {
            LDRL(scr[i], sv[i]);
        }
        LDRL(15, ret);
    } else {
        uint32_t if_mask = nr.nano6 ? (mask & (CPSR_I | CPSR_F)) : (mask & CPSR_I);
        uint32_t k = mask & ~(CPSR_EXEC | CPSR_NZCV | CPSR_Q | CPSR_GE | if_mask);
        uint32_t fl = (fm & 8 ? 0x8u : 0) | (fm & 4 ? 0x4u : 0);
        bool sw = (mask & CPSR_M) && !noswitch;
        int p_uc = LIT((uint32_t)&env->uncached_cpsr);
        int p_daif = LIT((uint32_t)&env->daif);
        int p_ir = LIT((uint32_t)&cs->interrupt_request);
        int p_exit = LIT((uint32_t)&cs->exit_request);
        int p_kick = LIT((uint32_t)&nr.blob[B_KICK / 4]);
        int p_mask = LIT((uint32_t)&nr_masked);
        int p_fpexc = LIT((uint32_t)&env->vfp.xregs[ARM_VFP_FPEXC]);
        int p_vfpok = LIT((uint32_t)&nr.vfp_ok);
        int p_btab = LIT((uint32_t)nr_msr_bank);
        int kk = LIT(sw ? k & ~CPSR_M : k);

        w[p++] = 0xe10f0000u | a << 12;                 /* mrs a, apsr */
        STRL(a, scrf);
        LDRL(a, p_uc);
        LDR(a, a);
        LDRL(b, p_daif);
        LDR(b, b);
        w[p++] = 0xe2000f70u | b << 16 | b << 12;       /* and b, b, #0x1c0 */
        w[p++] = 0xe1800000u | a << 16 | a << 12 | b;   /* orr a, a, b: cur */
        w[p++] = 0xe200001fu | a << 16 | b << 12;       /* and b, a, #0x1f */
        LDRL(c, p_btab);
        w[p++] = 0xe7d00000u | c << 16 | b << 12 | b;   /* ldrb b, [c, b] */
        w[p++] = 0xe35000ffu | b << 16;                 /* cmp b, #0xff */
        BR(0x0, L_BAIL);                                /* beq bail: USR, FIQ.. */
        w[p++] = 0xe0200000u | a << 16 | c << 12 | rv;  /* eor c, a, rv */
        LDRL(e, kk);
        w[p++] = 0xe1100000u | c << 16 | e;             /* tst c, e */
        BR(0x1, L_BAIL);                                /* bne bail */
        if (sw) {
            int p_r13 = LIT((uint32_t)&env->banked_r13[0]);
            int p_r14 = LIT((uint32_t)&env->banked_r14[0]);
            int p_bspsr = LIT((uint32_t)&env->banked_spsr[0]);
            int p_spsr = LIT((uint32_t)&env->spsr);

            w[p++] = 0xe200001fu | rv << 16 | c << 12;  /* and c, rv, #0x1f */
            LDRL(e, p_btab);
            w[p++] = 0xe7d00000u | e << 16 | c << 12 | c; /* ldrb c, [e, c] */
            w[p++] = 0xe35000ffu | c << 16;             /* cmp c, #0xff */
            BR(0x0, L_BAIL);
            w[p++] = 0xe1500000u | b << 16 | c;         /* cmp b, c */
            BR(0x0, L_NOSW);                            /* same bank */
            /* old mode's r13, r14, SPSR into bank b */
            LDRL(e, p_r13);
            w[p++] = 0xe7800100u | e << 16 | 13 << 12 | b; /* str sp, [e, b, lsl #2] */
            LDRL(e, p_r14);
            w[p++] = 0xe7800100u | e << 16 | 14 << 12 | b; /* str lr, [e, b, lsl #2] */
            LDRL(e, p_spsr);
            LDR(e, e);
            LDRL(a, p_bspsr);
            w[p++] = 0xe0800180u | a << 16 | a << 12 | b; /* add a, a, b, lsl #3 */
            STR(e, a);
            w[p++] = 0xe3a00000u | e << 12;             /* mov e, #0 */
            w[p++] = 0xe5800004u | a << 16 | e << 12;   /* str e, [a, #4] */
            /* the new mode's from bank c */
            LDRL(e, p_r13);
            w[p++] = 0xe7900100u | e << 16 | 13 << 12 | c; /* ldr sp, [e, c, lsl #2] */
            LDRL(e, p_r14);
            w[p++] = 0xe7900100u | e << 16 | 14 << 12 | c; /* ldr lr, [e, c, lsl #2] */
            LDRL(a, p_bspsr);
            w[p++] = 0xe0800180u | a << 16 | a << 12 | c; /* add a, a, c, lsl #3 */
            LDR(e, a);
            LDRL(a, p_spsr);
            STR(e, a);
            LDRL(a, p_uc);
            LDR(e, a);
            w[p++] = 0xe3c0001fu | e << 16 | e << 12;   /* bic e, e, #0x1f */
            w[p++] = 0xe200001fu | rv << 16 | b << 12;  /* and b, rv, #0x1f */
            w[p++] = 0xe1800000u | e << 16 | e << 12 | b; /* orr e, e, b */
            STR(e, a);
            LABEL(L_NOSW);
        }
        if (mask & CPSR_I) {
            w[p++] = 0xe3100080u | rv << 16;            /* tst rv, #0x80 */
            BR(0x0, L_UNMASK);                          /* beq unmask */
            LDRL(a, p_daif);
            LDR(b, a);
            if (if_mask & CPSR_F) {
                w[p++] = 0xe3c00000u | b << 16 | b << 12 | if_mask; /* bic b, #I|F */
                w[p++] = 0xe2000000u | rv << 16 | c << 12 | if_mask; /* and c, rv, #I|F */
                w[p++] = 0xe1800000u | b << 16 | b << 12 | c;       /* orr b, b, c */
                STR(b, a);
                w[p++] = 0xe3100040u | b << 16;         /* tst b, #F */
                BR(0x1, L_FLAGS);                       /* bne flags (F still masked) */
                LDRL(a, p_ir);
                LDR(a, a);
                w[p++] = 0xe3100000u | a << 16 | CPU_INTERRUPT_FIQ;
                BR(0x1, L_BAIL);
            } else {
                w[p++] = 0xe3800080u | b << 16 | b << 12;   /* orr b, b, #I */
                STR(b, a);
            }
            BR(0xe, L_FLAGS);
        } else {
            /* I stays: the checks below only when it is clear */
            LDRL(a, p_daif);
            LDR(a, a);
            w[p++] = 0xe3100080u | a << 16;             /* tst a, #0x80 */
            BR(0x1, L_FLAGS);                           /* bne flags */
        }
        LABEL(L_UNMASK);
        if (nr.nano6) {
            /* Nano 6 tasks run in SVC mode and use CPACR CP10/CP11 for lazy
             * VFP, guarded by the IRQ nesting byte at 0x220078e0. */
            int p_cpacr = LIT((uint32_t)&env->cp15.cpacr_el1);
            int p_nest = LIT(0x220078e0u);

            LDRL(a, p_uc);
            LDR(a, a);
            w[p++] = 0xe200001fu | a << 16 | a << 12;   /* and a, a, #0x1f */
            w[p++] = 0xe3500013u | a << 16;             /* cmp a, #SVC */
            BR(0x1, L_VFPOK);                           /* bne vfpok */
            LDRL(a, p_cpacr);
            LDR(a, a);
            w[p++] = 0xe310060fu | a << 16;             /* tst a, #0xf00000 */
            BR(0x1, L_VFPOK);                           /* bne vfpok */
            LDRL(a, p_nest);
            w[p++] = 0xe5d00000u | a << 16 | a << 12;   /* ldrb a, [a] */
            w[p++] = 0xe3500000u | a << 16;             /* cmp a, #0 */
            BR(0x1, L_VFPOK);                           /* bne vfpok */
            LDRL(a, p_vfpok);
            w[p++] = 0xe5d00000u | a << 16 | a << 12;   /* ldrb a, [a] */
            w[p++] = 0xe3500000u | a << 16;             /* cmp a, #0 */
            BR(0x1, L_BAIL);                            /* bne bail */
        } else {
            /* SYS mode with the guest's VFP off: nr_prepare may have to inject
             * the lazy-VFP undefined exception (vfp_needs_inject) before the
             * task runs on, or its VFP code would use another task's
             * registers. Leave that to the C path. */
            LDRL(a, p_uc);
            LDR(a, a);
            w[p++] = 0xe200001fu | a << 16 | a << 12;   /* and a, a, #0x1f */
            w[p++] = 0xe350001fu | a << 16;             /* cmp a, #0x1f */
            BR(0x1, L_VFPOK);                           /* bne vfpok */
            LDRL(a, p_fpexc);
            LDR(a, a);
            w[p++] = 0xe3100101u | a << 16;             /* tst a, #EN */
            BR(0x1, L_VFPOK);                           /* bne vfpok */
            LDRL(a, p_vfpok);
            w[p++] = 0xe5d00000u | a << 16 | a << 12;   /* ldrb a, [a] */
            w[p++] = 0xe3500000u | a << 16;             /* cmp a, #0 */
            BR(0x1, L_BAIL);                            /* bne bail */
        }
        LABEL(L_VFPOK);
        for (int pass = 0; pass < 2; pass++) {
            if (pass) {
                LDRL(a, p_daif);
                LDR(b, a);
                if (if_mask & CPSR_F) {
                    w[p++] = 0xe3c00000u | b << 16 | b << 12 | if_mask;
                    w[p++] = 0xe2000000u | rv << 16 | c << 12 | if_mask;
                    w[p++] = 0xe1800000u | b << 16 | b << 12 | c;
                } else {
                    w[p++] = 0xe3c00080u | b << 16 | b << 12;   /* bic b, b, #I */
                }
                STR(b, a);
                LDRL(a, p_mask);
                w[p++] = 0xe3a00000u | b << 12;             /* mov b, #0 */
                STR(b, a);
                w[p++] = 0xf57ff05bu;                       /* dmb ish */
            }
            LDRL(a, p_ir);
            LDR(a, a);
            LDRL(b, p_kick);
            LDR(b, b);
            w[p++] = 0xe1800000u | a << 16 | a << 12 | b;   /* orr a, a, b */
            LDRL(b, p_exit);
            w[p++] = 0xe5d00000u | b << 16 | b << 12;       /* ldrb b, [b] */
            w[p++] = 0xe1900000u | a << 16 | a << 12 | b;   /* orrs a, a, b */
            BR(0x1, L_BAIL);                                /* bne bail */
        }
        LABEL(L_FLAGS);
        if (fl) {
            w[p++] = 0xe120f000u | fl << 16 | rv;       /* msr apsr_<f>, rv */
        }
        if (fl != 0xc) {
            /* the flags this write leaves alone: as they were */
            LDRL(a, scrf);
            w[p++] = 0xe120f000u | (0xcu & ~fl) << 16 | a;
        }
        for (int i = 0; i < nsv; i++) {
            LDRL(scr[i], sv[i]);
        }
        LDRL(15, ret);
        LABEL(L_BAIL);
        LDRL(a, scrf);
        w[p++] = 0xe12cf000u | a;                       /* msr apsr_nzcvqg, a */
        for (int i = 0; i < nsv; i++) {
            LDRL(scr[i], sv[i]);
        }
        LDRL(15, vent);
    }
#undef LIT
#undef LDRL
#undef STRL
#undef BR
#undef LABEL
#undef LDR
#undef STR
    g_assert(p + nd <= ARRAY_SIZE(w) && nd <= ARRAY_SIZE(d) &&
             nf <= ARRAY_SIZE(fix) && nb <= ARRAY_SIZE(br));
    for (int i = 0; i < nf; i++) {
        w[fix[i].ci] |= (uint32_t)((p + fix[i].di - fix[i].ci - 2) * 4);
    }
    for (int i = 0; i < nb; i++) {
        w[br[i].ci] |= (uint32_t)(lab[br[i].lab] - br[i].ci - 2) & 0xffffffu;
    }
    for (int i = 0; i < nd; i++) {
        w[p + i] = d[i];
    }
    if (getenv("NANO7_NRUN_MSR_DUMP")) {
        /* for review: disassemble with capstone at the printed address */
        fprintf(stderr, "[nrun-msrstub] site %08x enc %08x code %d lit %d at %08x:",
                s->addr, enc, p, nd, nr.f_next);
        for (int i = 0; i < p + nd; i++) {
            fprintf(stderr, " %08x", w[i]);
        }
        fputc('\n', stderr);
    }
    f = f_alloc((p + nd) * 4);
    memcpy((void *)f, w, (p + nd) * 4);
    nr_flush(f, (p + nd) * 4);
    return f;
}

/*
 * Exception return (movs pc, rM / subs pc, lr, #n / Thumb subs pc, lr, #n)
 * and the user-bank load "ldm rN, {..}^" without the C path.
 *
 * eret: when the current mode is SVC, ABT, UND or IRQ and the SPSR's mode
 *   is SVC, ABT, UND, IRQ, SYS or USR (to USR, nr_hf_dirty: hflags are
 *   rebuilt at the next C entry), the SPSR has no IT, J, E or IL bits and
 *   keeps A and F as they are. r13, r14 and the SPSR swap with env's banks
 *   as switch_mode() does, the mode goes to uncached_cpsr, I to env->daif,
 *   the flags to the host APSR. Before anything changes, the C path takes
 *   the whole eret if the lazy-VFP exception may be due (USR or SYS target
 *   with FPEXC.EN clear) or, when I ends clear, if anything is pending
 *   (interrupt_request, exit_request, B_KICK); when I ends set, if
 *   exit_request or anything but a hard interrupt is pending. After the
 *   change, with I clear, nr_masked = 0, a barrier and the pending check
 *   again (nr_prepare's order): if something came in, the eret is already
 *   done, so the stub enters the site's veneer with nr_eret_done = the new
 *   pc | T and nr_emulate only resumes there.
 * ldm^: current mode SVC, ABT, UND or IRQ; increment-after, no write-back,
 *   no pc; a word-aligned range inside DRAM or IRAM (read in place, as
 *   nr_mem does). r13/r14 of the list go to env's USR/SYS bank, the rest
 *   are loaded by a native ldm (the same registers in these modes).
 * Every other case goes to the veneer, before the stub changed anything.
 * NANO7_NRUN_ERET_SLOW=1: veneer only.
 */
static int enc_imm12(uint32_t v)
{
    for (int r = 0; r < 16; r++) {
        uint32_t x = (v << (2 * r)) | (r ? v >> (32 - 2 * r) : 0);
        if (x < 256) {
            return (r << 8) | x;
        }
    }
    return -1;
}

static uint32_t imm12_must(uint32_t v)
{
    int i = enc_imm12(v);

    g_assert(i >= 0);
    return i;
}

/*
 * A task that uses the VFP comes back with FPEXC.EN clear and another one's
 * registers in it. On the first VFP instruction the OS would take the
 * undefined exception and switch them (0x080033a8, 0x08005f88, 0x0862d294,
 * 0x083143c0): FPSCR and d0-d15 to the owner's area, those of the current
 * task from its own, owner = current, EN set. Here VFP instructions do not
 * trap, so nr_prepare injects that exception on the way back to the task,
 * 1,200 times a second in the Clock app. The eret stub does the same by
 * itself: what the code above leaves behind is just that.
 * NANO7_NRUN_VFPSW_SLOW=1: always the exception.
 */
#define VFPSW_CRC   0x33420f18u
static uint32_t nr_code_crc(const uint32_t (*r)[2], int n);
static uint32_t nr_vfpsw_n;

static bool nr_vfpsw_ok(void)
{
    static const uint32_t rr[4][2] = {
        { 0x080033a8, 0x080033ea }, { 0x08005f88, 0x08005fae },
        { 0x0862d294, 0x0862d380 }, { 0x083143c0, 0x08314418 },
    };
    static int ok;

    if (nr.nano6) {
        return false;
    }

    if (!ok) {
        const char *e = getenv("NANO7_NRUN_VFPSW_SLOW");
        uint32_t crc = nr_code_crc(rr, 4);

        ok = crc == VFPSW_CRC && !(e && e[0] == '1') ? 1 : -1;
        NRLOG("lazy VFP code: crc 0x%08x, %s", crc,
              ok > 0 ? "switched in the eret stub" : "always by exception");
    }
    return ok > 0;
}

static uint32_t nr_make_ldm_eret_stub(NrSite *s)
{
    /* Fast inline stub for nano 6's `ldmfd sp!, {r0-r12, lr, pc}^` (0xe8fddfff)
     * in SVC->SVC returns (IRQ exit at 0x22004a88 & task switch at 0x22005114). */
    CPUARMState *env = cpu_env(nr.cs);
    CPUState *cs = nr.cs;
    uint32_t w[220], d[48], f, v;
    struct { int ci, di; } fix[96];
    struct { int ci, lab; } br[32];
    int lab[12], p = 0, nf = 0, nd = 0, nb = 0;
    static int slow = -1;

    if (slow < 0) {
        const char *ev = getenv("NANO7_NRUN_ERET_SLOW");
        slow = ev && ev[0] == '1';
    }
    if (slow || s->thumb || s->enc != 0xe8fddfffu || !f_room()) {
        return 0;
    }

    s->vidx = nr_make_veneer(s - nr.sites);
    v = veneer_addr(s->vidx) + 4;

#define LIT(x) (d[nd] = (x), nd++)
#define LDRL(r, di) (fix[nf++] = (typeof(fix[0])){ p, di }, w[p++] = 0xe59f0000u | (r) << 12)
#define STRL(r, di) (fix[nf++] = (typeof(fix[0])){ p, di }, w[p++] = 0xe58f0000u | (r) << 12)
#define BR(cond, l) (br[nb++] = (typeof(br[0])){ p, l }, w[p++] = (uint32_t)(cond) << 28 | 0x0a000000u)
#define LABEL(l) (lab[l] = p)
#define LDR(rt, rn_) (w[p++] = 0xe5900000u | (rn_) << 16 | (rt) << 12)
#define STR(rt, rn_) (w[p++] = 0xe5800000u | (rn_) << 16 | (rt) << 12)
    enum { L_BAIL, L_SPOK, L_TPCOK, L_ARMPC, L_PCSET, L_UNMASK, L_VFPOK, L_RET };
    int sv0 = LIT(0), sv1 = LIT(0), sv2 = LIT(0), sv3 = LIT(0), sv12 = LIT(0);
    int scrf = LIT(0), npc = LIT(0), vent = LIT(v);
    int p_uc = LIT((uint32_t)&env->uncached_cpsr);
    int p_spsr = LIT((uint32_t)&env->spsr);
    int p_daif = LIT((uint32_t)&env->daif);
    int p_ir = LIT((uint32_t)&cs->interrupt_request);
    int p_exit = LIT((uint32_t)&cs->exit_request);
    int p_kick = LIT((uint32_t)&nr.blob[B_KICK / 4]);
    int p_mask = LIT((uint32_t)&nr_masked);
    int p_cpacr = LIT((uint32_t)&env->cp15.cpacr_el1);
    int p_nest = LIT(0x220078e0u);
    int p_vfpok = LIT((uint32_t)&nr.vfp_ok);
    int p_vfpcur = LIT(0x22009a14u);
    int p_vfpown = LIT(0x22007900u);
    int p_dirty = LIT((uint32_t)&nr_hf_dirty);
    int p_nheld = LIT((uint32_t)&nr.nheld);
    int l_bad = LIT(CPSR_E | CPSR_IL | CPSR_J | CPSR_IT);
    int l_dram = LIT(DRAM_BASE), l_dlim = LIT(DRAM_SIZE - 0x40);
    int l_iram = LIT(IRAM_BASE), l_ilim = LIT(IRAM_SIZE - 0x40);
    int l_elo = LIT(nr.exec_lo), l_elen = LIT(nr.exec_hi - nr.exec_lo);
    int l_ilo = LIT(nr.iram_lo), l_ilen = LIT(nr.iram_hi - nr.iram_lo);
    int l_elo2 = LIT(nr.exec_lo + 2);
    int l_elen2 = LIT(nr.exec_hi > nr.exec_lo + 4 ? nr.exec_hi - nr.exec_lo - 4 : 0);
    int l_ilo2 = LIT(nr.iram_lo + 2);
    int l_ilen2 = LIT(nr.iram_hi > nr.iram_lo + 4 ? nr.iram_hi - nr.iram_lo - 4 : 0);

    STRL(0, sv0);
    STRL(1, sv1);
    STRL(2, sv2);
    STRL(3, sv3);
    STRL(12, sv12);
    w[p++] = 0xe10f0000u;                           /* mrs r0, apsr */
    STRL(0, scrf);

    /* Current mode == SVC */
    LDRL(0, p_uc);
    LDR(0, 0);
    w[p++] = 0xe200001fu;                           /* and r0, r0, #0x1f */
    w[p++] = 0xe3500013u;                           /* cmp r0, #SVC */
    BR(0x1, L_BAIL);

    /* r2 = spsr; target mode == SVC, no E/IL/J/IT */
    LDRL(2, p_spsr);
    LDR(2, 2);
    w[p++] = 0xe202001fu;                           /* and r0, r2, #0x1f */
    w[p++] = 0xe3500013u;                           /* cmp r0, #SVC */
    BR(0x1, L_BAIL);
    LDRL(0, l_bad);
    w[p++] = 0xe1120000u;                           /* tst r2, r0 */
    BR(0x1, L_BAIL);
    LDRL(3, p_daif);
    LDR(3, 3);                                      /* r3 = old daif */

    /* sp 4-byte aligned and in DRAM or IRAM */
    w[p++] = 0xe31d0003u;                           /* tst sp, #3 */
    BR(0x1, L_BAIL);
    LDRL(0, l_dram);
    w[p++] = 0xe04d1000u;                           /* sub r1, sp, r0 */
    LDRL(0, l_dlim);
    w[p++] = 0xe1510000u;                           /* cmp r1, r0 */
    BR(0x3, L_SPOK);                                /* blo */
    LDRL(0, l_iram);
    w[p++] = 0xe04d1000u;                           /* sub r1, sp, r0 */
    LDRL(0, l_ilim);
    w[p++] = 0xe1510000u;                           /* cmp r1, r0 */
    BR(0x2, L_BAIL);                                /* bhs */
    LABEL(L_SPOK);

    /* No held pages */
    LDRL(0, p_nheld);
    LDR(0, 0);
    w[p++] = 0xe3500000u;                           /* cmp r0, #0 */
    BR(0x1, L_BAIL);

    /* r12 = new pc from [sp, #56] */
    w[p++] = 0xe59dc038u;                           /* ldr r12, [sp, #56] */
    w[p++] = 0xe3120020u;                           /* tst r2, #CPSR_T */
    BR(0x0, L_ARMPC);
    w[p++] = 0xe3ccc001u;                           /* bic r12, r12, #1 */
    LDRL(0, l_elo2);
    w[p++] = 0xe04c1000u;                           /* sub r1, r12, r0 */
    LDRL(0, l_elen2);
    w[p++] = 0xe1510000u;                           /* cmp r1, r0 */
    BR(0x3, L_TPCOK);
    LDRL(0, l_ilo2);
    w[p++] = 0xe04c1000u;                           /* sub r1, r12, r0 */
    LDRL(0, l_ilen2);
    w[p++] = 0xe1510000u;                           /* cmp r1, r0 */
    BR(0x2, L_BAIL);
    LABEL(L_TPCOK);
    /* Bail if [r12 - 2] is the first halfword of a Thumb b.w patch (0xf000..0xf7ff) */
    w[p++] = 0xe15c00b2u;                           /* ldrh r0, [r12, #-2] */
    w[p++] = 0xe2400000u | imm12_must(0xf000);      /* sub r0, r0, #0xf000 */
    w[p++] = 0xe3500000u | imm12_must(0x800);       /* cmp r0, #0x800 */
    BR(0x3, L_BAIL);                                /* blo */
    w[p++] = 0xe38cc001u;                           /* orr r12, r12, #1 */
    BR(0xe, L_PCSET);

    LABEL(L_ARMPC);
    w[p++] = 0xe3ccc003u;                           /* bic r12, r12, #3 */
    LDRL(0, l_elo);
    w[p++] = 0xe04c1000u;                           /* sub r1, r12, r0 */
    LDRL(0, l_elen);
    w[p++] = 0xe1510000u;                           /* cmp r1, r0 */
    BR(0x3, L_PCSET);
    LDRL(0, l_ilo);
    w[p++] = 0xe04c1000u;                           /* sub r1, r12, r0 */
    LDRL(0, l_ilen);
    w[p++] = 0xe1510000u;                           /* cmp r1, r0 */
    BR(0x2, L_BAIL);

    LABEL(L_PCSET);
    STRL(12, npc);

    /* Branch on whether I ends clear or set */
    w[p++] = 0xe3120080u;                           /* tst r2, #CPSR_I */
    BR(0x0, L_UNMASK);
    /* I ends set: bail if exit or non-masked interrupt pending */
    LDRL(0, p_exit);
    w[p++] = 0xe5d00000u;                           /* ldrb r0, [r0] */
    w[p++] = 0xe3500000u;                           /* cmp r0, #0 */
    BR(0x1, L_BAIL);
    LDRL(0, p_ir);
    LDR(0, 0);
    w[p++] = 0xe3c00000u | CPU_INTERRUPT_HARD;      /* bic r0, r0, #HARD */
    w[p++] = 0xe3120040u;                           /* tst r2, #CPSR_F */
    w[p++] = 0x13c00000u | CPU_INTERRUPT_FIQ;       /* bicne r0, r0, #FIQ */
    w[p++] = 0xe3500000u;                           /* cmp r0, #0 */
    BR(0x1, L_BAIL);
    w[p++] = 0xe3c30000u | imm12_must(CPSR_AIF);    /* bic r0, r3, #A|I|F */
    w[p++] = 0xe2021000u | imm12_must(CPSR_AIF);    /* and r1, r2, #A|I|F */
    w[p++] = 0xe1800001u;                           /* orr r0, r0, r1 */
    LDRL(1, p_daif);
    STR(0, 1);
    LDRL(1, p_mask);
    w[p++] = 0xe3a00001u;                           /* mov r0, #1 */
    STR(0, 1);
    BR(0xe, L_RET);

    LABEL(L_UNMASK);
    /* Nano 6 lazy VFP check (SVC mode already verified): if CPACR off and
     * not in IRQ nesting, re-enable inline when owner == current; bail to C
     * only when a real d0-d15 context swap is needed. */
    LDRL(0, p_cpacr);
    LDR(0, 0);
    w[p++] = 0xe310060fu;                           /* tst r0, #0xf00000 */
    BR(0x1, L_VFPOK);
    LDRL(0, p_nest);
    w[p++] = 0xe5d00000u;                           /* ldrb r0, [r0] */
    w[p++] = 0xe3500000u;                           /* cmp r0, #0 */
    BR(0x1, L_VFPOK);
    LDRL(0, p_vfpok);
    w[p++] = 0xe5d00000u;                           /* ldrb r0, [r0] */
    w[p++] = 0xe3500000u;                           /* cmp r0, #0 */
    BR(0x0, L_VFPOK);
    LDRL(0, p_vfpcur);
    LDR(0, 0);                                      /* r0 = current TCB */
    w[p++] = 0xe3500000u;                           /* cmp r0, #0 */
    BR(0x0, L_BAIL);
    LDRL(1, p_vfpown);
    LDR(1, 1);                                      /* r1 = VFP owner TCB */
    w[p++] = 0xe1500001u;                           /* cmp r0, r1 */
    BR(0x1, L_BAIL);                                /* bne bail (swap needed) */
    LDRL(1, p_cpacr);
    LDR(0, 1);
    w[p++] = 0xe380060fu;                           /* orr r0, r0, #0xf00000 */
    STR(0, 1);
    LDRL(1, p_dirty);
    w[p++] = 0xe3a00001u;                           /* mov r0, #1 */
    STR(0, 1);

    LABEL(L_VFPOK);
    /* Pass 0 pending check before unmasking */
    LDRL(0, p_ir);
    LDR(0, 0);
    LDRL(1, p_kick);
    LDR(1, 1);
    w[p++] = 0xe1800001u;                           /* orr r0, r0, r1 */
    LDRL(1, p_exit);
    w[p++] = 0xe5d11000u;                           /* ldrb r1, [r1] */
    w[p++] = 0xe1900001u;                           /* orrs r0, r0, r1 */
    BR(0x1, L_BAIL);
    /* Commit daif and nr_masked = 0, barrier, then Pass 1 check */
    w[p++] = 0xe3c30000u | imm12_must(CPSR_AIF);    /* bic r0, r3, #A|I|F */
    w[p++] = 0xe2021000u | imm12_must(CPSR_AIF);    /* and r1, r2, #A|I|F */
    w[p++] = 0xe1800001u;                           /* orr r0, r0, r1 */
    LDRL(1, p_daif);
    STR(0, 1);
    LDRL(1, p_mask);
    w[p++] = 0xe3a00000u;                           /* mov r0, #0 */
    STR(0, 1);
    w[p++] = 0xf57ff05bu;                           /* dmb ish */
    LDRL(0, p_ir);
    LDR(0, 0);
    LDRL(1, p_kick);
    LDR(1, 1);
    w[p++] = 0xe1800001u;                           /* orr r0, r0, r1 */
    LDRL(1, p_exit);
    w[p++] = 0xe5d11000u;                           /* ldrb r1, [r1] */
    w[p++] = 0xe1900001u;                           /* orrs r0, r0, r1 */
    BR(0x0, L_RET);                                 /* beq ret */
    /* Something arrived in the unmask window: roll back daif/nr_masked & bail */
    LDRL(1, p_daif);
    STR(3, 1);
    w[p++] = 0xe3130080u;                           /* tst r3, #CPSR_I */
    w[p++] = 0x13a00001u;                           /* movne r0, #1 */
    w[p++] = 0x03a00000u;                           /* moveq r0, #0 */
    LDRL(1, p_mask);
    STR(0, 1);
    BR(0xe, L_BAIL);

    LABEL(L_RET);
    w[p++] = 0xe12cf002u;                           /* msr apsr_nzcvqg, r2 */
    w[p++] = 0xe59de034u;                           /* ldr lr, [sp, #52] */
    w[p++] = 0xe8bd1fffu;                           /* ldmia sp!, {r0-r12} */
    w[p++] = 0xe28dd008u;                           /* add sp, sp, #8 */
    LDRL(15, npc);                                  /* ldr pc, npc */

    LABEL(L_BAIL);
    LDRL(0, scrf);
    w[p++] = 0xe12cf000u;                           /* msr apsr_nzcvqg, r0 */
    LDRL(0, sv0);
    LDRL(1, sv1);
    LDRL(2, sv2);
    LDRL(3, sv3);
    LDRL(12, sv12);
    LDRL(15, vent);
#undef LIT
#undef LDRL
#undef STRL
#undef BR
#undef LABEL
#undef LDR
#undef STR
    g_assert(p + nd <= ARRAY_SIZE(w) && nd <= ARRAY_SIZE(d) &&
             nf <= ARRAY_SIZE(fix) && nb <= ARRAY_SIZE(br));
    for (int i = 0; i < nf; i++) {
        w[fix[i].ci] |= (uint32_t)((p + fix[i].di - fix[i].ci - 2) * 4);
    }
    for (int i = 0; i < nb; i++) {
        w[br[i].ci] |= (uint32_t)(lab[br[i].lab] - br[i].ci - 2) & 0xffffffu;
    }
    for (int i = 0; i < nd; i++) {
        w[p + i] = d[i];
    }
    f = f_alloc((p + nd) * 4);
    memcpy((void *)f, w, (p + nd) * 4);
    nr_flush(f, (p + nd) * 4);
    return f;
}

static uint32_t nr_make_ret_stub(NrSite *s)
{
    CPUARMState *env = cpu_env(nr.cs);
    CPUState *cs = nr.cs;
    uint32_t enc = s->enc, w[480], d[96], f, v;
    struct { int ci, di; } fix[240];
    struct { int ci, lab; } br[64];
    int lab[20], p = 0, nf = 0, nd = 0, nb = 0;
    static int slow = -1, noaf, novfp, nopc;

    if (slow < 0) {
        const char *ev = getenv("NANO7_NRUN_ERET_SLOW");
        slow = ev && ev[0] == '1';
        ev = getenv("NANO7_NRUN_ERET_AF_SLOW");
        noaf = ev && ev[0] == '1';
        ev = getenv("NANO7_NRUN_ERET_VFP_SLOW");
        novfp = ev && ev[0] == '1';
        ev = getenv("NANO7_NRUN_ERET_NOPCCHK");     /* diagnosis only */
        nopc = ev && ev[0] == '1';
    }
    if (slow || s->len != 4 || s->addr - IRAM_BASE < IRAM_SIZE) {
        return 0;
    }
    /* eret: newpc = r[src] - imm */
    unsigned src = 14, imm = 0, list = 0, rn = 0;
    if (s->kind == K_ERET) {
        if (s->thumb) {
            if ((enc & 0xffffff00) != 0xf3de8f00) {
                return 0;
            }
            imm = enc & 0xff;
        } else if ((enc & 0x0ffffff0) == 0x01b0f000) {
            src = enc & 15;
        } else if ((enc & 0x0ffff000) == 0x025ef000 && !(enc & 0xf00)) {
            imm = enc & 0xff;
        } else {
            return 0;
        }
        if (src != 14) {
            return 0;           /* the stub's scratch registers are r0-r3, ip */
        }
    } else {
        /* ldm rN, {list}^: P=0 U=1 W=0, no pc */
        if (s->thumb || (enc & 0x0ff08000) != 0x08d00000) {
            return 0;
        }
        rn = (enc >> 16) & 15;
        list = enc & 0x7fff;
        if (rn >= 13 || !list) {
            return 0;
        }
    }

    s->vidx = nr_make_veneer(s - nr.sites);
    v = veneer_addr(s->vidx) + 4;               /* its ARM entry */

#define LIT(x) (d[nd] = (x), nd++)
#define LDRL(r, di) (fix[nf++] = (typeof(fix[0])){ p, di }, w[p++] = 0xe59f0000u | (r) << 12)
#define STRL(r, di) (fix[nf++] = (typeof(fix[0])){ p, di }, w[p++] = 0xe58f0000u | (r) << 12)
#define BR(cond, l) (br[nb++] = (typeof(br[0])){ p, l }, w[p++] = (uint32_t)(cond) << 28 | 0x0a000000u)
#define LABEL(l) (lab[l] = p)
#define LDR(rt, rn_) (w[p++] = 0xe5900000u | (rn_) << 16 | (rt) << 12)
#define STR(rt, rn_) (w[p++] = 0xe5800000u | (rn_) << 16 | (rt) << 12)
#define ALU_I(op, rd, rn_, im) \
        (w[p++] = (op) | (rn_) << 16 | (rd) << 12 | imm12_must(im))
#define AND_I 0xe2000000u
#define SUB_I 0xe2400000u
#define ORR_I 0xe3800000u
#define BIC_I 0xe3c00000u
#define TST_I 0xe3100000u
#define CMP_I 0xe3500000u
    enum { L_BAIL, L_DONE, L_FLAGS, L_NOSW, L_VFPOK, L_NOCHK, L_OK, L_CHECKED,
           L_VFPCHK, L_PCOK, L_NOEN, L_VFPSAME, L_NOVFP, L_VFPOTHER, L_VFPEN,
           L_NOOWN, L_AREAOK };
    int vflag_bail = -1;
    int ret = LIT((s->addr + 4) | (s->thumb ? 1 : 0)), vent = LIT(v);
    int scrf = LIT(0), sv[5], npc = LIT(0);
    unsigned scr[5] = { 0, 1, 2, 3, 12 };       /* eret: lr is the source */
    int p_uc = LIT((uint32_t)&env->uncached_cpsr);
    int p_btab = LIT((uint32_t)nr_ret_bank);
    int p_dirty = LIT((uint32_t)&nr_hf_dirty);

    if (s->kind == K_LDM_USER) {
        /* three scratch registers other than rn */
        for (unsigned r = 0, n = 0; n < 3; r++) {
            if (r != rn) {
                scr[n++] = r;
            }
        }
    }
    for (int i = 0; i < 5; i++) {
        sv[i] = LIT(0);
    }
    unsigned a = scr[0], b = scr[1], c = scr[2], e = scr[3], t = scr[4];
    int nsv = s->kind == K_LDM_USER ? 3 : 5;

    if (s->thumb) {
        w[p++] = 0x46c04778u;                   /* bx pc ; nop */
    }
    for (int i = 0; i < nsv; i++) {
        STRL(scr[i], sv[i]);
    }
    w[p++] = 0xe10f0000u | a << 12;             /* mrs a, apsr */
    STRL(a, scrf);
    /* b = bank of the current mode */
    LDRL(a, p_uc);
    LDR(a, a);
    ALU_I(AND_I, a, a, 0x1f);
    LDRL(c, p_btab);
    w[p++] = 0xe7d00000u | c << 16 | b << 12 | a;   /* ldrb b, [c, a] */
    ALU_I(SUB_I, a, b, 1);
    ALU_I(CMP_I, 0, a, 3);
    BR(0x8, L_BAIL);                            /* bhi: USR, SYS, FIQ, .. */

    if (s->kind == K_LDM_USER) {
        int k = LIT(DRAM_SIZE - 4 * ctpop32(list)), ki = LIT(IRAM_SIZE - 4 * ctpop32(list));
        int kd = LIT(DRAM_BASE), kib = LIT(IRAM_BASE);

        ALU_I(TST_I, 0, rn, 3);
        BR(0x1, L_BAIL);
        LDRL(b, kd);
        w[p++] = 0xe0400000u | rn << 16 | a << 12 | b; /* sub a, rn, b */
        LDRL(b, k);
        w[p++] = 0xe1500000u | a << 16 | b;     /* cmp a, b */
        BR(0x9, L_OK);                          /* bls ok */
        LDRL(b, kib);
        w[p++] = 0xe0400000u | rn << 16 | a << 12 | b;
        LDRL(b, ki);
        w[p++] = 0xe1500000u | a << 16 | b;
        BR(0x8, L_BAIL);                        /* bhi bail */
        LABEL(L_OK);
        for (int r = 13, off = 4 * ctpop32(list & 0x1fff); r <= 14; r++) {
            if (list & (1u << r)) {
                int pb = LIT((uint32_t)(r == 13 ? &env->banked_r13[BANK_USRSYS]
                                                : &env->banked_r14[BANK_USRSYS]));
                w[p++] = 0xe5900000u | rn << 16 | a << 12 | off;  /* ldr a, [rn, #off] */
                LDRL(b, pb);
                STR(a, b);
                off += 4;
            }
        }
        LDRL(a, scrf);
        w[p++] = 0xe12cf000u | a;               /* msr apsr_nzcvqg, a */
        for (int i = 0; i < nsv; i++) {
            LDRL(scr[i], sv[i]);
        }
        if (list & 0x1fff) {
            w[p++] = 0xe8900000u | rn << 16 | (list & 0x1fff);   /* ldm rn, {..} */
        }
        LDRL(15, ret);
    } else {
        int p_spsr = LIT((uint32_t)&env->spsr);
        int p_daif = LIT((uint32_t)&env->daif);
        int p_ir = LIT((uint32_t)&cs->interrupt_request);
        int p_exit = LIT((uint32_t)&cs->exit_request);
        int p_kick = LIT((uint32_t)&nr.blob[B_KICK / 4]);
        int p_mask = LIT((uint32_t)&nr_masked);
        int p_fpexc = LIT((uint32_t)&env->vfp.xregs[ARM_VFP_FPEXC]);
        int p_vfpok = LIT((uint32_t)&nr.vfp_ok);
        int p_r13 = LIT((uint32_t)&env->banked_r13[0]);
        int p_r14 = LIT((uint32_t)&env->banked_r14[0]);
        int p_bspsr = LIT((uint32_t)&env->banked_spsr[0]);
        int p_done = LIT((uint32_t)&nr_eret_done);
        int bad = LIT(CPSR_IT_0_1 | CPSR_IT_2_7 | CPSR_J | CPSR_E | CPSR_IL);
        int nhard = LIT(~(uint32_t)CPU_INTERRUPT_HARD);
        /* A and F as the SPSR says unless cpsr_write would filter them (a
         * non-secure v7 CPU with EL3 but no EL2: SCR.AW/FW, SCTLR.NMFI): SCR
         * must then stay what it is now */
        bool af_free = !noaf && !(arm_feature(env, ARM_FEATURE_EL3) &&
                                  !arm_feature(env, ARM_FEATURE_V8) &&
                                  !arm_feature(env, ARM_FEATURE_EL2) &&
                                  !arm_is_secure(env));
        uint32_t aif = af_free ? CPSR_AIF : CPSR_I;
        int p_scr = LIT((uint32_t)&env->cp15.scr_el3);
        int scrv = LIT((uint32_t)env->cp15.scr_el3);
        /* lazy VFP with the owner already current: set FPEXC.EN here (the
         * stubs are made before nr_setup_vfp: read its results at run time) */
        bool vsame = !novfp;
        int p_curp = LIT((uint32_t)&nr.vfp_cur_ptr), p_ownp = LIT((uint32_t)&nr.vfp_owner_ptr);
        int p_sameok = LIT((uint32_t)&nr.vfp_same_ok);
        int p_offa = LIT((uint32_t)&nr.vfp_off_area), p_offe = LIT((uint32_t)&nr.vfp_off_en);
        int k_dram = LIT(DRAM_BASE), k_dlim = LIT(DRAM_SIZE - 0x40);
        int vflag = LIT(0), sb = LIT(0), k_alim = LIT(DRAM_SIZE - 0x100);
        bool vsw = vsame && nr_vfpsw_ok();
        vflag_bail = vflag;
        /* the new pc: in the OS image (not its first halfword) or IRAM, no
         * page held, and for Thumb not right after a 32-bit branch's first
         * halfword (inside a patch: nr_prepare finishes those by hand) */
        int k_oslo = LIT(nr.exec_lo + 2), k_ossz = LIT(nr.exec_hi - nr.exec_lo - 2);
        int k_irlo = LIT(nr.iram_lo), k_irsz = LIT(nr.iram_hi - nr.iram_lo);
        int k_glo = LIT(G_BASE), k_gsz = LIT(G_SIZE), k_nlo = LIT(N_BASE), k_nsz = LIT(N_SIZE);
        int p_nheld = LIT((uint32_t)&nr.nheld);

        /* a = spsr; checks */
        LDRL(a, p_spsr);
        LDR(a, a);
        LDRL(c, bad);
        w[p++] = 0xe1100000u | a << 16 | c;     /* tst a, c */
        BR(0x1, L_BAIL);
        if (af_free) {
            LDRL(c, p_scr);
            LDR(c, c);
            LDRL(e, scrv);
            w[p++] = 0xe1500000u | c << 16 | e; /* cmp c, e */
            BR(0x1, L_BAIL);
        } else {
            LDRL(c, p_daif);
            LDR(c, c);
            w[p++] = 0xe0200000u | a << 16 | c << 12 | c; /* eor c, a, c */
            ALU_I(TST_I, 0, c, CPSR_A | CPSR_F);
            BR(0x1, L_BAIL);
        }
        ALU_I(AND_I, c, a, 0x1f);
        LDRL(e, p_btab);
        w[p++] = 0xe7d00000u | e << 16 | c << 12 | c; /* ldrb c, [e, c]: bank */
        ALU_I(CMP_I, 0, c, 0xff);
        BR(0x0, L_BAIL);                        /* USR, FIQ, .. */
        /* lazy VFP: USR or SYS target (bank 0), FPEXC.EN clear, vfp_ok */
        ALU_I(CMP_I, 0, c, 0);
        BR(0x1, L_VFPOK);
        LDRL(e, p_fpexc);
        LDR(e, e);
        ALU_I(TST_I, 0, e, 1u << 30);
        BR(0x1, L_VFPOK);
        LDRL(e, p_vfpok);
        w[p++] = 0xe5d00000u | e << 16 | e << 12;   /* ldrb e, [e] */
        ALU_I(CMP_I, 0, e, 0);
        BR(0x1, vsame ? L_VFPCHK : L_BAIL);
        LABEL(L_VFPOK);
        /* pending, before any change */
        LDRL(e, p_ir);
        LDR(e, e);
        ALU_I(TST_I, 0, a, CPSR_I);
        BR(0x0, L_NOCHK);                       /* I ends clear: any */
        LDRL(t, nhard);
        w[p++] = 0xe0000000u | e << 16 | e << 12 | t; /* and e, e, t */
        LDRL(t, p_exit);
        w[p++] = 0xe5d00000u | t << 16 | t << 12;   /* ldrb t, [t] */
        w[p++] = 0xe1900000u | e << 16 | e << 12 | t; /* orrs e, e, t */
        BR(0x1, L_BAIL);
        BR(0xe, L_CHECKED);
        LABEL(L_NOCHK);
        LDRL(t, p_kick);
        LDR(t, t);
        w[p++] = 0xe1800000u | e << 16 | e << 12 | t; /* orr e, e, t */
        LDRL(t, p_exit);
        w[p++] = 0xe5d00000u | t << 16 | t << 12;
        w[p++] = 0xe1900000u | e << 16 | e << 12 | t; /* orrs e, e, t */
        BR(0x1, L_BAIL);
        LABEL(L_CHECKED);
        /* t = new pc | T */
        if (imm) {
            ALU_I(SUB_I, t, src, imm);
        } else {
            w[p++] = 0xe1a00000u | t << 12 | src;   /* mov t, src */
        }
        ALU_I(TST_I, 0, a, CPSR_T);
        w[p++] = 0x13800001u | t << 16 | t << 12;   /* orrne t, t, #1 */
        w[p++] = 0x03c00003u | t << 16 | t << 12;   /* biceq t, t, #3 */
        STRL(t, npc);
        if (!nopc) {
            LDRL(e, k_oslo);
            w[p++] = 0xe0400000u | t << 16 | t << 12 | e;   /* sub t, t, e */
            LDRL(e, k_ossz);
            w[p++] = 0xe1500000u | t << 16 | e;             /* cmp t, e */
            BR(0x3, L_PCOK);                                /* blo */
            LDRL(t, npc);
            LDRL(e, k_irlo);
            w[p++] = 0xe0400000u | t << 16 | t << 12 | e;
            LDRL(e, k_irsz);
            w[p++] = 0xe1500000u | t << 16 | e;
            BR(0x3, L_PCOK);
            /* relocated code (a svc's or a neighbour's copy): no patches
             * there, held pages do not apply (eligible()) */
            LDRL(t, npc);
            LDRL(e, k_glo);
            w[p++] = 0xe0400000u | t << 16 | t << 12 | e;
            LDRL(e, k_gsz);
            w[p++] = 0xe1500000u | t << 16 | e;
            BR(0x3, L_NOEN);
            LDRL(t, npc);
            LDRL(e, k_nlo);
            w[p++] = 0xe0400000u | t << 16 | t << 12 | e;
            LDRL(e, k_nsz);
            w[p++] = 0xe1500000u | t << 16 | e;
            BR(0x3, L_NOEN);
            BR(0xe, L_BAIL);
            LABEL(L_PCOK);
            LDRL(e, p_nheld);
            LDR(e, e);
            ALU_I(CMP_I, 0, e, 0);
            BR(0x1, L_BAIL);
            LDRL(t, npc);
            ALU_I(TST_I, 0, a, CPSR_T);
            BR(0x0, L_NOEN);                                /* ARM: done */
            ALU_I(BIC_I, e, t, 1);
            w[p++] = 0xe15000b2u | e << 16 | e << 12;       /* ldrh e, [e, #-2] */
            ALU_I(SUB_I, e, e, 0xf000);
            ALU_I(CMP_I, 0, e, 0x800);
            BR(0x3, L_BAIL);                                /* blo: 0xf000-0xf7ff */
            LABEL(L_NOEN);
        }
        if (vsame) {
            /* L_VFPCHK found the owner current: the handler would only set
             * FPEXC.EN (the task's enable byte is set); do it now */
            LDRL(e, vflag);
            ALU_I(CMP_I, 0, e, 0);
            BR(0x0, L_VFPSAME);
            if (vsw) {                  /* another one's: switch them */
                ALU_I(CMP_I, 0, e, 2);
                BR(0x1, L_VFPEN);
                STRL(b, sb);
                LDRL(t, p_offa);
                LDR(t, t);
                LDRL(e, p_ownp);
                LDR(e, e);
                LDR(e, e);                                  /* e = owner */
                w[p++] = 0xe7900000u | e << 16 | e << 12 | t;   /* its area */
                ALU_I(CMP_I, 0, e, 0);
                BR(0x0, L_NOOWN);
                w[p++] = 0xe3a00101u | b << 12;         /* mov b, #EN */
                w[p++] = 0xe5800004u | e << 16 | b << 12;   /* str b, [e, #4] */
                w[p++] = 0xeef10a10u | b << 12;         /* vmrs b, fpscr */
                w[p++] = 0xe5800008u | e << 16 | b << 12;   /* str b, [e, #8] */
                ALU_I(0xe2800000u, e, e, 20);
                w[p++] = 0xec800b20u | e << 16;         /* vstmia e, {d0-d15} */
                LABEL(L_NOOWN);
                LDRL(e, p_curp);
                LDR(e, e);
                LDR(e, e);                                  /* e = current */
                LDRL(b, p_ownp);
                LDR(b, b);
                STR(e, b);                                  /* the new owner */
                w[p++] = 0xe7900000u | e << 16 | e << 12 | t;
                w[p++] = 0xe5900008u | e << 16 | b << 12;   /* ldr b, [e, #8] */
                w[p++] = 0xeee10a10u | b << 12;         /* vmsr fpscr, b */
                ALU_I(0xe2800000u, e, e, 20);
                w[p++] = 0xec900b20u | e << 16;         /* vldmia e, {d0-d15} */
                if (getenv("NANO7_NRUN_PROF")) {
                    LDRL(e, LIT((uint32_t)&nr_vfpsw_n));
                    LDR(t, e);
                    ALU_I(0xe2800000u, t, t, 1);
                    STR(t, e);
                }
                LDRL(b, sb);
                LABEL(L_VFPEN);
            }
            LDRL(e, p_fpexc);
            LDR(t, e);
            ALU_I(ORR_I, t, t, 1u << 30);
            STR(t, e);
            w[p++] = 0xe3a00000u | t << 12;                 /* mov t, #0 */
            STRL(t, vflag);
            LDRL(e, p_dirty);                               /* VFPEN, for TCG */
            w[p++] = 0xe3a00001u | t << 12;                 /* mov t, #1 */
            STR(t, e);
            LABEL(L_VFPSAME);
        }
        /* banks: b = old, c = new */
        w[p++] = 0xe1500000u | b << 16 | c;     /* cmp b, c */
        BR(0x0, L_NOSW);
        LDRL(e, p_r13);
        w[p++] = 0xe7800100u | e << 16 | 13 << 12 | b; /* str sp, [e, b, lsl #2] */
        LDRL(e, p_r14);
        w[p++] = 0xe7800100u | e << 16 | 14 << 12 | b; /* str lr, [e, b, lsl #2] */
        LDRL(e, p_bspsr);
        w[p++] = 0xe0800180u | e << 16 | e << 12 | b; /* add e, e, b, lsl #3 */
        STR(a, e);                              /* the old mode's SPSR */
        w[p++] = 0xe3a00000u | t << 12;         /* mov t, #0 */
        w[p++] = 0xe5800004u | e << 16 | t << 12;   /* str t, [e, #4] */
        LDRL(e, p_r13);
        w[p++] = 0xe7900100u | e << 16 | 13 << 12 | c; /* ldr sp, [e, c, lsl #2] */
        LDRL(e, p_r14);
        w[p++] = 0xe7900100u | e << 16 | 14 << 12 | c; /* ldr lr, [e, c, lsl #2] */
        LDRL(e, p_bspsr);
        w[p++] = 0xe0800180u | e << 16 | e << 12 | c;
        LDR(t, e);
        LDRL(e, p_spsr);
        STR(t, e);
        LABEL(L_NOSW);
        /* mode */
        LDRL(e, p_uc);
        LDR(t, e);
        ALU_I(BIC_I, t, t, 0x1f);
        ALU_I(AND_I, b, a, 0x1f);
        w[p++] = 0xe1800000u | t << 16 | t << 12 | b; /* orr t, t, b */
        STR(t, e);
        /* to USR: EL1 -> EL0, hflags rebuilt at the next C entry */
        ALU_I(CMP_I, 0, b, ARM_CPU_MODE_USR);
        LDRL(e, p_dirty);
        w[p++] = 0x03a00001u | t << 12;         /* moveq t, #1 */
        w[p++] = 0x05800000u | e << 16 | t << 12;   /* streq t, [e] */
        /* I (and A, F when af_free) */
        LDRL(e, p_daif);
        LDR(t, e);
        ALU_I(BIC_I, t, t, aif);
        ALU_I(AND_I, b, a, aif);
        w[p++] = 0xe1800000u | t << 16 | t << 12 | b;
        STR(t, e);
        ALU_I(TST_I, 0, a, CPSR_I);
        BR(0x1, L_FLAGS);                       /* I ends set */
        LDRL(e, p_mask);
        w[p++] = 0xe3a00000u | t << 12;         /* mov t, #0 */
        STR(t, e);
        w[p++] = 0xf57ff05bu;                   /* dmb ish */
        LDRL(e, p_ir);
        LDR(e, e);
        LDRL(t, p_kick);
        LDR(t, t);
        w[p++] = 0xe1800000u | e << 16 | e << 12 | t;
        LDRL(t, p_exit);
        w[p++] = 0xe5d00000u | t << 16 | t << 12;
        w[p++] = 0xe1900000u | e << 16 | e << 12 | t;
        BR(0x1, L_DONE);
        LABEL(L_FLAGS);
        w[p++] = 0xe12cf000u | a;               /* msr apsr_nzcvqg, a (spsr) */
        for (int i = 0; i < nsv; i++) {
            LDRL(scr[i], sv[i]);
        }
        LDRL(15, npc);
        LABEL(L_DONE);
        LDRL(t, npc);
        LDRL(e, p_done);
        STR(t, e);
        w[p++] = 0xe12cf000u | a;
        for (int i = 0; i < nsv; i++) {
            LDRL(scr[i], sv[i]);
        }
        LDRL(15, vent);
        if (vsame) {
            /* to USR or SYS, FPEXC.EN clear: nr_prepare would inject the
             * lazy-VFP exception unless I ends set or the task has no VFP
             * area or enable byte (vfp_needs_inject); the switch only sets
             * EN when the owner is the current task. Otherwise C. */
            LABEL(L_VFPCHK);
            ALU_I(TST_I, 0, a, CPSR_I);
            BR(0x1, L_VFPOK);
            LDRL(e, p_sameok);
            w[p++] = 0xe5d00000u | e << 16 | e << 12;       /* ldrb e, [e] */
            ALU_I(CMP_I, 0, e, 0);
            BR(0x0, L_BAIL);
            LDRL(e, p_curp);
            LDR(e, e);
            LDR(e, e);                                      /* e = current task */
            LDRL(t, k_dram);
            w[p++] = 0xe0400000u | e << 16 | t << 12 | t;   /* sub t, e, t */
            LDRL(c, k_dlim);
            w[p++] = 0xe1500000u | t << 16 | c;             /* cmp t, c */
            BR(0x8, L_BAIL);                                /* bhi */
            LDRL(t, p_offa);
            LDR(t, t);
            w[p++] = 0xe7900000u | e << 16 | t << 12 | t;   /* ldr t, [e, t]: area */
            ALU_I(CMP_I, 0, t, 0);
            BR(0x0, L_NOVFP);
            LDRL(t, p_offe);
            LDR(t, t);
            w[p++] = 0xe7d00000u | e << 16 | t << 12 | t;   /* ldrb t, [e, t]: enable */
            ALU_I(CMP_I, 0, t, 0);
            BR(0x0, L_NOVFP);
            LDRL(t, p_ownp);
            LDR(t, t);
            LDR(t, t);                                      /* t = owner */
            w[p++] = 0xe1500000u | t << 16 | e;             /* cmp t, e */
            BR(0x1, vsw ? L_VFPOTHER : L_BAIL);
            w[p++] = 0xe3a00001u | t << 12;                 /* mov t, #1 */
            STRL(t, vflag);
            if (vsw) {
                BR(0xe, L_NOVFP);
                /* t = the owner: a task, with no area or a good one */
                LABEL(L_VFPOTHER);
                LDRL(c, k_dram);
                w[p++] = 0xe0400000u | t << 16 | c << 12 | c;
                LDRL(e, k_dlim);
                w[p++] = 0xe1500000u | c << 16 | e;
                BR(0x8, L_BAIL);                            /* bhi */
                LDRL(c, p_offa);
                LDR(c, c);
                w[p++] = 0xe7900000u | t << 16 | t << 12 | c;   /* its area */
                ALU_I(CMP_I, 0, t, 0);
                BR(0x0, L_AREAOK);
                ALU_I(TST_I, 0, t, 3);
                BR(0x1, L_BAIL);
                LDRL(e, k_dram);
                w[p++] = 0xe0400000u | t << 16 | t << 12 | e;
                LDRL(e, k_alim);
                w[p++] = 0xe1500000u | t << 16 | e;
                BR(0x8, L_BAIL);
                LABEL(L_AREAOK);
                /* the current one's */
                LDRL(e, p_curp);
                LDR(e, e);
                LDR(e, e);
                w[p++] = 0xe7900000u | e << 16 | t << 12 | c;
                ALU_I(TST_I, 0, t, 3);
                BR(0x1, L_BAIL);
                LDRL(e, k_dram);
                w[p++] = 0xe0400000u | t << 16 | t << 12 | e;
                LDRL(e, k_alim);
                w[p++] = 0xe1500000u | t << 16 | e;
                BR(0x8, L_BAIL);
                w[p++] = 0xe3a00002u | t << 12;             /* mov t, #2 */
                STRL(t, vflag);
            }
            LABEL(L_NOVFP);
            w[p++] = 0xe3a00000u | c << 12;                 /* mov c, #0: bank */
            BR(0xe, L_VFPOK);
        }
    }
    LABEL(L_BAIL);
    if (s->kind == K_ERET) {
        w[p++] = 0xe3a00000u | scr[0] << 12;               /* mov a, #0 */
        STRL(scr[0], vflag_bail);
    }
    LDRL(a, scrf);
    w[p++] = 0xe12cf000u | a;                   /* msr apsr_nzcvqg, a */
    for (int i = 0; i < nsv; i++) {
        LDRL(scr[i], sv[i]);
    }
    LDRL(15, vent);
#undef LIT
#undef LDRL
#undef STRL
#undef BR
#undef LABEL
#undef LDR
#undef STR
#undef ALU_I
#undef AND_I
#undef SUB_I
#undef ORR_I
#undef BIC_I
#undef TST_I
#undef CMP_I
    if (!(p + nd <= ARRAY_SIZE(w) && nd <= ARRAY_SIZE(d) &&
          nf <= ARRAY_SIZE(fix) && nb <= ARRAY_SIZE(br))) {
        error_report("nrun: ret stub too big: code %d lit %d fix %d br %d", p, nd, nf, nb);
        abort();
    }
    for (int i = 0; i < nf; i++) {
        w[fix[i].ci] |= (uint32_t)((p + fix[i].di - fix[i].ci - 2) * 4);
    }
    for (int i = 0; i < nb; i++) {
        w[br[i].ci] |= (uint32_t)(lab[br[i].lab] - br[i].ci - 2) & 0xffffffu;
    }
    for (int i = 0; i < nd; i++) {
        w[p + i] = d[i];
    }
    if (getenv("NANO7_NRUN_MSR_DUMP")) {
        fprintf(stderr, "[nrun-retstub] site %08x enc %08x code %d lit %d at %08x:",
                s->addr, enc, p, nd, nr.f_next);
        for (int i = 0; i < p + nd; i++) {
            fprintf(stderr, " %08x", w[i]);
        }
        fputc('\n', stderr);
    }
    f = f_alloc((p + nd) * 4);
    memcpy((void *)f, w, (p + nd) * 4);
    nr_flush(f, (p + nd) * 4);
    return f;
}

/*
 * ARM svc without the C path: the exception entry arm_cpu_do_interrupt_aarch32
 * makes, when the current mode is USR (nr_hf_dirty), SVC, ABT, UND, IRQ or
 * SYS, CPSR has no E, IL or J bit, SCTLR
 * and VBAR are what they were when the stub was made (no high vectors, TE or
 * EE), the vector is still "ldr pc, [pc, #n]" in IRAM with the same ARM
 * handler address, no page is held, and nothing but a hard interrupt is
 * pending (I ends set). Then: r13, r14 and the SPSR go to the old mode's
 * bank, sp comes from SVC's, SPSR = the old CPSR (flags from the host APSR),
 * lr = the site's return pad (ret_lr, whose word before it is the svc, as
 * nr_svc_pad makes it for the handler), mode SVC, I set, and on to the
 * handler. Every other case goes to the veneer before anything changed.
 * NANO7_NRUN_SVC_SLOW=1: veneer only.
 */
static uint32_t nr_make_svc_stub(NrSite *s)
{
    CPUARMState *env = cpu_env(nr.cs);
    CPUState *cs = nr.cs;
    uint32_t w[320], d[64], f, v, vec, hv, insn, ta, target;
    struct { int ci, di; } fix[160];
    struct { int ci, lab; } br[48];
    int lab[4], p = 0, nf = 0, nd = 0, nb = 0;
    static int slow = -1;
    bool sec;
    uint32_t sctlr, vbar;

    if (slow < 0) {
        const char *ev = getenv("NANO7_NRUN_SVC_SLOW");
        slow = ev && ev[0] == '1';
    }
    /* IRAM sites too: reach() gives their branch an N_BASE stub */
    if (slow || s->thumb || s->len != 4) {
        return 0;
    }
    sec = access_secure_reg(env);
    sctlr = sec ? env->cp15.sctlr_s : env->cp15.sctlr_ns;
    vbar = sec ? env->cp15.vbar_s : env->cp15.vbar_ns;
    if (sctlr & (SCTLR_V | SCTLR_TE | SCTLR_EE)) {
        return 0;
    }
    vec = vbar + 8;
    if (nr.va0_iram && vec < 0x40) {
        hv = IRAM_BASE + vec;
    } else if (vec - IRAM_BASE < 0x40) {
        hv = vec;
    } else {
        return 0;
    }
    insn = rd32(hv);
    if ((insn & 0xfffff000) != 0xe59ff000) {
        return 0;
    }
    ta = hv + 8 + (insn & 0xfff);
    target = rd32(ta);
    if ((target & 3) || !in_exec(target)) {
        return 0;
    }
    {
        NrSite *q = occ_at(target);
        if (q && q->patch_addr != target) {
            return 0;
        }
    }
    if (!s->ret_lr) {
        s->ret_lr = nr_svc_pad(s, s->addr + 4, 0, 0);
    }
    s->vidx = nr_make_veneer(s - nr.sites);
    v = veneer_addr(s->vidx) + 4;

#define LIT(x) (d[nd] = (x), nd++)
#define LDRL(r, di) (fix[nf++] = (typeof(fix[0])){ p, di }, w[p++] = 0xe59f0000u | (r) << 12)
#define STRL(r, di) (fix[nf++] = (typeof(fix[0])){ p, di }, w[p++] = 0xe58f0000u | (r) << 12)
#define BR(cond, l) (br[nb++] = (typeof(br[0])){ p, l }, w[p++] = (uint32_t)(cond) << 28 | 0x0a000000u)
#define LABEL(l) (lab[l] = p)
#define LDR(rt, rn_) (w[p++] = 0xe5900000u | (rn_) << 16 | (rt) << 12)
#define STR(rt, rn_) (w[p++] = 0xe5800000u | (rn_) << 16 | (rt) << 12)
#define ALU_I(op, rd, rn_, im) \
        (w[p++] = (op) | (rn_) << 16 | (rd) << 12 | imm12_must(im))
#define CMP_R(rn_, rm) (w[p++] = 0xe1500000u | (rn_) << 16 | (rm))
    enum { L_BAIL, L_NOSW };
    const unsigned a = 0, b = 1, c = 2, e = 3, t = 12;
    const unsigned scr[5] = { 0, 1, 2, 3, 12 };
    int sv[5], scrf = LIT(0), vent = LIT(v), l_target = LIT(target);
    int l_retlr = LIT(s->ret_lr);
    int p_uc = LIT((uint32_t)&env->uncached_cpsr);
    int p_btab = LIT((uint32_t)nr_ret_bank);
    int p_dirty = LIT((uint32_t)&nr_hf_dirty);
    int p_daif = LIT((uint32_t)&env->daif);
    int p_spsr = LIT((uint32_t)&env->spsr);
    int p_r13 = LIT((uint32_t)&env->banked_r13[0]);
    int p_r14 = LIT((uint32_t)&env->banked_r14[0]);
    int p_bspsr = LIT((uint32_t)&env->banked_spsr[0]);
    int p_ir = LIT((uint32_t)&cs->interrupt_request);
    int p_exit = LIT((uint32_t)&cs->exit_request);
    int p_nheld = LIT((uint32_t)&nr.nheld);
    int bad = LIT(CPSR_E | CPSR_IL | CPSR_J);
    int nhard = LIT(~(uint32_t)CPU_INTERRUPT_HARD);
    int fmask = LIT(CPSR_NZCV | CPSR_Q | CPSR_GE);
    /* (pointer, value) pairs that must not have changed */
    uint32_t same[][2] = {
        { (uint32_t)&env->cp15.sctlr_s, (uint32_t)env->cp15.sctlr_s },
        { (uint32_t)&env->cp15.sctlr_ns, (uint32_t)env->cp15.sctlr_ns },
        { (uint32_t)&env->cp15.vbar_s, (uint32_t)env->cp15.vbar_s },
        { (uint32_t)&env->cp15.vbar_ns, (uint32_t)env->cp15.vbar_ns },
        { (uint32_t)&env->cp15.scr_el3, (uint32_t)env->cp15.scr_el3 },
        { hv, insn },
        { ta, target },
    };
    int lsame[ARRAY_SIZE(same)][2];

    for (int i = 0; i < 5; i++) {
        sv[i] = LIT(0);
    }
    for (int i = 0; i < (int)ARRAY_SIZE(same); i++) {
        lsame[i][0] = LIT(same[i][0]);
        lsame[i][1] = LIT(same[i][1]);
    }
    for (int i = 0; i < 5; i++) {
        STRL(scr[i], sv[i]);
    }
    w[p++] = 0xe10f0000u | a << 12;             /* mrs a, apsr */
    STRL(a, scrf);
    LDRL(a, p_uc);
    LDR(a, a);                                  /* a = uncached_cpsr */
    LDRL(c, bad);
    w[p++] = 0xe1100000u | a << 16 | c;         /* tst a, c */
    BR(0x1, L_BAIL);
    ALU_I(0xe2000000u, c, a, 0x1f);             /* and c, a, #0x1f */
    LDRL(e, p_btab);
    w[p++] = 0xe7d00000u | e << 16 | b << 12 | c;   /* ldrb b, [e, c] */
    ALU_I(0xe3500000u, 0, b, 0xff);             /* cmp b, #0xff */
    BR(0x0, L_BAIL);                            /* USR, FIQ, .. */
    for (int i = 0; i < (int)ARRAY_SIZE(same); i++) {
        LDRL(c, lsame[i][0]);
        LDR(c, c);
        LDRL(e, lsame[i][1]);
        CMP_R(c, e);
        BR(0x1, L_BAIL);
    }
    LDRL(c, p_nheld);
    LDR(c, c);
    ALU_I(0xe3500000u, 0, c, 0);
    BR(0x1, L_BAIL);
    LDRL(c, p_ir);
    LDR(c, c);
    LDRL(e, nhard);
    w[p++] = 0xe0000000u | c << 16 | c << 12 | e;   /* and c, c, e */
    LDRL(e, p_exit);
    w[p++] = 0xe5d00000u | e << 16 | e << 12;       /* ldrb e, [e] */
    w[p++] = 0xe1900000u | c << 16 | c << 12 | e;   /* orrs c, c, e */
    BR(0x1, L_BAIL);
    /* t = the new SPSR: uncached_cpsr | A, I, F | the flags */
    LDRL(c, p_daif);
    LDR(e, c);
    ALU_I(0xe2000000u, e, e, CPSR_AIF);
    w[p++] = 0xe1800000u | a << 16 | t << 12 | e;   /* orr t, a, e */
    LDRL(e, scrf);
    LDRL(c, fmask);
    w[p++] = 0xe0000000u | e << 16 | e << 12 | c;   /* and e, e, c */
    w[p++] = 0xe1800000u | t << 16 | t << 12 | e;   /* orr t, t, e */
    ALU_I(0xe3500000u, 0, b, 1);                /* cmp b, #1 (SVC) */
    BR(0x0, L_NOSW);
    LDRL(e, p_r13);
    w[p++] = 0xe7800100u | e << 16 | 13 << 12 | b;  /* str sp, [e, b, lsl #2] */
    LDRL(e, p_r14);
    w[p++] = 0xe7800100u | e << 16 | 14 << 12 | b;  /* str lr, [e, b, lsl #2] */
    LDRL(e, p_spsr);
    LDR(c, e);
    LDRL(e, p_bspsr);
    w[p++] = 0xe0800180u | e << 16 | e << 12 | b;   /* add e, e, b, lsl #3 */
    STR(c, e);
    w[p++] = 0xe3a00000u | c << 12;             /* mov c, #0 */
    w[p++] = 0xe5800004u | e << 16 | c << 12;   /* str c, [e, #4] */
    LDRL(e, p_r13);
    w[p++] = 0xe5900004u | e << 16 | 13 << 12;  /* ldr sp, [e, #4]: SVC's */
    LABEL(L_NOSW);
    LDRL(e, p_spsr);
    STR(t, e);
    LDRL(14, l_retlr);
    /* from USR: EL0 -> EL1, hflags rebuilt at the next C entry */
    ALU_I(0xe2000000u, c, a, 0x1f);
    ALU_I(0xe3500000u, 0, c, ARM_CPU_MODE_USR);
    LDRL(e, p_dirty);
    w[p++] = 0x03a00001u | c << 12;             /* moveq c, #1 */
    w[p++] = 0x05800000u | e << 16 | c << 12;   /* streq c, [e] */
    ALU_I(0xe3c00000u, a, a, 0x1f);             /* bic a, a, #0x1f */
    ALU_I(0xe3800000u, a, a, ARM_CPU_MODE_SVC); /* orr a, a, #SVC */
    LDRL(e, p_uc);
    STR(a, e);
    LDRL(e, p_daif);
    LDR(c, e);
    ALU_I(0xe3800000u, c, c, CPSR_I);
    STR(c, e);
    LDRL(a, scrf);
    w[p++] = 0xe12cf000u | a;                   /* msr apsr_nzcvqg, a */
    for (int i = 0; i < 5; i++) {
        LDRL(scr[i], sv[i]);
    }
    LDRL(15, l_target);
    LABEL(L_BAIL);
    LDRL(a, scrf);
    w[p++] = 0xe12cf000u | a;
    for (int i = 0; i < 5; i++) {
        LDRL(scr[i], sv[i]);
    }
    LDRL(15, vent);
#undef LIT
#undef LDRL
#undef STRL
#undef BR
#undef LABEL
#undef LDR
#undef STR
#undef ALU_I
#undef CMP_R
    if (!(p + nd <= ARRAY_SIZE(w) && nd <= ARRAY_SIZE(d) &&
          nf <= ARRAY_SIZE(fix) && nb <= ARRAY_SIZE(br))) {
        error_report("nrun: svc stub too big: code %d lit %d fix %d br %d", p, nd, nf, nb);
        abort();
    }
    for (int i = 0; i < nf; i++) {
        w[fix[i].ci] |= (uint32_t)((p + fix[i].di - fix[i].ci - 2) * 4);
    }
    for (int i = 0; i < nb; i++) {
        w[br[i].ci] |= (uint32_t)(lab[br[i].lab] - br[i].ci - 2) & 0xffffffu;
    }
    for (int i = 0; i < nd; i++) {
        w[p + i] = d[i];
    }
    if (getenv("NANO7_NRUN_MSR_DUMP")) {
        fprintf(stderr, "[nrun-svcstub] site %08x enc %08x code %d lit %d at %08x:",
                s->addr, s->enc, p, nd, nr.f_next);
        for (int i = 0; i < p + nd; i++) {
            fprintf(stderr, " %08x", w[i]);
        }
        fputc('\n', stderr);
    }
    f = f_alloc((p + nd) * 4);
    memcpy((void *)f, w, (p + nd) * 4);
    nr_flush(f, (p + nd) * 4);
    return f;
}

/*
 * cpsie i without the C path: as the msr stub's unmask path. In USR the
 * instruction does nothing. Otherwise the C path takes it if nr_prepare
 * might inject the lazy-VFP exception (SYS, guest FPEXC.EN clear) or if
 * anything is pending (interrupt_request, exit_request, B_KICK), checked
 * before I is cleared and again after nr_masked = 0 and a barrier. The
 * veneer then does the cpsie again, which changes nothing more.
 * NANO7_NRUN_CPSIE_SLOW=1: veneer only.
 */
static uint32_t nr_make_cpsie_stub(NrSite *s)
{
    CPUARMState *env = cpu_env(nr.cs);
    CPUState *cs = nr.cs;
    uint32_t w[128], d[24], f, v;
    struct { int ci, di; } fix[64];
    struct { int ci, lab; } br[16];
    int lab[4], p = 0, nf = 0, nd = 0, nb = 0;
    static int slow = -1;

    if (slow < 0) {
        const char *ev = getenv("NANO7_NRUN_CPSIE_SLOW");
        slow = ev && ev[0] == '1';
    }
    if (slow || s->addr - IRAM_BASE < IRAM_SIZE) {
        return 0;
    }
    s->vidx = nr_make_veneer(s - nr.sites);
    v = veneer_addr(s->vidx) + 4;

#define LIT(x) (d[nd] = (x), nd++)
#define LDRL(r, di) (fix[nf++] = (typeof(fix[0])){ p, di }, w[p++] = 0xe59f0000u | (r) << 12)
#define STRL(r, di) (fix[nf++] = (typeof(fix[0])){ p, di }, w[p++] = 0xe58f0000u | (r) << 12)
#define BR(cond, l) (br[nb++] = (typeof(br[0])){ p, l }, w[p++] = (uint32_t)(cond) << 28 | 0x0a000000u)
#define LABEL(l) (lab[l] = p)
#define LDR(rt, rn_) (w[p++] = 0xe5900000u | (rn_) << 16 | (rt) << 12)
#define STR(rt, rn_) (w[p++] = 0xe5800000u | (rn_) << 16 | (rt) << 12)
    enum { L_BAIL, L_OUT, L_VFPOK };
    int ret = LIT((s->addr + 4) | (s->thumb ? 1 : 0)), vent = LIT(v);
    int scrf = LIT(0), sv0 = LIT(0), sv1 = LIT(0);
    int p_uc = LIT((uint32_t)&env->uncached_cpsr);
    int p_daif = LIT((uint32_t)&env->daif);
    int p_ir = LIT((uint32_t)&cs->interrupt_request);
    int p_exit = LIT((uint32_t)&cs->exit_request);
    int p_kick = LIT((uint32_t)&nr.blob[B_KICK / 4]);
    int p_mask = LIT((uint32_t)&nr_masked);
    int p_fpexc = LIT((uint32_t)&env->vfp.xregs[ARM_VFP_FPEXC]);
    int p_vfpok = LIT((uint32_t)&nr.vfp_ok);

    if (s->thumb) {
        w[p++] = 0x46c04778u;                   /* bx pc ; nop */
    }
    STRL(0, sv0);
    STRL(1, sv1);
    w[p++] = 0xe10f0000u;                       /* mrs r0, apsr */
    STRL(0, scrf);
    LDRL(0, p_uc);
    LDR(0, 0);
    w[p++] = 0xe200001fu;                       /* and r0, r0, #0x1f */
    w[p++] = 0xe3500010u;                       /* cmp r0, #USR */
    BR(0x0, L_OUT);                             /* a no-op in USR */
    w[p++] = 0xe350001fu;                       /* cmp r0, #SYS */
    BR(0x1, L_VFPOK);
    LDRL(1, p_fpexc);
    LDR(1, 1);
    w[p++] = 0xe3110101u;                       /* tst r1, #EN */
    BR(0x1, L_VFPOK);
    LDRL(1, p_vfpok);
    w[p++] = 0xe5d11000u;                       /* ldrb r1, [r1] */
    w[p++] = 0xe3510000u;                       /* cmp r1, #0 */
    BR(0x1, L_BAIL);
    LABEL(L_VFPOK);
    for (int pass = 0; pass < 2; pass++) {
        if (pass) {
            LDRL(1, p_daif);
            LDR(0, 1);
            w[p++] = 0xe3c00080u;               /* bic r0, r0, #I */
            STR(0, 1);
            LDRL(1, p_mask);
            w[p++] = 0xe3a00000u;               /* mov r0, #0 */
            STR(0, 1);
            w[p++] = 0xf57ff05bu;               /* dmb ish */
        }
        LDRL(0, p_ir);
        LDR(0, 0);
        LDRL(1, p_kick);
        LDR(1, 1);
        w[p++] = 0xe1800001u;                   /* orr r0, r0, r1 */
        LDRL(1, p_exit);
        w[p++] = 0xe5d11000u;                   /* ldrb r1, [r1] */
        w[p++] = 0xe1900001u;                   /* orrs r0, r0, r1 */
        BR(0x1, L_BAIL);
    }
    LABEL(L_OUT);
    LDRL(0, scrf);
    w[p++] = 0xe12cf000u;                       /* msr apsr_nzcvqg, r0 */
    LDRL(0, sv0);
    LDRL(1, sv1);
    LDRL(15, ret);
    LABEL(L_BAIL);
    LDRL(0, scrf);
    w[p++] = 0xe12cf000u;
    LDRL(0, sv0);
    LDRL(1, sv1);
    LDRL(15, vent);
#undef LIT
#undef LDRL
#undef STRL
#undef BR
#undef LABEL
#undef LDR
#undef STR
    if (!(p + nd <= ARRAY_SIZE(w) && nd <= ARRAY_SIZE(d) &&
          nf <= ARRAY_SIZE(fix) && nb <= ARRAY_SIZE(br))) {
        error_report("nrun: cpsie stub too big: code %d lit %d", p, nd);
        abort();
    }
    for (int i = 0; i < nf; i++) {
        w[fix[i].ci] |= (uint32_t)((p + fix[i].di - fix[i].ci - 2) * 4);
    }
    for (int i = 0; i < nb; i++) {
        w[br[i].ci] |= (uint32_t)(lab[br[i].lab] - br[i].ci - 2) & 0xffffffu;
    }
    for (int i = 0; i < nd; i++) {
        w[p + i] = d[i];
    }
    if (getenv("NANO7_NRUN_MSR_DUMP")) {
        fprintf(stderr, "[nrun-cpsiestub] site %08x enc %08x code %d lit %d at %08x:",
                s->addr, s->enc, p, nd, nr.f_next);
        for (int i = 0; i < p + nd; i++) {
            fprintf(stderr, " %08x", w[i]);
        }
        fputc('\n', stderr);
    }
    f = f_alloc((p + nd) * 4);
    memcpy((void *)f, w, (p + nd) * 4);
    nr_flush(f, (p + nd) * 4);
    return f;
}

/* A device read that only loads a plain word of the timer block (CON, CMD,
 * DATA0, DATA1, PRE, TSTAT: nano7_timer_fields) needs nothing from C: the
 * stub loads the model's field itself, the same lock-free read
 * nano7_timer_fast_read makes. Other addresses go on through the site's
 * own veneer. The timer IRQ handler reads the CON of every channel on
 * every tick. Built when a site first reads such a word; the veneer's ARM
 * entry then branches here. NANO7_NRUN_FASTRD_SLOW=1: never. */
static uint32_t nr_make_light_stub(NrSite *s, uint32_t v);
static uint32_t nr_make_alias_stub(NrSite *s, uint32_t bail);
static uint32_t nr_make_reg_stub(NrSite *s, CPUARMState *env);
static bool nr_mirror_ok;       /* VA 0x88000000.. is DRAM (nr_check_mmu) */

bool nano7_mbx_w5_fast(uint32_t v);
bool nano7_mbx_status_fast(uint32_t *v);
bool nano7_gpio_lvl_fast(unsigned bank, uint32_t *v);
bool nano6_touch_fast(uint32_t off, bool wr, uint32_t *v);
int nano6_i2c_xfer(uint8_t addr, bool rx, uint8_t *buf, unsigned len,
                   unsigned *done);

static bool nr_light_dev(uint32_t ea, bool wr)
{
    if ((!wr && ea - 0x3c700000u < 0x120 &&
         (ea == 0x3c700080u || ea == 0x3c700084u || ea == 0x3c7000b4u)) ||
        ea - 0x38e00000u < 0x3000) {
        return true;
    }
    if (nr.nano6) {
        if (wr && ea - 0x3ba00000u < 0x200000u) {
            return true;        /* MBX 2D W5 command stream */
        }
        if (!wr && ea == 0x3b00012cu) {
            return true;        /* MBX core status / FIFO occupancy */
        }
        if (!wr && ea - 0x3cf00000u < 0x1000u && (ea & 0x1fu) == 4u) {
            return true;        /* GPIO bank level read */
        }
        if ((!wr && (ea == 0x3d200008u || ea == 0x3d200020u)) ||
            (wr && ea == 0x3d200010u)) {
            return true;        /* SPI2 touch FIFO/status */
        }
    }
    return false;
}

static void nr_fastrd_learn(NrSite *s, CPUARMState *env)
{
    static int slow = -1, lslow, lnoalias;
    static uint32_t **tab, tbase;
    static unsigned twords;
    uint32_t enc = s->enc, addr, imm, v, f, pg;
    unsigned rt = 0, rn = 0;
    bool plain = false;
    NrMemOp m;
    uint32_t w[48], d[12];
    struct { int ci, di; } fix[24];
    struct { int ci, lab; } br[8];
    int lab[2], p = 0, nf = 0, nd = 0, nb = 0;

    if (slow < 0) {
        const char *ev = getenv("NANO7_NRUN_FASTRD_SLOW");
        slow = ev && ev[0] == '1';
        tab = slow ? NULL : (nr.nano6 ? nano6_timer_fields(&tbase, &twords)
                                      : nano7_timer_fields(&tbase, &twords));
        ev = getenv("NANO7_NRUN_LIGHT_SLOW");
        lslow = ev && ev[0] == '1';
        ev = getenv("NANO7_NRUN_LIGHT_NOALIAS");
        lnoalias = ev && ev[0] == '1';
    }
    if ((!tab && lslow) ||
        (!s->thumb && (enc >> 28 == 0xf || (!nr.nano6 && enc >> 28 != 0xe))) ||
        !f_room()) {
        s->fr_done = 1;
        return;
    }
    if (!s->vidx || s->tier != TIER_D) {
        return;             /* a signal trap before the site is patched */
    }
    if (!memop_decode(enc, s->thumb, s->len, env->regs, s->addr, &m) ||
        m.size == 8) {
        s->fr_done = 1;
        return;
    }
    addr = m.ea;
    if (s->thumb && s->len == 2 && (enc & 0xf800) == 0x6800) {
        rt = enc & 7;                                   /* ldr rt, [rn, #i] */
        rn = (enc >> 3) & 7;
        imm = ((enc >> 6) & 31) * 4;
        plain = true;
    } else if (s->thumb && s->len == 4 && (enc >> 20) == 0xf8d) {
        rn = (enc >> 16) & 15;                          /* ldr.w rt, [rn, #i] */
        rt = (enc >> 12) & 15;
        imm = enc & 0xfff;
        plain = true;
    } else if (!s->thumb && (enc & 0xfff00000u) == 0xe5900000u) {
        rn = (enc >> 16) & 15;                          /* ldr rt, [rn, #i] */
        rt = (enc >> 12) & 15;
        imm = enc & 0xfff;
        plain = true;
    }
    plain = plain && m.size == 4 && tab && !s->pre_mem && !s->post_mem && rn < 13 &&
            rt < 13 && enc_imm12(imm) >= 0 && addr - tbase < twords * 4 &&
            tab[(addr - tbase) / 4];
    v = veneer_addr(s->vidx);
    if (*(uint32_t *)(v + 4) != (0xe50fc000u | ((s->vidx & 0xff) * 16 + 12))) {
        s->fr_done = 1;     /* not the veneer nr_make_veneer wrote */
        return;
    }
    if (!plain) {
        if ((f = nr_make_reg_stub(s, env))) {
            s->fr_done = 1;
            *(uint32_t *)(v + 4) = enc_arm_b(v + 4, f, 0xe);
            nr_flush(v + 4, 4);
            NRLOG("register stub: site 0x%08x (%s%u%s%s, address 0x%08x) at 0x%08x",
                  s->addr, s->thumb ? "T" : "A", s->len * 8,
                  s->pre_mem ? " +pre" : "", s->post_mem ? " +post" : "",
                  addr, f);
        } else if (!lslow && ((m.size == 4 && nr_light_dev(addr, !m.load)) ||
                       (addr >= 0x80000000u && !nr.alias_old && !lnoalias))) {
            s->fr_done = 1;
            f = nr_make_light_stub(s, v);
            if (addr >= 0x80000000u && (imm = nr_make_alias_stub(s, f))) {
                s->alias = 1;
                f = imm;
            }
            *(uint32_t *)(v + 4) = enc_arm_b(v + 4, f, 0xe);
            nr_flush(v + 4, 4);
            NRLOG("%s stub: site 0x%08x (%s%u%s%s%s, address 0x%08x) at 0x%08x",
                  s->alias ? "mirror" : "light",
                  s->addr, s->thumb ? "T" : "A", s->len * 8,
                  m.size ? "" : " ldm/stm",
                  s->pre_mem ? " +pre" : "", s->post_mem ? " +post" : "",
                  addr, f);
        } else if (++s->fr_tries >= 64) {
            s->fr_done = 1;
        }
        return;
    }
    s->fr_done = 1;
    pg = v - (s->vidx & 0xff) * 16;     /* the veneer page's guest-ip word */

#define LIT(x) (d[nd] = (x), nd++)
#define LDRL(r, di) (fix[nf++] = (typeof(fix[0])){ p, di }, w[p++] = 0xe59f0000u | (r) << 12)
#define STRL(r, di) (fix[nf++] = (typeof(fix[0])){ p, di }, w[p++] = 0xe58f0000u | (r) << 12)
#define BR(cond, l) (br[nb++] = (typeof(br[0])){ p, l }, w[p++] = (uint32_t)(cond) << 28 | 0x0a000000u)
#define LABEL(l) (lab[l] = p)
    enum { L_BAIL, L_CHECK_R4 };
    int ret = LIT(s->resume_pc), vent = LIT(v + 8), p_pg = LIT(pg);
    int sv0 = LIT(0), sv1 = LIT(0), scrf = LIT(0), sval = LIT(0);
    int p_base = LIT(tbase), p_tab = LIT((uint32_t)tab);
    int p_cnt = LIT((uint32_t)&nr_fastrd_hits);

    STRL(0, sv0);
    STRL(1, sv1);
    w[p++] = 0xe2800000u | rn << 16 | enc_imm12(imm);   /* add r0, rn, #imm */
    w[p++] = 0xe10f1000u;                               /* mrs r1, apsr */
    STRL(1, scrf);
    LDRL(1, p_base);
    w[p++] = 0xe0400001u;                               /* sub r0, r0, r1 */
    w[p++] = 0xe3500000u | enc_imm12(twords * 4);       /* cmp r0, #size */
    BR(0x2, L_BAIL);                                    /* bhs */
    w[p++] = 0xe3100003u;                               /* tst r0, #3 */
    BR(0x1, L_BAIL);
    LDRL(1, p_tab);
    w[p++] = 0xe7911000u;                               /* ldr r1, [r1, r0] */
    w[p++] = 0xe3510000u;                               /* cmp r1, #0 */
    BR(0x0, L_BAIL);
    w[p++] = 0xe5910000u;                               /* ldr r0, [r1] */
    STRL(0, sval);
    LDRL(0, p_cnt);
    w[p++] = 0xe5901000u;                               /* ldr r1, [r0] */
    w[p++] = 0xe2811001u;                               /* add r1, r1, #1 */
    w[p++] = 0xe5801000u;                               /* str r1, [r0] */
    LDRL(0, scrf);
    w[p++] = 0xe12cf000u;                               /* msr apsr_nzcvqg, r0 */
    LDRL(0, sv0);
    LDRL(1, sv1);
    LDRL(rt, sval);
    LDRL(15, ret);
    LABEL(L_BAIL);                  /* as the veneer: guest ip to the page */
    LDRL(0, scrf);
    w[p++] = 0xe12cf000u;
    LDRL(0, p_pg);
    w[p++] = 0xe580c000u;                               /* str ip, [r0] */
    LDRL(0, sv0);
    LDRL(1, sv1);
    LDRL(15, vent);                 /* movw ip, vidx; b trap */
#undef LIT
#undef LDRL
#undef STRL
#undef BR
#undef LABEL
    if (!(p + nd <= ARRAY_SIZE(w) && nd <= ARRAY_SIZE(d) &&
          nf <= ARRAY_SIZE(fix) && nb <= ARRAY_SIZE(br))) {
        error_report("nrun: device-read stub too big: code %d lit %d", p, nd);
        abort();
    }
    for (int i = 0; i < nf; i++) {
        w[fix[i].ci] |= (uint32_t)((p + fix[i].di - fix[i].ci - 2) * 4);
    }
    for (int i = 0; i < nb; i++) {
        w[br[i].ci] |= (uint32_t)(lab[br[i].lab] - br[i].ci - 2) & 0xffffffu;
    }
    for (int i = 0; i < nd; i++) {
        w[p + i] = d[i];
    }
    f = f_alloc((p + nd) * 4);
    memcpy((void *)f, w, (p + nd) * 4);
    nr_flush(f, (p + nd) * 4);
    *(uint32_t *)(v + 4) = enc_arm_b(v + 4, f, 0xe);
    nr_flush(v + 4, 4);
    NRLOG("device-read stub: site 0x%08x (%s%u, timer +0x%03x) at 0x%08x",
          s->addr, s->thumb ? "T" : "A", s->len * 8, addr - tbase, f);
}

/* Light calls. A device access whose model needs no iothread lock (the
 * timer's usec counter, which reads the host clock; the interrupt
 * controller's reads and edge-clear writes: nano7_timer_fast_read,
 * nano7_vic_fast) is done by a C call from a stub, without the full trap
 * (guest context to env, nr_prepare, back into the blob). The stub keeps
 * the guest registers in nr_lt, the caller-saved VFP registers and FPSCR
 * on its own stack (the clock is computed in floating point), and marks the
 * thread as out of guest code (B_GUEST 0) while C runs, as the blob does,
 * so a kick then only sets B_KICK. Afterwards, a pending kick, exit or
 * unmasked interrupt sends the site through its veneer instead, with the
 * registers as they were (it repeats the access: these reads and glue
 * writes can be repeated). The same for an access the C side declines; a
 * site that mostly declines gets its veneer back. Also plain DRAM through
 * the uncached mirror (va 0x8xxxxxxx, as nr_mem: QEMU's TLB), ldm / stm
 * included: the guest's memcpy at 0x0842dc1c copies through it.
 * NANO7_NRUN_LIGHT_SLOW=1: none; NANO7_NRUN_LIGHT_NOALIAS=1: no mirror. */
static uint32_t nr_lt[17];          /* r0-r14, -, APSR: as the guest left them */
static uint32_t nr_lt2[15];         /* r0-r14 after the access */
static uint64_t nr_lt_stack[4096];  /* 32 KiB */

static bool nr_light_acc(uint32_t ea, uint32_t *v, unsigned size, bool wr,
                         bool *stateful)
{
    if (ram_native(ea, size)) {
        if (wr) {
            memcpy((void *)ea, v, size);
        } else {
            memcpy(v, (void *)ea, size);
        }
        return true;
    }
    if (ea >= 0x80000000u) {
        /* the uncached DRAM mirror: as nr_mem, through QEMU's TLB */
        CPUARMState *env = cpu_env(nr.cs);
        void *host = NULL;
        int fl;

        if (nr.alias_old ||
            (ea & ~TARGET_PAGE_MASK) + size > TARGET_PAGE_SIZE) {
            return false;
        }
        fl = probe_access_flags(env, ea, size,
                                wr ? MMU_DATA_STORE : MMU_DATA_LOAD,
                                cpu_mmu_index(env, false), true, &host, 0);
        if (fl != 0 || !host || !ram_native((uint32_t)host, size)) {
            return false;
        }
        if (wr) {
            memcpy(host, v, size);
        } else {
            memcpy(v, host, size);
        }
        return true;
    }
    if (size != 4 || (ea & 3)) {
        return false;
    }
    if (ea - 0x3c700000u < 0x120) {
        return !wr && (nr.nano6 ? nano6_timer_fast_read(ea - 0x3c700000u, v)
                                : nano7_timer_fast_read(ea - 0x3c700000u, v));
    }
    if (ea - 0x38e00000u < 0x3000) {
        return nano7_vic_fast(ea - 0x38e00000u, v, wr);
    }
    if (nr.nano6) {
        if (wr && ea - 0x3ba00000u < 0x200000u) {
            if (nano7_mbx_w5_fast(*v)) {
                *stateful = true;
                return true;
            }
            return false;
        }
        if (!wr && ea == 0x3b00012cu) {
            return nano7_mbx_status_fast(v);
        }
        if (!wr && ea - 0x3cf00000u < 0x1000u && (ea & 0x1fu) == 4u) {
            return nano7_gpio_lvl_fast((ea & 0xfffu) >> 5, v);
        }
        if (ea - 0x3d200000u < 0x100u) {
            uint32_t off = ea - 0x3d200000u;
            if (nano6_touch_fast(off, wr, v)) {
                if ((wr && off == 0x10u) || (!wr && off == 0x20u)) {
                    *stateful = true;
                }
                return true;
            }
            return false;
        }
    }
    return false;
}

/* Pre-check that a plain RAM / mirror-TLB access will succeed, so a preceding
 * stateful MMIO op (W5 2D stream, SPI2 FIFO) never mutates state before a
 * post-neighbour fails and replays through the full veneer. */
static bool nr_light_ram_ok(uint32_t ea, unsigned size, bool wr)
{
    if (ram_native(ea, size)) {
        return true;
    }
    if (ea >= 0x80000000u) {
        CPUARMState *env = cpu_env(nr.cs);
        void *host = NULL;
        int fl;

        if (nr.alias_old ||
            (ea & ~TARGET_PAGE_MASK) + size > TARGET_PAGE_SIZE) {
            return false;
        }
        fl = probe_access_flags(env, ea, size,
                                wr ? MMU_DATA_STORE : MMU_DATA_LOAD,
                                cpu_mmu_index(env, false), true, &host, 0);
        return fl == 0 && host && ram_native((uint32_t)host, size);
    }
    return false;
}

/*
 * Soft timers (see qemu-hooks.py): C code that the guest's accesses reach
 * looks at the clock, a system call here, only as often as the next device
 * timer needs: at half the time to it, going by the pace of the calls, and
 * at least every 32nd time.
 */
static int nr_poll_left = 1;
static bool nr_tick_poll;           /* the vCPU thread is in nr_poll_now, */
static uint32_t nr_tick_sp;         /* with the guest's sp */

static void nr_poll_now(uint32_t sp)
{
    static int64_t last;
    static unsigned n = 1;
    int64_t now, ns;
    uint32_t dt;

    if ((cpu_env(nr.cs)->daif & PSTATE_I) && nr_poll_left > -16) {
        return;         /* an interrupt would wait anyway: at a later call */
    }
    nr_tick_sp = sp;
    nr_tick_poll = true;
    ns = nano7_vcpu_poll(&now);
    nr_tick_poll = false;
    dt = MIN(MAX(now - last, 1), 1000000000);
    n = (uint32_t)MIN(ns, 4000000) / 2 * n / dt;
    n = MIN(MAX(n, 1), 32);
    nr_poll_left = n;
    last = now;
}

/* the site's veneer as nr_make_veneer wrote it: without a stub */
static void nr_stub_off(NrSite *s)
{
    uint32_t v = veneer_addr(s->vidx);

    *(uint32_t *)(v + 4) = 0xe50fc000u | ((s->vidx & 0xff) * 16 + 12);
    nr_flush(v + 4, 4);
    s->alias = 0;
}

static inline void nr_poll(uint32_t sp)
{
    if (--nr_poll_left <= 0) {
        nr_poll_now(sp);
    }
}

static int nr_light_c(int si)
{
    NrSite *s = &nr.sites[si];
    struct { uint32_t enc, pc; bool thumb; unsigned len; } op[3];
    uint32_t t[16];
    int n = 0;
    bool stateful = false;

    nr_hf_fix(cpu_env(nr.cs));      /* the mmu index, for the mirror */
    memcpy(t, nr_lt, 15 * 4);
    t[15] = 0;
    if (s->pre_mem) {
        op[n++] = (typeof(op[0])){ s->pre_enc, s->patch_addr, true, 2 };
    }
    op[n++] = (typeof(op[0])){ s->enc, s->addr, s->thumb, s->len };
    if (s->post_mem) {
        op[n++] = (typeof(op[0])){ s->post_enc, s->addr + s->len, true, 2 };
    }
    for (int i = 0; i < n; i++) {
        NrMemOp m;
        uint32_t v = 0;

        if (!memop_decode(op[i].enc, op[i].thumb, op[i].len, t, op[i].pc, &m) ||
            m.size == 8 || (m.size && m.rt == 15) || (m.wb && m.rn == 15)) {
            goto fail;
        }
        if (i + 1 < n && m.ea >= MMIO_LO && m.ea < MMIO_HI &&
            (!m.load || m.ea == 0x3d200020u)) {
            /* Guard stateful MMIO ops: ensure op[i+1] will not fail after us. */
            NrMemOp m1;
            uint32_t wmask = 0;

            if (m.load) {
                wmask |= m.size ? (1u << m.rt) : m.list;
            }
            if (m.wb) {
                wmask |= 1u << m.rn;
            }
            if (!memop_decode(op[i + 1].enc, op[i + 1].thumb, op[i + 1].len,
                              t, op[i + 1].pc, &m1) ||
                m1.size == 8 || (m1.size && m1.rt == 15) ||
                (m1.wb && m1.rn == 15) ||
                (wmask && ((wmask & (1u << m1.rn)) ||
                           (op[i + 1].thumb && op[i + 1].len == 2 &&
                            (op[i + 1].enc & 0xf000u) == 0x5000u &&
                            (wmask & (1u << ((op[i + 1].enc >> 6) & 7))))))) {
                goto fail;
            }
            if (m1.size == 0) {
                uint32_t a1 = m1.ea;
                for (unsigned r = 0; r < 16; r++) {
                    if (!(m1.list & (1u << r))) {
                        continue;
                    }
                    if (!nr_light_ram_ok(a1, 4, !m1.load)) {
                        goto fail;
                    }
                    a1 += 4;
                }
            } else if (!nr_light_ram_ok(m1.ea, m1.size, !m1.load)) {
                goto fail;
            }
        }
        if (m.size == 0) {          /* ldm / stm (no pc: memop_multi) */
            uint32_t w[16], a = m.ea;

            for (unsigned r = 0; r < 16; r++) {
                if (!(m.list & (1u << r))) {
                    continue;
                }
                w[r] = t[r];
                if (!nr_light_acc(a, &w[r], 4, !m.load, &stateful)) {
                    goto fail;
                }
                a += 4;
            }
            if (m.load) {
                for (unsigned r = 0; r < 16; r++) {
                    if (m.list & (1u << r)) {
                        t[r] = w[r];
                    }
                }
            }
        } else if (m.load) {
            if (!nr_light_acc(m.ea, &v, m.size, false, &stateful)) {
                goto fail;
            }
            if (m.sign) {
                v = m.size == 1 ? (uint32_t)(int8_t)v : (uint32_t)(int16_t)v;
            }
            t[m.rt] = v;
        } else {
            v = t[m.rt];
            if (!nr_light_acc(m.ea, &v, m.size, true, &stateful)) {
                goto fail;
            }
        }
        if (m.wb) {
            t[m.rn] = m.wbval;
        }
    }
    memcpy(nr_lt2, t, 15 * 4);
    s->lt_ok++;
    nr_light_ok++;
    if (stateful) {
        return 2;       /* committed stateful FIFO op: never replay via L_BAIL */
    }
    nr_poll(t[13]);
    return 1;
fail:
    s->lt_fail++;
    nr_light_fail++;
    if (s->lt_fail >= 64 && s->lt_fail > s->lt_ok / 4) {
        nr_stub_off(s);     /* not running v + 4 now: it leaves through v + 8 */
        nr_light_off++;
        NRLOG("light stub: site 0x%08x off again (%u done, %u declined)",
              s->addr, s->lt_ok, s->lt_fail);
    }
    return 0;
}

static uint32_t nr_make_light_stub(NrSite *s, uint32_t v)
{
    CPUARMState *env = cpu_env(nr.cs);
    CPUState *cs = nr.cs;
    uint32_t w[96], d[24], f;
    struct { int ci, di; } fix[32];
    struct { int ci, lab; } br[4];
    int lab[2], p = 0, nf = 0, nd = 0, nb = 0;

#define LIT(x) (d[nd] = (x), nd++)
#define LDRL(r, di) (fix[nf++] = (typeof(fix[0])){ p, di }, w[p++] = 0xe59f0000u | (r) << 12)
#define STRL(r, di) (fix[nf++] = (typeof(fix[0])){ p, di }, w[p++] = 0xe58f0000u | (r) << 12)
#define BR(cond, l) (br[nb++] = (typeof(br[0])){ p, l }, w[p++] = (uint32_t)(cond) << 28 | 0x0a000000u)
#define LABEL(l) (lab[l] = p)
    enum { L_BAIL, L_CHECK_R4 };
    int sv0 = LIT(0), area = LIT((uint32_t)nr_lt), area2 = LIT((uint32_t)nr_lt2);
    int hstk = LIT((uint32_t)&nr_lt_stack[ARRAY_SIZE(nr_lt_stack)]);
    int si = LIT(s - nr.sites), fn = LIT((uint32_t)nr_light_c);
    int p_guest = LIT((uint32_t)&nr.blob[B_GUEST / 4]);
    int p_kick = LIT((uint32_t)&nr.blob[B_KICK / 4]);
    int p_ir = LIT((uint32_t)&cs->interrupt_request);
    int p_exit = LIT((uint32_t)&cs->exit_request);
    int p_daif = LIT((uint32_t)&env->daif);
    int ret = LIT(s->resume_pc), vent = LIT(v + 8);
    int p_pg = LIT(v - (s->vidx & 0xff) * 16);

    /* guest registers and flags to nr_lt */
    STRL(0, sv0);
    LDRL(0, area);
    w[p++] = 0xe2800004u;           /* add r0, r0, #4 */
    w[p++] = 0xe8801ffeu;           /* stmia r0, {r1-r12} */
    w[p++] = 0xe580d030u;           /* str sp, [r0, #48] */
    w[p++] = 0xe580e034u;           /* str lr, [r0, #52] */
    LDRL(1, sv0);
    w[p++] = 0xe5001004u;           /* str r1, [r0, #-4] */
    w[p++] = 0xe10f1000u;           /* mrs r1, apsr */
    w[p++] = 0xe580103cu;           /* str r1, [r0, #60] */
    /* own stack; caller-saved VFP state */
    LDRL(13, hstk);
    w[p++] = 0xed2d0b10u;           /* vpush {d0-d7} */
    w[p++] = 0xed6d0b20u;           /* vpush {d16-d31} */
    w[p++] = 0xeef11a10u;           /* vmrs r1, fpscr */
    w[p++] = 0xe92d0006u;           /* push {r1, r2} */
    /* out of guest code while C runs */
    LDRL(1, p_guest);
    w[p++] = 0xe3a02000u;           /* mov r2, #0 */
    w[p++] = 0xe5812000u;           /* str r2, [r1] */
    w[p++] = 0xf57ff05bu;           /* dmb ish */
    LDRL(0, si);
    LDRL(12, fn);
    w[p++] = 0xe12fff3cu;           /* blx ip */
    w[p++] = 0xe1a04000u;           /* mov r4, r0 */
    /* back in guest code: B_GUEST before the kick checks (see the blob) */
    LDRL(1, p_guest);
    w[p++] = 0xe3a02001u;           /* mov r2, #1 */
    w[p++] = 0xe5812000u;           /* str r2, [r1] */
    w[p++] = 0xf57ff05bu;           /* dmb ish */
    w[p++] = 0xe8bd0006u;           /* pop {r1, r2} */
    w[p++] = 0xeee11a10u;           /* vmsr fpscr, r1 */
    w[p++] = 0xecfd0b20u;           /* vpop {d16-d31} */
    w[p++] = 0xecbd0b10u;           /* vpop {d0-d7} */
    /* r3 != 0: a kick, an exit, or an interrupt the guest does not mask */
    LDRL(1, p_ir);
    w[p++] = 0xe5911000u;           /* ldr r1, [r1] */
    LDRL(2, p_daif);
    w[p++] = 0xe5922000u;           /* ldr r2, [r2] */
    w[p++] = 0xe3a03000u;           /* mov r3, #0 */
    w[p++] = 0xe3110000u | CPU_INTERRUPT_HARD;      /* tst r1, #HARD */
    w[p++] = 0x13833080u;           /* orrne r3, r3, #I */
    w[p++] = 0xe3110000u | CPU_INTERRUPT_FIQ;       /* tst r1, #FIQ */
    w[p++] = 0x13833040u;           /* orrne r3, r3, #F */
    w[p++] = 0xe1c33002u;           /* bic r3, r3, r2 */
    w[p++] = 0xe3c11000u | (CPU_INTERRUPT_HARD | CPU_INTERRUPT_FIQ); /* bic r1, r1, # */
    w[p++] = 0xe1833001u;           /* orr r3, r3, r1 */
    LDRL(1, p_kick);
    w[p++] = 0xe5911000u;           /* ldr r1, [r1] */
    w[p++] = 0xe1833001u;           /* orr r3, r3, r1 */
    LDRL(1, p_exit);
    w[p++] = 0xe5d11000u;           /* ldrb r1, [r1] */
    w[p++] = 0xe1833001u;           /* orr r3, r3, r1 */
    w[p++] = 0xe3540001u;           /* cmp r4, #1 (0=declined, 2=stateful) */
    BR(0x1, L_CHECK_R4);            /* bne L_CHECK_R4 */
    w[p++] = 0xe3530000u;           /* cmp r3, #0 */
    w[p++] = 0x13a04000u;           /* movne r4, #0 */
    LABEL(L_CHECK_R4);
    LDRL(0, area);
    w[p++] = 0xe5901040u;           /* ldr r1, [r0, #64] */
    w[p++] = 0xe3540000u;           /* cmp r4, #0 */
    BR(0x0, L_BAIL);
    /* done: the registers after the access */
    w[p++] = 0xe12cf001u;           /* msr apsr_nzcvqg, r1 */
    LDRL(0, area2);
    w[p++] = 0xe590d034u;           /* ldr sp, [r0, #52] */
    w[p++] = 0xe590e038u;           /* ldr lr, [r0, #56] */
    w[p++] = 0xe8901fffu;           /* ldm r0, {r0-r12} */
    LDRL(15, ret);
    /* the veneer, with the registers as they were */
    LABEL(L_BAIL);
    w[p++] = 0xe12cf001u;           /* msr apsr_nzcvqg, r1 */
    w[p++] = 0xe590d034u;           /* ldr sp, [r0, #52] */
    w[p++] = 0xe590e038u;           /* ldr lr, [r0, #56] */
    w[p++] = 0xe2800004u;           /* add r0, r0, #4 */
    w[p++] = 0xe8901ffeu;           /* ldm r0, {r1-r12} */
    LDRL(0, p_pg);
    w[p++] = 0xe580c000u;           /* str ip, [r0] (as the veneer) */
    LDRL(0, area);
    w[p++] = 0xe5900000u;           /* ldr r0, [r0] */
    LDRL(15, vent);
#undef LIT
#undef LDRL
#undef STRL
#undef BR
#undef LABEL
    if (!(p + nd <= ARRAY_SIZE(w) && nd <= ARRAY_SIZE(d) &&
          nf <= ARRAY_SIZE(fix) && nb <= ARRAY_SIZE(br))) {
        error_report("nrun: light stub too big: code %d lit %d", p, nd);
        abort();
    }
    for (int i = 0; i < nf; i++) {
        w[fix[i].ci] |= (uint32_t)((p + fix[i].di - fix[i].ci - 2) * 4);
    }
    for (int i = 0; i < nb; i++) {
        w[br[i].ci] |= (uint32_t)(lab[br[i].lab] - br[i].ci - 2) & 0xffffffu;
    }
    for (int i = 0; i < nd; i++) {
        w[p + i] = d[i];
    }
    f = f_alloc((p + nd) * 4);
    memcpy((void *)f, w, (p + nd) * 4);
    nr_flush(f, (p + nd) * 4);
    return f;
}

static uint32_t g_alloc(unsigned bytes)
{
    uint32_t a = nr.g_next;

    nr.g_next = (a + bytes + 3) & ~3u;
    g_assert(nr.g_next <= G_BASE + G_SIZE);
    return a;
}

static inline bool in_iram(uint32_t a)
{
    return a - IRAM_BASE < IRAM_SIZE;
}

/* room for code that branches to and from guest code at addr */
static uint32_t g_alloc_near(uint32_t addr, unsigned bytes)
{
    uint32_t a;

    if (!in_iram(addr) && addr - N_BASE >= N_SIZE) {
        return g_alloc(bytes);
    }
    a = nr.n_next;
    nr.n_next = (a + bytes + 3) & ~3u;
    g_assert(nr.n_next <= N_BASE + N_SIZE);
    return a;
}

/* Branch target for a b.w (thumb) or b (ARM) at from that should reach
 * to: to itself when in range, else a stub near IRAM that jumps there
 * (to_thumb: to is Thumb code). Only branches from IRAM go far. */
static uint32_t reach(uint32_t from, uint32_t to, bool from_thumb, bool to_thumb)
{
    uint32_t off = to - (from + (from_thumb ? 4 : 8)), st;

    if (from_thumb ? off + 0x01000000u < 0x02000000u
                   : off + 0x02000000u < 0x04000000u) {
        return to;
    }
    g_assert(in_iram(from) || from - N_BASE < N_SIZE);
    st = g_alloc_near(from, 8);
    if (from_thumb) {
        *(uint32_t *)st = 0xf000f8dfu;          /* ldr.w pc, [pc, #0] */
    } else {
        *(uint32_t *)st = 0xe51ff004u;          /* ldr pc, [pc, #-4] */
    }
    *(uint32_t *)(st + 4) = to | (to_thumb ? 1 : 0);
    nr_flush(st, 8);
    return st;
}

static void nr_apply(NrSite *s)
{
    memcpy((void *)s->patch_addr, s->patch, s->patch_len);
    nr_flush(s->patch_addr, s->patch_len);
    s->patched = 1;
}

/* relocated copies of guest instructions: where each one came from, so a
 * fault in the copy can be replayed by TCG on the original */
static struct { uint32_t g, orig; } g_map[2048];
static int g_map_n;

static void g_map_add(uint32_t g, uint32_t orig)
{
    if (g_map_n < ARRAY_SIZE(g_map)) {
        g_map[g_map_n].g = g;
        g_map[g_map_n++].orig = orig;
    }
}

static uint32_t g_map_orig(uint32_t pc)
{
    for (int i = 0; i < g_map_n; i++) {
        if (g_map[i].g == pc) {
            return g_map[i].orig;
        }
    }
    return 0;
}

/* relocated copies [next insn][b.w back]: where each one branches back to.
 * A 16-bit site right there (the timer acknowledge `ldr r0,[r4]; orr.w;
 * str r0,[r4]` at 0x08000b80: the ldr's patch took the orr.w, so the str
 * has no neighbour left) can be reached from that b.w instead. */
static struct { uint32_t to, at; } g_back[1024];
static int g_back_n;

static void g_back_add(uint32_t to, uint32_t at)
{
    if (g_back_n < ARRAY_SIZE(g_back)) {
        g_back[g_back_n].to = to;
        g_back[g_back_n++].at = at;
    }
}

static uint32_t g_back_at(uint32_t to)
{
    for (int i = 0; i < g_back_n; i++) {
        if (g_back[i].to == to) {
            return g_back[i].at;
        }
    }
    return 0;
}

static void nr_unpatch(NrSite *s)
{
    if (s->patched) {
        memcpy((void *)s->patch_addr, s->saved, s->patch_len);
        nr_flush(s->patch_addr, s->patch_len);
        s->patched = 0;
    }
}

static void nr_commit(NrSite *s, int tier)
{
    memcpy(s->saved, (void *)s->patch_addr, s->patch_len);
    s->tier = tier;
    for (unsigned i = 0; i < s->patch_len; i += 2) {
        if (i) {
            unsigned h = hash_fn(s->patch_addr + i) & 4095;
            nr_interior[h >> 5] |= 1u << (h & 31);
        }
        hash_put(nr.hash_occ, s->patch_addr + i,
                 (int32_t)((s - nr.sites) | ((i / 2) << 16)));
    }
    nr_apply(s);
}

/* trap encoding that keeps the svc number where the guest handler reads it */
static void nr_patch_trap(NrSite *s)
{
    s->patch_addr = s->addr;
    s->resume_pc = s->addr + s->len;
    if (s->thumb) {
        uint16_t udf = 0xde00 | (s->len == 2 ? (s->enc & 0xff) : 0);
        s->patch_len = 2;
        memcpy(s->patch, &udf, 2);
    } else {
        uint32_t w = 0xff000000u | (s->enc & 0x00ffffffu);
        s->patch_len = 4;
        memcpy(s->patch, &w, 4);
    }
    nr_commit(s, TIER_S);
}

/* svc return landing pad: the original instruction (the guest handler
 * reads the number from [lr - 2] / [lr - 4]) followed by a branch back */
static uint32_t nr_svc_pad(NrSite *s, uint32_t back, uint32_t reloc,
                           unsigned reloc_len)
{
    uint32_t g, q;

    if (!s->thumb) {
        g = g_alloc_near(back, 8);
        memcpy((void *)g, &s->enc, 4);
        *(uint32_t *)(g + 4) = enc_arm_b(g + 4, back, 0xe);
        nr_flush(g, 8);
        return g + 4;
    }
    g = g_alloc_near(back, 16);
    *(uint16_t *)(g + 2) = s->enc;
    q = g + 4;
    if (reloc_len == 4) {
        *(uint16_t *)q = reloc >> 16;
        *(uint16_t *)(q + 2) = reloc;
    } else if (reloc_len == 2) {
        *(uint16_t *)q = reloc;
    }
    q += reloc_len;
    put_thumb_bw((uint8_t *)q, q, back);
    nr_flush(g, 16);
    return g + 4;
}

/* Thumb 32-bit instruction that can run unchanged at another address */
static bool t32_relocatable(unsigned hw1, unsigned hw2)
{
    if (hw1 >= 0xf000 && hw1 < 0xf800) {
        if (hw2 & 0x8000) {
            return false;                   /* branches, msr/mrs, misc */
        }
        return (hw1 & 0xfbff) != 0xf20f && (hw1 & 0xfbff) != 0xf2af; /* adr */
    }
    if (hw1 >= 0xea00 && hw1 < 0xec00) {
        return (hw2 & 0xf) != 15;
    }
    if (hw1 >= 0xf800 && hw1 < 0xfa00) {
        return (hw1 & 0xf) != 15 && (hw2 >> 12) != 15;
    }
    if (hw1 >= 0xfa00 && hw1 < 0xfc00) {
        return true;
    }
    if ((hw1 & 0xfe40) == 0xe840 && (hw1 & 0x0120)) {
        return (hw1 & 0xf) != 15;           /* ldrd / strd */
    }
    if (hw1 == 0xe92d) {
        return true;                        /* push */
    }
    if (hw1 == 0xe8bd) {
        return !(hw2 & 0x8000);             /* pop without pc */
    }
    if ((hw1 & 0xff00) == 0xed00 || (hw1 & 0xff00) == 0xec00) {
        return (hw1 & 0xf) != 15 && (hw2 & 0x0e00) == 0x0a00;  /* VFP mem */
    }
    if ((hw1 & 0xff00) == 0xee00) {
        return (hw2 & 0x0e00) == 0x0a00 && !(hw2 & 0x10);      /* VFP dp */
    }
    return false;
}

/* Replace a site by a branch to its veneer. Returns false if that is not
 * possible (16-bit Thumb instruction without a mergeable neighbour). */
/* a neighbour that can go with a site: not a site itself, or one that is a
 * 16-bit device access and has not got a patch yet. They trap one after the
 * other, so each is known before the first of them gets its patch. */
static bool nr_goes_along(uint32_t a)
{
    NrSite *q = site_at(a);

    return !q || (q->tier == TIER_NONE && q->kind == K_MEM && q->thumb &&
                  q->len == 2 && q->src == 'd' && !q->patched && !q->pending &&
                  t16_is_memop(q->enc));
}

/* Does a veneer or a copy go on at a? Then a must not become the second half
 * of a branch: `str.w; str; str` of a device got the first two into one veneer,
 * which goes on at the third, and then the third took the second along. */
static bool nr_goes_on_at(uint32_t a)
{
    for (int i = 0; i < nr.nsites; i++) {
        if (nr.sites[i].tier == TIER_D && (nr.sites[i].resume_pc & ~1u) == a) {
            nr.st.apart++;
            return true;
        }
    }
    if (g_back_at(a)) {
        nr.st.apart++;
        return true;
    }
    return false;
}

/* For the statistics: veneers and copies that go on inside another patch.
 * There must be none. */
static unsigned nr_astray(uint32_t *first)
{
    unsigned n = 0;

    for (int i = 0; i < nr.nsites + g_back_n; i++) {
        const NrSite *s = i < nr.nsites ? &nr.sites[i] : NULL;
        uint32_t to = s ? s->resume_pc & ~1u : g_back[i - nr.nsites].to;
        NrSite *q = s && s->tier != TIER_D ? NULL : occ_at(to);

        if (q && q->patched && q->patch_addr != to && !n++) {
            *first = to;
        }
    }
    return n;
}

static void nr_goes_with(uint32_t a)
{
    NrSite *q = site_at(a);

    if (q) {
        q->nopatch = 1;
    }
}

static bool nr_patch_direct(NrSite *s)
{
    int idx = s - nr.sites;
    uint32_t v;
    bool known;

    if (in_g(s->addr) || !in_exec(s->addr) ||
        (nr.iram_mmio_signal && s->kind == K_MEM && in_iram(s->addr))) {
        return false;
    }
    if (!s->thumb) {
        uint32_t w;

        if (occ_at(s->addr) || occ_at(s->addr + 2)) {
            return false;
        }
        uint32_t f = nr_make_fast_stub(s);
        if (!f) {
            s->vidx = nr_make_veneer(idx);
            v = veneer_addr(s->vidx);
        } else {
            v = f - 4;
        }
        s->patch_addr = s->addr;
        s->patch_len = 4;
        /* 0xf is the unconditional space (cps): b<nv> would be blx */
        w = enc_arm_b(s->addr, reach(s->addr, v + 4, false, false),
                      (s->enc >> 28) == 0xf ? 0xe : s->enc >> 28);
        memcpy(s->patch, &w, 4);
        s->resume_pc = s->addr + 4;
        if (s->kind == K_SVC && !s->ret_lr) {     /* the stub may have */
            s->ret_lr = nr_svc_pad(s, s->addr + 4, 0, 0);
        }
        nr_commit(s, TIER_D);
        return true;
    }
    if (s->len == 4) {
        if (occ_at(s->addr) || occ_at(s->addr + 2) ||
            (hint_bit(nr.hint_start, s->addr) && in_it_block(s->addr))) {
            return false;
        }
        uint32_t f = nr_make_fast_stub(s);
        if (!f) {
            s->vidx = nr_make_veneer(idx);
            v = veneer_addr(s->vidx);
        } else {
            v = f;
        }
        s->patch_addr = s->addr;
        s->patch_len = 4;
        put_thumb_bw(s->patch, s->addr, reach(s->addr, v, true, true));
        s->resume_pc = (s->addr + 4) | 1;
        nr_commit(s, TIER_D);
        return true;
    }
    /* 16-bit Thumb: borrow a neighbour to make room for a 4-byte branch.
     * The neighbour runs from a copy (or, a 16-bit load/store, in C). */
    if (s->src == 's' || occ_at(s->addr) || getenv("NANO7_NRUN_NOMERGE")) {
        return false;
    }
    known = hint_bit(nr.hint_start, s->addr);
    if (known ? in_it_block(s->addr) : s->src != 'd') {
        return false;       /* 'd' sites outside the trace: not in an IT
                             * block (checked when they trapped) */
    }
    if (s->kind == K_MEM && t16_is_memop(s->enc)) {
        /* right after a 32-bit device access that already branches to its
         * veneer (a polling loop of device reads): that veneer does this
         * one too. The instruction stays, for jumps straight to it. */
        NrSite *q = site_at(s->addr - 4);

        if (q && q->thumb && q->len == 4 && q->kind == K_MEM &&
            q->tier == TIER_D && q->patch_addr == q->addr && !q->post_mem &&
            !q->pre_mem && q->resume_pc == ((q->addr + 4) | 1)) {
            q->post_mem = 1;
            q->post_enc = s->enc;
            q->resume_pc = (s->addr + 2) | 1;
            if (q->fr_done) {           /* its stub was made without this */
                nr_stub_off(q);
                q->fr_done = q->fr_tries = 0;
            }
            s->nopatch = 1;
            return true;
        }
    }
    {
        uint32_t a = s->addr, n = a + 2, p = 0, g, target;
        unsigned hn = rd16(n), hn2 = rd16(n + 2), hp = 0, hp2 = 0;
        unsigned plen = 0, nlen = hn >= 0xe800 ? 4 : 2;
        bool prev_ok = false, prev_lit = false, next_ok;

        if (!known) {
            /* instruction boundaries before the site are unknown */
        } else if (hint_bit(nr.hint_start, a - 2) && rd16(a - 2) < 0xe800) {
            p = a - 2;
            plen = 2;
            hp = rd16(p);
        } else if (hint_bit(nr.hint_start, a - 4) && rd16(a - 4) >= 0xe800) {
            p = a - 4;
            plen = 4;
            hp = rd16(p);
            hp2 = rd16(p + 2);
        }
        if (plen && in_exec(p) && !hint_bit(nr.hint_target, a) &&
            !in_it_block(p) && nr_goes_along(p) && !occ_at(p) &&
            !occ_at(p + 2) && (plen == 4 || !nr_goes_on_at(a))) {
            prev_ok = plen == 2 ? (t16_is_memop(hp) || t16_relocatable(hp))
                                : t32_relocatable(hp, hp2);
            if (!prev_ok && plen == 2 && nr.nano6 && s->src == 'd' &&
                (hp >> 11) == 9) {
                uint32_t la = ((p + 4) & ~3u) + (hp & 0xffu) * 4;
                if (in_exec(la) && in_exec(la + 3)) {
                    prev_ok = true;
                    prev_lit = true;
                }
            }
        }
        bool n_free = in_exec(n + 4) &&
                      (hint_bit(nr.hint_start, n) || !known) &&
                      !hint_bit(nr.hint_target, n) && nr_goes_along(n) &&
                      !occ_at(n) && !nr_goes_on_at(n);
        /* a 16-bit branch after the site: rebuilt with b.w in the copy */
        bool n_b = (hn & 0xf800) == 0xe000;                    /* b.n */
        bool n_bcond = (hn & 0xf000) == 0xd000 && (hn & 0x0f00) < 0x0e00;
        bool n_cb = (hn & 0xf500) == 0xb100;                   /* cbz/cbnz */
        /* pop {.., pc}: not for the listed ones, saved states know what they
         * have in G_BASE */
        bool n_bx = ((hn & 0xff87) == 0x4700 && ((hn >> 3) & 15) != 15) ||
                    ((hn & 0xff00) == 0xbd00 && s->src == 'd');

        bool next_lit = false;
        next_ok = n_free &&
                  (nlen == 2 ? (t16_is_memop(hn) || t16_relocatable(hn))
                             : t32_relocatable(hn, hn2));
        if (!next_ok && n_free && nlen == 2 && nr.nano6 && s->src == 'd' &&
            (hn >> 11) == 9) {
            uint32_t la = ((n + 4) & ~3u) + (hn & 0xffu) * 4;
            if (in_exec(la) && in_exec(la + 3)) {
                next_ok = true;
                next_lit = true;
            }
        }
        if (!prev_ok && !next_ok && n_free && (n_b || n_bcond || n_cb || n_bx)) {
            s->vidx = nr_make_veneer(idx);
            v = veneer_addr(s->vidx);
            s->patch_addr = a;
            s->patch_len = 4;
            put_thumb_bw(s->patch, a, reach(a, v, true, true));
            g = g_alloc_near(a, 12);
            if (n_b) {                  /* [b.w target] */
                put_thumb_bw((uint8_t *)g, g,
                             n + 4 + (uint32_t)(((int32_t)(hn << 21)) >> 20));
            } else if (n_bcond) {       /* [b<!cond> L][b.w target] L:[b.w back] */
                uint32_t t = n + 4 + (uint32_t)(((int32_t)(hn << 24)) >> 23);
                *(uint16_t *)g = ((hn & 0x0f00) ^ 0x0100) | 0xd001;
                put_thumb_bw((uint8_t *)g + 2, g + 2, t);
                put_thumb_bw((uint8_t *)g + 6, g + 6, n + 2);
            } else if (n_cb) {          /* [cb<!z> rn, L][b.w target] L:[b.w back] */
                uint32_t t = n + 4 + (((hn >> 9) & 1) << 6) + (((hn >> 3) & 31) << 1);
                *(uint16_t *)g = ((hn & 0x0800) ? 0xb100 : 0xb900) | (1 << 3) |
                                 (hn & 7);
                put_thumb_bw((uint8_t *)g + 2, g + 2, t);
                put_thumb_bw((uint8_t *)g + 6, g + 6, n + 2);
            } else {                    /* [bx rm], [pop {.., pc}] */
                *(uint16_t *)g = hn;
                *(uint16_t *)(g + 2) = 0xbf00;
            }
            nr_flush(g, 12);
            g_map_add(g, n);
            s->resume_pc = g | 1;
            nr_commit(s, TIER_D);
            return true;
        }
        if (prev_ok) {
            s->vidx = nr_make_veneer(idx);
            v = veneer_addr(s->vidx);
            target = v;
            if (plen == 2 && t16_is_memop(hp)) {
                s->pre_mem = 1;
                s->pre_enc = hp;
                nr_goes_with(p);
            } else if (prev_lit) {
                uint32_t la = ((p + 4) & ~3u) + (hp & 0xffu) * 4;
                g = g_alloc_near(p, 12);        /* [ldr rd,[pc,#4]][b.w v][nop][lit] */
                *(uint16_t *)g = (hp & 0xff00u) | 1u;
                put_thumb_bw((uint8_t *)g + 2, g + 2,
                             reach(g + 2, v, true, true));
                *(uint16_t *)(g + 6) = 0xbf00u;
                *(uint32_t *)(g + 8) = rd32(la);
                nr_flush(g, 12);
                g_map_add(g, p);
                target = g;
            } else {
                g = g_alloc_near(p, 8);         /* [prev][b.w veneer] */
                *(uint16_t *)g = hp;
                if (plen == 4) {
                    *(uint16_t *)(g + 2) = hp2;
                }
                put_thumb_bw((uint8_t *)g + plen, g + plen,
                             reach(g + plen, v, true, true));
                nr_flush(g, 8);
                g_map_add(g, p);
                target = g;
            }
            /* a 4-byte neighbour gives the room by itself: the site's own
             * halfword stays, in case something jumps straight to it */
            s->patch_addr = p;
            s->patch_len = 4;
            put_thumb_bw(s->patch, p, reach(p, target, true, true));
            s->resume_pc = (a + 2) | 1;
            if (s->kind == K_SVC) {
                s->ret_lr = nr_svc_pad(s, a + 2, 0, 0);
            }
            nr_commit(s, TIER_D);
            return true;
        }
        if (next_ok) {
            s->vidx = nr_make_veneer(idx);
            v = veneer_addr(s->vidx);
            s->patch_addr = a;
            s->patch_len = 4;
            put_thumb_bw(s->patch, a, reach(a, v, true, true));
            if (s->kind == K_SVC) {
                s->ret_lr = nr_svc_pad(s, n + nlen,
                                       nlen == 4 ? (hn << 16) | hn2 : hn, nlen);
                s->resume_pc = s->ret_lr | 1;
            } else if (nlen == 2 && t16_is_memop(hn)) {
                s->post_mem = 1;
                s->post_enc = hn;
                nr_goes_with(n);
                s->resume_pc = (a + 4) | 1;
            } else if (next_lit) {
                uint32_t la = ((n + 4) & ~3u) + (hn & 0xffu) * 4;
                g = g_alloc_near(n, 12);        /* [ldr rd,[pc,#4]][b.w back][nop][lit] */
                *(uint16_t *)g = (hn & 0xff00u) | 1u;
                put_thumb_bw((uint8_t *)g + 2, g + 2,
                             reach(g + 2, n + 2, true, true));
                *(uint16_t *)(g + 6) = 0xbf00u;
                *(uint32_t *)(g + 8) = rd32(la);
                nr_flush(g, 12);
                g_map_add(g, n);
                g_back_add(n + 2, g + 2);
                s->resume_pc = g | 1;
            } else {
                g = g_alloc_near(n, 8);         /* [next][b.w back] */
                *(uint16_t *)g = hn;
                if (nlen == 4) {
                    *(uint16_t *)(g + 2) = hn2;
                }
                put_thumb_bw((uint8_t *)g + nlen, g + nlen, n + nlen);
                nr_flush(g, 8);
                g_map_add(g, n);
                g_back_add(n + nlen, g + nlen);
                s->resume_pc = g | 1;
            }
            nr_commit(s, TIER_D);
            return true;
        }
        /* reached through a neighbour site's relocated copy: point the
         * copy's branch back at this site's veneer. The instruction itself
         * stays (a jump straight to it still traps). */
        uint32_t at = g_back_at(a);
        if (at && !nr.nofuse && s->kind == K_MEM) {
            s->vidx = nr_make_veneer(idx);
            v = veneer_addr(s->vidx);
            put_thumb_bw((uint8_t *)at, at, reach(at, v, true, true));
            nr_flush(at, 4);
            s->resume_pc = (a + 2) | 1;
            s->nopatch = 1;
            nr.st.fused++;
            return true;
        }
    }
    return false;
}

static NrSite *nr_new_site(uint32_t addr, unsigned len, bool thumb,
                           uint32_t enc, int src)
{
    NrSite *s;

    if (nr.nsites >= MAX_SITES) {
        return NULL;
    }
    s = &nr.sites[nr.nsites];
    memset(s, 0, sizeof(*s));
    s->addr = addr;
    s->len = len;
    s->thumb = thumb;
    s->enc = enc;
    s->src = src;
    s->kind = classify(enc, thumb, len);
    s->resume_pc = (addr + len) | thumb;
    hash_put(nr.hash_site, addr, nr.nsites);
    nr.nsites++;
    return s;
}

/*
 * A 16-bit device access without a neighbour to borrow (a branch target
 * before it and after it) went through the kernel every time, ~100 us. Its
 * two bytes have room for a b.n, which reaches 2 KB: to a slot with the b.w
 * to its veneer. The slot is the second half of a straight run of three
 * instructions, 16-bit, 32-bit and one more, that runs from a copy:
 *     p: b.w copy    p+4: b.w veneer        copy: the three, b.w back
 * A thread may still come back to one of the three: p+2 and p+6 follow the
 * first half of a b.w, by which the eret stub leaves them to nr_prepare; at
 * p+4 there is no instruction. On the site's own page, which is held as a
 * whole while code on it is still to come. Nothing that touches a device:
 * ALU and stack instructions. NANO7_NRUN_NOISLE=1: none.
 */
static bool isle_ok(uint32_t a, bool wide, bool target_ok)
{
    unsigned hw = rd16(a), hw2 = rd16(a + 2);

    if (!hint_bit(nr.hint_start, a) || in_it_block(a) || site_at(a) || occ_at(a) ||
        occ_at(a + 2) || (!target_ok && hint_bit(nr.hint_target, a))) {
        return false;
    }
    if (!wide) {
        return t16_relocatable(hw) && !t16_is_memop(hw);
    }
    return ((hw >= 0xf000 && hw < 0xf800) || (hw >= 0xea00 && hw < 0xec00) ||
            (hw >= 0xfa00 && hw < 0xfc00)) && t32_relocatable(hw, hw2);
}

/* Are the words around p ARM code? Most of those are "always" (0xe.......),
 * against 4 of 17 at most around the runs used so far. The hints say what is
 * Thumb, but they had an ARM function wrong once: the island in it skipped
 * two calls, and the OS did not wake from standby. */
static bool arm_like(uint32_t p)
{
    unsigned n = 0;

    for (uint32_t a = (p & ~3u) - 32; a <= (p & ~3u) + 32; a += 4) {
        n += in_exec(a) && rd32(a) >> 28 == 0xe;
    }
    return n >= 8;
}

static uint32_t read_enc(uint32_t addr, bool thumb, unsigned *len);

static bool nr_patch_isle(NrSite *s)
{
    uint32_t a = s->addr, pg = a & ~0xfffu, best = 0, g, v;
    int bestd = INT_MAX, d;
    unsigned n;
    uint16_t bn;

    if (!s->thumb || s->len != 2 || s->kind != K_MEM || in_g(a) ||
        !in_exec(a) || occ_at(a) || !hint_bit(nr.hint_start, a) ||
        in_it_block(a) || nr.nsites + 2 > MAX_SITES ||
        getenv("NANO7_NRUN_NOISLE")) {
        return false;
    }
    for (uint32_t p = pg; p + 10 <= pg + 0x1000; p += 2) {
        d = (int)(p + 4 - (a + 4));             /* the b.n's offset */
        if (d < -2048 || d > 2046 || ABS(d) >= bestd || p + 10 - a < 12 ||
            !in_exec(p) || !in_exec(p + 9) ||
            rd16(p) >= 0xe800 || rd16(p + 2) < 0xe800 ||
            !isle_ok(p, false, true) || !isle_ok(p + 2, true, false) ||
            !isle_ok(p + 6, rd16(p + 6) >= 0xe800, false) || arm_like(p)) {
            continue;
        }
        best = p;
        bestd = ABS(d);
    }
    if (!best) {
        return false;
    }
    n = rd16(best + 6) >= 0xe800 ? 10 : 8;
    g = g_alloc_near(best, 16);
    memcpy((void *)g, (void *)best, n);
    put_thumb_bw((uint8_t *)g + n, g + n, reach(g + n, best + n, true, true));
    nr_flush(g, 16);
    g_map_add(g, best);
    g_map_add(g + 2, best + 2);
    g_map_add(g + 6, best + 6);
    s->vidx = nr_make_veneer(s - nr.sites);
    v = veneer_addr(s->vidx);
    for (unsigned i = 0; i < 8; i += 4) {
        unsigned len;
        NrSite *q = nr_new_site(best + i, 2, true,
                                read_enc(best + i, true, &len), 'i');

        q->kind = K_ISLE;
        q->nopatch = 1;
        q->patch_addr = best + i;
        q->patch_len = 4;
        q->resume_pc = g + i;
        q->post_enc = i ? s - nr.sites + 1 : 0;
        put_thumb_bw(q->patch, best + i, reach(best + i, i ? v : g, true, true));
        nr_commit(q, TIER_D);
    }
    bn = 0xe000 | ((uint32_t)(best + 4 - (a + 4)) >> 1 & 0x7ff);
    s->patch_addr = a;
    s->patch_len = 2;
    memcpy(s->patch, &bn, 2);
    s->resume_pc = (a + 2) | 1;
    nr_commit(s, TIER_D);
    nr.st.isles++;
    NRLOG("island: site 0x%08x by way of 0x%08x (the run at 0x%08x in 0x%08x)",
          a, best + 4, best, g);
    return true;
}

/*
 * The DRAM mirror. RetailOS maps DRAM a second time, uncached, at VA
 * 0x88000000, and its software painters (0x08586c60, 0x08587a70, 0x085d1a80,
 * ...) blend into the frame buffer through it, a byte at a time: eight
 * accesses per pixel. The host cannot map that address (iOS 5 ends user
 * space at 0x80000000), so each was a light call, 2-4 us: one icon drawn
 * that way held a page flick up for 250-400 ms. The memory behind both
 * addresses is the same, and nothing here has a cache of its own to miss
 * it, so the stub clears bit 31 of the address and does the access itself.
 * An address that is not DRAM either way goes on to the light stub; after a
 * first access of two, to a copy of the second one.
 * NANO7_NRUN_ALIAS_SLOW=1: light calls, as before.
 */
typedef struct NrAcc {
    bool load, sign, wb;
    uint8_t size, rt, rn, sh;   /* size 0: ldm / stm of list */
    int8_t rm;                  /* rm << sh; -1: ofs */
    uint16_t list;
    int32_t ofs, wbofs;         /* from rn: the address, the new rn */
} NrAcc;

static bool nr_acc_decode(uint32_t enc, bool thumb, unsigned len, NrAcc *a)
{
    static const uint32_t zero[16];
    NrMemOp m;

    if (!memop_decode(enc, thumb, len, zero, 0, &m) || m.size == 8 ||
        m.rn == 15 || (m.size && m.rt == 15)) {
        return false;
    }
    *a = (NrAcc){ .load = m.load, .sign = m.sign, .wb = m.wb, .size = m.size,
                  .rt = m.rt, .rn = m.rn, .rm = -1, .list = m.list,
                  .ofs = m.ea, .wbofs = m.wbval };
    if (thumb && len == 2 && enc >> 12 == 5) {
        a->rm = (enc >> 6) & 7;
    } else if (thumb && len == 4 && (enc & 0xfe800fc0u) == 0xf8000000u) {
        a->rm = enc & 15;
        a->sh = (enc >> 4) & 3;
    } else if (!thumb && ((enc & 0x0e000000u) == 0x06000000u ||
                          (enc & 0x0e400090u) == 0x00000090u)) {
        return false;           /* ARM, register offset */
    }
    return true;
}

static uint32_t nr_make_alias_stub(NrSite *s, uint32_t bail)
{
    static int slow = -1, count;
    struct { uint32_t enc, pc; unsigned len; NrAcc a; } op[3];
    uint32_t w[128], d[16], f, used = 0;
    struct { int ci, di; } fix[40];
    struct { int ci, lab; } br[8];
    int lab[4], p = 0, nf = 0, nd = 0, nb = 0, n = 0, ra, rb;

    if (slow < 0) {
        const char *e = getenv("NANO7_NRUN_ALIAS_SLOW");
        slow = e && e[0] == '1';
        count = getenv("NANO7_NRUN_PROF") != NULL;
    }
    if (slow || !nr_mirror_ok) {
        return 0;
    }
    if (s->pre_mem) {
        op[n].enc = s->pre_enc, op[n].pc = s->patch_addr, op[n++].len = 2;
    }
    op[n].enc = s->enc, op[n].pc = s->addr, op[n++].len = s->len;
    if (s->post_mem) {
        op[n].enc = s->post_enc, op[n].pc = s->addr + s->len, op[n++].len = 2;
    }
    for (int i = 0; i < n; i++) {
        NrAcc *a = &op[i].a;

        if (!nr_acc_decode(op[i].enc, s->thumb, op[i].len, a)) {
            return 0;
        }
        used |= 1u << a->rn | 1u << a->rt | a->list | (a->rm >= 0) << (a->rm & 15);
    }
    ra = ctz32(~used);
    rb = ctz32(~used & ~(1u << ra));
    if (rb > 12) {
        return 0;
    }

#define LIT(x) (d[nd] = (x), nd++)
#define LDRL(r, di) (fix[nf++] = (typeof(fix[0])){ p, di }, w[p++] = 0xe59f0000u | (r) << 12)
#define STRL(r, di) (fix[nf++] = (typeof(fix[0])){ p, di }, w[p++] = 0xe58f0000u | (r) << 12)
#define BR(cond, l) (br[nb++] = (typeof(br[0])){ p, l }, w[p++] = (uint32_t)(cond) << 28 | 0x0a000000u)
/* rd = rn + v, |v| < 4096 */
#define ADDI(rd, rn, v) do {                                                \
        uint32_t v_ = (v) < 0 ? -(v) : (v);                                 \
        uint32_t c_ = ((v) < 0 ? 0xe2400000u : 0xe2800000u) | (rd) << 12;   \
        w[p++] = c_ | (rn) << 16 | (v_ & 0xff);                             \
        if (v_ >> 8) {                                                      \
            w[p++] = c_ | (rd) << 16 | 0xc00 | v_ >> 8;                     \
        }                                                                   \
    } while (0)
#define LEAVE(di) do {                                                      \
        LDRL(rb, scrf);                                                     \
        w[p++] = 0xe12cf000u | rb;      /* msr apsr_nzcvqg, rb */           \
        LDRL(ra, sv0);                                                      \
        LDRL(rb, sv1);                                                      \
        LDRL(15, di);                                                       \
    } while (0)
    int sv0 = LIT(0), sv1 = LIT(0), scrf = LIT(0);
    int ret = LIT(s->resume_pc), out = LIT(bail);
    int cnt = LIT((uint32_t)&nr.st.alias_stub);

    STRL(ra, sv0);
    STRL(rb, sv1);
    w[p++] = 0xe10f0000u | rb << 12;                    /* mrs rb, apsr */
    STRL(rb, scrf);
    for (int i = 0; i < n; i++) {
        NrAcc *a = &op[i].a;
        uint32_t t = ra << 16 | a->rt << 12;

        if (a->rm >= 0) {               /* add ra, rn, rm, lsl #sh */
            w[p++] = 0xe0800000u | a->rn << 16 | ra << 12 | a->sh << 7 | a->rm;
        } else {
            ADDI(ra, a->rn, a->ofs);
        }
        w[p++] = 0xe3c00102u | ra << 16 | ra << 12;     /* bic ra, #1 << 31 */
        w[p++] = 0xe2400000u | ra << 16 | rb << 12 | enc_imm12(DRAM_BASE);
        /* the last 256 KB stay out: the check then holds for any length */
        w[p++] = 0xe3500000u | rb << 16 | enc_imm12(DRAM_SIZE - 0x40000);
        BR(0x2, i);                                     /* bhs */
        if (!a->size) {
            w[p++] = 0xe3100003u | ra << 16;            /* tst ra, #3 */
            BR(0x1, i);
            w[p++] = (a->load ? 0xe8900000u : 0xe8800000u) | ra << 16 | a->list;
        } else if (a->size == 4 || (a->size == 1 && !a->sign)) {
            w[p++] = 0xe5800000u | (a->size == 1) << 22 | a->load << 20 | t;
        } else {
            w[p++] = 0xe1c00090u | a->load << 20 | t |
                     (a->sign ? (a->size == 1 ? 0x40 : 0x60) : 0x20);
        }
        if (a->wb) {
            ADDI(a->rn, a->rn, a->wbofs);
        }
    }
    if (count) {
        LDRL(ra, cnt);
        w[p++] = 0xe5900000u | ra << 16 | rb << 12;     /* ldr rb, [ra] */
        w[p++] = 0xe2800001u | rb << 16 | rb << 12;     /* add rb, rb, #1 */
        w[p++] = 0xe5800000u | ra << 16 | rb << 12;     /* str rb, [ra] */
    }
    LEAVE(ret);
    for (int i = 0; i < n; i++) {
        int to = out;

        if (i) {                        /* [the accesses left][b.w back] */
            uint32_t g = g_alloc_near(s->addr, 12), q = g;

            for (int k = i; k < n; k++) {
                if (op[k].len == 4) {
                    *(uint16_t *)q = op[k].enc >> 16;
                    *(uint16_t *)(q + 2) = op[k].enc;
                } else {
                    *(uint16_t *)q = op[k].enc;
                }
                g_map_add(q, op[k].pc);
                q += op[k].len;
            }
            put_thumb_bw((uint8_t *)q, q, reach(q, s->resume_pc & ~1u, true, true));
            nr_flush(g, 12);
            to = LIT(g | 1);
        }
        lab[i] = p;
        LEAVE(to);
    }
#undef LIT
#undef LDRL
#undef STRL
#undef BR
#undef ADDI
#undef LEAVE
    if (!(p + nd <= ARRAY_SIZE(w) && nd <= ARRAY_SIZE(d) &&
          nf <= ARRAY_SIZE(fix) && nb <= ARRAY_SIZE(br))) {
        error_report("nrun: mirror stub too big: code %d lit %d", p, nd);
        abort();
    }
    for (int i = 0; i < nf; i++) {
        w[fix[i].ci] |= (uint32_t)((p + fix[i].di - fix[i].ci - 2) * 4);
    }
    for (int i = 0; i < nb; i++) {
        w[br[i].ci] |= (uint32_t)(lab[br[i].lab] - br[i].ci - 2) & 0xffffffu;
    }
    for (int i = 0; i < nd; i++) {
        w[p + i] = d[i];
    }
    f = f_alloc((p + nd) * 4);
    memcpy((void *)f, w, (p + nd) * 4);
    nr_flush(f, (p + nd) * 4);
    return f;
}

/*
 * Registers that only keep their value. The blitter's are nearly all
 * parameters that its model looks at on the kick, the LCD controller's are
 * read back, or used at the next frame: 15 calls into C of 5-7 us for one
 * blit, 34,000 for one screen transition. The stub loads or stores the
 * model's own word (nano7_disp_field, nano7_lcd_field). A neighbour that the
 * site took along, mostly the load of the parameter from RAM, is done there
 * too. All is checked before anything is done: an access that does more (the
 * kick, the interrupt bits), or one to somewhere else, goes on to the veneer.
 * NANO7_NRUN_REGS_SLOW=1: never; NANO7_NRUN_TA_SLOW=1: not the TA stream.
 */
uint32_t *nano7_disp_field(uint32_t off, bool wr);
bool nano7_disp_queue_hook(uint32_t *r);
uint32_t *nano7_lcd_field(uint32_t off, bool wr);
uint32_t *nano7_mbx_field(uint32_t off, bool wr);
uint32_t *nano7_dsim_field(uint32_t off, bool wr);
uint32_t *nano7_bridge_field(uint32_t off, bool wr);
uint32_t *nano7_gpio_field(uint32_t off, bool wr);
uint32_t *nano7_regfile_field(const char *name, uint32_t off, bool wr);
bool nano7_mbx_fifo(uint32_t **words, uint32_t **count, uint32_t *max,
                    uint32_t **sync);

uint32_t *nano6_disp_lcd_field(uint32_t off, bool wr);

static uint32_t *nr_clock_field(uint32_t off, bool wr)
{
    return nr.nano6 ? nano6_clk_field(off, wr)
                    : nano7_regfile_field("clkcon", off, wr);
}

static uint32_t *nr_power_field(uint32_t off, bool wr)
{
    if (off - 0x80 < 0x80) {
        return nano7_gpio_field(off - 0x80, wr);
    }
    return nr.nano6 ? nano6_blk_field(0x39700000u, off, wr)
                    : nano7_regfile_field("vic", off, wr);
}

static uint32_t *nr_lcd_field(uint32_t off, bool wr)
{
    return nr.nano6 ? nano6_disp_lcd_field(off, wr)
                    : nano7_lcd_field(off, wr);
}

static uint32_t *nr_gpio_blk_field(uint32_t off, bool wr)
{
    return nr.nano6 ? nano6_blk_field(0x3cf00000u, off, wr) : NULL;
}

static uint32_t *nr_dsim_field(uint32_t off, bool wr)
{
    return nr.nano6 ? nano6_dsi_field(off, wr) : nano7_dsim_field(off, wr);
}

static struct {
    uint32_t base;
    uint32_t *(*field)(uint32_t off, bool wr);
    uint32_t *tab[2][1024];             /* loads, stores; NULL: not plain */
    bool ready;
} nr_regs[] = {
    { 0x39000000, nano7_disp_field },
    { 0x38900000, nr_lcd_field },
    { 0x3b000000, nano7_mbx_field },
    { 0x3c500000, nr_clock_field },
    { 0x39700000, nr_power_field },
    { 0x3cf00000, nr_gpio_blk_field },
    { 0x3d800000, nr_dsim_field },
    { 0x38300000, nano7_bridge_field },
};
/* the MBX's TA stream (W4), where a scene comes in word by word: 660 of them
 * for one frame of the Clock app's face, 10 us each. The model only puts
 * them behind each other until the doorbell, so the stub does. Two words
 * mean more (0xf0000000 end of list, 0x70000000 barrier): those go to C. */
#define MBX_TA      0x3b800000u
#define MBX_TA_SIZE 0x200000u

static uint32_t nr_make_reg_stub(NrSite *s, CPUARMState *env)
{
    static int slow = -1, count, nofifo;
    static uint32_t *ta_words, *ta_count, *ta_sync, ta_max;
    enum { C_DRAM, C_IRAM, C_DEV, C_TA };
    struct {
        uint32_t enc, pc;
        unsigned len;
        NrAcc a;
        int cls, page, dep, val;
    } op[3];
    uint32_t w[160], d[32], f, used = 0, v = veneer_addr(s->vidx);
    struct { int ci, di; } fix[48];
    int br[16], r[4], sv[4], p = 0, nf = 0, nd = 0, nb = 0, n = 0, dev = 0, ra;
    int nta = 0;

    if (slow < 0) {
        const char *e = getenv("NANO7_NRUN_REGS_SLOW");
        slow = e && e[0] == '1';
        count = getenv("NANO7_NRUN_PROF") != NULL;
        e = getenv("NANO7_NRUN_TA_SLOW");
        nofifo = (e && e[0] == '1') ||
                 !nano7_mbx_fifo(&ta_words, &ta_count, &ta_max, &ta_sync) ||
                 ta_max < 0x100000;
    }
    if (slow) {
        return 0;
    }
    if (s->pre_mem) {
        op[n].enc = s->pre_enc, op[n].pc = s->patch_addr, op[n++].len = 2;
    }
    op[n].enc = s->enc, op[n].pc = s->addr, op[n++].len = s->len;
    if (s->post_mem) {
        op[n].enc = s->post_enc, op[n].pc = s->addr + s->len, op[n++].len = 2;
    }
    for (int i = 0; i < n; i++) {
        NrAcc *a = &op[i].a;
        NrMemOp m;
        uint32_t ea;

        if (!nr_acc_decode(op[i].enc, s->thumb, op[i].len, a) || !a->size ||
            (a->wb && a->rt == a->rn)) {
            return 0;
        }
        op[i].dep = -1;
        for (int j = 0; j < i; j++) {
            NrAcc *b = &op[j].a;

            if ((b->wb && (b->rn == a->rn || b->rn == a->rm)) ||
                (b->load && b->rt == a->rm)) {
                return 0;
            }
            if (b->load && b->rt == a->rn) {    /* it loads the pointer */
                if (op[j].cls == C_DEV || b->size != 4) {
                    return 0;
                }
                op[i].dep = j;
            }
        }
        /* env: after the neighbour before the site, before the site itself */
        memop_decode(op[i].enc, s->thumb, op[i].len, env->regs, op[i].pc, &m);
        ea = op[i].pc < s->addr && a->load && a->rt == a->rn ? DRAM_BASE : m.ea;
        if (ea - DRAM_BASE < DRAM_SIZE) {
            op[i].cls = C_DRAM;
        } else if (in_iram(ea)) {
            op[i].cls = C_IRAM;
        } else if (ea - MBX_TA < MBX_TA_SIZE) {
            if (nofifo || a->load || a->size != 4) {
                return 0;
            }
            op[i].cls = C_TA;
            op[i].val = -1;             /* rt, or what an access before it */
            for (int j = 0; j < i; j++) {               /* loads there */
                NrAcc *b = &op[j].a;

                if (b->wb && b->rn == a->rt) {
                    return 0;
                }
                if (b->load && b->rt == a->rt) {
                    if (b->size != 4 || op[j].cls == C_DEV) {
                        return 0;
                    }
                    op[i].val = j;
                }
            }
            dev++;
        } else {
            int k;

            for (k = 0; k < ARRAY_SIZE(nr_regs); k++) {
                if (nr.nano6 && nr_regs[k].base == 0x38300000) {
                    continue;
                }
                if (ea - nr_regs[k].base < 0x1000) {
                    break;
                }
            }
            if (k == ARRAY_SIZE(nr_regs) || a->size != 4 || (ea & 3)) {
                return 0;
            }
            if (!nr_regs[k].ready) {
                for (unsigned o = 0; o < 0x1000; o += 4) {
                    nr_regs[k].tab[0][o / 4] = nr_regs[k].field(o, false);
                    nr_regs[k].tab[1][o / 4] = nr_regs[k].field(o, true);
                }
                nr_regs[k].ready = true;
            }
            if (!nr_regs[k].tab[!a->load][(ea & 0xfff) / 4]) {
                return 0;
            }
            op[i].cls = C_DEV;
            op[i].page = k;
            dev++;
        }
        used |= 1u << a->rn | 1u << a->rt | (a->rm >= 0) << (a->rm & 15);
    }
    if (!dev) {
        return 0;
    }
    for (int i = 0; i <= n; i++) {              /* a pointer each, one more */
        r[i] = ctz32(~used);
        used |= 1u << r[i];
        if (r[i] > 11) {
            return 0;
        }
    }
    ra = r[n];

#define LIT(x) (d[nd] = (x), nd++)
#define LDRL(r, di) (fix[nf++] = (typeof(fix[0])){ p, di }, w[p++] = 0xe59f0000u | (r) << 12)
#define STRL(r, di) (fix[nf++] = (typeof(fix[0])){ p, di }, w[p++] = 0xe58f0000u | (r) << 12)
#define BAIL(cond) (br[nb++] = p, w[p++] = (uint32_t)(cond) << 28 | 0x0a000000u)
/* rd = rn + v, |v| < 4096 */
#define ADDI(rd, rn, v) do {                                                \
        uint32_t v_ = (v) < 0 ? -(v) : (v);                                 \
        uint32_t c_ = ((v) < 0 ? 0xe2400000u : 0xe2800000u) | (rd) << 12;   \
        w[p++] = c_ | (rn) << 16 | (v_ & 0xff);                             \
        if (v_ >> 8) {                                                      \
            w[p++] = c_ | (rd) << 16 | 0xc00 | v_ >> 8;                     \
        }                                                                   \
    } while (0)
    int scrf = LIT(0), ret = LIT(s->resume_pc), vent = LIT(v + 8);
    int p_pg = LIT(v - (s->vidx & 0xff) * 16);

    for (int i = 0; i <= n; i++) {
        sv[i] = LIT(0);
        STRL(r[i], sv[i]);
    }
    w[p++] = 0xe10f0000u | ra << 12;                    /* mrs ra, apsr */
    STRL(ra, scrf);
    for (int i = 0; i < n; i++) {                       /* where to */
        NrAcc *a = &op[i].a;
        uint32_t q = r[i], b = a->rn;

        if (op[i].dep >= 0) {
            b = q;
            w[p++] = 0xe5900000u | r[op[i].dep] << 16 | q << 12;
        }
        if (a->rm >= 0) {               /* add q, b, rm, lsl #sh */
            w[p++] = 0xe0800000u | b << 16 | q << 12 | a->sh << 7 | a->rm;
        } else {
            ADDI(q, b, a->ofs);
        }
        if (op[i].cls == C_DEV) {
            LDRL(ra, LIT(nr_regs[op[i].page].base));
            w[p++] = 0xe0400000u | q << 16 | q << 12 | ra;  /* sub q, q, ra */
            w[p++] = 0xe3500000u | q << 16 | enc_imm12(0x1000); /* cmp */
            BAIL(0x2);                                      /* hs */
            w[p++] = 0xe3100003u | q << 16;                 /* tst q, #3 */
            BAIL(0x1);                                      /* ne */
            LDRL(ra, LIT((uint32_t)nr_regs[op[i].page].tab[!a->load]));
            w[p++] = 0xe7900000u | ra << 16 | q << 12 | q;  /* ldr q, [ra, q] */
            w[p++] = 0xe3500000u | q << 16;                 /* cmp q, #0 */
            BAIL(0x0);                                      /* eq */
        } else if (op[i].cls == C_TA) {
            uint32_t x = a->rt;

            w[p++] = 0xe2400000u | q << 16 | q << 12 |      /* sub q, q, # */
                     enc_imm12(MBX_TA & 0xff000000u);
            w[p++] = 0xe2400000u | q << 16 | q << 12 |
                     enc_imm12(MBX_TA & 0x00ffffffu);
            w[p++] = 0xe3500000u | q << 16 | enc_imm12(MBX_TA_SIZE);
            BAIL(0x2);                                      /* hs */
            if (op[i].val >= 0) {
                x = ra;
                w[p++] = 0xe5900000u | r[op[i].val] << 16 | ra << 12;
            }
            w[p++] = 0xe3c00102u | x << 16 | ra << 12;      /* bic ra, x, #1<<31 */
            w[p++] = 0xe3500207u | ra << 16;                /* cmp ra, #0x70000000 */
            BAIL(0x0);
            if (!nta++) {               /* room for three */
                LDRL(ra, LIT((uint32_t)ta_count));
                w[p++] = 0xe5900000u | ra << 16 | ra << 12;
                w[p++] = 0xe3500000u | ra << 16 | enc_imm12(0xff000);
                BAIL(0x2);
            }
        } else {                        /* RAM; its last pages stay out */
            bool ir = op[i].cls == C_IRAM;

            w[p++] = 0xe2400000u | q << 16 | ra << 12 |     /* sub ra, q, # */
                     enc_imm12(ir ? IRAM_BASE : DRAM_BASE);
            w[p++] = 0xe3500000u | ra << 16 |               /* cmp ra, # */
                     enc_imm12(ir ? IRAM_SIZE - 0x1000 : DRAM_SIZE - 0x40000);
            BAIL(0x2);
        }
    }
    for (int i = 0; i < n; i++) {                       /* do it */
        NrAcc *a = &op[i].a;
        uint32_t t = (uint32_t)r[i] << 16 | a->rt << 12;

        if (op[i].cls == C_TA) {
            uint32_t q = r[i];

            LDRL(ra, LIT((uint32_t)ta_count));
            w[p++] = 0xe5900000u | ra << 16 | q << 12;      /* ldr q, [ra] */
            w[p++] = 0xe2800001u | q << 16 | q << 12;       /* add q, q, #1 */
            w[p++] = 0xe5800000u | ra << 16 | q << 12;      /* str q, [ra] */
            LDRL(ra, LIT((uint32_t)(ta_words - 1)));
            w[p++] = 0xe7800100u | ra << 16 | a->rt << 12 | q;
                                            /* str rt, [ra, q, lsl #2] */
            LDRL(ra, LIT((uint32_t)ta_sync));
            w[p++] = 0xe3a00000u | q << 12;                 /* mov q, #0 */
            w[p++] = 0xe5800000u | ra << 16 | q << 12;      /* str q, [ra] */
        } else if (a->size == 4 || (a->size == 1 && !a->sign)) {
            w[p++] = 0xe5800000u | (a->size == 1) << 22 | a->load << 20 | t;
        } else {
            w[p++] = 0xe1c00090u | a->load << 20 | t |
                     (a->sign ? (a->size == 1 ? 0x40 : 0x60) : 0x20);
        }
        if (a->wb) {
            ADDI(a->rn, a->rn, a->wbofs);
        }
    }
    if (count) {
        LDRL(ra, LIT((uint32_t)&nr.st.reg_stub));
        w[p++] = 0xe5900000u | ra << 16 | r[0] << 12;   /* ldr r[0], [ra] */
        w[p++] = 0xe2800001u | r[0] << 16 | r[0] << 12; /* add r[0], #1 */
        w[p++] = 0xe5800000u | ra << 16 | r[0] << 12;   /* str r[0], [ra] */
    }
    for (int out = 0; out < 2; out++) {
        if (out) {
            for (int i = 0; i < nb; i++) {
                w[br[i]] |= (uint32_t)(p - br[i] - 2) & 0xffffffu;
            }
            LDRL(ra, p_pg);             /* as the veneer: the guest's ip */
            w[p++] = 0xe580c000u | ra << 16;
        }
        LDRL(ra, scrf);
        w[p++] = 0xe12cf000u | ra;      /* msr apsr_nzcvqg, ra */
        for (int i = 0; i <= n; i++) {
            LDRL(r[i], sv[i]);
        }
        LDRL(15, out ? vent : ret);
    }
#undef LIT
#undef LDRL
#undef STRL
#undef BAIL
#undef ADDI
    if (!(p + nd <= ARRAY_SIZE(w) && nd <= ARRAY_SIZE(d) &&
          nf <= ARRAY_SIZE(fix) && nb <= ARRAY_SIZE(br))) {
        error_report("nrun: register stub too big: code %d lit %d", p, nd);
        abort();
    }
    for (int i = 0; i < nf; i++) {
        w[fix[i].ci] |= (uint32_t)((p + fix[i].di - fix[i].ci - 2) * 4);
    }
    for (int i = 0; i < nd; i++) {
        w[p + i] = d[i];
    }
    f = f_alloc((p + nd) * 4);
    memcpy((void *)f, w, (p + nd) * 4);
    nr_flush(f, (p + nd) * 4);
    return f;
}

/*
 * The OS's I2C driver in one call. The PMU sits on I2C, and the OS reads a
 * PMU register each time one of its threads gets a message (280 times in
 * Done -> home, 1900 times while the Clock app opens). Byte by byte, with
 * the driver's handler run for each, a register took 2.2 ms here (0.2 ms on
 * the nano): 38 device accesses, 5 interrupts, thread switches. The driver
 * has two transfer functions, called with its mutex held:
 *   write 0x22000652, read 0x083ff2a8: (bus, address, length, buffer) -> 0,
 *   or 96 if a byte was not acknowledged or nothing came for 100 ms.
 * Their entry branches to a stub that does the transfer in C
 * (nano7_i2c_xfer: the same slave calls in the same order) and returns to
 * the caller. What the driver leaves behind besides the controller's
 * registers is its record at 0x22003638: state 6 (done), error, the time of
 * the STOP, bytes done, length, buffer. Its two hooks (0x220004a8 before,
 * 0x220004e4 after) switch the controller's clock and interrupt enables on
 * and off again; event 58, which the handler sets for the waiting thread,
 * only makes that thread look at the state.
 * If anything is not as this expects (other code, other hooks, a transfer
 * under way, no such slave), the guest's own function runs instead.
 * NANO7_NRUN_HLE=0: always. NANO7_NRUN_HLE=2 checks this: the guest's own
 * functions run, and what they leave behind is compared with what the one
 * call would have left.
 */
#define HLE_DRV     0x22003638u
#define HLE_CON     0x08a6c744u     /* [bus]: interrupt enables kept off */
#define HLE_NOHOOK  0x08a91b0cu     /* not 0: the driver drops its hooks */
#define HLE_CRC     0x99dca264u
/*
 * The same for the touch controller: 0x083f4ee8(tx, rx, length, port) -> 0,
 * or 81 after 100 ms. Its handler 0x08000fec moves one byte per four device
 * accesses, so a report (a 16-byte query, a 41-byte fetch) took 9 ms of
 * every 20 while a finger was down. It leaves its record at HLE_SPI, turns
 * clock gate 28 on and off again, and asks svc 2 only whether the caller
 * has interrupts enabled (if not, it polls). Port 2 is the touch controller;
 * the codec's ports keep the guest's code.
 */
#define HLE_SPI     0x089180e0u     /* rx, tx pointer; rx, tx bytes left */
#define HLE_SPI_ON  0x0890c550u     /* clock gate 28: 0xff off */
#define HLE_SPI_CRC 0xadb2d70au
#define HLE_N       3               /* functions; then their returns */
/*
 * And the functions that fill memory, mostly GL textures through the DRAM
 * mirror: nano7_fn.h, tested there against the OS's own. The first one is
 * everybody's memclr: only calls for the mirror come here, the stub sends
 * the others on at once. NANO7_NRUN_FN=0: the OS's own code.
 */
#define HLE_FN      (2 * HLE_N)
#define HLE_FN_CRC  0xd2ff66bfu
#define HLE_MEDIA   (HLE_FN + 3)    /* only with NANO7_MEDIA */
/*
 * Two places that say when a TE pulse is of use (lcd_te in nano7_lcd.c).
 * HLE_TE: the end of 0x08405e26(display), "strb.w r0, [r4, #0x770]; pop {r4,
 * pc}", for each picture that is ready; the handler of the TE interrupt sends
 * it when it finds that byte set. HLE_TE + 1: "bl 0x0842b1a0" in the loop of
 * the thread that draws (0x0802d8b4), where it begins to wait for a pulse.
 * NANO7_NRUN_TE=0: pulses at a fixed 60 Hz.
 */
#define HLE_TE      (HLE_MEDIA + NANO7_MEDIA_IDLE)
/*
 * Now Playing's metal knobs mirror a picture that turns with the tilt.
 * HLE_ACC: 0x0840ff98, where a program asks for the tilt (r5 = 1) or no longer
 * does. HLE_GLOSS: 0x0844e764, one pass of the thread that draws the picture
 * with the 3D engine; see nr_gloss. NANO7_NRUN_GLOSS=0: neither.
 */
#define HLE_ACC     (HLE_TE + 2)
#define HLE_GLOSS   (HLE_TE + 3)
/*
 * 0x08484e0c(state, address, page): the 3D engine gets one page of memory.
 * Two registers, a bit that starts it, and a loop with the clock until it is
 * through, which it is at once here: ten accesses, 0.1 ms.  The first photo
 * that is opened needs 1,356 pages.  NANO7_NRUN_FN=0: the OS's own code.
 */
#define HLE_PAGE    (HLE_TE + 4)
/* the OS files a touch and takes it out: nano7_touch_file_hook, .._take_hook */
#define HLE_TOUCH   (HLE_TE + 5)
#define HLE_TAKE    (HLE_TE + 6)
/* 0x08586c00: a picture with alpha over another, fn_over in nano7_fn.h */
#define HLE_OVER    (HLE_TE + 7)
/* the OS has no memory left for a picture: nano7_picmem.c */
#define HLE_PICMEM  (HLE_TE + 8)
/* the OS's queue of drawing operations: nano7_disp_queue_hook */
#define HLE_DISP    (HLE_TE + 9)
/* the OS notes that it is busy, or no longer is: nano7_busy.c.
 * NANO7_NRUN_BUSY=0: the OS's own way */
#define HLE_BUSY    (HLE_TE + 10)
/*
 * Around each picture of a film the OS copies the registers of the H.264
 * decoder to memory and back, 3,648 bytes each way, with its memcpy, a word
 * at a time from the device; and memcpy, once it has met a device, is slow for
 * everything else too.
 * HLE_FILM: 0x08496b20, 0x08496fcc, where the first of three copies begins.
 */
#define HLE_FILM    (HLE_TE + 12)
/* "vstmia r1, {s16, s17}", the one device access with VFP registers: two
 * words of a DMA transfer, for every piece of a film's sound. They are
 * arguments of the function and still on its stack. */
#define HLE_DMA     (HLE_TE + 14)
/* 0x08494ff0: for a slice that is made from two pictures by their distance the
 * OS first clears two tables of 6 x 32 x 32 x 3 words, one store at a time. */
#define HLE_WEIGHTS (HLE_TE + 15)
/* four functions in ARM code with a stub that never calls C, two of them for
 * mutexes: nr_make_arm_stub */
#define HLE_ARM     (HLE_TE + 16)
static struct { uint32_t addr, enc; bool rx; uint32_t copy; } nr_hle[] = {
    { 0x22000652, 0xe92d41f0, false },
    { 0x083ff2a8, 0xe92d41f0, true },
    { 0x083f4ee8, 0xe92d4fff, false },      /* touch */
    { 0x22000718, 0xe8bd81f0, false },      /* their returns: _HLE=2 only */
    { 0x083ff368, 0xe8bd81f0, true },
    { 0x083f4f72, 0xe8bd8ff0, false },
    { 0x0842d76c, 0xb5004613, true },       /* HLE_FN; rx: mirror only */
    { 0x08167ea4, 0xe92d5ffc, false },
    { 0x08167f7a, 0xe92d5ffc, false },
    { 0x0855048c, 0xe92d41f0, false },      /* HLE_MEDIA: nano7_media.h */
    { 0x08550550, 0xe8bd81f0, false },
    { 0x08550694, 0xe92d41f0, false },
    { 0x081ebf78, 0xb5082100, false },
    { 0x08005628, 0x4653aa12, false },
    { 0x08490192, 0xb570460d, false },
    { 0x084901dc, 0xb570460d, false },
    { 0x084901ba, 0xb570460d, false },
    { 0x081d8248, 0xe92d47fc, false },
    { 0x0847de9a, 0x68286a41, false },
    { 0x0849026a, 0xb5104604, false },
    { 0x08265c28, 0xf88540e8, false },
    { 0x082328f8, 0xe92d4ff7, false },
    { 0x08232f44, 0xb5704604, false },
    { 0x080bff42, 0x6b611a08, false },
    { 0x084137a8, 0xe92d41f0, false },      /* files: nano7_share.h */
    { 0x08417e18, 0x69801c40, false },
    { 0x0841cddc, 0xb5382400, false },
    { 0x0841ba42, 0xb5382400, false },
    { 0x0841b09e, 0xb57f460d, false },
    { 0x0840718c, 0xb57f4604, false },
    { 0x08423be0, 0xb5104604, false },
    { 0x0841bb7c, 0xb51c460c, false },
    { 0x0840ad9c, 0xb51c460c, false },
    { 0x083fbf22, 0xb51c460c, false },
    { 0x08049598, 0xb57c460c, false },
    { 0x083fa026, 0xb57c460c, false },
    { 0x08417b94, 0xb570460e, false },
    { 0x08417392, 0xb530b087, false },
    { 0x084178a8, 0xb57f4604, false },
    { 0x08405e32, 0xf8840770, false },      /* HLE_TE */
    { 0x0802d8e2, 0xf3fdfc5d, false },
    { 0x0840ff98, 0xf8460034, false },      /* HLE_ACC */
    { 0x0844e764, 0xe92d4ff0, false },      /* HLE_GLOSS */
    { 0x08484e0c, 0xe92d5ff0, false },      /* HLE_PAGE */
    { NANO7_TOUCH_FILE, NANO7_TOUCH_FILE_OP, false },       /* HLE_TOUCH */
    { NANO7_TOUCH_TAKE, NANO7_TOUCH_TAKE_OP, false },       /* HLE_TAKE */
    { 0x08586c00, 0xe92d4ff0, false },      /* HLE_OVER */
    { NANO7_PICMEM_PLACE, NANO7_PICMEM_OP, false },         /* HLE_PICMEM */
    { 0x081baafe, 0x68a82600, false },      /* HLE_DISP */
    { NANO7_BUSY_BEGIN, NANO7_BUSY_BEGIN_OP, false },       /* HLE_BUSY */
    { NANO7_BUSY_END, NANO7_BUSY_END_OP, false },
    { 0x08496b20, 0x69c14819, false },      /* HLE_FILM */
    { 0x08496fcc, 0x69e04922, false },
    { 0x084d4796, 0xec818a02, false },      /* HLE_DMA */
    { 0x08494ff0, 0xf04f0800, false },      /* HLE_WEIGHTS */
    { 0x0842af54, 0xe92d4010, false },      /* HLE_ARM */
    { 0x0842afc4, 0xe92d4010, false },
    { 0x0842dc10, 0xe92d4010, false },
    { 0x0842d6e0, 0xe3520003, false },
};
static bool nr_hle_cmp;
static uint32_t nr_hle_bad;
static int nr_hle_code[4];          /* I2C, touch, fill, the table of fn_over:
                                     * 1 as expected, -1 not */
static uint32_t nr_hle_done;        /* done, but something came in: on to
                                     * the caller through the veneer */
static uint32_t nr_hle_n, nr_hle_no;

/* a checksum of guest code: its own bytes, not our patches */
static uint32_t nr_code_crc(const uint32_t (*r)[2], int n)
{
    uint8_t b[0x400];
    uint32_t crc = 0;

    for (int k = 0; k < n && r[k][0]; k++) {
        uint32_t len = r[k][1] - r[k][0];

        memcpy(b, (void *)r[k][0], len);
        for (int i = 0; i < nr.nsites; i++) {
            NrSite *s = &nr.sites[i];

            for (unsigned j = 0; s->patched && j < s->patch_len; j++) {
                if (s->patch_addr + j - r[k][0] < len) {
                    b[s->patch_addr + j - r[k][0]] = s->saved[j];
                }
            }
        }
        crc = crc32(crc, b, len);
    }
    return crc;
}

/* the functions, their handler and hooks */
static bool nr_hle_check(int which)
{
    static const uint32_t rr[3][4][2] = { {
        { 0x22000350, 0x22000734 }, { 0x22001214, 0x22001448 },
        { 0x083ff2a8, 0x083ff37c },
    }, {
        { 0x083f4ee8, 0x083f50ec }, { 0x08000fec, 0x080010a4 },
        { 0x080032cc, 0x080032e0 }, { 0x083cd2c0, 0x083cd2f4 },
    }, {
        { 0x0842d76c, 0x0842d7b6 }, { 0x08167ea4, 0x0816804e },
        { 0x083c6d1a, 0x083c6d6c },
    } };
    static const uint32_t good[] = { HLE_CRC, HLE_SPI_CRC, HLE_FN_CRC };
    static const char *const name[] = { "I2C driver", "touch driver", "fill" };
    uint32_t crc = nr_code_crc(rr[which], 4);

    NRLOG("%s code: crc 0x%08x, %s", name[which], crc,
          crc == good[which] ? "done in one call" : "unknown, left alone");
    return crc == good[which];
}

static void *nr_fn_host(uint32_t ea, uint32_t len)
{
    if (nr_mirror_ok && ea - (DRAM_BASE | 0x80000000u) < DRAM_SIZE) {
        ea &= 0x7fffffffu;
    }
    return ea - DRAM_BASE < DRAM_SIZE && len <= DRAM_BASE + DRAM_SIZE - ea ?
           (void *)ea : NULL;
}
#define FN_HOST nr_fn_host
#include "nano7_fn.h"

static int nr_fn_c(int k)
{
    uint32_t sp = nr_lt[13];
    bool ok;

    if (nr_hle_code[2] < 0) {
        ok = false;
    } else if (k == HLE_FN) {
        ok = fn_fill(nr_lt2, &nr_lt[16]);
    } else {
        ok = !(sp & 3) && ram_native(sp, 4) &&
             fn_twiddle(nr_lt2, &nr_lt[16], rd32(sp), k == HLE_FN + 1 ? 2 : 4);
    }
    nr.st.fn[k - HLE_FN][ok]++;
    if (ok) {
        nr_poll(sp);
    }
    return ok;
}

/*
 * The guest's 1000 Hz tick without its interrupt. What the firmware does with
 * one: vector 0x0862b754, 0x0800ab78, VIC dispatch 0x0800d324, timer block
 * 0x08000b38, the tick itself 0x0862b39c, and out through 0x0862d23c. Unless
 * a timer of the OS is due or a time slice ends, it only counts: the ticks,
 * the thousands of them, the ticks of the current thread and its slice; and
 * it leaves the address of the interrupt frame in the thread's structure.
 * nano7_nrun_tick_room says how many ticks from now on do just that, 0 if
 * the next one needs its interrupt; nano7_nrun_tick_count does them. The
 * timer model asks (qemu-hooks.py, edit_tick) with the BQL held, when the
 * guest could take an interrupt: its thread is at a site and has them
 * enabled, or it waits in the wfi of the OS's idle loop (0x22001444: svc
 * 0x46 number 9, 0x22001454), which takes them on return from the svc and
 * comes back with the same registers. NANO7_NRUN_TICK_SLOW=1: every tick
 * interrupts, as before.
 */
#define RT_VARS     0x0890b948u     /* b 0 nesting, b 1 switch wanted, 8 the
                                     * thread, 16/20 queue, 28 ticks, 32/48
                                     * thousands and rest, 40 first timer */
#define RT_HOOK     0x0890b980u
#define RT_THOUSAND 0x08763cd0u
#define RT_THREADS  0x08aad6a0u     /* 0x3c bytes each: 16 frame, b 41/42
                                     * slice left and full, 56 ticks */
#define RT_IDLE_SVC 0x2200144cu
#define RT_CRC      0xc94f131bu
static int nr_tick_code;            /* 1: the code is as expected, -1: not */
static uint32_t nr_tick_frame;      /* what goes to the thread's + 16; 1: nothing */
static uint32_t nr_ticks_run, nr_ticks_idle, nr_ticks_no;

static bool nr_tick_check(void)
{
    static const uint32_t r[][2] = {
        { 0x0862b754, 0x0862b854 }, { 0x0800ab78, 0x0800aba8 },
        { 0x08406ac4, 0x08406ae0 }, { 0x0800d324, 0x0800d37c },
        { 0x08000b38, 0x08000c58 }, { 0x08000820, 0x08000840 },
        { 0x0862b378, 0x0862b47c }, { 0x0862d23c, 0x0862d294 },
        /* the idle loop */
        { 0x22001444, 0x22001474 }, { 0x082f3828, 0x082f3874 },
        { 0x08002390, 0x080023a0 }, { 0x22000eb8, 0x22000ec8 },
        { 0x22000f5c, 0x22000f6c }, { 0x0862adc0, 0x0862adf4 },
    };
    const char *e = getenv("NANO7_NRUN_TICK_SLOW");
    uint32_t crc = nr_code_crc(r, ARRAY_SIZE(r));

    NRLOG("tick code: crc 0x%08x, %s", crc, crc != RT_CRC ? "unknown, left alone" :
          e && atoi(e) ? "left alone" : "plain ticks counted without an interrupt");
    return crc == RT_CRC && !(e && atoi(e));
}

/* the guest waits in the OS's idle loop */
static bool nr_tick_idle(CPUState *cs, CPUARMState *env)
{
    uint32_t sp = env->regs[13];
    NrSite *s;

    if (!nano7_tick_wait || !cs->halted ||
        env->regs[15] != 0x0862adec || env->thumb ||
        (env->uncached_cpsr & CPSR_M) != ARM_CPU_MODE_SVC ||
        (env->spsr & (CPSR_M | CPSR_I | CPSR_T)) != ARM_CPU_MODE_SYS ||
        !ram_native(sp, 16) || rd32(sp + 4) != 0x082f3868 ||
        rd32(RT_VARS + 8) != RT_THREADS) {
        return false;
    }
    s = site_at(RT_IDLE_SVC);
    return rd32(sp + 12) == RT_IDLE_SVC + 4 || (s && s->ret_lr && rd32(sp + 12) == s->ret_lr);
}

unsigned nano7_nrun_tick_room(void)
{
    CPUState *cs = nr.cs;
    CPUARMState *env;
    uint32_t t, room = 0xffff, sp;
    bool sys;

    if (!nr.active || nr.nano6 || nr_tick_code < 0) {
        return 0;
    }
    if (!nr_tick_code) {
        nr_tick_code = nr_tick_check() ? 1 : -1;
        return 0;
    }
    env = cpu_env(cs);
    if (nr_tick_poll && qemu_cpu_is_self(cs)) {
        unsigned mode = env->uncached_cpsr & CPSR_M;

        if (env->daif & PSTATE_I) {
            goto no;
        }
        sys = mode == ARM_CPU_MODE_USR || mode == ARM_CPU_MODE_SYS;
        sp = nr_tick_sp;
    } else if (nr_tick_idle(cs, env)) {
        sys = true;
        sp = env->banked_r13[0];        /* USR and SYS */
    } else {
        goto no;
    }
    nr_tick_frame = sys ? sp - 64 : 1;
    if (sys != !*(uint8_t *)RT_VARS ||
        (sys && (*(uint8_t *)(RT_VARS + 1) || rd32(RT_VARS + 16) != rd32(RT_VARS + 20))) ||
        rd32(RT_HOOK) || rd32(RT_VARS + 48) >= rd32(RT_THOUSAND) ||
        rd32(RT_THOUSAND) > 0xffff || rd32(0x08918220) != 0x08ae67b8 ||
        rd32(0x08ae67b8 + 8 + 4 * 8) != 0x08000b39 || rd32(0x08ae21b0) != 0x08000821) {
        goto no;
    }
    t = rd32(RT_VARS + 8);
    if (t - RT_THREADS >= 110 * 0x3c || (t - RT_THREADS) % 0x3c) {
        goto no;
    }
    if (*(uint8_t *)(t + 42)) {
        room = (uint8_t)(*(uint8_t *)(t + 41) - 1);
    }
    t = rd32(RT_VARS + 40);
    if (t) {
        int32_t d;

        if (!ram_native(t, 12)) {
            goto no;
        }
        d = rd32(t + 8) - rd32(RT_VARS + 28) - 1;
        room = MIN(room, (uint32_t)MAX(d, 0));
    }
    if (room) {
        return room;
    }
no:
    nr_ticks_no++;
    return 0;
}

void nano7_nrun_tick_count(unsigned n)
{
    uint32_t *v = (uint32_t *)RT_VARS, *t = (uint32_t *)v[2];
    uint32_t rest = v[12] + n, k = rd32(RT_THOUSAND), irq8 = 1u << 8;

    v[7] += n;
    for (; rest >= k; rest -= k) {
        v[8]++;
    }
    v[12] = rest;
    if (((uint8_t *)t)[42]) {
        ((uint8_t *)t)[41] -= n;
    }
    t[14] += n;
    if (nr_tick_frame != 1) {
        t[4] = nr_tick_frame;
    }
    nano7_vic_fast(0x2008, &irq8, true);        /* as the VIC dispatch does */
    if (nr_tick_poll) {
        nr_ticks_run += n;
    } else {
        nr_ticks_idle += n;
    }
}

/* the state a transfer leaves: record, enables, controller, clock gates */
static void nr_hle_state(uint32_t bus, uint32_t v[13])
{
    v[0] = rd32(HLE_DRV) & 0xffff;
    v[1] = rd32(HLE_DRV + 16);
    v[2] = rd32(HLE_DRV + 20);
    v[3] = rd32(HLE_DRV + 24);
    v[4] = rd32(HLE_CON + 4 * bus);
    v[5] = address_space_ldl_le(&address_space_memory, 0x3c50004c,
                                MEMTXATTRS_UNSPECIFIED, NULL);
    v[6] = address_space_ldl_le(&address_space_memory, 0x3c50006c,
                                MEMTXATTRS_UNSPECIFIED, NULL);
    v[7] = 0;
    nano7_i2c_peek(bus, v + 8);
}

/* _HLE=2, at the entry: what is expected; at the return: is it so? */
static void nr_hle_compare(int k)
{
    static uint32_t want[13], bus, n;
    static bool on;
    bool rx = nr_hle[k].rx;

    if (k < HLE_N) {
        bus = nr_lt[0];
        on = nr_hle_code[0] > 0 && bus < 2 && rd32(HLE_CON + 4 * bus) == 0x100;
        if (on) {
            nr_hle_state(bus, want);
            want[0] = 6;
            want[1] = want[2] = nr_lt[2];
            want[3] = nr_lt[3];
            want[8] = (want[8] | 0x80) & ~0x2110u;
            want[9] = rx ? 0x90 : 0xd0;
            want[10] = rx ? 0xff : *(uint8_t *)(nr_lt[3] + nr_lt[2] - 1);
            want[11] = 0;
            want[12] = rx ? 0x14 : 0;
        }
    } else if (on) {
        uint32_t got[13];

        nr_hle_state(bus, got);
        got[7] = nr_lt[0];
        nr_hle_n++;
        if (memcmp(got, want, sizeof(got)) && nr_hle_bad++ < 20) {
            fprintf(stderr, "[nrun] I2C check: transfer %u, bus %u, %s: "
                    "field got/expected", nr_hle_n, bus, rx ? "read" : "write");
            for (int i = 0; i < 13; i++) {
                if (got[i] != want[i]) {
                    fprintf(stderr, " %d:%x/%x", i, got[i], want[i]);
                }
            }
            fputc('\n', stderr);
        }
        if (++n % 200 == 0) {
            NRLOG("I2C check: %u transfers, %u differ", nr_hle_n, nr_hle_bad);
        }
        on = false;
    }
}

static bool nr_touch_ok(void)
{
    uint32_t tx = nr_lt[0], rx = nr_lt[1], n = nr_lt[2];

    return nr_hle_code[1] > 0 && nr_lt[3] == 2 && tx && n && n <= 0x10000 &&
           ram_native(tx, n) && (!rx || ram_native(rx, n)) &&
           *(uint8_t *)HLE_SPI_ON == 0xff &&
           !(cpu_env(nr.cs)->daif & PSTATE_I);
}

static bool nr_touch_xfer(void)
{
    uint32_t tx = nr_lt[0], rx = nr_lt[1], n = nr_lt[2];
    int r = -1;

    if (nr_touch_ok()) {
        qemu_mutex_lock_iothread();
        r = nano7_touch_xfer((uint8_t *)tx, (uint8_t *)rx, n);
        qemu_mutex_unlock_iothread();
    }
    if (r < 0) {
        return false;
    }
    *(uint32_t *)HLE_SPI = rx ? rx + n : 0;
    *(uint32_t *)(HLE_SPI + 4) = tx + n;
    *(uint32_t *)(HLE_SPI + 8) = 0;
    *(uint32_t *)(HLE_SPI + 12) = 0;
    nr_lt2[0] = 0;
    return true;
}

/* as nr_hle_compare: record, result, port registers, reply, clock gate */
static void nr_touch_compare(int k)
{
    static uint32_t want[12], rx, len, n, bad;
    static bool on;
    uint32_t got[12];

    if (k < HLE_N) {
        rx = nr_lt[1];
        len = nr_lt[2];
        on = nr_touch_ok();
        if (on) {
            memset(want, 0, sizeof(want));
            nano7_touch_peek(want + 5);
            want[0] = rx ? rx + len : 0;
            want[1] = nr_lt[0] + len;
            want[5] |= 0xc;
            want[6] = (want[6] & 0x60 ? want[6] : want[6] | 0x20) & ~0x201181u;
            want[7] = rx ? len : 0;
            want[8] = len;
            want[9] = rx ? 0 : MIN(len, 31u) << 11;
            want[11] = 0xff;
        }
    } else if (on) {
        memcpy(got, (void *)HLE_SPI, 16);
        got[4] = nr_lt[0];
        nano7_touch_peek(got + 5);
        got[11] = *(uint8_t *)HLE_SPI_ON;
        want[10] = rx ? crc32(0, (uint8_t *)rx, len) : got[10];
        n++;
        if (memcmp(got, want, sizeof(got)) && bad++ < 20) {
            fprintf(stderr, "[nrun] touch check: transfer %u: field "
                    "got/expected", n);
            for (int i = 0; i < 12; i++) {
                if (got[i] != want[i]) {
                    fprintf(stderr, " %d:%x/%x", i, got[i], want[i]);
                }
            }
            fputc('\n', stderr);
        }
        if (n % 20 == 0) {
            NRLOG("touch check: %u transfers, %u differ", n, bad);
        }
        on = false;
    }
}

static int nr_lcd_te(int k)
{
    uint32_t *r = nr_lt2, sp = r[13];

    if (k == HLE_TE && !(ram_native(r[4] + 0x770, 1) && ram_native(sp, 8))) {
        return 0;
    }
    if (k == HLE_TE) {
        *(uint8_t *)(r[4] + 0x770) = 1;
    }
    qemu_mutex_lock_iothread();
    nano7_lcd_te_waits = true;
    if (k == HLE_TE) {
        nano7_lcd_ready();
    } else {
        nano7_lcd_waiting();
    }
    qemu_mutex_unlock_iothread();
    if (k == HLE_TE) {
        r[4] = rd32(sp);
        r[14] = rd32(sp + 4);
        r[13] = sp + 8;
    } else {
        /* 0x0842b1a0: ldr r0, [r0]; b.w 0x08005eb8: mov r1, r0;
         * push {r4, lr} */
        r[0] = r[1] = rd32(r[0]);
        r[13] = sp - 8;
        *(uint32_t *)(sp - 8) = r[4];
        *(uint32_t *)(sp - 4) = 0x0802d8e7;
        r[14] = 0x08005ebd;
    }
    nr_poll(r[13]);
    return 1;
}

/*
 * The thread draws without end, moved or not, and for each picture the OS
 * composes the screen again: ~30 ms of CPU time per round, for as long as
 * Now Playing shows its knobs. Here a pass is left out when it would draw
 * what the last one drew: nothing asked for since, the same sample, and the
 * running mean of the samples (each pass goes half the way to the new one)
 * so near to it that the light on the knob would move by less than 1/20
 * pixel; the two are equal only after some 24 passes. Then the thread sleeps
 * 16 ms, not 1 (0x084a1d6a, its loop: "movs r0, #1; movs r1, #0; bl sleep").
 */
#define GLOSS_NEAR  (1 / 256.0f)                    /* g */

static int nr_gloss(void)
{
    static uint32_t last[5];
    uint32_t o = nr_lt[0], now[5], m;
    float to[3], mean[3];
    bool rest;
    int i;

    if (!ram_native(o, 240) || !ram_native(m = rd32(o + 200), 56)) {
        return 0;
    }
    now[0] = o;
    now[1] = *(uint8_t *)(o + 237);
    memcpy(now + 2, (void *)(m + 40), 12);          /* sample */
    memcpy(to, now + 2, 12);
    memcpy(mean, (void *)0x08999738, 12);           /* the last pass's */
    rest = !memcmp(now, last, sizeof(now)) &&
           rd32(o + 212) == rd32(o + 216) &&        /* knobs to add, */
           rd32(o + 224) == rd32(o + 228) &&        /* to take away */
           rd32(o + 152) && !*(uint8_t *)(o + 236) &&
           *(uint8_t *)(m + 52) == 1 && *(uint8_t *)0x0881569c == 1;
    for (i = 0; i < 3; i++) {
        rest = rest && fabsf(to[i] - mean[i]) <= GLOSS_NEAR;
    }
    memcpy(last, now, sizeof(last));
    if (!rest) {
        return 0;
    }
    nr_lt2[0] = 1;
    if (nr_lt[14] == 0x084a1d7b && rd32(0x084a1d6a) == 0x21002001) {
        nr_lt2[0] = 16;
        nr_lt2[14] = 0x084a1d6d;
    }
    nr_poll(nr_lt2[13]);
    return 1;
}

/* HLE_WEIGHTS: r4 is the object with the tables, and with 5 for the logarithm
 * of both weights before them. Goes on behind the loops. */
static int nr_film_weights(uint32_t *r)
{
    enum { LOG = 0xbc, A = 0x12c4, B = 0x13bc4, SIZE = 6 * 32 * 32 * 3 * 4 };
    hwaddr need = B + SIZE - LOG, len = need;
    uint32_t *p;

    qemu_mutex_lock_iothread();
    p = address_space_map(&address_space_memory, r[4] + LOG, &len, true,
                          MEMTXATTRS_UNSPECIFIED);
    if (p && len == need) {
        p[0] = p[1] = 5;
        memset((uint8_t *)p + A - LOG, 0, SIZE);
        memset((uint8_t *)p + B - LOG, 0, SIZE);
    }
    if (p) {
        address_space_unmap(&address_space_memory, p, len, true, len);
    }
    qemu_mutex_unlock_iothread();
    if (!p || len != need) {
        return 0;
    }
    r[0] = 3;
    r[1] = r[6] = 32;
    r[2] = 0;
    r[3] = A;
    r[8] = 6;
    r[14] = 0x08495045;
    return 1;
}

static int nr_hle_c(int k)
{
    bool touch = k % HLE_N == 2;
    uint32_t bus = nr_lt[0], len = nr_lt[2], buf = nr_lt[3], us;
    unsigned n = 0;
    int r = -1;

    memcpy(nr_lt2, nr_lt, sizeof(nr_lt2));
    if (k == HLE_BUSY || k == HLE_BUSY + 1) {
        if (!nano7_busy_hook(nr_lt2, k == HLE_BUSY)) {
            return 0;
        }
        nr_poll(nr_lt2[13]);
        return 1;
    }
    if (k == HLE_FILM || k == HLE_FILM + 1) {
        qemu_mutex_lock_iothread();
        nano7_vdec_regs(0x08997b18, k == HLE_FILM);
        qemu_mutex_unlock_iothread();
        if (k == HLE_FILM) {
            nr_lt2[4] = rd32(nr_lt[0] + 28);    /* where they are */
        }
        nr_lt2[14] = k == HLE_FILM ? 0x08496b47 : 0x08496ff9;
        nr_poll(nr_lt2[13]);
        return 1;
    }
    if (k == HLE_DMA) {
        cpu_env(nr.cs)->regs[15] = nr_hle[k].addr;
        for (int i = 0; i < 2; i++) {
            uint32_t v = rd32(nr_lt[13] + 56 + 4 * i);

            if (!nr_mem(nr.cs, nr_lt[1] + 4 * i, &v, 4, true)) {
                error_report("nrun: DMA descriptor at 0x%08x", nr_lt[1]);
                abort();
            }
        }
        nr_lt2[14] = nr_hle[k].addr + 5;
        nr_poll(nr_lt2[13]);
        return 1;
    }
    if (k == HLE_WEIGHTS) {
        r = nr_film_weights(nr_lt2);
        nr_poll(nr_lt2[13]);
        return r;
    }
    if (k == HLE_ACC) {
        if (nr_lt[5]) {
            qemu_mutex_lock_iothread();
            nano7_accel_wanted();
            qemu_mutex_unlock_iothread();
        }
        return 0;
    }
    if (k == HLE_GLOSS) {
        return nr_gloss();
    }
    if (k == HLE_PAGE) {
        uint32_t *at = nano7_mbx_field(0x1024, true);
        uint32_t *page = nano7_mbx_field(0x1028, true);

        if (!at || !page) {
            return 0;
        }
        *at = nr_lt[1] >> 12;
        *page = nr_lt[2] >> 12;
        nr_lt2[0] = 1;
        nr_poll(nr_lt2[13]);
        return 1;
    }
    if (k == HLE_TOUCH) {
        if (!nano7_touch_file_hook(nr_lt2)) {
            return 0;
        }
        nr_poll(nr_lt2[13]);
        return 1;
    }
    if (k == HLE_PICMEM) {
        if (!nano7_picmem_hook(nr_lt2)) {
            return 0;
        }
        nr_poll(nr_lt2[13]);
        return 1;
    }
    if (k == HLE_TAKE) {
        nano7_touch_take_hook(nr_lt2);
        return 0;
    }
    if (k == HLE_DISP) {
        qemu_mutex_lock_iothread();
        r = nano7_disp_queue_hook(nr_lt2);
        qemu_mutex_unlock_iothread();
        nr_poll(nr_lt2[13]);
        return r;
    }
    if (k == HLE_OVER) {
        if (!nr_hle_code[3]) {
            nr_hle_code[3] = fn_mul_ok() ? 1 : -1;
        }
        r = nr_hle_code[3] > 0 && fn_over(nr_lt2);
        nr.st.fn[3][r]++;
        if (r) {
            nr_poll(nr_lt2[13]);
        }
        return r;
    }
    if (k >= HLE_TE) {
        return nr_lcd_te(k);
    }
    if (nano7_media_on && (k >= HLE_MEDIA || k == 1)) {
        r = nano7_media_hook(k == 1 ? NANO7_MEDIA_IDLE : k - HLE_MEDIA, nr_lt2);
        if (r || k != 1) {
            nr_poll(nr_lt2[13]);
            return r;
        }
        memcpy(nr_lt, nr_lt2, sizeof(nr_lt2));
        bus = nr_lt[0];
        len = nr_lt[2];
        buf = nr_lt[3];
        r = -1;
    }
    if (k >= HLE_FN) {
        if (!nr_hle_code[2]) {
            nr_hle_code[2] = nr_hle_check(2) ? 1 : -1;
        }
        return nr_fn_c(k);
    }
    if (!nr_hle_code[touch]) {
        nr_hle_code[touch] = nr_hle_check(touch) ? 1 : -1;
    }
    if (nr_hle_cmp) {
        if (touch) {
            nr_touch_compare(k);
        } else {
            nr_hle_compare(k);
        }
        return 0;
    }
    if (touch) {
        if (!nr_touch_xfer()) {
            nr_hle_no++;
            return 0;
        }
        nr_hle_n++;
        nr_poll(nr_lt2[13]);
        return 1;
    }
    if (nr_hle_code[0] > 0 && bus < 2 && nr_lt[1] < 0x80 && len <= 0x100 &&
        ram_native(buf, len) && rd32(HLE_DRV + 8) == 0x220004a9 &&
        rd32(HLE_DRV + 12) == 0x220004e5 && !rd32(HLE_NOHOOK) &&
        rd32(HLE_CON + 4 * bus) == 0x100 &&
        nano7_timer_fast_read(0x84, &us)) {
        qemu_mutex_lock_iothread();
        r = nano7_i2c_xfer(bus, nr_lt[1], nr_hle[k].rx, (uint8_t *)buf, len,
                           &n);
        qemu_mutex_unlock_iothread();
    }
    if (r < 0) {
        nr_hle_no++;
        return 0;
    }
    *(uint8_t *)HLE_DRV = 6;
    *(uint8_t *)(HLE_DRV + 1) = r;
    *(uint32_t *)(HLE_DRV + 4) = us;
    *(uint32_t *)(HLE_DRV + 16) = n;
    *(uint32_t *)(HLE_DRV + 20) = len;
    *(uint32_t *)(HLE_DRV + 24) = buf;
    nr_lt2[0] = r ? 96 : 0;
    nr_hle_n++;
    nr_poll(nr_lt2[13]);
    return 1;
}

/* Nano 6 HLE hooks: I2C0 transfer in one call (i2c_write 0x220005cc,
 * i2c_read 0x0818435c) and adaptive TE pacing (frame_ready 0x082613c0,
 * TE semaphore wait 0x0814d0e2). Kept separate from Nano 7's nr_hle[]. */
#define N6_HLE_DRV      0x220099f4u
#define N6_HLE_NOHOOK   0x088eed8cu
enum { N6_HLE_I2C_W = 0, N6_HLE_I2C_R, N6_HLE_TE_RDY, N6_HLE_TE_WAIT };
static struct { uint32_t addr, enc; bool rx; uint32_t copy; } nr_n6_hle[] = {
    { 0x220005cc, 0xb5ffb081, false },
    { 0x0818435c, 0xb5f84604, true  },
    { 0x082613c0, 0x71e0bd10, false },
    { 0x0814d0e2, 0xf02cfd2e, false },
};

static int nr_n6_hle_c(int k)
{
    memcpy(nr_lt2, nr_lt, sizeof(nr_lt2));
    if (k == N6_HLE_TE_RDY) {
        uint32_t *r = nr_lt2, sp = r[13];
        if (!ram_native(r[4] + 7, 1) || !ram_native(sp, 8)) {
            return 0;
        }
        *(uint8_t *)(r[4] + 7) = 1;
        qemu_mutex_lock_iothread();
        nano6_lcd_te_waits = true;
        nano6_lcd_ready();
        qemu_mutex_unlock_iothread();
        r[4] = rd32(sp);
        r[14] = rd32(sp + 4);
        r[13] = sp + 8;
        nr_poll(r[13]);
        return 1;
    }
    if (k == N6_HLE_TE_WAIT) {
        uint32_t *r = nr_lt2, sp = r[13];
        qemu_mutex_lock_iothread();
        nano6_lcd_te_waits = true;
        nano6_lcd_waiting();
        qemu_mutex_unlock_iothread();
        /* 0x08179b42: push {r4, lr}; blx 0x8201108; pop {r4, pc} */
        r[13] = sp - 8;
        *(uint32_t *)(sp - 8) = r[4];
        *(uint32_t *)(sp - 4) = 0x0814d0e7u;
        r[14] = 0x08179b45u;
        nr_poll(r[13]);
        return 1;
    }
    /* I2C0 transfer: r0=bus, r1=addr, r2=len, r3=buf */
    uint32_t bus = nr_lt[0], addr = nr_lt[1], len = nr_lt[2], buf = nr_lt[3], us;
    uint32_t h0 = rd32(N6_HLE_DRV + 8), h1 = rd32(N6_HLE_DRV + 12);
    unsigned n = 0;
    int r = -1;

    if (bus == 0 && addr < 0x80 && len > 0 && len <= 0x100 &&
        ram_native(buf, len) &&
        ((h0 == 0x22000461u && h1 == 0x2200047fu) || (h0 == 0 && h1 == 0)) &&
        nano6_timer_fast_read(0x84, &us)) {
        qemu_mutex_lock_iothread();
        r = nano6_i2c_xfer(addr, nr_n6_hle[k].rx, (uint8_t *)buf, len, &n);
        qemu_mutex_unlock_iothread();
    }
    if (r < 0) {
        if (++nr_hle_no == 1) {
            NRLOG("nano6 HLE I2C fallback: k=%d bus=%u addr=0x%02x len=%u h0=0x%08x h1=0x%08x",
                  k, bus, addr, len, h0, h1);
        }
        return 0;
    }
    if (rd32(N6_HLE_NOHOOK)) {
        *(uint32_t *)(N6_HLE_DRV + 8) = 0;
        *(uint32_t *)(N6_HLE_DRV + 12) = 0;
    }
    *(uint8_t *)(N6_HLE_DRV + 0) = 6;
    *(uint8_t *)(N6_HLE_DRV + 1) = r;
    *(uint32_t *)(N6_HLE_DRV + 4) = us;
    *(uint32_t *)(N6_HLE_DRV + 16) = n;
    *(uint32_t *)(N6_HLE_DRV + 20) = len;
    *(uint32_t *)(N6_HLE_DRV + 24) = buf;
    nr_lt2[0] = r ? 96 : 0;
    nr_hle_n++;
    nr_poll(nr_lt2[13]);
    return 1;
}

static void nr_n6_hle_sites(void)
{
    const char *e = getenv("NANO7_NRUN_HLE"), *te = getenv("NANO7_NRUN_TE");

    for (int k = 0; k < ARRAY_SIZE(nr_n6_hle); k++) {
        NrSite *s;

        if ((k <= N6_HLE_I2C_R && e && e[0] == '0') ||
            (k >= N6_HLE_TE_RDY && te && te[0] == '0')) {
            continue;
        }
        s = in_exec(nr_n6_hle[k].addr) && !site_at(nr_n6_hle[k].addr) ?
            nr_new_site(nr_n6_hle[k].addr, 4, true, nr_n6_hle[k].enc, 'h') :
            NULL;
        if (s) {
            s->kind = K_HLE;
            s->pending = 1;
        }
    }
}

static void nr_hle_sites(void)
{
    const char *e = getenv("NANO7_NRUN_HLE"), *fn = getenv("NANO7_NRUN_FN");
    const char *te = getenv("NANO7_NRUN_TE"), *gl = getenv("NANO7_NRUN_GLOSS");
    const char *lock = getenv("NANO7_NRUN_LOCK");
    const char *busy = getenv("NANO7_NRUN_BUSY");

    nr_hle_cmp = e && e[0] == '2';
    for (int k = 0; k < ARRAY_SIZE(nr_hle) && !(e && e[0] == '0'); k++) {
        NrSite *s;

        if (k == HLE_TOUCH || k == HLE_TAKE || k == HLE_PICMEM ||
            k == HLE_DISP || k == HLE_DMA || k == HLE_WEIGHTS ? false :
            k == HLE_BUSY || k == HLE_BUSY + 1 ? busy && busy[0] == '0' :
            k >= HLE_ARM && k < HLE_ARM + 2 ? lock && lock[0] == '0' :
            k >= HLE_PAGE ? fn && fn[0] == '0' :
            k >= HLE_ACC ? gl && gl[0] == '0' :
            k >= HLE_TE ? te && te[0] == '0' :
            k >= HLE_MEDIA ? !nano7_media_on :
            k >= HLE_FN ? fn && fn[0] == '0' : k >= HLE_N && !nr_hle_cmp) {
            continue;
        }
        s = in_exec(nr_hle[k].addr) && !site_at(nr_hle[k].addr) ?
            nr_new_site(nr_hle[k].addr, 4, k < HLE_ARM, nr_hle[k].enc, 'h') :
            NULL;
        if (s) {
            s->kind = K_HLE;
            s->pending = 1;
        }
    }
}

/* As a light stub (its register areas and its stack), at the entry of a
 * function: afterwards back to the caller (done), into the function (not
 * done: its first instruction runs from a copy), or, with a kick, an exit or
 * an interrupt waiting, through the site's veneer to either. */
static uint32_t nr_make_hle_stub(NrSite *s)
{
    CPUARMState *env = cpu_env(nr.cs);
    CPUState *cs = nr.cs;
    uint32_t w[128], d[24], f, v, g;
    struct { int ci, di; } fix[40];
    struct { int ci, lab; } br[4];
    int lab[2], p = 0, nf = 0, nd = 0, nb = 0, k = 0;
    bool hop = false;

    if (nr.nano6) {
        while (nr_n6_hle[k].addr != s->addr) {
            k++;
            g_assert(k < ARRAY_SIZE(nr_n6_hle));
        }
    } else {
        while (nr_hle[k].addr != s->addr) {
            k++;
            g_assert(k < ARRAY_SIZE(nr_hle));
        }
    }
    s->vidx = nr_make_veneer(s - nr.sites);
    v = veneer_addr(s->vidx);
    g = g_alloc_near(s->addr, 8);           /* [first insn][b.w back] */
    *(uint16_t *)g = s->enc >> 16;
    *(uint16_t *)(g + 2) = s->enc;
    put_thumb_bw((uint8_t *)g + 4, g + 4, s->addr + 4);
    nr_flush(g, 8);
    g_map_add(g, s->addr);
    if (nr.nano6) {
        nr_n6_hle[k].copy = g | 1;
    } else {
        nr_hle[k].copy = g | 1;
    }

#define LIT(x) (d[nd] = (x), nd++)
#define LDRL(r, di) (fix[nf++] = (typeof(fix[0])){ p, di }, w[p++] = 0xe59f0000u | (r) << 12)
#define STRL(r, di) (fix[nf++] = (typeof(fix[0])){ p, di }, w[p++] = 0xe58f0000u | (r) << 12)
#define BR(cond, l) (br[nb++] = (typeof(br[0])){ p, l }, w[p++] = (uint32_t)(cond) << 28 | 0x0a000000u)
#define LABEL(l) (lab[l] = p)
/* flags from nr_lt, sp and lr from nr_lt2; r0 = nr_lt2 */
#define RESTORE() do {                                              \
        LDRL(0, area);                                              \
        w[p++] = 0xe5901040u;       /* ldr r1, [r0, #64] */         \
        w[p++] = 0xe12cf001u;       /* msr apsr_nzcvqg, r1 */       \
        LDRL(0, area2);                                             \
        w[p++] = 0xe590d034u;       /* ldr sp, [r0, #52] */         \
        w[p++] = 0xe590e038u;       /* ldr lr, [r0, #56] */         \
    } while (0)
    enum { L_PEND, L_ORIG };
    int sv0 = LIT(0), area = LIT((uint32_t)nr_lt), area2 = LIT((uint32_t)nr_lt2);
    int hstk = LIT((uint32_t)&nr_lt_stack[ARRAY_SIZE(nr_lt_stack)]);
    int kk = LIT(k), fn = LIT((uint32_t)(nr.nano6 ? nr_n6_hle_c : nr_hle_c));
    int p_guest = LIT((uint32_t)&nr.blob[B_GUEST / 4]);
    int p_kick = LIT((uint32_t)&nr.blob[B_KICK / 4]);
    int p_ir = LIT((uint32_t)&cs->interrupt_request);
    int p_exit = LIT((uint32_t)&cs->exit_request);
    int p_daif = LIT((uint32_t)&env->daif);
    int p_done = LIT((uint32_t)&nr_hle_done);
    int orig = LIT(g | 1), vent = LIT(v + 8);
    int p_pg = LIT(v - (s->vidx & 0xff) * 16);

    if (!nr.nano6 && k >= HLE_FN && nr_hle[k].rx) {
        /* cmp.w r0, #1 << 31; bhs.n over; [first insn(s)][b.w back]; nop */
        hop = true;
        w[p++] = 0x4f00f1b0u;
        w[p++] = s->enc >> 16 << 16 | 0xd204;
        w[p++] = s->enc & 0xffff;               /* the b.w: below */
        w[p++] = 0xbf000000u;
    }
    w[p++] = 0x46c04778u;           /* bx pc ; nop */
    /* guest registers and flags to nr_lt */
    STRL(0, sv0);
    LDRL(0, area);
    w[p++] = 0xe2800004u;           /* add r0, r0, #4 */
    w[p++] = 0xe8801ffeu;           /* stmia r0, {r1-r12} */
    w[p++] = 0xe580d030u;           /* str sp, [r0, #48] */
    w[p++] = 0xe580e034u;           /* str lr, [r0, #52] */
    LDRL(1, sv0);
    w[p++] = 0xe5001004u;           /* str r1, [r0, #-4] */
    w[p++] = 0xe10f1000u;           /* mrs r1, apsr */
    w[p++] = 0xe580103cu;           /* str r1, [r0, #60] */
    /* own stack; caller-saved VFP state */
    LDRL(13, hstk);
    w[p++] = 0xed2d0b10u;           /* vpush {d0-d7} */
    w[p++] = 0xed6d0b20u;           /* vpush {d16-d31} */
    w[p++] = 0xeef11a10u;           /* vmrs r1, fpscr */
    w[p++] = 0xe92d0006u;           /* push {r1, r2} */
    /* out of guest code while C runs */
    LDRL(1, p_guest);
    w[p++] = 0xe3a02000u;           /* mov r2, #0 */
    w[p++] = 0xe5812000u;           /* str r2, [r1] */
    w[p++] = 0xf57ff05bu;           /* dmb ish */
    LDRL(0, kk);
    LDRL(12, fn);
    w[p++] = 0xe12fff3cu;           /* blx ip */
    w[p++] = 0xe1a04000u;           /* mov r4, r0 */
    /* back in guest code: B_GUEST before the kick checks (see the blob) */
    LDRL(1, p_guest);
    w[p++] = 0xe3a02001u;           /* mov r2, #1 */
    w[p++] = 0xe5812000u;           /* str r2, [r1] */
    w[p++] = 0xf57ff05bu;           /* dmb ish */
    w[p++] = 0xe8bd0006u;           /* pop {r1, r2} */
    w[p++] = 0xeee11a10u;           /* vmsr fpscr, r1 */
    w[p++] = 0xecfd0b20u;           /* vpop {d16-d31} */
    w[p++] = 0xecbd0b10u;           /* vpop {d0-d7} */
    /* r3 != 0: a kick, an exit, or an interrupt the guest does not mask */
    LDRL(1, p_ir);
    w[p++] = 0xe5911000u;           /* ldr r1, [r1] */
    LDRL(2, p_daif);
    w[p++] = 0xe5922000u;           /* ldr r2, [r2] */
    w[p++] = 0xe3a03000u;           /* mov r3, #0 */
    w[p++] = 0xe3110000u | CPU_INTERRUPT_HARD;      /* tst r1, #HARD */
    w[p++] = 0x13833080u;           /* orrne r3, r3, #I */
    w[p++] = 0xe3110000u | CPU_INTERRUPT_FIQ;       /* tst r1, #FIQ */
    w[p++] = 0x13833040u;           /* orrne r3, r3, #F */
    w[p++] = 0xe1c33002u;           /* bic r3, r3, r2 */
    w[p++] = 0xe3c11000u | (CPU_INTERRUPT_HARD | CPU_INTERRUPT_FIQ); /* bic r1, r1, # */
    w[p++] = 0xe1833001u;           /* orr r3, r3, r1 */
    LDRL(1, p_kick);
    w[p++] = 0xe5911000u;           /* ldr r1, [r1] */
    w[p++] = 0xe1833001u;           /* orr r3, r3, r1 */
    LDRL(1, p_exit);
    w[p++] = 0xe5d11000u;           /* ldrb r1, [r1] */
    w[p++] = 0xe1933001u;           /* orrs r3, r3, r1 */
    BR(0x1, L_PEND);
    w[p++] = 0xe3540000u;           /* cmp r4, #0 */
    BR(0x0, L_ORIG);
    RESTORE();
    w[p++] = 0xe8901fffu;           /* ldm r0, {r0-r12} */
    w[p++] = 0xe12fff1eu;           /* bx lr */
    LABEL(L_ORIG);
    RESTORE();
    w[p++] = 0xe8901fffu;           /* ldm r0, {r0-r12} */
    LDRL(15, orig);
    LABEL(L_PEND);
    LDRL(1, p_done);
    w[p++] = 0xe5814000u;           /* str r4, [r1] */
    RESTORE();
    w[p++] = 0xe2800004u;           /* add r0, r0, #4 */
    w[p++] = 0xe8901ffeu;           /* ldm r0, {r1-r12} */
    LDRL(0, p_pg);
    w[p++] = 0xe580c000u;           /* str ip, [r0] (as the veneer) */
    LDRL(0, area2);
    w[p++] = 0xe5900000u;           /* ldr r0, [r0] */
    LDRL(15, vent);
#undef LIT
#undef LDRL
#undef STRL
#undef BR
#undef LABEL
#undef RESTORE
    if (!(p + nd <= ARRAY_SIZE(w) && nd <= ARRAY_SIZE(d) &&
          nf <= ARRAY_SIZE(fix) && nb <= ARRAY_SIZE(br))) {
        error_report("nrun: function stub too big: code %d lit %d", p, nd);
        abort();
    }
    for (int i = 0; i < nf; i++) {
        w[fix[i].ci] |= (uint32_t)((p + fix[i].di - fix[i].ci - 2) * 4);
    }
    for (int i = 0; i < nb; i++) {
        w[br[i].ci] |= (uint32_t)(lab[br[i].lab] - br[i].ci - 2) & 0xffffffu;
    }
    for (int i = 0; i < nd; i++) {
        w[p + i] = d[i];
    }
    f = f_alloc((p + nd) * 4);
    if (hop) {
        put_thumb_bw((uint8_t *)w + 10, f + 10, s->addr + 4);
    }
    memcpy((void *)f, w, (p + nd) * 4);
    nr_flush(f, (p + nd) * 4);
    return f;
}

/* fn_lock_take, _give, fn_copy and _copy_bytes in nano7_fn.h, if the OS's code
 * is the one they stand for. NANO7_NRUN_LOCK=0, NANO7_NRUN_FN=0: never. */
#define LOCK_SVC    0x08917740u         /* here the address of its service */
static uint32_t nr_make_arm_stub(NrSite *s)
{
    static const struct {
        const char *name;
        uint32_t crc, r[2][2];
        const uint32_t *w;
        unsigned len;
    } fn[] = {
        { "taking a mutex", 0x94300605,
          { { 0x0842af54, 0x0842afc0 }, { 0x0865cf74, 0x0865d048 } },
          fn_lock_take, sizeof(fn_lock_take) },
        { "giving it back", 0x794ba0f9,
          { { 0x0842afc4, 0x0842b024 }, { 0x0865cf74, 0x0865d048 } },
          fn_lock_give, sizeof(fn_lock_give) },
        { "copying", 0x9f7d37f3, { { 0x0842dc10, 0x0842dc74 } },
          fn_copy, sizeof(fn_copy) },
        { "copying bytes", 0x4b1f8845,
          { { 0x0842d6e0, 0x0842d768 }, { 0x0842dc10, 0x0842dc74 } },
          fn_copy_bytes, sizeof(fn_copy_bytes) },
    }, *t = fn;
    uint32_t crc, f, len;

    while (t->r[0][0] != s->addr) {
        t++;
        g_assert(t < fn + ARRAY_SIZE(fn));
    }
    crc = nr_code_crc(t->r, 2);
    len = crc == t->crc && (t - fn >= 2 ? nr_mirror_ok :
                            rd32(LOCK_SVC) == t->r[1][0]) ? t->len : 0;
    NRLOG("%s: crc 0x%08x, %s", t->name, crc,
          len ? "in a stub" : "unknown, left alone");
    f = f_alloc(len + 8);
    memcpy((void *)f, t->w, len);
    *(uint32_t *)(f + len) = s->enc;
    *(uint32_t *)(f + len + 4) = enc_arm_b(f + len + 4, s->addr + 4, 0xe);
    nr_flush(f, len + 8);
    return f;
}

static uint32_t read_enc(uint32_t addr, bool thumb, unsigned *len)
{
    if (!thumb) {
        *len = 4;
        return rd32(addr);
    } else {
        unsigned hw = rd16(addr);

        if (hw < 0xe800) {
            *len = 2;
            return hw;
        }
        *len = 4;
        return (hw << 16) | rd16(addr + 2);
    }
}

/* the site's instruction (a K_HLE's can be two of 16 bits) is in memory */
static bool nr_site_there(NrSite *s)
{
    unsigned len;
    uint32_t enc = read_enc(s->addr, s->thumb, &len);

    return (len < s->len ? enc << 16 | rd16(s->addr + 2) : enc) == s->enc;
}

/* choose and apply the patch for a site whose bytes are in memory */
void nano7_nrun_after_load(void)
{
    CPUState *cs = first_cpu;
    CPUARMState *env;

    if (!cs) {
        return;
    }
    env = cpu_env(cs);
    if ((A32_BANKED_CURRENT_REG_GET(env, sctlr) & SCTLR_M) &&
        !A32_BANKED_CURRENT_REG_GET(env, dacr)) {
        fprintf(stderr, "[nrun] loaded state: MMU on with DACR 0; all domains "
                "set to manager (identity L1 table at 0x%08x)\n",
                (uint32_t)A32_BANKED_CURRENT_REG_GET(env, ttbr0));
        env->cp15.dacr_s = env->cp15.dacr_ns = 0xffffffffu;
        tlb_flush(cs);
    }
    nr.mmu_valid = false;       /* check the page table again */
    memset(nr_hle_code, 0, sizeof(nr_hle_code));
    nr_tick_code = 0;
}

static void nr_dyn_none(void);

/* a state is about to be read into RAM (by the kernel, which would not trap) */
void nano7_nrun_before_load(void)
{
    if (nr.enabled) {
        nr_dyn_none();
    }
}

/* Before standby the OS copies IRAM to DRAM (0x08154564) and on wake copies
 * it back (0x08161b18). Our patches go along with that copy; their targets
 * mean nothing to TCG, which runs the wake, so take them out of it. */
static void nr_clean_iram_copy(void)
{
    int n = 0;

    for (int i = 0; i < nr.nsites; i++) {
        NrSite *s = &nr.sites[i];
        uint8_t *p = (uint8_t *)(nr.iram_copy + (s->patch_addr - IRAM_BASE));

        if (s->patch_len && in_iram(s->patch_addr) &&
            !memcmp(p, s->patch, s->patch_len)) {
            memcpy(p, s->saved, s->patch_len);
            n++;
        }
    }
    if (n) {
        NRLOG("standby: %d patches taken out of the OS's copy of IRAM", n);
    }
}

/* The guest address that stands for pc, a place in relocated code (in_g):
 * at a copy, the original; at the branch after it, where that goes. 0: not
 * known. */
static uint32_t g_guest_pc(uint32_t pc, bool thumb)
{
    uint32_t at = pc;

    for (int hop = 0; hop < 4; hop++) {
        uint32_t w = rd32(at), to = g_map_orig(at);

        if (to) {
            return to;
        }
        for (int i = 0; i < nr.nsites; i++) {
            if (nr.sites[i].ret_lr == at) {
                return nr.sites[i].addr + nr.sites[i].len;
            }
        }
        if (w == (thumb ? 0xf000f8dfu : 0xe51ff004u)) {     /* reach() */
            to = rd32(at + 4) & ~1u;
        } else if (thumb && (w & 0xd000f800u) == 0x9000f000u) {     /* b.w */
            uint32_t s = (w >> 10) & 1, j1 = (w >> 29) & 1, j2 = (w >> 27) & 1;

            to = at + 4 + ((0u - s) << 24 | (~(j1 ^ s) & 1) << 23 |
                           (~(j2 ^ s) & 1) << 22 | (w & 0x3ff) << 12 |
                           ((w >> 16) & 0x7ff) << 1);
        } else if (!thumb && (w >> 24) == 0xea) {                   /* b */
            to = at + 8 + (uint32_t)((int32_t)(w << 8) >> 6);
        } else {
            return 0;
        }
        if (in_exec(to)) {
            return to;
        }
        if (!in_g(to)) {
            /* to the veneer of the site right after the copied instruction */
            for (unsigned len = 2; len <= 4; len += 2) {
                uint32_t orig = g_map_orig(pc - len);

                if (orig) {
                    return orig + len;
                }
            }
            return 0;
        }
        at = to;
    }
    return 0;
}

void nano7_nrun_set_pristine(bool pristine)
{
    static uint32_t pc_g, pc_guest;     /* moved for the save: from, to */
    CPUARMState *env = cpu_env(first_cpu);
    uint32_t bad_at = 0;
    int n = 0, bad = 0;

    if (!nr.active) {
        return;
    }
    /* The CPU can stop inside relocated code, which is not there yet when a
     * state is loaded: a state saved with that pc aborted at once, and the
     * guest rebooted at every start. */
    if (pristine) {
        uint32_t pc = env->regs[15];

        pc_g = 0;
        if (in_g(pc)) {
            pc_guest = g_guest_pc(pc, env->thumb);
            NRLOG("save state: stopped in relocated code at 0x%08x (run-time "
                  "copies from 0x%08x, 0x%08x), guest pc 0x%08x", pc,
                  nr.g_run, nr.n_run, pc_guest);
            if (pc_guest) {
                pc_g = pc;
                env->regs[15] = pc_guest;
            }
        }
    } else if (pc_g && env->regs[15] == pc_guest) {
        env->regs[15] = pc_g;
        pc_g = 0;
    }
    for (int i = 0; i < nr.nsites; i++) {
        NrSite *s = &nr.sites[i];

        if (!s->patched) {
            continue;
        }
        if (memcmp((void *)s->patch_addr, pristine ? s->patch : s->saved,
                   s->patch_len)) {
            bad++;          /* the guest rewrote it since: leave it alone */
            bad_at = s->patch_addr;
            continue;
        }
        memcpy((void *)s->patch_addr, pristine ? s->saved : s->patch,
               s->patch_len);
        nr_flush(s->patch_addr, s->patch_len);
        n++;
    }
    if (pristine) {
        nr_dyn_none();
        if (nr.iram_copy) {
            nr_clean_iram_copy();
        }
    }
    NRLOG("save state: %d sites %s", n,
          pristine ? "restored to the guest's own code" : "patched again");
    if (bad) {
        NRLOG("save state: %d sites changed under us, left as they are, the "
              "last at 0x%08x", bad, bad_at);
    }
}

/* Guest reboot (nano7.c, a real cold boot from the bootrom; the VM is
 * stopped). Every patched site goes back to the guest's own code and native
 * execution stops: the bootrom and iBoot run under TCG and load the OS into
 * DRAM and IRAM again. The site table, veneers and stubs stay as they are:
 * the same OS image comes back at the same addresses, so once it is there
 * again (nr_try -> nr_reactivate) the same patches go back over it. */
static bool nr_rebooted, nr_standby;
static uint64_t nr_resume_t0;

void nano7_nrun_guest_reset(void)
{
    nr_resume_t0 = 0;
    if (!nr.enabled || !nr.active) {
        return;
    }
    nano7_nrun_set_pristine(true);
    nr.active = false;
    nano7_os_native = false;
    nr.in_run = 0;
    nr.reset_seen = false;
    nr.blob[B_KICK / 4] = 0;
    nr.blob[B_GUEST / 4] = 0;
    nr_rebooted = true;
    memset(nr_hle_code, 0, sizeof(nr_hle_code));
    nr_tick_code = 0;
    nr_standby = rd32(DRAM_BASE) == 0x68696265;     /* the OS's resume header */
    if (!nr_standby) {
        ring_dump();
    }
    for (int i = 0; nr_standby && i < nr.nsites; i++) {
        NrSite *s = &nr.sites[i];

        if (s->patched && !s->pending &&
            memcmp((void *)s->patch_addr, s->saved, s->patch_len)) {
            s->patched = 0;             /* rewritten by the guest: its code */
            s->pending = 1;             /* does not come back by itself */
            nr.npending++;
        }
    }
    if (first_cpu) {
        tb_flush(first_cpu);
    }
    NRLOG("guest reboot: guest code put back; native execution resumes once "
          "the OS is loaded again");
}

/*
 * svc 0x46 with ip = 0, 1 or 2: mask the interrupts, put the mask back, ask
 * for it. The OS brackets its short critical sections with the first two,
 * in the Clock app 14,000 of them a second, and each took the C path, the
 * OS's svc handler, its table of services and an exception return, 6 us in
 * all. Its code (nr_svc46_ok has the crc) leaves the caller with
 *   0: r0 = the old I and F, r1 = the old CPSR; I and F set
 *   1: r0 = r0's I and F, r1 = the new CPSR; I and F = r0's
 *   2: r0 = 1 with I clear, 0 with I set
 * r3 = the address of the service, and everything else as it was, but for
 * what only an svc handler can see (SVC's lr, SPSR and the words under its
 * stack), and the next svc writes those anew. So the site's veneer branches
 * to a stub that does just this, in USR and SYS mode; the rest goes on in
 * the veneer, as does an svc that would have work waiting: before anything
 * changed, or, with I cleared (nr_prepare's order: nr_masked = 0, barrier,
 * look again), after it, when doing it again gives the same.
 * NANO7_NRUN_SVC46_SLOW=1: never.
 */
#define SVC46_TAB   0x08917714u
#define SVC46_CRC   0xf0d6ad68u
static const uint32_t nr_svc46_fn[3] = { 0x080e04c7, 0x080e04dd, 0x080e04e1 };
static uint32_t nr_svc46_n;

static bool nr_svc46_ok(void)
{
    static const uint32_t rr[4][2] = {
        { 0x082f3828, 0x082f3874 }, { 0x08002390, 0x080023a0 },
        { 0x080e04c6, 0x080e04ec }, { 0x0865cd90, 0x0865cdb4 },
    };
    static int ok;

    if (nr.nano6) {
        return false;
    }

    if (!ok) {
        const char *e = getenv("NANO7_NRUN_SVC46_SLOW");
        uint32_t crc = nr_code_crc(rr, 4);

        ok = crc == SVC46_CRC && !(e && e[0] == '1') ? 1 : -1;
        NRLOG("svc 0x46 code: crc 0x%08x, %s", crc,
              ok > 0 ? "mask services in a stub" : "left alone");
    }
    return ok > 0;
}

static void nr_make_svc46_stub(NrSite *s)
{
    CPUARMState *env = cpu_env(nr.cs);
    CPUState *cs = nr.cs;
    uint32_t w[240], d[64], f, v = veneer_addr(s->vidx);
    struct { int ci, di; } fix[96];
    struct { int ci, lab; } br[32];
    int lab[8], p = 0, nf = 0, nd = 0, nb = 0;
    bool sec = access_secure_reg(env);
    uint32_t sctlr = sec ? env->cp15.sctlr_s : env->cp15.sctlr_ns;
    uint32_t vbar = sec ? env->cp15.vbar_s : env->cp15.vbar_ns, vec = vbar + 8;
    uint32_t hv, insn, ta;

    if (!s->ret_lr || (sctlr & (SCTLR_V | SCTLR_TE | SCTLR_EE)) || !f_room()) {
        return;
    }
    /* A load or store that the patch took along from before the svc is the
     * veneer's to do. Not needed for a store that comes again right after the
     * svc (0x0800eb86: str r0, [r4]; svc; str r0, [r4]): nothing can read the
     * word in between. */
    if (s->pre_mem && ((s->pre_enc & 0xf800) != 0x6000 ||
                       (s->pre_enc >> 3 & 7) < 4 ||
                       rd16(s->addr + 2) != s->pre_enc)) {
        return;
    }
    if (nr.va0_iram && vec < 0x40) {
        hv = IRAM_BASE + vec;
    } else if (vec - IRAM_BASE < 0x40) {
        hv = vec;
    } else {
        return;
    }
    insn = rd32(hv);
    ta = hv + 8 + (insn & 0xfff);
    if ((insn & 0xfffff000) != 0xe59ff000 || rd32(ta) != 0x082f3828 ||
        !nr_svc46_ok()) {
        return;
    }

#define LIT(x) (d[nd] = (x), nd++)
#define LDRL(r, di) (fix[nf++] = (typeof(fix[0])){ p, di }, w[p++] = 0xe59f0000u | (r) << 12)
#define STRL(r, di) (fix[nf++] = (typeof(fix[0])){ p, di }, w[p++] = 0xe58f0000u | (r) << 12)
#define BR(cond, l) (br[nb++] = (typeof(br[0])){ p, l }, w[p++] = (uint32_t)(cond) << 28 | 0x0a000000u)
#define LABEL(l) (lab[l] = p)
#define LDR(rt, rn_) (w[p++] = 0xe5900000u | (rn_) << 16 | (rt) << 12)
#define STR(rt, rn_) (w[p++] = 0xe5800000u | (rn_) << 16 | (rt) << 12)
#define ALU_I(op, rd, rn_, im) \
        (w[p++] = (op) | (rn_) << 16 | (rd) << 12 | imm12_must(im))
#define ALU_R(op, rd, rn_, rm) (w[p++] = (op) | (rn_) << 16 | (rd) << 12 | (rm))
#define AND_I 0xe2000000u
#define ORR_I 0xe3800000u
#define BIC_I 0xe3c00000u
#define TST_I 0xe3100000u
#define CMP_I 0xe3500000u
#define AND_R 0xe0000000u
#define ORR_R 0xe1800000u
#define ORRS_R 0xe1900000u
#define CMP_R 0xe1500000u
#define TST_R 0xe1100000u
    enum { L_BAIL, L_OUT, L_PUT, L_ASK, L_MASK, L_VFPOK, L_CLEAR, L_DONE };
    enum { IP = 12, IF = CPSR_I | CPSR_F };
    int sv[4], scrf = LIT(0), ret = LIT(s->ret_lr | 1), vent = LIT(v + 8);
    int out1 = LIT(0), newc = LIT(0);
    int p_pg = LIT(v - (s->vidx & 0xff) * 16);
    int p_tab = LIT(SVC46_TAB), p_fn = LIT((uint32_t)nr_svc46_fn);
    int p_uc = LIT((uint32_t)&env->uncached_cpsr);
    int p_daif = LIT((uint32_t)&env->daif);
    int p_ir = LIT((uint32_t)&cs->interrupt_request);
    int p_exit = LIT((uint32_t)&cs->exit_request);
    int p_kick = LIT((uint32_t)&nr.blob[B_KICK / 4]);
    int p_mask = LIT((uint32_t)&nr_masked);
    int p_fpexc = LIT((uint32_t)&env->vfp.xregs[ARM_VFP_FPEXC]);
    int p_vfpok = LIT((uint32_t)&nr.vfp_ok);
    int p_curp = LIT((uint32_t)&nr.vfp_cur_ptr);
    int p_offa = LIT((uint32_t)&nr.vfp_off_area);
    int p_offe = LIT((uint32_t)&nr.vfp_off_en);
    int k_dram = LIT(DRAM_BASE), k_dlim = LIT(DRAM_SIZE - 0x40);
    int bad = LIT(CPSR_E | CPSR_IL | CPSR_J);
    int nhard = LIT(~(uint32_t)CPU_INTERRUPT_HARD);
    int fmask = LIT(CPSR_NZCV | CPSR_Q | CPSR_GE);
    /* F follows the SPSR unless cpsr_write would filter it: as the eret stub */
    bool f_free = !(arm_feature(env, ARM_FEATURE_EL3) &&
                    !arm_feature(env, ARM_FEATURE_V8) &&
                    !arm_feature(env, ARM_FEATURE_EL2) && !arm_is_secure(env));
    /* (pointer, value) pairs that must not have changed */
    uint32_t same[][2] = {
        { (uint32_t)&env->cp15.sctlr_s, (uint32_t)env->cp15.sctlr_s },
        { (uint32_t)&env->cp15.sctlr_ns, (uint32_t)env->cp15.sctlr_ns },
        { (uint32_t)&env->cp15.vbar_s, (uint32_t)env->cp15.vbar_s },
        { (uint32_t)&env->cp15.vbar_ns, (uint32_t)env->cp15.vbar_ns },
        { (uint32_t)&env->cp15.scr_el3, (uint32_t)env->cp15.scr_el3 },
        { hv, insn },
        { ta, 0x082f3828 },
    };

    if (!f_free) {
        return;
    }
    for (int i = 0; i < 4; i++) {
        sv[i] = LIT(0);
    }
    for (int i = 0; i < 4; i++) {
        STRL(i, sv[i]);
    }
    w[p++] = 0xe10f0000u;                       /* mrs r0, apsr */
    STRL(0, scrf);
    ALU_I(CMP_I, 0, IP, 2);
    BR(0x8, L_BAIL);                            /* bhi: another service */
    LDRL(1, p_tab);
    w[p++] = 0xe7913100u | IP;                  /* ldr r3, [r1, ip, lsl #2] */
    LDRL(1, p_fn);
    w[p++] = 0xe7911100u | IP;                  /* ldr r1, [r1, ip, lsl #2] */
    ALU_R(CMP_R, 0, 1, 3);
    BR(0x1, L_BAIL);
    LDRL(0, p_uc);
    LDR(0, 0);
    LDRL(1, bad);
    ALU_R(TST_R, 0, 0, 1);
    BR(0x1, L_BAIL);
    ALU_I(AND_I, 1, 0, 0x1f);
    ALU_I(CMP_I, 0, 1, ARM_CPU_MODE_SYS);
    w[p++] = 0x13510000u | ARM_CPU_MODE_USR;    /* cmpne r1, #USR */
    BR(0x1, L_BAIL);
    for (int i = 0; i < (int)ARRAY_SIZE(same); i++) {
        LDRL(1, LIT(same[i][0]));
        LDR(1, 1);
        LDRL(2, LIT(same[i][1]));
        ALU_R(CMP_R, 0, 1, 2);
        BR(0x1, L_BAIL);
    }
    LDRL(2, p_daif);
    LDR(2, 2);
    ALU_I(CMP_I, 0, IP, 1);
    BR(0x8, L_ASK);                             /* bhi */
    /* r0 = the CPSR (in USR and SYS there is no SPSR to lose) */
    ALU_I(AND_I, 1, 2, CPSR_AIF);
    ALU_R(ORR_R, 0, 0, 1);
    LDRL(1, scrf);
    LDRL(2, fmask);
    ALU_R(AND_R, 1, 1, 2);
    ALU_R(ORR_R, 0, 0, 1);
    ALU_I(ORR_I, 0, 0, CPSR_T);
    BR(0x0, L_PUT);                             /* ip = 1 (flags as before) */

    /* newc = the CPSR to go on with, out1 = the r1 for the caller, whose r0
     * is always that one's I and F */
    STRL(0, out1);                              /* 0: the old one */
    ALU_I(ORR_I, 2, 0, IF);
    STRL(2, newc);
    BR(0xe, L_MASK);
    LABEL(L_PUT);                               /* 1 */
    LDRL(1, sv[0]);
    ALU_I(AND_I, 1, 1, IF);
    ALU_I(BIC_I, 2, 0, IF);
    ALU_R(ORR_R, 2, 2, 1);
    STRL(2, newc);
    STRL(2, out1);
    ALU_I(TST_I, 0, 2, CPSR_I);
    BR(0x0, L_CLEAR);

    /* I ends set: a hard interrupt may wait */
    LABEL(L_MASK);
    LDRL(1, p_ir);
    LDR(1, 1);
    LDRL(2, nhard);
    ALU_R(AND_R, 1, 1, 2);
    LDRL(2, p_exit);
    w[p++] = 0xe5d22000u;                       /* ldrb r2, [r2] */
    ALU_R(ORRS_R, 1, 1, 2);
    BR(0x1, L_BAIL);
    LDRL(1, p_daif);
    LDR(2, 1);
    ALU_I(BIC_I, 2, 2, IF);
    LDRL(0, newc);
    ALU_I(AND_I, 0, 0, IF);
    ALU_R(ORR_R, 2, 2, 0);
    STR(2, 1);
    LDRL(1, p_mask);
    w[p++] = 0xe3a02001u;                       /* mov r2, #1 */
    STR(2, 1);
    BR(0xe, L_DONE);

    /* I ends clear: nothing may wait, no lazy-VFP exception be due */
    LABEL(L_CLEAR);
    LDRL(1, p_fpexc);
    LDR(1, 1);
    ALU_I(TST_I, 0, 1, 1u << 30);
    BR(0x1, L_VFPOK);
    LDRL(1, p_vfpok);
    w[p++] = 0xe5d11000u;                       /* ldrb r1, [r1] */
    ALU_I(CMP_I, 0, 1, 0);
    BR(0x0, L_VFPOK);
    LDRL(1, p_curp);
    LDR(1, 1);
    LDR(1, 1);                                  /* the current task */
    LDRL(2, k_dram);
    ALU_R(0xe0400000u, 2, 1, 2);                /* sub r2, r1, r2 */
    LDRL(0, k_dlim);
    ALU_R(CMP_R, 0, 2, 0);
    BR(0x8, L_BAIL);
    LDRL(2, p_offa);
    LDR(2, 2);
    w[p++] = 0xe7912002u;                       /* ldr r2, [r1, r2]: area */
    ALU_I(CMP_I, 0, 2, 0);
    BR(0x0, L_VFPOK);
    LDRL(2, p_offe);
    LDR(2, 2);
    w[p++] = 0xe7d12002u;                       /* ldrb r2, [r1, r2]: enable */
    ALU_I(CMP_I, 0, 2, 0);
    BR(0x1, L_BAIL);
    LABEL(L_VFPOK);
    for (int pass = 0; pass < 2; pass++) {
        if (pass) {
            LDRL(1, p_daif);
            LDR(2, 1);
            ALU_I(BIC_I, 2, 2, IF);
            LDRL(0, newc);
            ALU_I(AND_I, 0, 0, IF);
            ALU_R(ORR_R, 2, 2, 0);
            STR(2, 1);
            LDRL(1, p_mask);
            w[p++] = 0xe3a02000u;               /* mov r2, #0 */
            STR(2, 1);
            w[p++] = 0xf57ff05bu;               /* dmb ish */
        }
        LDRL(1, p_ir);
        LDR(1, 1);
        LDRL(2, p_kick);
        LDR(2, 2);
        ALU_R(ORR_R, 1, 1, 2);
        LDRL(2, p_exit);
        w[p++] = 0xe5d22000u;                   /* ldrb r2, [r2] */
        ALU_R(ORRS_R, 1, 1, 2);
        BR(0x1, L_BAIL);
    }
    LABEL(L_DONE);
    LDRL(1, out1);
    ALU_I(AND_I, 0, 1, IF);
    STRL(0, sv[0]);
    BR(0xe, L_OUT);

    LABEL(L_ASK);
    ALU_I(TST_I, 0, 2, CPSR_I);
    w[p++] = 0x03a00001u;                       /* moveq r0, #1 */
    w[p++] = 0x13a00000u;                       /* movne r0, #0 */
    STRL(0, sv[0]);
    LDRL(1, sv[1]);

    LABEL(L_OUT);                               /* r1 and r3 are ready */
    if (getenv("NANO7_NRUN_PROF")) {
        LDRL(2, LIT((uint32_t)&nr_svc46_n));
        LDR(0, 2);
        ALU_I(0xe2800000u, 0, 0, 1);            /* add r0, r0, #1 */
        STR(0, 2);
    }
    LDRL(2, scrf);
    w[p++] = 0xe12cf002u;                       /* msr apsr_nzcvqg, r2 */
    LDRL(0, sv[0]);
    LDRL(2, sv[2]);
    LDRL(15, ret);

    LABEL(L_BAIL);
    LDRL(0, p_pg);
    STR(IP, 0);                                 /* as the veneer's first */
    LDRL(0, scrf);
    w[p++] = 0xe12cf000u;
    for (int i = 0; i < 4; i++) {
        LDRL(i, sv[i]);
    }
    LDRL(15, vent);
#undef LIT
#undef LDRL
#undef STRL
#undef BR
#undef LABEL
#undef LDR
#undef STR
#undef ALU_I
#undef ALU_R
#undef AND_I
#undef ORR_I
#undef BIC_I
#undef TST_I
#undef CMP_I
#undef AND_R
#undef ORR_R
#undef ORRS_R
#undef CMP_R
#undef TST_R
    if (!(p + nd <= ARRAY_SIZE(w) && nd <= ARRAY_SIZE(d) &&
          nf <= ARRAY_SIZE(fix) && nb <= ARRAY_SIZE(br))) {
        error_report("nrun: svc 0x46 stub too big: code %d lit %d", p, nd);
        abort();
    }
    for (int i = 0; i < nf; i++) {
        w[fix[i].ci] |= (uint32_t)((p + fix[i].di - fix[i].ci - 2) * 4);
    }
    for (int i = 0; i < nb; i++) {
        w[br[i].ci] |= (uint32_t)(lab[br[i].lab] - br[i].ci - 2) & 0xffffffu;
    }
    memcpy(w + p, d, nd * 4);
    f = f_alloc((p + nd) * 4);
    memcpy((void *)f, w, (p + nd) * 4);
    nr_flush(f, (p + nd) * 4);
    *(uint32_t *)(v + 4) = enc_arm_b(v + 4, f, 0xe);
    nr_flush(v + 4, 4);
}

static void nr_install(NrSite *s)
{
    if (!in_exec(s->addr)) {
        return;             /* outside the native range: TCG runs it */
    }
    if (s->kind == K_NOP) {
        s->patch_addr = s->addr;
        s->patch_len = 4;
        if (s->thumb) {
            static const uint8_t nopw[4] = { 0xaf, 0xf3, 0x00, 0x80 };
            memcpy(s->patch, nopw, 4);
        } else {
            uint32_t w = (s->enc & 0xf0000000u) | 0x0320f000u;
            memcpy(s->patch, &w, 4);
        }
        nr_commit(s, TIER_D);
        return;
    }
    if (!nr.tier_s_only && nr_patch_direct(s)) {
        if (s->thumb && s->enc == 0xdf46) {
            nr_make_svc46_stub(s);
        }
        return;
    }
    if (s->kind == K_MEM || (s->kind == K_TCG && s->src == 'd') ||
        (s->kind == K_FPEXC && s->src == 'd') || s->kind == K_HLE) {
        return;         /* these trap by themselves */
    }
    nr_patch_trap(s);
}

static void nr_hold_page(uint32_t addr)
{
    uint32_t pg = addr & ~0xfffu;

    if (!page_held(addr) && nr.nheld < ARRAY_SIZE(nr.held_page)) {
        nr.held_page[nr.nheld++] = pg;
        if (mprotect((void *)pg, 0x1000, PROT_READ | PROT_WRITE)) {
            NRLOG("mprotect(rw) 0x%08x: %s", pg, strerror(errno));
        }
    }
}

static void nr_tpage_drop(void *host);

/* sites whose code is written at run time: patch once it is there */
static void nr_check_pending(void)
{
    for (int i = 0; i < nr.nsites && nr.npending; i++) {
        NrSite *s = &nr.sites[i];

        if (!s->pending || !nr_site_there(s)) {
            continue;
        }
        if (s->patch_len) {     /* patched before the reboot: all of it back? */
            if (memcmp((void *)s->patch_addr, s->saved, s->patch_len)) {
                continue;       /* a neighbour is still to be written */
            }
            nr_apply(s);
        } else {
            nr_install(s);
        }
        s->pending = 0;
        nr.npending--;
        NRLOG("run-time site 0x%08x (%s) patched, tier %d", s->addr,
              kind_name[s->kind], s->tier);
    }
    /* Release each held page as soon as no site on it is still waiting:
     * a held page is not executable, so everything on it runs on TCG.
     * (Waiting for every pending site kept IRAM on TCG until the DRAM
     * run-time code at 0x086c9000 appeared, minutes later.) */
    for (int i = 0; i < nr.nheld; ) {
        uint32_t hp = nr.held_page[i];
        bool busy = false;

        for (int k = 0; k < nr.nsites && !busy; k++) {
            NrSite *w = &nr.sites[k];
            busy = w->pending && ((w->addr & ~0xfffu) == hp ||
                                  ((w->addr + 3) & ~0xfffu) == hp);
        }
        if (busy) {
            i++;
            continue;
        }
        {
            ram_addr_t ra = qemu_ram_addr_from_host((void *)hp);

            /* iOS 5 never lets a page that was made RW execute again:
             * mprotect(RWX) succeeds but the page still faults on
             * execution (checked on the touch 4, 2026-12-03). A fresh
             * mapping at the same address does execute: copy the page
             * out, map it anew, copy it back. */
            static uint8_t save[0x1000];
            bool lock = !qemu_mutex_iothread_locked();
            void *pg = (void *)hp, *r;

            if (lock) {
                qemu_mutex_lock_iothread();
            }
            memcpy(save, pg, 0x1000);
            r = mmap(pg, 0x1000, PROT_READ | PROT_WRITE | PROT_EXEC,
                     MAP_PRIVATE | MAP_ANON | MAP_FIXED, -1, 0);
            if (r != pg) {
                NRLOG("remap 0x%08x rwx failed: %s", hp,
                      strerror(errno));
                abort();
            }
            memcpy(pg, save, 0x1000);
            nr_flush(hp, 0x1000);
            if (lock) {
                qemu_mutex_unlock_iothread();
            }
            if (ra != RAM_ADDR_INVALID) {
                tb_invalidate_phys_range(ra, ra + 0xfff);
            }
        }
        nr.held_page[i] = nr.held_page[--nr.nheld];
        NRLOG("held page 0x%08x released", hp);
    }
}

/* ------------------------------------------------------------------ */
/* code loaded at run time                                            */

/*
 * The home-made apps of a modified nano and their loader live in the OS's
 * heap. No list of sites covers that code, and under TCG it was slow twice:
 * by itself, and because each of its calls into the OS is a change between
 * TCG and native code, for which every page TCG has translated is compared
 * (nr_check_tcg_pages).
 *
 * So the first time a page of DRAM outside the OS image is entered, it is
 * searched for instructions that do not trap in user mode although they
 * mean something else there, or would call the iOS kernel. A page without
 * any runs natively as it is; whatever else is not possible in user mode
 * (device registers, cp15, undefined instructions) traps, and is carried
 * out in nr_dyn_trap or by TCG. The other pages stay on TCG.
 *
 * Such a page is mapped r-x. The first write to it, by the guest or by any
 * thread of QEMU, traps (nr_dyn_write): it becomes plain memory again, and
 * the next time the guest goes there it is searched again. Therefore only
 * code that was looked at runs, and the instruction cache is right.
 * NANO7_NRUN_DYN=0: leave all of it to TCG.
 */
#define DYN_FLIPS 32        /* code and data on one page: TCG for a while */

/* is the word at h[i] ARM code? In Thumb code its neighbours do not look
 * like instructions with the condition "always" */
static bool dyn_arm_like(const uint16_t *h, int i)
{
    int n = 0;

    for (int k = -4; k <= 4; k += 2) {
        if (k && i + k >= 0 && i + k < 2048) {
            n += h[i + k + 1] >> 12 == 14;
        }
    }
    return n >= 2;
}

/* ARM cps or setend, only the forms that exist: with a looser mask the second
 * half of any add.w (f10x) after a small halfword is one */
static bool dyn_arm_cps(uint32_t w)
{
    unsigned imod = w >> 18 & 3, m = w >> 17 & 1;

    if ((w & 0xfffffdff) == 0xf1010000) {               /* setend */
        return true;
    }
    return (w & 0xfff1fe20) == 0xf1000000 && imod != 1 && (imod || m) &&
           (m || !(w & 0x1f)) && !imod == !(w & 0x1c0);
}

/* Is h[i] in a word that a Thumb "ldr rN, [pc, #n]" in the 1 KB before it
 * loads? Then it is data: half of an address in the heap looks like svc or
 * cps once in 230 words. A halfword from 0xe800 on is the first half of an
 * instruction or the second, by its place in a row of such halfwords.
 * (The page before h is DRAM as well: the OS image comes first.) */
static bool dyn_literal(const uint16_t *h, int i)
{
    int w = i & ~1;

    for (int a = w - 512; a < w - 1; a++) {
        int r = 0;

        if ((h[a] >> 11 != 9 ||
             ((a + 2) & ~1) + (h[a] & 0xff) * 2 != w) &&
            (h[a] != 0xf8df || h[a + 1] & 3 ||
             ((a + 2) & ~1) + (h[a + 1] & 0xfff) / 2 != w)) {
            continue;
        }
        while (r < 512 && h[a - r - 1] >= 0xe800) {
            r++;
        }
        if (!(r & 1)) {
            return true;
        }
    }
    return false;
}

/* True when h[i] is the second halfword of a 32-bit Thumb-2 instruction
 * (odd run of 0xe800..0xffff halfwords immediately preceding i, matching
 * dyn_literal's parity rule). The 32-bit instruction itself was already
 * checked on iteration i - 1. */
static bool dyn_thumb32_lo(const uint16_t *h, int i)
{
    int r = 0;

    while (r < 512 && h[i - r - 1] >= 0xe800) {
        r++;
    }
    return (r & 1) != 0;
}

/* True when h[i] (0xdf46 = Thumb svc #0x46) is an unconditional firmware
 * service call (r12/ip loaded just before it) rather than data or an IT-block
 * instruction. Covers both standalone stubs (mov.w ip, #n; svc #0x46; bx lr)
 * and inline irq_disable/irq_restore sequences in silver_resident. */
static bool dyn_svc46_ok(const uint16_t *h, int i)
{
    if (i < 1 || dyn_thumb32_lo(h, i) || dyn_literal(h, i)) {
        return false;
    }
    if ((h[i - 1] & 0xff00) == 0xbf00 && (h[i - 1] & 0x000f) != 0) {
        return false;
    }
    if (i >= 2 && h[i - 2] == 0xf04f && (h[i - 1] >> 8) == 0x0c) {
        return true;                                    /* mov.w ip, #imm */
    }
    if (i >= 3 && h[i - 3] == 0xf04f && (h[i - 2] >> 8) == 0x0c &&
        ((h[i - 1] & 0xff00) == 0x4600 || (h[i - 1] & 0xf800) == 0x2000)) {
        return true;                                    /* mov.w ip, #imm; mov */
    }
    if ((h[i - 1] & 0xff87) == 0x4684) {
        return true;                                    /* mov ip, rN */
    }
    return false;
}

/* The offset of the first instruction on the page that must not run as it
 * is, or -1. svc[0..*nsvc-1]: offsets of Thumb svc 0x46 service calls that
 * nr_dyn_enter replaces with udf #0x46 (0xde46) and nr_dyn_trap emulates. */
static int nr_dyn_scan(uint32_t pg, uint16_t *svc, uint8_t *nsvc)
{
    const uint16_t *h = (const uint16_t *)pg;
    bool last = pg + 0x1000 - DRAM_BASE >= DRAM_SIZE;

    *nsvc = 0;
    for (int i = 0; i < 2048; i++) {
        unsigned x = h[i], y = i < 2047 || !last ? h[i + 1] : 0;

        if (x >= 0xdf00 && x < 0xe000) {                /* svc */
            if (x == 0xdf46 && *nsvc < DYN_SVC_MAX && dyn_svc46_ok(h, i)) {
                svc[(*nsvc)++] = 2 * i;
                continue;
            }
            /* the OS's handler (0x082f3828) knows no others */
            if ((x == 0xdf46 || x == 0xdf47 || x == 0xdf0a) &&
                !dyn_thumb32_lo(h, i) && !dyn_literal(h, i)) {
                return 2 * i;
            }
        }
        if (((x & 0xffe8) == 0xb660 || (x & 0xfff7) == 0xb650 ||
             x == 0xbf30) && !dyn_thumb32_lo(h, i) && !dyn_literal(h, i)) {
            return 2 * i;                               /* cps, setend, wfi */
        }
        if (x >= 0xe800 && !dyn_thumb32_lo(h, i) &&
            (((x & 0xffef) == 0xf3ef && (y & 0xd000) == 0x8000) ||  /* mrs */
             ((x & 0xffe0) == 0xf380 && (y & 0xd000) == 0x8000) ||  /* msr */
             (x == 0xf3af && (y & 0xd000) == 0x8000 &&
              ((y & 0x700) || (y & 0xff) == 3)) ||      /* cps.w, wfi.w */
             (x == 0xf3de && (y & 0xff00) == 0x8f00) ||             /* eret */
             (((x & 0xffd0) == 0xe810 || (x & 0xffd0) == 0xe990) &&
              y == 0xc000) ||                                       /* rfe */
             (((x & 0xffdf) == 0xe80d || (x & 0xffdf) == 0xe98d) &&
              (y & 0xffe0) == 0xc000) ||                            /* srs */
             ((x & 0xff0f) == 0xee0d && (y & 0x0f10) == 0x0f10))) { /* c13 */
            return 2 * i;
        }
        if (!(i & 1) && y >= 0xe100) {
            uint32_t w = x | y << 16;

            if (w == 0xef000046 ||
                (((w & 0xff000000) == 0xef000000 ||     /* svc */
                  (w & 0xffbf0fff) == 0xe10f0000 ||     /* mrs */
                  (w & 0xffb0fff0) == 0xe120f000 ||     /* msr */
                  ((w & 0xffb0f000) == 0xe320f000 && (w & 0xf0003)) ||
                  dyn_arm_cps(w) ||                     /* cps, setend */
                  (w & 0xff0f0f10) == 0xee0d0f10) &&    /* cp15 c13 */
                 dyn_arm_like(h, i))) {
                return 2 * i;
            }
        }
    }
    return -1;
}

/* The guest is about to run code at pc, on a page of DRAM outside the OS
 * image. Make the page native if that can be done. CPU thread only. */
static bool nr_dyn_enter(uint32_t pc)
{
    uint32_t pg = pc & ~0xfffu;
    static uint8_t save[0x1000];
    ram_addr_t ra;
    uint16_t svc[DYN_SVC_MAX];
    uint8_t nsvc;
    NrDyn *d;
    bool lock;
    int bad;

    if (!nr_dyn_on || pg < nr.exec_hi || !(d = dyn_page(pg))) {
        return false;
    }
    if (d->rx) {
        return true;
    }
    if (d->wait) {
        d->wait--;
        return false;
    }
    if (d->flips >= DYN_FLIPS) {
        d->flips = DYN_FLIPS / 2;
        d->wait = 4096;
        nr.st.dyn_off++;
        return false;
    }
    /* no device writes to it meanwhile */
    lock = !qemu_mutex_iothread_locked();
    if (lock) {
        qemu_mutex_lock_iothread();
    }
    bad = nr_dyn_scan(pg, svc, &nsvc);
    if (bad < 0) {
        /* a mapping that was writable never becomes executable on iOS 5:
         * a new one in its place, as for the held pages */
        memcpy(save, (void *)pg, 0x1000);
        if (mmap((void *)pg, 0x1000, PROT_READ | PROT_WRITE | PROT_EXEC,
                 MAP_PRIVATE | MAP_ANON | MAP_FIXED, -1, 0) != (void *)pg) {
            NRLOG("run-time page 0x%08x: mmap: %s", pg, strerror(errno));
            abort();
        }
        memcpy((void *)pg, save, 0x1000);
        for (unsigned k = 0; k < nsvc; k++) {
            *(uint16_t *)(pg + svc[k]) = 0xde46;        /* udf #0x46 */
        }
        nr_flush(pg, 0x1000);
        d->nsvc = nsvc;
        if (nsvc) {
            memcpy(d->svc, svc, nsvc * sizeof(svc[0]));
        }
        d->rx = 1;
        if (mprotect((void *)pg, 0x1000, PROT_READ | PROT_EXEC)) {
            NRLOG("run-time page 0x%08x: mprotect: %s", pg, strerror(errno));
            abort();
        }
    }
    if (lock) {
        qemu_mutex_unlock_iothread();
    }
    if (bad >= 0) {
        d->next = d->next ? MIN(d->next * 2, 1024) : 16;
        d->wait = d->next;
        nr.st.dyn_no++;
        if (nr.verbose || nr.st.dyn_no <= 40) {
            NRLOG("run-time page 0x%08x stays on TCG: 0x%04x 0x%04x at +0x%x",
                  pg, rd16(pg + bad), rd16(pg + (bad < 0xffe ? bad + 2 : bad)),
                  bad);
        }
        return false;
    }
    d->next = 0;
    ra = qemu_ram_addr_from_host((void *)pg);
    if (ra != RAM_ADDR_INVALID) {
        tb_invalidate_phys_range(ra, ra + 0xfff);
    }
    nr_tpage_drop((void *)pg);
    nr.st.dyn_in++;
    return true;
}

/* A write to addr trapped: if its page is a native one, make it plain memory
 * and let the write be done again. Any thread, also in a signal handler. */
static bool nr_dyn_write(uint32_t addr)
{
    uint32_t pg = addr & ~0xfffu;
    NrDyn *d = dyn_page(addr);

    if (!d || !d->rx || mprotect((void *)pg, 0x1000, PROT_READ | PROT_WRITE)) {
        return false;
    }
    for (unsigned k = 0; k < d->nsvc; k++) {
        *(uint16_t *)(pg + d->svc[k]) = 0xdf46;
    }
    d->nsvc = 0;
    d->rx = 0;
    if (d->flips < 255) {
        d->flips++;
    }
    nr.st.dyn_out++;
    return true;
}

/* all of them: the RAM is about to be saved, loaded or taken for a reboot */
static void nr_dyn_none(void)
{
    for (uint32_t a = DRAM_BASE; a < DRAM_BASE + DRAM_SIZE; a += 0x1000) {
        nr_dyn_write(a);
    }
    memset(nr_dyn, 0, sizeof(nr_dyn));
}

static void nr_exception(CPUState *cs, int excp, uint32_t syndrome);

/* a trap in a native run-time page; the result is nr_handle_fault's */
static int nr_dyn_trap(CPUState *cs, uint32_t pc)
{
    CPUARMState *env = cpu_env(cs);
    uint32_t it = env->condexec_bits, enc;
    NrDyn *d = dyn_page(pc);
    unsigned len;

    if (nr.fault_sig == SIGILL || nr.fault_sig == SIGTRAP) {    /* bkpt */
        nr.st.sig_ill++;
        if (env->thumb && d->nsvc && !it) {
            uint16_t off = pc & 0xfff;
            for (unsigned k = 0; k < d->nsvc; k++) {
                if (off == d->svc[k]) {
                    nr.st.dyn_svc++;
                    env->regs[15] = pc + 2;
                    nr_exception(cs, EXCP_SWI, syn_aa32_svc(0x46, true));
                    return 0;
                }
            }
        }
        return 2;
    }
    if (nr.fault_addr - pc < 4) {       /* goes on on the next page */
        nr.st.sig_exec++;
        return nr_dyn_enter(nr.fault_addr) ? 0 : 2;
    }
    enc = read_enc(pc, env->thumb, &len);
    nr.st.sig_mmio++;
    nr.st.dyn_mem++;
    if (!memop_exec(cs, enc, env->thumb, len, pc)) {
        env->regs[15] = pc;
        pc_hist_add(PH_OTHER, pc | 1);
        return 2;
    }
    pc_hist_add(PH_OTHER, pc);
    env->regs[15] = pc + len;
    env->condexec_bits = (it & 7) ? ((it & 0xe0) | ((it << 1) & 0x1f)) : 0;
    return 0;
}

/* ------------------------------------------------------------------ */
/* instruction emulation                                              */

static uint32_t ror32i(uint32_t v, unsigned n)
{
    n &= 31;
    return n ? (v >> n) | (v << (32 - n)) : v;
}

bool nano7_do_interrupt_nolock(CPUState *cs);   /* target/arm/helper.c */

static void nr_exception(CPUState *cs, int excp, uint32_t syndrome)
{
    CPUARMState *env = cpu_env(cs);

    cs->exception_index = excp;
    env->exception.syndrome = syndrome;
    env->exception.target_el = exception_target_el(env);
    /* PMU off: no BQL needed (qemu-hooks.py, edit_pmu_lazy) */
    if (nano7_do_interrupt_nolock(cs)) {
        nr.st.exc_nolock++;
        cs->exception_index = -1;
        return;
    }
    qemu_mutex_lock_iothread();
    arm_cpu_do_interrupt(cs);
    cs->interrupt_request &= ~CPU_INTERRUPT_EXITTB;
    qemu_mutex_unlock_iothread();
    cs->exception_index = -1;
}

static uint32_t cpsr_valid(CPUARMState *env)
{
    return aarch32_cpsr_valid_mask(env->features, &env_archcpu(env)->isar);
}

static uint32_t *user_reg(CPUARMState *env, int r)
{
    unsigned mode = env->uncached_cpsr & CPSR_M;

    if (mode == ARM_CPU_MODE_USR || mode == ARM_CPU_MODE_SYS) {
        return &env->regs[r];
    }
    if (r == 13) {
        return &env->banked_r13[BANK_USRSYS];
    }
    if (r == 14) {
        return &env->banked_r14[BANK_USRSYS];
    }
    if (r >= 8 && mode == ARM_CPU_MODE_FIQ) {
        return &env->usr_regs[r - 8];
    }
    return &env->regs[r];
}

#define EMU_SKIP_PRE 1

/* Emulate the instruction(s) of a site. env holds the guest state (flags
 * included); on A_RESUME env->regs[15] / env->thumb say where to go on. */
static int nr_emulate(CPUState *cs, NrSite *s, int flags)
{
    CPUARMState *env = cpu_env(cs);
    uint32_t enc = s->enc, next = s->resume_pc & ~1u, val, mask;

    env->condexec_bits = 0;
    env->thumb = s->thumb;
    if (!s->thumb && !cond_pass(enc >> 28, flags_from_env(env))) {
        env->regs[15] = s->addr + 4;
        return A_RESUME;
    }
    if (s->pre_mem && !(flags & EMU_SKIP_PRE)) {
        if (!memop_exec(cs, s->pre_enc, true, 2, s->patch_addr)) {
            env->regs[15] = s->patch_addr;
            return A_TCG;
        }
    }
    switch (s->kind) {
    case K_MEM:
        if (!s->fr_done) {
            nr_fastrd_learn(s, env);
        }
        if (!memop_exec(cs, enc, s->thumb, s->len, s->addr)) {
            env->regs[15] = s->addr;
            return A_TCG;
        }
        if (s->post_mem &&
            !memop_exec(cs, s->post_enc, true, 2, s->addr + s->len)) {
            env->regs[15] = s->addr + s->len;
            return A_TCG;
        }
        break;
    case K_SVC:
        env->regs[15] = s->ret_lr ? s->ret_lr : s->addr + s->len;
        nr_exception(cs, EXCP_SWI,
                     syn_aa32_svc(enc & (s->thumb ? 0xff : 0xffff),
                                  s->thumb));
        return A_RESUME;
    case K_MRS: {
        bool spsr = s->thumb ? (enc >> 20) & 1 : (enc >> 22) & 1;
        unsigned rd = s->thumb ? (enc >> 8) & 15 : (enc >> 12) & 15;

        env->regs[rd] = spsr ? env->spsr : (cpsr_read(env) & ~CPSR_EXEC);
        break;
    }
    case K_MSR: {
        bool spsr;
        unsigned fm;

        if (s->thumb) {
            spsr = (enc >> 20) & 1;
            fm = (enc >> 8) & 15;
            val = env->regs[(enc >> 16) & 15];
        } else {
            spsr = (enc >> 22) & 1;
            fm = (enc >> 16) & 15;
            val = (enc & (1u << 25)) ? ror32i(enc & 0xff, 2 * ((enc >> 8) & 15))
                                     : env->regs[enc & 15];
        }
        mask = ((fm & 1) ? 0xffu : 0) | ((fm & 2) ? 0xff00u : 0) |
               ((fm & 4) ? 0xff0000u : 0) | ((fm & 8) ? 0xff000000u : 0);
        mask &= cpsr_valid(env);
        if (spsr) {
            env->spsr = (env->spsr & ~mask) | (val & mask);
        } else {
            mask &= ~CPSR_EXEC;
            if ((env->uncached_cpsr & CPSR_M) == ARM_CPU_MODE_USR) {
                mask &= CPSR_USER;
            }
            cpsr_write(env, val, mask, CPSRWriteByInstr);
        }
        break;
    }
    case K_CPS: {
        unsigned imod, m, aif, mode;

        if (!s->thumb) {
            imod = (enc >> 18) & 3; m = (enc >> 17) & 1;
            aif = (enc >> 6) & 7; mode = enc & 31;
        } else if (s->len == 4) {
            imod = (enc >> 9) & 3; m = (enc >> 8) & 1;
            aif = (enc >> 5) & 7; mode = enc & 31;
        } else {
            imod = 2 | ((enc >> 4) & 1); m = 0; aif = enc & 7; mode = 0;
        }
        mask = 0;
        val = 0;
        if (imod & 2) {
            mask |= ((aif & 4) ? CPSR_A : 0) | ((aif & 2) ? CPSR_I : 0) |
                    ((aif & 1) ? CPSR_F : 0);
            if (imod == 3) {
                val |= mask;
            }
        }
        if (m) {
            mask |= CPSR_M;
            val |= mode;
        }
        if ((env->uncached_cpsr & CPSR_M) != ARM_CPU_MODE_USR) {
            cpsr_write(env, val, mask, CPSRWriteByInstr);
        }
        break;
    }
    case K_ERET: {
        uint32_t newpc;

        if (nr_eret_done) {
            /* the stub did the eret; something came in after it unmasked */
            newpc = nr_eret_done;
            nr_eret_done = 0;
            env->thumb = newpc & 1;
            env->condexec_bits = 0;
            env->regs[15] = newpc & ~1u;
            return A_RESUME;
        }

        if (s->thumb) {
            newpc = env->regs[14] - (enc & 0xff);
        } else if ((enc & 0x0ffffff0) == 0x01b0f000) {
            newpc = env->regs[enc & 15];
        } else {
            newpc = env->regs[(enc >> 16) & 15] -
                    ror32i(enc & 0xff, 2 * ((enc >> 8) & 15));
        }
        {
            /* why the stub (if any) left it: 0 A/F, 1 lazy VFP, 2 new pc,
             * 3 other (pending, ..) */
            uint32_t sp = env->spsr, np = newpc & ~1u;
            int why = 3;
            if ((sp ^ env->daif) & (CPSR_A | CPSR_F)) {
                why = 0;
            } else if (((sp & 0x1f) == ARM_CPU_MODE_USR || (sp & 0x1f) == ARM_CPU_MODE_SYS) &&
                       nr.vfp_ok && !(env->vfp.xregs[ARM_VFP_FPEXC] & (1u << 30)) &&
                       !(sp & CPSR_I)) {
                why = 1;
            } else if (!in_g(np) &&
                       (!(np - (nr.exec_lo + 2) < nr.exec_hi - nr.exec_lo - 2 ||
                          np - nr.iram_lo < nr.iram_hi - nr.iram_lo) || nr.nheld ||
                        ((sp & CPSR_T) && (uint16_t)(rd16(np - 2) - 0xf000) < 0x800))) {
                why = 2;
            }
            nr.st.eret_c[why]++;
        }
        cpsr_write(env, env->spsr, cpsr_valid(env), CPSRWriteExceptionReturn);
        env->regs[15] = newpc & (env->thumb ? ~1u : ~3u);
        return A_RESUME;
    }
    case K_LDM_USER:
    case K_LDM_ERET: {
        bool p = enc & (1u << 24), u = enc & (1u << 23), w = enc & (1u << 21);
        unsigned rn = (enc >> 16) & 15, n = ctpop32(enc & 0xffff);
        uint32_t base = env->regs[rn], a, vals[16], newpc = 0;
        int k = 0;

        a = u ? base + (p ? 4 : 0) : base - 4 * n + (p ? 0 : 4);
        for (int r = 0; r < 16; r++) {
            if (enc & (1u << r)) {
                if (!nr_mem(cs, a, &vals[k++], 4, false)) {
                    env->regs[15] = s->addr;
                    return A_TCG;
                }
                a += 4;
            }
        }
        k = 0;
        for (int r = 0; r < 15; r++) {
            if (enc & (1u << r)) {
                if (s->kind == K_LDM_USER) {
                    *user_reg(env, r) = vals[k++];
                } else {
                    env->regs[r] = vals[k++];
                }
            }
        }
        if (s->kind == K_LDM_USER) {
            break;
        }
        newpc = vals[k];
        if (w) {
            env->regs[rn] = u ? base + 4 * n : base - 4 * n;
        }
        cpsr_write(env, env->spsr, cpsr_valid(env), CPSRWriteExceptionReturn);
        env->regs[15] = newpc & (env->thumb ? ~1u : ~3u);
        return A_RESUME;
    }
    case K_FPEXC: {
        unsigned rt = (enc >> 12) & 15;

        if (enc & (1u << 20)) {
            env->regs[rt] = env->vfp.xregs[ARM_VFP_FPEXC];
        } else {
            env->vfp.xregs[ARM_VFP_FPEXC] = env->regs[rt] & (1u << 30);
        }
        break;
    }
    case K_WFI:
        env->regs[15] = next;
        if (nr.nano6 ? nano6_lcd_te_idle : nano7_lcd_te_idle) {
            bool bql = qemu_mutex_iothread_locked();

            if (!bql) {
                qemu_mutex_lock_iothread();
            }
            if (nr.nano6) {
                nano6_lcd_idle();
            } else {
                nano7_lcd_idle();
            }
            if (!bql) {
                qemu_mutex_unlock_iothread();
            }
        }
        if (!cpu_has_work(cs)) {
            cs->halted = 1;
            cs->exception_index = EXCP_HLT;
            return A_HALT;
        }
        return A_RESUME;
    case K_NOP:
        break;
    case K_HLE:
        if (nr_hle_done) {              /* back to the caller */
            nr_hle_done = 0;
            env->thumb = env->regs[14] & 1;
            env->regs[15] = env->regs[14] & ~1u;
            return A_RESUME;
        }
        if (nr.nano6) {
            for (int k = 0; k < ARRAY_SIZE(nr_n6_hle); k++) {
                if (nr_n6_hle[k].addr == s->addr) {
                    env->regs[15] = nr_n6_hle[k].copy & ~1u;
                }
            }
        } else {
            for (int k = 0; k < ARRAY_SIZE(nr_hle); k++) {
                if (nr_hle[k].addr == s->addr) {
                    env->regs[15] = nr_hle[k].copy & ~1u;
                }
            }
        }
        return A_RESUME;
    case K_CP15:
        if (!cp15_exec(env, s->enc & 0x0fffffff)) {
            env->regs[15] = s->addr;
            return A_TCG;
        }
        if (nr.nano6 && !(s->enc & (1u << 20)) && ((s->enc >> 16) & 15) == 1) {
            nr_hf_dirty = 1;
        }
        break;
    default:
        env->regs[15] = s->addr;
        return A_TCG;
    }
    env->regs[15] = next;
    env->thumb = s->resume_pc & 1;
    return A_RESUME;
}

/* ------------------------------------------------------------------ */
/* MMU identity check, TCG code pages                                 */

static void nr_check_mmu(CPUState *cs)
{
    CPUARMState *env = cpu_env(cs);
    bool ok = true;

    nr.mmu_sctlr = A32_BANKED_CURRENT_REG_GET(env, sctlr);
    nr.mmu_ttbr0 = A32_BANKED_CURRENT_REG_GET(env, ttbr0);
    nr.mmu_valid = true;
    for (uint32_t va = DRAM_BASE; ok && va < DRAM_BASE + DRAM_SIZE; va += 0x100000) {
        ok = cpu_get_phys_page_debug(cs, va) == va;
    }
    ok = ok && cpu_get_phys_page_debug(cs, IRAM_BASE) == IRAM_BASE;
    for (uint32_t va = MMIO_LO; ok && va < MMIO_HI; va += 0x100000) {
        ok = cpu_get_phys_page_debug(cs, va) == va;
    }
    nr_mirror_ok = true;
    for (uint32_t pa = DRAM_BASE; nr_mirror_ok && pa < DRAM_BASE + DRAM_SIZE;
         pa += 0x100000) {
        nr_mirror_ok = cpu_get_phys_page_debug(cs, pa | 0x80000000u) == pa;
    }
    for (int i = 0; !nr_mirror_ok && i < nr.nsites; i++) {
        if (nr.sites[i].alias) {
            nr_stub_off(&nr.sites[i]);
            nr.sites[i].fr_done = nr.sites[i].fr_tries = 0;
        }
    }
    nr.va0_iram = cpu_get_phys_page_debug(cs, 0) == IRAM_BASE;
    if (ok != nr.identity || nr.verbose) {
        NRLOG("mmu: sctlr 0x%08x ttbr0 0x%08x -> %s, VA 0 %s", nr.mmu_sctlr,
              nr.mmu_ttbr0, ok ? "identity" : "NOT identity",
              nr.va0_iram ? "= IRAM" : "not IRAM");
    }
    {
        static bool dumped_aliases;
        if (!dumped_aliases) {
            dumped_aliases = true;
            for (uint32_t va = 0x01000000u; va < 0x38000000u; va += 0x100000u) {
                hwaddr pa = cpu_get_phys_page_debug(cs, va);
                if (pa != -1 && pa != va &&
                    pa >= DRAM_BASE && pa < DRAM_BASE + DRAM_SIZE) {
                    NRLOG("mmu dram alias: va 0x%08x -> pa 0x%08x", va, (uint32_t)pa);
                }
            }
        }
    }
    nr.identity = ok;
}

static void nr_tbgen(void *host_pc, uint64_t ram_addr)
{
    uint32_t h = (uint32_t)host_pc & ~0xfffu;

    if (!nr.active || !ram_native(h, 0x1000) || in_exec(h)) {
        return;
    }
    for (int i = 0; i < nr.ntpage; i++) {
        if (nr.tpage[i].host == (void *)h) {
            return;
        }
    }
    if (nr.ntpage == ARRAY_SIZE(nr.tpage)) {
        nr.tpage_overflow = true;   /* flush everything at the next check */
        return;
    }
    nr.tpage[nr.ntpage].host = (void *)h;
    nr.tpage[nr.ntpage].ram = ram_addr & ~0xfffull;
    if (!nr.tpage[nr.ntpage].copy) {
        nr.tpage[nr.ntpage].copy = g_malloc(0x1000);
    }
    memcpy(nr.tpage[nr.ntpage].copy, (void *)h, 0x1000);
    nr.ntpage++;
}

/* Native code may have rewritten pages TCG holds translations for (TCG
 * only sees writes made through its own TLB). Compare and invalidate. */
static void nr_check_tcg_pages(void)
{
    nr.native_dirty = false;
    if (nr.tpage_overflow) {
        nr.tpage_overflow = false;
        nr.ntpage = 0;
        tb_flush(nr.cs);
        return;
    }
    for (int i = 0; i < nr.ntpage; i++) {
        if (memcmp(nr.tpage[i].copy, nr.tpage[i].host, 0x1000)) {
            tb_invalidate_phys_range(nr.tpage[i].ram, nr.tpage[i].ram + 0xfff);
            nr.st.tpage_inval++;
            nr_tpage_drop(nr.tpage[i--].host);
        }
    }
}

/* its translations are gone: no need to compare it any more */
static void nr_tpage_drop(void *host)
{
    for (int i = 0; i < nr.ntpage; i++) {
        if (nr.tpage[i].host == host) {
            typeof(nr.tpage[0]) t = nr.tpage[i];

            nr.tpage[i] = nr.tpage[--nr.ntpage];
            nr.tpage[nr.ntpage] = t;        /* keeps its buffer */
            return;
        }
    }
}

/* ------------------------------------------------------------------ */
/* signals                                                            */

static void nr_host_crash(int sig, siginfo_t *si, ucontext_t *uc)
{
    char buf[256];
    int n = snprintf(buf, sizeof(buf),
                     "[nrun] HOST FAULT sig %d addr %p pc 0x%08x lr 0x%08x "
                     "sp 0x%08x guest-flag %u in_run %d\n", sig, si->si_addr,
                     uc->uc_mcontext->__ss.__pc, uc->uc_mcontext->__ss.__lr,
                     uc->uc_mcontext->__ss.__sp,
                     nr.blob ? nr.blob[B_GUEST / 4] : 0, nr.in_run);
    if (write(2, buf, n)) {
    }
    signal(sig, SIG_DFL);
}

static bool nr_vfp_live;
static void nr_redirect(ucontext_t *uc, int reason)
{
    uc->uc_mcontext->__ss.__pc = (uint32_t)nr.blob +
                                 (nr_vfp_live ? nr.off_exitv : nr.off_exit);
    nr_vfp_live = false;
    uc->uc_mcontext->__ss.__r[0] = reason;
    uc->uc_mcontext->__ss.__cpsr &= ~0x0600fe20u;   /* ARM, no IT, LE */
    nr.blob[B_GUEST / 4] = 0;
}

static void nr_save_context(ucontext_t *uc)
{
    CPUARMState *env = cpu_env(nr.cs);
    uint32_t cpsr = uc->uc_mcontext->__ss.__cpsr;

    memcpy(env->regs, uc->uc_mcontext->__ss.__r, 13 * 4);
    env->regs[13] = uc->uc_mcontext->__ss.__sp;
    env->regs[14] = uc->uc_mcontext->__ss.__lr;
    env->regs[15] = uc->uc_mcontext->__ss.__pc;
    env->thumb = (cpsr >> 5) & 1;
    env->condexec_bits = ((cpsr >> 25) & 3) | ((cpsr >> 8) & 0xfc);
    nr.blob[B_APSR / 4] = cpsr & 0xf80f0000u;
    if (nr.exc_old) {
        memcpy(env->vfp.zregs, uc->uc_mcontext->__fs.__r, 256);
        nr.blob[B_FPSCR / 4] = uc->uc_mcontext->__fs.__fpscr;
    } else {
        nr_vfp_live = true;     /* nr_redirect sends it through exitv */
    }
}

/*
 * iOS 5.1 on the touch 4 ignores sigaltstack(): every signal frame (about
 * 0x1d0 bytes) is pushed at the interrupted sp, which is the GUEST stack while
 * guest code runs.  RetailOS keeps live data below sp while interrupts are
 * masked (the IRQ exit path pops its frame, then still reads it), so:
 *  - faults in guest code are taken as Mach exceptions and kicks suspend the
 *    thread instead (nr_exc_thread, nr_kick): nothing is written to its stack;
 *  - a kick is not even needed while the guest's I bit is set: it is left in
 *    B_KICK and seen at the next trap;
 *  - the remaining signal handlers (host faults, SIGSYS) move to a private
 *    stack at once.
 */
uint32_t nr_sigstk_top;
static volatile int nr_masked;
static uint64_t nr_kick_held, nr_kick_flag;
static void nr_signal(int sig, siginfo_t *si, void *ucv);
void nr_sig_dispatch(int sig, siginfo_t *si, void *ucv);
void nr_sig_stub(int sig, siginfo_t *si, void *ucv);
__asm__(
    ".text\n.align 2\n.arm\n.globl _nr_sig_stub\n_nr_sig_stub:\n"
    "  push {r4, lr}\n"
    "  mov r4, sp\n"
    "  ldr r3, 1f\n"
    "2: add r3, pc, r3\n"
    "  ldr sp, [r3]\n"
    "  bl _nr_sig_dispatch\n"
    "  mov sp, r4\n"
    "  pop {r4, pc}\n"
    "1: .long _nr_sigstk_top - (2b + 8)\n");

void nr_sig_dispatch(int sig, siginfo_t *si, void *ucv)
{
    nr_signal(sig, si, ucv);
}

static uint32_t alt_base, alt_size;
static volatile uint32_t offstk_n, offstk_sig, offstk_pc, offstk_sp, offstk_here;

static inline void nr_check_altstack(int sig, ucontext_t *uc)
{
    uint32_t here = (uint32_t)&here;

    /* counts signal frames that the kernel pushed on a guest stack */
    if (uc->uc_mcontext->__ss.__sp - DRAM_BASE < DRAM_SIZE) {
        offstk_n++;
        offstk_sig = sig;
        offstk_pc = uc->uc_mcontext->__ss.__pc;
        offstk_sp = uc->uc_mcontext->__ss.__sp;
        offstk_here = here;
    }
}

/* The CPU thread stopped (signal, Mach exception or suspension) with the
 * register state in *uc.  Returns 1 if *uc was changed, 0 if not, -1 if this
 * is a fault in host code. */
static int nr_stop_event(int sig, uint32_t addr, ucontext_t *uc, bool mine)
{
    uint32_t pc = uc->uc_mcontext->__ss.__pc;
    uint32_t boff = pc - (uint32_t)nr.blob;
    bool in_blob = boff < 0x1000, in_v = (pc - V_BASE < V_PAGES * 0x1000) ||
                                         (pc - F_BASE < F_SIZE);

    crumb[C_SIG] = sig;
    crumb[C_SIG_PC] = pc;
    crumb[C_SIG_ADDR] = addr;
    crumb[C_SIG_CPSR] = uc->uc_mcontext->__ss.__cpsr;
    crumb[C_SIG_LR] = uc->uc_mcontext->__ss.__lr;
    crumb[C_SIG_SP] = uc->uc_mcontext->__ss.__sp;
    crumb[C_SIG_STAGE] = 1 | (mine << 4) | (nr.in_run << 5) |
                         (nr.blob[B_GUEST / 4] << 6);
    if (sig == KICK_SIG) {
        if (!mine || !nr.in_run) {
            return 0;
        }
        if (in_blob && boff >= nr.off_resume && boff < nr.off_resume_end) {
            nr_redirect(uc, R_KICK);    /* env still holds everything */
            return 1;
        } else if (nr.blob[B_GUEST / 4] && !in_blob && !in_v) {
            nr_save_context(uc);
            nr_redirect(uc, R_KICK);
            return 1;
        }
        nr.blob[B_KICK / 4] = 1;
        return 0;
    }
    if (!mine || !nr.in_run || !nr.blob[B_GUEST / 4] || in_blob || in_v) {
        return -1;
    }
    nr_save_context(uc);
    nr.fault_sig = sig;
    nr.fault_addr = addr;
    nr_redirect(uc, R_FAULT);
    crumb[C_SIG_STAGE] |= 0x100;
    return 1;
}

/* A write by QEMU to a native run-time page. Another thread's trap may just
 * have made the page writable: then there is nothing left to do. */
static bool nr_dyn_signal(uint32_t addr, uint32_t pc)
{
    static uint32_t last, n;

    if (nr_dyn_write(addr)) {
        return true;
    }
    if (!nr_dyn_on || addr < nr.exec_hi || !dyn_page(addr) || dyn_page(pc)) {
        return false;
    }
    n = addr == last ? n + 1 : 0;
    last = addr;
    return n < 100;
}

static void nr_signal(int sig, siginfo_t *si, void *ucv)
{
    ucontext_t *uc = ucv;
    bool mine = nr.thread_init && pthread_equal(pthread_self(), nr.thread);

    nr_check_altstack(sig, uc);
    if ((sig == SIGBUS || sig == SIGSEGV) && nr_dyn_signal((uint32_t)si->si_addr,
                                                 uc->uc_mcontext->__ss.__pc)) {
        return;
    }
    if (nr_stop_event(sig, (uint32_t)si->si_addr, uc, mine) < 0) {
        nr_host_crash(sig, si, uc);
    }
}

/* NANO7_NRUN_HALTPROF=1 (with NANO7_NRUN_PHASELOG): where do the halts go?
 * A halt is charged to the lowest VIC line pending when the guest wakes
 * (64: none, e.g. a kick). The phase log also shows the whole device's CPU
 * use (host_statistics) and this process's threads (task_threads), since a
 * halted vCPU leaves the A4's single core to the main loop and the display. */
static bool hp_on;
static uint64_t hp_t0, hp_ns[65], hp_n[65], hp_ns_last[65], hp_n_last[65];
static struct { mach_port_t name; uint64_t us, sys; } hp_thr[24];
static natural_t hp_ticks[CPU_STATE_MAX];

static inline void hp_halt_begin(void)
{
    if (hp_on) {
        hp_t0 = nr_now();
    }
}

static inline void hp_wake(void)
{
    if (hp_t0) {
        uint64_t dt = nr_now() - hp_t0;
        uint32_t v0 = 0, v1 = 0;
        int line;

        hp_t0 = 0;
        nano7_vic_fast(0x0000, &v0, false);
        nano7_vic_fast(0x1000, &v1, false);
        line = v0 ? __builtin_ctz(v0) : v1 ? 32 + __builtin_ctz(v1) : 64;
        hp_ns[line] += dt;
        hp_n[line]++;
    }
}

static void hp_phase(void)
{
    host_cpu_load_info_data_t cl;
    mach_msg_type_number_t cnt = HOST_CPU_LOAD_INFO_COUNT;
    thread_act_array_t th;
    mach_msg_type_number_t n;
    natural_t d[CPU_STATE_MAX], tot = 0;

    if (host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO,
                        (host_info_t)&cl, &cnt) == KERN_SUCCESS) {
        for (int i = 0; i < CPU_STATE_MAX; i++) {
            d[i] = cl.cpu_ticks[i] - hp_ticks[i];
            hp_ticks[i] = cl.cpu_ticks[i];
            tot += d[i];
        }
        fprintf(stderr, "[nrun-cpu] dev user=%u sys=%u idle=%u nice=%u ticks;",
                d[CPU_STATE_USER], d[CPU_STATE_SYSTEM], d[CPU_STATE_IDLE],
                d[CPU_STATE_NICE]);
    }
    if (task_threads(mach_task_self(), &th, &n) == KERN_SUCCESS) {
        fprintf(stderr, " threads ms:");
        for (mach_msg_type_number_t i = 0; i < n; i++) {
            thread_basic_info_data_t bi;
            mach_msg_type_number_t c = THREAD_BASIC_INFO_COUNT;
            uint64_t us = 0, prev = 0, sys = 0, psys = 0;
            int k;

            if (thread_info(th[i], THREAD_BASIC_INFO, (thread_info_t)&bi,
                            &c) == KERN_SUCCESS) {
                us = (uint64_t)(bi.user_time.seconds + bi.system_time.seconds) *
                     1000000 + bi.user_time.microseconds +
                     bi.system_time.microseconds;
                sys = (uint64_t)bi.system_time.seconds * 1000000 +
                      bi.system_time.microseconds;
            }
            for (k = 0; k < 24 && hp_thr[k].name && hp_thr[k].name != th[i]; k++) {
            }
            if (k < 24) {
                prev = hp_thr[k].name ? hp_thr[k].us : 0;
                psys = hp_thr[k].name ? hp_thr[k].sys : 0;
                hp_thr[k].name = th[i];
                hp_thr[k].us = us;
                hp_thr[k].sys = sys;
            }
            fprintf(stderr, " %s%u(s%u)", nr.thread_init && th[i] ==
                    pthread_mach_thread_np(nr.thread) ? "vcpu=" : "",
                    (unsigned)((us - prev) / 1000), (unsigned)((sys - psys) / 1000));
            mach_port_deallocate(mach_task_self(), th[i]);
        }
        vm_deallocate(mach_task_self(), (vm_address_t)th, n * sizeof(*th));
    }
    fprintf(stderr, "; halts by wake line (ms/n):");
    for (int k = 0; k < 6; k++) {
        uint64_t best = 0;
        int bi = -1;
        for (int i = 0; i < 65; i++) {
            uint64_t v = hp_ns[i] - hp_ns_last[i];
            if (v > best) {
                best = v;
                bi = i;
            }
        }
        if (bi < 0 || best < 1000000) {
            break;
        }
        fprintf(stderr, " %d:%llu/%llu", bi, (unsigned long long)(best / 1000000),
                (unsigned long long)(hp_n[bi] - hp_n_last[bi]));
        hp_ns_last[bi] = hp_ns[bi];
        hp_n_last[bi] = hp_n[bi];
    }
    memcpy(hp_ns_last, hp_ns, sizeof(hp_ns));
    memcpy(hp_n_last, hp_n, sizeof(hp_n));
    fputc('\n', stderr);
}

/* Optional pc sampling (NANO7_NRUN_PROF=1): where does the time go? */
#define PROF_SHIFT 6
static uint32_t *prof_hist, *prof_hist2;
static uint32_t prof_halt;
#define HOST_TEXT_SPAN 0x1000000u       /* this binary: 1 MB page zero, no PIE */
static uint32_t prof_hosthist[HOST_TEXT_SPAN >> 8];
static uint32_t prof_guest, prof_stub, prof_host, prof_other, prof_iram;
/* the main-loop thread (NANO7_NRUN_PROF): running in this binary (by pc
 * bucket), running in a system library (by the caller's bucket, from lr), or
 * not running */
static uint32_t prof_mhost[HOST_TEXT_SPAN >> 8], prof_mlr[HOST_TEXT_SPAN >> 8];
static uint32_t prof_mrun, prof_mlib, prof_mlib_nolr, prof_mwait;
static mach_port_t prof_main_thread;
static uint32_t prof_mlibpc[8192], prof_mlibpc_n;
static uint32_t prof_mfp[HOST_TEXT_SPAN >> 8];
static struct { int32_t no; uint32_t n; } prof_msys[32];
/* stub samples: blob words (0..1023), then veneers, relocated insns, other */
static uint32_t prof_stubhist[1024 + 3];

static void nr_prof_sample(uint32_t pc)
{
    if (!nr.thread_init) {
        prof_other++;
    } else if (pc >= nr.exec_lo && pc < nr.exec_hi) {
        prof_guest++;
        prof_hist[(pc - nr.exec_lo) >> PROF_SHIFT]++;
    } else if (pc - nr.iram_lo < nr.iram_hi - nr.iram_lo) {
        prof_guest++;
        prof_iram++;
    } else if (pc - STUB_BASE < 0x400000) {
        prof_stub++;
        prof_stubhist[pc - STUB_BASE < 0x1000 ? (pc - STUB_BASE) >> 2 :
                      pc - V_BASE < V_PAGES * 0x1000u ? 1024 :
                      pc - G_BASE < G_SIZE ? 1025 : 1026]++;
    } else if (nr.cs && nr.cs->halted) {
        prof_halt++;
    } else {
        prof_host++;
        if (pc - 0x100000u < HOST_TEXT_SPAN) {
            prof_hosthist[(pc - 0x100000u) >> 8]++;
        }
        if (nr.cs) {
            uint32_t gpc = ((CPUARMState *)cpu_env(nr.cs))->regs[15];
            if (gpc >= nr.exec_lo && gpc < nr.exec_hi) {
                prof_hist2[(gpc - nr.exec_lo) >> PROF_SHIFT]++;
            }
        }
    }
}

static void nr_prof_top(FILE *f, uint32_t *h, const char *what)
{
    uint32_t n = (nr.exec_hi - nr.exec_lo) >> PROF_SHIFT;

    fprintf(f, "%s\n", what);
    for (int k = 0; k < 16; k++) {
        uint32_t best = 0, bi = 0;
        for (uint32_t i = 0; i < n; i++) {
            if (h[i] > best && !(h[i] & 0x80000000u)) {
                best = h[i];
                bi = i;
            }
        }
        if (!best) {
            break;
        }
        fprintf(f, "  0x%08x..+0x40  %u\n", nr.exec_lo + (bi << PROF_SHIFT), best);
        h[bi] |= 0x80000000u;   /* shown; keep the count */
    }
    for (uint32_t i = 0; i < n; i++) {
        h[i] &= 0x7fffffffu;
    }
}

static void nr_prof_dump(FILE *f)
{
    if (!prof_hist) {
        return;
    }
    fprintf(f, "\npc samples (one every 10 ms): guest %u (IRAM %u), stubs %u, "
            "host code on the CPU thread %u (+%u halted), other threads %u\n",
            prof_guest, prof_iram, prof_stub, prof_host, prof_halt, prof_other);
    nr_prof_top(f, prof_hist, " native pc:");
    nr_prof_top(f, prof_hist2, " guest pc while in host code (TCG or helpers):");
    fprintf(f, " stubs: veneers %u, relocated guest insns %u, other %u; blob "
            "words (offset from the blob, code at +0x%x):\n", prof_stubhist[1024],
            prof_stubhist[1025], prof_stubhist[1026], B_CODE);
    for (int i = 0; i < 1024; i++) {
        if (prof_stubhist[i]) {
            fprintf(f, "  blob +0x%03x  %u\n", i * 4, prof_stubhist[i]);
        }
    }
    fprintf(f, " main thread: running %u (in this binary %u, in libraries %u by "
            "caller, %u with no caller here), not running %u\n", prof_mrun,
            prof_mrun - prof_mlib - prof_mlib_nolr, prof_mlib, prof_mlib_nolr,
            prof_mwait);
    {
        /* library pcs with no caller in this binary: by the nearest image
         * below (no dladdr: it can walk into the guest's PROT_NONE pages),
         * with the offset's 4 KB page */
        struct { uint32_t img, page, n; } t[96];
        int nt = 0;
        uint32_t m = prof_mlibpc_n < 8192 ? prof_mlibpc_n : 8192;
        uint32_t ni = _dyld_image_count();

        for (uint32_t i = 0; i < m; i++) {
            uint32_t pc = prof_mlibpc[i], best = ~0u, bo = 0;
            int k;

            for (uint32_t j = 0; j < ni; j++) {
                uint32_t h = (uint32_t)(uintptr_t)_dyld_get_image_header(j);
                if (h <= pc && (best == ~0u || pc - h < bo)) {
                    best = j;
                    bo = pc - h;
                }
            }
            for (k = 0; k < nt && !(t[k].img == best && t[k].page == bo >> 12); k++) {
            }
            if (k == nt && nt < 96) {
                t[nt].img = best;
                t[nt].page = bo >> 12;
                t[nt].n = 0;
                nt++;
            }
            if (k < nt) {
                t[k].n++;
            }
        }
        for (int k = 0; k < nt; k++) {
            const char *nm = t[k].img == ~0u ? "?" : _dyld_get_image_name(t[k].img);
            fprintf(f, "  mlib %s +0x%x000  %u\n", strrchr(nm, '/') ?
                    strrchr(nm, '/') + 1 : nm, t[k].page, t[k].n);
        }
    }
    for (int k = 0; k < 32 && prof_msys[k].n; k++) {
        fprintf(f, "  msys r12=%d  %u\n", prof_msys[k].no, prof_msys[k].n);
    }
    for (int pass = 0; pass < 3; pass++) {
        uint32_t *h = pass == 2 ? prof_mfp : pass ? prof_mlr : prof_mhost;

        for (int k = 0; k < 40; k++) {
            uint32_t best = 0, bi = 0;
            for (uint32_t i = 0; i < (HOST_TEXT_SPAN >> 8); i++) {
                if (h[i] > best) {
                    best = h[i];
                    bi = i;
                }
            }
            if (!best) {
                break;
            }
            fprintf(f, "  %s 0x%08x  %u\n", pass == 2 ? "mfp" : pass ? "mlr" : "mhost",
                    0x100000u + (bi << 8), best);
            h[bi] = 0;
        }
    }
    fprintf(f, " host pc (256-byte buckets; symbolize with nm on the Mac):\n");
    for (int k = 0; k < 60; k++) {
        uint32_t best = 0, bi = 0;
        for (uint32_t i = 0; i < HOST_TEXT_SPAN >> 8; i++) {
            if (prof_hosthist[i] > best && !(prof_hosthist[i] & 0x80000000u)) {
                best = prof_hosthist[i];
                bi = i;
            }
        }
        if (!best) {
            break;
        }
        fprintf(f, "  host 0x%08x  %u\n", 0x100000u + (bi << 8), best);
        prof_hosthist[bi] |= 0x80000000u;
    }
    for (uint32_t i = 0; i < HOST_TEXT_SPAN >> 8; i++) {
        prof_hosthist[i] &= 0x7fffffffu;
    }
}

/*
 * Stopping the CPU thread without touching its stack.  Faults in guest code
 * arrive as Mach exceptions on a handler thread; a kick suspends the thread
 * and rewrites its register state.  (Signals would push their frame on the
 * guest stack: see the note at nr_sig_stub.)
 */
static thread_act_t nr_mthread;
static mach_port_t nr_exc_port;
static pthread_mutex_t nr_stop_lock = PTHREAD_MUTEX_INITIALIZER;
static uint64_t nr_exc_n, nr_exc_ns, nr_exc_pass, nr_kick_susp, nr_kick_redir;

static bool nr_get_state(struct __darwin_mcontext32 *mc, bool vfp)
{
    mach_msg_type_number_t n = ARM_THREAD_STATE_COUNT;

    if (thread_get_state(nr_mthread, ARM_THREAD_STATE,
                         (thread_state_t)&mc->__ss, &n) != KERN_SUCCESS) {
        return false;
    }
    if (vfp) {
        n = ARM_VFP_STATE_COUNT;
        if (thread_get_state(nr_mthread, ARM_VFP_STATE,
                             (thread_state_t)&mc->__fs, &n) != KERN_SUCCESS) {
            return false;
        }
    }
    return true;
}

static void nr_set_state(struct __darwin_mcontext32 *mc)
{
    thread_set_state(nr_mthread, ARM_THREAD_STATE, (thread_state_t)&mc->__ss,
                     ARM_THREAD_STATE_COUNT);
}

#pragma pack(4)
typedef struct {
    mach_msg_header_t Head;
    mach_msg_body_t body;
    mach_msg_port_descriptor_t thread, task;
    NDR_record_t NDR;
    exception_type_t exception;
    mach_msg_type_number_t codeCnt;
    integer_t code[2];
    char trailer[128];
} NrExcReq;
typedef struct {
    mach_msg_header_t Head;
    NDR_record_t NDR;
    kern_return_t RetCode;
} NrExcRep;
/* EXCEPTION_STATE (exception_raise_state, id 2402): the thread state comes
 * in the request and goes back in the reply. One trap costs 26 us instead of
 * 66 us on the touch 4 (probe/excprobe.c): no thread_get_state/set_state, no
 * port rights to drop. The VFP registers stay in the hardware (exitv). */
typedef struct {
    mach_msg_header_t Head;
    NDR_record_t NDR;
    exception_type_t exception;
    mach_msg_type_number_t codeCnt;
    integer_t code[2];
    int flavor;
    mach_msg_type_number_t stateCnt;
    natural_t state[144];
    char trailer[128];
} NrExcStReq;
typedef struct {
    mach_msg_header_t Head;
    NDR_record_t NDR;
    kern_return_t RetCode;
    int flavor;
    mach_msg_type_number_t stateCnt;
    natural_t state[144];
} NrExcStRep;
#pragma pack()

static void nr_exc_state_one(NrExcStReq *rq)
{
    NrExcStRep rp;
    struct __darwin_mcontext32 mc;
    ucontext_t uc;
    kern_return_t ret = KERN_FAILURE;
    uint64_t t0;
    bool wr;

    /* reading the clock is a system call on iOS 5: time 1 in 64 */
    t0 = (nr_exc_n & 63) == 0 && nr.stats_path ? nr_now() : 0;
    if (rq->codeCnt == 2 && rq->flavor == ARM_THREAD_STATE &&
        rq->stateCnt == ARM_THREAD_STATE_COUNT) {
        memset(&uc, 0, sizeof(uc));
        uc.uc_mcontext = &mc;
        memcpy(&mc.__ss, rq->state, sizeof(mc.__ss));
        pthread_mutex_lock(&nr_stop_lock);
        wr = rq->exception == EXC_BAD_ACCESS && nr_dyn_write(rq->code[1]);
        if (!nr.blob[B_GUEST / 4]) {
            /* A kick took the thread away while this exception waited for
             * its reply (thread_suspend + thread_set_state in nr_kick): the
             * state in the request is stale. Reply with the live state, or
             * the reply would undo the kick. */
            mach_msg_type_number_t n = ARM_THREAD_STATE_COUNT;
            uint32_t off;

            if (thread_get_state(nr_mthread, ARM_THREAD_STATE,
                                 (thread_state_t)&mc.__ss, &n) == KERN_SUCCESS &&
                ((off = mc.__ss.__pc - (uint32_t)nr.blob) == nr.off_exit ||
                 off == nr.off_exitv)) {
                ret = KERN_SUCCESS;
                nr.st.exc_kicked++;
            } else {
                memcpy(&mc.__ss, rq->state, sizeof(mc.__ss));
            }
        }
        if (ret == KERN_SUCCESS) {
            /* done above */
        } else if (wr) {
            /* The write can be done now. Guest code leaves as for a kick and
             * comes back to it: if it went on from the reply, the reply would
             * undo a kick that comes before the kernel has taken it. (A kick
             * does not move host code and stubs, they go on from here.) */
            nr_stop_event(KICK_SIG, 0, &uc, true);
            ret = KERN_SUCCESS;
        } else {
            int sig = rq->exception == EXC_BAD_INSTRUCTION ? SIGILL : SIGSEGV;
            uint32_t addr = rq->exception == EXC_BAD_ACCESS ? rq->code[1] :
                            mc.__ss.__pc;

            if (nr_stop_event(sig, addr, &uc, true) == 1) {
                ret = KERN_SUCCESS;
            }
        }
        pthread_mutex_unlock(&nr_stop_lock);
    }
    if (ret == KERN_SUCCESS) {
        if (t0) {
            nr_exc_ns += (nr_now() - t0) * 64;
        }
        nr_exc_n++;
    } else {
        nr_exc_pass++;                  /* host fault: let it become a signal */
    }
    rp.Head.msgh_bits = MACH_MSGH_BITS(MACH_MSGH_BITS_REMOTE(rq->Head.msgh_bits), 0);
    rp.Head.msgh_remote_port = rq->Head.msgh_remote_port;
    rp.Head.msgh_local_port = MACH_PORT_NULL;
    rp.Head.msgh_reserved = 0;
    rp.Head.msgh_id = rq->Head.msgh_id + 100;
    rp.NDR = NDR_record;
    rp.RetCode = ret;
    rp.flavor = ARM_THREAD_STATE;
    rp.stateCnt = ARM_THREAD_STATE_COUNT;
    if (ret == KERN_SUCCESS) {
        memcpy(rp.state, &mc.__ss, sizeof(mc.__ss));
    } else {
        memcpy(rp.state, rq->state, sizeof(mc.__ss));
    }
    rp.Head.msgh_size = offsetof(NrExcStRep, state) + ARM_THREAD_STATE_COUNT * 4;
    mach_msg(&rp.Head, MACH_SEND_MSG, rp.Head.msgh_size, 0, MACH_PORT_NULL,
             MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);
}

static void *nr_exc_thread(void *arg)
{
    sigset_t all;

    sigfillset(&all);
    pthread_sigmask(SIG_BLOCK, &all, NULL);
    while (!nr.exc_old) {
        NrExcStReq rq;

        if (mach_msg(&rq.Head, MACH_RCV_MSG, 0, sizeof(rq), nr_exc_port,
                     MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL) == KERN_SUCCESS) {
            nr_exc_state_one(&rq);
        }
    }
    for (;;) {
        NrExcReq rq;
        NrExcRep rp;
        struct __darwin_mcontext32 mc;
        ucontext_t uc;
        kern_return_t ret = KERN_FAILURE;
        uint64_t t0;

        memset(&rq, 0, sizeof(rq));
        if (mach_msg(&rq.Head, MACH_RCV_MSG, 0, sizeof(rq), nr_exc_port,
                     MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL) != KERN_SUCCESS) {
            continue;
        }
        /* reading the clock is a system call on iOS 5: time 1 in 64 */
        t0 = (nr_exc_n & 63) == 0 ? nr_now() : 0;
        memset(&uc, 0, sizeof(uc));
        uc.uc_mcontext = &mc;
        pthread_mutex_lock(&nr_stop_lock);
        if (rq.thread.name == nr_mthread && nr_get_state(&mc, true)) {
            uint32_t pc = mc.__ss.__pc;

            if (!nr.blob[B_GUEST / 4] && pc == (uint32_t)nr.blob + nr.off_exit) {
                ret = KERN_SUCCESS;     /* a kick already took the thread away */
            } else {
                int sig = rq.exception == EXC_BAD_INSTRUCTION ? SIGILL : SIGSEGV;
                uint32_t addr = rq.exception == EXC_BAD_ACCESS ? rq.code[1] : pc;

                if (nr_stop_event(sig, addr, &uc, true) == 1) {
                    nr_set_state(&mc);
                    ret = KERN_SUCCESS;
                }
            }
        }
        pthread_mutex_unlock(&nr_stop_lock);
        if (ret == KERN_SUCCESS) {
            if (t0) {
                nr_exc_ns += (nr_now() - t0) * 64;
            }
            nr_exc_n++;
        } else {
            nr_exc_pass++;              /* host fault: let it become a signal */
        }
        mach_port_deallocate(mach_task_self(), rq.thread.name);
        mach_port_deallocate(mach_task_self(), rq.task.name);
        memset(&rp, 0, sizeof(rp));
        rp.Head.msgh_bits = MACH_MSGH_BITS(MACH_MSGH_BITS_REMOTE(rq.Head.msgh_bits), 0);
        rp.Head.msgh_size = sizeof(rp);
        rp.Head.msgh_remote_port = rq.Head.msgh_remote_port;
        rp.Head.msgh_local_port = MACH_PORT_NULL;
        rp.Head.msgh_id = rq.Head.msgh_id + 100;
        rp.NDR = NDR_record;
        rp.RetCode = ret;
        mach_msg(&rp.Head, MACH_SEND_MSG, sizeof(rp), 0, MACH_PORT_NULL,
                 MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);
    }
    return NULL;
}

static void nr_exc_start(void)
{
    pthread_t th;
    mach_port_t me = mach_task_self();

    nr_mthread = mach_thread_self();
    if (mach_port_allocate(me, MACH_PORT_RIGHT_RECEIVE, &nr_exc_port) ||
        mach_port_insert_right(me, nr_exc_port, nr_exc_port,
                               MACH_MSG_TYPE_MAKE_SEND) ||
        thread_set_exception_ports(nr_mthread, EXC_MASK_BAD_ACCESS |
                                   EXC_MASK_BAD_INSTRUCTION, nr_exc_port,
                                   nr.exc_old ? EXCEPTION_DEFAULT : EXCEPTION_STATE,
                                   ARM_THREAD_STATE)) {
        error_report("nrun: cannot set up the Mach exception port");
        exit(1);
    }
    pthread_create(&th, NULL, nr_exc_thread, NULL);
}

static void *nr_prof_thread(void *arg)
{
    sigset_t all;

    sigfillset(&all);
    pthread_sigmask(SIG_BLOCK, &all, NULL);
    for (;;) {
        struct __darwin_mcontext32 mc;

        usleep(10000);
        pthread_mutex_lock(&nr_stop_lock);
        if (thread_suspend(nr_mthread) == KERN_SUCCESS) {
            if (nr_get_state(&mc, false)) {
                nr_prof_sample(mc.__ss.__pc);
            }
            thread_resume(nr_mthread);
        }
        pthread_mutex_unlock(&nr_stop_lock);
        thread_basic_info_data_t bi;
        mach_msg_type_number_t bc = THREAD_BASIC_INFO_COUNT;

        /* the run state first: a suspended thread reports itself stopped */
        if (prof_main_thread &&
            thread_info(prof_main_thread, THREAD_BASIC_INFO,
                        (thread_info_t)&bi, &bc) == KERN_SUCCESS &&
            bi.run_state != TH_STATE_RUNNING) {
            prof_mwait++;
        } else if (prof_main_thread &&
                   thread_suspend(prof_main_thread) == KERN_SUCCESS) {
            arm_thread_state_t ts;
            mach_msg_type_number_t c = ARM_THREAD_STATE_COUNT;

            if (thread_get_state(prof_main_thread, ARM_THREAD_STATE,
                                        (thread_state_t)&ts, &c) == KERN_SUCCESS) {
                uint32_t pc = ts.__pc, lr = ts.__lr & ~1u;

                prof_mrun++;
                if (pc - 0x100000u < HOST_TEXT_SPAN) {
                    prof_mhost[(pc - 0x100000u) >> 8]++;
                } else if (lr - 0x100000u < HOST_TEXT_SPAN) {
                    prof_mlib++;
                    prof_mlr[(lr - 0x100000u) >> 8]++;
                } else {
                    prof_mlib_nolr++;
                    prof_mlibpc[prof_mlibpc_n++ & 8191] = pc;
                    {
                        int32_t no = (int32_t)ts.__r[12];
                        int k;
                        uint32_t fp = ts.__r[7], sp = ts.__sp;

                        for (k = 0; k < 32 && prof_msys[k].n && prof_msys[k].no != no; k++) {
                        }
                        if (k < 32) {
                            prof_msys[k].no = no;
                            prof_msys[k].n++;
                        }
                        /* the first return address in this binary, by r7 */
                        for (int d = 0; d < 12 && fp >= sp && fp - sp < 0x800000 &&
                             !(fp & 3); d++) {
                            uint32_t ret = ((uint32_t *)(uintptr_t)fp)[1] & ~1u;
                            if (ret - 0x100000u < HOST_TEXT_SPAN) {
                                prof_mfp[(ret - 0x100000u) >> 8]++;
                                break;
                            }
                            fp = ((uint32_t *)(uintptr_t)fp)[0];
                        }
                    }
                }
            }
            thread_resume(prof_main_thread);
        }
    }
    return NULL;
}

static void nr_prof_start(void)
{
    pthread_t th;

    prof_hist = calloc((nr.exec_hi - nr.exec_lo) >> PROF_SHIFT, 4);
    prof_hist2 = calloc((nr.exec_hi - nr.exec_lo) >> PROF_SHIFT, 4);
    {
        thread_act_array_t tl;
        mach_msg_type_number_t n;

        if (task_threads(mach_task_self(), &tl, &n) == KERN_SUCCESS) {
            for (mach_msg_type_number_t i = 0; i < n; i++) {
                if (i == 0 && tl[i] != mach_thread_self()) {
                    prof_main_thread = tl[i];   /* keep this send right */
                } else {
                    mach_port_deallocate(mach_task_self(), tl[i]);
                }
            }
            vm_deallocate(mach_task_self(), (vm_address_t)tl, n * sizeof(*tl));
        }
    }
    pthread_create(&th, NULL, nr_prof_thread, NULL);
}

static void nr_kick(CPUState *cpu)
{
    struct __darwin_mcontext32 mc;
    ucontext_t uc;

    if (!nr.in_run || !nr.thread_init || pthread_equal(pthread_self(), nr.thread)) {
        return;
    }
    /* A stop of the VM does not wait for a trap: before standby the OS spins
     * with interrupts off and never traps again. */
    if (qatomic_read(&nr_masked) && !cpu->stop) {
        nr.blob[B_KICK / 4] = 1;        /* seen at the next trap */
        nr_kick_held++;
        return;
    }
    if (!nr.kick_old && !qatomic_read(&nr.blob[B_GUEST / 4])) {
        /* The thread is in host code (a direct call, the loop): it checks
         * exit_request (set before this hook) in nr_prepare, and the blob's
         * resume path sets B_GUEST before it checks B_KICK. Suspending it
         * here would only cost Mach calls (9 in 10 of them redirected
         * nothing). If B_GUEST became 1 meanwhile, kick as before. */
        qatomic_set(&nr.blob[B_KICK / 4], 1);
        smp_mb();
        if (!qatomic_read(&nr.blob[B_GUEST / 4])) {
            nr_kick_flag++;
            return;
        }
    }
    pthread_mutex_lock(&nr_stop_lock);
    /* The F_BASE stubs never trap, so a kick left in B_KICK there could wait
     * a long time: let the stub (a few dozen instructions) finish first. */
    bool susp = false;
    for (int tries = 0; tries < 16; tries++) {
        if (thread_suspend(nr_mthread) != KERN_SUCCESS) {
            break;
        }
        susp = true;
        if (!nr.in_run || !nr_get_state(&mc, false) ||
            mc.__ss.__pc - F_BASE >= F_SIZE) {
            break;
        }
        thread_resume(nr_mthread);
        susp = false;
        sched_yield();
    }
    if (!susp) {
        nr.blob[B_KICK / 4] = 1;    /* in a stub each time: at the next trap */
    } else {
        nr_kick_susp++;
        memset(&uc, 0, sizeof(uc));
        uc.uc_mcontext = &mc;
        if (nr.in_run && nr_get_state(&mc, false)) {
            uint32_t pc = mc.__ss.__pc, boff = pc - (uint32_t)nr.blob;
            bool resume = boff >= nr.off_resume && boff < nr.off_resume_end;
            bool guest = nr.blob[B_GUEST / 4] && boff >= 0x1000 &&
                         pc - V_BASE >= V_PAGES * 0x1000;

            if ((resume || guest) &&
                (resume || nr_get_state(&mc, nr.exc_old)) &&
                nr_stop_event(KICK_SIG, 0, &uc, true) == 1) {
                nr_set_state(&mc);
                nr_kick_redir++;
            } else {
                nr.blob[B_KICK / 4] = 1;
            }
        }
        thread_resume(nr_mthread);
    }
    pthread_mutex_unlock(&nr_stop_lock);
}

/* A svc of the guest that is not patched goes to the iOS kernel. If iOS has
 * no call of that number it sends SIGSYS, to the first thread that takes it:
 * only the CPU's may, so that the report below has the right pc. */
static void __attribute__((constructor)) nr_sigsys_off(void)
{
    sigset_t set;

    sigemptyset(&set);
    sigaddset(&set, SIGSYS);
    pthread_sigmask(SIG_BLOCK, &set, NULL);
}

static void nr_thread_init(CPUState *cs)
{
    static const int sigs[] = { SIGSEGV, SIGBUS, SIGILL, SIGSYS, SIGTRAP,
                                SIGFPE, SIGEMT, KICK_SIG };
    struct sigaction sa;
    sigset_t set;
    stack_t ss;

    nr.cs = cs;
    nr.thread = pthread_self();
    ss.ss_sp = g_malloc(256 * 1024);
    ss.ss_size = 256 * 1024;
    ss.ss_flags = 0;
    sigaltstack(&ss, NULL);
    alt_base = (uint32_t)ss.ss_sp;
    alt_size = ss.ss_size;
    nr_sigstk_top = (alt_base + alt_size - 64) & ~15u;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = nr_sig_stub;
    sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sigfillset(&sa.sa_mask);
    sigemptyset(&set);
    for (int i = 0; i < ARRAY_SIZE(sigs); i++) {
        sigaction(sigs[i], &sa, NULL);
        sigaddset(&set, sigs[i]);
    }
    pthread_sigmask(SIG_UNBLOCK, &set, NULL);
    nr_exc_start();
    nr.thread_init = true;
    nr_tscan = atoi(getenv("NANO7_NRUN_TSCAN") ?: "");
    if (nr.stats_path) {
        nr_clk_calibrate();
        NRLOG("one clock read costs %llu ns (taken out of the timed calls)",
              (unsigned long long)nr_tick_ns(nr_clk_cost));
    }
    if (getenv("NANO7_NRUN_PROF")) {
        nr_bus_prof = true;
        nr_prof_start();
    }
}

/* ------------------------------------------------------------------ */
/* activation                                                         */

static void nr_load_hints(const char *path)
{
    gchar *data = NULL;
    gsize len = 0;
    uint32_t hdr[4];

    if (!path || !g_file_get_contents(path, &data, &len, NULL) || len < 16) {
        NRLOG("no hint file: 16-bit Thumb sites stay on the signal path");
        return;
    }
    memcpy(hdr, data, 16);
    if (hdr[0] != 0x3148524e || len < 16 + 2 * ((hdr[3] + 7) / 8)) {
        NRLOG("bad hint file '%s'", path);
        g_free(data);
        return;
    }
    nr.hint_lo = hdr[1];
    nr.hint_hi = hdr[2];
    nr.hint_start = (uint8_t *)data + 16;
    nr.hint_target = nr.hint_start + (hdr[3] + 7) / 8;
    /* optional second block (mkiram.py): IRAM code */
    {
        gsize off = 16 + 2 * ((hdr[3] + 7) / 8);

        if (len >= off + 16) {
            memcpy(hdr, data + off, 16);
            if (hdr[0] == 0x3148524e &&
                len >= off + 16 + 2 * ((hdr[3] + 7) / 8)) {
                nr.ihint_lo = hdr[1];
                nr.ihint_hi = hdr[2];
                nr.ihint_start = (uint8_t *)data + off + 16;
                nr.ihint_target = nr.ihint_start + (hdr[3] + 7) / 8;
            }
        }
    }
}

static void nr_load_sites(const char *path)
{
    FILE *f = path ? fopen(path, "r") : NULL;
    char line[160];
    /* IRAM code natively: on by default since 2026-12-19 (resumed
     * snapshot A/B: Done -> home 9.69 -> 6.91 s, no guest abort in the
     * runs). A 12-03 cold boot with it on hit a guest data abort, not
     * re-tested: cold boot stalls in the bootrom on this branch either way.
     * NANO7_NRUN_IRAM_NATIVE=0 keeps IRAM code on TCG. */
    const char *ie = getenv("NANO7_NRUN_IRAM_NATIVE");
    bool iram = !ie || atoi(ie);

    if (!f) {
        NRLOG("cannot read site list '%s': native execution off", path ?: "");
        exit(1);
    }
    while (fgets(line, sizeof(line), f)) {
        unsigned a, b, c, d;
        char src;

        if (strncmp(line, "M nano6", 7) == 0) {
            nr.nano6 = true;
        } else if (sscanf(line, "X %x %x", &a, &b) == 2) {
            nr.exec_lo = a;
            nr.exec_hi = b;
        } else if (sscanf(line, "I %x %x", &a, &b) == 2) {
            if (iram) {
                nr.iram_lo = a;
                nr.iram_hi = b;
            }
        } else if (sscanf(line, "V %x", &a) == 1) {
            nr.vfp_fn = a;
        } else if (sscanf(line, "C %x", &a) == 1) {
            nr.iram_copy = a;
        } else if (sscanf(line, "S %x %u %u %x %c", &a, &b, &c, &d, &src) == 5) {
            NrSite *s = (!iram && in_iram(a)) ? NULL :
                        nr_new_site(a, b, c, d, src);
            if (s) {
                s->pending = 1;
            }
        }
    }
    fclose(f);
    NRLOG("site list: %d sites, exec 0x%08x-0x%08x, IRAM 0x%08x-0x%08x",
          nr.nsites, nr.exec_lo, nr.exec_hi, nr.iram_lo, nr.iram_hi);
}

static void nr_setup_vfp(void)
{
    uint32_t fn = nr.vfp_fn;

    nr.vfp_ok = false;
    if (nr.nano6) {
        /* Nano 6 lazy VFP context switch (0x22005974 -> 0x083a10d4):
         * current TCB at [0x22009a14], VFP owner at [0x22007900],
         * save area at [tcb + 0x30], IRQ nesting byte at [0x220078e0]. */
        if (rd32(0x220059c4u) == 0x22009a14u &&
            rd32(0x220059c8u) == 0x22007900u &&
            rd32(0x22005980u) == 0xe5901030u &&
            rd32(0x22004a8cu) == 0x220078e0u) {
            nr.vfp_cur_ptr = 0x22009a14u;
            nr.vfp_owner_ptr = 0x22007900u;
            nr.vfp_off_area = 0x30u;
            nr.vfp_ok = true;
            NRLOG("nano6 lazy VFP: cur [0x%08x], owner [0x%08x], area +0x%x, nesting [0x220078e0]",
                  nr.vfp_cur_ptr, nr.vfp_owner_ptr, nr.vfp_off_area);
        } else {
            NRLOG("nano6 lazy VFP handler not recognised at 0x22005974");
        }
        return;
    }
    if (!fn || !in_exec(fn) || rd32(fn + 4) != 0xe59f404c ||
        (rd32(fn + 0xc) & 0xfffff000) != 0xe5900000 ||
        (rd32(fn + 0x48) & 0xfffff000) != 0xe5d00000) {
        NRLOG("lazy VFP switch not recognised at 0x%08x: VFP tasks may "
              "see each other's registers", fn);
        return;
    }
    nr.vfp_cur_ptr = rd32(fn + 0x58);
    nr.vfp_off_area = rd32(fn + 0xc) & 0xfff;
    nr.vfp_off_en = rd32(fn + 0x48) & 0xfff;
    nr.vfp_ok = ram_native(nr.vfp_cur_ptr, 4);
    /*
     * fn+0x1c ldr r5, =owner; +0x20 ldr r0, [r4]; +0x24 ldr r1, [r5];
     * +0x28 cmp r0, r1; +0x2c beq: with owner == current the switch only
     * sets FPEXC.EN from the task's enable byte (fn+0x48, +0x4c).
     */
    nr.vfp_owner_ptr = 0;
    if (rd32(fn + 0x1c) == 0xe59f503c && rd32(fn + 0x20) == 0xe5940000 &&
        rd32(fn + 0x24) == 0xe5951000 && rd32(fn + 0x28) == 0xe1500001 &&
        rd32(fn + 0x2c) == 0x0a000004 && ram_native(rd32(fn + 0x60), 4)) {
        nr.vfp_owner_ptr = rd32(fn + 0x60);
    }
    {
        const char *ev = getenv("NANO7_NRUN_VFPSAME_SLOW");
        nr.vfp_same_slow = ev && ev[0] == '1';
    }
    nr.vfp_same_ok = nr.vfp_ok && nr.vfp_owner_ptr && !nr.vfp_same_slow;
    NRLOG("lazy VFP: current task at [0x%08x], area +0x%x, enable +0x%x, "
          "owner at [0x%08x]%s", nr.vfp_cur_ptr, nr.vfp_off_area, nr.vfp_off_en,
          nr.vfp_owner_ptr, nr.vfp_same_slow ? " (always inject)" : "");
}

/* On a wake from standby DRAM is there at once, but the OS still has to copy
 * its IRAM code back, and that would undo a patch made there before. Its
 * header at the start of DRAM says standby until the copy is done
 * (0x08161b18). Should it ever stay, go on after 2 s. */
static bool nr_resuming(void)
{
    if (nr.nano6 || rd32(DRAM_BASE) != 0x68696265) {
        if (nr_resume_t0) {
            NRLOG("resume: the OS had its IRAM code back after %u us",
                  (unsigned)((nr_now() - nr_resume_t0) / 1000));
            nr_resume_t0 = 0;
        }
        return false;
    }
    if (!nr_resume_t0) {
        nr_resume_t0 = nr_now();
    }
    return nr_now() - nr_resume_t0 < 2000000000ull;
}

/* the OS image is in place (the first traced sites read back) and the
 * guest's page table is the identity map native execution relies on */
static bool nr_ready(CPUState *cs)
{
    CPUARMState *env = cpu_env(cs);
    int ok = 0;

    if (nr_resuming()) {
        return false;
    }

    /* the OS image is there once the first traced site reads back */
    for (int i = 0; i < nr.nsites; i++) {
        NrSite *s = &nr.sites[i];
        if (s->src != 'r' && nr_site_there(s)) {
            ok++;
        }
    }
    static unsigned fails;

    if (ok < nr.nsites * 9 / 10) {
        if ((fails++ & 0xfff) == 0) {
            NRLOG("not active yet at pc 0x%08x: %d of %d sites read back",
                  (uint32_t)env->regs[15], ok, nr.nsites);
        }
        return false;
    }
    nr_check_mmu(cs);
    if (!nr.identity) {
        if ((fails++ & 0xfff) == 0) {
            uint32_t bad = 0;
            uint64_t got = 0;

            for (uint32_t va = DRAM_BASE; va < DRAM_BASE + DRAM_SIZE; va += 0x100000) {
                if ((got = cpu_get_phys_page_debug(cs, va)) != va) {
                    bad = va;
                    break;
                }
            }
            if (!bad && (got = cpu_get_phys_page_debug(cs, IRAM_BASE)) != IRAM_BASE) {
                bad = IRAM_BASE;
            }
            if (!bad) {
                for (uint32_t va = MMIO_LO; va < MMIO_HI; va += 0x100000) {
                    if ((got = cpu_get_phys_page_debug(cs, va)) != va) {
                        bad = va;
                        break;
                    }
                }
            }
            NRLOG("not active yet at pc 0x%08x: page table not identity "
                  "(sctlr 0x%08x ttbr0 0x%08x ttbcr 0x%08x dacr 0x%08x; "
                  "VA 0x%08x -> 0x%08llx, secure %d el %d)", (uint32_t)env->regs[15],
                  nr.mmu_sctlr, nr.mmu_ttbr0,
                  (uint32_t)env->cp15.tcr_el[arm_is_secure(env) ? 3 : 1],
                  (uint32_t)A32_BANKED_CURRENT_REG_GET(env, dacr),
                  bad, (unsigned long long)got, arm_is_secure(env),
                  arm_current_el(env));
        }
        return false;
    }
    return true;
}

/* From here on TCG has little to do. What it translated while the OS booted,
 * up to 8 MB, goes back to the host. */
static void nr_tcg_drop(CPUState *cs, run_on_cpu_data d)
{
    uintptr_t a = ROUND_UP((uintptr_t)tcg_ctx->code_gen_ptr, 0x1000);
    uintptr_t end = ((uintptr_t)tcg_ctx->code_gen_buffer +
                     tcg_ctx->code_gen_buffer_size) & ~(uintptr_t)0xfff;

    if (a < end) {
        madvise((void *)a, end - a, MADV_FREE);
    }
}

static void nr_tcg_flush(CPUState *cs)
{
    qemu_mutex_lock_iothread();
    tb_flush(cs);
    async_safe_run_on_cpu(cs, nr_tcg_drop, RUN_ON_CPU_NULL);
    qemu_mutex_unlock_iothread();
}

static bool nr_activate(CPUState *cs)
{
    CPUARMState *env = cpu_env(cs);
    int late = 0, bytier[3] = { 0 }, merged = 0;
    uint32_t pads = 0;

    if (!nr_ready(cs)) {
        return false;
    }
    nr_tcg_flush(cs);
    nr_build_blob(env, NULL);
    nr.active = true;
    nano7_os_native = true;
    nr.npending = 0;
    for (int i = 0; i < nr.nsites; i++) {
        NrSite *s = &nr.sites[i];

        if (!nr_site_there(s)) {
            s->pending = 1;
            nr.npending++;
            late++;
            nr_hold_page(s->addr);
            continue;
        }
        s->pending = 0;
        nr_install(s);
        if (nr.verbose && in_iram(s->addr)) {
            NRLOG("IRAM site: pc 0x%08x %s%u enc 0x%x tier %d patch 0x%08x "
                  "return 0x%08x", s->addr, s->thumb ? "T" : "A", s->len * 8,
                  s->enc, s->tier, s->patch_addr, s->resume_pc);
        }
        bytier[s->tier]++;
        merged += s->tier == TIER_D && s->len == 2;
        pads = pads * 31 + s->ret_lr;
        pads = pads * 31 + (in_g(s->resume_pc) ? s->resume_pc : 0);
    }
    nr.g_run = nr.g_next;
    nr.n_run = nr.n_next;
    nr_setup_vfp();
    nr.st.t_start = nr_now();
    NRLOG("active at pc 0x%08x: %d sites direct (%d merged 16-bit), %d trap, "
          "%d unpatched, %d waiting for run-time code", (uint32_t)env->regs[15],
          bytier[TIER_D], merged, bytier[TIER_S], bytier[TIER_NONE], late);
    /* a saved state depends on it (nr_leave): the same in every version, but
     * for sites added at the end of the list */
    NRLOG("return pads 0x%08x-0x%08x, 0x%08x-0x%08x, sum 0x%08x", G_BASE,
          nr.g_run, N_BASE, nr.n_run, pads);
    return true;
}

/* After a guest reboot (nano7_nrun_guest_reset): the OS is loaded again,
 * so put the patches back. A site whose code is not there yet (written at
 * run time, e.g. the IRAM driver) waits as a pending site, as at the first
 * activation.
 * On a wake from standby DRAM is ready at once, but the OS first restores
 * cp15 and copies its IRAM code back over iBoot. Patches put in during that
 * copy were made from half-old code, or copied over again, and the OS ran
 * into them: wait until every site is back. */
static bool nr_reactivate(CPUState *cs)
{
    int n = 0, late = 0;

    for (int i = 0; nr_standby && i < nr.nsites; i++) {
        NrSite *s = &nr.sites[i];

        if (s->patched &&
            memcmp((void *)s->patch_addr, s->saved, s->patch_len)) {
            return false;
        }
    }
    if (!nr_ready(cs)) {
        return false;
    }
    nr_tcg_flush(cs);
    for (int i = 0; i < nr.nsites; i++) {
        NrSite *s = &nr.sites[i];

        if (!s->patched) {
            continue;
        }
        if (memcmp((void *)s->patch_addr, s->saved, s->patch_len)) {
            s->patched = 0;
            if (!s->pending) {
                s->pending = 1;
                nr.npending++;
            }
            nr_hold_page(s->addr);
            late++;
            continue;
        }
        nr_apply(s);
        n++;
    }
    nr.active = true;
    nano7_os_native = true;
    nr_rebooted = false;
    NRLOG("active again after the guest reboot at pc 0x%08x: %d sites patched "
          "again, %d waiting for their code", (uint32_t)cpu_env(cs)->regs[15],
          n, late);
    return true;
}

/* ------------------------------------------------------------------ */
/* dispatcher                                                         */

static bool vfp_needs_inject(CPUARMState *env)
{
    unsigned mode = env->uncached_cpsr & CPSR_M;
    uint32_t cur;

    if (nr.nano6) {
        if (!nr.vfp_ok || (env->cp15.cpacr_el1 & 0xf00000u) ||
            mode != ARM_CPU_MODE_SVC || (env->daif & PSTATE_I) ||
            *(uint8_t *)0x220078e0u != 0) {
            return false;
        }
        cur = rd32(nr.vfp_cur_ptr);
        if (!ram_native(cur, 0x34)) {
            return false;
        }
        return rd32(cur + nr.vfp_off_area) != 0;
    }
    if (!nr.vfp_ok || (env->vfp.xregs[ARM_VFP_FPEXC] & (1u << 30)) ||
        (mode != ARM_CPU_MODE_USR && mode != ARM_CPU_MODE_SYS) ||
        (env->daif & PSTATE_I)) {
        return false;
    }
    cur = rd32(nr.vfp_cur_ptr);
    if (!ram_native(cur, 0x40)) {
        return false;
    }
    return rd32(cur + nr.vfp_off_area) && *(uint8_t *)(cur + nr.vfp_off_en);
}

/* The cpu loop may now take an interrupt, or the VM may stop. The copies that
 * nr_activate makes come back at the same addresses in the next run, so the
 * guest may keep those in its stack frames and in a saved state. A copy made
 * later (a promoted site) does not: give the guest its own pc instead.
 * nr_prepare gets from there back into the copy. */
static inline int nr_leave(CPUARMState *env)
{
    uint32_t pc = env->regs[15];
    NrSite *q = occ_at(pc);

    if (q && q->kind == K_ISLE && q->patched && q->patch_addr == pc &&
        q->post_enc) {
        /* stopped between a site's b.n and the branch on the island: the
         * site is still to do. The guest's own code has the middle of an
         * instruction here, and a saved state holds that code. */
        env->regs[15] = nr.sites[q->post_enc - 1].addr;
    } else if (pc - nr.g_run < nr.g_next - nr.g_run ||
               pc - nr.n_run < nr.n_next - nr.n_run) {
        uint32_t to = g_guest_pc(pc, env->thumb);

        nr.st.leave_g++;
        if (to) {
            env->regs[15] = to;
        } else {
            nr.st.leave_bad++;
        }
    }
    return P_LOOP;
}

/* An interrupt as arm_cpu_do_interrupt_aarch32 takes it here (no monitor
 * mode, no high vectors, ARM handlers), without the way out to the cpu loop
 * and back in. NANO7_NRUN_IRQ_SLOW=1: the cpu loop does it, as before; =2:
 * QEMU's code does it as well, and the outcomes are compared. */
static bool nr_irq_entry(CPUARMState *env)
{
    unsigned b = nr_ret_bank[env->uncached_cpsr & CPSR_M];
    uint32_t spsr;

    if (b > 4 || (env->cp15.scr_el3 & SCR_IRQ) ||
        (A32_BANKED_CURRENT_REG_GET(env, sctlr) & (SCTLR_V | SCTLR_TE | SCTLR_EE))) {
        return false;
    }
    spsr = cpsr_read(env);
    if (b != 4) {
        env->banked_r13[b] = env->regs[13];
        env->banked_r14[b] = env->regs[14];
        env->banked_spsr[b] = env->spsr;
        env->regs[13] = env->banked_r13[4];
    }
    env->spsr = spsr;
    env->condexec_bits = 0;
    env->uncached_cpsr = (env->uncached_cpsr & ~(CPSR_M | CPSR_E | CPSR_IL | CPSR_J)) |
                         ARM_CPU_MODE_IRQ;
    env->daif |= CPSR_A | CPSR_I;
    env->thumb = 0;
    env->regs[14] = env->regs[15] + 4;
    env->regs[15] = A32_BANKED_CURRENT_REG_GET(env, vbar) + 0x18;
    nr_hf_dirty = 1;
    return true;
}

/* the interrupt that could be taken now is the tick, and it would only count */
static bool nr_tick_due(CPUARMState *env)
{
    uint32_t b0 = 0, b1 = 0;
    bool r;

    if (nr.nano6 || nr_tick_code < 0 || !nano7_vic_fast(0, &b0, false) || b0 != 1u << 8 ||
        !nano7_vic_fast(0x1000, &b1, false) || b1) {
        return false;
    }
    qemu_mutex_lock_iothread();
    nr_tick_sp = env->regs[13];
    nr_tick_poll = true;
    r = nano7_tick_due();
    nr_tick_poll = false;
    qemu_mutex_unlock_iothread();
    return r;
}

static uint32_t nr_irq_n, nr_irq_bad;

static bool nr_take_irq(CPUState *cs)
{
    CPUARMState *env = cpu_env(cs);
    static int mode = -1;

    if (mode < 0) {
        const char *e = getenv("NANO7_NRUN_IRQ_SLOW");

        mode = e ? atoi(e) : 0;
    }
    if (mode == 1) {
        return false;
    }
    if (mode == 2 && nr_irq_n < 20000) {
        CPUARMState *was = g_memdup2(env, sizeof(*env)), *fast;
        bool ok = nr_irq_entry(env);

        fast = g_memdup2(env, sizeof(*env));
        memcpy(env, was, sizeof(*env));
        if (ok) {
            nr_exception(cs, EXCP_IRQ, 0);
            /* not state: the hflags, and what nr_exception itself sets */
            fast->hflags = env->hflags;
            fast->exception = env->exception;
            if (memcmp(fast, env, sizeof(*env)) && nr_irq_bad++ < 8) {
                NRLOG("interrupt entry differs from QEMU's, pc 0x%08x mode 0x%x",
                      (uint32_t)was->regs[15], was->uncached_cpsr & CPSR_M);
                for (unsigned i = 0; i < sizeof(*env) / 4; i++) {
                    if (((uint32_t *)fast)[i] != ((uint32_t *)env)[i]) {
                        NRLOG("  + 0x%x: 0x%08x, QEMU 0x%08x", i * 4,
                              ((uint32_t *)fast)[i], ((uint32_t *)env)[i]);
                    }
                }
            }
            if (++nr_irq_n % 5000 == 0) {
                NRLOG("%u interrupt entries compared, %u differ", nr_irq_n, nr_irq_bad);
            }
        }
        g_free(was);
        g_free(fast);
        return ok;
    }
    if (!nr_irq_entry(env)) {
        return false;
    }
    nr_irq_n++;
    return true;
}

/*
 * New code. After writing some, a program asks the OS to write the data
 * cache back for that range (svc 0x46 with ip = 6, or 7: and to invalidate
 * it); the loader of the home-made apps does, when it has put its hooks into
 * functions of the OS. The cache operations of the guest are not carried out
 * here (K_NOP), so do what the host needs before it runs that code.
 */
static void nr_code_written(uint32_t a, uint32_t n)
{
    const uint32_t r[2][2] = { { nr.exec_lo, nr.exec_hi }, { nr.iram_lo, nr.iram_hi } };

    for (int i = 0; i < 2; i++) {
        uint32_t lo = MAX(a, r[i][0]), hi = MIN((uint64_t)a + n, r[i][1]);

        if (lo < hi) {
            nr_flush(lo & ~63u, ((hi + 63) & ~63u) - (lo & ~63u));
            if (nr.st.code_sync++ < 24) {
                NRLOG("code written: 0x%08x, %u bytes", lo, hi - lo);
            }
        }
    }
}

/* Bring env to a point where native execution can (re)start.
 * P_ENTER: go; P_LOOP: the cpu loop has work; P_TCG: TCG must run the
 * instruction at pc; P_HALT. */
static int nr_prepare(CPUState *cs)
{
    CPUARMState *env = cpu_env(cs);

    for (int guard = 0; guard < 8; guard++) {
        uint32_t pc = env->regs[15], ir;
        NrSite *s;

        /* exception vector that is "ldr pc, [pc, #n]": follow it here */
        if (!env->thumb && ((nr.va0_iram && pc < 0x40) || pc - IRAM_BASE < 0x40)) {
            uint32_t h = IRAM_BASE + (pc & 0x3f), insn = rd32(h);

            if ((pc & 0x3f) == 0x0c || (pc & 0x3f) == 0x10) {
                static int nlog;
                if (nlog++ < 6) {
                    NRLOG("guest %s abort: lr 0x%08x spsr 0x%08x dfar 0x%08x "
                          "dfsr 0x%x ifar 0x%08x ifsr 0x%x sp_usr 0x%08x",
                          (pc & 0x3f) == 0x10 ? "data" : "prefetch",
                          (unsigned)env->regs[14], (unsigned)env->spsr,
                          (unsigned)(env->cp15.dfar_s | env->cp15.dfar_ns), (unsigned)(env->cp15.dfsr_s | env->cp15.dfsr_ns),
                          (unsigned)(env->cp15.ifar_s | env->cp15.ifar_ns), (unsigned)(env->cp15.ifsr_s | env->cp15.ifsr_ns),
                          (unsigned)env->banked_r13[0]);
                    ring_dump();
                }
            }
            if ((insn & 0xfffff000) == 0xe59ff000) {
                uint32_t t = rd32(h + 8 + (insn & 0xfff));
                env->thumb = t & 1;
                env->regs[15] = pc = t & ~1u;
                nr.st.vec_hle++;
                ring_add('V', pc, env->regs[14], env->spsr);
                if (!nr.nano6 && (h & 0x3f) == 8 && (env->regs[12] & ~1u) == 6) {
                    nr_code_written(env->regs[0], env->regs[1]);
                }
            } else if ((insn & 0xff000000) == 0xea000000) {
                int32_t off = ((int32_t)(insn << 8) >> 6) + 8;
                uint32_t t = h + (uint32_t)off;
                env->thumb = 0;
                env->regs[15] = pc = t;
                nr.st.vec_hle++;
                ring_add('V', pc, env->regs[14], env->spsr);
            }
        }
        /* inside a patch (not at its start): finish the pair by hand */
        s = nr.dispatch_old || may_be_interior(pc) ? occ_at(pc) : NULL;
        if (s && s->patched && pc != s->patch_addr && s->tier == TIER_D) {
            int a;

            if (s->kind == K_ISLE) {        /* in the copy, the same place */
                env->regs[15] = s->resume_pc + (pc - s->patch_addr);
                continue;
            }
            if (pc == s->addr) {
                a = nr_emulate(cs, s, EMU_SKIP_PRE);
            } else if (s->post_mem) {
                env->thumb = 1;
                a = memop_exec(cs, s->post_enc, true, 2, pc) ? A_RESUME : A_TCG;
                env->regs[15] = a == A_RESUME ? pc + 2 : pc;
            } else {
                env->regs[15] = s->resume_pc & ~1u;
                a = A_RESUME;
            }
            if (a == A_TCG) {
                return P_TCG;
            }
            if (a == A_HALT) {
                return P_HALT;
            }
            continue;
        }
        if (qatomic_read(&cs->exit_request)) {
            return nr_leave(env);
        }
        ir = qatomic_read(&cs->interrupt_request);
        if ((ir & ~(CPU_INTERRUPT_HARD | CPU_INTERRUPT_FIQ)) ||
            ((ir & CPU_INTERRUPT_HARD) && !(env->daif & PSTATE_I)) ||
            ((ir & CPU_INTERRUPT_FIQ) && !(env->daif & PSTATE_F))) {
            bool irq = !(ir & ~CPU_INTERRUPT_HARD);
            int r;

            if (irq && nr_tick_due(env)) {
                continue;
            }
            r = nr_leave(env);
            if (irq && nr_take_irq(cs)) {
                continue;
            }
            nr.st.irq_exits++;
            return r;
        }
        if (!eligible(pc)) {
            return P_LOOP;
        }
        if (env->condexec_bits) {
            return P_TCG;
        }
        if (vfp_needs_inject(env)) {
            if (nr.nano6) {
                /* Direct C VFP context switch (exact equivalent of 0x22005974 ->
                 * 0x083a10d4). Nano 6's Undef handler validates that [pc] is a
                 * coproc instruction, so blind EXCP_UDEF injection would panic. */
                uint32_t cur = rd32(nr.vfp_cur_ptr);
                uint32_t owner = rd32(nr.vfp_owner_ptr);
                uint32_t new_area = rd32(cur + nr.vfp_off_area);

                QEMU_BUILD_BUG_ON(sizeof(env->vfp.zregs[0]) != 16);
                if (cur != owner) {
                    uint32_t old_area = (owner && ram_native(owner, 0x34)) ?
                                        rd32(owner + nr.vfp_off_area) : 0;
                    if (old_area && ram_native(old_area, 0x94)) {
                        uint32_t fpexc = env->vfp.xregs[ARM_VFP_FPEXC] | (1u << 30);
                        env->vfp.xregs[ARM_VFP_FPEXC] = fpexc;
                        *(uint32_t *)(old_area + 0x04u) = fpexc;
                        *(uint32_t *)(old_area + 0x08u) = nr.blob[B_FPSCR / 4];
                        *(uint32_t *)(old_area + 0x0cu) = env->vfp.xregs[ARM_VFP_FPINST];
                        *(uint32_t *)(old_area + 0x10u) = env->vfp.xregs[ARM_VFP_FPINST2];
                        memcpy((void *)(old_area + 0x14u), &env->vfp.zregs[0], 128);
                    }
                    if (new_area && ram_native(new_area, 0x94)) {
                        env->vfp.xregs[ARM_VFP_FPEXC] = rd32(new_area + 0x04u);
                        nr.blob[B_FPSCR / 4] = rd32(new_area + 0x08u);
                        vfp_set_fpscr(env, nr.blob[B_FPSCR / 4]);
                        env->vfp.xregs[ARM_VFP_FPINST] = rd32(new_area + 0x0cu);
                        env->vfp.xregs[ARM_VFP_FPINST2] = rd32(new_area + 0x10u);
                        memcpy(&env->vfp.zregs[0], (void *)(new_area + 0x14u), 128);
                    }
                    *(uint32_t *)nr.vfp_owner_ptr = cur;
                    nr.st.vfp_inject++;
                } else {
                    nr.st.vfp_same++;
                }
                env->cp15.cpacr_el1 |= 0xc0f00000u;
                nr_hf_dirty = 1;
                continue;
            }
            if (pc == nr.vfp_last_pc && nr.progress == nr.vfp_last_enter) {
                if (++nr.vfp_repeat > 4) {
                    NRLOG("lazy VFP injection loops at 0x%08x: disabled", pc);
                    nr.vfp_ok = false;
                    continue;
                }
            } else {
                nr.vfp_last_pc = pc;
                nr.vfp_last_enter = nr.progress;
                nr.vfp_repeat = 0;
            }
            if (nr.vfp_owner_ptr && !nr.vfp_same_slow &&
                rd32(nr.vfp_owner_ptr) == rd32(nr.vfp_cur_ptr)) {
                /* the handler would only set FPEXC.EN (enable byte != 0) */
                env->vfp.xregs[ARM_VFP_FPEXC] |= 1u << 30;
                nr_hf_dirty = 1;        /* VFPEN, for TCG */
                nr.st.vfp_same++;
                continue;
            }
            nr.st.vfp_inject++;
            nr_exception(cs, EXCP_UDEF, syn_uncategorized());
            continue;
        }
        nr.blob[B_APSR / 4] = flags_from_env(env);
        env->regs[15] = pc | env->thumb;
        qatomic_set(&nr_masked, (env->daif & PSTATE_I) != 0);
        return P_ENTER;
    }
    return P_LOOP;
}

/* hand exactly one guest instruction (at env->regs[15]) to TCG */
static bool nr_tcg_step(CPUState *cs)
{
    CPUARMState *env = cpu_env(cs);
    uint32_t pc = env->regs[15];

    if (in_g(pc)) {
        error_report("nrun: TCG step requested inside relocated code "
                     "0x%08x (sig %d addr 0x%08x) thumb %d it 0x%x cpsr 0x%08x "
                     "exit_action %d loop_repeat %d", pc, nr.fault_sig,
                     nr.fault_addr, (int)env->thumb, (unsigned)env->condexec_bits,
                     (unsigned)cpsr_read(env), nr.exit_action, nr.loop_repeat);
        ring_dump();
        nr_dump_stats(true);
        abort();
    }
    for (uint32_t a = pc; a <= pc + 2; a += 2) {
        NrSite *s = occ_at(a);
        if (s && s->patched) {
            nr_unpatch(s);
            g_assert(nr.nrepatch < ARRAY_SIZE(nr.repatch));
            nr.repatch[nr.nrepatch++] = s;
        }
    }
    cs->cflags_next_tb = (curr_cflags(cs) & ~CF_COUNT_MASK) | CF_NO_GOTO_TB |
                         CF_NO_GOTO_PTR | 1;
    nr.st.tcg_steps++;
    pc_hist_add(PH_STEP, pc);
    return false;
}

/* SIGILL / SIGSEGV / SIGBUS taken in native code.
 * 0: go on natively; 1: back to the cpu loop; 2: TCG step. */
static int nr_handle_fault(CPUState *cs)
{
    CPUARMState *env = cpu_env(cs);
    uint32_t pc = env->regs[15], enc;
    unsigned len;
    NrSite *s;
    int a;

    if (nr.fault_sig == SIGSYS) {
        error_report("nrun: UNPATCHED SVC reached the iOS kernel near pc "
                     "0x%08x (r12 %u). Add it to the site list.", pc,
                     (unsigned)env->regs[12]);
        for (int i = 0; i < 16; i += 4) {
            fprintf(stderr, "[nrun]   r%-2d %08x %08x %08x %08x\n", i,
                    env->regs[i], env->regs[i + 1], env->regs[i + 2],
                    env->regs[i + 3]);
        }
        for (uint32_t a = (pc & ~15u) - 16; a < (pc & ~15u) + 32; a += 4) {
            fprintf(stderr, "[nrun]   %08x: %08x\n", a, rd32(a));
        }
        s = site_at(pc - 2);
        if (s) {
            fprintf(stderr, "[nrun]   site 0x%08x tier %d patched %d at 0x%08x "
                    "+%d nopatch %d resume 0x%08x hits %u %u\n", s->addr,
                    s->tier, s->patched, s->patch_addr, s->patch_len,
                    s->nopatch, s->resume_pc, (unsigned)s->hits_d,
                    (unsigned)s->hits_s);
        }
        ring_dump();
        nr_dump_stats(true);
        abort();
    }
    if (!eligible(pc)) {
        nr.st.sig_exec++;
        pc_hist_add(PH_EXEC, pc & ~0xfffu);     /* by page */
        return nr.fault_sig != SIGILL && nr_dyn_enter(pc) ? 0 : 1;
    }
    ring_add('S', pc, nr.fault_addr, cpsr_read(env));
    if (!in_exec(pc) && !in_g(pc)) {
        return nr_dyn_trap(cs, pc);
    }
    if (in_g(pc) && nr.fault_sig != SIGILL) {
        /* a relocated instruction touched memory that is not mapped here
         * (VA 0, the high alias, a device): TCG runs the original */
        uint32_t orig = g_map_orig(pc);

        if (orig) {
            env->regs[15] = orig;
            nr.st.sig_other++;
            pc_hist_add(PH_OTHER, orig);
            return 2;
        }
    }
    if (in_g(pc) && nr.fault_sig == SIGILL) {
        error_report("nrun: undefined instruction in relocated code at "
                     "0x%08x thumb %d cpsr 0x%08x spsr 0x%08x lr 0x%08x", pc,
                     (int)env->thumb, (unsigned)cpsr_read(env),
                     (unsigned)env->spsr, (unsigned)env->regs[14]);
        for (uint32_t a = (pc & ~15u) - 16; a < (pc & ~15u) + 32; a += 4) {
            fprintf(stderr, "[nrun]   %08x: %08x\n", a, rd32(a));
        }
        for (int i = 0; i < nr.nsites; i++) {
            if ((nr.sites[i].ret_lr & ~15u) == (pc & ~15u) ||
                (nr.sites[i].resume_pc & ~15u) == (pc & ~15u)) {
                fprintf(stderr, "[nrun]   pad of site 0x%08x thumb %d\n",
                        nr.sites[i].addr, nr.sites[i].thumb);
            }
        }
        ring_dump();
        nr_dump_stats(true);
        exit(3);
    }
    s = site_at(pc);
    enc = (s && s->tier == TIER_S) ? s->enc : read_enc(pc, env->thumb, &len);
    if (s && s->tier == TIER_S) {
        len = s->len;
    }
    if (nr.verbose && nr.iram_hi && in_iram(pc) && (!s || !s->hits_s)) {
        NRLOG("IRAM fault: pc 0x%08x %s%u enc 0x%x cpsr 0x%08x "
              "lr 0x%08x sig %d addr 0x%08x tier %d", pc,
              env->thumb ? "T" : "A", len * 8, enc, cpsr_read(env),
              (unsigned)env->regs[14], nr.fault_sig, nr.fault_addr,
              s ? s->tier : TIER_NONE);
    }
    if (nr.fault_sig == SIGILL) {
        nr.st.sig_ill++;
    } else if (nr.fault_addr - pc < 4) {
        /* the page is not executable (held, or beyond the image) */
        nr.st.sig_exec++;
        pc_hist_add(PH_EXEC, pc);
        if (nr.verbose && nr.st.sig_exec < 50) {
            NRLOG("exec fault at pc 0x%08x -> TCG", pc);
        }
        return 2;
    } else {
        NrMemOp m;

        if (!memop_decode(enc, env->thumb, len, env->regs, pc, &m)) {
            if (nr.fault_addr == pc || nr.fault_addr == pc + 2) {
                nr.st.sig_exec++;
                pc_hist_add(PH_EXEC, pc);
            } else {
                nr.st.sig_other++;
                pc_hist_add(PH_OTHER, pc | 1);   /* odd: memop_decode failed */
            }
            if (nr.verbose && nr.st.sig_other + nr.st.sig_exec < 200) {
                NRLOG("fault sig %d addr 0x%08x at pc 0x%08x enc 0x%x -> TCG",
                      nr.fault_sig, nr.fault_addr, pc, enc);
            }
            return 2;
        }
        nr.st.sig_mmio++;
    }
    if (!s) {
        s = nr_new_site(pc, len, env->thumb, enc, 'd');
        if (!s) {
            return 2;
        }
        if (env->condexec_bits) {
            s->nopatch = 1;         /* inside an IT block */
        }
    }
    s->hits_s++;
    nr.st.s_calls[s->kind]++;
    if (s->kind == K_NOP && s->tier == TIER_NONE && !env->condexec_bits) {
        nr_install(s);
        return 0;
    }
    if (s->tier == TIER_NONE && !s->nopatch && !nr.tier_s_only && in_exec(pc) &&
        nr.promote_after && s->hits_s >= nr.promote_after) {
        /* run it this once the slow way, then never trap here again */
        uint32_t cond_bits = env->condexec_bits;

        a = nr_emulate(cs, s, 0);
        env->condexec_bits = cond_bits;
        if (!nr_patch_direct(s) && !nr_patch_isle(s)) {
            s->nopatch = 1;
        } else {
            nr.st.promoted++;
            if (nr.verbose) {
                NRLOG("promoted 0x%08x (%s, %s%u) after %u traps", s->addr,
                      kind_name[s->kind], s->thumb ? "T" : "A", s->len * 8,
                      (unsigned)s->hits_s);
            }
        }
    } else {
        uint32_t cond_bits = env->condexec_bits;

        /* tier D here means the site's own halfword was reached directly
         * (4-byte previous neighbour): only the site itself runs */
        a = nr_emulate(cs, s, s->tier == TIER_D ? EMU_SKIP_PRE : 0);
        /* a trap inside an IT block: the block goes on after it */
        if (cond_bits && a == A_RESUME && s->kind != K_SVC && s->kind != K_ERET &&
            s->kind != K_LDM_ERET) {
            unsigned it = cond_bits;
            it = (it & 7) ? ((it & 0xe0) | ((it << 1) & 0x1f)) : 0;
            env->condexec_bits = it;
        }
    }
    if (a == A_TCG) {
        return 2;
    }
    if (a == A_HALT) {
        nr.do_halt = true;
        hp_halt_begin();
        return 1;
    }
    return 0;
}

/* called from the veneer trap on the host stack; 0 = resume natively */
static uint32_t nr_site_c(uint32_t vidx)
{
    CPUState *cs = nr.cs;
    CPUARMState *env = cpu_env(cs);
    NrSite *s = &nr.sites[nr.vsite[vidx]];
    uint64_t t0 = 0;
    bool timed = nr.stats_path && (s->hits_d & 63) == 0;
    int a, p;

    nr_hf_fix(env);
    if (timed) {
        t0 = nr_ticks();
        memset(nr_ts, 0, sizeof(nr_ts));
        nr_ts[0] = t0;
    }
    flags_to_env(env, nr.blob[B_APSR / 4]);
    crumb[C_SITE] = s->addr;
    nr.progress++;
    ring_add('D', s->addr, env->regs[14], cpsr_read(env));
    s->hits_d++;
    nr.st.d_calls[s->kind]++;
    {
        static uint32_t seen;
        if (0 && offstk_n != seen && seen < 8) {
            stack_t cur;
            seen = offstk_n;
            sigaltstack(NULL, &cur);
            NRLOG("signal %u handled OFF the alternate stack (%u so far): pc 0x%08x "
                  "sp 0x%08x handler sp 0x%08x; altstack now %p+0x%x flags 0x%x",
                  offstk_sig, offstk_n, offstk_pc, offstk_sp, offstk_here,
                  cur.ss_sp, (unsigned)cur.ss_size, cur.ss_flags);
        }
    }
    if (!nr.nano6 && (s->addr == 0x0862b7bc || s->addr == 0x0862b7e0)) {
        /* debug: IRQ frame sanity (saved pc at frame + 0x3c) */
        static int nbad;
        uint32_t fr = env->regs[0];
        if (fr - DRAM_BASE < DRAM_SIZE - 0x40) {
            uint32_t v = rd32(fr + 0x3c);
            if (!in_exec(v) && !in_g(v) && v - IRAM_BASE >= IRAM_SIZE && nbad++ < 4) {
                NRLOG("IRQ frame 0x%08x at %s has saved pc 0x%08x (spsr 0x%08x)"
                      " task [0x%08x]", fr,
                      s->addr == 0x0862b7bc ? "entry" : "exit", v, rd32(fr),
                      rd32(0x0890b950));
                for (int i = 0; i < 0x44; i += 16) {
                    NRLOG("  +%02x: %08x %08x %08x %08x", i, rd32(fr + i),
                          rd32(fr + i + 4), rd32(fr + i + 8), rd32(fr + i + 12));
                }
                /* a Darwin signal frame ends in mcontext: es[3] ss[17] fs[65] */
                for (int i = 0; i < 20; i += 4) {
                    uint32_t b = fr + 0x40 - 260 - 68 - 12 + i * 4;
                    NRLOG("  mctx? %08x: %08x %08x %08x %08x", b, rd32(b),
                          rd32(b + 4), rd32(b + 8), rd32(b + 12));
                }
                ring_dump();
            }
        }
    }
    uint64_t t1 = nr_tscan ? nr_ticks() : 0;
    nr_ts[1] = t1;
    nr_timed_mm = timed && s->kind == K_MEM;
    nr_mm_locked = false;
    nr_mm_clk_in = 0;
    a = nr_emulate(cs, s, 0);
    if (a == A_RESUME) {
        nr_poll(env->regs[13]);
    }
    uint64_t te = timed ? nr_ticks() : 0;
    nr_ts[6] = te;
    nr_timed_mm = false;
    if (a == A_RESUME) {
        p = nr_prepare(cs);
        if (p == P_ENTER) {
            if (timed) {
                uint64_t tn = nr_ticks();
                nr_ts[7] = tn;
                /* every read in an interval is part of it: te and tn, and
                 * for a sampled device access its b0, b1, b2 */
                unsigned ci = nr_mm_clk_in;
                uint64_t emul = nr_work_ns(te - t0, ci + 1);
                uint64_t prep = nr_work_ns(tn - te, 1);
                unsigned k = nr_mm_locked;

                nr.st.t_d[s->kind] += emul + prep;
                nr.st.n_d_timed[s->kind]++;
                if (s->kind == K_MEM) {
                    mm_emul_ns += emul;
                    mm_prep_ns += prep;
                    mm_n++;
                    mm_by_n[k]++;
                    mm_by_ns[k] += emul + prep;
                    hadd(mm_hist, emul + prep);
                    if (k) {
                        mm_lk_ns += nr_mm_lock;
                        mm_rw_ns += nr_mm_rw;
                    }
                }
                if (nr_tscan) {
                    uint64_t prev = 0;

                    fprintf(stderr, "[nrun:tscan] %c%c %08x", k ? 'L' : '-',
                            "msRMcelLfwntph"[s->kind], s->addr);
                    if (s->kind == K_MEM) {
                        fprintf(stderr, " pa %08x%s", nr_mm_pa, nr_mm_wr ? " w" : "r");
                    }
                    for (int i = 0; i < 8; i++) {
                        if (nr_ts[i]) {
                            if (prev) {
                                fprintf(stderr, " %d:%llu", i,
                                        (unsigned long long)nr_tick_ns(nr_ts[i] - prev));
                            }
                            prev = nr_ts[i];
                        }
                    }
                    fputc('\n', stderr);
                }
            }
            return 0;
        }
        a = p == P_TCG ? A_TCG : p == P_HALT ? A_HALT : A_LOOP;
    }
    /* the caller reloads the flags from the slot */
    nr.blob[B_APSR / 4] = flags_from_env(env);
    nr.exit_action = a;
    return R_HELPER;
}

/* A compact counter checkpoint. Full stats sort and write large histograms,
 * which would perturb short windows such as Done -> home. */
static void nr_phase_log(uint64_t now)
{
    uint64_t direct = 0, timed_ns = 0, timed_n = 0;

    for (int k = 0; k < K_NKIND; k++) {
        direct += nr.st.d_calls[k];
        timed_ns += nr.st.t_d[k];
        timed_n += nr.st.n_d_timed[k];
    }
    fprintf(stderr, "[nrun-phase] guest_ns=%" PRId64 " wall_ns=%" PRIu64
            " exec=%" PRIu64 " irq=%" PRIu64 " mmio_signal=%" PRIu64
            " direct=%" PRIu64 " direct_sample_ns=%" PRIu64 " direct_sample_n=%" PRIu64
            " guest=%u iram=%u host=%u halted=%u stubs=%u ticks=%u,%u,%u\n",
            nano7_now_ns(), now, nr.st.sig_exec, nr.st.irq_exits + nr_irq_n,
            nr.st.sig_mmio, direct, timed_ns, timed_n, prof_guest, prof_iram,
            prof_host, prof_halt, prof_stub, nr_ticks_run, nr_ticks_idle,
            nr_ticks_no);
    if (hp_on) {
        hp_phase();
    }
    nr.phase_next = now + 1000000000;
}

static bool nr_loop(CPUState *cs)
{
    CPUARMState *env = cpu_env(cs);
    uint32_t pc0 = env->regs[15];
    bool advanced = false;

    hp_wake();
    for (;;) {
        int p, r;
        uint64_t t0;

        nr.blob[B_KICK / 4] = 0;
        nr.in_run = 1;
        p = nr_prepare(cs);
        if (p != P_ENTER) {
            nr.in_run = 0;
            if (p == P_TCG) {
                return nr_tcg_step(cs);
            }
            if (p == P_HALT) {
                nr.do_halt = true;
                hp_halt_begin();
                return true;
            }
            /* the cpu loop should now take an interrupt or move to TCG; if
             * it keeps coming back with nothing changed, let TCG step */
            if (!eligible(env->regs[15])) {
                return advanced || env->regs[15] != pc0;
            }
            if (eligible(env->regs[15])) {
                /* "nothing changed" means no guest code ran in between: a
                 * polling loop comes back to the same pc after real work */
                static uint32_t last_progress;
                if (env->regs[15] == nr.last_loop_pc &&
                    nr.progress == last_progress) {
                    if (++nr.loop_repeat > 3) {
                        nr.loop_repeat = 0;
                        return nr_tcg_step(cs);
                    }
                } else {
                    nr.last_loop_pc = env->regs[15];
                    last_progress = nr.progress;
                    nr.loop_repeat = 0;
                }
            }
            return true;
        }
        nr.st.enters++;
        nr.progress++;
        crumb[C_ENTERS] = nr.st.enters;
        crumb[C_ENTER_PC] = env->regs[15];
        crumb[C_STAGE] = 1;
        advanced = true;
        r = nr.enter();
        nr_hf_fix(env);
        nr.in_run = 0;
        crumb[C_STAGE] = 2;
        nr.native_dirty = true;
        /* reading the clock is a system call on iOS 5: time 1 exit in 64 */
        t0 = (nr.st.enters & 63) == 0 ? nr_now() : 0;
        env->regs[15] &= ~1u;
        flags_to_env(env, nr.blob[B_APSR / 4]);
        if (t0 && t0 - nr.st.t_last_dump > 30000000000ull) {
            nr_dump_stats(false);
        }
        if (t0 && nr.phase_next && t0 >= nr.phase_next) {
            nr_phase_log(t0);
        }
        switch (r) {
        case R_KICK:
            nr.st.sig_kick++;
            nr.st.t_sig += 0;
            continue;
        case R_FAULT:
            r = nr_handle_fault(cs);
            if (t0) {
                nr.st.t_sig += (nr_now() - t0) * 64;
            }
            if (r == 0) {
                continue;
            }
            return r == 1 ? true : nr_tcg_step(cs);
        default:
            if (nr.exit_action == A_TCG) {
                return nr_tcg_step(cs);
            }
            if (nr.exit_action == A_HALT) {
                nr.do_halt = true;
                hp_halt_begin();
                return true;
            }
            continue;
        }
    }
}

static bool nr_try(CPUState *cs)
{
    CPUARMState *env = cpu_env(cs);
    uint32_t pc = env->regs[15];
    bool r;

    if (!nr.enabled) {
        return false;
    }
    if (!nr.thread_init) {
        nr_thread_init(cs);
    }
    while (nr.nrepatch) {
        nr_apply(nr.repatch[--nr.nrepatch]);
    }
    if (!nr.active) {
        static unsigned outside;

        if (!in_os_image(pc) && (outside++ & 0xfffff) == 0x80000) {
            NRLOG("not active yet: pc 0x%08x outside the OS image", pc);
        }
        if (!in_os_image(pc) ||
            !(nr_rebooted ? nr_reactivate(cs) : nr_activate(cs))) {
            return false;
        }
        nr.blob[B_CFN / 4] = (uint32_t)nr_site_c;
    }
    if (nr.npending && page_held(pc)) {
        nr_check_pending();
    }
    if (!eligible(pc) && !(pc < 0x40 && nr.va0_iram) && pc - IRAM_BASE >= 0x40 &&
        !occ_at(pc) && !nr_dyn_enter(pc)) {
        if (nr.native_dirty) {
            nr_check_tcg_pages();
            nr.st.tcg_trans++;
        }
        nano7_vcpu_polls = false;
        return false;
    }
    if (!nr.mmu_valid ||
        nr.mmu_sctlr != (uint32_t)A32_BANKED_CURRENT_REG_GET(env, sctlr) ||
        nr.mmu_ttbr0 != (uint32_t)A32_BANKED_CURRENT_REG_GET(env, ttbr0)) {
        nr_check_mmu(cs);
    }
    if (!nr.identity) {
        error_report("nrun: guest page table is not the identity map; "
                     "native execution cannot continue");
        nr_dump_stats(true);
        abort();
    }
    nr.blob[B_FPSCR / 4] = vfp_get_fpscr(env);
    nano7_vcpu_polls = true;
    r = nr_loop(cs);
    vfp_set_fpscr(env, nr.blob[B_FPSCR / 4]);
    arm_rebuild_hflags(env);
    if (!r || !eligible(env->regs[15])) {
        if (nr.native_dirty) {
            nr_check_tcg_pages();
            nr.st.tcg_trans++;
        }
    }
    if (nr.do_halt) {
        nr.do_halt = false;
        cpu_loop_exit(cs);              /* halted, it runs its timers, too */
    }
    return r;
}

static bool nr_pc_hook(CPUState *cs, uint64_t pc)
{
    if (!nr.active) {
        return false;
    }
    if (eligible(pc)) {
        return true;
    }
    if (nr_dyn_on && pc >= nr.exec_hi) {
        NrDyn *d = dyn_page(pc);

        if (d && !d->wait) {
            return true;                /* nr_try looks at the page */
        }
    }
    pc_hist_add(PH_TCGPG, (uint32_t)pc & ~0xfffu);
    return false;
}

/* ------------------------------------------------------------------ */
/* statistics                                                         */

static int cmp_site_hits(const void *a, const void *b)
{
    const NrSite *x = *(NrSite *const *)a, *y = *(NrSite *const *)b;
    uint64_t hx = x->hits_s * 100 + x->hits_d, hy = y->hits_s * 100 + y->hits_d;

    return hx < hy ? 1 : hx > hy ? -1 : 0;
}

static void nr_dump_stats(bool final)
{
    FILE *f;
    uint64_t now = nr_now(), sig = 0, dir = 0;
    NrSite **v;
    double d_ns, d_total = 0;

    nr.st.t_last_dump = now;
    if (!nr.stats_path || !nr.active) {
        return;
    }
    if (final) {
        /* IRAM as the OS left it (for planning native IRAM execution).
         * Not every 30 s: glib waits for the disk, 45 ms with the CPU
         * thread, which the user sees */
        gchar *ip = g_strdup_printf("%s.iram", nr.stats_path);
        g_file_set_contents(ip, (const char *)IRAM_BASE, 0x4000, NULL);
        g_free(ip);
    }
    f = fopen(nr.stats_path, "w");
    if (!f) {
        return;
    }
    sig = nr.st.sig_kick + nr.st.sig_mmio + nr.st.sig_ill + nr.st.sig_exec +
          nr.st.sig_other;
    for (int k = 0; k < K_NKIND; k++) {
        dir += nr.st.d_calls[k];
    }
    fprintf(f, "nrun statistics%s, %.1f s since activation\n",
            final ? " (final)" : "", (now - nr.st.t_start) / 1e9);
    fprintf(f, "native entries        %" PRIu64 "\n", nr.st.enters);
    fprintf(f, "signal traps          %" PRIu64 "  (kick %" PRIu64 ", mmio %"
            PRIu64 ", undefined %" PRIu64 ", exec %" PRIu64 ", other %" PRIu64
            ")\n", sig, nr.st.sig_kick, nr.st.sig_mmio, nr.st.sig_ill,
            nr.st.sig_exec, nr.st.sig_other);
    fprintf(f, "  handler time (excl. kernel)  %.3f s\n", nr.st.t_sig / 1e9);
    {
        int in = 0, gone = 0;
        uint32_t at = 0;

        for (int i = 0; i < nr.nsites; i++) {
            NrSite *p = &nr.sites[i];

            if (p->patched && memcmp((void *)p->patch_addr, p->patch, p->patch_len)) {
                gone++;
                at = p->patch_addr;
            } else {
                in += p->patched;
            }
        }
        fprintf(f, "patches               %d in place, %d overwritten by the "
                "guest (last 0x%08x), %d sites waiting\n", in, gone, at,
                nr.npending);
    }
    fprintf(f, "direct calls          %" PRIu64 "\n", dir);
    for (int k = 0; k < K_NKIND; k++) {
        if (nr.st.d_calls[k] || nr.st.s_calls[k]) {
            d_ns = nr.st.n_d_timed[k] ?
                   (double)nr.st.t_d[k] / nr.st.n_d_timed[k] : 0;
            d_total += nr.st.d_calls[k] * d_ns / 1e9;
            fprintf(f, "  %-9s direct %12" PRIu64 " (%6.0f ns each)   signal %10"
                    PRIu64 "\n", kind_name[k], nr.st.d_calls[k], d_ns,
                    nr.st.s_calls[k]);
        }
    }
    fprintf(f, "  direct calls total  ~%.3f s\n", d_total);
    fprintf(f, "device accesses       read %" PRIu64 " write %" PRIu64
            " (timer reads without the lock %" PRIu64 ", interrupt controller "
            "without the lock %" PRIu64 ")\n",
            nr.st.mmio_r, nr.st.mmio_w, nr.st.mmio_fast, nr.st.mmio_vic);
    fprintf(f, "  bus: %" PRIu64 " locked accesses (%" PRIu64 " timed), "
            "lock wait %.0f ns, device model %.0f ns each\n", mb_n, mb_sn,
            mb_sn ? (double)mb_lock_ns / mb_sn : 0,
            mb_sn ? (double)mb_rw_ns / mb_sn : 0);
    fprintf(f, "  device model time by page (bit 0 = write; per access = mean of the "
            "timed ones; lock and device: below the median / 90%%):\n");
    for (int i = 0; i < 64 && dev_cost[i].n; i++) {
        if (dev_cost[i].sn) {
            double each = (double)dev_cost[i].ns / dev_cost[i].sn;

            fprintf(f, "    0x%08x %8u x %6.0f ns = %6.2f s (max %.0f us; "
                    "lock < %llu / %llu, device < %llu / %llu ns)\n",
                    dev_cost[i].page, dev_cost[i].n, each, each * dev_cost[i].n / 1e9,
                    dev_cost[i].max / 1e3,
                    (unsigned long long)h_pct(dev_cost[i].lk, 50),
                    (unsigned long long)h_pct(dev_cost[i].lk, 90),
                    (unsigned long long)h_pct(dev_cost[i].rw, 50),
                    (unsigned long long)h_pct(dev_cost[i].rw, 90));
        }
    }
    fprintf(f, "\n");
    fprintf(f, "  locked timer reads by offset:");
    for (int i = 0; i < 1024; i++) {
        if (tmr_off_n[i] > 1000) {
            fprintf(f, " 0x%03x %u", i * 4, tmr_off_n[i]);
        }
    }
    fprintf(f, "\n");
    fprintf(f, "  nr_mem: MMIO window %" PRIu64 ", translated %" PRIu64
            " (%.0f ns per walk; %" PRIu64 " of them RAM)\n", win_n, xl_n,
            xl_n ? (double)xl_ns / xl_n : 0, xl_ram);
    fprintf(f, "  mmio direct (timed %" PRIu64 "): emulate %.0f ns, "
            "nr_prepare %.0f ns each\n", mm_n,
            mm_n ? (double)mm_emul_ns / mm_n : 0,
            mm_n ? (double)mm_prep_ns / mm_n : 0);
    fprintf(f, "    (clock reads taken out, %.0f ns each) no lock %" PRIu64 " x %.0f ns; "
            "locked %" PRIu64 " x %.0f ns (lock %.0f, device %.0f)\n",
            (double)nr_tick_ns(nr_clk_cost), mm_by_n[0],
            mm_by_n[0] ? (double)mm_by_ns[0] / mm_by_n[0] : 0,
            mm_by_n[1], mm_by_n[1] ? (double)mm_by_ns[1] / mm_by_n[1] : 0,
            mm_by_n[1] ? (double)mm_lk_ns / mm_by_n[1] : 0,
            mm_by_n[1] ? (double)mm_rw_ns / mm_by_n[1] : 0);
    fprintf(f, "    handler time: below the median %llu, p90 %llu, p99 %llu ns\n",
            (unsigned long long)h_pct(mm_hist, 50), (unsigned long long)h_pct(mm_hist, 90),
            (unsigned long long)h_pct(mm_hist, 99));
    fprintf(f, "TCG single steps      %" PRIu64 "\n", nr.st.tcg_steps);
    fprintf(f, "native->TCG switches  %" PRIu64 "  (stale pages dropped %"
            PRIu64 ")\n", nr.st.tcg_trans, nr.st.tpage_inval);
    fprintf(f, "exits for interrupts  %" PRIu64 "\n", nr.st.irq_exits);
    fprintf(f, "interrupts taken here %u\n", nr_irq_n);
    fprintf(f, "ticks without one     %u running, %u idle; %u asked for it\n",
            nr_ticks_run, nr_ticks_idle, nr_ticks_no);
    fprintf(f, "  pc moved out of a run-time copy  %" PRIu64 " (not known %"
            PRIu64 ")\n", nr.st.leave_g, nr.st.leave_bad);
    fprintf(f, "vector shortcuts      %" PRIu64 "\n", nr.st.vec_hle);
    fprintf(f, "device reads in stubs %u\n", nr_fastrd_hits);
    fprintf(f, "I2C, touch transfers  %u in one call, %u by the guest's driver\n",
            nr_hle_n, nr_hle_no);
    fprintf(f, "counted with _PROF    %u svc 0x46, %u VFP switches in stubs\n",
            nr_svc46_n, nr_vfpsw_n);
    fprintf(f, "fill, twiddle 16, 32, over  %u, %u, %u, %u in C; %u, %u, %u, %u "
            "by the guest\n", nr.st.fn[0][1], nr.st.fn[1][1], nr.st.fn[2][1],
            nr.st.fn[3][1], nr.st.fn[0][0], nr.st.fn[1][0], nr.st.fn[2][0],
            nr.st.fn[3][0]);
    fprintf(f, "light calls           %" PRIu64 " (declined %" PRIu64
            ", sites given back %" PRIu64 ")\n", nr_light_ok, nr_light_fail,
            nr_light_off);
    if (nr.st.alias_stub || nr.st.reg_stub) {
        fprintf(f, "DRAM mirror in stubs  %u\nplain registers in stubs %u\n",
                nr.st.alias_stub, nr.st.reg_stub);
    }
    fprintf(f, "16-bit sites by way of an island  %" PRIu64 "\n", nr.st.isles);
    fprintf(f, "run-time code pages   made native %u, written to %u, left to TCG "
            "%u, given up %u; traps in them: memory %u, svc %u\n", nr.st.dyn_in,
            nr.st.dyn_out, nr.st.dyn_no, nr.st.dyn_off, nr.st.dyn_mem,
            nr.st.dyn_svc);
    fprintf(f, "lazy-VFP injections   %" PRIu64 " (owner already current, only enabled: %" PRIu64 ")\n",
            nr.st.vfp_inject, nr.st.vfp_same);
    fprintf(f, "eret in C             A/F change %" PRIu64 ", lazy VFP %" PRIu64
            ", new pc %" PRIu64 ", other %" PRIu64 "\n",
            nr.st.eret_c[0], nr.st.eret_c[1], nr.st.eret_c[2], nr.st.eret_c[3]);
    fprintf(f, "kicks: held while the guest masks IRQs %" PRIu64 ", by "
            "suspending the thread %" PRIu64 " (%" PRIu64 " redirected), "
            "flag only (thread in host code) %" PRIu64 "\n",
            nr_kick_held, nr_kick_susp, nr_kick_redir, nr_kick_flag);
    fprintf(f, "Mach exceptions handled %" PRIu64 " (%.1f us each in the "
            "handler), passed on %" PRIu64 "; signal frames pushed on a guest "
            "stack %u\n", nr_exc_n, nr_exc_n ? nr_exc_ns / 1e3 / nr_exc_n : 0.0,
            nr_exc_pass, (unsigned)offstk_n);
    fprintf(f, "sites                 %d (%" PRIu64 " promoted at run time)\n",
            nr.nsites, nr.st.promoted);
    {
        uint32_t at = 0;
        unsigned n = nr_astray(&at);

        fprintf(f, "go on inside a patch  %u%s", n, n ? "" : "\n");
        if (n) {
            fprintf(f, " (0x%08x)\n", at);
        }
    }
    fprintf(f, "exception path        %s; DRAM mirror %s (%" PRIu64 " from the TLB, "
            "%" PRIu64 " page walks); sites through a neighbour's copy %" PRIu64 ", neighbours left alone %" PRIu64 "; exceptions already answered by a kick %" PRIu64 "\n",
            nr.exc_old ? "EXCEPTION_DEFAULT" : "EXCEPTION_STATE",
            nr.alias_old ? "page walk" : "TLB", nr.st.alias_fast, xl_n,
            nr.st.fused, nr.st.apart, nr.st.exc_kicked);
    if (nr.cs) {
        CPUARMState *penv = cpu_env(nr.cs);

        fprintf(f, "pmu                   pmcr 0x%08x cnten 0x%08x "
                "(exceptions without the lock %" PRIu64 ")\n",
                (uint32_t)penv->cp15.c9_pmcr, (uint32_t)penv->cp15.c9_pmcnten,
                nr.st.exc_nolock);
    }
    v = g_new(NrSite *, nr.nsites);
    for (int i = 0; i < nr.nsites; i++) {
        v[i] = &nr.sites[i];
    }
    qsort(v, nr.nsites, sizeof(v[0]), cmp_site_hits);
    fprintf(f, "\nhottest sites (signal traps weigh 100x):\n");
    for (int i = 0; i < nr.nsites && i < 60; i++) {
        NrSite *s = v[i];
        if (!s->hits_s && !s->hits_d) {
            break;
        }
        fprintf(f, "  0x%08x %s%-2u %-9s tier %c%s signal %9" PRIu64
                " direct %11" PRIu64 "  enc %x\n", s->addr,
                s->thumb ? "T" : "A", s->len * 8, kind_name[s->kind],
                s->tier == TIER_D ? 'D' : s->tier == TIER_S ? 'S' : '-',
                s->nopatch ? "!" : " ", s->hits_s, s->hits_d, s->enc);
    }
    g_free(v);
    {
        static const char *const what[PH_N] = {
            "signal 'other' (odd pc: undecodable; even: relocated code)",
            "signal 'exec' (by page when the pc was not native)",
            "TCG single steps", "TCG blocks run while native is on (by page)",
            "MMIO physical page (bit 0 = write)" };
        for (int k = 0; k < PH_N; k++) {
            int idx[PH_SLOTS], n = 0;
            for (int i = 0; i < PH_SLOTS; i++) {
                if (pc_hist[k][i].n) {
                    idx[n++] = i;
                }
            }
            /* partial selection sort: top 25 */
            fprintf(f, "\nby pc, %s (lost %u):\n", what[k], pc_hist_lost[k]);
            for (int t = 0; t < n && t < 25; t++) {
                int best = t;
                for (int j = t + 1; j < n; j++) {
                    if (pc_hist[k][idx[j]].n > pc_hist[k][idx[best]].n) {
                        best = j;
                    }
                }
                int tmp = idx[t]; idx[t] = idx[best]; idx[best] = tmp;
                fprintf(f, "  0x%08x %9u\n", pc_hist[k][idx[t]].pc,
                        pc_hist[k][idx[t]].n);
            }
        }
    }
    nr_prof_dump(f);
    fclose(f);
}

#ifdef __APPLE__
/*
 * iOS 5's atexit() looks up the function's image with dladdr(), which walks
 * this program's 59,000 symbols: 5 ms each, and QEMU and the nano7 devices
 * call it 14 times while the app waits for the first picture.
 */
int __cxa_atexit(void (*f)(void *), void *arg, void *dso);

int atexit(void (*f)(void))
{
    return __cxa_atexit((void (*)(void *))(uintptr_t)f, NULL, NULL);
}
#endif

static void nr_atexit(void)
{
    nr_dump_stats(true);
}

/* ------------------------------------------------------------------ */
/* start-up                                                           */

/* is [base, base + size) free of any mapping? */
static bool nr_range_free(uint32_t base, uint32_t size, bool report)
{
    bool free_ = true;

    for (vm_address_t a = base; a < base + size;) {
        vm_size_t sz = 0;
        vm_region_basic_info_data_t info;
        mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT;
        mach_port_t obj;
        vm_address_t r = a;

        if (vm_region(mach_task_self(), &r, &sz, VM_REGION_BASIC_INFO,
                      (vm_region_info_t)&info, &cnt, &obj) != KERN_SUCCESS ||
            r >= base + size) {
            break;
        }
        free_ = false;
        if (report) {
            Dl_info dl;
            fprintf(stderr, "[nrun]   0x%08x-0x%08x prot %d/%d %s\n",
                    (unsigned)r, (unsigned)(r + sz), info.protection,
                    info.max_protection,
                    dladdr((void *)r, &dl) && dl.dli_fname ? dl.dli_fname : "?");
        }
        a = r + sz;
    }
    return free_;
}

static void *nr_reserve(uint32_t base, uint32_t size, int prot)
{
    void *p = mmap((void *)base, size, prot, MAP_PRIVATE | MAP_ANON, -1, 0);

    if (p != (void *)base && p != MAP_FAILED) {
        /* iOS sometimes ignores the hint although the range is free (seen
         * when the binary grew by 16 KB): place it exactly, but only after
         * checking that nothing is there, so MAP_FIXED replaces nothing */
        munmap(p, size);
        p = MAP_FAILED;
        if (base && nr_range_free(base, size, false)) {
            p = mmap((void *)base, size, prot,
                     MAP_PRIVATE | MAP_ANON | MAP_FIXED, -1, 0);
            if (p == (void *)base) {
                fprintf(stderr, "[nrun] 0x%08x: hint ignored, range free, "
                        "placed exactly\n", base);
            }
        }
    }
    if (p != (void *)base) {
        fprintf(stderr, "[nrun] cannot place 0x%x bytes at 0x%08x (got %p)\n",
                size, base, p);
        nr_range_free(base, size, true);
        exit(1);
    }
    return p;
}

/* The app sends the machine model's log to /dev/null. A stream that is not
 * open for writing makes each fprintf return before it formats anything. */
static void nr_no_log(void)
{
    struct stat a, b;
    FILE *f;

    if (!fstat(STDERR_FILENO, &a) && !stat("/dev/null", &b) &&
        S_ISCHR(a.st_mode) && a.st_rdev == b.st_rdev &&
        (f = fopen("/dev/null", "r")) != NULL) {
        stderr = f;
    }
}

void nano7_nrun_early_init(void)
{
    const char *e = getenv("NANO7_NRUN");

    if (!e || !atoi(e)) {
        return;
    }
    nr_no_log();
    mach_timebase_info(&nr.tb);
    nr.sites = calloc(MAX_SITES, sizeof(NrSite));
    nr.hash_site = malloc(HASH_SIZE * sizeof(int32_t));
    nr.hash_occ = malloc(HASH_SIZE * sizeof(int32_t));
    nr.vsite = calloc(65536, sizeof(uint16_t));
    memset(nr.hash_site, 0xff, HASH_SIZE * sizeof(int32_t));
    memset(nr.hash_occ, 0xff, HASH_SIZE * sizeof(int32_t));
    nr.enabled = true;
    /* never MAP_FIXED: a hint, then check where it landed */
    nr_reserve(STUB_BASE, STUB_SIZE, PROT_READ | PROT_WRITE | PROT_EXEC);
    /* iOS refuses to add PROT_EXEC to an existing mapping, so the part of
     * DRAM that will hold native code is created executable */
    nr_load_sites(getenv("NANO7_NRUN_SITES"));
    if (nr.nano6) {
        nr_n6_hle_sites();
    } else {
        nr_hle_sites();
    }
    if (nr.exec_lo != DRAM_BASE || nr.exec_hi <= nr.exec_lo ||
        nr.exec_hi > DRAM_BASE + DRAM_SIZE || (nr.exec_hi & 0xfff)) {
        fprintf(stderr, "[nrun] site list has no usable exec range\n");
        exit(1);
    }
    /* debugging: run only [exec_lo, LIMIT) natively, the rest on TCG */
    e = getenv("NANO7_NRUN_EXEC_HI");
    if (e && strtoul(e, NULL, 0) > nr.exec_lo &&
        strtoul(e, NULL, 0) < nr.exec_hi) {
        nr.exec_hi = strtoul(e, NULL, 0) & ~0xfffu;
        fprintf(stderr, "[nrun] native range limited to 0x%08x-0x%08x\n",
                nr.exec_lo, nr.exec_hi);
    }
    nr_reserve(DRAM_BASE, nr.exec_hi - DRAM_BASE,
               PROT_READ | PROT_WRITE | PROT_EXEC);
    nr_reserve(nr.exec_hi, DRAM_BASE + DRAM_SIZE - nr.exec_hi,
               PROT_READ | PROT_WRITE);
    nr_reserve(VROM_BASE, VROM_SIZE, PROT_READ | PROT_WRITE);
    /* debugging: NANO7_NRUN_IRAM=LO-HI narrows the native IRAM range */
    e = getenv("NANO7_NRUN_IRAM");
    if (e && nr.iram_lo) {
        unsigned lo, hi;

        if (sscanf(e, "%x-%x", &lo, &hi) == 2 && lo >= nr.iram_lo &&
            hi <= nr.iram_hi && lo < hi) {
            nr.iram_lo = lo;
            nr.iram_hi = hi;
            fprintf(stderr, "[nrun] native IRAM limited to 0x%08x-0x%08x\n",
                    lo, hi);
        }
    }
    if (nr.iram_lo && (nr.iram_lo < IRAM_BASE ||
                       nr.iram_hi > IRAM_BASE + IRAM_SIZE ||
                       nr.iram_hi <= nr.iram_lo)) {
        nr.iram_lo = nr.iram_hi = 0;
    }
    if (nr.iram_lo) {
        void *np = mmap((void *)N_BASE, N_SIZE, PROT_READ | PROT_WRITE |
                        PROT_EXEC, MAP_PRIVATE | MAP_ANON, -1, 0);

        if (np != (void *)N_BASE) {
            fprintf(stderr, "[nrun] no room for IRAM stubs at 0x%08x (got %p):"
                    " IRAM stays on TCG\n", N_BASE, np);
            if (np != MAP_FAILED) {
                munmap(np, N_SIZE);
            }
            nr.iram_lo = nr.iram_hi = 0;
        }
    }
    /* created executable when its code runs natively (see above) */
    nr_reserve(IRAM_BASE, IRAM_SIZE, PROT_READ | PROT_WRITE |
               (nr.iram_lo ? PROT_EXEC : 0));
    nano7_sfb_init();           /* needs the frameworks: before the munmap */
    /* nano MMIO 0x38000000-0x39ffffff sits under the shared cache's
     * LINKEDIT (symbol tables; only dyld reads them, and this binary is
     * bound at load). Drop it so those accesses fault. */
    if (munmap((void *)0x38000000, 0x02000000) != 0) {
        perror("[nrun] munmap LINKEDIT");
        exit(1);
    }
    /* Keep the host allocator out of the nano MMIO window: anything it
     * maps there later would turn a device access into a silent read of
     * host memory. PROT_NONE keeps the accesses faulting. */
    nr_reserve(0x38000000, 0x02000000, PROT_NONE);
    {
        uint32_t a, held = 0;

        for (a = 0x3a000000; a < 0x40000000; a += 0x100000) {
            void *p = mmap((void *)a, 0x100000, PROT_NONE,
                           MAP_PRIVATE | MAP_ANON, -1, 0);
            if (p == (void *)a) {
                held++;
            } else if (p != MAP_FAILED) {
                munmap(p, 0x100000);
            }
        }
        fprintf(stderr, "[nrun] MMIO window: 0x38000000-0x3a000000 held, "
                "%u of 96 MB above it held\n", held);
    }
    nr.blob = (uint32_t *)STUB_BASE;
    nr.g_next = G_BASE;
    nr.f_next = F_BASE;
    nr.n_next = N_BASE;
    nr.verbose = getenv("NANO7_NRUN_VERBOSE") != NULL;
    e = getenv("NANO7_NRUN_TIER");
    nr.tier_s_only = e && (*e == 'S' || *e == 's');
    e = getenv("NANO7_NRUN_IRAM_MMIO_SIGNAL");
    nr.iram_mmio_signal = nr.iram_hi && e && atoi(e);
    e = getenv("NANO7_NRUN_PANEL_OLD");
    nr.panel_old = e && atoi(e);
    e = getenv("NANO7_NRUN_DISPATCH_OLD");
    nr.dispatch_old = e && atoi(e);
    e = getenv("NANO7_NRUN_KICKOLD");
    nr.kick_old = e && atoi(e);
    e = getenv("NANO7_NRUN_NOFUSE");
    nr.nofuse = e && atoi(e);
    e = getenv("NANO7_NRUN_ALIASOLD");
    nr.alias_old = e && atoi(e);
    e = getenv("NANO7_NRUN_EXCOLD");
    nr.exc_old = e && atoi(e);
    e = getenv("NANO7_NRUN_DYN");
    nr_dyn_on = !nr.nano6 && !nr.exc_old && (!e || atoi(e));
    e = getenv("NANO7_NRUN_PROMOTE");
    nr.promote_after = e ? atoi(e) : 3;
    nr.stats_path = getenv("NANO7_NRUN_STATS");
    nr.phase_next = getenv("NANO7_NRUN_PHASELOG") ? 1 : 0;
    hp_on = nr.phase_next && getenv("NANO7_NRUN_HALTPROF");
    e = getenv("NANO7_NRUN_CRUMB");
    if (e) {
        int fd = open(e, O_RDWR | O_CREAT | O_TRUNC, 0644);
        if (fd >= 0 && ftruncate(fd, 4096) == 0) {
            void *m = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED,
                           fd, 0);
            if (m != MAP_FAILED) {
                crumb = m;
            }
        }
    }
    nr_load_hints(getenv("NANO7_NRUN_HINTS"));
    nano7_nrun_try_hook = nr_try;
    nano7_nrun_pc_hook = nr_pc_hook;
    nano7_nrun_tbgen_hook = nr_tbgen;
    nano7_nrun_kick_hook = nr_kick;
    atexit(nr_atexit);
    nano7_boost(3000);          /* the start */
    fprintf(stderr, "[nrun] enabled: guest RAM at its own addresses, tier %s, "
            "promote after %d traps\n", nr.tier_s_only ? "S only" : "D",
            nr.promote_after);
}

void *nano7_nrun_ram(uint32_t base, uint32_t size)
{
    if (!nr.enabled) {
        return NULL;
    }
    if ((base == DRAM_BASE && size <= DRAM_SIZE) ||
        (base == VROM_BASE && size <= VROM_SIZE) ||
        (base == IRAM_BASE && size <= IRAM_SIZE)) {
        return (void *)base;
    }
    return NULL;
}

#else /* not an ARMv7 Darwin host */

bool nano7_panel_old(void) { return true; }
void nano7_nrun_early_init(void) {}
void *nano7_nrun_ram(uint32_t base, uint32_t size) { return NULL; }
void nano7_nrun_after_load(void) {}
void nano7_nrun_before_load(void) {}
void nano7_nrun_set_pristine(bool pristine) {}
void nano7_nrun_guest_reset(void) {}
#ifndef NANO_SELF_IOS /* nano7_iosapp.c supplies the arm64 clock. */
unsigned nano7_nrun_tick_room(void) { return 0; }
void nano7_nrun_tick_count(unsigned n) {}
#endif

#endif

/* ---- cp15 copy for save states (every host) ---- */
#include "cpu.h"
#include "exec/exec-all.h"
#include "hw/core/cpu.h"
#include "target/arm/internals.h"

#define NR_CP15_MAGIC 0x3531504eu   /* "NP15" */

bool nano7_nrun_save_cp15(const char *dir)
{
    CPUState *cs = first_cpu;
    g_autofree char *f = g_build_filename(dir, "cp15.bin", NULL);
    uint32_t hdr[2] = { NR_CP15_MAGIC, sizeof(cpu_env(cs)->cp15) };
    FILE *fp;
    bool ok;

    if (!cs || !(fp = fopen(f, "wb"))) {
        return false;
    }
    ok = fwrite(hdr, sizeof(hdr), 1, fp) == 1 &&
         fwrite(&cpu_env(cs)->cp15, sizeof(cpu_env(cs)->cp15), 1, fp) == 1;
    ok = fclose(fp) == 0 && ok;
    if (!ok) {
        fprintf(stderr, "[nrun] save state: cannot write %s\n", f);
    }
    return ok;
}

bool nano7_nrun_load_cp15(const char *dir)
{
    CPUState *cs = first_cpu;
    g_autofree char *f = g_build_filename(dir, "cp15.bin", NULL);
    g_autofree char *buf = NULL;
    gsize len = 0;
    uint32_t hdr[2];
    CPUARMState *env;

    if (!cs || !g_file_get_contents(f, &buf, &len, NULL)) {
        return false;
    }
    env = cpu_env(cs);
    memcpy(hdr, buf, sizeof(hdr));
    if (len != sizeof(hdr) + sizeof(env->cp15) || hdr[0] != NR_CP15_MAGIC ||
        hdr[1] != sizeof(env->cp15)) {
        fprintf(stderr, "[nrun] loaded state: %s is from another build; "
                "ignored\n", f);
        return false;
    }
    memcpy(&env->cp15, buf + sizeof(hdr), sizeof(env->cp15));
    arm_rebuild_hflags(env);
    tlb_flush(cs);
    fprintf(stderr, "[nrun] loaded state: cp15 put back from cp15.bin "
            "(sctlr 0x%08x dacr 0x%08x ttbr0 0x%08x)\n",
            (uint32_t)A32_BANKED_CURRENT_REG_GET(env, sctlr),
            (uint32_t)A32_BANKED_CURRENT_REG_GET(env, dacr),
            (uint32_t)A32_BANKED_CURRENT_REG_GET(env, ttbr0));
    return true;
}

