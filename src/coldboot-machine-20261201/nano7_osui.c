/*
 * nano7_osui.c -- things the OS's own UI thread does for the link with iOS
 * (nano7_link.h): it sets the Clock app's timer and stopwatch and the
 * settings with what the OS's own pages call for that, so that everything
 * that follows from it follows here, too.
 *
 * The thread is caught where it waits for a message (NANO7_MEDIA_UI,
 * nano7_media.c).  A call frame goes in front of its own; the function comes
 * back to the same place, where the next call is made, and after the last one
 * the registers are what they were.
 *
 * Addresses are RetailOS 1.1.2's.  A job looks at the first word of every
 * function before it begins.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "qemu/osdep.h"
#include "qemu/atomic.h"
#include "nano7_guest.h"
#include "nano7_media.h"
#include "nano7_osui.h"

#define OS_VIA          0x081a0d9au /* blx r4; add sp, #40; pop {r4, pc} */
#define OS_TELL         0x0841b812u /* (object, message, two words) */

typedef struct Call {
    uint32_t fn, a[4];
    int at;                     /* a[at] = the address of data[] */
    uint32_t data[2];
} Call;

typedef struct Job {
    /* 1 = go on, 0 = the OS is not that far, -1 = not possible */
    int (*ready)(void);
    /* the next call; r0 = what the last one returned; false = that was all */
    bool (*next)(Call *c, uint32_t r0);
} Job;

static struct {
    int state;                  /* 0 idle, 1 asked, 2 under way */
    int result;
    const Job *job;
    unsigned step, lap;
    uint32_t r[15];
    /* what is wanted */
    Nano7Timer timer;
    Nano7Watch watch;
    uint32_t mask;
    int32_t set[NANO7_SETS];
} ui;

typedef struct Known {
    uint32_t at, word;
} Known;

static bool known(const Known *k, unsigned n)
{
    for (; n; n--, k++) {
        if (g32(k->at) != k->word) {
            return false;
        }
    }
    return true;
}

bool nano7_osui_call_ok(void)
{
    return g32(OS_VIA) == 0xb00a47a0 && (g32(OS_VIA + 4) & 0xffff) == 0xbd10;
}

void nano7_os_call(uint32_t *r, const uint32_t *was, uint32_t fn,
                   const uint32_t a[4], uint32_t s1, uint32_t back)
{
    uint32_t sp = was[13] - 48;

    for (int i = 0; i < 10; i++) {
        p32(sp + 4 * i, 0);
    }
    p32(sp + 4, s1);
    p32(sp + 40, was[4]);
    p32(sp + 44, back | 1);
    memcpy(r, a, 4 * sizeof(*a));
    r[4] = fn | 1;
    r[13] = sp;
    r[14] = OS_VIA | 1;
}

void nano7_osui_call(uint32_t *r, const uint32_t *was, uint32_t fn,
                     const uint32_t a[4], uint32_t s1)
{
    nano7_os_call(r, was, fn, a, s1, nano7_media_place[NANO7_MEDIA_UI]);
}

#define OS_MODELS       0x08999828u /* +4 how many, +8 {number, object} */

uint32_t nano7_os_model(uint32_t number, uint32_t vtable)
{
    static uint16_t was[64];
    uint16_t *place = &was[number >> 7 & 63];
    uint32_t n = MIN(g32(OS_MODELS + 4), 256), at = g32(OS_MODELS + 8), i, o;

    if (!n || !in_ram(at, 8 * n)) {
        return 0;
    }
    i = qatomic_read(place);
    if (i >= n || g32(at + 8 * i) != number) {
        for (i = 0; i < n && g32(at + 8 * i) != number; i++) {
        }
        if (i == n) {
            return 0;
        }
        qatomic_set(place, i);
    }
    o = g32(at + 8 * i + 4);
    return in_ram(o, 4) && !(o & 3) && g32(o) == vtable ? o : 0;
}

static bool call(Call *c, uint32_t fn, uint32_t a0, uint32_t a1)
{
    *c = (Call) { .fn = fn, .a = { a0, a1 }, .at = -1 };
    return true;
}

static bool tell(Call *c, uint32_t object, uint32_t message)
{
    *c = (Call) { .fn = OS_TELL, .a = { object, message }, .at = 2,
                  .data = { -1, -1 } };
    return true;
}

