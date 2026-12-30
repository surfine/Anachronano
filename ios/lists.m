// SPDX-License-Identifier: MIT
/*
 * lists.m -- the playlists made, changed and deleted on the nano, handed to
 * iOS's library.
 *
 * DIR/lists is what the nano has beside its library, DIR/lists.done the last
 * of each that has been seen to; nano7_lists.c explains both.  What is newer
 * goes in with iOS's own component, in the way its Music app does it, so that
 * iOS hands it to iTunes at the next sync like its own.  Both sides use the
 * same persistent id.
 *
 * A playlist iOS has is not replaced: what the nano did to it, the difference
 * to its base, is done to iOS's.  If iOS's is still like the base it has the
 * nano's songs in their order then.  If it was changed as well, songs are put
 * in and taken out one by one, where iOS has not done that itself, and the rest
 * stays; and it is not deleted.  So doing it again does no harm.  The nano
 * cannot give another name, so iOS's always stays.
 *
 * iOS may have items in a playlist that the nano does not know, videos for
 * example.  They stay where they are: behind the same song.
 *
 * Only when the file "stats-on" exists, as in stats.m.
 *
 * MRC, iOS 5.1 APIs.
 */
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <sqlite3.h>
#include <sys/stat.h>
#include <unistd.h>
#include <objc/runtime.h>
#import "lists.h"
#import "stats.h"

#define LISTS       NANO_LISTS
#define DONE        NANO_MEDIA_DIR "lists.done"
#define TRIED       NANO_MEDIA_DIR "lists.try"  /* how often the app ended while
                                                 * one was being written */
#define BAD         NANO_MEDIA_DIR "lists.bad"
#define LOOK        (2 * 4)             /* ticks */
#define AGAIN       (30 * 4)

typedef struct {
    unsigned long long pid, seed;
    long long time;
    char hash[41];
} Entry;

@interface NSObject (NanoML3Container)
- (id)initWithPersistentID:(long long)p inLibrary:(id)l;
+ (id)newWithDictionary:(NSDictionary *)d inLibrary:(id)l;
- (long long)persistentID;
- (BOOL)existsInLibrary;
- (id)valueForProperty:(NSString *)p;
- (BOOL)setValue:(id)v forProperty:(NSString *)p;
- (BOOL)setTracksWithPersistentIDs:(const long long *)p count:(unsigned)n;
- (BOOL)removeAllTracks;
- (BOOL)deleteFromLibrary;
@end

static volatile int g_busy;

static NSString *name(const char *what)
{
    char s[64];
    NSString **p;

    snprintf(s, sizeof(s), "ML3%s", what);
    p = dlsym(RTLD_DEFAULT, s);
    return p ? *p : nil;
}

static int order(const void *a, const void *b)
{
    uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;

    return x < y ? -1 : x > y;
}

/* what iOS has in a playlist, 8 bytes each, or with 0 all it has, in order */
static NSData *itemsOf(unsigned long long pid)
{
    sqlite3 *db = NULL;
    sqlite3_stmt *q = NULL;
    NSMutableData *d = nil;
    int r;

    if (!sqlite3_open_v2([nano_library_path() fileSystemRepresentation], &db,
                         SQLITE_OPEN_READONLY, NULL) &&
        !sqlite3_busy_timeout(db, 2000) &&
        !sqlite3_prepare_v2(db, pid ?
                            "select item_pid_data from container_items"
                            " where container_pid=?" :
                            "select item_pid from item", -1, &q, NULL)) {
        if (pid) {
            sqlite3_bind_int64(q, 1, (sqlite3_int64)pid);
        }
        d = [NSMutableData data];
        while ((r = sqlite3_step(q)) == SQLITE_ROW) {
            uint64_t v = (uint64_t)sqlite3_column_int64(q, 0);

            if (pid) {
                [d setData:[NSData dataWithBytes:sqlite3_column_blob(q, 0)
                                    length:sqlite3_column_bytes(q, 0) & ~7]];
            } else {
                [d appendBytes:&v length:8];
            }
        }
        if (r != SQLITE_DONE) {
            d = nil;
        } else if (!pid) {
            qsort([d mutableBytes], [d length] / 8, 8, order);
        }
    }
    sqlite3_finalize(q);
    sqlite3_close(db);
    return d;
}

