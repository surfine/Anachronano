// SPDX-License-Identifier: MIT
/*
 * unity.m -- one song on both sides: iOS's Music app and the nano.
 *
 * The nano's library has iOS's own persistent ids, so a queue is a list of
 * ids on both sides.  Coming in, the nano gets Music's queue in the order it
 * plays (shuffled or not), the song and the position; going out, Music gets
 * the nano's.  When the queue is still the one Music gave, Music keeps its
 * own, with its shuffle setting, and only changes the song and the position.
 *
 * Some calls are not in the SDK's headers; all are in iOS 5.1's
 * MediaPlayer.framework and checked for before use.
 *
 * MRC, iOS 5.1 APIs.
 */
#import <UIKit/UIKit.h>
#import <MediaPlayer/MediaPlayer.h>
#include <notify.h>
#include <unistd.h>
#include <math.h>
#include "coldboot-machine-20261201/nano7_link.h"
#import "unity.h"
#import "link.h"
#import "audio.h"
#import "mic.h"
#include "testhooks.h"

@interface MPMusicPlayerController (NanoUnity)
- (NSUInteger)numberOfItems;
- (NSUInteger)indexOfNowPlayingItem;
- (MPMediaItem *)nowPlayingItemAtIndex:(NSUInteger)i;
@end
@interface MPMediaLibrary (NanoUnity)
- (MPMediaItem *)itemWithPersistentID:(unsigned long long)pid
                      verifyExistence:(BOOL)verify;
@end

#define LEAD_MS     600         /* from asking the nano until it is heard */
#define NEAR_MS     1500        /* the same position */

typedef struct { unsigned n, index; uint64_t id[NANO7_LINK_SONGS]; } Queue;

static MPMusicPlayerController *g_music;
static Queue g_in;                  /* Music's queue, as it was read */
static int g_inUsed;                /* the nano plays it */
static int g_repeat;
static enum { IN_NONE, IN_READING, IN_READY, IN_SENT } g_state;
static unsigned g_turn;             /* +1 on each enter and leave */
static int g_onlyPlaying, g_wasPlaying;

static uint64_t idOf(MPMediaItem *i)
{
    return [[i valueForProperty:MPMediaItemPropertyPersistentID]
            unsignedLongLongValue];
}

static int music(void)
{
    if (!g_music) {
        g_music = [[MPMusicPlayerController iPodMusicPlayer] retain];
    }
    return [g_music respondsToSelector:@selector(numberOfItems)] &&
           [g_music respondsToSelector:@selector(indexOfNowPlayingItem)] &&
           [g_music respondsToSelector:@selector(nowPlayingItemAtIndex:)] &&
           [MPMediaLibrary instancesRespondToSelector:
               @selector(itemWithPersistentID:verifyExistence:)];
}

static uint32_t musicMs(void)
{
    double t = [g_music currentPlaybackTime];

    return t > 0 && t < 1e6 ? (uint32_t)(t * 1000) : 0;
}

int nano_unity_locked(void)
{
    static int token = -1;
    uint64_t v = 0;

    if (token < 0 &&
        notify_register_check("com.apple.springboard.lockstate", &token)) {
        token = -1;
        return 0;
    }
    return !notify_get_state(token, &v) && v;
}

void nano_unity_sound(void)
{
    if (g_music && [g_music playbackState] == MPMusicPlaybackStatePlaying) {
        [g_music pause];
    }
}

/* ------------------------------------------------------------------ in --- */

