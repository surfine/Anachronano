// SPDX-License-Identifier: MIT
/* macOS host test for the shared publisher. Uses only the synthetic SE fixtures. */
#import "../../ios/modern_media.m"
#import <ImageIO/ImageIO.h>
#import <CoreGraphics/CoreGraphics.h>

static NSData *makePNG(int red)
{
    CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, 8, 8, 8, 32, rgb, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
    CGContextSetRGBFillColor(ctx, red, 0, 1-red, 1);
    CGContextFillRect(ctx, CGRectMake(0,0,8,8));
    CGImageRef im = CGBitmapContextCreateImage(ctx);
    NSMutableData *out = [NSMutableData data];
    CGImageDestinationRef dst = CGImageDestinationCreateWithData((CFMutableDataRef)out, CFSTR("public.png"), 1, NULL);
    CGImageDestinationAddImage(dst, im, NULL);
    assert(CGImageDestinationFinalize(dst));
    CFRelease(dst); CGImageRelease(im); CGContextRelease(ctx); CGColorSpaceRelease(rgb);
    return out;
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        NSString *uuid = @"12345678123456781234567812345678";
        NSString *gen = [dir stringByAppendingPathComponent:[@"gen-" stringByAppendingString:uuid]];
        assert([fm createDirectoryAtPath:gen withIntermediateDirectories:YES attributes:nil error:NULL]);
        NSData *cover = makePNG(1);
        NSMutableArray *songs = [NSMutableArray array];
        for (unsigned i=0; i<2; i++) {
            NSNumber *pid = @(i ? UINT64_MAX-2 : 1ULL);
            NSString *name = [NSString stringWithFormat:@"%016llX.m4a",pid.unsignedLongLongValue];
            NSString *src = i ? @"build/se/av/660.m4a" : @"build/se/av/440.m4a";
            assert([fm copyItemAtPath:src toPath:[gen stringByAppendingPathComponent:name] error:NULL]);
            [songs addObject:@{@"id":pid,@"title":i?@"Title B":@"Title A",@"artist":@"合成音訊",
              @"album":@"A'B",@"genre":@"Tone",@"track":@(i+1),@"ms":@20000,
              @"rating":@3,@"count":@123,@"disc":@1,@"art":cover}];
        }
        NSString *photo = @"drop /Photos\nfile 3 0 /Photos/Photo Database\t/test.db\nphotos 6 0 /Photos/Thumbs/a\t/test.data\n";
        NSString *prior = [NSString stringWithFormat:@"N7MEDIA1 123\n%@end\n",photo];
        assert([prior writeToFile:[dir stringByAppendingPathComponent:@"manifest"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
        assert(!mergeManifest([NSMutableString string],@"N7MEDIA1 123\nunknown item\nend\n"));
        assert(!mergeManifest([NSMutableString string],@"N7MEDIA1 123\ndrop /Photos\n"));
        assert(publish(dir,uuid,songs,NULL));
        NSString *manifest = [dir stringByAppendingPathComponent:@"manifest"];
        NSData *data = [NSData dataWithContentsOfFile:manifest];
        assert(data.length > 0);
        assert(!publish(dir,@"missing",songs,NULL));
        assert([data isEqual:[NSData dataWithContentsOfFile:manifest]]);
        for (NSString *name in @[@"Library",@"Dynamic",@"Locations",@"Genius",@"Extras"]) {
            sqlite3 *db = NULL;
            NSString *file = [gen stringByAppendingPathComponent:[name stringByAppendingString:@".itdb"]];
            assert(sqlite3_open_v2(file.fileSystemRepresentation,&db,SQLITE_OPEN_READONLY,NULL)==SQLITE_OK);
            sqlite3_stmt *q;
            assert(sqlite3_prepare_v2(db,"pragma integrity_check",-1,&q,NULL)==SQLITE_OK);
            assert(sqlite3_step(q)==SQLITE_ROW && !strcmp((char*)sqlite3_column_text(q,0),"ok"));
            sqlite3_finalize(q);
            if ([name isEqual:@"Library"]) {
                assert(sqlite3_prepare_v2(db,"select count(*) from item i join avformat_info a "
                    "on a.item_pid=i.pid join item_to_container c on c.item_pid=i.pid "
                    "where i.artist='合成音訊' and i.album='A''B' and a.sample_rate=44100 and a.audio_format=502 "
                    "and i.artwork_status=1 and i.artwork_cache_id>=101",
                    -1,&q,NULL)==SQLITE_OK);
                assert(sqlite3_step(q)==SQLITE_ROW && sqlite3_column_int(q,0)==2);
                sqlite3_finalize(q);
                assert(sqlite3_prepare_v2(db,"select count(*) from album where artwork_item_pid<>0",-1,&q,NULL)==SQLITE_OK);
                assert(sqlite3_step(q)==SQLITE_ROW && sqlite3_column_int(q,0)==1);
                sqlite3_finalize(q);
            }
            sqlite3_close(db);
        }
        /* Two songs sharing identical cover deduplicate to 1 frame per ithmb. */
        for (int s = 0; s < ART_SIZES; s++) {
            NSString *ithmb = [gen stringByAppendingPathComponent:
                [NSString stringWithFormat:@"F%d_1.ithmb", art_size[s].id]];
            assert([fm attributesOfItemAtPath:ithmb error:NULL].fileSize == (unsigned long long)art_size[s].bytes);
        }
        NSData *adb = [NSData dataWithContentsOfFile:[gen stringByAppendingPathComponent:@"ArtworkDB"]];
        assert(adb.length > 64 && !memcmp(adb.bytes, "mhfd", 4));
        NSString *np = [NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:@"nowplaying.tsv"]
                                                 encoding:NSUTF8StringEncoding error:NULL];
        assert([np containsString:@"0000000000000001\tTitle A\t合成音訊\tA'B\t20000\n"]);
        assert([np containsString:@"fffffffffffffffd\tTitle B\t合成音訊\tA'B\t20000\n"]);
        NSString *text = [NSString stringWithContentsOfFile:manifest encoding:NSUTF8StringEncoding error:NULL];
        assert([text containsString:photo]);
        assert([text containsString:@"/iPod_Control/Artwork/F1010_1.ithmb"]);
        assert([text hasSuffix:@"end\n"] && [text containsString:@"FFFFFFFFFFFFFFFD.m4a"]);
        if (argc==2) {
            NSTask *task = [[[NSTask alloc] init] autorelease];
            task.executableURL = [NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[1]]];
            task.arguments = @[dir];
            assert([task launchAndReturnError:NULL]);
            [task waitUntilExit];
            assert(task.terminationStatus==0);
        }
        assert([fm removeItemAtPath:dir error:NULL]);
        puts("PASS: two AAC files, deduplicated artwork, nowplaying.tsv, five SQLite databases, high PID, Unicode, failure keeps manifest");
    }
}
