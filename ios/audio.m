// SPDX-License-Identifier: MIT
/*
 * audio.m -- play the nano's sound through iOS.
 *
 * QEMU writes the guest's I2S stream into a shared ring
 * (audio-out=shm:/nano7.audio, nano7_audioring.h).  This side plays it with
 * an AudioQueue in the Playback audio session, so iOS routes it like any
 * music app: speaker, headphones, Bluetooth, or a Dock accessory.
 *
 * The session is only held while the nano makes sound: the guest's I2S
 * never stops (it streams zeros when idle), so a 4 Hz poll looks for
 * non-zero samples in what arrived, starts the queue on sound and stops it
 * after a few silent seconds.  For a song or a film it starts as soon as the
 * nano's player does, some tenths of a second before the first sample, and
 * keeps on through its quiet places.  With a song paused the session stays ours, so
 * that iOS's controls stay the nano's (link.m); after any other sound it is
 * let go and other apps' audio resumes.  Like the iPod app, playback pauses
 * when the headphones (or another output) go away, and for a call or an alarm.
 * While the nano records (mic.m) it is a session for both directions.
 *
 * MRC, iOS 5.1 APIs (AudioSession C API for route changes).
 */
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#include <sys/mman.h>
#include <fcntl.h>
#include "coldboot-machine-20261201/nano7_audioring.h"
#import "audio.h"
#import "link.h"
#import "mic.h"
#import "unity.h"
#if defined(__aarch64__)
#import "se_bridge.h"
#endif

@interface NSObject (NanoCelestial)     /* comes with MediaPlayer */
+ (id)sharedAVSystemController;
- (BOOL)getActiveCategoryVolume:(float *)v andName:(NSString **)name;
@end

#define NBUF        4
#define BUF_FRAMES  1024        /* 23 ms at 44.1 kHz */
#define LAT_MAX_MS  250         /* further behind than this: skip ahead */
#define LAT_KEEP_MS 100
#define PRIME_MS    100         /* the guest writes ~23 ms bursts, some late */
#define FADE_FRAMES 220         /* 5 ms: crossfade a skip, ramp an underrun */
#define IDLE_SECS   4           /* quiet this long: give the session back */
#define PAUSE_SECS  20          /* a song paused may go on any moment */

static Nano7AudioRing *g_ring;
static AudioQueueRef g_q;
static uint32_t g_qrate;
static AudioQueueBufferRef g_buf[NBUF];
static uint32_t g_rd, g_gen;
static int g_primed;
static int g_fade;                 /* next sound fades in from silence */
static volatile float g_level;     /* ms in the ring when a buffer is filled */
static float g_way;                /* ms from the queue to the ear */
static int g_rateAsked;
static uint32_t g_lastWr;
static double g_lastSound;
static NSTimer *g_poll;
static int g_hadSong;              /* this session played a song */
static int g_interrupted;          /* in the middle of a song */
static CFAbsoluteTime g_holdUntil; /* the tail of a song just interrupted */
#define HOLD_SECS 1.5
static int g_sessionUp;
static int g_record;               /* the session has the microphone, too */
static int g_proxy;                /* Apple Music systemMusicPlayer owns output */

static void mapRing(void)
{
    size_t len = sizeof(Nano7AudioRing) + NANO7_RING_BYTES;
    int fd;
    void *p;

    if (g_ring) {
        return;
    }
#if defined(__aarch64__)
    const char *ap = nano_se_audio_path();
    if (strncmp(ap, "file:", 5) == 0) {
        fd = open(ap + 5, O_RDONLY);
    } else {
        fd = shm_open(ap, O_RDONLY);
    }
#else
    fd = shm_open(NANO7_RING_NAME, O_RDONLY);
#endif
    if (fd < 0) {
        return;                         /* QEMU has not made it yet */
    }
    p = mmap(NULL, len, PROT_READ, MAP_SHARED, fd, 0);
    close(fd);
    if (p != MAP_FAILED) {
        g_ring = p;
    }
}

static void poll(void);

static uint32_t msBytes(uint32_t rate, uint32_t ms)
{
    return (uint32_t)((uint64_t)rate * 4 * ms / 1000) & ~3u;
}

static int16_t ringWord(const Nano7AudioRing *r, uint32_t pos)
{
    int16_t v;

    memcpy(&v, r->data + (pos & (NANO7_RING_BYTES - 1)), sizeof(v));
    return v;
}

