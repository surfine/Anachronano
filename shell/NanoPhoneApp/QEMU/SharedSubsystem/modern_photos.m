/* PHPicker grants access only to selected files, for the duration of the
 * provider callback. Keep only the two RGB565 representations used by Pixo.
 * Full frames are real files: the iOS 5 on-demand helper cannot be spawned. */
#import <Foundation/Foundation.h>
#include "photo.h"
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define PICK_LIMIT 64

@interface NanoPhotoBatch : NSObject {
    NSString *root, *uuid, *gen;
    Photo photos[PICK_LIMIT];
    int count;
    FILE *large, *small;
    BOOL published;
}
- (id)initAt:(NSString *)dir;
- (BOOL)add:(NSURL *)url;
- (BOOL)publish;
@end

@implementation NanoPhotoBatch
- (id)initAt:(NSString *)dir
{
    if (!(self = [super init])) return nil;
    root = [dir copy];
    uuid = [[[NSUUID.UUID.UUIDString stringByReplacingOccurrencesOfString:@"-" withString:@""] lowercaseString] copy];
    gen = [[root stringByAppendingPathComponent:[@"gen-" stringByAppendingString:uuid]] copy];
    if (![NSFileManager.defaultManager createDirectoryAtPath:gen withIntermediateDirectories:NO
        attributes:nil error:NULL]) {
        [gen release];
        gen = nil;
        [self release];
        return nil;
    }
    large = fopen([gen stringByAppendingPathComponent:@"F1007_1.ithmb"].fileSystemRepresentation, "wb");
    small = fopen([gen stringByAppendingPathComponent:@"F1005_1.ithmb"].fileSystemRepresentation, "wb");
    if (!large || !small) {
        [self release];
        return nil;
    }
    return self;
}

- (void)dealloc
{
    if (large) fclose(large);
    if (small) fclose(small);
    if (!published && gen) [NSFileManager.defaultManager removeItemAtPath:gen error:NULL];
    [gen release];
    [uuid release];
    [root release];
    [super dealloc];
}

- (BOOL)add:(NSURL *)url
{
    if (!url.isFileURL || !large || !small || count >= PICK_LIMIT) return NO;
    uint8_t thumb[PHOTO_SMALL];
    Photo *p = &photos[count];
    p->slot = count;
    p->date = time(NULL);
    const char *path = url.fileSystemRepresentation;
    if (photo_render(path, &p->w, &p->h, thumb)) return NO;
    uint8_t *frame = calloc(1, PHOTO_STEP);
    if (!frame) return NO;
    BOOL ok = !photo_frame(path, p->w, p->h, frame) &&
        fwrite(frame, PHOTO_STEP, 1, large) == 1 && fwrite(thumb, PHOTO_SMALL, 1, small) == 1;
    free(frame);
    if (ok) ++count;
    return ok;
}

