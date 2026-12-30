/* Modern host adapter. Keep the existing nano text format, merge rules and
 * change journal. Never request privacy permissions from the poller. */
#ifndef NANO_PIM_HOST_TEST
#import "modern_pim.h"
#import "nano_media_path.h"
#import "../NanoExtras.h"
#endif
#import "pim.h"
#import <Contacts/Contacts.h>
#import <EventKit/EventKit.h>

static BOOL authorized(int k)
{
    if (k == PIM_NOTES) return YES;
    if (k == PIM_CONTACTS) {
        CNAuthorizationStatus s = [CNContactStore authorizationStatusForEntityType:CNEntityTypeContacts];
        return s == CNAuthorizationStatusAuthorized || s == CNAuthorizationStatusLimited;
    }
    EKEntityType t = k == PIM_EVENTS ? EKEntityTypeEvent : EKEntityTypeReminder;
    EKAuthorizationStatus status = [EKEventStore authorizationStatusForEntityType:t];
    // EKTypes.h aliases Authorized to FullAccess, excluding write-only access.
    return status == EKAuthorizationStatusAuthorized;
}

static NSDateFormatter *format(NSString *pattern)
{
    NSDateFormatter *f = [[[NSDateFormatter alloc] init] autorelease];
    f.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    f.calendar = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian];
    f.dateFormat = pattern;
    return f;
}

@interface ModernPim : NSObject <NanoPim> {
@public
    unsigned enabled;
    NSString *folder;
    CNContactStore *contacts;
    EKEventStore *events;
    BOOL refused;
}
@end

@implementation ModernPim
- (void)dealloc
{
    [folder release]; [contacts release]; [events release];
    [super dealloc];
}

- (BOOL)open:(int)k
{
    if (!(enabled & (1u<<k)) || !authorized(k)) return NO;
    if (k == PIM_NOTES)
        return [[NSFileManager defaultManager] createDirectoryAtPath:folder
            withIntermediateDirectories:YES attributes:nil error:NULL];
    if (k == PIM_CONTACTS) {
        if (!contacts) contacts = [[CNContactStore alloc] init];
        return contacts != nil;
    }
    if (!events) events = [[EKEventStore alloc] init];
    return events != nil;
}

- (NSArray *)lists
{
    EKCalendar *first = events.defaultCalendarForNewReminders;
    NSMutableArray *a = [NSMutableArray array];
    for (EKCalendar *c in [events calendarsForEntityType:EKEntityTypeReminder]) {
        if (!c.allowsContentModifications || !c.calendarIdentifier || !c.title) continue;
        [a insertObject:@[c.calendarIdentifier,c.title] atIndex:
            [c.calendarIdentifier isEqual:first.calendarIdentifier] ? 0 : a.count];
    }
    return a;
}

- (NSString *)addList:(NSString *)title
{
    EKCalendar *c = [EKCalendar calendarForEntityType:EKEntityTypeReminder eventStore:events];
    EKSource *source = events.defaultCalendarForNewReminders.source;
    if (!source) return nil;
    c.source = source;
    c.title = title;
    return [events saveCalendar:c commit:YES error:NULL] ? c.calendarIdentifier : nil;
}