/* AudioQueue thread: copy what the ring has, silence for the rest */
static void fill(void *ud, AudioQueueRef q, AudioQueueBufferRef b)
{
    Nano7AudioRing *r = g_ring;
    uint8_t *out = b->mAudioData;
    uint32_t need = b->mAudioDataBytesCapacity & ~3u, n = 0;

    if (r && r->rate && r->rate != g_qrate) {
        if (!g_rateAsked) {             /* this queue plays it too slow or fast */
            g_rateAsked = 1;
            dispatch_async(dispatch_get_main_queue(), ^{ poll(); });
        }
    } else if (r && __atomic_load_n(&r->magic, __ATOMIC_ACQUIRE) ==
                    NANO7_RING_MAGIC) {
        uint32_t wr = __atomic_load_n(&r->wr, __ATOMIC_ACQUIRE);
        uint32_t avail;

        if (r->gen != g_gen) {          /* QEMU restarted */
            g_gen = r->gen;
            g_rd = wr & ~3u;
            g_primed = 0;
            g_fade = 1;
        }
        avail = (wr - g_rd) & ~3u;
        if (avail > msBytes(g_qrate, LAT_MAX_MS)) {
            uint32_t newRd = (wr - msBytes(g_qrate, LAT_KEEP_MS)) & ~3u;

            /* Too far behind: drop the excess, but blend the next few ms of
             * the old stream into the new one instead of cutting. */
            if (g_primed) {
                uint32_t ff = FADE_FRAMES, i, gap = newRd - g_rd;

                if (ff > gap / 4) {
                    ff = gap / 4;
                }
                if (ff > need / 4) {
                    ff = need / 4;
                }
                for (i = 0; i < ff; i++) {
                    int32_t ko = (int32_t)(ff - 1 - i), kn = (int32_t)(i + 1);
                    uint32_t op = g_rd + i * 4, np = newRd + i * 4;
                    int16_t *o = (int16_t *)(out + i * 4);

                    o[0] = (int16_t)((ringWord(r, op) * ko +
                                      ringWord(r, np) * kn) / (int32_t)ff);
                    o[1] = (int16_t)((ringWord(r, op + 2) * ko +
                                      ringWord(r, np + 2) * kn) / (int32_t)ff);
                }
                n = ff * 4;
                g_fade = 0;
            }
            g_rd = (newRd + n) & ~3u;
            avail = (wr - g_rd) & ~3u;
            g_level = 0;
        }
        if (!g_primed && avail >= msBytes(g_qrate, PRIME_MS)) {
            g_primed = 1;
            g_level = 0;
            g_fade = 1;
        }
        if (g_primed) {
            float ms = avail * 250.0f / g_qrate;
            uint32_t take;

            g_level = g_level > 0 ? g_level + (ms - g_level) / 16 : ms;
            take = avail < need - n ? avail : need - n;
            if (take) {
                uint32_t off = g_rd & (NANO7_RING_BYTES - 1);
                uint32_t first = NANO7_RING_BYTES - off;
                if (first > take) {
                    first = take;
                }
                memcpy(out + n, r->data + off, first);
                memcpy(out + n + first, r->data, take - first);
                g_rd += take;
                n += take;
            }
            if (n < need) {
                g_primed = 0;           /* ran dry: buffer again */
            }
        }
    }
    memset(out + n, 0, need - n);
    if (g_fade && n) {                  /* fresh start or after an underrun */
        uint32_t ff = FADE_FRAMES, frames = n / 4, j;
        int16_t *o = (int16_t *)out;

        if (ff > frames) {
            ff = frames;
        }
        for (j = 0; j < ff; j++) {
            int32_t k = (int32_t)(j + 1) * 256 / (int32_t)ff;

            o[2 * j] = (int16_t)((int32_t)o[2 * j] * k >> 8);
            o[2 * j + 1] = (int16_t)((int32_t)o[2 * j + 1] * k >> 8);
        }
        g_fade = 0;
    }
    if (n < need) {                     /* ran dry mid-buffer: ramp out */
        if (n) {
            uint32_t ff = FADE_FRAMES, frames = n / 4, j;
            int16_t *o = (int16_t *)out;

            if (ff > frames) {
                ff = frames;
            }
            for (j = 0; j < ff; j++) {
                int32_t k = (int32_t)(ff - 1 - j) * 256 / (int32_t)ff;
                uint32_t pos = (frames - ff + j) * 2;

                o[pos] = (int16_t)((int32_t)o[pos] * k >> 8);
                o[pos + 1] = (int16_t)((int32_t)o[pos + 1] * k >> 8);
            }
        }
        g_fade = 1;                     /* the next sound fades in */
    }
    b->mAudioDataByteSize = need;
    AudioQueueEnqueueBuffer(q, b, 0, NULL);
}

