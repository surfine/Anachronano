// SPDX-License-Identifier: MIT
/*
 * se_test.m -- file-based test channel compiled into test builds only.
 *
 * Enabled with -DNANO_SE_TESTING=1 (tools/se/build-app.sh SE_TESTING=1).
 * Production builds contain no test code and do not create these folders.
 *
 *   Documents/nano-test/requests/<id>.json   (written atomically by the Mac)
 *   Documents/nano-test/responses/<id>.json  (written atomically by the app)
 *   Documents/nano-test/screenshots/<name>.png
 *
 * Commands are a fixed whitelist: ping, status, screenshot, tap, swipe, key.
 */
#if defined(__aarch64__) && defined(NANO_SE_TESTING) && NANO_SE_TESTING

#import <UIKit/UIKit.h>
#import "se_bridge.h"
#include <pthread.h>
#include <unistd.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <dirent.h>
#include <sys/stat.h>

extern void nano_se_touch(int x, int y, int down);
extern void nano_se_button_keysym(uint32_t ks, int down);

static char g_base[PATH_MAX];
static char g_req[PATH_MAX];
static char g_resp[PATH_MAX];
static char g_png[PATH_MAX];
static int g_started;

static void testTap(int x, int y, int ms)
{
    nano_se_touch(x, y, 1);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)ms * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
        nano_se_touch(x, y, 0);
    });
}

static void testSwipe(int x1, int y1, int x2, int y2, int steps, int ms)
{
    if (steps < 1) steps = 1;
    nano_se_touch(x1, y1, 1);
    for (int i = 1; i <= steps; i++) {
        int x = x1 + (x2 - x1) * i / steps, y = y1 + (y2 - y1) * i / steps;
        int64_t d = (int64_t)ms * i / steps;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, d * NSEC_PER_MSEC),
                       dispatch_get_main_queue(), ^{
            nano_se_touch(x, y, i == steps ? 0 : -1);
        });
    }
}

static double numParam(NSDictionary *p, NSString *k, double def)
{
    id v = [p objectForKey:k];
    return [v isKindOfClass:[NSNumber class]] ? [v doubleValue] : def;
}

static int writeResponse(NSString *stem, id requestId, BOOL ok, id payload)
{
    NSMutableDictionary *r = [NSMutableDictionary dictionary];
    [r setObject:(requestId ?: stem) forKey:@"request_id"];
    [r setObject:@(ok) forKey:@"ok"];
    if (ok) [r setObject:(payload ?: @{}) forKey:@"result"];
    else [r setObject:(payload ?: @"error") forKey:@"error"];
    NSData *d = [NSJSONSerialization dataWithJSONObject:r options:0 error:NULL];
    if (!d) return 0;
    NSMutableData *out = [NSMutableData dataWithData:d];
    [out appendBytes:"\n" length:1];
    char tmp[PATH_MAX], fin[PATH_MAX];
    snprintf(tmp, sizeof tmp, "%s/%s.json.tmp", g_resp, [stem UTF8String]);
    snprintf(fin, sizeof fin, "%s/%s.json", g_resp, [stem UTF8String]);
    if (![out writeToFile:[NSString stringWithUTF8String:tmp] options:NSDataWritingAtomic error:NULL])
        return 0;
    return rename(tmp, fin) == 0;
}