/* those of a that are in the ordered set */
static NSData *among(NSData *a, NSData *set)
{
    const uint64_t *p = [a bytes];
    NSMutableData *d = [NSMutableData data];

    for (NSUInteger i = 0; i < [a length] / 8; i++) {
        if (bsearch(&p[i], [set bytes], [set length] / 8, 8, order)) {
            [d appendBytes:&p[i] length:8];
        }
    }
    return d;
}

static int count(NSData *a, uint64_t v)
{
    const uint64_t *p = [a bytes];
    int n = 0;

    for (NSUInteger i = 0; i < [a length] / 8; i++) {
        n += p[i] == v;
    }
    return n;
}

/* where the last v is in a, or NSNotFound */
static NSUInteger last(NSData *a, uint64_t v)
{
    const uint64_t *p = [a bytes];

    for (NSUInteger i = [a length] / 8; i-- > 0;) {
        if (p[i] == v) {
            return i;
        }
    }
    return NSNotFound;
}

/* iOS's list, which is not the base any more, with what makes the nano's
 * differ from that */
static NSData *both(NSData *ios, NSData *base, NSData *nano)
{
    NSMutableData *out = [NSMutableData dataWithData:ios];
    NSMutableData *add = [NSMutableData data];
    const uint64_t *b = [base bytes], *s = [nano bytes];
    NSUInteger i, j, n = [nano length] / 8;

    for (i = 0; i < [base length] / 8; i++) {
        int has = count(nano, b[i]);

        while (has < count(base, b[i]) && count(out, b[i]) > has) {
            [out replaceBytesInRange:NSMakeRange(8 * last(out, b[i]), 8)
                           withBytes:NULL length:0];
        }
    }
    for (i = n; i-- > 0;) {             /* the last ones are the new ones */
        int has = count(nano, s[i]) - count(add, s[i]);
        uint64_t v = has > count(base, s[i]) && has > count(out, s[i]) ?
                     s[i] : 0;

        [add replaceBytesInRange:NSMakeRange(0, 0) withBytes:&v length:8];
    }
    for (i = 0; i < n; i++) {
        uint64_t v = ((const uint64_t *)[add bytes])[i];
        NSUInteger at = NSNotFound;

        if (!v) {
            continue;
        }
        for (j = i; j-- > 0 && at == NSNotFound;) {
            at = last(out, s[j]);
        }
        at = at == NSNotFound ? [out length] / 8 : at + 1;
        [out replaceBytesInRange:NSMakeRange(8 * at, 0) withBytes:&v length:8];
    }
    return out;
}

/* the nano's songs, and among them what only iOS knows of was; known: the ids
 * of the nano's library, in order */
static NSData *merged(NSData *was, NSData *songs, NSData *known)
{
    const uint64_t *w = [was bytes], *s = [songs bytes];
    NSUInteger n = [was length] / 8, i, j, k = 0;
    NSMutableData *out = [NSMutableData data];
    struct { uint64_t pid, behind; BOOL in; } *own;
    uint64_t last = 0;

    own = calloc(n + 1, sizeof(*own));
    for (i = 0; own && i < n; i++) {
        if (bsearch(&w[i], [known bytes], [known length] / 8, 8, order)) {
            last = w[i];
        } else {
            own[k].pid = w[i];
            own[k++].behind = last;
        }
    }
    for (i = 0; i <= [songs length] / 8; i++) {
        last = i ? s[i - 1] : 0;
        if (i) {
            [out appendBytes:&last length:8];
        }
        for (j = 0; j < k; j++) {
            if (!own[j].in && own[j].behind == last) {
                [out appendBytes:&own[j].pid length:8];
                own[j].in = YES;
            }
        }
    }
    for (j = 0; j < k; j++) {           /* that song has gone */
        if (!own[j].in) {
            [out appendBytes:&own[j].pid length:8];
        }
    }
    free(own);
    return out;
}

