import Foundation
import Testing
@testable import NanoOnWatchCore

@Suite struct ClioWidgetLiveTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func song(_ title: String, album: String = "Album", playing: Bool = true, at elapsed: TimeInterval = 30,
              duration: TimeInterval = 200, source: Nano7NowPlayingSource = .music, own: Bool? = nil,
              lyrics: [Nano7LyricCue]? = nil, date: Date? = nil) -> Nano7NowPlayingSnapshot {
        Nano7NowPlayingSnapshot(title: title, artist: "Artist", album: album, isPlaying: playing, source: source,
                                updatedAt: date ?? t0, duration: duration, elapsed: elapsed, lyrics: lyrics, ownAudio: own)
    }

    @Test func anotherSongReplacesTheStoredOne() {
        let now = t0.addingTimeInterval(60)
        let live = song("B", at: 5, date: now)
        #expect(ClioWidgetLive.current(stored: song("A"), live: live, now: now) == live)
    }

    @Test func theSameSongKeepsItsLyricsAndTakesTheNewPosition() {
        let now = t0.addingTimeInterval(60)
        let stored = song("A", lyrics: [.init(time: 0, text: "x")])
        let s = ClioWidgetLive.current(stored: stored, live: song("a", playing: false, at: 120, date: now), now: now)
        #expect(s.title == "A" && s.lyrics == stored.lyrics)
        #expect(!s.isPlaying && s.elapsed(at: now) == 120)
    }

    @Test func aWorksNameStillMatchesItsMovement() {
        var work = song("Cello Suite No. 1")
        #expect(!work.isSameSong(as: song("I. Prélude")))
        work.isClassical = true
        #expect(work.isSameSong(as: song("I. Prélude")))
        #expect(!work.isSameSong(as: song("II. Allemande", duration: 220)))
    }

    @Test func ownAudioIsLeftAloneUnlessTheSystemPlays() {
        let now = t0.addingTimeInterval(10)
        for stored in [song("Station", source: .radio), song("File", own: true)] {
            #expect(ClioWidgetLive.current(stored: stored, live: song("B", playing: false, date: now), now: now) == stored)
            #expect(ClioWidgetLive.current(stored: stored, live: song("B", date: now), now: now).title == "B")
        }
    }

    @Test func aSongNeverPlaysPastItsEnd() {
        let stored = song("A", lyrics: [.init(time: 0, text: "x")])
        let late = t0.addingTimeInterval(171)
        let s = ClioWidgetLive.current(stored: stored, live: nil, now: late)
        #expect(s.title == "A" && !s.isPlaying && s.lyrics == nil && s.duration == nil)
        #expect(stored.settled(at: t0.addingTimeInterval(169)) == stored)
        #expect(song("A", playing: false).settled(at: late).duration == 200)
    }

    @Test func asksAgainWhenTheSongEnds() {
        #expect(ClioWidgetLive.nextCheck(for: song("A"), now: t0) == t0.addingTimeInterval(171))
        #expect(ClioWidgetLive.nextCheck(for: song("A", duration: 3000), now: t0) == t0.addingTimeInterval(180))
        #expect(ClioWidgetLive.nextCheck(for: song("A"), lyricsPending: true, now: t0) == t0.addingTimeInterval(60))
        #expect(ClioWidgetLive.nextCheck(for: song("A", playing: false), now: t0) == t0.addingTimeInterval(900))
        #expect(ClioWidgetLive.nextCheck(for: song("A", playing: false), now: t0.addingTimeInterval(7200)) == t0.addingTimeInterval(9000))
        #expect(ClioWidgetLive.nextCheck(for: song("A"), chainEnd: t0.addingTimeInterval(900), now: t0) == t0.addingTimeInterval(180))
    }

    // MARK: Songs that follow (2026-12-24)

    @Test func theWidgetGoesOnToTheNextSongs() {
        let cues = [Nano7LyricCue(time: 0, text: "a"), Nano7LyricCue(time: 100, text: "b")]
        let now = song("A", at: 150, lyrics: cues)
        let coming = ClioComing(after: song("A"), songs: [song("B", playing: false, at: 0, duration: 120, lyrics: cues),
                                                          song("C", at: 0, duration: 90)])
        let chain = ClioWidgetLive.chain(now, coming: coming)
        #expect(chain.map(\.title) == ["A", "B", "C"])
        #expect(chain.last?.endDate == t0.addingTimeInterval(50 + 120 + 90))
        let m = Nano7WidgetTimeline.moments(for: chain, now: t0)
        #expect(m == [.init(date: t0, line: 1, song: 0),
                      .init(date: t0.addingTimeInterval(50), line: 0, song: 1),
                      .init(date: t0.addingTimeInterval(150), line: 1, song: 1),
                      .init(date: t0.addingTimeInterval(170), line: nil, song: 2)])
        // Without words, one moment a song. A song that does not fit is left out whole.
        #expect(Nano7WidgetTimeline.moments(for: chain, now: t0, byLine: false).map(\.song) == [0, 1, 2])
        #expect(Nano7WidgetTimeline.moments(for: chain, now: t0, limit: 2).map(\.song) == [0])
    }

    @Test func aListForAnotherSongIsNotUsed() {
        let coming = ClioComing(after: song("A"), songs: [song("B", at: 0), song("C", at: 0)])
        #expect(ClioWidgetLive.chain(song("X"), coming: coming).count == 1)
        #expect(ClioWidgetLive.chain(song("A", playing: false), coming: coming).count == 1)
        #expect(coming.from(song("B"))?.songs.map(\.title) == ["C"])
        #expect(coming.from(song("X")) == nil)
    }

    @Test func withoutThePlayerTheKnownOrderGoesOn() {
        let coming = ClioComing(after: song("A"), songs: [song("B", at: 0, duration: 120), song("C", at: 0, duration: 90)])
        func shown(_ seconds: Double) -> Nano7NowPlayingSnapshot {
            ClioWidgetLive.current(stored: song("A", at: 150), live: nil, coming: coming, now: t0.addingTimeInterval(seconds))
        }
        #expect(shown(10).title == "A")
        #expect(shown(60).title == "B")
        #expect(shown(60).elapsed(at: t0.addingTimeInterval(60)) == 10)
        #expect(shown(200).title == "C")
        // Past the last known song it rests.
        #expect(shown(500).title == "C")
        #expect(!shown(500).isPlaying)
        // Paused, nothing moves on.
        #expect(ClioWidgetLive.current(stored: song("A", playing: false), live: nil, coming: coming,
                                       now: t0.addingTimeInterval(500)).title == "A")
    }

    @Test func looksForAPauseOftenThenSparingly() {
        func every(_ n: Int, hoursAgo: Double = 1) -> TimeInterval {
            ClioWidgetLive.checkInterval(after: Array(repeating: t0.addingTimeInterval(-hoursAgo * 3600), count: n), now: t0)
        }
        #expect(every(0) == 180)
        #expect(every(25) == 360)
        #expect(every(60) == 1500)
        // Yesterday's do not count.
        #expect(every(60, hoursAgo: 25) == 180)
    }
}
