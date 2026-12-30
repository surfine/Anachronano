/* nano_am_host.inc -- nano_am_sync.h wired to MediaPlayer and the nano's link.
 * Included by NanoQEMUBridge.m after nano_library.inc. Main thread only. */

static NSMutableDictionary<NSNumber *, NSString *> *g_proxyStoreIDs;
static NSMutableDictionary<NSNumber *, NSString *> *g_titlesByPid;
static NSMutableDictionary<NSNumber *, NSNumber *> *g_durations;
static NSMutableDictionary<NSNumber *, NSNumber *> *g_alias;
static NSMutableDictionary<NSString *, NSNumber *> *g_byStore;
static NSMutableDictionary<NSString *, NSMutableArray<NSNumber *> *> *g_byName;
static NSString *g_tableKey;
static double g_lastReloadCheck;
static BOOL g_ownsPlayback;

static AmSync g_am;
static NSUInteger g_amTurn;             /* +1 with every start: older ones are void */
static BOOL g_amFailed;
static BOOL g_amAsked;                  /* Music was told to play */
static BOOL g_amOld;                    /* Music still had this song before */
static BOOL g_amSeen;
static NSArray<NSNumber *> *g_queue;    /* the nano's queue, as last read */
static uint32_t g_repeat;
static uint32_t g_queueSeq;
static AmAct g_owed;                    /* a command the nano could not take yet */
static double g_owedAt;
static double g_wakeAt;                 /* first sample after coming back */
static double g_holdUntil;              /* a handoff is under way */
static NSString *g_notice;
static uint64_t g_mappedFrom, g_mappedTo;
static double g_touchedAt;
static double g_waitSince, g_waitPoke;
static BOOL g_assist;
static BOOL g_six;
static BOOL g_noticeCalm;    /* g_notice reports no failure */
static BOOL g_waiting;

static double amNow(void) { return NSProcessInfo.processInfo.systemUptime; }
static BOOL amAuthed(void) { return MPMediaLibrary.authorizationStatus == MPMediaLibraryAuthorizationStatusAuthorized; }

static uint64_t amHex(NSString *s) { return strtoull(s.UTF8String, NULL, 16); }
static NSString *amName(NSString *t, NSString *a) { return [NSString stringWithFormat:@"%@\x1f%@", libKey(t), libKey(a)]; }

/* The library the nano has in now. */
static NSString *amMounted(NSString *root)
{
    NSArray *l = [[NSString stringWithContentsOfFile:[root stringByAppendingPathComponent:@"inuse"]
                                            encoding:NSUTF8StringEncoding error:nil] componentsSeparatedByString:@"\n"];
    return l.count > 1 ? l[1] : @"";
}

static NSString *amPublished(NSString *root)
{
    NSFileHandle *h = [NSFileHandle fileHandleForReadingAtPath:[root stringByAppendingPathComponent:@"manifest"]];
    NSData *d = [h readDataUpToLength:128 error:nil];
    [h closeFile];
    if (!d.length) return nil;
    NSString *s = [[NSString alloc] initWithData:d encoding:NSISOLatin1StringEncoding];
    return [s hasPrefix:@"N7MEDIA1 "] && [s containsString:@"\n"] ? libManifestID(s) : nil;
}

/* The folder with the tables of generation `ident`. */
static NSString *amTables(NSString *root, NSString *ident)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *gen = [root stringByAppendingPathComponent:[@"gen-" stringByAppendingString:ident ?: @""]];
    NSString *dir = gen, *m = nil;
    for (int i = 0; i < 50; i++) {
        if ([fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"nowplaying.tsv"]]) return dir;
        /* Photos or a video were added since: the songs are in an older one. */
        m = [NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:@"previous-manifest"]
                                      encoding:NSUTF8StringEncoding error:nil];
        if (![m hasPrefix:@"N7MEDIA1 "] || ![m containsString:@"\n"]) break;
        NSString *host = nil;
        NSRange r = [m rangeOfString:@" /iPod_Control/Music/F99/"];
        if (r.location == NSNotFound) return gen;
        libGuestPath([[m substringFromIndex:r.location] componentsSeparatedByString:@"\n"][0], &host);
        NSString *next = libRebase(host, root).stringByDeletingLastPathComponent;
        if (!next || [next isEqual:dir]) break;
        dir = next;
    }
    return root;    /* from before the tables went with their generation */
}

