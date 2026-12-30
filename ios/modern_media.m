// SPDX-License-Identifier: MIT
/* Use the system picker and public export APIs. The five SQLite files use
 * pixosync's nano schema, not the device's private MediaLibrary database. */
#import <Foundation/Foundation.h>
#import <AudioToolbox/AudioToolbox.h>
#include <sqlite3.h>
#include <stdatomic.h>
#include "nano7_schema.h"
#include "art.h"
#include "silent_m4a.h"
#include "nano_audio_check.h"

static BOOL execSQL(sqlite3 *db, const char *sql)
{
    return sqlite3_exec(db, sql, NULL, NULL, NULL) == SQLITE_OK;
}

static BOOL addTrack(sqlite3 *db, NSDictionary *song, NSString *file,
                     NSString *relative, unsigned long long bytes)
{
    AudioFileID audio = NULL;
    if (AudioFileOpenURL((CFURLRef)[NSURL fileURLWithPath:file], kAudioFileReadPermission,
                         0, &audio) != noErr) return NO;
    AudioStreamBasicDescription d = {0};
    UInt32 n = sizeof d;
    OSStatus rc = AudioFileGetProperty(audio,kAudioFilePropertyDataFormat,&n,&d);
    AudioFileClose(audio);
    if (rc || d.mFormatID != kAudioFormatMPEG4AAC || d.mSampleRate <= 0 ||
        d.mSampleRate > 48000 || !d.mChannelsPerFrame || d.mChannelsPerFrame > 2 ||
        !bytes || bytes > UINT32_MAX) return NO;
    sqlite3_stmt *q = NULL;
    if (sqlite3_prepare_v2(db,"insert into tracks values(?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                           -1,&q,NULL) != SQLITE_OK) return NO;
    sqlite3_bind_int64(q,1,[song[@"id"] longLongValue]);
    int i = 2;
    for (NSString *key in @[@"title",@"artist",@"album",@"genre"]) {
        sqlite3_bind_text(q,i++,[song[key] UTF8String],-1,SQLITE_TRANSIENT);
    }
    sqlite3_bind_int64(q,6,[song[@"track"] longLongValue]);
    sqlite3_bind_int64(q,7,[song[@"ms"] longLongValue]);
    sqlite3_bind_int64(q,8,d.mSampleRate);
    sqlite3_bind_int64(q,9,d.mChannelsPerFrame);
    sqlite3_bind_int64(q,10,bytes);
    sqlite3_bind_text(q,11,relative.UTF8String,-1,SQLITE_TRANSIENT);
    sqlite3_bind_int64(q,12,[song[@"rating"] longLongValue] * 20);
    sqlite3_bind_int64(q,13,[song[@"count"] longLongValue]);
    sqlite3_bind_int64(q,14,[song[@"disc"] longLongValue]);
    BOOL ok = sqlite3_step(q) == SQLITE_DONE;
    sqlite3_finalize(q);
    return ok;
}

/* Keep the format and order columns consistent with tools/medialib/pixosync.c. */
static const char populate[] =
    "begin;"
    "create temp table r as select *,"
    "row_number() over(order by pid) phys,"
    "row_number() over(order by title collate nocase,pid) ti,"
    "dense_rank() over(order by artist) ar,"
    "dense_rank() over(order by album,artist) al,"
    "dense_rank() over(order by genre) ge from tracks;"
    "insert into version_info values(1,1,117,0,0,1109,1);"
    "insert into db_info(pid,primary_container_pid) values(157777808517414330,8017845573367250220);"
    "insert into container(pid,distinguished_kind,date_created,date_modified,name,name_order,parent_pid,"
    "media_kinds,workout_template_id,is_hidden,smart_is_folder)"
    "values(8017845573367250220,0,0,0,'iPod',100,0,1,0,1,0);"
    "insert into item_to_container(item_pid,container_pid,physical_order) select pid,8017845573367250220,ti from r;"
    "insert into d.container_ui values(8017845573367250220,1,0,1,0,0,0);"
    "insert into location_kind_map values(7,'AAC audio file');"
    "insert into track_size_calc select 1,'audio',sum(bytes) from r;"
    "insert into track_size_calc values(2,'video',0),(3,'music_video',0);"
    "insert into item(pid,media_kind,is_song,total_time_ms,track_number,disc_number,genre_id,album_pid,"
    "artist_pid,composer_pid,title,artist,album,album_artist,sort_title,sort_artist,sort_album,sort_album_artist,"
    "title_order,artist_order,album_order,genre_order,composer_order,album_artist_order,album_by_artist_order,"
    "series_name_order,track_artist_pid,physical_order)"
    "select pid,1,1,ms,track,disc,ge,al,ar,1,title,artist,album,artist,title,artist,album,artist,"
    "ti*100,ar*100,al*100,ge*100,4294967295,ar*100,al*100,100,ar,phys from r order by phys;"
    "insert into avformat_info(item_pid,sub_id,audio_format,bit_rate,channels,sample_rate,duration)"
    "select pid,0,502,bytes*8/ms,channels,rate,rate*ms/1000 from r;"
    "insert into artist select ar,2,0,0,artist,ar*100,artist,artist='',1,0,1,count(distinct al) from r group by ar;"
    "insert into track_artist select ar,artist,ar*100,artist,1,0,1,artist='',count(distinct al) from r group by ar;"
    "insert into composer values(1,'Unknown Composer',4294967295,'Unknown Composer',1,1);"
    "insert into genre_map select ge,genre,ge*100,genre='',1,count(distinct ar),count(distinct al),0,"
    "count(distinct ar) from r group by ge;"
    "insert into album(pid,kind,artwork_status,artwork_item_pid,artist_pid,user_rating,name,name_order,"
    "all_compilations,season_number,is_unknown,has_songs,sort_order,artist_order,has_any_compilations,"
    "sort_name,artist_count_calc,item_count,min_volume_normalization_energy,has_music_videos,has_movies)"
    "select al,2,0,0,ar,0,album,al*100,0,0,album='',1,al*100,ar*100,0,album,1,count(*),0,0,0 from r group by al;"
    "insert into l.base_location values(1,'iPod_Control/Music');"
    "insert into l.location(item_pid,sub_id,base_location_id,location_type,location,extension,kind_id,"
    "date_created,file_size) select pid,0,1,1179208773,location,1295270176,7,0,bytes from r;"
    "insert into d.item_stats(item_pid,has_been_played,play_count_user,user_rating,user_rating_common,"
    "play_count_user_original) select pid,plays>0,plays,rating,rating,plays from r;"
    "commit;";

/* The photo importer uses the same monitor. Never silently discard a section
 * belonging to an unknown writer, or accept a truncated previous generation. */
static BOOL mergeManifest(NSMutableString *manifest, NSString *old)
{
    NSArray *lines = [old componentsSeparatedByString:@"\n"];
    if (![lines.firstObject hasPrefix:@"N7MEDIA1 "]) return NO;
    BOOL ended = NO;
    for (NSUInteger i=1; i<lines.count; i++) {
        NSString *line = lines[i];
        if ([line isEqual:@"end"] && !ended) { ended = YES; continue; }
        if (ended) {
            if (line.length) return NO;
            continue;
        }
        if ([line isEqual:@"drop /Photos"] || [line isEqual:@"drop /Recordings"]) {
            [manifest appendFormat:@"%@\n",line];
            continue;
        }
        if ([line isEqual:@"drop /iPod_Control/Music"] ||
            [line isEqual:@"drop /iPod_Control/Artwork"] ||
            [line isEqual:@"drop /iPod_Control/iTunes/iTunes Library.itlp"]) continue;
        if (![line hasPrefix:@"file "] && ![line hasPrefix:@"photos "] && ![line hasPrefix:@"sign "]) return NO;
        NSArray *parts = [line componentsSeparatedByString:@"\t"];
        if (parts.count != 2 || ![parts[1] length]) return NO;
        NSString *entry = parts[0];
        NSRange split = [entry rangeOfString:@" /"];
        if (split.location == NSNotFound) return NO;
        NSString *path = [entry substringFromIndex:split.location+1];
        if ([path hasPrefix:@"/Photos/"]) [manifest appendFormat:@"%@\n",line];
        else if (![path hasPrefix:@"/iPod_Control/Music/"] && ![path hasPrefix:@"/iPod_Control/Artwork/"] &&
                 ![path hasPrefix:@"/iPod_Control/iTunes/iTunes Library.itlp/"]) return NO;
    }
    return ended;
}

static BOOL publishLibrary(NSString *root, NSString *uuid, NSArray *tracks,
                           NSArray *playlists, atomic_bool *cancelled)
{
    if (!tracks.count) return NO;
    NSString *gen = [root stringByAppendingPathComponent:[@"gen-" stringByAppendingString:uuid]];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray *names = @[@"Library",@"Locations",@"Dynamic",@"Extras",@"Genius"];
    const char *schemas[] = {schema_library,schema_locations,schema_dynamic,schema_extras,schema_genius};
    NSMutableString *manifest = [NSMutableString stringWithFormat:
        @"N7MEDIA1 %@\ndrop /iPod_Control/Music\ndrop /iPod_Control/Artwork\ndrop /iPod_Control/iTunes/iTunes Library.itlp\n",uuid];
    NSString *itlp = @"/iPod_Control/iTunes/iTunes Library.itlp";
    sqlite3 *db = NULL;
    for (NSUInteger i = 0; i < names.count; i++) {
        NSString *f = [gen stringByAppendingPathComponent:[names[i] stringByAppendingString:@".itdb"]];
        BOOL ok = sqlite3_open(f.fileSystemRepresentation,&db) == SQLITE_OK &&
            execSQL(db,i==1 ? "pragma page_size=1024" : "pragma page_size=4096") &&
            (i || execSQL(db,"pragma user_version=26")) && execSQL(db,schemas[i]);
        if (sqlite3_close(db) != SQLITE_OK || !ok) return NO;
    }
    if (sqlite3_open([gen stringByAppendingPathComponent:@"Library.itdb"].fileSystemRepresentation,&db) != SQLITE_OK) {
        sqlite3_close(db);
        return NO;
    }
    char *attach = sqlite3_mprintf("attach %Q as l; attach %Q as d;",
        [gen stringByAppendingPathComponent:@"Locations.itdb"].fileSystemRepresentation,
        [gen stringByAppendingPathComponent:@"Dynamic.itdb"].fileSystemRepresentation);
    BOOL ok = attach && execSQL(db,attach) &&
        execSQL(db,"create temp table tracks(pid integer primary key,title,artist,album,genre,"
                   "track,ms,rate,channels,bytes,location,rating,plays,disc)");
    sqlite3_free(attach);
    NSMutableData *ids = [NSMutableData data];
    NSMutableString *files = [NSMutableString string];
    NSMutableString *nowPlaying = [NSMutableString string];
    NSMutableString *appleMusicTsv = [NSMutableString string];
    NSMutableSet *validTrackPids = [NSMutableSet set];
    NSArray *sorted = [tracks sortedArrayUsingDescriptors:@[
        [NSSortDescriptor sortDescriptorWithKey:@"id" ascending:YES]]];
    int64_t *artSongs = calloc(sorted.count + 1, sizeof(int64_t));
    int *artSlots = calloc(sorted.count + 1, sizeof(int));
    FILE *ithmb[ART_SIZES] = {0};
    NSMutableDictionary *slotByData = [NSMutableDictionary dictionary];
    int artCount = 0, uniqueArt = 0;
    uint8_t *artBuf = malloc(ART_BYTES);
    if (!artSongs || !artSlots || !artBuf) ok = NO;
    NSString *(^clean)(NSString *) = ^NSString *(NSString *v) {
        return [[(v ?: @"") stringByReplacingOccurrencesOfString:@"\t" withString:@" "]
            stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
    };
    for (NSDictionary *song in sorted) {
        uint64_t pid = [song[@"id"] unsignedLongLongValue];
        [ids appendBytes:&pid length:8];
        [validTrackPids addObject:@(pid)];
        NSString *name = [NSString stringWithFormat:@"%016llX.m4a",(unsigned long long)pid];
        NSString *relative = [@"F99/" stringByAppendingString:name];
        NSString *file = [gen stringByAppendingPathComponent:name];
        BOOL isProxy = [song[@"proxy"] boolValue];
        if (ok && isProxy && ![fm fileExistsAtPath:file]) {
            uint64_t durMs = (uint64_t)MAX(1000LL, [song[@"ms"] longLongValue]);
            if (nano_write_silent_m4a(file.fileSystemRepresentation, durMs) != 0) ok = NO;
        }
        NSDictionary *a = [fm attributesOfItemAtPath:file error:NULL];
        if (!ok || !addTrack(db,song,file,relative,a.fileSize)) { ok = NO; break; }
        [files appendFormat:@"file %llu %lld /iPod_Control/Music/%@\t%@\n",
            a.fileSize,(long long)a.fileModificationDate.timeIntervalSince1970,relative,file];
        [nowPlaying appendFormat:@"%016llx\t%@\t%@\t%@\t%lld\n",
            (unsigned long long)pid, clean(song[@"title"]), clean(song[@"artist"]),
            clean(song[@"album"]), [song[@"ms"] longLongValue]];
        if (isProxy) {
            [appleMusicTsv appendFormat:@"%016llx\t%@\t%lld\t%@\n",
                (unsigned long long)pid, clean(song[@"storeID"]),
                [song[@"ms"] longLongValue], clean(song[@"title"])];
        }

        NSData *cover = [song[@"art"] isKindOfClass:[NSData class]] ? song[@"art"] : nil;
        if (!cover.length) {
            size_t len = 0;
            void *embedded = art_from_m4a(file.fileSystemRepresentation, &len);
            if (embedded && len) cover = [NSData dataWithBytesNoCopy:embedded length:len freeWhenDone:YES];
            else free(embedded);
        }
        if (cover.length) {
            NSNumber *existing = slotByData[cover];
            int slot = existing ? existing.intValue : -1;
            if (slot < 0 && !art_render(cover.bytes, cover.length, artBuf)) {
                BOOL opened = YES;
                for (int s = 0; s < ART_SIZES; s++) {
                    if (!ithmb[s]) {
                        NSString *tf = [gen stringByAppendingPathComponent:
                            [NSString stringWithFormat:@"F%d_1.ithmb", art_size[s].id]];
                        ithmb[s] = fopen(tf.fileSystemRepresentation, "wb");
                        if (!ithmb[s]) opened = NO;
                    }
                }
                if (opened) {
                    const uint8_t *p = artBuf;
                    BOOL wrote = YES;
                    for (int s = 0; s < ART_SIZES; s++) {
                        if (fwrite(p, art_size[s].bytes, 1, ithmb[s]) != 1) wrote = NO;
                        p += art_size[s].bytes;
                    }
                    if (wrote) {
                        slot = uniqueArt++;
                        slotByData[cover] = @(slot);
                    }
                }
            }
            if (slot >= 0) {
                artSongs[artCount] = (int64_t)pid;
                artSlots[artCount] = slot;
                artCount++;
            }
        }
    }
    for (int s = 0; s < ART_SIZES; s++) {
        if (ithmb[s] && fclose(ithmb[s])) ok = NO;
    }
    free(artBuf);
    ok = ok && execSQL(db,populate);
    if (ok && artCount > 0) {
        sqlite3_stmt *u = NULL;
        ok = execSQL(db, "begin;") &&
            sqlite3_prepare_v2(db, "update item set artwork_status=1, artwork_cache_id=?2 where pid=?1",
                               -1, &u, NULL) == SQLITE_OK;
        for (int i = 0; ok && i < artCount; i++) {
            sqlite3_reset(u);
            sqlite3_bind_int64(u, 1, artSongs[i]);
            sqlite3_bind_int(u, 2, ART_FIRST + i);
            if (sqlite3_step(u) != SQLITE_DONE) ok = NO;
        }
        sqlite3_finalize(u);
        ok = ok && execSQL(db,
            "create temp table af as select album_pid, pid from item where artwork_status=1"
            "  order by disc_number desc, track_number desc, pid;"
            "create temp table ag as select album_pid, max(rowid) r from af group by album_pid;"
            "update album set artwork_item_pid=coalesce((select af.pid from ag join af"
            "  on af.rowid=ag.r where ag.album_pid=album.pid),0);"
            "update artist set artwork_album_pid=coalesce((select pid from album b"
            "  where b.artist_pid=artist.pid and artwork_item_pid<>0"
            "  order by b.sort_order limit 1),0);"
            "commit;");
    }
    if (ok && playlists.count > 0) {
        sqlite3_stmt *sc = NULL, *su = NULL, *si = NULL;
        ok = execSQL(db, "begin;") &&
            sqlite3_prepare_v2(db,
                "insert or ignore into container(pid,distinguished_kind,date_created,date_modified,"
                "name,name_order,parent_pid,media_kinds,workout_template_id,is_hidden,smart_is_folder)"
                " values(?1,0,0,0,?2,?3,0,1,0,0,0)", -1, &sc, NULL) == SQLITE_OK &&
            sqlite3_prepare_v2(db, "insert or ignore into d.container_ui values(?1,1,0,1,0,0,0)",
                               -1, &su, NULL) == SQLITE_OK &&
            sqlite3_prepare_v2(db, "insert into item_to_container(item_pid,container_pid,physical_order) values(?1,?2,?3)",
                               -1, &si, NULL) == SQLITE_OK;
        int plOrder = 2;
        for (NSDictionary *pl in playlists) {
            if (!ok) break;
            int64_t plPid = [pl[@"id"] longLongValue];
            NSString *plName = [pl[@"name"] isKindOfClass:[NSString class]] ? pl[@"name"] : @"";
            NSArray *plTracks = [pl[@"tracks"] isKindOfClass:[NSArray class]] ? pl[@"tracks"] : nil;
            if (!plPid || plPid == 8017845573367250220LL || !plName.length || !plTracks.count) continue;
            NSMutableArray *kept = [NSMutableArray array];
            for (NSNumber *tp in plTracks) {
                if ([validTrackPids containsObject:tp]) [kept addObject:tp];
            }
            if (!kept.count) continue;
            sqlite3_reset(sc);
            sqlite3_bind_int64(sc, 1, plPid);
            sqlite3_bind_text(sc, 2, plName.UTF8String, -1, SQLITE_TRANSIENT);
            sqlite3_bind_int(sc, 3, 100 * plOrder++);
            if (sqlite3_step(sc) != SQLITE_DONE) { ok = NO; break; }
            sqlite3_reset(su);
            sqlite3_bind_int64(su, 1, plPid);
            if (sqlite3_step(su) != SQLITE_DONE) { ok = NO; break; }
            int pos = 1;
            for (NSNumber *tp in kept) {
                sqlite3_reset(si);
                sqlite3_bind_int64(si, 1, tp.longLongValue);
                sqlite3_bind_int64(si, 2, plPid);
                sqlite3_bind_int(si, 3, pos++);
                if (sqlite3_step(si) != SQLITE_DONE) { ok = NO; break; }
            }
        }
        sqlite3_finalize(sc);
        sqlite3_finalize(su);
        sqlite3_finalize(si);
        ok = ok && execSQL(db, "commit;");
    }
    if (sqlite3_close(db) != SQLITE_OK || !ok) {
        free(artSongs); free(artSlots);
        return NO;
    }
    if (![ids writeToFile:[gen stringByAppendingPathComponent:@"ids"] atomically:YES]) {
        free(artSongs); free(artSlots);
        return NO;
    }
    NSString *art = [gen stringByAppendingPathComponent:@"ArtworkDB"];
    FILE *fp = fopen(art.fileSystemRepresentation,"wb");
    if (!fp) { free(artSongs); free(artSlots); return NO; }
    int rc = art_db(fp, artCount, artCount ? artSongs : NULL, artCount ? artSlots : NULL);
    free(artSongs); free(artSlots);
    if (fclose(fp) || rc) return NO;
    for (NSString *stem in names) {
        NSString *name = [stem stringByAppendingString:@".itdb"];
        NSString *file = [gen stringByAppendingPathComponent:name];
        unsigned long long size = [fm attributesOfItemAtPath:file error:NULL].fileSize;
        if (!size) return NO;
        [manifest appendFormat:@"file %llu 0 %@/%@\t%@\n",size,itlp,name,file];
        if ([stem isEqual:@"Locations"])
            [manifest appendFormat:@"sign %@/%@.cbk\t%@\n",itlp,name,file];
    }
    [manifest appendFormat:@"file %llu 0 /iPod_Control/Artwork/ArtworkDB\t%@\n",
        [fm attributesOfItemAtPath:art error:NULL].fileSize,art];
    for (int s = 0; s < ART_SIZES && uniqueArt > 0; s++) {
        NSString *name = [NSString stringWithFormat:@"F%d_1.ithmb", art_size[s].id];
        NSString *file = [gen stringByAppendingPathComponent:name];
        unsigned long long size = [fm attributesOfItemAtPath:file error:NULL].fileSize;
        if (!size) return NO;
        [manifest appendFormat:@"file %llu 0 /iPod_Control/Artwork/%@\t%@\n", size, name, file];
    }
    [manifest appendString:files];
    NSString *dest = [root stringByAppendingPathComponent:@"manifest"];
    @synchronized ([NSFileManager class]) {
        if ([fm fileExistsAtPath:dest]) {
            NSString *old = [NSString stringWithContentsOfFile:dest encoding:NSUTF8StringEncoding error:NULL];
            if (!old || !mergeManifest(manifest,old) ||
                ![fm copyItemAtPath:dest toPath:[gen stringByAppendingPathComponent:@"previous-manifest"] error:NULL]) return NO;
        }
        [manifest appendString:@"end\n"];
        if (cancelled && atomic_load(cancelled)) return NO;
        BOOL wrote = [manifest writeToFile:dest atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        if (wrote) {
            [nowPlaying writeToFile:[root stringByAppendingPathComponent:@"nowplaying.tsv"]
                         atomically:YES encoding:NSUTF8StringEncoding error:NULL];
            NSString *amPath = [root stringByAppendingPathComponent:@"applemusic.tsv"];
            if (appleMusicTsv.length) {
                [appleMusicTsv writeToFile:amPath atomically:YES encoding:NSUTF8StringEncoding error:NULL];
            } else {
                [fm removeItemAtPath:amPath error:NULL];
            }
        }
        return wrote;
    }
}

static BOOL publish(NSString *root, NSString *uuid, NSArray *tracks, atomic_bool *cancelled)
{
    return publishLibrary(root, uuid, tracks, nil, cancelled);
}

#if TARGET_OS_IOS
#import "modern_media.h"
#import "se_bridge.h"
#import "nano6_disk.h"
#import "nano_media_path.h"
#import "modern_applemusic.h"
#import <MediaPlayer/MediaPlayer.h>
#import <AVFoundation/AVFoundation.h>
#import <stdatomic.h>

enum { SYNC_PICK_LOCAL = 0, SYNC_APPLE_MUSIC_PROXY = 1, SYNC_HYBRID = 2, SYNC_ALL_LOCAL = 3 };

@interface NanoMusicImport : NSObject <MPMediaPickerControllerDelegate> {
    UIViewController *_host;
    UIAlertController *_progress;
    AVAssetExportSession *_session;
    atomic_bool _cancelled;
    int _mode;
}
@end

static NanoMusicImport *importer;

@implementation NanoMusicImport
- (void)dealloc
{
    [_host release];
    [_progress release];
    [_session release];
    [super dealloc];
}

- (void)finish:(NSString *)message
{
    if (nano_se_model() != NANO_MODEL_NANO6) nano_modern_am_reload();
    if (message) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Apple Music／曲庫同步"
            message:message preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [_host presentViewController:alert animated:YES completion:nil];
    }
    [_progress release];
    _progress = nil;
    [importer autorelease];
    importer = nil;
}

- (void)mediaPickerDidCancel:(MPMediaPickerController *)picker
{
    [picker dismissViewControllerAnimated:YES completion:^{ [self finish:nil]; }];
}

- (void)runWithItems:(NSArray *)songs playlists:(NSArray *)playlists
{
    _progress = [[UIAlertController alertControllerWithTitle:@"正在同步曲庫" message:@"準備中…"
        preferredStyle:UIAlertControllerStyleAlert] retain];
    [_progress addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel
        handler:^(UIAlertAction *a) {
            atomic_store(&_cancelled,true);
            @synchronized (self) { [_session cancelExport]; }
        }]];
    [_host presentViewController:_progress animated:YES completion:^{
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0), ^{
            @autoreleasepool {
                NSString *result = [self copyItems:songs playlists:playlists];
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (_progress.presentingViewController) {
                        [_progress dismissViewControllerAnimated:YES completion:^{ [self finish:result]; }];
                    } else [self finish:result];
                });
            }
        });
    }];
}

