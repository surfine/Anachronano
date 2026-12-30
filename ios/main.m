// SPDX-License-Identifier: MIT
/*
 * NanoOnTouch4 -- run the iPod nano 7G (RetailOS) inside an iPod touch.
 *
 * The app spawns a bundled QEMU (nano7 machine, built for armv7 iOS 6) with
 * its VNC server bound to loopback, then renders that framebuffer in a
 * UIImageView and forwards touches/keys as RFB pointer/key events.
 *
 * MRC (no ARC): the armv7 iOS 6 toolchain has no libarclite.
 */
#import <MediaPlayer/MediaPlayer.h>
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#include <sqlite3.h>
#include <math.h>
#include <spawn.h>
#include <sys/mman.h>
#include <signal.h>
#include <poll.h>
#include <pthread.h>
#include <sys/wait.h>
#include <sys/sysctl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <mach-o/dyld.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>

#include "rfb.h"
#ifdef NANO_INPROC_APP
extern int nano_qemu_run(int argc, char **argv);
#endif
#import "nanoargs.h"
#import "nano_boot.h"
#import "nano6_disk.h"
#ifndef __aarch64__
#import "nano6_rebuild.h"
#endif
#import "audio.h"
#import "link.h"
#import "screen.h"
#import "mic.h"
#import "testhooks.h"
#import "memos.h"
#import "modern_disk.h"
#import "modern_vpod.h"
#import "pim.h"
#import "unity.h"
#import "watch.h"
#if defined(__aarch64__)
#import "se_bridge.h"
#import "se_jit.h"
#import "modern_media.h"
#import "modern_photos.h"
#import "modern_video.h"
#import "modern_handoff.h"
#import "modern_clock.h"
#import "modern_pim.h"
#import "modern_rec.h"
#import "se_bench.h"
#else
#import "airpods/client.h"
#endif

#define QEMU        "qemu-system-arm"   /* so begins the name of each */
#define STOP_TICKS  300                 /* 0.1 s: for QEMU to save */

extern char **environ;

#include <sys/utsname.h>
#include "nano_devices.h"
#include "nano_layout.h"
static NanoWindow *g_window;

@interface NanoGlass : UIImageView {
@public
    UIEdgeInsets bleed;
}
@end
@implementation NanoGlass
- (BOOL)pointInside:(CGPoint)p withEvent:(UIEvent *)event
{
    CGFloat l = bleed.left > 0 ? bleed.left : 12;
    CGFloat r = bleed.right > 0 ? bleed.right : 12;
    CGFloat t = bleed.top > 0 ? bleed.top : 12;
    CGFloat b = bleed.bottom > 0 ? bleed.bottom : 12;
    CGRect hit = CGRectMake(-l, -t, self.bounds.size.width + l + r,
                            self.bounds.size.height + t + b);
    return CGRectContainsPoint(hit, p);
}
@end

static CGRect panelRect(NanoRect r, CGRect safe)
{
    return CGRectMake(r.x + safe.origin.x, r.y + safe.origin.y, r.w, r.h);
}

@interface NanoViewController : UIViewController <UIActionSheetDelegate, MPMediaPickerControllerDelegate> {
    UIImageView *_screen;
    UILabel *_status;           /* on the boot cover, until the first frame */
    UIView *_cover;
    UIActivityIndicatorView *_spin;
    NSMutableArray *_keys;      /* the side buttons, laid out by -layout */
    UIButton *_airpods, *_zoom;
    NSString *_diskState;
    BOOL _large, _manualPause, _busy;
    UIButton *_controls;
    int _turns;
    uint32_t _heldKeys[5];
#if defined(__aarch64__)
    UILabel *_modeBanner;       /* shown when JIT is unavailable (TCTI fallback) */
    BOOL _acceptTcti;           /* user chose interpreter while waiting for StikDebug */
    BOOL _waitingJit;
    BOOL _vpnAsked;
    UILabel *_toast;            /* lightweight auto-dismissing status toast */
    NSUInteger _toastGen;
    UITouch *_mtTouches[2];     /* active fingers for nano 6G 2-finger multitouch */
#else
    UIActionSheet *_airpodsSheet;
    int _airpodsModes[5];       /* of the sheet's buttons */
#endif
    BOOL _shown;
    rfb_t *_rfb;
    UITouch *_contact;  /* UIKit owns the touch through end/cancel */
    int _rfbReady;
    UIImage *_frame;
    volatile int _running;
    int _vncPort;
    NSTimer *_bgTimer;          /* playing on in the background */
    UIBackgroundTaskIdentifier _bgTask;
    UIBackgroundTaskIdentifier _parkTask;
    NSTimer *_parkTimer;
    pid_t _parking;
    BOOL _parked, _discard;
    unsigned _parkTurn;         /* +1 when a park begins or is called off */
    BOOL _parkSoon;             /* begun, and QEMU does not know yet */
    double _parkUntil;
    int _bgPaused;              /* seconds without music there */
    int _bgWait;                /* .. until the nano is stopped */
    BOOL _front;                /* not between DidEnterBackground and
                                 * WillEnterForeground */
    int _leaving;               /* the song is on its way to iOS */
    int _nanoNewer;             /* it did not get there */
    volatile pid_t _pid;
    /* display: the RFB thread copies into the back buffer, a 30 Hz timer on
     * the main thread publishes the front buffer (no per-frame UIImage churn) */
    uint8_t *_fbBack;
    uint8_t *_fbFront;
    size_t _fbBytes;
    pthread_mutex_t _fbLock;
    volatile int _fbDirty;
    BOOL _awaitingFeedback;  /* protected by _fbLock */
    NSTimer *_dispTimer;
    int _fbW, _fbH;
    int _autostarted;
    int _refreshTick;
    CALayer *_direct;           /* shows the surfaces QEMU draws into */
    volatile BOOL _directOn;    /* this QEMU uses them: no pictures by VNC */
    /* stop() running (QEMU saving its state); start() waits for it */
    volatile int _stopping;
    /* from start() until QEMU has a pid; stop() waits for it */
    volatile int _spawning;
    volatile int _starts;       /* of which one stop: and lost: are */
#ifdef NANO_INPROC_APP
    int _inprocArgc;
    char **_inprocArgv;
#endif
}
- (void)start;
- (void)stop:(int)which;
- (void)enterBackground:(UIApplication *)app;
#if !defined(__aarch64__)
- (void)stopForBackground:(UIApplication *)app;
- (void)leaveNano:(UIApplication *)app;
- (void)playInBackground;
#endif
- (void)resumeFromBackground;
- (void)sendKey:(uint32_t)ks down:(BOOL)down;
@end

static BOOL usingSix(void)
{
#if defined(__aarch64__)
    return nano_se_model() == NANO_MODEL_NANO6;
#else
    static int selected = -1;
    if (selected < 0) selected = [[NSUserDefaults standardUserDefaults] boolForKey:@"NanoModel"];
    return selected;
#endif
}

static NSString *docPath(NSString *rel)
{
    NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                          NSUserDomainMask, YES)
                         objectAtIndex:0];
    return [docs stringByAppendingPathComponent:rel];
}

/* Does this process allow RWX pages?  TCG needs them; without them the
 * interpreter build (qemu-system-arm-tci) is the only option. */
static int canJIT(void)
{
    void *p = mmap(NULL, 4096, PROT_READ | PROT_WRITE,
                   MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    int ok = 0;

    if (p == MAP_FAILED) {
        return 0;
    }
    ok = (mprotect(p, 4096, PROT_READ | PROT_WRITE | PROT_EXEC) == 0);
    munmap(p, 4096);
    return ok;
}

static int fileExists(NSString *path)
{
    return [[NSFileManager defaultManager] fileExistsAtPath:path];
}

static NSString *nanoDataDir(void)
{
    NSString *d = docPath(@"nano");
    if (fileExists([d stringByAppendingPathComponent:@"args.txt"]) ||
        fileExists([d stringByAppendingPathComponent:@"snapshot/ram-full.bin"])) {
        return d;
    }
    NSString *alt = @"/var/mobile/Library/nanoontouch4";
    if (fileExists([alt stringByAppendingPathComponent:@"args.txt"]) ||
        fileExists([alt stringByAppendingPathComponent:@"snapshot/ram-full.bin"])) {
        return alt;
    }
    return d;
}

static NSString *logDir(void)
{
#ifdef NANO_TEST
    return @TEST_DIR "ap";
#else
    return nanoDataDir();
#endif
}

static NSString *tailOfFile(NSString *path, NSUInteger maxBytes)
{
    NSData *d = [NSData dataWithContentsOfFile:path];
    NSUInteger off;

    if (!d) {
        return @"(no log)";
    }
    off = [d length] > maxBytes ? [d length] - maxBytes : 0;
    d = [d subdataWithRange:NSMakeRange(off, [d length] - off)];
    return [[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding]
            autorelease];
}

/* ---------------------------------------------------------------- QEMU --- */

/* Does exec of the bundled binary work at all?  Runs "<binary> -version"
 * with output discarded; returns 1 when the child ran and exited cleanly. */
static int probeExec(NSString *exe)
{
    const char *argv[3];
    posix_spawn_file_actions_t acts;
    pid_t pid = 0;
    int st = 0, rc;

    argv[0] = [exe UTF8String];
    argv[1] = "-version";
    argv[2] = NULL;
    posix_spawn_file_actions_init(&acts);
    posix_spawn_file_actions_addopen(&acts, 1, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_adddup2(&acts, 1, 2);
    rc = posix_spawn(&pid, argv[0], &acts, NULL, (char **)argv, environ);
    posix_spawn_file_actions_destroy(&acts);
    if (rc != 0) {
        return 0;
    }
    if (waitpid(pid, &st, 0) != pid) {
        return 0;
    }
    return WIFEXITED(st) && WEXITSTATUS(st) == 0;
}

static pid_t spawnQemu(NSString *bundlePath, NSString *binary, int *vncPort)
{
    NSString *exe = [bundlePath stringByAppendingPathComponent:binary];
    NSString *nanoDir = nanoDataDir();
    /* 磁碟模式：有 nand.next.n7pg 就換上（舊的 NAND 與裝置狀態留為 *.previous） */
    if (!usingSix()) nano_disk_activate_pending(nanoDir);
    NSString *text = [NSString stringWithContentsOfFile:
                          [nanoDir stringByAppendingPathComponent:@"args.txt"]
                                               encoding:NSUTF8StringEncoding
                                                  error:NULL];
    if (usingSix()) {
        NSString *dir = docPath(@"nano6");
        NSString *st = [n6Mount(dir) stringByAppendingPathComponent:nano6State()];
        [[NSFileManager defaultManager] createDirectoryAtPath:st withIntermediateDirectories:YES attributes:nil error:NULL];
        setenv("NANO6_FIRMWARE", [[dir stringByAppendingPathComponent:nano6Image()] fileSystemRepresentation], 1);
        if (!nano6Service()) {
            setenv("NANO6_SAVE_ON_EXIT", "1", 1);
            if (fileExists([st stringByAppendingPathComponent:@"slot0/devices.vmstate"])) setenv("NANO6_LOAD_STATE", "1", 1);
        }
        text = [NSString stringWithFormat:@"-M\nnano6,bootrom=%@/n6g_bootrom.bin,dfu-image=%@/%@,nand-store=%@/nand-full2.bin,state-dir=%@,rtc=host,audio-out=shm:/nano7.audio\n-vnc\n127.0.0.1:0\n-display\nnone\n-chardev\nnull,id=semi\n-semihosting-config\nenable=on,target=native,chardev=semi",dir,dir,nano6Loader(),dir,st];
    }
    NSArray *args = nano_qemu_argv(exe, nanoDir, binary, text, vncPort);

    char **argv = calloc([args count] + 1, sizeof(char *));
    NSUInteger i;
    for (i = 0; i < [args count]; i++) {
        argv[i] = strdup([[args objectAtIndex:i] UTF8String]);
    }
    argv[i] = NULL;

    pid_t pid = 0;
    posix_spawn_file_actions_t acts;
    posix_spawn_file_actions_init(&acts);
    posix_spawn_file_actions_addopen(&acts, 1,
        [[logDir() stringByAppendingPathComponent:@"qemu.out"] UTF8String],
        O_WRONLY | O_CREAT | O_APPEND, 0644);
    posix_spawn_file_actions_adddup2(&acts, 1, 2);

    /* A group of its own: when this app ends while QEMU is parked (SIGSTOP), the
     * kernel wakes it (SIGHUP, SIGCONT), and it ends instead of staying in
     * memory. */
    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP);
    posix_spawnattr_setpgroup(&attr, 0);

    int rc = posix_spawn(&pid, [exe UTF8String], &acts, &attr, argv, environ);
    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&acts);
    for (i = 0; i < [args count]; i++) {
        free(argv[i]);
    }
    free(argv);
    if (rc != 0) {
        NSLog(@"posix_spawn failed: %d", rc);
        return -1;
    }
    NSLog(@"qemu pid %d", (int)pid);
    return pid;
}

