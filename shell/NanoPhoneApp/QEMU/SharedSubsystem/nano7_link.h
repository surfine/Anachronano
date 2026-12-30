/*
 * nano7_link.h -- what the nano and the iOS app tell each other
 * (NANO7_LINK=NAME, nano7_pmu.c; the app's side is ios/link.m).
 *
 * POSIX shared memory, one QEMU and one app.  QEMU copies the nano's own
 * state out of the guest's memory several times a second.  The app asks for
 * one change at a time: it writes h_cmd and h_arg, then h_seq (release);
 * QEMU does it the way a user would (buttons), or, for the brightness, by
 * setting the OS's level, and then sets g_ack = h_seq.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef NANO7_LINK_H
#define NANO7_LINK_H

#include <stdint.h>

#define NANO7_LINK_MAGIC    0x4e374c31u     /* "1L7N" */
#ifdef NANO_TEST
#define NANO7_LINK_NAME     "/nano7.rtlink7" /* never leave test play counts for the app */
#else
#define NANO7_LINK_NAME     "/nano7.link7" /* a new name for a new size, or for
                                             * what the other side must know */
#define NANO6_LINK_NAME     "/nano6.link6" /* the nano 6: its own chips, its
                                             * own smaller link */
#endif
#define NANO7_LINK_SONGS    4096
#define NANO7_LINK_STATS    256
#define NANO7_LINK_ACCS     64
#define NANO7_LINK_LAPS     199             /* as many as the nano keeps */

enum { NANO7_PLAY_NONE, NANO7_PLAY_PLAYING, NANO7_PLAY_PAUSED };

enum {
    NANO7_LINK_PLAY = 1,        /* arg 1 = play, 0 = pause */
    NANO7_LINK_SKIP,            /* arg 1 = next, 0 = previous */
    NANO7_LINK_VOLUME,          /* arg 0..256 */
    NANO7_LINK_BRIGHT,          /* arg 0..100 */
    NANO7_LINK_SCREEN,          /* 1 on, 0 standby, 2 panel off only */
    NANO7_LINK_QUEUE,           /* copy the nano's songs to g_song */
    NANO7_LINK_SONG,            /* play h_song; arg 1 = play, 0 = paused */
    NANO7_LINK_ACTIVITY,       /* refresh idle time without a contact */
};

/* the Clock app's timer */
enum {
    NANO7_TIMER_NONE,
    NANO7_TIMER_RUNS,
    NANO7_TIMER_PAUSED,
    NANO7_TIMER_OVER,           /* g: it rang; h: it did so in iOS, or was
                                 * cancelled there */
};
enum {                          /* or 0..24, the place in the list of sounds */
    NANO7_TIMER_SLEEP = 0x100,  /* "Sleep iPod" */
    NANO7_TIMER_SAME,           /* h: whatever the nano has */
};

typedef struct Nano7Timer {
    uint32_t state;             /* NANO7_TIMER_* */
    uint32_t end;               /* RUNS: Unix time */
    uint32_t left;              /* PAUSED: seconds */
    uint32_t sound;
} Nano7Timer;

/* the Clock app's stopwatch */
enum { NANO7_WATCH_NONE, NANO7_WATCH_RUNS, NANO7_WATCH_STOPPED };

typedef struct Nano7Watch {
    uint32_t state;             /* NANO7_WATCH_* */
    uint32_t laps;              /* that are over */
    /* ms, in all and in this lap; RUNS: when they were 0, Unix time in ms */
    int64_t total, lap;
    uint32_t ms[NANO7_LINK_LAPS];   /* of each lap, the first one first */
    uint32_t zero;
} Nano7Watch;

/* the settings both have, with the nano's numbers */
enum {
    NANO7_SET_SHAKE,            /* Music: Shake to Shuffle, 0 or 1 */
    NANO7_SET_SOUND_CHECK,
    NANO7_SET_EQ,               /* 0 = off, 100.. the presets by name */
    NANO7_SET_VOLUME_LIMIT,     /* 0..256 = none */
    NANO7_SET_SLIDE_TIME,       /* Photos: 1..5 = 2, 3, 5, 10, 20 s */
    NANO7_SET_SLIDE_REPEAT,
    NANO7_SET_SLIDE_SHUFFLE,
    NANO7_SET_VIDEO_START,      /* 0 = from the beginning, 1 = left off */
    NANO7_SET_24_HOURS,
    NANO7_SET_MONO,             /* Accessibility */
    NANO7_SET_INVERT,
    NANO7_SET_ZONE,             /* cities, 1..205: the time zone, */
    NANO7_SET_CITY1,            /* and the two of the world clock */
    NANO7_SET_CITY2,
    NANO7_SET_CAPTIONS,         /* Accessibility: Subtitles & Captions */
    NANO7_SET_BLUETOOTH,
    NANO7_SET_MILES,            /* Fitness: distances, 0 = in kilometers */
    NANO7_SET_VOICE,            /* spoken feedback: 0 = male, female, off */
    NANO7_SET_WEIGHT,           /* in grams, 0 = not set */
    NANO7_SET_SONG_LO,          /* the PowerSong's persistent id, 0 = none; */
    NANO7_SET_SONG_HI,          /* one is only changed with the other */
    NANO7_SETS
};
#define NANO7_SET_UNKNOWN       INT32_MIN

