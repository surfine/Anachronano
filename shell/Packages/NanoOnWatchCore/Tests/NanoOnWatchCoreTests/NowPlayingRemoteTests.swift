import Foundation
import Testing
@testable import NanoOnWatchCore

@Suite("Lock screen and earphone commands")
struct NowPlayingRemoteTests {
    @Test("Previous restarts after 3 s, else goes back, like the nano's own ⏮")
    func previousRule() {
        #expect(NowPlayingRemote.action(for: .previousTrack, isPlaying: true, elapsed: 42, duration: 200) == .restart)
        #expect(NowPlayingRemote.action(for: .previousTrack, isPlaying: false, elapsed: 3.2, duration: 200) == .restart)
        #expect(NowPlayingRemote.action(for: .previousTrack, isPlaying: true, elapsed: 1, duration: 200) == .previous)
        #expect(NowPlayingRemote.action(for: .previousTrack, isPlaying: true, elapsed: .nan, duration: 200) == .previous)
    }

    @Test("Play and pause are idempotent; toggle follows the state; next always skips")
    func playPause() {
        #expect(NowPlayingRemote.action(for: .play, isPlaying: true, elapsed: 0, duration: 0) == .none)
        #expect(NowPlayingRemote.action(for: .play, isPlaying: false, elapsed: 0, duration: 0) == .resume)
        #expect(NowPlayingRemote.action(for: .pause, isPlaying: false, elapsed: 0, duration: 0) == .none)
        #expect(NowPlayingRemote.action(for: .pause, isPlaying: true, elapsed: 0, duration: 0) == .pause)
        #expect(NowPlayingRemote.action(for: .togglePlayPause, isPlaying: true, elapsed: 0, duration: 0) == .pause)
        #expect(NowPlayingRemote.action(for: .togglePlayPause, isPlaying: false, elapsed: 0, duration: 0) == .resume)
        #expect(NowPlayingRemote.action(for: .nextTrack, isPlaying: false, elapsed: 0, duration: 0) == .next)
    }

    @Test("Scrubbing is clamped to the song; a bad position is ignored")
    func scrub() {
        #expect(NowPlayingRemote.action(for: .changePosition(90), isPlaying: true, elapsed: 0, duration: 200) == .seek(90))
        #expect(NowPlayingRemote.action(for: .changePosition(-4), isPlaying: true, elapsed: 0, duration: 200) == .seek(0))
        #expect(NowPlayingRemote.action(for: .changePosition(500), isPlaying: true, elapsed: 0, duration: 200) == .seek(200))
        #expect(NowPlayingRemote.action(for: .changePosition(500), isPlaying: true, elapsed: 0, duration: 0) == .seek(500))
        #expect(NowPlayingRemote.action(for: .changePosition(.infinity), isPlaying: true, elapsed: 0, duration: 200) == .none)
    }
}

@Suite("Now Playing republish")
struct NowPlayingPublishTests {
    let song = NowPlayingInfo(title: "A", artist: "B", album: "C", duration: 200, elapsed: 10, isPlaying: true)

    @Test("Steady playback is not re-sent: the system moves the time on itself")
    func steady() {
        var now = song
        now.elapsed = 20.4
        #expect(!NowPlayingPublish.needsUpdate(published: song, publishedAt: 100, current: now, now: 110))
    }

    @Test("A seek, a stall, a new song, pause and clearing are re-sent")
    func changes() {
        var seek = song
        seek.elapsed = 80
        #expect(NowPlayingPublish.needsUpdate(published: song, publishedAt: 100, current: seek, now: 101))
        var stalled = song
        stalled.elapsed = 10
        #expect(NowPlayingPublish.needsUpdate(published: song, publishedAt: 100, current: stalled, now: 105))
        var next = song
        next.title = "Next"
        #expect(NowPlayingPublish.needsUpdate(published: song, publishedAt: 100, current: next, now: 100))
        var paused = song
        paused.isPlaying = false
        #expect(NowPlayingPublish.needsUpdate(published: song, publishedAt: 100, current: paused, now: 100))
        #expect(NowPlayingPublish.needsUpdate(published: song, publishedAt: 100, current: nil, now: 100))
        #expect(NowPlayingPublish.needsUpdate(published: nil, publishedAt: 0, current: song, now: 100))
        #expect(!NowPlayingPublish.needsUpdate(published: nil, publishedAt: 0, current: nil, now: 100))
    }

    @Test("While paused the expected time does not advance")
    func pausedClock() {
        var p = song
        p.isPlaying = false
        #expect(!NowPlayingPublish.needsUpdate(published: p, publishedAt: 100, current: p, now: 160))
    }

