// SPDX-License-Identifier: MIT
/*
 * settings.m -- a setting that iOS and the nano both have is one.
 *
 *   Music          Shake to Shuffle, Sound Check, EQ, Volume Limit
 *   Photos         time per slide, repeat, shuffle
 *   Video          where to start, captions
 *   Date & Time    the time zone, 24 hours, the first two of the world clock
 *   Accessibility  Mono Audio, Invert Colors
 *   Bluetooth      on or off
 *   Fitness        distances, spoken feedback, weight, PowerSong
 *
 * Values are the nano's (nano7_link.h).  Whoever changed one last wins; at
 * the start that is iOS.  The nano's changes come four times a second with
 * QEMU's copy.  iOS's are read when the app comes back to the screen, and
 * when iOS says that one changed, which the nano may hear in the background.
 *
 * iOS's Settings app writes the same preferences and posts the same names.
 * It reads them when it opens a page, so one that waits in the background is
 * ended: it would show the old ones.
 *
 * iOS turns the colors of the whole screen, so the nano's picture is left
 * alone.  The world clock's cities change places in iOS's list, and one that
 * it does not have yet is added; none is taken out.
 *
 * MRC, iOS 5.1 APIs.
 */
#import <MediaPlayer/MediaPlayer.h>
#import <UIKit/UIKit.h>
#include <dlfcn.h>
#include <math.h>
#include <objc/runtime.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#import "lists.h"
#import "settings.h"
#import "stats.h"
#import "watch.h"
#include "cities.h"

#define UNKNOWN     NANO7_SET_UNKNOWN
#define BIT(i)      (1u << (i))
#define ALL         (BIT(NANO7_SETS) - 1)

#define IPOD        @"com.apple.mobileipod"
#define SLIDES      @"com.apple.mobileslideshow"
#define VIDEOS      @"com.apple.videos"
#define SPRING      @"com.apple.springboard"
#define DATES       @"com.apple.preferences.datetime"
#define NIKE        @"com.apple.nike"
#define ANY_APP     ((NSString *)kCFPreferencesAnyApplication)

#define LOCALTIME   "/var/db/timezone/localtime"
#define ZONEINFO    "/usr/share/zoneinfo/"

@interface NanoCity : NSObject
- (int)identifier;
- (NSString *)classicIdentifier;
@end

@interface NanoCityManager : NSObject
+ (NanoCityManager *)sharedManager;
- (NanoCity *)cityForClassicIdentifier:(NSString *)s;
- (NSArray *)citiesWithIdentifiers:(NSArray *)a;
@end

@interface NanoClockCity : NSObject
- (id)initWithALCityIdentifier:(int)n;
- (NSNumber *)alCityId;
- (NSString *)timeZone;
@end

@interface NanoWorldClock : NSObject
+ (NanoWorldClock *)sharedManager;
- (void)loadCities;
- (NSArray *)cities;
- (BOOL)canAddCity;
- (BOOL)addCity:(NanoClockCity *)c;
- (void)moveCityFromIndex:(unsigned)a toIndex:(unsigned)b;
- (void)saveCities;
@end

@interface NanoSound : NSObject
+ (NanoSound *)sharedAVSystemController;
- (id)attributeForKey:(NSString *)k;
- (BOOL)setAttribute:(id)v forKey:(NSString *)k error:(NSError **)e;
@end

@interface NanoBluetooth : NSObject
+ (NanoBluetooth *)sharedInstance;
- (BOOL)available;
- (BOOL)enabled;
- (BOOL)setEnabled:(BOOL)y;
- (BOOL)setPowered:(BOOL)y;
@end

static int32_t g_both[NANO7_SETS];  /* what they last agreed on */
static uint32_t g_look = ALL;       /* iOS's to be read */
static uint32_t g_sent;             /* on their way to the nano */
static int g_up;
static struct stat g_lists;         /* the nano's library */

/* ----------------------------------------------------- iOS's preferences --- */

