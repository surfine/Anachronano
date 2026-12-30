// SPDX-License-Identifier: MIT
/*
 * memos.m -- the voice memos recorded, deleted or given another label on the
 * nano, done to iOS's recordings, and its workouts, done to iOS's Nike + iPod.
 *
 * pixosync puts iOS's recordings into the nano's folder /Recordings, as
 * "YYYYMMDD HHMMSS[ <label>].m4a", and notes them in gen-<id>/memos; DIR/memos
 * says what lies there now, and when that was done (nano7_lists.c).
 * DIR/memos.done has the last of each that has been seen to, whatever library
 * the nano had then:
 *
 *   N7MEMOS1 done
 *   memo <name>\t<time>            has this label now
 *   gone <date and time>\t<time>   has been deleted
 *
 * One that was recorded on the nano is in DIR/rec, under its name there
 * (nano7_media.c).  iOS gets it, and DIR/memos.own notes it as gen-<id>/memos
 * does, for as long as the nano may have its own copy still:
 *
 *   N7MEMOS1 own
 *   memo <name>\t<size> <time>\t<iOS's file>\t<when that was done>
 *
 * and, of a workout, \t<sumOf() the nano's file>: iOS cannot read all that is
 * in there.  \tmore: what iOS has of that name is longer; it ended twice, the
 * nano was in an older state the second time.  0 instead: iOS is about to get
 * the second one.  <time> is 0 when iOS could not take it.
 *
 * What was changed in iOS as well stays as it is there: another label, or a
 * recording that is not the same any more.  One that is deleted stays in
 * DIR/memos.old for a while; iOS itself has nothing to bring it back.
 *
 * A workout stands in the same files, with its name on both sides,
 * "YYYY-MM-DD HH;MM;SS.xml".  iOS has a folder for each sensor, by its number,
 * and shows what its database has of them.  The nano's have its own number.
 *
 * The work is done with iOS's own components, in a process of its own (this
 * app with --memos): it takes some memory, and gives it back this way.
 *
 * Labels and deletions only when the file "stats-on" exists, as in stats.m.
 * What was recorded on the nano goes to iOS in any case: the next library
 * takes it away from the nano.
 *
 * MRC, iOS 5.1 APIs.
 */
#import <UIKit/UIKit.h>
#import <AudioToolbox/AudioToolbox.h>
#include <dirent.h>
#include <dlfcn.h>
#include <spawn.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <unistd.h>
#include <objc/runtime.h>
#import "memos.h"
#import "stats.h"
#import "watch.h"

#define MEMOS       NANO_MEDIA_DIR "memos"
#define DONE        NANO_MEDIA_DIR "memos.done"
#define OLD         NANO_MEDIA_DIR "memos.old"
#define REC         NANO_MEDIA_DIR "rec"
#define OURS        NANO_MEDIA_DIR "memos.own"
#define LOCK        NANO_MEDIA_DIR "memos.lock"
#define RECORDINGS  "/var/mobile/Media/Recordings"
#define OLD_DAYS    30
#define OURS_DAYS   90
#define OLD_SIZE    (64 << 20)      /* all of them */
#define KEY         15              /* "YYYYMMDD HHMMSS" */
#define RUN_KEY     19              /* "YYYY-MM-DD HH;MM;SS" */
#define LOOK        2               /* ticks */
#define SOON        (5 * 4)
#define AGAIN       (30 * 4)
#define TRIES       3
#define LEAVE       150             /* looks, one in two seconds */
#define LATER       1               /* the helper's exit status */
#define LONGEST     300             /* s: the helper may be at one of them */
#define FRAMEWORK   "/System/Library/PrivateFrameworks/VoiceMemos.framework/" \
                    "VoiceMemos"
#define APP         "VoiceMemos"
#define SPORTS      "/System/Library/PrivateFrameworks/" \
                    "SportsWorkout.framework/SportsWorkout"
#define SPORTS_APP  "Nike"
#define SPORTS_ID   "com.apple.nike"
#define TRAINER     "/var/mobile/Media/iTunes_Control/Device/Trainer/"
#define RUNS        TRAINER "Workouts/Empeds"
#define RUN_LOCK    TRAINER "com.apple.nike.RunWorkoutLockFile"
#define SPRINGBOARD "/System/Library/PrivateFrameworks/" \
                    "SpringBoardServices.framework/SpringBoardServices"

extern char **environ;
int proc_pidinfo(int pid, int flavor, uint64_t arg, void *buf, int size);
int proc_pidfdinfo(int pid, int fd, int flavor, void *buf, int size);

@interface NSObject (NanoRecordings)
+ (id)sharedModel;
- (NSArray *)recordings;
- (id)insertRecordingWithAudioFile:(NSString *)path duration:(double)s
                              date:(NSDate *)date;
