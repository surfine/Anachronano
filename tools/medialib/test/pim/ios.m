// SPDX-License-Identifier: MIT
/*
 * ios.m -- iOS's side for cases.py: the real pim.m, and instead of iOS's
 * databases a property list, DIR/ios.plist:
 *
 *   contacts, events, notes: ({id, f = (texts)}, ..)
 *   lists: ({id, title, items = ({id, f}, ..)}, ..)
 *
 *   ios.run DIR KINDS(bits) ALL(0/1)      prints what nano_pim_work() returns
 *
 *   ios.run parts FILE                    a list of {parts, was, now, main}:
 *                      what nano_parts() makes of it, as XML
 *
 *   ios.run html FILE                     a property list of {html, text or
 *                      nothing}: for each what notehtml.m makes of it, as XML
 *
 * FAIL=add|set|remove|save|list|open: that does not work, REFUSE=1: and never
 * will; FAIL=new: a note cannot be changed as it is.
 * DIE=save: the process ends right after iOS has it; DIE=N: before it asks for
 * the records of kind N.  ONE=1: each thing is saved by itself, as EventKit
 * does it, and DIE=save comes after the first one.  SLOW=N: each time pim.m
 * looks at the clock it is N seconds later; AFTER=N: that much from the start.
 * DAYS="<first> <last>": iOS is asked for the events of these days.
 */
#import "notehtml.h"
#import "pim.h"
#import "pimtext.h"
#include <unistd.h>

@interface Fake : NSObject <NanoPim> {
    NSString *file;
    NSMutableDictionary *d;
}
@end

static BOOL is(const char *name, const char *what)
{
    const char *e = getenv(name);

    return e && !strcmp(e, what);
}

/* pim.m is built with -Dtime=bench_time */
time_t bench_time(time_t *t)
{
    static int n;

    (void)t;
    return time(NULL) + n++ * atoi(getenv("SLOW") ? getenv("SLOW") : "0") +
           atoi(getenv("AFTER") ? getenv("AFTER") : "0");
}

static BOOL fail(const char *what)
{
    return is("FAIL", what);
}