/*
 * The timer.  An object in the one at OS_CLOCK: +4, +8, +12 hours, minutes
 * and seconds, when it is paused those that are left; +24 the sound, -1 =
 * "Sleep iPod"; +28 its end, seconds since 1970 of the local time; +88 its
 * state, which is NANO7_TIMER_*.
 */
#define OS_CLOCK        0x08815134u
#define CLOCK_VT        0x0879aaecu
#define TIMER_VT        0x087a1368u
#define TIMER_CANCEL    0x081eed02u /* (timer) */
#define TIMER_START     0x081eea36u /* (timer): from +4, +8, +12 */
#define TIMER_STATE     0x083afe34u /* (timer, state): sets and saves it */
#define CLOCK_SOUND     0x081b8932u /* (clock, sound) */
#define CLOCK_SLEEP     0x081b8906u /* (clock, 1) */
#define CLOCK_TICKS     0x081b8a46u /* (clock): the display counts, */
#define CLOCK_STILL     0x081b8a28u /* or not */
#define CLOCK_CHANGED   40065       /* the page draws itself again */
#define TIME_MODEL      0x9600
#define TIME_VT         0x087a2538u /* +240 s, min, h, day, month, 0, year (2),
                                     * day of the week: the time read last */

static uint32_t timer_object(void)
{
    uint32_t c = g32(OS_CLOCK);

    return in_ram(c, 192) && !(c & 3) && g32(c) == CLOCK_VT &&
           g32(c + 32) == TIMER_VT ? c + 32 : 0;
}

bool nano7_osui_timer(Nano7Timer *t)
{
    uint32_t o = timer_object();
    time_t end;
    struct tm tm;

    if (!o) {
        return false;
    }
    t->state = g8(o + 88);
    t->left = g32(o + 4) * 3600 + g32(o + 8) * 60 + g32(o + 12);
    t->sound = g32(o + 24) == -1 ? NANO7_TIMER_SLEEP : g32(o + 24);
    t->end = 0;
    if (t->state == NANO7_TIMER_RUNS) {
        end = g32(o + 28);
        gmtime_r(&end, &tm);
        tm.tm_isdst = -1;
        t->end = MAX(mktime(&tm), 0);
    }
    return true;
}

static int timer_ready(void)
{
    static const Known fn[] = {
        { TIMER_CANCEL, 0x4604b510 }, { TIMER_START, 0x4604b53e },
        { TIMER_STATE, 0x1058f880 }, { CLOCK_SOUND, 0x4604b57c },
        { CLOCK_SLEEP, 0x4604b57c }, { CLOCK_TICKS, 0x4605b57c },
        { CLOCK_STILL, 0x4604b51c }, { OS_TELL, 0x4606b570 },
    };

    return !timer_object() || !nano7_os_model(TIME_MODEL, TIME_VT) ? 0 :
           known(fn, ARRAY_SIZE(fn)) ? 1 : -1;
}

static void timer_left(uint32_t t, uint32_t left)
{
    p32(t + 4, left / 3600);
    p32(t + 8, left / 60 % 60);
    p32(t + 12, left % 60);
}

/* TIMER_START adds to the time the OS has read last: after a state load that
 * of the save, maybe days ago.  So it gets the right one, but only for that
 * long, or the status bar would not notice that the time is another. */
static uint8_t time_was[10];

static time_t time_right(void)
{
    uint32_t at = nano7_os_model(TIME_MODEL, TIME_VT) + 240;
    time_t now = time(NULL);
    struct tm tm;
    int year;

    localtime_r(&now, &tm);
    year = tm.tm_year + 1900;
    address_space_read(&address_space_memory, at, MEMTXATTRS_UNSPECIFIED,
                       time_was, sizeof(time_was));
    address_space_write(&address_space_memory, at, MEMTXATTRS_UNSPECIFIED,
                        (uint8_t[10]) { tm.tm_sec, tm.tm_min, tm.tm_hour,
                        tm.tm_mday, tm.tm_mon + 1, 0, year, year >> 8,
                        tm.tm_wday }, sizeof(time_was));
    return now;
}

static void time_back(void)
{
    address_space_write(&address_space_memory,
                        nano7_os_model(TIME_MODEL, TIME_VT) + 240,
                        MEMTXATTRS_UNSPECIFIED, time_was, sizeof(time_was));
}

