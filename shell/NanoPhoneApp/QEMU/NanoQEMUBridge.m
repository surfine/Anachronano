/*
 * NanoQEMUBridge.m -- ARC Objective-C bridge for NanoOnWatchPhone's "真韌體"
 * (Real Firmware) view. Self-use app only (never compiled into ClioPod).
 *
 * Bridges:
 * 1. audio.shm (Nano7AudioRing) -> AudioQueue playback, yielding cleanly to
 *    MPMusicPlayerController.systemMusicPlayer when an Apple Music proxy track
 *    is active.
 * 2. link.shm (Nano7Link) -> 4 Hz sync of clock 24h, battery, volume, and
 *    bidirectional Apple Music playback/queue/rating/play-count sync via
 *    verified private MediaPlayer selectors (all guarded by respondsToSelector:
 *    and @try/@catch, and strictly gated behind explicit MPMediaLibrary auth).
 * 3. Instant NANO7_MEDIA library publisher (Apple Music Proxy & Hybrid modes):
 *    SQLite nano7 schema + playlists + deduplicated RGB565 ArtworkDB + silent
 *    AAC-LC proxy stubs -> hot-mounted by running Pixo OS without NAND rewrite.
 */
#import "NanoQEMUBridge.h"
#import "nano6_disk.h"
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <IOSurface/IOSurfaceRef.h>
#import <MediaPlayer/MediaPlayer.h>
#import <arm_neon.h>
#include <fcntl.h>
#include <math.h>
#include <pthread.h>
#include <sqlite3.h>
#include <stdatomic.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#include "nano7_link.h"
#include "nano7_audioring.h"
#include "nano7_schema.h"
#include "art.h"
#include "silent_m4a.h"
#import "audio.h"
#import "link.h"
#import "mic.h"
#import "modern_clock.h"
#import "modern_handoff.h"
#import "modern_photos.h"
#import "modern_pim.h"
#import "modern_rec.h"
#import "modern_video.h"

/* Verified private MediaPlayer selectors (iOS 15-27). */
@interface MPMusicPlayerController (NanoQEMUAMPrivate)
- (NSUInteger)numberOfItems;
- (MPMediaItem *)nowPlayingItemAtIndex:(NSUInteger)index;
- (void)setQueueWithStoreIDs:(NSArray<NSString *> *)storeIDs;
@end

@interface MPMediaLibrary (NanoQEMUAMPrivate)
- (MPMediaItem *)itemWithPersistentID:(unsigned long long)pid verifyExistence:(BOOL)verify;
- (MPMediaItem *)itemWithStoreID:(long long)storeID;
@end

@interface MPMediaItem (NanoQEMUAMPrivate)
- (BOOL)setValue:(id)value forProperty:(NSString *)property;
- (void)setValue:(id)value forProperty:(NSString *)property withCompletionBlock:(void (^)(BOOL, NSError *))block;
- (void)setRating:(NSUInteger)rating;
- (void)incrementPlayCount;
@end

#include <ctype.h>
#include <stdlib.h>
#include "nano_am_sync.h"
#define NT(k) [NSBundle.mainBundle localizedStringForKey:(k) value:(k) table:@"SelfEdition"]
#import "nano_library.inc"

/* ============================================================================
 * AudioQueue output for Pixo OS I2S ring (audio.shm)
 * ============================================================================ */
#define QAUDIO_NBUF       4
#define QAUDIO_BUF_FRAMES 1024
#define QAUDIO_IDLE_SECS  4.0

static NSString *g_audioPath;
static Nano7AudioRing *g_ring;
static AudioQueueRef g_aq;
static AudioQueueBufferRef g_aqBuf[QAUDIO_NBUF];
static uint32_t g_aqRate;
static uint32_t g_rd, g_aqGen, g_lastWr;
static int g_aqPrimed;
static double g_lastSound;
static BOOL g_audioProxy;
static BOOL g_bridgeActive = YES;
static BOOL g_audioRecording;

/* ============================================================================
 * Zero-copy IOSurface LCD presenter (mirrors NanoOnTouch4/ios/se_bridge.m)
 * ============================================================================ */
#define QSURF_COUNT 4

static pthread_mutex_t g_surfLock = PTHREAD_MUTEX_INITIALIZER;
static IOSurfaceRef g_surf[QSURF_COUNT];
static int g_surfW;
static int g_surfH;
static int g_surfIdx;
static int g_lentIdx = -1;
static const uint32_t *g_lentFb;
static uint32_t *g_lentBase;
static IOSurfaceRef g_lastSurf;
static __weak CALayer *g_directLayer;
static BOOL g_pixelated;

static BOOL ensureSurfacesLocked(int w, int h)
{
    if (w <= 0 || h <= 0) return NO;
    if (g_surf[QSURF_COUNT - 1] && g_surfW == w && g_surfH == h) return YES;
    if (g_lentIdx >= 0 && g_surf[g_lentIdx]) {
        IOSurfaceUnlock(g_surf[g_lentIdx], 0, NULL);
        g_lentIdx = -1;
        g_lentFb = NULL;
        g_lentBase = NULL;
    }
    g_lastSurf = NULL;
    for (int i = 0; i < QSURF_COUNT; i++) {
        if (g_surf[i]) {
            CFRelease(g_surf[i]);
            g_surf[i] = NULL;
        }
    }
    g_surfIdx = 0;
    g_surfW = 0;
    g_surfH = 0;
    NSDictionary *props = @{
        (__bridge id)kIOSurfaceWidth: @(w),
        (__bridge id)kIOSurfaceHeight: @(h),
        (__bridge id)kIOSurfaceBytesPerRow: @(w * 4),
        (__bridge id)kIOSurfaceBytesPerElement: @(4),
        (__bridge id)kIOSurfaceAllocSize: @(w * h * 4),
        (__bridge id)kIOSurfacePixelFormat: @((uint32_t)'BGRA'),
    };
    for (int i = 0; i < QSURF_COUNT; i++) {
        g_surf[i] = IOSurfaceCreate((__bridge CFDictionaryRef)props);
        if (!g_surf[i]) return NO;
    }
    g_surfW = w;
    g_surfH = h;
    return YES;
}

void nano_qemu_surface_attach(CALayer * _Nullable layer, int width, int height)
{
    pthread_mutex_lock(&g_surfLock);
    g_directLayer = layer;
    if (width > 0 && height > 0) {
        ensureSurfacesLocked(width, height);
    }
    IOSurfaceRef current = g_lastSurf;
    if (current) CFRetain(current);
    BOOL pix = g_pixelated;
    pthread_mutex_unlock(&g_surfLock);

    if (layer) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        layer.contentsGravity = kCAGravityResize;
        layer.magnificationFilter = pix ? kCAFilterNearest : kCAFilterLinear;
        layer.minificationFilter = kCAFilterLinear;
        if (current) layer.contents = (__bridge id)current;
        [CATransaction commit];
    }
    if (current) CFRelease(current);
}

/* Lets go only if this layer still holds the surface: another screen may have taken it. */
void nano_qemu_surface_detach(CALayer * _Nullable layer)
{
    pthread_mutex_lock(&g_surfLock);
    if (g_directLayer == layer) g_directLayer = nil;
    pthread_mutex_unlock(&g_surfLock);
}

