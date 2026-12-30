/*
 * nano7_clock.c -- guest time base for the iPod nano 7G machine.
 *
 * The devices that give RetailOS its sense of time (timer block: 1000 Hz
 * scheduler tick and free-running counters; LCD TE pulse; PMU RTC and
 * button script) read nano7_now_ns() and arm their QEMU timers through
 * nano7_deadline(). Normally both are QEMU_CLOCK_VIRTUAL; at speed N guest
 * time advances N times faster than virtual (= real) time, i.e. the guest
 * is fast-forwarded as far as the host CPU keeps up. The clock is piecewise
 * linear: a speed change re-anchors it so guest time stays continuous.
 * Guest-time timers are armed through nano7_timer_mod(), which remembers
 * their guest deadline, so a speed change (or a pause) re-arms every
 * pending one on the new scale. The RTC runs fast too while fast-forwarding.
 * All device timers are registered (nano7_clock_track) so a state load can
 * shift them: the UI keeps QEMU_CLOCK_VIRTUAL monotonic across loads (QEMU
 * restores the saved virtual time, which would leave QEMU's own timers,
 * e.g. VNC's key queue, stranded in the future).
 * Pause freezes guest time (speed 0): guest-time timers stop, while
 * QEMU_CLOCK_VIRTUAL keeps running for QEMU's own timers (e.g. the keyboard
 * queue that delivers the key that un-pauses).
 * Anchors, speed and every tracked timer's guest deadline are part of save
 * states (the deadline cannot be derived back from a timer saved while
 * paused: at speed 0 all guest-time timers sit at the frozen deadline).
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include "nano7_clock.h"
#include "qemu/timer.h"
#include "migration/vmstate.h"

#define CLK_MAX_TIMERS  64

typedef struct Nano7Clock {
    int32_t speed;
    int64_t anchor_virt;        /* QEMU_CLOCK_VIRTUAL at the last change */
    int64_t anchor_guest;       /* guest time at the last change */
    /* save state: guest deadline per tracked timer (registration order,
     * the same for the same command line) */
    uint32_t saved_n;
    int64_t saved_guest[CLK_MAX_TIMERS];
    bool saved_valid;           /* loaded from the stream */
} Nano7Clock;

static Nano7Clock clk = { .speed = 1 };

typedef struct ClkTimer {
    QEMUTimer *t;
    int64_t guest;              /* guest-time deadline */
    bool guest_time;            /* armed in guest time (nano7_timer_mod) */
} ClkTimer;

static ClkTimer clk_timers[CLK_MAX_TIMERS];
static unsigned clk_ntimers;

static int clock_pre_save(void *opaque)
{
    unsigned i;

    clk.saved_n = clk_ntimers;
    for (i = 0; i < clk_ntimers; i++) {
        clk.saved_guest[i] = clk_timers[i].guest;
    }
    return 0;
}

static int clock_deadlines_post_load(void *opaque, int version_id)
{
    clk.saved_valid = clk.saved_n == clk_ntimers;
    return 0;
}

static bool clock_deadlines_needed(void *opaque)
{
    return true;
}

static const VMStateDescription vmstate_clock_deadlines = {
    .name = "nano7-clock/deadlines",
    .version_id = 1,
    .minimum_version_id = 1,
    .needed = clock_deadlines_needed,
    .post_load = clock_deadlines_post_load,
    .fields = (const VMStateField[]) {
        VMSTATE_UINT32(saved_n, Nano7Clock),
        VMSTATE_INT64_ARRAY(saved_guest, Nano7Clock, CLK_MAX_TIMERS),
        VMSTATE_END_OF_LIST()
    }
};

static const VMStateDescription vmstate_clock = {
    .name = "nano7-clock",
    .version_id = 1,
    .minimum_version_id = 1,
    .pre_save = clock_pre_save,
    .fields = (const VMStateField[]) {
        VMSTATE_INT32(speed, Nano7Clock),
        VMSTATE_INT64(anchor_virt, Nano7Clock),
        VMSTATE_INT64(anchor_guest, Nano7Clock),
        VMSTATE_END_OF_LIST()
    },
    .subsections = (const VMStateDescription * const []) {
        &vmstate_clock_deadlines,
        NULL
    }
};

static void clock_register(void)
{
    static bool done;

    if (!done) {
        done = true;
        vmstate_register_any(NULL, &vmstate_clock, &clk);
    }
}