static bool timer_next(Call *c, uint32_t r0)
{
    const Nano7Timer *w = &ui.timer;
    uint32_t t = timer_object();
    bool runs = w->state == NANO7_TIMER_RUNS;
    Nano7Timer now;

    while (nano7_osui_timer(&now)) {
        switch (ui.step++) {
        case 0:
            if (w->sound == NANO7_TIMER_SAME || w->sound == now.sound) {
                break;
            }
            return w->sound == NANO7_TIMER_SLEEP ?
                   call(c, CLOCK_SLEEP, t - 32, 1) :
                   call(c, CLOCK_SOUND, t - 32, w->sound);
        case 1:
            if (w->state == NANO7_TIMER_NONE) {
                return false;
            }
            if (now.state != NANO7_TIMER_RUNS &&
                now.state != NANO7_TIMER_PAUSED) {
                break;
            }
            return call(c, TIMER_CANCEL, t, 0);
        case 2:
            if (runs) {
                timer_left(t, MAX(1, (int64_t)w->end - time_right()));
                return call(c, TIMER_START, t, 0);
            }
            if (w->state != NANO7_TIMER_PAUSED) {
                break;
            }
            timer_left(t, w->left);
            return call(c, TIMER_STATE, t, NANO7_TIMER_PAUSED);
        case 3:
            if (runs) {
                time_back();
            }
            break;
        case 4:
            return call(c, runs ? CLOCK_TICKS : CLOCK_STILL, t - 32, 0);
        case 5:
            return tell(c, t - 32, CLOCK_CHANGED);
        default:
            return false;
        }
    }
    return false;
}

/*
 * The stopwatch.  Its manager is a model: +88 the session, 0 = reset; +92 it
 * runs.  A session: +8 when it was brought up to date, us since the start;
 * +16 ms in all; +24 ms in this lap; +72 how many laps are over, at +76 their
 * addresses, the last one first.
 */
#define WATCH_MODEL     0xb880
#define WATCH_VT        0x087a01c0u
#define SESSION_VT      0x087a9124u
#define WATCH_GET       0x0840734cu /* (): the manager, made if need be */
#define WATCH_RESET     0x081e2910u /* (manager) */
#define WATCH_START     0x081e2f30u /* (manager, -, ms in two words) */
#define WATCH_STOP      0x083d3d1cu /* (manager) */
#define WATCH_LAP       0x08242234u /* (session, ms, a pair of words) */
#define WATCH_FRESH     0x08242268u /* (session): +8 is now */
#define WATCH_TOTAL     0xb882      /* messages: draw this again */
#define WATCH_LAST      0xb885
#define WATCH_BUTTONS   0xb886
/* what the OS does to tell the page of the last one */
#define OS_NEW          0x08418a74u /* (bytes) */
#define OS_MESSAGE      0x0841d3a4u /* (memory, message) */
#define OS_SEND         0x0841c330u /* (object, message, 0) */

/* us since the start: the counter, and what it stood still for */
#define OS_COUNTER      0x3c700080u
#define OS_SLEPT        0x08817230u

static void p64(uint32_t a, uint64_t v)
{
    p32(a, v);
    p32(a + 4, v >> 32);
}

static uint64_t os_uptime(void)
{
    uint32_t high = address_space_ldl_le(&address_space_memory, OS_COUNTER,
                                         MEMTXATTRS_UNSPECIFIED, NULL);
    uint32_t low = address_space_ldl_le(&address_space_memory, OS_COUNTER + 4,
                                        MEMTXATTRS_UNSPECIFIED, NULL);

    return ((uint64_t)high << 32 | low) + g64(OS_SLEPT);
}

static uint32_t watch_session(uint32_t manager)
{
    uint32_t s = g32(manager + 88);

    return in_ram(s, 96) && !(s & 3) && g32(s) == SESSION_VT ? s : 0;
}