static NSArray<NSArray<NSString *> *> *amRows(NSString *dir, NSString *name)
{
    NSString *s = [NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:name]
                                            encoding:NSUTF8StringEncoding error:nil];
    NSMutableArray *rows = [NSMutableArray array];
    for (NSString *line in [s componentsSeparatedByString:@"\n"])
        if (line.length > 16) [rows addObject:[line componentsSeparatedByString:@"\t"]];
    return rows;
}

static void loadProxyTableIfChanged(BOOL force)
{
    if (!g_mediaDir.length) return;
    double now = amNow();
    if (!force && now - g_lastReloadCheck < 1.0) return;
    g_lastReloadCheck = now;
    NSString *mounted = amMounted(g_mediaDir), *published = amPublished(g_mediaDir);
    g_waiting = published && ![published isEqual:mounted];
    NSString *key = [NSString stringWithFormat:@"%@|%@", mounted, published ?: @""];
    if (!force && [key isEqual:g_tableKey]) return;
    g_tableKey = key;

    g_proxyStoreIDs = [NSMutableDictionary dictionary];
    g_titlesByPid = [NSMutableDictionary dictionary];
    g_durations = [NSMutableDictionary dictionary];
    g_alias = [NSMutableDictionary dictionary];
    g_byStore = [NSMutableDictionary dictionary];
    g_byName = [NSMutableDictionary dictionary];
    g_mappedFrom = g_mappedTo = 0;
    if (!published) return;
    NSString *dir = amTables(g_mediaDir, mounted.length ? mounted : published);
    for (NSArray *c in amRows(dir, @"nowplaying.tsv")) {
        uint64_t pid = amHex(c[0]);
        if (!pid || c.count < 5) continue;
        g_titlesByPid[@(pid)] = c[1];
        g_durations[@(pid)] = @([c[4] doubleValue] / 1000);
    }
    for (NSArray *c in amRows(dir, @"applemusic.tsv")) {
        uint64_t pid = amHex(c[0]);
        if (!pid || pid == UINT64_MAX || c.count < 2) continue;
        NSString *store = libStore(c[1]);
        g_proxyStoreIDs[@(pid)] = store;
        if (store.length) g_byStore[store] = @(pid);
        if (c.count > 2) g_durations[@(pid)] = @([c[2] doubleValue] / 1000);
        if (c.count > 3) g_titlesByPid[@(pid)] = c[3];
        if (c.count > 4) {
            NSString *k = amName(c[3], c[4]);
            if (!g_byName[k]) g_byName[k] = [NSMutableArray array];
            [g_byName[k] addObject:@(pid)];
        }
    }
    for (NSArray *c in amRows(dir, @"alias.tsv"))
        if (c.count > 1) g_alias[@(amHex(c[0]))] = @(amHex(c[1]));
}

static BOOL amIsProxy(uint64_t pid) { return pid && g_proxyStoreIDs[@(pid)] != nil; }

/* Music may report a song under another id than the library's. */
static uint64_t amMap(MPMediaItem *it)
{
    if (!it) return 0;
    uint64_t pid = it.persistentID;
    if (pid && pid == g_mappedFrom) return g_mappedTo;
    NSNumber *to = g_durations[@(pid)] ? @(pid) : g_alias[@(pid)];
    if (!to) {
        NSString *store = libStore(it.playbackStoreID);
        if (store.length) to = g_byStore[store];
    }
    if (!to) {
        for (NSNumber *c in g_byName[amName(it.title, it.artist)]) {
            if (fabs(g_durations[c].doubleValue - it.playbackDuration) < 3) { to = c; break; }
        }
    }
    uint64_t r = to ? to.unsignedLongLongValue : (pid ?: 1);
    g_mappedFrom = pid; g_mappedTo = r;
    return r;
}

