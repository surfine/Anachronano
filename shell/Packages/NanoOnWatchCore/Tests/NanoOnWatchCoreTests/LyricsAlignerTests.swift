import Foundation
import Testing
@testable import NanoOnWatchCore

/// "Jingle Bells" (Pierpont, 1857) with times a recognizer could have given.
struct LyricsAlignerTests {
    private let plain = TimedLyrics.parse("""
    Dashing through the snow
    In a one-horse open sleigh
    O'er the fields we go
    Laughing all the way

    Bells on bobtail ring
    Making spirits bright
    What fun it is to ride and sing
    A sleighing song tonight
    """)

    private func words(_ line: String, at start: Double, step: Double = 0.4) -> [LyricsAligner.Word] {
        line.split(separator: " ").enumerated().map {
            .init(text: String($1), start: start + Double($0) * step, end: start + Double($0 + 1) * step)
        }
    }

    @Test func linesStartWhereTheyWereSung() throws {
        let heard = words("Dashing through the snow", at: 10) + words("and a one horse open slay", at: 13)
            + words("laughing all the way", at: 19) + words("spells on bob tail ring", at: 40)
            + words("making spirits bride", at: 43) + words("what fun it is to ride", at: 46) + words("sleighing song tonight", at: 49.4)
        let timed = try #require(LyricsAligner.timed(plain, heard: heard, duration: 60))
        let sung = timed.lines.filter { !$0.text.isEmpty }
        #expect(sung.map(\.text) == plain.lines.map(\.text).filter { !$0.isEmpty })
        for (line, want) in zip(sung, [10, 13, 16, 19, 40, 43, 46, 49]) {
            #expect(abs(line.time! - Double(want)) < 0.9, "\(line.text) at \(line.time!)")
        }
        // The band plays for twenty seconds: that is the blank line, with its dots.
        let rest = try #require(timed.lines.first { $0.text.isEmpty })
        #expect(rest.time! > 20 && rest.time! < 22)
        #expect(timed.interlude(at: 30) != nil)
        #expect(timed.isSynced)
    }

    @Test func aShortBreathIsNoInterlude() throws {
        let heard = plain.lines.filter { !$0.text.isEmpty }.enumerated().flatMap { words($1.text, at: 5 + Double($0) * 3) }
        let timed = try #require(LyricsAligner.timed(plain, heard: heard, duration: 40))
        #expect(timed.lines.count == 8)
        #expect(zip(timed.lines, timed.lines.dropFirst()).allSatisfy { $0.time! <= $1.time! })
    }

    @Test func tooLittleHeardLeavesThemPlain() {
        #expect(LyricsAligner.timed(plain, heard: words("Dashing through the snow", at: 10) + words("Making spirits bright", at: 43), duration: 60) == nil)
        #expect(LyricsAligner.timed(plain, heard: [], duration: 60) == nil)
        // Another song's words.
        #expect(LyricsAligner.timed(plain, heard: (0..<20).flatMap { words("you and me and the rain", at: Double($0) * 3) }, duration: 60) == nil)
    }

    @Test func timesNeverGoBackOrPastTheEnd() throws {
        // The last lines were not heard, and the song ends soon.
        let heard = words("Dashing through the snow", at: 10) + words("one horse open sleigh", at: 13)
            + words("fields we go", at: 16) + words("laughing all the way", at: 19) + words("bells on bobtail ring", at: 22)
            + words("making spirits bright", at: 24)
        let timed = try #require(LyricsAligner.timed(plain, heard: heard, duration: 26))
        #expect(timed.lines.allSatisfy { $0.time! >= 0 && $0.time! <= 26 })
        #expect(zip(timed.lines, timed.lines.dropFirst()).allSatisfy { $0.time! <= $1.time! })
    }

    @Test func eitherChineseScriptMatches() throws {
        let song = TimedLyrics.parse("平安夜，聖善夜\n萬暗中，光華射\n照著聖母也照著聖嬰\n多少慈祥也多少天真")
        let heard = zip(["平安夜圣善夜", "万暗中光华射", "照着圣母也照着圣婴", "多少慈祥也多少天真"], [4.0, 12, 20, 28]).map {
            LyricsAligner.Word(text: $0, start: $1, end: $1 + 5)
        }
        let timed = try #require(LyricsAligner.timed(song, heard: heard, duration: 40))
        #expect(timed.lines.map { ($0.time! * 10).rounded() / 10 } == [4, 12, 20, 28])
    }

    @Test func wordsAreSplitTheSameWayInBoth() {
        #expect(LyricsAligner.tokens("Café, don’t — 雪ひとつ ﾎ") == ["cafe", "don't", "雪", "ひ", "と", "つ", "ホ"])
    }
}