- (void)deleteRecording:(id)r;
- (void)saveIfNecessary;
- (unsigned)labelPreset;
- (void)setLabelPreset:(unsigned)k;
- (id)managedObjectContext;
- (BOOL)hasChanges;
/* the workouts */
+ (id)sharedDataController;
+ (NSDictionary *)dictionaryForWorkoutFileAtURL:(NSURL *)url;
- (void)_importWorkoutFilesFromDirectory:(NSString *)dir;
- (NSArray *)_entitiesOfTypeName:(NSString *)type
                 forPropertyName:(NSString *)name values:(NSArray *)values;
- (void)deleteWorkoutForGUID:(NSString *)guid;
- (NSString *)guid;
- (NSString *)sensorSerialNumber;
- (void)setSensorSerialNumber:(NSString *)number;
- (BOOL)save:(NSError **)error;
@end

/* iOS's labels as the nano calls them */
static const char *const g_label[] = { "", "Podcast", "Interview", "Lecture",
                                       "Idea", "Meeting", "Memo" };
#define LABELS  (sizeof(g_label) / sizeof(g_label[0]))
#define OWN     LABELS              /* a text of the user's */

/* how much of a name, or of a line below, says which one it is */
static NSUInteger keyOf(NSString *name)
{
    return [name length] > 4 && [name characterAtIndex:4] == '-' ? RUN_KEY :
                                                                   KEY;
}

/* key -> "<name>\t<time>" ("<key>\t<time>": deleted), in the library's
 * "<name>\t<size> <time>\t<iOS's file>".  nil: there is no such file, or it
 * cannot be read; whole: it must have its end. */
static NSMutableDictionary *linesOf(NSString *path, NSString **what, BOOL whole)
{
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    NSArray *a = [[NSString stringWithContentsOfFile:path
                                            encoding:NSUTF8StringEncoding
                                               error:NULL]
                  componentsSeparatedByString:@"\n"];

    if (![a count] || ![[a objectAtIndex:0] hasPrefix:@"N7MEMOS1 "] ||
        (whole && ![a containsObject:@"end"])) {
        return nil;
    }
    *what = [[a objectAtIndex:0] substringFromIndex:9];
    for (NSString *l in a) {
        if ([l hasPrefix:@"memo "] || [l hasPrefix:@"gone "]) {
            l = [l substringFromIndex:5];
            if ([l length] >= keyOf(l)) {
                [d setObject:l forKey:[l substringToIndex:keyOf(l)]];
            }
        }
    }
    return d;
}

/* one of the parts of such a line */
static NSString *part(NSString *line, NSUInteger i)
{
    NSArray *a = [line componentsSeparatedByString:@"\t"];

    return i < [a count] ? [a objectAtIndex:i] : @"";
}

static NSString *nameOf(NSString *line)
{
    return part(line, 0);
}

static long long timeOf(NSString *line)
{
    return [part(line, 1) longLongValue];
}

/* it has been deleted */
static BOOL gone(NSString *line)
{
    return line && [nameOf(line) length] == keyOf(line);
}

static NSString *labelOf(NSString *name)
{
    return [[[name stringByDeletingPathExtension] substringFromIndex:KEY]
            stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceCharacterSet]];
}

/* What was done on the nano and has not been seen to; nil: nothing can be
 * said now.  given, done: as in the files. */
static NSDictionary *changes(NSDictionary **given, NSMutableDictionary **done)
{
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    NSString *lib = nil, *of;
    NSDictionary *now = linesOf(@MEMOS, &lib, YES);

    *done = linesOf(@DONE, &of, NO);
    if (!now || (!*done && !access(DONE, F_OK))) {
        return nil;
    }
    if (!*done) {
        *done = [NSMutableDictionary dictionary];
    }
    *given = linesOf(@OURS, &of, NO);
    if (!*given) {
        *given = [NSMutableDictionary dictionary];
    }
    [(NSMutableDictionary *)*given addEntriesFromDictionary:
        linesOf([NSString stringWithFormat:@NANO_MEDIA_DIR "gen-%@/memos", lib],
                &of, NO)];
    for (NSString *key in now) {
        NSString *l = [now objectForKey:key];

        if (timeOf(l) > timeOf([*done objectForKey:key])) {
            [out setObject:l forKey:key];
        }
    }
    return out;
}

/* the voice memos of them, or the workouts */
static NSDictionary *only(NSDictionary *d, BOOL runs)
{
    NSMutableDictionary *out = [NSMutableDictionary dictionary];

    for (NSString *key in d) {
        if ((keyOf(key) == RUN_KEY) == runs) {
            [out setObject:[d objectForKey:key] forKey:key];
        }
    }
    return out;
}

static BOOL allowed(void)
{
    return !access(NANO_STATS_ALLOWED, F_OK);
}

/* a recording that has only just begun on the nano is nothing to iOS yet */
static BOOL news(void)
{
    NSDictionary *given;
    NSMutableDictionary *done;

    for (NSString *key in changes(&given, &done)) {
        if ([given objectForKey:key]) {
            return YES;
        }
    }
    return NO;
}

