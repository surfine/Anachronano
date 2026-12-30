/*
 * nano_library.inc -- the iPhone's music as a nano library. Included by
 * NanoQEMUBridge.m (and by tools/self-qemu/library/test on the Mac).
 *
 * A song is an NSMutableDictionary: id (NSNumber, uint64), title, artist,
 * albumArtist, album, albumID, genre, composer, track, disc, year, ms, rating,
 * count, compilation, storeID, proxy, url (a file or ipod-library URL), item.
 */

static atomic_bool g_syncCancel;
static atomic_bool g_syncBusy;
static NSLock *g_exportLock;
static AVAssetExportSession *g_activeExport;

static NSLock *exportLock(void)
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{ g_exportLock = [[NSLock alloc] init]; });
    return g_exportLock;
}

/* ---------------------------------------------------------------- words */

static NSString *libText(id v)
{
    if (![v isKindOfClass:[NSString class]]) return @"";
    NSString *s = [[(NSString *)v componentsSeparatedByCharactersInSet:
        NSCharacterSet.controlCharacterSet] componentsJoinedByString:@" "];
    return [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

/* What two spellings of one name share. */
static NSString *libKey(id v)
{
    NSString *s = [libText(v) stringByFoldingWithOptions:NSCaseInsensitiveSearch |
        NSDiacriticInsensitiveSearch | NSWidthInsensitiveSearch locale:nil];
    if (!s.length) return @"";
    NSArray *parts = [s componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    NSMutableArray *kept = [NSMutableArray arrayWithCapacity:parts.count];
    for (NSString *p in parts) if (p.length) [kept addObject:p];
    return [kept componentsJoinedByString:@" "];
}

static NSString *libStore(id v)
{
    NSString *s = libText(v);
    return s.longLongValue > 0 ? s : @"";
}

static NSComparisonResult libCompare(NSString *a, NSString *b)
{
    /* Names without a value go last, as on the nano. */
    if (!a.length || !b.length) return a.length ? NSOrderedAscending : b.length ? NSOrderedDescending : NSOrderedSame;
    NSComparisonResult r = [a localizedStandardCompare:b];
    return r != NSOrderedSame ? r : [a compare:b options:NSLiteralSearch];
}

static uint64_t libPid(NSDictionary *s) { return [s[@"id"] unsignedLongLongValue]; }

static uint64_t libHash(NSString *s)
{
    uint64_t h = 0xcbf29ce484222325ULL;
    for (const unsigned char *p = (const unsigned char *)s.UTF8String; *p; p++)
        h = (h ^ *p) * 0x100000001b3ULL;
    h &= 0x7fffffffffffffffULL;
    return h ? h : 1;
}

static NSString *libFile(uint64_t pid)
{
    return [NSString stringWithFormat:@"%016llX.m4a", (unsigned long long)pid];
}

/* ----------------------------------------------------------- one of each */

/* Which of two copies to keep: a file on the iPhone, then one with a cover,
 * then the one played more. The id breaks ties, so the choice is stable. */
static BOOL libBetter(NSDictionary *a, NSDictionary *b)
{
    BOOL la = a[@"url"] != nil, lb = b[@"url"] != nil;
    if (la != lb) return la;
    BOOL ca = [a[@"hasArt"] boolValue], cb = [b[@"hasArt"] boolValue];
    if (ca != cb) return ca;
    long long pa = [a[@"count"] longLongValue], pb = [b[@"count"] longLongValue];
    if (pa != pb) return pa > pb;
    return libPid(a) < libPid(b);
}

/* The same recording twice: same name, artist and album, and as long. Two
 * numbered tracks of one album stay two. */
static BOOL libSame(NSDictionary *a, NSDictionary *b)
{
    long long d = llabs([a[@"ms"] longLongValue] - [b[@"ms"] longLongValue]);
    if (d > 2000) return NO;
    long long ta = [a[@"track"] longLongValue], tb = [b[@"track"] longLongValue];
    long long da = MAX(1, [a[@"disc"] longLongValue]), db = MAX(1, [b[@"disc"] longLongValue]);
    if (ta && tb && (ta != tb || da != db)) return NO;
    return YES;
}

/* Keeps one copy of each song. `alias` maps every dropped id to the kept one. */
static NSArray<NSMutableDictionary *> *libDedupe(NSArray<NSMutableDictionary *> *songs,
                                                 NSMutableDictionary<NSNumber *, NSNumber *> *alias)
{
    NSArray *order = [songs sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        if (libPid(a) == libPid(b)) return NSOrderedSame;
        return libBetter(a, b) ? NSOrderedAscending : NSOrderedDescending;
    }];
    NSMutableSet *ids = [NSMutableSet set];
    NSMutableDictionary<NSString *, NSDictionary *> *byStore = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSMutableArray *> *byName = [NSMutableDictionary dictionary];
    NSMutableArray *kept = [NSMutableArray arrayWithCapacity:songs.count];
    for (NSMutableDictionary *s in order) {
        uint64_t pid = libPid(s);
        if (!pid || pid == UINT64_MAX || [s[@"ms"] longLongValue] <= 0 || [ids containsObject:@(pid)]) continue;
        [ids addObject:@(pid)];
        NSString *store = libStore(s[@"storeID"]);
        NSString *title = libKey(s[@"title"]);
        NSString *name = [NSString stringWithFormat:@"%@\x1f%@\x1f%@", title, libKey(s[@"artist"]), libKey(s[@"album"])];
        NSDictionary *twin = store.length ? byStore[store] : nil;
        if (!twin && title.length) {
            for (NSDictionary *o in byName[name]) {
                if (libSame(s, o)) { twin = o; break; }
            }
        }
        if (twin) {
            alias[@(pid)] = @(libPid(twin));
            if (store.length && !byStore[store]) byStore[store] = twin;
            continue;
        }
        if (store.length) byStore[store] = s;
        if (!byName[name]) byName[name] = [NSMutableArray array];
        [byName[name] addObject:s];
        [kept addObject:s];
    }
    [kept sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        uint64_t x = libPid(a), y = libPid(b);
        return x < y ? NSOrderedAscending : x > y ? NSOrderedDescending : NSOrderedSame;
    }];
    return kept;
}

/* One album for the songs iOS files together, or that share name and album
 * artist. Sets albumKey, albumName, owner (the artist it is filed under). */
static void libGroup(NSArray<NSMutableDictionary *> *songs)
{
    NSMutableDictionary<NSString *, NSMutableArray *> *groups = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSString *> *byName = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSNumber *, NSString *> *byID = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSString *> *names = [NSMutableDictionary dictionary];

    NSString *(^canon)(NSString *, NSString *) = ^NSString *(NSString *kind, NSString *v) {
        NSString *k = [kind stringByAppendingString:libKey(v)];
        if (!names[k]) names[k] = libText(v);
        return names[k];
    };
    /* Songs that name their album artist decide first. */
    NSArray *order = [songs sortedArrayWithOptions:NSSortStable usingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        BOOL x = libText(a[@"albumArtist"]).length > 0, y = libText(b[@"albumArtist"]).length > 0;
        return x == y ? NSOrderedSame : x ? NSOrderedAscending : NSOrderedDescending;
    }];
    for (NSMutableDictionary *s in order) {
        s[@"artist"] = canon(@"a:", s[@"artist"]);
        s[@"genre"] = canon(@"g:", s[@"genre"]);
        s[@"composer"] = canon(@"c:", s[@"composer"]);
        NSString *title = libText(s[@"title"]);
        s[@"title"] = title.length ? title : @"Untitled";
        NSString *album = libKey(s[@"album"]);
        NSString *owner = libKey(s[@"albumArtist"]);
        if (!owner.length) owner = [s[@"compilation"] boolValue] ? @"\x1e" : libKey(s[@"artist"]);
        NSString *name = [NSString stringWithFormat:@"%@\x1f%@", album, owner];
        uint64_t aid = album.length ? [s[@"albumID"] unsignedLongLongValue] : 0;
        NSString *key = aid ? byID[@(aid)] : nil;
        if (!key) key = byName[name] ?: name;
        if (aid) byID[@(aid)] = key;
        if (!byName[name]) byName[name] = key;
        if (!groups[key]) groups[key] = [NSMutableArray array];
        [groups[key] addObject:s];
        s[@"albumKey"] = key;
    }
    for (NSMutableArray<NSMutableDictionary *> *g in groups.allValues) {
        NSMutableDictionary<NSString *, NSNumber *> *votes = [NSMutableDictionary dictionary];
        NSString *owner = @"";
        BOOL comp = NO;
        for (NSDictionary *s in g) {
            if (!owner.length) owner = libText(s[@"albumArtist"]);
            comp |= [s[@"compilation"] boolValue];
            votes[s[@"artist"]] = @(votes[s[@"artist"]].intValue + 1);
        }
        if (!owner.length) {
            int best = -1;
            for (NSDictionary *s in g) {
                int v = votes[s[@"artist"]].intValue;
                if (v > best) { best = v; owner = s[@"artist"]; }
            }
        }
        owner = canon(@"a:", owner);
        NSString *album = libText(g[0][@"album"]);
        for (NSMutableDictionary *s in g) {
            s[@"album"] = album;
            s[@"owner"] = owner;
            s[@"compilation"] = @(comp);
        }
    }
}

