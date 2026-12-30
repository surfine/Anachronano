// SPDX-License-Identifier: MIT
/* excprobe.c -- how much does one trap cost on the touch 4 (iOS 5.1)?
 *
 * A worker thread runs N permanently-undefined Thumb instructions (udf);
 * a handler skips each one. Modes:
 *   default   EXCEPTION_DEFAULT: thread_get_state (+VFP), thread_set_state,
 *             two port deallocations (what nano7_nrun.c does today)
 *   novfp     the same without the VFP thread_get_state
 *   state     EXCEPTION_STATE + ARM_THREAD_STATE: the state comes in the
 *             request and goes back in the reply, no other Mach calls
 *   signal    a SIGILL handler (for reference only: iOS 5 runs it on the
 *             interrupted stack, see altprobe.c)
 * plus the cost of mach_absolute_time, an empty syscall and an uncontended
 * pthread mutex lock/unlock.
 * Build: armv7-ios-gcc -O2 excprobe.c -o excprobe */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stddef.h>
#include <signal.h>
#include <pthread.h>
#include <unistd.h>
#include <mach/mach.h>
#include <mach/mach_time.h>

#define N 20000
static mach_timebase_info_data_t tb;
static double ns(uint64_t t) { return (double)t * tb.numer / tb.denom; }

static int mode;            /* 0 default, 1 novfp, 2 state */
static mach_port_t port;
static thread_act_t worker;

/* n loads from address 0x10 (unmapped: __PAGEZERO) */
__attribute__((naked, target("thumb"))) static void bad_loop(unsigned n)
{
    __asm__ volatile(
        "   movs r1, #0x10\n"
        "1: ldr r2, [r1]\n"
        "   subs r0, r0, #1\n"
        "   bne 1b\n"
        "   bx lr\n");
}

/* ARM landing pad: the handler sends a Thumb fault here (T bit cleared),
 * with the Thumb return address in r3 */
__attribute__((naked, target("arm"))) static void arm_pad(void)
{
    __asm__ volatile("bx r3\n");
}
static int redirect_arm;

__attribute__((naked, target("thumb"))) static void udf_loop(unsigned n)
{
    __asm__ volatile(
        "1: .short 0xde01\n"
        "   subs r0, r0, #1\n"
        "   bne 1b\n"
        "   bx lr\n");
}

#pragma pack(4)
typedef struct {
    mach_msg_header_t Head; mach_msg_body_t body;
    mach_msg_port_descriptor_t thread, task;
    NDR_record_t NDR; exception_type_t exception;
    mach_msg_type_number_t codeCnt; integer_t code[2];
    char trailer[128];
} ReqDef;
typedef struct {
    mach_msg_header_t Head; NDR_record_t NDR; kern_return_t RetCode;
} RepDef;
typedef struct {
    mach_msg_header_t Head; NDR_record_t NDR; exception_type_t exception;
    mach_msg_type_number_t codeCnt; integer_t code[2];
    int flavor; mach_msg_type_number_t stateCnt; natural_t state[144];
    char trailer[128];
} ReqState;
typedef struct {
    mach_msg_header_t Head; NDR_record_t NDR; kern_return_t RetCode;
    int flavor; mach_msg_type_number_t stateCnt; natural_t state[144];
} RepState;
#pragma pack()

static void *handler(void *a)
{
    for (;;) {
        union { mach_msg_header_t h; ReqDef d; ReqState s; } u;
        if (mach_msg(&u.h, MACH_RCV_MSG, 0, sizeof(u), port, 0, 0)) continue;
        if (u.h.msgh_id == 2401) {
            ReqDef rq = u.d; RepDef rp;
            arm_thread_state_t ss; arm_vfp_state_t fs;
            mach_msg_type_number_t n;
            n = ARM_THREAD_STATE_COUNT;
            thread_get_state(rq.thread.name, ARM_THREAD_STATE, (thread_state_t)&ss, &n);
            if (mode == 0) {
                n = ARM_VFP_STATE_COUNT;
                thread_get_state(rq.thread.name, ARM_VFP_STATE, (thread_state_t)&fs, &n);
            }
            ss.__pc += 2;
            thread_set_state(rq.thread.name, ARM_THREAD_STATE, (thread_state_t)&ss,
                             ARM_THREAD_STATE_COUNT);
            mach_port_deallocate(mach_task_self(), rq.thread.name);
            mach_port_deallocate(mach_task_self(), rq.task.name);
            memset(&rp, 0, sizeof(rp));
            rp.Head.msgh_bits = MACH_MSGH_BITS(MACH_MSGH_BITS_REMOTE(rq.Head.msgh_bits), 0);
            rp.Head.msgh_size = sizeof(rp);
            rp.Head.msgh_remote_port = rq.Head.msgh_remote_port;
            rp.Head.msgh_id = rq.Head.msgh_id + 100;
            rp.NDR = NDR_record;
            rp.RetCode = KERN_SUCCESS;
            mach_msg(&rp.Head, MACH_SEND_MSG, sizeof(rp), 0, 0, 0, 0);
        } else {
            ReqState rq = u.s; RepState rp;
            arm_thread_state_t *ss = (arm_thread_state_t *)rq.state;
            if (rq.codeCnt != 2 || rq.stateCnt != ARM_THREAD_STATE_COUNT) {
                fprintf(stderr, "unexpected request: codeCnt %u stateCnt %u id %d\n",
                        rq.codeCnt, rq.stateCnt, rq.Head.msgh_id);
                exit(1);
            }
            if (redirect_arm) {
                ss->__r[3] = (ss->__pc + 2) | 1;
                ss->__pc = (uint32_t)arm_pad;
                ss->__cpsr &= ~0x0600fe20u;
            } else {
                ss->__pc += 2;
            }
            rp.Head.msgh_bits = MACH_MSGH_BITS(MACH_MSGH_BITS_REMOTE(rq.Head.msgh_bits), 0);
            rp.Head.msgh_remote_port = rq.Head.msgh_remote_port;
            rp.Head.msgh_local_port = MACH_PORT_NULL;
            rp.Head.msgh_reserved = 0;
            rp.Head.msgh_id = rq.Head.msgh_id + 100;
            rp.NDR = NDR_record;
            rp.RetCode = KERN_SUCCESS;
            rp.flavor = rq.flavor;
            rp.stateCnt = rq.stateCnt;
            memcpy(rp.state, rq.state, rq.stateCnt * 4);
            rp.Head.msgh_size = offsetof(RepState, state) + rq.stateCnt * 4;
            mach_msg(&rp.Head, MACH_SEND_MSG, rp.Head.msgh_size, 0, 0, 0, 0);
        }
    }
    return NULL;
}

