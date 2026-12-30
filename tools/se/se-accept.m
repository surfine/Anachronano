// SPDX-License-Identifier: MIT
/*
 * se-accept.m -- Real-device acceptance & B2.6/B3 harness for iPhone SE (arm64, iOS 15.8.8).
 * Links the exact same libnanoqemu.a (JIT) + libnanoqemu_tcti.a (TCTI) as NanoOnSE.app.
 * Strictly read-only on all iOS user data; writes only to its own working directory.
 *
 * Modes:
 *   se-accept probe-ios15             -- read-only probe of iOS 15.8.8 B3/A1 APIs
 *   se-accept save-resume <stdir>     -- B2.6 + B.4: boot (no NANO7_MEDIA), 25s keep-awake,
 *                                        atomic slot0 save, 10x pause/resume, save on page 2
 *   se-accept reload <stdir>          -- B2.6: cold reload from slot0, verify state & return time
 *   se-accept grid <outdir> [icon number ...] -- unique grid cells + screenshots
 *   se-accept film|audio <outdir> -- isolated synthetic media tests
 *   se-accept apps <outdir>           -- B.1: built-in apps + 46 external .nanoapp apps + FPS/PNGs
 *   se-accept idle10m <outdir>        -- B.2: 10-minute idle CPU & RSS (sampled every 60s)
 *   se-accept soak40m <outdir>        -- B.3: 40-minute continuous UI loop + thermal FPS/CPU log
 */
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <MediaPlayer/MediaPlayer.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreGraphics/CoreGraphics.h>
#import <OpenGLES/EAGL.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <pthread.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <unistd.h>
#include "nano7_iosapp.h"
#include "nano7_link.h"

#define W 240
#define H 432

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static uint32_t g_surf[W * H];
static uint32_t g_last[W * H];
static const uint32_t *g_lent;
static uint64_t g_frames;
static double g_firstFrameT, g_lastFrameT;
static int g_measuring;
static int g_measFrames;
static double g_measFirst, g_measLast;
static Nano7Link *g_link;

static double now_s(void) { return CACurrentMediaTime(); }

static double cpu_s(void)
{
    struct rusage r;
    if (getrusage(RUSAGE_SELF, &r)) return 0;
    return r.ru_utime.tv_sec + r.ru_stime.tv_sec +
           (r.ru_utime.tv_usec + r.ru_stime.tv_usec) * 1e-6;
}

static uint64_t rss_bytes(void)
{
    mach_task_basic_info_data_t info;
    mach_msg_type_number_t n = MACH_TASK_BASIC_INFO_COUNT;
    if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&info, &n) == KERN_SUCCESS)
        return info.resident_size;
    return 0;
}

static uint32_t *lend_cb(const uint32_t *fb)
{
    g_lent = fb;
    return g_surf;
}

static void frame_cb(const void *pixels, int w, int h, int stride, void *ctx)
{
    (void)ctx;
    if (!pixels || w != W || h != H || stride != W * 4) return;
    uint32_t tmp[W * H];
    const uint32_t *src;
    if (g_lent && pixels == g_lent) {
        g_lent = NULL;
        src = g_surf;
    } else {
        g_lent = NULL;
        const uint32_t *p = (const uint32_t *)pixels;
        for (int i = 0; i < W * H; i++) tmp[i] = p[i] | 0xff000000u;
        src = tmp;
    }
    pthread_mutex_lock(&g_lock);
    if (memcmp(g_last, src, sizeof(g_last)) != 0) {
        double t = now_s();
        memcpy(g_last, src, sizeof(g_last));
        if (!g_firstFrameT) g_firstFrameT = t;
        g_lastFrameT = t;
        g_frames++;
        if (g_measuring) {
            if (!g_measFrames++) g_measFirst = t;
            g_measLast = t;
        }
    }
    pthread_mutex_unlock(&g_lock);
}

static uint64_t frame_hash(void)
{
    pthread_mutex_lock(&g_lock);
    uint64_t h = 14695981039346656037ULL;
    for (int i = 0; i < W * H; i += 4) {
        h ^= g_last[i];
        h *= 1099511628211ULL;
    }
    pthread_mutex_unlock(&g_lock);
    return h;
}

static BOOL nearRGB(int x, int y, int r, int g, int b)
{
    pthread_mutex_lock(&g_lock);
    uint32_t c = g_last[y * W + x];
    pthread_mutex_unlock(&g_lock);
    return abs((int)((c >> 16) & 255) - r) <= 10 &&
           abs((int)((c >> 8) & 255) - g) <= 10 &&
           abs((int)(c & 255) - b) <= 10;
}

