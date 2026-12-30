// SPDX-License-Identifier: MIT
/* Both the old UIKit client and the self-use SwiftUI app call these off the
 * main queue. Each published volume owns its own state. No in-place edits. */
#import <Foundation/Foundation.h>
#include "nanolib.h"
#import "nano_library_check.h"

static inline NSString *n6ActiveRoot(NSString *dir)
{
    NSString *token = [[NSUserDefaults standardUserDefaults] stringForKey:@"N6Volume"];
    if (![token length] || ![token isEqualToString:[token lastPathComponent]] || ![token hasPrefix:@"Disk-"]) return dir;
    NSString *root = [dir stringByAppendingPathComponent:token];
    if (![[NSFileManager defaultManager] fileExistsAtPath:[root stringByAppendingPathComponent:@"volume.fat"]]) return dir;
    return root;
}

static inline NSString *n6Mount(NSString *dir)
{
    NSString *root = n6ActiveRoot(dir);
    if (![root isEqualToString:dir])
        setenv("NANO6_VOLUME", [[root stringByAppendingPathComponent:@"volume.fat"] fileSystemRepresentation], 1);
    else unsetenv("NANO6_VOLUME");
    return root;
}

static inline NSString *n6NewName(NSString *prefix)
{
    return [prefix stringByAppendingString:[[NSProcessInfo processInfo] globallyUniqueString]];
}

static inline NSString *n6Publish(NSString *dir, NSString *folder)
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *name = n6NewName(@"Disk-");
    NSString *root = [dir stringByAppendingPathComponent:name];
    if (![[fm contentsOfDirectoryAtPath:folder error:NULL] count])
        return @"請先把檔案放進 Disk 資料夾。";
    if (![fm createDirectoryAtPath:root withIntermediateDirectories:NO attributes:nil error:NULL])
        return @"無法建立新磁碟。";
    char error[512] = {0};
    NSString *vol = [root stringByAppendingPathComponent:@"volume.fat"];
    if (nanolib_nano6_volume(folder.fileSystemRepresentation, vol.fileSystemRepresentation, error, sizeof error)) {
        [fm removeItemAtPath:root error:NULL];
        return [NSString stringWithFormat:@"未更換磁碟。%s", error];
    }
    NSUserDefaults *prefs = [NSUserDefaults standardUserDefaults];
    [prefs setObject:name forKey:@"N6Volume"];
    [prefs synchronize];
    return nil;
}

/* Build a signed nano 6G volume.fat from media/manifest (Music, Artwork,
 * Photos, Recordings) without touching the factory NAND. */
static inline NSString *n6ImportLibrary(NSString *media, NSString *gen)
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = [media stringByDeletingLastPathComponent];
    NSString *tree = [gen stringByAppendingPathComponent:@"Files"];
    NSString *manifest = [NSString stringWithContentsOfFile:[media stringByAppendingPathComponent:@"manifest"]
                                                 encoding:NSUTF8StringEncoding error:NULL];
    if (![manifest hasSuffix:@"end\n"]) return @"曲庫清單不完整。";
    NSString *canonMedia = [[media stringByStandardizingPath] stringByResolvingSymlinksInPath];
    NSString *mediaPrefix = [canonMedia hasSuffix:@"/"] ? canonMedia : [canonMedia stringByAppendingString:@"/"];
    BOOL hasMusicDb = NO;
    int copiedCount = 0;
    for (NSString *line in [manifest componentsSeparatedByString:@"\n"]) {
        BOOL isFile = [line hasPrefix:@"file "];
        BOOL isSign = [line hasPrefix:@"sign "];
        if (!isFile && !isSign) continue;
        NSRange sep = [line rangeOfString:@"\t"];
        if (sep.location == NSNotFound) continue;
        NSRange start = [line rangeOfString:@"/iPod_Control/"];
        if (start.location == NSNotFound || start.location >= sep.location)
            start = [line rangeOfString:@"/Photos/"];
        if (start.location == NSNotFound || start.location >= sep.location)
            start = [line rangeOfString:@"/Recordings/"];
        if (start.location == NSNotFound || start.location >= sep.location) continue;
        NSString *rel = [line substringWithRange:NSMakeRange(start.location + 1, sep.location - start.location - 1)];
        NSString *source = [line substringFromIndex:sep.location + 1];
        NSString *canonSrc = [[source stringByStandardizingPath] stringByResolvingSymlinksInPath];
        if ([[rel pathComponents] containsObject:@".."] || ![canonSrc hasPrefix:mediaPrefix])
            return @"曲庫路徑不符。";
        NSString *dest = [tree stringByAppendingPathComponent:rel];
        if (![fm createDirectoryAtPath:dest.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:NULL])
            return @"無法準備曲庫資料夾。";
        if ([fm fileExistsAtPath:dest]) [fm removeItemAtPath:dest error:NULL];
        if (isSign) {
            static const uint8_t zeroGuid[8] = {0};
            char error[512] = {0};
            if (nanolib_sign_cbk(source.fileSystemRepresentation, dest.fileSystemRepresentation,
                                 zeroGuid, error, sizeof error))
                return [NSString stringWithFormat:@"無法簽署曲庫驗證檔。%s", error];
        } else if (![fm linkItemAtPath:source toPath:dest error:NULL] &&
                   ![fm copyItemAtPath:source toPath:dest error:NULL]) {
            return @"無法準備曲庫檔案。";
        }
        if ([rel hasSuffix:@"Library.itdb"]) hasMusicDb = YES;
        copiedCount++;
    }
    if (!copiedCount) return @"清單內沒有可匯入的媒體檔案。";
    if (hasMusicDb && !n6LibraryValid(tree)) return @"曲庫索引與檔案不符，原曲庫不變。";
    return n6Publish(dir, tree);
}

static inline NSString *n6DiskAction(NSString *dir, NSString *statePath, int action)
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *folder = [dir stringByAppendingPathComponent:@"Disk"];
    if (action == 0) {
        if (![fm createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:NULL])
            return @"無法建立 Disk。";
        return n6Publish(dir, folder) ?: @"磁碟已準備好。完整關閉並重開 App 後掛載，舊磁碟和進度會保留。";
    }
    if (action == 2) {
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"N6Volume"];
        return @"重開 App 後使用原始 NAND。已建立的磁碟仍在檔案中。";
    }
    NSString *root = statePath.stringByDeletingLastPathComponent;
    NSString *volume = [root stringByAppendingPathComponent:@"volume.fat"];
    NSString *overlay = [statePath stringByAppendingPathComponent:@"manual/nand.n6ov"];
    if (![fm fileExistsAtPath:volume] || ![fm fileExistsAtPath:overlay])
        return @"請先掛載自行建立的磁碟，並在目前模式儲存手動快照。";
    NSString *dest = [dir stringByAppendingPathComponent:n6NewName(@"Export-")];
    char error[512] = {0};
    if (nanolib_nano6_export(volume.fileSystemRepresentation, overlay.fileSystemRepresentation,
                             dest.fileSystemRepresentation, error, sizeof error))
        return [NSString stringWithFormat:@"未完整匯出。%s", error];
    return [NSString stringWithFormat:@"已匯出至 %@", dest.lastPathComponent];
}
