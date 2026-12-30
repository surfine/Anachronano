// SPDX-License-Identifier: MIT
/*
 * gs ACTION.. -- the front of the touch 4 by GraphicsServices events, as if
 * somebody used it (points, 320 x 480):
 *
 *   home  lock               the two buttons
 *   tap X Y  drag X0 Y0 X1 Y1 MS
 *   sys                      from here on touches go to SpringBoard (the lock
 *                            screen), else to the app in front
 *   wait MS
 *   stat                     is it locked, which app is in front
 */
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <mach/mach.h>

#define PRIVATE "/System/Library/PrivateFrameworks/"
#define DOWN    1
#define MOVE    2
#define UP      6

#pragma pack(push, 4)
typedef struct {                        /* GSEventRecord */
    int type, subtype;
    CGPoint at, at_window;
    int context;
    uint64_t time;
    void *window;
    int flags;
    unsigned pid;
    int size;                           /* of what follows */
} Record;
typedef struct {                        /* GSHandInfo with one finger */
    int type;
    short dx, dy;
    float zero[6];
    unsigned char pad[2], fingers, pad2;
    unsigned char index, identity, near_, pad3;
    float pressure, radius;
    CGPoint at;
    void *window;
} Hand;
#pragma pack(pop)

static uint64_t (*now)(void);
static void (*send_system)(const Record *);
static void (*send_to)(const Record *, mach_port_t);
static mach_port_t (*system_port)(void);
static mach_port_t (*named_port)(const char *);
static mach_port_t (*springboard)(void);
static void (*front_app)(mach_port_t, char *);
static void (*lock_state)(mach_port_t, char *, char *);
static int to_system;

static void button(int type)
{
    Record r = { .type = type, .time = now() };

    send_system(&r);
    usleep(80000);
    r.type = type + 1;
    r.time = now();
    send_system(&r);
}

static mach_port_t target(void)
{
    char app[1024] = "";
    mach_port_t p = 0;

    if (!to_system) {
        front_app(springboard(), app);
        p = app[0] ? named_port(app) : 0;
    }
    return p ? p : system_port();
}

static void finger(mach_port_t port, int type, float x, float y)
{
    struct { Record r; Hand h; } e;

    memset(&e, 0, sizeof(e));
    e.r.type = 3001;
    e.r.at = e.r.at_window = e.h.at = CGPointMake(x, y);
    e.r.time = now();
    e.r.size = sizeof(e.h);
    e.h.type = type;
    e.h.dx = 1;
    e.h.dy = type != UP;
    e.h.fingers = 1;
    e.h.index = 1;
    e.h.identity = 2;
    e.h.near_ = type != UP ? 3 : 0;
    send_to(&e.r, port);
}

int main(int argc, char **argv)
{
    void *g = dlopen(PRIVATE "GraphicsServices.framework/GraphicsServices",
                     RTLD_LAZY);
    void *s = dlopen(PRIVATE "SpringBoardServices.framework/"
                     "SpringBoardServices", RTLD_LAZY);

    now = dlsym(g, "GSCurrentEventTimestamp");
    send_system = dlsym(g, "GSSendSystemEvent");
    send_to = dlsym(g, "GSSendEvent");
    named_port = dlsym(g, "GSCopyPurpleNamedPort");
    system_port = dlsym(g, "GSGetPurpleSystemEventPort");
    springboard = dlsym(s, "SBSSpringBoardServerPort");
    front_app = dlsym(s, "SBFrontmostApplicationDisplayIdentifier");
    lock_state = dlsym(s, "SBGetScreenLockStatus");
    if (!now || !send_system || !send_to || !named_port || !system_port ||
        !springboard || !front_app || !lock_state) {
        fprintf(stderr, "gs: not on this iOS\n");
        return 1;
    }
    for (int i = 1; i < argc; i++) {
        const char *a = argv[i];
        int left = argc - 1 - i;

        if (!strcmp(a, "home")) {
            button(1000);
        } else if (!strcmp(a, "lock")) {
            button(1010);
        } else if (!strcmp(a, "sys")) {
            to_system = 1;
        } else if (!strcmp(a, "wait") && left >= 1) {
            usleep(atoi(argv[++i]) * 1000);
        } else if (!strcmp(a, "tap") && left >= 2) {
            float x = atof(argv[i + 1]), y = atof(argv[i + 2]);
            mach_port_t p = target();

            finger(p, DOWN, x, y);
            usleep(80000);
            finger(p, UP, x, y);
            i += 2;
        } else if (!strcmp(a, "drag") && left >= 5) {
            float x = atof(argv[i + 1]), y = atof(argv[i + 2]);
            float to_x = atof(argv[i + 3]), to_y = atof(argv[i + 4]);
            int n = atoi(argv[i + 5]) / 16;
            mach_port_t p = target();

            finger(p, DOWN, x, y);
            for (int k = 1; k <= n; k++) {
                usleep(16000);
                finger(p, MOVE, x + (to_x - x) * k / n, y + (to_y - y) * k / n);
            }
            usleep(60000);
            finger(p, UP, to_x, to_y);
            i += 5;
        } else if (!strcmp(a, "stat")) {
            char locked = 9, code = 9, app[1024] = "";

            lock_state(springboard(), &locked, &code);
            front_app(springboard(), app);
            printf("locked %d passcode %d front '%s'\n", locked, code, app);
        } else {
            fprintf(stderr, "gs: %s?\n", a);
            return 1;
        }
    }
    return 0;
}
