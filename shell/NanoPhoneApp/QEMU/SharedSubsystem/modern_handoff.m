/* Only the two explicit menu actions can transfer playback. The public
 * system player does not expose a snapshot of Music's queue, so never call
 * setQueue, change shuffle/repeat or walk the queue by skipping tracks. */
#import "modern_handoff.h"
#import "nano_media_path.h"
#import "../NanoExtras.h"
#import "link.h"
#import "audio.h"
#import <MediaPlayer/MediaPlayer.h>
#include "nano7_link.h"

/* The simulator's stand-in for Music lives in the QEMU bridge. */
#if TARGET_OS_SIMULATOR
extern BOOL nano_qemu_fake_music_active(void);
extern uint64_t nano_qemu_fake_music_pid(void);
extern double nano_qemu_fake_music_pos(void);
extern BOOL nano_qemu_fake_music_playing(void);
extern double nano_qemu_fake_music_duration(uint64_t pid);
extern void nano_qemu_fake_music_play(uint64_t pid, double pos);
extern void nano_qemu_fake_music_pause(void);
#else
static inline BOOL nano_qemu_fake_music_active(void) { return 0; }
static inline uint64_t nano_qemu_fake_music_pid(void) { return 0; }
static inline double nano_qemu_fake_music_pos(void) { return 0; }
static inline BOOL nano_qemu_fake_music_playing(void) { return 0; }
static inline double nano_qemu_fake_music_duration(uint64_t pid) { return 0; }
static inline void nano_qemu_fake_music_play(uint64_t pid, double pos) {}
static inline void nano_qemu_fake_music_pause(void) {}
#endif

static BOOL fakeMusic(void) { return nano_qemu_fake_music_active(); }

static BOOL busy;
static BOOL handoffProg;
static int handoffStatus = NANO_HAND_IDLE;
static int handoffResult = NANO_EX_OK;
static int handoffCode = NANO_EX_FAIL;

static void later(void (^block)(void))
{
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100*NSEC_PER_MSEC),
                   dispatch_get_main_queue(),block);
}

static BOOL active(UIViewController *vc)
{
    if (handoffProg)
        return UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
    return vc.viewIfLoaded.window && UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
}

static void finish(UIViewController *vc, NSString *message)
{
    busy = NO;
    if (handoffProg) {
        handoffResult = message ? handoffCode : NANO_EX_OK;
        handoffStatus = NANO_HAND_DONE;
        handoffProg = NO;
        return;
    }
    if (!message || !active(vc) || vc.presentedViewController) return;
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"接續播放"
        message:message preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [vc presentViewController:a animated:YES completion:nil];
}

static void fail(UIViewController *vc, int code, NSString *message)
{
    handoffCode = code;
    finish(vc, message);
}

static BOOL validSong(MPMediaItem *item)
{
    return item && item.persistentID && item.persistentID != UINT64_MAX &&
        (item.mediaType & MPMediaTypeMusic) && item.playbackDuration > 0;
}

static MPMediaItem *lookup(uint64_t pid)
{
    if (!pid || pid == UINT64_MAX) return nil;
    MPMediaQuery *q = [MPMediaQuery songsQuery];
    [q addFilterPredicate:[MPMediaPropertyPredicate predicateWithValue:@(pid)
               forProperty:MPMediaItemPropertyPersistentID]];
    MPMediaItem *item = q.items.firstObject;
    return validSong(item) && item.persistentID == pid ? item : nil;
}

static double songDuration(uint64_t pid, MPMediaItem *item)
{
    if (validSong(item)) return item.playbackDuration;
    if (fakeMusic()) {
        double d = nano_qemu_fake_music_duration(pid);
        if (d > 0) return d;
    }
    return 0;
}

static uint64_t musicPid(MPMusicPlayerController *music)
{
    if (fakeMusic()) return nano_qemu_fake_music_pid();
    return music.nowPlayingItem.persistentID;
}

static double musicPos(MPMusicPlayerController *music)
{
    if (fakeMusic()) return nano_qemu_fake_music_pos();
    return music.currentPlaybackTime;
}

static BOOL musicPlaying(MPMusicPlayerController *music)
{
    if (fakeMusic()) return nano_qemu_fake_music_playing();
    return music.playbackState == MPMusicPlaybackStatePlaying;
}

/* Check the manifest that is actually published. QEMU checks its mounted
 * generation independently before issuing its guest-side load. */