/* ------------------------------------------------- the shared picture --- */

/* Surfaces that QEMU draws the panel into (nano7_sfb.c) and Core Animation
 * shows as they are.  QEMU gets their ids and the write end of a pipe in its
 * environment and writes one byte per frame, the index of the surface that
 * holds it.  The two words after the first picture tell QEMU which one is on
 * display and which one is on its way there.  With these two and one that was
 * sent meanwhile, a fourth is always free to draw into.  Without surfaces the
 * picture comes by VNC, as before.  Words 5 and 6: see refreshed:. */
#define NFB 4
#define REFRESH_LOOK 30
static void *g_pixels[NFB];
static void *g_fb[NFB];                 /* IOSurfaceRef */
static volatile uint32_t *g_fbShown;
static int g_fbPipe[2] = { -1, -1 };

/* What Core Animation has for video: the layer's contents are a queue in
 * memory shared with SpringBoard, which takes the newest picture out of it at
 * each refresh of the screen.  Without a transaction a frame costs SpringBoard
 * and this app together 2 ms less (3.9 -> 2.1 ms on an iPod touch 4). */
static struct {
    void *q;                            /* CAImageQueueRef; NULL: none */
    uint64_t id[NFB];
    BOOL (*insert)(void *, double, uint32_t, uint64_t, uint32_t, void *, void *);
    size_t (*collect)(void *);
    void (*flush)(void *);
} g_queue;

static void queueMake(int h)
{
    void *(*create)(uint32_t, uint32_t, uint32_t) =
        dlsym(RTLD_DEFAULT, "CAImageQueueCreate");
    uint64_t (*buffer)(void *, void *, uint32_t) =
        dlsym(RTLD_DEFAULT, "CAImageQueueRegisterIOSurfaceBuffer");
    void (*flags)(void *, uint32_t, uint32_t) =
        dlsym(RTLD_DEFAULT, "CAImageQueueSetFlags");
    int i;

    g_queue.insert = dlsym(RTLD_DEFAULT, "CAImageQueueInsertImage");
    g_queue.collect = dlsym(RTLD_DEFAULT, "CAImageQueueCollect");
    g_queue.flush = dlsym(RTLD_DEFAULT, "CAImageQueueFlush");
    if (!create || !buffer || !flags || !g_queue.insert || !g_queue.collect ||
        !g_queue.flush) {
        return;
    }
    g_queue.q = create(240, h, 2 * NFB);
    if (g_queue.q) {
        flags(g_queue.q, 1, 1);         /* shown without a transaction */
        for (i = 0; i < NFB; i++) {
            g_queue.id[i] = buffer(g_queue.q, g_fb[i], 0);
        }
    }
}

/* NO: no queue */
static BOOL queuePut(int k)
{
    if (!g_queue.q) {
        return NO;
    }
    g_queue.collect(g_queue.q);
    if (!g_queue.insert(g_queue.q, CACurrentMediaTime(), 3 /* a buffer */,
                        g_queue.id[k], 1 /* opaque */, NULL, NULL)) {
        /* full: nobody looks (screen off, another app in front) */
        g_queue.flush(g_queue.q);
        g_queue.collect(g_queue.q);
        g_queue.insert(g_queue.q, CACurrentMediaTime(), 3, g_queue.id[k], 1,
                       NULL, NULL);
    }
    return YES;
}

static BOOL fbMake(void)
{
    void *h = dlopen("/System/Library/PrivateFrameworks/IOSurface.framework/"
                     "IOSurface", RTLD_LAZY);
    void *(*create)(CFDictionaryRef) = h ? dlsym(h, "IOSurfaceCreate") : NULL;
    void *(*base)(void *) = h ? dlsym(h, "IOSurfaceGetBaseAddress") : NULL;
    uint32_t (*ident)(void *) = h ? dlsym(h, "IOSurfaceGetID") : NULL;
    size_t (*bpr)(void *) = h ? dlsym(h, "IOSurfaceGetBytesPerRow") : NULL;
    NSMutableArray *ids = [NSMutableArray array];
    NSDictionary *d;
    int i;

    if (g_fbShown) {
        return YES;
    }
    if (!create || !base || !ident || !bpr || pipe(g_fbPipe) < 0) {
        return NO;
    }
    int fbH = usingSix() ? 240 : 432;
    d = [NSDictionary dictionaryWithObjectsAndKeys:
         [NSNumber numberWithInt:240], @"IOSurfaceWidth",
         [NSNumber numberWithInt:fbH], @"IOSurfaceHeight",
         [NSNumber numberWithInt:240 * 4], @"IOSurfaceBytesPerRow",
         [NSNumber numberWithInt:4], @"IOSurfaceBytesPerElement",
         [NSNumber numberWithInt:240 * fbH * 4 + 4096], @"IOSurfaceAllocSize",
         [NSNumber numberWithInt:'BGRA'], @"IOSurfacePixelFormat",
         [NSNumber numberWithInt:0x400], @"IOSurfaceCacheMode", /* write-combined */
         [NSNumber numberWithBool:YES], @"IOSurfaceIsGlobal", nil];
    for (i = 0; i < NFB; i++) {
        g_fb[i] = create((CFDictionaryRef)d);
        if (!g_fb[i] || bpr(g_fb[i]) != 240 * 4) {
            return NO;
        }
        g_pixels[i] = base(g_fb[i]);
        [ids addObject:[NSString stringWithFormat:@"%u", ident(g_fb[i])]];
    }
    fcntl(g_fbPipe[0], F_SETFD, FD_CLOEXEC);
    setenv("NANO7_FB_SURF", [[ids componentsJoinedByString:@","] UTF8String], 1);
    setenv("NANO7_FB_FD", [[NSString stringWithFormat:@"%d", g_fbPipe[1]] UTF8String], 1);
    g_fbShown = (volatile uint32_t *)((char *)base(g_fb[0]) + 240 * fbH * 4);
    queueMake(fbH);
    return YES;
}

/* ----------------------------------------------------------------- UI --- */

@implementation NanoViewController

- (id)init
{
    if ((self = [super init])) {
        pthread_mutex_init(&_fbLock, NULL);
        _bgTask = UIBackgroundTaskInvalid;
        _parkTask = UIBackgroundTaskInvalid;
        _front = YES;
    }
    return self;
}

- (void)dealloc
{
    pthread_mutex_destroy(&_fbLock);
    [super dealloc];
}

/* The side buttons of the nano 7, drawn as thin glyphs on the black glass
 * either side of its screen: left edge (top to bottom) volume up, play /
 * pause, volume down, as on the device; right, sleep / wake at the top and
 * Home at the bottom.  Each is down for the guest from the touch on, until the
 * finger leaves: the nano tells clicks, double and triple clicks and holds
 * apart itself.  The press glow is UIKit's own (showsTouchWhenHighlighted).  Between the right ones, while AirPods with
 * listening modes are connected, one of iOS's: it lists the modes. */
enum { G_PLUS, G_MINUS, G_PLAY, G_SLEEP, G_HOME, G_AIRPODS, G_ZOOM };

static UIImage *glyph(int kind, CGFloat alpha)
{
    CGSize sz = CGSizeMake(22, 22);
    CGContextRef c;
    UIImage *img;

    UIGraphicsBeginImageContextWithOptions(sz, NO, 0);
    c = UIGraphicsGetCurrentContext();
    [[UIColor colorWithWhite:1 alpha:alpha] set];
    CGContextSetLineWidth(c, 1.5);
    CGContextSetLineCap(c, kCGLineCapRound);
    switch (kind) {
    case G_PLUS:
        CGContextMoveToPoint(c, 11, 5.5); CGContextAddLineToPoint(c, 11, 16.5);
        /* fall through */
    case G_MINUS:
        CGContextMoveToPoint(c, 5.5, 11); CGContextAddLineToPoint(c, 16.5, 11);
        CGContextStrokePath(c);
        break;
    case G_PLAY:                        /* the nano's play / pause mark */
        CGContextMoveToPoint(c, 3.5, 6.5); CGContextAddLineToPoint(c, 10.5, 11);
        CGContextAddLineToPoint(c, 3.5, 15.5); CGContextClosePath(c);
        CGContextFillPath(c);
        CGContextFillRect(c, CGRectMake(13, 6.5, 2.25, 9));
        CGContextFillRect(c, CGRectMake(17.25, 6.5, 2.25, 9));
        break;
    case G_SLEEP:
        CGContextAddArc(c, 11, 11.75, 6, -M_PI / 2 + 0.75, 3 * M_PI / 2 - 0.75, 0);
        CGContextStrokePath(c);
        CGContextMoveToPoint(c, 11, 4); CGContextAddLineToPoint(c, 11, 10.5);
        CGContextStrokePath(c);
        break;
    case G_ZOOM:
        CGContextStrokeRect(c, CGRectMake(3, 3, 16, 16));
        CGContextMoveToPoint(c, 8, 14);
        CGContextAddLineToPoint(c, 14, 8);
        CGContextAddLineToPoint(c, 10, 8);
        CGContextMoveToPoint(c, 14, 8);
        CGContextAddLineToPoint(c, 14, 12);
        CGContextStrokePath(c);
        break;
    case G_HOME:                        /* the rounded square of the Home button */
        CGContextAddPath(c, [UIBezierPath bezierPathWithRoundedRect:
                             CGRectMake(5.75, 5.75, 10.5, 10.5) cornerRadius:3].CGPath);
        CGContextStrokePath(c);
        break;
    case G_AIRPODS:                     /* two buds, their stems inside */
        CGContextAddEllipseInRect(c, CGRectMake(3, 4, 5.5, 5.5));
        CGContextAddEllipseInRect(c, CGRectMake(13.5, 4, 5.5, 5.5));
        CGContextMoveToPoint(c, 8.5, 6.75); CGContextAddLineToPoint(c, 8.5, 16.5);
        CGContextMoveToPoint(c, 13.5, 6.75); CGContextAddLineToPoint(c, 13.5, 16.5);
        CGContextStrokePath(c);
        break;
    }
    img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return img;
}

- (UIButton *)sideKey:(int)kind keysym:(uint32_t)ks label:(NSString *)name
{
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];

    [b setImage:glyph(kind, 0.42) forState:UIControlStateNormal];
    [b setImage:glyph(kind, 0.95) forState:UIControlStateHighlighted];
    [b setImage:glyph(kind, 0.16) forState:UIControlStateDisabled];
    b.showsTouchWhenHighlighted = YES;
    b.tag = (NSInteger)ks;
    b.accessibilityLabel = name;
    b.enabled = NO;                     /* until the guest is on screen */
    [b addTarget:self action:@selector(sideKeyDown:)
        forControlEvents:UIControlEventTouchDown];
    [b addTarget:self action:@selector(sideKeyUp:)
        forControlEvents:UIControlEventTouchUpInside |
                         UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    [self.view addSubview:b];
    [_keys addObject:b];
    return b;
}

