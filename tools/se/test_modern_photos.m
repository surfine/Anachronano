// SPDX-License-Identifier: MIT
/* macOS: clang -fno-objc-arc tools/se/test_modern_photos.m tools/medialib/photo.c
 * -framework Foundation -framework ImageIO -framework CoreGraphics -o ... */
#import "../../ios/modern_photos.m"
#include <assert.h>
#include <ImageIO/ImageIO.h>

static NSURL *fixture(NSString *folder, NSString *name, int red)
{
    NSURL *url = [NSURL fileURLWithPath:[folder stringByAppendingPathComponent:name]];
    CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, 4, 3, 8, 16, rgb, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
    CGContextSetRGBFillColor(ctx, red, 0, 1-red, 1);
    CGContextFillRect(ctx, CGRectMake(0,0,4,3));
    CGImageRef im = CGBitmapContextCreateImage(ctx);
    CGImageDestinationRef dst = CGImageDestinationCreateWithURL((CFURLRef)url, CFSTR("public.png"), 1, NULL);
    CGImageDestinationAddImage(dst, im, NULL);
    assert(CGImageDestinationFinalize(dst));
    CFRelease(dst);
    CGImageRelease(im);
    CGContextRelease(ctx);
    CGColorSpaceRelease(rgb);
    return url;
}
static NSString *readFile(NSString *path)
{
    return [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
}
int main(void)
{
    @autoreleasepool {
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        NSString *music = [dir stringByAppendingPathComponent:@"gen-old"];
        NSString *dest = [dir stringByAppendingPathComponent:@"manifest"];
        assert([fm createDirectoryAtPath:music withIntermediateDirectories:YES attributes:nil error:NULL]);
        assert([@"ids" writeToFile:[music stringByAppendingPathComponent:@"ids"] atomically:YES
                          encoding:NSUTF8StringEncoding error:NULL]);
        NSURL *red = fixture(dir, @"red.png", 1), *blue = fixture(dir, @"blue.png", 0);
        NanoPhotoBatch *b = [[NanoPhotoBatch alloc] initAt:dir];
        assert([b add:red] && [b add:blue]);
        /* A simultaneous music import completed after conversion began. */
        NSString *old = @"N7MEDIA1 old\ndrop /Photos\nphotos 1 0 /Photos/Old\t/old\nfile 1 0 /iPod_Control/Music/a\t/song\nend\nlist 1 x\n";
        assert([old writeToFile:dest atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
        assert([b publish]);
        [b release];
        NSString *manifest = readFile(dest);
        assert([manifest containsString:@"file 1 0 /iPod_Control/Music/a\t/song\n"]);
        assert([manifest hasSuffix:@"end\nlist 1 x\n"] && ![manifest containsString:@"/Photos/Old"]);
        assert([manifest containsString:@"file 1703936 0 /Photos/Thumbs/F1007_1.ithmb"]);
        NSString *gen = [dir stringByAppendingPathComponent:[@"gen-" stringByAppendingString:
            [[manifest componentsSeparatedByString:@"\n"].firstObject substringFromIndex:9]]];
        assert([readFile([gen stringByAppendingPathComponent:@"ids"]) isEqual:@"ids"]);
        assert([readFile([gen stringByAppendingPathComponent:@"previous-manifest"]) isEqual:old]);
        NSData *db = [NSData dataWithContentsOfFile:[gen stringByAppendingPathComponent:@"Photo Database"]];
        assert(db.length > 132 && !memcmp(db.bytes,"mhfd",4) && ((uint32_t *)db.bytes)[2] == db.length);
        for (NSString *name in @[@"F1005_1.ithmb", @"F1007_1.ithmb"]) {
            NSData *d = [NSData dataWithContentsOfFile:[gen stringByAppendingPathComponent:name]];
            BOOL big = [name containsString:@"1007"];
            size_t stride = big ? PHOTO_STEP : PHOTO_SMALL;
            assert(d.length == stride*2);
            const uint16_t *pixels = d.bytes;
            size_t center = big ? (PHOTO_H_/2 * PHOTO_W + PHOTO_W/2) : 40*80+40;
            assert((pixels[center] >> 11) >= 30);
            assert((pixels[stride/2+center] & 31) >= 30);
        }
        b = [[NanoPhotoBatch alloc] initAt:dir];
        assert(![b add:[NSURL fileURLWithPath:dest]]);
        [b release];
        assert([readFile(dest) isEqual:manifest]);
        assert([fm removeItemAtPath:dir error:NULL]);
        puts("photos: library, RGB565 thumbnails and full frame stride, music merge, invalid-input rollback OK");
    }
}