- (NSArray *)records:(int)k list:(NSString *)list
{
    NSMutableArray *a = [NSMutableArray array];
    if (k == PIM_NOTES) {
        NSFileManager *fm = NSFileManager.defaultManager;
        NSArray *names = [fm contentsOfDirectoryAtPath:folder error:NULL];
        if (!names) return nil;
        for (NSString *n in names) {
            if ([n hasPrefix:@"."] || ![n.pathExtension.lowercaseString isEqual:@"txt"]) continue;
            NSString *p = [folder stringByAppendingPathComponent:n];
            NSDictionary *attr = [fm attributesOfItemAtPath:p error:NULL];
            if (![attr.fileType isEqual:NSFileTypeRegular] || attr.fileSize > 1024*1024) continue;
            NSString *s = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:NULL];
            if (s) [a addObject:[NanoRec rec:n fields:@[s] obj:attr.fileModificationDate]];
        }
        [a sortUsingComparator:^NSComparisonResult(NanoRec *x, NanoRec *y) {
            return [y->obj compare:x->obj];
        }];
    } else if (k == PIM_CONTACTS) {
        NSArray *keys = @[[CNContactFormatter descriptorForRequiredKeysForStyle:CNContactFormatterStyleFullName],
                           CNContactPhoneNumbersKey, CNContactEmailAddressesKey, CNContactPostalAddressesKey];
        CNContactFetchRequest *req = [[[CNContactFetchRequest alloc] initWithKeysToFetch:keys] autorelease];
        req.sortOrder = CNContactSortOrderUserDefault;
        BOOL ok = [contacts enumerateContactsWithFetchRequest:req error:NULL usingBlock:
            ^(CNContact *c, BOOL *stop) {
                NSString *name = [CNContactFormatter stringFromContact:c style:CNContactFormatterStyleFullName];
                CNPostalAddress *address = c.postalAddresses.firstObject.value;
                NSString *where = address ? [CNPostalAddressFormatter stringFromPostalAddress:address
                    style:CNPostalAddressFormatterStyleMailingAddress] : @"";
                // CNContactNoteKey requires a separate entitlement. Never request it.
                [a addObject:[NanoRec rec:c.identifier fields:@[name ?: @"?",
                    c.phoneNumbers.firstObject.value.stringValue ?: @"",
                    c.emailAddresses.firstObject.value ?: @"", where ?: @"", @""] obj:c]];
            }];
        if (!ok) return nil;
    } else if (k == PIM_TASKS) {
        EKCalendar *c = [events calendarWithIdentifier:list];
        if (!c || !(c.allowedEntityTypes & EKEntityMaskReminder)) return nil;
        NSCondition *lock = [[[NSCondition alloc] init] autorelease];
        NSMutableArray *result = [NSMutableArray array];
        id token = [events fetchRemindersMatchingPredicate:[events predicateForRemindersInCalendars:@[c]]
            completion:^(NSArray *found) {
                [lock lock];
                [result addObject:found ?: NSNull.null];
                [lock signal];
                [lock unlock];
            }];
        NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:8];
        [lock lock];
        while (!result.count && [lock waitUntilDate:limit]) {}
        id rows = result.firstObject;
        [lock unlock];
        if (!rows || rows == NSNull.null) {
            if (!rows && token) [events cancelFetchRequest:token];
            return nil;
        }
        for (EKReminder *r in rows) {
            if (!r.calendarItemIdentifier) continue;
            [a addObject:[NanoRec rec:r.calendarItemIdentifier
                fields:@[r.completed ? @"1" : @"0", r.title ?: @"?"] obj:r]];
        }
        [a sortUsingComparator:^NSComparisonResult(NanoRec *x, NanoRec *y) {
            return [x->field[0] compare:y->field[0]];
        }];
    } else {
        NSCalendar *cal = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian];
        NSDateFormatter *day = format(@"yyyy-MM-dd"), *hm = format(@"HH:mm");
        NSDate *now = [cal startOfDayForDate:[NSDate date]];
        NSDate *start = list ? [day dateFromString:list] :
            [cal dateByAddingUnit:NSCalendarUnitYear value:-1 toDate:now options:0];
        if (!start) return nil;
        NSDate *end = list ? [cal dateByAddingUnit:NSCalendarUnitDay value:1 toDate:start options:0] :
            [cal dateByAddingUnit:NSCalendarUnitYear value:2 toDate:now options:0];
        NSArray *items = [events eventsMatchingPredicate:[events
            predicateForEventsWithStartDate:start endDate:end calendars:nil]];
        if (!items) return nil;
        items = [items sortedArrayUsingComparator:^NSComparisonResult(EKEvent *x, EKEvent *y) {
            BOOL pastX = [x.endDate compare:now] == NSOrderedAscending;
            BOOL pastY = [y.endDate compare:now] == NSOrderedAscending;
            if (pastX != pastY) return pastX ? NSOrderedDescending : NSOrderedAscending;
            return pastX ? [y.startDate compare:x.startDate] : [x.startDate compare:y.startDate];
        }];
        for (EKEvent *e in items) {
            if (!e.eventIdentifier || !e.startDate) continue;
            NSString *rid = [NSString stringWithFormat:@"%@/%.0f", e.eventIdentifier,
                                                      e.startDate.timeIntervalSince1970];
            [a addObject:[NanoRec rec:rid fields:@[[day stringFromDate:e.startDate],
                e.allDay ? @"-" : [hm stringFromDate:e.startDate], e.title ?: @"?"] obj:e]];
            if (a.count == PIM_EVENTS_MAX) break;
        }
    }
    return a;
}