void nano_qemu_surface_set_pixelated(BOOL pixelated)
{
    pthread_mutex_lock(&g_surfLock);
    g_pixelated = pixelated;
    CALayer *layer = g_directLayer;
    pthread_mutex_unlock(&g_surfLock);
    if (layer) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            layer.magnificationFilter = pixelated ? kCAFilterNearest : kCAFilterLinear;
            [CATransaction commit];
        });
    }
}

uint32_t * _Nullable nano_qemu_surface_lend(const uint32_t * _Nullable fb)
{
    pthread_mutex_lock(&g_surfLock);
    if (!g_surf[0]) {
        pthread_mutex_unlock(&g_surfLock);
        return NULL;
    }
    if (g_lentIdx >= 0 && g_surf[g_lentIdx]) {
        IOSurfaceUnlock(g_surf[g_lentIdx], 0, NULL);
        g_lentIdx = -1;
        g_lentFb = NULL;
        g_lentBase = NULL;
    }
    int idx = (g_surfIdx + 1) % QSURF_COUNT;
    IOSurfaceRef surf = g_surf[idx];
    if (IOSurfaceLock(surf, 0, NULL) != 0) {
        pthread_mutex_unlock(&g_surfLock);
        return NULL;
    }
    g_lentIdx = idx;
    g_lentFb = fb;
    g_lentBase = (uint32_t *)IOSurfaceGetBaseAddress(surf);
    uint32_t *ret = g_lentBase;
    pthread_mutex_unlock(&g_surfLock);
    return ret;
}

static void computeFrameStats(const void *buf, int width, int height,
                              uint64_t *outHash, BOOL *outBlank)
{
    uint64_t h = 0xcbf29ce484222325ULL;
    uint64_t any = 0;
    const uint64_t *w = (const uint64_t *)buf;
    size_t n = ((size_t)width * (size_t)height * 4) / 8;
    for (size_t i = 0; i < n; i++) {
        uint64_t v = w[i];
        h = (h ^ v) * 0x00000100000001b3ULL;
        any |= v;
    }
    if (outHash) *outHash = h;
    if (outBlank) *outBlank = ((any & 0x00ffffff00ffffffULL) == 0);
}

BOOL nano_qemu_surface_commit(const void *pixels, int width, int height, int stride,
                              BOOL wantStats, uint64_t * _Nullable outHash,
                              BOOL * _Nullable outBlank)
{
    if (!pixels || width <= 0 || height <= 0) return NO;
    pthread_mutex_lock(&g_surfLock);
    if (!ensureSurfacesLocked(width, height)) {
        pthread_mutex_unlock(&g_surfLock);
        return NO;
    }
    IOSurfaceRef surf = NULL;
    if (g_lentIdx >= 0 && pixels == g_lentFb && g_lentBase) {
        int idx = g_lentIdx;
        surf = g_surf[idx];
        if (wantStats) computeFrameStats(g_lentBase, width, height, outHash, outBlank);
        IOSurfaceUnlock(surf, 0, NULL);
        g_surfIdx = idx;
        g_lentIdx = -1;
        g_lentFb = NULL;
        g_lentBase = NULL;
    } else {
        if (g_lentIdx >= 0 && g_surf[g_lentIdx]) {
            IOSurfaceUnlock(g_surf[g_lentIdx], 0, NULL);
            g_lentIdx = -1;
            g_lentFb = NULL;
            g_lentBase = NULL;
        }
        int idx = (g_surfIdx + 1) % QSURF_COUNT;
        g_surfIdx = idx;
        surf = g_surf[idx];
        if (IOSurfaceLock(surf, 0, NULL) != 0) {
            pthread_mutex_unlock(&g_surfLock);
            return NO;
        }
        uint32_t *dst = (uint32_t *)IOSurfaceGetBaseAddress(surf);
        const uint32_t *src = (const uint32_t *)pixels;
        const uint32x4_t alpha = vdupq_n_u32(0xff000000u);
        if (stride == width * 4) {
            int total = width * height;
            int i = 0;
            for (; i + 4 <= total; i += 4) {
                vst1q_u32(dst + i, vorrq_u32(vld1q_u32(src + i), alpha));
            }
            for (; i < total; i++) dst[i] = src[i] | 0xff000000u;
        } else {
            for (int y = 0; y < height; y++) {
                const uint32_t *row = (const uint32_t *)((const uint8_t *)pixels + y * stride);
                uint32_t *out = dst + y * width;
                int x = 0;
                for (; x + 4 <= width; x += 4) {
                    vst1q_u32(out + x, vorrq_u32(vld1q_u32(row + x), alpha));
                }
                for (; x < width; x++) out[x] = row[x] | 0xff000000u;
            }
        }
        if (wantStats) computeFrameStats(dst, width, height, outHash, outBlank);
        IOSurfaceUnlock(surf, 0, NULL);
    }
    g_lastSurf = surf;
    CFRetain(surf);
    pthread_mutex_unlock(&g_surfLock);

    dispatch_async(dispatch_get_main_queue(), ^{
        CALayer *layer = g_directLayer;
        if (layer) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            layer.contents = (__bridge id)surf;
            [CATransaction commit];
        }
        CFRelease(surf);
    });
    return YES;
}

CGImageRef _Nullable nano_qemu_surface_snapshot(void)
{
    pthread_mutex_lock(&g_surfLock);
    IOSurfaceRef surf = g_lastSurf;
    int w = g_surfW, h = g_surfH;
    if (!surf || w <= 0 || h <= 0) {
        pthread_mutex_unlock(&g_surfLock);
        return NULL;
    }
    CFRetain(surf);
    pthread_mutex_unlock(&g_surfLock);

    CGImageRef img = NULL;
    if (IOSurfaceLock(surf, kIOSurfaceLockReadOnly, NULL) == 0) {
        size_t stride = IOSurfaceGetBytesPerRow(surf);
        const void *base = IOSurfaceGetBaseAddress(surf);
        CFDataRef data = base ? CFDataCreate(NULL, (const UInt8 *)base, (CFIndex)(stride * (size_t)h)) : NULL;
        IOSurfaceUnlock(surf, kIOSurfaceLockReadOnly, NULL);
        if (data) {
            CGDataProviderRef provider = CGDataProviderCreateWithCFData(data);
            CFRelease(data);
            if (provider) {
                CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
                img = CGImageCreate((size_t)w, (size_t)h, 8, 32, stride, cs,
                                    (CGBitmapInfo)(kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little),
                                    provider, NULL, false, kCGRenderingIntentDefault);
                CGColorSpaceRelease(cs);
                CGDataProviderRelease(provider);
            }
        }
    }
    CFRelease(surf);
    return img;
}

static void mapAudioRing(void)
{
    if (g_ring || !g_audioPath.length) return;
    const char *p = g_audioPath.fileSystemRepresentation;
    if (strncmp(p, "file:", 5) == 0) p += 5;
    int fd = open(p, O_RDONLY);
    if (fd < 0) return;
    struct stat st;
    size_t len = sizeof(Nano7AudioRing) + NANO7_RING_BYTES;
    if (fstat(fd, &st) != 0 || (size_t)st.st_size < len) {
        close(fd);
        return;
    }
    void *m = mmap(NULL, len, PROT_READ, MAP_SHARED, fd, 0);
    close(fd);
    if (m != MAP_FAILED) g_ring = (Nano7AudioRing *)m;
}

static void stopAudioQueue(void)
{
    if (!g_aq) return;
    AudioQueueStop(g_aq, true);
    AudioQueueDispose(g_aq, true);
    g_aq = NULL;
    g_aqRate = 0;
    g_aqPrimed = 0;
}

