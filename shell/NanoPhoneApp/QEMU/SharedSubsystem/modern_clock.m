/* iOS 15+ in-app controls for the actual Pixo clock. No MobileTimer access. */
#import <UIKit/UIKit.h>
#import <UserNotifications/UserNotifications.h>
#include <time.h>
#import "modern_clock.h"
#import "cities.h"
#import "../NanoExtras.h"

static NSString *notifyTitle;
static NSString *notifyBody;

static Nano7Link *linkState;
static double lastBeat;
static NSString *const reminderID = @"nano.pixo.countdown";
static NSString *const alertsKey = @"NanoCountdownNotifications";
static uint32_t scheduled;
static BOOL scheduleFailed;

static Nano7Link *live(void)
{
    return linkState && linkState->magic == NANO7_LINK_MAGIC &&
        linkState->g_beat && NSProcessInfo.processInfo.systemUptime - lastBeat < 1.5 ?
        linkState : NULL;
}

static void scheduleTimer(Nano7Link *l)
{
    if (__atomic_load_n(&l->g_tack, __ATOMIC_ACQUIRE) != l->h_tseq ||
        l->g_tsound == NANO7_TIMER_SAME) return;
    BOOL enabled = [NSUserDefaults.standardUserDefaults boolForKey:alertsKey];
    uint32_t end = enabled && l->g_tstate == NANO7_TIMER_RUNS &&
        l->g_tsound != NANO7_TIMER_SLEEP ? l->g_tend : 0;
    if (scheduled == end) return;
    scheduled = end;
    scheduleFailed = NO;
    UNUserNotificationCenter *center = UNUserNotificationCenter.currentNotificationCenter;
    [center removePendingNotificationRequestsWithIdentifiers:@[reminderID]];
    double remain = end - NSDate.date.timeIntervalSince1970;
    if (remain <= 0) return;
    UNMutableNotificationContent *content = [[[UNMutableNotificationContent alloc] init] autorelease];
    content.title = notifyTitle.length ? notifyTitle : @"Timer";
    content.body = notifyBody.length ? notifyBody : @"Time is up";
    content.sound = UNNotificationSound.defaultSound;
    UNNotificationRequest *request = [UNNotificationRequest requestWithIdentifier:reminderID
        content:content trigger:[UNTimeIntervalNotificationTrigger
            triggerWithTimeInterval:MAX(1, remain) repeats:NO]];
    [center addNotificationRequest:request withCompletionHandler:^(NSError *error) {
        if (error) dispatch_async(dispatch_get_main_queue(), ^{
            if (scheduled == end) scheduleFailed = YES;
        });
    }];
}

static void readIosSystemSettings(Nano7Link *l, int32_t v[NANO7_SETS])
{
    for (int i = 0; i < NANO7_SETS; ++i) v[i] = NANO7_SET_UNKNOWN;
    NSString *format = [NSDateFormatter dateFormatFromTemplate:@"j" options:0 locale:NSLocale.currentLocale];
    if (format.length) v[NANO7_SET_24_HOURS] = [format rangeOfString:@"a"].location == NSNotFound;
    v[NANO7_SET_MONO] = UIAccessibilityIsMonoAudioEnabled();
    v[NANO7_SET_CAPTIONS] = UIAccessibilityIsClosedCaptioningEnabled();
    v[NANO7_SET_MILES] = ![NSLocale.currentLocale objectForKey:NSLocaleUsesMetricSystem] ||
        ![[NSLocale.currentLocale objectForKey:NSLocaleUsesMetricSystem] boolValue];
    NSString *zone = NSTimeZone.systemTimeZone.name;
    for (int i = 1; i < CITIES; ++i) {
        if ([zone isEqualToString:[NSString stringWithUTF8String:g_city[i].zone]]) {
            if (v[NANO7_SET_ZONE] == NANO7_SET_UNKNOWN || (l && l->g_set[NANO7_SET_ZONE] == i))
                v[NANO7_SET_ZONE] = i;
        }
    }
}