/* ------------------------------------------------------------- database */

static BOOL execSQL(sqlite3 *db, const char *sql)
{
    char *err = NULL;
    if (sqlite3_exec(db, sql, NULL, NULL, &err) == SQLITE_OK) return YES;
    NSLog(@"[nano-library] %s", err ? err : "sql");
    sqlite3_free(err);
    return NO;
}

static BOOL execSQLf(sqlite3 *db, const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    char *sql = sqlite3_vmprintf(fmt, ap);
    va_end(ap);
    BOOL ok = sql && execSQL(db, sql);
    sqlite3_free(sql);
    return ok;
}

/* AAC the nano decodes. */
static BOOL libAudio(NSString *file, double *rate, int *channels, double *seconds)
{
    AudioFileID audio = NULL;
    if (AudioFileOpenURL((__bridge CFURLRef)[NSURL fileURLWithPath:file],
                         kAudioFileReadPermission, 0, &audio) != noErr) return NO;
    AudioStreamBasicDescription d = {0};
    UInt32 n = sizeof d;
    OSStatus rc = AudioFileGetProperty(audio, kAudioFilePropertyDataFormat, &n, &d);
    Float64 secs = 0;
    n = sizeof secs;
    AudioFileGetProperty(audio, kAudioFilePropertyEstimatedDuration, &n, &secs);
    AudioFileClose(audio);
    if (rc || d.mFormatID != kAudioFormatMPEG4AAC || d.mSampleRate < 8000 ||
        d.mSampleRate > 48000 || !d.mChannelsPerFrame || d.mChannelsPerFrame > 2 || secs <= 0) return NO;
    if (rate) *rate = d.mSampleRate;
    if (channels) *channels = (int)d.mChannelsPerFrame;
    if (seconds) *seconds = secs;
    return YES;
}

static NSDictionary<NSString *, NSNumber *> *libRanks(NSArray *songs, NSString *field)
{
    NSMutableSet *set = [NSMutableSet set];
    for (NSDictionary *s in songs) [set addObject:s[field] ?: @""];
    NSArray *sorted = [set.allObjects sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        return libCompare(a, b);
    }];
    NSMutableDictionary *r = [NSMutableDictionary dictionaryWithCapacity:sorted.count];
    int i = 1;
    for (NSString *v in sorted) r[v] = @(i++);
    return r;
}

static const char kTracksSQL[] =
    "create temp table r(pid integer primary key,title,artist,owner,album,genre,composer,"
    "track,disc,year,comp,ms,rate,channels,bytes,location,rating,plays,"
    "phys,ti,ar,ta,al,aba,ge,co)";

static const char kPopulateSQL[] =
    "create index temp.r_al on r(al); create index temp.r_ar on r(ar);"
    "insert into version_info values(1,1,117,0,0,1109,1);"
    "insert into db_info(pid,primary_container_pid) values(157777808517414330,8017845573367250220);"
    "insert into container(pid,distinguished_kind,date_created,date_modified,name,name_order,parent_pid,"
    "media_kinds,workout_template_id,is_hidden,smart_is_folder)"
    "values(8017845573367250220,0,0,0,'iPod',100,0,1,0,1,0);"
    "insert into item_to_container(item_pid,container_pid,physical_order) select pid,8017845573367250220,ti from r;"
    "insert into d.container_ui values(8017845573367250220,1,0,1,0,0,0);"
    "insert into location_kind_map values(7,'AAC audio file');"
    "insert into track_size_calc select 1,'audio',coalesce(sum(bytes),0) from r;"
    "insert into track_size_calc values(2,'video',0),(3,'music_video',0);"
    "insert into item(pid,media_kind,is_song,is_compilation,artwork_status,year,total_time_ms,track_number,"
    "disc_number,genre_id,album_pid,artist_pid,composer_pid,title,artist,album,album_artist,composer,"
    "sort_title,sort_artist,sort_album,sort_album_artist,sort_composer,"
    "title_order,artist_order,album_order,genre_order,composer_order,album_artist_order,album_by_artist_order,"
    "series_name_order,track_artist_pid,physical_order)"
    "select pid,1,1,comp,0,year,ms,track,disc,ge,al,ar,co+1,title,artist,album,owner,nullif(composer,''),"
    "title,artist,album,owner,nullif(composer,''),"
    "ti*100,ar*100,al*100,ge*100,case when co then co*100 else 4294967295 end,ar*100,aba*100,100,ta,phys"
    " from r order by phys;"
    "insert into avformat_info(item_pid,sub_id,audio_format,bit_rate,channels,sample_rate,duration)"
    "select pid,0,502,max(1,bytes*8/ms),channels,rate,rate*ms/1000 from r;"
    "insert into artist select ar,2,0,0,owner,ar*100,owner,owner='',1,0,max(not comp),count(distinct al) from r group by ar;"
    "insert into track_artist select ta,artist,ta*100,artist,1,0,max(not comp),artist='',count(distinct al) from r group by ta;"
    "insert into composer values(1,'Unknown Composer',4294967295,'Unknown Composer',1,1);"
    "insert into composer select co+1,composer,co*100,composer,0,1 from r where co group by co;"
    "insert into genre_map select ge,genre,ge*100,genre='',1,count(distinct ar),count(distinct al),"
    "count(distinct case when comp then al end),count(distinct ar) from r group by ge;"
    "insert into album(pid,kind,artwork_status,artwork_item_pid,artist_pid,user_rating,name,name_order,"
    "all_compilations,season_number,is_unknown,has_songs,sort_order,artist_order,has_any_compilations,"
    "sort_name,artist_count_calc,item_count,min_volume_normalization_energy,has_music_videos,has_movies)"
    "select al,2,0,0,min(ar),0,album,al*100,min(comp),0,album='',1,al*100,min(ar)*100,max(comp),album,"
    "count(distinct ar),count(*),0,0,0 from r group by al;"
    "insert into l.base_location values(1,'iPod_Control/Music');"
    "insert into l.location(item_pid,sub_id,base_location_id,location_type,location,extension,kind_id,"
    "date_created,file_size) select pid,0,1,1179208773,location,1295270176,7,0,bytes from r;"
    "insert into d.item_stats(item_pid,has_been_played,play_count_user,user_rating,user_rating_common,"
    "play_count_user_original) select pid,plays>0,plays,rating,rating,plays from r;";