static int detect_screen(void)
{
    if (nearRGB(155,40,97,140,230) && nearRGB(216,54,34,96,221) && nearRGB(64,306,255,255,255))
        return -1; /* Language */
    if (nearRGB(64,80,242,161,38) && nearRGB(170,54,112,159,228) && nearRGB(111,422,255,255,255))
        return 1; /* Home page 1 (2-page) */
    if (nearRGB(64,80,242,161,38) && nearRGB(170,54,112,159,228))
        return 1; /* Home page 1 (multi-page with apps) */
    if (nearRGB(64,80,239,239,239) && nearRGB(170,54,101,118,136) && nearRGB(64,306,59,59,59))
        return 2; /* Home page 2 */
    return 0;
}

static void save_png(NSString *path)
{
    pthread_mutex_lock(&g_lock);
    NSData *copy = [NSData dataWithBytes:g_last length:sizeof(g_last)];
    pthread_mutex_unlock(&g_lock);
    CGDataProviderRef prov = CGDataProviderCreateWithCFData((CFDataRef)copy);
    CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
    CGImageRef im = CGImageCreate(W, H, 8, 32, W * 4, rgb,
        kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipFirst,
        prov, NULL, NO, kCGRenderingIntentDefault);
    if (im) {
        [UIImagePNGRepresentation([UIImage imageWithCGImage:im]) writeToFile:path atomically:YES];
        CGImageRelease(im);
    }
    CGDataProviderRelease(prov);
    CGColorSpaceRelease(rgb);
}

static void sleep_ms(int ms) { usleep((useconds_t)ms * 1000u); }

static void tap(int x, int y)
{
    nano_ios_touch(x, y, 1);
    sleep_ms(90);
    nano_ios_touch(x, y, 0);
}

static void press_home(void)
{
    nano_ios_button(0, 1);
    sleep_ms(120);
    nano_ios_button(0, 0);
}

static void send_activity(void)
{
    if (g_link && g_link->magic == NANO7_LINK_MAGIC &&
        g_link->g_screen && g_link->g_ack == g_link->h_seq) {
        g_link->h_cmd = NANO7_LINK_ACTIVITY;
        g_link->h_arg = 0;
        __atomic_store_n(&g_link->h_seq, g_link->h_seq + 1, __ATOMIC_RELEASE);
    }
}

static double swipe_measure(int x0, int y0, int x1, int y1, int wait_ms, int *out_frames, double *out_span)
{
    pthread_mutex_lock(&g_lock);
    g_measuring = 1;
    g_measFrames = 0;
    pthread_mutex_unlock(&g_lock);

    nano_ios_touch(x0, y0, 1);
    for (int s = 1; s <= 12; s++) {
        sleep_ms(16);
        nano_ios_touch(x0 + (x1 - x0) * s / 12, y0 + (y1 - y0) * s / 12, -1);
    }
    sleep_ms(16);
    nano_ios_touch(x1, y1, 0);
    sleep_ms(wait_ms);

    pthread_mutex_lock(&g_lock);
    g_measuring = 0;
    int f = g_measFrames;
    double span = g_measLast - g_measFirst;
    pthread_mutex_unlock(&g_lock);

    if (out_frames) *out_frames = f;
    if (out_span) *out_span = span;
    return (f >= 4 && span > 0) ? (f - 1) / span : 0.0;
}

typedef struct {
    char *stdir;
    char *linkpath;
} QemuCfg;

static void *qemu_worker(void *arg)
{
    QemuCfg *c = (QemuCfg *)arg;
    char mach[1024];
    snprintf(mach, sizeof(mach),
             "nano7,bootrom=/var/mobile/nanoonse/data/vrom_skip2.bin,"
             "nand-miss=blank,nand-store=/var/mobile/nanoonse/data/nand.n7pg,"
             "state-dir=%s,rtc=host", c->stdir);
    char *argv[] = {
        "se-accept",
        "-accel", "tcg,thread=single,tb-size=32,split-wx=on",
        "-M", mach,
        "-display", "none",
        NULL
    };
    nano_ios_set_frame_cb(frame_cb, NULL);
    nano_ios_set_surface_cb(lend_cb);
    nano_qemu_main(7, argv);
    _exit(5);
    return NULL;
}