static id pref(NSString *app, NSString *key)
{
    return [(id)CFPreferencesCopyAppValue((CFStringRef)key, (CFStringRef)app)
            autorelease];
}

static void setPref(NSString *app, NSString *key, id v)
{
    CFPreferencesSetAppValue((CFStringRef)key, v, (CFStringRef)app);
    CFPreferencesAppSynchronize((CFStringRef)app);
}

static BOOL prefBool(NSString *app, NSString *key, BOOL other)
{
    id v = pref(app, key);

    return [v respondsToSelector:@selector(boolValue)] ? [v boolValue] : other;
}

static NSNumber *yes(int32_t v)
{
    return [NSNumber numberWithBool:v != 0];
}

static void say(NSString *name)
{
    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(), (CFStringRef)name, NULL,
        NULL, TRUE);
}

/* a private framework's; once */
static Class theirs(const char *framework, const char *name)
{
    char path[128];
    Class c = objc_getClass(name);

    if (!c) {
        snprintf(path, sizeof(path), "/System/Library/PrivateFrameworks/"
                 "%s.framework/%s", framework, framework);
        if (dlopen(path, RTLD_LAZY)) {
            c = objc_getClass(name);
        }
    }
    return c;
}

/* ---------------------------------------------------------------- music --- */

/* in the nano's order: 0, 100, 101 .. */
static NSString *const g_eq[] = {
    @"Off", @"Acoustic", @"BassBooster", @"BassReducer", @"Classical",
    @"Dance", @"Deep", @"Electronic", @"Flat", @"HipHop", @"Jazz", @"Latin",
    @"Loudness", @"Lounge", @"Piano", @"Pop", @"R & B", @"Rock",
    @"SmallSpeakers", @"SpokenWord", @"TrebleBooster", @"TrebleReducer",
    @"VocalBooster",
};
#define EQS     (int)(sizeof(g_eq) / sizeof(g_eq[0]))

static int32_t eqOfIos(void)
{
    NSString *s = pref(IPOD, @"MusicEQPresetName");

    for (int i = 0; s && i < EQS; i++) {
        if ([g_eq[i] isEqual:s]) {
            return i ? 99 + i : 0;
        }
    }
    return s ? UNKNOWN : 0;
}

static NanoSound *sound(NSString **limit)
{
    Class c = theirs("Celestial", "AVSystemController");
    NSString **k = dlsym(RTLD_DEFAULT,
                         "AVSystemController_HeadphoneVolumeLimitAttribute");

    *limit = k ? *k : nil;
    return k ? [c sharedAVSystemController] : nil;
}

static int32_t limitOfIos(void)
{
    NSString *k;
    NanoSound *s = sound(&k);
    id v = [s attributeForKey:k];
    float f = [v respondsToSelector:@selector(floatValue)] ? [v floatValue] : -1;

    return f >= 0 && f <= 1 ? lrintf(f * 256) : UNKNOWN;
}

static void limitToIos(int32_t v)
{
    NSString *k;
    NanoSound *s = sound(&k);

    /* with a code on it iOS asks for that first */
    if (![(id)CFPreferencesCopyValue(CFSTR("volume-limit-pin"),
            CFSTR("com.apple.preferences.volume-limit"),
            kCFPreferencesCurrentUser, kCFPreferencesAnyHost) autorelease]) {
        [s setAttribute:[NSNumber numberWithFloat:v / 256.0f] forKey:k error:NULL];
    }
}

/* ----------------------------------------------------- the time, cities --- */

static const int g_secs[] = { 0, 2, 3, 5, 10, 20 };     /* a slide's */

static int32_t hours24(void)
{
    NSString *f;
    NSLocale *l;

    CFPreferencesAppSynchronize(kCFPreferencesAnyApplication);
    if (prefBool(ANY_APP, @"AppleICUForce24HourTime", NO)) {
        return 1;
    }
    if (prefBool(ANY_APP, @"AppleICUForce12HourTime", NO)) {
        return 0;
    }
    l = [[[NSLocale alloc] initWithLocaleIdentifier:
          [[NSLocale currentLocale] localeIdentifier]] autorelease];
    f = [NSDateFormatter dateFormatFromTemplate:@"j" options:0 locale:l];
    return f && [f rangeOfString:@"a"].location == NSNotFound;
}