- (void)loadView
{
#if defined(__aarch64__)
    CGRect af = [[UIScreen mainScreen] bounds];
#else
    CGRect af = [[UIScreen mainScreen] applicationFrame];
#endif
    UIView *v = [[UIView alloc] initWithFrame:CGRectMake(0, 0, af.size.width, af.size.height)];
    UILongPressGestureRecognizer *lp;
    UITapGestureRecognizer *tap;

    v.backgroundColor = [UIColor blackColor];
    self.view = v;
    [v release];

    /* iOS shows no volume overlay while a volume slider is on the screen, this
     * one out of sight: the nano shows its own */
    MPVolumeView *vol = [[MPVolumeView alloc]
                            initWithFrame:CGRectMake(-300, -100, 100, 20)];
    [v addSubview:vol];
    [vol release];

    _screen = [[NanoGlass alloc] initWithFrame:CGRectZero];
    _screen.userInteractionEnabled = YES;
#if defined(__aarch64__)
    _screen.multipleTouchEnabled = (nano_se_model() == NANO_MODEL_NANO6);
#else
    _screen.multipleTouchEnabled = NO;
#endif
    _screen.contentMode = UIViewContentModeScaleToFill;  /* frame keeps panel aspect */
    _screen.backgroundColor = [UIColor blackColor];
    _screen.layer.magnificationFilter = kCAFilterNearest;   /* crisp pixels */
    [v addSubview:_screen];
#if defined(__aarch64__)
    _direct = [[CALayer alloc] init];
    _direct.opaque = YES;
    _direct.magnificationFilter = kCAFilterLinear;
    [_screen.layer addSublayer:_direct];
#else
    if (!_direct && fbMake()) {
        _direct = [[CALayer alloc] init];
        _direct.opaque = YES;
        _direct.magnificationFilter = kCAFilterNearest;
        _direct.contents = (id)g_queue.q;
        [NSThread detachNewThreadSelector:@selector(directThread)
                                 toTarget:self withObject:nil];
        CADisplayLink *link =
            [CADisplayLink displayLinkWithTarget:self
                                        selector:@selector(refreshed:)];
        link.frameInterval = REFRESH_LOOK;
        [link addToRunLoop:[NSRunLoop mainRunLoop]
                   forMode:NSRunLoopCommonModes];
    }
    if (_direct) {
        [_screen.layer addSublayer:_direct];
    }
#endif

    /* boot cover: a spinner and one line of status over the screen area,
     * faded out with the first frame; long-press it for qemu.out, tap it to
     * start a machine that is not running */
    _cover = [[UIView alloc] initWithFrame:CGRectZero];
    _cover.backgroundColor = [UIColor blackColor];
    _spin = [[UIActivityIndicatorView alloc]
             initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleWhite];
    [_spin startAnimating];
    [_cover addSubview:_spin];
    _status = [[UILabel alloc] initWithFrame:CGRectZero];
    _status.font = [UIFont systemFontOfSize:12];
    _status.textColor = [UIColor colorWithWhite:0.55 alpha:1];
    _status.backgroundColor = [UIColor clearColor];
    _status.textAlignment = (NSTextAlignment)UITextAlignmentCenter;
    _status.numberOfLines = 2;
    _status.text = @"";
    [_cover addSubview:_status];
    [v addSubview:_cover];
    lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(showLog)];
    [_cover addGestureRecognizer:lp];
    [lp release];
    tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(coverTap)];
    [_cover addGestureRecognizer:tap];
    [tap release];

    _keys = [[NSMutableArray alloc] init];
    [self sideKey:G_PLUS keysym:0xff52 label:@"Volume Up"];
    [self sideKey:G_PLAY keysym:' ' label:@"Play/Pause"];
    [self sideKey:G_MINUS keysym:0xff54 label:@"Volume Down"];
    [self sideKey:G_SLEEP keysym:'p' label:@"Sleep/Wake"];
    [self sideKey:G_HOME keysym:'h' label:@"Home"];
#if !defined(__aarch64__)
    _airpods = [self sideKey:G_AIRPODS keysym:0 label:airpodsText(0)];
    [_airpods removeTarget:self action:NULL
          forControlEvents:UIControlEventAllEvents];
    [_airpods addTarget:self action:@selector(airpodsTap)
       forControlEvents:UIControlEventTouchUpInside];
    _airpods.hidden = YES;
    [NSTimer scheduledTimerWithTimeInterval:1 target:self
        selector:@selector(airpodsTick) userInfo:nil repeats:YES];
#else
    _airpods = [self sideKey:G_AIRPODS keysym:0 label:@"與 iOS 互通"];
    [_airpods removeTarget:self action:NULL forControlEvents:UIControlEventAllEvents];
    [_airpods setImage:[UIImage systemImageNamed:@"arrow.left.arrow.right"] forState:UIControlStateNormal];
    [_airpods setImage:nil forState:UIControlStateHighlighted];
    _airpods.tintColor = [UIColor colorWithWhite:1 alpha:0.6];
    _airpods.enabled = YES;
    [_airpods addTarget:self action:@selector(syncMenu) forControlEvents:UIControlEventTouchUpInside];
    _modeBanner = [[UILabel alloc] initWithFrame:CGRectZero];
    _modeBanner.font = [UIFont systemFontOfSize:11];
    _modeBanner.textColor = [UIColor colorWithWhite:0.75 alpha:1];
    _modeBanner.backgroundColor = [UIColor clearColor];
    _modeBanner.textAlignment = NSTextAlignmentCenter;
    _modeBanner.hidden = YES;
    [v addSubview:_modeBanner];
#endif

    _diskState = [[n6ActiveRoot(docPath(@"nano6")) stringByAppendingPathComponent:nano6State()] copy];
    _controls = [UIButton buttonWithType:UIButtonTypeCustom];
    [_controls setTitle:@"控制" forState:UIControlStateNormal];
    [_controls addTarget:self action:@selector(showControls) forControlEvents:UIControlEventTouchUpInside];
    [v addSubview:_controls];
    _zoom = [self sideKey:G_ZOOM keysym:0 label:@"放大畫面"];
    [_zoom removeTarget:self action:NULL forControlEvents:UIControlEventAllEvents];
    [_zoom addTarget:self action:@selector(toggleSize)
           forControlEvents:UIControlEventTouchUpInside];
#if !defined(__aarch64__)
    /* 長按「放大畫面」：iPod 磁碟模式（touch 4 用 UIActionSheet） */
    {
        UILongPressGestureRecognizer *diskLP =
            [[UILongPressGestureRecognizer alloc] initWithTarget:self
                                                         action:@selector(diskMenu:)];
        [_zoom addGestureRecognizer:diskLP];
        [diskLP release];
    }
#endif
#ifdef NANO_TEST
    _large = fileExists(@TEST_DIR "ap/large");
#else
    _large = [[NSUserDefaults standardUserDefaults] boolForKey:@"NanoLarge"];
#endif
    [self layout];
}

- (void)toggleSize
{
    if (_contact) return;
    _large = !_large;
#ifdef NANO_TEST
    if (_large) [@"" writeToFile:@TEST_DIR "ap/large" atomically:YES
                        encoding:NSUTF8StringEncoding error:NULL];
    else unlink(TEST_DIR "ap/large");
#else
    [[NSUserDefaults standardUserDefaults] setBool:_large forKey:@"NanoLarge"];
#endif
    [self layout];
}

#if defined(__aarch64__)
- (void)switchToModel:(int)target
{
    int cur = nano_se_model();
    if (target == cur) return;
    if (!_running) {
        [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(start) object:nil];
        nano_se_set_model(target);
        _screen.multipleTouchEnabled = (target == NANO_MODEL_NANO6);
        _mtTouches[0] = nil;
        _mtTouches[1] = nil;
        _contact = nil;
        _shown = NO;
        _cover.hidden = NO;
        _cover.alpha = 1;
        [self layout];
        [self start];
        return;
    }
    NSString *targetName = (target == NANO_MODEL_NANO6) ? @"iPod nano 6" : @"iPod nano 7";
    NSString *msg = nano_se_model_ready(target)
        ? [NSString stringWithFormat:@"會先自動存檔再關閉 App，重新點開就會進入 %@。", targetName]
        : [NSString stringWithFormat:@"會先自動存檔並切換為 %@（請把開機檔放進 Documents/%@）。",
                                     targetName, target == NANO_MODEL_NANO6 ? @"nano6" : @"nano"];
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"切換至 %@？", targetName]
        message:msg preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:@"存檔並關閉" style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *a) {
            (void)a;
            [self setStatus:@"正在存檔…"];
            nano_se_pause_and_save_done(^{
                nano_se_set_model(target);
                exit(0);
            });
        }]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)syncMenu
{
    int cur = nano_se_model();
    UIAlertController *menu = [UIAlertController alertControllerWithTitle:@"與 iOS 互通"
        message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    if (cur == NANO_MODEL_NANO6) {
        [menu addAction:[UIAlertAction actionWithTitle:@"同步本機音樂／重建曲庫" style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a){ (void)a; nano_modern_media_import(self); }]];
        [menu addAction:[UIAlertAction actionWithTitle:@"匯入照片" style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a){ (void)a; nano_modern_photos_import(self); }]];
        [menu addAction:[UIAlertAction actionWithTitle:@"匯出錄音與運動紀錄" style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a){ (void)a; nano_modern_rec_menu(self, _airpods); }]];
        [menu addAction:[UIAlertAction actionWithTitle:@"虛擬 iPod 檔案與生態管理" style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a){ (void)a; nano_vpod_present(self, docPath(@"nano6"), YES, _airpods); }]];
        [menu addAction:[UIAlertAction actionWithTitle:@"iOS 系統連動狀態" style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a){
                (void)a;
                UIDevice *dev = [UIDevice currentDevice];
                int pct = dev.batteryLevel >= 0 ? (int)lrintf(dev.batteryLevel * 100) : -1;
                NSString *batt = pct >= 0 ? [NSString stringWithFormat:@"%d%%", pct] : @"未知";
                NSString *tz = [[NSTimeZone localTimeZone] name] ?: @"系統時區";
                NSString *info = [NSString stringWithFormat:
                    @"已啟用與 iOS 的雙向連動：\n"
                    @"• 音量與亮度雙向同步\n"
                    @"• 電量與充電狀態同步（目前 %@）\n"
                    @"• 本機時區與系統時鐘同步（%@）\n"
                    @"• 鎖定畫面／控制中心／AirPods 播放狀態\n"
                    @"• 音樂曲庫與相簿匯入（自動重建並熱重載磁碟）\n"
                    @"• 錄音與 Nike+iPod 運動紀錄自動匯出至「檔案」",
                    batt, tz];
                UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"iPod nano 6 × iOS 連動"
                    message:info preferredStyle:UIAlertControllerStyleAlert];
                [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
                [self presentViewController:ac animated:YES completion:nil];
            }]];
    } else {
        [menu addAction:[UIAlertAction actionWithTitle:@"Apple Music／曲庫同步" style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a){ (void)a; nano_modern_media_import(self); }]];
        [menu addAction:[UIAlertAction actionWithTitle:@"與「音樂」接續播放" style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a){ (void)a; nano_modern_handoff_menu(self,_airpods); }]];
        [menu addAction:[UIAlertAction actionWithTitle:@"加入影片" style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a){ (void)a; nano_modern_video_import(self); }]];
        [menu addAction:[UIAlertAction actionWithTitle:@"匯入照片" style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a){ (void)a; nano_modern_photos_import(self); }]];
        [menu addAction:[UIAlertAction actionWithTitle:@"聯絡人、行事曆與筆記" style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a){ (void)a; nano_modern_pim_menu(self, _airpods); }]];
        [menu addAction:[UIAlertAction actionWithTitle:nano_mic_enabled() ? @"✓ 使用麥克風" : @"使用麥克風"
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *a){ (void)a; nano_mic_toggle(self); }]];
        [menu addAction:[UIAlertAction actionWithTitle:@"匯出錄音與運動紀錄" style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a){ (void)a; nano_modern_rec_menu(self, _airpods); }]];
        [menu addAction:[UIAlertAction actionWithTitle:@"計時器與設定" style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a){ (void)a; nano_modern_clock_present(self); }]];
        [menu addAction:[UIAlertAction actionWithTitle:@"虛擬 iPod 檔案與生態管理" style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a){ (void)a; nano_vpod_present(self, docPath(@"nano"), NO, _airpods); }]];
    }
    [menu addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    menu.popoverPresentationController.sourceView = _airpods;
    menu.popoverPresentationController.sourceRect = _airpods.bounds;
    [self presentViewController:menu animated:YES completion:nil];
}
- (void)viewSafeAreaInsetsDidChange
{
    [super viewSafeAreaInsetsDidChange];
    if (_zoom) [self layout];
}
- (void)viewDidLayoutSubviews
{
    [super viewDidLayoutSubviews];
    if (_zoom) [self layout];
}
- (UIRectEdge)preferredScreenEdgesDeferringSystemGestures
{
    return UIRectEdgeAll;
}
#endif