static id handleCommand(NSString *cmd, NSDictionary *p, NSString *stem)
{
    if ([cmd isEqualToString:@"layout"]) {
        extern NSDictionary *nano_host_layout(BOOL);
        __block NSDictionary *result;
        dispatch_sync(dispatch_get_main_queue(), ^{
            result = [nano_host_layout(numParam(p,@"toggle",0)!=0) retain];
        });
        return [result autorelease];
    }
    if ([cmd isEqualToString:@"ping"]) {
        return @{ @"pong": @YES, @"pid": @((long)getpid()) };
    }
    if ([cmd isEqualToString:@"status"]) {
        NSString *docs = [[NSString stringWithUTF8String:g_base] stringByDeletingLastPathComponent];
        NSString *nanoDir = [docs stringByAppendingPathComponent:@"nano"];
        dispatch_sync(dispatch_get_main_queue(), ^{
            nano_se_write_telemetry(nanoDir);
        });
        NSString *sp = [nanoDir stringByAppendingPathComponent:@"b0-status.json"];
        NSData *d = [NSData dataWithContentsOfFile:sp];
        id o = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL] : nil;
        return [o isKindOfClass:[NSDictionary class]] ? o : @{ @"status": @"missing" };
    }
    if ([cmd isEqualToString:@"screenshot"]) {
        NSString *name = [p objectForKey:@"name"];
        if (![name isKindOfClass:[NSString class]] || ![[name stringByTrimmingCharactersInSet:
                [[NSCharacterSet alphanumericCharacterSet] invertedSet]] isEqualToString:name] ||
            ![name length] || [name length] > 48) {
            name = stem;
        }
        NSString *pngPath = [NSString stringWithFormat:@"%s/%@.png", g_png, name];
        __block int ok = 0, w = 0, h = 0;
        __block uint64_t frame = 0;
        dispatch_sync(dispatch_get_main_queue(), ^{
            ok = nano_se_guest_png([pngPath UTF8String], &w, &h, &frame);
        });
        if (!ok) return [NSError errorWithDomain:@"nano" code:1 userInfo:nil];
        return @{ @"path": [NSString stringWithFormat:@"screenshots/%@.png", name],
                  @"width": @(w), @"height": @(h), @"frame": @(frame) };
    }
    if ([cmd isEqualToString:@"tap"]) {
        int x = (int)numParam(p, @"x", 0), y = (int)numParam(p, @"y", 0);
        int ms = (int)numParam(p, @"ms", 80);
        dispatch_async(dispatch_get_main_queue(), ^{ testTap(x, y, ms); });
        return @{ @"queued": @YES, @"x": @(x), @"y": @(y), @"ms": @(ms) };
    }
    if ([cmd isEqualToString:@"swipe"]) {
        int x1 = (int)numParam(p, @"x1", 0), y1 = (int)numParam(p, @"y1", 0);
        int x2 = (int)numParam(p, @"x2", 0), y2 = (int)numParam(p, @"y2", 0);
        int steps = (int)numParam(p, @"steps", 8), ms = (int)numParam(p, @"ms", 200);
        dispatch_async(dispatch_get_main_queue(), ^{
            testSwipe(x1, y1, x2, y2, steps, ms);
        });
        return @{ @"queued": @YES };
    }
    if ([cmd isEqualToString:@"key"]) {
        uint32_t ks = (uint32_t)numParam(p, @"keysym", 0);
        int down = (int)numParam(p, @"down", 1);
        dispatch_async(dispatch_get_main_queue(), ^{
            nano_se_button_keysym(ks, down);
        });
        return @{ @"queued": @YES, @"keysym": @(ks), @"down": @(down) };
    }
    if ([cmd isEqualToString:@"fps"]) {
        extern void nano_se_fps_window(double sinceWall, int *outCount, double *outSpan, double *outFps);
        double win = numParam(p, @"window", 1.5);
        int count = 0;
        double span = 0, fps = 0;
        nano_se_fps_window(CACurrentMediaTime() - win, &count, &span, &fps);
        return @{ @"frames": @(count), @"span_s": @(span), @"fps": @(fps) };
    }
    if ([cmd isEqualToString:@"n6mode"]) {
        NSString *mode = [p objectForKey:@"mode"];
        if (![mode isKindOfClass:[NSString class]]) return [NSError errorWithDomain:@"nano" code:2 userInfo:nil];
        NSString *dir = nano_se_model_dir(NANO_MODEL_NANO6);
        int ok = nano_se_reload_nano6_mode(dir, mode);
        return @{ @"ok": @(ok != 0), @"mode": mode };
    }
    if ([cmd isEqualToString:@"rotate2f"]) {
        /* Two-finger 90-degree clockwise rotation gesture for nano 6G (240x240). */
        int steps = (int)numParam(p, @"steps", 10);
        int ms = (int)numParam(p, @"ms", 300);
        if (steps < 2) steps = 2;
        dispatch_async(dispatch_get_main_queue(), ^{
            double cx = 120.0, cy = 120.0, r = 65.0;
            nano_se_multitouch(2, (int)(cx - r), (int)cy, (int)(cx + r), (int)cy, 0);
            for (int i = 1; i <= steps; i++) {
                double ang = (M_PI * 0.55) * ((double)i / steps);
                int x0 = (int)(cx - r * cos(ang)), y0 = (int)(cy - r * sin(ang));
                int x1 = (int)(cx + r * cos(ang)), y1 = (int)(cy + r * sin(ang));
                int phase = (i == steps) ? 2 : 1;
                int64_t d = (int64_t)ms * i / steps;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, d * NSEC_PER_MSEC),
                               dispatch_get_main_queue(), ^{
                    nano_se_multitouch(2, x0, y0, x1, y1, phase);
                });
            }
        });
        return @{ @"queued": @YES };
    }
    return nil;
}