/* a name as pixosync hands it to the nano */
static NSString *plain(NSString *s)
{
    NSMutableString *t = [NSMutableString stringWithString:s ? s : @""];

    for (NSUInteger i = 0; i < [t length]; i++) {
        if ([t characterAtIndex:i] < ' ') {
            [t replaceCharactersInRange:NSMakeRange(i, 1) withString:@" "];
        }
    }
    return t;
}

/* YES: this is seen to; NO: not now.  base: nil if iOS had none; known: the
 * ids of the nano's library, in order */
static BOOL put(const Entry *e, NSString *title, NSData *songs,
                NSString *baseTitle, NSData *base, NSData *known)
{
    id lib = nano_library(), l;
    Class c = objc_getClass("ML3Container");
    NSString *pid = name("EntityPropertyPersistentID");
    NSString *nam = name("ContainerPropertyName");
    NSString *save = name("ContainerPropertyIsSaveable");
    NSString *away = name("ContainerPropertyIsSourceRemote");
    NSString *live = name("ContainerPropertySmartIsDynamic");
    NSString *folder = name("ContainerPropertySmartIsFolder");
    NSString *genius = name("ContainerPropertySmartIsGenius");
    NSString *seed = name("ContainerPropertySeedItemPersistentID");
    NSString *kind = name("ContainerPropertyDistinguishedKind");
    NSNumber *yes = [NSNumber numberWithInt:1];
    NSData *all, *was, *here;
    BOOL delete = !strcmp(e->hash, "-") || !strcmp(e->hash, "gone");
    BOOL there, itself;

    if (!lib || !pid || !nam || !save || !away || !live || !folder ||
        !genius || !seed || !kind ||
        ![c respondsToSelector:@selector(newWithDictionary:inLibrary:)] ||
        ![c instancesRespondToSelector:
          @selector(setTracksWithPersistentIDs:count:)]) {
        return NO;
    }
    l = [[[c alloc] initWithPersistentID:(long long)e->pid inLibrary:lib]
         autorelease];
    there = [l existsInLibrary];
    /* the database can only be read while iOS's component has it open, which
     * it has now */
    all = itemsOf(0);
    if (!all) {
        return NO;
    }
    songs = among(songs, all);
    if (there) {
        /* time 0: an older version did it, nobody knows when */
        if (!e->time || [[l valueForProperty:kind] intValue] ||
            [[l valueForProperty:folder] boolValue]) {
            return YES;
        }
        itself = [[l valueForProperty:live] boolValue];
        was = itemsOf(e->pid);
        if (!was) {
            return NO;
        }
        here = among(was, known);
        if (base) {
            base = among(base, all);
        }
        if (delete) {
            return !base || ![plain([l valueForProperty:nam])
                              isEqual:baseTitle] ||
                   (!itself && ![here isEqualToData:base]) ||
                   [l deleteFromLibrary];
        }
        if (itself) {
            return YES;                 /* it makes itself */
        }
        songs = [here isEqualToData:base] ? merged(was, songs, known) :
                                            both(was, base, songs);
        if ([songs isEqualToData:was]) {
            return YES;
        }
    } else {
        if (delete) {
            return YES;
        }
        l = [[c newWithDictionary:
              [NSDictionary dictionaryWithObjectsAndKeys:
               [NSNumber numberWithLongLong:(long long)e->pid], pid,
               title, nam, yes, save, [NSNumber numberWithInt:0], away, nil]
                       inLibrary:lib] autorelease];
        if (!l || [l persistentID] != (long long)e->pid) {
            return NO;
        }
        if (e->seed) {
            [l setValue:yes forProperty:genius];
            [l setValue:[NSNumber numberWithLongLong:(long long)e->seed]
                forProperty:seed];
        }
    }
    return [songs length] ?
           [l setTracksWithPersistentIDs:[songs bytes]
                                   count:(unsigned)([songs length] / 8)] :
           [l removeAllTracks];
}

