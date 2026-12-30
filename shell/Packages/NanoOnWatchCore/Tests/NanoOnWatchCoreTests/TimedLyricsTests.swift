import Foundation
import Testing
@testable import NanoOnWatchCore

@Suite("Timed lyrics")
struct TimedLyricsTests {
    @Test func lrcSortsByTimeAndRepeatsMultiStampLines() {
        let l = TimedLyrics.parse("[ar:Someone]\n[ti:Song]\n[00:01.50]first\n[00:10.00][01:00.25] chorus \n[00:05]second\n[00:07.123]third\n[00:08:50]\nnot a line\n[xx:yy]bad")
        #expect(l.isSynced)
        #expect(l.lines.map(\.text) == ["first", "second", "third", "", "chorus", "chorus"])
        #expect(l.lines.map(\.time) == [1.5, 5, 7.123, 8.5, 10, 60.25])
    }

    @Test func positiveOffsetShowsLinesEarlierButNotBeforeZero() {
        let l = TimedLyrics.parse("[offset:+500]\n[00:02.00]a\n[00:00.20]b")
        #expect(l.lines.map(\.time) == [0, 1.5])
    }

    @Test func enhancedWordTagsAreStripped() {
        let l = TimedLyrics.parse("[00:01.00]<00:01.00>Hello <00:01.40>world <00:02.00>")
        #expect(l.lines.first?.text == "Hello world")
    }

    @Test func plainTextKeepsSingleStanzaBreaks() {
        let l = TimedLyrics.parse("\n\nA\nB\n\n\nC\n\n")
        #expect(!l.isSynced)
        #expect(l.lines.map(\.text) == ["A", "B", "", "C"])
        #expect(l.index(at: 10) == -1)
    }

    @Test func currentLineSwitchesExactlyAtItsTime() {
        let l = TimedLyrics.parse("[00:01.50]a\n[00:05]b\n[00:10]c")
        #expect(l.index(at: 0) == -1)
        #expect(l.index(at: 1.5) == 0)
        #expect(l.index(at: 9.99) == 1)
        #expect(l.index(at: 10) == 2)
        #expect(l.index(at: 999) == 2)
        #expect(TimedLyrics(lines: []).index(at: 5) == -1)
    }

    @Test func interludeBeforeFirstLineAndOnBlankLine() throws {
        let l = TimedLyrics.parse("[00:08]a\n[00:12]b\n[00:14]\n[00:24]c\n[00:26]\n[00:27]d")
        let intro = try #require(l.interlude(at: 2))
        #expect(intro.beforeLine == 0)
        #expect(abs(intro.progress - 0.25) < 0.001)
        let middle = try #require(l.interlude(at: 19))
        #expect(middle.beforeLine == 3)
        #expect(abs(middle.progress - 0.5) < 0.001)
        #expect(l.interlude(at: 9) == nil)        // singing
        #expect(l.interlude(at: 26.5) == nil)     // a 1-second break shows no dots
    }

    @Test func shortIntroShowsNoDots() {
        #expect(TimedLyrics.parse("[00:02]a").interlude(at: 1) == nil)
    }
}

@Suite("LRCLIB")
struct LRCLIBTests {
    @Test func exactLookupSendsOnlyTitleArtistAndDuration() throws {
        let url = try #require(LRCLIB.getURL(server: "https://lrclib.net", title: "Song & Name", artist: "Ä Artist", duration: 213.6))
        let names = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.map(\.name)
        #expect(url.absoluteString.hasPrefix("https://lrclib.net/api/get?"))
        #expect(names == ["track_name", "artist_name", "duration"])
        #expect(url.absoluteString.contains("duration=214"))
        #expect(url.absoluteString.contains("Song%20%26%20Name"))
    }

    @Test func unknownDurationIsNotSent() {
        #expect(LRCLIB.getURL(server: "https://lrclib.net", title: "a", artist: "b", duration: 0)?.absoluteString.contains("duration") == false)
    }

    @Test func recordPrefersTimedLyrics() throws {
        let body = #"{"id":1,"instrumental":false,"plainLyrics":"\nA\nB\n\n","syncedLyrics":"[00:01.00]A\n[00:02.00]B"}"#
        let l = try #require(LRCLIB.decode(Data(body.utf8)))
        #expect(l.isSynced && l.lines.count == 2)
    }

    @Test func plainOnlyAndInstrumentalRecords() {
        #expect(LRCLIB.decode(Data(#"{"plainLyrics":"A\nB","syncedLyrics":null}"#.utf8))?.isSynced == false)
        #expect(LRCLIB.decode(Data(#"{"instrumental":true,"plainLyrics":null,"syncedLyrics":null}"#.utf8))?.instrumental == true)
        #expect(LRCLIB.decode(Data(#"{"instrumental":false,"plainLyrics":null,"syncedLyrics":null}"#.utf8)) == nil)
    }

    @Test func searchTakesTheClosestDurationWithinFiveSeconds() {
        let found = #"[{"duration":200,"plainLyrics":"far"},{"duration":223.5,"plainLyrics":"near"},{"duration":222,"plainLyrics":null,"syncedLyrics":null}]"#
        #expect(LRCLIB.pick(Data(found.utf8), duration: 222)?.lines.first?.text == "near")
        #expect(LRCLIB.pick(Data(found.utf8), duration: 100) == nil)
        #expect(LRCLIB.searchURL(server: "https://lrclib.net", title: "a&b", artist: "c")?.absoluteString.contains("/api/search?track_name=a%26b&artist_name=c") == true)
        #expect(LRCLIB.searchURL(server: "https://lrclib.net", title: "一點點喜歡")?.absoluteString.hasSuffix("/api/search?track_name=%E4%B8%80%E9%BB%9E%E9%BB%9E%E5%96%9C%E6%AD%A1") == true)
    }

    @Test func cleanTitleAndScriptVariants() {
        #expect(LRCLIB.cleanTitle("一點點喜歡 (feat. Suffa)") == "一點點喜歡")
        #expect(LRCLIB.cleanTitle("Take On Me (2015 Remaster)") == "Take On Me")
        #expect(LRCLIB.cleanTitle("Hotel California - Live at MTV") == "Hotel California")
        #expect(LRCLIB.scriptVariants("一點點喜歡").contains("一点点喜欢"))
        #expect(LRCLIB.scriptVariants("一点点喜欢").contains("一點點喜歡"))
    }

    @Test func pickPrefersSyncedAndNormalizedArtistMatch() {
        let body = """
        [
          {"artistName":"Other","duration":192.0,"plainLyrics":"plain exact"},
          {"artistName":"鄧福如 AFÜ","duration":193.0,"syncedLyrics":"[00:01.00]一點點喜歡"}
        ]
        """
        let picked = LRCLIB.pick(Data(body.utf8), duration: 192, artist: "A.F.U.", requireStrictDuration: true)
        #expect(picked?.isSynced == true)
        #expect(picked?.lines.first?.text == "一點點喜歡")
    }
}