/* How late the nano's sound is heard: what waits in the ring (the level is
 * taken when it is highest: half a buffer less), the two buffers before the
 * one that is filled, and iOS's part.  The nano's film player holds its
 * pictures back for as long.  Before the queue runs: what it will be. */
static void tellLate(void)
{
    float level = g_q && g_level > 0 ? g_level : PRIME_MS;

    nano_link_late(level + (NBUF - 1.5f) * BUF_FRAMES * 1000 /
                   (g_qrate ? g_qrate : 44100) + g_way);
}

static void askWay(void)
{
#if defined(__aarch64__)
    AVAudioSession *s = [AVAudioSession sharedInstance];
    float out = (float)((s.outputLatency + s.IOBufferDuration) * 1000.0);
    g_way = out > 0 && out < 1000 ? out : 0;
#else
    Float32 out = 0, io = 0;
    UInt32 n = sizeof(out);

    AudioSessionGetProperty(kAudioSessionProperty_CurrentHardwareOutputLatency,
                            &n, &out);
    n = sizeof(io);
    AudioSessionGetProperty(
        kAudioSessionProperty_CurrentHardwareIOBufferDuration, &n, &io);
    out = (out + io) * 1000;
    g_way = out > 0 && out < 1000 ? out : 0;
#endif
}

static void stopQueue(void)
{
    int i;

    if (!g_q) {
        return;
    }
    AudioQueueStop(g_q, true);
    for (i = 0; i < NBUF; i++) {
        AudioQueueFreeBuffer(g_q, g_buf[i]);
    }
    AudioQueueDispose(g_q, true);
    g_q = NULL;
}

static int startQueue(uint32_t rate)
{
    AudioStreamBasicDescription f;
    int i;

    memset(&f, 0, sizeof(f));
    f.mSampleRate = rate;
    f.mFormatID = kAudioFormatLinearPCM;
    f.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger |
                     kLinearPCMFormatFlagIsPacked;
    f.mChannelsPerFrame = 2;
    f.mBitsPerChannel = 16;
    f.mBytesPerFrame = 4;
    f.mFramesPerPacket = 1;
    f.mBytesPerPacket = 4;
    if (AudioQueueNewOutput(&f, fill, NULL, NULL, NULL, 0, &g_q) != noErr) {
        g_q = NULL;
        return 0;
    }
    g_qrate = rate;
    g_primed = 0;
    g_level = 0;
    g_fade = 1;
    g_rateAsked = 0;
    for (i = 0; i < NBUF; i++) {
        AudioQueueAllocateBuffer(g_q, BUF_FRAMES * 4, &g_buf[i]);
        g_buf[i]->mAudioDataByteSize = BUF_FRAMES * 4;
        memset(g_buf[i]->mAudioData, 0, BUF_FRAMES * 4);
        AudioQueueEnqueueBuffer(g_q, g_buf[i], 0, NULL);
    }
    if (AudioQueueStart(g_q, NULL) != noErr) {
        stopQueue();
        return 0;
    }
    askWay();
    return 1;
}

static void sessionUp(int up)
{
    AVAudioSession *s = [AVAudioSession sharedInstance];

    if (up == g_sessionUp) {
        return;
    }
    if (up) {
        [s setCategory:g_record ? AVAudioSessionCategoryPlayAndRecord :
                                  AVAudioSessionCategoryPlayback error:NULL];
        g_sessionUp = [s setActive:YES error:NULL];
    } else {
        /* let the audio the nano interrupted (the Music app...) resume, but
         * not when the user left it for a song here */
#if defined(__aarch64__)
        [s setActive:NO withOptions:g_hadSong ? 0 :
                AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
               error:NULL];
#else
        [s setActive:NO withFlags:g_hadSong ? 0 :
                AVAudioSessionSetActiveFlags_NotifyOthersOnDeactivation
               error:NULL];
#endif
        g_hadSong = 0;
        g_sessionUp = 0;
    }
}

int nano_audio_record(int on)
{
    if (on != g_record) {
        g_record = on;
        if (on || g_q || nano_link_has_song()) {
            stopQueue();                /* as another kind of session */
            g_sessionUp = 0;
            sessionUp(1);
        } else {
            sessionUp(0);
        }
    }
    return g_sessionUp;
}

/* any non-zero sample in [from, to) of the ring (32-bit words) */
static int sound(uint32_t from, uint32_t to)
{
    uint32_t n = to - from;

    if (n > NANO7_RING_BYTES) {
        from = to - NANO7_RING_BYTES;
    }
    for (from &= ~3u; from != (to & ~3u); from += 4) {
        if (*(const uint32_t *)(g_ring->data + (from & (NANO7_RING_BYTES - 1)))) {
            return 1;
        }
    }
    return 0;
}

