import Foundation
import Testing
@testable import NanoOnWatchCore

@Suite("Widget timeline: progress and lyric lines")
struct WidgetTimelineTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)
    let cues = [Nano7LyricCue(time: 10, text: "one"), Nano7LyricCue(time: 20, text: ""),
                Nano7LyricCue(time: 30, text: "three")]

    func song(playing: Bool = true, elapsed: TimeInterval = 15, at date: Date? = nil,
              lyrics: [Nano7LyricCue]? = nil, duration: TimeInterval = 40) -> Nano7NowPlayingSnapshot {
        Nano7NowPlayingSnapshot(title: "Open Door", artist: "Maple Avenue", isPlaying: playing,
                                updatedAt: date ?? t0, duration: duration, elapsed: elapsed, lyrics: lyrics ?? cues)
    }

    @Test func entryPerLineUntilTheEnd() {
        let m = Nano7WidgetTimeline.moments(for: song(), now: t0)
        #expect(m.map(\.line) == [0, 1, 2])
        // Line 2 starts 20 s into the song; the song is 15 s in at t0.
        #expect(m[1].date == t0.addingTimeInterval(5))
        #expect(m[2].date == t0.addingTimeInterval(15))
    }

    @Test func beforeTheFirstLineThereIsNone() {
        let m = Nano7WidgetTimeline.moments(for: song(elapsed: 2), now: t0)
        #expect(m.first?.line == nil)
        #expect(m.count == 4)
    }

    @Test func pausedIsOneStillEntry() {
        let m = Nano7WidgetTimeline.moments(for: song(playing: false), now: t0.addingTimeInterval(100))
        #expect(m == [Nano7WidgetTimeline.Moment(date: t0.addingTimeInterval(100), line: 0)])
        #expect(song(playing: false).startDate == nil)
    }

    @Test func linesAfterTheSongEndAreLeftOut() {
        let m = Nano7WidgetTimeline.moments(for: song(duration: 25), now: t0)
        #expect(m.map(\.line) == [0, 1])
    }

    @Test func limitCapsTheEntries() {
        let many = (0..<500).map { Nano7LyricCue(time: Double($0), text: "\($0)") }
        let m = Nano7WidgetTimeline.moments(for: song(elapsed: 0, lyrics: many, duration: 600), now: t0, limit: 150)
        #expect(m.count == 150)
    }

    @Test func noLyricsIsOneEntry() {
        let s = Nano7NowPlayingSnapshot(title: "x", isPlaying: true, updatedAt: t0, duration: 40, elapsed: 3)
        #expect(Nano7WidgetTimeline.moments(for: s, now: t0) == [.init(date: t0, line: nil)])
    }

    @Test func theClockTickingIsNotAChange() {
        // 30 s later, 30 s further in: the same start, the same display.
        let later = song(elapsed: 45, at: t0.addingTimeInterval(30), duration: 400)
        #expect(later.sameDisplay(as: song(duration: 400)))
        #expect(later.startDate == t0.addingTimeInterval(-15))
    }

    @Test func aSeekIsAChange() {
        let seeked = song(elapsed: 25, at: t0.addingTimeInterval(1))
        #expect(!seeked.sameDisplay(as: song()))
        // While paused, the paused position counts.
        #expect(!song(playing: false, elapsed: 30).sameDisplay(as: song(playing: false, elapsed: 15)))
        #expect(song(playing: false, elapsed: 15.5).sameDisplay(as: song(playing: false, elapsed: 15)))
    }

    @Test func lyricsArrivingIsAChange() {
        #expect(!song().sameDisplay(as: Nano7NowPlayingSnapshot(title: "Open Door", artist: "Maple Avenue",
                                                                isPlaying: true, updatedAt: t0, duration: 40, elapsed: 15)))
    }

    @Test func elapsedRunsOnlyWhilePlaying() {
        #expect(song().elapsed(at: t0.addingTimeInterval(5)) == 20)
        #expect(song(playing: false).elapsed(at: t0.addingTimeInterval(5)) == 15)
        #expect(song().elapsed(at: t0.addingTimeInterval(500)) == 40)
    }

    @Test func plainLyricsGiveNoCues() {
        let plain = TimedLyrics(lines: [.init(time: nil, text: "a"), .init(time: nil, text: "b")])
        #expect(Nano7NowPlayingSnapshot.cues(plain) == nil)
        let timed = TimedLyrics(lines: [.init(time: 5, text: "b"), .init(time: 1, text: "a")])
        #expect(Nano7NowPlayingSnapshot.cues(timed)?.map(\.text) == ["a", "b"])
    }

    @Test func radioHasNoProgress() {
        let info = NowPlayingInfo(title: "Station", artist: "", album: "", duration: 0, elapsed: 30, isPlaying: true)
        let s = Nano7NowPlayingSnapshot(nowPlaying: info, hasEmbeddedArtwork: false, source: .radio, at: t0)
        #expect(s.duration == nil && s.elapsed == nil && s.startDate == nil)
    }

    @Test func olderSnapshotsStillDecode() throws {
        let old = #"{"album":"","artist":"a","hasEmbeddedArtwork":false,"isPlaying":true,"title":"t","updatedAt":"2026-12-01T00:00:00Z"}"#
        let s = try #require(Nano7NowPlayingSnapshot.decoded(from: Data(old.utf8)))
        #expect(s.duration == nil && s.lyrics == nil)
        #expect(Nano7WidgetTimeline.moments(for: s, now: t0).count == 1)
    }
}
