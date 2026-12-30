/* Mirror completed Pixo OS voice memos and Fitness workouts out of
 * $NANO7_MEDIA/rec into user-visible Documents folders (Files app / Share). */
#import <Foundation/Foundation.h>
#ifndef NANO_REC_HOST_TEST
#import <UIKit/UIKit.h>
#import "modern_rec.h"
#import "nano_media_path.h"
#import "../NanoExtras.h"
#endif

static BOOL safeLeaf(NSString *name)
{
    return name.length > 0 && ![name hasPrefix:@"."] &&
        ![name containsString:@"/"] && ![name containsString:@".."];
}

/* Copy newly completed .m4a recordings and .xml workouts from media/rec into
 * docs/Nano Recordings and docs/Nano Workouts without modifying rec/. */
static int syncRecFolders(NSString *mediaDir, NSString *docsDir)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *recDir = [mediaDir stringByAppendingPathComponent:@"rec"];
    NSArray *items = [fm contentsOfDirectoryAtPath:recDir error:NULL];
    if (!items.count) return 0;

    int copied = 0;
    for (NSString *name in items) {
        if (!safeLeaf(name)) continue;
        NSString *ext = name.pathExtension.lowercaseString;
        NSString *bucket = nil;
        if ([ext isEqual:@"m4a"]) bucket = @"Nano Recordings";
        else if ([ext isEqual:@"xml"]) bucket = @"Nano Workouts";
        else continue;

        NSString *src = [recDir stringByAppendingPathComponent:name];
        NSDictionary *sa = [fm attributesOfItemAtPath:src error:NULL];
        if (![sa.fileType isEqual:NSFileTypeRegular] || !sa.fileSize) continue;

        NSString *outDir = [docsDir stringByAppendingPathComponent:bucket];
        if (![fm createDirectoryAtPath:outDir withIntermediateDirectories:YES
                            attributes:nil error:NULL]) continue;
        NSString *dst = [outDir stringByAppendingPathComponent:name];
        NSDictionary *da = [fm attributesOfItemAtPath:dst error:NULL];
        if (da && da.fileSize == sa.fileSize &&
            fabs([da.fileModificationDate timeIntervalSinceDate:sa.fileModificationDate]) < 1.0) {
            continue;
        }
        NSString *tmp = [outDir stringByAppendingPathComponent:
            [@"." stringByAppendingString:[NSUUID.UUID.UUIDString stringByAppendingString:@".tmp"]]];
        [fm removeItemAtPath:tmp error:NULL];
        if (![fm copyItemAtPath:src toPath:tmp error:NULL]) {
            [fm removeItemAtPath:tmp error:NULL];
            continue;
        }
        if (sa.fileModificationDate) {
            [fm setAttributes:@{NSFileModificationDate: sa.fileModificationDate}
                 ofItemAtPath:tmp error:NULL];
        }
        NSURL *dstURL = [NSURL fileURLWithPath:dst];
        NSURL *tmpURL = [NSURL fileURLWithPath:tmp];
        if ([fm replaceItemAtURL:dstURL withItemAtURL:tmpURL backupItemName:nil
                         options:0 resultingItemURL:nil error:NULL]) {
            copied++;
        } else {
            [fm removeItemAtPath:tmp error:NULL];
        }
    }
    return copied;
}

#ifndef NANO_REC_HOST_TEST
static BOOL recWorking;
static NSTimeInterval nextRecPoll;

static NSString *localMediaDir(NSString **docsOut)
{
    NSString *docs = nano_documents_dir();
    if (docsOut) *docsOut = docs;
    BOOL isExternal = NO;
    NSString *media = nano_resolve_media_dir(NO, &isExternal);
    if (!media || isExternal) return nil;
    return media;
}

void nano_modern_rec_tick(void)
{
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (recWorking || now < nextRecPoll || !UIApplication.sharedApplication.protectedDataAvailable)
        return;
    nextRecPoll = now + 5;
    NSString *docs = nil;
    NSString *media = localMediaDir(&docs);
    if (!media) return;
    recWorking = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            syncRecFolders(media, docs);
            dispatch_async(dispatch_get_main_queue(), ^{
                recWorking = NO;
            });
        }
    });
}