- (void)beginMode:(int)mode
{
    _mode = mode;
    if (MPMediaLibrary.authorizationStatus != MPMediaLibraryAuthorizationStatusAuthorized) {
        [self finish:@"未取得音樂權限。可在「設定」中允許存取媒體與 Apple Music。"];
        return;
    }
    if (mode == SYNC_PICK_LOCAL) {
        MPMediaPickerController *picker = [[MPMediaPickerController alloc] initWithMediaTypes:MPMediaTypeMusic];
        picker.delegate = self;
        picker.allowsPickingMultipleItems = YES;
        picker.showsCloudItems = NO;
        picker.showsItemsWithProtectedAssets = NO;
        picker.prompt = @"選擇要放在 nano 的本機歌曲";
        picker.modalPresentationStyle = UIModalPresentationFullScreen;
        [_host presentViewController:picker animated:YES completion:nil];
        [picker release];
        return;
    }
    /* Read full Apple Music + local library and playlists off the main thread. */
    [self runWithItems:nil playlists:nil];
}

- (void)start:(UIViewController *)host
{
    atomic_init(&_cancelled,false);
    _host = [host retain];
    void (^pickMode)(int) = ^(int mode) {
        [MPMediaLibrary requestAuthorization:^(MPMediaLibraryAuthorizationStatus status) {
            dispatch_async(dispatch_get_main_queue(), ^{ [self beginMode:mode]; });
        }];
    };
    if (nano_se_model() == NANO_MODEL_NANO6) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"同步本機音樂至 nano 6"
            message:@"匯出已下載且未受 DRM 保護的歌曲，同步完成會自動重新載入 nano 6 生效。"
            preferredStyle:UIAlertControllerStyleActionSheet];
        [alert addAction:[UIAlertAction actionWithTitle:@"從本機音樂重建資料庫"
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *a){ pickMode(SYNC_ALL_LOCAL); }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"自選本機無保護歌曲"
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *a){ pickMode(SYNC_PICK_LOCAL); }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel
            handler:^(UIAlertAction *a){ [self finish:nil]; }]];
        alert.popoverPresentationController.sourceView = host.view;
        alert.popoverPresentationController.sourceRect = CGRectMake(host.view.bounds.size.width/2, host.view.bounds.size.height/2, 1, 1);
        [host presentViewController:alert animated:YES completion:nil];
        return;
    }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"同步 Apple Music／音樂曲庫"
        message:@"Apple Music 串流／受保護歌曲會在 Pixo OS 顯示完整曲庫、專輯封面與播放列表，點播時由 iOS「音樂」即時接手播放（保留無損、空間音訊與播放紀錄），並雙向同步狀態。"
        preferredStyle:UIAlertControllerStyleActionSheet];
    [alert addAction:[UIAlertAction actionWithTitle:@"極速同步全部 Apple Music 曲庫（由 iOS 音樂代播）"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *a){ pickMode(SYNC_APPLE_MUSIC_PROXY); }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"混合同步（本機無保護歌內建＋Apple Music 代播）"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *a){ pickMode(SYNC_HYBRID); }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"自選本機無保護歌曲匯入"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *a){ pickMode(SYNC_PICK_LOCAL); }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel
        handler:^(UIAlertAction *a){ [self finish:nil]; }]];
    alert.popoverPresentationController.sourceView = host.view;
    alert.popoverPresentationController.sourceRect = CGRectMake(host.view.bounds.size.width/2, host.view.bounds.size.height/2, 1, 1);
    [host presentViewController:alert animated:YES completion:nil];
}

