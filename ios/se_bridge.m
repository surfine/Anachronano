// SPDX-License-Identifier: MIT
/*
 * se_bridge.m -- iPhone SE (arm64 iOS 15) in-process QEMU bridge.
 *
 * Links both libnanoqemu.a (JIT) and libnanoqemu_tcti.a (TCTI fallback) into
 * one arm64 binary so the app launches with JIT under TrollStore
 * (dynamic-codesigning) or Dopamine, and transparently falls back to TCTI with
 * an on-screen notice when JIT is unavailable.
 *
 * MRC (-fno-objc-arc) to match the rest of ios/.
 */
#if defined(__aarch64__)

#import "se_bridge.h"
#import "se_jit.h"
#import "nano_boot.h"
#import "nano6_disk.h"
#import "link.h"
#import "se_bench.h"
#import "modern_disk.h"
#import <AVFoundation/AVFoundation.h>
#import <IOSurface/IOSurfaceRef.h>
#import <MediaPlayer/MediaPlayer.h>
#import <arm_neon.h>
#include <mach/mach.h>
#include <mach/vm_map.h>
#include <pthread.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <unistd.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <libkern/OSCacheControl.h>
#include <dlfcn.h>
#include "../tools/se/nano7_iosapp.h"

extern int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);
#define NANO_CS_OPS_STATUS            0u
#define NANO_CS_OPS_ENTITLEMENTS_BLOB 7u
#define NANO_CS_DEBUGGED              0x10000000u

#define SE_LCD_W_DEFAULT 240
#define SE_LCD_H_DEFAULT 432
#define SE_NSURF    4

#ifdef NANO_TCTI_ONLY
static const int g_useTcti = 1;
#else
static int g_useTcti;
#endif
static int g_model = -1;
static int g_lcdW = SE_LCD_W_DEFAULT;
static int g_lcdH = SE_LCD_H_DEFAULT;
static int g_surfW;
static int g_surfH;
static _Atomic int g_started;
static _Atomic int g_ready;
static int g_split;
static BOOL g_forced;
static BOOL g_bench;
static _Atomic int g_paused;
static BOOL g_manualPause, g_service;
static char g_linkPath[512], g_link6Path[512];
static char g_audioPath[512];

static IOSurfaceRef g_surf[SE_NSURF];
static int g_surfIdx;
static int g_lentIdx = -1;
static const uint32_t *g_lentFb;
static uint32_t *g_lentBase;
static CALayer *g_directLayer;
static void (^g_onFirstFrame)(void);
static int g_firstFrameSent;

static double g_startWall;
static _Atomic double g_firstFrameWall;
static _Atomic uint64_t g_frameCount;
static double g_frameTimes[256];
static uint32_t g_frameTimeIdx;
static UISlider *g_volSlider;

/* Identity, heartbeat and save state for b0-status.json (schema 2). */
static char g_buildId[80];
static char g_launchId[80];
static char g_runId[96];
static char g_nanoDir[PATH_MAX];
static int g_jitSelfTest = -1;
static int g_loadRejected;
static int g_saveState;        /* 0 none, 1 saving, 2 committed, 3 failed */
static int g_saveGen;
static double g_saveLastMs;
static int g_heartbeat;
static NSTimer *g_hbTimer;

/* Runs before the QEMU library's own constructors: nano7_media reads
 * NANO7_MEDIA once at load time.  A media folder kept in Documents/nano
 * (media-dir.txt, or a "media" directory) is mounted for the guest, the same
 * way touch 4 starts QEMU with NANO7_MEDIA. */
static void se_media_env_early(void)
{
    const char *e = getenv("NANO7_MEDIA");
    const char *home = getenv("HOME");
    char p[PATH_MAX], line[PATH_MAX], canon[PATH_MAX];
    struct stat st;
    FILE *f;

    if ((e && *e) || !home || !*home) return;
    snprintf(p, sizeof p, "%s/Documents/nano/media-dir.txt", home);
    f = fopen(p, "r");
    if (f) {
        if (fgets(line, sizeof line, f)) {
            size_t n = strlen(line);
            while (n && (unsigned char)line[n - 1] <= ' ') line[--n] = 0;
            if (n && stat(line, &st) == 0 && S_ISDIR(st.st_mode)) {
                setenv("NANO7_MEDIA", realpath(line, canon) ? canon : line, 1);
            }
        }
        fclose(f);
        e = getenv("NANO7_MEDIA");
        if (e && *e) return;
    }
    snprintf(p, sizeof p, "%s/Documents/nano", home);
    mkdir(p, 0700);
    snprintf(p, sizeof p, "%s/Documents/nano/media", home);
    mkdir(p, 0700);
    if (stat(p, &st) == 0 && S_ISDIR(st.st_mode))
        setenv("NANO7_MEDIA", realpath(p, canon) ? canon : p, 1);
}

__attribute__((constructor)) static void se_media_env_ctor(void)
{
    se_media_env_early();
}

static void ensureIpcPaths(void)
{
    if (g_linkPath[0]) return;
    NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                          NSUserDomainMask, YES)
                         objectAtIndex:0];
    NSString *ipc = [docs stringByAppendingPathComponent:@"nano/.ipc"];
    [[NSFileManager defaultManager] createDirectoryAtPath:ipc
                              withIntermediateDirectories:YES
                                               attributes:nil error:NULL];
    snprintf(g_linkPath, sizeof(g_linkPath), "file:%s/link.shm", [ipc UTF8String]);
    snprintf(g_link6Path, sizeof(g_link6Path), "file:%s/link6.shm", [ipc UTF8String]);
    snprintf(g_audioPath, sizeof(g_audioPath), "file:%s/audio.shm", [ipc UTF8String]);
}

const char *nano_se_link_path(void)
{
    ensureIpcPaths();
    return nano_se_model() == NANO_MODEL_NANO6 ? g_link6Path : g_linkPath;
}

const char *nano_se_audio_path(void)
{
    ensureIpcPaths();
    return g_audioPath;
}

#ifndef NANO_TCTI_ONLY
/* Check safely via csops() whether this process is allowed to map/execute
 * dynamic code (LiveContainer+StikDebug / AltJIT / SideJIT / Xcode debugger
 * via CS_DEBUGGED, or TrollStore / jailbreak via dynamic-codesigning).
 * Returning 0 skips all PROT_EXEC probes so stock iOS 15-27 / LiveContainer
 * without JIT falls back to TCTI with zero risk of SIGKILL or EXC_BAD_ACCESS. */
static int se_jit_permission(void)
{
    uint32_t flags = 0;
    if (csops(getpid(), NANO_CS_OPS_STATUS, &flags, sizeof(flags)) == 0 &&
        (flags & NANO_CS_DEBUGGED)) {
        return 2;
    }
    struct {
        uint32_t magic;
        uint32_t length;
        char xml[16384];
    } blob;
    memset(&blob, 0, sizeof(blob));
    if (csops(getpid(), NANO_CS_OPS_ENTITLEMENTS_BLOB, &blob, sizeof(blob) - 1) == 0) {
        blob.xml[sizeof(blob.xml) - 1] = '\0';
        if (strstr(blob.xml, "dynamic-codesigning") != NULL) {
            return 1;
        }
    }
    return 0;
}
#endif