static BOOL note(NSDictionary *done)
{
    NSMutableString *s = [NSMutableString stringWithString:@"N7MEMOS1 done\n"];

    for (NSString *key in done) {
        NSString *l = [done objectForKey:key];

        [s appendFormat:@"%s %@\n", gone(l) ? "gone" : "memo", l];
    }
    return [s writeToFile:@DONE atomically:YES encoding:NSUTF8StringEncoding
                    error:NULL];
}

/* what was recorded on the nano and iOS does not have yet */
static NSArray *recorded(void)
{
    NSMutableArray *a = [NSMutableArray array];

    for (NSString *f in [[NSFileManager defaultManager]
                         contentsOfDirectoryAtPath:@REC error:NULL]) {
        if ([f length] > keyOf(f) && ![f hasPrefix:@"."] &&
            (keyOf(f) == KEY ||
             [[f substringFromIndex:RUN_KEY] isEqualToString:@".xml"])) {
            [a addObject:f];
        }
    }
    return a;
}

/* one of iOS's own apps is on the screen: they do not see what others change */
static BOOL onScreen(void)
{
    void *h = dlopen(SPRINGBOARD, RTLD_LAZY);
    NSString *(*front)(void) =
        h ? dlsym(h, "SBSCopyFrontmostApplicationDisplayIdentifier") : NULL;
    NSString *app = front ? [front() autorelease] : nil;

    return [app hasSuffix:@"." APP] || [app isEqualToString:@SPORTS_ID];
}

/* ------------------------------------------------- the process with iOS --- */

/* as pixosync writes a label into a name (memo_text there) */
static NSString *textOf(NSString *s)
{
    NSMutableCharacterSet *not = [[[NSCharacterSet controlCharacterSet]
                                   mutableCopy] autorelease];

    [not addCharactersInString:@"\"*/:<>?\\|"];
    s = [[s componentsSeparatedByCharactersInSet:not]
         componentsJoinedByString:@" "];
    while ([s lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 100) {
        s = [s substringToIndex:[s length] - 1];
    }
    return [s stringByTrimmingCharactersInSet:
            [NSCharacterSet characterSetWithCharactersInString:@" ."]];
}

static NSString *iosLabel(id r)
{
    unsigned k = [r labelPreset];
    NSString *own = [r valueForKey:@"customLabel"];

    return k < LABELS ? [NSString stringWithUTF8String:g_label[k]] :
           own ? textOf(own) : @"";
}

/* a recording is being made: somebody is writing one of the files */
static BOOL records(void)
{
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_UID, getuid() };
    struct { int fd; unsigned type; } fds[256];
    struct kinfo_proc *p;
    BOOL yes = NO;
    size_t n = 0;

    if (sysctl(mib, 4, NULL, &n, NULL, 0) || !(p = malloc(n += 4096))) {
        return YES;
    }
    if (sysctl(mib, 4, p, &n, NULL, 0)) {
        n = 0;
        yes = YES;
    }
    for (size_t i = 0; i < n / sizeof(*p); i++) {
        int pid = p[i].kp_proc.p_pid, k;

        k = proc_pidinfo(pid, 1 /* PROC_PIDLISTFDS */, 0, fds, sizeof(fds));
        for (k = k / (int)sizeof(fds[0]); k-- > 0;) {
            union {
                uint32_t flags;         /* of the open file, these first */
                char c[4096];
            } info;
            int l = proc_pidfdinfo(pid, fds[k].fd,
                                   2 /* PROC_PIDFDVNODEPATHINFO */, &info,
                                   sizeof(info));

            /* the path comes last */
            if (l > 1024 && l <= (int)sizeof(info) && (info.flags & FWRITE)) {
                info.c[l - 1] = 0;
                yes |= strstr(info.c + l - 1024, "/Recordings/") &&
                       strstr(info.c + l - 1024, ".m4a");
            }
        }
    }
    free(p);
    return yes;
}

/* where a file of iOS's is: a workout is moved when it has been sent to Nike */
static NSString *placeOf(NSString *f)
{
    NSString *to = [f stringByReplacingOccurrencesOfString:@"/latest/"
                                                withString:@"/synched/"];
    NSFileManager *m = [NSFileManager defaultManager];

    return ![m fileExistsAtPath:f] && [m fileExistsAtPath:to] ? to : f;
}

static NSString *fileOf(NSString *line)
{
    return placeOf(part(line, 2));
}

/* the file, and its size and time, are what the nano was given */
static BOOL sameFile(NSString *line)
{
    struct stat st;

    return !stat([fileOf(line) fileSystemRepresentation], &st) &&
           [part(line, 1) isEqualToString:
            [NSString stringWithFormat:@"%lld %ld", (long long)st.st_size,
             (long)st.st_mtimespec.tv_sec]];
}

/* one more name for the file, so that it is still there afterwards */
static BOOL keep(NSString *file, NSString *name)
{
    NSString *to = [@OLD "/" stringByAppendingString:name];

    mkdir(OLD, 0755);
    unlink([to fileSystemRepresentation]);
    return !link([file fileSystemRepresentation],
                 [to fileSystemRepresentation]);
}