    @Test("At 2X and ½X the expectation moves at the published rate, not 1X")
    func playbackRate() {
        // 10 s at 2X is 20 s of audio: 30.4 is within tolerance of the system's 30.
        var double = song
        double.elapsed = 30.4
        #expect(!NowPlayingPublish.needsUpdate(published: song, publishedAt: 100, current: double, now: 110, rate: 2))
        // The old 1X rule saw 30.4 against 20 and re-sent the info on every tick.
        #expect(NowPlayingPublish.needsUpdate(published: song, publishedAt: 100, current: double, now: 110, rate: 1))
        // 2X at 3 s in is 6 s of audio, within tolerance; 3.4 s in is 6.8, still fine.
        var early = song
        early.elapsed = 16.4
        #expect(!NowPlayingPublish.needsUpdate(published: song, publishedAt: 100, current: early, now: 103, rate: 2))
        // ½X: 10 s wall time is 5 s of audio.
        var half = song
        half.elapsed = 15.4
        #expect(!NowPlayingPublish.needsUpdate(published: song, publishedAt: 100, current: half, now: 110, rate: 0.5))
        #expect(NowPlayingPublish.needsUpdate(published: song, publishedAt: 100, current: half, now: 110, rate: 1))
        // A real seek or stall is still noticed at 2X.
        var seek = song
        seek.elapsed = 80
        #expect(NowPlayingPublish.needsUpdate(published: song, publishedAt: 100, current: seek, now: 110, rate: 2))
        var stalled = song
        stalled.elapsed = 10
        #expect(NowPlayingPublish.needsUpdate(published: song, publishedAt: 100, current: stalled, now: 101, rate: 2))
        // Paused: the rate does not move the expected time.
        var paused = song
        paused.isPlaying = false
        #expect(!NowPlayingPublish.needsUpdate(published: paused, publishedAt: 100, current: paused, now: 160, rate: 2))
        // A nonsense rate is treated as 1X.
        var fresh = song
        fresh.elapsed = 20.4
        #expect(!NowPlayingPublish.needsUpdate(published: song, publishedAt: 100, current: fresh, now: 110,
                                               rate: .nan))
    }
}

@Suite("Interruptions and route changes")
struct PlaybackInterruptionTests {
    @Test("A call while playing pauses, and resumes only if iOS says shouldResume")
    func call() {
        var p = PlaybackInterruptionPolicy()
        #expect(p.began(wasPlaying: true, by: .system) == .pause)
        #expect(p.ended(shouldResume: true) == .resume)
        #expect(p.began(wasPlaying: true, by: .system) == .pause)
        #expect(p.ended(shouldResume: false) == .none)
    }

    @Test("Paused before the interruption stays paused; the app's own deactivation is not an interruption")
    func notPlaying() {
        var p = PlaybackInterruptionPolicy()
        #expect(p.began(wasPlaying: false, by: .system) == .none)
        #expect(p.ended(shouldResume: true) == .none)
        #expect(p.began(wasPlaying: true, by: .app) == .none)
        #expect(p.ended(shouldResume: true) == .none)
    }

    @Test("The user's own press during the interruption wins over shouldResume")
    func userWins() {
        var p = PlaybackInterruptionPolicy()
        _ = p.began(wasPlaying: true, by: .system)
        p.userActed()
        #expect(p.ended(shouldResume: true) == .none)
    }

    @Test("Unplugging pauses like an iPod; connecting never starts playback")
    func routes() {
        #expect(AudioRoutePolicy.action(for: .oldDeviceUnavailable, isPlaying: true) == .pause)
        #expect(AudioRoutePolicy.action(for: .oldDeviceUnavailable, isPlaying: false) == .none)
        #expect(AudioRoutePolicy.action(for: .newDeviceAvailable, isPlaying: false) == .none)
        #expect(AudioRoutePolicy.action(for: .newDeviceAvailable, isPlaying: true) == .none)
        #expect(AudioRoutePolicy.action(for: .other, isPlaying: true) == .none)
    }

    @Test("After an interruption the session is reactivated for the volume keys, never as playback the app is not doing")
    func sessionAfter() {
        #expect(AudioSessionAfterInterruption.decide(category: .ambient, appOwnsPlayback: false) == .reactivate)
        #expect(AudioSessionAfterInterruption.decide(category: .playback, appOwnsPlayback: true) == .reactivateAmbient)
        // The device account plays through ApplicationMusicPlayer: its session is left alone.
        #expect(AudioSessionAfterInterruption.decide(category: .playback, appOwnsPlayback: false) == .leave)
        #expect(AudioSessionAfterInterruption.decide(category: .soloAmbient, appOwnsPlayback: false) == .reactivateAmbient)
    }
}