int nano_se_can_jit(void)
{
#ifdef NANO_TCTI_ONLY
    nano_se_jit_mark_launch_ok();
    return 0;
#else
    g_jitSelfTest = 0;
    if (nano_se_jit_skip_jit()) {
        nano_se_jit_log("can_jit: skipped (%s)", nano_se_jit_status_line());
        nano_se_jit_mark_launch_ok();
        return 0;
    }
    /* iOS 26+ TXM: never execute a probe mapping. Need StikDebug + universal.js. */
    if (nano_se_jit_needs_txm()) {
        int ok = nano_se_jit_prepare_txm(32u << 20);
        if (ok) {
            g_split = 1;
            g_jitSelfTest = 1;
        }
        nano_se_jit_log("can_jit txm: %s", nano_se_jit_status_line());
        nano_se_jit_mark_launch_ok();
        return ok;
    }
    int perm = se_jit_permission();
    if (!perm) {
        nano_se_jit_mark_launch_ok();
        return 0;
    }
    size_t sz = (size_t)getpagesize();
    nano_se_jit_mark_trying();
    /* On A12+ / APRR devices (including iOS 15-27 LiveContainer+StikDebug or
     * A12+ TrollStore), MAP_JIT with pthread_jit_write_protect_np works cleanly. */
    typedef int (*jit_wp_supported_fn)(void);
    typedef void (*jit_wp_fn)(int);
    jit_wp_supported_fn wp_supported = (jit_wp_supported_fn)dlsym(RTLD_DEFAULT, "pthread_jit_write_protect_supported_np");
    jit_wp_fn wp_set = (jit_wp_fn)dlsym(RTLD_DEFAULT, "pthread_jit_write_protect_np");
    if (perm == 2 && wp_supported && wp_set && wp_supported()) {
        void *jit = mmap(NULL, sz, PROT_READ | PROT_WRITE | PROT_EXEC,
                         MAP_PRIVATE | MAP_ANONYMOUS | MAP_JIT, -1, 0);
        if (jit != MAP_FAILED) {
            uint32_t code[2] = { 0x52800540u, 0xd65f03c0u }; /* mov w0,#42; ret */
            wp_set(0);
            memcpy(jit, code, sizeof(code));
            wp_set(1);
            sys_icache_invalidate(jit, sizeof(code));
            int ok = (((int (*)(void))jit)() == 42);
            munmap(jit, sz);
            if (ok) { g_split = 0; g_jitSelfTest = 1; nano_se_jit_mark_launch_ok(); return 1; }
        }
    }
    /* On A9-A11 (iPhone SE iOS 15), MAP_JIT returns EINVAL and plain RWX faults
     * on exec; split W^X (vm_remap + mprotect RX) works with dynamic-codesigning. */
    void *rw = mmap(NULL, sz, PROT_READ | PROT_WRITE,
                    MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (rw != MAP_FAILED) {
        vm_address_t rx = 0;
        vm_prot_t cur = 0, max = 0;
        kern_return_t kr = vm_remap(mach_task_self(), &rx, sz, 0,
                                    VM_FLAGS_ANYWHERE, mach_task_self(),
                                    (vm_address_t)rw, FALSE,
                                    &cur, &max, VM_INHERIT_NONE);
        if (kr == KERN_SUCCESS) {
            int ok = (mprotect((void *)rx, sz, PROT_READ | PROT_EXEC) == 0);
            if (ok) {
                uint32_t code[2] = { 0x52800540u, 0xd65f03c0u }; /* mov w0,#42; ret */
                memcpy(rw, code, sizeof(code));
                sys_icache_invalidate((void *)rx, sizeof(code));
                ok = (((int (*)(void))(void *)rx)() == 42);
            }
            munmap((void *)rx, sz);
            munmap(rw, sz);
            if (ok) { g_split = 1; g_jitSelfTest = 1; nano_se_jit_mark_launch_ok(); return 1; }
        } else {
            munmap(rw, sz);
        }
    }
    /* Fallback for A12+ / APRR devices with dynamic-codesigning (TrollStore). */
    void *jit = mmap(NULL, sz, PROT_NONE,
                     MAP_PRIVATE | MAP_ANONYMOUS | MAP_JIT, -1, 0);
    if (jit != MAP_FAILED) {
        int ok = (mprotect(jit, sz, PROT_READ | PROT_WRITE | PROT_EXEC) == 0);
        if (ok) {
            uint32_t code[2] = { 0x52800540u, 0xd65f03c0u };
            if (wp_supported && wp_set && wp_supported()) wp_set(0);
            memcpy(jit, code, sizeof(code));
            if (wp_supported && wp_set && wp_supported()) wp_set(1);
            sys_icache_invalidate(jit, sizeof(code));
            ok = (((int (*)(void))jit)() == 42);
        }
        munmap(jit, sz);
        if (ok) g_jitSelfTest = 1;
        nano_se_jit_mark_launch_ok();
        return ok;
    }
    nano_se_jit_mark_launch_ok();
    return 0;
#endif
}

static BOOL forceTctiRequested(NSString *nanoDir);

int nano_se_waiting_for_jit(void)
{
#ifdef NANO_TCTI_ONLY
    return 0;
#else
    if (nano_se_jit_skip_jit() || !nano_se_jit_has_get_task_allow()) return 0;
    NSString *dir = nano_se_model_dir(nano_se_model());
    if (forceTctiRequested(dir) ||
        [[NSFileManager defaultManager] fileExistsAtPath:[dir stringByAppendingPathComponent:@"b0"]])
        return 0;
    if (nano_se_jit_needs_txm())
        return !nano_se_jit_rx_region(0) &&
               !(nano_se_jit_traced() && nano_se_jit_cs_debugged());
    if (nano_se_jit_cs_debugged() || nano_se_jit_has_dynamic_codesigning())
        return 0;
    return nano_se_jit_has_get_task_allow();
#endif
}

int nano_se_forced_tcti(void) { return g_forced; }
int nano_se_benchmarking(void) { return g_bench; }

int nano_se_using_tcti(void)
{
    return g_useTcti;
}

static BOOL forceTctiRequested(NSString *nanoDir)
{
    for (NSString *arg in [[NSProcessInfo processInfo] arguments]) {
        if ([arg isEqualToString:@"-nanoForceTCTI"]) return YES;
    }
    NSString *flag = [nanoDir stringByAppendingPathComponent:@"force-tcti"];
    return [[NSFileManager defaultManager] fileExistsAtPath:flag];
}

static NSString *seFirstExisting(NSString *dir, NSArray *names)
{
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *name in names) {
        NSString *p = [dir stringByAppendingPathComponent:name];
        if ([fm fileExistsAtPath:p]) return p;
    }
    return nil;
}

NSString *nano_se_model_dir(int model)
{
    NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                          NSUserDomainMask, YES)
                         objectAtIndex:0];
    return [docs stringByAppendingPathComponent:(model == NANO_MODEL_NANO6 ? @"nano6" : @"nano")];
}

int nano_se_model_ready(int model)
{
    NSString *dir = nano_se_model_dir(model);
    if (model == NANO_MODEL_NANO6) {
        return seFirstExisting(dir, @[@"n6g_bootrom.bin", @"bootrom.bin"]) != nil &&
               seFirstExisting(dir, nano6Service() ? @[nano6Loader()] : @[nano6Loader(), @"dfu.bin"]) != nil &&
               seFirstExisting(dir, @[nano6Image()]) != nil &&
               seFirstExisting(dir, @[@"nand-full2.bin", @"nand.n6pg", @"nand.factory.n6pg", @"nand.bin"]) != nil;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL hasNand = [fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"nand.factory.n7pg"]] ||
                   [fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"nand.n7pg"]];
    return [fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"vrom_skip2.bin"]] &&
           [fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"N31.bootloader.rb3"]] &&
           [fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"gid.tab"]] &&
           hasNand;
}

static void seSyncModelDims(int model)
{
    g_lcdW = 240;
    g_lcdH = (model == NANO_MODEL_NANO6) ? 240 : 432;
}