- (BOOL)exportItem:(MPMediaItem *)item file:(NSString *)file
{
    if (item.hasProtectedAsset || item.isCloudItem || !item.assetURL || !item.persistentID ||
        item.persistentID == UINT64_MAX || !(item.playbackDuration > 0)) return NO;
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:item.assetURL options:nil];
    if (asset.hasProtectedContent || !asset.exportable) return NO;
    AVAssetExportSession *session = [[AVAssetExportSession alloc] initWithAsset:asset
        presetName:AVAssetExportPresetAppleM4A];
    if (!session) return NO;
    session.outputURL = [NSURL fileURLWithPath:file];
    session.outputFileType = AVFileTypeAppleM4A;
    dispatch_semaphore_t finished = dispatch_semaphore_create(0);
    @synchronized (self) {
        if (!atomic_load(&_cancelled)) {
            _session = [session retain];
            [session exportAsynchronouslyWithCompletionHandler:^{ dispatch_semaphore_signal(finished); }];
        } else {
            dispatch_release(finished);
            [session release];
            return NO;
        }
    }
    dispatch_semaphore_wait(finished, DISPATCH_TIME_FOREVER);
    dispatch_release(finished);
    BOOL ok = session.status == AVAssetExportSessionStatusCompleted;
    @synchronized (self) { [_session release]; _session = nil; }
    [session release];
    return ok;
}

