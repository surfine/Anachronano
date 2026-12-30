// SPDX-License-Identifier: MIT
/*
 * stats.m -- what the nano counts, handed to iOS's library.
 *
 * A real nano keeps plays, skips, stars, and where a podcast or a book goes on,
 * and gives them to the computer at the next sync.  Here iOS's library stands
 * for the computer.  QEMU reports
 * each of them when it happens (nano7_link.h); they are kept in a file first
 * and leave it one by one as the library takes them, so that nothing is lost
 * when the library is busy or the app ends.
 *
 * The library is only changed with iOS's own component for it, and only when
 * the file "stats-on" exists.  Without it everything waits in "stats".
 *
 * Each song's numbers are written in one go.  "recent" is what the next sync
 * with a computer adds to its own.
 *
 * MRC, iOS 5.1 APIs.
 */
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <pthread.h>
#include <stdio.h>
#include <unistd.h>
#include <objc/runtime.h>
#import "stats.h"
#import "unity.h"

#define DIR         NANO_MEDIA_DIR
#define WAITING     DIR "stats"         /* kind times date id */
#define DOING       DIR "stats.now"
#define TRIED       DIR "stats.try"     /* how often the app ended while the
                                         * first of DOING was being written,
                                         * what the count was before (or -1),
                                         * and that line */
#define BAD         DIR "stats.bad"
#define TOLD        DIR "told"          /* id kind: pixosync.c, marks() */
#define AGAIN       (30 * 4)            /* ticks until the next attempt */
#define PLACE_OLD   600                 /* s: no longer worth writing */
#define PLACE_NOW   5

@interface NSObject (NanoML3)
+ (NSString *)mainDatabasePath;
- (id)initWithPath:(NSString *)p enableWrites:(BOOL)w;
- (id)initWithPersistentID:(long long)p inLibrary:(id)l;
- (id)valueForProperty:(NSString *)p;
- (BOOL)setValuesForPropertiesWithDictionary:(NSDictionary *)d;
@end

static pthread_mutex_t g_file = PTHREAD_MUTEX_INITIALIZER;
static volatile int g_busy;
static int g_wait;

/* -------------------------------------------------------- iOS's library --- */

static void *g_ml3;

static NSString *name(const char *what)
{
    char s[64];
    NSString **p;

    snprintf(s, sizeof(s), "ML3TrackProperty%s", what);
    p = dlsym(g_ml3, s);
    return p ? *p : nil;
}

dispatch_queue_t nano_library_queue(void)
{
    static dispatch_queue_t q;

    if (!q) {
        q = dispatch_queue_create("nano.library", NULL);
    }
    return q;
}

NSString *nano_library_path(void)
{
#ifdef NANO_STATS_DB
    return @NANO_STATS_DB;
#else
    return [objc_getClass("ML3MusicLibrary") mainDatabasePath];
#endif
}

id nano_library(void)
{
    static id lib;
    Class c;
    NSString *path;

    if (lib) {
        return lib;
    }
    g_ml3 = dlopen("/System/Library/PrivateFrameworks/MusicLibrary.framework/"
                   "MusicLibrary", RTLD_NOW);
    c = objc_getClass("ML3MusicLibrary");
    if (![c respondsToSelector:@selector(mainDatabasePath)] ||
        ![c instancesRespondToSelector:@selector(initWithPath:enableWrites:)] ||
        ![objc_getClass("ML3Track") instancesRespondToSelector:
            @selector(setValuesForPropertiesWithDictionary:)]) {
        return nil;
    }
    path = nano_library_path();
    /* it crashes without the file */
    if (!access([path fileSystemRepresentation], R_OK | W_OK)) {
        lib = [[c alloc] initWithPath:path enableWrites:YES];
    }
    return lib;
}

/* Has iOS gone on with it since then?  Music writes where it stopped by
 * itself, and that is the newer one. */
static BOOL placeOld(unsigned date, unsigned long long pid)
{
    double ago = [[NSDate date] timeIntervalSince1970] - date;
    __block int has = 0;

    if (ago > PLACE_NOW && ago <= PLACE_OLD) {
        dispatch_sync(dispatch_get_main_queue(), ^{
            has = nano_unity_has(pid);
        });
    }
    return ago > PLACE_OLD || has;
}

static BOOL tried(NSString *line, int times, long long count)
{
    FILE *f = fopen(TRIED, "w");

    return f && (fprintf(f, "%d %lld %s", times, count,
                         [line UTF8String]) > 0) & !fclose(f);
}

/* 1 = in the library, 0 = not now, -1 = not to be written at all.  line,
 * times, before: as in TRIED */
