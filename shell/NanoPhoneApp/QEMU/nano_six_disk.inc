/* nano_six_disk.inc -- the nano 6's disk as one tree of files.
 * Every change reads the current disk (with what the iPod wrote since), edits
 * that tree and writes a new volume, so music, photos and the iPod's own
 * settings survive each other's syncs. Included by NanoQEMUBridge.m. */

static BOOL sixHasBootFiles(NSString *dir)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *name in @[@"n6g_bootrom.bin", @"nand-full2.bin", @"osos.dec"]) {
        if (![fm fileExistsAtPath:[dir stringByAppendingPathComponent:name]]) return NO;
    }
    return YES;
}

static NSString *sixDir(void)
{
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *preferred = [docs stringByAppendingPathComponent:@"NanoQEMU6"];
    if (sixHasBootFiles(preferred)) return preferred;
    // Older public installs kept the same boot files under nano6.
    NSString *legacy = [docs stringByAppendingPathComponent:@"nano6"];
    if (sixHasBootFiles(legacy)) return legacy;
    return preferred;
}

static NSString *sixTable(NSString *disk) { return [disk stringByAppendingPathComponent:@"synced-songs.tsv"]; }
static NSString *sixMark(NSString *disk) { return [disk stringByAppendingPathComponent:@"synced"]; }

static BOOL sixOurs(NSString *disk)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    return [fm fileExistsAtPath:sixTable(disk)] || [fm fileExistsAtPath:sixMark(disk)];
}

static NSString *sixTemp(NSString *dir)
{
    return [dir stringByAppendingPathComponent:[@".work-" stringByAppendingString:NSUUID.UUID.UUIDString]];
}

/* The newest overlay the iPod left for this disk. */
static NSString *sixOverlay(NSString *disk)
{
    NSString *o = [disk stringByAppendingPathComponent:@"state-osos/slot0/nand.n6ov"];
    return [NSFileManager.defaultManager fileExistsAtPath:o] ? o : nil;
}

/* Writes the current disk's files to `out`, which must not exist. */
static BOOL sixRead(NSString *dir, NSString *out)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *disk = n6ActiveRoot(dir);
    if ([disk isEqual:dir]) return [fm createDirectoryAtPath:out withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *vol = [disk stringByAppendingPathComponent:@"volume.fat"], *ov = sixOverlay(disk);
    char err[512] = {0};
    if (ov && !nanolib_nano6_export(vol.fileSystemRepresentation, ov.fileSystemRepresentation,
                                    out.fileSystemRepresentation, err, sizeof err)) return YES;
    [fm removeItemAtPath:out error:nil];
    if (!nanolib_nano6_export(vol.fileSystemRepresentation, NULL, out.fileSystemRepresentation, err, sizeof err)) return YES;
    fprintf(stderr, "[nano6-disk] read: %s\n", err);
    [fm removeItemAtPath:out error:nil];
    return NO;
}

static NSInteger sixPhotos(NSString *tree)
{
    NSString *t = [tree stringByAppendingPathComponent:@"Photos/Thumbs"];
    for (NSString *n in [NSFileManager.defaultManager contentsOfDirectoryAtPath:t error:nil])
        if ([n hasPrefix:@"F1092"]) return (NSInteger)(libSize([t stringByAppendingPathComponent:n]) / 12800);
    return 0;
}

/* The disk before this one stays; older ones made by a sync go. */
static void sixPrune(NSString *dir, NSString *keep, NSString *before)
{
    for (NSString *n in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil]) {
        NSString *d = [dir stringByAppendingPathComponent:n];
        if ([n hasPrefix:@"Disk-"] && ![d isEqual:keep] && ![d isEqual:before] && sixOurs(d))
            [NSFileManager.defaultManager removeItemAtPath:d error:nil];
    }
}

