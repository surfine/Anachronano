// SPDX-License-Identifier: MIT
/* iOS 5. The helper reads a copy of MediaLibrary and emits a private
 * generation. Never trust a path supplied by an imported manifest. */
#import "nano6_disk.h"
#include <spawn.h>
#include <sys/wait.h>
extern char **environ;

static inline NSString *n6Rebuild(NSString *dir, int page, int *pages)
{
    NSString *temp = [NSTemporaryDirectory() stringByAppendingPathComponent:n6NewName(@"Rebuild-")];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm createDirectoryAtPath:temp withIntermediateDirectories:NO attributes:nil error:NULL])
        return @"無法建立暫存資料夾。";
    NSString *error = @"無法讀取 iTunes 資料庫。請確認已安裝新版 pixosync。";
    @try {
        const char *args[] = { "/var/mobile/nanoontouch4/pixo-native/pixosync",
            "-6", [[NSString stringWithFormat:@"%d",page] UTF8String], "-o", temp.fileSystemRepresentation, NULL };
        pid_t pid;
        int status;
        if (posix_spawn(&pid, args[0], NULL, NULL, (char **)args, environ)) return error;
        pid_t result;
        do { result = waitpid(pid, &status, 0); } while (result < 0 && errno == EINTR);
        if (result != pid || !WIFEXITED(status) || WEXITSTATUS(status)) return error;
        NSString *stats = [NSString stringWithContentsOfFile:[temp stringByAppendingPathComponent:@"pages"]
            encoding:NSUTF8StringEncoding error:NULL];
        int n, bad, gone, other;
        if (!stats || sscanf(stats.UTF8String, "%d%d%d%d%d", pages,&n,&bad,&gone,&other) != 5) return error;
        if (!n) return @"本批沒有可用音訊，原曲庫不變。";
        NSString *manifest = [NSString stringWithContentsOfFile:[temp stringByAppendingPathComponent:@"manifest"]
            encoding:NSUTF8StringEncoding error:NULL];
        if (![manifest hasPrefix:@"N7MEDIA1 "] || [manifest rangeOfString:@"\nend\n"].location == NSNotFound)
            return @"曲庫清單不完整。";
        NSString *tree = [temp stringByAppendingPathComponent:@"Files"];
        int count = 0;
        for (NSString *line in [manifest componentsSeparatedByString:@"\n"]) {
            if ([line isEqualToString:@"end"]) break;
            BOOL sign = [line hasPrefix:@"sign "];
            if (!sign && ![line hasPrefix:@"file "]) continue;
            NSArray *fields = [line componentsSeparatedByString:@"\t"];
            if (fields.count != 2) return error;
            NSString *entry = [fields objectAtIndex:0];
            NSRange slash = [entry rangeOfString:@"/"];
            if (slash.location == NSNotFound) return error;
            NSString *rel = [entry substringFromIndex:slash.location+1];
            if (rel.isAbsolutePath || [rel.pathComponents containsObject:@".."] ||
                (![rel hasPrefix:@"iPod_Control/"] && ![rel hasPrefix:@"Recordings/"] &&
                 ![rel hasPrefix:@"Workouts/"])) return error;
            NSString *src = [fields objectAtIndex:1];
            NSString *real = [src stringByResolvingSymlinksInPath];
            NSString *base = [temp stringByResolvingSymlinksInPath];
            BOOL local = [real hasPrefix:[base stringByAppendingString:@"/"]];
            if (!local && ![real hasPrefix:@"/private/var/mobile/Media/"] &&
                ![real hasPrefix:@"/var/mobile/Media/"]) return error;
            NSString *dest = [tree stringByAppendingPathComponent:rel];
            if (![fm createDirectoryAtPath:dest.stringByDeletingLastPathComponent
                withIntermediateDirectories:YES attributes:nil error:NULL]) return error;
            if (sign) {
                static const uint8_t zero[8] = {0};
                char why[256] = {0};
                if (!local || nanolib_sign_cbk(src.fileSystemRepresentation,dest.fileSystemRepresentation,
                    zero,why,sizeof why)) return @"無法驗證曲庫。";
            } else {
                NSDictionary *a = [fm attributesOfItemAtPath:src error:NULL];
                if (![[a fileType] isEqualToString:NSFileTypeRegular] ||
                    [a fileSize] != strtoull(entry.UTF8String+5,NULL,10) ||
                    ![fm linkItemAtPath:src toPath:dest error:NULL]) return @"來源檔案已變更或無法讀取，原曲庫不變。";
                if ([rel hasPrefix:@"iPod_Control/Music/"]) count++;
            }
        }
        if (count != n || !n6LibraryValid(tree)) return @"索引與音訊檔不符，原曲庫不變。";
        error = n6Publish(dir,tree);
        if (error) return error;
        return [NSString stringWithFormat:@"第 %d／%d 批共 %d 筆，這批有 %d 筆解碼失敗。全庫缺檔 %d 筆，格式或權限不符 %d 筆。完整關閉再重開即可載入這一批。",page,*pages,count,bad,gone,other];
    } @finally {
        [fm removeItemAtPath:temp error:NULL];
    }
}