static NanoCityManager *cityManager(void)
{
    return [theirs("AppSupport", "ALCityManager") sharedManager];
}

/* the same time all year */
static BOOL sameZone(NSTimeZone *a, NSTimeZone *b)
{
    NSDate *d = [NSDate date];

    for (int i = 0; a && b && i < 12; i++) {
        if ([a secondsFromGMTForDate:d] != [b secondsFromGMTForDate:d]) {
            return NO;
        }
        d = [d dateByAddingTimeInterval:30.4 * 86400];
    }
    return a && b;
}

static NSTimeZone *zoneOf(int32_t city)
{
    return city > 0 && city < (int)CITIES ?
           [NSTimeZone timeZoneWithName:
            [NSString stringWithUTF8String:g_city[city].zone]] : nil;
}

static int32_t cityWithId(int n, int32_t nano)
{
    if (nano > 0 && nano < (int)CITIES && g_city[nano].id == n) {
        return nano;
    }
    for (int i = 1; n && i < (int)CITIES; i++) {
        if (g_city[i].id == n && !CITY_LENT(i)) {
            return i;
        }
    }
    return UNKNOWN;
}

/* the nano's own if it has the same time, or one that has */
static int32_t cityInZone(NSTimeZone *z, int32_t nano)
{
    /* of several in a zone the one that iOS names, or the largest:
     * Cupertino, Denver, Chicago, New York, London, Paris, Shanghai, Tokyo,
     * Los Angeles, Dallas, Washington, Toronto, São Paulo, Dublin, Berlin,
     * Zurich, Istanbul, Riyadh, Moscow, Mumbai, Hanoi */
    static const uint8_t first[] = {
        5, 13, 2, 41, 79, 102, 163, 194, 6, 17, 48, 47, 66, 75, 88,
        112, 121, 142, 140, 188, 201
    };
    const char *name = [[z name] UTF8String];
    unsigned i;

    if (!name || sameZone(z, zoneOf(nano))) {
        return name ? nano : UNKNOWN;
    }
    for (i = 0; i < sizeof(first); i++) {
        if (!strcmp(g_city[first[i]].zone, name)) {
            return first[i];
        }
    }
    for (i = 1; i < CITIES; i++) {
        if (!strcmp(g_city[i].zone, name)) {
            return i;
        }
    }
    for (i = 0; i < sizeof(first) + CITIES - 1; i++) {
        int k = i < sizeof(first) ? first[i] : i - sizeof(first) + 1;

        if (sameZone(z, zoneOf(k))) {
            return k;
        }
    }
    return UNKNOWN;
}

static int32_t zoneOfIos(int32_t nano)
{
    NSTimeZone *z;
    NanoCity *c;
    NSString *s;
    int32_t city;

    [NSTimeZone resetSystemTimeZone];
    z = [NSTimeZone systemTimeZone];
    /* the city that was chosen there */
    CFPreferencesAppSynchronize((CFStringRef)DATES);
    s = pref(DATES, @"timezone");
    if ([s isKindOfClass:[NSString class]]) {
        c = [cityManager() cityForClassicIdentifier:s];
        city = c ? cityWithId([c identifier], nano) : UNKNOWN;
        if (city != UNKNOWN && sameZone(z, zoneOf(city))) {
            return city;
        }
    }
    return cityInZone(z, nano);
}

