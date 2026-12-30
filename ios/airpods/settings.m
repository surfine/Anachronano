/*
 * settings.m -- listening modes and battery of AirPods in iOS 5.1's own
 * Settings, Bluetooth, on the page of the headset (Mobile Substrate loads it
 * into Preferences).  The rows are there while btserver.c has the AirPods'
 * control channel; the check mark is the mode the AirPods report.
 */
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include "client.h"

@interface PSSpecifier : NSObject {
@public
    id target;
    SEL getter, setter, action;
}
+ (id)preferenceSpecifierNamed:(NSString *)name target:(id)target set:(SEL)set
                           get:(SEL)get detail:(Class)detail cell:(int)cell
                          edit:(Class)edit;
+ (id)groupSpecifierWithName:(NSString *)name;
- (void)setProperty:(id)value forKey:(NSString *)key;
- (id)propertyForKey:(NSString *)key;
@end
@interface NSObject (PSListController)
- (NSArray *)specifiers;
- (void)reloadSpecifiers;
- (PSSpecifier *)specifierAtIndex:(int)i;
- (int)indexOfGroup:(int)group;
- (NSString *)address;
@end
enum { CELL_LIST_ITEM = 3, CELL_SWITCH = 6 };       /* PSTableCellType */

static NSTimer *g_timer;
static uint32_t g_seen;
static BOOL g_shown;                    /* the rows are on the page */
static int g_asked;                     /* the mode just tapped */
static CFAbsoluteTime g_askedAt;

/* the page is that of the AirPods with the open channel */
static BOOL ready(id page)
{
    id dev = object_getIvar(page, class_getInstanceVariable([page class], "_device"));
    NSString *a = [dev respondsToSelector:@selector(address)] ? [dev address] : nil;
    const uint8_t *b;

    if (!airpodsReady() || !a) {
        return NO;
    }
    b = g_s->addr;
    return [a caseInsensitiveCompare:[NSString stringWithFormat:
                @"%02x:%02x:%02x:%02x:%02x:%02x", b[0], b[1], b[2], b[3], b[4],
                b[5]]] == NSOrderedSame ||
           [a caseInsensitiveCompare:[NSString stringWithFormat:
                @"%02x:%02x:%02x:%02x:%02x:%02x", b[5], b[4], b[3], b[2], b[1],
                b[0]]] == NSOrderedSame;
}

static NSArray *rows(id page)
{
    NSMutableArray *a = [NSMutableArray array];
    PSSpecifier *s = [PSSpecifier groupSpecifierWithName:
                         g_s->allowed ? airpodsText(0) : nil];
    int i;

    if (airpodsBattery()) {
        [s setProperty:airpodsBattery() forKey:@"footerText"];
    }
    [a addObject:s];
    for (i = 0; i < 4; i++) {
        if (!(g_s->allowed & 1u << (airpodsOrder[i] - 1))) {
            continue;
        }
        s = [PSSpecifier preferenceSpecifierNamed:airpodsText(airpodsOrder[i]) target:page
                                              set:NULL get:NULL detail:Nil
                                             cell:CELL_LIST_ITEM edit:Nil];
        [s setProperty:[NSNumber numberWithInt:airpodsOrder[i]] forKey:@"airpodsMode"];
        [a addObject:s];
    }
    if (g_s->aware) {
        [a addObject:[PSSpecifier groupSpecifierWithName:nil]];
        [a addObject:[PSSpecifier preferenceSpecifierNamed:airpodsText(5) target:page
                         set:@selector(airpodsSetAware:specifier:)
                         get:@selector(airpodsAware:) detail:Nil
                        cell:CELL_SWITCH edit:Nil]];
    }
    return a;
}

/* ------------------------------------------- the page's methods, extended */

static id (*o_specifiers)(id, SEL);
static id (*o_cell)(id, SEL, id, id);
static void (*o_select)(id, SEL, id, id);
static void (*o_appear)(id, SEL, BOOL);
static void (*o_disappear)(id, SEL, BOOL);

static id n_specifiers(id self, SEL _cmd)
{
    Ivar iv = class_getInstanceVariable([self class], "_specifiers");
    BOOL fresh = object_getIvar(self, iv) == nil;
    NSArray *a = o_specifiers(self, _cmd);

    if (fresh && a) {
        g_shown = ready(self);
        if (g_shown) {
            a = [[rows(self) arrayByAddingObjectsFromArray:a] retain];
            [object_getIvar(self, iv) release];
            object_setIvar(self, iv, a);
        }
    }
    return a;
}

