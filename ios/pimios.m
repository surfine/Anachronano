// SPDX-License-Identifier: MIT
/*
 * pimios.m -- iOS's contacts, calendar, reminders and notes, for pim.m.
 *
 * All of it goes through iOS's own components, the ones that its apps use:
 * they keep the databases right, tell the other apps, and a changed thing goes
 * on to iCloud and the like.  They are not linked: only the helper process
 * needs them, and only those of what is to be done.
 *
 * For reminders and notes iOS 5 has nothing public; what is used of EventKit
 * and Notes.framework is declared below.
 *
 * MRC, iOS 5.1 APIs.
 */
#include <dlfcn.h>
#import <AddressBook/AddressBook.h>
#import <EventKit/EventKit.h>
#import <CoreData/CoreData.h>
#import "notehtml.h"
#import "pimios.h"
#import "pimtext.h"
#import "watch.h"

#define FRAMEWORK(dir, n) \
    dlopen("/System/Library/" dir "/" n ".framework/" n, RTLD_LAZY)

@interface NSObject (NanoPimPrivate)
- (id)initWithOptions:(unsigned)o path:(NSString *)p;
- (id)defaultCalendarForNewTasks;
- (NSArray *)readWriteCalendarsForEntityType:(int)t;
- (NSArray *)remindersMatchingPredicate:(NSPredicate *)p;
- (NSPredicate *)predicateForRemindersWithTitle:(NSString *)t
                                      calendars:(NSArray *)c;
- (BOOL)saveReminder:(id)r commit:(BOOL)c error:(NSError **)e;
- (BOOL)removeReminder:(id)r commit:(BOOL)c error:(NSError **)e;
- (void)setCompleted:(BOOL)y;
- (BOOL)isCompleted;
- (NSDate *)completionDate;
- (NSString *)UUID;
- (void)setAllowedEntityTypes:(int)t;
- (id)initWithTestingFilePrefix:(NSString *)p atPath:(NSString *)a
                     inMigrator:(BOOL)m;
- (NSArray *)allVisibleNotes;
- (id)newlyAddedNote;
- (id)defaultStoreForNewNote;
- (void)deleteNote:(id)n;
- (BOOL)saveOutsideApp:(NSError **)e;
- (NSManagedObjectContext *)managedObjectContext;
- (void)setContent:(NSString *)html;
- (NSString *)content;
- (BOOL)isPlainText;
@end

