import Foundation
import Testing
@testable import NanoOnWatchCore

@Suite struct ClioSpotTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func place(_ id: String, _ title: String = "A", kind: PassPayload.Kind = .song, start: Double = 30,
               duration: TimeInterval? = 200, playing: Bool = false, at: Date? = nil,
               next: [ClioSpot.Track] = []) -> ClioSpot {
        ClioSpot(id: id, device: .iPad,
                  pass: PassPayload(kind: kind, id: "", title: title, subtitle: "Artist", start: start, sent: t0),
                  duration: duration, isPlaying: playing, at: at ?? t0, next: next)
    }

    @Test func theNewestOtherDeviceIsOffered() {
        let all = [place("me", "Mine", at: t0.addingTimeInterval(9)), place("a", "Old"), place("b", "New", at: t0.addingTimeInterval(5))]
        #expect(ClioSpots.offer(from: all, for: "me", here: nil, now: t0.addingTimeInterval(20))?.pass.title == "New")
        #expect(ClioSpots.offer(from: [place("me")], for: "me", here: nil, now: t0) == nil)
    }

    @Test func aDeviceThatPlaysOrPlayedLaterIsLeftAlone() {
        let now = t0.addingTimeInterval(60)
        let other = [place("a", "B")]
        #expect(ClioSpots.offer(from: other, for: "me", here: place("me", playing: true, at: t0.addingTimeInterval(-99)), now: now) == nil)
        #expect(ClioSpots.offer(from: other, for: "me", here: place("me", at: t0.addingTimeInterval(1)), now: now) == nil)
        #expect(ClioSpots.offer(from: other, for: "me", here: place("me", at: t0.addingTimeInterval(-1)), now: now) != nil)
        // The same spot: nothing to go on with.
        #expect(ClioSpots.offer(from: [place("a")], for: "me", here: place("me", start: 35, at: t0.addingTimeInterval(-1)), now: now) == nil)
    }

    @Test func aPlayingSongMovesOnToItsEndThenToTheNext() {
        let p = place("a", playing: true, next: [.init(title: "B", artist: "X", catalogID: "77", duration: 100)])
        #expect(p.current(at: t0.addingTimeInterval(60))?.pass.start == 90)
        let next = p.current(at: t0.addingTimeInterval(500))
        #expect(next?.pass.title == "B" && next?.pass.id == "77" && next?.pass.start == 0 && next?.next.isEmpty == true)
        #expect(place("a", playing: true).current(at: t0.addingTimeInterval(500)) == nil)
        #expect(place("a").current(at: t0.addingTimeInterval(500))?.pass.start == 30)
        #expect(place("a", duration: nil, playing: true).current(at: t0.addingTimeInterval(500))?.pass.start == 30)
    }

    @Test func oldPlacesAreForgottenAndEpisodesLast() {
        let now = t0.addingTimeInterval(5 * 24 * 3600)
        #expect(ClioSpots.offer(from: [place("a")], for: "me", here: nil, now: now) == nil)
        #expect(ClioSpots.offer(from: [place("a", kind: .episode)], for: "me", here: nil, now: now) != nil)
    }

    @Test func theClockTickingIsNotNews() {
        let p = place("a", playing: true)
        #expect(p.saysTheSame(as: place("a", start: 90, playing: true, at: t0.addingTimeInterval(60))))
        #expect(!p.saysTheSame(as: place("a", start: 150, playing: true, at: t0.addingTimeInterval(60))))
        #expect(!p.saysTheSame(as: place("a", start: 30)))
    }

    @Test func aFasterPodcastIsNotWrittenAllTheTime() {
        let last = place("a", playing: true)
        #expect(place("a", start: 60, playing: true, at: t0.addingTimeInterval(20)).isTooSoon(after: last))
        #expect(!place("a", start: 105, playing: true, at: t0.addingTimeInterval(50)).isTooSoon(after: last))
        #expect(!place("a", start: 60, at: t0.addingTimeInterval(20)).isTooSoon(after: last))
        #expect(!place("a", "B", start: 0, playing: true, at: t0.addingTimeInterval(20)).isTooSoon(after: last))
    }

    @Test func aSongKnownByNameReachesTheIPhone() {
        let got = PassPayload.decode(place("a", start: 83).sendable.encoded())
        #expect(got?.id == ClioSpot.byName && got?.title == "A" && got?.start == 83)
    }

    @Test func theNewestEpisodeMarkCounts() throws {
        func mark(_ p: Double, _ at: Double, _ e: String = "1") -> ClioEpisodeMark {
            ClioEpisodeMark(feed: "f", episode: e, position: p, played: false, at: t0.addingTimeInterval(at))
        }
        var mine = ClioEpisodeMarks(), a = ClioEpisodeMarks(), b = ClioEpisodeMarks()
        mine.note(mark(100, 10)); a.note(mark(50, 5)); b.note(mark(20, 20)); a.note(mark(7, 1, "2"))
        // Listening again from an earlier spot counts, being newer.
        #expect(mine.news(from: [a, b]).map(\.position) == [20, 7])
        for i in 0..<300 { a.note(mark(1, Double(i), "\(i)")) }
        #expect(a.marks.count == ClioEpisodeMarks.limit && a.marks.first?.episode == "299")
        // A device's marks and its place fit easily in iCloud's 1 MB.
        #expect(try JSONEncoder().encode(a).count < 60_000)
    }
}
