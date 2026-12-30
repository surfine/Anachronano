// SPDX-License-Identifier: MIT
/*
 * link.m -- the nano and iOS as one player.
 *
 * QEMU shares the nano's state and takes requests through POSIX shared
 * memory (nano7_link.h).  Four times a second this side compares both:
 *
 *   volume, brightness  one value on both sides.  Whoever changed it last
 *                       wins; at the start that is iOS.
 *   play / pause        iOS's controls (lock screen, app switcher, headphone
 *                       button, AirPods) go to the nano.
 *   the song            the nano's library carries iOS's own persistent ids,
 *                       so title and cover come from the iOS library.
 *   the timer           timer.m
 *   the stopwatch       watch.m
 *   settings            settings.m
 *   the battery         the nano shows iOS's.
 *   the accelerometer   motion.m
 *
 * MRC, iOS 5.1 APIs.
 */
#import <UIKit/UIKit.h>
#import <MediaPlayer/MediaPlayer.h>
#import <AudioToolbox/AudioToolbox.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <dlfcn.h>
#include <errno.h>
#include <math.h>
#include "coldboot-machine-20261201/nano7_link.h"
#import "link.h"
#if defined(__aarch64__)
#import "modern_clock.h"
#import "modern_pim.h"
#import "modern_rec.h"
#import "modern_applemusic.h"
#endif
#import "audio.h"
#import "unity.h"
#import "stats.h"
#import "lists.h"
#import "memos.h"
#import "pim.h"
#import "timer.h"
#import "watch.h"
#import "settings.h"
#import "motion.h"
#if defined(__aarch64__)
#import "se_bridge.h"
#endif
#include "testhooks.h"

static Nano7Link *g_l;
static NSTimer *g_timer;
static int g_nano6;                /* the nano 6: its own chips, not Pixo OS */
static uint32_t g_gen, g_beat;
static int g_beatOld;               /* ticks since QEMU last copied */
static int g_lived;                 /* it has copied since it was started */

/* requests wait here; QEMU does one at a time, newest of a kind wins */
static int g_want[NANO7_LINK_ACTIVITY + 1];   /* arg + 1, 0 = none */
static int g_sent;                  /* the kind being done, 0 = none */

/* a value both sides show: what each had when they last agreed */
typedef struct { int up, guest; float host; int wait; } Pair;
static Pair g_vol, g_bri;

/* A trace of the link, for a device whose log nobody can read: a marker
 * file turns it on, and then every line goes to a file in the app's own
 * directory.  Without the marker nothing is written. */
#define N6_MARK   @"/var/mobile/Documents/n6link-trace"
#define N6_TRACE  @"/var/mobile/Library/nanoontouch4/n6link.txt"

static int n6_trace_on(void)
{
    static int on = -1;

    if (on < 0) {
        on = [[NSFileManager defaultManager] fileExistsAtPath:N6_MARK] ? 1 : 0;
    }
    return on;
}