static BOOL keepFile(NSString *line)
{
    return keep(fileOf(line), nameOf(line));
}

static void setLabel(id r, NSString *label)
{
    unsigned k = 0;

    while (k < LABELS && strcmp([label UTF8String], g_label[k])) {
        k++;
    }
    [r setValue:k == OWN ? label : nil forKey:@"customLabel"];
    [r setLabelPreset:k];
}

static double lengthOf(NSString *path)
{
    AudioFileID f;
    Float64 s = 0;
    UInt32 n = sizeof(s);

    if (AudioFileOpenURL((CFURLRef)[NSURL fileURLWithPath:path],
                         kAudioFileReadPermission, 0, &f)) {
        return 0;
    }
    AudioFileGetProperty(f, kAudioFilePropertyEstimatedDuration, &n, &s);
    AudioFileClose(f);
    return s;
}

/* by the file's name; iOS calls its own ones the same */
static id recordingOf(id model, NSString *file)
{
    for (id r in [model recordings]) {
        if ([[[r valueForKey:@"path"] lastPathComponent]
             isEqualToString:file]) {
            return r;
        }
    }
    return nil;
}

static BOOL noteOurs(NSDictionary *ours, NSDictionary *now)
{
    NSMutableString *s = [NSMutableString stringWithString:@"N7MEMOS1 own\n"];

    for (NSString *key in ours) {
        NSString *l = [ours objectForKey:key];

        if ([now objectForKey:key] ||
            time(NULL) - [part(l, 3) longLongValue] < OURS_DAYS * 86400) {
            [s appendFormat:@"memo %@\n", l];
        }
    }
    return [s writeToFile:@OURS atomically:YES encoding:NSUTF8StringEncoding
                    error:NULL];
}

static BOOL equal(NSString *a, NSString *b)
{
    NSData *x = [NSData dataWithContentsOfMappedFile:a];

    return x && [x isEqualToData:[NSData dataWithContentsOfMappedFile:b]];
}

/* did the last change to r's list get to the disk? */
static BOOL saved(id model, id r)
{
    id context = [r managedObjectContext];

    [model saveIfNecessary];
    return ![context hasChanges];
}

/* The nano's recording f goes to iOS.  Whenever this ends in the middle, the
 * file in DIR/rec is the last to go, and the next time finds the others. */
static BOOL import(id model, NSString *f, NSDictionary *now,
                   NSMutableDictionary *ours)
{
    NSString *key = [f substringToIndex:KEY], *l = [now objectForKey:key];
    NSString *from = [@REC "/" stringByAppendingString:f], *to, *is;
    NSString *old = [@OLD "/" stringByAppendingString:f];
    NSString *was = [ours objectForKey:key];
    const char *here = [from fileSystemRepresentation], *there;
    struct tm t = { .tm_isdst = -1 };
    struct stat a, b;
    char name[32];
    time_t when;
    id r;

    if (sscanf([key UTF8String], "%4d%2d%2d %2d%2d%2d", &t.tm_year, &t.tm_mon,
               &t.tm_mday, &t.tm_hour, &t.tm_min, &t.tm_sec) != 6 ||
        stat(here, &a)) {
        return NO;
    }
    t.tm_year -= 1900;
    t.tm_mon--;
    /* iOS has another one of that second when the clock was set back */
    for (when = mktime(&t);; when++) {
        localtime_r(&when, &t);
        strftime(name, sizeof(name), "%Y%m%d %H%M%S.m4a", &t);
        to = [NSString stringWithFormat:@RECORDINGS "/%s", name];
        there = [to fileSystemRepresentation];
        if (stat(there, &b) || a.st_ino == b.st_ino) {
            break;
        }
        if (equal(from, to)) {
            return !unlink(here);
        }
    }
    r = recordingOf(model, [to lastPathComponent]);
    if (!r && was && [part(was, 1) longLongValue] == a.st_size) {
        return !unlink(here);               /* iOS had it, and deleted it */
    }
    if (gone(l) && !r) {                    /* deleted there since */
        mkdir(OLD, 0755);
        return !rename(here, [old fileSystemRepresentation]);
    }
    is = l && !gone(l) ? nameOf(l) : f;     /* or it is, when it is noted */
    if (!r && lengthOf(from) <= 0) {        /* nothing iOS could play */
        mkdir(OLD, 0755);
        [ours setObject:[NSString stringWithFormat:@"%@\t%lld 0\t%@\t%ld",
                         is, (long long)a.st_size, old, time(NULL)]
                 forKey:key];
        return noteOurs(ours, now) &&
               !rename(here, [old fileSystemRepresentation]);
    }
    mkdir(RECORDINGS, 0755);
    if (link(here, there) && errno != EEXIST) {
        return NO;
    }
    if (!r) {
        r = [model insertRecordingWithAudioFile:to duration:lengthOf(from) date:
             [NSDate dateWithTimeIntervalSince1970:when]];
        if (r) {
            setLabel(r, labelOf(is));
        }
        if (!r || !saved(model, r)) {
            if (r) {
                [model deleteRecording:r];
            }
            unlink(there);
            return NO;
        }
    }
    if (stat(there, &b)) {
        return NO;
    }
    [ours setObject:[NSString stringWithFormat:@"%@\t%lld %ld\t%@\t%ld", is,
                     (long long)b.st_size, (long)b.st_mtimespec.tv_sec, to,
                     time(NULL)]
             forKey:key];
    return noteOurs(ours, now) && !unlink(here);
}