- (BOOL)publish
{
    if (!count || !small || !large) return NO;
    int bad = fclose(small);
    bad |= fclose(large);
    small = large = NULL;
    if (bad) return NO;
    FILE *db = fopen([gen stringByAppendingPathComponent:@"Photo Database"].fileSystemRepresentation, "wb");
    if (!db) return NO;
    int rc = photo_db(db, count, photos, 0, NULL);
    if (fclose(db) || rc) return NO;

    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *dest = [root stringByAppendingPathComponent:@"manifest"];
    @synchronized([NSFileManager class]) {
        NSMutableString *m = [NSMutableString stringWithFormat:@"N7MEDIA1 %@\n", uuid];
        NSString *tail = @"end\n";
        if ([fm fileExistsAtPath:dest]) {
            NSString *old = [NSString stringWithContentsOfFile:dest encoding:NSUTF8StringEncoding error:NULL];
            NSArray *lines = [old componentsSeparatedByString:@"\n"];
            if (![old hasPrefix:@"N7MEDIA1 "]) return NO;
            NSUInteger end = [lines indexOfObject:@"end"];
            if (end == NSNotFound) return NO;
            tail = [[lines subarrayWithRange:NSMakeRange(end, lines.count-end)] componentsJoinedByString:@"\n"];
            NSString *prev = [lines[0] substringFromIndex:9];
            if (!prev.length || [prev containsString:@"/"]) return NO;
            NSString *from = [root stringByAppendingPathComponent:[@"gen-" stringByAppendingString:prev]];
            /* song_known() and the playlist bridge use the new generation
             * even when all music file paths still point at the old one. */
            for (NSString *name in @[@"ids", @"lists", @"memos", @"base", @"art"]) {
                NSString *src = [from stringByAppendingPathComponent:name];
                if ([fm fileExistsAtPath:src] &&
                    ![fm copyItemAtPath:src toPath:[gen stringByAppendingPathComponent:name] error:NULL]) return NO;
            }
            if (![fm copyItemAtPath:dest toPath:[gen stringByAppendingPathComponent:@"previous-manifest"] error:NULL])
                return NO;
            for (NSUInteger i = 1; i < end; ++i) {
                NSString *line = lines[i];
                NSString *guest = [line componentsSeparatedByString:@"\t"].firstObject;
                if ([line isEqual:@"drop /Photos"] || [guest containsString:@" /Photos/"]) continue;
                [m appendFormat:@"%@\n", line];
            }
        }
        [m appendString:@"drop /Photos\n"];
        for (NSString *name in @[@"Photo Database", @"F1005_1.ithmb", @"F1007_1.ithmb"]) {
            NSString *file = [gen stringByAppendingPathComponent:name];
            unsigned long long bytes = [fm attributesOfItemAtPath:file error:NULL].fileSize;
            if (!bytes) return NO;
            [m appendFormat:@"file %llu 0 /Photos/%@%@\t%@\n", bytes,
                [name hasSuffix:@".ithmb"] ? @"Thumbs/" : @"", name, file];
        }
        [m appendString:tail];
        published = [m writeToFile:dest atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        return published;
    }
}
@end

#import "nano_media_path.h"
#import "../NanoExtras.h"

static NanoPhotoBatch *photoBatch;

static NSString *photoRoot(void)
{
    return nano_resolve_media_dir(NO, NULL);
}

int nano_extras_photo_count(void)
{
    NSString *root = photoRoot();
    if (!root.length) return 0;
    NSString *text = [NSString stringWithContentsOfFile:[root stringByAppendingPathComponent:@"manifest"]
        encoding:NSUTF8StringEncoding error:NULL];
    if (![text hasPrefix:@"N7MEDIA1 "]) return 0;
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        if ([line isEqual:@"end"]) break;
        if (![line hasPrefix:@"file "]) continue;
        NSArray *parts = [line componentsSeparatedByString:@"\t"];
        NSString *guest = [parts[0] componentsSeparatedByString:@" "].lastObject;
        if (![guest isEqual:@"/Photos/Thumbs/F1005_1.ithmb"]) continue;
        NSArray *bits = [parts[0] componentsSeparatedByString:@" "];
        if (bits.count < 2) return 0;
        unsigned long long bytes = strtoull([bits[1] UTF8String], NULL, 10);
        return (int)(bytes / PHOTO_SMALL);
    }
    return 0;
}

int nano_extras_photos_begin(void)
{
    nano_extras_photos_cancel();
    photo_for_six(0);
    NSString *root = photoRoot();
    if (!root) return NANO_EX_FAIL;
    [NSFileManager.defaultManager createDirectoryAtPath:root withIntermediateDirectories:YES attributes:nil error:NULL];
    photoBatch = [[NanoPhotoBatch alloc] initAt:root];
    return photoBatch ? NANO_EX_OK : NANO_EX_FAIL;
}

int nano_extras_photos_add(const char *path)
{
    if (!photoBatch || !path) return NANO_EX_FAIL;
    return [photoBatch add:[NSURL fileURLWithPath:[NSString stringWithUTF8String:path]]] ? NANO_EX_OK : NANO_EX_FAIL;
}

int nano_extras_photos_publish(void)
{
    if (!photoBatch) return NANO_EX_FAIL;
    BOOL ok = [photoBatch publish];
    [photoBatch release];
    photoBatch = nil;
    if (ok) [NSNotificationCenter.defaultCenter postNotificationName:@"NanoMediaPublished" object:nil];
    return ok ? NANO_EX_OK : NANO_EX_FAIL;
}

void nano_extras_photos_cancel(void)
{
    if (!photoBatch) return;
    [photoBatch release];
    photoBatch = nil;
}

