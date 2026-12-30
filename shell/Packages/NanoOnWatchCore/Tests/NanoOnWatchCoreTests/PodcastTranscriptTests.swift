import Foundation
import Testing
@testable import NanoOnWatchCore

@Suite("PodcastTranscript")
struct PodcastTranscriptTests {

    // MARK: - WebVTT

    @Test func parsesWebVTTWithHeaderIdentifierSettingsAndTags() {
        let vtt = """
        WEBVTT

        NOTE this is a comment
        that spans two lines

        STYLE
        ::cue { color: yellow }

        intro
        00:00.000 --> 00:02.500 align:start position:0%
        <v Speaker>Hello &amp; welcome</v>

        2
        00:01:00.000 --> 00:01:04.250
        Second <i>cue</i>
        on two lines
        """
        let cues = PodcastTranscript.parse(Data(vtt.utf8))
        #expect(cues == [
            PodcastCue(start: 0, end: 2.5, text: "Hello & welcome"),
            PodcastCue(start: 60, end: 64.25, text: "Second cue\non two lines"),
        ])
    }

    @Test func webVTTIsSortedByStartRegardlessOfFileOrder() {
        let vtt = """
        WEBVTT

        00:00:10.000 --> 00:00:12.000
        later

        00:00:01.000 --> 00:00:02.000
        earlier
        """
        let cues = PodcastTranscript.parse(Data(vtt.utf8))
        #expect(cues.map(\.start) == [1, 10])
        #expect(cues.map(\.text) == ["earlier", "later"])
    }

    @Test func webVTTToleratesCRLFAndByteOrderMark() {
        let vtt = "\u{FEFF}WEBVTT\r\n\r\n00:00:01.000 --> 00:00:02.000\r\nfirst line\r\nsecond line\r\n"
        let cues = PodcastTranscript.parse(Data(vtt.utf8))
        #expect(cues == [PodcastCue(start: 1, end: 2, text: "first line\nsecond line")])
    }

    @Test func webVTTStripsTimestampTagsAndVoiceTags() {
        let vtt = """
        WEBVTT

        00:00:01.000 --> 00:00:03.000
        <v Alice>Hi <00:00:01.500>there<c.yellow>!</c></v>
        """
        let cues = PodcastTranscript.parse(Data(vtt.utf8))
        #expect(cues == [PodcastCue(start: 1, end: 3, text: "Hi there!")])
    }

    // MARK: - SRT

    @Test func parsesSRTWithIdsSettingsAndMultilineText() {
        let srt = """
        1
        00:00:00,500 --> 00:00:02,000 X1:100 X2:200
        Hello there

        2
        00:00:02,000 --> 00:00:05,750
        <i>Italic</i> and
        <b>bold</b> text
        """
        let cues = PodcastTranscript.parse(Data(srt.utf8))
        #expect(cues == [
            PodcastCue(start: 0.5, end: 2, text: "Hello there"),
            PodcastCue(start: 2, end: 5.75, text: "Italic and\nbold text"),
        ])
    }

    @Test func srtWithoutIdentifiersIsAccepted() {
        let srt = """
        00:00:01,000 --> 00:00:02,000
        one

        00:00:03,000 --> 00:00:04,000
        two
        """
        let cues = PodcastTranscript.parse(Data(srt.utf8))
        #expect(cues.map(\.text) == ["one", "two"])
    }

    @Test func srtWithBOMAndCRLFIsParsed() {
        let srt = "\u{FEFF}1\r\n00:00:01,000 --> 00:00:03,000\r\nBOM\r\ncue\r\n"
        let cues = PodcastTranscript.parse(Data(srt.utf8))
        #expect(cues == [PodcastCue(start: 1, end: 3, text: "BOM\ncue")])
    }

    // MARK: - Podcasting 2.0 JSON segments

    @Test func parsesPodcastingJSONObjectSegments() {
        let json = """
        {
          "version": "1.0.0",
          "segments": [
            {"startTime": 12.5, "endTime": 15.0, "body": "First spoken"},
            {"startTime": 1.25, "endTime": 4.0, "body": "Second spoken"}
          ]
        }
        """
        let cues = PodcastTranscript.parse(Data(json.utf8))
        #expect(cues == [
            PodcastCue(start: 1.25, end: 4, text: "Second spoken"),
            PodcastCue(start: 12.5, end: 15, text: "First spoken"),
        ])
    }

    @Test func parsesPodcastingJSONBareSegmentArray() {
        let json = """
        [{"startTime": 0, "endTime": 1.5, "body": "Hello"},
         {"startTime": 2, "endTime": 3, "body": "World"}]
        """
        let cues = PodcastTranscript.parse(Data(json.utf8))
        #expect(cues == [
            PodcastCue(start: 0, end: 1.5, text: "Hello"),
            PodcastCue(start: 2, end: 3, text: "World"),
        ])
    }

    // MARK: - Rejection of bad input

    @Test func rejectsNonPositiveEndAndInvertedRanges() {
        let json = """
        {"segments": [
          {"startTime": 5, "endTime": 1, "body": "inverted"},
          {"startTime": -1, "endTime": 2, "body": "negative"},
          {"startTime": 2, "endTime": 2, "body": "zero length"},
          {"startTime": 3, "endTime": 4, "body": "ok"}
        ]}
        """
        let cues = PodcastTranscript.parse(Data(json.utf8))
        #expect(cues == [PodcastCue(start: 3, end: 4, text: "ok")])
    }

    @Test func rejectsMalformedTimestamps() {
        let vtt = """
        WEBVTT

        00:00:01.000 --> 00:00:02.000
        good

        00:00:xx.000 --> 00:00:04.000
        bad

        00:00:05.000 --> 00:00:07.000
        also good

        00:00:08.000 --> 00:00:08.500
        trailing
        """
        let cues = PodcastTranscript.parse(Data(vtt.utf8))
        #expect(cues.map(\.text) == ["good", "also good", "trailing"])
        // A malformed timestamp is dropped without breaking neighbouring cues.
        #expect(cues.allSatisfy { $0.end > $0.start })
    }

    @Test func rejectsEmptyAndNonTranscriptPayloads() {
        #expect(PodcastTranscript.parse(Data()).isEmpty)
        #expect(PodcastTranscript.parse(Data("   \n\n  ".utf8)).isEmpty)
        #expect(PodcastTranscript.parse(Data("not a transcript at all".utf8)).isEmpty)
        #expect(PodcastTranscript.parse(Data("{\"foo\": 1}".utf8)).isEmpty)
        #expect(PodcastTranscript.parse(Data("00:00:01.000 --> 00:00:02.000".utf8)).isEmpty)
    }

    @Test func rejectsCuesWithEmptyText() {
        let vtt = """
        WEBVTT

        00:00:01.000 --> 00:00:02.000
        <i></i>

        00:00:03.000 --> 00:00:04.000
        kept
        """
        let cues = PodcastTranscript.parse(Data(vtt.utf8))
        #expect(cues == [PodcastCue(start: 3, end: 4, text: "kept")])
    }
}