static void zoneToIos(int32_t city)
{
    char path[96];
    NanoCity *c = nil;
    NSArray *a;

    if (city < 1 || city >= (int)CITIES) {
        return;
    }
    snprintf(path, sizeof(path), ZONEINFO "%s", g_city[city].zone);
    if (access(path, R_OK)) {
        return;
    }
    a = [cityManager() citiesWithIdentifiers:[NSArray arrayWithObject:
         [NSString stringWithFormat:@"%d", g_city[city].id]]];
    if ([a count]) {
        c = [a objectAtIndex:0];
    }
    /* in one step: libc goes to UTC when it looks and finds none */
    unlink(LOCALTIME ".new");
    if (symlink(path, LOCALTIME ".new") ||
        rename(LOCALTIME ".new", LOCALTIME)) {
        NSLog(@"time zone: %s", strerror(errno));
        return;
    }
    if ([c classicIdentifier]) {
        setPref(DATES, @"timezone", [c classicIdentifier]);
        setPref(DATES, @"timezoneset", yes(1));
    }
    [NSTimeZone resetSystemTimeZone];
    tzset();
    say(@"SignificantTimeChangeNotification");
}

static NanoWorldClock *worldClock(void)
{
    NanoWorldClock *w = (id)[theirs("MobileTimer", "WorldClockManager")
                             sharedManager];

    CFPreferencesAppSynchronize(CFSTR("com.apple.mobiletimer"));
    [w loadCities];
    return w;
}

static int32_t clockOfIos(unsigned place, int32_t nano)
{
    NSArray *a = [worldClock() cities];
    NanoClockCity *c = [a count] > place ? [a objectAtIndex:place] : nil;
    int32_t city;

    if (!c) {
        return UNKNOWN;
    }
    city = cityWithId([[c alCityId] intValue], nano);
    return city != UNKNOWN ? city :     /* or one with the same time */
           cityInZone([NSTimeZone timeZoneWithName:[c timeZone]], nano);
}

static void clockToIos(unsigned place, int32_t city)
{
    NanoWorldClock *w = worldClock();
    NSArray *a = [w cities];
    NanoClockCity *c;
    unsigned at, n = [a count];

    if (!w || city < 1 || city >= (int)CITIES || n < place) {
        return;
    }
    for (at = 0; at < n; at++) {
        if ([[[a objectAtIndex:at] alCityId] intValue] == g_city[city].id) {
            break;
        }
    }
    if (at == n) {
        c = [[[theirs("MobileTimer", "WorldClockCity") alloc]
              initWithALCityIdentifier:g_city[city].id] autorelease];
        if (!c || ![w canAddCity] || ![w addCity:c]) {
            return;
        }
        n = [[w cities] count];
        at = n - 1;
    }
    /* the two change places */
    if (at > place) {
        [w moveCityFromIndex:at toIndex:place];
        if (at > place + 1) {
            [w moveCityFromIndex:place + 1 toIndex:at];
        }
    } else if (at < place) {
        [w moveCityFromIndex:place toIndex:at];
        if (place > at + 1) {
            [w moveCityFromIndex:at + 1 toIndex:place];
        }
    }
    [w saveCities];
    nano_app_end("MobileTimer");
}

/* ------------------------------------------------ accessibility, bluetooth --- */

static int32_t axGet(const char *name)
{
    static void *h;
    int (*f)(void);

    if (!h) {
        h = dlopen("/usr/lib/libAccessibility.dylib", RTLD_LAZY);
    }
    f = h ? (int (*)(void))dlsym(h, name) : NULL;
    return f ? (f() & 0xff) != 0 : UNKNOWN;
}

static void axSet(const char *name, int32_t v)
{
    void (*f)(int) = (void (*)(int))dlsym(RTLD_DEFAULT, name);

    if (f) {
        f(v != 0);
    }
}

static NanoBluetooth *bluetooth(void)
{
    return [theirs("BluetoothManager", "BluetoothManager") sharedInstance];
}

/* -------------------------------------------------- Fitness, Nike + iPod --- */

#define POUND       453.59237       /* grams */

static uint64_t g_song;             /* the nano's PowerSong */

/* iOS's PowerSong; there: as nano_lists_song().  One that is not on the nano is
 * none to it: it forgets it when Fitness is opened. */