int nano_extras_photos_remove(void)
{
    NSString *root = photoRoot();
    if (!root) return NANO_EX_FAIL;
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:root withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *uuid = [[[NSUUID.UUID.UUIDString stringByReplacingOccurrencesOfString:@"-" withString:@""] lowercaseString] copy];
    NSString *gen = [root stringByAppendingPathComponent:[@"gen-" stringByAppendingString:uuid]];
    if (![fm createDirectoryAtPath:gen withIntermediateDirectories:NO attributes:nil error:NULL]) {
        [uuid release];
        return NANO_EX_FAIL;
    }
    NSString *dest = [root stringByAppendingPathComponent:@"manifest"];
    BOOL published = NO;
    @synchronized([NSFileManager class]) {
        NSMutableString *m = [NSMutableString stringWithFormat:@"N7MEDIA1 %@\n", uuid];
        NSString *tail = @"end\n";
        if ([fm fileExistsAtPath:dest]) {
            NSString *old = [NSString stringWithContentsOfFile:dest encoding:NSUTF8StringEncoding error:NULL];
            NSArray *lines = [old componentsSeparatedByString:@"\n"];
            if (![old hasPrefix:@"N7MEDIA1 "]) goto done;
            NSUInteger end = [lines indexOfObject:@"end"];
            if (end == NSNotFound) goto done;
            tail = [[lines subarrayWithRange:NSMakeRange(end, lines.count-end)] componentsJoinedByString:@"\n"];
            NSString *prev = [lines[0] substringFromIndex:9];
            if (!prev.length || [prev containsString:@"/"]) goto done;
            NSString *from = [root stringByAppendingPathComponent:[@"gen-" stringByAppendingString:prev]];
            for (NSString *name in @[@"ids", @"lists", @"memos", @"base", @"art"]) {
                NSString *src = [from stringByAppendingPathComponent:name];
                if ([fm fileExistsAtPath:src] &&
                    ![fm copyItemAtPath:src toPath:[gen stringByAppendingPathComponent:name] error:NULL]) goto done;
            }
            if (![fm copyItemAtPath:dest toPath:[gen stringByAppendingPathComponent:@"previous-manifest"] error:NULL])
                goto done;
            for (NSUInteger i = 1; i < end; ++i) {
                NSString *line = lines[i];
                NSString *guest = [line componentsSeparatedByString:@"\t"].firstObject;
                if ([line isEqual:@"drop /Photos"] || [guest containsString:@" /Photos/"]) continue;
                [m appendFormat:@"%@\n", line];
            }
        }
        [m appendString:@"drop /Photos\n"];
        [m appendString:tail];
        published = [m writeToFile:dest atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    }
done:
    [uuid release];
    if (!published) {
        [fm removeItemAtPath:gen error:NULL];
        return NANO_EX_FAIL;
    }
    [NSNotificationCenter.defaultCenter postNotificationName:@"NanoMediaPublished" object:nil];
    return NANO_EX_OK;
}

int nano_extras_photos_six_write(const char *treeRoot, char **paths, int n)
{
    if (!treeRoot || n < 0 || n > PICK_LIMIT) return NANO_EX_FAIL;
    if (n && !paths) return NANO_EX_FAIL;
    photo_for_six(1);
    NSString *root = [NSString stringWithUTF8String:treeRoot];
    NSString *photos = [root stringByAppendingPathComponent:@"Photos"];
    NSString *thumbs = [photos stringByAppendingPathComponent:@"Thumbs"];
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm removeItemAtPath:photos error:NULL];
    if (![fm createDirectoryAtPath:thumbs withIntermediateDirectories:YES attributes:nil error:NULL]) {
        photo_for_six(0);
        return NANO_EX_FAIL;
    }
    Photo recs[PICK_LIMIT];
    memset(recs, 0, sizeof(recs));
    FILE *large = fopen([thumbs stringByAppendingPathComponent:@"F1093_1.ithmb"].fileSystemRepresentation, "wb");
    FILE *small = fopen([thumbs stringByAppendingPathComponent:@"F1092_1.ithmb"].fileSystemRepresentation, "wb");
    int ok = large && small;
    int count = 0;
    for (int i = 0; ok && i < n; ++i) {
        uint8_t thumb[PHOTO_SMALL];
        Photo *p = &recs[count];
        p->slot = count;
        p->date = time(NULL);
        if (photo_render(paths[i], &p->w, &p->h, thumb)) { ok = 0; break; }
        uint8_t *frame = calloc(1, PHOTO6_BYTES);
        if (!frame) { ok = 0; break; }
        ok = !photo_frame(paths[i], p->w, p->h, frame) &&
            fwrite(frame, PHOTO6_BYTES, 1, large) == 1 && fwrite(thumb, PHOTO_SMALL, 1, small) == 1;
        free(frame);
        if (ok) ++count;
    }
    if (large) ok = fclose(large) == 0 && ok;
    if (small) ok = fclose(small) == 0 && ok;
    if (ok && count) {
        FILE *db = fopen([photos stringByAppendingPathComponent:@"Photo Database"].fileSystemRepresentation, "wb");
        ok = db && !photo_db(db, count, recs, 0, NULL);
        if (db) ok = fclose(db) == 0 && ok;
    } else if (ok && !count) {
        [fm removeItemAtPath:photos error:NULL];
    }
    photo_for_six(0);
    return ok && (count || !n) ? NANO_EX_OK : NANO_EX_FAIL;
}