/* A new disk starts in the iPhone's language instead of asking for one. */
static NSString *sixLanguage(void)
{
    NSArray *known = [@"ar-SA cs-CZ da-DK de-DE el-GR en-AU en-GB en-US es-ES es-MX fi-FI fr-CA fr-FR he-IL hr-HR hu-HU "
        "it-IT ja-JP ko-KR nl-NL no-NO pl-PL pt-BR pt-PT ro-RO ru-RU sk-SK sv-SE th-TH tr-TR zh-CN zh-HK zh-TW"
        componentsSeparatedByString:@" "];
    NSString *pref = NSLocale.preferredLanguages.firstObject ?: @"en-US";
    NSDictionary *c = [NSLocale componentsFromLocaleIdentifier:pref];
    NSString *lang = c[NSLocaleLanguageCode] ?: @"en", *region = c[NSLocaleCountryCode] ?: NSLocale.currentLocale.countryCode ?: @"";
    if ([lang isEqual:@"zh"]) {
        if ([region isEqual:@"HK"] || [region isEqual:@"MO"]) return @"zh-HK";
        return [c[NSLocaleScriptCode] isEqual:@"Hant"] || [region isEqual:@"TW"] ? @"zh-TW" : @"zh-CN";
    }
    if ([lang isEqual:@"nb"] || [lang isEqual:@"nn"]) lang = @"no";
    NSString *both = [NSString stringWithFormat:@"%@-%@", lang, region];
    if ([known containsObject:both]) return both;
    if ([lang isEqual:@"en"]) return @"en-US";
    if ([lang isEqual:@"fr"]) return @"fr-FR";
    for (NSString *k in known) if ([k hasPrefix:[lang stringByAppendingString:@"-"]]) return k;
    return @"en-US";
}