static void setAudioProxy(BOOL proxy)
{
    if (g_audioProxy == proxy) return;
    g_audioProxy = proxy;
    if (proxy) stopAudioQueue();
}

static void aqFill(void *ud, AudioQueueRef q, AudioQueueBufferRef b)
{
    (void)ud;
    Nano7AudioRing *r = g_ring;
    uint8_t *out = (uint8_t *)b->mAudioData;
    uint32_t need = b->mAudioDataBytesCapacity & ~3u;
    uint32_t n = 0;

    if (r && !g_audioProxy && g_bridgeActive && r->magic == NANO7_RING_MAGIC) {
        uint32_t wr = __atomic_load_n(&r->wr, __ATOMIC_ACQUIRE);
        uint32_t gen = r->gen;
        if (gen != g_aqGen) {
            g_aqGen = gen;
            g_rd = wr;
            g_aqPrimed = 0;
        }
        uint32_t avail = wr - g_rd;
        if (avail > NANO7_RING_BYTES) {
            g_rd = wr - need;
            avail = need;
        }
        uint32_t keep = (g_aqRate ? g_aqRate : 44100) * 4 / 10; /* 100 ms */
        if (avail > keep * 3) {
            g_rd = wr - keep;
            avail = keep;
        }
        if (!g_aqPrimed && avail >= keep / 2) g_aqPrimed = 1;
        if (g_aqPrimed && avail >= 4) {
            n = avail < need ? (avail & ~3u) : need;
            uint32_t mask = NANO7_RING_BYTES - 1;
            uint32_t pos = g_rd & mask;
            uint32_t first = NANO7_RING_BYTES - pos;
            if (first >= n) {
                memcpy(out, r->data + pos, n);
            } else {
                memcpy(out, r->data + pos, first);
                memcpy(out + first, r->data, n - first);
            }
            g_rd += n;
        }
    }
    if (n < need) memset(out + n, 0, need - n);
    b->mAudioDataByteSize = need;
    AudioQueueEnqueueBuffer(q, b, 0, NULL);
}

static void startAudioQueue(uint32_t rate)
{
    if (g_audioProxy || !g_bridgeActive) return;
    if (rate < 8000 || rate > 96000) rate = 44100;
    if (g_aq && g_aqRate == rate) return;
    stopAudioQueue();

    AVAudioSession *sess = [AVAudioSession sharedInstance];
    if (g_audioRecording) {
        [sess setCategory:AVAudioSessionCategoryPlayAndRecord
              withOptions:AVAudioSessionCategoryOptionDefaultToSpeaker |
                          AVAudioSessionCategoryOptionAllowBluetoothA2DP |
                          AVAudioSessionCategoryOptionMixWithOthers
                    error:nil];
    } else {
        [sess setCategory:AVAudioSessionCategoryPlayback
              withOptions:AVAudioSessionCategoryOptionMixWithOthers error:nil];
    }
    [sess setActive:YES error:nil];

    AudioStreamBasicDescription fmt = {0};
    fmt.mSampleRate = rate;
    fmt.mFormatID = kAudioFormatLinearPCM;
    fmt.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked;
    fmt.mBytesPerPacket = 4;
    fmt.mFramesPerPacket = 1;
    fmt.mBytesPerFrame = 4;
    fmt.mChannelsPerFrame = 2;
    fmt.mBitsPerChannel = 16;

    if (AudioQueueNewOutput(&fmt, aqFill, NULL, NULL, NULL, 0, &g_aq) != noErr || !g_aq) {
        g_aq = NULL;
        return;
    }
    g_aqRate = rate;
    g_aqPrimed = 0;
    if (g_ring) {
        g_aqGen = g_ring->gen;
        g_rd = __atomic_load_n(&g_ring->wr, __ATOMIC_ACQUIRE);
    }
    for (int i = 0; i < QAUDIO_NBUF; i++) {
        if (AudioQueueAllocateBuffer(g_aq, QAUDIO_BUF_FRAMES * 4, &g_aqBuf[i]) == noErr) {
            memset(g_aqBuf[i]->mAudioData, 0, QAUDIO_BUF_FRAMES * 4);
            g_aqBuf[i]->mAudioDataByteSize = QAUDIO_BUF_FRAMES * 4;
            AudioQueueEnqueueBuffer(g_aq, g_aqBuf[i], 0, NULL);
        }
    }
    AudioQueueStart(g_aq, NULL);
}

static void pollAudioRing(BOOL guestPlayingNonProxy)
{
    if (g_audioProxy || !g_bridgeActive) {
        stopAudioQueue();
        return;
    }
    mapAudioRing();
    if (!g_ring || g_ring->magic != NANO7_RING_MAGIC) return;

    uint32_t wr = __atomic_load_n(&g_ring->wr, __ATOMIC_ACQUIRE);
    uint32_t rate = g_ring->rate ? g_ring->rate : 44100;
    BOOL hasSound = guestPlayingNonProxy;
    if (!hasSound && wr != g_lastWr) {
        uint32_t diff = wr - g_lastWr;
        if (diff > 4096) diff = 4096;
        uint32_t mask = NANO7_RING_BYTES - 1;
        for (uint32_t o = 0; o + 4 <= diff; o += 16) {
            uint32_t idx = (g_lastWr + o) & mask;
            int16_t s = 0;
            memcpy(&s, g_ring->data + idx, 2);
            if (s > 16 || s < -16) { hasSound = YES; break; }
        }
    }
    g_lastWr = wr;

    double now = NSProcessInfo.processInfo.systemUptime;
    if (hasSound) {
        g_lastSound = now;
        startAudioQueue(rate);
    } else if (g_aq && now - g_lastSound > QAUDIO_IDLE_SECS) {
        stopAudioQueue();
    }
}

/* ============================================================================
 * Nano7Link + Apple Music bidirectional coordinator
 * ============================================================================ */
static NSString *g_linkPath;
static NSString *g_mediaDir;
static Nano7Link *g_link;
static NSTimer *g_timer;
static BOOL g_statsDrainedInit;
static BOOL g_clockSynced;