#if TARGET_OS_IOS
#import "modern_photos.h"
#import <PhotosUI/PhotosUI.h>

@interface NanoPhotoPicker : NSObject <PHPickerViewControllerDelegate> {
@public
    UIViewController *host;
    UIAlertController *progress;
    NSArray *items;
    NanoPhotoBatch *batch;
    NSProgress *transfer;
    UIAlertAction *cancel;
    BOOL cancelled;
}
@end

static NanoPhotoPicker *pickerDelegate;

@implementation NanoPhotoPicker
- (void)dealloc
{
    [transfer release];
    [batch release];
    [host release];
    [items release];
    [progress release];
    [super dealloc];
}
- (void)finish:(BOOL)ok
{
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->cancelled) return;
        [self->progress dismissViewControllerAnimated:YES completion:^{
            NSString *message = ok ? @"已更新相片。稍候打開 Photos 即可看到。" :
                @"相片無法讀取或儲存，先前的清單已保留。";
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"相片"
                message:message preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
            [self->host presentViewController:alert animated:YES completion:nil];
            /* A host that helps the nano mount it listens for this. */
            if (ok) [NSNotificationCenter.defaultCenter postNotificationName:@"NanoMediaPublished" object:nil];
            [pickerDelegate autorelease];
            pickerDelegate = nil;
        }];
    });
}
- (void)loadAt:(NSUInteger)i
{
    if (i == items.count) {
        cancel.enabled = NO;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            [self finish:[self->batch publish]];
        });
        return;
    }
    PHPickerResult *item = items[i];
    progress.message = [NSString stringWithFormat:@"%lu / %lu", (unsigned long)i+1,
        (unsigned long)items.count];
    [transfer release];
    transfer = nil;
    transfer = [[item.itemProvider loadFileRepresentationForTypeIdentifier:@"public.image"
        completionHandler:^(NSURL *url, NSError *error) {
            @autoreleasepool {
                BOOL ok = !error && [self->batch add:url];
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self->transfer release];
                    self->transfer = nil;
                    if (self->cancelled) return;
                    if (ok) [self loadAt:i+1];
                    else [self finish:NO];
                });
            }
        }] retain];
}
- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results
{
    items = [results copy];
    [picker dismissViewControllerAnimated:YES completion:^{
        if (!self->items.count) {
            [pickerDelegate autorelease];
            pickerDelegate = nil;
            return;
        }
        self->progress = [[UIAlertController alertControllerWithTitle:@"正在轉換相片"
            message:@" " preferredStyle:UIAlertControllerStyleAlert] retain];
        self->cancel = [UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel
            handler:^(UIAlertAction *action) {
                NanoPhotoPicker *current = pickerDelegate;
                if (!current || current->cancel != action) return;
                current->cancelled = YES;
                [current->transfer cancel];
                [current->transfer release];
                current->transfer = nil;
                [pickerDelegate autorelease];
                pickerDelegate = nil;
            }];
        [self->progress addAction:self->cancel];
        [self->host presentViewController:self->progress animated:YES completion:^{
            NSString *root = nano_resolve_media_dir(NO, NULL);
            if (!root) { [self finish:NO]; return; }
            [NSFileManager.defaultManager createDirectoryAtPath:root withIntermediateDirectories:YES attributes:nil error:NULL];
            self->batch = [[NanoPhotoBatch alloc] initAt:root];
            if (self->batch) [self loadAt:0];
            else [self finish:NO];
        }];
    }];
}
@end

void nano_modern_photos_import(UIViewController *host)
{
    if (pickerDelegate) return;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"選擇 Pixo OS 相片"
        message:@"最多選 64 張，取代 Pixo OS 目前的相片清單。每張約佔 0.86 MB，舊資料會保留供存檔還原。iOS 相簿不會被修改。"
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"選擇相片" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        PHPickerConfiguration *cfg = [[PHPickerConfiguration alloc] init];
        cfg.selectionLimit = PICK_LIMIT;
        cfg.filter = PHPickerFilter.imagesFilter;
        cfg.selection = PHPickerConfigurationSelectionOrdered;
        PHPickerViewController *p = [[PHPickerViewController alloc] initWithConfiguration:cfg];
        [cfg release];
        pickerDelegate = [[NanoPhotoPicker alloc] init];
        pickerDelegate->host = [host retain];
        p.delegate = pickerDelegate;
        p.modalPresentationStyle = UIModalPresentationFullScreen;
        [host presentViewController:p animated:YES completion:nil];
        [p release];
    }]];
    [host presentViewController:alert animated:YES completion:nil];
}
#endif