int nano_se_model(void)
{
    if (g_model < 0) {
        NSArray *args = [[NSProcessInfo processInfo] arguments];
        for (NSUInteger i = 0; i + 1 < [args count]; i++) {
            if ([[args objectAtIndex:i] isEqualToString:@"-nanoModel"]) {
                NSString *v = [[args objectAtIndex:i + 1] lowercaseString];
                if ([v isEqualToString:@"nano6"] || [v isEqualToString:@"6"]) {
                    g_model = NANO_MODEL_NANO6;
                } else if ([v isEqualToString:@"nano7"] || [v isEqualToString:@"7"]) {
                    g_model = NANO_MODEL_NANO7;
                }
            }
        }
    }
    if (g_model < 0) {
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        if ([ud objectForKey:@"NanoModel"] != nil) {
            int m = (int)[ud integerForKey:@"NanoModel"];
            g_model = (m == NANO_MODEL_NANO6) ? NANO_MODEL_NANO6 : NANO_MODEL_NANO7;
        } else if (!nano_se_model_ready(NANO_MODEL_NANO7) && nano_se_model_ready(NANO_MODEL_NANO6)) {
            g_model = NANO_MODEL_NANO6;
        } else {
            g_model = NANO_MODEL_NANO7;
        }
    }
    seSyncModelDims(g_model);
    return g_model;
}

void nano_se_set_model(int model)
{
    int m = (model == NANO_MODEL_NANO6) ? NANO_MODEL_NANO6 : NANO_MODEL_NANO7;
    g_model = m;
    seSyncModelDims(m);
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setInteger:m forKey:@"NanoModel"];
    [ud synchronize];
}

int nano_se_lcd_w(void)
{
    (void)nano_se_model();
    return g_lcdW;
}

int nano_se_lcd_h(void)
{
    (void)nano_se_model();
    return g_lcdH;
}

static BOOL initSurfaces(int w, int h)
{
    if (g_surf[SE_NSURF - 1] && g_surfW == w && g_surfH == h) return YES;
    if (g_lentIdx >= 0 && g_surf[g_lentIdx]) {
        IOSurfaceUnlock(g_surf[g_lentIdx], 0, NULL);
        g_lentIdx = -1;
        g_lentFb = NULL;
        g_lentBase = NULL;
    }
    for (int i = 0; i < SE_NSURF; i++) {
        if (g_surf[i]) {
            CFRelease(g_surf[i]);
            g_surf[i] = NULL;
        }
    }
    g_surfIdx = 0;
    g_surfW = 0;
    g_surfH = 0;
    NSDictionary *props = @{
        (id)kIOSurfaceWidth: @(w),
        (id)kIOSurfaceHeight: @(h),
        (id)kIOSurfaceBytesPerRow: @(w * 4),
        (id)kIOSurfaceBytesPerElement: @(4),
        (id)kIOSurfaceAllocSize: @(w * h * 4),
        (id)kIOSurfacePixelFormat: @((uint32_t)'BGRA'),
    };
    for (int i = 0; i < SE_NSURF; i++) {
        g_surf[i] = IOSurfaceCreate((CFDictionaryRef)props);
        if (!g_surf[i]) return NO;
    }
    g_surfW = w;
    g_surfH = h;
    return YES;
}

/* Zero-copy IOSurface lending: nano7_lcd.c / nano6_lcd.c writes directly into
 * the next free IOSurface (with 0xff alpha), avoiding extra app copies. */
static uint32_t *seLendSurface(const uint32_t *fb)
{
    if (!g_surf[0]) return NULL;
    if (g_lentIdx >= 0) {
        IOSurfaceUnlock(g_surf[g_lentIdx], 0, NULL);
        g_lentIdx = -1;
        g_lentFb = NULL;
        g_lentBase = NULL;
    }
    int idx = (g_surfIdx + 1) % SE_NSURF;
    IOSurfaceRef surf = g_surf[idx];
    if (IOSurfaceLock(surf, 0, NULL) != 0) return NULL;
    g_lentIdx = idx;
    g_lentFb = fb;
    g_lentBase = (uint32_t *)IOSurfaceGetBaseAddress(surf);
    return g_lentBase;
}

/* Called on QEMU vCPU thread when the LCD commits a frame (240x432 or 240x240). */
static void seFrameCallback(const void *pixels, int width, int height,
                            int stride, void *ctx)
{
    (void)ctx;
    if (!pixels || width <= 0 || height <= 0 ||
        width != g_surfW || height != g_surfH || !g_surf[0]) {
        return;
    }
    IOSurfaceRef surf;
    if (g_lentIdx >= 0 && pixels == g_lentFb && g_lentBase) {
        int idx = g_lentIdx;
        surf = g_surf[idx];
        if (g_bench) se_bench_frame(g_lentBase);
        IOSurfaceUnlock(surf, 0, NULL);
        g_surfIdx = idx;
        g_lentIdx = -1;
        g_lentFb = NULL;
        g_lentBase = NULL;
    } else {
        if (g_lentIdx >= 0) {
            IOSurfaceUnlock(g_surf[g_lentIdx], 0, NULL);
            g_lentIdx = -1;
            g_lentFb = NULL;
            g_lentBase = NULL;
        }
        int idx = (g_surfIdx + 1) % SE_NSURF;
        g_surfIdx = idx;
        surf = g_surf[idx];

        IOSurfaceLock(surf, 0, NULL);
        uint32_t *dst = (uint32_t *)IOSurfaceGetBaseAddress(surf);
        const uint32_t *src = (const uint32_t *)pixels;
        const uint32x4_t alpha = vdupq_n_u32(0xff000000u);
        if (stride == width * 4) {
            int total = width * height;
            for (int i = 0; i < total; i += 4) {
                vst1q_u32(dst + i, vorrq_u32(vld1q_u32(src + i), alpha));
            }
        } else {
            for (int y = 0; y < height; y++) {
                const uint32_t *row = (const uint32_t *)((const uint8_t *)pixels + y * stride);
                uint32_t *out = dst + y * width;
                for (int x = 0; x < width; x += 4) {
                    vst1q_u32(out + x, vorrq_u32(vld1q_u32(row + x), alpha));
                }
            }
        }
        if (g_bench) se_bench_frame(dst);
        IOSurfaceUnlock(surf, 0, NULL);
    }
    g_ready = 1;
    double nowWall = CACurrentMediaTime();
    uint32_t ti = __atomic_fetch_add(&g_frameTimeIdx, 1, __ATOMIC_RELAXED);
    g_frameTimes[ti & 255] = nowWall;
    g_frameCount++;
    BOOL first = !g_firstFrameSent;
    if (first) {
        g_firstFrameSent = 1;
        g_firstFrameWall = nowWall;
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        g_directLayer.contents = (id)surf;
        g_directLayer.hidden = NO;
        [CATransaction commit];
        if (first && g_onFirstFrame) {
            g_onFirstFrame();
        }
    });
}