static void mapLink(void)
{
    if (g_link || !g_linkPath.length) return;
    const char *p = g_linkPath.fileSystemRepresentation;
    if (strncmp(p, "file:", 5) == 0) p += 5;
    int fd = open(p, O_RDWR | O_CREAT, 0600);
    if (fd < 0) return;
    (void)ftruncate(fd, sizeof(Nano7Link));
    void *m = mmap(NULL, sizeof(Nano7Link), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (m != MAP_FAILED) g_link = (Nano7Link *)m;
}

static BOOL linkAlive(void)
{
    return g_link && g_link->magic == NANO7_LINK_MAGIC && g_link->g_beat != 0;
}

static BOOL linkSendCmd(uint32_t cmd, uint32_t arg)
{
    if (!linkAlive()) return NO;
    if (g_link->h_seq != __atomic_load_n(&g_link->g_ack, __ATOMIC_ACQUIRE)) return NO;
    g_link->h_cmd = cmd;
    g_link->h_arg = arg;
    __atomic_store_n(&g_link->h_seq, g_link->h_seq + 1, __ATOMIC_RELEASE);
    return YES;
}

static BOOL linkPlaySongs(const uint64_t *ids, uint32_t count, uint32_t index,
                          uint32_t ms, uint32_t repeatMode, int play)
{
    if (!linkAlive() || !ids || !count || index >= count) return NO;
    if (g_link->h_seq != __atomic_load_n(&g_link->g_ack, __ATOMIC_ACQUIRE)) return NO;
    if (count > NANO7_LINK_SONGS) count = NANO7_LINK_SONGS;
    memcpy(g_link->h_song, ids, count * sizeof(uint64_t));
    g_link->h_count = count;
    g_link->h_index = index;
    g_link->h_ms = ms;
    g_link->h_repeat = repeatMode;
    g_link->h_cmd = NANO7_LINK_SONG;
    g_link->h_arg = play ? 1 : 0;
    __atomic_store_n(&g_link->h_seq, g_link->h_seq + 1, __ATOMIC_RELEASE);
    return YES;
}

static BOOL amIsSix(NSString *root);
static void amAssistStart(void);
#if DEBUG
static void probeWait(void);
#endif
#import "nano_am_host.inc"

static void drainStatsWriteback(Nano7Link *l)
{
    uint32_t g = __atomic_load_n(&l->g_stats, __ATOMIC_ACQUIRE);
    if (!g_statsDrainedInit) {
        l->h_stats = g;
        g_statsDrainedInit = YES;
        return;
    }
    if (l->h_stats == g) return;
    if (g - l->h_stats > NANO7_LINK_STATS) l->h_stats = g - NANO7_LINK_STATS;
    BOOL authed = MPMediaLibrary.authorizationStatus == MPMediaLibraryAuthorizationStatusAuthorized;
    while (l->h_stats != g) {
        Nano7Stat st = l->g_stat[l->h_stats % NANO7_LINK_STATS];
        __atomic_store_n(&l->h_stats, l->h_stats + 1, __ATOMIC_RELEASE);
        if (!authed || !st.id || st.id == UINT64_MAX) continue;
        if (st.kind != NANO7_STAT_RATED && st.kind != NANO7_STAT_PLAYED) continue;
        if (st.kind == NANO7_STAT_PLAYED && g_proxyStoreIDs[@(st.id)] != nil) continue;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            @autoreleasepool {
                MPMediaItem *it = findMediaItem(st.id, nil);
                if (!it) return;
                @try {
                    if (st.kind == NANO7_STAT_RATED) {
                        NSUInteger stars = MIN((NSUInteger)5, (NSUInteger)(st.n / 20));
                        if ([it respondsToSelector:@selector(setValue:forProperty:withCompletionBlock:)]) {
                            [it setValue:@(stars) forProperty:MPMediaItemPropertyRating withCompletionBlock:nil];
                        } else if ([it respondsToSelector:@selector(setRating:)]) {
                            [it setRating:stars];
                        }
                    } else if (st.kind == NANO7_STAT_PLAYED) {
                        if ([it respondsToSelector:@selector(incrementPlayCount)]) {
                            [it incrementPlayCount];
                        }
                    }
                } @catch (NSException *e) {}
            }
        });
    }
}

static void syncHostBatteryAndClock(Nano7Link *l)
{
    UIDevice *dev = UIDevice.currentDevice;
    if (!dev.batteryMonitoringEnabled) dev.batteryMonitoringEnabled = YES;
    float lvl = dev.batteryLevel;
    if (lvl >= 0.0f) {
        int pct = (int)lrintf(lvl * 100.0f);
        if (pct < 0) pct = 0;
        if (pct > 100) pct = 100;
        l->h_batt = (uint32_t)(1 + pct);
    }
    switch (dev.batteryState) {
    case UIDeviceBatteryStateFull:     l->h_power = NANO7_POWER_FULL; break;
    case UIDeviceBatteryStateCharging: l->h_power = NANO7_POWER_CHARGES; break;
    default:                           l->h_power = NANO7_POWER_BATTERY; break;
    }

    if (!g_clockSynced && l->h_sseq == __atomic_load_n(&l->g_sack, __ATOMIC_ACQUIRE)) {
        NSString *fmt = [NSDateFormatter dateFormatFromTemplate:@"j" options:0 locale:NSLocale.currentLocale];
        int is24 = (fmt && [fmt rangeOfString:@"a"].location == NSNotFound) ? 1 : 0;
        l->h_set[NANO7_SET_24_HOURS] = is24;
        l->h_smask = (1u << NANO7_SET_24_HOURS);
        __atomic_store_n(&l->h_sseq, l->h_sseq + 1, __ATOMIC_RELEASE);
        g_clockSynced = YES;
    }
}

static void bridgeTick(void)
{
    mapLink();
    if (!linkAlive()) {
        pollAudioRing(NO);
        return;
    }
    Nano7Link *l = g_link;
    syncHostBatteryAndClock(l);
    if (g_six) {    /* the nano 6's link has no songs, clocks or contacts */
        pollAudioRing(l->g_play == NANO7_PLAY_PLAYING);
        return;
    }
    loadProxyTableIfChanged(NO);
    drainStatsWriteback(l);
    nano_modern_pim_tick();
    nano_modern_rec_tick();
    nano_modern_clock_tick(l);
    nano_mic_look();

    uint64_t guestPid = (uint64_t)l->g_id_hi << 32 | l->g_id_lo;
    uint32_t guestPlay = l->g_play;
    uint32_t guestPosMs = l->g_pos_ms < 0x7fffffff ? l->g_pos_ms : 0;
    BOOL isFilm = l->g_film != 0;
    amAssist();
    amTick(guestPid, guestPlay, guestPosMs / 1000.0);
    pollAudioRing(guestPlay == NANO7_PLAY_PLAYING && (isFilm || !amIsProxy(guestPid)));
}

void nano_qemu_bridge_prepare_mic(void)
{
    nano_mic_prepare();
}

BOOL nano_qemu_bridge_mic_enabled(void)
{
    return nano_mic_enabled();
}

BOOL nano_qemu_bridge_handoff_auto(void) { return amHandoff(); }

BOOL nano_qemu_bridge_handoff_auto_ready(void)
{
    if (!linkAlive() || !g_proxyStoreIDs.count || !amAuthed() || g_link->g_play == NANO7_PLAY_PLAYING) return NO;
    return amIsProxy(amMap(amMusic().nowPlayingItem));
}

BOOL nano_qemu_bridge_handoff_is_shared(void)
{
    if (!linkAlive() || !g_proxyStoreIDs.count) return NO;
    uint64_t g = (uint64_t)g_link->g_id_hi << 32 | g_link->g_id_lo;
    if (g_link->g_play != NANO7_PLAY_NONE && amIsProxy(g)) return YES;
#if TARGET_OS_SIMULATOR
    if (FAKE) return amIsProxy(g_fk.pid);
#endif
    return amAuthed() && amIsProxy(amMap(amMusic().nowPlayingItem));
}

BOOL nano_qemu_bridge_playing(void) { return linkAlive() && g_link->g_play == NANO7_PLAY_PLAYING; }

void nano_qemu_bridge_wake(void)
{
    if (!g_six && linkAlive() && !g_link->g_screen) linkSendCmd(NANO7_LINK_SCREEN, 1);
}

/* ============================================================================
 * link.h & audio.h C symbols required by SharedSubsystem/*.m (handoff & mic)
 * ============================================================================ */
static uint32_t g_pendingCmd;
static uint32_t g_pendingSeq;

static BOOL linkCmdPending(uint32_t cmd)
{
    if (!g_link) return NO;
    return g_pendingCmd == cmd &&
        __atomic_load_n(&g_link->g_ack, __ATOMIC_ACQUIRE) != g_pendingSeq;
}

