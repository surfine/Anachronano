// SPDX-License-Identifier: MIT
/* Only the two explicit menu actions can transfer playback. The public
 * system player does not expose a snapshot of Music's queue, so never call
 * setQueue, change shuffle/repeat or walk the queue by skipping tracks. */
#import "modern_handoff.h"
#import "nano_media_path.h"
#import "se_bridge.h"
#import "link.h"
#import "audio.h"
#import <MediaPlayer/MediaPlayer.h>
#include "nano7_link.h"

static BOOL busy;

static void later(void (^block)(void))
{
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100*NSEC_PER_MSEC),
                   dispatch_get_main_queue(),block);
}

static BOOL active(UIViewController *vc)
{
    return vc.viewIfLoaded.window && UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
}

static void finish(UIViewController *vc, NSString *message)
{
    busy = NO;
    if (!message || !active(vc) || vc.presentedViewController) return;
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"接續播放"
        message:message preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [vc presentViewController:a animated:YES completion:nil];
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

/* Check the manifest that is actually published. QEMU checks its mounted
 * generation independently before issuing its guest-side load. */
static NSSet *imported(void)
{
    BOOL six = nano_se_model() == NANO_MODEL_NANO6;
    NSString *root = nano_resolve_media_dir(six, NULL);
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
    if (!active(host) || MPMediaLibrary.authorizationStatus != MPMediaLibraryAuthorizationStatusAuthorized ||
        nano_link_film()) {
        finish(host,nil);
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
        finish(host,@"Pixo OS 未能載入歌曲。請確認匯入的曲庫已更新。");
        return;
    }
    if (done && target == pid && nano_link_playing() && fabs((double)ms-position)<2000) {
        if (music.nowPlayingItem.persistentID == target &&
            music.playbackState == MPMusicPlaybackStatePlaying) [music pause];
        finish(host,nil);
    } else if (left) {
        later(^{ [self verifyGuest:left-1]; });
    } else finish(host,@"未能確認 Pixo OS 的播放位置。請檢查兩邊的播放器。");
}

- (void)sendGuest:(int)left
{
    if (![self valid]) return;
    unsigned ms;
    if (music.nowPlayingItem.persistentID != target || nano_link_song_at(&ms) != original ||
        !nano_handoff_position(music.currentPlaybackTime,track.playbackDuration,&position)) {
        finish(host,@"曲目或播放位置已變更，請重新選擇接續播放。");
        return;
    }
    if (nano_link_play_songs(queue,count,index,position,repeat,1)) {
        later(^{ [self verifyGuest:120]; });
    } else if (left) {
        later(^{ [self sendGuest:left-1]; });
    } else finish(host,@"Pixo OS 正忙，請稍後再試。");
}

- (void)takeQueue:(int)left
{
    if (![self valid]) return;
    int n = nano_link_songs(queue,&index,&repeat);
    if (n < 0 && left) { later(^{ [self takeQueue:left-1]; }); return; }
    if (n < 0 || (!n && original) || (n && (index >= (unsigned)n || queue[index] != original))) {
        finish(host,@"讀不到完整的 Pixo OS 播放佇列，已保留原狀。");
        return;
    }
    count = (unsigned)n;
    // QEMU filters missing IDs, which would silently shorten an old queue.
    for (unsigned i=0;i<count;++i) {
        if (![known containsObject:@(queue[i])]) {
            finish(host,@"原佇列有歌曲已不在目前曲庫。為保留原佇列，未接播。");
            return;
        }
    }
    if (!nano_handoff_insert(queue,&count,&index,NANO7_LINK_SONGS,target)) {
        finish(host,@"Pixo OS 佇列已滿。");
        return;
    }
    [self sendGuest:20];
}

- (void)verifyMusic:(int)left
{
    if (![self valid]) return;
    if (music.nowPlayingItem.persistentID != target) {
        finish(host,@"「音樂」已切換曲目，未再調整位置。");
        return;
    }
    if (music.playbackState == MPMusicPlaybackStatePlaying &&
        fabs(music.currentPlaybackTime - position/1000.0) < 2) {
        finish(host,nil);
    } else if (left) later(^{ [self verifyMusic:left-1]; });
    else finish(host,@"無法確認「音樂」的播放位置，請開啟「音樂」查看。");
}

- (void)sendMusic:(int)left
{
    if (![self valid]) return;
    unsigned ms;
    uint64_t pid = nano_link_song_at(&ms);
    if (target != pid || ms >= track.playbackDuration*1000) {
        finish(host,@"Pixo OS 的曲目已切換或播放結束。");
        return;
    }
    uint64_t current = music.nowPlayingItem.persistentID;
    if (current != original && current != target) {
        finish(host,@"「音樂」已切換曲目，請重新選擇接續播放。");
        return;
    }
    if (nano_link_playing()) {
        if (left) later(^{ [self sendMusic:left-1]; });
        else finish(host,@"Pixo OS 尚未暫停，未開始接播。");
        return;
    }
    if (current == target) {
        position = ms;
        nano_audio_release();
        music.currentPlaybackTime = position/1000.0;
        [music play];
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
                uint64_t item = music.nowPlayingItem.persistentID;
                if (nano_link_song_at(&pos) != target || nano_link_playing() ||
                    (item != original && item != target)) {
                    finish(host,@"曲目已變動。請在「音樂」檢查下一首。");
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
    else finish(host,@"已送出插播要求，但未確認「音樂」已選到此曲。請查看「接著播放」。");
}
@end

static void transfer(UIViewController *vc, BOOL toMusic)
{
    if (!active(vc) || busy) return;
    busy = YES;
    if (nano_link_film()) { finish(vc,@"請先離開影片播放畫面。"); return; }
    NanoSongTransfer *t = [[[NanoSongTransfer alloc] init] autorelease];
    t->host = [vc retain];
    t->music = [MPMusicPlayerController.systemMusicPlayer retain];
    unsigned ms = 0;
    uint64_t guest = nano_link_song_at(&ms);
    MPMediaItem *item = t->music.nowPlayingItem;
    t->original = toMusic ? item.persistentID : guest;
    t->target = toMusic ? guest : item.persistentID;
    t->track = [(toMusic ? lookup(guest) : item) retain];
    t->known = [imported() retain];
    if (!validSong(t->track) || ![t->known containsObject:@(t->target)]) {
        finish(vc,@"請先同步音樂曲庫到 Pixo OS，再選擇接續播放。");
        return;
    }
    if (toMusic) {
        if (item && !item.persistentID) {
            finish(vc,@"無法確認目前的「音樂」佇列。");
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
    if (MPMediaLibrary.authorizationStatus != MPMediaLibraryAuthorizationStatusAuthorized) {
        if (MPMediaLibrary.authorizationStatus == MPMediaLibraryAuthorizationStatusNotDetermined) {
            [MPMediaLibrary requestAuthorization:^(MPMediaLibraryAuthorizationStatus status) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (status == MPMediaLibraryAuthorizationStatusAuthorized)
                        nano_modern_handoff_menu(vc,anchor);
                    else finish(vc,@"尚未取得媒體資料庫權限。");
                });
            }];
        } else finish(vc,@"請在 iOS「設定」允許取用媒體資料庫。");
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