static void sixSeedSettings(NSString *tree)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *dir = [tree stringByAppendingPathComponent:@"iPod_Control/Device"];
    NSString *file = [dir stringByAppendingPathComponent:@"iPodSettings.xml"];
    if ([fm fileExistsAtPath:file]) return;
    NSString *x = @
    "<iPodSettings version=\"1.0\"><Settings><SoftwareVersion>1.2 (36B10147)</SoftwareVersion></Settings><General><SpringboardSmallIcons>0</SpringboardSmallIcons><SBIc" \
    "onHint>1</SBIconHint><PreviewPanel>0</PreviewPanel><Rotate>0</Rotate><RadioLivePause>1</RadioLivePause><SleepWakeButtonEnabled>1</SleepWakeButtonEnabled><Backli" \
    "ghtTimer>10</BacklightTimer><Brightness>40</Brightness><RequirePasscodeLock>0</RequirePasscodeLock><RadioRegion>1</RadioRegion><Wallpaper>0</Wallpaper><SleepWak" \
    "eButton>0</SleepWakeButton><HomeScreen>137624944705</HomeScreen><MusicMenu>8318</MusicMenu><Clicker>on</Clicker><FontSize>standard</FontSize><Language>LANG</Lan" \
    "guage><SortContacts>last</SortContacts></General><Temp><BacklightTimer>4294967293</BacklightTimer></Temp><Accessibility><Invert>0</Invert><MonoAudio>MONO</MonoA" \
    "udio><VoiceOverSpeakHints>1</VoiceOverSpeakHints><VoiceOverConfirm>1</VoiceOverConfirm><Speech>2</Speech><SpeechRate>130</SpeechRate><SpeechLocale>LANG</SpeechL" \
    "ocale></Accessibility><Playback><Crossfade>0</Crossfade><EnergySaver>1</EnergySaver><Shake>1</Shake><SoundCheck>0</SoundCheck><Compilations>0</Compilations><EQ>" \
    "0</EQ><VolumeLimit>256</VolumeLimit><AudiobookSpeed>normal</AudiobookSpeed><Repeat>off</Repeat><Shuffle>off</Shuffle></Playback><Resume><IsValid>0</IsValid><IsS" \
    "ingleSong>0</IsSingleSong><Repeat>0</Repeat><Shuffle>0</Shuffle><TrackMS>0</TrackMS><Playlist>0</Playlist><Track>0</Track></Resume><NowPlaying><EnergySaver>1</E" \
    "nergySaver></NowPlaying><Photos><Repeat>0</Repeat><Shuffle>0</Shuffle><TimePerSlide>3</TimePerSlide><Music>1</Music><Transitions>7</Transitions></Photos><Video>" \
    "<TvScreenFitToScreen>0</TvScreenFitToScreen><TvOut>0</TvOut><TvSignal>1</TvSignal><TvScreenAspect>0</TvScreenAspect></Video><DateTime><TwentyFourHourClock>H24</" \
    "TwentyFourHourClock><UserSet24HourSetting>1</UserSet24HourSetting><TimeOnWake>0</TimeOnWake><TimeZone>1</TimeZone><ClockFace>0</ClockFace></DateTime><Timer><Hou" \
    "rs>0</Hours><Minutes>15</Minutes></Timer><Trainer><RemoteState>1</RemoteState><WeightCustomized>0</WeightCustomized><PedometerStepGoalSet>0</PedometerStepGoalSe" \
    "t><HeightCustomized>0</HeightCustomized><GenderCustomized>0</GenderCustomized><BodyLocationCustomized>0</BodyLocationCustomized><ZoneWorkout_Enabled>0</ZoneWork" \
    "out_Enabled><ZoneWorkout_ZoneSet>0</ZoneWorkout_ZoneSet><PersonalSettingsCustomized>0</PersonalSettingsCustomized><TrainerSplashScreenShown>0</TrainerSplashScre" \
    "enShown><MeasurementSystem>0</MeasurementSystem><DistanceUnits>0</DistanceUnits><WeightUnits>0</WeightUnits><VoiceFeedback>1</VoiceFeedback><Orientation>0</Orie" \
    "ntation><Pedometer>0</Pedometer><PedometerActivty>1</PedometerActivty><Gender>0</Gender><BodyLocation>0</BodyLocation><ZoneWorkout_Low>90</ZoneWorkout_Low><Zone" \
    "Workout_High>100</ZoneWorkout_High><HROWorkout_LastActivity>12</HROWorkout_LastActivity><PowerSong>0</PowerSong><PowerPlaylist>0</PowerPlaylist><Weight>46344882" \
    "25753690435</Weight><PedometerStepGoal>0</PedometerStepGoal><Height>4640255728563519488</Height></Trainer></iPodSettings>";
    NSString *fmt = [NSDateFormatter dateFormatFromTemplate:@"j" options:0 locale:NSLocale.currentLocale];
    x = [x stringByReplacingOccurrencesOfString:@"LANG" withString:sixLanguage()];
    x = [x stringByReplacingOccurrencesOfString:@"H24" withString:[fmt containsString:@"a"] ? @"0" : @"1"];
    x = [x stringByReplacingOccurrencesOfString:@"MONO" withString:UIAccessibilityIsMonoAudioEnabled() ? @"1" : @"0"];
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    [x writeToFile:file atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

/* Makes `tree` the disk in use. `songs`: the table of synced songs, or nil. */
static BOOL sixWrite(NSString *dir, NSString *tree, NSString *songs)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *before = n6ActiveRoot(dir);
    /* The radio's buffer is 20 MB of nothing. */
    [fm removeItemAtPath:[tree stringByAppendingPathComponent:@"iPod_Control/Device/Radio/RadioBuffer"] error:nil];
    [fm createDirectoryAtPath:[tree stringByAppendingPathComponent:@"iPod_Control"] withIntermediateDirectories:YES attributes:nil error:nil];
    sixSeedSettings(tree);
    NSString *table = songs ? [NSString stringWithContentsOfFile:songs encoding:NSUTF8StringEncoding error:nil] : @"";
    NSString *name = n6NewName(@"Disk-"), *disk = [dir stringByAppendingPathComponent:name];
    if (![fm createDirectoryAtPath:disk withIntermediateDirectories:NO attributes:nil error:nil]) return NO;
    char err[512] = {0};
    NSString *vol = [disk stringByAppendingPathComponent:@"volume.fat"];
    if (nanolib_nano6_volume(tree.fileSystemRepresentation, vol.fileSystemRepresentation, err, sizeof err)) {
        fprintf(stderr, "[nano6-disk] write: %s\n", err);
        [fm removeItemAtPath:disk error:nil];
        return NO;
    }
    [table ?: @"" writeToFile:sixTable(disk) atomically:YES encoding:NSUTF8StringEncoding error:nil];
    [[NSString stringWithFormat:@"%ld\n", (long)sixPhotos(tree)] writeToFile:sixMark(disk) atomically:YES
                                                                    encoding:NSUTF8StringEncoding error:nil];
    NSUserDefaults *prefs = NSUserDefaults.standardUserDefaults;
    [prefs setObject:name forKey:@"N6Volume"];
    [prefs synchronize];
    sixPrune(dir, disk, before);
    return YES;
}