int nano_link_has_song(void)
{
    return linkAlive() && g_link->g_play != NANO7_PLAY_NONE ? 1 : 0;
}

int nano_link_playing(void)
{
    return linkAlive() && g_link->g_play == NANO7_PLAY_PLAYING ? 1 : 0;
}

int nano_link_film(void)
{
    return linkAlive() && g_link->g_film != 0 ? 1 : 0;
}

void nano_link_pause(void)
{
    g_holdUntil = amNow() + 15; amReset(0);
    if (nano_link_playing() && linkSendCmd(NANO7_LINK_PLAY, 0)) {
        g_pendingCmd = NANO7_LINK_PLAY;
        g_pendingSeq = g_link->h_seq;
    }
}

void nano_link_resume(void)
{
    if (nano_link_has_song() && linkSendCmd(NANO7_LINK_PLAY, 1)) {
        g_pendingCmd = NANO7_LINK_PLAY;
        g_pendingSeq = g_link->h_seq;
    }
}

unsigned long long nano_link_song_at(unsigned *ms)
{
    if (!nano_link_has_song()) {
        if (ms) *ms = 0;
        return 0;
    }
    if (ms) *ms = g_link->g_pos_ms < 0x7fffffff ? g_link->g_pos_ms : 0;
    return (unsigned long long)g_link->g_id_hi << 32 | g_link->g_id_lo;
}

int nano_link_play_songs(const uint64_t *id, unsigned n, unsigned index,
                         unsigned ms, int repeat, int play)
{
    if (!linkPlaySongs(id, n, index, ms, (uint32_t)repeat, play)) return 0;
    g_holdUntil = amNow() + 15; amReset(0);
    g_pendingCmd = NANO7_LINK_SONG;
    g_pendingSeq = g_link->h_seq;
    return 1;
}

int nano_link_songs_done(void)
{
    if (!g_link || linkCmdPending(NANO7_LINK_SONG)) return 0;
    return g_link->g_failed ? -1 : 1;
}

void nano_link_songs_ask(void)
{
    if (linkSendCmd(NANO7_LINK_QUEUE, 0)) {
        g_pendingCmd = NANO7_LINK_QUEUE;
        g_pendingSeq = g_link->h_seq;
    }
}

int nano_link_songs(uint64_t *id, unsigned *index, int *repeat)
{
    if (!linkAlive()) return 0;
    if (linkCmdPending(NANO7_LINK_QUEUE)) return -1;
    uint32_t n = g_link->g_count;
    if (n > NANO7_LINK_SONGS || g_link->g_index >= n) return 0;
    memcpy(id, g_link->g_song, n * sizeof(*id));
    if (index) *index = g_link->g_index;
    if (repeat) *repeat = (int)g_link->g_repeat;
    return (int)n;
}

void nano_link_contact(void) {}

void nano_audio_release(void)
{
    stopAudioQueue();
    [[AVAudioSession sharedInstance] setActive:NO
                                   withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                                         error:nil];
}

int nano_audio_record(int on)
{
    g_audioRecording = on != 0;
    AVAudioSession *sess = [AVAudioSession sharedInstance];
    NSError *err = nil;
    if (g_audioRecording) {
        if (![sess setCategory:AVAudioSessionCategoryPlayAndRecord
                   withOptions:AVAudioSessionCategoryOptionDefaultToSpeaker |
                               AVAudioSessionCategoryOptionAllowBluetoothA2DP |
                               AVAudioSessionCategoryOptionMixWithOthers
                         error:&err]) {
            g_audioRecording = NO;
            return 0;
        }
        return [sess setActive:YES error:&err] ? 1 : 0;
    }
    [sess setCategory:AVAudioSessionCategoryPlayback
          withOptions:AVAudioSessionCategoryOptionMixWithOthers
                error:nil];
    return 1;
}

int nano_audio_others(void)
{
    return [AVAudioSession sharedInstance].otherAudioPlaying ? 1 : 0;
}

void nano_qemu_bridge_start(NSString *linkPath, NSString *audioPath, NSString *mediaDir)
{
    g_linkPath = [linkPath copy];
    g_audioPath = [audioPath copy];
    g_mediaDir = [mediaDir copy];
    g_six = amIsSix(g_mediaDir);
#if TARGET_OS_SIMULATOR
    g_fake = [NSProcessInfo.processInfo.arguments containsObject:@"-nanoFakeMusic"];
#endif
    g_bridgeActive = YES;
    g_clockSynced = NO;
    /* What an earlier run left in the file is not this one's. */
    mapLink();
    if (g_link && g_six) memset(g_link, 0, sizeof *g_link);
    else if (g_link && g_link->g_pid != (uint32_t)getpid()) g_link->g_beat = 0;
    amReset(0);
    amAssistStart();
#if DEBUG
    if ([NSProcessInfo.processInfo.arguments containsObject:@"-nanoMusicProbe"]) probeWait();
#endif
    if (!g_timer) {
        /* Photos or a video just published a new overlay: wake the nano so it mounts. */
        [NSNotificationCenter.defaultCenter addObserverForName:@"NanoMediaPublished" object:nil
            queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) { if (!g_six) amAssistStart(); }];
        g_timer = [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *t) {
            (void)t;
            bridgeTick();
        }];
    }
}

void nano_qemu_bridge_set_active(BOOL active)
{
    if (active == g_bridgeActive) return;
    g_bridgeActive = active;
    if (!active) {
        stopAudioQueue();
        /* Music goes on by itself. */
        g_owed.what = AM_DO_NOTHING;
        if (g_am.phase == AM_STARTING) g_amTurn++;
    } else {
        g_clockSynced = NO;
        g_amSeen = NO;
        amReset(0);
        loadProxyTableIfChanged(YES);
    }
}

/* The nano was reset or a snapshot loaded. */
void nano_qemu_bridge_reload_media(void)
{
    g_amSeen = NO;
    g_queue = nil;
    g_queueSeq = 0;
    amReset(2);
    loadProxyTableIfChanged(YES);
}

void nano_qemu_bridge_touched(void) { g_touchedAt = amNow(); }

static BOOL g_noticeWasCalm;

NSString * _Nullable nano_qemu_bridge_take_notice(void)
{
    NSString *n = g_notice;
    g_notice = nil;
    g_noticeWasCalm = g_noticeCalm;
    g_noticeCalm = NO;
    return n;
}

BOOL nano_qemu_bridge_notice_calm(void) { return g_noticeWasCalm; }

BOOL nano_qemu_bridge_am_owns_playback(void)
{
    return g_ownsPlayback;
}

NSString * _Nullable nano_qemu_bridge_now_playing_title(void)
{
    return g_ownsPlayback && g_am.pid ? g_titlesByPid[@(g_am.pid)] : nil;
}

unsigned nano_qemu_bridge_accel_rate(void)
{
    if (!g_bridgeActive || !linkAlive()) return 0;
    return MIN(g_link->g_accel, 100u);
}

static int16_t accelCount(double g)
{
    if (!isfinite(g)) return 0;
    return (int16_t)lrint(MAX(-3.99, MIN(3.99, g)) * 8192);
}

void nano_qemu_bridge_accel_push(double x, double y, double z)
{
    Nano7Link *l = g_link;
    if (!g_bridgeActive || !linkAlive()) return;
    int16_t *v = l->h_acc[l->h_accs % NANO7_LINK_ACCS];
    v[0] = accelCount(x);
    v[1] = accelCount(y);
    v[2] = accelCount(z);
    __atomic_store_n(&l->h_accs, l->h_accs + 1, __ATOMIC_RELEASE);
}