static void autoSyncSystemSettings(Nano7Link *l)
{
    static uint32_t syncedGen;
    static int32_t lastIos[NANO7_SETS];
    static BOOL haveLast;
    static double nextCheck;
    double now = NSProcessInfo.processInfo.systemUptime;
    BOOL newGen = l->gen != syncedGen;
    if (!newGen && now < nextCheck) return;
    if (l->g_set[NANO7_SET_24_HOURS] == NANO7_SET_UNKNOWN &&
        l->g_set[NANO7_SET_ZONE] == NANO7_SET_UNKNOWN) return;
    if (__atomic_load_n(&l->g_sack, __ATOMIC_ACQUIRE) != l->h_sseq) return;
    int32_t cur[NANO7_SETS], delta[NANO7_SETS];
    readIosSystemSettings(l, cur);
    for (int i = 0; i < NANO7_SETS; ++i) {
        delta[i] = (newGen || !haveLast || cur[i] != lastIos[i]) ? cur[i] : NANO7_SET_UNKNOWN;
    }
    if (mc_settings(l, delta)) {
        memcpy(lastIos, cur, sizeof(lastIos));
        haveLast = YES;
        syncedGen = l->gen;
        nextCheck = now + 2.0;
    }
}

void nano_modern_clock_tick(Nano7Link *l)
{
    if (!l || l->magic != NANO7_LINK_MAGIC || !l->g_beat) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if ([NSUserDefaults.standardUserDefaults boolForKey:alertsKey]) scheduled = UINT32_MAX;
        [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidEnterBackgroundNotification
            object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
                if (live()) scheduleTimer(linkState);
            }];
    });
    linkState = l;
    lastBeat = NSProcessInfo.processInfo.systemUptime;
    scheduleTimer(l);
    autoSyncSystemSettings(l);
}

static NSString *durationString(int64_t ms)
{
    ms = MAX(ms, 0);
    return [NSString stringWithFormat:@"%02lld:%02lld:%02lld", ms/3600000, ms/60000%60, ms/1000%60];
}

static const int toggles[] = {NANO7_SET_24_HOURS, NANO7_SET_MONO, NANO7_SET_CAPTIONS,
    NANO7_SET_MILES, NANO7_SET_SHAKE, NANO7_SET_SOUND_CHECK, NANO7_SET_SLIDE_REPEAT,
    NANO7_SET_SLIDE_SHUFFLE, NANO7_SET_VIDEO_START};
static NSString *const names[] = {@"24 小時制", @"單聲道音訊", @"隱藏式字幕", @"距離使用英里",
    @"搖動隨機播放", @"音量平衡", @"重複播放幻燈片", @"隨機播放幻燈片", @"影片接續播放"};

static void importSettings(Nano7Link *l, int row)
{
    int32_t v[NANO7_SETS];
    for (int i = 0; i < NANO7_SETS; ++i) v[i] = NANO7_SET_UNKNOWN;
    if (row) {
        int i = toggles[row - 1];
        if (l->g_set[i] == 0 || l->g_set[i] == 1) v[i] = !l->g_set[i];
    } else {
        readIosSystemSettings(l, v);
    }
    mc_settings(l, v);
}

@interface NanoModernClock : UITableViewController {
    NSTimer *refresh;
    BOOL denied;
    BOOL waiting;
}
@end

@implementation NanoModernClock
- (void)viewDidLoad
{
    [super viewDidLoad];
    self.title = @"Pixo OS";
    self.navigationItem.rightBarButtonItem = [[[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(close)] autorelease];
}

- (void)close { [self dismissViewControllerAnimated:YES completion:nil]; }

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    refresh = [NSTimer scheduledTimerWithTimeInterval:0.5 target:self selector:@selector(redraw:)
        userInfo:nil repeats:YES];
}
- (void)viewWillDisappear:(BOOL)animated
{
    [refresh invalidate];
    refresh = nil;
    [super viewWillDisappear:animated];
}
- (void)redraw:(NSTimer *)timer
{
    if (!self.presentedViewController && !self.tableView.dragging && !self.tableView.decelerating)
        [self.tableView reloadData];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return 3; }
- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)s
{
    return @[@"計時器", @"碼錶", @"Pixo OS 設定"][s];
}
- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)s
{
    Nano7Link *l = live();
    if (!l) return s ? nil : @"等待 Pixo OS 回應。";
    if (!s) {
        if (denied || scheduleFailed) return @"無法傳送通知，請檢查 iOS 通知設定。";
        if (l->g_tfailed) return @"Pixo OS 未接受上次操作。";
        return @"背景提醒使用 iOS 通知。計時器與碼錶不會寫入 Apple「時鐘」。";
    }
    if (s == 1) return l->g_wfailed ? @"Pixo OS 未接受上次操作。" : nil;
    return l->g_sfailed ? @"部分設定未能套用。" :
        @"取用 iOS 的時制、相符時區、單聲道、字幕和距離單位。下列開關只改變 Pixo OS。";
}
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s
{
    Nano7Watch w;
    if (!s) return 3;
    if (s == 1) return 2 + (live() && mc_read_watch(linkState, &w) ? w.laps : 0);
    return 1 + sizeof(toggles)/sizeof(*toggles);
}
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)path
{
    UITableViewCell *c = [tv dequeueReusableCellWithIdentifier:@"row"];
    if (!c) c = [[[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:@"row"] autorelease];
    NSInteger r = path.row;
    Nano7Link *l = live();
    Nano7Watch w;
    int64_t now = llround(NSDate.date.timeIntervalSince1970 * 1000);
    NSString *title = @"等待 Pixo OS", *value = nil;
    BOOL enabled = NO;
    if (path.section == 0 && r == 2) {
        title = @"背景通知";
        value = [NSUserDefaults.standardUserDefaults boolForKey:alertsKey] ? @"開啟" : @"關閉";
        enabled = !waiting;
    } else if (l && !path.section && l->g_tsound != NANO7_TIMER_SAME) {
        BOOL runs = l->g_tstate == NANO7_TIMER_RUNS, paused = l->g_tstate == NANO7_TIMER_PAUSED;
        title = r ? @"取消計時" : runs ? @"暫停" : paused ? @"繼續" : @"開始計時";
        if (!r && (runs || paused)) value = durationString(runs ?
            (int64_t)l->g_tend*1000 - now + 999 : (int64_t)l->g_tleft*1000);
        enabled = (!r || runs || paused) && l->h_tseq == l->g_tack;
    } else if (l && path.section == 1 && mc_read_watch(l, &w)) {
        BOOL runs = w.state == NANO7_WATCH_RUNS;
        if (r < 2) {
            title = r ? (runs ? @"計圈" : @"重置") : (runs ? @"停止" : @"開始");
            value = durationString(r ? (runs ? now - w.lap : w.lap) : (runs ? now - w.total : w.total));
            enabled = l->h_wseq == l->g_wack && (!r || (runs ? w.laps < NANO7_LINK_LAPS : w.state != NANO7_WATCH_NONE));
        } else if (r-2 < w.laps) {
            NSInteger i = w.laps - (r-2) - 1;
            title = [NSString stringWithFormat:@"第 %ld 圈", (long)i+1];
            value = [NSString stringWithFormat:@"%@.%02u", durationString(w.ms[i]), w.ms[i]%1000/10];
        }
    } else if (l && path.section == 2) {
        title = r ? names[r-1] : @"從 iOS 取用設定";
        enabled = l->h_sseq == l->g_sack;
        if (r) {
            int v = l->g_set[toggles[r-1]];
            value = v == 0 ? @"關閉" : v == 1 ? @"開啟" : @"尚未就緒";
            enabled &= v == 0 || v == 1;
        }
    }
    c.textLabel.text = title;
    c.detailTextLabel.text = value;
    c.userInteractionEnabled = enabled;
    c.textLabel.textColor = enabled ? self.view.tintColor : UIColor.secondaryLabelColor;
    c.accessibilityTraits = enabled ? UIAccessibilityTraitButton : UIAccessibilityTraitStaticText;
    return c;
}
- (void)toggleAlerts
{
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if ([defaults boolForKey:alertsKey]) {
        [defaults setBool:NO forKey:alertsKey];
        [UNUserNotificationCenter.currentNotificationCenter removePendingNotificationRequestsWithIdentifiers:@[reminderID]];
        scheduled = 0;
        scheduleFailed = NO;
        return;
    }
    waiting = YES;
    [UNUserNotificationCenter.currentNotificationCenter
        requestAuthorizationWithOptions:UNAuthorizationOptionAlert | UNAuthorizationOptionSound
        completionHandler:^(BOOL granted, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self->waiting = NO;
                self->denied = !granted;
                [defaults setBool:granted forKey:alertsKey];
                if (live()) scheduleTimer(linkState);
            });
        }];
}
- (void)askDuration
{
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"計時秒數" message:@"1 至 86399 秒"
        preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.keyboardType = UIKeyboardTypeNumberPad;
        field.placeholder = @"60";
    }];
    UITextField *field = a.textFields.firstObject;
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"開始" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *s = field.text.length ? field.text : @"60";
        if ([s rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet.invertedSet].location == NSNotFound &&
            s.integerValue > 0 && s.integerValue < 86400 && live())
            mc_timer(linkState, false, (uint32_t)s.integerValue, (uint32_t)time(NULL));
    }]];
    [self presentViewController:a animated:YES completion:nil];
}
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)p
{
    [tv deselectRowAtIndexPath:p animated:YES];
    Nano7Link *l = live();
    if (!p.section && p.row == 2) [self toggleAlerts];
    else if (!l) return;
    else if (!p.section) {
        if (!p.row && l->g_tstate != NANO7_TIMER_RUNS && l->g_tstate != NANO7_TIMER_PAUSED)
            [self askDuration];
        else mc_timer(l, p.row != 0, 0, (uint32_t)time(NULL));
    } else if (p.section == 1 && p.row < 2) {
        mc_watch(l, p.row != 0, llround(NSDate.date.timeIntervalSince1970 * 1000));
    } else if (p.section == 2) importSettings(l, (int)p.row);
    [tv reloadData];
}
@end