bool nano7_osui_watch(Nano7Watch *w)
{
    uint32_t mgr = nano7_os_model(WATCH_MODEL, WATCH_VT), s, laps, at;
    int64_t since, now;

    if (!mgr) {
        return false;
    }
    memset(w, 0, sizeof(*w));
    s = watch_session(mgr);
    if (!s) {
        return true;
    }
    w->state = NANO7_WATCH_STOPPED;
    w->total = g64(s + 16);
    w->lap = g64(s + 24);
    if (g8(mgr + 92)) {
        w->state = NANO7_WATCH_RUNS;
        since = (int64_t)(os_uptime() - g64(s + 8)) / 1000;
        now = g_get_real_time() / 1000;
        w->total = now - w->total - since;
        w->lap = now - w->lap - since;
    }
    laps = g32(s + 72);
    at = g32(s + 76);
    if (!in_ram(at, 4) || laps > NANO7_LINK_LAPS) {
        laps = 0;
    }
    w->laps = laps;
    for (unsigned i = 0; i < laps; i++) {
        s = g32(at + 4 * (laps - 1 - i));
        w->ms[i] = in_ram(s, 8) ? g32(s) : 0;
    }
    return true;
}

static int watch_ready(void)
{
    static const Known fn[] = {
        { WATCH_GET, 0xf64bb510 }, { WATCH_RESET, 0x4604b51c },
        { WATCH_START, 0x4604b51f }, { WATCH_STOP, 0x105cf890 },
        { WATCH_LAP, 0x4605b538 }, { WATCH_FRESH, 0x3008b510 },
        { OS_NEW, 0x4604b510 }, { OS_MESSAGE, 0x460cb510 },
        { OS_SEND, 0x2300b538 }, { OS_TELL, 0x4606b570 },
    };

    return !timer_object() ? 0 : known(fn, ARRAY_SIZE(fn)) ? 1 : -1;
}

static bool watch_next(Call *c, uint32_t r0)
{
    const Nano7Watch *w = &ui.watch;
    uint32_t mgr = nano7_os_model(WATCH_MODEL, WATCH_VT);
    uint32_t s = mgr ? watch_session(mgr) : 0;
    int64_t now = w->state == NANO7_WATCH_RUNS ? g_get_real_time() / 1000 : 0;
    /* a running one has the times when they were 0 */
    uint64_t total = MAX(now ? now - w->total : w->total, 0);
    uint64_t lap = MAX(now ? now - w->lap : w->lap, 0);

    for (;;) {
        if (ui.step && !mgr) {
            return false;
        }
        switch (ui.step++) {
        case 0:
            if (mgr) {
                break;
            }
            return call(c, WATCH_GET, 0, 0);
        case 1:
            if (!s) {
                break;
            }
            return call(c, WATCH_RESET, mgr, 0);
        case 2:
            if (w->state == NANO7_WATCH_NONE) {
                ui.step = 6;
                break;
            }
            call(c, WATCH_START, mgr, 0);
            c->a[2] = total;
            c->a[3] = total >> 32;
            return true;
        case 3:
            if (!s || ui.lap >= MIN(w->laps, NANO7_LINK_LAPS)) {
                break;
            }
            ui.step--;
            *c = (Call) { .fn = WATCH_LAP, .a = { s }, .at = 1,
                          .data = { w->ms[ui.lap++] } };
            return true;
        case 4:
            if (!s) {
                break;
            }
            return call(c, WATCH_FRESH, s, 0);
        case 5:
            if (!s) {
                break;
            }
            p64(s + 16, total);
            p64(s + 24, lap);
            if (now) {
                break;
            }
            return call(c, WATCH_STOP, mgr, 0);
        case 6:
            return call(c, OS_NEW, 8, 0);
        case 7:
            return call(c, OS_MESSAGE, r0, WATCH_BUTTONS);
        case 8:
            return call(c, OS_SEND, mgr, r0);
        default:
            if (ui.step > 9 + WATCH_LAST - WATCH_TOTAL + 1) {
                return false;
            }
            return tell(c, mgr, WATCH_TOTAL + ui.step - 10);
        }
    }
}

/*
 * The settings.  One object keeps them all under names, in a list for each
 * kind; the last word of an entry is an id.  Its functions do not mind a value
 * it has already, tell whoever cares, and save.
 */
#define OS_SETTINGS     0x08812ae0u
#define SETTINGS_VT     0x087ecf48u
#define SET_SWITCH      0x08453f9cu /* (settings, name, value) */
#define SET_NUMBER      0x08454020u
#define SET_LONG        0x08453e60u /* (settings, name, where 64 bits are) */
/* a code on the volume limit: the limit or -1, then a byte: 1 = locked */
#define LIMIT_LOCK      0x08a91a4cu

