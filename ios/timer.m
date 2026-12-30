// SPDX-License-Identifier: MIT
/*
 * timer.m -- the nano's timer and the one of iOS's Clock app are one.
 *
 * While the app is in front the nano has it and rings.  When the app leaves
 * the screen iOS gets it: its Clock app shows it, and it rings, or stops the
 * music, whatever is on the screen then.  A nano that is saved keeps its own,
 * which stays quiet (h_tlent), so there is nothing to do if it still is the
 * same one when the app is back.  If not, the nano takes over what iOS has:
 * another one, one that is paused, or none.
 *
 * MobileTimer.framework is private; its TimerManager is what the Clock app
 * uses.  A notification for another app takes the entitlement in
 * NanoOnTouch4.entitlements.
 *
 * MRC, iOS 5.1 APIs.
 */
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <math.h>
#include <objc/runtime.h>
#include <time.h>
#import "timer.h"

@interface NanoClockManager : NSObject
+ (NanoClockManager *)sharedManager;
+ (void)loadUserPreferences;
+ (void)saveAndNotifyForUserPreferences:(BOOL)p localNotifications:(BOOL)n;
- (void)setRunningInAssistantPlugin:(BOOL)y;
- (void)refreshScheduledLocalNotificationsCache;
@end

@interface NanoTimerManager : NSObject
+ (NanoTimerManager *)sharedManager;
- (void)reloadState;
- (int)state;                           /* 1 none, 2 paused, 3 runs */
- (double)fireTime;
- (double)remainingTime;
- (NSString *)defaultSound;             /* the timer's if one runs; nil =
                                         * stop playing */
- (void)setDefaultSound:(NSString *)s;
- (void)scheduleAt:(double)t withSound:(NSString *)s;
- (BOOL)pause;
- (BOOL)cancel;
@end

#define GAVE    @"TimerGiven"           /* iOS has the nano's timer */

/* the nano's list; the names are those of iOS 5's ringtones */
static NSString *const g_sounds[] = {
    @"<default>", @"system:Alarm", @"system:Ascending", @"system:Bark",
    @"system:Bell Tower", @"system:Blues", @"system:Boing",
    @"system:Crickets", @"system:Digital", @"system:Doorbell",
    @"system:Duck", @"system:Harp", @"system:Motorcycle",
    @"system:Old Car Horn", @"system:Old Phone", @"system:Piano Riff",
    @"system:Pinball", @"system:Robot", @"system:Sci-Fi", @"system:Sonar",
    @"system:Strum", @"system:Timba", @"system:Time Passing",
    @"system:Trill", @"system:Xylophone",
};
#define SOUNDS  (sizeof(g_sounds) / sizeof(g_sounds[0]))

static Class g_clocks;
static NanoTimerManager *g_iosTimer;
static int g_taking;                    /* iOS's goes when the nano has it */
static NSString *g_tone;                /* iOS's sound at the last enter, if */
static uint32_t g_toneAs = NANO7_TIMER_SAME;    /* the nano has not got it: */
                                        /* what it had instead */
static int g_toneNew;

/* iOS's timer as it is now; NO: not on this iOS */
static BOOL look(void)
{
    static int tried;

    if (!tried) {
        tried = 1;
        if (dlopen("/System/Library/PrivateFrameworks/MobileTimer.framework/"
                   "MobileTimer", RTLD_LAZY)) {
            g_clocks = objc_getClass("ClockManager");
            g_iosTimer = (id)[objc_getClass("TimerManager") sharedManager];
            /* wait for SpringBoard's answers */
            [[g_clocks sharedManager] setRunningInAssistantPlugin:YES];
        }
    }
    if (!g_iosTimer) {
        return NO;
    }
    [g_clocks loadUserPreferences];
    [[g_clocks sharedManager] refreshScheduledLocalNotificationsCache];
    [g_iosTimer reloadState];
    return YES;
}

static uint32_t soundIndex(NSString *s)
{
    unsigned i;

    if (!s) {
        return NANO7_TIMER_SLEEP;
    }
    for (i = 0; i < SOUNDS; i++) {
        if ([s isEqualToString:g_sounds[i]]) {
            return i;
        }
    }
    return NANO7_TIMER_SAME;
}

