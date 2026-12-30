// SPDX-License-Identifier: MIT
/* macOS: clang -O2 -fsanitize=address,undefined -fno-objc-arc tools/se/test_modern_rec.m -framework Foundation -o "$TMPDIR/test-rec" */
#define NANO_REC_HOST_TEST 1
#import "../../ios/modern_rec.m"
#include <assert.h>

int main(void)
{
    @autoreleasepool {
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        NSString *media = [tmp stringByAppendingPathComponent:@"media"];
        NSString *rec = [media stringByAppendingPathComponent:@"rec"];
        NSString *docs = [tmp stringByAppendingPathComponent:@"docs"];
        assert([fm createDirectoryAtPath:rec withIntermediateDirectories:YES attributes:nil error:NULL]);
        assert([fm createDirectoryAtPath:docs withIntermediateDirectories:YES attributes:nil error:NULL]);

        NSString *memo = [rec stringByAppendingPathComponent:@"20261228 195500.m4a"];
        NSString *run = [rec stringByAppendingPathComponent:@"2026-12-28 19;56;00.xml"];
        NSString *ignored = [rec stringByAppendingPathComponent:@".partial.m4a"];
        NSString *other = [rec stringByAppendingPathComponent:@"notes.txt"];
        assert([@"M4ADATA" writeToFile:memo atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
        assert([@"<sportsData/>" writeToFile:run atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
        assert([@"tmp" writeToFile:ignored atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
        assert([@"skip" writeToFile:other atomically:YES encoding:NSUTF8StringEncoding error:NULL]);

        assert(syncRecFolders(media, docs) == 2);
        assert([[NSString stringWithContentsOfFile:[docs stringByAppendingPathComponent:@"Nano Recordings/20261228 195500.m4a"]
                                          encoding:NSUTF8StringEncoding error:NULL] isEqual:@"M4ADATA"]);
        assert([[NSString stringWithContentsOfFile:[docs stringByAppendingPathComponent:@"Nano Workouts/2026-12-28 19;56;00.xml"]
                                          encoding:NSUTF8StringEncoding error:NULL] isEqual:@"<sportsData/>"]);
        assert(![fm fileExistsAtPath:[docs stringByAppendingPathComponent:@"Nano Recordings/.partial.m4a"]]);
        assert(![fm fileExistsAtPath:[docs stringByAppendingPathComponent:@"Nano Recordings/notes.txt"]]);

        /* Second sync is a no-op when size & mtime match. */
        assert(syncRecFolders(media, docs) == 0);

        /* Updated content replaces atomically. */
        assert([@"M4ADATA-UPDATED" writeToFile:memo atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
        assert(syncRecFolders(media, docs) == 1);
        assert([[NSString stringWithContentsOfFile:[docs stringByAppendingPathComponent:@"Nano Recordings/20261228 195500.m4a"]
                                          encoding:NSUTF8StringEncoding error:NULL] isEqual:@"M4ADATA-UPDATED"]);

        assert([fm removeItemAtPath:tmp error:NULL]);
        puts("PASS: recordings & workouts mirror, idempotency, atomic update, ignore hidden/other");
    }
}