int nano_audio_others(void)
{
#if defined(__aarch64__)
    return [[AVAudioSession sharedInstance] isOtherAudioPlaying] ? 1 : 0;
#else
    NSString *who = nil;
    UInt32 other = 0, n = sizeof(other);
    float v;

    [[NSClassFromString(@"AVSystemController") sharedAVSystemController]
        getActiveCategoryVolume:&v andName:&who];
    if ([who isEqualToString:@"Ringtone"] || [who isEqualToString:@"Alarm"]) {
        return 2;
    }
    AudioSessionGetProperty(kAudioSessionProperty_OtherAudioIsPlaying, &n, &other);
    return other != 0;
#endif
}

/* An alarm or a timer of iOS's Clock app interrupts the nano, but nobody
 * tells when it is over: then no ringtone has the volume buttons any more, and
 * nothing else plays (a call that was answered does). */
static void ringOver(void)
{
    static int rang, quiet;
    int others;

    if (!g_interrupted) {
        rang = quiet = 0;
        return;
    }
    others = nano_audio_others();
    if (others == 2) {
        rang = 1;
        quiet = 0;
    } else if (rang && !others && ++quiet > 8) {
        g_interrupted = 0;
        sessionUp(1);
        nano_link_resume();
    }
}

/* main thread, 4 Hz: is the nano making sound? */
static void poll(void)
{
    double now = CFAbsoluteTimeGetCurrent();
    uint32_t wr, rate;

    ringOver();
    nano_mic_look();
    mapRing();
    if (!g_ring || g_ring->magic != NANO7_RING_MAGIC) {
        return;
    }
    wr = __atomic_load_n(&g_ring->wr, __ATOMIC_ACQUIRE);
    rate = g_ring->rate ? g_ring->rate : 44100;
    if (wr - g_lastWr > NANO7_RING_BYTES) {
        g_lastWr = wr - NANO7_RING_BYTES / 4;   /* first look, or a restart */
    }
    /* right after a start the ring has the end of the last session's sound,
     * and iOS's music would stop for that */
    if (now >= g_holdUntil && !g_proxy && (nano_link_playing() ||
                               (sound(g_lastWr, wr)
#if !defined(__aarch64__)
                                && !nano_unity_busy()
#endif
                               ))) {
        g_lastSound = now;
    }
    g_lastWr = wr;
    if (g_sessionUp && nano_link_has_song()) {
        g_hadSong = 1;
    }
    if (now - g_lastSound < 0.5) {
        if (g_q && g_qrate != rate) {
            stopQueue();                /* the guest changed the rate */
        }
        if (!g_q) {
#if !defined(__aarch64__)
            if (!g_sessionUp && nano_link_playing()) {
                nano_unity_sound();
            }
#endif
            sessionUp(1);
            if (g_sessionUp) {
                startQueue(rate);
            }
        }
    } else if (now - g_lastSound > (g_lastSound && nano_link_has_song() ?
                                    PAUSE_SECS : IDLE_SECS)) {
        stopQueue();
        if (!nano_link_has_song() && !g_record) {
            sessionUp(0);
        }
    }
    tellLate();
}