/* ------------------------------------------------------- identity & save --- */
static void seTrimCopy(NSString *src, char *dst, size_t cap)
{
    if (!cap) return;
    dst[0] = 0;
    if (!src) return;
    NSString *s = [src stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSMutableString *m = [NSMutableString string];
    for (NSUInteger i = 0; i < [s length]; i++) {
        unichar c = [s characterAtIndex:i];
        if ((c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') ||
            (c >= 'a' && c <= 'z') || c == '-' || c == '.' || c == '_')
            [m appendFormat:@"%C", c];
        if ([m length] + 1 >= cap) break;
    }
    snprintf(dst, cap, "%s", [m UTF8String]);
}

static void seLoadIdentity(NSString *nanoDir, NSString *bundlePath)
{
    NSString *bid = [NSString stringWithContentsOfFile:
        [bundlePath stringByAppendingPathComponent:@"b0-build.txt"]
        encoding:NSUTF8StringEncoding error:NULL];
    seTrimCopy(bid, g_buildId, sizeof g_buildId);
    if (!g_buildId[0]) snprintf(g_buildId, sizeof g_buildId, "unknown");
    NSString *rid = [NSString stringWithContentsOfFile:
        [nanoDir stringByAppendingPathComponent:@"run-id.txt"]
        encoding:NSUTF8StringEncoding error:NULL];
    seTrimCopy(rid, g_runId, sizeof g_runId);
    NSString *lid = [[[NSUUID UUID] UUIDString] lowercaseString];
    seTrimCopy(lid, g_launchId, sizeof g_launchId);
}

static NSString *seSlotDir(NSString *nanoDir)
{
    return [[nanoDir stringByAppendingPathComponent:@"st"] stringByAppendingPathComponent:@"slot0"];
}

static int seReadManifest(NSString *nanoDir, int *gen, NSDictionary **files)
{
    NSString *p = [seSlotDir(nanoDir) stringByAppendingPathComponent:@"manifest.json"];
    NSData *d = [NSData dataWithContentsOfFile:p];
    if (!d) return 0;
    id o = [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL];
    if (![o isKindOfClass:[NSDictionary class]]) return -1;
    id g = [o objectForKey:@"generation"];
    id f = [o objectForKey:@"files"];
    if (![g isKindOfClass:[NSNumber class]] || ![f isKindOfClass:[NSDictionary class]])
        return -1;
    if (gen) *gen = [g intValue];
    if (files) *files = [f retain];
    return 1;
}

/* 1 = no manifest (legacy slot) or every listed file matches its size; 0 = mismatch */
static int seVerifyManifest(NSString *nanoDir)
{
    NSDictionary *files = nil;
    int rc = seReadManifest(nanoDir, NULL, &files);
    if (rc == 0) return 1;              /* legacy slot without manifest */
    if (rc < 0 || !files) return 0;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = seSlotDir(nanoDir);
    BOOL ok = YES;
    for (NSString *name in files) {
        NSNumber *want = [files objectForKey:name];
        if (![want isKindOfClass:[NSNumber class]]) { ok = NO; break; }
        NSDictionary *a = [fm attributesOfItemAtPath:
            [dir stringByAppendingPathComponent:name] error:NULL];
        if (!a || [[a objectForKey:NSFileSize] unsignedLongLongValue] !=
                  [want unsignedLongLongValue]) { ok = NO; break; }
    }
    [files release];
    return ok ? 1 : 0;
}

static int seReadGenCounter(NSString *nanoDir)
{
    NSString *p = [[nanoDir stringByAppendingPathComponent:@"st"]
        stringByAppendingPathComponent:@"generation.txt"];
    NSString *t = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:NULL];
    return t ? [t intValue] : 0;
}

static void seWriteGenCounter(NSString *nanoDir, int gen)
{
    NSString *st = [nanoDir stringByAppendingPathComponent:@"st"];
    [[NSFileManager defaultManager] createDirectoryAtPath:st
                              withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *p = [st stringByAppendingPathComponent:@"generation.txt"];
    NSString *s = [NSString stringWithFormat:@"%d\n", gen];
    [s writeToFile:p atomically:YES encoding:NSUTF8StringEncoding error:NULL];
}

static int seWriteManifest(NSString *nanoDir)
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = seSlotDir(nanoDir);
    NSArray *names = [fm contentsOfDirectoryAtPath:dir error:NULL];
    if (!names) return 0;
    NSMutableDictionary *files = [NSMutableDictionary dictionary];
    for (NSString *name in names) {
        if ([name isEqualToString:@"manifest.json"] || [name hasPrefix:@"."])
            continue;
        NSDictionary *a = [fm attributesOfItemAtPath:
            [dir stringByAppendingPathComponent:name] error:NULL];
        if (!a || ![[a objectForKey:NSFileType] isEqual:NSFileTypeRegular]) continue;
        [files setObject:[a objectForKey:NSFileSize] forKey:name];
    }
    if (![files objectForKey:@"devices.vmstate"]) return 0;
    int old = seReadGenCounter(nanoDir);
    int mgen = 0;
    if (seReadManifest(nanoDir, &mgen, NULL) > 0 && mgen > old) old = mgen;
    int gen = old + 1;
    NSDictionary *m = @{
        @"schema": @1,
        @"generation": @(gen),
        @"created": @((long long)[[NSDate date] timeIntervalSince1970]),
        @"build_id": [NSString stringWithUTF8String:g_buildId],
        @"files": files,
    };
    NSData *d = [NSJSONSerialization dataWithJSONObject:m options:0 error:NULL];
    if (!d) return 0;
    NSMutableData *out = [NSMutableData dataWithData:d];
    [out appendBytes:"\n" length:1];
    NSString *p = [dir stringByAppendingPathComponent:@"manifest.json"];
    if (![out writeToFile:p options:NSDataWritingAtomic error:NULL]) return 0;
    seWriteGenCounter(nanoDir, gen);
    return gen;
}

NSArray *nano_se_build_argv(NSString *nanoDir, NSString *bundlePath)
{
    NSFileManager *fm = [NSFileManager defaultManager];
    int model = nano_se_model();
    seSyncModelDims(model);

    if (model == NANO_MODEL_NANO6) {
        NSString *bootrom = seFirstExisting(nanoDir, @[@"n6g_bootrom.bin", @"bootrom.bin"]);
        NSString *dfu     = seFirstExisting(nanoDir, nano6Service() ? @[nano6Loader()] : @[nano6Loader(), @"dfu.bin"]);
        NSString *nand    = seFirstExisting(nanoDir, @[@"nand-full2.bin", @"nand.n6pg", @"nand.factory.n6pg", @"nand.bin"]);
        NSString *image = seFirstExisting(nanoDir, @[nano6Image()]);
        if (!bootrom || !dfu || !nand || !image) {
            return nil;
        }
        g_service = nano6Service();
        setenv("NANO6_FIRMWARE", image.fileSystemRepresentation, 1);
        setenv("NANO6_DFU_IMAGE", dfu.fileSystemRepresentation, 1);
        nanoDir = n6Mount(nanoDir);
        NSString *stateDir = [nanoDir stringByAppendingPathComponent:nano6State()];
        [fm createDirectoryAtPath:stateDir withIntermediateDirectories:YES
                       attributes:nil error:NULL];
        setenv("NANO6_STATE_DIR", stateDir.fileSystemRepresentation, 1);
        if ([[NSUserDefaults standardUserDefaults] boolForKey:@"NanoBoost"]) {
            setenv("NANO7_CLOCK_PROFILE", "max", 1);
        } else {
            unsetenv("NANO7_CLOCK_PROFILE");
        }
        NSString *slot0 = [stateDir stringByAppendingPathComponent:@"slot0/devices.vmstate"];

        snprintf(g_nanoDir, sizeof g_nanoDir, "%s", [nanoDir UTF8String]);
        seLoadIdentity(nanoDir, bundlePath);
        int mgen = 0;
        int mread = seReadManifest(nanoDir, &mgen, NULL);
        if (mread > 0) {
            g_saveGen = mgen;
            if (mgen > seReadGenCounter(nanoDir)) seWriteGenCounter(nanoDir, mgen);
        }
        int mok = seVerifyManifest(nanoDir);
        g_loadRejected = !mok;

        ensureIpcPaths();
        unsetenv("NANO7_LOAD_STATE");
        unsetenv("NANO7_LINK");
        setenv("NANO6_LINK", g_link6Path, 1);
        unsetenv("NANO7_APPS");
        unsetenv("NANO7_MEDIA");
        if (g_service) unsetenv("NANO6_SAVE_ON_EXIT");
        else setenv("NANO6_SAVE_ON_EXIT", "1", 1);
        setenv("NANO7_TEMP", "24", 1);
        g_bench = NO;
        if (!g_service && [fm fileExistsAtPath:slot0] && mok) {
            setenv("NANO6_LOAD_STATE", "1", 1);
        } else {
            unsetenv("NANO6_LOAD_STATE");
        }

        NSTimeZone *localTZ = [NSTimeZone localTimeZone];
        NSString *tz = [localTZ name];
        if ([tz length]) {
            setenv("TZ", [tz UTF8String], 1);
            tzset();
        }
        char tzOffBuf[32];
        snprintf(tzOffBuf, sizeof(tzOffBuf), "%ld", (long)[localTZ secondsFromGMT]);
        setenv("NANO6_TZ_OFFSET", tzOffBuf, 1);

#ifdef NANO_TCTI_ONLY
        g_forced = YES;
#else
        g_forced = forceTctiRequested(nanoDir);
        g_useTcti = g_forced || !nano_se_can_jit();
#endif

        NSString *mach = [NSString stringWithFormat:
            @"nano6,bootrom=%@,dfu-image=%@,nand-store=%@,state-dir=%@,rtc=host,audio-out=%s",
            bootrom, dfu, nand, stateDir, g_audioPath];
        NSString *pcBios = [bundlePath stringByAppendingPathComponent:@"pc-bios"];

        NSString *tctiAccel = [NSProcessInfo processInfo].physicalMemory >= (3ULL << 30)
            ? @"tcg,thread=single,tb-size=32,split-wx=off"
            : @"tcg,thread=single,tb-size=8,split-wx=off";
        return @[
            [bundlePath stringByAppendingPathComponent:@"NanoOnSE"],
            @"-L", pcBios,
            @"-accel", (!g_useTcti && g_split ? @"tcg,thread=single,tb-size=32,split-wx=on" :
                        (!g_useTcti ? @"tcg,thread=single,tb-size=32,split-wx=off" :
                                      tctiAccel)),
            @"-M", mach,
            @"-chardev", @"null,id=semi",
            @"-semihosting-config", @"enable=on,target=native,chardev=semi",
            @"-display", @"none",
        ];
    }

    /* 磁碟模式：有 nand.next.n7pg 就換上（舊的 NAND 與裝置狀態留為 *.previous） */
    nano_disk_activate_pending(nanoDir);
    unsetenv("NANO6_LOAD_STATE");
    unsetenv("NANO6_SAVE_ON_EXIT");
    NSString *vrom = [nanoDir stringByAppendingPathComponent:@"vrom_skip2.bin"];
    NSString *boot = [nanoDir stringByAppendingPathComponent:@"N31.bootloader.rb3"];
    NSString *gid  = [nanoDir stringByAppendingPathComponent:@"gid.tab"];
    NSString *nand = [nanoDir stringByAppendingPathComponent:@"nand.factory.n7pg"];
    if (![fm fileExistsAtPath:nand]) {
        nand = [nanoDir stringByAppendingPathComponent:@"nand.n7pg"];
    }
    if (![fm fileExistsAtPath:vrom] || ![fm fileExistsAtPath:boot] ||
        ![fm fileExistsAtPath:gid]  || ![fm fileExistsAtPath:nand]) {
        return nil;
    }

    NSString *stateDir = [nanoDir stringByAppendingPathComponent:@"st"];
    [fm createDirectoryAtPath:stateDir withIntermediateDirectories:YES
                   attributes:nil error:NULL];
    NSString *slot0 = [stateDir stringByAppendingPathComponent:@"slot0/devices.vmstate"];
    NSString *idxFile = [nanoDir stringByAppendingPathComponent:@"nand.factory.idx"];

    snprintf(g_nanoDir, sizeof g_nanoDir, "%s", [nanoDir UTF8String]);
    seLoadIdentity(nanoDir, bundlePath);
    int mgen = 0;
    int mread = seReadManifest(nanoDir, &mgen, NULL);
    if (mread > 0) {
        g_saveGen = mgen;
        if (mgen > seReadGenCounter(nanoDir)) seWriteGenCounter(nanoDir, mgen);
    }
    int mok = seVerifyManifest(nanoDir);
    g_loadRejected = !mok;

    ensureIpcPaths();
    setenv("NANO7_NAND_OVERLAY", "1", 1);
    setenv("NANO7_SKIP_BOOT_STATE", "1", 1);
    setenv("NANO7_V7_MMUOFF_UNALIGNED", "1", 1);
    setenv("NANO7_OS_ALIGN_OFF", "1", 1);
    setenv("NANO7_PPN_GEOM", "real", 1);
    setenv("NANO7_AES_GID_TABLE", [gid UTF8String], 1);
    setenv("NANO7_NANDC_FILE", [boot UTF8String], 1);
    setenv("NANO7_NAND_CACHE", "1", 1);
    setenv("NANO7_NAND_INDEX", [idxFile UTF8String], 1);
    setenv("NANO7_STATE_GZ", "1", 1);
    struct statvfs vfs;
    if (statvfs([stateDir UTF8String], &vfs) == 0 &&
        (uint64_t)vfs.f_bavail * vfs.f_frsize < (128ULL << 20)) {
        setenv("NANO7_SAVE_NO_NAND", "1", 1);
    } else {
        unsetenv("NANO7_SAVE_NO_NAND");
    }
    setenv("NANO7_KEEPAWAKE", "0", 1);
    setenv("NANO7_TEMP", "24", 1);
    if ([[NSUserDefaults standardUserDefaults] boolForKey:@"NanoBoost"]) {
        setenv("NANO7_CLOCK_PROFILE", "max", 1);
    } else {
        unsetenv("NANO7_CLOCK_PROFILE");
    }
    /* Refresh NANO7_MEDIA from the resolved Documents path (important when
     * hosted inside LiveContainer, which redirects container paths). */
    {
        NSString *mediaDir = [nanoDir stringByAppendingPathComponent:@"media"];
        NSString *mediaLink = [nanoDir stringByAppendingPathComponent:@"media-dir.txt"];
        NSString *custom = [NSString stringWithContentsOfFile:mediaLink encoding:NSUTF8StringEncoding error:NULL];
        custom = [custom stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        BOOL isDir = NO;
        if ([custom length] && [fm fileExistsAtPath:custom isDirectory:&isDir] && isDir) {
            setenv("NANO7_MEDIA", [custom fileSystemRepresentation], 1);
        } else {
            [fm createDirectoryAtPath:mediaDir withIntermediateDirectories:YES attributes:nil error:NULL];
            setenv("NANO7_MEDIA", [mediaDir fileSystemRepresentation], 1);
        }
    }
    unsetenv("NANO6_LINK");
    setenv("NANO7_LINK", g_linkPath, 1);
    NSString *appsDir = [nanoDir stringByAppendingPathComponent:@"apps"];
    BOOL appsIsDir = NO;
    if ([fm fileExistsAtPath:appsDir isDirectory:&appsIsDir] && appsIsDir) {
        setenv("NANO7_APPS", [appsDir UTF8String], 1);
    } else {
        unsetenv("NANO7_APPS");
    }
    g_bench = [fm fileExistsAtPath:[nanoDir stringByAppendingPathComponent:@"b0"]];
    if (!g_bench && [fm fileExistsAtPath:slot0] && mok) {
        setenv("NANO7_LOAD_STATE", "1", 1);
    } else {
        unsetenv("NANO7_LOAD_STATE");
    }

    /* Set TZ from iOS local time zone so rtc=host matches SE local time. */
    NSString *tz = [[NSTimeZone localTimeZone] name];
    if ([tz length]) {
        setenv("TZ", [tz UTF8String], 1);
        tzset();
    }

#ifdef NANO_TCTI_ONLY
    g_forced = YES;
#else
    g_forced = forceTctiRequested(nanoDir);
    if (g_bench) {
        // A completed first pass selects the other backend on the next cold launch.
        NSString *path = [nanoDir stringByAppendingPathComponent:@"b0-jit.json"];
        NSData *data = [NSData dataWithContentsOfFile:path];
        id previous = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        if ([previous isKindOfClass:[NSDictionary class]] &&
            [previous[@"status"] isEqual:@"review screenshots"]) g_forced = YES;
    }
    g_useTcti = g_forced || !nano_se_can_jit();
#endif

    NSString *mach = [NSString stringWithFormat:
        @"nano7,bootrom=%@,nand-miss=blank,nand-store=%@,state-dir=%@,rtc=host,audio-out=%s",
        vrom, nand, stateDir, g_audioPath];
    NSString *pcBios = [bundlePath stringByAppendingPathComponent:@"pc-bios"];

    NSString *tctiAccel = [NSProcessInfo processInfo].physicalMemory >= (3ULL << 30)
        ? @"tcg,thread=single,tb-size=32,split-wx=off"
        : @"tcg,thread=single,tb-size=8,split-wx=off";
    return @[
        [bundlePath stringByAppendingPathComponent:@"NanoOnSE"],
        @"-L", pcBios,
        @"-accel", (!g_useTcti && g_split ? @"tcg,thread=single,tb-size=32,split-wx=on" :
                    (!g_useTcti ? @"tcg,thread=single,tb-size=32,split-wx=off" :
                                  tctiAccel)),
        @"-M", mach,
        @"-display", @"none",
    ];
}

typedef struct {
    int argc;
    char **argv;
    int useTcti;
    void (^exitCopy)(int);
} SeQemuArgs;

static void *seQemuThread(void *arg)
{
    SeQemuArgs *a = (SeQemuArgs *)arg;
    int rc;
    if (g_useTcti || a->useTcti) {
        nanotcti_ios_set_frame_cb(seFrameCallback, NULL);
        nanotcti_ios_set_surface_cb(seLendSurface);
        rc = nanotcti_qemu_main(a->argc, a->argv);
    } else {
        nano_ios_set_frame_cb(seFrameCallback, NULL);
        nano_ios_set_surface_cb(seLendSurface);
        rc = nano_qemu_main(a->argc, a->argv);
    }
    for (int i = 0; i < a->argc; i++) free(a->argv[i]);
    free(a->argv);
    g_ready = 0;
    g_started = 0;
    void (^exitCopy)(int) = a->exitCopy;
    free(a);
    if (exitCopy) {
        dispatch_async(dispatch_get_main_queue(), ^{
            se_bench_cancel();
            exitCopy(rc);
            [exitCopy release];
        });
    }
    return NULL;
}

void nano_se_start(NSArray *argv, CALayer *directLayer,
                   void (^onFirstFrame)(void), void (^onExit)(int rc))
{
    if (g_started || !argv) { if (onExit) onExit(-1); return; }
    g_started = 1;
    g_paused = 0;
    g_firstFrameSent = 0;
    g_frameCount = 0;
    g_startWall = CACurrentMediaTime();

#if defined(NANO_SE_TESTING) && NANO_SE_TESTING
    {
        extern void nano_se_test_start(void);
        nano_se_test_start();
    }
#endif
    if (g_hbTimer) { [g_hbTimer invalidate]; [g_hbTimer release]; g_hbTimer = nil; }
    g_heartbeat = 0;
    g_hbTimer = [[NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *t) {
        (void)t;
        __sync_fetch_and_add(&g_heartbeat, 1);
        if (g_nanoDir[0])
            nano_se_write_telemetry([NSString stringWithUTF8String:g_nanoDir]);
    }] retain];

    if (!initSurfaces(nano_se_lcd_w(), nano_se_lcd_h())) { if (onExit) onExit(-1); return; }
    [g_directLayer release];
    g_directLayer = [directLayer retain];
    [g_onFirstFrame release];
    g_onFirstFrame = [onFirstFrame copy];

    int argc = (int)[argv count];
    char **cargv = (char **)calloc((size_t)argc + 1, sizeof(char *));
    for (int i = 0; i < argc; i++) {
        cargv[i] = strdup([[argv objectAtIndex:i] UTF8String]);
    }
    SeQemuArgs *qa = (SeQemuArgs *)calloc(1, sizeof(SeQemuArgs));
    qa->argc = argc;
    qa->argv = cargv;
    qa->useTcti = g_useTcti;
    qa->exitCopy = [onExit copy];
    if (g_bench) {
        NSString *dir = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
        se_bench_start([dir stringByAppendingPathComponent:@"nano"], g_useTcti ? @"tcti" : @"jit", g_startWall);
    }

    /* QEMU TCG needs more stack than GCD worker threads' 512 KB default. */
    pthread_t th;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setstacksize(&attr, 4 * 1024 * 1024);
    pthread_attr_set_qos_class_np(&attr, QOS_CLASS_USER_INTERACTIVE, 0);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    pthread_create(&th, &attr, seQemuThread, qa);
    pthread_attr_destroy(&attr);
}

void nano_se_touch(int x, int y, int down)
{
    if (!g_ready) return;
    if (g_useTcti) nanotcti_ios_touch(x, y, down);
    else nano_ios_touch(x, y, down);
}

void nano_se_multitouch(int count, int x0, int y0, int x1, int y1, int phase)
{
    if (!g_ready) return;
    if (g_useTcti) nanotcti_ios_multitouch(count, x0, y0, x1, y1, phase);
    else nano_ios_multitouch(count, x0, y0, x1, y1, phase);
}

void nano_se_button_keysym(uint32_t ks, int down)
{
    if (!g_ready) return;
    int btn = -1;
    switch (ks) {
    case 'h':    btn = 0; break; /* Home */
    case 'p':    btn = 1; break; /* Sleep/Wake */
    case ' ':    btn = 2; break; /* Play/Pause */
    case 0xff52: btn = 3; break; /* Volume Up */
    case 0xff54: btn = 4; break; /* Volume Down */
    default: return;
    }
    if (g_useTcti) nanotcti_ios_button(btn, down);
    else nano_ios_button(btn, down);
}

void nano_se_pause_and_save_done(void (^done)(void))
{
    if (!g_ready || g_paused) {
        if (done) done();
        return;
    }
    g_paused = 1;
    if (g_bench || g_service) {
        if (g_useTcti) nanotcti_ios_set_paused(1);
        else nano_ios_set_paused(1);
        if (done) done();
        return;
    }
    void (^doneCopy)(void) = [done copy];
    int useTcti = g_useTcti;
    NSString *nd = g_nanoDir[0] ? [[NSString stringWithUTF8String:g_nanoDir] retain] : nil;
    g_saveState = 1;
    if (nd) nano_se_write_telemetry(nd);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        /* Atomically save slot0 under BQL and pause if still backgrounded. */
        int stillPaused = g_paused;
        double t0 = CACurrentMediaTime();
        int saveOk = (g_useTcti || useTcti) ? nanotcti_ios_save_and_pause(stillPaused)
                             : nano_ios_save_and_pause(stillPaused);
        if (!g_paused) {
            if (g_useTcti || useTcti) nanotcti_ios_set_paused(0);
            else nano_ios_set_paused(0);
        }
        g_saveLastMs = (CACurrentMediaTime() - t0) * 1000.0;
        if (saveOk) {
            int gen = nd ? seWriteManifest(nd) : 0;
            if (gen > 0) { g_saveGen = gen; g_saveState = 2; }
            else g_saveState = 3;
        } else {
            g_saveState = 3;
        }
        if (nd) {
            nano_se_write_telemetry(nd);
            [nd release];
        }
        if (doneCopy) {
            dispatch_async(dispatch_get_main_queue(), ^{
                doneCopy();
                [doneCopy release];
            });
        }
    });
}

