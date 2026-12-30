// SPDX-License-Identifier: MIT
/* B0 only. No host screenshots, media queries, saved states or external input.
 * Frame timing is measured at guest LCD submission, before UIKit composition. */
#import "se_bridge.h"
#import "se_bench.h"
#include <mach/mach.h>
#include <sys/resource.h>
#include <pthread.h>

static pthread_mutex_t guard = PTHREAD_MUTEX_INITIALIZER;
static uint32_t last[240 * 432];
static double launch, home, first, latest;
static int page, frames;
static BOOL active;
static NSString *base;
static NSMutableDictionary *result;
static NSTimer *timer;
static double phaseStart, cpuStart;
static int phase, step;
static BOOL measuring;

static BOOL nearRGB(int x, int y, int r, int g, int b)
{
    uint32_t c = last[y * 240 + x];
    return abs((int)((c >> 16) & 255) - r) <= 8 &&
           abs((int)((c >> 8) & 255) - g) <= 8 && abs((int)(c & 255) - b) <= 8;
}

/* Same probes and tolerance as tools/native-run/{latency,hometest}.py. */
void se_bench_frame(const uint32_t *pixels)
{
    pthread_mutex_lock(&guard);
    if (active && memcmp(last, pixels, sizeof(last))) {
        double now = CACurrentMediaTime();
        memcpy(last, pixels, sizeof(last));
        if (nearRGB(155,40,97,140,230) && nearRGB(216,54,34,96,221) &&
            nearRGB(64,306,255,255,255)) page = -1;
        else if (nearRGB(64,80,242,161,38) && nearRGB(170,54,112,159,228) &&
                 nearRGB(111,422,255,255,255)) {
            page = 1;
            if (!home) home = now;
        } else if (nearRGB(64,80,239,239,239) && nearRGB(170,54,101,118,136) &&
                   nearRGB(64,306,59,59,59) && nearRGB(127,422,255,255,255)) page = 2;
        else page = 0;
        if (measuring) {
            if (!frames++) first = now;
            latest = now;
        }
    }
    pthread_mutex_unlock(&guard);
}

static double cpu(void)
{
    struct rusage r;
    if (getrusage(RUSAGE_SELF, &r)) return -1;
    return r.ru_utime.tv_sec + r.ru_stime.tv_sec +
           (r.ru_utime.tv_usec + r.ru_stime.tv_usec) * 1e-6;
}

static void save(NSString *status)
{
    result[@"status"] = status;
    NSData *json = [NSJSONSerialization dataWithJSONObject:result options:0 error:NULL];
    [json writeToFile:[base stringByAppendingString:@".json"] atomically:YES];
}

static void snapshot(NSString *name)
{
    pthread_mutex_lock(&guard);
    NSData *copy = [NSData dataWithBytes:last length:sizeof(last)];
    pthread_mutex_unlock(&guard);
    CGDataProviderRef provider = CGDataProviderCreateWithCFData((CFDataRef)copy);
    CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
    CGImageRef im = CGImageCreate(240,432,8,32,960,rgb,
        kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipFirst,provider,NULL,NO,kCGRenderingIntentDefault);
    if (im) {
        [UIImagePNGRepresentation([UIImage imageWithCGImage:im])
            writeToFile:[NSString stringWithFormat:@"%@-%@.png",base,name] atomically:YES];
        CGImageRelease(im);
    }
    CGDataProviderRelease(provider);
    CGColorSpaceRelease(rgb);
}

static void finish(NSString *why)
{
    [timer invalidate];
    timer = nil;
    pthread_mutex_lock(&guard);
    active = NO;
    pthread_mutex_unlock(&guard);
    save(why);
    NSString *msg = @"量測中斷，請查看 Mac 紀錄";
    if ([why isEqual:@"review screenshots"]) {
        msg = [result[@"backend"] isEqual:@"jit"] ?
            @"JIT 已測完，請關閉 App 再開啟以測試 TCTI" : @"TCTI 已測完，可回到 Mac 查看結果";
    }
    [[NSNotificationCenter defaultCenter] postNotificationName:@"NanoB0Done" object:msg];
}

void se_bench_cancel(void)
{
    if (timer) finish(@"interrupted");
}

static void advance(int next)
{
    phase = next;
    step = 0;
    phaseStart = CACurrentMediaTime();
}