/* the voice memos; new: from the nano.  NO: not now */
static BOOL memos(NSArray *new, BOOL may)
{
    NSDictionary *given = nil, *todo;
    NSMutableDictionary *done = nil;
    NSMutableArray *away = [NSMutableArray array];
    NSArray *all;
    BOOL ok = YES;
    id model;

    if (!dlopen(FRAMEWORK, RTLD_NOW) || records()) {
        return NO;
    }
    nano_app_end(APP);
    model = [objc_getClass("RCSavedRecordingsModel") sharedModel];
    if (!model) {
        return NO;
    }
    if ([new count]) {
        NSString *of;
        NSDictionary *now = linesOf(@MEMOS, &of, YES);
        NSMutableDictionary *ours = linesOf(@OURS, &of, NO);

        ours = ours ? ours : [NSMutableDictionary dictionary];
        for (NSString *f in new) {
            alarm(LONGEST);
            ok &= import(model, f, now, ours);
        }
    }
    todo = may ? only(changes(&given, &done), NO) : nil;
    all = [NSArray arrayWithArray:[model recordings]];
    for (NSString *key in todo) {
        NSString *want = [todo objectForKey:key];
        NSString *had = [done objectForKey:key];
        NSString *line = [given objectForKey:key];
        NSString *file = [part(line, 2) lastPathComponent];

        [done setObject:want forKey:key];
        for (id r in line ? all : nil) {
            NSString *is, *label = labelOf(nameOf(want));

            if (![[[r valueForKey:@"path"] lastPathComponent]
                  isEqualToString:file]) {
                continue;
            }
            is = iosLabel(r);
            if (![is isEqualToString:labelOf(nameOf(line))] &&
                !(had && !gone(had) &&
                  [is isEqualToString:labelOf(nameOf(had))])) {
                break;                  /* iOS has given it another one */
            }
            if (gone(want)) {
                if (access([part(line, 2) fileSystemRepresentation], F_OK) ||
                    (sameFile(line) && keepFile(line))) {
                    [away addObject:r];
                }
            } else if (![is isEqualToString:label]) {
                setLabel(r, label);
            }
            break;
        }
    }
    for (id r in away) {
        [model deleteRecording:r];
    }
    return (!may || (saved(model, [all lastObject]) && note(done))) && ok;
}

/* what iOS's database has of the workout in the file */
static id workoutOf(id data, NSString *file)
{
    return [[data _entitiesOfTypeName:@"SWRunWorkoutRecord"
                      forPropertyName:@"xmlFileName"
                               values:[NSArray arrayWithObject:file]]
            lastObject];
}

/* somebody runs with it now: it is not to be ended */
static BOOL running(void)
{
    int fd = open(RUN_LOCK, O_RDONLY);
    BOOL yes = fd >= 0 && flock(fd, LOCK_EX | LOCK_NB);

    if (fd >= 0) {
        close(fd);
    }
    return yes;
}

/* Its database is opened and used on a queue of its own. */
static void onQueue(id data, void (^what)(void))
{
    dispatch_queue_t q = NULL;

    object_getInstanceVariable(data, "_dispatchQueue", (void **)&q);
    if (q) {
        dispatch_sync(q, what);
    } else {
        what();
    }
}

/* the number of the sensor, or, where the nano has counted steps, its own */
static NSString *numberOf(NSString *xml)
{
    static NSString *const tag[] = { @"empedID>", @"serialNumber>" };

    for (int i = 0; i < 2; i++) {
        NSArray *a = [xml componentsSeparatedByString:tag[i]];
        NSString *n = [a count] == 3 ? [a objectAtIndex:1] : @"";

        n = [n hasSuffix:@"</"] ? [n substringToIndex:[n length] - 2] : @"";
        if ([n length] && [n length] < 40 && ![n hasPrefix:@"."] &&
            ![n rangeOfString:@"/"].length) {
            return n;
        }
    }
    return nil;
}

/* The nano's file as iOS 5 can read it: that ends a program at a kind of data
 * it does not know, and the nano has more of them. */