- (void)layout
{
    CGRect b = self.view.bounds;
    struct utsname u;
    const char *machine = uname(&u) == 0 ? u.machine : "";
#if defined(__aarch64__)
    UIScreen *panel = self.view.window.windowScene.screen ?: [UIScreen mainScreen];
    b = UIEdgeInsetsInsetRect(b, self.view.safeAreaInsets);
    CGFloat px = panel.nativeScale;
    int wPx = (int)lrint(panel.nativeBounds.size.width);
    int hPx = (int)lrint(panel.nativeBounds.size.height);
#else
    UIScreen *panel = [UIScreen mainScreen];
    CGFloat px = panel.scale;
    int wPx = (int)lrint(panel.bounds.size.width * px);
    int hPx = (int)lrint(panel.bounds.size.height * px);
#endif
    int ppi = nano_device_ppi(machine, wPx, hPx, px);
    BOOL isNano6 = usingSix();
    BOOL side = (_turns & 1);
    int ph = isNano6 ? 240 : 432;
    NanoLayout plan = nano_layout_for(b.size.width,b.size.height,px,ppi,_large,side ? ph : 240,
        side ? 240 : ph, isNano6 ? 220 : 202, isNano6 ? NANO_KEY_NANO6 : NANO_KEY_ALL, 44);
    _controls.frame = CGRectMake(CGRectGetMidX(b)-42, b.origin.y, 84, 44);
    CGRect f = panelRect(plan.lcd,b);
    CGFloat w = f.size.width, h = f.size.height;
    int i;
    NSString *filter = _large ? kCAFilterNearest : kCAFilterLinear;
#ifdef NANO_TEST
    if (fileExists(@TEST_DIR "ap/nearest")) filter = kCAFilterNearest;
#endif
    _zoom.accessibilityLabel = _large ? @"恢復真機尺寸" : @"放大畫面";
    _screen.layer.magnificationFilter = filter;
    _screen.bounds = CGRectMake(0,0,side ? h : w,side ? w : h);
    _screen.center = CGPointMake(CGRectGetMidX(f),CGRectGetMidY(f));
    _screen.transform = CGAffineTransformMakeRotation(_turns * M_PI_2);
    ((NanoGlass *)_screen)->bleed = UIEdgeInsetsMake(plan.bleedT, plan.bleedL, plan.bleedB, plan.bleedR);
#ifdef NANO_TEST
    CGRect glass = [_screen convertRect:_screen.bounds toView:nil];
    if (_screen.window) {
        [[NSString stringWithFormat:@"%f %f %f %f", glass.origin.x,
            glass.origin.y, glass.size.width, glass.size.height]
            writeToFile:@TEST_DIR "ap/glass" atomically:YES
            encoding:NSUTF8StringEncoding error:NULL];
    }
#endif
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _direct.magnificationFilter = filter;
    _direct.frame = _screen.bounds;
    [CATransaction commit];
    _cover.frame = f;
    _spin.center = CGPointMake(floor(w / 2), floor(h / 2) - 10);
    _status.frame = CGRectMake(12, floor(h / 2) + 10, w - 24, 34);
    if (isNano6) {
        /* _keys order is [Vol+, Play, Vol-, Sleep, Home, Menu(_airpods), Zoom];
         * nano_layout_nano6 maps keys[4]=Menu and zeroes keys[1]=Play, keys[5]=Home. */
        static const int kMap[7] = { 0, 1, 2, 3, 5, 4, 6 };
        for (i = 0; i < 7; i++) {
            NanoRect kr = plan.keys[kMap[i]];
            UIView *kv = (UIView *)[_keys objectAtIndex:i];
            kv.hidden = (kr.w <= 0 || kr.h <= 0);
            kv.frame = kr.w > 0 ? panelRect(kr, b) : CGRectZero;
        }
    } else {
        for (i = 0; i < 7; i++) {
            UIView *kv = (UIView *)[_keys objectAtIndex:i];
            kv.hidden = NO;
            kv.frame = panelRect(plan.keys[i], b);
        }
    }
#if defined(__aarch64__)
    _modeBanner.frame = CGRectMake(8, b.origin.y+44, b.size.width - 16, 16);
    if (_large) _modeBanner.frame = CGRectZero;

#endif
}

- (void)viewDidAppear:(BOOL)animated
{
    [super viewDidAppear:animated];
    [self layout];
#if defined(__aarch64__)
    nano_se_setup_remote_commands();
#else
    /* the lock screen's buttons, the headphones', the AirPods' */
    [[UIApplication sharedApplication] beginReceivingRemoteControlEvents];
    [self becomeFirstResponder];
#endif
}

- (BOOL)canBecomeFirstResponder
{
    return YES;
}

- (void)remoteControlReceivedWithEvent:(UIEvent *)e
{
    nano_link_remote(e);
}

- (void)sendKey:(uint32_t)ks down:(BOOL)down
{
#if defined(__aarch64__)
    if (ks) nano_se_button_keysym(ks, down ? 1 : 0);
#else
    @synchronized (self) {
        if (_rfbReady && ks) rfb_key(_rfb, down, ks);
    }
#endif
}

#include "nano6_touch_media.inc"
#include "nano_controls.inc"

- (void)sideKeyDown:(UIButton *)b
{
    NSUInteger i = [_keys indexOfObjectIdenticalTo:b];
    if (i >= 5 || _heldKeys[i]) return;
    _heldKeys[i] = (uint32_t)[b tag];
    [self sendKey:_heldKeys[i] down:YES];
}

- (void)sideKeyUp:(UIButton *)b
{
    NSUInteger i = [_keys indexOfObjectIdenticalTo:b];
    if (i >= 5 || !_heldKeys[i]) return;
    [self sendKey:_heldKeys[i] down:NO];
    _heldKeys[i] = 0;
}

#if !defined(__aarch64__)
- (void)airpodsTick
{
    BOOL on = airpodsReady() && g_s->allowed;

    _airpods.hidden = !on;
    if (!on && _airpodsSheet) {
        [_airpodsSheet dismissWithClickedButtonIndex:
            _airpodsSheet.cancelButtonIndex animated:YES];
    }
}

- (void)airpodsTap
{
    int i;

    if (_airpodsSheet || !airpodsReady()) {
        return;
    }
    _airpodsSheet = [[UIActionSheet alloc] initWithTitle:airpodsBattery()
                         delegate:self cancelButtonTitle:nil
                         destructiveButtonTitle:nil otherButtonTitles:nil];
    for (i = 0; i < 4; i++) {
        int m = airpodsOrder[i];

        if (g_s->allowed & 1u << (m - 1)) {
            _airpodsModes[[_airpodsSheet addButtonWithTitle:
                [NSString stringWithFormat:m == (int)g_s->mode ? @"\u2713 %@" : @"%@",
                                           airpodsText(m)]]] = m;
        }
    }
    _airpodsSheet.cancelButtonIndex =
        [_airpodsSheet addButtonWithTitle:airpodsText(10)];
    [_airpodsSheet showInView:self.view];
}

#endif
- (void)actionSheet:(UIActionSheet *)a didDismissWithButtonIndex:(NSInteger)i
{
    if (a.tag >= 100) {
        if (i >= 0 && i != a.cancelButtonIndex) [self chooseControl:a.tag index:i];
        return;
    }
#if !defined(__aarch64__)
    if (i >= 0 && i != a.cancelButtonIndex && airpodsReady()) {
        airpodsAsk(CTL_MODE, _airpodsModes[i]);
    }
    [_airpodsSheet autorelease];
    _airpodsSheet = nil;
#endif
}

#if defined(__aarch64__)
- (void)askForJit
{
    if (self.presentedViewController) return;
    NSString *text = nano_se_jit_livecontainer()
        ? @"JIT 能讓模擬器跑得更快。請先在 LiveContainer 設定開啟「Use LiveContainer's Bundle ID」。"
        : @"JIT 能讓模擬器跑得更快。iOS 17.4 以上要先連接 LocalDevVPN。";
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"開啟 JIT？"
        message:text preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"用 StikDebug 開啟" style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *a) { (void)a; nano_se_jit_open_stikdebug(); }]];
    if (nano_se_jit_ios_major() >= 17)
        [ac addAction:[UIAlertAction actionWithTitle:@"連接 LocalDevVPN" style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a) { (void)a; _vpnAsked = YES; nano_se_jit_open_localdevvpn(); }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"不使用 JIT 啟動" style:UIAlertActionStyleCancel
        handler:^(UIAlertAction *a) {
            (void)a;
            _acceptTcti = YES;
            [self performSelector:@selector(start) withObject:nil afterDelay:0.4];
        }]];
    [self presentViewController:ac animated:YES completion:nil];
}
#endif

- (void)coverTap
{
    if (!_running && !_stopping) {
        [self start];
    }
}

/* the first frame is on screen: drop the cover, wake the buttons */
- (void)showScreen
{
    if (_shown) {
        return;
    }
    _shown = YES;
    for (UIButton *b in _keys) {
        b.enabled = YES;
    }
    [UIView animateWithDuration:0.35 animations:^{
        _cover.alpha = 0;
    } completion:^(BOOL done) {
        [_spin stopAnimating];
        _cover.hidden = YES;
    }];
}

/* something went wrong before the first frame, or the machine stopped:
 * show the status on the cover again (a running guest keeps its last frame) */
- (void)showCover
{
    if (_shown) {
        return;
    }
    _cover.hidden = NO;
    _cover.alpha = 1;
}

#if defined(__aarch64__)
- (void)sendNano6MultiTouch
{
    if (!_running) return;
    CGRect f = _screen.bounds;
    int lw = nano_se_lcd_w(), lh = nano_se_lcd_h();
    if (f.size.width <= 0 || f.size.height <= 0) {
        _mtTouches[0] = nil;
        _mtTouches[1] = nil;
        nano_se_multitouch(0, 0, 0, 0, 0, 0);
        return;
    }
    int count = 0;
    int xs[2] = { 0, 0 }, ys[2] = { 0, 0 };
    for (int i = 0; i < 2; i++) {
        UITouch *t = _mtTouches[i];
        if (!t) continue;
        CGPoint p = [t locationInView:_screen];
        int x = (int)(p.x * (double)lw / f.size.width);
        int y = (int)(p.y * (double)lh / f.size.height);
        xs[count] = MAX(0, MIN(x, lw - 1));
        ys[count] = MAX(0, MIN(y, lh - 1));
        count++;
    }
    nano_se_multitouch(count, xs[0], ys[0], xs[1], ys[1], count > 0 ? 1 : 0);
}
#endif