static BOOL sixDropMusic(NSString *tree)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *p in @[@"iPod_Control/Music", @"iPod_Control/Artwork", @"iPod_Control/iTunes"]) {
        NSString *f = [tree stringByAppendingPathComponent:p];
        if ([fm fileExistsAtPath:f] && ![fm removeItemAtPath:f error:nil]) return NO;
    }
    return YES;
}

/* Puts the library just published in `gen` on the disk. */
static BOOL sixImportLibrary(NSString *media, NSString *gen)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *dir = media.stringByDeletingLastPathComponent, *tree = sixTemp(dir);
    NSString *manifest = libManifest(media);
    BOOL ok = manifest && sixRead(dir, tree) && sixDropMusic(tree);
    for (NSString *line in ok ? [manifest componentsSeparatedByString:@"\n"] : @[]) {
        BOOL isFile = [line hasPrefix:@"file "], isSign = [line hasPrefix:@"sign "];
        if (!isFile && !isSign) continue;
        NSString *src = nil, *guest = libGuestPath(line, &src);
        if (!libIsMusicPath(guest) || !src) continue;
        if ([guest.pathComponents containsObject:@".."]) { ok = NO; break; }
        NSString *dest = [tree stringByAppendingPathComponent:[guest substringFromIndex:1]];
        [fm createDirectoryAtPath:dest.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
        if (isSign) {
            static const uint8_t zero[8] = {0};
            char err[512] = {0};
            ok = !nanolib_sign_cbk(src.fileSystemRepresentation, dest.fileSystemRepresentation, zero, err, sizeof err);
        } else {
            ok = [fm linkItemAtPath:src toPath:dest error:nil] || [fm copyItemAtPath:src toPath:dest error:nil];
        }
        if (!ok) break;
    }
    ok = ok && sixWrite(dir, tree, [gen stringByAppendingPathComponent:@"nowplaying.tsv"]);
    [fm removeItemAtPath:tree error:nil];
    return ok;
}

static BOOL sixEdit(BOOL (^edit)(NSString *tree), BOOL keepsSongs)
{
    if (atomic_exchange(&g_syncBusy, true)) return NO;
    NSString *dir = sixDir(), *tree = sixTemp(dir), *disk = n6ActiveRoot(dir);
    BOOL ok = sixRead(dir, tree) && edit(tree) && sixWrite(dir, tree, keepsSongs ? sixTable(disk) : nil);
    [NSFileManager.defaultManager removeItemAtPath:tree error:nil];
    atomic_store(&g_syncBusy, false);
    return ok;
}

BOOL nano6_disk_is_original(void)
{
    NSString *dir = sixDir();
    return [n6ActiveRoot(dir) isEqual:dir];
}

void nano6_disk_use_original(void) { [NSUserDefaults.standardUserDefaults removeObjectForKey:@"N6Volume"]; }