/* iOS's battery */
enum { NANO7_POWER_BATTERY, NANO7_POWER_CHARGES, NANO7_POWER_FULL };

/* something the nano wrote down about a song; HEARD: a podcast that is no
 * longer new, PLACE: where to go on from in a podcast or a book */
enum { NANO7_STAT_PLAYED = 1, NANO7_STAT_SKIPPED, NANO7_STAT_RATED,
       NANO7_STAT_HEARD, NANO7_STAT_PLACE };

typedef struct Nano7Stat {
    uint64_t id;
    uint32_t kind;
    uint32_t n;                 /* times; 0..100, 20 for each star; ms */
    uint32_t date;              /* Unix time */
    uint32_t zero;
} Nano7Stat;

typedef struct Nano7Link {
    uint32_t magic;
    uint32_t gen;               /* +1 on every QEMU start */
    /* the nano, written by QEMU */
    uint32_t g_beat;            /* +1 on every copy; 0 = the OS is not up */
    uint32_t g_play;            /* NANO7_PLAY_* */
    uint32_t g_volume;          /* 0..256, a button press is 8 */
    uint32_t g_bright;          /* 0..100, Settings > General > Brightness */
    uint32_t g_screen;          /* 1 = the panel is lit */
    uint32_t g_pos_ms;          /* in the current song */
    uint32_t g_id_lo, g_id_hi;  /* the song's persistent id in the library */
    uint32_t g_ack;
    /* the app */
    uint32_t h_seq, h_cmd, h_arg;
    /* NANO7_LINK_SONG: songs in the order they play, from which, from where */
    uint32_t h_count, h_index, h_ms;
    uint32_t g_failed;          /* the last NANO7_LINK_SONG did not work */
    /* NANO7_LINK_QUEUE; count 0 = none, or more than fit */
    uint32_t g_count, g_index;
    /* 0 = off, 1 = one, 2 = all; h_repeat 3 = leave it.  These two also keep
     * the ids at a multiple of 8, which iOS and macOS would pad differently */
    uint32_t g_repeat, h_repeat;
    uint64_t h_song[NANO7_LINK_SONGS], g_song[NANO7_LINK_SONGS];
    /* a ring: how many were ever put in, how many taken out.  Neither starts
     * again with another QEMU, so what an app has not taken is kept */
    uint32_t g_stats, h_stats;
    Nano7Stat g_stat[NANO7_LINK_STATS];
    /* The timer: the nano has it while the app is in front.  Otherwise iOS
     * has a copy that rings, h_tlent is 1 and the nano's own keeps still.
     * Back in front the app says what became of it in h_t.. and adds one to
     * h_tseq; QEMU makes the nano's the same and sets g_tack = h_tseq. */
    uint32_t g_tstate;          /* NANO7_TIMER_* */
    uint32_t g_tend;            /* RUNS: Unix time */
    uint32_t g_tleft;           /* PAUSED: seconds */
    uint32_t g_tsound;
    uint32_t g_tack, g_tfailed;
    uint32_t h_tseq, h_tlent;
    uint32_t h_tstate, h_tend, h_tleft, h_tsound;
    uint32_t h_batt;            /* 1 + percent, 0 = not known */
    uint32_t h_power;           /* NANO7_POWER_* */
    /* The accelerometer: how many samples a second the nano's programs want,
     * 0 = none; how many the app ever put in; the last ones, x, y, z in
     * 1/8192 g as iOS has them (upright y = -1 g, face up z = -1 g) */
    uint32_t g_accel;
    uint32_t h_accs;
    int16_t h_acc[NANO7_LINK_ACCS][4];
    /* The stopwatch: the nano's while the app is in front, then iOS's.  Back
     * in front the app puts iOS's in h_watch and adds one to h_wseq; QEMU
     * makes the nano's the same and sets g_wack = h_wseq.  g_wgen: odd while
     * g_watch is being written; 0 = there is none yet */
    uint32_t h_wseq, g_wack, g_wfailed, g_wgen;
    Nano7Watch g_watch, h_watch;
    /* The settings.  The app wants h_set for those with a bit in h_smask */
    uint32_t h_sseq, g_sack, h_smask, g_sfailed;
    int32_t g_set[32], h_set[32];
    uint32_t g_film;            /* the song is a film, and on the screen */
    /* ms from the moment the nano gives its sound away to when it is heard:
     * its film player holds the pictures back for as long */
    uint32_t h_late;
    /* Home: h_park is QEMU's pid (g_pid) while the app wants it to save and
     * stop.  Whoever sets it back to 0 first has decided: the app, that QEMU
     * goes on without the save; QEMU, that it stops.  g_saved: the pid again,
     * the slot is complete and QEMU stops, or has. */
    uint32_t g_pid, h_park, g_saved;
} Nano7Link;

#endif