- (void)forwardContact:(UITouch *)touch phase:(UITouchPhase)phase
{
    @synchronized (self) {
#if defined(__aarch64__)
        if (nano_se_model() == NANO_MODEL_NANO6) {
            if (!_running) return;
            if (phase == UITouchPhaseBegan) {
                if (touch.view != _screen) return;
                if (_mtTouches[0] != touch && _mtTouches[1] != touch) {
                    if (!_mtTouches[0]) _mtTouches[0] = touch;
                    else if (!_mtTouches[1]) _mtTouches[1] = touch;
                    else return;
                }
            } else if (phase == UITouchPhaseEnded || phase == UITouchPhaseCancelled) {
                BOOL had = NO;
                if (_mtTouches[0] == touch) { _mtTouches[0] = nil; had = YES; }
                if (_mtTouches[1] == touch) { _mtTouches[1] = nil; had = YES; }
                if (!had) return;
            } else if (_mtTouches[0] != touch && _mtTouches[1] != touch) {
                return;
            }
            [self sendNano6MultiTouch];
            return;
        }
#endif
        BOOL begin = phase == UITouchPhaseBegan;
        if (begin && !_contact && nano_link_screen_off()) {
            nano_link_screen(1);
            return;                     /* moves and up have no _contact */
        }
        BOOL down = begin || phase == UITouchPhaseMoved;
#if defined(__aarch64__)
        if (!_running || (begin ? _contact != nil : touch != _contact)) return;
        CGRect f = _screen.bounds;
        int lw = nano_se_lcd_w(), lh = nano_se_lcd_h();
        if (f.size.width <= 0 || f.size.height <= 0) {
            if (!down) {
                nano_se_touch(0, 0, 0);
                _contact = nil;
            }
            return;
        }
        CGPoint p = [touch locationInView:_screen];
        int x = (int)(p.x * (double)lw / f.size.width);
        int y = (int)(p.y * (double)lh / f.size.height);
        x = MAX(0, MIN(x, lw - 1));
        y = MAX(0, MIN(y, lh - 1));
        if (begin) {
            nano_link_contact();
        }
        nano_se_touch(x, y, begin ? 1 : (phase == UITouchPhaseMoved ? -1 : 0));
        _contact = down ? touch : nil;
#else
        if (!_rfbReady || (begin ? _contact != nil : touch != _contact)) return;
        CGRect f = _screen.bounds;
        if (f.size.width <= 0 || f.size.height <= 0) {
            if (!down) {
                rfb_pointer(_rfb, 0, 0, 0);
                _contact = nil;
            }
            return;
        }
        CGPoint p = [touch locationInView:_screen];
        int x = (int)(p.x * 240.0 / f.size.width);
        int y = (int)(p.y * (usingSix() ? 240.0 : 432.0) / f.size.height);
        x = MAX(0, MIN(x, 239));
        y = MAX(0, MIN(y, usingSix() ? 239 : 431));
        /* QEMU processes button transitions before coordinates. */
        if (begin) {
            nano_link_contact();
            rfb_pointer(_rfb, 0, x, y);
            pthread_mutex_lock(&_fbLock);
            _awaitingFeedback = YES;
            pthread_mutex_unlock(&_fbLock);
        }
        rfb_pointer(_rfb, down, x, y);
        _contact = down ? touch : nil;
#endif
    }
}

/* UIImageView forwards touches up the responder chain. Send the actual
 * contact immediately, without waiting for tap vs pan recognition. */
- (void)touchesBegan:(NSSet *)touches withEvent:(UIEvent *)event
{
#if defined(__aarch64__)
    if (nano_se_model() == NANO_MODEL_NANO6) {
        BOOL handled = NO;
        for (UITouch *touch in touches) {
            if (touch.view == _screen) {
                [self forwardContact:touch phase:UITouchPhaseBegan];
                handled = YES;
            }
        }
        if (handled) return;
        [super touchesBegan:touches withEvent:event];
        return;
    }
#endif
    for (UITouch *touch in touches) {
        if (touch.view == _screen) {
            [self forwardContact:touch phase:UITouchPhaseBegan];
            return;
        }
    }
    [super touchesBegan:touches withEvent:event];
}

- (void)touchesMoved:(NSSet *)touches withEvent:(UIEvent *)event
{
    for (UITouch *touch in touches)
        [self forwardContact:touch phase:UITouchPhaseMoved];
}

- (void)touchesEnded:(NSSet *)touches withEvent:(UIEvent *)event
{
    for (UITouch *touch in touches)
        [self forwardContact:touch phase:UITouchPhaseEnded];
}

- (void)touchesCancelled:(NSSet *)touches withEvent:(UIEvent *)event
{
    for (UITouch *touch in touches)
        [self forwardContact:touch phase:UITouchPhaseCancelled];
}

/* one byte per frame from QEMU: put that surface on the screen */
- (void)directShow:(void *)what
{
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _direct.contents = (id)what;
    _direct.hidden = NO;
    [CATransaction commit];
}

/* QEMU sends its pictures at a fixed time after a refresh of the screen
 * (nano7_lcd.c, lcd_beat), so that each refresh gets one.  It needs a time at
 * which there was one, and how long it is to the next: not quite 1/60 s.  To
 * look every REFRESH_LOOK refreshes is enough for that. */
- (void)refreshed:(CADisplayLink *)link
{
    static double first, last, period;
    static unsigned n;
    double t = link.timestamp;

    if (!period) {
        period = 1 / 60.0;
    }
    if (n && t - last < 2) {
        n += lrint((t - last) / period);
        if (n > REFRESH_LOOK) {
            period = (t - first) / (n - 1);
        }
    } else {                            /* the first, or the screen was off */
        first = t;
        n = 1;
    }
    last = t;
    if (n > REFRESH_LOOK) {
        g_fbShown[5] = (uint32_t)(uint64_t)(t * 1e6);
        g_fbShown[6] = period * 1e9;
    }
}

/* While the layer shows the queue, SpringBoard looks into it at every refresh
 * of the screen: 5 % of the CPU on an iPod touch 4, moving or not.  So a
 * picture that stays for STILL_MS is shown by itself. */
#define STILL_MS 200

- (void)directThread
{
    struct pollfd p = { .fd = g_fbPipe[0], .events = POLLIN };
    uint8_t b[64];
    ssize_t n;
    BOOL queued = NO, put;

    for (;;) {
        if (queued && poll(&p, 1, STILL_MS) == 0) @autoreleasepool {
            [self directShow:g_fb[g_fbShown[0]]];
            queued = NO;
        }
        n = read(g_fbPipe[0], b, sizeof(b));
        if (n < 0 && errno == EINTR) {
            continue;
        }
        if (n <= 0) {
            return;
        }
        if (b[n - 1] >= NFB) {
            continue;
        }
        g_fbShown[1] = b[n - 1];
        put = queuePut(b[n - 1]);
        if (!_directOn || !put || !queued) @autoreleasepool {
            [self directShow:put ? g_queue.q : g_fb[b[n - 1]]];
            queued = put;
        }
        g_fbShown[0] = b[n - 1];
        if (!_directOn) {
            _directOn = YES;
            [self performSelectorOnMainThread:@selector(directReady)
                                   withObject:nil waitUntilDone:NO];
        }
    }
}

/* the picture is there, and the input when VNC is connected as well */
- (void)directReady
{
    if (_directOn) {                    /* publishFrame may have hidden it */
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _direct.hidden = NO;
        [CATransaction commit];
    }
    @synchronized (self) {
        if (!_directOn || !_rfbReady) {
            return;
        }
        rfb_input_only(_rfb);
    }
    [self stopDisplayTimer];
    [self showScreen];
}

static void frameCb(void *ud, const uint8_t *px, int w, int h)
{
    NanoViewController *self = (NanoViewController *)ud;
    size_t bytes = (size_t)w * h * 4;
    BOOL feedback = NO;

    if (self->_directOn) {
        return;
    }
    pthread_mutex_lock(&self->_fbLock);
    if (self->_fbBack == NULL || self->_fbBytes != bytes) {
        free(self->_fbBack);
        free(self->_fbFront);
        self->_fbBack = malloc(bytes);
        self->_fbFront = malloc(bytes);
        self->_fbBytes = bytes;
        self->_fbW = w;
        self->_fbH = h;
    }
    if (self->_fbBack) {
        memcpy(self->_fbBack, px, bytes);
        self->_fbDirty = 1;
        feedback = self->_awaitingFeedback;
        self->_awaitingFeedback = NO;
    }
    pthread_mutex_unlock(&self->_fbLock);
    /* Present the first reply without waiting for the next 30 Hz tick. */
    if (feedback) {
        [self performSelectorOnMainThread:@selector(publishFrame)
                               withObject:nil waitUntilDone:NO];
    }
}

/* Keep periodic refreshes independent of expedited touch feedback. */
- (void)displayTick
{
    /* A static guest screen produces no incremental updates at all; poll a
     * full frame every ~2 s so the app can never sit on a stale black image. */
    if ((++_refreshTick % 60) == 0) {
        @synchronized (self) {
            if (_rfbReady) rfb_refresh(_rfb);
        }
    }
    [self publishFrame];
}

