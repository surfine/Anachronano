/*
 * nano_am_sync.h -- keeps the nano and the iPhone's Music player on one song.
 *
 * Pure logic, no MediaPlayer: the caller samples both players a few times a
 * second and carries out the one action returned.
 *
 * Whoever changes first leads. The other side gets time to follow, and what
 * it reports meanwhile is not taken for a change of its own. That keeps a slow
 * stream from being started again and again, and a pause on the iPhone from
 * being undone by the nano.
 */
#ifndef NANO_AM_SYNC_H
#define NANO_AM_SYNC_H

#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

enum { AM_NONE, AM_PLAYING, AM_PAUSED };    /* as NANO7_PLAY_* */

typedef enum {
    AM_DO_NOTHING,
    AM_HOST_START,      /* Music: play `pid` from `at` (pid is the nano's) */
    AM_HOST_PLAY,
    AM_HOST_PAUSE,
    AM_HOST_SEEK,
    AM_GUEST_LOAD,      /* nano: load `pid` at `at`, playing or paused */
    AM_GUEST_PLAY,
    AM_GUEST_PAUSE,
    AM_FAILED,          /* Music would not play it; the nano was paused */
} AmDo;

typedef struct {
    AmDo what;
    uint64_t pid;
    double at;
    bool play;
    int attempt;        /* AM_HOST_START: 0 first, 1 second way */
} AmAct;

typedef struct {
    double now;
    uint64_t gpid;      /* 0: no song */
    int gplay;
    double gpos, gdur;
    bool gproxy;        /* Music plays this song for the nano */
    bool gbusy;         /* the nano has not finished the last command */
    uint64_t hpid;      /* mapped to the library's id; 0: nothing */
    int hplay;          /* AM_NONE when stopped or interrupted */
    double hpos, hdur;
    bool hproxy;        /* the nano has this song as one Music plays */
    bool hnext;         /* hpid comes right after gpid in the queue */
    bool gnext;         /* gpid comes right after hpid in the queue */
    bool failed;        /* the last AM_HOST_START failed */
} AmIn;

typedef enum { AM_IDLE, AM_STARTING, AM_FOLLOW, AM_LEADING, AM_GAVEUP } AmPhase;

typedef struct {
    AmPhase phase;
    bool seen;          /* a first sample was taken */
    uint64_t pid;       /* the song both are on, or going to */
    double since;       /* phase began */
    double quiet;       /* until then the follower may still disagree */
    int attempt;
    bool want;          /* AM_LEADING: the nano should be playing */
    /* last samples */
    uint64_t gpid, hpid;
    int gplay, hplay;
    double gpos, hpos, gdur, t;
    double gone;        /* the nano has had no song since */
    double apart;       /* the two have disagreed since */
    double drift;       /* last correction of the nano's position */
    int fixes;
    bool tell;          /* AM_FAILED is owed */
    bool moved;         /* Music was moved while it was too soon to follow */
} AmSync;

#define AM_START_WAIT   15.0
#define AM_SETTLE       2.5
#define AM_LOAD_WAIT    12.0
#define AM_NEAR         2.0
#define AM_JUMP         2.5
#define AM_TAIL         4.0
#define AM_DRIFT        5.0

static inline AmAct am_act(AmDo w, uint64_t pid, double at, bool play)
{
    AmAct a = { w, pid, at < 0 ? 0 : at, play, 0 };
    return a;
}

/* Music leads at the next sample: at launch and back from the background. */
static inline void am_reset(AmSync *s)
{
    memset(s, 0, sizeof *s);
}

static inline bool am_owns(const AmSync *s)
{
    return s->phase == AM_STARTING || s->phase == AM_FOLLOW || s->phase == AM_LEADING;
}

static inline bool am_tail(double pos, double dur)
{
    return dur > 0 && pos > dur - AM_TAIL;
}

static inline AmAct am_start(AmSync *s, const AmIn *in, double at, int attempt)
{
    s->phase = AM_STARTING;
    s->pid = in->gpid;
    s->since = in->now;
    s->attempt = attempt;
    s->moved = false;
    s->apart = 0;
    s->fixes = 0;
    s->tell = false;
    AmAct a = am_act(AM_HOST_START, in->gpid, at, true);
    a.attempt = attempt;
    return a;
}