static PSSpecifier *at(id page, NSIndexPath *p)
{
    int i = [page indexOfGroup:p.section] + 1 + p.row;
    NSArray *a = [page specifiers];

    return i >= 0 && i < (int)[a count] ? [a objectAtIndex:i] : nil;
}

static id n_cell(id self, SEL _cmd, UITableView *t, NSIndexPath *p)
{
    UITableViewCell *c = o_cell(self, _cmd, t, p);
    NSNumber *m = g_shown ? [at(self, p) propertyForKey:@"airpodsMode"] : nil;

    if (m) {
        BOOL on = [m intValue] == (int)(g_asked ? g_asked : g_s->mode);

        c.accessoryType = on ? UITableViewCellAccessoryCheckmark :
                               UITableViewCellAccessoryNone;
        c.textLabel.textColor = on ?
            [UIColor colorWithRed:.22 green:.33 blue:.53 alpha:1] :
            [UIColor blackColor];
    }
    return c;
}

static void n_select(id self, SEL _cmd, UITableView *t, NSIndexPath *p)
{
    NSNumber *m = g_shown ? [at(self, p) propertyForKey:@"airpodsMode"] : nil;

    if (!m) {
        o_select(self, _cmd, t, p);
        return;
    }
    [t deselectRowAtIndexPath:p animated:YES];
    if (ready(self)) {
        g_asked = [m intValue];
        g_askedAt = CFAbsoluteTimeGetCurrent();
        airpodsAsk(CTL_MODE, g_asked);
        [t reloadData];
    }
}

static id aware(id self, SEL _cmd, id spec)
{
    return [NSNumber numberWithBool:g_s && g_s->aware == 1];
}

static void setAware(id self, SEL _cmd, id value, id spec)
{
    if (ready(self)) {
        g_s->aware = [value boolValue] ? 1 : 2;
        airpodsAsk(CTL_AWARE, g_s->aware);
    }
}

@interface TouchAirPodsPage : NSObject
@end
@implementation TouchAirPodsPage
+ (void)tick:(NSTimer *)t
{
    id page = [t userInfo];
    BOOL now = ready(page);

    if (g_asked && (!now || (int)g_s->mode == g_asked ||
                    CFAbsoluteTimeGetCurrent() - g_askedAt > 2)) {
        g_asked = 0;            /* done, or the AirPods want it otherwise */
        g_seen--;
    }
    if (now != g_shown || (now && g_s->change != g_seen && !g_asked)) {
        g_seen = g_s ? g_s->change : 0;
        [page reloadSpecifiers];
    }
}
+ (void)loaded:(NSNotification *)n
{
    static BOOL done;
    Class c = objc_getClass("BTSDeviceConfigController");
    Method m;

    if (done || !c) {
        return;
    }
    done = YES;
#define TAKE(sel, old, new) \
    m = class_getInstanceMethod(c, sel); \
    old = (void *)method_getImplementation(m); \
    class_replaceMethod(c, sel, (IMP)new, method_getTypeEncoding(m))
    extern void n_appear(id, SEL, BOOL), n_disappear(id, SEL, BOOL);
    TAKE(@selector(specifiers), o_specifiers, n_specifiers);
    TAKE(@selector(tableView:cellForRowAtIndexPath:), o_cell, n_cell);
    TAKE(@selector(tableView:didSelectRowAtIndexPath:), o_select, n_select);
    TAKE(@selector(viewWillAppear:), o_appear, n_appear);
    TAKE(@selector(viewWillDisappear:), o_disappear, n_disappear);
    class_addMethod(c, @selector(airpodsAware:), (IMP)aware, "@@:@");
    class_addMethod(c, @selector(airpodsSetAware:specifier:), (IMP)setAware, "v@:@@");
}
@end

void n_appear(id self, SEL _cmd, BOOL an)
{
    o_appear(self, _cmd, an);
    g_seen = g_s ? g_s->change : 0;
    [g_timer invalidate];               /* it holds the page: ends below */
    g_timer = [NSTimer scheduledTimerWithTimeInterval:0.3
                  target:[TouchAirPodsPage class] selector:@selector(tick:)
                  userInfo:self repeats:YES];
}

void n_disappear(id self, SEL _cmd, BOOL an)
{
    [g_timer invalidate];
    g_timer = nil;
    g_asked = 0;
    o_disappear(self, _cmd, an);
}

__attribute__((constructor)) static void start(void)
{
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];

    /* Settings loads its Bluetooth part when it is opened */
    [[NSNotificationCenter defaultCenter] addObserver:[TouchAirPodsPage class]
        selector:@selector(loaded:) name:NSBundleDidLoadNotification object:nil];
    [TouchAirPodsPage loaded:nil];
    [pool release];
}
