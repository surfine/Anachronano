// SPDX-License-Identifier: MIT
/*
 * pimapp.m -- when pim.m has something to do, and the process that does it.
 *
 * The work is done by this app's own program, started with --pim: iOS's
 * components for contacts, calendar and notes take some MB, and what they do
 * must not stop the nano's picture.  It is started when
 *
 *   iOS's databases are not what they were (DIR/Data.stamp), so what was
 *     changed in iOS is on the nano a moment after one comes back to it;
 *   the nano has changed something (DIR/Data.edits);
 *   the app leaves the screen: iOS's app may be opened next.
 *
 * All that only with NANO_STATS_ALLOWED, as for everything that is written
 * into iOS's data.
 *
 * MRC, iOS 5.1 APIs.
 */
#import <UIKit/UIKit.h>
#include <fcntl.h>
#include <spawn.h>
#include <sys/file.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>
#import "pimios.h"
#import "stats.h"

extern char **environ;

#define LOOK    (2 * 4)             /* ticks, four a second */
#define AGAIN   (10 * 4)            /* after it did not work */
#define IDLE    (30 * 4)            /* iOS has changed something, but nothing
                                     * that the nano has: longer each time */
#define IDLE_MAX (300 * 4)
#define TRIES   3
#define LONGEST 120                 /* s: a database that is locked for good */

/* the helper's exit status: what nano_pim_work() returns */
#define FAILED  8

#define STAMP   NANO_MEDIA_DIR "Data.stamp"
#define LOCK    NANO_MEDIA_DIR "Data.lock"

static NSString *dir(void)
{
    return [@NANO_MEDIA_DIR stringByStandardizingPath];
}

/* where the databases are; nil: the user's own */
static NSString *base(void)
{
#ifdef NANO_TEST
    if (access(TEST_DIR "ap/pimreal", F_OK)) {
        return @TEST_DIR "pim";
    }
#endif
    return nil;
}

/* what the databases look like from outside, a text for each kind */
static NSArray *stamps(void)
{
    static const char *const files[PIM_KINDS] = {
        "AddressBook/AddressBook.sqlitedb", "Calendar/Calendar.sqlitedb",
        "Calendar/Calendar.sqlitedb", "Notes/notes.sqlite",
    };
    NSMutableArray *a = [NSMutableArray array];
    NSString *root = base() ? base() : @"/var/mobile/Library";

    for (int k = 0; k < PIM_KINDS; k++) {
        NSMutableString *s = [NSMutableString string];

        for (int wal = 0; wal < 2; wal++) {
            struct stat st;
            char p[256];

            snprintf(p, sizeof(p), "%s/%s%s", [root fileSystemRepresentation],
                     files[k], wal ? "-wal" : "");
            if (!stat(p, &st) && (st.st_size || !wal)) {
                [s appendFormat:@"%ld.%09ld %lld ", st.st_mtimespec.tv_sec,
                 st.st_mtimespec.tv_nsec, (long long)st.st_size];
            }
        }
        if (k == PIM_EVENTS) {      /* what is next, and when is it here */
            time_t t = time(NULL);
            struct tm tm;

            localtime_r(&t, &tm);
            [s appendFormat:@"%d %d %ld", tm.tm_year, tm.tm_yday,
             tm.tm_gmtoff];
        }
        [a addObject:s];
    }
    return a;
}

/* the kinds whose texts are not from what is there now */
static unsigned stale(NSArray *now, NSArray *done)
{
    static const char *const text[PIM_KINDS] = {
        "Contacts/items.txt", "Calendar/events.txt", "Reminders/items.txt",
        "Notes",
    };
    unsigned r = 0;

    for (int k = 0; k < PIM_KINDS; k++) {
        char p[256];

        snprintf(p, sizeof(p), "%s/Data/%s",
                 [dir() fileSystemRepresentation], text[k]);
        if ([done count] != PIM_KINDS || access(p, F_OK) ||
            ![[now objectAtIndex:k] isEqual:[done objectAtIndex:k]]) {
            r |= 1u << k;
        }
    }
    return r;
}

static NSArray *done_stamps(void)
{
    return [NSArray arrayWithContentsOfFile:@STAMP];
}

/* ---- the helper -------------------------------------------------------- */