static inline AmAct am_lead(AmSync *s, const AmIn *in)
{
    bool play = in->hplay == AM_PLAYING;
    s->phase = AM_LEADING;
    s->pid = in->hpid;
    s->since = in->now;
    s->want = play;
    s->moved = false;
    s->apart = 0;
    return am_act(AM_GUEST_LOAD, in->hpid, in->hpos + (play ? 0.5 : 0), play);
}

static inline AmAct am_follow(AmSync *s, const AmIn *in, AmDo w)
{
    s->phase = AM_FOLLOW;
    s->pid = in->gpid;
    s->quiet = in->now + AM_SETTLE;
    s->apart = 0;
    s->moved = false;
    return am_act(w, in->gpid, in->gpos, in->gplay == AM_PLAYING);
}

static inline AmAct am_giveup(AmSync *s, const AmIn *in)
{
    s->phase = AM_GAVEUP;
    s->since = in->now;
    s->tell = true;
    return in->gplay == AM_PLAYING ? am_act(AM_GUEST_PAUSE, in->gpid, 0, false)
                                   : am_act(AM_DO_NOTHING, 0, 0, false);
}

static inline AmAct am_decide(AmSync *s, const AmIn *in)
{
    const AmAct none = am_act(AM_DO_NOTHING, 0, 0, false);
    bool g = in->gplay == AM_PLAYING, h = in->hplay == AM_PLAYING;
    bool gHas = in->gpid && in->gplay != AM_NONE;
    double dt = in->now - s->t;

    if (!s->seen) {
        s->seen = true;
        if (h && in->hproxy) {
            if (gHas && in->gpid == in->hpid) {
                if (g && fabs(in->gpos - in->hpos) < AM_DRIFT) return am_follow(s, in, AM_DO_NOTHING);
                return am_lead(s, in);
            }
            return am_lead(s, in);
        }
        if (gHas && in->gproxy && g) {
            /* A song left playing in a saved state, or stopped while the app
             * was away: coming back does not start music by itself. */
            if (in->hpid == in->gpid) return am_follow(s, in, AM_GUEST_PAUSE);
            s->phase = AM_IDLE;
            return am_act(AM_GUEST_PAUSE, in->gpid, 0, false);
        }
        if (gHas && in->gproxy && in->hpid == in->gpid) return am_follow(s, in, AM_DO_NOTHING);
        return none;
    }

    bool gNew = gHas && in->gpid != s->gpid;
    bool gEdge = gHas && !gNew && (s->gplay == AM_PLAYING) != g;
    double gExpect = s->gpos + (s->gplay == AM_PLAYING ? dt : 0);
    bool gJump = gHas && !gNew && s->gplay != AM_NONE && fabs(in->gpos - gExpect) > AM_JUMP;
    bool hNew = in->hpid && s->hpid && in->hpid != s->hpid;
    bool hEdge = in->hpid && in->hpid == s->hpid && (s->hplay == AM_PLAYING) != h;
    double hExpect = s->hpos + (s->hplay == AM_PLAYING ? dt : 0);
    bool hJump = in->hpid && in->hpid == s->hpid && fabs(in->hpos - hExpect) > AM_JUMP;

    /* The nano has no song: a moment between two, or the end. */
    if (!gHas) {
        if (!s->gone) s->gone = in->now;
        if (s->phase == AM_LEADING) {
            if (in->now - s->since > AM_LOAD_WAIT) s->phase = AM_IDLE;
            return none;
        }
        if (h && in->hproxy && (hNew || hEdge) && in->now > s->quiet &&
            !(s->phase == AM_FOLLOW && am_tail(s->gpos, s->gdur))) {
            s->fixes = 0;
            return am_lead(s, in);
        }
        if (s->phase == AM_IDLE || s->phase == AM_GAVEUP) {
            if (in->now - s->gone > 1.5) s->phase = AM_IDLE;
            return none;
        }
        if (in->now - s->gone < 1.5) return none;
        /* Music still finishes the song the nano has ended. */
        if (h && in->hpid == s->pid && in->hdur > 0 && in->hpos > in->hdur - 15 &&
            in->now - s->gone < 16) return none;
        s->phase = AM_IDLE;
        return am_act(AM_HOST_PAUSE, s->pid, 0, false);
    }
    bool cameBack = s->gone != 0;
    s->gone = 0;
    if (cameBack && in->gpid != s->pid) gNew = true;

    /* The nano plays a song of its own. */
    if (!in->gproxy) {
        if (s->phase == AM_LEADING) {
            if (in->now - s->since > AM_LOAD_WAIT || (!in->gbusy && in->now - s->since > 3)) s->phase = AM_IDLE;
            return none;
        }
        if (am_owns(s)) {
            if (g) {
                s->phase = AM_IDLE;
                s->quiet = in->now + AM_SETTLE;
                return am_act(AM_HOST_PAUSE, s->pid, 0, false);
            }
            return none;
        }
        s->phase = AM_IDLE;
        if (h && in->hproxy && (hNew || hEdge) && in->now > s->quiet) return am_lead(s, in);
        return none;
    }

    switch (s->phase) {
    case AM_LEADING:
        if (in->gpid == s->pid && !in->gbusy && g == s->want) {
            s->phase = AM_FOLLOW;
            s->quiet = in->now + 1.0;
            s->drift = in->now;
            s->apart = 0;
            return none;
        }
        if (in->now - s->since > AM_LOAD_WAIT || (!in->gbusy && in->now - s->since > 4)) {
            if (in->gpid == s->pid) {
                s->phase = AM_FOLLOW;
                s->quiet = in->now;
            } else {
                s->phase = AM_IDLE;     /* the nano would not: leave both alone */
                s->quiet = in->now + AM_SETTLE;
            }
        }
        return none;

    case AM_GAVEUP:
        if (s->tell) {
            s->tell = false;
            return am_act(AM_FAILED, s->pid, 0, false);
        }
        if (g && (gNew || in->gpid != s->pid || (gEdge && in->now - s->since > 1)))
            return am_start(s, in, in->gpos, 0);
        if (h && in->hproxy && (hNew || hEdge)) return am_lead(s, in);
        return none;

    case AM_IDLE:
        if (g && (gNew || gEdge || cameBack)) {
            if (h && in->hpid == in->gpid) {
                s->fixes = 0;
                return am_follow(s, in, fabs(in->gpos - in->hpos) > AM_NEAR ? AM_HOST_SEEK : AM_DO_NOTHING);
            }
            if (in->hpid == in->gpid && in->hplay == AM_PAUSED && !gNew &&
                fabs(in->gpos - in->hpos) < AM_DRIFT) return am_follow(s, in, AM_HOST_PLAY);
            return am_start(s, in, in->gpos, 0);
        }
        if (h && in->hproxy && (hNew || hEdge) && in->now > s->quiet) {
            s->fixes = 0;
            return am_lead(s, in);
        }
        return none;

    case AM_STARTING:
        if (in->gpid != s->pid) {
            if (g) return am_start(s, in, in->gpos < 3 ? 0 : in->gpos, 0);
            s->phase = AM_IDLE;
            return am_act(AM_HOST_PAUSE, s->pid, 0, false);
        }
        if (!g) {
            s->phase = AM_IDLE;
            s->quiet = in->now + AM_SETTLE;
            return am_act(AM_HOST_PAUSE, s->pid, 0, false);
        }
        if (in->failed || in->now - s->since > AM_START_WAIT) {
            if (s->attempt == 0) return am_start(s, in, in->gpos, 1);
            return am_giveup(s, in);
        }
        if (h && in->hpid == s->pid) {
            s->phase = AM_FOLLOW;
            s->quiet = in->now + 1.5;
            s->apart = 0;
            s->drift = in->now;
            /* A stream that took long to begin: the nano waits for it. */
            if (in->gpos - in->hpos > 3 && !in->gbusy) return am_lead(s, in);
            return none;
        }
        return none;

    case AM_FOLLOW:
        break;
    }

    /* Both were together. The nano first. */
    if (in->gpid != s->pid) {
        s->fixes = 0;
        if (in->hpid == in->gpid) {
            /* Music is there already. */
            if (g && !h) return am_follow(s, in, AM_HOST_PLAY);
            return am_follow(s, in, AM_DO_NOTHING);
        }
        if (!g) {
            s->phase = AM_IDLE;
            s->quiet = in->now + AM_SETTLE;
            return h ? am_act(AM_HOST_PAUSE, s->pid, 0, false) : none;
        }
        /* The nano ended a little early: let Music finish and go on by itself. */
        if (h && in->hpid == s->pid && in->gnext && am_tail(s->gpos, s->gdur) &&
            in->hdur > 0 && in->hpos > in->hdur - 8) {
            s->phase = AM_STARTING;
            s->pid = in->gpid;
            s->since = in->now - (AM_START_WAIT - 10);
            s->attempt = 0;
            return none;
        }
        return am_start(s, in, in->gpos < 3 ? 0 : in->gpos, 0);
    }
    bool hMoved = hJump && in->hpid == s->pid && !(am_tail(s->hpos, in->hdur) && in->hpos < 3);
    if (gEdge) {
        bool moved = (hMoved || s->moved) && in->hpid == s->pid;
        AmAct a;
        if (g == h && in->hpid == s->pid) a = am_follow(s, in, AM_DO_NOTHING);
        else if (!g) a = am_follow(s, in, AM_HOST_PAUSE);
        else if (in->hpid != s->pid || in->hplay == AM_NONE) return am_start(s, in, in->gpos, 0);
        else a = am_follow(s, in, AM_HOST_PLAY);
        s->moved = moved;   /* a seek in Music at the same moment still counts */
        return a;
    }
    if (gJump && fabs(in->gpos - in->hpos) > AM_NEAR && in->now > s->quiet - 1.5) {
        /* The same song again from its start. */
        if (in->hpid != s->pid || (g && !h)) {
            if (g) return am_start(s, in, in->gpos, 0);
            return none;
        }
        s->fixes = 0;
        return am_follow(s, in, AM_HOST_SEEK);
    }
    if (in->now < s->quiet || in->gbusy) {
        if (hMoved) s->moved = true;
        return none;
    }

    /* Then Music. */
    if (in->hpid != s->pid) {
        if (!in->hpid) {
            if (g && !am_tail(in->gpos, in->gdur)) {
                if (!s->apart) s->apart = in->now;
                if (in->now - s->apart > 2) {
                    s->phase = AM_IDLE;
                    return am_act(AM_GUEST_PAUSE, s->pid, 0, false);
                }
            }
            return none;
        }
        if (!s->apart) s->apart = in->now;
        /* Music ended first: the nano catches up by itself. */
        if (g && in->hnext && in->gdur > 0 && in->gpos > in->gdur - 12 && in->now - s->apart < 12) return none;
        if (in->now - s->apart < 0.4) return none;
        if (in->hproxy && in->hplay != AM_NONE) {
            s->fixes = 0;
            return am_lead(s, in);
        }
        s->phase = AM_IDLE;
        s->quiet = in->now + AM_SETTLE;
        return g ? am_act(AM_GUEST_PAUSE, s->pid, 0, false) : none;
    }
    if (g != h) {
        if (g && am_tail(in->gpos, in->gdur)) return none;      /* Music ended first */
        if (!s->apart) s->apart = in->now;
        if (in->now - s->apart < 0.4) return none;
        s->apart = 0;
        s->quiet = in->now + AM_SETTLE;
        return am_act(h ? AM_GUEST_PLAY : AM_GUEST_PAUSE, s->pid, in->hpos, h);
    }
    s->apart = 0;
    hMoved |= s->moved;
    s->moved = false;
    if (hMoved && fabs(in->gpos - in->hpos) > AM_NEAR) return am_lead(s, in);
    /* A slow nano falls behind: move it along now and then. */
    if (g && h && fabs(in->gpos - in->hpos) > AM_DRIFT && in->now - s->drift > 20 &&
        s->fixes < 3 && !am_tail(in->hpos, in->hdur) && in->hpos > 3) {
        s->fixes++;
        s->drift = in->now;
        return am_lead(s, in);
    }
    return none;
}

static inline AmAct am_step(AmSync *s, const AmIn *in)
{
    AmAct a = am_decide(s, in);
    if (in->gpid && in->gplay != AM_NONE) {
        s->gpid = in->gpid;
        s->gplay = in->gplay;
        s->gpos = in->gpos;
        s->gdur = in->gdur;
    } else {
        s->gplay = AM_NONE;
    }
    s->hpid = in->hpid;
    s->hplay = in->hplay;
    s->hpos = in->hpos;
    s->t = in->now;
    return a;
}

#endif