static NSString *readable(NSString *xml)
{
    static NSString *const known[] = { @"distance", @"heartrate",
                                       @"locationLatitude",
                                       @"locationLongitude" };
    NSMutableString *out = [NSMutableString string];
    NSArray *a = [xml componentsSeparatedByString:@"<extendedData "];

    for (NSString *s in a) {
        BOOL keep = s == [a objectAtIndex:0];
        NSRange end = [s rangeOfString:@"</extendedData>"];

        for (int i = 0; i < 4 && !keep; i++) {
            keep = [s hasPrefix:[NSString stringWithFormat:@"dataType=\"%@\"",
                                 known[i]]];
            if (keep) {
                [out appendString:@"<extendedData "];
            }
        }
        if (keep) {
            [out appendString:s];
        } else if (end.length) {
            [out appendString:[s substringFromIndex:NSMaxRange(end)]];
        }
    }
    return out;
}

static NSString *contentsOf(NSString *file)
{
    return [NSString stringWithContentsOfFile:file encoding:NSUTF8StringEncoding
                                        error:NULL];
}

/* where iOS has a workout of the nano's before it is sent to Nike; nil: it has
 * no number */
static NSString *latest(NSString *f, NSString *xml)
{
    NSString *number = numberOf(xml);

    return number ? [NSString stringWithFormat:@RUNS "/%@/latest/%@", number, f]
                  : nil;
}

/* The nano's file as nano7_media.c looks for it: one that has ended twice, the
 * second time from an older state, can be as large as before. */
static NSString *sumOf(NSData *d)
{
    const uint8_t *b = [d bytes];
    uint32_t h = 2166136261u;           /* FNV-1a */

    for (NSUInteger i = 0; i < [d length]; i++) {
        h = (h ^ b[i]) * 16777619;
    }
    return [NSString stringWithFormat:@"%lu.%08x", (unsigned long)[d length],
            h];
}

/* for how long it went on, ms: the first number of that kind in there */
static long long lasted(NSString *xml)
{
    NSRange r = [xml rangeOfString:@"<duration>"];

    return r.length ? [[xml substringFromIndex:NSMaxRange(r)] longLongValue] :
                      0;
}

/* All of it is at `to' then, or nothing: iOS takes whatever it finds there, a
 * file that is only being written, too. */
static BOOL put(NSString *text, NSString *to)
{
    [[NSFileManager defaultManager]
        createDirectoryAtPath:[to stringByDeletingLastPathComponent]
        withIntermediateDirectories:YES attributes:nil error:NULL];
    return [text writeToFile:@REC "/.new" atomically:NO
                    encoding:NSUTF8StringEncoding error:NULL] &&
           !rename(REC "/.new", [to fileSystemRepresentation]);
}

/* Some files end the process that shows them to iOS, or iOS says nothing and
 * does not take them.  One more byte in here each time; not when somebody else
 * has ended it. */
static char g_mark[1024];

static void failed(void)
{
    int fd = g_mark[0] ? open(g_mark, O_WRONLY | O_CREAT | O_APPEND, 0644) : -1;

    if (fd >= 0) {
        write(fd, "", 1);
        close(fd);
    }
    g_mark[0] = 0;
}

static void ended(int sig)
{
    failed();
    signal(sig, SIG_DFL);
    raise(sig);
}

static BOOL inIos(id data, NSString *f)
{
    __block BOOL has = NO;

    onQueue(data, ^{
        has = workoutOf(data, f) != nil;
    });
    return has;
}

static void removeRun(id data, NSString *f, NSString *file)
{
    __block NSString *guid = nil;

    onQueue(data, ^{
        guid = [[workoutOf(data, f) guid] copy];
    });
    if (guid) {
        [data deleteWorkoutForGUID:guid];
        onQueue(data, ^{ });                /* it is deleted */
        [guid release];
    }
    unlink([file fileSystemRepresentation]);
}

