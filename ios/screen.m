// SPDX-License-Identifier: MIT
#import "screen.h"
#import "link.h"
#import "unity.h"
#import <QuartzCore/QuartzCore.h>
#include <dlfcn.h>

#if defined(__arm__)
#include <spawn.h>
#include <unistd.h>
#include <fcntl.h>
#include <sys/wait.h>
#include <sys/socket.h>
#include "testhooks.h"
extern char **environ;

static void (*setBacklight)(float);

/* iOS 5 sometimes leaves UIScreen at zero when the app loses the
 * foreground. This setter adjusts the live level, never preferences. */
static BOOL liveBacklight(void)
{
    if (!setBacklight) {
        void *g = dlopen("/System/Library/PrivateFrameworks/GraphicsServices.framework/GraphicsServices", RTLD_LAZY);
        if (g) setBacklight = dlsym(g, "GSEventSetBacklightLevel");
    }
    return setBacklight != NULL;
}

int nano_backlight_helper(int argc, char **argv)
{
    if (argc != 3 || strcmp(argv[1], "--backlight-guard")) return 0;
    char ch;
    ssize_t n;
    do {
        n = read(STDIN_FILENO, &ch, 1);
    } while (n < 0 && errno == EINTR);
    int level = atoi(argv[2]);
    if (n == 0 && level > 0 && level <= 10000 && liveBacklight()) {
        /* SpringBoard finishes removing the dead app's display first. */
        usleep(250000);
        setBacklight(level / 10000.f);
        usleep(100000);
    }
#ifdef NANO_TEST
    FILE *log = fopen(TEST_DIR "ap/guard.log", "a");
    if (log) {
        fprintf(log, "read=%d level=%d actual=%.3f\n", (int)n, level,
                [UIScreen mainScreen].brightness);
        fclose(log);
    }
#endif
    return 1;
}

/* Keep the write end only in UIKit. EOF after an uncatchable termination
 * lets the helper restore the same level as a normal foreground exit. */
static int guardBrightness(CGFloat brightness)
{
    int fd[2];
    int yes = 1;
    if (!liveBacklight() || socketpair(AF_UNIX, SOCK_STREAM, 0, fd)) return -1;
    char value[16];
    snprintf(value, sizeof(value), "%d", (int)lrint(brightness * 10000));
    char *argv[] = { (char *)[[NSBundle mainBundle].executablePath fileSystemRepresentation],
                     "--backlight-guard", value, NULL };
    posix_spawn_file_actions_t a;
    pid_t pid;
    int rc = posix_spawn_file_actions_init(&a);
    if (!rc) {
        rc = setsockopt(fd[1], SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
        if (!rc) rc = fcntl(fd[1], F_SETFD, FD_CLOEXEC);
        if (!rc) rc = posix_spawn_file_actions_adddup2(&a, fd[0], STDIN_FILENO);
        if (!rc && fd[0] != STDIN_FILENO) rc = posix_spawn_file_actions_addclose(&a, fd[0]);
        posix_spawnattr_t attr;
        if (!rc && !(rc = posix_spawnattr_init(&attr))) {
            rc = posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP);
            if (!rc) rc = posix_spawnattr_setpgroup(&attr, 0);
            if (!rc) rc = posix_spawn(&pid, argv[0], &a, &attr, argv, environ);
            posix_spawnattr_destroy(&attr);
        }
        posix_spawn_file_actions_destroy(&a);
    }
    close(fd[0]);
    if (rc) {
        close(fd[1]);
        return -1;
    }
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
        while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) {}
    });
    return fd[1];
}
#else
int nano_backlight_helper(int argc, char **argv) { return 0; }
#endif

/* iOS 5 GraphicsServices lock button, as in tools/touch4-bench/gs.c.
 * Never send a toggle when the screen is already locked. */
#if defined(__arm__)
#pragma pack(push, 4)
typedef struct {
    int type, subtype;
    CGPoint at, windowPoint;
    int context;
    uint64_t time;
    void *window;
    int flags;
    unsigned pid;
    int size;
} LockEvent;
#pragma pack(pop)
static void (*sendSystem)(const LockEvent *);
static uint64_t (*timestamp)(void);
static void lockNow(void)
{
    if (!sendSystem || !timestamp || nano_unity_locked()) return;
    LockEvent e = { .type = 1010, .time = timestamp() };
    sendSystem(&e);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 80000000), dispatch_get_main_queue(), ^{
        LockEvent up = { .type = 1011, .time = timestamp() };
        sendSystem(&up);
    });
}
#else
static void lockNow(void) {}
#endif

/* Only take over a finite interval on a known passcode-free device.
 * Never, a protected device and unknown policy all stay with iOS. */