static void sig_skip(int sig, siginfo_t *si, void *ucv)
{
    ((ucontext_t *)ucv)->uc_mcontext->__ss.__pc += 2;
}

static int use_bad;
static double run_udf(void)
{
    uint64_t t0 = mach_absolute_time();
    if (use_bad) bad_loop(N); else udf_loop(N);
    return ns(mach_absolute_time() - t0) / N;
}

int main(int argc, char **argv)
{
    static const char *names[] = { "default (today)", "novfp", "state" };
    pthread_t th;
    pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
    uint64_t t0;
    int i;

    setvbuf(stdout, 0, _IONBF, 0);
    mach_timebase_info(&tb);
    t0 = mach_absolute_time();
    for (i = 0; i < N; i++) (void)mach_absolute_time();
    printf("mach_absolute_time      %8.0f ns\n", ns(mach_absolute_time() - t0) / N);
    t0 = mach_absolute_time();
    for (i = 0; i < N; i++) (void)getppid();
    printf("getppid (syscall)       %8.0f ns\n", ns(mach_absolute_time() - t0) / N);
    t0 = mach_absolute_time();
    for (i = 0; i < N; i++) { pthread_mutex_lock(&mu); pthread_mutex_unlock(&mu); }
    printf("mutex lock+unlock       %8.0f ns\n", ns(mach_absolute_time() - t0) / N);

    worker = mach_thread_self();
    mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &port);
    mach_port_insert_right(mach_task_self(), port, port, MACH_MSG_TYPE_MAKE_SEND);
    pthread_create(&th, NULL, handler, NULL);
    for (int m = 0; m < 3; m++) {
        mode = m;
        if (thread_set_exception_ports(worker, EXC_MASK_BAD_INSTRUCTION | EXC_MASK_BAD_ACCESS, port,
                                       m < 2 ? EXCEPTION_DEFAULT : EXCEPTION_STATE,
                                       ARM_THREAD_STATE)) {
            printf("%s: thread_set_exception_ports failed\n", names[m]);
            continue;
        }
        run_udf();                      /* warm up */
        double best = 1e18;
        for (int r = 0; r < 3; r++) { double v = run_udf(); if (v < best) best = v; }
        printf("trap, Mach %-14s %8.0f ns (best of 3 x %d)\n", names[m], best, N);
    }
    use_bad = 1;
    for (int m = 0; m < 3; m += 2) {
        mode = m;
        thread_set_exception_ports(worker, EXC_MASK_BAD_INSTRUCTION | EXC_MASK_BAD_ACCESS, port,
                                   m < 2 ? EXCEPTION_DEFAULT : EXCEPTION_STATE, ARM_THREAD_STATE);
        printf("bad access, Mach %-9s %8.0f ns\n", names[m], run_udf());
    }
    redirect_arm = 1;
    mode = 2;
    printf("bad access, state, redirect to ARM pad: ");
    printf("%8.0f ns\n", run_udf());
    redirect_arm = 0;
    use_bad = 0;
    thread_set_exception_ports(worker, EXC_MASK_BAD_INSTRUCTION | EXC_MASK_BAD_ACCESS, MACH_PORT_NULL,
                               EXCEPTION_DEFAULT, ARM_THREAD_STATE);
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = sig_skip;
    sa.sa_flags = SA_SIGINFO;
    sigaction(SIGILL, &sa, NULL);
    run_udf();
    printf("trap, SIGILL handler    %8.0f ns\n", run_udf());
    return 0;
}