- (NSString *)copyItems:(NSArray *)pickedItems playlists:(NSArray *)pickedPlaylists
{
    BOOL six = nano_se_model() == NANO_MODEL_NANO6;
    BOOL isExternal = NO;
    NSString *root = nano_resolve_media_dir(six, &isExternal);
    if (!root || isExternal)
        return @"已使用外部媒體資料夾（media-dir.txt），為保留原曲庫，未同步歌曲。";
    [NSFileManager.defaultManager createDirectoryAtPath:root withIntermediateDirectories:YES attributes:nil error:NULL];

    NSArray *items = pickedItems;
    NSMutableArray *playlists = [NSMutableArray array];
    if (!items) {
        MPMediaQuery *sq = [MPMediaQuery songsQuery];
        items = sq.items ?: @[];
        MPMediaQuery *pq = [MPMediaQuery playlistsQuery];
        for (MPMediaPlaylist *pl in pq.collections) {
            if (!pl.persistentID || !pl.name.length || !pl.items.count) continue;
            NSMutableArray *pids = [NSMutableArray arrayWithCapacity:pl.items.count];
            for (MPMediaItem *it in pl.items) {
                if (it.persistentID && it.persistentID != UINT64_MAX) [pids addObject:@(it.persistentID)];
            }
            if (pids.count) [playlists addObject:@{@"id": @(pl.persistentID), @"name": pl.name, @"tracks": pids}];
        }
    } else if (pickedPlaylists.count) {
        [playlists addObjectsFromArray:pickedPlaylists];
    }
    if (!items.count) return @"iOS 音樂資料庫目前沒有歌曲。";

    NSString *uuid = [NSUUID.UUID.UUIDString stringByReplacingOccurrencesOfString:@"-" withString:@""].lowercaseString;
    NSString *gen = [root stringByAppendingPathComponent:[@"gen-" stringByAppendingString:uuid]];
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm createDirectoryAtPath:gen withIntermediateDirectories:YES attributes:nil error:NULL])
        return @"無法建立曲庫資料夾。";

    NSMutableArray *tracks = [NSMutableArray array];
    NSMutableSet *known = [NSMutableSet set];
    NSMutableDictionary *albumArtCache = [NSMutableDictionary dictionary];
    NSUInteger i = 0, proxyCount = 0, localCount = 0;
    for (MPMediaItem *item in items) {
        @autoreleasepool {
            if (atomic_load(&_cancelled)) break;
            NSUInteger index = ++i;
            if (index == 1 || index == items.count || index % 10 == 0 || _mode != SYNC_APPLE_MUSIC_PROXY) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    _progress.message = [NSString stringWithFormat:@"%lu / %lu",(unsigned long)index,(unsigned long)items.count];
                });
            }
            if (!item.persistentID || item.persistentID == UINT64_MAX || !(item.playbackDuration > 0)) continue;
            NSNumber *pid = @(item.persistentID);
            if ([known containsObject:pid]) continue;

            BOOL canLocal = !item.hasProtectedAsset && !item.isCloudItem && item.assetURL != nil;
            BOOL useProxy = (_mode == SYNC_APPLE_MUSIC_PROXY) || (_mode == SYNC_HYBRID && !canLocal);
            if ((_mode == SYNC_PICK_LOCAL || _mode == SYNC_ALL_LOCAL) && !canLocal) continue;

            unsigned long long freeSpace = [[fm attributesOfFileSystemForPath:root error:NULL][NSFileSystemFreeSize] unsignedLongLongValue];
            unsigned long long need = useProxy ? (64ULL * 1024 * 1024) : (128ULL * 1024 * 1024 + (unsigned long long)(item.playbackDuration * 48000));
            if (freeSpace < need) {
                [fm removeItemAtPath:gen error:NULL];
                return @"剩餘空間不足，原曲庫保持不變。";
            }

            NSString *file = [gen stringByAppendingPathComponent:[NSString stringWithFormat:
                @"%016llX.m4a",pid.unsignedLongLongValue]];
            if (useProxy) {
                if (nano_write_silent_m4a(file.fileSystemRepresentation, (uint64_t)llround(1000 * item.playbackDuration)) != 0) {
                    [fm removeItemAtPath:file error:NULL];
                    continue;
                }
                proxyCount++;
            } else {
                if (![self exportItem:item file:file] || !nano_audio_check(file.fileSystemRepresentation, true)) {
                    [fm removeItemAtPath:file error:NULL];
                    if (_mode == SYNC_HYBRID) {
                        if (nano_write_silent_m4a(file.fileSystemRepresentation, (uint64_t)llround(1000 * item.playbackDuration)) != 0) {
                            [fm removeItemAtPath:file error:NULL];
                            continue;
                        }
                        useProxy = YES;
                        proxyCount++;
                    } else {
                        continue;
                    }
                } else {
                    localCount++;
                }
            }

            [known addObject:pid];
            NSMutableDictionary *entry = [NSMutableDictionary dictionaryWithDictionary:
                @{@"id":pid, @"title":item.title ?: @"", @"artist":item.artist ?: @"",
                  @"album":item.albumTitle ?: @"", @"track":@(item.albumTrackNumber), @"genre":item.genre ?: @"",
                  @"ms":@(MAX(1000LL, llround(1000*item.playbackDuration))), @"rating":@(item.rating), @"count":@(item.playCount),
                  @"disc":@(MAX(1,item.discNumber)), @"proxy":@(useProxy),
                  @"storeID":item.playbackStoreID ?: @""}];
            NSNumber *albumKey = item.albumPersistentID ? @(item.albumPersistentID) : pid;
            id cached = albumArtCache[albumKey];
            if (!cached) {
                UIImage *img = [item.artwork imageWithSize:CGSizeMake(240, 240)];
                NSData *cover = img ? UIImageJPEGRepresentation(img, 0.85) : nil;
                cached = cover.length ? (id)cover : (id)NSNull.null;
                albumArtCache[albumKey] = cached;
            }
            if (cached != NSNull.null) entry[@"art"] = cached;
            [tracks addObject:entry];
        }
    }
    if (!tracks.count || atomic_load(&_cancelled) || !publishLibrary(root, uuid, tracks, playlists, &_cancelled)) {
        [fm removeItemAtPath:gen error:NULL];
        return atomic_load(&_cancelled) ? nil : @"無法同步曲庫，原曲庫保持不變。";
    }
    if (six) {
        NSString *err = n6ImportLibrary(root, gen);
        if (err) return err;
        BOOL reloaded = nano_se_reload_nano6_disk([root stringByDeletingLastPathComponent]) != 0;
        return reloaded
            ? [NSString stringWithFormat:@"已匯入 %lu 首本機歌曲，nano 6 正在重新開機載入。", (unsigned long)tracks.count]
            : [NSString stringWithFormat:@"已匯入 %lu 首本機歌曲並建立曲庫。", (unsigned long)tracks.count];
    }
    return [NSString stringWithFormat:@"已同步 %lu 首（Apple Music 代播 %lu、本機內建 %lu）、%lu 個播放列表。請稍候開啟 nano 的 Music。",
            (unsigned long)tracks.count, (unsigned long)proxyCount, (unsigned long)localCount, (unsigned long)playlists.count];
}

- (void)mediaPicker:(MPMediaPickerController *)picker didPickMediaItems:(MPMediaItemCollection *)selection
{
    NSArray *songs = selection.items;
    [picker dismissViewControllerAnimated:YES completion:^{
        [self runWithItems:songs playlists:nil];
    }];
}
@end

void nano_modern_media_import(UIViewController *host)
{
    if (!host || importer || host.presentedViewController) return;
    importer = [[NanoMusicImport alloc] init];
    [importer start:host];
}
#endif