static BOOL libInsert(sqlite3 *db, NSArray<NSMutableDictionary *> *songs)
{
    NSDictionary *ar = libRanks(songs, @"owner"), *ta = libRanks(songs, @"artist");
    NSDictionary *ge = libRanks(songs, @"genre");
    NSMutableArray *composed = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSDictionary *> *albums = [NSMutableDictionary dictionary];
    for (NSDictionary *s in songs) {
        if ([s[@"composer"] length]) [composed addObject:s];
        if (!albums[s[@"albumKey"]]) albums[s[@"albumKey"]] = s;
    }
    NSDictionary *co = libRanks(composed, @"composer");
    NSArray *byName = [albums.allValues sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSComparisonResult r = libCompare(a[@"album"], b[@"album"]);
        if (r == NSOrderedSame) r = [ar[a[@"owner"]] compare:ar[b[@"owner"]]];
        return r != NSOrderedSame ? r : [a[@"albumKey"] compare:b[@"albumKey"]];
    }];
    NSMutableDictionary *al = [NSMutableDictionary dictionary], *aba = [NSMutableDictionary dictionary];
    int i = 1;
    for (NSDictionary *s in byName) al[s[@"albumKey"]] = @(i++);
    NSArray *byOwner = [byName sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSComparisonResult r = [ar[a[@"owner"]] compare:ar[b[@"owner"]]];
        return r != NSOrderedSame ? r : [al[a[@"albumKey"]] compare:al[b[@"albumKey"]]];
    }];
    i = 1;
    for (NSDictionary *s in byOwner) aba[s[@"albumKey"]] = @(i++);
    NSArray *byTitle = [songs sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSComparisonResult r = libCompare(a[@"title"], b[@"title"]);
        if (r == NSOrderedSame) r = [ar[a[@"owner"]] compare:ar[b[@"owner"]]];
        return r != NSOrderedSame ? r : [a[@"id"] compare:b[@"id"]];
    }];
    i = 1;
    for (NSMutableDictionary *s in byTitle) s[@"ti"] = @(i++);

    sqlite3_stmt *q = NULL;
    if (!execSQL(db, kTracksSQL) ||
        sqlite3_prepare_v2(db, "insert into r values(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                           -1, &q, NULL) != SQLITE_OK) return NO;
    BOOL ok = YES;
    i = 1;
    for (NSDictionary *s in songs) {
        int c = 1;
        sqlite3_reset(q);
        sqlite3_bind_int64(q, c++, (int64_t)libPid(s));
        for (NSString *k in @[@"title", @"artist", @"owner", @"album", @"genre", @"composer"])
            sqlite3_bind_text(q, c++, [s[k] UTF8String], -1, SQLITE_TRANSIENT);
        sqlite3_bind_int64(q, c++, [s[@"track"] longLongValue]);
        sqlite3_bind_int64(q, c++, MAX(1, [s[@"disc"] longLongValue]));
        sqlite3_bind_int64(q, c++, [s[@"year"] longLongValue]);
        sqlite3_bind_int(q, c++, [s[@"compilation"] boolValue] ? 1 : 0);
        sqlite3_bind_int64(q, c++, MAX(1000, [s[@"ms"] longLongValue]));
        sqlite3_bind_int64(q, c++, [s[@"rate"] longLongValue]);
        sqlite3_bind_int64(q, c++, [s[@"channels"] longLongValue]);
        sqlite3_bind_int64(q, c++, [s[@"bytes"] longLongValue]);
        sqlite3_bind_text(q, c++, [@"F99/" stringByAppendingString:libFile(libPid(s))].UTF8String, -1, SQLITE_TRANSIENT);
        sqlite3_bind_int64(q, c++, MIN(5, MAX(0, [s[@"rating"] longLongValue])) * 20);
        sqlite3_bind_int64(q, c++, MAX(0, [s[@"count"] longLongValue]));
        sqlite3_bind_int(q, c++, i++);
        for (NSNumber *n in @[s[@"ti"], ar[s[@"owner"]], ta[s[@"artist"]], al[s[@"albumKey"]],
                              aba[s[@"albumKey"]], ge[s[@"genre"]], co[s[@"composer"]] ?: @0])
            sqlite3_bind_int(q, c++, n.intValue);
        if (sqlite3_step(q) != SQLITE_DONE) { ok = NO; break; }
    }
    sqlite3_finalize(q);
    return ok && execSQL(db, kPopulateSQL);
}

/* ------------------------------------------------------------- manifest */

static NSString *libManifest(NSString *root)
{
    NSString *m = [NSString stringWithContentsOfFile:[root stringByAppendingPathComponent:@"manifest"]
                                            encoding:NSUTF8StringEncoding error:nil];
    return [m hasPrefix:@"N7MEDIA1 "] && [m containsString:@"\nend\n"] ? m : nil;
}

static NSString *libManifestID(NSString *m)
{
    if (!m) return nil;
    NSRange nl = [m rangeOfString:@"\n"];
    return [m substringWithRange:NSMakeRange(9, nl.location - 9)];
}

/* The path on the nano of a manifest line, and the file here. */
static NSString *libGuestPath(NSString *line, NSString **host)
{
    NSRange tab = [line rangeOfString:@"\t"];
    NSString *head = tab.location == NSNotFound ? line : [line substringToIndex:tab.location];
    if (host) *host = tab.location == NSNotFound ? nil : [line substringFromIndex:tab.location + 1];
    NSRange sp = [head rangeOfString:@" /"];
    return sp.location == NSNotFound ? @"" : [head substringFromIndex:sp.location + 1];
}

static BOOL libIsMusicPath(NSString *p)
{
    return [p hasPrefix:@"/iPod_Control/Music"] || [p hasPrefix:@"/iPod_Control/Artwork"] ||
           [p hasPrefix:@"/iPod_Control/iTunes/iTunes Library.itlp"];
}

static BOOL libIsVideoPath(NSString *p) { return [p hasPrefix:@"/iPod_Control/Music/F98/"]; }

/* iOS moves the app's container on updates: a path written before points at
 * the old place. */
static NSString *libRebase(NSString *path, NSString *root)
{
    if (!path.length) return path;
    NSString *mark = [NSString stringWithFormat:@"/%@/%@/",
        root.stringByDeletingLastPathComponent.lastPathComponent, root.lastPathComponent];
    NSRange r = [path rangeOfString:mark];
    if (r.location == NSNotFound) return path;
    NSString *base = [root hasSuffix:@"/"] ? root : [root stringByAppendingString:@"/"];
    return [base stringByAppendingString:[path substringFromIndex:NSMaxRange(r)]];
}

static NSString *libRebaseManifest(NSString *m, NSString *root)
{
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *line in [m componentsSeparatedByString:@"\n"]) {
        NSRange tab = [line rangeOfString:@"\t"];
        [out addObject:tab.location == NSNotFound ? line :
            [[line substringToIndex:tab.location + 1] stringByAppendingString:
                libRebase([line substringFromIndex:tab.location + 1], root)]];
    }
    return [out componentsJoinedByString:@"\n"];
}