static void tick(void)
{
    double now = CACurrentMediaTime(), elapsed = now - phaseStart;
    pthread_mutex_lock(&guard);
    int screen = page;
    double arrived = home;
    pthread_mutex_unlock(&guard);
    if (phase == 0) {
        if (screen == 1 && arrived) {
            result[@"boot_home_s"] = @(arrived - launch);
            snapshot(@"home");
            save(@"idle");
            advance(1);
            timer.fireDate = [NSDate dateWithTimeIntervalSinceNow:30];
            cpuStart = cpu();
        } else if (elapsed > 180) {
            snapshot(@"timeout");
            finish(@"home timeout");
        } else if (!step && screen == -1) {
            nano_se_touch(200,40,1);
            step = 1;
            result[@"language_s"] = @(now - launch);
        } else if (step == 1 && now - launch >= [result[@"language_s"] doubleValue] + .2) {
            nano_se_touch(200,40,0);
            step = 2;
        }
        return;
    }
    if (phase == 1) {
        if (elapsed < 30) return;
        double end = cpu();
        if (cpuStart >= 0 && end >= cpuStart) result[@"idle_cpu_pct"] = @((end - cpuStart)*100/elapsed);
        result[@"idle_s"] = @(elapsed);
        mach_task_basic_info_data_t info;
        mach_msg_type_number_t n = MACH_TASK_BASIC_INFO_COUNT;
        if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&info, &n) == KERN_SUCCESS)
            result[@"idle_rss_bytes"] = @(info.resident_size);
        if (screen != 1) { finish(@"lost home"); return; }
        save(@"swipe");
        advance(2);
        return;
    }
    if (phase == 3) {
        if (!step) { nano_se_touch(175,65,1); step++; }
        else if (step == 1 && elapsed >= .1) { nano_se_touch(175,65,0); step++; }
        else if (step == 2 && elapsed >= 3.2) {
            /* If RetailOS opened Settings fast enough to show the first-time
             * "Swipe to the right to go back. [Dismiss]" modal, dismiss it. */
            if (nearRGB(50, 244, 62, 72, 97) || nearRGB(120, 260, 96, 108, 137)) {
                nano_se_touch(120, 244, 1);
                step = 3;
            } else if (elapsed >= 4.0) {
                snapshot(@"settings");
                if (screen != 0) { finish(@"settings not opened"); return; }
                advance(4);
            }
        } else if (step == 3 && elapsed >= 3.35) {
            nano_se_touch(120, 244, 0);
            step = 4;
        } else if (step == 4 && elapsed >= 4.0) {
            snapshot(@"settings");
            if (screen != 0) { finish(@"settings not opened"); return; }
            advance(4);
        }
        return;
    }
    BOOL list = phase == 4;
    if (!step) {
        pthread_mutex_lock(&guard);
        measuring = YES;
        frames = 0;
        pthread_mutex_unlock(&guard);
        nano_se_touch(list ? 120 : 200, list ? 350 : 300, 1);
        step++;
    } else if (step <= 12) {
        nano_se_touch(list ? 120 : 200 - 160 * step / 12,
                      list ? 350 - 250 * step / 12 : 300, -1);
        step++;
    } else if (step == 13) {
        nano_se_touch(list ? 120 : 40, list ? 100 : 300, 0);
        result[list ? @"scroll_input_s" : @"page_input_s"] = @(elapsed);
        step++;
    } else if (elapsed >= (list ? 2.5 : 1.5)) {
        pthread_mutex_lock(&guard);
        measuring = NO;
        int count = frames;
        double period = latest - first;
        pthread_mutex_unlock(&guard);
        if (count < 4 || period <= 0 || (!list && screen != 2)) {
            snapshot(@"timeout");
            finish(@"gesture unconfirmed");
            return;
        }
        result[list ? @"scroll" : @"page"] = @{@"frames":@(count), @"span_s":@(period),
                                                  @"fps":@((count-1)/period)};
        if (list) { snapshot(@"scrolled"); finish(@"review screenshots"); }
        else { snapshot(@"page2"); advance(3); }
    }
}

void se_bench_start(NSString *dir, NSString *backend, double start)
{
    base = [[dir stringByAppendingPathComponent:[@"b0-" stringByAppendingString:backend]] copy];
    result = [[NSMutableDictionary alloc] initWithObjectsAndKeys:backend, @"backend", nil];
    launch = start;
    active = YES;
    advance(0);
    save(@"boot");
    timer = [NSTimer scheduledTimerWithTimeInterval:1.0/60 repeats:YES block:^(NSTimer *t) {
        tick();
    }];
}
