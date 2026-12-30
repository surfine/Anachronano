// SPDX-License-Identifier: MIT
/* Bidirectional Apple Music <-> Pixo OS bridge.
 * Lessons from ClioPod (DeviceMusicBackend.swift) + ios/unity.m:
 * - Follow MPMusicPlayerController.systemMusicPlayer so Apple Music, Lock
 *   Screen, Dynamic Island, AirPods and Listening History stay one player.
 * - Use verified private MediaPlayer selectors (guarded by respondsToSelector:
 *   and @try/@catch) to read the live system queue (numberOfItems,
 *   nowPlayingItemAtIndex:), perform O(1) persistentID lookups, and write back
 *   ratings / play counts via MPConcreteMediaItem when permitted by iOS. */
#import <Foundation/Foundation.h>
#import "modern_applemusic.h"

#ifndef NANO_AM_HOST_TEST
#import <UIKit/UIKit.h>
#import <MediaPlayer/MediaPlayer.h>
#import <sys/stat.h>
#import "audio.h"
#import "link.h"
#import "nano_media_path.h"
#import "se_bridge.h"

@interface MPMusicPlayerController (NanoAMPrivate)
- (NSUInteger)numberOfItems;
- (MPMediaItem *)nowPlayingItemAtIndex:(NSUInteger)index;
- (void)setQueueWithStoreIDs:(NSArray<NSString *> *)storeIDs;
@end

@interface MPMediaLibrary (NanoAMPrivate)
- (MPMediaItem *)itemWithPersistentID:(unsigned long long)pid verifyExistence:(BOOL)verify;
- (MPMediaItem *)itemWithStoreID:(long long)storeID;
@end

@interface MPMediaItem (NanoAMPrivate)
- (BOOL)setValue:(id)value forProperty:(NSString *)property;
- (void)setValue:(id)value forProperty:(NSString *)property withCompletionBlock:(void (^)(BOOL, NSError *))block;
- (void)setRating:(NSUInteger)rating;
- (void)incrementPlayCount;
@end

static NSMutableDictionary<NSNumber *, NSString *> *g_proxyStoreIDs;
static NSMutableSet<NSNumber *> *g_knownPids;
static time_t g_tsvMtime;
static off_t g_tsvSize;
static BOOL g_ownsPlayback;
static BOOL g_observing;
static double g_lastHostCmd;
static uint64_t g_lastGuestPid;
static uint32_t g_lastGuestPosMs;
static double g_lastReloadCheck;
static BOOL g_pendingPull;
static uint32_t g_pendingPullAt;
static BOOL g_statsDrainedInit;

static NSString *mediaRoot(void)
{
    BOOL six = nano_se_model() == NANO_MODEL_NANO6;
    return nano_resolve_media_dir(six, NULL) ?: [nano_documents_dir() stringByAppendingPathComponent:(six ? @"nano6/media" : @"nano/media")];
}

static void loadProxyTableIfChanged(BOOL force)
{
    double now = NSProcessInfo.processInfo.systemUptime;
    if (!force && now - g_lastReloadCheck < 2.0) return;
    g_lastReloadCheck = now;

    NSString *root = mediaRoot();
    NSString *tsvPath = [root stringByAppendingPathComponent:@"applemusic.tsv"];
    struct stat st;
    if (stat(tsvPath.fileSystemRepresentation, &st) != 0) {
        if (g_proxyStoreIDs.count) {
            [g_proxyStoreIDs removeAllObjects];
            [g_knownPids removeAllObjects];
        }
        g_tsvMtime = 0;
        g_tsvSize = 0;
        return;
    }
    if (!force && st.st_mtime == g_tsvMtime && st.st_size == g_tsvSize) return;
    g_tsvMtime = st.st_mtime;
    g_tsvSize = st.st_size;

    if (!g_proxyStoreIDs) g_proxyStoreIDs = [[NSMutableDictionary alloc] init];
    if (!g_knownPids) g_knownPids = [[NSMutableSet alloc] init];
    [g_proxyStoreIDs removeAllObjects];
    [g_knownPids removeAllObjects];

    NSString *s = [NSString stringWithContentsOfFile:tsvPath encoding:NSUTF8StringEncoding error:NULL];
    for (NSString *line in [s componentsSeparatedByString:@"\n"]) {
        NSArray *cols = [line componentsSeparatedByString:@"\t"];
        if (cols.count < 2 || [cols[0] length] < 1) continue;
        unsigned long long pid = 0;
        NSScanner *sc = [NSScanner scannerWithString:cols[0]];
        if (![sc scanHexLongLong:&pid] || !pid || pid == UINT64_MAX) continue;
        NSString *storeId = cols[1] ?: @"";
        g_proxyStoreIDs[@(pid)] = storeId;
        [g_knownPids addObject:@(pid)];
    }

    /* Also load all mounted song IDs from manifest so Apple Music -> Pixo sync
     * can follow both local DRM-free and Apple Music proxy tracks. */
    NSString *man = [NSString stringWithContentsOfFile:[root stringByAppendingPathComponent:@"manifest"]
                                              encoding:NSUTF8StringEncoding error:NULL];
    for (NSString *line in [man componentsSeparatedByString:@"\n"]) {
        if (![line hasPrefix:@"file "]) continue;
        NSRange r = [line rangeOfString:@" /iPod_Control/Music/F99/"];
        if (r.location == NSNotFound) continue;
        NSString *tail = [line substringFromIndex:NSMaxRange(r)];
        if (tail.length < 21 || ![[tail substringWithRange:NSMakeRange(16, 5)] isEqual:@".m4a\t"]) continue;
        unsigned long long pid = 0;
        NSScanner *sc = [NSScanner scannerWithString:[tail substringToIndex:16]];
        if ([sc scanHexLongLong:&pid] && sc.isAtEnd && pid) [g_knownPids addObject:@(pid)];
    }
}