/* ============================================================================
 * The iPhone's music for the nano
 * ============================================================================ */
static BOOL amIsSix(NSString *root) { return [root.stringByDeletingLastPathComponent.lastPathComponent isEqual:@"NanoQEMU6"]; }

#import "nano_six_disk.inc"

NSDictionary<NSString *, NSNumber *> *nano_qemu_bridge_media_summary(NSString *mediaDir)
{
    if (amIsSix(mediaDir)) {
        NSString *dir = mediaDir.stringByDeletingLastPathComponent, *disk = n6ActiveRoot(dir);
        NSUInteger n = 0;
        if (![disk isEqual:dir]) {
            n = amRows(disk, @"synced-songs.tsv").count;
        }
        return @{@"tracks": @(n), @"proxyTracks": @0, @"waiting": @NO};
    }
    NSString *published = amPublished(mediaDir);
    if (!published) return @{@"tracks": @0, @"proxyTracks": @0, @"waiting": @NO};
    NSString *t = amTables(mediaDir, published);
    return @{
        @"tracks": @(amRows(t, @"nowplaying.tsv").count),
        @"proxyTracks": @(amRows(t, @"applemusic.tsv").count),
        @"waiting": @(![published isEqual:amMounted(mediaDir)]),
    };
}

static void amAssistStart(void)
{
    loadProxyTableIfChanged(YES);
    g_assist = g_waiting;
    g_waitSince = amNow();
    g_waitPoke = 0;
}


/* Takes the synced songs out. Photos and videos stay. */
BOOL nano_qemu_bridge_clear_media_overlay(NSString *mediaDir)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    if (amIsSix(mediaDir)) {
        return nano6_disk_drop_music();
    }
    NSString *old = libManifest(mediaDir);
    if (!old) return NO;
    BOOL wrote = NO;
    if ([old containsString:@" /iPod_Control/Music/F98/"]) {
        NSString *uuid = [NSUUID UUID].UUIDString;
        NSString *gen = [mediaDir stringByAppendingPathComponent:[@"gen-" stringByAppendingString:uuid]];
        atomic_store(&g_syncCancel, false);
        wrote = [fm createDirectoryAtPath:gen withIntermediateDirectories:YES attributes:nil error:nil] &&
            publishMediaLibrary(mediaDir, uuid, @[], @[], @{}, nil, NULL, nil);
        if (!wrote) [fm removeItemAtPath:gen error:nil];
    } else {
        @synchronized ([NSFileManager class]) {
            old = libRebaseManifest(libManifest(mediaDir) ?: old, mediaDir);
            NSArray *lines = [old componentsSeparatedByString:@"\n"];
            NSUInteger end = [lines indexOfObject:@"end"];
            NSString *uuid = [NSUUID UUID].UUIDString;
            NSString *gen = [mediaDir stringByAppendingPathComponent:[@"gen-" stringByAppendingString:uuid]];
            NSMutableString *m = [NSMutableString stringWithFormat:@"N7MEDIA1 %@\ndrop /iPod_Control/Music\n"
                "drop /iPod_Control/Artwork\ndrop /iPod_Control/iTunes/iTunes Library.itlp\n", uuid];
            for (NSUInteger i = 1; i < end; i++) {
                NSString *p = libGuestPath(lines[i], NULL);
                if (p.length && !libIsMusicPath(p)) [m appendFormat:@"%@\n", lines[i]];
            }
            [m appendString:[[lines subarrayWithRange:NSMakeRange(end, lines.count - end)] componentsJoinedByString:@"\n"]];
            wrote = [fm createDirectoryAtPath:gen withIntermediateDirectories:YES attributes:nil error:nil] &&
                [[NSData data] writeToFile:[gen stringByAppendingPathComponent:@"nowplaying.tsv"] atomically:YES] &&
                [m writeToFile:[mediaDir stringByAppendingPathComponent:@"manifest"] atomically:YES
                      encoding:NSUTF8StringEncoding error:nil];
            if (wrote) {
                for (NSString *t in @[@"nowplaying.tsv", @"applemusic.tsv", @"alias.tsv"])
                    [fm removeItemAtPath:[mediaDir stringByAppendingPathComponent:t] error:nil];
            }
        }
    }
    if (wrote) {
        if (g_ownsPlayback) {
            amDo(am_act(AM_HOST_PAUSE, g_am.pid, 0, false));
            amReset(0);
            g_ownsPlayback = NO;
            setAudioProxy(NO);
        }
        amAssistStart();
    }
    return wrote;
}

NSString *nano6_disk_mount(NSString *dir)
{
    return n6Mount(dir);
}


/* Before QEMU starts. */
void nano_qemu_bridge_prepare_media(NSString *mediaDir, BOOL coldBoot)
{
    libRepair(mediaDir);
    if (coldBoot) [@"\n\n" writeToFile:[mediaDir stringByAppendingPathComponent:@"inuse"] atomically:YES
                              encoding:NSUTF8StringEncoding error:nil];
}

/* ------------------------------------------------------------- gathering */

static NSMutableDictionary *amSong(MPMediaItem *it, BOOL wantFile)
{
    uint64_t pid = it.persistentID;
    double secs = it.playbackDuration;
    if (!pid || pid == UINT64_MAX || !(secs > 0) || !(it.mediaType & MPMediaTypeMusic)) return nil;
    NSMutableDictionary *d = [NSMutableDictionary dictionaryWithCapacity:24];
    d[@"id"] = @(pid);
    d[@"title"] = it.title ?: @"";
    d[@"artist"] = it.artist ?: @"";
    d[@"albumArtist"] = it.albumArtist ?: @"";
    d[@"album"] = it.albumTitle ?: @"";
    d[@"albumID"] = @(it.albumPersistentID);
    d[@"genre"] = it.genre ?: @"";
    d[@"composer"] = it.composer ?: @"";
    d[@"track"] = @(it.albumTrackNumber);
    d[@"disc"] = @(it.discNumber);
    d[@"ms"] = @(llround(secs * 1000));
    d[@"rating"] = @(it.rating);
    d[@"count"] = @(it.playCount);
    d[@"compilation"] = @(it.isCompilation);
    d[@"storeID"] = libStore(it.playbackStoreID);
    NSDate *date = it.releaseDate;
    if (date) {
        NSInteger y = [[NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian] component:NSCalendarUnitYear fromDate:date];
        if (y > 1000 && y < 3000) d[@"year"] = @(y);
    }
    if (wantFile && !it.hasProtectedAsset && !it.isCloudItem) {
        NSURL *u = it.assetURL;
        if (u) d[@"url"] = u;
    }
    d[@"item"] = it;
    return d;
}

static BOOL amIsFolder(MPMediaPlaylist *pl)
{
    for (NSString *k in @[@"isFolder", @"smartIsFolder"]) {
        @try {
            id v = [pl valueForProperty:k];
            if ([v respondsToSelector:@selector(boolValue)] && [v boolValue]) return YES;
        } @catch (NSException *e) {}
    }
    return NO;
}