static NSSet *imported(void)
{
    NSString *root = nano_resolve_media_dir(NO, NULL);
    if (!root.length) return nil;
    NSString *s = [NSString stringWithContentsOfFile:[root stringByAppendingPathComponent:@"manifest"]
        encoding:NSUTF8StringEncoding error:NULL];
    NSMutableSet *songs = [NSMutableSet set];
    for (NSString *line in [s componentsSeparatedByString:@"\n"]) {
        if (![line hasPrefix:@"file "]) continue;
        NSRange r = [line rangeOfString:@" /iPod_Control/Music/F99/"];
        if (r.location == NSNotFound) continue;
        NSString *path = [line substringFromIndex:NSMaxRange(r)];
        if (path.length < 21 || ![[path substringWithRange:NSMakeRange(16,5)] isEqual:@".m4a\t"]) continue;
        NSScanner *scan = [NSScanner scannerWithString:[path substringToIndex:16]];
        unsigned long long value;
        if ([scan scanHexLongLong:&value] && scan.isAtEnd) [songs addObject:@(value)];
    }
    return songs;
}

@interface NanoSongTransfer : NSObject {
@public
    UIViewController *host;
    MPMusicPlayerController *music;
    MPMediaItem *track;
    NSSet *known;
    uint64_t original, target;
    unsigned position;
    uint64_t queue[NANO7_LINK_SONGS];
    unsigned count, index;
    int repeat;
    BOOL inserted;
    double duration;
}
- (void)takeQueue:(int)left;
- (void)sendMusic:(int)left;
@end

@implementation NanoSongTransfer
- (void)dealloc
{
    [known release]; [host release]; [music release]; [track release];
    [super dealloc];
}

- (BOOL)valid
{
    if (!active(host) || nano_link_film() ||
        (!fakeMusic() && MPMediaLibrary.authorizationStatus != MPMediaLibraryAuthorizationStatusAuthorized)) {
        if (handoffProg) fail(host, nano_link_film() ? NANO_EX_FILM : NANO_EX_FAIL, @"x");
        else finish(host,nil);
        return NO;
    }
    return YES;
}

- (void)verifyGuest:(int)left
{
    if (![self valid]) return;
    int done = nano_link_songs_done();
    unsigned ms = 0;
    uint64_t pid = nano_link_song_at(&ms);
    if (done < 0) {
        fail(host, NANO_EX_FAIL, @"Pixo OS 未能載入歌曲。請確認匯入的曲庫已更新。");
        return;
    }
    if (done && target == pid && nano_link_playing() && fabs((double)ms-position)<2000) {
        if (musicPid(music) == target && musicPlaying(music)) {
            if (fakeMusic()) nano_qemu_fake_music_pause();
            else [music pause];
        }
        finish(host,nil);
    } else if (left) {
        later(^{ [self verifyGuest:left-1]; });
    } else fail(host, NANO_EX_TIMEOUT, @"未能確認 Pixo OS 的播放位置。請檢查兩邊的播放器。");
}

- (void)sendGuest:(int)left
{
    if (![self valid]) return;
    unsigned ms;
    if (musicPid(music) != target || nano_link_song_at(&ms) != original ||
        !nano_handoff_position(musicPos(music), duration, &position)) {
        fail(host, NANO_EX_CHANGED, @"曲目或播放位置已變更，請重新選擇接續播放。");
        return;
    }
    if (nano_link_play_songs(queue,count,index,position,repeat,1)) {
        later(^{ [self verifyGuest:120]; });
    } else if (left) {
        later(^{ [self sendGuest:left-1]; });
    } else fail(host, NANO_EX_BUSY, @"Pixo OS 正忙，請稍後再試。");
}

- (void)takeQueue:(int)left
{
    if (![self valid]) return;
    int n = nano_link_songs(queue,&index,&repeat);
    if (n < 0 && left) { later(^{ [self takeQueue:left-1]; }); return; }
    if (n < 0 || (!n && original) || (n && (index >= (unsigned)n || queue[index] != original))) {
        fail(host, NANO_EX_QUEUE, @"讀不到完整的 Pixo OS 播放佇列，已保留原狀。");
        return;
    }
    count = (unsigned)n;
    // QEMU filters missing IDs, which would silently shorten an old queue.
    for (unsigned i=0;i<count;++i) {
        if (![known containsObject:@(queue[i])]) {
            fail(host, NANO_EX_NOT_IN_LIBRARY, @"原佇列有歌曲已不在目前曲庫。為保留原佇列，未接播。");
            return;
        }
    }
    if (!nano_handoff_insert(queue,&count,&index,NANO7_LINK_SONGS,target)) {
        fail(host, NANO_EX_QUEUE, @"Pixo OS 佇列已滿。");
        return;
    }
    [self sendGuest:20];
}

