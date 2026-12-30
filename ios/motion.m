// SPDX-License-Identifier: MIT
/*
 * motion.m -- the touch 4's accelerometer for the nano: shake to shuffle,
 * steps, photos on their side, the light on the volume knob.
 *
 * The nano says how many samples a second its programs want (g_accel in
 * nano7_link.h; none with its screen off and no workout); this side gets them
 * from Core Motion on a thread of its own, only for as long, and ten a second
 * are enough while the device lies still.  The axes are iOS's; nano7_accel.c
 * knows the chip's.
 *
 * MRC, iOS 5.1 APIs.
 */
#import <Foundation/Foundation.h>
#import <CoreMotion/CoreMotion.h>
#include <pthread.h>
#include <unistd.h>
#include <math.h>
#import "motion.h"
#include "testhooks.h"

#define STILL_RATE  10
#define MOVED       250             /* 0.03 g */

static Nano7Link *volatile g_l;     /* the thread runs while it is set */
static volatile unsigned g_rate;
static int g_running;

static int16_t count(double g)
{
    return (int16_t)lrint(MAX(-3.99, MIN(3.99, g)) * 8192);
}

static void *sampleLoop(void *arg)
{
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    CMMotionManager *m = [[CMMotionManager alloc] init];
    NSTimeInterval last = 0;
    unsigned rate = 0, want, still = 0;     /* still: samples since it moved */
    int16_t at[3] = { 0 };
    Nano7Link *l;

    while ((l = g_l)) {
        NSAutoreleasePool *p = [[NSAutoreleasePool alloc] init];
        CMAccelerometerData *d;

        want = still < g_rate ? g_rate : STILL_RATE;
        if (rate != want) {
            rate = want;
            [m setAccelerometerUpdateInterval:1.0 / rate];
            [m startAccelerometerUpdates];
        }
        d = [m accelerometerData];
        if (d && [d timestamp] != last) {
            CMAcceleration a = [d acceleration];
            int16_t *v = l->h_acc[l->h_accs % NANO7_LINK_ACCS];

#ifdef NANO_TEST
            static double t[7];
            static int n, calls;

            if (rate == STILL_RATE || calls++ % 10 == 0) {
                n = test_read("accel", t, 7);
            }
            if (n >= 4) {
                double s = sin(2 * M_PI * t[0] * [d timestamp]);

                a.x = (n == 7 ? t[4] : a.x) + t[1] * s;
                a.y = (n == 7 ? t[5] : a.y) + t[2] * s;
                a.z = (n == 7 ? t[6] : a.z) + t[3] * s;
            }
#endif
            last = [d timestamp];
            v[0] = count(a.x);
            v[1] = count(a.y);
            v[2] = count(a.z);
            still++;
            if (abs(v[0] - at[0]) > MOVED || abs(v[1] - at[1]) > MOVED ||
                abs(v[2] - at[2]) > MOVED) {
                memcpy(at, v, sizeof(at));
                still = 0;
            }
            __atomic_store_n(&l->h_accs, l->h_accs + 1, __ATOMIC_RELEASE);
        }
        [p release];
        usleep(1000000 / rate);
    }
    [m stopAccelerometerUpdates];
    [m release];
    [pool release];
    __atomic_store_n(&g_running, 0, __ATOMIC_RELEASE);
    return NULL;
}

void nano_motion_tick(Nano7Link *l)
{
    unsigned rate = l ? l->g_accel : 0;
    pthread_t t;

    if (!rate) {
        g_l = NULL;
        return;
    }
    g_rate = MIN(rate, 100);
    g_l = l;
    if (__atomic_load_n(&g_running, __ATOMIC_ACQUIRE)) {
        return;                         /* if it is just ending: next time */
    }
    g_running = 1;
    if (pthread_create(&t, NULL, sampleLoop, NULL)) {
        g_running = 0;
        return;
    }
    pthread_detach(t);
}