void nano_modern_am_reload(void)
{
    loadProxyTableIfChanged(YES);
}

BOOL nano_modern_am_owns_playback(void)
{
    return g_ownsPlayback;
}

static MPMediaItem *findMediaItem(uint64_t pid, NSString *storeID)
{
    if (MPMediaLibrary.authorizationStatus != MPMediaLibraryAuthorizationStatusAuthorized) return nil;
    MPMediaLibrary *lib = [MPMediaLibrary defaultMediaLibrary];
    if (pid && [lib respondsToSelector:@selector(itemWithPersistentID:verifyExistence:)]) {
        @try {
            MPMediaItem *it = [lib itemWithPersistentID:pid verifyExistence:YES];
            if (it && it.persistentID == pid) return it;
        } @catch (NSException *e) {}
    }
    if (pid) {
        MPMediaQuery *q = [MPMediaQuery songsQuery];
        [q addFilterPredicate:[MPMediaPropertyPredicate predicateWithValue:@(pid)
                                                               forProperty:MPMediaItemPropertyPersistentID]];
        MPMediaItem *it = q.items.firstObject;
        if (it && it.persistentID == pid) return it;
    }
    if (storeID.length && [lib respondsToSelector:@selector(itemWithStoreID:)]) {
        long long sid = storeID.longLongValue;
        if (sid > 0) {
            @try {
                MPMediaItem *it = [lib itemWithStoreID:sid];
                if (it) return it;
            } @catch (NSException *e) {}
        }
    }
    return nil;
}

static void playProxyTrack(uint64_t pid, uint32_t posMs)
{
    if (MPMediaLibrary.authorizationStatus != MPMediaLibraryAuthorizationStatusAuthorized) return;
    NSString *storeID = g_proxyStoreIDs[@(pid)];
    MPMusicPlayerController *sys = [MPMusicPlayerController systemMusicPlayer];
    MPMediaItem *item = findMediaItem(pid, storeID);

    g_lastHostCmd = NSProcessInfo.processInfo.systemUptime;
    nano_audio_proxy(1);
    g_ownsPlayback = YES;

    if (item) {
        MPMediaItemCollection *col = [MPMediaItemCollection collectionWithItems:@[item]];
        MPMusicPlayerMediaItemQueueDescriptor *desc = [[[MPMusicPlayerMediaItemQueueDescriptor alloc]
            initWithItemCollection:col] autorelease];
        desc.startItem = item;
        if (posMs > 500) [desc setStartTime:posMs / 1000.0 forItem:item];
        [sys setQueueWithDescriptor:desc];
        [sys prepareToPlayWithCompletionHandler:^(NSError *err) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!err && g_ownsPlayback) {
                    if (posMs > 500 && fabs(sys.currentPlaybackTime - posMs / 1000.0) > 1.5)
                        sys.currentPlaybackTime = posMs / 1000.0;
                    [sys play];
                }
            });
        }];
    } else if (storeID.length) {
        MPMusicPlayerStoreQueueDescriptor *desc = [[[MPMusicPlayerStoreQueueDescriptor alloc]
            initWithStoreIDs:@[storeID]] autorelease];
        desc.startItemID = storeID;
        if (posMs > 500) [desc setStartTime:posMs / 1000.0 forItemWithStoreID:storeID];
        [sys setQueueWithDescriptor:desc];
        [sys prepareToPlayWithCompletionHandler:^(NSError *err) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!err && g_ownsPlayback) [sys play];
            });
        }];
    }
}

