// SPDX-License-Identifier: MIT
#import "modern_disk.h"
#import "nanolib.h"
#if defined(__aarch64__)
#import "se_bridge.h"
#endif

#import <Foundation/Foundation.h>
#import <sys/stat.h>
#import <sys/statvfs.h>
#import <unistd.h>
#import <string.h>
#import <stdlib.h>

/* ------------------------------------------------------------------ paths */

static int diskExists(NSString *p)
{
    struct stat st;
    return p && stat([p fileSystemRepresentation], &st) == 0;
}

static int diskIsDir(NSString *p)
{
    struct stat st;
    return p && stat([p fileSystemRepresentation], &st) == 0 && S_ISDIR(st.st_mode);
}

static NSString *diskFolder(NSString *nanoDir)
{
    return [nanoDir stringByAppendingPathComponent:@"disk"];
}

static NSString *nextNand(NSString *nanoDir)
{
    return [nanoDir stringByAppendingPathComponent:@"nand.next.n7pg"];
}

/* touch 4: the NAND path is written in args.txt as nand-store=... (a comma
 * inside the machine string is doubled). SE: no args.txt, overlay NAND. */
static NSString *argStore(NSString *nanoDir)
{
    NSString *args = [NSString stringWithContentsOfFile:
                          [nanoDir stringByAppendingPathComponent:@"args.txt"]
                                               encoding:NSUTF8StringEncoding error:NULL];
    if (!args) return nil;
    for (NSString *line in [args componentsSeparatedByString:@"\n"]) {
        NSRange r = [line rangeOfString:@"nand-store="];
        if (r.location == NSNotFound) continue;
        NSString *rest = [line substringFromIndex:r.location + r.length];
        NSRange c = [rest rangeOfString:@","];
        if (c.location != NSNotFound) rest = [rest substringToIndex:c.location];
        rest = [rest stringByReplacingOccurrencesOfString:@",," withString:@","];
        if ([rest length]) return rest;
    }
    return nil;
}

/* The NAND that is booted now (base for 展開 / 套用). SE keeps a read-only
 * factory NAND and writes guest changes to st/slot0; touch 4 names it in args.txt. */
static NSString *activeNand(NSString *nanoDir)
{
    NSString *store = argStore(nanoDir);
    if (store) return store;
    NSString *factory = [nanoDir stringByAppendingPathComponent:@"nand.factory.n7pg"];
    if (diskExists(factory)) return factory;
    return [nanoDir stringByAppendingPathComponent:@"nand.n7pg"];
}

/* ------------------------------------------------------- activate pending */

int nano_disk_activate_pending(NSString *nanoDir)
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *next = nextNand(nanoDir);

    if (!diskExists(next)) return 0;
    NSString *store = argStore(nanoDir);
    NSString *target = store ? store
        : [nanoDir stringByAppendingPathComponent:@"nand.factory.n7pg"];
    NSString *prev = [nanoDir stringByAppendingPathComponent:@"nand.previous.n7pg"];
    if (diskExists(target)) {
        [fm removeItemAtPath:prev error:NULL];
        [fm moveItemAtPath:target toPath:prev error:NULL];
    }
    /* The saved device state and overlay belong to the old NAND. */
    NSString *st = [nanoDir stringByAppendingPathComponent:@"st"];
    if (diskIsDir(st)) {
        NSString *stp = [nanoDir stringByAppendingPathComponent:@"st.previous"];
        [fm removeItemAtPath:stp error:NULL];
        [fm moveItemAtPath:st toPath:stp error:NULL];
    }
    [fm removeItemAtPath:[nanoDir stringByAppendingPathComponent:@"nand.factory.idx"]
                   error:NULL];
    return [fm moveItemAtPath:next toPath:target error:NULL] ? 1 : 0;
}

/* ---------------------------------------------------------------- summary */