/* media.bin of a saved state: "N7MEDS01", id, three counts, 64 + 4*36 bytes
 * of calls under way, then each file's path, size and time. */
static NSData *libSavedState(NSString *file, NSString *root, BOOL rewrite)
{
    NSData *d = [NSData dataWithContentsOfFile:file options:NSDataReadingMappedIfSafe error:nil];
    const uint8_t *b = d.bytes;
    size_t n = d.length, at = 8;
    if (n < 24 || memcmp(b, "N7MEDS01", 8)) return nil;
    uint32_t len, count;
    memcpy(&len, b + at, 4); at += 4;
    if (len > 65536 || at + len + 12 + 208 > n) return nil;
    NSData *ident = [d subdataWithRange:NSMakeRange(at, len)];
    at += len;
    if (!rewrite) return ident;
    memcpy(&count, b + at, 4);
    at += 12;
    if (!count) return ident;
    /* The size of that part differs between builds: find the first path. */
    size_t first = 0;
    for (size_t k = at; k + 12 < n && k < at + 2048; k++) {
        memcpy(&len, b + k, 4);
        if (len > 8 && len < 4096 && k + 4 + len + 16 <= n &&
            (b[k + 4] == '/' || !memcmp(b + k + 4, "photos:", 7)) && memmem(b + k + 4, len, "/media/", 7)) {
            first = k; break;
        }
    }
    if (!first) return nil;
    at = first;
    NSMutableData *out = [NSMutableData dataWithBytes:b length:at];
    BOOL changed = NO;
    for (uint32_t i = 0; i < count; i++) {
        if (at + 4 > n) return nil;
        memcpy(&len, b + at, 4); at += 4;
        if (len > 65536 || at + len + 16 > n) return nil;
        NSString *p = [[NSString alloc] initWithBytes:b + at length:len encoding:NSUTF8StringEncoding];
        if (!p) return nil;
        NSString *pre = [p hasPrefix:@"photos:"] ? @"photos:" : @"";
        NSString *q = [pre stringByAppendingString:libRebase([p substringFromIndex:pre.length], root)];
        if (![q isEqualToString:p]) changed = YES;
        NSData *e = [q dataUsingEncoding:NSUTF8StringEncoding];
        uint32_t el = (uint32_t)e.length;
        [out appendBytes:&el length:4];
        [out appendData:e];
        at += len;
        [out appendBytes:b + at length:16];
        at += 16;
    }
    if (changed) {
        [out appendBytes:b + at length:n - at];
        [out writeToFile:file atomically:YES];
    }
    return ident;
}

static NSArray<NSString *> *libSavedFiles(NSString *root)
{
    NSString *state = [root.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"state"];
    NSMutableArray *a = [NSMutableArray array];
    for (NSString *slot in [NSFileManager.defaultManager contentsOfDirectoryAtPath:state error:nil]) {
        NSString *f = [[state stringByAppendingPathComponent:slot] stringByAppendingPathComponent:@"media.bin"];
        if ([NSFileManager.defaultManager fileExistsAtPath:f]) [a addObject:f];
    }
    return a;
}

static void libRepair(NSString *root)
{
    for (NSString *f in libSavedFiles(root)) libSavedState(f, root, YES);
    NSString *m = libManifest(root);
    if (!m) return;
    NSString *fixed = libRebaseManifest(m, root);
    if (![fixed isEqualToString:m])
        [fixed writeToFile:[root stringByAppendingPathComponent:@"manifest"] atomically:YES
                  encoding:NSUTF8StringEncoding error:nil];
}

/* The generations a manifest or a saved state still reads from. */
static void libKeepGens(NSData *d, NSMutableSet *keep)
{
    const char *b = d.bytes;
    size_t n = d.length;
    for (size_t i = 0; i + 5 < n; i++) {
        if (b[i] != '/' || memcmp(b + i, "/gen-", 5)) continue;
        size_t j = i + 5;
        while (j < n && j - i < 80 && (isalnum((unsigned char)b[j]) || b[j] == '-')) j++;
        if (j < n && b[j] == '/') {
            NSString *g = [[NSString alloc] initWithBytes:b + i + 1 length:j - i - 1 encoding:NSASCIIStringEncoding];
            if (g) [keep addObject:g];
        }
        i = j;
    }
}

static void pruneOldGenerations(NSString *root, NSString *keepUuid)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableSet<NSString *> *keep = [NSMutableSet set];
    if (keepUuid.length) [keep addObject:[@"gen-" stringByAppendingString:keepUuid]];
    NSString *inuse = [NSString stringWithContentsOfFile:[root stringByAppendingPathComponent:@"inuse"]
                                               encoding:NSUTF8StringEncoding error:nil];
    for (NSString *line in [inuse componentsSeparatedByString:@"\n"]) {
        NSString *ident = libText(line);
        if (ident.length) [keep addObject:[@"gen-" stringByAppendingString:ident]];
    }
    NSData *m = [NSData dataWithContentsOfFile:[root stringByAppendingPathComponent:@"manifest"]];
    if (m) libKeepGens(m, keep);
    for (NSString *f in libSavedFiles(root)) {
        NSData *ident = libSavedState(f, root, NO);
        NSString *s = ident.length ? [[NSString alloc] initWithData:ident encoding:NSUTF8StringEncoding] : nil;
        if (s.length) [keep addObject:[@"gen-" stringByAppendingString:s]];
        NSData *d = [NSData dataWithContentsOfFile:f options:NSDataReadingMappedIfSafe error:nil];
        if (d) libKeepGens(d, keep);
    }
    /* A generation made by adding photos or a video names the one before. */
    for (NSString *g in keep.allObjects) {
        NSData *prev = [NSData dataWithContentsOfFile:[[root stringByAppendingPathComponent:g]
            stringByAppendingPathComponent:@"previous-manifest"]];
        if (prev) libKeepGens(prev, keep);
    }
    for (NSString *name in [fm contentsOfDirectoryAtPath:root error:nil]) {
        if ([name hasPrefix:@"gen-"] && ![keep containsObject:name])
            [fm removeItemAtPath:[root stringByAppendingPathComponent:name] error:nil];
    }
}