static NSString *trim(NSString *s)
{
    return [s stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

/* ---- contacts ---------------------------------------------------------- */

ABAddressBookRef ABAddressBookCreateWithDatabaseDirectory(CFStringRef dir);

#define AB(X) \
    X(ABAddressBookCreate) X(ABAddressBookCreateWithDatabaseDirectory) \
    X(ABAddressBookSave) X(ABAddressBookRevert) \
    X(ABAddressBookAddRecord) X(ABAddressBookRemoveRecord) \
    X(ABAddressBookCopyArrayOfAllPeople) X(ABAddressBookCopyArrayOfAllSources) \
    X(ABPersonCreate) X(ABPersonGetSortOrdering) \
    X(ABPersonComparePeopleByName) \
    X(ABPersonCopyArrayOfAllLinkedPeople) \
    X(ABPersonCreateVCardRepresentationWithPeople) \
    X(ABRecordGetRecordID) X(ABRecordCopyValue) X(ABRecordSetValue) \
    X(ABRecordRemoveValue) X(ABRecordCopyCompositeName) \
    X(ABMultiValueCreateMutable) X(ABMultiValueCreateMutableCopy) \
    X(ABMultiValueGetCount) X(ABMultiValueCopyValueAtIndex) \
    X(ABMultiValueAddValueAndLabel) X(ABMultiValueReplaceValueAtIndex) \
    X(ABMultiValueRemoveValueAndLabelAtIndex)

static struct {
#define X(f) __typeof__(&f) f;
    AB(X)
#undef X
} ab;

enum { PREFIX, FIRST, MIDDLE, LAST, SUFFIX, COMPANY, PHONE, MAIL, ADDRESS, NOTE,
       PROPS };
static ABPropertyID prop[PROPS];
static CFStringRef mobile, home;
static NSString *(*address_text)(NSDictionary *a, BOOL country);
static BOOL last_first;             /* how iOS writes a name */

static NSString *value(ABRecordRef p, int n)
{
    NSString *s = [(id)ab.ABRecordCopyValue(p, prop[n]) autorelease];

    return [s isKindOfClass:[NSString class]] ? s : nil;
}

static NSString *composite(ABRecordRef p)
{
    NSString *s = [(id)ab.ABRecordCopyCompositeName(p) autorelease];

    return s ? s : @"";
}

static BOOL set_value(ABRecordRef p, int n, NSString *s)
{
    return [s length] ? ab.ABRecordSetValue(p, prop[n], (CFTypeRef)s, NULL) :
           value(p, n) ? ab.ABRecordRemoveValue(p, prop[n], NULL) : YES;
}

static BOOL ab_open(void)
{
    static const char *const names[PROPS] = {
        "kABPersonPrefixProperty", "kABPersonFirstNameProperty",
        "kABPersonMiddleNameProperty", "kABPersonLastNameProperty",
        "kABPersonSuffixProperty", "kABPersonOrganizationProperty",
        "kABPersonPhoneProperty", "kABPersonEmailProperty",
        "kABPersonAddressProperty", "kABPersonNoteProperty",
    };
    static int ok;
    void *h, *ui;
    CFStringRef *a, *b;
    ABRecordRef p;

    if (ok) {
        return ok > 0;
    }
    ok = -1;
    h = FRAMEWORK("Frameworks", "AddressBook");
    if (!h) {
        return NO;
    }
#define X(f) if (!(ab.f = (__typeof__(&f))dlsym(h, #f))) return NO;
    AB(X)
#undef X
    p = ab.ABPersonCreate();        /* before that the names have no values */
    for (int i = 0; i < PROPS; i++) {
        const ABPropertyID *v = dlsym(h, names[i]);

        if (!v) {
            return NO;
        }
        prop[i] = *v;
    }
    a = dlsym(h, "kABPersonPhoneMobileLabel");
    b = dlsym(h, "kABHomeLabel");
    if (!a || !b) {
        return NO;
    }
    mobile = *a;
    home = *b;
    ui = FRAMEWORK("Frameworks", "AddressBookUI");
    address_text = ui ? dlsym(ui, "ABCreateStringWithAddressDictionary") : NULL;
    /* ABPersonGetCompositeNameFormat() does not tell: ask for a name */
    set_value(p, FIRST, @"A");
    set_value(p, LAST, @"B");
    last_first = [composite(p) hasPrefix:@"B"];
    CFRelease(p);
    ok = 1;
    return YES;
}

/* the first one of several numbers or addresses */
static id first_of(ABRecordRef p, int n)
{
    ABMultiValueRef m = ab.ABRecordCopyValue(p, prop[n]);
    id v = m && ab.ABMultiValueGetCount(m) ?
           [(id)ab.ABMultiValueCopyValueAtIndex(m, 0) autorelease] : nil;

    if (m) {
        CFRelease(m);
    }
    return v;
}

/* that one: another value, gone (v nil), or new */
static BOOL set_first(ABRecordRef p, int n, id v)
{
    ABMultiValueRef m = ab.ABRecordCopyValue(p, prop[n]);
    BOOL there = m && ab.ABMultiValueGetCount(m), ok;
    ABMutableMultiValueRef c = m ? ab.ABMultiValueCreateMutableCopy(m) :
        ab.ABMultiValueCreateMutable(n == ADDRESS ?
            kABMultiDictionaryPropertyType : kABMultiStringPropertyType);

    if (!v) {
        ok = !there || ab.ABMultiValueRemoveValueAndLabelAtIndex(c, 0);
    } else if (there) {
        ok = ab.ABMultiValueReplaceValueAtIndex(c, v, 0);
    } else {
        ok = ab.ABMultiValueAddValueAndLabel(c, v, n == PHONE ? mobile : home,
                                             NULL);
    }
    ok = ok && (ab.ABMultiValueGetCount(c) ?
                ab.ABRecordSetValue(p, prop[n], c, NULL) :
                !m || ab.ABRecordRemoveValue(p, prop[n], NULL));
    if (m) {
        CFRelease(m);
    }
    CFRelease(c);
    return ok;
}

static NSArray *const address_parts(void)
{
    static NSArray *a;

    if (!a) {
        a = [[NSArray alloc] initWithObjects:@"Street", @"City", @"State",
             @"ZIP", @"Country", nil];
    }
    return a;
}

static NSString *address_of(NSDictionary *d)
{
    static NSCharacterSet *marks;   /* left to right, right to left */
    NSMutableArray *a = [NSMutableArray array];
    NSString *s;

    if (![d isKindOfClass:[NSDictionary class]]) {
        return @"";
    }
    if (!marks) {
        marks = [[NSCharacterSet characterSetWithCharactersInString:
                  @"\u200e\u200f\u202a\u202b\u202c\u202d\u202e"] retain];
    }
    if (address_text) {             /* the way it is written in its country */
        s = [address_text(d, [[d objectForKey:@"Country"] length] != 0)
             autorelease];
        if ([s length]) {
            return trim([[s componentsSeparatedByCharactersInSet:marks]
                         componentsJoinedByString:@""]);
        }
    }
    for (NSString *k in address_parts()) {
        s = [d objectForKey:k];
        if ([s length]) {
            [a addObject:s];
        }
    }
    return [a componentsJoinedByString:@"\n"];
}

static BOOL same_letters(NSString *a, NSString *b)
{
    NSCharacterSet *c = [NSCharacterSet whitespaceAndNewlineCharacterSet];

    return [[[a componentsSeparatedByCharactersInSet:c]
             componentsJoinedByString:@""] isEqualToString:
            [[b componentsSeparatedByCharactersInSet:c]
             componentsJoinedByString:@""]];
}

static NSString *name_of(ABRecordRef p)
{
    NSString *s = trim(composite(p));

    s = [s length] ? s : value(p, COMPANY);
    s = [s length] ? s : first_of(p, PHONE);
    s = [s length] ? s : first_of(p, MAIL);
    return s ? s : @"";
}

static BOOL set_name(ABRecordRef p, NSString *s)
{
    NSMutableArray *parts = [NSMutableArray array];
    NSString *was = trim(composite(p)), *a, *b;
    NSArray *to = nil;
    NSRange r;
    int filled = 0;

    s = trim(s);
    for (int i = PREFIX; i <= SUFFIX; i++) {
        a = value(p, i);
        [parts addObject:a ? a : @""];
        filled += [a length] != 0;
    }
    if ([was length] && [was isEqualToString:trim(value(p, COMPANY))]) {
        return set_value(p, COMPANY, s);
    }
    /* a second name can be new */
    if (filled > 1 || (filled && ![s rangeOfString:@" "].length)) {
        to = nano_parts(parts, was, s, FIRST - PREFIX);
    }
    for (int i = 0; i < (int)[to count]; i++) {
        if (![[to objectAtIndex:i] isEqualToString:[parts objectAtIndex:i]] &&
            !set_value(p, PREFIX + i, [to objectAtIndex:i])) {
            return NO;
        }
    }
    if (to && same_letters(composite(p), s)) {
        return YES;
    }
    /* all of it: two names, the way iOS writes them */
    r = [s rangeOfString:@" " options:last_first ? 0 : NSBackwardsSearch];
    a = r.length ? [s substringToIndex:r.location] : s;
    b = r.length ? trim([s substringFromIndex:r.location]) : @"";
    if (!r.length) {
        return set_value(p, PREFIX, nil) && set_value(p, MIDDLE, nil) &&
               set_value(p, SUFFIX, nil) && set_value(p, LAST, nil) &&
               set_value(p, FIRST, a);
    }
    return set_value(p, PREFIX, nil) && set_value(p, MIDDLE, nil) &&
           set_value(p, SUFFIX, nil) &&
           set_value(p, FIRST, last_first ? b : a) &&
           set_value(p, LAST, last_first ? a : b);
}

/* Another address altogether has its lines in another order: a house number
 * is no town, and a word no ZIP code. */
static BOOL likely(NSString *k, NSString *was, NSString *is)
{
    NSCharacterSet *c = [NSCharacterSet decimalDigitCharacterSet];
    BOOL had = [was rangeOfCharacterFromSet:c].length != 0,
         has = [is rangeOfCharacterFromSet:c].length != 0;

    return ![is length] || [k isEqualToString:@"Street"] || had == has ||
           (had && ![k isEqualToString:@"ZIP"]);
}

static BOOL set_address(ABRecordRef p, NSString *s)
{
    NSDictionary *d = first_of(p, ADDRESS);
    NSMutableDictionary *new = [NSMutableDictionary dictionaryWithDictionary:
                                d ? d : [NSDictionary dictionary]];
    NSMutableArray *parts = [NSMutableArray array];
    BOOL ok = YES;
    NSArray *to;

    s = trim(s);
    if (![s length]) {
        return set_first(p, ADDRESS, nil);
    }
    for (NSString *k in address_parts()) {
        [parts addObject:[d objectForKey:k] ? [d objectForKey:k] : @""];
    }
    to = d ? nano_parts(parts, address_of(d), s, 1) : nil;      /* the city */
    [new removeObjectsForKeys:address_parts()];
    for (NSUInteger i = 0; i < [to count]; i++) {
        NSString *k = [address_parts() objectAtIndex:i],
                 *v = [to objectAtIndex:i];

        ok = ok && likely(k, [parts objectAtIndex:i], v);
        if ([v length]) {
            [new setObject:v forKey:k];
        }
    }
    if (!to || !ok || !same_letters(address_of(new), s)) {
        [new removeObjectsForKeys:address_parts()];
        [new setObject:s forKey:@"Street"];
    }
    return set_first(p, ADDRESS, new);
}

static BOOL set_person(ABRecordRef p, int f, NSString *s)
{
    switch (f) {
    case 0:
        return set_name(p, s);
    case 1:
    case 2:
        s = trim(s);
        return set_first(p, f == 1 ? PHONE : MAIL, [s length] ? s : nil);
    case 3:
        return set_address(p, s);
    }
    return set_value(p, NOTE, s);
}

/* the account does not allow it */
static BOOL ab_never(CFErrorRef e)
{
    return e && !CFErrorGetCode(e) &&
           CFEqual(CFErrorGetDomain(e), CFSTR("ABAddressBookErrorDomain"));
}

static NSArray *people(ABAddressBookRef book)
{
    CFArrayRef a = ab.ABAddressBookCopyArrayOfAllPeople(book), src, l;
    NSMutableArray *out = [NSMutableArray array];
    NSMutableSet *had = [NSMutableSet set];
    CFMutableArrayRef m;
    BOOL several;

    if (!a) {
        return nil;
    }
    src = ab.ABAddressBookCopyArrayOfAllSources(book);
    several = src && CFArrayGetCount(src) > 1;
    if (src) {
        CFRelease(src);
    }
    m = CFArrayCreateMutableCopy(NULL, 0, a);
    CFArraySortValues(m, CFRangeMake(0, CFArrayGetCount(m)),
                      (CFComparatorFunction)ab.ABPersonComparePeopleByName,
                      (void *)(uintptr_t)ab.ABPersonGetSortOrdering());
    for (id q in (NSArray *)m) {
        NSNumber *n = [NSNumber numberWithInt:ab.ABRecordGetRecordID(q)];
        NSString *text;

        if ([had containsObject:n]) {
            continue;               /* the same one, from another account */
        }
        l = several ? ab.ABPersonCopyArrayOfAllLinkedPeople(q) : NULL;
        for (id x in (NSArray *)l) {
            [had addObject:[NSNumber numberWithInt:ab.ABRecordGetRecordID(x)]];
        }
        if (l) {
            CFRelease(l);
        }
        text = value(q, NOTE);
        [out addObject:[NanoRec rec:[n stringValue] fields:
            [NSArray arrayWithObjects:name_of(q),
                first_of(q, PHONE) ? first_of(q, PHONE) : @"",
                first_of(q, MAIL) ? first_of(q, MAIL) : @"",
                address_of(first_of(q, ADDRESS)), text ? text : @"", nil]
            obj:q]];
    }
    CFRelease(m);
    CFRelease(a);
    return out;
}

/* ---- calendar ---------------------------------------------------------- */

#define DAY         86400
#define REPEATS_MAX 40              /* of one event */
#define DAYS_MAX    14              /* of one that takes several */

static NSCalendar *gregorian(void)
{
    static NSCalendar *c;

    if (!c) {
        c = [[NSCalendar alloc] initWithCalendarIdentifier:NSGregorianCalendar];
    }
    return c;
}

static NSString *event_id(EKEvent *e)
{
    return [NSString stringWithFormat:@"%@/%.0f", [e eventIdentifier],
            [[e startDate] timeIntervalSince1970]];
}

/* one line for each day it takes */
static void event_lines(EKEvent *e, NSMutableArray *out)
{
    NSDate *day = [e startDate];
    NSString *title = trim([e title]);
    NSDateComponents *one = [[[NSDateComponents alloc] init] autorelease];

    for (int i = 0; i < DAYS_MAX && [out count] < PIM_EVENTS_MAX; i++) {
        NSDateComponents *c = [gregorian() components:NSYearCalendarUnit |
            NSMonthCalendarUnit | NSDayCalendarUnit | NSHourCalendarUnit |
            NSMinuteCalendarUnit fromDate:day];
        NSString *time = [e isAllDay] || i ? @"-" : [NSString stringWithFormat:
            @"%02d:%02d", (int)[c hour], (int)[c minute]];

        [out addObject:[NanoRec rec:[NSString stringWithFormat:@"%@/%d",
                                     event_id(e), i]
            fields:[NSArray arrayWithObjects:[NSString stringWithFormat:
                @"%04d-%02d-%02d", (int)[c year], (int)[c month], (int)[c day]],
                time, [title length] ? title : @"?", nil] obj:e]];
        [c setHour:0];
        [c setMinute:0];
        [one setDay:1];
        day = [gregorian() dateByAddingComponents:one
                           toDate:[gregorian() dateFromComponents:c] options:0];
        if ([day compare:[e endDate]] != NSOrderedAscending) {
            break;
        }
    }
}

/* 0: that is none */
static int date_of(NSString *day, NSString *time, NSDate **date, NSDate **next)
{
    NSDateComponents *c = [[[NSDateComponents alloc] init] autorelease],
                     *one = [[[NSDateComponents alloc] init] autorelease];
    int y, m, d, hour = 0, min = 0, n;

    if (sscanf([day UTF8String], "%d-%d-%d", &y, &m, &d) != 3) {
        return 0;
    }
    n = sscanf([time UTF8String], "%d:%d", &hour, &min) == 2 ? 2 : 1;
    [c setYear:y];
    [c setMonth:m];
    [c setDay:d];
    [c setHour:n == 2 ? hour : 0];
    [c setMinute:n == 2 ? min : 0];
    *date = [gregorian() dateFromComponents:c];
    [one setDay:1];
    *next = [gregorian() dateByAddingComponents:one toDate:*date options:0];
    return *date && *next ? n : 0;      /* 1: no time, 2: with it */
}

static NSArray *events_of(EKEventStore *store, NSString *day)
{
    NSMutableArray *out = [NSMutableArray array];
    NSDate *from, *to;

    if (date_of(day, @"-", &from, &to)) {
        for (EKEvent *e in [store eventsMatchingPredicate:[store
                 predicateForEventsWithStartDate:from endDate:to
                 calendars:nil]]) {
            if ([e eventIdentifier]) {
                event_lines(e, out);
            }
        }
    }
    return out;
}

/* what comes first, then what was last */
static NSArray *events(EKEventStore *store)
{
    static const int from[] = { 0, 90, 365, -90, -365 },
                     to[] = { 90, 365, 730, 0, -90 };
    NSMutableArray *out = [NSMutableArray array];
    NSCountedSet *had = [NSCountedSet set];
    NSDateComponents *c = [gregorian() components:NSYearCalendarUnit |
        NSMonthCalendarUnit | NSDayCalendarUnit fromDate:[NSDate date]];
    NSDate *today = [gregorian() dateFromComponents:c];

    for (int i = 0; i < 5 && [out count] < PIM_EVENTS_MAX; i++) {
        NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
        NSArray *a = [store eventsMatchingPredicate:[store
            predicateForEventsWithStartDate:
                [today dateByAddingTimeInterval:from[i] * (double)DAY]
            endDate:[today dateByAddingTimeInterval:to[i] * (double)DAY]
            calendars:nil]];

        a = [a sortedArrayUsingSelector:@selector(compareStartDateWithEvent:)];
        if (from[i] < 0) {
            a = [[a reverseObjectEnumerator] allObjects];
        }
        for (EKEvent *e in a) {
            NSString *one = event_id(e), *all = [e eventIdentifier];

            if ([out count] >= PIM_EVENTS_MAX) {
                break;
            }
            if (!all || [had containsObject:one] ||
                [had countForObject:all] >= REPEATS_MAX) {
                continue;
            }
            [had addObject:one];
            [had addObject:all];
            event_lines(e, out);
        }
        [pool release];
    }
    [out sortUsingComparator:^NSComparisonResult(id x, id y) {
        NSArray *p = ((NanoRec *)x)->field, *q = ((NanoRec *)y)->field;
        NSComparisonResult r = [[p objectAtIndex:0]
                                compare:[q objectAtIndex:0]];

        return r ? r : [[p objectAtIndex:1] compare:[q objectAtIndex:1]];
    }];
    return out;
}

/* EventKit's no is for good, but for "internal failure" */
static BOOL ek_never(NSError *e)
{
    return [[e domain] isEqualToString:@"EKErrorDomain"] && [e code] != 5;
}

static NSString *event_add(EKEventStore *store, NSArray *f, BOOL *never)
{
    EKEvent *e = [NSClassFromString(@"EKEvent") eventWithEventStore:store];
    NSDate *start, *next;
    NSError *err = nil;
    int n = date_of([f objectAtIndex:0], [f objectAtIndex:1], &start, &next);

    if (!n) {
        return nil;
    }
    [e setTitle:[f objectAtIndex:2]];
    [e setAllDay:n == 1];
    [e setStartDate:start];             /* a day may have 23 hours */
    [e setEndDate:n == 1 ? [next dateByAddingTimeInterval:-1] :
                           [start dateByAddingTimeInterval:3600]];
    [e setCalendar:[store defaultCalendarForNewEvents]];
    if (![e calendar] ||
        ![store saveEvent:e span:EKSpanThisEvent commit:YES error:&err]) {
        NSLog(@"pim: event: %@", err);
        *never = ![e calendar] || ek_never(err);
        return nil;
    }
    return [event_id(e) stringByAppendingString:@"/0"];
}

/* ---- reminders --------------------------------------------------------- */

#define TASKS       1               /* EventKit: the kind of a calendar */
#define TASKS_MASK  2

static NSArray *task_lists(EKEventStore *store)
{
    EKCalendar *first = [(id)store defaultCalendarForNewTasks];
    NSMutableArray *a = [NSMutableArray array];

    if (first) {
        [a addObject:first];
    }
    for (EKCalendar *c in [(id)store readWriteCalendarsForEntityType:TASKS]) {
        if (![[c calendarIdentifier] isEqualToString:
              [first calendarIdentifier]]) {
            [a addObject:c];
        }
    }
    return a;
}

static EKCalendar *task_list(EKEventStore *store, NSString *lid)
{
    for (EKCalendar *c in task_lists(store)) {
        if ([[c calendarIdentifier] isEqualToString:lid]) {
            return c;
        }
    }
    return nil;
}

/* what is to be done, then what was done last */
static NSArray *tasks(EKEventStore *store, NSString *lid)
{
    EKCalendar *c = task_list(store, lid);
    NSMutableArray *a, *out = [NSMutableArray array];
    NSDate *old = [NSDate distantPast];

    if (!c) {
        return nil;
    }
    a = [[[(id)store remindersMatchingPredicate:[(id)store
             predicateForRemindersWithTitle:nil
             calendars:[NSArray arrayWithObject:c]]] mutableCopy] autorelease];
    [a sortUsingComparator:^NSComparisonResult(id x, id y) {
        BOOL p = [x isCompleted], q = [y isCompleted];
        NSDate *s, *t;

        if (p != q) {
            return p ? NSOrderedDescending : NSOrderedAscending;
        }
        s = p ? [y completionDate] : [x creationDate];
        t = p ? [x completionDate] : [y creationDate];
        return [s ? s : old compare:t ? t : old];
    }];
    for (id r in a) {
        NSString *title = trim([r title]);

        [out addObject:[NanoRec rec:[r UUID] fields:[NSArray arrayWithObjects:
            [r isCompleted] ? @"1" : @"0", [title length] ? title : @"?", nil]
            obj:r]];
    }
    return out;
}

/* ---- notes ------------------------------------------------------------- */

static NSArray *all_notes(id context)
{
    NSMutableArray *out = [NSMutableArray array];

    for (NSManagedObject *n in [context allVisibleNotes]) {
        NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
        NSString *t = [n content] ? [n content] : @"";

        [out addObject:[NanoRec rec:[[[n objectID] URIRepresentation]
            absoluteString] fields:[NSArray arrayWithObject:[n isPlainText] ?
            t : nano_html_text(t)] obj:n]];
        [pool release];
    }
    return out;
}

static BOOL has_cjk(NSString *s)
{
    for (NSUInteger i = 0; i < [s length]; i++) {
        unichar c = [s characterAtIndex:i];

        if ((c >= 0x2e80 && c < 0xd7b0) || (c >= 0xf900 && c < 0xfb00) ||
            (c >= 0xff00 && c < 0xfff0)) {
            return YES;
        }
    }
    return NO;
}

/* as iOS's app does it: the title is the first line, the summary the rest */
static int note_set(NSManagedObject *n, NSString *text)
{
    NSString *was = [n content] ? [n content] : @"", *all = trim(text),
             *html = [n isPlainText] ? text : nano_html_change(was, text);
    NSUInteger end = [all rangeOfString:@"\n"].location;

    if (!html) {
        return -1;
    }
    [n setContent:html];
    [n setValue:end == NSNotFound ? all : trim([all substringToIndex:end])
         forKey:@"title"];
    [n setValue:end == NSNotFound ? nil : trim([all substringFromIndex:end])
         forKey:@"summary"];
    [n setValue:[NSNumber numberWithBool:has_cjk(text)] forKey:@"containsCJK"];
    [n setValue:[NSDate date] forKey:@"modificationDate"];
    return 1;
}

/* ---- all of it --------------------------------------------------------- */

@implementation NanoPimIOS

- (id)initWithBase:(NSString *)dir
{
    if ((self = [super init])) {
        base = [dir copy];
    }
    return self;
}

- (void)dealloc
{
    if (book) {
        CFRelease(book);
    }
    [store release];
    [notes release];
    [base release];
    [super dealloc];
}

- (NSString *)folder:(NSString *)name
{
    NSString *d = [[base stringByAppendingPathComponent:name]
                   stringByAppendingString:@"/"];

    [[NSFileManager defaultManager] createDirectoryAtPath:d
        withIntermediateDirectories:YES attributes:nil error:NULL];
    return d;
}

- (BOOL)open:(int)kind
{
    switch (kind) {
    case PIM_CONTACTS:
        if (!book && ab_open()) {
            book = base ? (void *)ab.ABAddressBookCreateWithDatabaseDirectory(
                       (CFStringRef)[self folder:@"AddressBook"]) :
                   (void *)ab.ABAddressBookCreate();
        }
        return book != NULL;
    case PIM_EVENTS:
    case PIM_TASKS:
        if (!store && FRAMEWORK("Frameworks", "EventKit")) {
            store = [NSClassFromString(@"EKEventStore") alloc];
            store = base ? [store initWithOptions:0
                                  path:[self folder:@"Calendar"]] :
                    [store init];
        }
        return store != nil;
    }
    if (!notes && FRAMEWORK("PrivateFrameworks", "Notes")) {
        notes = [NSClassFromString(@"NoteContext") alloc];
        notes = base ? [notes initWithTestingFilePrefix:@"notes"
                          atPath:[self folder:@"Notes"] inMigrator:NO] :
                [notes init];
    }
    return notes != nil;
}

- (NSArray *)lists
{
    NSMutableArray *a = [NSMutableArray array];

    for (EKCalendar *c in task_lists(store)) {
        [a addObject:[NSArray arrayWithObjects:[c calendarIdentifier],
                      [c title] ? [c title] : @"", nil]];
    }
    return a;
}

- (NSString *)addList:(NSString *)title
{
    EKCalendar *c = [NSClassFromString(@"EKCalendar")
                     calendarWithEventStore:store];
    NSError *e = nil;

    never = NO;
    [(id)c setAllowedEntityTypes:TASKS_MASK];
    [c setTitle:title];
    [c setSource:[[store defaultCalendarForNewTasks] source]];
    if (![store saveCalendar:c commit:YES error:&e]) {
        NSLog(@"pim: list: %@", e);
        never = ek_never(e);
        return nil;
    }
    return [c calendarIdentifier];
}

- (NSArray *)records:(int)kind list:(NSString *)list
{
    return kind == PIM_CONTACTS ? people(book) :
           kind == PIM_EVENTS ? list ? events_of(store, list) :
                                       events(store) :
           kind == PIM_TASKS ? tasks(store, list) : all_notes(notes);
}

- (NSString *)add:(int)kind list:(NSString *)list fields:(NSArray *)f
{
    NSError *e = nil;

    never = NO;
    if (kind == PIM_CONTACTS) {
        ABRecordRef p = ab.ABPersonCreate();
        CFErrorRef err = NULL;
        BOOL ok = YES;
        int n;

        for (int i = 0; i < 5; i++) {
            NSString *s = [f objectAtIndex:i];

            ok = ok && (![s length] || set_person(p, i, s));
        }
        ok = ok && ab.ABAddressBookAddRecord(book, p, &err) &&
             ab.ABAddressBookSave(book, &err);
        never = !ok && ab_never(err);
        n = ab.ABRecordGetRecordID(p);
        CFRelease(p);
        return ok ? [NSString stringWithFormat:@"%d", n] : nil;
    }
    if (kind == PIM_EVENTS) {
        return event_add(store, f, &never);
    }
    if (kind == PIM_TASKS) {
        id r = [NSClassFromString(@"EKReminder")
                reminderWithEventStore:store];

        [r setCalendar:task_list(store, list)];
        [r setTitle:[f objectAtIndex:1]];
        if ([[f objectAtIndex:0] isEqualToString:@"1"]) {
            [r setCompleted:YES];
        }
        if (![r calendar] || ![store saveReminder:r commit:YES error:&e]) {
            NSLog(@"pim: reminder: %@", e);
            never = ![r calendar] || ek_never(e);
            return nil;
        }
        return [r UUID];
    }
    NSManagedObject *n = [notes newlyAddedNote];

    [n setValue:[notes defaultStoreForNewNote] forKey:@"store"];
    [n setValue:[NSDate date] forKey:@"creationDate"];
    note_set(n, [f objectAtIndex:0]);
    if (![self save:kind]) {
        return nil;
    }
    return [[[n objectID] URIRepresentation] absoluteString];
}

- (int)set:(int)kind record:(NanoRec *)r field:(int)n to:(NSString *)s
{
    NSError *e = nil;

    never = NO;
    if (kind == PIM_CONTACTS) {
        return set_person(r->obj, n, s);
    }
    if (kind == PIM_NOTES) {
        return note_set(r->obj, s);
    }
    if (kind == PIM_TASKS) {
        if (n) {
            [r->obj setTitle:s];
        } else {
            [r->obj setCompleted:[s isEqualToString:@"1"]];
        }
        if (![store saveReminder:r->obj commit:YES error:&e]) {
            NSLog(@"pim: reminder: %@", e);
            never = ek_never(e);
            return NO;
        }
        return YES;
    }
    never = YES;                    /* the nano's app cannot change an event */
    return NO;
}

- (BOOL)remove:(int)kind record:(NanoRec *)r
{
    CFErrorRef err = NULL;
    NSError *e = nil;
    BOOL ok = YES;

    never = NO;
    switch (kind) {
    case PIM_CONTACTS:
        ok = ab.ABAddressBookRemoveRecord(book, r->obj, &err);
        never = !ok && ab_never(err);
        return ok;
    case PIM_EVENTS:
        ok = [store removeEvent:r->obj span:EKSpanThisEvent commit:YES
                          error:&e];
        break;
    case PIM_TASKS:
        ok = [store removeReminder:r->obj commit:YES error:&e];
        break;
    default:
        [notes deleteNote:r->obj];
    }
    if (!ok) {
        NSLog(@"pim: remove: %@", e);
        never = ek_never(e);
    }
    return ok;
}

- (NSString *)copyOf:(int)kind record:(NanoRec *)r type:(NSString **)type
{
    if (kind == PIM_CONTACTS) {
        NSData *d = [(id)ab.ABPersonCreateVCardRepresentationWithPeople(
            (CFArrayRef)[NSArray arrayWithObject:r->obj]) autorelease];

        *type = @"vcf";
        return [[[NSString alloc] initWithData:d
                    encoding:NSUTF8StringEncoding] autorelease];
    }
    if (kind == PIM_NOTES) {
        *type = @"html";
        return [r->obj content];
    }
    if (kind == PIM_EVENTS) {
        EKEvent *e = r->obj;

        return [NSString stringWithFormat:@"%@\n%@ - %@\n%@\n%@\n%@\n",
                [e title], [e startDate], [e endDate], [[e calendar] title],
                [e location] ? [e location] : @"", [e notes] ? [e notes] : @""];
    }
    return [NSString stringWithFormat:@"%@\n%@\n%@\n", [r->obj title],
            [(EKCalendar *)[r->obj calendar] title],
            [r->obj notes] ? [r->obj notes] : @""];
}

- (BOOL)save:(int)kind
{
    CFErrorRef err = NULL;
    NSError *e = nil;
    BOOL ok = YES;

    never = NO;
    if (kind == PIM_CONTACTS) {
        ok = ab.ABAddressBookSave(book, &err);
        never = !ok && ab_never(err);
    } else if (kind == PIM_NOTES) {
        /* A note that is open in iOS's app stays as it was, and would come
         * back with the next letter that is typed there. */
        if (!base) {
            nano_app_end("MobileNotes");
        }
        ok = [notes saveOutsideApp:&e];
        if (!base) {
            nano_app_end("MobileNotes");    /* opened just now */
        }
    }
    if (!ok) {
        NSLog(@"pim: save %d: %@", kind, err ? (id)err : e);
    }
    return ok;                      /* EventKit has it already */
}

- (void)undo:(int)kind
{
    if (kind == PIM_CONTACTS) {
        ab.ABAddressBookRevert(book);
    } else if (kind == PIM_NOTES) {
        [[notes managedObjectContext] rollback];
    } else {
        [store reset];
    }
}

- (BOOL)refused:(int)kind
{
    return never;
}

@end