static NSInteger sleepLimit(void)
{
#if defined(__arm__) || defined(__aarch64__)
    static id profile;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
#if defined(__arm__)
        void *g = dlopen("/System/Library/PrivateFrameworks/GraphicsServices.framework/GraphicsServices", RTLD_LAZY);
        sendSystem = dlsym(g, "GSSendSystemEvent");
        timestamp = dlsym(g, "GSCurrentEventTimestamp");
#endif
        dlopen("/System/Library/PrivateFrameworks/ManagedConfiguration.framework/ManagedConfiguration", RTLD_LAZY);
        Class c = NSClassFromString(@"MCProfileConnection");
        SEL shared = NSSelectorFromString(@"sharedConnection");
        if ([c respondsToSelector:shared]) profile = [[c performSelector:shared] retain];
    });
    SEL pass = NSSelectorFromString(@"isPasscodeSet");
    SEL read = NSSelectorFromString(@"effectiveValueForSetting:");
#if defined(__arm__)
    if (!sendSystem || !timestamp) return 0;
#endif
    if (![profile respondsToSelector:pass] ||
        ![profile respondsToSelector:read]) return 0;
    if (((BOOL (*)(id, SEL))[profile methodForSelector:pass])(profile, pass)) return 0;
    id n = [profile performSelector:read withObject:@"maxInactivity"];
    if ([n isKindOfClass:[NSNumber class]] && [n integerValue] >= 30 &&
        [n integerValue] <= 3600) return [n integerValue];
#endif
    return 0;
}

@implementation NanoWindow
- (void)restore:(BOOL)wake
{
    _lastInput = CACurrentMediaTime();
    if (!_shade) return;
#if defined(__arm__)
    if (_guard >= 0) {
        [UIScreen mainScreen].brightness = _brightness;
        setBacklight(_brightness);
        /* A byte means we restored normally. Only EOF alone means crash. */
        send(_guard, "R", 1, 0);
        close(_guard);
        _guard = -1;
    }
#elif defined(__aarch64__)
    [UIScreen mainScreen].brightness = _brightness;
#endif
    [_shade removeFromSuperview];
    [_shade release];
    _shade = nil;
    nano_link_dimmed(0);
    if (wake) nano_link_screen(1);
}

- (void)sendEvent:(UIEvent *)event
{
    if (event.type == UIEventTypeTouches) {
        _lastInput = CACurrentMediaTime();
        if (_shade) {
            _swallow = YES;
            [self restore:YES];
        }
        if (_swallow) {
            for (UITouch *t in event.allTouches) {
                if (t.phase != UITouchPhaseEnded && t.phase != UITouchPhaseCancelled) return;
            }
            _swallow = NO;
            return;
        }
    }
    [super sendEvent:event];
}

- (void)pollScreen
{
    UIApplication *app = [UIApplication sharedApplication];
    if (app.applicationState != UIApplicationStateActive) return;
    double now = CACurrentMediaTime();
    BOOL movie = nano_link_film() && nano_link_playing();
    BOOL over = nano_link_timer_over();
    if (movie || _video || (over && !_timerOver)) [self restore:YES];
    _timerOver = over;
    _video = movie;
    BOOL hold = movie || _limit > 0;
    if (app.idleTimerDisabled != hold) app.idleTimerDisabled = hold;
    if (!hold || movie) return;
    if (!_shade && now - _lastInput >= _limit) {
        _darkSince = now;
        _shade = [[UIView alloc] initWithFrame:self.bounds];
        _shade.backgroundColor = [UIColor blackColor];
        [self addSubview:_shade];
        _brightness = [UIScreen mainScreen].brightness;
        nano_link_dimmed(1);
#if defined(__arm__)
        _guard = guardBrightness(_brightness);
        if (_guard >= 0) [UIScreen mainScreen].brightness = 0;
#elif defined(__aarch64__)
        [UIScreen mainScreen].brightness = 0;
#endif
    } else if (_shade && now - _darkSince >= 60) {
        _limit = 0;
        app.idleTimerDisabled = NO;
        nano_link_screen(0);
        lockNow();
        [self restore:NO];
    }
}

- (void)activateScreen
{
    [self releaseScreen];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(powerChanged:)
        name:UIDeviceBatteryStateDidChangeNotification object:nil];
    _limit = sleepLimit();
    [self pollScreen];
    _poll = [NSTimer timerWithTimeInterval:0.25 target:self selector:@selector(pollScreen)
                                  userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:_poll forMode:NSRunLoopCommonModes];
}

- (void)powerChanged:(NSNotification *)notification
{
    if (_shade) [self restore:YES];
}

- (void)releaseScreen
{
    [[NSNotificationCenter defaultCenter] removeObserver:self
        name:UIDeviceBatteryStateDidChangeNotification object:nil];
    [_poll invalidate];
    _poll = nil;
    _swallow = _video = NO;
    [self restore:YES];
    [UIApplication sharedApplication].idleTimerDisabled = NO;
}
@end