void nano_clock_set_notify_text(const char *title, const char *body)
{
    [notifyTitle release];
    [notifyBody release];
    notifyTitle = title ? [[NSString stringWithUTF8String:title] copy] : nil;
    notifyBody = body ? [[NSString stringWithUTF8String:body] copy] : nil;
}

int nano_clock_ready(void) { return live() ? 1 : 0; }

int nano_clock_timer_state(void)
{
    Nano7Link *l = live();
    return l ? (int)l->g_tstate : NANO7_TIMER_NONE;
}

int nano_clock_timer_remain_ms(void)
{
    Nano7Link *l = live();
    if (!l) return 0;
    int64_t now = llround(NSDate.date.timeIntervalSince1970 * 1000);
    if (l->g_tstate == NANO7_TIMER_RUNS)
        return (int)MAX((int64_t)0, (int64_t)l->g_tend * 1000 - now + 999);
    if (l->g_tstate == NANO7_TIMER_PAUSED) return (int)l->g_tleft * 1000;
    return 0;
}

int nano_clock_timer_acked(void)
{
    Nano7Link *l = live();
    return l && l->h_tseq == l->g_tack && l->g_tsound != NANO7_TIMER_SAME;
}

int nano_clock_timer_failed(void)
{
    Nano7Link *l = live();
    return l && l->g_tfailed;
}

int nano_clock_timer_start(unsigned seconds)
{
    Nano7Link *l = live();
    if (!l) return 0;
    return mc_timer(l, false, seconds, (uint32_t)time(NULL));
}

int nano_clock_timer_pause(void)
{
    Nano7Link *l = live();
    if (!l || l->g_tstate != NANO7_TIMER_RUNS) return 0;
    return mc_timer(l, false, 0, (uint32_t)time(NULL));
}

int nano_clock_timer_resume(void)
{
    Nano7Link *l = live();
    if (!l || l->g_tstate != NANO7_TIMER_PAUSED) return 0;
    return mc_timer(l, false, 0, (uint32_t)time(NULL));
}

int nano_clock_timer_cancel(void)
{
    Nano7Link *l = live();
    if (!l) return 0;
    return mc_timer(l, true, 0, (uint32_t)time(NULL));
}

int nano_clock_alerts(void)
{
    return [NSUserDefaults.standardUserDefaults boolForKey:alertsKey] ? 1 : 0;
}

