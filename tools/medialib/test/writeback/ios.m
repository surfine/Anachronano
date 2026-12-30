// SPDX-License-Identifier: MIT
/* ios.m -- the app's side of the write-back: the real lists.m, stats.m and
 * memos.m with stand-ins for iOS's MusicLibrary and VoiceMemos on made-up
 * databases below ./media.  What they change is printed.  build.sh compiles
 * this once for each part; "ios lists|stats", "memos". */
#if defined(LISTS)
#include "lists.m"
BOOL test_lists(void) { return work(); }

#elif defined(STATS)
#include <dlfcn.h>
#define dlopen(a, b) RTLD_DEFAULT
#include "stats.m"
int nano_unity_has(unsigned long long p) { return 0; }
void test_stats(void) { work(); }

#elif defined(MEMOS)
#include <sys/param.h>
#include <dlfcn.h>
#include <sqlite3.h>
#define dlopen(a, b) ((void *)1)
#include "memos.m"
@implementation UIApplication
+ (UIApplication *)sharedApplication { return nil; }
- (UIApplicationState)applicationState { return 0; }
@end
void nano_app_end(const char *n) { }
static sqlite3 *db(void)
{
    static sqlite3 *d;

    if (!d) {
        sqlite3_open("media/Recordings/Recordings.db", &d);
    }
    return d;
}
static NSString *column(sqlite3_stmt *q, int i)
{
    const char *s = (const char *)sqlite3_column_text(q, i);

    return s ? [[NSString alloc] initWithUTF8String:s] : nil;
}
@interface Rec : NSObject {
@public
    int pk;
    unsigned k;
    NSString *path, *customLabel;
}
@end
@implementation Rec
- (id)valueForUndefinedKey:(NSString *)n { return nil; }
- (unsigned)labelPreset { return k; }
- (id)managedObjectContext { return nil; }      /* it saves at once */
- (void)setLabelPreset:(unsigned)n
{
    printf("  [iOS] %s: label %u -> %u\n", [[path lastPathComponent] UTF8String],
           k, n);
    k = n;
}
@end
@interface RCSavedRecordingsModel : NSObject { NSMutableArray *a; } @end
@implementation RCSavedRecordingsModel
+ (id)sharedModel
{
    static id m;

    return m ? m : (m = [self new]);
}
- (NSArray *)recordings
{
    sqlite3_stmt *q;

    if (a) {
        return a;
    }
    a = [NSMutableArray new];
    sqlite3_prepare_v2(db(), "select Z_PK,ZLABELPRESET,ZPATH,ZCUSTOMLABEL"
                       " from ZRECORDING", -1, &q, NULL);
    while (sqlite3_step(q) == SQLITE_ROW) {
        Rec *r = [Rec new];

        r->pk = sqlite3_column_int(q, 0);
        r->k = sqlite3_column_int(q, 1);
        r->path = column(q, 2);
        r->customLabel = column(q, 3);
        [a addObject:r];
    }
    sqlite3_finalize(q);
    return a;
}
- (void)deleteRecording:(Rec *)r
{
    char s[100];

    printf("  [iOS] deletes the recording %s\n",
           [[r->path lastPathComponent] UTF8String]);
    snprintf(s, sizeof(s), "delete from ZRECORDING where Z_PK=%d", r->pk);
    sqlite3_exec(db(), s, 0, 0, 0);
    unlink([r->path fileSystemRepresentation]);
    [a removeObject:r];
}
- (void)saveIfNecessary
{
    for (Rec *r in a) {
        sqlite3_stmt *q;

        sqlite3_prepare_v2(db(), "update ZRECORDING set ZLABELPRESET=?,"
                           " ZCUSTOMLABEL=? where Z_PK=?", -1, &q, NULL);
        sqlite3_bind_int(q, 1, r->k);
        sqlite3_bind_text(q, 2, [r->customLabel UTF8String], -1, NULL);
        sqlite3_bind_int(q, 3, r->pk);
        sqlite3_step(q);
        sqlite3_finalize(q);
    }
}
@end
int main(int c, char **v)
{
    NSAutoreleasePool *p = [NSAutoreleasePool new];
    char *a[] = { "x", "--memos", 0 };
    int st = -1;

    if (c > 1) {
        tidy();
    } else {
        nano_memos_main(2, a, &st);
        printf("  memos.m: %s\n", st ? "later" : "all taken");
    }
    [p release];
    return 0;
}

#else
#import <Foundation/Foundation.h>
#include <sqlite3.h>
#define DB "media/iTunes_Control/iTunes/MediaLibrary.sqlitedb"
#define P(n, v) NSString *const ML3##n = @v;
P(EntityPropertyPersistentID, "container_pid")
P(ContainerPropertyName, "name")
P(ContainerPropertyIsSaveable, "is_saveable")
P(ContainerPropertyIsSourceRemote, "is_src_remote")
P(ContainerPropertySmartIsDynamic, "smart_is_dynamic")
P(ContainerPropertySmartIsFolder, "smart_is_folder")
P(ContainerPropertySmartIsGenius, "smart_is_genius")
P(ContainerPropertySeedItemPersistentID, "seed")
P(ContainerPropertyDistinguishedKind, "distinguished_kind")
P(TrackPropertySkipCountUser, "skip_count_user")
P(TrackPropertyPlayCountUser, "play_count_user")
P(TrackPropertySkipCountRecent, "skip_count_recent")
P(TrackPropertyPlayCountRecent, "play_count_recent")
P(TrackPropertyDateSkipped, "date_skipped")
P(TrackPropertyDatePlayed, "date_played")
P(TrackPropertyHasBeenPlayed, "has_been_played")
P(TrackPropertyUserRating, "user_rating")
P(TrackPropertyBookmarkTime, "bookmark_time_ms")