static uint64_t songOfIos(int *there)
{
    NSString *id = [pref(NIKE, @"powerSongPersistentUIDString") description];
    uint64_t song = id ? strtoull([id UTF8String], NULL, 10) : 0;

    *there = nano_lists_song(song);
    return song;
}

/* A key that is not there was never chosen in iOS: the nano's value stays. */
static int32_t nikeOfIos(int i)
{
    static NSString *const key[] = {
        @"STDistanceUnits", @"STSpokenFeedback", @"STUserWeight",
        @"powerSongPersistentUIDString", @"powerSongPersistentUIDString",
    };
    uint64_t song;
    double lb;
    int there;
    id v;

    CFPreferencesAppSynchronize((CFStringRef)NIKE);
    v = pref(NIKE, key[i - NANO7_SET_MILES]);
    if (![v respondsToSelector:@selector(doubleValue)]) {
        return UNKNOWN;
    }
    switch (i) {
    case NANO7_SET_MILES:
        return ![v intValue];
    case NANO7_SET_VOICE:
        return MIN(MAX([v intValue], 0), 2);
    case NANO7_SET_WEIGHT:
        lb = [v doubleValue];
        return lb > 0 && lb < 2000 ? (int32_t)lround(lb * POUND) : UNKNOWN;
    }
    song = songOfIos(&there);
    if (there < 0) {
        return UNKNOWN;
    }
    return !there ? 0 : (int32_t)(i == NANO7_SET_SONG_LO ? song : song >> 32);
}

/* 0: none, or a playlist, which iOS does not have as a PowerSong.  NO: it stays
 * as it is there */
static BOOL songToIos(uint64_t song)
{
    NSString *title = nil;
    MPMediaQuery *q;
    int there;

    if (!song) {
        CFPreferencesAppSynchronize((CFStringRef)NIKE);
        if (songOfIos(&there) && there <= 0) {
            return NO;                      /* nobody has chosen none */
        }
    } else {
        q = [[[MPMediaQuery alloc] init] autorelease];
        [q addFilterPredicate:[MPMediaPropertyPredicate
            predicateWithValue:[NSNumber numberWithUnsignedLongLong:song]
                   forProperty:MPMediaItemPropertyPersistentID]];
        title = [[[q items] lastObject]
                 valueForProperty:MPMediaItemPropertyTitle];
        if (!title) {
            return NO;              /* half of it is still the last one's */
        }
    }
    setPref(NIKE, @"powerSongTitle", title);
    setPref(NIKE, @"powerSongPersistentUIDString",
            title ? [NSString stringWithFormat:@"%llu", song] : nil);
    return YES;
}

/* ------------------------------------------------------------- one by one --- */

