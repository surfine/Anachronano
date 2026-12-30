/* Materialize one user-selected movie in a new, immutable library generation. */
#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#include <math.h>
#include <sqlite3.h>
#include "film.h"
#include "art.h"
#include "nano7_schema.h"

static BOOL videoSQL(sqlite3 *db, const char *sql)
{
    return sql && sqlite3_exec(db,sql,NULL,NULL,NULL)==SQLITE_OK;
}

/* Do not write into the preceding generation, which may back a running VM.
 * No name: take every added video out. */
static BOOL appendMovie(NSString *root, NSString *token, NSString *title, NSString *name)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *gen = [root stringByAppendingPathComponent:[@"gen-" stringByAppendingString:token]];
    NSString *file = name ? [gen stringByAppendingPathComponent:name] : nil;
    unsigned long long bytes = name ? [fm attributesOfItemAtPath:file error:NULL].fileSize : 0;
    double sec = 0;
    AVAssetTrack *audio = nil;
    int channels = 0, rate = 0;
    if (name) {
        Films films = {0};
        BOOL fits = bytes && bytes <= UINT32_MAX && film_fits(&films,file.fileSystemRepresentation) && !films.n;
        free(films.text);
        if (!fits) return NO;
        AVAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:file] options:nil];
        sec = CMTimeGetSeconds(asset.duration);
        if (!isfinite(sec) || sec<0.01 || sec>INT_MAX/1000) return NO;
        audio = [asset tracksWithMediaType:AVMediaTypeAudio].firstObject;
    }
    if (audio) {
        CMAudioFormatDescriptionRef desc = (CMAudioFormatDescriptionRef)audio.formatDescriptions.firstObject;
        const AudioStreamBasicDescription *asbd = desc ? CMAudioFormatDescriptionGetStreamBasicDescription(desc) : NULL;
        if (!asbd || asbd->mFormatID!=kAudioFormatMPEG4AAC ||
            asbd->mChannelsPerFrame>2 || asbd->mSampleRate>48000) return NO;
        channels = asbd->mChannelsPerFrame;
        rate = asbd->mSampleRate;
    }

    NSString *dest = [root stringByAppendingPathComponent:@"manifest"];
    NSString *lib = @"/iPod_Control/iTunes/iTunes Library.itlp";
    NSMutableString *out = [NSMutableString stringWithFormat:@"N7MEDIA1 %@\n",token];
    NSArray *names = @[@"Library.itdb",@"Locations.itdb",@"Dynamic.itdb",@"Extras.itdb",@"Genius.itdb"];
    const char *schemas[] = {schema_library,schema_locations,schema_dynamic,schema_extras,schema_genius};
    NSMutableDictionary *sources = [NSMutableDictionary dictionary];
    @synchronized ([NSFileManager class]) {
        if ([fm fileExistsAtPath:dest]) {
            NSString *old = [NSString stringWithContentsOfFile:dest encoding:NSUTF8StringEncoding error:NULL];
            NSArray *lines = [old componentsSeparatedByString:@"\n"];
            if (![old hasPrefix:@"N7MEDIA1 "]) return NO;
            NSString *previous = [lines[0] substringFromIndex:9];
            if (!previous.length || [previous containsString:@"/"]) return NO;
            NSString *from = [root stringByAppendingPathComponent:[@"gen-" stringByAppendingString:previous]];
            NSUInteger end = [lines indexOfObject:@"end"];
            if (end==NSNotFound || end+2<lines.count || (end+2==lines.count && [lines.lastObject length])) return NO;
            for (NSUInteger i=1;i<end;i++) {
                NSString *line = lines[i];
                NSArray *parts = [line componentsSeparatedByString:@"\t"];
                if ([parts[0] containsString:[@" " stringByAppendingString:lib]]) {
                    if ([line hasPrefix:@"drop "] || [line hasPrefix:@"sign "]) continue;
                    NSString *leaf = [parts[0] lastPathComponent];
                    if (parts.count!=2 || ![names containsObject:leaf] || sources[leaf] ||
                        ![[parts[1] stringByResolvingSymlinksInPath] hasPrefix:
                          [[root stringByResolvingSymlinksInPath] stringByAppendingString:@"/gen-"]]) return NO;
                    sources[leaf]=parts[1];
                } else if (name || ![parts[0] containsString:@" /iPod_Control/Music/F98/"]) [out appendFormat:@"%@\n",line];
            }
            if (sources.count && sources.count!=names.count) return NO;
            if (!name && !sources.count) return NO;
            if (!sources.count && [old containsString:@"/iPod_Control/Music/"]) return NO;
            for (NSString *part in @[@"lists",@"art",@"base",@"memos"]) {
                NSString *source = [from stringByAppendingPathComponent:part];
                if ([fm fileExistsAtPath:source] &&
                    ![fm copyItemAtPath:source toPath:[gen stringByAppendingPathComponent:part] error:NULL]) return NO;
            }
            if (![fm copyItemAtPath:dest toPath:[gen stringByAppendingPathComponent:@"previous-manifest"] error:NULL]) return NO;
        }
        if (!name && !sources.count) return NO;
        [out appendFormat:@"drop %@\n",lib];
        sqlite3 *db = NULL;
        for (unsigned i=0;i<names.count;i++) {
            NSString *target = [gen stringByAppendingPathComponent:names[i]];
            if (sources.count) {
                if (![fm copyItemAtPath:sources[names[i]] toPath:target error:NULL]) return NO;
            } else {
                BOOL ok = sqlite3_open(target.fileSystemRepresentation,&db)==SQLITE_OK &&
                    videoSQL(db,i==1?"pragma page_size=1024":"pragma page_size=4096") &&
                    (i||videoSQL(db,"pragma user_version=26")) && videoSQL(db,schemas[i]);
                if (sqlite3_close(db)!=SQLITE_OK || !ok) return NO;
            }
        }
        if (!sources.count) {
            [out appendString:@"drop /iPod_Control/Music\ndrop /iPod_Control/Artwork\n"];
            NSString *art = [gen stringByAppendingPathComponent:@"ArtworkDB"];
            FILE *fp = fopen(art.fileSystemRepresentation,"wb");
            if (!fp) return NO;
            int status = art_db(fp,0,NULL,NULL);
            if (fclose(fp) || status) return NO;
            [out appendFormat:@"file %llu 0 /iPod_Control/Artwork/ArtworkDB\t%@\n",
                [fm attributesOfItemAtPath:art error:NULL].fileSize,art];
        }
        if (sqlite3_open([gen stringByAppendingPathComponent:names[0]].fileSystemRepresentation,&db)!=SQLITE_OK) {
            sqlite3_close(db); return NO;
        }
        char *sql = sqlite3_mprintf("attach %Q as l; attach %Q as d; begin;",
            [gen stringByAppendingPathComponent:names[1]].fileSystemRepresentation,
            [gen stringByAppendingPathComponent:names[2]].fileSystemRepresentation);
        BOOL ok = videoSQL(db,sql);
        sqlite3_free(sql);
        if (ok && !sources.count) ok=videoSQL(db,
            "insert into version_info values(1,1,117,0,0,1109,1);"
            "insert into db_info(pid,primary_container_pid) values(157777808517414330,8017845573367250220);"
            "insert into container(pid,name,media_kinds,is_hidden) values(8017845573367250220,'iPod',1,1);"
            "insert into d.container_ui values(8017845573367250220,1,0,1,0,0,0);"
            "insert into location_kind_map values(7,'AAC audio file');"
            "insert into l.base_location values(1,'iPod_Control/Music');"
            "insert into track_size_calc values(1,'audio',0),(2,'video',0),(3,'music_video',0);");
        sqlite3_int64 pid = 0;
        arc4random_buf(&pid,sizeof(pid));
        if (pid==0 || pid==-1) ok=NO;
        sql = !name ? sqlite3_mprintf(
            "create temp table mv as select item_pid pid from l.location where location like 'F98/%%';"
            "delete from item where pid in mv;"
            "delete from item_to_container where item_pid in mv;"
            "delete from video_info where item_pid in mv;"
            "delete from avformat_info where item_pid in mv;"
            "delete from d.item_stats where item_pid in mv;"
            "delete from l.location where item_pid in mv;"
            "update track_size_calc set size=0 where pid=2;commit;") : sqlite3_mprintf(
            "create temp table mv as select %lld pid,%Q name,%lld bytes,%d ms,1+coalesce(max(physical_order),0) n from item;"
            "insert into item(pid,media_kind,is_movie,remember_bookmark,exclude_from_shuffle,total_time_ms,"
            "title,sort_title,title_order,physical_order) select pid,2,1,1,1,ms,name,name,n*100,n from mv;"
            "insert into item_to_container(item_pid,container_pid,physical_order) select mv.pid,primary_container_pid,n from mv,db_info;"
            "insert into video_info(item_pid,is_self_contained,is_hd) select pid,1,0 from mv;"
            "insert into avformat_info(item_pid,sub_id,audio_format,bit_rate,channels,sample_rate,duration)"
            "select pid,0,%d,bytes*8/ms,%d,%d,ms*%d/1000 from mv;"
            "insert into d.item_stats(item_pid) select pid from mv;"
            "insert into l.location(item_pid,sub_id,base_location_id,location_type,location,extension,kind_id,file_size)"
            "select pid,0,1,1179208773,%Q,1295275552,7,bytes from mv;"
            "update track_size_calc set size=size+(select bytes from mv) where pid=2;commit;",
            pid,title.UTF8String,(sqlite3_int64)bytes,(int)llround(sec*1000),channels?502:0,channels,rate,rate,
            [@"F98/" stringByAppendingString:name].UTF8String);
        ok=ok&&videoSQL(db,sql);
        sqlite3_free(sql);
        NSMutableData *ids = [NSMutableData data];
        sqlite3_stmt *q = NULL;
        if (ok && sqlite3_prepare_v2(db,"select pid from item order by pid<0,pid",-1,&q,NULL)==SQLITE_OK) {
            int rc;
            while ((rc=sqlite3_step(q))==SQLITE_ROW) {
                int64_t value = sqlite3_column_int64(q,0);
                [ids appendBytes:&value length:8];
            }
            ok = rc==SQLITE_DONE;
        } else ok=NO;
        sqlite3_finalize(q);
        if (sqlite3_close(db)!=SQLITE_OK || !ok ||
            ![ids writeToFile:[gen stringByAppendingPathComponent:@"ids"] atomically:YES]) return NO;
        for (NSString *leaf in names) {
            NSString *dbFile = [gen stringByAppendingPathComponent:leaf];
            unsigned long long size = [fm attributesOfItemAtPath:dbFile error:NULL].fileSize;
            if (!size) return NO;
            [out appendFormat:@"file %llu 0 %@/%@\t%@\n",size,lib,leaf,dbFile];
            if ([leaf isEqual:@"Locations.itdb"]) [out appendFormat:@"sign %@/%@.cbk\t%@\n",lib,leaf,dbFile];
        }
        if (name) [out appendFormat:@"file %llu 0 /iPod_Control/Music/F98/%@\t%@\n",bytes,name,file];
        [out appendString:@"end\n"];
        return [out writeToFile:dest atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    }
}