extension PodcastTranscriptTests {
    @Test func subscriptionUpgradeAndFeedRefresh() throws {
        let xml = """
        <rss xmlns:podcast="https://podcastindex.org/namespace/1.0"><channel>
        <item><title>Morning</title><enclosure url="https://example.com/m.mp3"/>
        <podcast:transcript url="file:///private/audio"/>
        <podcast:transcript url="https://example.com/web" type="text/html"/>
        <podcast:transcript url="https://example.com/en.vtt" type="text/vtt"/>
        </item><language>en-US</language></channel></rss>
        """
        let feed = try PodcastFeedParser.parse(Data(xml.utf8))
        let ep = try #require(feed.episodes.first)
        #expect(ep.language == "en-US")
        #expect(ep.transcriptURLs?.map(\.lastPathComponent) == ["en.vtt"])
        var legacy = ep
        legacy.transcriptURLs = nil
        legacy.language = nil
        let old = try JSONEncoder().encode(legacy)
        #expect(try JSONDecoder().decode(PodcastEpisode.self, from: old) == legacy)
    }

    @Test func seekAndOverlap() {
        let cues = [PodcastCue(start: 1, end: 4, text: "A"), PodcastCue(start: 2, end: 3, text: "B"),
                    PodcastCue(start: 6, end: 8, text: "C")]
        #expect([0, 1, 2, 3, 4, 6, 8, 2].map { PodcastTranscript.activeIndex(in: cues, at: $0) }
                == [nil, 0, 1, 0, nil, 2, nil, 1])
    }
}