void nano_se_pause_and_save(void)
{
    nano_se_pause_and_save_done(nil);
}

void nano_se_resume(void)
{
    if (!g_ready || !g_paused || g_manualPause) return;
    g_paused = 0;
    if (g_useTcti) nanotcti_ios_set_paused(0);
    else nano_ios_set_paused(0);
}

int nano_se_control(int command, int value)
{
    if (!g_ready) return 0;
    if (!command) {
        g_manualPause = value != 0;
        if (g_manualPause) nano_se_pause_and_save_done(nil);
        else nano_se_resume();
        return 1;
    }
    if (g_paused && command != NANO_PROFILE && command != NANO_PROFILE_GET &&
        command != NANO_RELOAD_DISK && command != NANO_N6_REBOOT) {
        return 0;
    }
    return g_useTcti ? nanotcti_ios_control(command, value) : nano_ios_control(command, value);
}

int nano_se_reload_nano6_mode(NSString *nano6Dir, NSString *mode)
{
    if (!g_ready || nano_se_model() != NANO_MODEL_NANO6 || !nano6Dir || !mode) return 0;
    BOOL isDiag = [mode isEqualToString:@"diag"];
    BOOL isDisk = [mode isEqualToString:@"disk"];
    NSString *norm = isDiag ? @"diag" : (isDisk ? @"disk" : @"osos");
    NSString *loaderName = isDiag ? @"bootloader-diag.dec" : @"bootloader-fs.dec";
    NSString *image = seFirstExisting(nano6Dir, @[[norm stringByAppendingString:@".dec"]]);
    NSString *dfu = seFirstExisting(nano6Dir, isDiag || isDisk ? @[loaderName] : @[loaderName, @"dfu.bin"]);
    if (!image || !dfu) return 0;

    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setObject:norm forKey:@"Nano6Mode"];
    [ud synchronize];

    g_service = ![norm isEqualToString:@"osos"];
    NSString *root = n6Mount(nano6Dir);
    NSString *stateDir = [root stringByAppendingPathComponent:(g_service ? [@"st-" stringByAppendingString:norm] : @"st")];
    [[NSFileManager defaultManager] createDirectoryAtPath:stateDir withIntermediateDirectories:YES attributes:nil error:NULL];
    snprintf(g_nanoDir, sizeof g_nanoDir, "%s", [root UTF8String]);
    setenv("NANO6_FIRMWARE", image.fileSystemRepresentation, 1);
    setenv("NANO6_DFU_IMAGE", dfu.fileSystemRepresentation, 1);
    setenv("NANO6_STATE_DIR", stateDir.fileSystemRepresentation, 1);
    if (g_service) unsetenv("NANO6_SAVE_ON_EXIT");
    else setenv("NANO6_SAVE_ON_EXIT", "1", 1);
    return nano_se_control(NANO_N6_REBOOT, g_service ? 0 : 1);
}

