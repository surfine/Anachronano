import Foundation
import Testing
@testable import NanoOnWatchCore

@Suite struct WatchTranscriptTests {
    private func hour(translated: Bool = false, minutes: Int = 60) -> WatchRemoteTranscript {
        let cues = (0..<minutes * 15).map { PodcastCue(start: Double($0) * 4, end: Double($0) * 4 + 4, text: "Line \($0), about as long as a line of speech usually is.") }
        return WatchRemoteTranscript(episodeID: "e", cues: cues,
                                     translations: translated ? Dictionary(uniqueKeysWithValues: cues.indices.map { ($0, "第 \($0) 行") }) : nil)
    }

    @Test func aLongEpisodeArrivesWhileItPlays() throws {
        let all = hour(translated: true)
        var feed = WatchTranscriptFeed()
        var watch: WatchRemoteTranscript?
        var sent = 0
        for position in stride(from: 0.0, to: 3600, by: 5) {
            if let part = feed.next(of: all, at: position) {
                #expect(try WatchRemoteCodec.encode(.transcript(part)).count < 60_000)
                feed.sent(part)
                watch = watch?.adding(part) ?? part
                sent += 1
            }
            #expect(try #require(watch?.reach(from: position)) >= min(3600, position + 100))
        }
        #expect(sent < 30)
        #expect(watch?.cues == all.cues)
        #expect(watch?.translations == all.translations)
    }

    @Test func aJumpAsksForItsOwnPart() throws {
        let all = hour()
        var feed = WatchTranscriptFeed()
        let start = try #require(feed.next(of: all, at: 0))
        feed.sent(start)
        #expect(feed.next(of: all, at: 10) == nil)
        let later = try #require(feed.next(of: all, at: 3000))
        #expect(later.cues.first.map { $0.start <= 3000 } == true)
        let both = start.adding(later)
        #expect(both.reach(from: 3000) != nil)
        #expect(both.reach(from: 1800) == nil)
        #expect(both.cues == both.cues.sorted { $0.start < $1.start })
    }

    @Test func linesHeardLaterAreSentAsTheyCome() throws {
        let all = hour()
        var early = all
        early.cues = Array(all.cues.prefix(20))
        var feed = WatchTranscriptFeed()
        feed.sent(try #require(feed.next(of: early, at: 0)))
        #expect(feed.next(of: early, at: 4) == nil)
        #expect(feed.next(of: all, at: 4)?.cues.count ?? 0 > 20)
    }

    @Test func everythingInParts() throws {
        let all = hour(minutes: 180)
        let parts = all.parts(bytes: 60_000)
        #expect(parts.count > 1)
        let back = parts.dropFirst().reduce(parts[0]) { $0.adding($1) }
        #expect(back.cues == all.cues)
    }
}