/* one statement; its values are what ?1, ?2 stand for; the first column */
static id run(NSString *s, id a, id b)
{
    static sqlite3 *d;
    sqlite3_stmt *q;
    id v[2] = { a, b }, r = nil;

    if ((!d && sqlite3_open(DB, &d)) ||
        sqlite3_prepare_v2(d, [s UTF8String], -1, &q, NULL)) {
        printf("  sql: %s in %s\n", sqlite3_errmsg(d), [s UTF8String]);
        return nil;
    }
    for (int i = 0; i < 2; i++) {
        if ([v[i] isKindOfClass:[NSString class]]) {
            sqlite3_bind_text(q, i + 1, [v[i] UTF8String], -1, NULL);
        } else if ([v[i] isKindOfClass:[NSData class]]) {
            sqlite3_bind_blob(q, i + 1, [v[i] bytes], (int)[v[i] length], NULL);
        } else if (v[i]) {
            sqlite3_bind_int64(q, i + 1, [v[i] longLongValue]);
        }
    }
    if (sqlite3_step(q) == SQLITE_ROW) {
        r = sqlite3_column_type(q, 0) == SQLITE_TEXT ?
            (id)[NSString stringWithUTF8String:
                 (const char *)sqlite3_column_text(q, 0)] :
            (id)[NSNumber numberWithLongLong:sqlite3_column_int64(q, 0)];
    }
    sqlite3_finalize(q);
    return r;
}

@interface ML3MusicLibrary : NSObject @end
@implementation ML3MusicLibrary
+ (NSString *)mainDatabasePath { return @DB; }
- (id)initWithPath:(NSString *)p enableWrites:(BOOL)w { return [self init]; }
@end

@interface ML3Container : NSObject { NSNumber *pid; } @end
@implementation ML3Container
- (id)initWithPersistentID:(long long)p inLibrary:(id)l
{
    self = [self init];
    pid = [[NSNumber alloc] initWithLongLong:p];
    return self;
}
+ (id)newWithDictionary:(NSDictionary *)d inLibrary:(id)l
{
    NSNumber *p = [d objectForKey:ML3EntityPropertyPersistentID];
    NSString *n = [d objectForKey:ML3ContainerPropertyName];

    printf("  [iOS] makes the playlist %016llx \"%s\"\n", [p longLongValue],
           [n UTF8String]);
    run(@"insert into container (container_pid,name,name_order,is_saveable)"
        " values (?,?,9,1)", p, n);
    return [[self alloc] initWithPersistentID:[p longLongValue] inLibrary:l];
}
- (long long)persistentID { return [pid longLongValue]; }
- (BOOL)existsInLibrary
{
    return run(@"select 1 from container where container_pid=?", pid, nil)
           != nil;
}
- (id)valueForProperty:(NSString *)p
{
    return run([NSString stringWithFormat:@"select %@ from container"
                " where container_pid=?", p], pid, nil);
}
- (BOOL)setValue:(id)v forProperty:(NSString *)p
{
    printf("  [iOS] playlist %016llx: %s = \"%s\"\n", [pid longLongValue],
           [p UTF8String], [[v description] UTF8String]);
    run([p isEqual:@"seed"] ? @"replace into container_seed"
        " (container_pid,item_pid) values (?,?)" :
        [NSString stringWithFormat:@"update container set %@=?2"
         " where container_pid=?1", p], pid, v);
    return YES;
}
- (BOOL)setTracksWithPersistentIDs:(const long long *)t count:(unsigned)n
{
    printf("  [iOS] playlist %016llx has %u songs now\n", [pid longLongValue],
           n);
    run(@"replace into container_items (container_pid,item_pid_data)"
        " values (?,?)", pid, [NSData dataWithBytes:t length:8 * n]);
    if (getenv("DIE")) {
        _exit(9);
    }
    return YES;
}
- (BOOL)removeAllTracks
{
    printf("  [iOS] playlist %016llx is empty now\n", [pid longLongValue]);
    run(@"delete from container_items where container_pid=?", pid, nil);
    return YES;
}
- (BOOL)deleteFromLibrary
{
    printf("  [iOS] deletes the playlist %016llx\n", [pid longLongValue]);
    run(@"delete from container where container_pid=?", pid, nil);
    run(@"delete from container_items where container_pid=?", pid, nil);
    return YES;
}
@end

@interface ML3Track : NSObject { NSNumber *pid; } @end
@implementation ML3Track
- (id)initWithPersistentID:(long long)p inLibrary:(id)l
{
    self = [self init];
    pid = [[NSNumber alloc] initWithLongLong:p];
    return self;
}
- (id)valueForProperty:(NSString *)p
{
    return run([NSString stringWithFormat:@"select %@ from item_stats"
                " where item_pid=?", p], pid, nil);
}
- (BOOL)setValuesForPropertiesWithDictionary:(NSDictionary *)d
{
    for (NSString *k in d) {
        run([NSString stringWithFormat:@"update item_stats set %@=?2"
             " where item_pid=?1", k], pid, [d objectForKey:k]);
    }
    if (getenv("DIE")) {                /* the app ends just now */
        _exit(9);
    }
    return YES;
}
@end

BOOL test_lists(void);
void test_stats(void);
int main(int c, char **v)
{
    NSAutoreleasePool *p = [NSAutoreleasePool new];

    if (!strcmp(v[1], "lists")) {
        printf("  lists.m: %s\n", test_lists() ? "all taken" : "later");
    } else {
        test_stats();
    }
    [p release];
    return 0;
}
#endif
