// SPDX-License-Identifier: MIT
#ifndef NANO_MODERN_HANDOFF_H
#define NANO_MODERN_HANDOFF_H
#include <stdbool.h>
#include <stdint.h>
#include <math.h>
#include <string.h>

/* Keep the original order, including repeated tracks. If a new track must
 * be inserted, make it the next track instead of replacing the queue. */
static inline bool nano_handoff_insert(uint64_t *q, unsigned *count,
                                       unsigned *index, unsigned capacity, uint64_t song)
{
    unsigned n = *count, at = *index;
    if (!song || song == UINT64_MAX || n > capacity || (n && at >= n)) return false;
    for (unsigned i=0; i<n; ++i) {
        unsigned j = (at+i)%n;
        if (q[j] == song) { *index = j; return true; }
    }
    if (n == capacity) return false;
    unsigned next = n ? at+1 : 0;
    memmove(q+next+1,q+next,(n-next)*sizeof(*q));
    q[next] = song;
    *index = next;
    *count = n+1;
    return true;
}

static inline bool nano_handoff_position(double seconds, double duration, unsigned *ms)
{
    if (!isfinite(seconds) || !isfinite(duration) || seconds < 0 ||
        seconds >= duration || seconds >= 2147483.0) return false;
    *ms = (unsigned)(seconds*1000);
    return true;
}

#ifdef __OBJC__
@class UIViewController, UIView;
void nano_modern_handoff_menu(UIViewController *vc, UIView *anchor);
#endif
#endif