/* ------------------------------------------------------------- publish */

static unsigned long long libSize(NSString *f)
{
    struct stat st;
    return stat(f.fileSystemRepresentation, &st) ? 0 : (unsigned long long)st.st_size;
}

/* Videos added before stay in the new library. */
static BOOL libCarryVideos(sqlite3 *db, NSString *old)
{
    NSString *dir = nil;
    for (NSString *line in [old componentsSeparatedByString:@"\n"]) {
        NSString *host;
        if ([line hasPrefix:@"file "] && [libGuestPath(line, &host) hasSuffix:@"/Library.itdb"])
            dir = host.stringByDeletingLastPathComponent;
    }
    if (!dir) return NO;
    if (!execSQLf(db, "attach %Q as o; attach %Q as ol; attach %Q as od;",
                  [dir stringByAppendingPathComponent:@"Library.itdb"].fileSystemRepresentation,
                  [dir stringByAppendingPathComponent:@"Locations.itdb"].fileSystemRepresentation,
                  [dir stringByAppendingPathComponent:@"Dynamic.itdb"].fileSystemRepresentation)) return NO;
    BOOL ok = execSQL(db,
        "create temp table mv as select l.item_pid pid from ol.location l where l.location like 'F98/%'"
        " and l.item_pid not in (select pid from item);"
        "insert into item select * from o.item where pid in mv;"
        "update item set physical_order=physical_order+(select count(*) from r) where pid in mv;"
        "insert into item_to_container(item_pid,container_pid,physical_order)"
        " select pid,8017845573367250220,physical_order from item where pid in mv;"
        "insert into video_info select * from o.video_info where item_pid in mv;"
        "insert into avformat_info select * from o.avformat_info where item_pid in mv;"
        "insert into d.item_stats select * from od.item_stats where item_pid in mv;"
        "insert into l.location select * from ol.location where item_pid in mv;"
        "update track_size_calc set size=(select coalesce(sum(file_size),0) from l.location where item_pid in mv) where pid=2;");
    return ok;
}

typedef NSData *(^LibCover)(NSDictionary *song);