BOOL nano6_disk_read(NSString *folder)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *dir = sixDir(), *tree = sixTemp(dir);
    if (!sixRead(dir, tree)) return NO;
    [fm removeItemAtPath:[tree stringByAppendingPathComponent:@"iPod_Control/Device/Radio/RadioBuffer"] error:nil];
    BOOL ok = YES;
    if ([fm fileExistsAtPath:folder])
        ok = [fm replaceItemAtURL:[NSURL fileURLWithPath:folder] withItemAtURL:[NSURL fileURLWithPath:tree]
                   backupItemName:nil options:0 resultingItemURL:nil error:nil];
    else ok = [fm moveItemAtPath:tree toPath:folder error:nil];
    [fm removeItemAtPath:tree error:nil];
    return ok;
}

BOOL nano6_disk_write(NSString *folder)
{
    if (atomic_exchange(&g_syncBusy, true)) return NO;
    NSString *dir = sixDir(), *disk = n6ActiveRoot(dir);
    BOOL music = [NSFileManager.defaultManager fileExistsAtPath:[folder stringByAppendingPathComponent:@"iPod_Control/Music"]];
    BOOL ok = sixWrite(dir, folder, music ? sixTable(disk) : nil);
    atomic_store(&g_syncBusy, false);
    return ok;
}

BOOL nano6_disk_replace(NSString *path, NSString *source)
{
    return sixEdit(^BOOL(NSString *tree) {
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *dest = [tree stringByAppendingPathComponent:path];
        if ([fm fileExistsAtPath:dest] && ![fm removeItemAtPath:dest error:nil]) return NO;
        if (!source) return YES;
        NSString *from = [source stringByAppendingPathComponent:path];
        return [fm copyItemAtPath:[fm fileExistsAtPath:from] ? from : source toPath:dest error:nil];
    }, YES);
}

BOOL nano6_disk_drop_music(void)
{
    return sixEdit(^BOOL(NSString *tree) { return sixDropMusic(tree); }, NO);
}

NSInteger nano6_disk_photos(void)
{
    NSString *dir = sixDir(), *disk = n6ActiveRoot(dir);
    if ([disk isEqual:dir]) return 0;
    NSString *m = [NSString stringWithContentsOfFile:sixMark(disk) encoding:NSUTF8StringEncoding error:nil];
    if (m) return m.integerValue;
    if ([NSFileManager.defaultManager fileExistsAtPath:sixTable(disk)]) return 0;
    NSString *tree = sixTemp(dir);
    NSInteger n = sixRead(dir, tree) ? sixPhotos(tree) : 0;
    [NSFileManager.defaultManager removeItemAtPath:tree error:nil];
    return n;
}

NSArray<NSString *> *nano6_disk_recordings(void)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *dir = sixDir(), *disk = n6ActiveRoot(dir);
    if ([disk isEqual:dir]) return @[];
    NSString *tree = sixTemp(dir), *out = [NSTemporaryDirectory() stringByAppendingPathComponent:@"nano6-recordings"];
    [fm removeItemAtPath:out error:nil];
    [fm createDirectoryAtPath:out withIntermediateDirectories:YES attributes:nil error:nil];
    NSMutableArray *found = [NSMutableArray array];
    if (sixRead(dir, tree)) {
        for (NSString *rel in [fm enumeratorAtPath:tree]) {
            NSString *low = rel.lowercaseString, *ext = low.pathExtension;
            BOOL voice = [low hasPrefix:@"recordings/"] && [@[@"wav", @"m4a", @"aac"] containsObject:ext];
            BOOL run = [low hasPrefix:@"ipod_control/device/trainer/workouts/"] && [ext isEqual:@"xml"];
            if (!voice && !run) continue;
            NSString *to = [out stringByAppendingPathComponent:rel.lastPathComponent];
            if ([fm moveItemAtPath:[tree stringByAppendingPathComponent:rel] toPath:to error:nil]) [found addObject:to];
        }
    }
    [fm removeItemAtPath:tree error:nil];
    return found;
}