static int32_t ofIos(int i, int32_t nano)
{
    int k;

    switch (i) {
    case NANO7_SET_SHAKE:
        CFPreferencesAppSynchronize((CFStringRef)IPOD);
        return prefBool(IPOD, @"MusicShakeToShuffleEnabledSetting", NO);
    case NANO7_SET_SOUND_CHECK:
        CFPreferencesAppSynchronize((CFStringRef)IPOD);
        return prefBool(IPOD, @"MusicSoundCheckEnabledSetting", NO);
    case NANO7_SET_EQ:
        CFPreferencesAppSynchronize((CFStringRef)IPOD);
        return eqOfIos();
    case NANO7_SET_VOLUME_LIMIT:
        return limitOfIos();
    case NANO7_SET_SLIDE_TIME:
        CFPreferencesAppSynchronize((CFStringRef)SLIDES);
        k = pref(SLIDES, @"SecondsPerSlide") ?
            [pref(SLIDES, @"SecondsPerSlide") intValue] : 3;
        for (int n = 1; n < 6; n++) {
            if (g_secs[n] == k) {
                return n;
            }
        }
        return UNKNOWN;
    case NANO7_SET_SLIDE_REPEAT:
        CFPreferencesAppSynchronize((CFStringRef)SLIDES);
        return prefBool(SLIDES, @"Repeat", NO);
    case NANO7_SET_SLIDE_SHUFFLE:
        CFPreferencesAppSynchronize((CFStringRef)SLIDES);
        return prefBool(SLIDES, @"Shuffle", NO);
    case NANO7_SET_VIDEO_START:
        CFPreferencesAppSynchronize((CFStringRef)VIDEOS);
        return ![@"Beginning" isEqual:
                 pref(VIDEOS, @"MovieAndTVShowStartLocationSetting.v2")];
    case NANO7_SET_CAPTIONS:
        CFPreferencesAppSynchronize((CFStringRef)SPRING);
        return [@"On" isEqual:pref(SPRING, @"Captioning")];
    case NANO7_SET_24_HOURS:
        return hours24();
    case NANO7_SET_MONO:
        return axGet("_AXSMonoAudioEnabled");
    case NANO7_SET_INVERT:
        return axGet("_AXSInvertColorsEnabled");
    case NANO7_SET_ZONE:
        return zoneOfIos(nano);
    case NANO7_SET_CITY1:
    case NANO7_SET_CITY2:
        return clockOfIos(i - NANO7_SET_CITY1, nano);
    case NANO7_SET_BLUETOOTH:
        /* it says when it is there */
        return [bluetooth() available] ? [bluetooth() enabled] != NO : UNKNOWN;
    case NANO7_SET_MILES:
    case NANO7_SET_VOICE:
    case NANO7_SET_WEIGHT:
    case NANO7_SET_SONG_LO:
    case NANO7_SET_SONG_HI:
        return nikeOfIos(i);
    }
    return UNKNOWN;
}

static void toIos(int i, int32_t v)
{
    switch (i) {
    case NANO7_SET_SHAKE:
        setPref(IPOD, @"MusicShakeToShuffleEnabledSetting", yes(v));
        break;
    case NANO7_SET_SOUND_CHECK:
        setPref(IPOD, @"MusicSoundCheckEnabledSetting", yes(v));
        break;
    case NANO7_SET_EQ:
        if (v && (v < 100 || v - 99 >= EQS)) {
            return;
        }
        setPref(IPOD, @"MusicEQPresetName", g_eq[v ? v - 99 : 0]);
        break;
    case NANO7_SET_VOLUME_LIMIT:
        limitToIos(MIN(MAX(v, 0), 256));
        return;
    case NANO7_SET_SLIDE_TIME:
        if (v < 1 || v > 5) {
            return;
        }
        setPref(SLIDES, @"SecondsPerSlide", [NSNumber numberWithInt:g_secs[v]]);
        break;
    case NANO7_SET_SLIDE_REPEAT:
        setPref(SLIDES, @"Repeat", yes(v));
        break;
    case NANO7_SET_SLIDE_SHUFFLE:
        setPref(SLIDES, @"Shuffle", yes(v));
        break;
    case NANO7_SET_VIDEO_START:
        setPref(VIDEOS, @"MovieAndTVShowStartLocationSetting.v2",
                v ? @"LastPlayed" : @"Beginning");
        break;
    case NANO7_SET_CAPTIONS:
        setPref(SPRING, @"Captioning", v ? @"On" : @"Off");
        setPref(VIDEOS, @"MovieClosedCaptioningEnabledSetting", yes(v));
        break;
    case NANO7_SET_24_HOURS:
        setPref(ANY_APP, @"AppleICUForce24HourTime", v ? yes(1) : nil);
        setPref(ANY_APP, @"AppleICUForce12HourTime", v ? nil : yes(1));
        break;
    case NANO7_SET_MONO:
        axSet("_AXSMonoAudioSetEnabled", v);
        return;
    case NANO7_SET_INVERT:
        axSet("_AXSInvertColorsSetEnabled", v);
        return;
    case NANO7_SET_ZONE:
        zoneToIos(v);
        return;
    case NANO7_SET_CITY1:
    case NANO7_SET_CITY2:
        clockToIos(i - NANO7_SET_CITY1, v);
        g_look |= BIT(NANO7_SET_CITY1) | BIT(NANO7_SET_CITY2);
        return;
    case NANO7_SET_BLUETOOTH:
        [bluetooth() setPowered:v != 0];
        [bluetooth() setEnabled:v != 0];
        return;
    case NANO7_SET_MILES:
        setPref(NIKE, @"STDistanceUnits", [NSNumber numberWithInt:!v]);
        break;
    case NANO7_SET_VOICE:
        if (v < 0 || v > 2) {
            return;
        }
        setPref(NIKE, @"STSpokenFeedback", [NSNumber numberWithInt:v]);
        break;
    case NANO7_SET_WEIGHT:
        if (v <= 0) {
            return;
        }
        setPref(NIKE, @"STUserWeight", [NSNumber numberWithFloat:v / POUND]);
        break;
    case NANO7_SET_SONG_LO:
    case NANO7_SET_SONG_HI:
        if (!songToIos(g_song)) {
            return;
        }
        break;
    }
    switch (i) {
    case NANO7_SET_SHAKE:
    case NANO7_SET_SOUND_CHECK:
    case NANO7_SET_EQ:
        say(@"com.apple.mobileipod-prefsChanged");
        break;
    case NANO7_SET_CAPTIONS:
        say(@"com.apple.iapd.videoout.SettingsChanged");
        break;
    case NANO7_SET_24_HOURS:
        say(@"AppleTimePreferencesChangedNotification");
        say(@"SignificantTimeChangeNotification");
        break;
    case NANO7_SET_SLIDE_TIME:
    case NANO7_SET_SLIDE_REPEAT:
    case NANO7_SET_SLIDE_SHUFFLE:
        say(@"com.apple.mobileslideshow.PreferenceChanged");
        break;
    case NANO7_SET_MILES:
    case NANO7_SET_VOICE:
    case NANO7_SET_WEIGHT:
    case NANO7_SET_SONG_LO:
    case NANO7_SET_SONG_HI:
        say(@"com.apple.nike-prefsChanged");
        break;
    }
}