/* as import(), of the nano's workout f */
static BOOL importRun(id data, NSString *f, NSDictionary *now,
                      NSMutableDictionary *ours)
{
    NSString *key = [f substringToIndex:RUN_KEY];
    NSString *was = [ours objectForKey:key], *more = @"";
    NSString *from = [@REC "/" stringByAppendingString:f], *to;
    NSString *old = [@OLD "/" stringByAppendingString:f];
    NSString *mark = [@REC "/." stringByAppendingString:f];
    /* read once: the nano may end it again at any time */
    NSData *d = [NSData dataWithContentsOfFile:from];
    NSString *xml = [[[NSString alloc] initWithData:d
                                           encoding:NSUTF8StringEncoding]
                     autorelease];
    NSString *in = latest(f, xml), *sum = sumOf(d), *less = nil;
    const char *here = [from fileSystemRepresentation];
    BOOL has = in && inIos(data, f);
    long long bad = 0;
    BOOL no = [part(was, 1) hasSuffix:@" 0"];
    __block BOOL ok = NO;
    struct stat a, b;

    if (stat(here, &a)) {
        return NO;
    }
    if (has && (access([placeOf(in) fileSystemRepresentation], F_OK) ||
                [part(was, 4) isEqualToString:@"0"])) {
        /* This was ended while a longer one took its place.  iOS shows what is
         * in its database, and that may be of the shorter one. */
        removeRun(data, f, in);
        has = inIos(data, f);
    }
    if (!has && !no && [part(was, 4) isEqualToString:sum]) {
        return !unlink(here);               /* iOS had it, and deleted it */
    }
    if (!has && (gone([now objectForKey:key]) ||    /* deleted there since */
                 (no && [part(was, 4) isEqualToString:sum]))) {
        mkdir(OLD, 0755);
        return !rename(here, [old fileSystemRepresentation]);
    }
    if (!has && !stat([mark fileSystemRepresentation], &b)) {
        bad = b.st_size;
    }
    if (bad >= TRIES && bad < 2 * TRIES &&
        [part(was, 4) isEqualToString:@"0"]) {
        less = contentsOf(old);             /* then the shorter one again */
    }
    if (!in || (bad >= TRIES && !less)) {
        mkdir(OLD, 0755);                   /* nothing iOS could show */
        unlink([mark fileSystemRepresentation]);
        [ours setObject:[NSString stringWithFormat:@"%@\t%lld 0\t%@\t%ld\t%@",
                         f, (long long)a.st_size, old, time(NULL), sum]
                 forKey:key];
        return noteOurs(ours, now) &&
               !rename(here, [old fileSystemRepresentation]);
    }
    xml = less ? less : readable(xml);
    to = has ? placeOf(in) : in;
    if (!has || access([to fileSystemRepresentation], F_OK)) {
        to = in;
        if (!put(xml, to)) {
            return NO;                      /* there is no room */
        }
    } else if ([to isEqualToString:in] &&
               ![xml isEqualToString:contentsOf(to)]) {
        /* It has ended once more: the nano was in a state from before that.
         * The longer one counts, of two alike the new one. */
        if (lasted(xml) >= lasted(contentsOf(to))) {
            if (was) {                      /* iOS has not got this one */
                [ours setObject:[NSString stringWithFormat:@"%@\t%@\t%@\t%@\t0",
                                 f, part(was, 1), part(was, 2), part(was, 3)]
                         forKey:key];
            }
            if (!keep(to, f) || !noteOurs(ours, now)) {
                return NO;
            }
            removeRun(data, f, to);
            return importRun(data, f, now, ours);
        }
        more = @"\tmore";
    }
    if (!has) {
        strlcpy(g_mark, [mark fileSystemRepresentation], sizeof(g_mark));
    }
    onQueue(data, ^{
        id r;

        if (!has) {
            [data _importWorkoutFilesFromDirectory:
                [to stringByDeletingLastPathComponent]];
        }
        r = workoutOf(data, f);
        if (!r) {
            failed();
            return;
        }
        if (![[r sensorSerialNumber] length]) { /* iOS finds the file by it */
            [r setSensorSerialNumber:numberOf(xml)];
        }
        ok = [[r managedObjectContext] save:NULL];
    });
    g_mark[0] = 0;
    if (!ok || stat([to fileSystemRepresentation], &b)) {
        return NO;
    }
    unlink([mark fileSystemRepresentation]);
    [ours setObject:[NSString stringWithFormat:
                     @"%@\t%lld %ld\t%@\t%ld\t%@%@", f, (long long)b.st_size,
                     (long)b.st_mtimespec.tv_sec, to, time(NULL), sum, more]
             forKey:key];
    return noteOurs(ours, now) &&
           !(less ? rename(here, [old fileSystemRepresentation]) :
                    unlink(here));
}

/* the workouts: they have no labels */
static BOOL workouts(NSArray *new, BOOL may)
{
    NSString *of;
    NSDictionary *now = linesOf(@MEMOS, &of, YES), *given = nil, *todo;
    NSMutableDictionary *ours = linesOf(@OURS, &of, NO), *done = nil;
    BOOL ok = YES;
    id data;

    if (running() || !dlopen(SPORTS, RTLD_NOW)) {
        return NO;
    }
    nano_app_end(SPORTS_APP);
    data = [objc_getClass("SWDataController") sharedDataController];
    if (!data) {
        return NO;
    }
    onQueue(data, ^{ });                    /* the database is open */
    ours = ours ? ours : [NSMutableDictionary dictionary];
    for (NSString *f in new) {      /* one that was not brought to an end */
        NSString *to = latest(f, contentsOf([@REC "/"
                                             stringByAppendingString:f]));

        if (to && !inIos(data, f)) {
            unlink([to fileSystemRepresentation]);
        }
    }
    for (NSString *f in new) {
        alarm(LONGEST);
        ok &= importRun(data, f, now, ours);
    }
    todo = may ? only(changes(&given, &done), YES) : nil;
    for (NSString *key in todo) {
        NSString *line = [given objectForKey:key];
        NSString *own = [ours objectForKey:key];    /* it may be newer */

        [done setObject:[todo objectForKey:key] forKey:key];
        if (line && gone([todo objectForKey:key]) &&
            (access([fileOf(line) fileSystemRepresentation], F_OK) ||
             ((sameFile(line) || (own && sameFile(own))) && keepFile(line)))) {
            removeRun(data, nameOf(line), fileOf(line));
        }
    }
    return (!may || note(done)) && ok;
}