/* Writes gen-<uuid> and the manifest. Each song's file is in gen already. */
static BOOL publishMediaLibrary(NSString *root, NSString *uuid, NSArray<NSMutableDictionary *> *songs,
                                NSArray<NSDictionary *> *playlists, NSDictionary *alias, LibCover coverOf,
                                NSInteger *outPlaylists, void (^progress)(NSInteger, NSInteger))
{
    NSString *gen = [root stringByAppendingPathComponent:[@"gen-" stringByAppendingString:uuid]];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray<NSString *> *names = @[@"Library", @"Locations", @"Dynamic", @"Extras", @"Genius"];
    const char *schemas[] = {schema_library, schema_locations, schema_dynamic, schema_extras, schema_genius};
    NSMutableString *manifest = [NSMutableString stringWithFormat:
        @"N7MEDIA1 %@\ndrop /iPod_Control/Music\ndrop /iPod_Control/Artwork\ndrop /iPod_Control/iTunes/iTunes Library.itlp\n", uuid];
    NSString *itlp = @"/iPod_Control/iTunes/iTunes Library.itlp";
    sqlite3 *db = NULL;
    for (NSUInteger i = 0; i < names.count; i++) {
        NSString *f = [gen stringByAppendingPathComponent:[names[i] stringByAppendingString:@".itdb"]];
        BOOL ok = sqlite3_open(f.fileSystemRepresentation, &db) == SQLITE_OK &&
            execSQL(db, i == 1 ? "pragma page_size=1024" : "pragma page_size=4096") &&
            execSQL(db, "pragma journal_mode=off; pragma synchronous=off") &&
            (i || execSQL(db, "pragma user_version=26")) && execSQL(db, schemas[i]);
        if (sqlite3_close(db) != SQLITE_OK || !ok) return NO;
    }
    if (sqlite3_open([gen stringByAppendingPathComponent:@"Library.itdb"].fileSystemRepresentation, &db) != SQLITE_OK) {
        sqlite3_close(db);
        return NO;
    }
    libGroup(songs);
    BOOL ok = execSQLf(db, "attach %Q as l; attach %Q as d;",
        [gen stringByAppendingPathComponent:@"Locations.itdb"].fileSystemRepresentation,
        [gen stringByAppendingPathComponent:@"Dynamic.itdb"].fileSystemRepresentation) &&
        execSQL(db, "pragma journal_mode=off; pragma synchronous=off; begin;") && libInsert(db, songs);

    NSMutableString *files = [NSMutableString string];
    NSMutableString *nowPlaying = [NSMutableString string];
    NSMutableString *appleMusic = [NSMutableString string];
    NSMutableSet<NSNumber *> *valid = [NSMutableSet set];

    int64_t *artSongs = calloc(songs.count + 1, sizeof(int64_t));
    int *artSlots = calloc(songs.count + 1, sizeof(int));
    uint8_t *artBuf = malloc(ART_BYTES);
    FILE *ithmb[ART_SIZES] = {0};
    NSMutableDictionary<NSString *, NSNumber *> *slotByAlbum = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSNumber *, NSNumber *> *slotByHash = [NSMutableDictionary dictionary];
    int artCount = 0, uniqueArt = 0;
    if (!artSongs || !artSlots || !artBuf) ok = NO;

    NSInteger done = 0;
    for (NSDictionary *song in songs) {
        if (!ok) break;
        if (atomic_load(&g_syncCancel)) { ok = NO; break; }
        @autoreleasepool {
            uint64_t pid = libPid(song);
            [valid addObject:@(pid)];
            NSString *name = libFile(pid);
            NSString *file = [gen stringByAppendingPathComponent:name];
            struct stat st = {0};
            stat(file.fileSystemRepresentation, &st);
            [files appendFormat:@"file %llu %lld /iPod_Control/Music/F99/%@\t%@\n",
                (unsigned long long)st.st_size, (long long)st.st_mtime, name, file];
            long long ms = [song[@"ms"] longLongValue];
            [nowPlaying appendFormat:@"%016llx\t%@\t%@\t%@\t%lld\n", (unsigned long long)pid,
                song[@"title"], song[@"artist"], song[@"album"], ms];
            if ([song[@"proxy"] boolValue])
                [appleMusic appendFormat:@"%016llx\t%@\t%lld\t%@\t%@\n", (unsigned long long)pid,
                    libStore(song[@"storeID"]), ms, song[@"title"], song[@"artist"]];

            NSString *album = [song[@"album"] length] ? song[@"albumKey"] : name;
            NSNumber *slot = slotByAlbum[album];
            if (!slot || slot.intValue == -2) {
                NSData *cover = coverOf ? coverOf(song) : nil;
                if (!cover.length && ![song[@"proxy"] boolValue]) {
                    size_t len = 0;
                    void *embedded = art_from_m4a(file.fileSystemRepresentation, &len);
                    if (embedded && len) cover = [NSData dataWithBytesNoCopy:embedded length:len freeWhenDone:YES];
                    else free(embedded);
                }
                /* One song without a cover: a later one of the album may have it. */
                slot = slot ? @(-1) : @(-2);
                if (cover.length) {
                    uint64_t h = 0xcbf29ce484222325ULL;
                    const uint8_t *cb = cover.bytes;
                    for (NSUInteger k = 0; k < cover.length; k++) h = (h ^ cb[k]) * 0x100000001b3ULL;
                    NSNumber *same = slotByHash[@(h)];
                    slot = same ?: @(-1);
                    if (!same && !art_render(cover.bytes, cover.length, artBuf)) {
                        const uint8_t *p = artBuf;
                        for (int s = 0; s < ART_SIZES && ok; s++) {
                            if (!ithmb[s]) ithmb[s] = fopen([gen stringByAppendingPathComponent:
                                [NSString stringWithFormat:@"F%d_1.ithmb", art_size[s].id]].fileSystemRepresentation, "wb");
                            if (!ithmb[s] || fwrite(p, art_size[s].bytes, 1, ithmb[s]) != 1) ok = NO;
                            p += art_size[s].bytes;
                        }
                        slot = @(uniqueArt++);
                        slotByHash[@(h)] = slot;
                    }
                }
                slotByAlbum[album] = slot;
            }
            if (slot.intValue >= 0) {
                artSongs[artCount] = (int64_t)pid;
                artSlots[artCount++] = slot.intValue;
            }
        }
        if (progress && ++done % 50 == 0) progress(done, songs.count);
    }
    for (int s = 0; s < ART_SIZES; s++) {
        if (ithmb[s] && fclose(ithmb[s])) ok = NO;
    }
    free(artBuf);

    if (ok && artCount > 0) {
        sqlite3_stmt *u = NULL;
        ok = sqlite3_prepare_v2(db, "update item set artwork_status=1, artwork_cache_id=?2 where pid=?1",
                                -1, &u, NULL) == SQLITE_OK;
        for (int i = 0; ok && i < artCount; i++) {
            sqlite3_reset(u);
            sqlite3_bind_int64(u, 1, artSongs[i]);
            sqlite3_bind_int(u, 2, ART_FIRST + i);
            if (sqlite3_step(u) != SQLITE_DONE) ok = NO;
        }
        sqlite3_finalize(u);
        ok = ok && execSQL(db,
            "create temp table af as select album_pid, pid from item where artwork_status=1"
            "  order by disc_number desc, track_number desc, pid;"
            "create temp table ag(album_pid integer primary key, r);"
            "insert into ag select album_pid, max(rowid) from af group by album_pid;"
            "update album set artwork_item_pid=coalesce((select af.pid from ag join af"
            "  on af.rowid=ag.r where ag.album_pid=album.pid),0);"
                        "update artist set artwork_album_pid=coalesce((select pid from album b"
            "  where b.artist_pid=artist.pid and artwork_item_pid<>0"
            "  order by b.sort_order limit 1),0);");
    }

    /* Playlists: each song once, and one of two lists with the same name and songs. */
    NSInteger wrotePlaylists = 0;
    NSMutableSet *seenLists = [NSMutableSet set], *seenListIDs = [NSMutableSet set];
    NSArray *lists = [playlists sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return libCompare(libText(a[@"name"]), libText(b[@"name"]));
    }];
    for (NSDictionary *pl in lists) {
        if (!ok) break;
        int64_t plPid = [pl[@"id"] longLongValue];
        NSString *plName = libText(pl[@"name"]);
        if (!plPid || plPid == 8017845573367250220LL || !plName.length || [seenListIDs containsObject:@(plPid)]) continue;
        NSMutableOrderedSet *kept = [NSMutableOrderedSet orderedSet];
        for (NSNumber *tp in pl[@"tracks"]) {
            NSNumber *k = @(tp.unsignedLongLongValue);
            k = alias[k] ?: k;
            if ([valid containsObject:k]) [kept addObject:k];
        }
        if (!kept.count) continue;
        NSString *sig = [NSString stringWithFormat:@"%@\x1f%@", libKey(plName), [kept.array componentsJoinedByString:@","]];
        if ([seenLists containsObject:sig]) continue;
        [seenLists addObject:sig];
        [seenListIDs addObject:@(plPid)];
        ok = execSQLf(db, "insert into container(pid,distinguished_kind,date_created,date_modified,"
            "name,name_order,parent_pid,media_kinds,workout_template_id,is_hidden,smart_is_folder)"
            " values(%lld,0,0,0,%Q,%d,0,1,0,0,0); insert into d.container_ui values(%lld,1,0,1,0,0,0);",
            plPid, plName.UTF8String, 100 * (int)(wrotePlaylists + 2), plPid);
        NSMutableString *ins = [NSMutableString string];
        int pos = 1;
        for (NSNumber *tp in kept)
            [ins appendFormat:@"insert into item_to_container(item_pid,container_pid,physical_order) values(%lld,%lld,%d);",
                tp.longLongValue, plPid, pos++];
        ok = ok && execSQL(db, ins.UTF8String);
        wrotePlaylists++;
    }

    /* What else the old manifest holds: photos, recordings, videos. */
    NSString *dest = [root stringByAppendingPathComponent:@"manifest"];
    BOOL wrote = NO;
    @synchronized ([NSFileManager class]) {
        NSString *old = libManifest(root);
        if (old) old = libRebaseManifest(old, root);
        NSMutableString *others = [NSMutableString string], *videos = [NSMutableString string];
        NSString *tail = @"end\n";
        if (old) {
            NSArray *lines = [old componentsSeparatedByString:@"\n"];
            NSUInteger end = [lines indexOfObject:@"end"];
            for (NSUInteger i = 1; i < end; i++) {
                NSString *p = libGuestPath(lines[i], NULL);
                if (!p.length) continue;
                if (libIsVideoPath(p)) [videos appendFormat:@"%@\n", lines[i]];
                else if (!libIsMusicPath(p)) [others appendFormat:@"%@\n", lines[i]];
            }
            tail = [[lines subarrayWithRange:NSMakeRange(end, lines.count - end)] componentsJoinedByString:@"\n"];
        }
        if (ok && videos.length && !libCarryVideos(db, old)) {
            NSLog(@"[nano-library] videos not carried over");
            ok = NO;
        }
        ok = ok && execSQL(db, "commit;");

        NSMutableData *ids = [NSMutableData data];
        sqlite3_stmt *q = NULL;
        if (ok && sqlite3_prepare_v2(db, "select pid from item order by pid<0,pid", -1, &q, NULL) == SQLITE_OK) {
            while (sqlite3_step(q) == SQLITE_ROW) {
                int64_t v = sqlite3_column_int64(q, 0);
                [ids appendBytes:&v length:8];
            }
            sqlite3_finalize(q);
        } else ok = NO;
        if (sqlite3_close(db) != SQLITE_OK) ok = NO;
        ok = ok && [ids writeToFile:[gen stringByAppendingPathComponent:@"ids"] atomically:YES];

        NSString *artPath = [gen stringByAppendingPathComponent:@"ArtworkDB"];
        FILE *fp = ok ? fopen(artPath.fileSystemRepresentation, "wb") : NULL;
        if (fp) {
            int rc = art_db(fp, artCount, artCount ? artSongs : NULL, artCount ? artSlots : NULL);
            if (fclose(fp) || rc) ok = NO;
        } else ok = NO;

        if (ok) {
            for (NSString *stem in names) {
                NSString *name = [stem stringByAppendingString:@".itdb"];
                NSString *file = [gen stringByAppendingPathComponent:name];
                [manifest appendFormat:@"file %llu 0 %@/%@\t%@\n", libSize(file), itlp, name, file];
                if ([stem isEqual:@"Locations"]) [manifest appendFormat:@"sign %@/%@.cbk\t%@\n", itlp, name, file];
            }
            [manifest appendFormat:@"file %llu 0 /iPod_Control/Artwork/ArtworkDB\t%@\n", libSize(artPath), artPath];
            for (int s = 0; s < ART_SIZES && uniqueArt > 0; s++) {
                NSString *name = [NSString stringWithFormat:@"F%d_1.ithmb", art_size[s].id];
                NSString *file = [gen stringByAppendingPathComponent:name];
                [manifest appendFormat:@"file %llu 0 /iPod_Control/Artwork/%@\t%@\n", libSize(file), name, file];
            }
            [manifest appendString:files];
            [manifest appendString:videos];
            [manifest appendString:others];
            [manifest appendString:tail];

            /* The tables go with their generation: the nano may play the one
             * before for a while yet. */
            NSMutableString *aliases = [NSMutableString string];
            for (NSNumber *k in alias)
                [aliases appendFormat:@"%016llx\t%016llx\n", k.unsignedLongLongValue, [alias[k] unsignedLongLongValue]];
            NSDictionary *tables = @{@"nowplaying.tsv": nowPlaying, @"applemusic.tsv": appleMusic, @"alias.tsv": aliases};
            for (NSString *t in tables)
                ok = ok && [tables[t] writeToFile:[gen stringByAppendingPathComponent:t] atomically:YES
                                         encoding:NSUTF8StringEncoding error:nil];
            if (ok && !atomic_load(&g_syncCancel))
                wrote = [manifest writeToFile:dest atomically:YES encoding:NSUTF8StringEncoding error:nil];
            if (wrote) {
                for (NSString *t in tables) {
                    NSString *f = [root stringByAppendingPathComponent:t];
                    if ([tables[t] length]) [tables[t] writeToFile:f atomically:YES encoding:NSUTF8StringEncoding error:nil];
                    else [fm removeItemAtPath:f error:nil];
                }
            }
        }
    }
    free(artSongs); free(artSlots);
    if (wrote) {
        pruneOldGenerations(root, uuid);
        if (outPlaylists) *outPlaylists = wrotePlaylists;
    }
    return wrote;
}