static int64_t now_exact(void)
{
    int64_t v = qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL);

    return clk.anchor_guest + (v - clk.anchor_virt) * clk.speed;
}

/*
 * NANO7_FASTCLOCK=N (touch 4): reading the host clock is a system call
 * there (about 2-4 us on iOS 5 / A4) and device models read it on nearly
 * every register access.  Read it once every N calls; in between, step
 * 1 us per call, never past real time + N us, never backwards.  Guest time
 * cannot drift ahead: if the steps outrun the host clock, it holds until
 * the next real reading catches up.
 */
static unsigned fast_n;
static int64_t fast_base, fast_last;

int64_t nano7_now_ns(void)
{
    static int fast = -1;
    int64_t v;

    if (fast < 0) {
        const char *e = getenv("NANO7_FASTCLOCK");
        fast = e ? atoi(e) : 0;
    }
    if (!fast || !clk.speed) {
        return now_exact();
    }
    if (fast_n == 0 || fast_n >= (unsigned)fast) {
        fast_base = now_exact();
        fast_n = 1;
        v = fast_base;
    } else {
        v = fast_base + (int64_t)fast_n++ * 1000;
    }
    if (v <= fast_last) {
        v = fast_last + 1;
    }
    fast_last = v;
    return v;
}

int64_t nano7_deadline(int64_t guest_ns)
{
    clock_register();
    if (!clk.speed) {
        return INT64_MAX / 2;   /* frozen: re-armed by the next change */
    }
    return clk.anchor_virt + (guest_ns - clk.anchor_guest) / clk.speed;
}

static ClkTimer *clk_find(QEMUTimer *t, bool guest_time)
{
    unsigned i;

    for (i = 0; i < clk_ntimers && clk_timers[i].t != t; i++) {
    }
    if (i == clk_ntimers) {
        assert(clk_ntimers < CLK_MAX_TIMERS);
        clk_timers[clk_ntimers].t = t;
        clk_timers[clk_ntimers].guest_time = guest_time;
        clk_ntimers++;
    }
    return &clk_timers[i];
}

void nano7_clock_track(QEMUTimer *t, bool guest_time)
{
    clk_find(t, guest_time);
}

void nano7_timer_mod(QEMUTimer *t, int64_t guest_deadline)
{
    ClkTimer *c = clk_find(t, true);

    c->guest = guest_deadline;
    timer_mod_ns(t, nano7_deadline(guest_deadline));
}

void nano7_clock_set_speed(int speed)
{
    int64_t g = nano7_now_ns();
    unsigned i;

    clock_register();
    clk.anchor_virt = qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL);
    clk.anchor_guest = g;
    clk.speed = MAX(speed, 0);
    for (i = 0; i < clk_ntimers; i++) {     /* re-arm on the new scale */
        if (clk_timers[i].guest_time && timer_pending(clk_timers[i].t)) {
            timer_mod_ns(clk_timers[i].t, nano7_deadline(clk_timers[i].guest));
        }
    }
}

void nano7_clock_after_load(int64_t delta)
{
    unsigned i;

    for (i = 0; i < clk_ntimers; i++) {
        ClkTimer *c = &clk_timers[i];
        int64_t exp;

        if (!timer_pending(c->t)) {
            continue;
        }
        exp = timer_expire_time_ns(c->t);
        if (c->guest_time) {
            if (clk.saved_valid) {
                c->guest = clk.saved_guest[i];
            } else if (clk.speed) { /* older state: from the restored timer */
                c->guest = clk.anchor_guest +
                           (exp - clk.anchor_virt) * clk.speed;
            }
        } else {
            timer_mod_ns(c->t, exp + delta);
        }
    }
    clk.saved_valid = false;
    clk.anchor_virt += delta;   /* guest time continues where it was saved */
    fast_n = 0;                 /* and that can be earlier than it was here */
    fast_last = INT64_MIN;
    for (i = 0; i < clk_ntimers; i++) {
        if (clk_timers[i].guest_time && timer_pending(clk_timers[i].t)) {
            timer_mod_ns(clk_timers[i].t, nano7_deadline(clk_timers[i].guest));
        }
    }
}

int nano7_clock_speed(void)
{
    return clk.speed;
}

bool nano7_os_native;

bool nano7_at_once(void)
{
    static int timed = -1;

    if (!nano7_os_native) {
        return false;
    }
    if (timed < 0) {
        const char *e = getenv("NANO7_TIMED");

        timed = e && atoi(e);
    }
    return !timed;
}