static void n6_trace(NSString *line)
{
    static NSFileHandle *fh;
    NSData *d;

    if (!n6_trace_on()) {
        return;
    }
    if (!fh) {
        [[NSFileManager defaultManager] createFileAtPath:N6_TRACE contents:[NSData data]
                                            attributes:nil];
        /* kept for the app's life: an autoreleased handle would be gone
         * with the pool, and the next line would use a freed object */
        fh = [[NSFileHandle fileHandleForWritingAtPath:N6_TRACE] retain];
        if (!fh) {
            return;
        }
    }
    d = [[line stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
    @try {
        [fh seekToEndOfFile];
        [fh writeData:d];
    }
    @catch (NSException *e) {
        fh = nil;
    }
}

/* where the shared memory really is: the name alone does not say */
static NSString *n6_trace_path(int fd)
{
#ifdef F_GETPATH
    char p[512];

    if (fcntl(fd, F_GETPATH, p) == 0) {
        return [NSString stringWithUTF8String:p];
    }
#endif
    return @"(unknown)";
}

static NSString *n6_trace_where(int fd)
{
    struct stat st;

    if (fstat(fd, &st) == 0) {
        return [NSString stringWithFormat:@"%@ dev=%u ino=%u",
                n6_trace_path(fd), (unsigned)st.st_dev, (unsigned)st.st_ino];
    }
    return @"(no stat)";
}

static unsigned long long g_songId;
static uint32_t g_songPlay;

static void map(void)
{
    int fd;
    void *p;
    const char *name;

    if (g_l) {
        return;
    }
#if defined(__aarch64__)
    const char *lp = nano_se_link_path();
    if (strncmp(lp, "file:", 5) == 0) {
        name = lp + 5;
        fd = open(name, O_RDWR | O_CREAT, 0600);
    } else {
        name = lp;
        fd = shm_open(name, O_RDWR | O_CREAT, 0666);
    }
#else
    name = g_nano6 ? NANO6_LINK_NAME : NANO7_LINK_NAME;
    fd = shm_open(name, O_RDWR | O_CREAT, 0666);
#endif
    if (fd < 0) {
        n6_trace([NSString stringWithFormat:@"map: %s failed: %s",
                  name, strerror(errno)]);
        return;
    }
    n6_trace([NSString stringWithFormat:@"map: %s at %@", name, n6_trace_where(fd)]);
    ftruncate(fd, sizeof(Nano7Link));   /* fails if QEMU was here first */
    p = mmap(NULL, sizeof(Nano7Link), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (p != MAP_FAILED) {
        g_l = p;
    } else {
        n6_trace([NSString stringWithFormat:@"map: %s mmap failed: %s",
                  name, strerror(errno)]);
    }
}

/* the nano's OS runs and QEMU keeps the copy fresh */
static int alive(void)
{
    return g_l && g_timer && g_l->magic == NANO7_LINK_MAGIC && g_l->g_beat &&
           g_beatOld < 8;
}

int nano_link_playing(void)
{
    return alive() && g_l->g_play == NANO7_PLAY_PLAYING;
}

int nano_link_film(void)
{
    return alive() && g_l->g_film;
}

void nano_link_late(unsigned ms)
{
    int by = g_l ? (int)(g_l->h_late - ms) : 0;

    if (by < -10 || by > 10) {          /* a new one moves the film's pictures */
        g_l->h_late = ms;
    }
}

int nano_link_has_song(void)
{
    return alive() && g_l->g_play != NANO7_PLAY_NONE;
}

static void push(void)
{
    int k;

    if (!alive() || g_l->g_ack != g_l->h_seq) {
        return;
    }
    g_sent = 0;
    for (k = 1; k <= NANO7_LINK_ACTIVITY; k++) {
        if (g_want[k]) {
            g_l->h_cmd = k;
            g_l->h_arg = g_want[k] - 1;
            __atomic_store_n(&g_l->h_seq, g_l->h_seq + 1, __ATOMIC_RELEASE);
            g_want[k] = 0;
            g_sent = k;
            return;
        }
    }
}

static void ask(int kind, int arg)
{
    g_want[kind] = arg + 1;
    if (kind == NANO7_LINK_PLAY && alive()) {
        nano_audio_hush(!arg);
    }
    push();
}

static int asked(int kind)
{
    return g_want[kind] || (g_sent == kind && g_l->g_ack != g_l->h_seq);
}

/* The nano 6 keeps its volume and brightness in its own chips, not in
 * the OS's settings: the link for it is a smaller one (nano6_link.c). */
void nano_link_set_nano6(int yes)
{
    if (g_nano6 == yes) {
        return;
    }
    g_nano6 = yes;
    g_l = NULL;                    /* the other name, another mapping */
}

/* --------------------------------------------------- volume, brightness --- */

static float hostVolume(void)
{
#if defined(__aarch64__)
    return nano_se_get_volume();
#else
    Float32 v = 0;
    UInt32 n = sizeof(v);

    if (AudioSessionGetProperty(kAudioSessionProperty_CurrentHardwareOutputVolume,
                                &n, &v) != noErr) {
        return -1;
    }
    return v;
#endif
}

static void setHostVolume(float v)
{
#if defined(__aarch64__)
    UIWindow *w = nil;
    for (UIScene *scene in [[UIApplication sharedApplication] connectedScenes]) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            for (UIWindow *cand in ((UIWindowScene *)scene).windows) {
                if (cand.isKeyWindow) { w = cand; break; }
            }
            if (!w) w = ((UIWindowScene *)scene).windows.firstObject;
            if (w) break;
        }
    }
    if (!w) w = [[UIApplication sharedApplication] keyWindow];
    nano_se_set_volume(v, w);
#else
    [[MPMusicPlayerController applicationMusicPlayer] setVolume:v];
#endif
}

static float hostBrightness(void)
{
    return [[UIScreen mainScreen] brightness];
}

/* UIScreen's level ends with the app; the Settings app stores it the way
 * below, and SpringBoard then keeps it */
static void setHostBrightness(float v)
{
#if defined(__aarch64__)
    if (nano_se_benchmarking()) return;
#endif
    [[UIScreen mainScreen] setBrightness:v];
#if !defined(__aarch64__)
    static CFStringRef const app = CFSTR("com.apple.springboard");
    static CFStringRef const key = CFSTR("SBBacklightLevel2");
    static void (*changed)(CFStringRef, CFStringRef);
    static void (*setLevel)(float);

    if (!changed) {
        changed = dlsym(RTLD_DEFAULT, "GSSendAppPreferencesChanged");
        setLevel = dlsym(RTLD_DEFAULT, "GSEventSetBacklightLevel");
    }
    if (changed && setLevel) {
        CFPreferencesSetAppValue(key, [NSNumber numberWithFloat:v], app);
        CFPreferencesAppSynchronize(app);
        setLevel(v);
        changed(app, key);
    }
#endif
}

static void agree(Pair *p, int kind, int guest, int full, float host,
                 void (*setHost)(float), float (*getHost)(void))
{
    if (host < 0 || guest < 0 || guest > full || asked(kind)) {
        return;
    }
    if (p->wait) {                      /* the nano's answer to a request */
        p->wait = 0;
        p->guest = guest;
    }
    if (!p->up || fabsf(host - p->host) > 0.004f) {
        p->up = 1;
        p->host = host;
        if (abs((int)lrintf(host * full) - guest) * 40 > full) {
            p->wait = 1;
            ask(kind, (int)lrintf(host * full));
        }
        p->guest = guest;
    } else if (guest != p->guest) {
        p->guest = guest;
        setHost((float)guest / full);
        p->host = getHost();            /* iOS may round it */
    }
}

/* ------------------------------------------------------------- the song --- */

/* What iOS shows on the lock screen and sends to a car or a headset.  With
 * the nano in front it can wait until the nano's page has opened: iOS takes
 * some 40 ms of the CPU for the cover, right when the nano needs it most. */
#define SONG_TICKS 6

#if defined(__aarch64__)
/* For a library mounted from the media manifest (the SE app's media folder),
 * the song ids do not have to exist in iOS's own music library, so
 * MPMediaQuery has nothing.  An optional tab-separated "nowplaying.tsv" in
 * the media folder (hex id, title, artist, album, ms) fills the lock screen
 * and Control Center card instead. */
static void sidecarSong(unsigned long long pid, NSMutableDictionary *d)
{
    const char *dir = getenv("NANO7_MEDIA");
    if (!dir || !*dir) {
        return;
    }
    NSString *p = [[NSString stringWithUTF8String:dir]
        stringByAppendingPathComponent:@"nowplaying.tsv"];
    NSString *t = [NSString stringWithContentsOfFile:p
                                            encoding:NSUTF8StringEncoding
                                               error:NULL];
    if (!t) {
        return;
    }
    char want[20];
    snprintf(want, sizeof want, "%016llx", pid);
    NSString *wantS = [NSString stringWithUTF8String:want];
    NSArray *lines = [t componentsSeparatedByString:@"\n"];
    for (NSString *line in lines) {
        NSArray *f = [line componentsSeparatedByString:@"\t"];
        if ([f count] < 5) {
            continue;
        }
        if (![[[f objectAtIndex:0] lowercaseString] isEqualToString:wantS]) {
            continue;
        }
        NSString *title = [f objectAtIndex:1], *artist = [f objectAtIndex:2],
                 *album = [f objectAtIndex:3];
        if ([title length]) {
            [d setObject:title forKey:MPMediaItemPropertyTitle];
        }
        if ([artist length]) {
            [d setObject:artist forKey:MPMediaItemPropertyArtist];
        }
        if ([album length]) {
            [d setObject:album forKey:MPMediaItemPropertyAlbumTitle];
        }
        double ms = [[f objectAtIndex:4] doubleValue];
        if (ms > 0) {
            [d setObject:[NSNumber numberWithDouble:ms / 1000.0]
                  forKey:MPMediaItemPropertyPlaybackDuration];
        }
        return;
    }
}
#endif

static void showSong(void)
{
#if defined(__aarch64__)
    if (nano_modern_am_owns_playback()) {
        return;
    }
#endif
    static unsigned long long was;
    static uint32_t wasPlay;
    static int ticks;
    unsigned long long pid = (unsigned long long)g_l->g_id_hi << 32 | g_l->g_id_lo;
    uint32_t play = g_l->g_play;
    MPNowPlayingInfoCenter *c = [MPNowPlayingInfoCenter defaultCenter];

#if defined(__aarch64__)
    /* Previous can rewind without changing the persistent ID or play state. */
    static uint32_t lastPosition;
    uint32_t position = g_l->g_pos_ms;
    BOOL rewind = position < 0x7fffffff && lastPosition > position + 500;
    if (position < 0x7fffffff) lastPosition = position;
    if (!rewind && pid == g_songId && play == g_songPlay) {
#else
    if (pid == g_songId && play == g_songPlay) {
#endif
        return;
    }
    if (pid != was || play != wasPlay) {
        was = pid;
        wasPlay = play;
        ticks = 0;
    }
    if (ticks++ < SONG_TICKS &&
        [[UIApplication sharedApplication] applicationState] ==
        UIApplicationStateActive) {
        return;
    }
    g_songPlay = play;
    if (g_nano6) {
        if (play == NANO7_PLAY_NONE) {
            if ([c respondsToSelector:@selector(setPlaybackState:)]) {
                [c setPlaybackState:0];
            }
            if (g_songId) {
                [c setNowPlayingInfo:nil];
            }
            g_songId = 0;
            return;
        }
        g_songId = 1;
        NSMutableDictionary *d = [NSMutableDictionary dictionary];
        [d setObject:@"iPod nano (6th generation)" forKey:MPMediaItemPropertyTitle];
        [d setObject:@"Anachronano" forKey:MPMediaItemPropertyArtist];
        [d setObject:[NSNumber numberWithDouble:play == NANO7_PLAY_PLAYING ? 1.0 : 0.0]
              forKey:MPNowPlayingInfoPropertyPlaybackRate];
        if ([c respondsToSelector:@selector(setPlaybackState:)]) {
            [c setPlaybackState:play == NANO7_PLAY_PLAYING ? 1 : 2];
        }
        [c setNowPlayingInfo:d];
        return;
    }
    if (play == NANO7_PLAY_NONE || pid == ~0ull) {
        if ([c respondsToSelector:@selector(setPlaybackState:)]) {
            [c setPlaybackState:0];         /* MPNowPlayingPlaybackStateStopped */
        }
        if (g_songId) {
            [c setNowPlayingInfo:nil];
        }
        g_songId = 0;
        return;
    }
    g_songId = pid;

    MPMediaQuery *q = [[MPMediaQuery alloc] init];
    [q addFilterPredicate:[MPMediaPropertyPredicate
        predicateWithValue:[NSNumber numberWithUnsignedLongLong:pid]
               forProperty:MPMediaItemPropertyPersistentID]];
    MPMediaItem *it = [[q items] count] ? [[q items] objectAtIndex:0] : nil;
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    if (it) {
        NSString *keys[] = {
            MPMediaItemPropertyTitle, MPMediaItemPropertyArtist,
            MPMediaItemPropertyAlbumTitle, MPMediaItemPropertyArtwork,
            MPMediaItemPropertyPlaybackDuration,
        };
        for (unsigned i = 0; i < sizeof(keys) / sizeof(keys[0]); i++) {
            id v = [it valueForProperty:keys[i]];
            if (v) {
                [d setObject:v forKey:keys[i]];
            }
        }
    }
#if defined(__aarch64__)
    if (!it) {
        sidecarSong(pid, d);
    }
#endif
    if (g_l->g_pos_ms < 0x7fffffff) {
        [d setObject:[NSNumber numberWithDouble:g_l->g_pos_ms / 1000.0]
              forKey:MPNowPlayingInfoPropertyElapsedPlaybackTime];
    }
    [d setObject:[NSNumber numberWithDouble:play == NANO7_PLAY_PLAYING]
          forKey:MPNowPlayingInfoPropertyPlaybackRate];
    if ([c respondsToSelector:@selector(setPlaybackState:)]) {
        /* 1 = playing, 2 = paused (MPNowPlayingPlaybackState) */
        [c setPlaybackState:play == NANO7_PLAY_PLAYING ? 1 : 2];
    }
    [c setNowPlayingInfo:d];
    [q release];
}

void nano_link_remote(UIEvent *e)
{
    if ([e type] != UIEventTypeRemoteControl || !alive()) {
        return;
    }
    switch ([e subtype]) {
    case UIEventSubtypeRemoteControlPlay:
        ask(NANO7_LINK_PLAY, 1);
        break;
    case UIEventSubtypeRemoteControlPause:
    case UIEventSubtypeRemoteControlStop:
        ask(NANO7_LINK_PLAY, 0);
        break;
    case UIEventSubtypeRemoteControlTogglePlayPause:
        ask(NANO7_LINK_PLAY, !nano_link_playing());
        break;
    case UIEventSubtypeRemoteControlNextTrack:
        ask(NANO7_LINK_SKIP, 1);
        break;
    case UIEventSubtypeRemoteControlPreviousTrack:
        ask(NANO7_LINK_SKIP, 0);
        break;
    default:
        break;
    }
}

#if defined(__aarch64__)
int nano_link_skip(int next)
{
    if (!nano_link_has_song()) return 0;
    ask(NANO7_LINK_SKIP, next);
    return 1;
}
#endif

void nano_link_pause(void)
{
    if (nano_link_playing()) {
        ask(NANO7_LINK_PLAY, 0);
    }
}

void nano_link_resume(void)
{
    if (nano_link_has_song()) {
        ask(NANO7_LINK_PLAY, 1);
    }
}

unsigned long long nano_link_song_at(unsigned *ms)
{
    if (!nano_link_has_song()) {
        return 0;
    }
    *ms = g_l->g_pos_ms < 0x7fffffff ? g_l->g_pos_ms : 0;
    return (unsigned long long)g_l->g_id_hi << 32 | g_l->g_id_lo;
}

int nano_link_play_songs(const uint64_t *id, unsigned n, unsigned index,
                         unsigned ms, int repeat, int play)
{
    int k;

    if (!alive() || g_l->g_ack != g_l->h_seq || n > NANO7_LINK_SONGS) {
        return 0;
    }
    for (k = 1; k <= NANO7_LINK_ACTIVITY; k++) {
        if (g_want[k]) {
            return 0;       /* ms is for now, not for after the others */
        }
    }
    memcpy(g_l->h_song, id, n * sizeof(*id));
    g_l->h_count = n;
    g_l->h_index = index;
    g_l->h_ms = ms;
    g_l->h_repeat = repeat;
    ask(NANO7_LINK_SONG, play);
    return 1;
}

int nano_link_songs_done(void)
{
    return !g_l || asked(NANO7_LINK_SONG) ? 0 : g_l->g_failed ? -1 : 1;
}

void nano_link_songs_ask(void)
{
    ask(NANO7_LINK_QUEUE, 0);
}

int nano_link_songs(uint64_t *id, unsigned *index, int *repeat)
{
    unsigned n;

    push();
    if (!alive()) {
        return 0;
    }
    if (asked(NANO7_LINK_QUEUE)) {
        return -1;
    }
    n = g_l->g_count;
    if (n > NANO7_LINK_SONGS || g_l->g_index >= n) {
        return 0;
    }
    memcpy(id, g_l->g_song, n * sizeof(*id));
    *index = g_l->g_index;
    *repeat = g_l->g_repeat;
    return n;
}

static int g_dimmed;
static NSTimeInterval nextActivity;

void nano_link_contact(void)
{
    /* A real contact already resets the OS timer. Don't interrupt a
     * gesture or its animation with a second UI-thread job. */
    nextActivity = [NSProcessInfo processInfo].systemUptime + 8;
    g_want[NANO7_LINK_ACTIVITY] = 0;
}

void nano_link_dimmed(int dimmed)
{
    g_dimmed = dimmed;
    if (dimmed && g_timer) ask(NANO7_LINK_SCREEN, 2);
}

int nano_link_screen_off(void)
{
    return alive() && !g_l->g_screen;
}

int nano_link_timer_over(void)
{
    return alive() && g_l->g_tstate == NANO7_TIMER_OVER;
}

void nano_link_screen(int on)
{
    if (g_timer) {
        ask(NANO7_LINK_SCREEN, on);
    }
}

void nano_link_timer(int nano)
{
#if defined(__aarch64__)
    (void)nano;
#else
    map();
    if (nano > 0) {
        nano_timer_enter(g_l);
        nano_watch_enter(g_l);
        nano_settings_look();
    } else if (!nano) {
        /* what a QEMU that has crashed said last is still right */
        nano_timer_leave(g_l, g_lived);
        nano_watch_leave(g_l, g_lived);
        if (alive()) {
            nano_settings_tick(g_l);
        }
    } else {
        nano_timer_hide(g_l);
    }
#endif
}

/* UIDevice knows it in steps of 5 % */
static void showBattery(void)
{
    UIDevice *d = [UIDevice currentDevice];
    UIDeviceBatteryState st = [d batteryState];
    float v = [d batteryLevel];

#ifdef NANO_TEST
    double t[2];

    if (test_read("batt", t, 2) == 2) {
        v = t[0] < 0 ? -1 : t[0] / 100;
        st = t[1] == 1 ? UIDeviceBatteryStateCharging :
             t[1] == 2 ? UIDeviceBatteryStateFull :
             UIDeviceBatteryStateUnplugged;
    }
#endif
    g_l->h_power = st == UIDeviceBatteryStateCharging ? NANO7_POWER_CHARGES :
                   st == UIDeviceBatteryStateFull ? NANO7_POWER_FULL :
                   NANO7_POWER_BATTERY;
    __atomic_store_n(&g_l->h_batt, v < 0 ? 0 : 1 + (int)lrintf(v * 100),
                     __ATOMIC_RELEASE);
}

@interface NanoLink : NSObject
@end
@implementation NanoLink
+ (void)tick:(NSTimer *)t
{
    map();
    if (g_nano6 && n6_trace_on()) {
        static unsigned lastBeat = ~0u;
        static NSTimeInterval lastBeatAt = 0;
        unsigned beat = g_l ? g_l->g_beat : 0;
        NSTimeInterval now = [NSProcessInfo processInfo].systemUptime;

        if (beat != lastBeat || now - lastBeatAt > 2) {
            n6_trace([NSString stringWithFormat:
                      @"beat: magic=0x%x gen=%u g_gen=%u beat=%u h_seq=%u "
                      @"vol=%u bri=%u scr=%u alive=%d",
                      g_l ? g_l->magic : 0, g_l ? g_l->gen : 0, g_gen, beat,
                      g_l ? g_l->h_seq : 0, g_l ? g_l->g_volume : 0,
                      g_l ? g_l->g_bright : 0, g_l ? g_l->g_screen : 0,
                      alive()]);
            lastBeat = beat;
            lastBeatAt = now;
        }
    }
    if (!g_l || g_l->magic != NANO7_LINK_MAGIC) {
        return;
    }
#if !defined(__aarch64__)
    if (!g_nano6) {
        /* the nano 6's OS has none of these */
        nano_stats_tick(g_l);
        nano_lists_tick();
        nano_memos_tick();
        nano_pim_tick();
    }
#else
    if (!g_nano6) {
        nano_modern_pim_tick();
    }
    nano_modern_rec_tick();
#endif
    showBattery();
    if (g_l->gen != g_gen) {            /* another QEMU: iOS's values again */
        g_gen = g_l->gen;
        g_vol.up = g_bri.up = 0;
#if !defined(__aarch64__)
        nano_settings_reset();
#endif
        g_beat = g_l->g_beat;           /* maybe the last one's: wait for a */
        g_beatOld = 8;                  /* new beat */
        g_lived = 0;
        return;
    }
    g_beatOld = g_l->g_beat == g_beat ? g_beatOld + 1 : 0;
    g_beat = g_l->g_beat;
    if (g_nano6 && n6_trace_on()) {
        static unsigned lastVol = ~0u, lastBri = ~0u, lastScr = ~0u;
        static float lastHV = -1, lastHB = -1;
        float hv = hostVolume(), hb = hostBrightness();

        if (g_l->g_volume != lastVol || g_l->g_bright != lastBri ||
            g_l->g_screen != lastScr || hv != lastHV || hb != lastHB) {
            n6_trace([NSString stringWithFormat:
                      @"tick: beat=%u gen=%u nano6vol=%u nanobri=%u nanoscr=%u "
                      @"hostvol=%.3f hostbri=%.3f dimmed=%d want=%d seq=%u",
                      g_beat, g_l->gen, g_l->g_volume, g_l->g_bright, g_l->g_screen,
                      hv, hb, g_dimmed, g_want[NANO7_LINK_VOLUME] - 1,
                      g_l->h_seq]);
            lastVol = g_l->g_volume;
            lastBri = g_l->g_bright;
            lastScr = g_l->g_screen;
            lastHV = hv;
            lastHB = hb;
        }
    }
    if (!g_nano6) {
        nano_motion_tick(alive() ? g_l : NULL);
    }
    if (!alive()) {
        return;
    }
    g_lived = 1;
#if defined(__aarch64__)
    if (!g_nano6) {
        nano_modern_clock_tick(g_l);
        nano_modern_am_tick(g_l);
    }
#endif
    push();
#if !defined(__aarch64__)
    if (!g_nano6) {
        nano_timer_tick(g_l);
        nano_watch_tick(g_l);
        nano_settings_tick(g_l);
    }
    /* the song first: the nano clicks when its volume changes, and iOS's
     * music would stop for that */
    if (g_nano6 || !nano_unity_tick()) {
        agree(&g_vol, NANO7_LINK_VOLUME, g_l->g_volume, 256, hostVolume(),
             setHostVolume, hostVolume);
    }
#else
    agree(&g_vol, NANO7_LINK_VOLUME, g_l->g_volume, 256, hostVolume(),
         setHostVolume, hostVolume);
#endif
    /* in the background the screen belongs to somebody else, and a nano with
     * its screen off has nothing to say about it */
    if ((g_dimmed || g_l->g_screen) &&
        [UIApplication sharedApplication].applicationState == UIApplicationStateActive) {
        NSTimeInterval now = [NSProcessInfo processInfo].systemUptime;
        if (now >= nextActivity && !asked(NANO7_LINK_SCREEN)) {
            ask(NANO7_LINK_ACTIVITY, 0);
            nextActivity = now + 8;
        }
        if (!g_dimmed) {
            agree(&g_bri, NANO7_LINK_BRIGHT, g_l->g_bright, 100, hostBrightness(),
                  setHostBrightness, hostBrightness);
        }
    }
    showSong();
}
@end

int nano_link_park(pid_t pid)
{
    if (pid <= 0 || !alive() || g_l->g_pid != pid) {
        return 0;
    }
    __atomic_store_n(&g_l->h_park, pid, __ATOMIC_RELEASE);
    return 1;
}

int nano_link_unpark(pid_t pid)
{
    uint32_t p = pid;

    return g_l && __atomic_compare_exchange_n(&g_l->h_park, &p, 0, 0,
                                              __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE);
}

int nano_link_parked(void)
{
    map();
    return g_l && g_l->magic == NANO7_LINK_MAGIC && g_l->g_saved &&
           g_l->g_saved == g_l->g_pid;
}

int nano_link_saved(pid_t pid)
{
    return g_l && __atomic_load_n(&g_l->g_saved, __ATOMIC_ACQUIRE) == pid;
}

void nano_link_start(void)
{
    if (g_timer) {
        return;
    }
    n6_trace([NSString stringWithFormat:@"start: nano6=%d", g_nano6]);
    [[UIDevice currentDevice] setBatteryMonitoringEnabled:YES];
    map();
    if (g_l) {
        showBattery();                  /* before QEMU starts */
    }
    /* A warm return has the same generation but iOS owns the settings. */
    g_vol.up = g_bri.up = 0;
#if !defined(__aarch64__)
    nano_settings_reset();
#endif
    memset(g_want, 0, sizeof(g_want));
    /* it may have been saved in the background, its screen off */
    g_want[NANO7_LINK_SCREEN] = 1 + 1;
    g_beatOld = 8;                      /* not alive before the first beat */
    g_lived = 0;
    g_beat = g_l ? g_l->g_beat : 0;
    g_timer = [[NSTimer timerWithTimeInterval:0.25 target:[NanoLink class]
                                     selector:@selector(tick:) userInfo:nil
                                      repeats:YES] retain];
    [[NSRunLoop mainRunLoop] addTimer:g_timer forMode:NSRunLoopCommonModes];
}

void nano_link_stop(void)
{
    [g_timer invalidate];
    [g_timer release];
    g_timer = nil;
    nano_motion_tick(NULL);
}