/* ---------------------------------------------------------------- files */

void nano_qemu_bridge_cancel_sync(void)
{
    atomic_store(&g_syncCancel, true);
    NSLock *lock = exportLock();
    [lock lock];
    AVAssetExportSession *session = g_activeExport;
    [lock unlock];
    [session cancelExport];
}

static BOOL libExport(NSURL *assetURL, NSString *dest)
{
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:assetURL options:nil];
    if (asset.hasProtectedContent || !asset.exportable) return NO;
    AVAssetExportSession *session = [[AVAssetExportSession alloc] initWithAsset:asset
                                                                     presetName:AVAssetExportPresetAppleM4A];
    if (!session) return NO;
    session.outputURL = [NSURL fileURLWithPath:dest];
    session.outputFileType = AVFileTypeAppleM4A;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    NSLock *lock = exportLock();
    [lock lock];
    if (atomic_load(&g_syncCancel)) { [lock unlock]; return NO; }
    g_activeExport = session;
    [lock unlock];
    [session exportAsynchronouslyWithCompletionHandler:^{ dispatch_semaphore_signal(sem); }];
    /* An export that hangs must not hold the whole sync. */
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_SEC))) {
        [session cancelExport];
        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));
    }
    [lock lock];
    if (g_activeExport == session) g_activeExport = nil;
    [lock unlock];
    return session.status == AVAssetExportSessionStatusCompleted;
}

/* Any audio file as AAC the nano plays: also hi-res and surround sources. */
static BOOL libTranscode(NSURL *url, NSString *dest)
{
    ExtAudioFileRef in = NULL, out = NULL;
    if (ExtAudioFileOpenURL((__bridge CFURLRef)url, &in) || !in) return NO;
    AudioStreamBasicDescription src = {0};
    UInt32 n = sizeof src;
    ExtAudioFileGetProperty(in, kExtAudioFileProperty_FileDataFormat, &n, &src);
    UInt32 ch = src.mChannelsPerFrame == 1 ? 1 : 2;
    Float64 rate = src.mSampleRate == 48000 || src.mSampleRate == 96000 || src.mSampleRate == 192000 ? 48000 : 44100;
    AudioStreamBasicDescription pcm = {rate, kAudioFormatLinearPCM,
        kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked, ch * 2, 1, ch * 2, ch, 16, 0};
    AudioStreamBasicDescription aac = {0};
    aac.mSampleRate = rate; aac.mFormatID = kAudioFormatMPEG4AAC; aac.mChannelsPerFrame = ch;
    aac.mFramesPerPacket = 1024;
    BOOL ok = !ExtAudioFileSetProperty(in, kExtAudioFileProperty_ClientDataFormat, sizeof pcm, &pcm) &&
        !ExtAudioFileCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:dest], kAudioFileM4AType, &aac,
                                   NULL, kAudioFileFlags_EraseFile, &out) &&
        !ExtAudioFileSetProperty(out, kExtAudioFileProperty_ClientDataFormat, sizeof pcm, &pcm);
    if (ok) {
        AudioConverterRef conv = NULL;
        n = sizeof conv;
        if (!ExtAudioFileGetProperty(out, kExtAudioFileProperty_AudioConverter, &n, &conv) && conv) {
            UInt32 br = ch == 1 ? 128000 : 256000;
            AudioConverterSetProperty(conv, kAudioConverterEncodeBitRate, sizeof br, &br);
            CFArrayRef cfg = NULL;
            ExtAudioFileSetProperty(out, kExtAudioFileProperty_ConverterConfig, sizeof cfg, &cfg);
        }
        static const UInt32 cap = 8192;
        void *buf = malloc(cap * 4);
        uint64_t total = 0;
        while (ok && buf) {
            if (atomic_load(&g_syncCancel)) { ok = NO; break; }
            AudioBufferList l = {1, {{ch, cap * ch * 2, buf}}};
            UInt32 frames = cap;
            if (ExtAudioFileRead(in, &frames, &l)) { ok = NO; break; }
            if (!frames) break;
            if (ExtAudioFileWrite(out, frames, &l)) { ok = NO; break; }
            total += frames;
        }
        free(buf);
        ok = ok && total > 0;
    }
    ExtAudioFileDispose(in);
    if (out && ExtAudioFileDispose(out)) ok = NO;
    return ok;
}