/* the last three are 64 bits: a double, and the halves of a song's id */
enum { SWITCH, NUMBER, KILOGRAMS, LOW, HIGH };

typedef struct Setting {
    const char *name;
    uint32_t at;                /* the name in the OS */
    uint8_t id;
    uint8_t kind;
} Setting;

static const Setting settings[NANO7_SETS] = {
    [NANO7_SET_SHAKE] = { "Playback.Shake", 0x087fb9c9, 0x1d },
    [NANO7_SET_SOUND_CHECK] = { "Playback.SoundCheck", 0x087fba19, 0x1f },
    [NANO7_SET_EQ] = { "Playback.EQ", 0x087fb928, 0x1a, NUMBER },
    [NANO7_SET_VOLUME_LIMIT] = { "Playback.VolumeLimit", 0x087fba7d, 0x20,
                                 NUMBER },
    [NANO7_SET_SLIDE_TIME] = { "Photos.TimePerSlide", 0x087fdfe2, 0x2c,
                               NUMBER },
    [NANO7_SET_SLIDE_REPEAT] = { "Photos.Repeat", 0x087fe018, 0x2e },
    [NANO7_SET_SLIDE_SHUFFLE] = { "Photos.Shuffle", 0x087fdff6, 0x2f },
    [NANO7_SET_VIDEO_START] = { "Video.StartPlaying", 0x087fbabd, 0x38,
                                NUMBER },
    [NANO7_SET_24_HOURS] = { "DateTime.TwentyFourHourClock", 0x087fb729,
                             0x3c },
    [NANO7_SET_MONO] = { "Accessibility.MonoAudio", 0x087fb65c, 0x5f },
    [NANO7_SET_INVERT] = { "Accessibility.Invert", 0x087fb696, 0x5e },
    [NANO7_SET_ZONE] = { "DateTime.TimeZone", 0x087fb6bf, 0x39, NUMBER },
    [NANO7_SET_CITY1] = { "DateTime.WorldClock1TimeZone", 0x087fb6d1, 0x3a,
                          NUMBER },
    [NANO7_SET_CITY2] = { "DateTime.WorldClock2TimeZone", 0x087fb6ee, 0x3b,
                          NUMBER },
    [NANO7_SET_CAPTIONS] = { "Video.TvPreferCCorSDH", 0x087fbaa7, 0x37 },
    [NANO7_SET_BLUETOOTH] = { "Bluetooth.Enabled", 0x087fbc81, 0x63 },
    [NANO7_SET_MILES] = { "Trainer.DistanceUnits", 0x087fe1c2, 0x43, NUMBER },
    [NANO7_SET_VOICE] = { "Trainer.VoiceFeedback", 0x087fe11f, 0x45, NUMBER },
    [NANO7_SET_WEIGHT] = { "Trainer.Weight", 0x087fe234, 0x4c, KILOGRAMS },
    [NANO7_SET_SONG_LO] = { "Trainer.PowerSong", 0x087fe0f4, 0x46, LOW },
    [NANO7_SET_SONG_HI] = { "Trainer.PowerSong", 0x087fe0f4, 0x46, HIGH },
};
/* the pages set these to 1 with their settings, the captions' only if on */
static const Setting set_24_hours = {
    "DateTime.UserSet24HourSetting", 0x087fb70b, 0x3d
};
static const Setting set_captions = { "Video.TvCaptions", 0x087fbb10, 0x36 };
static const Setting set_weight = { "Trainer.WeightCustomized", 0x087fe0b6,
                                    0x4d };
/* the PowerSong is this one if it is not 0 */
static const Setting set_playlist = { "Trainer.PowerPlaylist", 0x087fe243,
                                      0x47, LOW };

static uint32_t settings_object(void)
{
    uint32_t o = g32(OS_SETTINGS);

    return in_ram(o, 176) && !(o & 3) && g32(o) == SETTINGS_VT ? o : 0;
}