#import "nano_media_path.h"
#import "../NanoExtras.h"

int nano_extras_video_count(void)
{
    NSString *root = nano_resolve_media_dir(NO, NULL);
    if (!root.length) return 0;
    NSString *text = [NSString stringWithContentsOfFile:[root stringByAppendingPathComponent:@"manifest"]
        encoding:NSUTF8StringEncoding error:NULL];
    if (![text hasPrefix:@"N7MEDIA1 "]) return 0;
    int n = 0;
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        if ([line isEqual:@"end"]) break;
        if (![line hasPrefix:@"file "]) continue;
        NSString *guest = [[line componentsSeparatedByString:@"\t"].firstObject
            componentsSeparatedByString:@" "].lastObject;
        if ([guest hasPrefix:@"/iPod_Control/Music/F98/"]) ++n;
    }
    return n;
}

int nano_extras_videos_remove(void)
{
    @autoreleasepool {
        NSString *root = nano_resolve_media_dir(NO, NULL);
        if (!root.length) return NANO_EX_FAIL;
        NSString *uuid = [NSUUID.UUID.UUIDString stringByReplacingOccurrencesOfString:@"-" withString:@""].lowercaseString;
        NSString *gen = [root stringByAppendingPathComponent:[@"gen-" stringByAppendingString:uuid]];
        NSFileManager *fm = NSFileManager.defaultManager;
        if (![fm createDirectoryAtPath:gen withIntermediateDirectories:YES attributes:nil error:NULL]) return NANO_EX_FAIL;
        if (!appendMovie(root, uuid, nil, nil)) {
            [fm removeItemAtPath:gen error:NULL];
            return NANO_EX_FAIL;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter postNotificationName:@"NanoMediaPublished" object:nil];
        });
        return NANO_EX_OK;
    }
}