/* Pull external Apple Music changes (from Music app, Lock Screen, AirPods,
 * Control Center) into Pixo OS using private queue inspection when available. */
static void pullSystemIntoGuest(void)
{
    if (!g_knownPids.count || nano_link_film()) return;
    if (MPMediaLibrary.authorizationStatus != MPMediaLibraryAuthorizationStatusAuthorized) return;
    double now = NSProcessInfo.processInfo.systemUptime;
    if (now - g_lastHostCmd < 1.5) return;

    MPMusicPlayerController *sys = [MPMusicPlayerController systemMusicPlayer];
    MPMediaItem *cur = sys.nowPlayingItem;
    if (!cur || !cur.persistentID) return;
    uint64_t sysPid = cur.persistentID;
    if (![g_knownPids containsObject:@(sysPid)]) return;

    BOOL sysPlaying = sys.playbackState == MPMusicPlaybackStatePlaying;
    BOOL sysPaused = sys.playbackState == MPMusicPlaybackStatePaused;
    if (!sysPlaying && !sysPaused) return;

    unsigned guestMs = 0;
    uint64_t guestPid = nano_link_song_at(&guestMs);
    BOOL guestPlaying = nano_link_playing() != 0;
    double sysTime = sys.currentPlaybackTime;
    unsigned sysMs = (isfinite(sysTime) && sysTime > 0 && sysTime < 86400.0) ? (unsigned)(sysTime * 1000.0) : 0;

    /* Same track: only sync play/pause or large drift without rebuilding queue. */
    if (guestPid == sysPid) {
        if (sysPlaying && !guestPlaying) {
            g_lastHostCmd = now;
            nano_link_resume();
        } else if (sysPaused && guestPlaying) {
            g_lastHostCmd = now;
            nano_link_pause();
        }
        return;
    }

    /* Different track: read the real system queue via private MediaPlayer API
     * (bounded window around indexOfNowPlayingItem so huge queues stay fast). */
    uint64_t queue[256];
    unsigned count = 0, index = 0;
    BOOL readQueue = NO;
    if ([sys respondsToSelector:@selector(numberOfItems)] &&
        [sys respondsToSelector:@selector(nowPlayingItemAtIndex:)]) {
        @try {
            NSUInteger total = [sys numberOfItems];
            NSUInteger curIdx = [sys indexOfNowPlayingItem];
            if (total > 0 && total < 100000 && curIdx < total) {
                NSUInteger lo = curIdx > 64 ? curIdx - 64 : 0;
                NSUInteger hi = MIN(total, curIdx + 128);
                for (NSUInteger i = lo; i < hi && count < 256; i++) {
                    MPMediaItem *it = [sys nowPlayingItemAtIndex:i];
                    uint64_t p = it.persistentID;
                    if (!p || ![g_knownPids containsObject:@(p)]) continue;
                    if (i == curIdx) index = count;
                    queue[count++] = p;
                }
                if (count > 0 && queue[index] == sysPid) readQueue = YES;
            }
        } @catch (NSException *e) {
            readQueue = NO;
        }
    }
    if (!readQueue) {
        queue[0] = sysPid;
        count = 1;
        index = 0;
    }
    int rep = sys.repeatMode == MPMusicRepeatModeOne ? 1 :
              sys.repeatMode == MPMusicRepeatModeAll ? 2 : 0;
    if (g_proxyStoreIDs[@(sysPid)] != nil) {
        nano_audio_proxy(1);
        g_ownsPlayback = YES;
    }
    if (nano_link_play_songs(queue, count, index, sysMs, rep, sysPlaying ? 1 : 0)) {
        g_lastHostCmd = now;
        g_lastGuestPid = sysPid;
        g_lastGuestPosMs = sysMs;
    }
}