static BOOL setContact(CNMutableContact *c, int n, NSString *s)
{
    if (n == 0) {
        if (!c.familyName.length && !c.middleName.length) c.givenName = s;
        else if (!c.givenName.length && !c.middleName.length) c.familyName = s;
        else return NO; // never flatten a structured name
        return YES;
    }
    if (n != 1 && n != 2) return NO;
    NSMutableArray *values = [NSMutableArray arrayWithArray:n == 1 ? (NSArray *)c.phoneNumbers : (NSArray *)c.emailAddresses];
    id value = n == 1 ? [CNPhoneNumber phoneNumberWithStringValue:s] : (id)s;
    if (values.count) {
        if (!s.length) [values removeObjectAtIndex:0];
        else values[0] = [values[0] labeledValueBySettingValue:value];
    } else if (s.length) {
        [values addObject:[CNLabeledValue labeledValueWithLabel:CNLabelHome value:value]];
    }
    if (n == 1) c.phoneNumbers = values;
    else c.emailAddresses = values;
    return YES;
}

- (NSString *)add:(int)k list:(NSString *)list fields:(NSArray *)f
{
    refused = NO;
    if (!(enabled & (1u<<k)) || !authorized(k)) return nil;
    if (k == PIM_NOTES) {
        NSString *n = [NSUUID.UUID.UUIDString stringByAppendingPathExtension:@"txt"];
        NSString *p = [folder stringByAppendingPathComponent:n];
        return [f[0] writeToFile:p atomically:YES encoding:NSUTF8StringEncoding error:NULL] ? n : nil;
    }
    if (k == PIM_CONTACTS) {
        CNMutableContact *c = [[[CNMutableContact alloc] init] autorelease];
        for (int n=0; n<5; n++) {
            if ([f[n] length] && !setContact(c,n,f[n])) { refused = YES; return nil; }
        }
        CNSaveRequest *req = [[[CNSaveRequest alloc] init] autorelease];
        [req addContact:c toContainerWithIdentifier:nil];
        return [contacts executeSaveRequest:req error:NULL] ? c.identifier : nil;
    }
    if (k == PIM_TASKS) {
        EKCalendar *c = [events calendarWithIdentifier:list];
        if (!c.allowsContentModifications || !(c.allowedEntityTypes & EKEntityMaskReminder)) return nil;
        EKReminder *r = [EKReminder reminderWithEventStore:events];
        r.calendar = c;
        r.title = f[1];
        r.completed = [f[0] isEqual:@"1"];
        return [events saveReminder:r commit:YES error:NULL] ? r.calendarItemIdentifier : nil;
    }
    EKEvent *e = [EKEvent eventWithEventStore:events];
    e.calendar = events.defaultCalendarForNewEvents;
    if (!e.calendar) return nil;
    e.allDay = [f[1] isEqual:@"-"];
    e.title = f[2];
    NSString *when = [NSString stringWithFormat:@"%@ %@", f[0], e.allDay ? @"00:00" : f[1]];
    NSDate *start = [format(@"yyyy-MM-dd HH:mm") dateFromString:when];
    if (!start) return nil;
    e.startDate = start;
    e.endDate = e.allDay ? [[NSCalendar currentCalendar] dateByAddingUnit:NSCalendarUnitDay
        value:1 toDate:start options:0] : [start dateByAddingTimeInterval:3600];
    if (![events saveEvent:e span:EKSpanThisEvent commit:YES error:NULL]) return nil;
    return [NSString stringWithFormat:@"%@/%.0f", e.eventIdentifier,e.startDate.timeIntervalSince1970];
}