static AVAssetExportSession *videoSession;
static NSString *videoGen;
static int videoStatus = NANO_VIDEO_IDLE;
static int videoResult = NANO_EX_OK;
static BOOL videoCancelled;

static void videoFinish(int status, int result)
{
    if (status != NANO_VIDEO_OK && videoGen)
        [NSFileManager.defaultManager removeItemAtPath:videoGen error:NULL];
    [videoSession release];
    videoSession = nil;
    [videoGen release];
    videoGen = nil;
    videoResult = result;
    videoStatus = status;
    if (status == NANO_VIDEO_OK)
        [NSNotificationCenter.defaultCenter postNotificationName:@"NanoMediaPublished" object:nil];
}

static void videoConvert(NSURL *url, NSString *title)
{
    NSString *root = nano_resolve_media_dir(NO, NULL);
    if (!root) { videoFinish(NANO_VIDEO_FAIL, NANO_EX_FAIL); return; }
    [NSFileManager.defaultManager createDirectoryAtPath:root withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *uuid = [NSUUID.UUID.UUIDString stringByReplacingOccurrencesOfString:@"-" withString:@""].lowercaseString;
    NSString *name = [[uuid substringToIndex:16] stringByAppendingString:@".m4v"];
    videoGen = [[root stringByAppendingPathComponent:[@"gen-" stringByAppendingString:uuid]] copy];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *input = [videoGen stringByAppendingPathComponent:[@"input" stringByAppendingPathExtension:url.pathExtension ?: @"mov"]];
    if (!url || ![fm createDirectoryAtPath:videoGen withIntermediateDirectories:YES attributes:nil error:NULL] ||
        ![fm copyItemAtURL:url toURL:[NSURL fileURLWithPath:input] error:NULL]) {
        videoFinish(NANO_VIDEO_FAIL, NANO_EX_FAIL); return;
    }
    AVAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:input] options:nil];
    if (asset.hasProtectedContent || !asset.exportable) { videoFinish(NANO_VIDEO_FAIL, NANO_EX_FAIL); return; }
    videoSession = [[AVAssetExportSession alloc] initWithAsset:asset presetName:AVAssetExportPreset640x480];
    if (!videoSession || ![videoSession.supportedFileTypes containsObject:AVFileTypeAppleM4V]) {
        videoFinish(NANO_VIDEO_FAIL, NANO_EX_FAIL); return;
    }
    AVAssetTrack *vtrack = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
    if (vtrack) {
        CGAffineTransform tx = vtrack.preferredTransform;
        CGRect transformed = CGRectApplyAffineTransform(
            CGRectMake(0, 0, vtrack.naturalSize.width, vtrack.naturalSize.height), tx);
        CGFloat dispW = fabs(transformed.size.width);
        CGFloat dispH = fabs(transformed.size.height);
        if (dispW > 0 && dispH > 0 && dispH > 480.0 && dispH > dispW) {
            CGFloat scale = MIN(640.0 / dispW, 480.0 / dispH);
            int outW = MAX(64, (((int)llround(dispW * scale) + 8) / 16) * 16);
            int outH = MAX(64, (((int)llround(dispH * scale) + 8) / 16) * 16);
            if (outW > 640) outW = 640;
            if (outH > 480) outH = 480;
            AVMutableVideoComposition *vc = [AVMutableVideoComposition videoComposition];
            vc.renderSize = CGSizeMake(outW, outH);
            float fps = vtrack.nominalFrameRate;
            if (!(fps >= 10.0f && fps <= 30.0f)) fps = 30.0f;
            vc.frameDuration = CMTimeMake(1, (int32_t)llroundf(fps));
            AVMutableVideoCompositionInstruction *inst = [AVMutableVideoCompositionInstruction videoCompositionInstruction];
            inst.timeRange = CMTimeRangeMake(kCMTimeZero, asset.duration);
            AVMutableVideoCompositionLayerInstruction *layer =
                [AVMutableVideoCompositionLayerInstruction videoCompositionLayerInstructionWithAssetTrack:vtrack];
            CGAffineTransform shift = CGAffineTransformTranslate(tx, -transformed.origin.x, -transformed.origin.y);
            CGFloat sx = (CGFloat)outW / dispW;
            CGFloat sy = (CGFloat)outH / dispH;
            CGAffineTransform finalTx = CGAffineTransformConcat(shift, CGAffineTransformMakeScale(sx, sy));
            [layer setTransform:finalTx atTime:kCMTimeZero];
            inst.layerInstructions = @[layer];
            vc.instructions = @[inst];
            videoSession.videoComposition = vc;
        }
    }
    videoSession.outputFileType = AVFileTypeAppleM4V;
    videoSession.outputURL = [NSURL fileURLWithPath:[videoGen stringByAppendingPathComponent:name]];
    NSString *rootCopy = [root copy];
    NSString *uuidCopy = [uuid copy];
    NSString *titleCopy = [(title.length ? title : @"Video") copy];
    NSString *nameCopy = [name copy];
    NSString *inputCopy = [input copy];
    [videoSession exportAsynchronouslyWithCompletionHandler:^{
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            @autoreleasepool {
                [fm removeItemAtPath:inputCopy error:NULL];
                BOOL cancelled = videoCancelled || videoSession.status == AVAssetExportSessionStatusCancelled;
                BOOL ok = !cancelled && videoSession.status == AVAssetExportSessionStatusCompleted &&
                    appendMovie(rootCopy, uuidCopy, titleCopy, nameCopy);
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (cancelled) videoFinish(NANO_VIDEO_CANCELLED, NANO_EX_CANCEL);
                    else videoFinish(ok ? NANO_VIDEO_OK : NANO_VIDEO_FAIL, ok ? NANO_EX_OK : NANO_EX_FAIL);
                    [rootCopy release];
                    [uuidCopy release];
                    [titleCopy release];
                    [nameCopy release];
                    [inputCopy release];
                });
            }
        });
    }];
}