/* ------------------------------------------------------------- the files --- */

/* nil: there is none, or it cannot be read */
static NSArray *linesOf(const char *path)
{
    NSData *d = [NSData dataWithContentsOfFile:
                 [NSString stringWithUTF8String:path]];
    NSString *s = d ? [[[NSString alloc] initWithData:d
                        encoding:NSUTF8StringEncoding] autorelease] : nil;

    if (d && !s) {
        s = [[[NSString alloc] initWithData:d
                                   encoding:NSISOLatin1StringEncoding]
             autorelease];
    }
    return [s componentsSeparatedByString:@"\n"];
}

/* "list <pid> <hash> <time> [<seed> <name>]"; where the name begins, or 0 */
static int parse(NSString *line, Entry *e)
{
    const char *s = [line UTF8String];
    int at = 0;

    memset(e, 0, sizeof(*e));
    if (sscanf(s, "list %llx %40s %lld", &e->pid, e->hash, &e->time) != 3) {
        return 0;
    }
    sscanf(s, "list %*x %*s %*d %llx%n", &e->seed, &at);
    return at && s[at] == ' ' ? at + 1 : (int)strlen(s);
}

static NSNumber *key(const Entry *e)
{
    return [NSNumber numberWithUnsignedLongLong:e->pid];
}

/* " <pid> .." */
static NSData *pids(NSString *line, int from)
{
    const char *s = [line UTF8String] + from;
    NSMutableData *d = [NSMutableData data];
    char *end;
    uint64_t v;

    while (v = strtoull(s, &end, 16), end != s) {
        [d appendBytes:&v length:8];
        s = end;
    }
    return d;
}

static BOOL note(NSDictionary *done)
{
    return [[NSString stringWithFormat:@"N7LISTS1 done\n%@\n",
             [[done allValues] componentsJoinedByString:@"\n"]]
            writeToFile:@DONE atomically:YES encoding:NSUTF8StringEncoding
                  error:NULL];
}

/* A crash in iOS's component must not come back at every start: after the
 * third one with the same record that is put aside.  NO: it was. */
static BOOL tryAgain(NSString *mark)
{
    FILE *f = fopen(TRIED, "r");
    int n = 0;

    if (f) {
        fscanf(f, "%d", &n);
        fclose(f);
    }
    f = n >= 3 ? fopen(BAD, "a") : fopen(TRIED, "w");
    if (f) {
        if (n >= 3) {
            fputs([mark UTF8String], f);
        } else {
            fprintf(f, "%d", n + 1);
        }
        fclose(f);
    }
    if (n >= 3) {
        unlink(TRIED);
    }
    return n < 3;
}