static MPMediaItem *findMediaItem(uint64_t pid, NSString *storeID)
{
    if (!amAuthed()) return nil;
    MPMediaLibrary *lib = [MPMediaLibrary defaultMediaLibrary];
    if (pid && [lib respondsToSelector:@selector(itemWithPersistentID:verifyExistence:)]) {
        @try {
            MPMediaItem *it = [lib itemWithPersistentID:pid verifyExistence:YES];
            if (it && it.persistentID == pid) return it;
        } @catch (NSException *e) {}
    }
    if (pid) {
        MPMediaQuery *q = [[MPMediaQuery alloc] init];
        [q addFilterPredicate:[MPMediaPropertyPredicate predicateWithValue:@(pid)
                                                               forProperty:MPMediaItemPropertyPersistentID]];
        MPMediaItem *it = q.items.firstObject;
        if (it && it.persistentID == pid) return it;
    }
    long long sid = libStore(storeID).longLongValue;
    if (sid > 0 && [lib respondsToSelector:@selector(itemWithStoreID:)]) {
        @try {
            MPMediaItem *it = [lib itemWithStoreID:sid];
            if (it) return it;
        } @catch (NSException *e) {}
    }
    return nil;
}

/* ------------------------------------------------------------ test double */
#if TARGET_OS_SIMULATOR
/* -nanoFakeMusic: a stand-in for Music, driven by lines in media/fake-cmd. */
static BOOL g_fake;
static struct { uint64_t pid; int play; double pos, t; BOOL fail; } g_fk;
static double fakePos(void) { return g_fk.pos + (g_fk.play == AM_PLAYING ? amNow() - g_fk.t : 0); }
static void fakeSet(uint64_t pid, int play, double pos) { g_fk.pid = pid; g_fk.play = play; g_fk.pos = pos; g_fk.t = amNow(); }
static void fakeLog(NSString *s)
{
    NSString *f = [g_mediaDir stringByAppendingPathComponent:@"fake-log"];
    FILE *o = fopen(f.fileSystemRepresentation, "a");
    if (o) { fprintf(o, "%.1f %s\n", amNow(), s.UTF8String); fclose(o); }
}
static void fakePoll(void)
{
    NSString *f = [g_mediaDir stringByAppendingPathComponent:@"fake-cmd"];
    NSString *c = [NSString stringWithContentsOfFile:f encoding:NSUTF8StringEncoding error:nil];
    if (c) {
        [NSFileManager.defaultManager removeItemAtPath:f error:nil];
        NSArray *w = [libText(c) componentsSeparatedByString:@" "];
        NSString *a = w[0]; NSString *b = w.count > 1 ? w[1] : @"";
        if ([a isEqual:@"fail"]) g_fk.fail = b.intValue;
        if ([a isEqual:@"gplay"]) linkSendCmd(NANO7_LINK_PLAY, 1);
        if ([a isEqual:@"pause"]) fakeSet(g_fk.pid, AM_PAUSED, fakePos());
        if ([a isEqual:@"play"]) fakeSet(g_fk.pid, AM_PLAYING, fakePos());
        if ([a isEqual:@"seek"]) fakeSet(g_fk.pid, g_fk.play, b.doubleValue);
        if ([a isEqual:@"song"]) fakeSet(amHex(b), AM_PLAYING, 0);
        if ([a isEqual:@"guest"]) {
            uint64_t ids[8]; uint32_t n = 0;
            for (NSUInteger i = 1; i < w.count && n < 8; i++) ids[n++] = amHex(w[i]);
            linkPlaySongs(ids, n, 0, 0, 0, 1);
        }
        if ([a isEqual:@"gpause"]) linkSendCmd(NANO7_LINK_PLAY, 0);
        if ([a isEqual:@"gnext"]) linkSendCmd(NANO7_LINK_SKIP, 1);
        fakeLog([@"cmd " stringByAppendingString:libText(c)]);
    }
    double d = g_durations[@(g_fk.pid)].doubleValue;
    if (g_fk.play == AM_PLAYING && d > 0 && fakePos() >= d) {
        NSUInteger i = [g_queue indexOfObject:@(g_fk.pid)];
        if (g_queue && i != NSNotFound && i + 1 < g_queue.count) fakeSet(g_queue[i + 1].unsignedLongLongValue, AM_PLAYING, 0);
        else fakeSet(g_fk.pid, AM_NONE, 0);
    }
}
#define FAKE g_fake
BOOL nano_qemu_fake_music_active(void) { return g_fake; }
uint64_t nano_qemu_fake_music_pid(void) { return g_fk.pid; }
double nano_qemu_fake_music_pos(void) { return fakePos(); }
BOOL nano_qemu_fake_music_playing(void) { return g_fk.play == AM_PLAYING; }
double nano_qemu_fake_music_duration(uint64_t pid)
{
    double d = g_durations[@(pid)].doubleValue;
    return d > 0 ? d : 0;
}
void nano_qemu_fake_music_play(uint64_t pid, double pos)
{
    fakeSet(pid, AM_PLAYING, pos);
    fakeLog([NSString stringWithFormat:@"handoff play %llx at %.1f", pid, pos]);
}
void nano_qemu_fake_music_pause(void)
{
    if (g_fk.pid) fakeSet(g_fk.pid, AM_PAUSED, fakePos());
}
#else
#define FAKE 0
#define fakeLog(...)
#define fakeSet(a, b, c)
#define fakePos() 0.0
static struct { uint64_t pid; int play; BOOL fail; } g_fk;
#endif