int nano_se_reload_nano6_disk(NSString *nano6Dir)
{
    if (!g_ready || nano_se_model() != NANO_MODEL_NANO6 || !nano6Dir) return 0;
    NSString *image = seFirstExisting(nano6Dir, @[nano6Image()]);
    NSString *dfu = seFirstExisting(nano6Dir, nano6Service() ? @[nano6Loader()] : @[nano6Loader(), @"dfu.bin"]);
    if (!image || !dfu) return 0;
    NSString *root = n6Mount(nano6Dir);
    NSString *stateDir = [root stringByAppendingPathComponent:nano6State()];
    [[NSFileManager defaultManager] createDirectoryAtPath:stateDir withIntermediateDirectories:YES attributes:nil error:NULL];
    snprintf(g_nanoDir, sizeof g_nanoDir, "%s", [root UTF8String]);
    setenv("NANO6_FIRMWARE", image.fileSystemRepresentation, 1);
    setenv("NANO6_DFU_IMAGE", dfu.fileSystemRepresentation, 1);
    setenv("NANO6_STATE_DIR", stateDir.fileSystemRepresentation, 1);
    return nano_se_control(NANO_RELOAD_DISK, 0);
}

int nano_se_reload_nano7_nand(NSString *nanoDir)
{
    if (!g_ready || nano_se_model() != NANO_MODEL_NANO7 || !nanoDir) return 0;
    nano_disk_activate_pending(nanoDir);
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *nand = [nanoDir stringByAppendingPathComponent:@"nand.factory.n7pg"];
    if (![fm fileExistsAtPath:nand]) {
        nand = [nanoDir stringByAppendingPathComponent:@"nand.n7pg"];
    }
    if (![fm fileExistsAtPath:nand]) return 0;
    setenv("NANO7_NAND_RELOAD_PATH", nand.fileSystemRepresentation, 1);
    return nano_se_control(NANO_RELOAD_DISK, 0);
}