static NSData *amCover(NSDictionary *s)
{
    MPMediaItem *it = s[@"item"];
    if (it) {
        UIImage *img = [it.artwork imageWithSize:CGSizeMake(240, 240)];
        return img ? UIImageJPEGRepresentation(img, 0.85) : nil;
    }
    NSURL *u = s[@"url"];
    if (!u.isFileURL) return nil;
    AVURLAsset *a = [AVURLAsset URLAssetWithURL:u options:nil];
    AVMetadataItem *m = [AVMetadataItem metadataItemsFromArray:a.commonMetadata withKey:AVMetadataCommonKeyArtwork
                                                      keySpace:AVMetadataKeySpaceCommon].firstObject;
    return m.dataValue;
}

#if TARGET_OS_SIMULATOR
static void amFakeLibrary(NSString *root, NSMutableArray *songs, NSMutableArray *lists)
{
    NSString *f = [root.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"fake-library.json"];
    NSData *d = [NSData dataWithContentsOfFile:f];
    NSDictionary *j = d ? [NSJSONSerialization JSONObjectWithData:d options:NSJSONReadingMutableContainers error:nil] : nil;
    [songs addObjectsFromArray:j[@"songs"] ?: @[]];
    [lists addObjectsFromArray:j[@"playlists"] ?: @[]];
}
#endif

/* files: imported songs, with `key` for the id and `path` for the file. */
static void amGather(NSString *root, BOOL wantFile, NSArray<NSDictionary *> *files, NSArray<NSDictionary *> *fileLists,
                     NSMutableArray *songs, NSMutableArray *lists)
{
#if TARGET_OS_SIMULATOR
    if (g_fake) amFakeLibrary(root, songs, lists);
    else
#endif
    if (amAuthed()) {
        for (MPMediaItem *it in [MPMediaQuery songsQuery].items ?: @[]) {
            if (atomic_load(&g_syncCancel)) return;
            @autoreleasepool {
                NSMutableDictionary *d = amSong(it, wantFile);
                if (d) [songs addObject:d];
            }
        }
        for (MPMediaItemCollection *col in [MPMediaQuery playlistsQuery].collections ?: @[]) {
            if (![col isKindOfClass:[MPMediaPlaylist class]]) continue;
            @autoreleasepool {
                MPMediaPlaylist *pl = (MPMediaPlaylist *)col;
                if (!pl.persistentID || !pl.name.length || amIsFolder(pl)) continue;
                NSMutableArray *ids = [NSMutableArray array];
                for (MPMediaItem *it in pl.items) [ids addObject:@(it.persistentID)];
                if (ids.count) [lists addObject:@{@"id": @(pl.persistentID), @"name": pl.name, @"tracks": ids}];
            }
        }
    }
    for (NSDictionary *f in files) {
        NSMutableDictionary *d = [f mutableCopy];
        d[@"id"] = @(libHash(f[@"key"]));
        d[@"url"] = [NSURL fileURLWithPath:f[@"path"]];
        d[@"file"] = @YES;
        [songs addObject:d];
    }
    for (NSDictionary *l in fileLists) {
        NSMutableArray *ids = [NSMutableArray array];
        for (NSString *k in l[@"keys"]) [ids addObject:@(libHash(k))];
        [lists addObject:@{@"id": @(libHash(l[@"key"])), @"name": l[@"name"], @"tracks": ids}];
    }
}

static NSString *amID(id v) { return [NSString stringWithFormat:@"%llu", [v unsignedLongLongValue]]; }

/* What can be chosen: songs and playlists, each once. */
void nano_qemu_bridge_catalog(NanoQEMUSyncMode mode, NSString *mediaDir, NSArray<NSDictionary *> *files,
                              NSArray<NSDictionary *> *fileLists,
                              void (^done)(NSArray<NSDictionary<NSString *, id> *> *, NSArray<NSDictionary<NSString *, id> *> *))
{
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            NSMutableArray *all = [NSMutableArray array], *lists = [NSMutableArray array], *use = [NSMutableArray array];
            amGather(mediaDir, mode != NanoQEMUSyncModeAppleMusicProxy, files, fileLists, all, lists);
            for (NSDictionary *s in all) if (mode != NanoQEMUSyncModeLocal || s[@"url"]) [use addObject:s];
            NSMutableDictionary *alias = [NSMutableDictionary dictionary];
            NSArray *songs = libDedupe(use, alias);
            libGroup(songs);
            NSMutableArray *out = [NSMutableArray array], *outLists = [NSMutableArray array];
            NSMutableSet *have = [NSMutableSet set];
            for (NSDictionary *s in songs) {
                [have addObject:s[@"id"]];
                [out addObject:@{@"id": amID(s[@"id"]), @"title": s[@"title"], @"artist": s[@"artist"],
                    @"album": s[@"album"], @"owner": s[@"owner"], @"albumKey": s[@"albumKey"],
                    @"order": @([s[@"disc"] intValue] * 10000 + [s[@"track"] intValue]),
                    @"ms": s[@"ms"], @"local": @(s[@"url"] != nil)}];
            }
            NSMutableSet *seen = [NSMutableSet set];
            for (NSDictionary *l in lists) {
                NSMutableOrderedSet *ids = [NSMutableOrderedSet orderedSet];
                for (NSNumber *t in l[@"tracks"]) {
                    NSNumber *k = alias[t] ?: t;
                    if ([have containsObject:k]) [ids addObject:amID(k)];
                }
                NSString *sig = [NSString stringWithFormat:@"%@|%@", libKey(l[@"name"]), [ids.array componentsJoinedByString:@","]];
                if (!ids.count || [seen containsObject:sig]) continue;
                [seen addObject:sig];
                [outLists addObject:@{@"id": amID(l[@"id"]), @"name": libText(l[@"name"]), @"tracks": ids.array}];
            }
            dispatch_async(dispatch_get_main_queue(), ^{ done(out, outLists); });
        }
    });
}

/* The songs of the last sync, by id. */
NSArray<NSString *> *nano_qemu_bridge_synced_ids(NSString *mediaDir)
{
    NSMutableArray *a = [NSMutableArray array];
    NSArray *rows;
    if (amIsSix(mediaDir)) {
        rows = amRows(n6ActiveRoot(mediaDir.stringByDeletingLastPathComponent), @"synced-songs.tsv");
    } else {
        NSString *p = amPublished(mediaDir);
        rows = p ? amRows(amTables(mediaDir, p), @"nowplaying.tsv") : @[];
    }
    for (NSArray *r in rows) [a addObject:amID(@(amHex(r[0])))];
    return a;
}

static NSString *amError(NSString *code)
{
    if ([code isEqual:@"nolocal"]) return NT(@"No songs can be copied to the iPod. Apple Music songs are protected. Add music from Files.");
    if ([code isEqual:@"empty"]) return NT(@"There are no songs in your library to sync.");
    if ([code isEqual:@"space"]) return NT(@"iPhone is out of space. Free up space and try again.");
    if ([code isEqual:@"full"]) return NT(@"This is more than the 3 GB iPod nano 6 holds. Choose fewer songs.");
    if ([code isEqual:@"cancelled"]) return @"";
    return NT(@"Couldn't sync music. Nothing on the iPod changed. Try again.");
}

