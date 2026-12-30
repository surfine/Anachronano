// SPDX-License-Identifier: MIT
/* Host test for Apple Music silent AAC-LC stub, playlists, applemusic.tsv,
 * and bidirectional playback state machine (nano_am_decide). */
#define NANO_AM_HOST_TEST 1
#import "../../ios/modern_media.m"
#import "../../ios/modern_applemusic.m"
#include <assert.h>

int main(void)
{
    @autoreleasepool {
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        NSString *uuid = @"deadbeef12345678deadbeef12345678";
        NSString *gen = [dir stringByAppendingPathComponent:[@"gen-" stringByAppendingString:uuid]];
        assert([fm createDirectoryAtPath:gen withIntermediateDirectories:YES attributes:nil error:NULL]);

        /* 1. Silent AAC-LC stub validated by CoreAudio AudioFileOpenURL */
        NSString *stub = [gen stringByAppendingPathComponent:@"00000000000000AA.m4a"];
        assert(nano_write_silent_m4a(stub.fileSystemRepresentation, 180000) == 0);
        unsigned long long stubSize = [fm attributesOfItemAtPath:stub error:NULL].fileSize;
        assert(stubSize > 40000 && stubSize < 60000);

        /* 2. Publish hybrid library (1 Apple Music proxy stub + 1 local real AAC) + playlist */
        NSString *localDst = [gen stringByAppendingPathComponent:@"00000000000000BB.m4a"];
        assert([fm copyItemAtPath:@"build/se/av/440.m4a" toPath:localDst error:NULL]);
        NSArray *tracks = @[
            @{@"id":@0xAAULL, @"title":@"Apple Music Track", @"artist":@"五月天",
              @"album":@"自傳", @"genre":@"Mandopop", @"track":@1, @"ms":@180000,
              @"rating":@5, @"count":@42, @"disc":@1, @"proxy":@YES, @"storeID":@"1440935467"},
            @{@"id":@0xBBULL, @"title":@"Local Track", @"artist":@"Signal",
              @"album":@"Tone", @"genre":@"Tone", @"track":@2, @"ms":@20000,
              @"rating":@3, @"count":@1, @"disc":@1, @"proxy":@NO, @"storeID":@""},
        ];
        NSArray *playlists = @[
            @{@"id":@0x11223344ULL, @"name":@"我的最愛", @"tracks":@[@0xAAULL, @0xBBULL, @0x9999ULL]}
        ];
        assert(publishLibrary(dir, uuid, tracks, playlists, NULL));

        /* Verify applemusic.tsv lists ONLY proxy tracks */
        NSString *am = [NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:@"applemusic.tsv"]
                                                 encoding:NSUTF8StringEncoding error:NULL];
        assert([am containsString:@"00000000000000aa\t1440935467\t180000\tApple Music Track\n"]);
        assert(![am containsString:@"00000000000000bb"]);

        /* Verify SQLite playlist container & item_to_container filtering */
        sqlite3 *db = NULL;
        assert(sqlite3_open_v2([gen stringByAppendingPathComponent:@"Library.itdb"].fileSystemRepresentation,
                               &db, SQLITE_OPEN_READONLY, NULL) == SQLITE_OK);
        sqlite3_stmt *q = NULL;
        assert(sqlite3_prepare_v2(db, "select count(*) from container where is_hidden=0 and name='我的最愛'",
                                  -1, &q, NULL) == SQLITE_OK);
        assert(sqlite3_step(q) == SQLITE_ROW && sqlite3_column_int(q, 0) == 1);
        sqlite3_finalize(q);
        assert(sqlite3_prepare_v2(db, "select count(*) from item_to_container where container_pid=287454020",
                                  -1, &q, NULL) == SQLITE_OK);
        assert(sqlite3_step(q) == SQLITE_ROW && sqlite3_column_int(q, 0) == 2);
        sqlite3_finalize(q);
        sqlite3_close(db);

        /* 3. State machine nano_am_decide() transitions & debounce */
        /* Start proxy track */
        assert(nano_am_decide(0xAA, NANO7_PLAY_PLAYING, 0, true, 0, false, 0, false, 0, 5.0) == AM_ACT_PLAY_TRACK);
        /* Debounce within 1.5s */
        assert(nano_am_decide(0xAA, NANO7_PLAY_PLAYING, 0, true, 0, false, 0, true, 0, 0.5) == AM_ACT_NONE);
        /* Resume paused system player on same track */
        assert(nano_am_decide(0xAA, NANO7_PLAY_PLAYING, 10000, true, 0xAA, false, 10.0, true, 9750, 3.0) == AM_ACT_RESUME);
        /* Normal 1x advance with minor drift -> no seek spam */
        assert(nano_am_decide(0xAA, NANO7_PLAY_PLAYING, 12000, true, 0xAA, true, 11.2, true, 11750, 3.0) == AM_ACT_NONE);
        /* Scrub jump (>2.5s guest jump & >2s divergence) -> seek */
        assert(nano_am_decide(0xAA, NANO7_PLAY_PLAYING, 60000, true, 0xAA, true, 12.0, true, 12000, 3.0) == AM_ACT_SEEK);
        /* Pause in Pixo OS -> pause Apple Music */
        assert(nano_am_decide(0xAA, NANO7_PLAY_PAUSED, 60000, true, 0xAA, true, 60.0, true, 60000, 3.0) == AM_ACT_PAUSE);
        /* Switch from proxy to local non-proxy track -> stop Apple Music */
        assert(nano_am_decide(0xBB, NANO7_PLAY_PLAYING, 0, false, 0xAA, true, 60.0, true, 60000, 3.0) == AM_ACT_STOP_PROXY);

        assert([fm removeItemAtPath:dir error:NULL]);
        puts("PASS: silent AAC-LC stub (46KB/3min), playlists SQL, applemusic.tsv, bidirectional proxy state machine");
    }
}