/* YES: all is seen to */
static BOOL work(void)
{
    NSArray *a = linesOf(LISTS), *old = linesOf(DONE);
    NSMutableDictionary *done = [NSMutableDictionary dictionary];
    NSString *bad = [NSString stringWithContentsOfFile:@BAD
                                              encoding:NSUTF8StringEncoding
                                                 error:NULL];
    NSData *known;
    NSUInteger i, n = [a count];
    BOOL sure = NO, all = YES;
    Entry e, d;

    if (n < 2 || ![[a objectAtIndex:0] hasPrefix:@"N7LISTS1 "]) {
        return YES;
    }
    known = [NSData dataWithContentsOfFile:
             [NSString stringWithFormat:@NANO_MEDIA_DIR "gen-%@/ids",
              [[a objectAtIndex:0] substringFromIndex:9]]];
    if (!known || ![a containsObject:@"end"] || (!old && !access(DONE, F_OK))) {
        return NO;
    }
    for (NSString *l in old) {
        if (parse(l, &d)) {
            [done setObject:l forKey:key(&d)];
        }
    }
    for (i = 1; i < n; i++) {
        NSString *l = [a objectAtIndex:i], *was, *mark, *own, *title = nil;
        NSData *songs = nil, *base = nil;
        NSAutoreleasePool *pool;
        int at = parse(l, &e), t;
        BOOL ok = NO;
        long long when;

        if (!at) {
            continue;
        }
        was = [done objectForKey:key(&e)];
        if (!was || !parse(was, &d)) {
            d.time = -1;
        } else if (e.time <= d.time) {
            continue;                   /* this one, or a newer one */
        }
        mark = [NSString stringWithFormat:@"%016llx %lld\n", e.pid, e.time];
        if ([bad rangeOfString:mark].length) {
            continue;
        }
        /* what cannot be noted would come again */
        if (!sure && !note(done)) {
            return NO;
        }
        sure = YES;
        if (!tryAgain(mark)) {
            continue;
        }
        pool = [[NSAutoreleasePool alloc] init];
        own = [NSString stringWithUTF8String:[l UTF8String] + at];
        for (NSUInteger j = i + 1; j < n; j++) {
            NSString *m = [a objectAtIndex:j];

            if ([m hasPrefix:@"songs"]) {
                songs = pids(m, 5);
            } else if ([m hasPrefix:@"base "]) {
                title = [m substringFromIndex:5];
            } else if ([m hasPrefix:@"had"]) {
                base = pids(m, 3);
            } else if (sscanf([m UTF8String], "was %lld%n", &when, &t) == 1) {
                if (when <= d.time) {
                    base = pids(m, t);
                    title = title ? title : own;
                }
            } else {
                break;
            }
        }
        @try {
            ok = songs && put(&e, own, songs, title, base, known);
        } @catch (NSException *x) {
            ok = NO;
        }
        [pool release];
        unlink(TRIED);
        if (ok) {
            [done setObject:[NSString stringWithFormat:@"list %016llx %s %lld",
                             e.pid, strcmp(e.hash, "gone") ? e.hash : "-",
                             e.time] forKey:key(&e)];
            ok = note(done);
        }
        all = all && ok;                /* later */
    }
    return all;
}

int nano_lists_song(uint64_t id)
{
    static char have[64];
    static NSData *known;
    char lib[64] = "";
    FILE *f = fopen(LISTS, "r");

    if (f) {
        fscanf(f, "N7LISTS1 %63s", lib);
        fclose(f);
    }
    if (strcmp(lib, have)) {
        [known release];
        known = [[NSData alloc] initWithContentsOfFile:
                 [NSString stringWithFormat:@NANO_MEDIA_DIR "gen-%s/ids", lib]];
        strcpy(have, known ? lib : "");
    }
    return !known ? -1 : bsearch(&id, [known bytes], [known length] / 8, 8,
                                 order) != NULL;
}

void nano_lists_tick(void)
{
    static struct stat seen;
    static int wait;
    struct stat st;

    if (wait-- > 0 || g_busy) {
        return;
    }
    wait = LOOK;
    if (stat(LISTS, &st) || access(NANO_STATS_ALLOWED, F_OK) ||
        (st.st_mtimespec.tv_sec == seen.st_mtimespec.tv_sec &&
         st.st_ino == seen.st_ino)) {       /* the disk has whole seconds */
        return;
    }
    seen = st;
    g_busy = 1;
    dispatch_async(nano_library_queue(), ^{
        NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
        BOOL ok = work();

        [pool release];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!ok) {
                memset(&seen, 0, sizeof(seen));
                wait = AGAIN;
            }
            g_busy = 0;
        });
    });
}