- (int)set:(int)k record:(NanoRec *)r field:(int)n to:(NSString *)s
{
    refused = NO;
    if (!(enabled & (1u<<k)) || !authorized(k)) return NO;
    if (k == PIM_NOTES) {
        NSString *p = [folder stringByAppendingPathComponent:r->rid];
        NSString *cur = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:NULL];
        return [cur isEqual:r->field[0]] && [s writeToFile:p atomically:YES
            encoding:NSUTF8StringEncoding error:NULL];
    }
    if (k == PIM_CONTACTS) {
        CNMutableContact *c = [[r->obj mutableCopy] autorelease];
        if (!setContact(c,n,s)) { refused = YES; return NO; }
        CNSaveRequest *req = [[[CNSaveRequest alloc] init] autorelease];
        [req updateContact:c];
        if (![contacts executeSaveRequest:req error:NULL]) return NO;
        [r->obj release]; r->obj = [c retain];
        return YES;
    }
    if (k == PIM_TASKS) {
        EKReminder *item = r->obj;
        if (!item.calendar.allowsContentModifications) return NO;
        if (n == 0) item.completed = [s isEqual:@"1"];
        else item.title = s;
        return [events saveReminder:item commit:YES error:NULL];
    }
    refused = YES;
    return NO;
}

- (BOOL)remove:(int)k record:(NanoRec *)r
{
    refused = NO;
    if (!(enabled & (1u<<k)) || !authorized(k)) return NO;
    if (k == PIM_NOTES) {
        NSString *p = [folder stringByAppendingPathComponent:r->rid];
        NSString *cur = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:NULL];
        return [cur isEqual:r->field[0]] && [NSFileManager.defaultManager removeItemAtPath:p error:NULL];
    }
    if (k == PIM_EVENTS && [(EKEvent *)r->obj calendar].allowsContentModifications &&
        ![(EKEvent *)r->obj hasAttendees])
        return [events removeEvent:r->obj span:EKSpanThisEvent commit:YES error:NULL];
    if (k == PIM_TASKS && [(EKReminder *)r->obj calendar].allowsContentModifications)
        return [events removeReminder:r->obj commit:YES error:NULL];
    refused = YES;
    return NO;
}

- (NSString *)copyOf:(int)kind record:(NanoRec *)r type:(NSString **)type
{
    *type = @"txt";
    return [r->field componentsJoinedByString:@"\n"];
}
- (BOOL)save:(int)kind { return YES; }
- (void)undo:(int)kind { [events reset]; }
- (BOOL)refused:(int)kind { return refused; }
@end

#ifndef NANO_PIM_HOST_TEST
static NSString *const Pref = @"NanoSyncPersonal";
static BOOL working;
static NSTimeInterval nextPoll;
static int lastResult;

static unsigned selected(void)
{
    return (unsigned)[NSUserDefaults.standardUserDefaults integerForKey:Pref] & 15;
}

void nano_modern_pim_tick(void)
{
    // Called on the main thread. pim.m has one process-wide merge context.
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (working || now < nextPoll || !UIApplication.sharedApplication.protectedDataAvailable)
        return;
    nextPoll = now + 5;
    unsigned mask = selected();
    if (!mask) return;
    NSString *docs = nano_documents_dir();
    BOOL isExternal = NO;
    NSString *media = nano_resolve_media_dir(NO, &isExternal);
    // Never route personal data to an external media-dir.txt destination.
    if (!media || isExternal) {
        lastResult = 2;
        return;
    }
    working = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0), ^{
        @autoreleasepool {
            ModernPim *p = [[[ModernPim alloc] init] autorelease];
            p->enabled = mask & selected();
            p->folder = [[docs stringByAppendingPathComponent:@"Nano Notes"] copy];
            int result = 2;
            @try {
                if (p->enabled) result = nano_pim_work(media,p,p->enabled,NO);
            } @catch (NSException *exception) {
                // Never log the host records or the framework's error details.
                result = 2;
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                lastResult = result;
                working = NO;
                if (result & 16) nextPoll = 0;
            });
        }
    });
}