/* NO: not now */
static BOOL work(void)
{
    BOOL ok = YES, may = allowed();

    for (int i = 0; i < 2; i++) {
        NSDictionary *given;
        NSMutableDictionary *done;
        NSDictionary *todo = may ? changes(&given, &done) :
                                   [NSDictionary dictionary];
        NSMutableArray *new = [NSMutableArray array];

        for (NSString *f in recorded()) {
            if ((keyOf(f) == RUN_KEY) == i) {
                [new addObject:f];
            }
        }
        if (!todo || ([todo count] && !note(done))) {
            return NO;
        }
        if ([only(todo, i) count] || [new count]) {
            ok &= !onScreen() && (i ? workouts : memos)(new, may);
        }
    }
    return ok;
}

int nano_memos_main(int argc, char **argv, int *status)
{
    static const int end[] = { SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGTRAP,
                               SIGFPE, SIGALRM };

    if (argc != 2 || strcmp(argv[1], "--memos")) {
        return 0;
    }
    for (int i = 0; i < (int)(sizeof(end) / sizeof(end[0])); i++) {
        signal(end[i], ended);
    }
    alarm(LONGEST);
    flock(open(LOCK, O_RDWR | O_CREAT, 0644), LOCK_EX); /* one at a time */
    alarm(LONGEST);
    @try {
        *status = work() ? 0 : LATER;
    } @catch (NSException *x) {
        failed();
        *status = LATER + 1;
    }
    return 1;
}

/* ------------------------------------------------------------- the app --- */

/* What was deleted long ago, or is too much, goes: the oldest first.  The last
 * one does not count: two hours of a voice memo are more than that. */
static void tidy(void)
{
    char p[1024], old[1024];
    struct dirent *e;
    struct stat st;
    long long size, one;
    time_t first, last;
    DIR *d;

    do {
        size = one = first = last = 0;
        d = opendir(OLD);
        while (d && (e = readdir(d))) {
            snprintf(p, sizeof(p), OLD "/%s", e->d_name);
            if (!lstat(p, &st) && S_ISREG(st.st_mode)) {
                size += st.st_size;
                if (st.st_ctime >= last) {
                    last = st.st_ctime;
                    one = st.st_size;
                }
                if (!first || st.st_ctime < first) {
                    first = st.st_ctime;
                    strcpy(old, p);
                }
            }
        }
        if (d) {
            closedir(d);
        }
    } while (first && (size - one > OLD_SIZE ||
                       time(NULL) - first > OLD_DAYS * 86400) && !unlink(old));
}

/* 0: it did not work */
static pid_t helper(void)
{
    char *argv[] = { (char *)[[[NSBundle mainBundle] executablePath]
                              fileSystemRepresentation],
                     (char *)"--memos", NULL };
    pid_t pid;

    return posix_spawn(&pid, argv[0], NULL, NULL, argv, environ) ? 0 : pid;
}

void nano_memos_leave(void)
{
    UIApplication *app = [UIApplication sharedApplication];
    int tries = 0;

    for (int i = 0; i < LEAVE && tries < TRIES; i++) {
        NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
        BOOL some = [recorded() count] > 0;
        pid_t pid;

        if (some && !onScreen() && !records() && (pid = helper())) {
            waitpid(pid, NULL, 0);
            some = [recorded() count] > 0;
            tries++;
        }
        [pool release];
        if (!some || [app applicationState] == UIApplicationStateActive) {
            break;                      /* the nano is back: the tick does it */
        }
        sleep(2);
    }
}

void nano_memos_tick(void)
{
    static BOOL tidied, again;
    static struct stat seen;        /* a new file each time; its time has whole
                                     * seconds only */
    static int wait, tries;
    static pid_t pid;
    NSAutoreleasePool *pool;
    struct stat st;
    BOOL some;
    int r = 0;

    if (pid) {
        if (waitpid(pid, &r, WNOHANG)) {
            pid = 0;
            if (r) {
                again = (WIFEXITED(r) && WEXITSTATUS(r) == LATER) ||
                        ++tries < TRIES;
                wait = AGAIN;
            }
        }
        return;
    }
    if (wait-- > 0) {
        return;
    }
    wait = LOOK;
    if (!tidied) {
        tidied = YES;
        tidy();
    }
    if (stat(MEMOS, &st) ||
        [[UIApplication sharedApplication] applicationState] !=
        UIApplicationStateActive) {     /* iOS's app may be on the screen */
        return;
    }
    if (st.st_ino != seen.st_ino ||
        st.st_mtimespec.tv_sec != seen.st_mtimespec.tv_sec) {
        seen = st;
        tries = 0;
        again = YES;
    }
    pool = [[NSAutoreleasePool alloc] init];
    some = tries < TRIES && [recorded() count];
    if (some || (again && allowed() && news())) {
        /* the one that records changes the library when it ends */
        pid = records() ? 0 : helper();
        wait = pid ? LOOK : SOON;
        again = !pid;
    } else {
        again = NO;
    }
    [pool release];
}