/* ------------------------------------------------------------ Music side */

static MPMusicPlayerController *amMusic(void) { return [MPMusicPlayerController systemMusicPlayer]; }

static void amReadQueue(void)
{
    if (g_queueSeq && g_link->h_seq == g_queueSeq && __atomic_load_n(&g_link->g_ack, __ATOMIC_ACQUIRE) == g_queueSeq) {
        g_queueSeq = 0;
        uint32_t n = MIN(g_link->g_count, (uint32_t)NANO7_LINK_SONGS);
        NSMutableArray *q = [NSMutableArray arrayWithCapacity:n];
        for (uint32_t i = 0; i < n; i++) [q addObject:@(g_link->g_song[i])];
        g_queue = q;
        g_repeat = g_link->g_repeat;
    }
}

static void amAskQueue(void)
{
    if (!g_queueSeq && linkSendCmd(NANO7_LINK_QUEUE, 0)) g_queueSeq = g_link->h_seq;
}

/* The songs Music gets: this one and those after it that Music plays too, so
 * that it goes on by itself while the app is in the background. */
static NSArray<NSNumber *> *amWindow(uint64_t pid)
{
    NSMutableArray *w = [NSMutableArray arrayWithObject:@(pid)];
    NSUInteger i = g_queue ? [g_queue indexOfObject:@(pid)] : NSNotFound;
    if (i == NSNotFound) return w;
    NSMutableSet *seen = [NSMutableSet setWithObject:@(pid)];
    for (NSUInteger k = i + 1; k < g_queue.count && w.count < 150; k++) {
        NSNumber *n = g_queue[k];
        if (!amIsProxy(n.unsignedLongLongValue)) break;
        if ([seen containsObject:n]) break;
        [seen addObject:n];
        [w addObject:n];
    }
    return w;
}

static void amBegin(uint64_t pid, double at, int attempt, NSUInteger turn)
{
    if (turn != g_amTurn) return;
    if (FAKE) {
        fakeLog([NSString stringWithFormat:@"start %llx at %.1f window %lu", pid, at, (unsigned long)amWindow(pid).count]);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            if (turn != g_amTurn) return;
            if (g_fk.fail) g_amFailed = YES;
            else { g_amAsked = YES; fakeSet(pid, AM_PLAYING, at); }
        });
        return;
    }
    MPMusicPlayerController *sys = amMusic();
    NSString *store = libStore(g_proxyStoreIDs[@(pid)]);
    MPMediaItem *item = findMediaItem(pid, store);
    if (attempt > 0 && store.length) item = nil;
    double start = at > 3 ? at : 0;
    @try {
        sys.shuffleMode = MPMusicShuffleModeOff;
        sys.repeatMode = g_repeat == 1 ? MPMusicRepeatModeOne : MPMusicRepeatModeNone;
        if (item) {
            NSMutableArray *items = [NSMutableArray arrayWithObject:item];
            BOOL fast = [[MPMediaLibrary defaultMediaLibrary] respondsToSelector:@selector(itemWithPersistentID:verifyExistence:)];
            NSArray *w = amWindow(pid);
            for (NSUInteger i = 1; fast && !attempt && i < w.count; i++) {
                MPMediaItem *n = findMediaItem([w[i] unsignedLongLongValue], nil);
                if (!n) break;
                [items addObject:n];
            }
            MPMusicPlayerMediaItemQueueDescriptor *d = [[MPMusicPlayerMediaItemQueueDescriptor alloc]
                initWithItemCollection:[MPMediaItemCollection collectionWithItems:items]];
            d.startItem = item;
            if (start > 0) [d setStartTime:start forItem:item];
            [sys setQueueWithDescriptor:d];
        } else if (store.length) {
            MPMusicPlayerStoreQueueDescriptor *d = [[MPMusicPlayerStoreQueueDescriptor alloc] initWithStoreIDs:@[store]];
            d.startItemID = store;
            if (start > 0) [d setStartTime:start forItemWithStoreID:store];
            [sys setQueueWithDescriptor:d];
        } else {
            g_amFailed = YES;
            return;
        }
    } @catch (NSException *e) {
        g_amFailed = YES;
        return;
    }
    [sys prepareToPlayWithCompletionHandler:^(NSError *err) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (turn != g_amTurn) return;
            if (err) fprintf(stderr, "[nano-music] prepare: %s\n", err.description.UTF8String);
            /* Music sometimes reports an error and plays all the same. */
            if (err && attempt == 0) { g_amFailed = YES; return; }
            g_amAsked = YES;
            if (start > 0 && fabs(sys.currentPlaybackTime - start) > 2) sys.currentPlaybackTime = start;
            [sys play];
        });
    }];
}