@implementation Fake
- (id)initWithDir:(NSString *)dir
{
    file = [[dir stringByAppendingPathComponent:@"ios.plist"] retain];
    [self undo:0];
    return self;
}
- (void)undo:(int)kind
{
    d = [[NSPropertyListSerialization propertyListWithData:
             [NSData dataWithContentsOfFile:file]
             options:NSPropertyListMutableContainers format:NULL error:NULL]
         retain];
}
- (NSMutableArray *)part:(int)kind list:(NSString *)list
{
    static NSString *const n[] = { @"contacts", @"events", nil, @"notes" };

    if (kind != PIM_TASKS) {
        return [d objectForKey:n[kind]];
    }
    for (NSDictionary *l in [d objectForKey:@"lists"]) {
        if ([[l objectForKey:@"id"] isEqualToString:list]) {
            return [l objectForKey:@"items"];
        }
    }
    return nil;
}
- (NSString *)number
{
    int n = [[d objectForKey:@"next"] intValue] + 1;

    [d setObject:[NSNumber numberWithInt:n] forKey:@"next"];
    return [NSString stringWithFormat:@"new%d", n];
}
- (BOOL)open:(int)kind
{
    return !fail("open");
}
- (NSArray *)lists
{
    NSMutableArray *a = [NSMutableArray array];

    for (NSDictionary *l in [d objectForKey:@"lists"]) {
        [a addObject:[NSArray arrayWithObjects:[l objectForKey:@"id"],
                      [l objectForKey:@"title"], nil]];
    }
    return a;
}
- (NSString *)addList:(NSString *)title
{
    NSString *n = [self number];

    if (fail("list")) {
        return nil;
    }
    [[d objectForKey:@"lists"] addObject:[NSMutableDictionary
        dictionaryWithObjectsAndKeys:n, @"id", title, @"title",
        [NSMutableArray array], @"items", nil]];
    return n;
}
- (NSArray *)records:(int)kind list:(NSString *)list
{
    NSMutableArray *a = [NSMutableArray array], *p = [self part:kind list:list];
    char k[2] = { '0' + kind, 0 };

    if (is("DIE", k)) {
        _exit(9);
    }
    for (NSDictionary *r in p) {
        const char *days = getenv("DAYS"), *day = kind != PIM_EVENTS ? "" :
            [[[r objectForKey:@"f"] objectAtIndex:0] UTF8String];

        if (kind == PIM_EVENTS && (list ? strcmp(day, [list UTF8String]) :
                days && (strncmp(day, days, 10) < 0 ||
                         strncmp(day, days + 11, 10) > 0))) {
            continue;
        }
        [a addObject:[NanoRec rec:[r objectForKey:@"id"]
                           fields:[r objectForKey:@"f"] obj:r]];
    }
    return p ? a : nil;
}
- (NSString *)add:(int)kind list:(NSString *)list fields:(NSArray *)f
{
    NSString *n = [self number];
    NSMutableArray *p = [self part:kind list:list];
    NSMutableDictionary *r = [NSMutableDictionary dictionaryWithObjectsAndKeys:
        n, @"id", [NSMutableArray arrayWithArray:f], @"f", nil];

    if (fail("add") || !p) {
        return nil;
    }
    if (kind == PIM_NOTES) {        /* the latest first */
        [p insertObject:r atIndex:0];
    } else {
        [p addObject:r];
    }
    return getenv("ONE") && kind != PIM_NOTES && ![self save:kind] ? nil : n;
}
- (int)set:(int)kind record:(NanoRec *)r field:(int)n to:(NSString *)s
{
    if (fail("set") || fail("new")) {
        return fail("new") ? -1 : 0;
    }
    [[r->obj objectForKey:@"f"] replaceObjectAtIndex:n withObject:s];
    return !getenv("ONE") || kind == PIM_NOTES || [self save:kind];
}
- (BOOL)remove:(int)kind record:(NanoRec *)r
{
    if (fail("remove")) {
        return NO;
    }
    for (NSString *k in [NSArray arrayWithObjects:@"contacts", @"events",
                         @"notes", nil]) {
        [[d objectForKey:k] removeObjectIdenticalTo:r->obj];
    }
    for (NSDictionary *l in [d objectForKey:@"lists"]) {
        [[l objectForKey:@"items"] removeObjectIdenticalTo:r->obj];
    }
    return !getenv("ONE") || kind == PIM_NOTES || [self save:kind];
}
- (BOOL)refused:(int)kind
{
    return getenv("REFUSE") != NULL;
}
- (NSString *)copyOf:(int)kind record:(NanoRec *)r type:(NSString **)type
{
    return [r->field componentsJoinedByString:@"\n"];
}
- (BOOL)save:(int)kind
{
    BOOL ok = !fail("save") &&
        [[NSPropertyListSerialization dataWithPropertyList:d
             format:NSPropertyListXMLFormat_v1_0 options:0 error:NULL]
             writeToFile:file atomically:YES];

    if (ok && is("DIE", "save")) {
        _exit(9);
    }
    return ok;
}
@end

static int print(NSArray *out)
{
    [[NSFileHandle fileHandleWithStandardOutput] writeData:
        [NSPropertyListSerialization dataWithPropertyList:out
            format:NSPropertyListXMLFormat_v1_0 options:0 error:NULL]];
    return 0;
}

static int text_parts(NSString *file)
{
    NSMutableArray *out = [NSMutableArray array];

    for (NSArray *a in [NSArray arrayWithContentsOfFile:file]) {
        NSArray *p = nano_parts([a objectAtIndex:0], [a objectAtIndex:1],
                                [a objectAtIndex:2],
                                [[a objectAtIndex:3] intValue]);

        [out addObject:p ? p : [NSArray array]];
    }
    return print(out);
}

static int notes_html(NSString *file)
{
    NSMutableArray *out = [NSMutableArray array];

    for (NSArray *a in [NSArray arrayWithContentsOfFile:file]) {
        NSString *h = [a objectAtIndex:0], *t = [a count] > 1 ?
                      nano_html_change(h, [a objectAtIndex:1]) : nil;

        [out addObject:[NSArray arrayWithObjects:nano_html_text(h),
                        nano_html_new(nano_html_text(h)), t, nil]];
    }
    return print(out);
}

int main(int c, char **v)
{
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    NSString *dir = [NSString stringWithUTF8String:v[1]];

    if (!strcmp(v[1], "html")) {
        return notes_html([NSString stringWithUTF8String:v[2]]);
    }

    if (!strcmp(v[1], "parts")) {
        return text_parts([NSString stringWithUTF8String:v[2]]);
    }
    if (!strcmp(v[2], "due")) {
        printf("%d\n", nano_pim_due(dir, atoi(v[3])) != 0);
        return 0;
    }
    printf("%d\n", nano_pim_work(dir, [[[Fake alloc] initWithDir:dir]
                                       autorelease],
                                 (unsigned)strtoul(v[2], NULL, 0),
                                 atoi(v[3])) & ~4);
    [pool release];
    return 0;
}
