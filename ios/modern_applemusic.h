// SPDX-License-Identifier: MIT
/* Real-time bidirectional Apple Music <-> Pixo OS proxy & queue/stats bridge. */
#ifndef NANO_MODERN_APPLEMUSIC_H
#define NANO_MODERN_APPLEMUSIC_H

#include <stdbool.h>
#include <stdint.h>
#include <math.h>
#include "nano7_link.h"

typedef enum {
    AM_ACT_NONE = 0,
    AM_ACT_PLAY_TRACK,
    AM_ACT_RESUME,
    AM_ACT_PAUSE,
    AM_ACT_SEEK,
    AM_ACT_STOP_PROXY,
} NanoAmAction;

/* Pure decision step for Pixo OS -> Apple Music proxy playback.
 * Debounces commands for 1.5 s to avoid ping-pong with Music notifications. */
static inline NanoAmAction nano_am_decide(
    uint64_t guestPid, uint32_t guestPlay, uint32_t guestPosMs, bool isProxy,
    uint64_t sysPid, bool sysPlaying, double sysPosSec,
    bool wasProxyActive, uint32_t lastGuestPosMs, double sinceLastCmd)
{
    if (!guestPid || guestPid == UINT64_MAX || guestPlay == NANO7_PLAY_NONE || !isProxy) {
        if (wasProxyActive && sysPlaying && guestPlay == NANO7_PLAY_PLAYING && !isProxy)
            return AM_ACT_STOP_PROXY;
        return AM_ACT_NONE;
    }
    if (sinceLastCmd < 1.5) return AM_ACT_NONE;
    if (guestPlay == NANO7_PLAY_PLAYING) {
        if (sysPid != guestPid) return AM_ACT_PLAY_TRACK;
        if (!sysPlaying) return AM_ACT_RESUME;
        /* Only push a seek when the guest jumped (scrubbed) and diverged > 2 s. */
        double guestSec = guestPosMs / 1000.0;
        double guestJump = fabs((double)guestPosMs - (double)lastGuestPosMs);
        if (guestJump > 2500.0 && fabs(guestSec - sysPosSec) > 2.0)
            return AM_ACT_SEEK;
        return AM_ACT_NONE;
    }
    if (guestPlay == NANO7_PLAY_PAUSED && wasProxyActive && sysPid == guestPid && sysPlaying) {
        return AM_ACT_PAUSE;
    }
    return AM_ACT_NONE;
}

#ifdef __OBJC__
void nano_modern_am_reload(void);
void nano_modern_am_tick(Nano7Link *l);
BOOL nano_modern_am_owns_playback(void);
#endif
#endif