static void amStart(uint64_t pid, double at, int attempt)
{
    NSUInteger turn = ++g_amTurn;
    g_amFailed = NO;
    g_amAsked = NO;
    setAudioProxy(YES);
    /* Stop what played before at once. */
    g_amOld = g_am.hpid == pid && g_am.hplay == AM_PLAYING;
    if (FAKE) { if (g_fk.pid) fakeSet(g_fk.pid, AM_PAUSED, fakePos()); }
    else if (amMusic().playbackState == MPMusicPlaybackStatePlaying) [amMusic() pause];
    g_queueSeq = 0;
    amAskQueue();
    __block int tries = 0;
    __block void (^wait)(void);
    void (^poll)(void) = ^{
        if (turn != g_amTurn) { wait = nil; return; }
        amReadQueue();
        if (g_queueSeq && ++tries < 12) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_main_queue(), wait);
            return;
        }
        wait = nil;
        amBegin(pid, at, attempt, turn);
    };
    wait = poll;
    poll();
}

/* ------------------------------------------------------------- nano side */

static BOOL amLoadGuest(AmAct a)
{
    NSArray<NSNumber *> *q = g_queue;
    NSUInteger i = q ? [q indexOfObject:@(a.pid)] : NSNotFound;
    uint32_t rep = 3;
    if (i == NSNotFound) {
        NSMutableArray *list = [NSMutableArray array];
        i = 0;
        MPMusicPlayerController *sys = FAKE ? nil : amMusic();
        if ([sys respondsToSelector:@selector(numberOfItems)] && [sys respondsToSelector:@selector(nowPlayingItemAtIndex:)]) {
            @try {
                NSUInteger total = [sys numberOfItems], cur = sys.indexOfNowPlayingItem;
                if (total > 0 && total < 100000 && cur < total) {
                    for (NSUInteger k = cur > 32 ? cur - 32 : 0; k < MIN(total, cur + 128); k++) {
                        uint64_t p = k == cur ? a.pid : amMap([sys nowPlayingItemAtIndex:k]);
                        if (!amIsProxy(p)) continue;
                        if (k == cur) i = list.count;
                        [list addObject:@(p)];
                    }
                }
            } @catch (NSException *e) { [list removeAllObjects]; }
        }
        if (!list.count) { [list addObject:@(a.pid)]; i = 0; }
        q = list;
        if (sys) rep = sys.repeatMode == MPMusicRepeatModeOne ? 1 : sys.repeatMode == MPMusicRepeatModeAll ? 2 : 0;
    }
    uint32_t n = (uint32_t)MIN(q.count, (NSUInteger)NANO7_LINK_SONGS);
    uint64_t *ids = malloc(n * sizeof *ids);
    for (uint32_t k = 0; k < n; k++) ids[k] = q[k].unsignedLongLongValue;
    BOOL ok = linkPlaySongs(ids, n, (uint32_t)i, (uint32_t)(a.at * 1000), rep, a.play);
    free(ids);
    if (ok) g_queue = q;
    return ok;
}