/* where the value is; the lists do not change once the OS is up */
static uint32_t setting_value(uint32_t o, const Setting *s, uint32_t *place)
{
    static const uint8_t list[] = { 116, 80, 92, 92, 92 };
    uint32_t size = 16 * (MIN(s->kind, KILOGRAMS) + 1);
    uint32_t at = g32(o + list[s->kind]);
    uint32_t n = (g32(o + list[s->kind] + 4) - at) / size;

    if (!in_ram(at, 4) || n > 256) {
        return 0;
    }
    if (*place >= n || g32(at + *place * size + size - 4) != s->id) {
        for (*place = 0; *place < n; ++*place) {
            if (g32(at + *place * size + size - 4) == s->id) {
                break;
            }
        }
        if (*place == n) {
            return 0;
        }
    }
    return at + *place * size + 8;
}

/* When the OS starts, each part of it brings its settings, with values to
 * begin with; what the user had chosen is read when most are there, and the
 * last ones come after that.  Until then they are nobody's choice. */
#define SETTINGS_NUMBERS  42
#define SETTINGS_SWITCHES 41

static bool settings_read(uint32_t o)
{
    return (g32(o + 84) - g32(o + 80)) / 32 >= SETTINGS_NUMBERS &&
           (g32(o + 120) - g32(o + 116)) / 16 >= SETTINGS_SWITCHES;
}

void nano7_osui_sets(int32_t set[NANO7_SETS])
{
    static uint32_t place[NANO7_SETS], chosen;
    uint32_t o = settings_object(), at;
    double kg;

    if (o && !settings_read(o)) {
        o = 0;
    }

    for (int i = 0; i < NANO7_SETS; i++) {
        at = o ? setting_value(o, &settings[i], &place[i]) : 0;
        set[i] = !at ? NANO7_SET_UNKNOWN :
                 settings[i].kind == SWITCH ? g8(at) :
                 (int32_t)g32(at + (settings[i].kind == HIGH ? 4 : 0));
        if (at && settings[i].kind == KILOGRAMS) {
            address_space_read(&address_space_memory, at,
                               MEMTXATTRS_UNSPECIFIED, &kg, sizeof(kg));
            at = setting_value(o, &set_weight, &chosen);
            set[i] = at && g8(at) && kg > 0 && kg < 1000 ? kg * 1000 + 0.5 : 0;
        }
    }
    if (g32(LIMIT_LOCK) != UINT32_MAX && g8(LIMIT_LOCK + 4) == 1) {
        set[NANO7_SET_VOLUME_LIMIT] = NANO7_SET_UNKNOWN;
    }
}

static int sets_ready(void)
{
    static const Known fn[] = {
        { SET_SWITCH, 0x4605b570 }, { SET_NUMBER, 0x4605b570 },
        { SET_LONG, 0x4605b570 },
    };

    return !timer_object() || !settings_object() ||
           !settings_read(settings_object()) ? 0 :
           known(fn, ARRAY_SIZE(fn)) ? 1 : -1;
}

static bool set_one(Call *c, const Setting *s, uint64_t v)
{
    char name[32];

    address_space_read(&address_space_memory, s->at, MEMTXATTRS_UNSPECIFIED,
                       name, sizeof(name));
    if (strncmp(name, s->name, sizeof(name))) {
        return false;
    }
    *c = (Call) { .fn = s->kind == SWITCH ? SET_SWITCH :
                        s->kind == NUMBER ? SET_NUMBER : SET_LONG,
                  .a = { settings_object(), s->at, v }, .at = -1 };
    if (s->kind > NUMBER) {
        c->at = 2;
        c->data[0] = v;
        c->data[1] = v >> 32;
    }
    return true;
}

static uint64_t set_wanted(int i)
{
    double kg = ui.set[i] / 1000.0;
    uint64_t v = (uint32_t)ui.set[i];

    if (settings[i].kind == KILOGRAMS) {
        memcpy(&v, &kg, sizeof(v));
    } else if (settings[i].kind > KILOGRAMS) {
        v = (uint64_t)(uint32_t)ui.set[NANO7_SET_SONG_HI] << 32 |
            (uint32_t)ui.set[NANO7_SET_SONG_LO];
    }
    return v;
}