static int give(int kind, unsigned n, unsigned date, unsigned long long pid,
                NSString *line, int times, long long before)
{
    id lib = nano_library();
    id t = lib ? [[[objc_getClass("ML3Track") alloc]
                   initWithPersistentID:(long long)pid inLibrary:lib]
                  autorelease] : nil;
    int skip = kind == NANO7_STAT_SKIPPED;
    NSString *all = name(skip ? "SkipCountUser" : "PlayCountUser");
    NSString *recent = name(skip ? "SkipCountRecent" : "PlayCountRecent");
    NSString *when = name(skip ? "DateSkipped" : "DatePlayed");
    NSString *played = name("HasBeenPlayed"), *stars = name("UserRating");
    NSString *place = name("BookmarkTime");
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    NSNumber *old;

    if (!t || !all || !recent || !when || !played || !stars || !place) {
        return 0;
    }
    old = [t valueForProperty:all];
    if (![old isKindOfClass:[NSNumber class]]) {
        return -1;
    }
    if (kind == NANO7_STAT_RATED) {
        [d setObject:[NSNumber numberWithUnsignedInt:n] forKey:stars];
    } else if (kind == NANO7_STAT_HEARD) {
        [d setObject:[NSNumber numberWithBool:YES] forKey:played];
    } else if (kind == NANO7_STAT_PLACE) {
        if (placeOld(date, pid)) {
            return -1;
        }
        [d setObject:[NSNumber numberWithDouble:n] forKey:place];
    } else if (kind != NANO7_STAT_PLAYED && !skip) {
        return -1;
    } else {
        NSDate *day = [NSDate dateWithTimeIntervalSince1970:date];
        /* the library has the time on the wall */
        long long at = (long long)date - (long long)NSTimeIntervalSince1970 +
                       [[NSTimeZone localTimeZone] secondsFromGMTForDate:day];

        if (before >= 0 && [old longLongValue] >= before + n) {
            return 1;                   /* it got there the last time */
        }
        if (!tried(line, times, [old longLongValue])) {
            return 0;
        }
        [d setObject:[NSNumber numberWithLongLong:[old longLongValue] + n]
              forKey:all];
        [d setObject:[NSNumber numberWithLongLong:
                      [[t valueForProperty:recent] longLongValue] + n]
              forKey:recent];
        if (at > [[t valueForProperty:when] longLongValue]) {
            [d setObject:[NSNumber numberWithLongLong:at] forKey:when];
        }
        if (!skip) {
            [d setObject:[NSNumber numberWithBool:YES] forKey:played];
        }
    }
    return [t setValuesForPropertiesWithDictionary:d] ? 1 : 0;
}

/* ------------------------------------------------------------- the files --- */

/* A crash in iOS's component must not come back at every start: after the
 * third one with the same record it is put aside. */
static BOOL tryAgain(NSString *line, int *times, long long *before)
{
    FILE *f = fopen(TRIED, "r");
    char was[128];
    int at = 0;

    *times = 0;
    *before = -1;
    if (f) {
        was[fread(was, 1, sizeof(was) - 1, f)] = 0;
        fclose(f);
        if (sscanf(was, "%d %lld %n", times, before, &at) < 2 ||
            strcmp(was + at, [line UTF8String])) {
            *times = 0;                 /* of a line that is gone */
            *before = -1;
        }
    }
    if (*times >= 3) {
        if ((f = fopen(BAD, "a"))) {
            fprintf(f, "%s\n", [line UTF8String]);
            fclose(f);
        }
        unlink(TRIED);
        return NO;
    }
    tried(line, ++*times, *before);
    return YES;
}

static void work(void)
{
    static int unread;
    NSMutableArray *a;
    NSString *s;

    pthread_mutex_lock(&g_file);
    if (access(DOING, F_OK)) {
        rename(WAITING, DOING);
    }
    pthread_mutex_unlock(&g_file);
    s = [NSString stringWithContentsOfFile:@DOING
                                  encoding:NSISOLatin1StringEncoding
                                     error:NULL];
    if (!s) {                           /* not now, or never */
        if (++unread >= 3) {
            rename(DOING, BAD);
        }
        return;
    }
    unread = 0;
    a = [NSMutableArray arrayWithArray:[s componentsSeparatedByString:@"\n"]];
    while ([a count]) {
        unsigned kind, times, date;
        unsigned long long pid;
        long long before;
        int r = -1, tries;

        if (sscanf([[a objectAtIndex:0] UTF8String], "%u %u %u %llx", &kind,
                   &times, &date, &pid) == 4 &&
            tryAgain([a objectAtIndex:0], &tries, &before)) {
            NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];

            @try {
                r = give(kind, times, date, pid, [a objectAtIndex:0], tries,
                         before);
            } @catch (NSException *e) {
                r = 0;
            }
            [pool release];
            if (!r) {
                unlink(TRIED);
                return;                 /* later */
            }
            if (r > 0 && kind >= NANO7_STAT_RATED) {
                FILE *f = fopen(TOLD, "a");

                if (f) {
                    fprintf(f, "%016llx %u\n", pid, kind);
                    fclose(f);
                }
            }
        }
        [a removeObjectAtIndex:0];
        if (![a count]) {
            unlink(DOING);
        } else if (![[a componentsJoinedByString:@"\n"]
                     writeToFile:@DOING atomically:YES
                        encoding:NSISOLatin1StringEncoding error:NULL]) {
            return;                     /* TRIED knows what is in already */
        }
        unlink(TRIED);
    }
}

void nano_stats_tick(Nano7Link *l)
{
    uint32_t to = __atomic_load_n(&l->g_stats, __ATOMIC_ACQUIRE);

    if (to != l->h_stats) {
        FILE *f;

        if (to - l->h_stats > NANO7_LINK_STATS) {
            l->h_stats = to;            /* not ours, or broken */
            return;
        }
        pthread_mutex_lock(&g_file);
        f = fopen(WAITING, "a");
        if (f) {
            uint32_t i;

            for (i = l->h_stats; i != to; i++) {
                Nano7Stat *s = &l->g_stat[i % NANO7_LINK_STATS];

                fprintf(f, "%u %u %u %016llx\n", s->kind, s->n, s->date,
                        (unsigned long long)s->id);
            }
            if (!fclose(f)) {
                __atomic_store_n(&l->h_stats, to, __ATOMIC_RELEASE);
            }
        }
        pthread_mutex_unlock(&g_file);
        g_wait = 0;
    }
    if (g_wait-- > 0 || g_busy) {
        return;
    }
    g_wait = AGAIN;
    if (access(NANO_STATS_ALLOWED, F_OK) ||
        (access(WAITING, F_OK) && access(DOING, F_OK))) {
        return;
    }
    g_busy = 1;
    dispatch_async(nano_library_queue(), ^{
        NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];

        work();
        [pool release];
        g_busy = 0;
    });
}