- (void)verifyMusic:(int)left
{
    if (![self valid]) return;
    if (musicPid(music) != target) {
        fail(host, NANO_EX_CHANGED, @"「音樂」已切換曲目，未再調整位置。");
        return;
    }
    if (musicPlaying(music) &&
        fabs(musicPos(music) - position/1000.0) < 2) {
        finish(host,nil);
    } else if (left) later(^{ [self verifyMusic:left-1]; });
    else fail(host, NANO_EX_TIMEOUT, @"無法確認「音樂」的播放位置，請開啟「音樂」查看。");
}

- (void)sendMusic:(int)left
{
    if (![self valid]) return;
    unsigned ms;
    uint64_t pid = nano_link_song_at(&ms);
    if (target != pid || ms >= duration*1000) {
        fail(host, NANO_EX_CHANGED, @"Pixo OS 的曲目已切換或播放結束。");
        return;
    }
    uint64_t current = musicPid(music);
    if (current != original && current != target) {
        fail(host, NANO_EX_CHANGED, @"「音樂」已切換曲目，請重新選擇接續播放。");
        return;
    }
    if (nano_link_playing()) {
        if (left) later(^{ [self sendMusic:left-1]; });
        else fail(host, NANO_EX_TIMEOUT, @"Pixo OS 尚未暫停，未開始接播。");
        return;
    }
    if (current == target) {
        position = ms;
        nano_audio_release();
        if (fakeMusic()) nano_qemu_fake_music_play(target, position/1000.0);
        else {
            music.currentPlaybackTime = position/1000.0;
            [music play];
        }
        later(^{ [self verifyMusic:30]; });
        return;
    }
    if (fakeMusic()) {
        position = ms;
        nano_audio_release();
        nano_qemu_fake_music_play(target, ms/1000.0);
        later(^{ [self verifyMusic:30]; });
        return;
    }
    if (!inserted) {
        inserted = YES;
        MPMediaItemCollection *collection = [MPMediaItemCollection collectionWithItems:@[track]];
        MPMusicPlayerMediaItemQueueDescriptor *desc = [[[MPMusicPlayerMediaItemQueueDescriptor alloc]
            initWithItemCollection:collection] autorelease];
        desc.startItem = track;
        [desc setStartTime:ms/1000.0 forItem:track];
        [music prependQueueDescriptor:desc];
        {
            // The public setter may start playback. This path is reachable
            // only after the user explicitly selected play in Music.
            later(^{
                if (![self valid]) return;
                unsigned pos;
                uint64_t item = musicPid(music);
                if (nano_link_song_at(&pos) != target || nano_link_playing() ||
                    (item != original && item != target)) {
                    fail(host, NANO_EX_CHANGED, @"曲目已變動。請在「音樂」檢查下一首。");
                    return;
                }
                nano_audio_release();
                if (item != target) music.nowPlayingItem = track;
                later(^{ [self sendMusic:30]; });
            });
            return;
        }
    }
    if (left) later(^{ [self sendMusic:left-1]; });
    else fail(host, NANO_EX_TIMEOUT, @"已送出插播要求，但未確認「音樂」已選到此曲。請查看「接著播放」。");
}
@end

static void transfer(UIViewController *vc, BOOL toMusic)
{
    if (!active(vc) || busy) {
        if (handoffProg) fail(vc, busy ? NANO_EX_BUSY : NANO_EX_FAIL, @"x");
        return;
    }
    busy = YES;
    if (nano_link_film()) { fail(vc, NANO_EX_FILM, @"請先離開影片播放畫面。"); return; }
    NanoSongTransfer *t = [[[NanoSongTransfer alloc] init] autorelease];
    t->host = [vc retain];
    t->music = [MPMusicPlayerController.systemMusicPlayer retain];
    unsigned ms = 0;
    uint64_t guest = nano_link_song_at(&ms);
    MPMediaItem *item = fakeMusic() ? nil : t->music.nowPlayingItem;
    uint64_t hostPid = fakeMusic() ? musicPid(t->music) : item.persistentID;
    t->original = toMusic ? hostPid : guest;
    t->target = toMusic ? guest : hostPid;
    t->track = [(toMusic ? lookup(guest) : item) retain];
    t->known = [imported() retain];
    t->duration = songDuration(t->target, toMusic ? t->track : item);
    if (!t->target) {
        fail(vc, NANO_EX_NO_SONG, toMusic ? @"請先在 iPod 上播放一首歌。" : @"請先在「音樂」播放一首歌。");
        return;
    }
    if (![t->known containsObject:@(t->target)]) {
        fail(vc, NANO_EX_NOT_IN_LIBRARY, @"請先同步音樂曲庫到 Pixo OS，再選擇接續播放。");
        return;
    }
    if (t->duration <= 0) {
        fail(vc, NANO_EX_NOT_IN_LIBRARY, @"「音樂」資料庫裡沒有這首歌，無法接續播放。");
        return;
    }
    if (toMusic) {
        if (!fakeMusic() && item && !item.persistentID) {
            fail(vc, NANO_EX_FAIL, @"無法確認目前的「音樂」佇列。");
            return;
        }
        if (nano_link_playing()) nano_link_pause();
        [t sendMusic:35];
    } else {
        t->repeat = 3;
        nano_link_songs_ask();
        later(^{ [t takeQueue:25]; });
    }
}