- (void)publishFrame
{
    int has = 0;
    CGColorSpaceRef cs;
    CGContextRef ctx;
    CGImageRef img;

    if (_directOn) {                    /* a VNC picture from before that */
        return;
    }
    pthread_mutex_lock(&_fbLock);
    if (_fbDirty && _fbFront && _fbBack) {
        uint8_t *t = _fbFront;
        _fbFront = _fbBack;
        _fbBack = t;
        _fbDirty = 0;
        has = 1;
    }
    pthread_mutex_unlock(&_fbLock);
    if (!has) {
        return;
    }
    cs = CGColorSpaceCreateDeviceRGB();
    ctx = CGBitmapContextCreate(_fbFront, _fbW, _fbH, 8, (size_t)_fbW * 4, cs,
                                (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
    CGColorSpaceRelease(cs);
    if (!ctx) {
        return;
    }
    img = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    if (img) {
        _screen.image = [UIImage imageWithCGImage:img];
        _direct.hidden = YES;
        CGImageRelease(img);
    }
    [self showScreen];
}

- (void)startDisplayTimer
{
    if (_directOn) {
        [self directReady];
        return;
    }
    if (_dispTimer) {
        return;
    }
    _dispTimer = [[NSTimer scheduledTimerWithTimeInterval:1.0 / 30.0
                                                   target:self
                                                 selector:@selector(displayTick)
                                                 userInfo:nil
                                                  repeats:YES] retain];
}

- (void)stopDisplayTimer
{
    [_dispTimer invalidate];
    [_dispTimer release];
    _dispTimer = nil;
}

- (void)setFrame:(UIImage *)img
{
    _screen.image = img;
}

- (void)rfbLoop:(int)which
{
    int tries = 0, st = 0;
    BOOL ended = NO;
    /* the TCI build needs a while before its VNC server is up, and the app is
     * the only thing on screen: keep trying for three minutes, not forty
     * seconds, and report progress so a slow boot never looks like a hang */
    while (_running && _starts == which && !_rfb && tries < 900) {
        _rfb = rfb_open("127.0.0.1", 5900 + _vncPort, 1);
        if (!_rfb) {
            pid_t pid = _pid;       /* stop() clears it */
            if (pid > 0 && waitpid(pid, &st, WNOHANG) == pid) {
                _pid = 0;
                ended = YES;
                break;
            }
            if (tries >= 25 && (tries % 25) == 0) {
                [self performSelectorOnMainThread:@selector(setStatus:)
                    withObject:[NSString stringWithFormat:
                        @"Starting\u2026 %d s", tries / 5]
                                waitUntilDone:NO];
            }
            usleep(200000);
            tries++;
        }
    }
    if (_starts != which) {
        return;                         /* stopped, and a new one is there */
    }
    if (!_rfb) {
        NSString *log = tailOfFile([logDir() stringByAppendingPathComponent:@"qemu.out"], 600);
        if (ended && [self failedToExec]) {
            return;
        }
        if (ended) {
            if (WIFSIGNALED(st)) {
                [self performSelectorOnMainThread:@selector(setStatus:)
                    withObject:[NSString stringWithFormat:@"qemu died: signal %d",
                                WTERMSIG(st)] waitUntilDone:NO];
            } else {
                [self performSelectorOnMainThread:@selector(setStatus:)
                    withObject:[NSString stringWithFormat:@"qemu exited: %d",
                                WEXITSTATUS(st)] waitUntilDone:NO];
            }
        }
        NSLog(@"qemu.out: %@", log);
        [self lost:which again:ended];
        return;
    }
    rfb_set_frame_cb(_rfb, frameCb, self);
    @synchronized (self) { _rfbReady = 1; }
    [self performSelectorOnMainThread:@selector(startDisplayTimer)
                           withObject:nil waitUntilDone:NO];
    [self performSelectorOnMainThread:@selector(setStatus:)
                           withObject:[NSString stringWithFormat:@"running %dx%d on :%d",
                                   rfb_width(_rfb), rfb_height(_rfb),
                                   5900 + _vncPort]
                        waitUntilDone:NO];
    while (_running) {
        if (rfb_pump(_rfb) < 0) {
            break;
        }
        /* cap at ~120 Hz: the guest can redraw faster than we can present */
        usleep(8000);
    }
    [self performSelectorOnMainThread:@selector(stopDisplayTimer)
                           withObject:nil waitUntilDone:NO];
    @synchronized (self) {
        _contact = nil;
        _rfbReady = 0;
        rfb_t *r = _rfb;
        _rfb = NULL;          /* handlers see NULL before the free */
        rfb_close(r);
    }
    [self performSelectorOnMainThread:@selector(setStatus:)
                           withObject:@"stopped" waitUntilDone:NO];
    [self lost:which again:YES];
}

/* The end of rfbLoop.  If that was not stop(), QEMU has crashed, or iOS has
 * ended it for its memory: the nano goes on from its last save.  When it was
 * AGAIN_MAX times in AGAIN_SECS, the cover says so, and a tap starts it; that
 * at once if it did not get as far as its VNC server, which takes minutes. */
#define AGAIN_MAX 3
#define AGAIN_SECS 300

- (void)lost:(int)which again:(BOOL)again
{
#ifndef NANO_INPROC_APP
    if (!_running || _starts != which) {
        return;
    }
    __block BOOL saving;
    dispatch_sync(dispatch_get_main_queue(), ^{
        saving = _stopping || !_running || _starts != which;
        if (!saving) {
            _stopping = 1;             /* own the stop before Home can race it */
        }
        if (!saving && _front) {
            nano_link_timer(0);         /* a timer goes on in iOS */
        }
    });
    if (saving) {
        return;
    }
    [self stop:which];
    dispatch_async(dispatch_get_main_queue(), ^{
        static CFAbsoluteTime when[AGAIN_MAX];
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();

        _stopping = 0;
        if (!_front || _starts != which) {
            return;                     /* resumeFromBackground starts it */
        }
        if (!again || fabs(now - when[0]) < AGAIN_SECS) {
            _shown = NO;
            [self failStatus:again ? @"Pixo OS stopped again.\n"
                                     @"Tap to restart, or hold for the log." :
                                     @"Pixo OS didn't start.\n"
                                     @"Tap to try again, or hold for the log."];
            return;
        }
        memmove(when, when + 1, sizeof(when) - sizeof(when[0]));
        when[AGAIN_MAX - 1] = now;
        [self start];
    });
#endif
}

- (void)setStatus:(NSString *)s
{
    _status.text = s;
}

- (void)failStatus:(NSString *)s
{
    _status.text = s;
    [_spin stopAnimating];
    [self showCover];
}

/* pick the TCG build when the process may map RWX pages, else the interpreter */
static NSString *pickBinary(NSString *bundle, int jit)
{
    if (jit && fileExists([bundle stringByAppendingPathComponent:@"qemu-system-arm"])) {
        return @"qemu-system-arm";
    }
    if (fileExists([bundle stringByAppendingPathComponent:@"qemu-system-arm-tci"])) {
        return @"qemu-system-arm-tci";
    }
    return @"qemu-system-arm";
}

/* performSelectorOnMainThread takes one object, so status+text travel in a dict */
- (void)failInfo:(NSDictionary *)info
{
    _running = 0;
    [self setStatus:[info objectForKey:@"s"]];
    [_spin stopAnimating];
    [self showCover];
    [self showAlert:@"NanoOnTouch4" text:[info objectForKey:@"t"]];
}

- (void)failOnMain:(NSString *)status text:(NSString *)text
{
    NSDictionary *d = [NSDictionary dictionaryWithObjectsAndKeys:
                          status, @"s", text, @"t", nil];
    [self performSelectorOnMainThread:@selector(failInfo:)
                           withObject:d waitUntilDone:NO];
}

- (void)writeDiagnostics:(NSString *)binary jit:(int)jit port:(int)port
{
    NSString *dir = logDir();
    NSString *path = [dir stringByAppendingPathComponent:@"selftest.txt"];
    NSString *qtail = tailOfFile([dir stringByAppendingPathComponent:@"qemu.out"], 600);
    NSString *info = [NSString stringWithFormat:
        @"binary=%@\njit=%d\nport=%d\ndir=%@\nram=%d\nqemu.out:\n%@\n",
        binary ?: @"(null)", jit, port, dir,
        fileExists([dir stringByAppendingPathComponent:@"snapshot/ram-full.bin"]),
        qtail ?: @""];
    [info writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
}

/* QEMU did not start: if the bundled one does not run at all, say so.  Only
 * then: the test run takes 0.15 s, which a start that works does not spend. */
- (BOOL)failedToExec
{
    NSString *bundle = [[NSBundle mainBundle] bundlePath];

    if (probeExec([bundle stringByAppendingPathComponent:pickBinary(bundle, canJIT())])) {
        return NO;
    }
    [self failOnMain:@"cannot exec bundled qemu"
                text:@"The app could not execute its own bundled QEMU. "
                      @"The jailbreak is still enforcing AMFI/sandbox on "
                      @"spawned unsigned binaries: ad-hoc sign both "
                      @"binaries with ldid -S, or enable the jailbreak's "
                      @"AMFI bypass."];
    return YES;
}

/* Everything that can block (spawning an 18 MB binary) runs here,
 * not on the main thread: iOS 6 kills an app that takes too long to launch. */
- (void)launchThread
{
    @autoreleasepool {
    int which = _starts;        /* no other one before _spawning is 0 */

#ifdef NANO_INPROC_APP
    {
        NSString *bundle = [[NSBundle mainBundle] bundlePath];
        NSString *binary = @"in-process";
        NSArray *argv = nano_qemu_argv([bundle stringByAppendingPathComponent:@"NanoOnTouch4"],
                                       docPath(@"nano"), @"qemu-system-arm", nil, &_vncPort);
        int argc = (int)[argv count];
        char **cargv = calloc((size_t)argc + 1, sizeof(char *));
        int i, rc;

        for (i = 0; i < argc; i++) {
            cargv[i] = strdup([[argv objectAtIndex:i] UTF8String]);
        }
        cargv[argc] = NULL;
        [self writeDiagnostics:@"in-process qemu" jit:canJIT() port:_vncPort];
        [self setStatus:@"starting qemu in-process..."];
        _inprocArgc = argc;
        _inprocArgv = cargv;
        /* QEMU blocks until it exits, so it gets its own thread and the RFB
         * client runs here (launchThread) -- same split the macOS harness
         * proved works. */
        [NSThread detachNewThreadSelector:@selector(qemuInprocThread)
                                 toTarget:self withObject:nil];
        [self rfbLoop:which];
        _running = 0;
        (void)rc;
        [self performSelectorOnMainThread:@selector(setStatus:)
                               withObject:@"qemu exited" waitUntilDone:NO];
        return;
    }
#endif

    NSString *bundle = [[NSBundle mainBundle] bundlePath];
    int jit = canJIT();
    NSString *binary = pickBinary(bundle, jit);
    if (usingSix()) {
        NSString *dir = docPath(@"nano6");
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
        for (NSString *name in [NSArray arrayWithObjects:@"n6g_bootrom.bin", nano6Loader(), nano6Image(), @"nand-full2.bin", nil]) {
            if (!fileExists([dir stringByAppendingPathComponent:name])) {
                _spawning = 0;
                [self failOnMain:@"缺少 nano 6 開機檔"
                        text:[dir stringByAppendingPathComponent:name]];
                return;
            }
        }
    }

    [self performSelectorOnMainThread:@selector(setStatus:) withObject:
        @"Starting\u2026" waitUntilDone:NO];

    _directOn = NO;                     /* until this QEMU sends a frame */
    _pid = spawnQemu(bundle, binary, &_vncPort);
    _spawning = 0;
    if (_pid < 0) {
        [self writeDiagnostics:binary jit:jit port:0];
        if (![self failedToExec]) {
            [self failOnMain:@"posix_spawn failed"
                        text:@"posix_spawn of the bundled QEMU failed."];
        }
        return;
    }
    [self writeDiagnostics:binary jit:jit port:_vncPort];
    [self performSelectorOnMainThread:@selector(setStatus:) withObject:
        @"Starting\u2026" waitUntilDone:NO];
    [self rfbLoop:which];
    }
}

#ifdef NANO_INPROC_APP
- (void)qemuInprocThread
{
    int rc = nano_qemu_run(_inprocArgc, _inprocArgv);
    (void)rc;
}
#endif

#if defined(__aarch64__)
- (void)benchDone:(NSNotification *)note
{
    _modeBanner.text = note.object;
    _modeBanner.hidden = NO;
}
#endif

- (void)start
{
#if defined(__aarch64__)
    if (_running) return;
    int model = nano_se_model();
    BOOL isNano6 = (model == NANO_MODEL_NANO6);
    NSString *nanoDir = nano_se_model_dir(model);
    _screen.multipleTouchEnabled = isNano6;
    [self layout];
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(start) object:nil];
    if (!nano_se_model_ready(model)) {
        if (!isNano6 && !fileExists([nanoDir stringByAppendingPathComponent:@"vrom_skip2.bin"])) {
            NSString *marker = docPath(@"b0-ready.txt");
            NSData *build = [NSData dataWithContentsOfFile:[[NSBundle mainBundle]
                pathForResource:@"b0-build" ofType:@"txt"]];
            if (build && !fileExists(marker))
                [build writeToFile:marker options:NSDataWritingWithoutOverwriting error:NULL];
            [self setStatus:@"等待傳送開機檔案，或按右下角切換機型。"];
            [self performSelector:@selector(start) withObject:nil afterDelay:1];
            return;
        }
        if (isNano6) {
            [[NSFileManager defaultManager] createDirectoryAtPath:nanoDir
                                      withIntermediateDirectories:YES
                                                       attributes:nil error:NULL];
            [self failStatus:[NSString stringWithFormat:@"nano6 資料夾需要 n6g_bootrom.bin、nand-full2.bin、%@、%@", nano6Loader(), nano6Image()]];
            return;
        }
    }
    if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) {
        [self performSelector:@selector(start) withObject:nil afterDelay:1];
        return;
    }
    if (!isNano6) nano_mic_prepare();
    if (!_acceptTcti && nano_se_waiting_for_jit()) {
        _waitingJit = YES;
        [self failStatus:@"等待 JIT，輕點這裡選擇啟動方式。"];
        if (_vpnAsked) {
            _vpnAsked = NO;
            nano_se_jit_open_stikdebug();
        } else {
            [self askForJit];
        }
        return;
    }
    if (_waitingJit && [self.presentedViewController.title isEqualToString:@"開啟 JIT？"])
        [self dismissViewControllerAnimated:NO completion:nil];
    _waitingJit = NO;
    _vpnAsked = NO;
    NSArray *argv = nano_se_build_argv(nanoDir, [[NSBundle mainBundle] bundlePath]);
    if (!argv) {
        if (isNano6) {
            NSString *need = [NSString stringWithFormat:@"請把 n6g_bootrom.bin、nand-full2.bin、%@ 與 %@ 放進 Documents/nano6/，再點一下畫面。", nano6Loader(), nano6Image()];
            [self failStatus:need];
            [self showAlert:@"缺少 iPod nano 6G 開機檔案" text:need];
        } else {
            [self failStatus:@"請將開機檔案放進「檔案 › Nano › nano」，再輕點這裡。"];
            [self showAlert:@"缺少開機檔案"
                     text:@"請將 vrom_skip2.bin、N31.bootloader.rb3、gid.tab 與 nand.factory.n7pg 放入 Documents/nano/。"];
        }
        return;
    }
    _running = 1;
    _directOn = YES;
    /* the nano 6 has its own link (nano6_link.c): the volume and the
     * brightness are in its chips, the rest of Pixo OS is not there */
    nano_link_set_nano6(isNano6);
    nano_link_start();
    nano_audio_start();
    if (!isNano6 && nano_se_benchmarking()) {
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(benchDone:)
            name:@"NanoB0Done" object:nil];
    }
#ifdef NANO_TCTI_ONLY
    _modeBanner.hidden = YES;
#else
    if (nano_se_using_tcti()) {
        _modeBanner.text = nano_se_forced_tcti() ? @"測試中，使用 TCTI 直譯模式" :
            (nano_se_jit_safe_start() ? @"上次 JIT 啟動中斷，這次使用 TCTI 直譯模式" : @"未取得 JIT，目前使用 TCTI 直譯模式");
        _modeBanner.hidden = NO;
    } else {
        _modeBanner.hidden = YES;
    }
#endif
    NSString *modelTag = isNano6 ? @"nano 6G" : @"nano 7G";
    [self setStatus:nano_se_using_tcti()
        ? [NSString stringWithFormat:@"%@ 啟動中（TCTI 直譯）…", modelTag]
        : [NSString stringWithFormat:@"%@ 啟動中（JIT）…", modelTag]];
    if (!_shown) [_spin startAnimating];
    nano_se_start(argv, _direct, ^{
        [self showScreen];
        nano_se_write_telemetry(nanoDir);
    }, ^(int rc) {
        _shown = NO;
        [self failStatus:[NSString stringWithFormat:@"Pixo OS 已結束（%d），請關閉 App 再開啟。", rc]];
    });
    return;
#else
    NSString *nanoDir = docPath(@"nano");
    NSString *argsFile = [nanoDir stringByAppendingPathComponent:@"args.txt"];
    NSString *ramFull = [nanoDir stringByAppendingPathComponent:@"snapshot/ram-full.bin"];

    /* A jailbroken install can be driven without the app container: drop
     * args.txt in /var/mobile/Library/nanoontouch4 and it is used as-is. */
    if (!fileExists(argsFile)) {
        NSString *alt = @"/var/mobile/Library/nanoontouch4";
        NSString *altArgs = [alt stringByAppendingPathComponent:@"args.txt"];
        if (fileExists(altArgs)) {
            nanoDir = alt;
            argsFile = altArgs;
            ramFull = [alt stringByAppendingPathComponent:@"snapshot/ram-full.bin"];
            [[NSFileManager defaultManager] createDirectoryAtPath:nanoDir
                                     withIntermediateDirectories:YES
                                                      attributes:nil error:NULL];
        }
    }

    if (_running || _stopping) {
        return;     /* resumeFromBackground starts it once the save is done */
    }
    if (nano_app_signal(QEMU, 1, 0)) {
        [self endOrphan];
        return;
    }
    /* qemu.out and selftest.txt land here; make sure it exists */
    [[NSFileManager defaultManager] createDirectoryAtPath:nanoDir
                             withIntermediateDirectories:YES attributes:nil error:NULL];
    if (!fileExists(argsFile) && !fileExists(ramFull)) {
        [self failStatus:@"Copy your nano files to Documents/nano,\nthen tap here."];
        [self showAlert:@"No firmware"
                 text:[NSString stringWithFormat:
                      @"Copy your iPod nano 7G capture into:\n%@\n\n"
                      @"(snapshot/ram-full.bin, iram.bin, overlay.bin, "
                      @"torn-map.bin and fixups/snap6-*.{bin,poke}) or put an "
                      @"args.txt there. The app ships no Apple firmware.",
                      nanoDir]];
        return;
    }
    _starts++;
#ifndef NANO_INPROC_APP
    _spawning = 1;
#endif
    _running = 1;
    /* the nano 6 has its own link (nano6_link.c): its volume and its
     * brightness are in its chips, not in Pixo OS's settings */
    nano_link_set_nano6(usingSix());
    nano_link_start();
    nano_audio_start();
    nano_unity_enter(_nanoNewer);
    _nanoNewer = 0;
    [self setStatus:@"Starting\u2026"];
    if (!_shown) {                      /* else the cover is gone, and nobody
                                         * would stop it */
        [_spin startAnimating];
    }
    [NSThread detachNewThreadSelector:@selector(launchThread)
                             toTarget:self withObject:nil];
    dispatch_async(dispatch_get_main_queue(), ^{
        nano_link_timer(1);
    });
#endif
}