/* private classes: rather without one setting than without the nano */
static int32_t safely(int i, int32_t v, BOOL write)
{
    @try {
        if (!write) {
            return ofIos(i, v);
        }
        toIos(i, v);
    } @catch (NSException *e) {
        NSLog(@"setting %d: %@", i, e);
    }
    return UNKNOWN;
}

/* what iOS says when one of its own changed */
static const struct { NSString *name; uint32_t sets; } g_says[] = {
    { @"com.apple.mobileipod-prefsChanged",
      BIT(NANO7_SET_SHAKE) | BIT(NANO7_SET_SOUND_CHECK) | BIT(NANO7_SET_EQ) },
    { @"com.apple.mobileslideshow.PreferenceChanged",
      BIT(NANO7_SET_SLIDE_TIME) | BIT(NANO7_SET_SLIDE_REPEAT) |
      BIT(NANO7_SET_SLIDE_SHUFFLE) },
    { @"com.apple.iapd.videoout.SettingsChanged", BIT(NANO7_SET_CAPTIONS) },
    { @"AppleTimePreferencesChangedNotification", BIT(NANO7_SET_24_HOURS) },
    { @"SignificantTimeChangeNotification", BIT(NANO7_SET_ZONE) },
    { @"com.apple.accessibility.monoaudio.status", BIT(NANO7_SET_MONO) },
    { @"com.apple.accessibility.wob.status", BIT(NANO7_SET_INVERT) },
    { @"com.apple.nike-prefsChanged",
      BIT(NANO7_SET_MILES) | BIT(NANO7_SET_VOICE) | BIT(NANO7_SET_WEIGHT) |
      BIT(NANO7_SET_SONG_LO) | BIT(NANO7_SET_SONG_HI) },
};