/* Best-effort private API writeback for star ratings and local play counts. */
static void drainStatsWriteback(Nano7Link *l)
{
    uint32_t g = __atomic_load_n(&l->g_stats, __ATOMIC_ACQUIRE);
    if (!g_statsDrainedInit) {
        /* Skip historical events from before this launch. */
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
        /* Proxy tracks already report play counts natively via systemMusicPlayer. */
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

static void startObservers(void)
{
    if (g_observing) return;
    if (MPMediaLibrary.authorizationStatus != MPMediaLibraryAuthorizationStatusAuthorized) return;
    g_observing = YES;
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    MPMusicPlayerController *sys = [MPMusicPlayerController systemMusicPlayer];
    [sys beginGeneratingPlaybackNotifications];
    void (^onChange)(NSNotification *) = ^(NSNotification *n) {
        g_pendingPull = YES;
        g_pendingPullAt = (uint32_t)(NSProcessInfo.processInfo.systemUptime * 1000.0);
    };
    [nc addObserverForName:MPMusicPlayerControllerNowPlayingItemDidChangeNotification
                    object:sys queue:NSOperationQueue.mainQueue usingBlock:onChange];
    [nc addObserverForName:MPMusicPlayerControllerPlaybackStateDidChangeNotification
                    object:sys queue:NSOperationQueue.mainQueue usingBlock:onChange];
    [nc addObserverForName:UIApplicationDidBecomeActiveNotification
                    object:nil queue:NSOperationQueue.mainQueue usingBlock:onChange];
}

void nano_modern_am_tick(Nano7Link *l)
{
    if (!l || l->magic != NANO7_LINK_MAGIC || !l->g_beat) return;
    loadProxyTableIfChanged(NO);
    drainStatsWriteback(l);

    /* Never touch systemMusicPlayer before explicit MPMediaLibrary authorization
     * or before any Apple Music / synced library exists — otherwise iOS pops an
     * unsolicited TCC prompt right on cold launch. */
    if (MPMediaLibrary.authorizationStatus != MPMediaLibraryAuthorizationStatusAuthorized) {
        if (g_ownsPlayback) {
            g_ownsPlayback = NO;
            nano_audio_proxy(0);
        }
        return;
    }
    if (g_knownPids.count || g_proxyStoreIDs.count || g_ownsPlayback) {
        startObservers();
    } else {
        return;
    }

    if (!g_proxyStoreIDs.count && !g_ownsPlayback) {
        if (g_pendingPull && g_knownPids.count) {
            g_pendingPull = NO;
            pullSystemIntoGuest();
        }
        return;
    }

    uint64_t guestPid = (uint64_t)l->g_id_hi << 32 | l->g_id_lo;
    uint32_t guestPlay = l->g_play;
    uint32_t guestPosMs = l->g_pos_ms < 0x7fffffff ? l->g_pos_ms : 0;
    BOOL isFilm = l->g_film != 0;
    BOOL isProxy = !isFilm && guestPid && guestPid != UINT64_MAX && g_proxyStoreIDs[@(guestPid)] != nil;

    BOOL wasOwns = g_ownsPlayback;
    if (!isProxy && g_ownsPlayback) {
        g_ownsPlayback = NO;
        nano_audio_proxy(0);
    } else if (isProxy && !g_ownsPlayback) {
        g_ownsPlayback = YES;
        nano_audio_proxy(1);
    }

    if (g_pendingPull) {
        uint32_t nowMs = (uint32_t)(NSProcessInfo.processInfo.systemUptime * 1000.0);
        if (nowMs - g_pendingPullAt >= 250) {
            g_pendingPull = NO;
            pullSystemIntoGuest();
        }
    }

    MPMusicPlayerController *sys = [MPMusicPlayerController systemMusicPlayer];
    uint64_t sysPid = sys.nowPlayingItem.persistentID;
    BOOL sysPlaying = sys.playbackState == MPMusicPlaybackStatePlaying;
    double sysPos = sys.currentPlaybackTime;
    if (!isfinite(sysPos) || sysPos < 0) sysPos = 0;

    double now = NSProcessInfo.processInfo.systemUptime;
    uint32_t prevPos = (guestPid == g_lastGuestPid) ? g_lastGuestPosMs : guestPosMs;
    NanoAmAction act = nano_am_decide(guestPid, guestPlay, guestPosMs, isProxy,
                                      sysPid, sysPlaying, sysPos,
                                      wasOwns, prevPos, now - g_lastHostCmd);
    g_lastGuestPid = guestPid;
    g_lastGuestPosMs = guestPosMs;

    switch (act) {
    case AM_ACT_PLAY_TRACK:
        playProxyTrack(guestPid, guestPosMs);
        break;
    case AM_ACT_RESUME:
        g_lastHostCmd = now;
        if (fabs(guestPosMs / 1000.0 - sysPos) > 2.0)
            sys.currentPlaybackTime = guestPosMs / 1000.0;
        [sys play];
        break;
    case AM_ACT_PAUSE:
        g_lastHostCmd = now;
        [sys pause];
        break;
    case AM_ACT_SEEK:
        g_lastHostCmd = now;
        sys.currentPlaybackTime = guestPosMs / 1000.0;
        break;
    case AM_ACT_STOP_PROXY:
        g_lastHostCmd = now;
        g_ownsPlayback = NO;
        nano_audio_proxy(0);
        [sys pause];
        break;
    case AM_ACT_NONE:
        break;
    }
}
#endif