void nano_se_quit(void)
{
    if (!g_ready) return;
    if (g_useTcti) nanotcti_ios_quit();
    else nano_ios_quit();
}

/* ------------------------------------------- B3: iOS 15 Interop Helpers --- */

void nano_se_setup_remote_commands(void)
{
    static int once;
    if (once) return;
    once = 1;
    MPRemoteCommandCenter *cc = [MPRemoteCommandCenter sharedCommandCenter];
    [cc.playCommand setEnabled:YES];
    [cc.playCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *e) {
        (void)e;
        nano_link_resume();
        return MPRemoteCommandHandlerStatusSuccess;
    }];
    [cc.pauseCommand setEnabled:YES];
    [cc.pauseCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *e) {
        (void)e;
        nano_link_pause();
        return MPRemoteCommandHandlerStatusSuccess;
    }];
    [cc.togglePlayPauseCommand setEnabled:YES];
    [cc.togglePlayPauseCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *e) {
        (void)e;
        if (nano_link_playing()) nano_link_pause();
        else nano_link_resume();
        return MPRemoteCommandHandlerStatusSuccess;
    }];
    [cc.nextTrackCommand setEnabled:YES];
    [cc.nextTrackCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *e) {
        (void)e;
        return nano_link_skip(1) ? MPRemoteCommandHandlerStatusSuccess : MPRemoteCommandHandlerStatusNoSuchContent;
    }];
    [cc.previousTrackCommand setEnabled:YES];
    [cc.previousTrackCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *e) {
        (void)e;
        return nano_link_skip(0) ? MPRemoteCommandHandlerStatusSuccess : MPRemoteCommandHandlerStatusNoSuchContent;
    }];
}

float nano_se_get_volume(void)
{
    return [[AVAudioSession sharedInstance] outputVolume];
}

void nano_se_set_volume(float v, UIView *hostView)
{
    if (g_bench) return;
    if (!g_volSlider && hostView) {
        MPVolumeView *vv = [[MPVolumeView alloc] initWithFrame:CGRectMake(-300, -100, 100, 20)];
        [hostView addSubview:vv];
        for (UIView *sub in vv.subviews) {
            if ([sub isKindOfClass:[UISlider class]]) {
                g_volSlider = [(UISlider *)sub retain];
                break;
            }
        }
        [vv release];
    }
    if (g_volSlider) {
        g_volSlider.value = v;
    }
}

/* Read-only scan of iOS Music library: skips DRM/cloud items strictly,
 * never modifies iOS play counts, playlists, or metadata. */
void nano_se_scan_readonly_library(NSString *nanoDir)
{
    [MPMediaLibrary requestAuthorization:^(MPMediaLibraryAuthorizationStatus status) {
        if (status != MPMediaLibraryAuthorizationStatusAuthorized) return;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
            MPMediaQuery *q = [MPMediaQuery songsQuery];
            NSArray *items = [q items];
            NSUInteger total = [items count], playable = 0, skippedDrm = 0;
            for (MPMediaItem *it in items) {
                BOOL drm = [[it valueForProperty:MPMediaItemPropertyHasProtectedAsset] boolValue];
                NSURL *url = [it valueForProperty:MPMediaItemPropertyAssetURL];
                if (drm || !url) {
                    skippedDrm++;
                } else {
                    playable++;
                }
            }
            NSString *summary = [NSString stringWithFormat:
                @"{\"total\":%lu,\"playable_non_drm\":%lu,\"skipped_drm_or_cloud\":%lu,\"readonly\":true}\n",
                (unsigned long)total, (unsigned long)playable, (unsigned long)skippedDrm];
            NSString *out = [nanoDir stringByAppendingPathComponent:@"music-readonly.json"];
            [summary writeToFile:out atomically:YES encoding:NSUTF8StringEncoding error:NULL];
            [pool drain];
        });
    }];
}