static void start_qemu(const char *stdir, const char *linkfile, BOOL load_state, const char *apps_dir)
{
    setenv("NANO7_NAND_OVERLAY", "1", 1);
    setenv("NANO7_SKIP_BOOT_STATE", "1", 1);
    setenv("NANO7_V7_MMUOFF_UNALIGNED", "1", 1);
    setenv("NANO7_OS_ALIGN_OFF", "1", 1);
    setenv("NANO7_PPN_GEOM", "real", 1);
    setenv("NANO7_AES_GID_TABLE", "/var/mobile/nanoonse/data/gid.tab", 1);
    setenv("NANO7_NANDC_FILE", "/var/mobile/nanoonse/data/N31.bootloader.rb3", 1);
    setenv("NANO7_NAND_CACHE", "1", 1);
    setenv("NANO7_NAND_INDEX", "/var/mobile/nanoonse/data/nand.factory.idx", 1);
    setenv("NANO7_STATE_GZ", "1", 1);
    setenv("NANO7_KEEPAWAKE", "0", 1);
    setenv("NANO7_TEMP", "24", 1);
    if (load_state) setenv("NANO7_LOAD_STATE", "1", 1);
    else unsetenv("NANO7_LOAD_STATE");
    if (apps_dir) setenv("NANO7_APPS", apps_dir, 1);
    else unsetenv("NANO7_APPS");

    char lspec[512];
    snprintf(lspec, sizeof(lspec), "file:%s", linkfile);
    setenv("NANO7_LINK", lspec, 1);
    unlink(linkfile);
    int fd = open(linkfile, O_CREAT | O_EXCL | O_RDWR, 0600);
    if (fd >= 0 && ftruncate(fd, sizeof(Nano7Link)) == 0) {
        void *p = mmap(NULL, sizeof(Nano7Link), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
        if (p != MAP_FAILED) g_link = (Nano7Link *)p;
    }
    if (fd >= 0) close(fd);

    QemuCfg *cfg = calloc(1, sizeof(QemuCfg));
    cfg->stdir = strdup(stdir);
    cfg->linkpath = strdup(linkfile);

    pthread_t th;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setstacksize(&attr, 4 * 1024 * 1024);
    pthread_attr_set_qos_class_np(&attr, QOS_CLASS_USER_INTERACTIVE, 0);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    pthread_create(&th, &attr, qemu_worker, cfg);
    pthread_attr_destroy(&attr);
}

static double wait_boot_home(double t0, double *out_lang)
{
    BOOL tappedLang = NO;
    while (now_s() - t0 < 90.0) {
        int s = detect_screen();
        if (s == -1 && !tappedLang) {
            if (out_lang) *out_lang = now_s() - t0;
            tap(200, 40);
            tappedLang = YES;
        } else if (s == 1) {
            return now_s() - t0;
        }
        sleep_ms(30);
    }
    return -1.0;
}

static int cmd_probe_ios15(void)
{
    @autoreleasepool {
        UIDevice *dev = [UIDevice currentDevice];
        dev.batteryMonitoringEnabled = YES;
        float batt = dev.batteryLevel;
        UIDeviceBatteryState bstate = dev.batteryState;
        NSString *tz = [[NSTimeZone localTimeZone] name];

        AVAudioSession *as = [AVAudioSession sharedInstance];
        NSError *aerr = nil;
        BOOL catOk = [as setCategory:AVAudioSessionCategoryPlayback error:&aerr];
        float vol = as.outputVolume;

        MPRemoteCommandCenter *cc = [MPRemoteCommandCenter sharedCommandCenter];
        BOOL ccOk = (cc && cc.playCommand && cc.pauseCommand && cc.nextTrackCommand);

        dlopen("/System/Library/PrivateFrameworks/ManagedConfiguration.framework/ManagedConfiguration", RTLD_LAZY);
        Class mc = NSClassFromString(@"MCProfileConnection");
        id prof = (mc && [mc respondsToSelector:NSSelectorFromString(@"sharedConnection")])
                  ? [mc performSelector:NSSelectorFromString(@"sharedConnection")] : nil;
        BOOL mcOk = NO;
        BOOL passcode = NO;
        NSInteger maxInact = -1;
        if (prof) {
            SEL sp = NSSelectorFromString(@"isPasscodeSet");
            SEL sr = NSSelectorFromString(@"effectiveValueForSetting:");
            if ([prof respondsToSelector:sp] && [prof respondsToSelector:sr]) {
                mcOk = YES;
                passcode = ((BOOL (*)(id, SEL))[prof methodForSelector:sp])(prof, sp);
                id val = [prof performSelector:sr withObject:@"maxInactivity"];
                if ([val isKindOfClass:[NSNumber class]]) maxInact = [val integerValue];
            }
        }

        MPMediaLibraryAuthorizationStatus mauth = [MPMediaLibrary authorizationStatus];
        void *vt = dlopen("/System/Library/Frameworks/VideoToolbox.framework/VideoToolbox", RTLD_LAZY);
        BOOL vtOk = vt && dlsym(vt, "VTDecompressionSessionCreate") != NULL;

        printf("{\n"
               "  \"model\": \"%s\",\n"
               "  \"ios\": \"%s\",\n"
               "  \"screen_px\": [%.0f, %.0f],\n"
               "  \"screen_scale\": %.1f,\n"
               "  \"brightness_readable\": true,\n"
               "  \"brightness\": %.3f,\n"
               "  \"audio_playback_category_ok\": %s,\n"
               "  \"output_volume\": %.3f,\n"
               "  \"battery_level\": %.3f,\n"
               "  \"battery_state\": %ld,\n"
               "  \"timezone\": \"%s\",\n"
               "  \"remote_command_center_ok\": %s,\n"
               "  \"mc_profile_ok\": %s,\n"
               "  \"passcode_set\": %s,\n"
               "  \"auto_lock_max_inactivity\": %ld,\n"
               "  \"media_library_auth_status\": %ld,\n"
               "  \"videotoolbox_public_ok\": %s\n"
               "}\n",
               [[dev model] UTF8String], [[dev systemVersion] UTF8String],
               [UIScreen mainScreen].nativeBounds.size.width,
               [UIScreen mainScreen].nativeBounds.size.height,
               [UIScreen mainScreen].scale,
               [UIScreen mainScreen].brightness,
               catOk ? "true" : "false", vol,
               batt, (long)bstate,
               [tz UTF8String],
               ccOk ? "true" : "false",
               mcOk ? "true" : "false",
               passcode ? "true" : "false",
               (long)maxInact,
               (long)mauth,
               vtOk ? "true" : "false");
        return 0;
    }
}

static int cmd_save_resume(const char *stdir)
{
    @autoreleasepool {
        char linkf[512];
        snprintf(linkf, sizeof(linkf), "%s/link.shm", stdir);
        /* Deliberately do NOT set NANO7_MEDIA to verify standalone App A1 keep-awake fix */
        unsetenv("NANO7_MEDIA");
        double t0 = now_s(), lang = -1;
        start_qemu(stdir, linkf, NO, NULL);
        double boot = wait_boot_home(t0, &lang);
        if (boot < 0) { printf("{\"error\":\"boot timeout\"}\n"); return 1; }

        /* Verify A1 keep-awake works for 25s (>20s RetailOS dim) without NANO7_MEDIA */
        for (int i = 0; i < 5; i++) {
            sleep_ms(5000);
            send_activity();
        }
        BOOL still_home = (detect_screen() == 1);

        /* Test atomic slot0 save + pause */
        double ts0 = now_s();
        int save_ok = nano_ios_save_and_pause(1);
        double save_s = now_s() - ts0;

        /* 10x Pause / Resume cycles (B.4) */
        int pr_ok = 0;
        double pr_total_ms = 0;
        for (int i = 0; i < 10; i++) {
            double tr0 = now_s();
            nano_ios_set_paused(0);
            uint64_t f0 = g_frames;
            /* Swipe to page 2 on even, page 1 on odd */
            if (i % 2 == 0) swipe_measure(200, 300, 40, 300, 500, NULL, NULL);
            else swipe_measure(40, 300, 200, 300, 500, NULL, NULL);
            int want = (i % 2 == 0) ? 2 : 1;
            if (g_frames > f0 && detect_screen() == want) pr_ok++;
            pr_total_ms += (now_s() - tr0) * 1000.0;
            nano_ios_set_paused(1);
            sleep_ms(200);
        }
        /* Resume, go to page 2, and save final slot0 for cold reload test */
        nano_ios_set_paused(0);
        swipe_measure(200, 300, 40, 300, 600, NULL, NULL);
        int page_before_save = detect_screen();
        double ts1 = now_s();
        int save2_ok = nano_ios_save_and_pause(1);
        double save2_s = now_s() - ts1;

        printf("{\"boot_home_s\":%.3f,\"language_s\":%.3f,\"keepawake_25s_no_env\":%s,"
               "\"save1_ok\":%d,\"save1_s\":%.3f,\"pause_resume_10x\":%d,"
               "\"page_before_save\":%d,\"save2_ok\":%d,\"save2_s\":%.3f,"
               "\"rss_mb\":%.1f}\n",
               boot, lang, still_home ? "true" : "false",
               save_ok, save_s, pr_ok, page_before_save, save2_ok, save2_s,
               rss_bytes() / (1024.0 * 1024.0));
        fflush(stdout);
        _exit(0);
    }
}

static int cmd_reload(const char *stdir)
{
    @autoreleasepool {
        char linkf[512];
        snprintf(linkf, sizeof(linkf), "%s/link-reload.shm", stdir);
        double t0 = now_s();
        start_qemu(stdir, linkf, YES, NULL);
        double first_s = -1, page2_s = -1;
        while (now_s() - t0 < 20.0) {
            if (first_s < 0 && g_firstFrameT > 0) first_s = g_firstFrameT - t0;
            if (detect_screen() == 2) { page2_s = now_s() - t0; break; }
            sleep_ms(20);
        }
        /* Verify interactive after reload: swipe back to page 1 */
        int frames = 0; double span = 0;
        double fps = swipe_measure(40, 300, 200, 300, 900, &frames, &span);
        int after_screen = detect_screen();
        printf("{\"reload_first_frame_s\":%.3f,\"reload_page2_s\":%.3f,"
               "\"swipe_back_fps\":%.2f,\"swipe_back_frames\":%d,\"after_screen\":%d,"
               "\"rss_mb\":%.1f}\n",
               first_s, page2_s, fps, frames, after_screen,
               rss_bytes() / (1024.0 * 1024.0));
        fflush(stdout);
        _exit(0);
    }
}

static void dismiss_tutorial_if_any(void)
{
    if (nearRGB(50, 244, 62, 72, 97) || nearRGB(120, 260, 96, 108, 137)) {
        tap(120, 244);
        sleep_ms(600);
    }
}

static BOOL is_home_like(void)
{
    /* RetailOS Home pages have dark grey (#3b3b3b) background at bottom bar */
    return nearRGB(10, 422, 59, 59, 59) && nearRGB(230, 422, 59, 59, 59);
}

static void return_home(void)
{
    dismiss_tutorial_if_any();
    for (int tries = 0; tries < 4; tries++) {
        press_home();
        for (int w = 0; w < 18; w++) {
            sleep_ms(100);
            if (is_home_like()) return;
        }
        dismiss_tutorial_if_any();
        swipe_measure(20, 250, 225, 250, 600, NULL, NULL);
        if (is_home_like()) return;
    }
}

/* The resident app adds its seven extra pages only after the initial
 * two-page grid appears. Never count a wrapped page as another app. */
static int grid_page(void)
{
    if (!is_home_like()) return 0;
    int page = 0;
    for (int i = 0; i < 9; ++i) {
        int x = 63 + 14*i;
        if (nearRGB(x,421,255,255,255)) {
            if (page) return 0;
            page = i+1;
        } else if (!nearRGB(x,421,170,170,170)) return 0;
    }
    return page;
}

static BOOL reach_page(int target)
{
    for (int tries = 0; tries < 14; tries++) {
        int p = grid_page();
        if (p == target) {
            sleep_ms(380);
            if (grid_page() == target) return YES;
            continue;
        }
        if (!p) {
            dismiss_tutorial_if_any();
            press_home();
            sleep_ms(1050);
        } else {
            if (p == target+1) swipe_measure(40,300,200,300,750,NULL,NULL);
            else swipe_measure(200,300,40,300,750,NULL,NULL);
        }
    }
    return NO;
}

static int cmd_grid(const char *outdir, int count, char **numbers)
{
    @autoreleasepool {
        NSString *out = [NSString stringWithUTF8String:outdir];
        if (mkdir(outdir,0700)) return 2;
        char linkf[512];
        snprintf(linkf,sizeof(linkf),"%s/link.shm",outdir);
        double t0 = now_s();
        start_qemu(outdir,linkf,NO,"/var/mobile/nanoonse/apps");
        if (wait_boot_home(t0,NULL)<0) return 3;
        /* The first Settings launch registers the resident apps. */
        sleep_ms(1500);
        send_activity();
        swipe_measure(200,300,40,300,1000,NULL,NULL);
        if (detect_screen() != 2 && grid_page()!=2) return 5;
        tap(180,80);
        sleep_ms(4200);
        dismiss_tutorial_if_any();
        save_png([out stringByAppendingPathComponent:@"settings.png"]);
        press_home();
        sleep_ms(1400);
        BOOL selected[47] = { NO };
        for (int i=0; i<count; i++) {
            char *end;
            long n=strtol(numbers[i],&end,10);
            if (*end || n<1 || n>46 || selected[n]) return 6;
            selected[n]=YES;
        }
        int changed = 0, attempted = 0;
        for (int pg=2; pg<=9; ++pg) {
            for (int slot=(pg==2 ? 2 : 0); slot<6; ++slot) {
                int number = (pg-2)*6 + slot - 1;
                if (count && !selected[number]) continue;
                attempted++;
                send_activity();
                if (!reach_page(pg)) {
                    save_png([out stringByAppendingPathComponent:@"lost.png"]);
                    fprintf(stdout,"lost page=%d slot=%d\n",pg,slot);
                    fflush(stdout);
                    _exit(4);
                }
                if (slot==(pg==2 ? 2 : 0))
                    save_png([out stringByAppendingFormat:@"/page-%d.png",pg]);
                pthread_mutex_lock(&g_lock);
                g_measuring=1;
                g_measFrames=0;
                pthread_mutex_unlock(&g_lock);
                tap(60+120*(slot%2),80+130*(slot/2));
                sleep_ms(1550);
                pthread_mutex_lock(&g_lock);
                g_measuring=0;
                int frames=g_measFrames;
                double span=g_measLast-g_measFirst;
                pthread_mutex_unlock(&g_lock);
                int after=grid_page();
                save_png([out stringByAppendingFormat:@"/app-%02d.png",number]);
                if (!after && frames>=4) changed++;
                printf("app=%02d page=%d slot=%d after=%d frames=%d fps=%.2f\n",
                       number,pg,slot,after,frames,frames>=4 && span>0 ? (frames-1)/span : 0);
                fflush(stdout);
                if (!after) { press_home(); sleep_ms(1600); }
            }
        }
        printf("left_grid=%d/%d; review screenshots\n",changed,attempted);
        fflush(stdout);
        _exit(changed==attempted && attempted==(count ? count : 46) ? 0 : 1);
    }
}

/* Use only an explicitly provided synthetic test library, never iOS Media. */
static int cmd_fixture(const char *dir, BOOL film)
{
    @autoreleasepool {
        if (!getenv("NANO7_MEDIA") || strcmp(getenv("NANO7_MEDIA"),
             "/var/mobile/nanoonse/av/media") || mkdir(dir,0700)) return 2;
        NSString *base = [NSString stringWithUTF8String:dir];
        char path[512];
        snprintf(path,sizeof(path),"%s/link.shm",dir);
        double start=now_s();
        start_qemu(dir,path,NO,NULL);
        if (wait_boot_home(start,NULL)<0 || !g_link) return 3;
        /* Allow the 30 s TOUCH_WAIT in nano7_media.c after setup. */
        for (int i=0;i<11;i++) { send_activity(); sleep_ms(4000); }
        save_png([base stringByAppendingPathComponent:@"home.png"]);
        tap(film ? 175 : 60,65);
        sleep_ms(3300);
        save_png([base stringByAppendingPathComponent:@"first.png"]);
        dismiss_tutorial_if_any();
        send_activity();
        tap(120,film ? 60 : 290);
        sleep_ms(3100);
        save_png([base stringByAppendingPathComponent:@"list.png"]);
        if (g_link->g_play!=NANO7_PLAY_PLAYING) {
            tap(120,film ? 57 : 192);
            sleep_ms(3100);
        }
        send_activity();
        save_png([base stringByAppendingPathComponent:@"playing.png"]);
        int playing=0, video=0;
        uint32_t pos0=g_link->g_pos_ms;
        double begin=now_s();
        pthread_mutex_lock(&g_lock);
        uint64_t frames=g_frames;
        pthread_mutex_unlock(&g_lock);
        for (int i=0;i<50;i++) {
            sleep_ms(100);
            playing += g_link->g_play==NANO7_PLAY_PLAYING;
            video += !!g_link->g_film;
        }
        pthread_mutex_lock(&g_lock);
        double fps=(g_frames-frames)/(now_s()-begin);
        pthread_mutex_unlock(&g_lock);
        uint32_t pos1=g_link->g_pos_ms;
        save_png([base stringByAppendingPathComponent:@"end.png"]);
        printf("fixture film=%d playing=%d/50 video=%d/50 start=%u end=%u lcd_fps=%.2f\n",
                film,playing,video,pos0,pos1,fps);
        fflush(stdout);
        _exit(playing==50 && video==(film?50:0) && pos1>pos0 ? 0 : 1);
    }
}

static int cmd_apps(const char *outdir)
{
    @autoreleasepool {
        NSString *out = [NSString stringWithUTF8String:outdir];
        [[NSFileManager defaultManager] createDirectoryAtPath:out withIntermediateDirectories:YES attributes:nil error:NULL];
        char linkf[512];
        snprintf(linkf, sizeof(linkf), "%s/link.shm", outdir);
        const char *appsDir = "/var/mobile/nanoonse/apps";
        double t0 = now_s(), lang = -1;
        start_qemu(outdir, linkf, NO, appsDir);
        double boot = wait_boot_home(t0, &lang);
        if (boot < 0) { printf("{\"error\":\"boot timeout\"}\n"); return 1; }
        sleep_ms(1200);
        send_activity();
        save_png([out stringByAppendingPathComponent:@"home-p1.png"]);

        const char *p1_names[6] = { "Music", "Videos", "Fitness", "Podcasts", "Photos", "Radio" };
        const int gx[6] = { 60, 180, 60, 180, 60, 180 };
        const int gy[6] = { 80, 80, 210, 210, 340, 340 };
        printf("{\"boot_home_s\":%.3f,\"builtin\":[", boot);
        for (int i = 0; i < 6; i++) {
            send_activity();
            uint64_t h0 = frame_hash();
            pthread_mutex_lock(&g_lock); g_measuring = 1; g_measFrames = 0; pthread_mutex_unlock(&g_lock);
            tap(gx[i], gy[i]);
            sleep_ms(1600);
            pthread_mutex_lock(&g_lock); g_measuring = 0; int f = g_measFrames; double sp = g_measLast - g_measFirst; pthread_mutex_unlock(&g_lock);
            dismiss_tutorial_if_any();
            uint64_t h1 = frame_hash();
            double fps = (f >= 4 && sp > 0) ? (f - 1) / sp : 0.0;
            save_png([out stringByAppendingFormat:@"/builtin-%s.png", p1_names[i]]);
            printf("%s{\"name\":\"%s\",\"changed\":%s,\"frames\":%d,\"fps\":%.2f}",
                   i ? "," : "", p1_names[i], (h1 != h0) ? "true" : "false", f, fps);
            return_home();
            sleep_ms(400);
        }
        printf("],\"pages\":[");
        int ext_opened = 0, ext_changed = 0;
        uint64_t prev_pg_hash = frame_hash();
        for (int pg = 2; pg <= 11; pg++) {
            send_activity();
            int sf = 0; double ssp = 0;
            double sfps = swipe_measure(200, 300, 40, 300, 800, &sf, &ssp);
            uint64_t pg_hash = frame_hash();
            if (pg_hash == prev_pg_hash) break;
            prev_pg_hash = pg_hash;
            save_png([out stringByAppendingFormat:@"/home-p%d.png", pg]);
            int opened_this_page = 0;
            for (int slot = 0; slot < 6; slot++) {
                if (nearRGB(gx[slot], gy[slot], 59, 59, 59) && nearRGB(gx[slot]+15, gy[slot]+15, 59, 59, 59))
                    continue;
                send_activity();
                uint64_t h0 = frame_hash();
                pthread_mutex_lock(&g_lock); g_measuring = 1; g_measFrames = 0; pthread_mutex_unlock(&g_lock);
                tap(gx[slot], gy[slot]);
                sleep_ms(1400);
                pthread_mutex_lock(&g_lock); g_measuring = 0; int f = g_measFrames; double sp = g_measLast - g_measFirst; pthread_mutex_unlock(&g_lock);
                dismiss_tutorial_if_any();
                uint64_t h1 = frame_hash();
                double afps = (f >= 4 && sp > 0) ? (f - 1) / sp : 0.0;
                (void)afps;
                if (pg == 2 && slot < 2) {
                    save_png([out stringByAppendingFormat:@"/builtin-%s.png", slot == 0 ? "Clock" : "Settings"]);
                } else {
                    ext_opened++;
                    if (h1 != h0) ext_changed++;
                    if (ext_opened <= 8 || ext_opened == 24 || ext_opened == 46) {
                        save_png([out stringByAppendingFormat:@"/app-%02d.png", ext_opened]);
                    }
                }
                opened_this_page++;
                return_home();
                sleep_ms(300);
                /* If Home took us back to page 1, swipe back to pg */
                if (detect_screen() == 1 && pg > 1) {
                    for (int k = 1; k < pg; k++) {
                        swipe_measure(200, 300, 40, 300, 450, NULL, NULL);
                    }
                }
            }
            printf("%s{\"page\":%d,\"swipe_fps\":%.2f,\"slots_opened\":%d}",
                   pg > 2 ? "," : "", pg, sfps, opened_this_page);
            if (opened_this_page == 0) break;
        }
        printf("],\"external_opened\":%d,\"external_changed\":%d,\"rss_mb\":%.1f}\n",
               ext_opened, ext_changed, rss_bytes() / (1024.0 * 1024.0));
        fflush(stdout);
        _exit(0);
    }
}

static int cmd_idle10m(const char *outdir)
{
    @autoreleasepool {
        char linkf[512];
        snprintf(linkf, sizeof(linkf), "%s/link.shm", outdir);
        double t0 = now_s(), lang = -1;
        start_qemu(outdir, linkf, NO, NULL);
        double boot = wait_boot_home(t0, &lang);
        if (boot < 0) { printf("{\"error\":\"boot timeout\"}\n"); return 1; }
        printf("boot_home_s=%.3f\n", boot);
        fflush(stdout);
        double c0 = cpu_s(), w0 = now_s();
        for (int m = 1; m <= 10; m++) {
            double cm0 = cpu_s(), wm0 = now_s();
            for (int k = 0; k < 12; k++) {
                sleep_ms(5000);
                send_activity();
            }
            double cm1 = cpu_s(), wm1 = now_s();
            printf("min=%2d cpu_pct=%.2f avg_cpu_pct=%.2f rss_mb=%.1f screen=%d\n",
                   m, (cm1 - cm0) * 100.0 / (wm1 - wm0),
                   (cm1 - c0) * 100.0 / (wm1 - w0),
                   rss_bytes() / (1024.0 * 1024.0), detect_screen());
            fflush(stdout);
        }
        _exit(0);
    }
}

static int cmd_soak40m(const char *outdir)
{
    @autoreleasepool {
        char linkf[512];
        snprintf(linkf, sizeof(linkf), "%s/link.shm", outdir);
        double t0 = now_s(), lang = -1;
        start_qemu(outdir, linkf, NO, NULL);
        double boot = wait_boot_home(t0, &lang);
        if (boot < 0) { printf("{\"error\":\"boot timeout\"}\n"); return 1; }
        /* Open Settings once and dismiss first-time tutorial */
        swipe_measure(200, 300, 40, 300, 800, NULL, NULL);
        tap(180, 80);
        sleep_ms(3200);
        if (nearRGB(50, 244, 62, 72, 97) || nearRGB(120, 260, 96, 108, 137)) {
            tap(120, 244);
            sleep_ms(600);
        }
        press_home();
        sleep_ms(800);
        if (detect_screen() == 2) swipe_measure(40, 300, 200, 300, 600, NULL, NULL);

        printf("soak40m_start boot_home_s=%.3f\n", boot);
        fflush(stdout);
        double soak0 = now_s();
        int round = 0;
        while (now_s() - soak0 < 40.0 * 60.0) {
            round++;
            double rc0 = cpu_s(), rw0 = now_s();
            send_activity();
            int f1 = 0, f2 = 0, f3 = 0; double s1 = 0, s2 = 0, s3 = 0;
            /* Home P1 -> P2 */
            double fps_p2 = swipe_measure(200, 300, 40, 300, 700, &f1, &s1);
            /* Open Clock, watch 1.5s, Home */
            tap(60, 80); sleep_ms(1500); press_home(); sleep_ms(700);
            /* Open Settings, scroll down + up, Home */
            tap(180, 80); sleep_ms(1200);
            double fps_sc = swipe_measure(120, 350, 120, 100, 1500, &f2, &s2);
            swipe_measure(120, 120, 120, 350, 900, NULL, NULL);
            press_home(); sleep_ms(700);
            /* Home P2 -> P1 */
            double fps_p1 = swipe_measure(40, 300, 200, 300, 700, &f3, &s3);
            /* Open Music, wait 1.5s, Home */
            tap(60, 80); sleep_ms(1500); press_home(); sleep_ms(700);
            double elapsed_m = (now_s() - soak0) / 60.0;
            double rcpu = (cpu_s() - rc0) * 100.0 / (now_s() - rw0);
            if (round == 1 || round % 10 == 0 || elapsed_m >= 39.8) {
                printf("t=%.1fm round=%d p2_fps=%.2f(%df) sc_fps=%.2f(%df) p1_fps=%.2f(%df) cpu=%.1f%% rss=%.1fMB\n",
                       elapsed_m, round, fps_p2, f1, fps_sc, f2, fps_p1, f3, rcpu,
                       rss_bytes() / (1024.0 * 1024.0));
                fflush(stdout);
            }
        }
        printf("soak40m_done rounds=%d total_m=%.2f rss=%.1fMB\n",
               round, (now_s() - soak0) / 60.0, rss_bytes() / (1024.0 * 1024.0));
        fflush(stdout);
        _exit(0);
    }
}

int main(int argc, char **argv)
{
    setvbuf(stdout, NULL, _IONBF, 0);
    if (argc >= 2 && !strcmp(argv[1], "probe-ios15")) return cmd_probe_ios15();
    if (argc >= 3 && !strcmp(argv[1], "save-resume")) return cmd_save_resume(argv[2]);
    if (argc >= 3 && !strcmp(argv[1], "reload")) return cmd_reload(argv[2]);
    if (argc == 3 && !strcmp(argv[1], "film")) return cmd_fixture(argv[2], YES);
    if (argc == 3 && !strcmp(argv[1], "audio")) return cmd_fixture(argv[2], NO);
    if (argc >= 3 && !strcmp(argv[1], "grid")) return cmd_grid(argv[2],argc-3,argv+3);
    if (argc >= 3 && !strcmp(argv[1], "apps")) return cmd_apps(argv[2]);
    if (argc >= 3 && !strcmp(argv[1], "idle10m")) return cmd_idle10m(argv[2]);
    if (argc >= 3 && !strcmp(argv[1], "soak40m")) return cmd_soak40m(argv[2]);
    fprintf(stderr, "usage: se-accept <probe-ios15|save-resume|reload|apps|grid|film|audio|idle10m|soak40m> [dir]\n");
    return 2;
}