static void processFile(NSString *stem)
{
    char reqPath[PATH_MAX], respPath[PATH_MAX];
    snprintf(reqPath, sizeof reqPath, "%s/%s.json", g_req, [stem UTF8String]);
    snprintf(respPath, sizeof respPath, "%s/%s.json", g_resp, [stem UTF8String]);
    struct stat st;
    if (stat(respPath, &st) == 0) { unlink(reqPath); return; }
    NSData *d = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:reqPath]];
    if (!d) return;
    id o = [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL];
    NSString *cmd = [o isKindOfClass:[NSDictionary class]] ? [o objectForKey:@"command"] : nil;
    NSDictionary *p = [o isKindOfClass:[NSDictionary class]] ? [o objectForKey:@"params"] : nil;
    if (![p isKindOfClass:[NSDictionary class]]) p = @{};
    id requestId = [o isKindOfClass:[NSDictionary class]] ? [o objectForKey:@"request_id"] : nil;
    if (![cmd isKindOfClass:[NSString class]]) {
        writeResponse(stem, requestId, NO, @"missing command");
        unlink(reqPath);
        return;
    }
    id res = handleCommand(cmd, p, stem);
    if ([res isKindOfClass:[NSError class]]) {
        writeResponse(stem, requestId, NO, @"command failed");
    } else if (!res) {
        writeResponse(stem, requestId, NO, @"unknown command");
    } else {
        writeResponse(stem, requestId, YES, res);
    }
    unlink(reqPath);
}

static void *testPoller(void *arg)
{
    (void)arg;
    for (;;) {
        @autoreleasepool {
            DIR *d = opendir(g_req);
            if (d) {
                NSMutableArray *names = [NSMutableArray array];
                struct dirent *de;
                while ((de = readdir(d))) {
                    NSString *n = [NSString stringWithUTF8String:de->d_name];
                    if ([n hasSuffix:@".json"]) [names addObject:n];
                }
                closedir(d);
                for (NSString *n in [names sortedArrayUsingSelector:@selector(compare:)]) {
                    processFile([n stringByDeletingPathExtension]);
                }
            }
            usleep(100000);
        }
    }
    return NULL;
}

void nano_se_test_start(void)
{
    if (!__sync_bool_compare_and_swap(&g_started, 0, 1)) return;
    NSString *home = NSHomeDirectory();
    NSString *base = [home stringByAppendingPathComponent:@"Documents/nano-test"];
    snprintf(g_base, sizeof g_base, "%s", [base UTF8String]);
    snprintf(g_req, sizeof g_req, "%s/requests", g_base);
    snprintf(g_resp, sizeof g_resp, "%s/responses", g_base);
    snprintf(g_png, sizeof g_png, "%s/screenshots", g_base);
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:[NSString stringWithUTF8String:g_req]
  withIntermediateDirectories:YES attributes:nil error:NULL];
    [fm createDirectoryAtPath:[NSString stringWithUTF8String:g_resp]
  withIntermediateDirectories:YES attributes:nil error:NULL];
    [fm createDirectoryAtPath:[NSString stringWithUTF8String:g_png]
  withIntermediateDirectories:YES attributes:nil error:NULL];
    pthread_t th;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    pthread_create(&th, &attr, testPoller, NULL);
    pthread_attr_destroy(&attr);
}

#endif /* __aarch64__ && NANO_SE_TESTING */