/* This app has crashed, or iOS has ended it, and its QEMU goes on until
 * qemu-native.sh notices.  There is one state and one port: that one saves
 * first. */
#if !defined(__aarch64__)
- (void)endOrphan
{
    _stopping = 1;
    [self setStatus:@"Starting\u2026"];
    if (!_shown) {
        [_spin startAnimating];
    }
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        /* a stopped one has saved, and does not hear SIGTERM */
        int left = nano_app_signal(QEMU, 1, nano_link_parked() ? SIGKILL :
                                                                 SIGTERM);

        for (int i = 0; left && i < STOP_TICKS; i++) {
            usleep(100000);
            left = nano_app_signal(QEMU, 1, i == STOP_TICKS - 1 ? SIGKILL : 0);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            _stopping = 0;
            if (_front) {
                [self start];
            }
        });
    });
}

#endif
#if !defined(__aarch64__)
- (void)diskMenu:(UILongPressGestureRecognizer *)g
{
    if (!usingSix() && g.state == UIGestureRecognizerStateBegan)
        nano_disk_present(self, nanoDataDir(), _zoom);
}
#endif

- (void)showAlert:(NSString *)title text:(NSString *)text
{
#if defined(__aarch64__)
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:title
                                                                message:text
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"好"
                                           style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
#else
    UIAlertView *a = [[UIAlertView alloc] initWithTitle:title
                                                message:text
                                               delegate:nil
                                      cancelButtonTitle:@"OK"
                                      otherButtonTitles:nil];
    [a show];
    [a release];
#endif
}

/* long-press the status line: show the tail of qemu.out */
- (void)showLog
{
    [self showAlert:@"qemu.out"
               text:tailOfFile([logDir() stringByAppendingPathComponent:@"qemu.out"], 1500)];
}

- (void)setStatusAnyThread:(NSString *)text
{
    [self performSelectorOnMainThread:@selector(setStatus:) withObject:text
                        waitUntilDone:NO];
}

/* Any thread.  QEMU saves its state on SIGTERM (qemu-native.sh,
 * NANO7_SAVE_ON_EXIT): give it up to STOP_TICKS before SIGKILL.  When lost:
 * and Home come at once, or Home twice, the second one waits for the first; by
 * then there may be a new QEMU, which it does not stop. */
- (void)stop:(int)which
{
    static pthread_mutex_t one = PTHREAD_MUTEX_INITIALIZER;
    pid_t pid;
    int i;

    pthread_mutex_lock(&one);
    if (!_running || _starts != which) {
        pthread_mutex_unlock(&one);
        return;
    }
    _stopping = 1;
    _running = 0;
    dispatch_async(dispatch_get_main_queue(), ^{
        nano_audio_stop();
        nano_link_stop();
    });
    [self setStatusAnyThread:@"saving..."];
    /* Home right after the start: without this QEMU went on unattended */
    for (i = 0; i < 100 && _spawning; i++) {
        usleep(100000);
    }
    pid = _pid;     /* rfbLoop clears it when it finds QEMU gone: waitpid(0)
                     * and kill(0) would mean this app's process group */
    if (pid > 0) {
        kill(pid, SIGTERM);
        for (i = 0; i < STOP_TICKS && !waitpid(pid, NULL, WNOHANG); i++) {
            usleep(100000);
        }
        if (i == STOP_TICKS) {
            kill(pid, SIGKILL);
            waitpid(pid, NULL, WNOHANG);
        }
        _pid = 0;
    }
    /* The caller clears _stopping on the main queue after cleanup. */
    pthread_mutex_unlock(&one);
    [self setStatusAnyThread:@"stopped"];
}

/* Home button: iOS's Music app goes on with the nano's song (unity.m), and
 * the nano is saved and stopped.  Lock, or a song that Music does not have: a
 * nano that plays goes on, its screen off, until it is paused for
 * BG_PAUSED_SECS.  A film is paused in both cases, as iOS does it.  A nano that
 * records goes on, as iOS's recorder does; while an alarm or a call has the
 * sound, as long as iOS lets this app run. */
#define BG_PAUSED_SECS 180      /* iOS gives a background task ten minutes */
#define BG_OVER_SECS 4          /* the recorder: it begins, or is complete */
#define BG_SAVE_SECS 60         /* of the ten minutes, to save */

- (void)enterBackground:(UIApplication *)app
{
    _front = NO;
#if defined(__aarch64__)
    if (!_running) return;
    int model = nano_se_model();
    nano_se_write_telemetry(nano_se_model_dir(model));
    if (model == NANO_MODEL_NANO7 &&
        ((nano_link_playing() && !nano_link_film()) || nano_mic_recording())) {
        nano_link_screen(0);
    } else {
        __block UIBackgroundTaskIdentifier t = UIBackgroundTaskInvalid;
        t = [app beginBackgroundTaskWithExpirationHandler:^{
            if (t != UIBackgroundTaskInvalid) {
                [app endBackgroundTask:t];
                t = UIBackgroundTaskInvalid;
            }
        }];
        nano_se_pause_and_save_done(^{
            if (t != UIBackgroundTaskInvalid) {
                [app endBackgroundTask:t];
                t = UIBackgroundTaskInvalid;
            }
        });
    }
#else
    if (_stopping) {
        return;
    }
    nano_pim_leave();
    if (_running) {
        nano_link_timer(0);
    }
    if (_running && nano_mic_open()) {
        [self playInBackground];            /* as iOS's recorder does */
        _bgWait = BG_OVER_SECS;
    } else if (!_running || !nano_link_has_song()) {
        [self stopForBackground:app];
    } else if (nano_link_playing() && nano_unity_locked() &&
               !nano_link_film()) {
        [self playInBackground];
    } else {
        [self leaveNano:app];
    }
#endif
}

#if !defined(__aarch64__)
- (void)leaveNano:(UIApplication *)app
{
    __block UIBackgroundTaskIdentifier task = UIBackgroundTaskInvalid;

    if (_leaving) {
        return;
    }
    _leaving = 1;
    task = [app beginBackgroundTaskWithExpirationHandler:^{
        [app endBackgroundTask:task];
        task = UIBackgroundTaskInvalid;
    }];
    nano_unity_leave(^(int how) {
        _leaving = 0;
        _nanoNewer = how != 1;
        if (_front) {
            nano_unity_enter(how != 1); /* came back meanwhile */
        } else if (how == 0) {
            [self playInBackground];
        } else {
            [self stopForBackground:app];
        }
        if (task != UIBackgroundTaskInvalid) {
            [app endBackgroundTask:task];
            task = UIBackgroundTaskInvalid;
        }
    });
}

- (void)playInBackground
{
    nano_link_timer(-1);
    nano_link_screen(0);
    _bgPaused = 0;
    _bgWait = BG_PAUSED_SECS;
    [_bgTimer invalidate];
    _bgTimer = [NSTimer scheduledTimerWithTimeInterval:1 target:self
                    selector:@selector(bgTick) userInfo:nil repeats:YES];
}

- (void)bgTaskEnd
{
    if (_bgTask != UIBackgroundTaskInvalid) {
        [[UIApplication sharedApplication] endBackgroundTask:_bgTask];
        _bgTask = UIBackgroundTaskInvalid;
    }
}

- (void)leaveBackground
{
    [_bgTimer invalidate];
    _bgTimer = nil;
}

- (void)bgTick
{
    UIApplication *app = [UIApplication sharedApplication];

    if (_running && (nano_link_playing() || nano_mic_recording())) {
        _bgPaused = 0;
        [self bgTaskEnd];
        return;
    }
    if (_bgTask == UIBackgroundTaskInvalid) {
        /* without sound iOS suspends the app: stay reachable for Play */
        _bgTask = [app beginBackgroundTaskWithExpirationHandler:^{
            [self bgTaskEnd];
        }];
    }
    /* 2: it records, but an alarm or a call has the sound */
    if (!_running || (nano_mic_open() == 2 ?
                      [app backgroundTimeRemaining] < BG_SAVE_SECS :
                      ++_bgPaused >= _bgWait)) {
        [self leaveBackground];
        if (_running) {
            [self leaveNano:app];       /* has a task of its own */
        }
        [self bgTaskEnd];
    }
}

/* Home saves the nano and stops its QEMU where it is (SIGSTOP) for PARK_SECS,
 * with its VNC connection and the surfaces: opened again in that time, it goes
 * on at once.  Opened during the save, that is called off.  All of this is on
 * the main thread. */
#define PARK_SECS 180
#define PARK_FREE 10            /* % of memory: with less it ends at once */

static BOOL lowMemory(void)
{
    int level = 0;
    size_t size = sizeof(level);

    return sysctlbyname("kern.memorystatus_level", &level, &size, NULL, 0)
           || level <= PARK_FREE;
}

- (void)finishPark
{
    [_parkTimer invalidate];
    _parkTimer = nil;
    _parking = 0;
    _parked = NO;
    if (_parkTask != UIBackgroundTaskInvalid) {
        [[UIApplication sharedApplication] endBackgroundTask:_parkTask];
        _parkTask = UIBackgroundTaskInvalid;
    }
}

/* A fast return or memory eviction can end the parking task while the
 * recording helper still needs its own background time. */