static BOOL amGuest(AmAct a)
{
    switch (a.what) {
    case AM_GUEST_LOAD: return amLoadGuest(a);
    case AM_GUEST_PLAY: return linkSendCmd(NANO7_LINK_PLAY, 1);
    case AM_GUEST_PAUSE: return linkSendCmd(NANO7_LINK_PLAY, 0);
    default: return YES;
    }
}

static void amDo(AmAct a)
{
    if (a.what == AM_DO_NOTHING) return;
    fakeLog([NSString stringWithFormat:@"do %d %llx at %.1f", a.what, a.pid, a.at]);
    switch (a.what) {
    case AM_HOST_START: amStart(a.pid, a.at, a.attempt); break;
    case AM_HOST_PLAY:
        if (FAKE) fakeSet(g_fk.pid, AM_PLAYING, fakePos()); else [amMusic() play];
        break;
    case AM_HOST_PAUSE:
        g_amTurn++;
        if (FAKE) { if (g_fk.pid) fakeSet(g_fk.pid, AM_PAUSED, fakePos()); }
        else [amMusic() pause];
        break;
    case AM_HOST_SEEK:
        if (FAKE) fakeSet(g_fk.pid, g_fk.play, a.at); else amMusic().currentPlaybackTime = a.at;
        break;
    case AM_FAILED:
        g_amTurn++;
        g_notice = NT(@"Apple Music can't play this song. Check your connection and subscription.");
        break;
    default:
        if (!amGuest(a)) { g_owed = a; g_owedAt = amNow(); }
    }
}

static void amReset(double delay)
{
    am_reset(&g_am);
    g_amTurn++;
    g_amFailed = NO;
    g_owed.what = AM_DO_NOTHING;
    g_wakeAt = amNow() + delay;
}

static BOOL amFollows(uint64_t a, uint64_t b)
{
    if (!a || !b || !g_queue) return NO;
    NSUInteger i = [g_queue indexOfObject:@(a)];
    return i != NSNotFound && i + 1 < g_queue.count && g_queue[i + 1].unsignedLongLongValue == b;
}

static void amTick(uint64_t gpid, uint32_t gplay, double gpos)
{
    double now = amNow();
    if (!g_bridgeActive || g_six) return;
    if (!g_amSeen) { g_amSeen = YES; g_wakeAt = MAX(g_wakeAt, now + 1.5); }
    if (now < g_wakeAt || now < g_holdUntil) return;
    if (!g_proxyStoreIDs.count) {
        if (g_ownsPlayback) {
            amDo(am_act(AM_HOST_PAUSE, g_am.pid, 0, false));
            amReset(0);
            g_ownsPlayback = NO;
            setAudioProxy(NO);
        }
        return;
    }
    if (!FAKE && !amAuthed()) {
        if (gplay == AM_PLAYING && amIsProxy(gpid) && gpid != g_am.gpid)
            g_notice = NT(@"Allow access to Media & Apple Music in Settings.");
        g_am.gpid = gpid;
        return;
    }
    amReadQueue();
    if (g_owed.what != AM_DO_NOTHING) {
        if (amGuest(g_owed) || now - g_owedAt > 5) g_owed.what = AM_DO_NOTHING;
        else return;
    }

    AmIn in = {0};
    in.now = now;
    in.gpid = gpid == UINT64_MAX ? 0 : gpid;
    in.gplay = (int)gplay;
    in.gpos = gpos;
    in.gdur = g_durations[@(in.gpid)].doubleValue;
    in.gproxy = !g_link->g_film && amIsProxy(in.gpid);
    in.gbusy = g_link->h_seq != __atomic_load_n(&g_link->g_ack, __ATOMIC_ACQUIRE) && !g_queueSeq;
    in.failed = g_amFailed;
    if (FAKE) {
#if TARGET_OS_SIMULATOR
        fakePoll();
#endif
        in.hpid = g_fk.pid; in.hplay = g_fk.play; in.hpos = fakePos();
    } else {
        MPMusicPlayerController *sys = amMusic();
        MPMediaItem *cur = sys.nowPlayingItem;
        in.hpid = amMap(cur);
        switch (sys.playbackState) {
        case MPMusicPlaybackStatePlaying:
        case MPMusicPlaybackStateSeekingForward:
        case MPMusicPlaybackStateSeekingBackward: in.hplay = AM_PLAYING; break;
        case MPMusicPlaybackStatePaused: in.hplay = AM_PAUSED; break;
        default: in.hplay = AM_NONE;
        }
        double t = sys.currentPlaybackTime;
        in.hpos = isfinite(t) && t > 0 && t < 86400 ? t : 0;
        in.hdur = cur.playbackDuration;
        /* Started from the catalog under yet another id and name: it is ours. */
        if (g_am.phase == AM_STARTING && g_amAsked && in.hplay == AM_PLAYING && in.hpid && !amIsProxy(in.hpid) &&
            now - g_am.since > 1 && fabs(in.hdur - in.gdur) < 3 && cur.persistentID) {
            g_mappedFrom = cur.persistentID; g_mappedTo = in.hpid = g_am.pid;
        }
    }
    /* What played before the new queue is in. */
    if (g_am.phase == AM_STARTING && g_amOld && !g_amAsked && in.hpid == g_am.pid) in.hplay = AM_PAUSED;
    if (in.hdur <= 0) in.hdur = g_durations[@(in.hpid)].doubleValue;
    in.hproxy = amIsProxy(in.hpid);
    in.hnext = amFollows(in.gpid, in.hpid);
    in.gnext = amFollows(in.hpid, in.gpid);
    /* Only a hand on the nano moves its position. Otherwise a late reading. */
    if (g_am.seen && in.gpid == g_am.gpid && now - g_touchedAt > 4 && in.gpos > 3) {
        double expect = g_am.gpos + (g_am.gplay == AM_PLAYING ? now - g_am.t : 0);
        if (fabs(in.gpos - expect) > AM_JUMP) g_am.gpos = in.gpos - (expect - g_am.gpos);
    }
    BOOL changed = in.gpid != g_am.gpid;
    amDo(am_step(&g_am, &in));
    if (changed && in.gproxy && g_am.phase == AM_FOLLOW && (!g_queue || ![g_queue containsObject:@(in.gpid)])) amAskQueue();
    if (g_am.phase != AM_STARTING) g_amOld = NO;
    g_ownsPlayback = am_owns(&g_am);
    setAudioProxy(g_ownsPlayback || in.gproxy);
}