void nano_modern_handoff_menu(UIViewController *vc, UIView *anchor)
{
    if (busy || !active(vc)) return;
    if (!fakeMusic() && MPMediaLibrary.authorizationStatus != MPMediaLibraryAuthorizationStatusAuthorized) {
        if (MPMediaLibrary.authorizationStatus == MPMediaLibraryAuthorizationStatusNotDetermined) {
            [MPMediaLibrary requestAuthorization:^(MPMediaLibraryAuthorizationStatus status) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (status == MPMediaLibraryAuthorizationStatusAuthorized)
                        nano_modern_handoff_menu(vc,anchor);
                    else fail(vc, NANO_EX_DENIED, @"尚未取得媒體資料庫權限。");
                });
            }];
        } else fail(vc, NANO_EX_DENIED, @"請在 iOS「設定」允許取用媒體資料庫。");
        return;
    }
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"接續播放"
        message:@"以目前的位置接播已匯入的歌曲。若目的端是另一首歌，會保留佇列並插播。"
        preferredStyle:UIAlertControllerStyleActionSheet];
    for (int i=0; i<2; i++) {
        [a addAction:[UIAlertAction actionWithTitle:i ? @"由「音樂」接播 Pixo OS 歌曲" : @"由 Pixo OS 接播「音樂」歌曲"
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                later(^{ transfer(vc,i != 0); });
            }]];
    }
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    a.popoverPresentationController.sourceView = anchor;
    a.popoverPresentationController.sourceRect = anchor.bounds;
    [vc presentViewController:a animated:YES completion:nil];
}

int nano_handoff_needs_library(void)
{
    return !fakeMusic() &&
        MPMediaLibrary.authorizationStatus != MPMediaLibraryAuthorizationStatusAuthorized;
}

int nano_handoff_direction(void)
{
    if (nano_link_film() || nano_handoff_needs_library()) return NANO_HAND_NONE;
    unsigned ms = 0;
    uint64_t guest = nano_link_song_at(&ms);
    MPMusicPlayerController *music = MPMusicPlayerController.systemMusicPlayer;
    uint64_t hostPid = fakeMusic() ? musicPid(music) : music.nowPlayingItem.persistentID;
    if (!guest && !hostPid) return NANO_HAND_NONE;
    NSSet *known = imported();
    /* Only songs both sides have: files added from Files have no counterpart. */
    BOOL guestHas = guest && [known containsObject:@(guest)] && songDuration(guest, fakeMusic() ? nil : lookup(guest)) > 0;
    BOOL hostHas = hostPid && hostPid != guest && [known containsObject:@(hostPid)];
    if (guestHas && nano_link_playing()) return NANO_HAND_TO_MUSIC;
    if (hostHas) return NANO_HAND_TO_IPOD;
    if (guestHas) return NANO_HAND_TO_MUSIC;
    return NANO_HAND_NONE;
}

int nano_handoff_start(int toMusic)
{
    if (busy) return NANO_EX_BUSY;
    if (!fakeMusic() && MPMediaLibrary.authorizationStatus != MPMediaLibraryAuthorizationStatusAuthorized)
        return NANO_EX_DENIED;
    handoffProg = YES;
    handoffStatus = NANO_HAND_WORK;
    handoffResult = NANO_EX_OK;
    transfer(nil, toMusic ? YES : NO);
    return NANO_EX_OK;
}

int nano_handoff_status(void) { return handoffStatus; }
int nano_handoff_result(void) { return handoffResult; }
