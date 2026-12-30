// SPDX-License-Identifier: MIT
/* Validate the generated tree before it becomes a bootable volume. */
#import <Foundation/Foundation.h>
#include <sqlite3.h>

static inline BOOL n6LibraryValid(NSString *tree)
{
    NSString *control = [tree stringByAppendingPathComponent:@"iPod_Control"];
    NSString *dir = [control stringByAppendingPathComponent:@"iTunes/iTunes Library.itlp"];
    NSString *music = [control stringByAppendingPathComponent:@"Music"];
    sqlite3 *db = NULL;
    sqlite3_stmt *q = NULL;
    int rc = sqlite3_open_v2([dir stringByAppendingPathComponent:@"Library.itdb"].fileSystemRepresentation,
                            &db, SQLITE_OPEN_READONLY, NULL);
    NSString *locations = [dir stringByAppendingPathComponent:@"Locations.itdb"];
    BOOL ok = rc == SQLITE_OK && [[NSFileManager defaultManager] fileExistsAtPath:locations];
    char *attach = sqlite3_mprintf("attach %Q as l", locations.fileSystemRepresentation);
    ok = ok && attach && sqlite3_exec(db, attach, NULL, NULL, NULL) == SQLITE_OK;
    sqlite3_free(attach);
    const char *query =
        "select l.location.location,l.location.file_size from item i "
        "left join l.location on item_pid=i.pid and sub_id=0 and base_location_id=1 "
        "where not exists (select 1 from item_to_container c left join item t on t.pid=c.item_pid "
        "left join container p on p.pid=c.container_pid where t.pid is null or p.pid is null) "
        "and exists (select 1 from l.base_location where path='iPod_Control/Music')";
    ok = ok && sqlite3_prepare_v2(db, query, -1, &q, NULL) == SQLITE_OK;
    NSMutableSet *seen = [NSMutableSet set];
    while (ok && (rc = sqlite3_step(q)) == SQLITE_ROW) {
        const char *s = (const char *)sqlite3_column_text(q, 0);
        NSString *rel = s ? [NSString stringWithUTF8String:s] : nil;
        sqlite3_int64 bytes = sqlite3_column_int64(q, 1);
        if (!rel.length || rel.isAbsolutePath || [rel.pathComponents containsObject:@".."] ||
            [seen containsObject:rel.lowercaseString] || bytes < 1) { ok = NO; break; }
        [seen addObject:rel.lowercaseString];
        NSDictionary *a = [[NSFileManager defaultManager] attributesOfItemAtPath:
            [music stringByAppendingPathComponent:rel] error:NULL];
        ok = [[a fileType] isEqualToString:NSFileTypeRegular] && [a fileSize] == (uint64_t)bytes;
    }
    sqlite3_finalize(q);
    sqlite3_close(db);
    return ok && rc == SQLITE_DONE && seen.count > 0;
}