int nano_clock_alerts_failed(void) { return scheduleFailed ? 1 : 0; }

void nano_clock_set_alerts(int on)
{
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if (!on) {
        [defaults setBool:NO forKey:alertsKey];
        [UNUserNotificationCenter.currentNotificationCenter removePendingNotificationRequestsWithIdentifiers:@[reminderID]];
        scheduled = 0;
        scheduleFailed = NO;
        return;
    }
    [UNUserNotificationCenter.currentNotificationCenter
        requestAuthorizationWithOptions:UNAuthorizationOptionAlert | UNAuthorizationOptionSound
        completionHandler:^(BOOL granted, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [defaults setBool:granted forKey:alertsKey];
                scheduleFailed = !granted;
                if (granted && live()) {
                    scheduled = UINT32_MAX;
                    scheduleTimer(linkState);
                }
            });
        }];
}

int nano_clock_watch_state(void)
{
    Nano7Watch w;
    Nano7Link *l = live();
    return l && mc_read_watch(l, &w) ? (int)w.state : NANO7_WATCH_NONE;
}

int nano_clock_watch_laps(void)
{
    Nano7Watch w;
    Nano7Link *l = live();
    return l && mc_read_watch(l, &w) ? (int)w.laps : 0;
}

int nano_clock_watch_acked(void)
{
    Nano7Link *l = live();
    return l && l->h_wseq == l->g_wack;
}

int nano_clock_watch_failed(void)
{
    Nano7Link *l = live();
    return l && l->g_wfailed;
}

int64_t nano_clock_watch_total_ms(void)
{
    Nano7Watch w;
    Nano7Link *l = live();
    if (!l || !mc_read_watch(l, &w)) return 0;
    int64_t now = llround(NSDate.date.timeIntervalSince1970 * 1000);
    return w.state == NANO7_WATCH_RUNS ? now - w.total : w.total;
}

int64_t nano_clock_watch_lap_ms(void)
{
    Nano7Watch w;
    Nano7Link *l = live();
    if (!l || !mc_read_watch(l, &w)) return 0;
    int64_t now = llround(NSDate.date.timeIntervalSince1970 * 1000);
    return w.state == NANO7_WATCH_RUNS ? now - w.lap : w.lap;
}

uint32_t nano_clock_watch_lap(int i)
{
    Nano7Watch w;
    Nano7Link *l = live();
    if (!l || !mc_read_watch(l, &w) || i < 0 || (uint32_t)i >= w.laps) return 0;
    return w.ms[i];
}

int nano_clock_watch_toggle(void)
{
    Nano7Link *l = live();
    if (!l) return 0;
    return mc_watch(l, false, llround(NSDate.date.timeIntervalSince1970 * 1000));
}

int nano_clock_watch_secondary(void)
{
    Nano7Link *l = live();
    if (!l) return 0;
    return mc_watch(l, true, llround(NSDate.date.timeIntervalSince1970 * 1000));
}

int nano_clock_setting(int key)
{
    Nano7Link *l = live();
    if (!l || key < 0 || key >= NANO7_SETS) return NANO7_SET_UNKNOWN;
    return l->g_set[key];
}

int nano_clock_setting_acked(void)
{
    Nano7Link *l = live();
    return l && l->h_sseq == l->g_sack;
}

int nano_clock_setting_failed(void)
{
    Nano7Link *l = live();
    return l && l->g_sfailed;
}

int nano_clock_set_toggle(int key, int on)
{
    Nano7Link *l = live();
    if (!l || key < 0 || key >= NANO7_SETS) return 0;
    if (l->g_set[key] != 0 && l->g_set[key] != 1) return 0;
    int32_t v[NANO7_SETS];
    for (int i = 0; i < NANO7_SETS; ++i) v[i] = NANO7_SET_UNKNOWN;
    v[key] = on ? 1 : 0;
    return mc_settings(l, v);
}

void nano_modern_clock_present(UIViewController *presenter)
{
    NanoModernClock *vc = [[NanoModernClock alloc] initWithStyle:UITableViewStyleInsetGrouped];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    [presenter presentViewController:nav animated:YES completion:nil];
    [nav release];
    [vc release];
}