static bool sets_next(Call *c, uint32_t r0)
{
    while (ui.step < 2 * NANO7_SETS) {
        int i = ui.step / 2;
        bool more = ui.step++ & 1;

        if (ui.mask & 1u << i &&
            (!more ? set_one(c, &settings[i], set_wanted(i)) :
             i == NANO7_SET_24_HOURS ? set_one(c, &set_24_hours, 1) :
             i == NANO7_SET_WEIGHT ? set_one(c, &set_weight, 1) :
             i == NANO7_SET_SONG_LO ? set_one(c, &set_playlist, 0) :
             i == NANO7_SET_CAPTIONS && ui.set[i] &&
             set_one(c, &set_captions, 1))) {
            return true;
        }
    }
    return false;
}

/* ------------------------------------------------------------- the jobs */
static const Job timer_job = { timer_ready, timer_next };
static const Job watch_job = { watch_ready, watch_next };
static const Job sets_job = { sets_ready, sets_next };

static void ended(int result)
{
    ui.result = result;
    qatomic_store_release(&ui.state, 0);
}

bool nano7_osui_running(void)
{
    return qatomic_load_acquire(&ui.state) == 2;
}

bool nano7_osui_hook(uint32_t *r)
{
    uint32_t r0 = r[0];
    Call c;

    switch (qatomic_load_acquire(&ui.state)) {
    case 0:
        return false;
    case 1:
        switch (nano7_osui_call_ok() ? ui.job->ready() : -1) {
        case 0:
            return false;
        case 1:
            break;
        default:
            ended(-1);
            return false;
        }
        memcpy(ui.r, r, sizeof(ui.r));
        ui.step = ui.lap = 0;
        qatomic_set(&ui.state, 2);
        break;
    default:
        if (r[13] != ui.r[13]) {
            return false;               /* a loop inside a call */
        }
    }
    if (ui.job->next(&c, r0)) {
        if (c.at >= 0) {
            c.a[c.at] = ui.r[13] - 48 + 8;
        }
        nano7_osui_call(r, ui.r, c.fn, c.a, 0);
        if (c.at >= 0) {
            p32(c.a[c.at], c.data[0]);
            p32(c.a[c.at] + 4, c.data[1]);
        }
        return true;
    }
    memcpy(r, ui.r, sizeof(ui.r));
    ended(0);
    return false;
}

static bool ask(const Job *job)
{
    if (qatomic_load_acquire(&ui.state) == 2) {
        return false;
    }
    qatomic_set(&ui.state, 0);
    ui.result = nano7_media_on ? 1 : -1;
    ui.job = job;
    return true;
}

static void asked(void)
{
    qatomic_store_release(&ui.state, nano7_media_on);
}

void nano7_osui_timer_set(const Nano7Timer *t)
{
    if (ask(&timer_job)) {
        ui.timer = *t;
        asked();
    }
}

void nano7_osui_watch_set(const Nano7Watch *w)
{
    if (ask(&watch_job)) {
        ui.watch = *w;
        asked();
    }
}

void nano7_osui_sets_set(uint32_t mask, const int32_t set[NANO7_SETS])
{
    if (ask(&sets_job)) {
        ui.mask = mask;
        memcpy(ui.set, set, sizeof(ui.set));
        asked();
    }
}

/* RetailOS 1.1.2: the contact filter at 0821aa86 calls 0841a37c
 * before it decides whether to eat a touch. Only send its activity
 * notification (4), never a contact. 0842ae80 owns the singleton. */
#define DISPLAY_MANAGER 0x08812ca4u
#define DISPLAY_NOTIFY  0x084069d8u

static int activity_ready(void)
{
    uint32_t o = g32(DISPLAY_MANAGER);
    if (!in_ram(o, 0x22c) || (o & 3) || g32(o) != 0x087a53cc ||
        g32(DISPLAY_NOTIFY) != 0x4604b570 ||
        g32(0x0841a3ae) != 0x21044628 || !in_ram(g32(o + 0x228), 4)) {
        return -1;
    }
    /* State 1 only. Do not wake a display the user switched off. */
    return g32(o + 4) == o + 40 && g32(o + 44) == 1 ? 1 : -1;
}

static bool activity_next(Call *c, uint32_t r0)
{
    return !ui.step++ && call(c, DISPLAY_NOTIFY, g32(DISPLAY_MANAGER), 4);
}

void nano7_osui_activity(void)
{
    static const Job activity = { activity_ready, activity_next };
    if (!qatomic_load_acquire(&ui.state) && ask(&activity)) {
        asked();
    }
}