void nano_unity_enter(int onlyPlaying)
{
    unsigned turn = ++g_turn;

    g_state = IN_NONE;
#ifdef NANO_TEST
    if (test_alone()) {
        return;
    }
#endif
    if (!music()) {
        return;
    }
    g_state = IN_READING;
    g_onlyPlaying = onlyPlaying;
    /* 3 ms for each song, and seconds when Music has to start first */
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
        Queue *q = calloc(1, sizeof(*q));
        MPMusicPlaybackState st = [g_music playbackState];
        int rep = [g_music repeatMode];
        NSUInteger n = [g_music numberOfItems];

        /* a new app hears "stopped" until Music has told it better */
        for (int i = 0; n && st == MPMusicPlaybackStateStopped && i < 15 &&
                        turn == g_turn; i++) {
            usleep(100000);
            st = [g_music playbackState];
        }
        if (q && st != MPMusicPlaybackStateStopped &&
            (st == MPMusicPlaybackStatePlaying || !onlyPlaying)) {

            for (NSUInteger i = 0; n <= NANO7_LINK_SONGS && i < n &&
                                   turn == g_turn; i++) {
                q->id[q->n++] = idOf([g_music nowPlayingItemAtIndex:i]);
            }
            q->index = (unsigned)[g_music indexOfNowPlayingItem];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (turn == g_turn) {
                g_state = IN_NONE;
                if (q && q->n) {
                    if (q->n != g_in.n ||
                        memcmp(q->id, g_in.id, q->n * sizeof(q->id[0]))) {
                        g_inUsed = 0;
                    }
                    g_in = *q;
                    g_repeat = rep >= MPMusicRepeatModeNone &&
                               rep <= MPMusicRepeatModeAll ?
                               rep - MPMusicRepeatModeNone : 3;
                    g_state = IN_READY;
                }
            }
            free(q);
        });
        [pool drain];
    });
}

static void hand_in(void)
{
    MPMusicPlaybackState st = [g_music playbackState];
    MPMediaItem *it = [g_music nowPlayingItem];
    uint64_t pid = idOf(it);
    uint32_t ms = musicMs(), pos;
    double len = [[it valueForProperty:MPMediaItemPropertyPlaybackDuration]
                  doubleValue] * 1000;
    unsigned i;
    int play = st == MPMusicPlaybackStatePlaying;

    g_state = IN_NONE;
    /* somebody has begun to play on the nano, or nothing is there to take */
    if (!it || nano_link_playing() || (!play && (g_onlyPlaying ||
                                       st == MPMusicPlaybackStateStopped))) {
        return;
    }
    /* A film is open there: the nano would play the song on the film's page.
     * Music goes on by itself until the film does.  The same with the recorder:
     * the song would end the recording. */
    if (nano_link_film() || nano_mic_open()) {
        return;
    }
    if (g_in.index >= g_in.n || g_in.id[g_in.index] != pid) {
        for (i = 0; i < g_in.n && g_in.id[i] != pid; i++) {
        }
        if (i == g_in.n) {
            nano_unity_enter(g_onlyPlaying);    /* another queue by now */
            return;
        }
        g_in.index = i;
    }
    if (!play && nano_link_song_at(&pos) == pid &&
        abs((int)(pos - ms)) < NEAR_MS) {
        return;                         /* the nano is there already */
    }
    if (play && ms + LEAD_MS + 1000 < len) {
        ms += LEAD_MS;
    }
    g_wasPlaying = play;
    if (nano_link_play_songs(g_in.id, g_in.n, g_in.index, ms, g_repeat, play)) {
        g_state = IN_SENT;
    } else {
        g_state = IN_READY;             /* a request is under way: again */
    }
}

int nano_unity_has(unsigned long long pid)
{
    return music() && idOf([g_music nowPlayingItem]) == pid;
}

int nano_unity_busy(void)
{
    return g_state != IN_NONE;
}

int nano_unity_tick(void)
{
    int r;

    if (g_state == IN_READY) {
        hand_in();
    } else if (g_state == IN_SENT && (r = nano_link_songs_done()) != 0) {
        g_state = IN_NONE;
        g_inUsed = r > 0;
        if (r > 0 && g_wasPlaying) {
            nano_unity_sound();
        }
    }
    return nano_unity_busy();
}

/* ----------------------------------------------------------------- out --- */

/* Music's queue is still the one it gave to the nano */
static int same_queue(const uint64_t *id, unsigned n)
{
    unsigned i, k = 0;

    if (!g_inUsed || [g_music numberOfItems] != g_in.n) {
        return 0;
    }
    /* the nano's has the same songs, less those it does not know */
    for (i = 0; i < g_in.n && k < n; i++) {
        k += g_in.id[i] == id[k];
    }
    return k == n && idOf([g_music nowPlayingItem]) == g_in.id[g_in.index];
}