int nano_extras_video_start(const char *path, const char *title)
{
    if (videoStatus == NANO_VIDEO_WORK) return NANO_EX_BUSY;
    if (!path) return NANO_EX_FAIL;
    videoCancelled = NO;
    videoStatus = NANO_VIDEO_WORK;
    videoResult = NANO_EX_OK;
    NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:path]];
    NSString *name = title ? [NSString stringWithUTF8String:title] : nil;
    videoConvert(url, name);
    return NANO_EX_OK;
}

float nano_extras_video_progress(void)
{
    return videoSession ? videoSession.progress : (videoStatus == NANO_VIDEO_OK ? 1.f : 0.f);
}

int nano_extras_video_status(void) { return videoStatus; }
int nano_extras_video_result(void) { return videoResult; }

void nano_extras_video_cancel(void)
{
    if (videoStatus != NANO_VIDEO_WORK) return;
    videoCancelled = YES;
    [videoSession cancelExport];
}

#if TARGET_OS_IOS
#import "modern_video.h"
#import <PhotosUI/PhotosUI.h>

@interface NanoVideoPicker : NSObject <PHPickerViewControllerDelegate> {
@public
    UIViewController *host;
    UIAlertController *progress;
    AVAssetExportSession *session;
    NSString *gen;
}
@end
static NanoVideoPicker *videoPicker;