static NSArray *exportedFiles(NSString *docsDir)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray *urls = [NSMutableArray array];
    for (NSString *bucket in @[@"Nano Recordings", @"Nano Workouts"]) {
        NSString *dir = [docsDir stringByAppendingPathComponent:bucket];
        for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:NULL]) {
            if (!safeLeaf(name)) continue;
            NSString *ext = name.pathExtension.lowercaseString;
            if (![ext isEqual:@"m4a"] && ![ext isEqual:@"xml"]) continue;
            NSString *p = [dir stringByAppendingPathComponent:name];
            NSDictionary *a = [fm attributesOfItemAtPath:p error:NULL];
            if ([a.fileType isEqual:NSFileTypeRegular] && a.fileSize > 0) {
                [urls addObject:@{@"url": [NSURL fileURLWithPath:p],
                                  @"name": name,
                                  @"kind": [ext isEqual:@"m4a"] ? @"audio" : @"workout",
                                  @"date": a.fileModificationDate ?: [NSDate distantPast]}];
            }
        }
    }
    [urls sortUsingComparator:^NSComparisonResult(NSDictionary *x, NSDictionary *y) {
        return [y[@"date"] compare:x[@"date"]];
    }];
    return urls;
}

void nano_extras_rec_sync(void)
{
    NSString *docs = nil;
    NSString *media = localMediaDir(&docs);
    if (media && docs) syncRecFolders(media, docs);
}

NSArray *nano_extras_rec_files(void)
{
    NSString *docs = nano_documents_dir();
    nano_extras_rec_sync();
    return docs ? exportedFiles(docs) : @[];
}

void nano_modern_rec_menu(UIViewController *vc, UIView *anchor)
{
    if (!vc || vc.presentedViewController) return;
    NSString *docs = nil;
    NSString *media = localMediaDir(&docs);
    if (media && docs) syncRecFolders(media, docs);
    NSArray *files = docs ? exportedFiles(docs) : @[];
    if (!files.count) {
        UIAlertController *empty = [UIAlertController alertControllerWithTitle:@"錄音與運動紀錄"
            message:@"目前還沒有來自 Pixo OS 的錄音或運動紀錄。錄音完成或結束運動後，會自動鏡像到「檔案」的 Nano Recordings 與 Nano Workouts，方便分享到「語音備忘錄」或其他 App。"
            preferredStyle:UIAlertControllerStyleAlert];
        [empty addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleCancel handler:nil]];
        [vc presentViewController:empty animated:YES completion:nil];
        return;
    }
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"匯出錄音與運動紀錄"
        message:@"檔案已同步到「檔案」的 Nano Recordings / Nano Workouts。選擇一筆以分享到「語音備忘錄」或其他 App。"
        preferredStyle:UIAlertControllerStyleActionSheet];
    NSUInteger limit = MIN(files.count, (NSUInteger)8);
    for (NSUInteger i = 0; i < limit; i++) {
        NSDictionary *item = files[i];
        NSString *title = [NSString stringWithFormat:@"[%@] %@", item[@"kind"], item[@"name"]];
        NSURL *url = item[@"url"];
        [sheet addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 350*NSEC_PER_MSEC),
                               dispatch_get_main_queue(), ^{
                    UIActivityViewController *share = [[UIActivityViewController alloc]
                        initWithActivityItems:@[url] applicationActivities:nil];
                    share.popoverPresentationController.sourceView = anchor;
                    share.popoverPresentationController.sourceRect = anchor.bounds;
                    UIViewController *host = vc;
                    while (host.presentedViewController) host = host.presentedViewController;
                    [host presentViewController:share animated:YES completion:nil];
                    [share release];
                });
            }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = anchor;
    sheet.popoverPresentationController.sourceRect = anchor.bounds;
    [vc presentViewController:sheet animated:YES completion:nil];
}
#endif