static int work(BOOL all)
{
    int fd = open(LOCK, O_CREAT | O_RDWR, 0644), result = 0;

    setpriority(PRIO_PROCESS, 0, all ? 0 : 10);
    alarm(LONGEST);
    if (fd < 0 || flock(fd, LOCK_EX)) {
        return FAILED;
    }
    /* What it changes itself makes the databases look different, too, and iOS
     * can change them meanwhile: it looks a second time, then that is it. */
    for (int round = 0; round < 2; round++) {
        NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
        NSMutableArray *now = [[stamps() mutableCopy] autorelease];
        unsigned kinds = stale(now, done_stamps());
        NanoPimIOS *p = [[NanoPimIOS alloc] initWithBase:base()];
        int r = round && !kinds ? 0 : nano_pim_work(dir(), p, kinds, all);

        [p release];
        if (!(r & (2 | 16))) {
            /* to open the calendars is to change that file; and the others are
             * looked at again if somebody else has changed them just now */
            for (int k = PIM_EVENTS; round && k <= PIM_TASKS; k++) {
                [now replaceObjectAtIndex:k withObject:
                    [stamps() objectAtIndex:k]];
            }
            [now writeToFile:@STAMP atomically:YES];
        }
        result |= r;
        [pool release];
    }
    return result;
}

int nano_pim_main(int argc, char **argv, int *status)
{
    if (argc < 2 || strcmp(argv[1], "--pim")) {
        return 0;
    }
    @try {
        *status = work(argc > 2);
    } @catch (NSException *x) {
        NSLog(@"pim: %@", x);
        *status = FAILED;
    }
    return 1;
}

/* ---- the app ----------------------------------------------------------- */

static volatile pid_t g_pid;
static BOOL g_all;                  /* one more, with what is just written */

static void start(BOOL all)
{
    char *argv[] = { (char *)[[[NSBundle mainBundle] executablePath]
                              fileSystemRepresentation],
                     (char *)"--pim", all ? (char *)"all" : NULL, NULL };
    pid_t pid;

    if (!posix_spawn(&pid, argv[0], NULL, NULL, argv, environ)) {
        g_pid = pid;
    }
}

void nano_pim_tick(void)
{
    static NSArray *done;           /* STAMP, as long as there is no helper */
    static int wait, idle, tries;
    static unsigned edits;
    static BOOL away;
    static CFAbsoluteTime last;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    NSAutoreleasePool *pool;
    int r = 0;

    if (g_pid) {
        if (waitpid(g_pid, &r, WNOHANG)) {
            r = WIFEXITED(r) ? WEXITSTATUS(r) : FAILED;
            g_pid = 0;
            [done release];
            done = nil;
            tries = r & (2 | FAILED) ? tries + 1 : 0;
            idle = r & 4 || edits ? 0 : MIN(idle ? idle * 2 : IDLE, IDLE_MAX);
            wait = tries ? tries < TRIES ? AGAIN : IDLE_MAX : LOOK;
            if (g_all) {
                g_all = NO;
                start(YES);
            }
        }
        last = now;
        return;
    }
    if ([[UIApplication sharedApplication] applicationState] !=
        UIApplicationStateActive) {
        away = YES;
        return;
    }
    if (away || now - last > 2) {   /* maybe one was in iOS's own apps */
        away = NO;
        wait = idle = tries = 0;
    }
    last = now;
    idle -= idle > 0;
    if (wait-- > 0) {
        return;
    }
    wait = LOOK / 2;
    if (access(NANO_STATS_ALLOWED, F_OK)) {
        return;
    }
    pool = [[NSAutoreleasePool alloc] init];
    if (!done) {
        done = [done_stamps() retain];
    }
    edits = nano_pim_due(dir(), NO);
    if (edits || (!idle && stale(stamps(), done))) {
        start(NO);
    }
    [pool release];
}

void nano_pim_leave(void)
{
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    unsigned edits = access(NANO_STATS_ALLOWED, F_OK) ? 0 :
                     nano_pim_due(dir(), YES);

    if (edits && g_pid) {
        g_all = YES;
    } else if (edits) {
        start(YES);
    }
    [pool release];
}

void nano_pim_wait(void)
{
    for (int i = 0; g_pid && i < 40; i++) {     /* nano_pim_tick() sees it */
        usleep(50000);
    }
}