@implementation NanoVideoPicker
- (void)dealloc
{
    [host release]; [progress release]; [session release]; [gen release];
    [super dealloc];
}

- (void)finish:(BOOL)ok
{
    if (!ok && gen) [NSFileManager.defaultManager removeItemAtPath:gen error:NULL];
    dispatch_async(dispatch_get_main_queue(), ^{
        [progress dismissViewControllerAnimated:YES completion:^{
            NSString *message = ok ? @"已加入影片。稍候打開 Videos 即可看到。" :
                @"未能加入影片。請確認影片可在本機播放且仍有足夠空間。原曲庫保持不變。";
            UIAlertController *a=[UIAlertController alertControllerWithTitle:@"加入影片"
                message:message preferredStyle:UIAlertControllerStyleAlert];
            [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
            [host presentViewController:a animated:YES completion:nil];
            /* A host that helps the nano mount it listens for this. */
            if (ok) [NSNotificationCenter.defaultCenter postNotificationName:@"NanoMediaPublished" object:nil];
            [videoPicker autorelease]; videoPicker=nil;
        }];
    });
}

- (void)convert:(NSURL *)url title:(NSString *)title
{
    NSString *root = nano_resolve_media_dir(NO, NULL);
    if (!root) { [self finish:NO]; return; }
    [NSFileManager.defaultManager createDirectoryAtPath:root withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *uuid = [NSUUID.UUID.UUIDString stringByReplacingOccurrencesOfString:@"-" withString:@""].lowercaseString;
    NSString *name = [[uuid substringToIndex:16] stringByAppendingString:@".m4v"];
    gen = [[root stringByAppendingPathComponent:[@"gen-" stringByAppendingString:uuid]] copy];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *input = [gen stringByAppendingPathComponent:[@"input" stringByAppendingPathExtension:url.pathExtension ?: @"mov"]];
    if (!url || ![fm createDirectoryAtPath:gen withIntermediateDirectories:YES attributes:nil error:NULL] ||
        ![fm copyItemAtURL:url toURL:[NSURL fileURLWithPath:input] error:NULL]) { [self finish:NO]; return; }
    AVAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:input] options:nil];
    if (asset.hasProtectedContent || !asset.exportable) { [self finish:NO]; return; }
    session = [[AVAssetExportSession alloc] initWithAsset:asset presetName:AVAssetExportPreset640x480];
    if (!session || ![session.supportedFileTypes containsObject:AVFileTypeAppleM4V]) {
        [self finish:NO]; return;
    }
    /* Portrait videos from iPhone export at 360x640 under 640x480 preset, which
     * exceeds nano 7's 720x576 H.264 height limit (film_fits). Scale any
     * portrait or oversized video track cleanly inside 640x480 (16px aligned). */
    AVAssetTrack *vtrack = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
    if (vtrack) {
        CGAffineTransform tx = vtrack.preferredTransform;
        CGRect transformed = CGRectApplyAffineTransform(
            CGRectMake(0, 0, vtrack.naturalSize.width, vtrack.naturalSize.height), tx);
        CGFloat dispW = fabs(transformed.size.width);
        CGFloat dispH = fabs(transformed.size.height);
        if (dispW > 0 && dispH > 0 && dispH > 480.0 && dispH > dispW) {
            CGFloat scale = MIN(640.0 / dispW, 480.0 / dispH);
            int outW = MAX(64, (((int)llround(dispW * scale) + 8) / 16) * 16);
            int outH = MAX(64, (((int)llround(dispH * scale) + 8) / 16) * 16);
            if (outW > 640) outW = 640;
            if (outH > 480) outH = 480;
            AVMutableVideoComposition *vc = [AVMutableVideoComposition videoComposition];
            vc.renderSize = CGSizeMake(outW, outH);
            float fps = vtrack.nominalFrameRate;
            if (!(fps >= 10.0f && fps <= 30.0f)) fps = 30.0f;
            vc.frameDuration = CMTimeMake(1, (int32_t)llroundf(fps));
            AVMutableVideoCompositionInstruction *inst = [AVMutableVideoCompositionInstruction videoCompositionInstruction];
            inst.timeRange = CMTimeRangeMake(kCMTimeZero, asset.duration);
            AVMutableVideoCompositionLayerInstruction *layer =
                [AVMutableVideoCompositionLayerInstruction videoCompositionLayerInstructionWithAssetTrack:vtrack];
            CGAffineTransform shift = CGAffineTransformTranslate(tx, -transformed.origin.x, -transformed.origin.y);
            CGFloat sx = (CGFloat)outW / dispW;
            CGFloat sy = (CGFloat)outH / dispH;
            CGAffineTransform finalTx = CGAffineTransformConcat(shift, CGAffineTransformMakeScale(sx, sy));
            [layer setTransform:finalTx atTime:kCMTimeZero];
            inst.layerInstructions = @[layer];
            vc.instructions = @[inst];
            session.videoComposition = vc;
        }
    }
    session.outputFileType = AVFileTypeAppleM4V;
    session.outputURL = [NSURL fileURLWithPath:[gen stringByAppendingPathComponent:name]];
    [session exportAsynchronouslyWithCompletionHandler:^{
        @autoreleasepool {
            [fm removeItemAtPath:input error:NULL];
            BOOL ok = session.status==AVAssetExportSessionStatusCompleted && appendMovie(root,uuid,title,name);
            [self finish:ok];
        }
    }];
}

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results
{
    [picker dismissViewControllerAnimated:YES completion:^{
        if (!results.count) { [videoPicker autorelease]; videoPicker=nil; return; }
        NSItemProvider *provider = results.firstObject.itemProvider;
        NSString *title = provider.suggestedName.stringByDeletingPathExtension;
        progress = [[UIAlertController alertControllerWithTitle:@"正在加入影片"
            message:@"轉換為 nano 可播放的 H.264 影片，請保持 App 開啟。"
            preferredStyle:UIAlertControllerStyleAlert] retain];
        [host presentViewController:progress animated:YES completion:^{
            [provider loadFileRepresentationForTypeIdentifier:@"public.movie"
                completionHandler:^(NSURL *url, NSError *error) {
                    [self convert:url title:title.length?title:@"Video"];
                }];
        }];
    }];
}
@end

void nano_modern_video_import(UIViewController *host)
{
    if (!host || videoPicker || host.presentedViewController) return;
    PHPickerConfiguration *config = [[PHPickerConfiguration alloc] init];
    config.filter = PHPickerFilter.videosFilter;
    config.selectionLimit = 1;
    PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:config];
    [config release];
    videoPicker = [[NanoVideoPicker alloc] init];
    videoPicker->host = [host retain];
    picker.delegate = videoPicker;
    picker.modalPresentationStyle = UIModalPresentationFullScreen;
    [host presentViewController:picker animated:YES completion:nil];
    [picker release];
}
#endif