static void toggle(int k, BOOL on)
{
    unsigned bit = 1u<<k;
    unsigned mask = on ? selected() | bit : selected() & ~bit;
    [NSUserDefaults.standardUserDefaults setInteger:mask forKey:Pref];
    nextPoll = 0;
    nano_modern_pim_tick();
}

// Use selector checks so the iOS 15 app does not import the compiler's weak
// availability helper. Both methods are public in EventKit starting in iOS 17.
@protocol ModernCalendarAccess
- (void)requestFullAccessToEventsWithCompletion:(void (^)(BOOL,NSError *))completion;
- (void)requestFullAccessToRemindersWithCompletion:(void (^)(BOOL,NSError *))completion;
@end

static void request(UIViewController *vc, int k)
{
    if (authorized(k)) { toggle(k,YES); return; }
    // Retain the privacy-request store until its callback completes under MRC.
    id store = k == PIM_CONTACTS ? (id)[[CNContactStore alloc] init] :
                                  (id)[[EKEventStore alloc] init];
    void (^done)(BOOL,NSError *) = ^(BOOL granted, NSError *err) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [store release];
            if (granted && authorized(k)) { toggle(k,YES); return; }
            UIAlertController *a = [UIAlertController alertControllerWithTitle:@"尚未開啟同步"
                message:@"請在 iOS「設定」允許完整取用，再回來開啟同步。"
                preferredStyle:UIAlertControllerStyleAlert];
            [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
            [vc presentViewController:a animated:YES completion:nil];
        });
    };
    if (k == PIM_CONTACTS) {
        [(CNContactStore *)store requestAccessForEntityType:CNEntityTypeContacts completionHandler:done];
    } else if ([store respondsToSelector:@selector(requestFullAccessToEventsWithCompletion:)] &&
               [store respondsToSelector:@selector(requestFullAccessToRemindersWithCompletion:)]) {
        if (k == PIM_EVENTS) [(id<ModernCalendarAccess>)store requestFullAccessToEventsWithCompletion:done];
        else [(id<ModernCalendarAccess>)store requestFullAccessToRemindersWithCompletion:done];
    } else {
        [(EKEventStore *)store requestAccessToEntityType:
            k == PIM_EVENTS ? EKEntityTypeEvent : EKEntityTypeReminder completion:done];
    }
}

unsigned nano_extras_pim_mask(void) { return selected(); }

void nano_extras_pim_set(int kind, int on)
{
    if (kind < 0 || kind >= PIM_KINDS) return;
    toggle(kind, on ? YES : NO);
}

int nano_extras_pim_last(void) { return lastResult; }

int nano_extras_pim_authorized(int kind)
{
    if (kind < 0 || kind >= PIM_KINDS) return 0;
    return authorized(kind) ? 1 : 0;
}

void nano_modern_pim_menu(UIViewController *vc, UIView *anchor)
{
    NSArray *names = @[@"聯絡人", @"行事曆", @"提醒事項", @"檔案中的 Nano Notes"];
    NSString *message = @"開啟後會在本機保留副本，Pixo OS 的編輯會寫回 iOS，包含刪除行程和提醒事項。筆記同步到「檔案」中的 Nano Notes 文字檔。停用不會清除副本。";
    if (lastResult & 2) message = [message stringByAppendingString:@"\n上次有部分變更未能同步。"];
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"雙向同步"
        message:message preferredStyle:UIAlertControllerStyleActionSheet];
    for (int k=0;k<PIM_KINDS;k++) {
        BOOL on = (selected() & (1u<<k)) != 0;
        NSString *title = [NSString stringWithFormat:@"%@%@",on ? @"停用" : @"開啟",names[k]];
        [a addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *action) {
                if (on) toggle(k,NO);
                else request(vc,k);
            }]];
    }
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    a.popoverPresentationController.sourceView = anchor;
    a.popoverPresentationController.sourceRect = anchor.bounds;
    [vc presentViewController:a animated:YES completion:nil];
}
#endif