/* Music has the song at pos, not playing */
static int music_set(const uint64_t *id, unsigned n, unsigned index, int rep,
                     uint32_t pos, int play)
{
    MPMediaLibrary *lib = [MPMediaLibrary defaultMediaLibrary];
    MPMediaItem *it = [lib itemWithPersistentID:id[index] verifyExistence:YES];
    NSMutableArray *a;
    unsigned i;

    if (!it) {
        return 0;
    }
    /* always: what its getters say may be from before the app slept */
    if (rep >= 0 && rep <= 2) {
        [g_music setRepeatMode:rep + MPMusicRepeatModeNone];
    }
    /* Music counts a play or a skip for a song it leaves, by where that was.
     * The nano has gone on with it and counted: leave from the start, which is
     * neither */
    if (idOf([g_music nowPlayingItem]) != id[index]) {
        [g_music setCurrentPlaybackTime:0];
    }
    /* paused where it was: nothing has happened, and the queue stays */
    if (!same_queue(id, n) &&
        (play || idOf([g_music nowPlayingItem]) != id[index] ||
         abs((int)(musicMs() - pos)) >= NEAR_MS)) {
        a = [NSMutableArray arrayWithCapacity:n];
        for (i = 0; i < n; i++) {
            MPMediaItem *x = i == index ? it :
                [lib itemWithPersistentID:id[i] verifyExistence:YES];
            if (x) {
                [a addObject:x];
            }
        }
        [g_music setShuffleMode:MPMusicShuffleModeOff];     /* the list has
                                                             * the order */
        [g_music setQueueWithItemCollection:
            [MPMediaItemCollection collectionWithItems:a]];
    }
    if (idOf([g_music nowPlayingItem]) != id[index]) {
        [g_music setNowPlayingItem:it];
    }
    if (!play && abs((int)(musicMs() - pos)) >= NEAR_MS) {
        [g_music setCurrentPlaybackTime:pos / 1000.0];
    }
    return 1;
}

static void later(double s, void (^b)(void))
{
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(s * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), b);
}

static void wait_music(int left, void (^done)(int))
{
    if ([g_music playbackState] == MPMusicPlaybackStatePlaying &&
        (!nano_link_playing() || !left)) {
        done(1);                        /* the nano is saved paused */
    } else if (!left) {
        [g_music pause];
        nano_link_resume();
        done(0);
    } else {
        later(0.1, ^{ wait_music(left - 1, done); });
    }
}

static void hand_out(int left, void (^done)(int))
{
    static uint64_t id[NANO7_LINK_SONGS];
    unsigned index = 0;
    int rep = 3, n = nano_link_songs(id, &index, &rep), play;
    uint32_t pos = 0;

    if (n < 0 && left) {                /* not answered yet */
        later(0.05, ^{ hand_out(left - 1, done); });
        return;
    }
    play = nano_link_playing();
    if (n <= 0 || nano_link_song_at(&pos) != id[index] ||
        !music_set(id, n, index, rep, pos, play)) {
        done(play ? 0 : -1);
        return;
    }
    if (!play) {
        done(1);
        return;
    }
    nano_link_song_at(&pos);            /* it played on until here */
    nano_link_pause();
    nano_audio_release();
    [g_music setCurrentPlaybackTime:pos / 1000.0];
    [g_music play];
    wait_music(25, done);
}

/* A film is nothing for Music.  It is paused, which tells iOS's library the
 * place in it (stats.m); iOS's Videos goes on from there. */
static void leave_film(int left, void (^done)(int))
{
    if (left && nano_link_playing()) {
        later(0.1, ^{ leave_film(left - 1, done); });
    } else {
        later(0.3, ^{ done(-1); });
    }
}

void nano_unity_leave(void (^done)(int how))
{
    int before = g_state;

    done = [[done copy] autorelease];
#ifdef NANO_TEST
    if (test_alone()) {
        ++g_turn;
        g_state = IN_NONE;
        nano_link_pause();
        later(0.4, ^{ done(1); });
        return;
    }
#endif
    if (before == IN_SENT && !nano_link_songs_done()) {
        later(0.1, ^{ nano_unity_leave(done); });   /* QEMU gives up in time */
        return;
    }
    ++g_turn;
    g_state = IN_NONE;
    if ((before == IN_READING || before == IN_READY) && !nano_link_playing()) {
        done(1);                        /* Music has not let go of it */
        return;
    }
    if (nano_link_film()) {
        nano_link_pause();
        leave_film(20, done);
        return;
    }
    if (!music() || !nano_link_has_song()) {
        done(nano_link_playing() ? 0 : -1);
        return;
    }
    nano_link_songs_ask();
    hand_out(30, done);
}