#if defined(__aarch64__)
@interface NanoAudioNotify : NSObject
@end
@implementation NanoAudioNotify
+ (void)onRoute:(NSNotification *)n
{
    NSNumber *why = [[n userInfo] objectForKey:AVAudioSessionRouteChangeReasonKey];
    dispatch_async(dispatch_get_main_queue(), ^{ askWay(); });
    if ([why unsignedIntegerValue] == AVAudioSessionRouteChangeReasonOldDeviceUnavailable &&
        g_q && CFAbsoluteTimeGetCurrent() - g_lastSound < 1.0) {
        dispatch_async(dispatch_get_main_queue(), ^{ nano_link_pause(); });
    }
}
+ (void)onInterrupt:(NSNotification *)n
{
    NSUInteger type = [[[n userInfo] objectForKey:AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];
    if (type == AVAudioSessionInterruptionTypeBegan) {
        dispatch_async(dispatch_get_main_queue(), ^{
            nano_mic_lost(1);
            g_interrupted = nano_link_playing();
            nano_link_pause();
            stopQueue();
            g_sessionUp = g_record = 0;
            g_lastSound = 0;
            g_holdUntil = CFAbsoluteTimeGetCurrent() + HOLD_SECS;
        });
    } else if (type == AVAudioSessionInterruptionTypeEnded) {
        NSUInteger opt = [[[n userInfo] objectForKey:AVAudioSessionInterruptionOptionKey] unsignedIntegerValue];
        dispatch_async(dispatch_get_main_queue(), ^{
            nano_mic_lost(0);
            if (g_interrupted && (opt & AVAudioSessionInterruptionOptionShouldResume)) {
                sessionUp(1);
                nano_link_resume();
            }
            g_interrupted = 0;
        });
    }
}
@end
#else
/* the output went away (headphones out, Bluetooth gone, Dock off):
 * pause, as the iPod app does */
static void routeChanged(void *ud, AudioSessionPropertyID id, UInt32 size,
                         const void *val)
{
    CFDictionaryRef d = val;
    CFNumberRef why;
    SInt32 reason = 0;

    if (id != kAudioSessionProperty_AudioRouteChange || !d) {
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{ askWay(); });
    why = CFDictionaryGetValue(d, CFSTR(kAudioSession_AudioRouteChangeKey_Reason));
    if (why) {
        CFNumberGetValue(why, kCFNumberSInt32Type, &reason);
    }
    if (reason == kAudioSessionRouteChangeReason_OldDeviceUnavailable &&
        g_q && CFAbsoluteTimeGetCurrent() - g_lastSound < 1.0) {
        dispatch_async(dispatch_get_main_queue(), ^{ nano_link_pause(); });
    }
}

static void interrupted(void *ud, UInt32 state)
{
    if (state == kAudioSessionBeginInterruption) {
        /* a call, an alarm or another player: the system stopped the queue */
        dispatch_async(dispatch_get_main_queue(), ^{
            g_interrupted = nano_link_playing();
            nano_link_pause();
            nano_mic_lost(1);
            stopQueue();
            g_sessionUp = g_record = 0;
            g_lastSound = 0;
            g_holdUntil = CFAbsoluteTimeGetCurrent() + HOLD_SECS;
        });
    } else if (state == kAudioSessionEndInterruption) {
        UInt32 type = 0, n = sizeof(type);

        AudioSessionGetProperty(kAudioSessionProperty_InterruptionType, &n, &type);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (g_interrupted &&
                type != kAudioSessionInterruptionType_ShouldNotResume) {
                /* in the background the session has to be ours before there
                 * is any sound */
                sessionUp(1);
                nano_link_resume();
            }
            g_interrupted = 0;
            nano_mic_lost(0);
        });
    }
}
#endif

@interface NanoAudioPoll : NSObject
@end
@implementation NanoAudioPoll
+ (void)tick:(NSTimer *)t
{
    poll();
}
@end

void nano_audio_hush(int on)
{
    g_holdUntil = on ? CFAbsoluteTimeGetCurrent() + HOLD_SECS : 0;
    if (on) {
        stopQueue();
        g_lastSound = 0;
    }
}

void nano_audio_release(void)
{
    nano_audio_hush(1);
    sessionUp(0);
}

void nano_audio_start(void)
{
    static int once;

    if (!once) {
        once = 1;
#if defined(__aarch64__)
        [[NSNotificationCenter defaultCenter] addObserver:[NanoAudioNotify class]
            selector:@selector(onRoute:)
            name:AVAudioSessionRouteChangeNotification object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:[NanoAudioNotify class]
            selector:@selector(onInterrupt:)
            name:AVAudioSessionInterruptionNotification object:nil];
#else
        AudioSessionInitialize(NULL, NULL, interrupted, NULL);
        AudioSessionAddPropertyListener(kAudioSessionProperty_AudioRouteChange,
                                        routeChanged, NULL);
#endif
    }
    if (!g_poll) {
        g_poll = [[NSTimer timerWithTimeInterval:0.25 target:[NanoAudioPoll class]
                                        selector:@selector(tick:) userInfo:nil
                                         repeats:YES] retain];
        /* common modes: keep polling while a finger drags on the screen */
        [[NSRunLoop mainRunLoop] addTimer:g_poll forMode:NSRunLoopCommonModes];
    }
}

void nano_audio_proxy(int active)
{
    g_proxy = active != 0;
    if (g_proxy) {
        stopQueue();
        if (!g_record) sessionUp(0);
    }
}

void nano_audio_stop(void)
{
    [g_poll invalidate];
    [g_poll release];
    g_poll = nil;
    nano_mic_stop();
    g_record = 0;
    stopQueue();
    sessionUp(0);
}

int nano_audio_playing(void)
{
    return g_q != NULL && CFAbsoluteTimeGetCurrent() - g_lastSound < 1.0;
}