static void setGave(BOOL gave)
{
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];

    if ([d boolForKey:GAVE] != gave) {
        [d setBool:gave forKey:GAVE];
        [d synchronize];
    }
}

void nano_timer_enter(Nano7Link *l)
{
    if (!l || !look()) {
        return;
    }
    l->h_tstate = NANO7_TIMER_NONE;
    l->h_tend = l->h_tleft = 0;
    if ([g_iosTimer state] == 3) {
        l->h_tstate = NANO7_TIMER_RUNS;
        l->h_tend = lrint([g_iosTimer fireTime] + kCFAbsoluteTimeIntervalSince1970);
    } else if ([g_iosTimer state] == 2) {
        l->h_tstate = NANO7_TIMER_PAUSED;
        l->h_tleft = [g_iosTimer remainingTime];
    } else if ([[NSUserDefaults standardUserDefaults] boolForKey:GAVE]) {
        l->h_tstate = NANO7_TIMER_OVER;
    }
    g_taking = l->h_tstate == NANO7_TIMER_RUNS ||
               l->h_tstate == NANO7_TIMER_PAUSED;
    [g_tone release];
    g_tone = [[g_iosTimer defaultSound] copy];
    l->h_tsound = soundIndex(g_tone);
    g_toneNew = 1;
    __atomic_store_n(&l->h_tseq, l->h_tseq + 1, __ATOMIC_RELEASE);
    __atomic_store_n(&l->h_tlent, 0, __ATOMIC_RELEASE);
}

void nano_timer_tick(Nano7Link *l)
{
    if (!g_iosTimer || __atomic_load_n(&l->g_tack, __ATOMIC_ACQUIRE) != l->h_tseq) {
        return;
    }
    if (g_toneNew) {
        g_toneNew = 0;
        g_toneAs = l->g_tsound;
    }
    if (g_taking) {
        g_taking = 0;
        if (!l->g_tfailed) {
            [g_iosTimer cancel];
            [g_clocks saveAndNotifyForUserPreferences:YES localNotifications:YES];
            setGave(NO);
        }
    }
}

void nano_timer_leave(Nano7Link *l, int alive)
{
    double now = CFAbsoluteTimeGetCurrent(), end;
    NSString *tone, *had;
    BOOL paused, runs, changed;

    if (!l || !g_iosTimer) {
        return;
    }
    __atomic_store_n(&l->h_tlent, 1, __ATOMIC_RELEASE);
    if (g_taking) {
        /* iOS still has it, and keeps it even if the nano takes it now */
        g_taking = 0;
        setGave(YES);
        return;
    }
    if (!alive || g_toneNew || l->g_tack != l->h_tseq ||
        l->g_tsound == NANO7_TIMER_SAME || !look() || [g_iosTimer state] != 1) {
        return;
    }
    runs = l->g_tstate == NANO7_TIMER_RUNS;
    paused = l->g_tstate == NANO7_TIMER_PAUSED;
    tone = l->g_tsound == g_toneAs ? g_tone :
           l->g_tsound < SOUNDS ? g_sounds[l->g_tsound] : nil;
    had = [g_iosTimer defaultSound];
    changed = tone != had && ![tone isEqualToString:had];
    if (changed) {
        [g_iosTimer setDefaultSound:tone];
    }
    if (runs || paused) {
        /* half a second: a timer that is paused in iOS keeps a fraction */
        end = runs ? l->g_tend - kCFAbsoluteTimeIntervalSince1970
                   : now + l->g_tleft + 0.5;
        [g_iosTimer scheduleAt:MAX(end, now + 1) withSound:tone];
        if (paused) {
            [g_iosTimer pause];
        }
    }
    if (runs || paused || changed) {
        [g_clocks saveAndNotifyForUserPreferences:YES localNotifications:YES];
    }
    setGave(runs || paused);
}

/* its timer page would ring as well */
void nano_timer_hide(Nano7Link *l)
{
    if (l && [[NSUserDefaults standardUserDefaults] boolForKey:GAVE]) {
        l->h_tstate = NANO7_TIMER_OVER;
        l->h_tsound = NANO7_TIMER_SAME;
        __atomic_store_n(&l->h_tseq, l->h_tseq + 1, __ATOMIC_RELEASE);
    }
}