- (void)finishMemos
{
    UIApplication *app = [UIApplication sharedApplication];
    __block UIBackgroundTaskIdentifier task = UIBackgroundTaskInvalid;
    task = [app beginBackgroundTaskWithExpirationHandler:^{
        [app endBackgroundTask:task];
        task = UIBackgroundTaskInvalid;
    }];
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        nano_memos_leave();
        dispatch_async(dispatch_get_main_queue(), ^{
            if (task != UIBackgroundTaskInvalid) {
                [app endBackgroundTask:task];
                task = UIBackgroundTaskInvalid;
            }
        });
    });
}

/* the nano goes on, in front */
- (void)goOn
{
    _parkTurn++;
    _parkSoon = NO;
    [self finishPark];
    _stopping = 0;
    nano_link_start();
    nano_audio_start();
    nano_unity_enter(_nanoNewer);
    _nanoNewer = 0;
}

- (void)parkTick
{
    pid_t pid = _parking;
    int status = 0;
    double now = CACurrentMediaTime();

    if (!pid) {
        return;
    }
    pid_t result = waitpid(pid, &status, WNOHANG | WUNTRACED);
    if (result < 0 && errno == EINTR) {
        return;
    }
    if (result == pid && WIFSTOPPED(status) && nano_link_saved(pid)) {
        _parked = YES;
        double seconds = PARK_SECS;
#ifdef NANO_TEST
        double limit;
        if (test_read("park", &limit, 1) && limit > 0 && limit <= seconds) {
            seconds = limit;
        }
#endif
        _parkUntil = now + seconds;
        [_parkTimer invalidate];
        _parkTimer = [NSTimer scheduledTimerWithTimeInterval:0.25 target:self
                           selector:@selector(parkTick) userInfo:nil repeats:YES];
        [self finishMemos];
    } else if (result) {
        if (result < 0 || !WIFSTOPPED(status)) {
            _pid = 0;                   /* reaped, never signal it again */
        }
        _discard = YES;
        _parkUntil = 0;
    }
    if (now < _parkUntil) {
        if (!_parked) {                 /* even a warning waits for the save */
            if (_front && nano_link_unpark(pid)) {
                nano_link_timer(1);
                [self goOn];
            }
            return;
        }
        if (_front && !_discard) {
            /* Publish any elapsed or cancelled timer before guest alarms run. */
            nano_link_timer(1);
        }
        if (_front && !_discard && !kill(pid, SIGCONT)) {
            [self goOn];
            return;
        }
        if (!_front && !_discard && !lowMemory()) {
            return;
        }
    }
    /* A stopped child cannot handle SIGTERM. Its snapshot already exists.
     * A save that never responded gets the same deadline as stop:. */
    if (_pid == pid) {
        kill(pid, SIGKILL);
    }
    int which = _starts;
    [_parkTimer invalidate];
    _parkTimer = nil;
    _parking = 0;
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        [self stop:which];
        dispatch_async(dispatch_get_main_queue(), ^{
            [self finishPark];
            _stopping = 0;
            if (_front) {
                [self start];
            }
        });
    });
}

- (void)didReceiveMemoryWarning
{
    [super didReceiveMemoryWarning];
    if (_stopping) {
        _discard = YES;
        [self parkTick];
    }
}

- (void)stopForBackground:(UIApplication *)app
{
    int which = _starts;

    if (!_running || _stopping) {
        return;
    }
    unsigned turn = ++_parkTurn;

    _stopping = 1;
    _parkSoon = YES;
    _discard = NO;
    _parkTask = [app beginBackgroundTaskWithExpirationHandler:^{
        _discard = YES;
        if (_parking) {
            _parkUntil = 0;
            [self parkTick];
        }
        [self finishPark];
    }];
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        nano_pim_wait();
        __block BOOL pending = NO;
        dispatch_sync(dispatch_get_main_queue(), ^{
            if (turn != _parkTurn) {
                pending = YES;          /* came back already */
                return;
            }
            _parkSoon = NO;
            if (_running && _starts == which && _rfbReady && !_discard &&
                _parkTask != UIBackgroundTaskInvalid && !lowMemory() &&
                nano_link_park(_pid)) {
                pending = YES;
                _parking = _pid;
                _parkUntil = CACurrentMediaTime() + STOP_TICKS * 0.1;
                nano_audio_stop();
                nano_link_stop();
                _parkTimer = [NSTimer scheduledTimerWithTimeInterval:0.02 target:self
                             selector:@selector(parkTick) userInfo:nil repeats:YES];
            }
        });
        if (pending) {
            return;
        }
        [self stop:which];
        dispatch_async(dispatch_get_main_queue(), ^{
            [self finishMemos];
            [self finishPark];
            _stopping = 0;
            if (_front) {
                [self start];
            }
        });
    });
}

#endif
- (void)resumeFromBackground
{
    _front = YES;
#if defined(__aarch64__)
    if (_running) {
        nano_se_resume();
        nano_link_screen(1);
    } else {
        [self start];
    }
#else
#ifdef NANO_TEST
    /* bench.sh can resume an existing UIKit process between runs. */
    _large = fileExists(@TEST_DIR "ap/large");
    [self layout];
#endif
    if (_parking) {
        [self parkTick];
        return;
    }
    if (_parkSoon) {
        nano_link_timer(1);
        [self goOn];
        return;
    }
    if (_bgTimer) {
        [self leaveBackground];
        [self bgTaskEnd];
        nano_link_screen(1);
        nano_unity_enter(1);
    }
    if (_stopping) {
        return;                         /* [self start] once it is saved */
    }
    if (_running) {
        nano_link_timer(1);
    } else {
        [self start];
    }
#endif
}

@end

@interface NanoAppDelegate : NSObject <UIApplicationDelegate>
@end

@implementation NanoAppDelegate
static NanoViewController *g_vc;

#if defined(NANO_SE_TESTING) && NANO_SE_TESTING
NSDictionary *nano_host_layout(BOOL toggle)
{
    UIView *v = g_vc.view;
    NanoGlass *glass = nil;
    UIButton *zoom = nil;
    for (UIView *u in v.subviews) {
        if ([u isKindOfClass:[NanoGlass class]]) glass = (NanoGlass *)u;
        if ([u isKindOfClass:[UIButton class]] &&
            ([u.accessibilityLabel isEqual:@"放大畫面"] || [u.accessibilityLabel isEqual:@"恢復真機尺寸"]))
            zoom = (UIButton *)u;
    }
    if (toggle) [zoom sendActionsForControlEvents:UIControlEventTouchUpInside];
    CGRect f = glass.frame;
    UIEdgeInsets bl = glass->bleed;
    CGRect hit = CGRectMake(f.origin.x - bl.left + 0.1, f.origin.y - bl.top + 0.1,
                            f.size.width + bl.left + bl.right - 0.2,
                            f.size.height + bl.top + bl.bottom - 0.2);
    UIScreen *panel = v.window.windowScene.screen ?: [UIScreen mainScreen];
    double px = panel.nativeScale;
    int edges = 0, buttons = 0;
    for (int i=0;i<4;i++) {
        CGPoint p=CGPointMake(i<2 ? (i ? CGRectGetMaxX(f)+bl.right-2 : f.origin.x-bl.left+2) : CGRectGetMidX(f),
                              i<2 ? CGRectGetMidY(f) : (i==2 ? f.origin.y-bl.top+2 : CGRectGetMaxY(f)+bl.bottom-2));
        if ([v hitTest:p withEvent:nil]==glass) edges++;
    }
    for (UIView *u in v.subviews)
        if ([u isKindOfClass:[UIButton class]] && [v hitTest:u.center withEvent:nil]==u &&
            !CGRectIntersectsRect(u.frame, hit)) buttons++;
    return @{@"lcd_px":@[@(round(f.size.width*px)),@(round(f.size.height*px))],
             @"bleed":@[@(bl.left),@(bl.right),@(bl.top),@(bl.bottom)],
             @"edges":@(edges),@"buttons":@(buttons),@"scale":@(px),@"frame":NSStringFromCGRect(f)};
}
#endif

- (void)applicationDidBecomeActive:(UIApplication *)app
{
#if defined(NANO_SE_TESTING) && NANO_SE_TESTING
    app.idleTimerDisabled = YES;    /* test builds stay awake while in front */
#endif
    [g_window activateScreen];
}

- (void)applicationWillResignActive:(UIApplication *)app
{
#if defined(NANO_SE_TESTING) && NANO_SE_TESTING
    app.idleTimerDisabled = NO;
#endif
#if defined(__aarch64__)
    se_bench_cancel();
#endif
    [g_window releaseScreen];
}

- (void)applicationDidEnterBackground:(UIApplication *)app
{
    [g_vc enterBackground:app];
}

- (void)applicationWillEnterForeground:(UIApplication *)app
{
    [g_vc resumeFromBackground];
}

#if defined(__aarch64__)
- (UISceneConfiguration *)application:(UIApplication *)application
    configurationForConnectingSceneSession:(UISceneSession *)connectingSceneSession
                                   options:(UISceneConnectionOptions *)options
{
    (void)application; (void)options;
    UISceneConfiguration *cfg = [[UISceneConfiguration alloc] initWithName:@"Nano"
                                                              sessionRole:connectingSceneSession.role];
    cfg.delegateClass = NSClassFromString(@"NanoSceneDelegate");
    return [cfg autorelease];
}
@end

@interface NanoSceneDelegate : NSObject <UIWindowSceneDelegate>
@property(nonatomic, retain) UIWindow *window;
@end

@implementation NanoSceneDelegate
- (void)sceneDidBecomeActive:(UIScene *)scene
{
    (void)scene;
#if defined(NANO_SE_TESTING) && NANO_SE_TESTING
    UIApplication.sharedApplication.idleTimerDisabled = YES;
#endif
    [g_window activateScreen];
}
- (void)sceneWillResignActive:(UIScene *)scene
{
    (void)scene;
#if defined(NANO_SE_TESTING) && NANO_SE_TESTING
    UIApplication.sharedApplication.idleTimerDisabled = NO;
#endif
    se_bench_cancel();
    [g_window releaseScreen];
}
- (void)sceneDidEnterBackground:(UIScene *)scene { (void)scene; [g_vc enterBackground:UIApplication.sharedApplication]; }
- (void)sceneWillEnterForeground:(UIScene *)scene { (void)scene; [g_vc resumeFromBackground]; }
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options
{
    (void)session; (void)options;
    if (g_window) {
        g_window.windowScene = (UIWindowScene *)scene;
        self.window = g_window;
        [g_window makeKeyAndVisible];
        return;
    }
    g_window = [[NanoWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window = g_window;
#else
- (void)applicationDidFinishLaunching:(UIApplication *)app
{
    g_window = [[NanoWindow alloc] initWithFrame:[[UIScreen mainScreen] bounds]];
#endif
    NanoViewController *vc = [[NanoViewController alloc] init];
    g_vc = vc;
    [g_window setRootViewController:vc];
    [g_window makeKeyAndVisible];
    /* only auto-start when a capture is already in place */
#if defined(__aarch64__)
    [vc start];
#else
    if ((usingSix() && fileExists(docPath(@"nano6/n6g_bootrom.bin"))) ||
        fileExists(docPath(@"nano/args.txt")) ||
        fileExists(@"/var/mobile/Library/nanoontouch4/args.txt") ||
        fileExists(docPath(@"nano/boot.bin"))) {
        [vc start];
    } else {
        [vc performSelector:@selector(failStatus:)
                 withObject:(usingSix() ? @"把 nano 6 檔案放進 Documents/nano6 後點一下這裡。" : @"Copy your nano files to Documents/nano,\nthen tap here.")
                 afterDelay:0.2];
    }
#endif
}
@end

int main(int argc, char *argv[])
{
    @autoreleasepool {
        int status;

        if (nano_backlight_helper(argc, argv)) return 0;
#if defined(__aarch64__)
        if (nano_se_jit_helper_main(argc, argv)) return 0;
#endif
#if !defined(__aarch64__)
        if (nano_memos_main(argc, argv, &status) ||
            nano_pim_main(argc, argv, &status)) {
            return status;
        }
#else
        (void)status;
#endif
        return UIApplicationMain(argc, argv, nil,
                                 @"NanoAppDelegate");
    }
}
