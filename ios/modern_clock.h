// SPDX-License-Identifier: MIT
#ifndef NANO_MODERN_CLOCK_H
#define NANO_MODERN_CLOCK_H
#include "nano7_link.h"
#include <stdbool.h>
#include <string.h>

/* Keep the link protocol testable without UIKit. Only the main thread writes
 * host requests. Never replace one that QEMU has not acknowledged. */
static inline bool mc_read_watch(const Nano7Link *l, Nano7Watch *w)
{
    uint32_t seq = __atomic_load_n(&l->g_wgen, __ATOMIC_ACQUIRE);
    if (!seq || (seq & 1)) return false;
    *w = l->g_watch;
    __atomic_thread_fence(__ATOMIC_ACQUIRE);
    return seq == __atomic_load_n(&l->g_wgen, __ATOMIC_ACQUIRE) &&
           w->state <= NANO7_WATCH_STOPPED && w->laps <= NANO7_LINK_LAPS &&
           w->total >= 0 && w->lap >= 0;
}

static inline bool mc_watch(Nano7Link *l, bool secondary, int64_t now)
{
    Nano7Watch w;
    if (__atomic_load_n(&l->g_wack, __ATOMIC_ACQUIRE) != l->h_wseq ||
        !mc_read_watch(l, &w)) return false;
    bool runs = w.state == NANO7_WATCH_RUNS;
    if (secondary && runs) {
        if (w.laps >= NANO7_LINK_LAPS || now <= w.lap ||
            now - w.lap > UINT32_MAX) return false;
        w.ms[w.laps++] = (uint32_t)(now - w.lap);
        w.lap = now;
    } else if (secondary) {
        if (w.state == NANO7_WATCH_NONE) return false;
        memset(&w, 0, sizeof(w));
    } else {
        if (now < w.total || now < w.lap) return false;
        w.total = now - w.total;
        w.lap = now - w.lap;
        w.state = runs ? NANO7_WATCH_STOPPED : NANO7_WATCH_RUNS;
    }
    l->h_watch = w;
    __atomic_store_n(&l->h_wseq, l->h_wseq + 1, __ATOMIC_RELEASE);
    return true;
}

static inline bool mc_timer(Nano7Link *l, bool cancel, uint32_t duration, uint32_t now)
{
    if (__atomic_load_n(&l->g_tack, __ATOMIC_ACQUIRE) != l->h_tseq ||
        l->g_tsound == NANO7_TIMER_SAME) return false;
    uint32_t end = 0, left = 0, state;
    bool runs = l->g_tstate == NANO7_TIMER_RUNS;
    bool paused = l->g_tstate == NANO7_TIMER_PAUSED;
    if (cancel) {
        if (!runs && !paused) return false;
        state = NANO7_TIMER_OVER; /* NONE changes only the tone */
    } else if (runs) {
        if (l->g_tend <= now || duration) return false;
        left = l->g_tend - now;
        state = NANO7_TIMER_PAUSED;
    } else {
        if (paused) {
            if (duration) return false;
            duration = l->g_tleft;
        }
        if (!duration || duration >= 86400 || duration > UINT32_MAX - now) return false;
        end = now + duration;
        state = NANO7_TIMER_RUNS;
    }
    l->h_tstate = state;
    l->h_tend = end;
    l->h_tleft = left;
    l->h_tsound = NANO7_TIMER_SAME;
    __atomic_store_n(&l->h_tseq, l->h_tseq + 1, __ATOMIC_RELEASE);
    return true;
}

static inline bool mc_settings(Nano7Link *l, const int32_t values[NANO7_SETS])
{
    if (__atomic_load_n(&l->g_sack, __ATOMIC_ACQUIRE) != l->h_sseq) return false;
    uint32_t mask = 0;
    for (int i = 0; i < NANO7_SETS; ++i) {
        if (values[i] == NANO7_SET_UNKNOWN || l->g_set[i] == NANO7_SET_UNKNOWN ||
            values[i] == l->g_set[i]) continue;
        l->h_set[i] = values[i];
        mask |= 1u << i;
    }
    if (mask) {
        l->h_smask = mask;
        __atomic_store_n(&l->h_sseq, l->h_sseq + 1, __ATOMIC_RELEASE);
    }
    return true;
}

#ifdef __OBJC__
@class UIViewController;
void nano_modern_clock_tick(Nano7Link *link);
void nano_modern_clock_present(UIViewController *presenter);
#endif
#endif