static void heard(CFNotificationCenterRef c, void *me, CFStringRef name,
                  const void *object, CFDictionaryRef info)
{
    for (unsigned i = 0; i < sizeof(g_says) / sizeof(g_says[0]); i++) {
        if ([g_says[i].name isEqual:(NSString *)name]) {
            g_look |= g_says[i].sets;
        }
    }
}

@interface NanoSettings : NSObject
@end
@implementation NanoSettings
+ (void)bluetooth:(NSNotification *)n
{
    g_look |= BIT(NANO7_SET_BLUETOOTH);
}
@end

static void start(void)
{
    NSNotificationCenter *c = [NSNotificationCenter defaultCenter];

    for (unsigned i = 0; i < sizeof(g_says) / sizeof(g_says[0]); i++) {
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), g_says, heard,
            (CFStringRef)g_says[i].name, NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
    }
    [c addObserver:[NanoSettings class] selector:@selector(bluetooth:)
              name:@"BluetoothAvailabilityChangedNotification" object:nil];
    [c addObserver:[NanoSettings class] selector:@selector(bluetooth:)
              name:@"BluetoothPowerChangedNotification" object:nil];
}

void nano_settings_reset(void)
{
    for (int i = 0; i < NANO7_SETS; i++) {
        g_both[i] = UNKNOWN;
    }
    g_look = ALL;
    g_sent = 0;
}

void nano_settings_look(void)
{
    g_look = ALL;
}

void nano_settings_tick(Nano7Link *l)
{
    uint32_t want = 0, look, changed = 0;
    int32_t now[NANO7_SETS];
    struct stat st;
    int i;

    if (__atomic_load_n(&l->g_sack, __ATOMIC_ACQUIRE) != l->h_sseq) {
        return;                             /* the nano is at it */
    }
    if (!g_up) {
        g_up = 1;
        nano_settings_reset();
        start();
    }
    if (!stat(NANO_LISTS, &st) &&
        (st.st_ino != g_lists.st_ino ||
         st.st_mtimespec.tv_sec != g_lists.st_mtimespec.tv_sec)) {
        g_lists = st;               /* it may have iOS's PowerSong now */
        g_look |= BIT(NANO7_SET_SONG_LO) | BIT(NANO7_SET_SONG_HI);
    }
    memcpy(now, l->g_set, sizeof(now));     /* they can change meanwhile */
    g_song = (uint64_t)(uint32_t)now[NANO7_SET_SONG_HI] << 32 |
             (uint32_t)now[NANO7_SET_SONG_LO];
    for (i = 0; i < NANO7_SETS; i++) {
        int32_t v = now[i];

        if (v == UNKNOWN) {                 /* the OS starts (again) */
            g_both[i] = UNKNOWN;
            g_look |= BIT(i);
        } else if (g_sent & BIT(i)) {
            g_both[i] = v;                  /* even if it would not */
        } else if (g_both[i] != UNKNOWN && v != g_both[i]) {
            g_both[i] = v;
            safely(i, v, YES);
            changed |= BIT(i);
            g_look &= ~BIT(i);
        }
    }
    g_sent = 0;
    if (changed && [[UIApplication sharedApplication] applicationState] ==
                   UIApplicationStateActive) {
        nano_app_end("Preferences");
    }
    look = g_look;
    g_look = 0;
    for (i = 0; look && i < NANO7_SETS; i++) {
        int32_t nano = now[i], v;

        if (!(look & BIT(i))) {
            continue;
        }
        if (nano == UNKNOWN) {
            g_look |= BIT(i);               /* when it is there */
            continue;
        }
        v = safely(i, nano, NO);
        if (v == UNKNOWN) {                 /* what the nano has may stay */
            v = nano;
        }
        l->h_set[i] = v;                    /* a song needs both its halves */
        if (v == g_both[i]) {
            continue;
        }
        g_both[i] = v;
        if (v != nano) {
            want |= BIT(i);
        }
    }
    if (want) {
        l->h_smask = g_sent = want;
        __atomic_store_n(&l->h_sseq, l->h_sseq + 1, __ATOMIC_RELEASE);
    }
}