int nano7_osui_state(void)
{
    return qatomic_load_acquire(&ui.state) ? 1 : ui.result;
}

void nano7_osui_cancel(void)
{
    qatomic_cmpxchg(&ui.state, 1, 0);
}

void nano7_osui_forget(void)
{
    qatomic_set(&ui.state, 0);
    ui.result = -1;
}

bool nano7_osui_asked(void)
{
    return qatomic_load_acquire(&ui.state) == 1;
}

/*
 * With nothing to do the UI thread sleeps, on a quiet page for up to a minute,
 * and what is asked for meanwhile would wait as long.  Another thread sends it
 * a message that its loop throws away.  Whether it sleeps, and where its
 * messages go, is on its stack.
 */
#define OS_THREADS      0x08aad6a0u /* 60 bytes each, +16 the stack pointer */
#define OS_THREADS_MAX  96
#define OS_POST         0x08406d40u /* (from, to, message, 1) */
#define MSG_NOTHING     0x46444c70u

static uint32_t asleep(void)
{
    for (unsigned i = 0; i < OS_THREADS_MAX; i++) {
        uint32_t sp = g32(OS_THREADS + 60 * i + 16), port;

        if (in_ram(sp, 256) && g32(sp + 0x6c) == 0x0800c1d7 &&
            g32(sp + 0xf4) == (nano7_media_place[NANO7_MEDIA_UI] + 10) + 1) {
            port = g32(sp + 0x60);
            return in_ram(port, 96) && g32(port + 8) == port &&
                   g32(port + 56) == port + 48 ? port : 0;
        }
    }
    return 0;
}

bool nano7_osui_wake(uint32_t *r, const uint32_t *was, uint32_t back)
{
    uint32_t port = asleep(), a[4] = { port, port, was[13] - 48, 1 };

    if (!port || !nano7_osui_call_ok() || g32(OS_POST) != 0x9300b508) {
        return false;
    }
    nano7_os_call(r, was, OS_POST, a, 0, back);
    p32(was[13] - 48, MSG_NOTHING);
    return true;
}

/*
 * The OS's thread for one-shot timers ("TimerMgr") has the lowest priority
 * but the idle thread's.  The nano always has time left for it.  Here a page
 * that never stops drawing can take the whole CPU (the clock face with three
 * dials on the iPod touch 4), and then the half second that tells one press of
 * Home from two never ends: Home does nothing.  So when the thread is ready at
 * two pictures in a row and has not run in between, it gets the UI threads'
 * priority until it waits again.  Called at each picture, on the vCPU, in the
 * OS's display thread; the OS reads the priority when it sorts a thread into
 * the ready list.
 */
#define OS_THREAD_WAITS 28          /* 0 = ready */
#define OS_THREAD_PRIO  36          /* smaller = first */
#define TIMERS_PRIO     64
#define TIMERS_UI_PRIO  49

static bool is_timers(uint32_t t)
{
    uint32_t prio = g32(t + OS_THREAD_PRIO);

    return g32(t + 12) == 0x080250cdu && g32(t + 24) == 0x7f68 &&
           (prio == TIMERS_PRIO || prio == TIMERS_UI_PRIO);
}

void nano7_osui_timers(void)
{
    static uint32_t t, ready_sp;
    static unsigned look;
    uint32_t sp;

    if (!t || !is_timers(t)) {
        ready_sp = 0;
        t = 0;
        if (look++ & 63) {
            return;
        }
        for (unsigned i = 0; !t && i < OS_THREADS_MAX; i++) {
            if (is_timers(OS_THREADS + 60 * i)) {
                t = OS_THREADS + 60 * i;
            }
        }
        if (!t) {
            return;
        }
    }
    if (g32(t + OS_THREAD_WAITS)) {
        ready_sp = 0;
        if (g32(t + OS_THREAD_PRIO) == TIMERS_UI_PRIO) {
            p32(t + OS_THREAD_PRIO, TIMERS_PRIO);
        }
        return;
    }
    sp = g32(t + 16);
    if (sp == ready_sp && g32(t + OS_THREAD_PRIO) == TIMERS_PRIO) {
        p32(t + OS_THREAD_PRIO, TIMERS_UI_PRIO);
    }
    ready_sp = sp;
}