static NSString *diskSummary(NSString *nanoDir)
{
    NSString *dir = diskFolder(nanoDir);
    NSMutableString *s = [NSMutableString string];

    if (!diskIsDir(dir)) {
        [s appendString:@"還沒有展開磁碟資料夾。展開後把檔案放進 Files App 的 nano/disk，"
                      @"再按「套用磁碟並重建 NAND」。"];
        return s;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDirectoryEnumerator *e = [fm enumeratorAtPath:dir];
    NSString *rel;
    int files = 0, folders = 0;
    unsigned long long bytes = 0;
    while ((rel = [e nextObject]) != nil) {
        NSDictionary *a = [e fileAttributes];
        if ([[a objectForKey:NSFileType] isEqualToString:NSFileTypeDirectory]) {
            folders++;
        } else {
            files++;
            bytes += [[a objectForKey:NSFileSize] unsignedLongLongValue];
        }
    }
    [s appendFormat:@"disk：%d 個檔案、%d 個資料夾（%.1f MB）\n",
        files, folders, (double)bytes / 1048576.0];

    NSString *ios = [dir stringByAppendingPathComponent:@"iOS"];
    BOOL kernel = diskExists([ios stringByAppendingPathComponent:@"xnu_ios.bin"]);
    NSArray *names = [fm contentsOfDirectoryAtPath:ios error:NULL];
    NSMutableArray *imgs = [NSMutableArray array];
    for (NSString *n in names)
        if ([[n lowercaseString] hasSuffix:@".img"]) [imgs addObject:n];
    if (kernel || [imgs count] || diskExists([ios stringByAppendingPathComponent:@".autoboot"])) {
        [s appendFormat:@"iOS：%@ xnu_ios.bin、%@%@\n",
            kernel ? @"有" : @"缺",
            [imgs count] ? [imgs componentsJoinedByString:@"、"] : @"缺 .img",
            diskExists([ios stringByAppendingPathComponent:@".autoboot"]) ? @"（開機自動啟動）" : @""];
    }
    if (diskExists(nextNand(nanoDir)))
        [s appendString:@"已有一份新 NAND，下次開啟 App 時換上。"];
    return s;
}

/* ------------------------------------------------------------------- jobs */

@interface NanoDiskJob : NSObject {
@public
    NSString *nanoDir;
    UIViewController *host;
    id alert;               /* UIAlertController (arm64) / UIAlertView (armv7) */
    int kind;               /* 0 extract, 1 apply */
    int lastPct;
    uint64_t total;
}
- (void)run:(id)unused;
- (void)progress:(NSArray *)dt;
- (void)finish:(NSDictionary *)res;
@end

static NanoDiskJob *g_job;
static NSString *g_dir;
static UIViewController *g_host;

static void diskProgressCB(void *ctx, uint64_t done, uint64_t total)
{
    NanoDiskJob *job = (NanoDiskJob *)ctx;

    if (!total) return;
    int pct = (int)((done * 100) / total);
    if (pct == job->lastPct) return;
    job->lastPct = pct;
    NSArray *dt = [[NSArray alloc] initWithObjects:
        [NSNumber numberWithUnsignedLongLong:done],
        [NSNumber numberWithUnsignedLongLong:total], nil];
    [job performSelectorOnMainThread:@selector(progress:) withObject:dt waitUntilDone:NO];
    [dt release];
}

@implementation NanoDiskJob

- (void)dealloc
{
    [nanoDir release];
    [alert release];
    [super dealloc];
}

- (void)run:(id)unused
{
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    char err[512] = {0};
    int rc = -1;
    unsigned long long bytes = 0;
    NSString *fdir = diskFolder(nanoDir);
    NSFileManager *fm = [NSFileManager defaultManager];

    if (kind == 0) {
        NSString *src = activeNand(nanoDir);
        if (!diskExists(src)) {
            snprintf(err, sizeof err, "找不到可以展開的 NAND");
        } else {
            [fm removeItemAtPath:fdir error:NULL];
            rc = nanolib_nand_extract([src UTF8String], [fdir UTF8String], err, sizeof err);
        }
    } else {
        NSString *base = activeNand(nanoDir);
        NSString *next = nextNand(nanoDir);
        if (!diskIsDir(fdir)) {
            snprintf(err, sizeof err, "還沒有磁碟資料夾，請先展開");
        } else if (!diskExists(base)) {
            snprintf(err, sizeof err, "找不到目前的 NAND（nand.factory.n7pg 或 nand.n7pg）");
        } else {
            uint64_t est = 0;
            rc = nanolib_nand_estimate([base UTF8String], [fdir UTF8String], &est,
                                       err, sizeof err);
            if (rc == 0) {
                struct statvfs vfs;
                struct stat st;
                unsigned long long freeb = 0, old = 0;
                if (statvfs([nanoDir UTF8String], &vfs) == 0)
                    freeb = (unsigned long long)vfs.f_bavail * vfs.f_frsize;
                if (stat([next fileSystemRepresentation], &st) == 0)
                    old = (unsigned long long)st.st_size;
                if (freeb && freeb < est + old + (32ULL << 20)) {
                    snprintf(err, sizeof err, "空間不足：重建 NAND 需要約 %.0f MB，只剩 %.0f MB",
                             (double)(est + old) / 1048576.0, (double)freeb / 1048576.0);
                    rc = -1;
                } else {
                    rc = nanolib_nand_build_replace([base UTF8String], [fdir UTF8String],
                                                    [next UTF8String], diskProgressCB,
                                                    (void *)self, err, sizeof err);
                    bytes = est;
                }
            }
        }
    }

    NSString *msg;
    BOOL bad = rc != 0;
    if (bad) {
        if (strstr(err, "booted"))
            msg = @"找不到沒開過機的 NAND。請把原始的 NAND 當作 nand.factory.n7pg 放進 Documents/nano。";
        else
            msg = [NSString stringWithFormat:@"失敗：%s", err[0] ? err : "未知錯誤"];
    } else if (kind == 0) {
        msg = [NSString stringWithFormat:@"已展開磁碟資料夾。\n%@", diskSummary(nanoDir)];
    } else {
#if defined(__aarch64__)
        BOOL reloaded = nano_se_reload_nano7_nand(nanoDir) != 0;
        msg = reloaded
            ? [NSString stringWithFormat:@"已套用新的 NAND（%.1f MB），iPod 正在重新開機載入。", (double)bytes / 1048576.0]
            : [NSString stringWithFormat:@"已產生新的 NAND（%.1f MB），下次開啟 App 時換上。", (double)bytes / 1048576.0];
#else
        msg = [NSString stringWithFormat:@"已產生新的 NAND（%.1f MB）。\n把 App 完全結束再打開，就會換上新磁碟。",
               (double)bytes / 1048576.0];
#endif
    }
    NSDictionary *res = [[NSDictionary alloc] initWithObjectsAndKeys:
        msg, @"msg", [NSNumber numberWithBool:bad], @"bad", nil];
    [self performSelectorOnMainThread:@selector(finish:) withObject:res waitUntilDone:NO];
    [res release];
    [pool drain];
}

- (void)progress:(NSArray *)dt
{
#if defined(__aarch64__)
    uint64_t d = [[dt objectAtIndex:0] unsignedLongLongValue];
    uint64_t t = [[dt objectAtIndex:1] unsignedLongLongValue];
    int pct = t ? (int)((d * 100) / t) : 0;
    [(UIAlertController *)alert setMessage:
        [NSString stringWithFormat:@"%d%%（%.1f／%.1f MB）", pct, d / 1048576.0, t / 1048576.0]];
#else
    (void)dt;
#endif
}

- (void)finish:(NSDictionary *)res
{
    NSString *msg = [res objectForKey:@"msg"];
    UIViewController *h = host;

#if defined(__aarch64__)
    UIAlertController *ac = (UIAlertController *)alert;
    [ac dismissViewControllerAnimated:YES completion:^{
        UIAlertController *r = [UIAlertController alertControllerWithTitle:@"磁碟"
            message:msg preferredStyle:UIAlertControllerStyleAlert];
        [r addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [h presentViewController:r animated:YES completion:nil];
    }];
#else
    [(UIAlertView *)alert dismissWithClickedButtonIndex:0 animated:NO];
    UIAlertView *r = [[UIAlertView alloc] initWithTitle:@"磁碟" message:msg delegate:nil
                                      cancelButtonTitle:@"好" otherButtonTitles:nil];
    [r show];
    [r release];
#endif
    g_job = nil;
    [self release];
}

@end

static void nano_disk_start(UIViewController *host, NSString *nanoDir, int kind)
{
    NanoDiskJob *job = [[NanoDiskJob alloc] init];
    job->nanoDir = [nanoDir copy];
    job->host = host;
    job->kind = kind;
    job->lastPct = -1;
    g_job = job;

#if defined(__aarch64__)
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:
        (kind ? @"正在重建 NAND" : @"正在展開磁碟") message:@"0%"
        preferredStyle:UIAlertControllerStyleAlert];
    job->alert = [ac retain];
    [host presentViewController:ac animated:YES completion:nil];
#else
    UIAlertView *av = [[UIAlertView alloc] initWithTitle:
        (kind ? @"正在重建 NAND…" : @"正在展開磁碟…") message:nil delegate:nil
        cancelButtonTitle:nil otherButtonTitles:nil];
    [av show];
    job->alert = av;
#endif
    [NSThread detachNewThreadSelector:@selector(run:) toTarget:job withObject:nil];
}

static void nano_disk_action(int kind)
{
    if (!g_host || !g_dir || g_job) return;
    nano_disk_start(g_host, g_dir, kind);
}

/* ------------------------------------------------------------------ menu */

#if defined(__aarch64__)
static void nano_disk_confirm_reextract(void)
{
    UIAlertController *c = [UIAlertController alertControllerWithTitle:@"重新展開？"
        message:@"資料夾裡新增或改過的檔案會消失。" preferredStyle:UIAlertControllerStyleAlert];
    [c addAction:[UIAlertAction actionWithTitle:@"重新展開" style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction *b){ dispatch_async(dispatch_get_main_queue(), ^{ nano_disk_action(0); }); }]];
    [c addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [g_host presentViewController:c animated:YES completion:nil];
}

void nano_disk_present(UIViewController *host, NSString *nanoDir, UIView *anchor)
{
    if (g_job) return;
    [g_dir release];
    g_dir = [nanoDir copy];
    g_host = host;

    UIAlertController *menu = [UIAlertController alertControllerWithTitle:@"iPod 磁碟"
        message:diskSummary(nanoDir) preferredStyle:UIAlertControllerStyleActionSheet];
    if (diskIsDir(diskFolder(g_dir))) {
        [menu addAction:[UIAlertAction actionWithTitle:@"重新展開（以目前的 NAND 為準，蓋掉資料夾）"
            style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a){
                dispatch_async(dispatch_get_main_queue(), ^{ nano_disk_confirm_reextract(); });
            }]];
    } else {
        [menu addAction:[UIAlertAction actionWithTitle:@"展開磁碟資料夾"
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *a){
                dispatch_async(dispatch_get_main_queue(), ^{ nano_disk_action(0); });
            }]];
    }
    [menu addAction:[UIAlertAction actionWithTitle:@"套用磁碟並重建 NAND"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *a){
            dispatch_async(dispatch_get_main_queue(), ^{ nano_disk_action(1); });
        }]];
    [menu addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    if (anchor) {
        menu.popoverPresentationController.sourceView = anchor;
        menu.popoverPresentationController.sourceRect = anchor.bounds;
    }
    [host presentViewController:menu animated:YES completion:nil];
}
#else
@interface NanoDiskSheet : NSObject <UIActionSheetDelegate> {
@public
    UIActionSheet *sheet;
}
@end

