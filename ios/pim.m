// SPDX-License-Identifier: MIT
/*
 * pim.m -- the nano's contacts, calendar, reminders and notes are iOS's.
 *
 * QEMU gives the nano's apps the texts in DIR/Data and puts what they write
 * into DIR/Data.edits, with the text it was before (nano7_share.c).  This is
 * the part in between: it makes those texts from what iOS has, and does to iOS
 * what was done on the nano.  The iOS side is in pimios.m; this file knows
 * nothing of it, so that tools/medialib/test/pim can try all the cases.
 *
 * The nano's apps have only the letters of ASCII, and little room.  A text of
 * iOS is shown there without accents, Chinese as pinyin, and cut if it is too
 * long.  So a changed text is never taken over as it is: only the piece that
 * is different replaces the same piece of iOS's own text, and all around it
 * stays what it was (pimtext.m).
 *
 * What was changed on both sides:
 *   a line (a contact, an event, a reminder): each field for itself; the
 *     same field: the nano's, it was the last to be used.
 *   deleted on the nano, but no longer the same in iOS: it stays.
 *   a note: both changes, if they are at different places; else two notes.
 * What is deleted or replaced as a whole is kept in DIR/Data.old for a while.
 *
 * DIR/Data.known has, for each file, the lines the nano may still have and
 * which of iOS's records they were; which note is which file; and which folder
 * is which list of reminders.
 *
 * DIR/Data.views: a note that the nano has may differ from iOS's: the middle
 * of a long one is not shown, or iOS has added something while it is open on
 * the nano.  Then the place of each of its letters in iOS's text is kept here,
 * and what is written next still goes to the right place.
 *
 * DIR/Data.begun: a change is done, but this process is gone before it has
 * said so (a fault in one of iOS's components, or no memory).  The next one
 * finds here what was to be done, and does not do it twice; and what has been
 * the end of it several times is left out.
 *
 * MRC, iOS 5.1 APIs.
 */
#include <dirent.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>
#import "pim.h"
#import "pimtext.h"

#define OLD_DAYS    30
#define KNOWN_DAYS  60
#define KNOWN_MAX   1500            /* lines of one file */
#define TYPING      2               /* s: a note that is written still */
#define NOTES_MAX   250             /* the nano's app has room for 256 */
#define NOTE_MAX    4095            /* it reads and writes no more of one */
#define VIEWS_EACH  8               /* of one note */
#define VIEWS_MAX   500
#define DRAWN       "1"             /* another one if nano_show() changes */
#define FOLDER_LEN  31
#define LISTS_MAX   16
#define FAILED      20              /* times: then a change is put aside */
#define REFUSED     7               /* ... and so many if iOS refuses it */
#define DIED        6
#define DIED_MAKING 3               /* the texts of one kind: they are not */
#define LEFT_OUT    86400           /* made for so long, s */
#define AT_ONCE     30              /* s: then the next one goes on with it */

static const char *const top[PIM_KINDS] = {
    "Contacts", "Calendar", "Reminders", "Notes",
};
/* The apps have room for 64 contacts in 32 KB, for 128 events in 10 and for
 * 128 reminders in 17.  They say nothing when that is full: some of it is left
 * for what is added there. */
static const struct { int lines, bytes, fields; } limit[PIM_KINDS] = {
    { 56, 27700, 5 }, { PIM_EVENTS_MAX, 8900, 3 }, { 112, 14700, 2 },
    { 0, 0, 1 },
};

@implementation NanoRec
+ (NanoRec *)rec:(NSString *)rid fields:(NSArray *)f obj:(id)o
{
    NanoRec *r = [[[NanoRec alloc] init] autorelease];

    r->rid = [rid copy];
    r->field = [f copy];
    r->obj = [o retain];
    return r;
}
- (void)dealloc
{
    [rid release];
    [field release];
    [obj release];
    [line release];
    [super dealloc];
}
@end

/* ---- one round of work ------------------------------------------------- */

static struct {
    NSString *dir;
    id<NanoPim> p;
    NSMutableDictionary *known, *files, *notes, *lists, *drawn;
    NSMutableDictionary *begun, *info;
    BOOL opened[PIM_KINDS], failed[PIM_KINDS], touched[PIM_KINDS];
    BOOL wrote;                     /* another text for the nano */
    BOOL more;                      /* there was no time for all of them */
    BOOL viewed, swept;
    long now;
} w;

static NSString *path(NSString *folder, NSString *name)
{
    NSString *d = [w.dir stringByAppendingPathComponent:folder];

    return name ? [d stringByAppendingPathComponent:name] : d;
}

static BOOL there(NSString *p)
{
    return !access([p fileSystemRepresentation], F_OK);
}

static NSData *utf8(NSString *s)
{
    return [s dataUsingEncoding:NSUTF8StringEncoding];
}

static NSString *text_of(NSData *d)
{
    return [[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding]
             autorelease];
}