/* The song as an AAC file at `dest`, made once and kept in `cache`. */
static BOOL libLocalFile(NSDictionary *song, NSString *cache, NSString *dest)
{
    NSURL *url = song[@"url"];
    uint64_t pid = libPid(song);
    NSString *kept = [cache stringByAppendingPathComponent:
        [NSString stringWithFormat:@"%016llX-%lld.m4a", (unsigned long long)pid, [song[@"ms"] longLongValue] / 1000]];
    NSFileManager *fm = NSFileManager.defaultManager;
    if (!libSize(kept)) {
        NSString *tmp = [cache stringByAppendingPathComponent:@"making.m4a"];
        [fm removeItemAtPath:tmp error:nil];
        /* Songs exported for an earlier NAND library. */
        NSString *legacy = [[cache.stringByDeletingLastPathComponent stringByDeletingLastPathComponent]
            stringByAppendingPathComponent:[NSString stringWithFormat:@"library/Music/%llu.m4a", (unsigned long long)pid]];
        BOOL ok = NO;
        if (url.isFileURL && [url.pathExtension.lowercaseString isEqual:@"m4a"] && libAudio(url.path, NULL, NULL, NULL))
            ok = [fm copyItemAtPath:url.path toPath:tmp error:nil];
        else if (libSize(legacy) && libAudio(legacy, NULL, NULL, NULL))
            ok = [fm copyItemAtPath:legacy toPath:tmp error:nil];
        if (!ok) {
            ok = libExport(url, tmp) && libAudio(tmp, NULL, NULL, NULL);
            if (!ok && !atomic_load(&g_syncCancel)) {
                [fm removeItemAtPath:tmp error:nil];
                ok = libTranscode(url, tmp) && libAudio(tmp, NULL, NULL, NULL);
            }
        }
        if (!ok || ![fm moveItemAtPath:tmp toPath:kept error:nil]) {
            [fm removeItemAtPath:tmp error:nil];
            return NO;
        }
    }
    [fm removeItemAtPath:dest error:nil];
    return link(kept.fileSystemRepresentation, dest.fileSystemRepresentation) == 0 ||
           [fm copyItemAtPath:kept toPath:dest error:nil];
}

static unsigned long long libFree(NSString *root)
{
    NSNumber *v = nil;
    [[NSURL fileURLWithPath:root] getResourceValue:&v forKey:NSURLVolumeAvailableCapacityForImportantUsageKey error:nil];
    if (v.longLongValue > 0) return v.unsignedLongLongValue;
    NSDictionary *fs = [NSFileManager.defaultManager attributesOfFileSystemForPath:root error:nil];
    return fs ? [fs[NSFileSystemFreeSize] unsignedLongLongValue] : ULLONG_MAX;
}

typedef struct {
    NSInteger tracks, proxy, playlists, duplicates, skipped;
    BOOL cancelled;
} LibResult;

/* mode 0: Music plays all; 1: files where there are, Music for the rest; 2: files only. */
static NSString *libBuild(int mode, BOOL six, NSString *root, NSArray<NSMutableDictionary *> *all,
                          NSArray<NSDictionary *> *playlists, LibCover coverOf, LibResult *res,
                          NSString **genOut, void (^progress)(NSInteger, NSInteger, NSInteger))
{
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray *usable = [NSMutableArray arrayWithCapacity:all.count];
    for (NSMutableDictionary *s in all) {
        if (mode == 2 && !s[@"url"]) continue;
        [usable addObject:s];
    }
    NSMutableDictionary *alias = [NSMutableDictionary dictionary];
    NSArray<NSMutableDictionary *> *songs = libDedupe(usable, alias);
    res->duplicates = alias.count;
    if (!songs.count) return mode == 2 ? @"nolocal" : @"empty";

    NSString *uuid = [NSUUID UUID].UUIDString;
    NSString *gen = [root stringByAppendingPathComponent:[@"gen-" stringByAppendingString:uuid]];
    NSString *cache = [root stringByAppendingPathComponent:@"cache"];
    if (![fm createDirectoryAtPath:gen withIntermediateDirectories:YES attributes:nil error:nil] ||
        ![fm createDirectoryAtPath:cache withIntermediateDirectories:YES attributes:nil error:nil]) return @"write";
    [[NSURL fileURLWithPath:root] setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];

    NSString *error = nil;
    NSMutableArray *ready = [NSMutableArray arrayWithCapacity:songs.count];
    NSMutableSet *used = [NSMutableSet set];
    unsigned long long total = 0;
    NSInteger i = 0;
    for (NSMutableDictionary *s in songs) {
        @autoreleasepool {
            if (atomic_load(&g_syncCancel)) { res->cancelled = YES; error = @"cancelled"; break; }
            NSString *dest = [gen stringByAppendingPathComponent:libFile(libPid(s))];
            BOOL local = s[@"url"] && (mode != 0 || [s[@"file"] boolValue]);
            double secs = [s[@"ms"] doubleValue] / 1000;
            if (local || i % 100 == 0) {
                unsigned long long need = (local ? (200ULL << 20) + (unsigned long long)(secs * 40000) * (six ? 2 : 1) : 100ULL << 20);
                if (six && local) need += total;
                if (libFree(root) < need) { error = @"space"; break; }
            }
            if (progress && (local || i % 50 == 0)) progress(i, songs.count, local ? 1 : 0);
            i++;
            BOOL proxy = YES;
            if (local) {
                if (libLocalFile(s, cache, dest)) {
                    proxy = NO;
                    [used addObject:[NSString stringWithFormat:@"%016llX-%lld.m4a",
                        (unsigned long long)libPid(s), [s[@"ms"] longLongValue] / 1000]];
                } else if (mode == 2 || [s[@"file"] boolValue]) {
                    if (atomic_load(&g_syncCancel)) { res->cancelled = YES; error = @"cancelled"; break; }
                    res->skipped++;
                    continue;
                }
            }
            double rate = 44100, length = secs;
            int ch = 2;
            if (proxy) {
                if (nano_write_silent_m4a(dest.fileSystemRepresentation, (uint64_t)MAX(1000LL, [s[@"ms"] longLongValue]))) {
                    error = @"write"; break;
                }
            } else if (!libAudio(dest, &rate, &ch, &length)) {
                [fm removeItemAtPath:dest error:nil];
                res->skipped++;
                continue;
            }
            unsigned long long bytes = libSize(dest);
            total += bytes;
            /* The nano 6's disk holds 3.5 GB. */
            if (six && total > (3300ULL << 20)) { error = @"full"; break; }
            s[@"proxy"] = @(proxy);
            s[@"rate"] = @((long long)rate);
            s[@"channels"] = @(ch);
            s[@"bytes"] = @(bytes);
            if (proxy) res->proxy++;
            [ready addObject:s];
        }
    }
    if (!error && !ready.count) error = @"nolocal";
    if (!error) {
        if (progress) progress(0, ready.count, 2);
        if (!publishMediaLibrary(root, uuid, ready, playlists, alias, coverOf, &res->playlists,
                                 ^(NSInteger d, NSInteger t) { if (progress) progress(d, t, 2); })) {
            res->cancelled = atomic_load(&g_syncCancel);
            error = res->cancelled ? @"cancelled" : @"write";
        }
    }
    if (error) {
        [fm removeItemAtPath:gen error:nil];
        return error;
    }
    if (mode != 0) {
        for (NSString *f in [fm contentsOfDirectoryAtPath:cache error:nil])
            if (![used containsObject:f]) [fm removeItemAtPath:[cache stringByAppendingPathComponent:f] error:nil];
    }
    res->tracks = ready.count;
    if (genOut) *genOut = gen;
    return nil;
}