static NanoDiskSheet *g_sheet;

@implementation NanoDiskSheet

- (void)actionSheet:(UIActionSheet *)a clickedButtonAtIndex:(NSInteger)i
{
    NSInteger cancel = [a cancelButtonIndex];
    if (i == cancel) { g_sheet = nil; [self autorelease]; return; }
    int kind = (i == 0) ? 0 : 1;
    /* the sheet closes first; start the job on the next runloop turn */
    [self performSelector:@selector(runJob:) withObject:[NSNumber numberWithInt:kind]
               afterDelay:0.05];
}

- (void)runJob:(NSNumber *)kind
{
    NanoDiskSheet *keep = g_sheet;
    g_sheet = nil;
    if (g_host && g_dir) nano_disk_action([kind intValue]);
    [keep autorelease];
}

@end

void nano_disk_present(UIViewController *host, NSString *nanoDir, UIView *anchor)
{
    (void)anchor;
    if (g_job || g_sheet) return;
    [g_dir release];
    g_dir = [nanoDir copy];
    g_host = host;

    NanoDiskSheet *d = [[NanoDiskSheet alloc] init];
    UIActionSheet *a = [[UIActionSheet alloc] initWithTitle:diskSummary(nanoDir)
        delegate:d cancelButtonTitle:@"取消" destructiveButtonTitle:nil otherButtonTitles:nil];
    if (diskIsDir(diskFolder(g_dir))) [a addButtonWithTitle:@"重新展開（以目前的 NAND 為準，蓋掉資料夾）"];
    else [a addButtonWithTitle:@"展開磁碟資料夾"];
    [a addButtonWithTitle:@"套用磁碟並重建 NAND"];
    [a setCancelButtonIndex:[a numberOfButtons] - 1];
    d->sheet = a;
    g_sheet = d;
    [a showInView:host.view];
    [a release];
}
#endif
