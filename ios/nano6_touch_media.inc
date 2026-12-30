// SPDX-License-Identifier: MIT
/* iOS 5/6 (armv7) local music importer for nano 6G: exports picked M4A tracks,
 * builds a SQLite 3.7-compatible iTunes Library.itlp (no window functions),
 * signs Locations.itdb.cbk with the live zero GUID, and publishes a FAT32 disk. */
#if !defined(__aarch64__)
#include "nano7_schema.h"
#include "nano_audio_check.h"

static BOOL n6TouchExecSQL(sqlite3 *db, const char *sql)
{
    return sqlite3_exec(db, sql, NULL, NULL, NULL) == SQLITE_OK;
}

static BOOL n6TouchBuildLibrary(NSString *stage, NSArray *tracks, char *err, size_t errlen)
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *itlp = [stage stringByAppendingPathComponent:@"iPod_Control/iTunes/iTunes Library.itlp"];
    if (![fm createDirectoryAtPath:itlp withIntermediateDirectories:YES attributes:nil error:NULL]) {
        snprintf(err, errlen, "cannot create iTunes Library.itlp");
        return NO;
    }
    NSArray *names = [NSArray arrayWithObjects:@"Library", @"Locations", @"Dynamic", @"Extras", @"Genius", nil];
    const char *schemas[] = { schema_library, schema_locations, schema_dynamic, schema_extras, schema_genius };
    sqlite3 *db = NULL;
    for (NSUInteger i = 0; i < 5; i++) {
        NSString *p = [itlp stringByAppendingPathComponent:[[names objectAtIndex:i] stringByAppendingString:@".itdb"]];
        BOOL ok = sqlite3_open(p.fileSystemRepresentation, &db) == SQLITE_OK &&
            n6TouchExecSQL(db, i == 1 ? "pragma page_size=1024" : "pragma page_size=4096") &&
            (i || n6TouchExecSQL(db, "pragma user_version=26")) &&
            n6TouchExecSQL(db, schemas[i]);
        if (sqlite3_close(db) != SQLITE_OK || !ok) {
            snprintf(err, errlen, "failed creating %s.itdb", [[names objectAtIndex:i] UTF8String]);
            return NO;
        }
    }
    NSString *libPath = [itlp stringByAppendingPathComponent:@"Library.itdb"];
    NSString *locPath = [itlp stringByAppendingPathComponent:@"Locations.itdb"];
    NSString *dynPath = [itlp stringByAppendingPathComponent:@"Dynamic.itdb"];
    if (sqlite3_open(libPath.fileSystemRepresentation, &db) != SQLITE_OK) {
        sqlite3_close(db);
        snprintf(err, errlen, "cannot open Library.itdb");
        return NO;
    }
    char *att = sqlite3_mprintf("attach %Q as l; attach %Q as d;",
        locPath.fileSystemRepresentation, dynPath.fileSystemRepresentation);
    BOOL ok = att && n6TouchExecSQL(db, att) && n6TouchExecSQL(db, "begin;");
    sqlite3_free(att);

    /* Sort tracks in ObjC so we never rely on SQLite 3.25+ window functions. */
    NSArray *byPid = [tracks sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        int64_t pa = [[a objectForKey:@"id"] longLongValue];
        int64_t pb = [[b objectForKey:@"id"] longLongValue];
        return pa < pb ? NSOrderedAscending : (pa > pb ? NSOrderedDescending : NSOrderedSame);
    }];
    NSArray *byTitle = [tracks sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSComparisonResult r = [[a objectForKey:@"title"] caseInsensitiveCompare:[b objectForKey:@"title"]];
        if (r != NSOrderedSame) return r;
        int64_t pa = [[a objectForKey:@"id"] longLongValue];
        int64_t pb = [[b objectForKey:@"id"] longLongValue];
        return pa < pb ? NSOrderedAscending : (pa > pb ? NSOrderedDescending : NSOrderedSame);
    }];
    NSMutableDictionary *titleIdx = [NSMutableDictionary dictionaryWithCapacity:byTitle.count];
    for (NSUInteger i = 0; i < byTitle.count; i++) {
        [titleIdx setObject:[NSNumber numberWithUnsignedInteger:i + 1]
                     forKey:[[byTitle objectAtIndex:i] objectForKey:@"id"]];
    }

    NSMutableSet *artistSet = [NSMutableSet set];
    NSMutableSet *genreSet = [NSMutableSet set];
    NSMutableSet *albumKeySet = [NSMutableSet set];
    for (NSDictionary *t in byPid) {
        [artistSet addObject:[t objectForKey:@"artist"]];
        [genreSet addObject:[t objectForKey:@"genre"]];
        [albumKeySet addObject:[NSArray arrayWithObjects:[t objectForKey:@"album"], [t objectForKey:@"artist"], nil]];
    }
    NSArray *artists = [[artistSet allObjects] sortedArrayUsingSelector:@selector(compare:)];
    NSArray *genres = [[genreSet allObjects] sortedArrayUsingSelector:@selector(compare:)];
    NSArray *albums = [[albumKeySet allObjects] sortedArrayUsingComparator:^NSComparisonResult(NSArray *a, NSArray *b) {
        NSComparisonResult r = [[a objectAtIndex:0] compare:[b objectAtIndex:0]];
        return r != NSOrderedSame ? r : [[a objectAtIndex:1] compare:[b objectAtIndex:1]];
    }];
    NSMutableDictionary *arMap = [NSMutableDictionary dictionaryWithCapacity:artists.count];
    for (NSUInteger i = 0; i < artists.count; i++) [arMap setObject:[NSNumber numberWithUnsignedInteger:i + 1] forKey:[artists objectAtIndex:i]];
    NSMutableDictionary *geMap = [NSMutableDictionary dictionaryWithCapacity:genres.count];
    for (NSUInteger i = 0; i < genres.count; i++) [geMap setObject:[NSNumber numberWithUnsignedInteger:i + 1] forKey:[genres objectAtIndex:i]];
    NSMutableDictionary *alMap = [NSMutableDictionary dictionaryWithCapacity:albums.count];
    for (NSUInteger i = 0; i < albums.count; i++) [alMap setObject:[NSNumber numberWithUnsignedInteger:i + 1] forKey:[albums objectAtIndex:i]];

    uint64_t totalBytes = 0;
    for (NSDictionary *t in byPid) totalBytes += [[t objectForKey:@"bytes"] unsignedLongLongValue];

    char *hdrSql = sqlite3_mprintf(
        "insert into version_info values(1,1,117,0,0,1109,1);"
        "insert into db_info(pid,primary_container_pid) values(157777808517414330,8017845573367250220);"
        "insert into container(pid,distinguished_kind,date_created,date_modified,name,name_order,parent_pid,"
        "media_kinds,workout_template_id,is_hidden,smart_is_folder)"
        " values(8017845573367250220,0,0,0,'iPod',100,0,1,0,1,0);"
        "insert into d.container_ui values(8017845573367250220,1,0,1,0,0,0);"
        "insert into location_kind_map values(7,'AAC audio file');"
        "insert into track_size_calc values(1,'audio',%llu),(2,'video',0),(3,'music_video',0);"
        "insert into composer values(1,'Unknown Composer',4294967295,'Unknown Composer',1,1);"
        "insert into l.base_location values(1,'iPod_Control/Music');",
        (unsigned long long)totalBytes);
    ok = ok && hdrSql && n6TouchExecSQL(db, hdrSql);
    sqlite3_free(hdrSql);

    sqlite3_stmt *sItem = NULL, *sAv = NULL, *sIc = NULL, *sLoc = NULL, *sStat = NULL;
    ok = ok &&
        sqlite3_prepare_v2(db,
            "insert into item(pid,media_kind,is_song,total_time_ms,track_number,disc_number,genre_id,album_pid,"
            "artist_pid,composer_pid,title,artist,album,album_artist,sort_title,sort_artist,sort_album,sort_album_artist,"
            "title_order,artist_order,album_order,genre_order,composer_order,album_artist_order,album_by_artist_order,"
            "series_name_order,track_artist_pid,physical_order)"
            " values(?1,1,1,?2,?3,?4,?5,?6,?7,1,?8,?9,?10,?9,?8,?9,?10,?9,?11,?12,?13,?14,4294967295,?12,?13,100,?7,?15)",
            -1, &sItem, NULL) == SQLITE_OK &&
        sqlite3_prepare_v2(db,
            "insert into avformat_info(item_pid,sub_id,audio_format,bit_rate,channels,sample_rate,duration)"
            " values(?1,0,502,?2,?3,?4,?5)", -1, &sAv, NULL) == SQLITE_OK &&
        sqlite3_prepare_v2(db,
            "insert into item_to_container(item_pid,container_pid,physical_order) values(?1,8017845573367250220,?2)",
            -1, &sIc, NULL) == SQLITE_OK &&
        sqlite3_prepare_v2(db,
            "insert into l.location(item_pid,sub_id,base_location_id,location_type,location,extension,kind_id,date_created,file_size)"
            " values(?1,0,1,1179208773,?2,1295270176,7,0,?3)", -1, &sLoc, NULL) == SQLITE_OK &&
        sqlite3_prepare_v2(db,
            "insert into d.item_stats(item_pid,has_been_played,play_count_user,user_rating,user_rating_common,play_count_user_original)"
            " values(?1,0,0,0,0,0)", -1, &sStat, NULL) == SQLITE_OK;

    NSMutableDictionary *arAlbums = [NSMutableDictionary dictionary];
    NSMutableDictionary *geArtists = [NSMutableDictionary dictionary];
    NSMutableDictionary *geAlbums = [NSMutableDictionary dictionary];
    NSMutableDictionary *alCount = [NSMutableDictionary dictionary];

    for (NSUInteger i = 0; ok && i < byPid.count; i++) {
        NSDictionary *t = [byPid objectAtIndex:i];
        int64_t pid = [[t objectForKey:@"id"] longLongValue];
        NSString *title = [t objectForKey:@"title"];
        NSString *artist = [t objectForKey:@"artist"];
        NSString *album = [t objectForKey:@"album"];
        NSString *genre = [t objectForKey:@"genre"];
        NSString *rel = [t objectForKey:@"rel"];
        NSArray *alKey = [NSArray arrayWithObjects:album, artist, nil];
        int64_t ti = [[titleIdx objectForKey:[t objectForKey:@"id"]] longLongValue];
        int64_t ar = [[arMap objectForKey:artist] longLongValue];
        int64_t al = [[alMap objectForKey:alKey] longLongValue];
        int64_t ge = [[geMap objectForKey:genre] longLongValue];
        int64_t ms = [[t objectForKey:@"ms"] longLongValue];
        int64_t rate = [[t objectForKey:@"rate"] longLongValue];
        int64_t ch = [[t objectForKey:@"ch"] longLongValue];
        int64_t bytes = [[t objectForKey:@"bytes"] longLongValue];
        int64_t track = [[t objectForKey:@"track"] longLongValue];
        int64_t disc = [[t objectForKey:@"disc"] longLongValue];

        NSMutableSet *s1 = [arAlbums objectForKey:artist];
        if (!s1) { s1 = [NSMutableSet set]; [arAlbums setObject:s1 forKey:artist]; }
        [s1 addObject:[NSNumber numberWithLongLong:al]];
        NSMutableSet *s2 = [geArtists objectForKey:genre];
        if (!s2) { s2 = [NSMutableSet set]; [geArtists setObject:s2 forKey:genre]; }
        [s2 addObject:[NSNumber numberWithLongLong:ar]];
        NSMutableSet *s3 = [geAlbums objectForKey:genre];
        if (!s3) { s3 = [NSMutableSet set]; [geAlbums setObject:s3 forKey:genre]; }
        [s3 addObject:[NSNumber numberWithLongLong:al]];
        NSNumber *c = [alCount objectForKey:alKey];
        [alCount setObject:[NSNumber numberWithInteger:(c ? [c integerValue] : 0) + 1] forKey:alKey];

        sqlite3_reset(sItem);
        sqlite3_bind_int64(sItem, 1, pid);
        sqlite3_bind_int64(sItem, 2, ms);
        sqlite3_bind_int64(sItem, 3, track);
        sqlite3_bind_int64(sItem, 4, disc);
        sqlite3_bind_int64(sItem, 5, ge);
        sqlite3_bind_int64(sItem, 6, al);
        sqlite3_bind_int64(sItem, 7, ar);
        sqlite3_bind_text(sItem, 8, [title UTF8String], -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(sItem, 9, [artist UTF8String], -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(sItem, 10, [album UTF8String], -1, SQLITE_TRANSIENT);
        sqlite3_bind_int64(sItem, 11, ti * 100);
        sqlite3_bind_int64(sItem, 12, ar * 100);
        sqlite3_bind_int64(sItem, 13, al * 100);
        sqlite3_bind_int64(sItem, 14, ge * 100);
        sqlite3_bind_int64(sItem, 15, (int64_t)(i + 1));
        if (sqlite3_step(sItem) != SQLITE_DONE) ok = NO;

        sqlite3_reset(sAv);
        sqlite3_bind_int64(sAv, 1, pid);
        sqlite3_bind_int64(sAv, 2, ms > 0 ? (bytes * 8 / ms) : 128);
        sqlite3_bind_int64(sAv, 3, ch);
        sqlite3_bind_int64(sAv, 4, rate);
        sqlite3_bind_int64(sAv, 5, rate * ms / 1000);
        if (ok && sqlite3_step(sAv) != SQLITE_DONE) ok = NO;

        sqlite3_reset(sIc);
        sqlite3_bind_int64(sIc, 1, pid);
        sqlite3_bind_int64(sIc, 2, ti);
        if (ok && sqlite3_step(sIc) != SQLITE_DONE) ok = NO;

        sqlite3_reset(sLoc);
        sqlite3_bind_int64(sLoc, 1, pid);
        sqlite3_bind_text(sLoc, 2, [rel UTF8String], -1, SQLITE_TRANSIENT);
        sqlite3_bind_int64(sLoc, 3, bytes);
        if (ok && sqlite3_step(sLoc) != SQLITE_DONE) ok = NO;

        sqlite3_reset(sStat);
        sqlite3_bind_int64(sStat, 1, pid);
        if (ok && sqlite3_step(sStat) != SQLITE_DONE) ok = NO;
    }
    sqlite3_finalize(sItem); sqlite3_finalize(sAv); sqlite3_finalize(sIc);
    sqlite3_finalize(sLoc); sqlite3_finalize(sStat);

    sqlite3_stmt *sAr = NULL, *sTa = NULL, *sGe = NULL, *sAl = NULL;
    ok = ok &&
        sqlite3_prepare_v2(db, "insert into artist values(?1,2,0,0,?2,?3,?2,?4,1,0,1,?5)", -1, &sAr, NULL) == SQLITE_OK &&
        sqlite3_prepare_v2(db, "insert into track_artist values(?1,?2,?3,?2,1,0,1,?4,?5)", -1, &sTa, NULL) == SQLITE_OK &&
        sqlite3_prepare_v2(db, "insert into genre_map values(?1,?2,?3,?4,1,?5,?6,0,?5)", -1, &sGe, NULL) == SQLITE_OK &&
        sqlite3_prepare_v2(db,
            "insert into album(pid,kind,artwork_status,artwork_item_pid,artist_pid,user_rating,name,name_order,"
            "all_compilations,season_number,is_unknown,has_songs,sort_order,artist_order,has_any_compilations,"
            "sort_name,artist_count_calc,item_count,min_volume_normalization_energy,has_music_videos,has_movies)"
            " values(?1,2,0,0,?2,0,?3,?4,0,0,?5,1,?4,?6,0,?3,1,?7,0,0,0)", -1, &sAl, NULL) == SQLITE_OK;

    for (NSUInteger i = 0; ok && i < artists.count; i++) {
        NSString *name = [artists objectAtIndex:i];
        int64_t ar = (int64_t)(i + 1);
        int64_t ac = (int64_t)[[arAlbums objectForKey:name] count];
        sqlite3_reset(sAr);
        sqlite3_bind_int64(sAr, 1, ar);
        sqlite3_bind_text(sAr, 2, [name UTF8String], -1, SQLITE_TRANSIENT);
        sqlite3_bind_int64(sAr, 3, ar * 100);
        sqlite3_bind_int(sAr, 4, name.length == 0 ? 1 : 0);
        sqlite3_bind_int64(sAr, 5, ac);
        if (sqlite3_step(sAr) != SQLITE_DONE) ok = NO;
        sqlite3_reset(sTa);
        sqlite3_bind_int64(sTa, 1, ar);
        sqlite3_bind_text(sTa, 2, [name UTF8String], -1, SQLITE_TRANSIENT);
        sqlite3_bind_int64(sTa, 3, ar * 100);
        sqlite3_bind_int(sTa, 4, name.length == 0 ? 1 : 0);
        sqlite3_bind_int64(sTa, 5, ac);
        if (ok && sqlite3_step(sTa) != SQLITE_DONE) ok = NO;
    }
    for (NSUInteger i = 0; ok && i < genres.count; i++) {
        NSString *name = [genres objectAtIndex:i];
        int64_t ge = (int64_t)(i + 1);
        sqlite3_reset(sGe);
        sqlite3_bind_int64(sGe, 1, ge);
        sqlite3_bind_text(sGe, 2, [name UTF8String], -1, SQLITE_TRANSIENT);
        sqlite3_bind_int64(sGe, 3, ge * 100);
        sqlite3_bind_int(sGe, 4, name.length == 0 ? 1 : 0);
        sqlite3_bind_int64(sGe, 5, (int64_t)[[geArtists objectForKey:name] count]);
        sqlite3_bind_int64(sGe, 6, (int64_t)[[geAlbums objectForKey:name] count]);
        if (sqlite3_step(sGe) != SQLITE_DONE) ok = NO;
    }
    for (NSUInteger i = 0; ok && i < albums.count; i++) {
        NSArray *pair = [albums objectAtIndex:i];
        NSString *alName = [pair objectAtIndex:0];
        NSString *arName = [pair objectAtIndex:1];
        int64_t al = (int64_t)(i + 1);
        int64_t ar = [[arMap objectForKey:arName] longLongValue];
        sqlite3_reset(sAl);
        sqlite3_bind_int64(sAl, 1, al);
        sqlite3_bind_int64(sAl, 2, ar);
        sqlite3_bind_text(sAl, 3, [alName UTF8String], -1, SQLITE_TRANSIENT);
        sqlite3_bind_int64(sAl, 4, al * 100);
        sqlite3_bind_int(sAl, 5, alName.length == 0 ? 1 : 0);
        sqlite3_bind_int64(sAl, 6, ar * 100);
        sqlite3_bind_int64(sAl, 7, (int64_t)[[alCount objectForKey:pair] integerValue]);
        if (sqlite3_step(sAl) != SQLITE_DONE) ok = NO;
    }
    sqlite3_finalize(sAr); sqlite3_finalize(sTa); sqlite3_finalize(sGe); sqlite3_finalize(sAl);

    ok = ok && n6TouchExecSQL(db, "commit;");
    if (sqlite3_close(db) != SQLITE_OK || !ok) {
        snprintf(err, errlen, "SQLite library build failed");
        return NO;
    }
    static const uint8_t zeroGuid[8] = {0};
    NSString *cbkPath = [itlp stringByAppendingPathComponent:@"Locations.itdb.cbk"];
    if (nanolib_sign_cbk(locPath.fileSystemRepresentation, cbkPath.fileSystemRepresentation,
                         zeroGuid, err, errlen)) {
        return NO;
    }
    return YES;
}

- (void)rebuildLibraryPage:(int)page
{
    if (_busy) return;
    _busy = YES;
    [_controls setTitle:@"重建中" forState:UIControlStateNormal];
    dispatch_async(dispatch_get_global_queue(0,0), ^{
        @autoreleasepool {
            int pages = 0;
            NSString *msg = n6Rebuild(docPath(@"nano6"), page, &pages);
            if (pages > 0) [[NSUserDefaults standardUserDefaults] setInteger:pages forKey:@"N6Pages"];
            dispatch_async(dispatch_get_main_queue(), ^{
                _busy = NO;
                [_controls setTitle:_manualPause ? @"已暫停" : @"控制" forState:UIControlStateNormal];
                [self showAlert:@"重建資料庫" text:msg];
            });
        }
    });
}

- (void)pickLocalTracks
{
    MPMediaPickerController *picker = [[MPMediaPickerController alloc] initWithMediaTypes:MPMediaTypeMusic];
    picker.delegate = self;
    picker.allowsPickingMultipleItems = YES;
    picker.prompt = @"選擇要匯入 nano 6 的本機歌曲";
    [self presentModalViewController:picker animated:YES];
    [picker release];
}

- (void)mediaPickerDidCancel:(MPMediaPickerController *)picker
{
    [self dismissModalViewControllerAnimated:YES];
}

- (void)mediaPicker:(MPMediaPickerController *)picker didPickMediaItems:(MPMediaItemCollection *)selection
{
    NSArray *items = [[selection items] retain];
    [self dismissModalViewControllerAnimated:YES];
    _busy = YES;
    [_controls setTitle:@"匯入中" forState:UIControlStateNormal];
    dispatch_async(dispatch_get_global_queue(0,0), ^{
        @autoreleasepool {
            NSString *dir = docPath(@"nano6");
            NSString *stage = [dir stringByAppendingPathComponent:n6NewName(@"Stage-")];
            NSString *musicDir = [stage stringByAppendingPathComponent:@"iPod_Control/Music/F99"];
            NSFileManager *fm = [NSFileManager defaultManager];
            BOOL created = [fm createDirectoryAtPath:musicDir withIntermediateDirectories:YES attributes:nil error:NULL];
            NSMutableArray *tracks = [NSMutableArray array];
            NSMutableSet *seen = [NSMutableSet set];
            if (created) for (MPMediaItem *item in items) @autoreleasepool {
                NSURL *url = [item valueForProperty:MPMediaItemPropertyAssetURL];
                NSNumber *pidNum = [item valueForProperty:MPMediaItemPropertyPersistentID];
                if (!url || !pidNum || ![pidNum unsignedLongLongValue] || [seen containsObject:pidNum]) continue;
                AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
                if ([asset hasProtectedContent]) continue;
                AVAssetExportSession *job = [[AVAssetExportSession alloc] initWithAsset:asset
                    presetName:AVAssetExportPresetAppleM4A];
                if (!job) continue;
                uint64_t pid = [pidNum unsignedLongLongValue];
                NSString *file = [NSString stringWithFormat:@"%016llX.m4a", (unsigned long long)pid];
                NSString *out = [musicDir stringByAppendingPathComponent:file];
                job.outputURL = [NSURL fileURLWithPath:out];
                job.outputFileType = AVFileTypeAppleM4A;
                dispatch_semaphore_t done = dispatch_semaphore_create(0);
                [job exportAsynchronouslyWithCompletionHandler:^{ dispatch_semaphore_signal(done); }];
                dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
                BOOL ok = (job.status == AVAssetExportSessionStatusCompleted);
                dispatch_release(done);
                [job release];
                if (!ok) { [fm removeItemAtPath:out error:NULL]; continue; }

                AudioFileID af = NULL;
                AudioStreamBasicDescription d = {0};
                UInt32 ds = sizeof d;
                BOOL fmtOk = (AudioFileOpenURL((CFURLRef)[NSURL fileURLWithPath:out], kAudioFileReadPermission, 0, &af) == noErr);
                if (fmtOk) {
                    fmtOk = (AudioFileGetProperty(af, kAudioFilePropertyDataFormat, &ds, &d) == noErr) &&
                            d.mFormatID == kAudioFormatMPEG4AAC && d.mSampleRate > 0 && d.mChannelsPerFrame > 0;
                    AudioFileClose(af);
                }
                NSDictionary *attr = [fm attributesOfItemAtPath:out error:NULL];
                unsigned long long bytes = [attr fileSize];
                if (!fmtOk || !bytes || bytes > UINT32_MAX || !nano_audio_check(out.fileSystemRepresentation, true)) { [fm removeItemAtPath:out error:NULL]; continue; }

                NSNumber *dur = [item valueForProperty:MPMediaItemPropertyPlaybackDuration];
                long long ms = (long long)llround(MAX(1.0, dur ? [dur doubleValue] : 1.0) * 1000.0);
                NSString *title = [item valueForProperty:MPMediaItemPropertyTitle] ?: @"Untitled";
                NSString *artist = [item valueForProperty:MPMediaItemPropertyArtist] ?: @"";
                NSString *album = [item valueForProperty:MPMediaItemPropertyAlbumTitle] ?: @"";
                NSString *genre = [item valueForProperty:MPMediaItemPropertyGenre] ?: @"";
                NSNumber *tn = [item valueForProperty:MPMediaItemPropertyAlbumTrackNumber];
                NSNumber *dn = [item valueForProperty:MPMediaItemPropertyDiscNumber];

                [seen addObject:pidNum];
                [tracks addObject:[NSDictionary dictionaryWithObjectsAndKeys:
                    pidNum, @"id", title, @"title", artist, @"artist", album, @"album", genre, @"genre",
                    [@"F99/" stringByAppendingString:file], @"rel",
                    [NSNumber numberWithLongLong:ms], @"ms",
                    [NSNumber numberWithLongLong:(long long)d.mSampleRate], @"rate",
                    [NSNumber numberWithLongLong:(long long)d.mChannelsPerFrame], @"ch",
                    [NSNumber numberWithUnsignedLongLong:bytes], @"bytes",
                    [NSNumber numberWithLongLong:tn ? [tn longLongValue] : 0], @"track",
                    [NSNumber numberWithLongLong:MAX(1LL, dn ? [dn longLongValue] : 1LL)], @"disc", nil]];
            }
            NSString *msg = nil;
            if (!created) msg = @"無法建立匯入資料夾。";
            else if (!tracks.count) msg = @"沒有找到可匯出的本機無保護歌曲。";
            else {
                char err[512] = {0};
                if (!n6TouchBuildLibrary(stage, tracks, err, sizeof err) || !n6LibraryValid(stage)) {
                    msg = [NSString stringWithFormat:@"無法建立曲庫。%s", err];
                } else {
                    msg = n6Publish(dir, stage) ?: [NSString stringWithFormat:
                        @"已匯出 %lu / %lu 首並建立 iTunes 曲庫。完整關閉並重開 App 後，即可在 nano 6 的 Music 中播放。",
                        (unsigned long)tracks.count, (unsigned long)items.count];
                }
            }
            [fm removeItemAtPath:stage error:NULL];
            [items release];
            dispatch_async(dispatch_get_main_queue(), ^{
                _busy = NO;
                [_controls setTitle:_manualPause ? @"已暫停" : @"控制" forState:UIControlStateNormal];
                [self showAlert:@"本機歌曲" text:msg];
            });
        }
    });
}
#endif