/* A new library goes in only while the screen is lit and nothing plays. */
static void amAssist(void)
{
    if (!g_assist || !g_bridgeActive || g_six) return;
    double now = amNow();
    if (!g_waiting || now - g_waitSince > 120) { g_assist = NO; return; }
    if (now - g_waitPoke < 4) return;
    if (g_link->g_play == NANO7_PLAY_PLAYING) {
        if (linkSendCmd(NANO7_LINK_PLAY, 0)) g_waitPoke = now;
    } else if (!g_link->g_screen) {
        if (linkSendCmd(NANO7_LINK_SCREEN, 1)) g_waitPoke = now;
    } else if (linkSendCmd(NANO7_LINK_ACTIVITY, 0)) {
        g_waitPoke = now;
    }
}

/* Handoff of a song Music plays for the nano: both are one player already. */
static BOOL amHandoff(void)
{
    if (!linkAlive() || !g_proxyStoreIDs.count || !amAuthed()) return NO;
    uint64_t g = (uint64_t)g_link->g_id_hi << 32 | g_link->g_id_lo;
    if (g_link->g_play != NANO7_PLAY_NONE && amIsProxy(g)) {
        if (g_link->g_play != NANO7_PLAY_PLAYING) linkSendCmd(NANO7_LINK_PLAY, 1);
        g_notice = NT(@"Music is already playing this song.");
        g_noticeCalm = YES;
        return YES;
    }
    MPMusicPlayerController *sys = amMusic();
    uint64_t h = amMap(sys.nowPlayingItem);
    if (amIsProxy(h) && g_link->g_play != NANO7_PLAY_PLAYING) {
        double t = sys.currentPlaybackTime;
        if (!isfinite(t) || t < 0) t = 0;
        [sys play];
        AmIn in = {0};
        in.now = amNow(); in.hpid = h; in.hplay = AM_PLAYING; in.hpos = t;
        g_am.seen = true;
        amDo(am_lead(&g_am, &in));
        g_ownsPlayback = YES;
        setAudioProxy(YES);
        return YES;
    }
    return NO;
}