void nano_qemu_bridge_sync_library(NanoQEMUSyncMode mode, NSString *mediaDir, NSArray<NSDictionary *> *files,
                                   NSArray<NSDictionary *> *fileLists, NSArray<NSString *> * _Nullable only,
                                   NanoQEMUSyncProgress _Nullable progress, NanoQEMUSyncCompletion completion)
{
    if (atomic_exchange(&g_syncBusy, true)) {
        completion(NO, NT(@"A sync is already running. Wait for it to finish."), @{});
        return;
    }
    atomic_store(&g_syncCancel, false);
    NSString *root = [mediaDir copy];
    BOOL six = amIsSix(root);
    int m = six ? 2 : (int)mode;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            __block double told = 0;
            void (^say)(NSInteger, NSInteger, NSString *) = ^(NSInteger d, NSInteger t, NSString *s) {
                if (progress) dispatch_async(dispatch_get_main_queue(), ^{ progress(d, t, s); });
            };
            say(0, 0, NT(@"Reading your library"));
            NSMutableArray *all = [NSMutableArray array], *lists = [NSMutableArray array];
            amGather(root, m != 0, files, fileLists, all, lists);
            NSArray *songs = all;
            if (only) {
                NSMutableSet *want = [NSMutableSet setWithArray:only];
                songs = [all filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSDictionary *s, id b) {
                    return [want containsObject:amID(s[@"id"])];
                }]];
                /* Playlists may name a copy that was left out. */
                NSMutableDictionary *alias = [NSMutableDictionary dictionary];
                NSMutableArray *use = [NSMutableArray array];
                for (NSDictionary *s in all) if (m != 2 || s[@"url"]) [use addObject:s];
                libDedupe(use, alias);
                NSMutableArray *fixed = [NSMutableArray array];
                for (NSDictionary *l in lists) {
                    NSMutableArray *ids = [NSMutableArray array];
                    for (NSNumber *t in l[@"tracks"]) [ids addObject:alias[t] ?: t];
                    [fixed addObject:@{@"id": l[@"id"], @"name": l[@"name"], @"tracks": ids}];
                }
                lists = fixed;
            }
            LibResult r = {0};
            NSString *gen = nil;
            NSString *err = atomic_load(&g_syncCancel) ? @"cancelled" :
                libBuild(m, six, root, songs, lists, ^NSData *(NSDictionary *s) { return amCover(s); }, &r, &gen,
                    ^(NSInteger d, NSInteger t, NSInteger stage) {
                        double now = NSProcessInfo.processInfo.systemUptime;
                        if (d && now - told < 0.2) return;
                        told = now;
                        say(d, t, stage == 1 ? NT(@"Converting songs") : stage == 2 ? NT(@"Preparing artwork and playlists") : NT(@"Preparing songs"));
                    });
            NSString *message = err ? amError(err) : @"";
            if (!err && six) {
                say(0, 0, NT(@"Writing to iPod"));
                NSFileManager *fm = NSFileManager.defaultManager;
                if (!sixImportLibrary(root, gen)) {
                    err = @"write";
                    message = amError(err);
                }
                [fm removeItemAtPath:gen error:nil];
                [fm removeItemAtPath:[root stringByAppendingPathComponent:@"manifest"] error:nil];
            }
            NSDictionary *info = @{@"tracks": @(r.tracks), @"proxyTracks": @(r.proxy), @"playlists": @(r.playlists),
                                   @"duplicates": @(r.duplicates), @"skipped": @(r.skipped),
                                   @"cancelled": @([err isEqual:@"cancelled"])};
            BOOL ok = !err;
            atomic_store(&g_syncBusy, false);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (ok && !six) amAssistStart();
                completion(ok, message, info);
            });
        }
    });
}

#if DEBUG
/* -nanoMusicProbe: syncs the whole library and plays a little of it. Counts only. */
static void probeSay(NSString *s) { fprintf(stderr, "MUSIC-PROBE %s\n", s.UTF8String); }
static void probeState(NSString *tag)
{
    MPMusicPlayerController *sys = amMusic();
    MPMediaItem *c = sys.nowPlayingItem;
    uint64_t g = (uint64_t)g_link->g_id_hi << 32 | g_link->g_id_lo;
    probeSay([NSString stringWithFormat:@"%@ phase=%d guest=%u@%.1f host=%ld@%.1f same=%d raw=%d known=%d queue=%lu notice=%d",
        tag, g_am.phase, g_link->g_play, g_link->g_pos_ms / 1000.0, (long)sys.playbackState, sys.currentPlaybackTime,
        amMap(c) == g, c.persistentID == g, amIsProxy(amMap(c)), (unsigned long)g_queue.count, g_notice != nil]);
}
static void probeAfter(double t, void (^b)(void))
{
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(t * NSEC_PER_SEC)), dispatch_get_main_queue(), b);
}
static void probePlay(void)
{
    if (g_waiting) { probeAfter(2, ^{ probePlay(); }); return; }
    probeSay([NSString stringWithFormat:@"mounted proxy=%lu", (unsigned long)g_proxyStoreIDs.count]);
    NSArray *ids = [g_proxyStoreIDs.allKeys sortedArrayUsingSelector:@selector(compare:)];
    if (ids.count < 5) return;
    probeAfter(5, ^{
        uint64_t r[4];
        for (int i = 0; i < 4; i++) r[i] = [ids[ids.count / 2 + i] unsignedLongLongValue];
        probeState(@"before");
        probeSay([NSString stringWithFormat:@"load %d", linkPlaySongs(r, 4, 0, 0, 0, 1)]);
        probeAfter(10, ^{ probeState(@"playing"); linkSendCmd(NANO7_LINK_PLAY, 0); });
        probeAfter(14, ^{ probeState(@"guest-paused"); [amMusic() play]; });
        probeAfter(20, ^{ probeState(@"host-resumed"); amMusic().currentPlaybackTime = 40; });
        probeAfter(27, ^{ probeState(@"host-seek"); linkSendCmd(NANO7_LINK_SKIP, 1); });
        probeAfter(38, ^{ probeState(@"guest-next"); [amMusic() skipToNextItem]; });
        probeAfter(48, ^{ probeState(@"host-next"); [amMusic() pause]; });
        probeAfter(53, ^{ probeState(@"host-paused"); [amMusic() pause]; probeSay(@"done"); });
    });
}
static void probeWait(void)
{
    if (!linkAlive()) { probeAfter(1, ^{ probeWait(); }); return; }
    probeSay([NSString stringWithFormat:@"auth=%ld", (long)MPMediaLibrary.authorizationStatus]);
    if (!amAuthed()) return;
    NSArray *all = [MPMediaQuery songsQuery].items;
    int local = 0, store = 0, prot = 0;
    for (MPMediaItem *i in all) {
        if (i.hasProtectedAsset) prot++;
        else if (!i.isCloudItem && i.assetURL) local++;
        if (libStore(i.playbackStoreID).length) store++;
    }
    NSArray *pls = [MPMediaQuery playlistsQuery].collections;
    int folders = 0;
    for (MPMediaPlaylist *p in pls) if (amIsFolder(p)) folders++;
    probeSay([NSString stringWithFormat:@"library=%lu local=%d protected=%d store=%d lists=%lu folders=%d",
        (unsigned long)all.count, local, prot, store, (unsigned long)pls.count, folders]);
    double t = amNow();
    nano_qemu_bridge_sync_library(NanoQEMUSyncModeAppleMusicProxy, g_mediaDir, @[], @[], nil, nil,
        ^(BOOL ok, NSString *m, NSDictionary *info) {
            probeSay([NSString stringWithFormat:@"sync ok=%d %@ %.0fs %@", ok, m, amNow() - t,
                [[info description] stringByReplacingOccurrencesOfString:@"\n" withString:@" "]]);
            if (ok) probePlay();
        });
}
#endif
