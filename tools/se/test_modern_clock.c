// SPDX-License-Identifier: MIT
/* Run on macOS with clang -Isrc -Iios tools/se/test_modern_clock.c. */
#include <assert.h>
#include <stdio.h>
#include "modern_clock.h"

static void timer(void)
{
    Nano7Link l = {.g_tsound = NANO7_TIMER_SAME};
    assert(!mc_timer(&l, false, 60, 100)); /* no timer object yet */
    l.g_tsound = 1;
    assert(!mc_timer(&l, false, 0, 100));
    assert(!mc_timer(&l, false, 86400, 100));
    assert(!mc_timer(&l, false, 60, UINT32_MAX-5));
    assert(mc_timer(&l, false, 60, 100));
    assert(l.h_tstate == NANO7_TIMER_RUNS && l.h_tend == 160);
    assert(l.h_tsound == NANO7_TIMER_SAME);
    assert(!mc_timer(&l, false, 20, 101)); /* late ACK */
    assert(l.h_tend == 160);
    l.g_tack = l.h_tseq;
    l.g_tstate = NANO7_TIMER_RUNS;
    l.g_tend = 160;
    assert(!mc_timer(&l, false, 20, 101)); /* stale start alert */
    assert(!mc_timer(&l, false, 0, 161)); /* already elapsed */
    assert(mc_timer(&l, false, 0, 115));
    assert(l.h_tstate == NANO7_TIMER_PAUSED && l.h_tleft == 45);
    l.g_tstate = NANO7_TIMER_PAUSED;
    l.g_tleft = 45;
    l.g_tack = l.h_tseq;
    assert(mc_timer(&l, false, 0, 400));
    assert(l.h_tstate == NANO7_TIMER_RUNS && l.h_tend == 445);
    l.g_tack = l.h_tseq;
    assert(mc_timer(&l, true, 0, 406));
    assert(l.h_tstate == NANO7_TIMER_OVER);
    puts("timer: start, pause, resume, cancel, stale status and expiry OK");
}

static void acceptWatch(Nano7Link *l)
{
    l->g_watch = l->h_watch;
    l->g_wack = l->h_wseq;
    l->g_wgen += 2;
}

static void stopwatch(void)
{
    const int64_t start = 1798459000000LL;
    Nano7Link l = {.g_wgen=1};
    assert(!mc_watch(&l, false, start));
    l.g_wgen++;
    assert(mc_watch(&l, false, start));
    assert(!mc_watch(&l, true, start+200));
    acceptWatch(&l);
    assert(mc_watch(&l, true, start+1234));
    assert(l.h_watch.laps == 1 && l.h_watch.ms[0] == 1234);
    acceptWatch(&l);
    assert(mc_watch(&l, false, start+1534));
    assert(l.h_watch.total == 1534 && l.h_watch.lap == 300);
    acceptWatch(&l);
    assert(mc_watch(&l, false, start+5000));
    assert(l.h_watch.total == start+3466 && l.h_watch.lap == start+4700);
    acceptWatch(&l);
    assert(mc_watch(&l, true, start+6000));
    assert(l.h_watch.ms[1] == 1300);
    acceptWatch(&l);
    l.g_watch.laps = NANO7_LINK_LAPS;
    assert(!mc_watch(&l, true, start+6500));
    assert(mc_watch(&l, false, start+6750));
    acceptWatch(&l);
    assert(mc_watch(&l, true, start+7000));
    assert(l.h_watch.state == NANO7_WATCH_NONE && !l.h_watch.laps);
    puts("stopwatch: sequence lock, pause, lap, resume, limit and reset OK");
}

static void settings(void)
{
    Nano7Link l = {0};
    int32_t v[NANO7_SETS];
    for (int i=0;i<NANO7_SETS;i++) v[i] = NANO7_SET_UNKNOWN;
    l.g_set[NANO7_SET_MONO] = NANO7_SET_UNKNOWN;
    v[NANO7_SET_MONO] = 1;
    v[NANO7_SET_SHAKE] = 0;
    assert(mc_settings(&l, v) && !l.h_sseq);
    v[NANO7_SET_ZONE] = 165;
    v[NANO7_SET_24_HOURS] = 1;
    assert(mc_settings(&l, v));
    assert(l.h_smask == ((1u << NANO7_SET_ZONE) | (1u << NANO7_SET_24_HOURS)));
    v[NANO7_SET_ZONE] = 2;
    assert(!mc_settings(&l, v));
    assert(l.h_set[NANO7_SET_ZONE] == 165);
    puts("settings: unavailable fields, no-ops, masking and pending request OK");
}

int main(void)
{
    timer();
    stopwatch();
    settings();
}