static NSString *trim(NSString *s)
{
    return [s stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

/* but for spaces: iOS may have thrown one away */
static BOOL alike(NSString *a, NSString *b)
{
    NSCharacterSet *c = [NSCharacterSet whitespaceAndNewlineCharacterSet];

    return [[[a componentsSeparatedByCharactersInSet:c]
             componentsJoinedByString:@""] isEqualToString:
            [[b componentsSeparatedByCharactersInSet:c]
             componentsJoinedByString:@""]];
}

/* `from` should have become `to`, and nobody has seen whether it did: iOS has
 * `text`, which may have been changed there since. */
static BOOL has_it(NSString *text, NSString *from, NSString *to)
{
    return ![text isEqualToString:from] &&
           (alike(text, to) || nano_nearer(text, to, from));
}

static uint64_t fnv(uint64_t h, const void *p, size_t n)
{
    for (const uint8_t *b = p; n--;) {
        h = (h ^ *b++) * 1099511628211ull;
    }
    return h;
}
#define FNV 14695981039346656037ull

static id plist(NSString *p)
{
    NSData *d = [NSData dataWithContentsOfFile:p];

    return [d length] ? [NSPropertyListSerialization propertyListFromData:d
        mutabilityOption:NSPropertyListMutableContainers format:NULL
        errorDescription:NULL] : nil;
}

static BOOL plist_put(NSString *p, id what)
{
    return [[NSPropertyListSerialization dataFromPropertyList:what
        format:NSPropertyListBinaryFormat_v1_0 errorDescription:NULL]
        writeToFile:p atomically:YES];
}

static void folder(NSString *name)
{
    [[NSFileManager defaultManager] createDirectoryAtPath:path(name, nil)
        withIntermediateDirectories:YES attributes:nil error:NULL];
}

/* DIR/Data/<name>; only if it is another text */
static BOOL put(NSString *name, NSData *d)
{
    NSString *p = path(@"Data", name);
    NSData *old = [NSData dataWithContentsOfFile:p];

    if (old && [old isEqualToData:d]) {
        return YES;
    }
    w.wrote = YES;
    folder([@"Data" stringByAppendingPathComponent:
            [name stringByDeletingLastPathComponent]]);
    return [d writeToFile:p atomically:YES];
}

static NSMutableDictionary *part(NSMutableDictionary *d, NSString *name)
{
    NSMutableDictionary *r = [d objectForKey:name];

    if (![r isKindOfClass:[NSMutableDictionary class]]) {
        r = [NSMutableDictionary dictionary];
        [d setObject:r forKey:name];
    }
    return r;
}

static BOOL open_kind(int k)
{
    if (!w.opened[k] && !w.failed[k]) {
        w.opened[k] = [w.p open:k];
        w.failed[k] = !w.opened[k];
    }
    return w.opened[k];
}

/* What is deleted or replaced can be found in DIR/Data.old for a while; NO:
 * it cannot, there may be no room. */
static BOOL keep(int kind, NanoRec *r)
{
    NSString *type = @"txt", *t = [w.p copyOf:kind record:r type:&type], *p;
    static int n;
    char day[32];
    struct tm tm;

    if (![t length]) {
        return YES;
    }
    localtime_r(&w.now, &tm);
    strftime(day, sizeof(day), "%Y%m%d-%H%M%S", &tm);
    folder(@"Data.old");
    do {
        p = path(@"Data.old", [NSString stringWithFormat:@"%s-%s-%d.%@", day,
                               top[kind], ++n, type]);
    } while (there(p));
    return [utf8(t) writeToFile:p atomically:YES];
}

/* ---- what is being done now -------------------------------------------- */

/* DIR/Data.begun: what -> {died: how often it was the end of this process,
 * at: when, info: what is to be done} */
static BOOL begun_save(void)
{
    return plist_put(path(@"Data.begun", nil), w.begun);
}

/* 1; 0: it has been the end too often; -1: there is no room to note it */
static int begin(NSString *what, int most, long again)
{
    NSMutableDictionary *d = part(w.begun, what);
    int n = [[d objectForKey:@"died"] intValue];

    if (n >= most) {
        if (!again || w.now - [[d objectForKey:@"at"] longValue] < again) {
            return 0;
        }
        n = most - 1;
    }
    [d setObject:[NSNumber numberWithInt:n + 1] forKey:@"died"];
    [d setObject:[NSNumber numberWithLong:w.now] forKey:@"at"];
    w.info = part(d, @"info");
    return begun_save() ? 1 : -1;
}

/* over NO: it will be tried again */
static void end(NSString *what, BOOL over)
{
    if (over) {
        [w.begun removeObjectForKey:what];
    } else {
        [part(w.begun, what) setObject:[NSNumber numberWithInt:0]
                                forKey:@"died"];
    }
    w.info = nil;
}

/* before iOS gets it */
static void remember(NSString *key, id what)
{
    [w.info setObject:what forKey:key];
    begun_save();
}

/* ---- notes that the nano has otherwise --------------------------------- */

static NSString *view_name(NSString *file, NSData *text)
{
    NSData *f = utf8(file);

    return [NSString stringWithFormat:@"%08x%016llx",
        (unsigned)fnv(FNV, [f bytes], [f length]),
        (unsigned long long)fnv(FNV, [text bytes], [text length])];
}

static BOOL view_save(NSString *file, NSData *text, View v)
{
    NSString *p = path(@"Data.views", view_name(file, text));
    NSMutableData *runs = [NSMutableData data];
    const int32_t *to = [v.to bytes];
    int n = (int)([v.to length] / sizeof(int32_t));

    if (nano_view_is_same(v, text)) {
        unlink([p fileSystemRepresentation]);
        return YES;
    }
    for (int i = 0; i < n;) {       /* from, to, how many */
        int32_t run[3] = { i, to[i], 0 };

        for (; i < n && to[i] == (run[1] < 0 ? -1 : run[1] + run[2]); i++) {
            run[2]++;
        }
        [runs appendBytes:run length:sizeof(run)];
    }
    folder(@"Data.views");
    w.viewed = YES;
    return plist_put(p, [NSDictionary dictionaryWithObjectsAndKeys:
        v.c, @"c", runs, @"r", [NSArray arrayWithObjects:
            [NSNumber numberWithInt:v.m0], [NSNumber numberWithInt:v.m1], nil],
        @"m", nil]);
}

/* how the text that the nano had lies in what was iOS's then */
static View view_load(NSString *file, NSData *text)
{
    NSDictionary *d = plist(path(@"Data.views", view_name(file, text)));
    NSData *c = [d objectForKey:@"c"], *r = [d objectForKey:@"r"];
    NSArray *m = [d objectForKey:@"m"];
    NSMutableData *to = [NSMutableData data];
    const int32_t *run = [r bytes];
    int n = 0, last = -1, max = (int)[c length];
    View v = { c, to, [m count] ? [[m objectAtIndex:0] intValue] : 0,
               [m count] ? [[m lastObject] intValue] : 0 };

    for (int k = (int)([r length] / 12); c && k-- > 0; run += 3) {
        if (run[0] != n || run[2] < 1 || run[1] < -1 || (run[1] >= 0 &&
            (run[1] <= last || run[2] > max - run[1]))) {
            return nano_view_same(text);
        }
        for (int i = 0; i < run[2]; i++, n++) {
            int32_t at = run[1] < 0 ? -1 : run[1] + i;

            if (at >= 0 && n < (int)[text length] &&
                ((char *)[c bytes])[at] != ((char *)[text bytes])[n]) {
                return nano_view_same(text);
            }
            [to appendBytes:&at length:sizeof(at)];
            last = MAX(last, at);
        }
    }
    return c && n >= (int)[text length] && v.m0 >= 0 && v.m0 <= v.m1 &&
           v.m1 <= n ? v : nano_view_same(text);
}

/* ---- */

static long age(NSString *p)
{
    struct stat st;

    return stat([p fileSystemRepresentation], &st) ? -1 :
           MAX(0, w.now - (long)st.st_mtime);
}

static NSArray *names(NSString *folder)
{
    return [[NSFileManager defaultManager] contentsOfDirectoryAtPath:
            path(folder, nil) error:NULL];
}

static void tidy(void)
{
    NSMutableSet *used = [NSMutableSet set];
    NSCountedSet *of = [NSCountedSet set];
    NSMutableDictionary *ages = [NSMutableDictionary dictionary];
    int n = 0;

    for (NSString *f in names(@"Data.old")) {
        NSString *p = path(@"Data.old", f);

        if (age(p) > OLD_DAYS * 86400L) {
            unlink([p fileSystemRepresentation]);
        }
    }
    for (NSArray *a in [w.drawn allValues]) {
        [used addObject:[a lastObject]];
    }
    for (NSString *f in names(@"Data.views")) {
        [ages setObject:[NSNumber numberWithLong:age(path(@"Data.views", f))]
                 forKey:f];
    }
    /* the nano has the latest */
    for (NSString *f in [ages keysSortedByValueUsingSelector:
                         @selector(compare:)]) {
        NSString *file = [f substringToIndex:MIN([f length], 8u)];

        if ([used containsObject:f]) {
            continue;
        }
        if (++n > VIEWS_MAX || [of countForObject:file] >= VIEWS_EACH ||
            [[ages objectForKey:f] longValue] > KNOWN_DAYS * 86400L) {
            unlink([path(@"Data.views", f) fileSystemRepresentation]);
        }
        [of addObject:file];
    }
}

/* ---- lines ------------------------------------------------------------- */

static int width(int kind)
{
    return kind == PIM_CONTACTS ? 95 : kind == PIM_EVENTS ? 63 : 127;
}

static BOOL is_text(int kind, int f)
{
    return kind == PIM_CONTACTS || f == limit[kind].fields - 1;
}

/* the app leaves out a line that has none of it */
static BOOL is_main(int kind, int f)
{
    return f == (kind == PIM_CONTACTS ? 0 : limit[kind].fields - 1);
}

static Shown shown(int kind, int f, NSString *s)
{
    return nano_show(s, width(kind), kind == PIM_CONTACTS && !f ? NAME : WORDS,
                     kind == PIM_CONTACTS);
}

/* a field as the nano has it */
static NSString *field_of(int kind, int f, NSString *s)
{
    s = is_text(kind, f) ? text_of(shown(kind, f, s).s) : s;
    return is_main(kind, f) && ![trim(s) length] ? @"?" : s;
}

static NSString *line_of(int kind, NSArray *field)
{
    NSMutableArray *a = [NSMutableArray array];

    for (int f = 0; f < limit[kind].fields; f++) {
        [a addObject:field_of(kind, f, [field objectAtIndex:f])];
    }
    return [a componentsJoinedByString:@"\t"];
}

static NSArray *records(int kind, NSString *list)
{
    NSArray *a = [w.p records:kind list:list];

    for (NanoRec *r in a) {
        [r->line release];
        r->line = [line_of(kind, r->field) retain];
    }
    return a;
}

static NanoRec *by_id(NSArray *a, NSString *rid)
{
    for (NanoRec *r in a) {
        if ([r->rid isEqualToString:rid]) {
            return r;
        }
    }
    return nil;
}

/* the lines the nano may have, and whose they are: line -> {id, what iOS had
 * then (nothing: the nano has not seen all of it), day} */
static void know(NSString *file, NSString *line, NSString *rid, NSString *had)
{
    NSMutableDictionary *d = part(w.files, file);
    NSMutableArray *a = [NSMutableArray arrayWithObject:
        [NSArray arrayWithObjects:rid, had,
            [NSNumber numberWithLong:w.now / 86400], nil]];

    for (NSArray *e in [d objectForKey:line]) {
        if (![[e objectAtIndex:0] isEqualToString:rid] && [a count] < 8) {
            [a addObject:e];
        }
    }
    [d setObject:a forKey:line];
}

static NSArray *lines(NSString *t);

/* what the nano has now, an app may have for as long as it is open */
static void still_there(void)
{
    for (NSString *file in w.files) {
        NSData *t = [NSData dataWithContentsOfFile:path(@"Data", file)];

        for (NSString *l in t ? lines(text_of(t)) : nil) {
            NSArray *e = [part(w.files, file) objectForKey:l];

            if ([e count]) {
                e = [e objectAtIndex:0];
                know(file, l, [e objectAtIndex:0], [e objectAtIndex:1]);
            }
        }
    }
}

static void forget_old(void)
{
    long day = w.now / 86400;

    for (NSMutableDictionary *d in [w.files allValues]) {
        for (int days = KNOWN_DAYS; days >= 0 &&
             (days == KNOWN_DAYS || [d count] > KNOWN_MAX); days -= 10) {
            for (NSString *line in [d allKeys]) {
                NSArray *e = [[d objectForKey:line] objectAtIndex:0];

                if (day - [[e objectAtIndex:2] longValue] > days) {
                    [d removeObjectForKey:line];
                }
            }
        }
    }
}

static BOOL render(int kind, NSString *file, NSString *list)
{
    NSArray *a = records(kind, list);
    NSMutableString *t = [NSMutableString string];
    NSUInteger max = limit[kind].bytes, size = 0;
    int all = (int)[a count], i = 0, n = 0;

    if (!a) {
        return NO;
    }
    if (kind == PIM_TASKS) {        /* of many that are to be done, the last */
        while (i < all && [((NanoRec *)[a objectAtIndex:i])->line
                           hasPrefix:@"0"]) {
            i++;
        }
        for (; i > 0 && n < limit[kind].lines; i--, n++) {
            size += [((NanoRec *)[a objectAtIndex:i - 1])->line length] + 1;
            if (size > max) {
                break;
            }
        }
    }
    for (n = 0; i < all && n < limit[kind].lines; i++, n++) {
        NanoRec *r = [a objectAtIndex:i];

        if ([t length] + [r->line length] + 1 > max) {
            break;
        }
        [t appendFormat:@"%@\n", r->line];
        know(file, r->line, r->rid, r->line);
    }
    return put(file, utf8(t));
}

static NSArray *lines(NSString *t)
{
    NSMutableArray *a = [[[t componentsSeparatedByString:@"\n"] mutableCopy]
                         autorelease];

    [a removeObject:@""];
    return a;
}

static NSArray *split(int kind, NSString *line)
{
    NSMutableArray *a = [[[line componentsSeparatedByString:@"\t"] mutableCopy]
                         autorelease];
    int n = limit[kind].fields;

    while ([a count] < (NSUInteger)n) {
        [a addObject:@""];
    }
    if ([a count] > (NSUInteger)n) {
        [a removeObjectsInRange:NSMakeRange(n, [a count] - n)];
    }
    return a;
}

/* Which line of b has become of each of a, -1: none?  Each time the app
 * writes, one thing was done: a line is new, or gone, or different.  In *new:
 * what of b does not come from a. */
static NSData *pairs(int kind, NSArray *a, NSArray *b, NSMutableArray *new)
{
    int na = (int)[a count], nb = (int)[b count], h = 0, t = 0;
    NSMutableData *d = [NSMutableData dataWithLength:na * sizeof(int)],
                  *u = [NSMutableData dataWithLength:nb];
    int *to = [d mutableBytes];
    char *used = [u mutableBytes];

    memset(to, -1, [d length]);
#define SAME(i, j) [[a objectAtIndex:i] isEqualToString:[b objectAtIndex:j]]
    for (; h < na && h < nb && SAME(h, h); h++) {
        to[h] = h;
        used[h] = 1;
    }
    for (; t < na - h && t < nb - h && SAME(na - 1 - t, nb - 1 - t); t++) {
        to[na - 1 - t] = nb - 1 - t;
        used[nb - 1 - t] = 1;
    }
    /* the same line where it was, or anywhere; then one that was changed: a
     * reminder that is done, a contact of the same place or name */
    for (int pass = 0; pass < 4; pass++) {
        for (int i = h; i < na - t; i++) {
            for (int j = h; j < nb - t && to[i] < 0; j++) {
                NSString *x = [a objectAtIndex:i], *y = [b objectAtIndex:j];
                BOOL is = used[j] ? NO : pass == 0 ? i == j && SAME(i, j) :
                          pass == 1 ? SAME(i, j) :
                          kind == PIM_TASKS ? pass == 2 &&
                              [[x substringFromIndex:1] isEqualToString:
                               [y substringFromIndex:1]] :
                          kind == PIM_CONTACTS && (pass == 2 ?
                              na == nb && i == j :
                              [[split(kind, x) objectAtIndex:0]
                               isEqualToString:
                               [split(kind, y) objectAtIndex:0]]);

                if (is) {
                    to[i] = j;
                    used[j] = 1;
                }
            }
        }
    }
#undef SAME
    for (int j = 0; j < nb; j++) {
        if (!used[j]) {
            [new addObject:[b objectAtIndex:j]];
        }
    }
    return d;
}

/* iOS's record for line i of what the nano had; *still: it says that, or what
 * it said when the nano got that line.  gone: it is to be deleted. */
static NanoRec *record(NSArray *recs, NSString *file, NSArray *a, int i,
                       BOOL gone, NSMutableSet *used, BOOL *still)
{
    NSString *line = [a objectAtIndex:i];
    int n = 0, had = 0, has = 0;    /* the same line for the n-th time */
    NanoRec *last = nil;

    for (int k = 0; k < (int)[a count]; k++) {
        if ([[a objectAtIndex:k] isEqualToString:line]) {
            had++;
            n += k < i;
        }
    }
    *still = YES;
    for (NanoRec *r in recs) {
        if ([r->line isEqualToString:line] && has++ <= n) {
            last = r;
        }
    }
    if (last) {                     /* one of them is gone in iOS already */
        return gone && has < had ? nil : last;
    }
    for (int pass = 0; pass < 2; pass++) {
        for (NSArray *e in [part(w.files, file) objectForKey:line]) {
            NanoRec *r = by_id(recs, [e objectAtIndex:0]);

            if (r && ![used containsObject:r->rid] &&
                (pass || [r->line isEqualToString:[e objectAtIndex:1]])) {
                *still = !pass;
                return r;
            }
        }
    }
    return nil;
}

/* what an entry is called by */
static NSString *main_of(int kind, NSString *line)
{
    return [split(kind, line) objectAtIndex:kind == PIM_CONTACTS ? 0 :
            limit[kind].fields - 1];
}

/* before: the ids of all there was in iOS before the first try; or nil.  What
 * is new since then and has this name is this one, whatever was changed. */
static BOOL add_line(int kind, NSString *file, NSString *list, NSString *line,
                     NSArray *recs, NSArray *before, NSMutableSet *used)
{
    NSMutableArray *f = [NSMutableArray array];
    NSString *rid = nil;

    for (NSString *s in split(kind, line)) {
        [f addObject:nano_typed(s, kind == PIM_CONTACTS)];
    }
    if (![[f objectAtIndex:kind == PIM_CONTACTS ? 0 : limit[kind].fields - 1]
          length]) {
        return YES;                 /* nothing in it */
    }
    for (NanoRec *r in before ? recs : nil) {
        if (!rid && alike(main_of(kind, r->line), main_of(kind, line)) &&
            ![before containsObject:r->rid] && ![used containsObject:r->rid]) {
            rid = r->rid;
        }
    }
    if (!rid) {
        rid = [w.p add:kind list:list fields:f];
        w.touched[kind] = YES;
    }
    if (!rid) {
        return NO;
    }
    [used addObject:rid];
    know(file, line, rid, @"");     /* render() says what iOS made of it */
    return YES;
}

static BOOL change_line(int kind, NanoRec *r, NSString *was, NSString *now)
{
    NSArray *a = split(kind, was), *b = split(kind, now);
    BOOL ok = YES, kept = NO, contact = kind == PIM_CONTACTS;

    for (int f = 0; f < limit[kind].fields && ok; f++) {
        NSString *x = [a objectAtIndex:f], *y = [b objectAtIndex:f],
                 *cur = [r->field objectAtIndex:f], *to = y,
                 *s = field_of(kind, f, cur), *key = [NSString
                     stringWithFormat:@"set %d %@", f, r->rid];
        NSArray *set = [w.info objectForKey:key];   /* from what, to what */

        if ([x isEqualToString:y] || [s isEqualToString:y] ||
            (set && has_it(cur, [set objectAtIndex:0],
                           [set objectAtIndex:1]))) {
            continue;               /* or done before, or in iOS as well */
        }
        /* Both changed it; or the app has not read again what it wrote, with
         * more behind it since there is room.  And a name or an address may
         * lose the parts it is made of. */
        if (!kept && ((is_text(kind, f) && ![s isEqualToString:x]) ||
                      (contact && [cur length] && (f == 0 || f == 3)))) {
            if (!keep(kind, r)) {
                return NO;
            }
            kept = YES;
        }
        if (is_text(kind, f)) {
            Shown t = shown(kind, f, cur);

            if ([s isEqualToString:x]) {
                if ([x isEqualToString:@"?"] && ![trim(text_of(t.s)) length]) {
                    y = [y stringByReplacingOccurrencesOfString:@"?"
                                                     withString:@""];
                }                   /* there was nothing to be shown */
                to = nano_change(cur, t, utf8(y), width(kind), contact);
            } else {
                Shown all = nano_show(cur, INT_MAX, contact && !f ? NAME :
                                      WORDS, contact);
                Merged m;

                to = nano_merge(utf8(x), utf8(y), nano_view_same(utf8(x)),
                                all.s, width(kind), &m) ?
                     nano_splice(cur, all, m.text, m.cur, contact) :
                     nano_change(cur, t, utf8(y), width(kind), contact);
            }
        }
        if (![to isEqualToString:cur]) {
            remember(key, [NSArray arrayWithObjects:cur, to, nil]);
            ok = [w.p set:kind record:r field:f to:to] == 1;
            w.touched[kind] = YES;
        }
    }
    return ok;
}

static BOOL remove_line(int kind, NanoRec *r, BOOL still)
{
    if (!r || !still) {
        return YES;                 /* gone; or iOS has something new there */
    }
    if (!keep(kind, r)) {
        return NO;
    }
    w.touched[kind] = YES;
    return [w.p remove:kind record:r];
}

/* Events that are far from today are not among iOS's records.  With them those
 * of the days of these lines; nil: that cannot be said. */
static NSArray *records_of(int kind, NSString *list, NSArray *of)
{
    NSArray *a = records(kind, list);
    NSMutableSet *days = [NSMutableSet set];

    for (NSString *l in kind == PIM_EVENTS ? of : nil) {
        [days addObject:[split(kind, l) objectAtIndex:0]];
    }
    for (NSString *day in days) {
        NSArray *more = records(kind, day);

        a = more ? a : nil;
        for (NanoRec *r in a ? more : nil) {
            a = by_id(a, r->rid) ? a : [a arrayByAddingObject:r];
        }
    }
    return a;
}

/* The app wrote `now` where it had `was`.  w.info: "rec", the records of the
 * lines that are changed or gone, with what they were then, and "before", see
 * add_line(). */
static BOOL lines_edit(int kind, NSString *file, NSString *list, NSString *was,
                       NSString *now)
{
    NSArray *a = lines(was), *b = lines(now), *recs,
            *before = [w.info objectForKey:@"before"];
    NSMutableArray *new = [NSMutableArray array], *of;
    NSData *d = pairs(kind, a, b, new);
    const int *to = [d bytes];
    NSMutableDictionary *rec = [w.info objectForKey:@"rec"];
    NSMutableSet *used = [NSMutableSet set], *unseen = [NSMutableSet set];
    BOOL ok, again = rec && before, still;

#define SAME(i) (to[i] >= 0 && \
    [[a objectAtIndex:i] isEqualToString:[b objectAtIndex:to[i]]])
#define NO_(i) [NSString stringWithFormat:@"%d", i]
    of = [NSMutableArray arrayWithArray:new];
    for (int i = 0; i < (int)[a count]; i++) {
        if (!SAME(i)) {
            [of addObject:[a objectAtIndex:i]];
        }
    }
    recs = records_of(kind, list, of);
    ok = recs != nil;
    if (ok && !again) {
        rec = [NSMutableDictionary dictionary];
        before = [recs valueForKey:@"rid"];
        for (int i = 0; i < (int)[a count]; i++) {
            NanoRec *r = SAME(i) ? nil :
                         record(recs, file, a, i, to[i] < 0, used, &still);

            if (r) {
                [used addObject:r->rid];
                [rec setObject:[NSArray arrayWithObjects:r->rid,
                    [NSNumber numberWithBool:still], r->line, nil]
                        forKey:NO_(i)];
            } else if (!SAME(i) && to[i] >= 0 && kind == PIM_CONTACTS) {
                /* deleted in iOS, but used here since */
                [new addObject:[b objectAtIndex:to[i]]];
            }
        }
        if ([rec count] || [new count]) {
            [w.info setObject:rec forKey:@"rec"];
            remember(@"before", before);
        }
    } else if (ok) {
        for (int i = 0; i < (int)[a count]; i++) {
            NSArray *e = [rec objectForKey:NO_(i)];

            if (!SAME(i) && to[i] >= 0 && kind == PIM_CONTACTS &&
                !(e && by_id(recs, [e objectAtIndex:0]))) {
                [new addObject:[b objectAtIndex:to[i]]];
            }
        }
    }
    for (int i = 0; i < (int)[a count] && ok; i++) {
        NSArray *e = SAME(i) ? nil : [rec objectForKey:NO_(i)];
        NanoRec *r = e ? by_id(recs, [e objectAtIndex:0]) : nil;

        if (!r) {
            continue;
        }
        still = [[e objectAtIndex:1] boolValue];
        if (to[i] < 0) {            /* maybe changed there since the last try */
            still = still && [r->line isEqualToString:[e objectAtIndex:2]];
            ok = remove_line(kind, r, still);
            continue;
        }
        ok = change_line(kind, r, [a objectAtIndex:i],
                         [b objectAtIndex:to[i]]);
        know(file, [b objectAtIndex:to[i]], r->rid, @"");
        if (!still) {
            [unseen addObject:r->rid];
        }
    }
#undef SAME
#undef NO_
    for (NSString *l in new) {
        ok = ok && add_line(kind, file, list, l, recs, again ? before : nil,
                            used);
    }
    ok = ok && (!w.touched[kind] || [w.p save:kind]);
    if (ok && ([rec count] || [new count])) {
        /* whatever it is now, that is what the nano's lines mean */
        NSMutableDictionary *known = part(w.files, file);
        NSArray *is = records_of(kind, list, of);

        for (NSString *l in b) {
            NSArray *e = [[known objectForKey:l] count] ?
                         [[known objectForKey:l] objectAtIndex:0] : nil;
            NanoRec *r = e && ![[e objectAtIndex:1] length] ?
                         by_id(is, [e objectAtIndex:0]) : nil;

            if (r && ![unseen containsObject:r->rid]) {
                know(file, l, r->rid, r->line);
            }
        }
    }
    return ok;
}

/* ---- reminders' lists -------------------------------------------------- */

/* w.lists: folder -> id, also those that had this name before */
static NSString *folder_of(NSString *lid)
{
    for (NSString *f in [[w.lists allKeys]
                         sortedArrayUsingSelector:@selector(compare:)]) {
        if ([[w.lists objectForKey:f] isEqualToString:lid]) {
            return f;
        }
    }
    return nil;
}

static BOOL folder_free(NSString *name)
{
    for (NSString *f in w.lists) {
        if ([f caseInsensitiveCompare:name] == NSOrderedSame) {
            return NO;
        }
    }
    return YES;
}

static NSString *folder_name(NSString *title)
{
    NSString *s = trim([nano_shown(title, FOLDER_LEN - 3, NAME, NO)
                        stringByReplacingOccurrencesOfString:@"/"
                                                  withString:@"-"]), *t;

    if ([s hasPrefix:@"."] || ![s length]) {
        s = [@"_" stringByAppendingString:s];
    }
    t = s;
    for (int n = 2; !folder_free(t); n++) {
        t = [NSString stringWithFormat:@"%@ %d", s, n];
    }
    return t;
}

static NSString *tasks_file(NSString *folder)
{
    return folder ? [NSString stringWithFormat:@"Reminders/%@/items.txt",
                     folder] : @"Reminders/items.txt";
}

/* the list of a file; *add: iOS has no such list (any more) */
static NSString *list_of(NSString *file, NSString **add)
{
    NSArray *c = [file pathComponents], *all = [w.p lists];
    NSString *lid;

    *add = nil;
    if ([c count] < 3) {
        return [all count] ? [[all objectAtIndex:0] objectAtIndex:0] : nil;
    }
    lid = [w.lists objectForKey:[c objectAtIndex:1]];
    for (NSArray *l in all) {
        if ([[l objectAtIndex:0] isEqualToString:lid]) {
            return lid;
        }
    }
    *add = [c objectAtIndex:1];
    return nil;
}

static NSString *new_list(NSString *title)
{
    NSString *lid = nil;

    for (NSArray *l in [w.p lists]) {
        if ([[l objectAtIndex:1] isEqualToString:title]) {
            lid = [l objectAtIndex:0];
        }
    }
    lid = lid ? lid : [w.p addList:title];
    if (lid) {
        [w.lists setObject:lid forKey:title];
    }
    return lid;
}

static BOOL render_tasks(void)
{
    NSArray *all = [w.p lists];
    NSMutableSet *are = [NSMutableSet set];
    NSString *d = path(@"Data", @"Reminders");
    BOOL ok = all != nil;
    int n = 0;

    for (NSArray *l in all) {
        NSString *lid = [l objectAtIndex:0], *f = nil, *title;

        if (n++ > LISTS_MAX) {
            break;
        }
        if (n > 1) {                /* the first one is the one without */
            f = folder_of(lid);
            title = [part(w.known, @"titles") objectForKey:lid];
            if (!f || ![title isEqualToString:[l objectAtIndex:1]]) {
                NSString *old = f;

                if (old) {
                    [w.lists removeObjectForKey:old];
                }
                f = folder_name([l objectAtIndex:1]);
                if (old && ![f isEqualToString:old]) {
                    rename([[d stringByAppendingPathComponent:old]
                            fileSystemRepresentation],
                           [[d stringByAppendingPathComponent:f]
                            fileSystemRepresentation]);
                    /* an app that is open may still use it */
                    [part(w.known, @"folders") setObject:lid forKey:old];
                }
                [w.lists setObject:lid forKey:f];
            }
            [are addObject:f];
        }
        [part(w.known, @"titles") setObject:[l objectAtIndex:1] forKey:lid];
        ok = render(PIM_TASKS, tasks_file(f), lid) && ok;
    }
    if (!ok) {
        return NO;
    }
    for (NSString *f in names(@"Data/Reminders")) {
        BOOL dir;

        if ([[NSFileManager defaultManager] fileExistsAtPath:
             [d stringByAppendingPathComponent:f] isDirectory:&dir] && dir &&
            ![are containsObject:f]) {
            [[NSFileManager defaultManager] removeItemAtPath:
                [d stringByAppendingPathComponent:f] error:NULL];
            [w.lists removeObjectForKey:f];
        }
    }
    return YES;
}

static BOOL tasks_edit(NSString *file, NSString *was, NSString *now)
{
    NSString *add, *lid = list_of(file, &add);

    if (!lid && add && [part(w.known, @"folders") objectForKey:add]) {
        /* it has another name by now */
        NSString *old = [part(w.known, @"folders") objectForKey:add];

        for (NSArray *l in [w.p lists]) {
            if ([[l objectAtIndex:0] isEqualToString:old]) {
                lid = old;
            }
        }
    }
    if (!lid && add) {
        /* no such list: only for something new */
        NSMutableArray *new = [[lines(now) mutableCopy] autorelease];

        for (NSString *l in lines(was)) {
            for (int done = 0; done < 2; done++) {
                [new removeObject:[NSString stringWithFormat:@"%d%@", done,
                                   [l substringFromIndex:1]]];
            }
        }
        if (![new count]) {
            return YES;
        }
        lid = new_list(add);
        w.touched[PIM_TASKS] = YES;
        was = @"";
        now = [new componentsJoinedByString:@"\n"];
    }
    return lid && lines_edit(PIM_TASKS, file, lid, was, now);
}

/* ---- notes ------------------------------------------------------------- */

/* w.notes: file -> id; "": an empty one that iOS does not have.
 * w.drawn: file -> {what of iOS's it was made of, the view that belongs to it}
 *
 * The app counts from the highest number that it has seen.  So a number is not
 * used a second time; and if both have taken the same one, the nano's is
 * another note. */
static NSString *file_of(NSString *nid)
{
    for (NSString *f in w.notes) {
        if ([[w.notes objectForKey:f] isEqualToString:nid]) {
            return f;
        }
    }
    return nil;
}

static void number_used(NSString *file)
{
    int i = 0, n = [[w.known objectForKey:@"high"] intValue];

    if (sscanf([file UTF8String], "Notes/note%9d.txt", &i) == 1 && i >= n) {
        [w.known setObject:[NSNumber numberWithInt:i + 1] forKey:@"high"];
    }
}

static NSString *next_file(void)
{
    NSString *f = [NSString stringWithFormat:@"Notes/note%d.txt",
                   [[w.known objectForKey:@"high"] intValue]];

    number_used(f);
    return f;
}

static NSString *note_text(NanoRec *r)
{
    return [r->field objectAtIndex:0];
}

static NSData *note_shown(NanoRec *r)
{
    return nano_show(note_text(r), INT_MAX, LINES, NO).s;
}

/* DIR/Data/<file> is iOS's note, unless it is already */
static BOOL draw_one(NSString *file, NanoRec *r)
{
    NSString *t = note_text(r), *is;
    NSArray *had = [w.drawn objectForKey:file];
    NSData *text;
    uint64_t h = fnv(FNV, DRAWN, sizeof(DRAWN));
    unichar c[128];
    View v;

    for (NSUInteger i = 0, n; i < [t length]; i += n) {
        n = MIN([t length] - i, 128u);
        [t getCharacters:c range:NSMakeRange(i, n)];
        h = fnv(h, c, n * sizeof(c[0]));
    }
    is = [NSString stringWithFormat:@"%016llx", (unsigned long long)h];
    if ([[had objectAtIndex:0] isEqualToString:is] &&
        there(path(@"Data", file)) && (![[had lastObject] length] ||
        there(path(@"Data.views", [had lastObject])))) {
        return YES;
    }
    if (time(NULL) - w.now >= AT_ONCE) {
        w.more = YES;
        return YES;
    }
    v = nano_view_long(note_shown(r), &text);
    if (!put(file, text) || !view_save(file, text, v)) {
        return NO;
    }
    [w.drawn setObject:[NSArray arrayWithObjects:is,
        nano_view_is_same(v, text) ? @"" : view_name(file, text), nil]
        forKey:file];
    return YES;
}

static BOOL draw(NSString *file, NanoRec *r)
{
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    BOOL ok = draw_one(file, r);

    [pool release];
    return ok;
}

/* files that nobody knows any more */
static void sweep(NSString *folder)
{
    NSString *d = [@"Data" stringByAppendingPathComponent:folder];

    for (NSString *n in names(d)) {
        NSString *f = [folder stringByAppendingPathComponent:n],
                 *p = path(@"Data", f);
        BOOL dir = NO;

        if (![[NSFileManager defaultManager] fileExistsAtPath:p
                                                  isDirectory:&dir]) {
            continue;
        }
        if (dir) {
            sweep(f);
        } else if (![w.notes objectForKey:f] && [n hasSuffix:@".txt"]) {
            unlink([p fileSystemRepresentation]);
            w.wrote = YES;
        }
    }
}

/* *now: what iOS has */
static BOOL render_notes(NSArray **now)
{
    NSArray *all = [w.p records:PIM_NOTES list:nil];
    NSMutableArray *new = [NSMutableArray array];
    NSMutableDictionary *of = [NSMutableDictionary dictionary];
    NSMutableSet *are = [NSMutableSet set], *some = [NSMutableSet set];
    BOOL ok = all != nil;

    if (now) {
        *now = all;
    }
    if (!ok) {
        return NO;
    }
    for (NanoRec *r in all) {       /* the latest are the first */
        if ([are count] < NOTES_MAX) {
            [some addObject:r->rid];
        }
        [are addObject:r->rid];
    }
    for (NSString *f in [w.notes allKeys]) {
        NSString *nid = [w.notes objectForKey:f];

        if ([nid length] && ![some containsObject:nid]) {
            if (!unlink([path(@"Data", f) fileSystemRepresentation])) {
                w.wrote = YES;
            }
            [w.drawn removeObjectForKey:f];
            if (![are containsObject:nid]) {
                [w.notes removeObjectForKey:f];
                continue;
            }
        }
        [of setObject:f forKey:nid];
    }
    for (NanoRec *r in all) {
        NSString *f = [of objectForKey:r->rid];

        if (![some containsObject:r->rid]) {
            break;
        }
        if (f) {
            ok = draw(f, r) && ok;
        } else {
            [new insertObject:r atIndex:0];
        }
    }
    for (NanoRec *r in new) {       /* the oldest has the lowest number */
        NSString *f = w.more ? nil : next_file();

        if (!f) {
            break;
        }
        ok = draw(f, r) && ok;
        [w.notes setObject:r->rid forKey:f];
    }
    if (ok) {
        mkdir([path(@"Data", @"Notes") fileSystemRepresentation], 0755);
        if (!w.swept) {
            sweep(@"Notes");
        }
        w.swept = YES;
    }
    return ok;
}

static BOOL note_add(NSString *file, NSString *text, NSArray *all, BOOL begun)
{
    NSString *nid = nil, *did = begun ? [w.info objectForKey:@"add"] : nil;

    for (NanoRec *r in did ? all : nil) {
        if (!file_of(r->rid) && alike(note_text(r), did)) {
            nid = r->rid;           /* that was done before */
        }
    }
    if (!nid) {
        remember(@"add", text);
        w.touched[PIM_NOTES] = YES;
        nid = [w.p add:PIM_NOTES list:nil fields:
               [NSArray arrayWithObject:text]];
        if (!nid || ![w.p save:PIM_NOTES]) {
            return NO;
        }
    }
    [w.notes setObject:nid forKey:file];
    [w.drawn removeObjectForKey:file];
    return YES;
}

/* The app has made `now` of `was`; was nil: of nothing. */
static BOOL note_written(NSString *file, NSData *was, NSData *now, BOOL begun)
{
    NSArray *all = [w.p records:PIM_NOTES list:nil];
    NSString *to = nil;
    NanoRec *r;
    Merged m;
    View v;
    int done = -1;                  /* 1 iOS has it; -1 it is another note */

    if (!all) {
        return NO;
    }
    if (!was) {                     /* the number may be that of one of iOS's */
        [w.notes removeObjectForKey:file];
        [w.drawn removeObjectForKey:file];
        was = [NSData data];
    }
    number_used(file);
    r = by_id(all, [w.notes objectForKey:file]);
    v = view_load(file, was);
    if (r) {
        NSString *text = note_text(r);
        Shown s = nano_show(text, INT_MAX, LINES, NO);
        BOOL fits = nano_merge(was, now, v, s.s, NOTE_MAX, &m);

        if (begun && [w.info objectForKey:@"text"] &&
            has_it(text, [w.info objectForKey:@"from"],
                   [w.info objectForKey:@"text"])) {
            if (!fits || ![m.text isEqualToData:s.s]) {
                nano_merge(was, now, v, v.c, NOTE_MAX, &m);
            }
            done = 1;
        } else if (fits && [m.text isEqualToData:s.s]) {
            done = 1;               /* nothing that iOS does not have */
        } else if (fits) {
            int gone = 0, n = (int)[s.s length];

            to = nano_splice(text, s, m.text, m.cur, NO);
            for (int i = 0; i < n; i++) {
                gone += ((const int32_t *)[m.cur bytes])[i] < 0;
            }
            if (gone > n / 2 && !keep(PIM_NOTES, r)) {
                return NO;
            }
            [w.info setObject:text forKey:@"from"];
            remember(@"text", to);
            w.touched[PIM_NOTES] = YES;
            done = [w.p set:PIM_NOTES record:r field:0 to:to];
            if (!done || (done > 0 && ![w.p save:PIM_NOTES])) {
                return NO;
            }
        }
    }
    if (done < 0 && ![now length]) {
        /* an empty one is the nano's alone; and one of iOS's stays */
        if (!r) {
            [w.notes setObject:@"" forKey:file];
            [w.drawn removeObjectForKey:file];
            if (!put(file, now)) {
                return NO;
            }
        }
        return render_notes(NULL);
    }
    if (done < 0 && !r && [now isEqualToData:was]) {
        return render_notes(NULL);  /* deleted in iOS, and not changed here */
    }
    if (done < 0) {
        /* The nano goes on with its own.  If iOS has one too, that is another
         * file from now on. */
        if (!to) {
            nano_merge(was, now, v, v.c, NOTE_MAX, &m);
            to = text_of(m.text);
        }
        if (!to || !note_add(file, to, all, begun)) {
            return NO;
        }
    }
    if (!render_notes(&all)) {
        return NO;
    }
    r = by_id(all, [w.notes objectForKey:file]);
    return !r || view_save(file, now, nano_view_after(m, note_shown(r)));
}

static BOOL note_deleted(NSString *file, NSData *was)
{
    NSArray *all = [w.p records:PIM_NOTES list:nil];
    NanoRec *r = by_id(all, [w.notes objectForKey:file]);

    if (!all) {
        return NO;
    }
    if (r) {
        View v = view_load(file, was ? was : [NSData data]);

        if (!was || ![v.c isEqualToData:note_shown(r)] || !nano_view_whole(v)) {
            /* there is something in it that the nano has not shown */
            return render_notes(NULL);
        }
        if (!keep(PIM_NOTES, r)) {
            return NO;
        }
        w.touched[PIM_NOTES] = YES;
        if (![w.p remove:PIM_NOTES record:r] || ![w.p save:PIM_NOTES]) {
            return NO;
        }
    }
    unlink([path(@"Data", file) fileSystemRepresentation]);
    [w.notes removeObjectForKey:file];
    [w.drawn removeObjectForKey:file];
    return render_notes(NULL);
}

/* ---- the nano's changes ------------------------------------------------ */

static int kind_of(NSString *file)
{
    for (int k = 0; k < PIM_KINDS; k++) {
        if ([file hasPrefix:[NSString stringWithFormat:@"%s/", top[k]]]) {
            return k;
        }
    }
    return -1;
}

typedef struct Change {
    long time;
    char what;
    NSString *file;
    NSData *was, *now;              /* nil: no text */
} Change;

static BOOL change_read(NSString *p, Change *c)
{
    NSData *d = [NSData dataWithContentsOfFile:p];
    const char *t = [d bytes], *e = t + [d length], *nl, *nl2;
    char head[128];
    long long time, was, now;
    char what;

    nl = t ? memchr(t, '\n', e - t) : NULL;
    nl2 = nl ? memchr(nl + 1, '\n', e - nl - 1) : NULL;
    if (!nl2 || nl - t >= (long)sizeof(head)) {
        return NO;
    }
    memcpy(head, t, nl - t);
    head[nl - t] = 0;
    if (sscanf(head, "N7EDIT1 %lld %c %lld %lld", &time, &what, &was,
               &now) != 4 || was < -1 || now < -1 ||
        e - nl2 - 1 != MAX(was, 0) + MAX(now, 0)) {
        return NO;
    }
    c->time = (long)time;
    c->what = what;
    c->file = text_of([NSData dataWithBytes:nl + 1 length:nl2 - nl - 1]);
    c->was = was < 0 ? nil : [NSData dataWithBytes:nl2 + 1
                                            length:(NSUInteger)was];
    c->now = now < 0 ? nil : [NSData dataWithBytes:nl2 + 1 + MAX(was, 0)
                                            length:(NSUInteger)now];
    /* the app may cut a letter of UTF-8 in two; there are none */
    return c->file && (!c->was || text_of(c->was)) &&
           (!c->now || text_of(c->now));
}

/* the names in DIR/Data.edits, the oldest first */
static NSArray *change_names(NSString *dir)
{
    NSMutableArray *a = [NSMutableArray array];

    for (NSString *n in [[NSFileManager defaultManager]
             contentsOfDirectoryAtPath:
             [dir stringByAppendingPathComponent:@"Data.edits"] error:NULL]) {
        if (![n hasPrefix:@"."] && [n length] >= 16 &&
            ([n length] == 16 || [n hasSuffix:@".taken"])) {
            [a addObject:n];
        }
    }
    [a sortUsingSelector:@selector(compare:)];
    return a;
}

static BOOL is_note(NSString *file)
{
    return [file hasPrefix:@"Notes/"];
}

static BOOL young(Change c, long now)
{
    return is_note(c.file) && c.what == 'w' && now >= c.time &&
           now - c.time < TYPING;
}

unsigned nano_pim_due(NSString *dir, BOOL all)
{
    unsigned due = 0;

    for (NSString *n in change_names(dir)) {
        Change c;
        BOOL ok = change_read([[dir
            stringByAppendingPathComponent:@"Data.edits"]
            stringByAppendingPathComponent:n], &c);

        if (!ok || [n length] > 16 || all || !young(c, time(NULL))) {
            due |= 1u << (ok ? MAX(kind_of(c.file), 0) : 0);
        }
    }
    return due;
}

static BOOL change_do(Change c, BOOL begun)
{
    int k = kind_of(c.file);
    NSString *last = [c.file lastPathComponent];
    NSString *f = k < 0 ? nil : [NSString stringWithFormat:@"%s", top[k]],
             *was = c.was ? text_of(c.was) : @"", *now = text_of(c.now);

    if (k < 0 || [c.file rangeOfString:@"/."].length) {
        return YES;                 /* nobody writes such a thing */
    }
    if (c.what == 'm') {
        if (k == PIM_TASKS && [[c.file pathComponents] count] == 2) {
            if (!open_kind(k) || !new_list(last) || ![w.p save:k]) {
                return NO;
            }
            w.touched[k] = YES;
            return put(tasks_file(last), [NSData data]);
        }
        mkdir([path(@"Data", c.file) fileSystemRepresentation], 0755);
        return YES;
    }
    if (k == PIM_NOTES ? ![last hasSuffix:@".txt"] :
        ![last isEqualToString:k == PIM_EVENTS ? @"events.txt" :
          @"items.txt"]) {
        /* the app's own business: hide_done */
        if (c.what == 'w') {
            return put(c.file, c.now ? c.now : [NSData data]);
        }
        unlink([path(@"Data", c.file) fileSystemRepresentation]);
        return YES;
    }
    if (!open_kind(k)) {
        return NO;
    }
    if (k == PIM_NOTES) {
        return c.what == 'd' ? note_deleted(c.file, c.was) :
               note_written(c.file, c.was, c.now ? c.now : [NSData data],
                            begun);
    }
    if (c.what != 'w' || !now) {
        return YES;
    }
    if (k == PIM_TASKS) {
        return tasks_edit(c.file, was, now) && render_tasks();
    }
    f = [f stringByAppendingPathComponent:last];
    return lines_edit(k, f, nil, was, now) && render(k, f, nil);
}

/* ---- all of it --------------------------------------------------------- */

static BOOL render_kind(int k)
{
    return k == PIM_NOTES ? render_notes(NULL) :
           k == PIM_TASKS ? render_tasks() :
           render(k, k == PIM_EVENTS ? @"Calendar/events.txt" :
                  @"Contacts/items.txt", nil);
}

/* a change that cannot be done: neither QEMU nor this looks at it again */
static void put_aside(NSString *no, NSString *at)
{
    folder(@"Data.old");
    utimes([at fileSystemRepresentation], NULL);    /* to be kept from now on */
    rename([at fileSystemRepresentation], [path(@"Data.old",
           [no stringByAppendingString:@".change"]) fileSystemRepresentation]);
}

static void load(void)
{
    NSMutableSet *are = [NSMutableSet set];

    w.known = plist(path(@"Data.known", nil));
    if (![w.known isKindOfClass:[NSMutableDictionary class]]) {
        w.known = [NSMutableDictionary dictionary];
    }
    w.files = part(w.known, @"files");
    w.notes = part(w.known, @"notes");
    w.lists = part(w.known, @"lists");
    w.drawn = part(w.known, @"drawn");
    if (![w.known objectForKey:@"high"]) {
        for (NSString *f in w.notes) {
            number_used(f);
        }
        for (NSString *n in names(@"Data/Notes")) {
            number_used([@"Notes" stringByAppendingPathComponent:n]);
        }
    }
    w.begun = plist(path(@"Data.begun", nil));
    if (![w.begun isKindOfClass:[NSMutableDictionary class]]) {
        w.begun = [NSMutableDictionary dictionary];
    }
    /* what is not there any more */
    for (NSString *n in change_names(w.dir)) {
        [are addObject:[n substringToIndex:16]];
    }
    for (NSMutableDictionary *d in [NSArray arrayWithObjects:w.begun,
                                    part(w.known, @"tries"), nil]) {
        for (NSString *no in [d allKeys]) {
            if ([no length] == 16 && ![are containsObject:no]) {
                [d removeObjectForKey:no];
            }
        }
    }
}

int nano_pim_work(NSString *dir, id<NanoPim> p, unsigned kinds, BOOL all)
{
    NSMutableSet *wait = [NSMutableSet set];
    NSMutableDictionary *tries;
    NSString *kp;
    int left = 0;

    memset(&w, 0, sizeof(w));
    w.dir = dir;
    w.p = p;
    w.now = time(NULL);
    kp = path(@"Data.known", nil);
    load();
    still_there();
    tries = part(w.known, @"tries");
    for (NSString *n in change_names(dir)) {
        NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
        BOOL begun = [n length] > 16;
        NSString *no = [n substringToIndex:16], *at = path(@"Data.edits", n),
                 *taken = begun ? at : [at stringByAppendingString:@".taken"];
        Change c;
        int go, k;

        if (begun && [no isEqualToString:[w.known objectForKey:@"done"]]) {
            unlink([at fileSystemRepresentation]);      /* that was left */
        } else if (!change_read(at, &c)) {
            if (there(at)) {
                put_aside(no, at);
            }
        } else if ([wait containsObject:c.file] ||
                   (!begun && !all && young(c, w.now))) {
            [wait addObject:c.file];
            left |= 1;
        } else if (!begun && rename([at fileSystemRepresentation],
                                    [taken fileSystemRepresentation])) {
            [wait addObject:c.file];
            left |= 1;              /* QEMU has just taken it back */
        } else if (!begun && !change_read(taken, &c)) {
            left |= 1;
        } else if ((go = begin(no, DIED, 0)) > 0 && change_do(c, begun)) {
            [tries removeObjectForKey:no];
            [w.known setObject:no forKey:@"done"];
            if (plist_put(kp, w.known)) {
                end(no, YES);
                unlink([taken fileSystemRepresentation]);
            } else {
                end(no, NO);
                [wait addObject:c.file];
                left |= 2;
            }
        } else {
            /* It did not work.  When it never does, the nano shows again what
             * iOS has. */
            int t = [[tries objectForKey:no] intValue];

            k = kind_of(c.file);
            if (go > 0) {
                t += [p refused:k] ? REFUSED : 1;
                if (w.opened[k]) {
                    [p undo:k];
                }
            }
            if (!go || t >= FAILED) {
                put_aside(no, taken);
                [tries removeObjectForKey:no];
                kinds |= k < 0 ? 0 : 1u << k;
                end(no, YES);
            } else {
                [tries setObject:[NSNumber numberWithInt:t] forKey:no];
                end(no, NO);
            }
            [wait addObject:c.file];
            left |= 2;
        }
        [pool release];
    }
    for (int k = 0; k < PIM_KINDS; k++) {
        NSString *what = [NSString stringWithFormat:@"kind %d", k];

        if (!(kinds & 1u << k || w.touched[k])) {
            continue;
        }
        if (!begin(what, DIED_MAKING, LEFT_OUT)) {
            left |= 2;
            continue;
        }
        if (!(open_kind(k) && render_kind(k))) {
            left |= 2;
        }
        end(what, YES);
    }
    if (w.viewed || w.now / 86400 !=
        [[w.known objectForKey:@"tidy"] longValue]) {
        [w.known setObject:[NSNumber numberWithLong:w.now / 86400]
                    forKey:@"tidy"];
        tidy();
    }
    forget_old();
    if (!plist_put(kp, w.known)) {
        left |= 2;
    }
    if ([w.begun count]) {
        begun_save();
    } else {
        unlink([path(@"Data.begun", nil) fileSystemRepresentation]);
    }
    return left | (w.wrote ? 4 : 0) | (w.more ? 16 : 0);
}