int nano_se_guest_png(const char *path, int *outW, int *outH, uint64_t *outFrame)
{
    if (!path || !*path || !g_surf[0] || g_surfIdx < 0) return 0;
    int idx = g_surfIdx;
    IOSurfaceRef surf = g_surf[idx];
    if (IOSurfaceLock(surf, kIOSurfaceLockReadOnly, NULL) != 0) return 0;
    size_t w = IOSurfaceGetWidth(surf), h = IOSurfaceGetHeight(surf);
    size_t stride = IOSurfaceGetBytesPerRow(surf);
    const uint8_t *base = (const uint8_t *)IOSurfaceGetBaseAddress(surf);
    NSMutableData *buf = [NSMutableData dataWithLength:w * h * 4];
    uint8_t *dst = buf ? (uint8_t *)[buf mutableBytes] : NULL;
    if (!dst) { IOSurfaceUnlock(surf, kIOSurfaceLockReadOnly, NULL); return 0; }
    for (size_t y = 0; y < h; y++) {
        memcpy(dst + y * w * 4, base + y * stride, w * 4);
    }
    IOSurfaceUnlock(surf, kIOSurfaceLockReadOnly, NULL);

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGDataProviderRef prov = CGDataProviderCreateWithCFData((CFDataRef)buf);
    CGImageRef img = CGImageCreate(w, h, 8, 32, w * 4, cs,
        (CGBitmapInfo)(kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipFirst),
        prov, NULL, false, kCGRenderingIntentDefault);
    int ok = 0;
    if (img) {
        UIImage *ui = [UIImage imageWithCGImage:img];
        NSData *png = UIImagePNGRepresentation(ui);
        NSString *p = [NSString stringWithUTF8String:path];
        [[NSFileManager defaultManager] createDirectoryAtPath:[p stringByDeletingLastPathComponent]
                                  withIntermediateDirectories:YES attributes:nil error:NULL];
        ok = png && [png writeToFile:p options:NSDataWritingAtomic error:NULL];
        CGImageRelease(img);
    }
    if (prov) CFRelease(prov);
    if (cs) CGColorSpaceRelease(cs);
    if (ok) {
        if (outW) *outW = (int)w;
        if (outH) *outH = (int)h;
        if (outFrame) *outFrame = g_frameCount;
    }
    return ok;
}

void nano_se_fps_window(double sinceWall, int *outCount, double *outSpan, double *outFps)
{
    uint32_t cur = __atomic_load_n(&g_frameTimeIdx, __ATOMIC_ACQUIRE);
    uint32_t n = cur < 256 ? cur : 256;
    double first = 0, last = 0;
    int count = 0;
    for (uint32_t i = 0; i < n; i++) {
        double t = g_frameTimes[(cur - 1 - i) & 255];
        if (t < sinceWall) break;
        if (count == 0) last = t;
        first = t;
        count++;
    }
    double span = (count >= 2) ? (last - first) : 0.0;
    if (outCount) *outCount = count;
    if (outSpan) *outSpan = span;
    if (outFps) *outFps = (count >= 2 && span > 0.001) ? ((count - 1) / span) : 0.0;
}

void nano_se_write_telemetry(NSString *nanoDir)
{
    if (![NSThread isMainThread]) {
        NSString *d = [nanoDir retain];
        dispatch_async(dispatch_get_main_queue(), ^{
            nano_se_write_telemetry(d);
            [d release];
        });
        return;
    }
    struct task_basic_info tinfo;
    mach_msg_type_number_t count = TASK_BASIC_INFO_COUNT;
    double rssMB = 0;
    if (task_info(mach_task_self(), TASK_BASIC_INFO, (task_info_t)&tinfo, &count) == KERN_SUCCESS) {
        rssMB = tinfo.resident_size / (1024.0 * 1024.0);
    }
    double bootSec = g_firstFrameWall > g_startWall ? (g_firstFrameWall - g_startWall) : -1.0;
    UIApplication *app = [UIApplication sharedApplication];
    NSString *appState = @"unknown";
    BOOL prot = NO;
    if (app) {
        appState = app.applicationState == UIApplicationStateActive ? @"active" :
                   (app.applicationState == UIApplicationStateInactive ? @"inactive" : @"background");
        prot = app.protectedDataAvailable;
    }
    NSString *sceneState = app ? (app.applicationState == UIApplicationStateActive ? @"foregroundActive" :
        (app.applicationState == UIApplicationStateInactive ? @"foregroundInactive" : @"background")) : @"unknown";
    static const char *sname[] = { "none", "saving", "committed", "failed" };
    int st = g_saveState;
    if (st < 0 || st > 3) st = 0;
    int jitOk = g_jitSelfTest == 1;
    NSDictionary *jit = @{
        @"requested": @(!g_forced),
        @"backend": g_useTcti ? @"tcti" : @"jit",
        @"self_test": g_forced ? @"not_requested" : (jitOk ? @"passed" : @"failed"),
    };
    NSDictionary *guest = @{
        @"frame_count": @((unsigned long long)g_frameCount),
        @"boot_to_first_frame_s": @(bootSec),
        @"ready": @(g_frameCount > 0),
    };
    NSDictionary *save = @{
        @"state": [NSString stringWithUTF8String:sname[st]],
        @"generation": @(g_saveGen),
        @"last_ms": @(g_saveLastMs),
    };
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    [d setObject:@2 forKey:@"schema"];
    [d setObject:[NSString stringWithUTF8String:g_buildId] forKey:@"build_id"];
    [d setObject:[NSString stringWithUTF8String:g_launchId] forKey:@"launch_id"];
    [d setObject:[NSString stringWithUTF8String:g_runId] forKey:@"run_id"];
    [d setObject:@((long)getpid()) forKey:@"pid"];
    [d setObject:@((int)g_heartbeat) forKey:@"heartbeat"];
#if defined(NANO_SE_TESTING) && NANO_SE_TESTING
    [d setObject:@YES forKey:@"test_build"];
#else
    [d setObject:@NO forKey:@"test_build"];
#endif
    [d setObject:appState forKey:@"app_state"];
    [d setObject:sceneState forKey:@"scene_state"];
    [d setObject:@(prot) forKey:@"protected_data_available"];
    [d setObject:@(g_loadRejected != 0) forKey:@"load_rejected"];
    [d setObject:jit forKey:@"jit"];
    [d setObject:guest forKey:@"guest"];
    [d setObject:save forKey:@"save"];
    [d setObject:(nano_se_model() == NANO_MODEL_NANO6 ? @"nano6" : @"nano7") forKey:@"model"];
    [d setObject:(g_useTcti ? @"tcti" : @"jit") forKey:@"backend"];
    [d setObject:@(!g_useTcti) forKey:@"selected_jit"];
    [d setObject:@(bootSec) forKey:@"boot_to_first_frame_s"];
    [d setObject:@((unsigned long long)g_frameCount) forKey:@"frames"];
    [d setObject:@(rssMB) forKey:@"rss_mb"];
    NSData *data = [NSJSONSerialization dataWithJSONObject:d options:0 error:NULL];
    if (!data) return;
    NSMutableData *out = [NSMutableData dataWithData:data];
    [out appendBytes:"\n" length:1];
    NSString *path = [nanoDir stringByAppendingPathComponent:@"b0-status.json"];
    [out writeToFile:path options:NSDataWritingAtomic error:NULL];
}

#endif /* __aarch64__ */
