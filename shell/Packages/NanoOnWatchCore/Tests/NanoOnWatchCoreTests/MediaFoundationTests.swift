import Foundation
import Testing
@testable import NanoOnWatchCore

// Videos, Podcasts and Photos foundation (docs/NANO7-PHONE-SKIN.md「影片、Podcast、照片：基礎層」).

// MARK: - MP4 fixtures

enum MP4Fixture {
    static func box(_ type: String, _ payload: [UInt8]) -> [UInt8] {
        let size = UInt32(8 + payload.count)
        return be32(size) + type.unicodeScalars.map { UInt8($0.value) } + payload
    }

    static func be32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }

    /// iTunes `data` atom: type 1 UTF-8, 21 signed integer.
    static func text(_ key: String, _ s: String) -> [UInt8] {
        box(key, box("data", be32(1) + be32(0) + Array(s.utf8)))
    }

    static func int(_ key: String, _ v: Int, bytes: Int) -> [UInt8] {
        let raw = (0..<bytes).reversed().map { UInt8((v >> ($0 * 8)) & 0xFF) }
        return box(key, box("data", be32(21) + be32(0) + raw))
    }

    static let hdlr = box("hdlr", [UInt8](repeating: 0, count: 8) + Array("mdirappl".utf8) + [UInt8](repeating: 0, count: 9))

    /// ftyp, a large mdat, then moov (how most encoders leave a file without fast start).
    static func file(items: [[UInt8]], quickTimeMeta: Bool = false, mdatBytes: Int = 4096, moovFirst: Bool = false) -> [UInt8] {
        let ilst = box("ilst", items.flatMap { $0 })
        let meta = box("meta", (quickTimeMeta ? [] : [0, 0, 0, 0]) + hdlr + ilst)
        let moov = box("moov", box("mvhd", [UInt8](repeating: 0, count: 100)) + box("udta", meta))
        let ftyp = box("ftyp", Array("M4V ".utf8) + be32(1) + Array("M4V mp42isom".utf8))
        let mdat = box("mdat", [UInt8](repeating: 0xAB, count: mdatBytes))
        return moovFirst ? ftyp + moov + mdat : ftyp + mdat + moov
    }
}

@Suite("Video library")
struct VideoLibraryTests {
    @Test("stik decides the Videos category, as iTunes did")
    func classification() {
        let tv = MP4MetadataReader.read(bytes: MP4Fixture.file(items: [
            MP4Fixture.int("stik", 10, bytes: 1), MP4Fixture.text("tvsh", "Slow Horses"),
            MP4Fixture.int("tvsn", 2, bytes: 4), MP4Fixture.int("tves", 3, bytes: 4),
            MP4Fixture.text("\u{A9}nam", "Episode Three"),
        ]))
        #expect(tv.mediaKind == 10)
        #expect(tv.showName == "Slow Horses")
        #expect(tv.season == 2 && tv.episode == 3)
        #expect(tv.title == "Episode Three")
        #expect(VideoClassifier.kind(of: tv) == .tvShow)

        let mv = MP4MetadataReader.read(bytes: MP4Fixture.file(items: [MP4Fixture.int("stik", 6, bytes: 1),
                                                                       MP4Fixture.text("\u{A9}ART", "Björk")]))
        #expect(VideoClassifier.kind(of: mv) == .musicVideo)
        #expect(mv.artist == "Björk")

        #expect(VideoClassifier.kind(of: MP4Metadata(mediaKind: 9)) == .movie)
        #expect(VideoClassifier.kind(of: MP4Metadata(mediaKind: 0)) == .movie)
        // Audio kinds are not videos: music 1, audiobook 2, podcast 21.
        #expect(VideoClassifier.kind(of: MP4Metadata(mediaKind: 1)) == nil)
        #expect(VideoClassifier.kind(of: MP4Metadata(mediaKind: 21)) == nil)
        // Untagged: a show name makes a TV episode, otherwise a film.
        #expect(VideoClassifier.kind(of: MP4Metadata(showName: "Bluey")) == .tvShow)
        #expect(VideoClassifier.kind(of: .empty) == .movie)
    }

    @Test("QuickTime meta without version flags, moov before mdat, 64-bit box sizes")
    func boxVariants() {
        let qt = MP4MetadataReader.read(bytes: MP4Fixture.file(items: [MP4Fixture.int("stik", 6, bytes: 1)],
                                                               quickTimeMeta: true, moovFirst: true))
        #expect(qt.mediaKind == 6)
        // A 64-bit `mdat` header (size field 1, then the real size).
        let payload = [UInt8](repeating: 0, count: 32)
        let big = MP4Fixture.be32(1) + Array("mdat".utf8) + MP4Fixture.be32(0) + MP4Fixture.be32(UInt32(16 + payload.count)) + payload
        let moov = MP4Fixture.box("moov", MP4Fixture.box("udta", MP4Fixture.box("meta", [0, 0, 0, 0] + MP4Fixture.hdlr
            + MP4Fixture.box("ilst", MP4Fixture.int("stik", 10, bytes: 1)))))
        #expect(MP4MetadataReader.read(bytes: big + moov).mediaKind == 10)
    }

    @Test("Reads headers only until moov; broken files give empty metadata")
    func lazyAndBroken() {
        let bytes = MP4Fixture.file(items: [MP4Fixture.int("stik", 9, bytes: 1)], mdatBytes: 1_000_000)
        var read = 0
        let m = MP4MetadataReader.read(fileSize: UInt64(bytes.count)) { off, n in
            read += n
            let s = Int(off)
            return Array(bytes[s..<min(bytes.count, s + n)])
        }
        #expect(m.mediaKind == 9)
        #expect(read < 2000)
        // Truncated moov, a size past the end, garbage.
        #expect(MP4MetadataReader.read(bytes: Array(bytes.dropLast(10))) == .empty)
        #expect(MP4MetadataReader.read(bytes: MP4Fixture.be32(9999) + Array("moov".utf8)) == .empty)
        #expect(MP4MetadataReader.read(bytes: [1, 2, 3]) == .empty)
        // A size-0 box (to the end) with no moov after it.
        #expect(MP4MetadataReader.read(bytes: MP4Fixture.be32(0) + Array("mdat".utf8) + [1, 2, 3, 4]) == .empty)
    }

    @Test("Index: films by title, shows by season and episode, music videos by artist")
    func index() {
        func v(_ title: String, _ kind: VideoKind, show: String = "", s: Int? = nil, e: Int? = nil, artist: String = "") -> ImportedVideo {
            ImportedVideo(id: "video:" + title, fileName: title, kind: kind, title: title, artist: artist, showName: show,
                          season: s, episode: e, duration: 60, added: .distantPast)
        }
        let i = VideoLibraryIndex([
            v("Zodiac", .movie), v("Alien", .movie),
            v("S2E1", .tvShow, show: "Bluey", s: 2, e: 1), v("S1E2", .tvShow, show: "Bluey", s: 1, e: 2),
            v("S1E1", .tvShow, show: "Bluey", s: 1, e: 1), v("Special", .tvShow, show: "Bluey"),
            v("Hyperballad", .musicVideo, artist: "Björk"), v("Army of Me", .musicVideo, artist: "Björk"),
        ])
        #expect(i.movies.map(\.title) == ["Alien", "Zodiac"])
        #expect(i.shows.count == 1)
        #expect(i.shows[0].seasons.map(\.number) == [1, 2, nil])
        #expect(i.shows[0].seasons[0].episodes.map(\.title) == ["S1E1", "S1E2"])
        #expect(i.shows[0].episodeCount == 4)
        #expect(i.musicVideoArtists.first?.videos.map(\.title) == ["Army of Me", "Hyperballad"])
        #expect(i.categories == [.movie, .tvShow, .musicVideo])
        #expect(VideoLibraryIndex([v("A", .movie)]).categories == [.movie])
        #expect(VideoLibraryIndex([]).isEmpty)
    }

    @Test("Title falls back to the file name; audio-kind files are refused")
    func make() {
        let v = ImportedVideo.make(sha256: "ab", fileName: "ab.m4v", original: "Holiday 2025.m4v", metadata: .empty,
                                   duration: 12, added: .distantPast)
        #expect(v?.title == "Holiday 2025")
        #expect(v?.kind == .movie)
        #expect(ImportedVideo.make(sha256: "ab", fileName: "ab.m4a", original: "song.m4a", metadata: MP4Metadata(mediaKind: 1),
                                   duration: 12, added: .distantPast) == nil)
    }

    @Test("Resume points: kept from 10 s, cleared near the end, ignored From Beginning")
    func resume() {
        var r = ResumePoints()
        r.record(id: "a", position: 5, duration: 3600)
        #expect(r.startPosition(id: "a", setting: .whereLeftOff) == 0)
        r.record(id: "a", position: 1200, duration: 3600)
        #expect(r.startPosition(id: "a", setting: .whereLeftOff) == 1200)
        #expect(r.startPosition(id: "a", setting: .fromBeginning) == 0)
        // Last 5 % of an hour is 180 s.
        r.record(id: "a", position: 3500, duration: 3600)
        #expect(r.startPosition(id: "a", setting: .whereLeftOff) == 0)
        #expect(r.watched.contains("a"))
        // Short clip: the last 10 s count as finished.
        #expect(ResumePoints.isFinished(position: 51, duration: 60))
        #expect(!ResumePoints.isFinished(position: 49, duration: 60))
        // Unknown duration never finishes; NaN is ignored.
        r.record(id: "b", position: 400, duration: .nan)
        #expect(r.startPosition(id: "b", setting: .whereLeftOff) == 400)
        r.record(id: "b", position: .nan, duration: 1000)
        #expect(r.startPosition(id: "b", setting: .whereLeftOff) == 400)
    }

    @Test("⏮ restarts, or goes to the previous video in the first 5 s")
    func previous() {
        #expect(VideoPreviousButton.action(elapsed: 3, hasPrevious: true) == .previous)
        #expect(VideoPreviousButton.action(elapsed: 3, hasPrevious: false) == .restart)
        #expect(VideoPreviousButton.action(elapsed: 30, hasPrevious: true) == .restart)
        // The guide figure's times: 4:12 elapsed, -17:10 left.
        #expect(VideoTime.elapsed(252) == "4:12")
        #expect(VideoTime.elapsed(0) == "0:00")
        #expect(VideoTime.elapsed(59.9) == "0:59")
        #expect(VideoTime.elapsed(3661) == "1:01:01")
        #expect(VideoTime.remaining(elapsed: 252, duration: 1282) == "-17:10")
        #expect(VideoTime.remaining(elapsed: 1282, duration: 1282) == "-0:00")
        #expect(VideoTime.remaining(elapsed: 2000, duration: 1282) == "-0:00")
        #expect(VideoTime.elapsed(.nan) == "0:00")
        #expect(VideoTime.remaining(elapsed: 10, duration: .infinity) == "-0:00")
    }

    @Test("Chapters: current chapter and the next and previous starts")
    func chapters() {
        let ch = [VideoChapter(title: "Opening", start: 0), VideoChapter(title: "The Hill", start: 15),
                  VideoChapter(title: "The End", start: 32)]
        #expect(VideoChapters.index(at: 0, in: ch) == 0)
        #expect(VideoChapters.index(at: 14.9, in: ch) == 0)
        #expect(VideoChapters.index(at: 15, in: ch) == 1)
        #expect(VideoChapters.index(at: 40, in: ch) == 2)
        #expect(VideoChapters.index(at: -3, in: ch) == 0)
        #expect(VideoChapters.index(at: 10, in: []) == nil)
        // At 14.9 s (chapter 1) ⏭ goes to chapter 2; in the last chapter there is none.
        #expect(VideoChapters.nextStart(after: 14.9, in: ch) == 15)
        #expect(VideoChapters.nextStart(after: 15, in: ch) == 32)
        #expect(VideoChapters.nextStart(after: 32, in: ch) == nil)
        #expect(VideoChapters.nextStart(after: 5, in: []) == nil)
        // ⏮ twice: previous chapter, none in the first.
        #expect(VideoChapters.previousStart(before: 20, in: ch) == 0)
        #expect(VideoChapters.previousStart(before: 40, in: ch) == 15)
        #expect(VideoChapters.previousStart(before: 10, in: ch) == nil)
        #expect(VideoChapters.previousStart(before: 20, in: []) == nil)
        // A single chapter never skips anywhere.
        let one = [VideoChapter(title: "Only", start: 0)]
        #expect(VideoChapters.nextStart(after: 1, in: one) == nil)
        #expect(VideoChapters.previousStart(before: 1, in: one) == nil)
        #expect(VideoPreviousButton.doubleTapWindow == 0.6)
    }
}

// MARK: - Podcasts

enum FeedFixture {
    /// Shaped like a large public-radio feed: iTunes tags, CDATA, HH:MM:SS and seconds
    /// durations, a numeric zone, a missing guid, an item without enclosure, a trailer,
    /// Podlove chapters, a Podcasting 2.0 chapters link, items newest first.
    static let rss = """
    <?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd"
         xmlns:content="http://purl.org/rss/1.0/modules/content/"
         xmlns:atom="http://www.w3.org/2005/Atom"
         xmlns:podcast="https://podcastindex.org/namespace/1.0"
         xmlns:psc="http://podlove.org/simple-chapters">
      <channel>
        <title>Up First</title>
        <link>https://www.npr.org/podcasts/510318/up-first</link>
        <atom:link href="https://feeds.npr.org/510318/podcast.xml" rel="self" type="application/rss+xml"/>
        <description><![CDATA[<p>The news you need.</p>]]></description>
        <itunes:author>NPR</itunes:author>
        <itunes:image href="https://media.npr.org/up-first-3000.jpg"/>
        <image><url>https://media.npr.org/up-first-144.jpg</url><title>Up First</title></image>
        <item>
          <title>Thursday, December 17, 2026</title>
          <guid isPermaLink="false">a1b2-c3</guid>
          <pubDate>Thu, 17 Dec 2026 10:00:00 -0500</pubDate>
          <itunes:duration>00:14:05</itunes:duration>
          <itunes:episodeType>full</itunes:episodeType>
          <content:encoded><![CDATA[<p>Today's stories &amp; more.</p>]]></content:encoded>
          <enclosure url="https://play.podtrac.com/npr-510318/up-first-20261217.mp3?t=podcast" length="13522000" type="audio/mpeg"/>
          <itunes:image href="https://media.npr.org/ep-17.jpg"/>
          <psc:chapters version="1.2">
            <psc:chapter start="00:05:00" title="Markets"/>
            <psc:chapter start="0" title="Intro"/>
            <psc:chapter start="12:30.500" title="Weather"/>
          </psc:chapters>
          <podcast:chapters url="https://example.org/ch.json" type="application/json+chapters"/>
        </item>
        <item>
          <title>Wednesday, December 16, 2026</title>
          <pubDate>Wed, 16 Dec 2026 05:00:00 GMT</pubDate>
          <itunes:duration>845</itunes:duration>
          <itunes:season>3</itunes:season>
          <itunes:episode>212</itunes:episode>
          <enclosure url="https://play.podtrac.com/npr-510318/up-first-20261216.mp3" length="0" type="audio/mpeg"/>
        </item>
        <item>
          <title>Show notes only</title>
          <guid>no-audio</guid>
          <pubDate>Tue, 15 Dec 2026 05:00:00 GMT</pubDate>
        </item>
        <item>
          <title>Trailer</title>
          <guid>trailer-1</guid>
          <pubDate>1 Jan 2020 00:00:00 +0000</pubDate>
          <itunes:episodeType>Trailer</itunes:episodeType>
          <itunes:summary>Coming soon.</itunes:summary>
          <enclosure url="https://cdn.example.com/trailer.m4v" type="video/x-m4v" length="1024"/>
        </item>
      </channel>
    </rss>
    """

    static let atom = """
    <?xml version="1.0" encoding="utf-8"?>
    <feed xmlns="http://www.w3.org/2005/Atom">
      <title>Atom Cast</title>
      <link href="https://atom.example.com/"/>
      <author><name>Jane Doe</name></author>
      <entry>
        <title>Second</title>
        <id>tag:atom.example.com,2026:2</id>
        <updated>2026-12-02T08:00:00Z</updated>
        <link rel="alternate" href="https://atom.example.com/2"/>
        <link rel="enclosure" href="https://atom.example.com/2.m4a" type="audio/mp4" length="200"/>
      </entry>
      <entry>
        <title>First</title>
        <id>tag:atom.example.com,2026:1</id>
        <published>2026-12-01T08:00:00.250+08:00</published>
        <link rel="enclosure" href="https://atom.example.com/1.m4a" type="audio/mp4"/>
        <summary>Hello</summary>
      </entry>
    </feed>
    """

    /// The shape Apple Podcasts on macOS and most apps export.
    static let opml = """
    <?xml version="1.0" encoding="UTF-8"?>
    <opml version="2.0">
      <head><title>Podcast subscriptions</title></head>
      <body>
        <outline text="feeds">
          <outline type="rss" text="Up First" title="Up First" xmlUrl="https://feeds.npr.org/510318/podcast.xml"/>
          <outline type="rss" text="Atom Cast" xmlURL="https://atom.example.com/feed"/>
          <outline text="Folder">
            <outline type="rss" text="Duplicate" xmlUrl="https://feeds.npr.org/510318/podcast.xml"/>
            <outline type="rss" text="Bad" xmlUrl="ftp://example.com/feed"/>
          </outline>
        </outline>
      </body>
    </opml>
    """
}

@Suite("Podcast feeds")
struct PodcastFeedTests {
    @Test("RSS with iTunes tags: channel, episodes in release order, enclosures, durations, chapters")
    func rss() throws {
        let f = try PodcastFeedParser.parse(Data(FeedFixture.rss.utf8))
        #expect(f.title == "Up First")
        #expect(f.author == "NPR")
        #expect(f.summary == "<p>The news you need.</p>")
        #expect(f.imageURL?.absoluteString == "https://media.npr.org/up-first-3000.jpg")
        // The item without an enclosure is dropped; oldest first.
        #expect(f.episodes.map(\.title) == ["Trailer", "Wednesday, December 16, 2026", "Thursday, December 17, 2026"])
        let wed = f.episodes[2]
        #expect(wed.id == "a1b2-c3")
        #expect(wed.duration == 845)
        #expect(wed.enclosureLength == 13_522_000)
        #expect(wed.enclosureURL.query == "t=podcast")
        #expect(wed.summary == "<p>Today's stories &amp; more.</p>")
        #expect(wed.imageURL?.lastPathComponent == "ep-17.jpg")
        #expect(wed.chapters.map(\.title) == ["Intro", "Markets", "Weather"])
        #expect(wed.chapters.map(\.start) == [0, 300, 750.5])
        #expect(wed.chaptersURL?.absoluteString == "https://example.org/ch.json")
        #expect(wed.published == Date(timeIntervalSince1970: 1_797_519_600))
        let tue = f.episodes[1]
        // No guid: the enclosure URL is the ID.
        #expect(tue.id == "https://play.podtrac.com/npr-510318/up-first-20261216.mp3")
        #expect(tue.season == 3 && tue.episodeNumber == 212)
        #expect(tue.duration == 845)
        let trailer = f.episodes[0]
        #expect(trailer.episodeType == "trailer")
        #expect(trailer.summary == "Coming soon.")
        #expect(trailer.isVideo)
        #expect(!wed.isVideo)
    }

    @Test("A repeated guid: another file is another episode, the same file is not")
    func repeatedGuid() throws {
        func item(_ title: String, _ file: String) -> String {
            "<item><title>\(title)</title><guid>same</guid>"
                + "<enclosure url=\"https://example.org/\(file).mp3\" type=\"audio/mpeg\" length=\"1\"/></item>"
        }
        let rss = "<?xml version=\"1.0\"?><rss version=\"2.0\"><channel><title>T</title>"
            + item("One", "1") + item("Two", "2") + item("Two again", "2") + "</channel></rss>"
        let f = try PodcastFeedParser.parse(Data(rss.utf8))
        #expect(f.episodes.count == 2)
        #expect(Set(f.episodes.map(\.id)).count == 2)
        #expect(Set(f.episodes.map(\.title)) == ["One", "Two"])
    }

    @Test("Atom: enclosure links, published or updated, author")
    func atom() throws {
        let f = try PodcastFeedParser.parse(Data(FeedFixture.atom.utf8))
        #expect(f.title == "Atom Cast")
        #expect(f.author == "Jane Doe")
        #expect(f.link?.absoluteString == "https://atom.example.com/")
        #expect(f.episodes.map(\.title) == ["First", "Second"])
        #expect(f.episodes[0].summary == "Hello")
        #expect(f.episodes[1].id == "tag:atom.example.com,2026:2")
        #expect(f.episodes[1].enclosureLength == 200)
        #expect(f.episodes[0].published == ISO8601DateFormatter().date(from: "2026-12-01T00:00:00Z")!.addingTimeInterval(0.25))
    }

    @Test("Durations as feeds write them", arguments: [
        ("1830", 1830.0), ("30:30", 1830), ("0:30:30", 1830), ("1:02:03", 3723), (" 45 ", 45), ("12.5", 12.5),
    ])
    func durations(raw: String, expected: Double) {
        #expect(PodcastFeedParser.duration(raw) == expected)
    }

    @Test("Bad durations are nil", arguments: ["", "abc", "1:2:3:4", "-5", "1::2"])
    func badDurations(raw: String) {
        #expect(PodcastFeedParser.duration(raw) == nil)
    }

    @Test("RFC 822 dates as found in the wild")
    func dates() {
        let ref = Date(timeIntervalSince1970: 1_797_483_600) // 2026-12-17 05:00:00 UTC
        #expect(PodcastFeedParser.date("Thu, 17 Dec 2026 05:00:00 GMT") == ref)
        #expect(PodcastFeedParser.date("Thu, 17 Dec 2026 00:00:00 EST") == ref)
        #expect(PodcastFeedParser.date("17 Dec 2026 05:00:00 +0000") == ref)
        #expect(PodcastFeedParser.date("Thu, 17 Dec 26 05:00:00 GMT") == ref)
        #expect(PodcastFeedParser.date("Thu, 17 Dec 2026 05:00 GMT") == ref)
        #expect(PodcastFeedParser.date("2026-12-17T05:00:00Z") == ref)
        #expect(PodcastFeedParser.date("yesterday") == nil)
    }

    @Test("Not a feed, not XML")
    func errors() {
        #expect(throws: PodcastFeedError.notAFeed) { try PodcastFeedParser.parse(Data("<html><body/></html>".utf8)) }
        #expect(throws: (any Error).self) { try PodcastFeedParser.parse(Data("{\"a\":1}".utf8)) }
    }

    @Test("itunes:new-feed-url moves the subscription")
    func moved() throws {
        let xml = """
        <rss xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd"><channel><title>X</title>
        <itunes:new-feed-url>https://new.example.com/feed.xml</itunes:new-feed-url></channel></rss>
        """
        let f = try PodcastFeedParser.parse(Data(xml.utf8))
        var s = PodcastSubscription(feedURL: URL(string: "https://old.example.com/feed")!, title: "")
        s.apply(f)
        #expect(s.feedURL.absoluteString == "https://new.example.com/feed.xml")
        #expect(s.title == "X")
    }

    @Test("Podcasting 2.0 chapters JSON, toc:false skipped")
    func chaptersJSON() {
        let json = #"{"version":"1.2.0","chapters":[{"startTime":65.5,"title":"B"},{"startTime":0,"title":"A"},{"startTime":30,"title":"hidden","toc":false}]}"#
        let c = PodcastFeedParser.chaptersJSON(Data(json.utf8))
        #expect(c == [PodcastChapter(start: 0, title: "A"), PodcastChapter(start: 65.5, title: "B")])
        #expect(PodcastFeedParser.chaptersJSON(Data("nope".utf8)).isEmpty)
        #expect(PodcastTransport.chapterIndex(at: 70, in: c) == 1)
        #expect(PodcastTransport.chapterIndex(at: 10, in: c) == 0)
    }

    @Test("OPML: nested outlines, xmlURL spelling, duplicates and non-http dropped")
    func opml() throws {
        let feeds = try OPMLParser.parse(Data(FeedFixture.opml.utf8))
        #expect(feeds.map(\.feedURL.absoluteString) == ["https://feeds.npr.org/510318/podcast.xml", "https://atom.example.com/feed"])
        #expect(feeds.map(\.title) == ["Up First", "Atom Cast"])
        #expect(throws: PodcastFeedError.notAFeed) { try OPMLParser.parse(Data(FeedFixture.rss.utf8)) }
    }
}

@Suite("Podcast library")
struct PodcastLibraryTests {
    static let searchJSON = """
    {"resultCount":3,"results":[
     {"wrapperType":"track","kind":"podcast","collectionId":1222114325,"trackId":1222114325,"artistName":"NPR",
      "collectionName":"Up First","feedUrl":"https://feeds.npr.org/510318/podcast.xml",
      "artworkUrl600":"https://is1-ssl.mzstatic.com/image/600x600bb.jpg","primaryGenreName":"Daily News","trackCount":300},
     {"wrapperType":"track","kind":"podcast","collectionId":1,"collectionName":"Apple-only show","artistName":"X"},
     {"wrapperType":"track","kind":"podcast","collectionId":2,"collectionName":"Small","feedUrl":"http://small.example.com/rss",
      "artworkUrl100":"https://img.example.com/100.jpg"}
    ]}
    """

    @Test("Search request: no personal data, generic agent, country only when valid")
    func request() throws {
        let r = try #require(ITunesPodcastSearch.request(term: "  up first ", country: "TW"))
        let c = try #require(URLComponents(url: r.url!, resolvingAgainstBaseURL: false))
        #expect(c.host == "itunes.apple.com" && c.path == "/search")
        let q = Dictionary(uniqueKeysWithValues: (c.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(q == ["term": "up first", "media": "podcast", "entity": "podcast", "limit": "25", "country": "tw"])
        #expect(r.value(forHTTPHeaderField: "User-Agent") == "NanoOnWatch/1.0")
        #expect(r.httpShouldHandleCookies == false)
        #expect(ITunesPodcastSearch.request(term: "  ", country: nil) == nil)
        let bad = try #require(ITunesPodcastSearch.request(term: "x", country: "taiwan"))
        #expect(bad.url?.query?.contains("country") == false)
    }

    @Test("Search results without a feed URL are dropped")
    func parse() throws {
        let r = try ITunesPodcastSearch.parse(Data(Self.searchJSON.utf8))
        #expect(r.map(\.id) == [1_222_114_325, 2])
        #expect(r[0].artworkURL?.absoluteString.hasSuffix("600x600bb.jpg") == true)
        #expect(r[1].artworkURL?.absoluteString == "https://img.example.com/100.jpg")
        #expect(r[0].episodeCount == 300)
    }

    @Test("Throttle keeps under 20 calls a minute")
    func throttle() {
        var t = RequestThrottle(limit: 3, window: 60)
        let waits = [0.0, 1, 2, 10, 60].map { t.admit(at: $0) }
        #expect(waits == [0, 0, 0, 50, 0])
    }

    func feed() throws -> PodcastFeed { try PodcastFeedParser.parse(Data(FeedFixture.rss.utf8)) }

    @Test("Refresh keeps states by episode ID, drops removed episodes, reports new ones")
    func refreshMerge() throws {
        var s = PodcastSubscription(feedURL: URL(string: "https://feeds.npr.org/510318/podcast.xml")!, title: "")
        let first = s.apply(try feed())
        #expect(first.count == 3)
        s.states["a1b2-c3"] = .inProgress(100)
        s.states["trailer-1"] = .played
        var f = try feed()
        f.episodes.removeAll { $0.id == "trailer-1" }
        f.episodes.append(PodcastEpisode(id: "new", title: "Thu", published: Date(timeIntervalSince1970: 1_800_000_000),
                                         enclosureURL: URL(string: "https://x.example.com/new.mp3")!))
        let fresh = s.apply(f)
        #expect(fresh == ["new"])
        #expect(s.state(of: "a1b2-c3") == .inProgress(100))
        #expect(s.states["trailer-1"] == nil)
        #expect(s.hasUnplayed)
    }

    @Test("Same feed by scheme, host case or trailing slash is one subscription")
    func dedupe() {
        var lib = PodcastLibrary()
        let a = lib.subscribe(PodcastSubscription(feedURL: URL(string: "https://Feeds.NPR.org/510318/podcast.xml")!, title: "a"))
        let b = lib.subscribe(PodcastSubscription(feedURL: URL(string: "http://feeds.npr.org/510318/podcast.xml/")!, title: "b"))
        // The path's case matters.
        let c = lib.subscribe(PodcastSubscription(feedURL: URL(string: "https://feeds.npr.org/510318/PODCAST.xml")!, title: "c"))
        #expect(a && !b && c)
        let added = lib.add([OPMLFeed(title: "dup", feedURL: URL(string: "https://feeds.npr.org/510318/podcast.xml")!),
                             OPMLFeed(title: "Atom", feedURL: URL(string: "https://atom.example.com/feed")!)])
        #expect(added.map(\.title) == ["Atom"])
        #expect(lib.sorted.map(\.title) == ["a", "Atom", "c"])
    }

    @Test("Episode state: played near the end, started after 5 s")
    func progress() {
        #expect(EpisodeProgress.state(position: 2, duration: 1000, previous: .unplayed) == .unplayed)
        #expect(EpisodeProgress.state(position: 200, duration: 1000, previous: .unplayed) == .inProgress(200))
        #expect(EpisodeProgress.state(position: 975, duration: 1000, previous: .inProgress(200)) == .played)
        // A 60 s episode: 98 % (58.8 s) comes before "last 30 s"? min() picks the earlier: 30 s.
        #expect(EpisodeProgress.state(position: 31, duration: 60, previous: .unplayed) == .played)
        #expect(EpisodeProgress.state(position: 500, duration: nil, previous: .unplayed) == .inProgress(500))
        #expect(EpisodeProgress.state(position: .infinity, duration: 100, previous: .inProgress(3)) == .inProgress(3))
        #expect(EpisodeState.inProgress(42).resumePosition == 42)
        #expect(EpisodeState.played.resumePosition == 0)
    }

    @Test("After an episode ends, the next unplayed or partly played one plays")
    func nextEpisode() throws {
        var lib = PodcastLibrary()
        var s = PodcastSubscription(feedURL: URL(string: "https://feeds.npr.org/510318/podcast.xml")!, title: "")
        s.apply(try feed())
        lib.subscribe(s)
        let ids = s.episodes.map(\.id)
        lib.setState(.played, episode: ids[1], in: s.id)
        #expect(lib.next(after: ids[0], in: s.id)?.id == ids[2])
        #expect(lib.next(after: ids[2], in: s.id) == nil)
        lib.setState(.unplayed, episode: ids[1], in: s.id)
        #expect(lib.subscription(s.id)?.states[ids[1]] == nil)
        // Repeat all wraps to the first unplayed episode, else to the first episode.
        #expect(lib.next(after: ids[2], in: s.id, wrapping: true)?.id == ids[0])
        for id in ids { lib.setState(.played, episode: id, in: s.id) }
        #expect(lib.next(after: ids[2], in: s.id, wrapping: true)?.id == ids[0])
        #expect(lib.next(after: ids[2], in: s.id) == nil)
        // A single-episode show still repeats with wrapping.
        var one = PodcastLibrary()
        var single = PodcastSubscription(feedURL: URL(string: "https://example.com/one.xml")!, title: "One")
        single.episodes = [PodcastEpisode(id: "only", title: "Only", enclosureURL: URL(string: "https://example.com/1.mp3")!)]
        one.subscribe(single)
        #expect(one.next(after: "only", in: single.id, wrapping: true)?.id == "only")
    }

    @Test("Refresh schedule: stale after an hour, back-off on failures, manual refresh")
    func schedule() {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        var s = FeedRefreshState()
        #expect(FeedRefreshPolicy.isDue(s, now: t0, manual: false))
        FeedRefreshPolicy.record(.updated(etag: "\"abc\"", lastModified: "Wed, 17 Dec 2026 10:00:00 GMT"), into: &s, at: t0)
        #expect(!FeedRefreshPolicy.isDue(s, now: t0 + 1800, manual: false))
        #expect(FeedRefreshPolicy.isDue(s, now: t0 + 3600, manual: false))
        #expect(!FeedRefreshPolicy.isDue(s, now: t0 + 30, manual: true))
        #expect(FeedRefreshPolicy.isDue(s, now: t0 + 61, manual: true))
        #expect(FeedRefreshPolicy.headers(s)["If-None-Match"] == "\"abc\"")
        #expect(FeedRefreshPolicy.headers(s)["If-Modified-Since"] != nil)
        // Three failures: 15, 30, 60 min.
        for k in 1...3 { FeedRefreshPolicy.record(.failed, into: &s, at: t0 + 7200 * Double(k)) }
        #expect(s.failures == 3)
        #expect(FeedRefreshPolicy.backoff(failures: 3) == 3600)
        #expect(!FeedRefreshPolicy.isDue(s, now: t0 + 21600 + 3000, manual: false))
        #expect(FeedRefreshPolicy.isDue(s, now: t0 + 21600 + 3700, manual: false))
        #expect(FeedRefreshPolicy.backoff(failures: 50) == FeedRefreshPolicy.maxBackoff)
        FeedRefreshPolicy.record(.notModified, into: &s, at: t0 + 30000)
        #expect(s.failures == 0 && s.etag == "\"abc\"")
        // Clock moved back: refresh.
        #expect(FeedRefreshPolicy.isDue(s, now: t0, manual: false))
    }

    @Test("Speed button: firmware 1X → 2X → ½X with the user's 1.25X and 1.5X between 1X and 2X; 30 s rewind stops at 0")
    func transport() {
        // Visits every speed once and comes back.
        var s = PodcastSpeed.normal
        var seen: [PodcastSpeed] = []
        repeat { seen.append(s); s = s.next } while s != .normal
        #expect(seen == [.normal, .oneAndQuarter, .oneAndHalf, .double, .half])
        // With only the firmware speeds, the order is the firmware's.
        #expect(seen.filter(\.isFirmware) == [.normal, .double, .half])
        #expect(seen.filter(\.isFirmware).map(\.iconIndex) == [1298, 1299, 1300])
        #expect(seen.filter { !$0.isFirmware }.map(\.rawValue) == [1.25, 1.5])
        #expect(seen.filter { !$0.isFirmware }.allSatisfy { $0.accessibilityKey == nil })
        #expect(PodcastTransport.rewind(from: 100) == 70)
        #expect(PodcastTransport.rewind(from: 12) == 0)
    }

    @Test("Saved podcast speed: each rate comes back; unknown or missing is 1X")
    func storedSpeed() {
        for speed in PodcastSpeed.allCases {
            #expect(PodcastSpeed(stored: speed.rawValue) == speed)
        }
        #expect(PodcastSpeed(stored: nil) == .normal)
        #expect(PodcastSpeed(stored: 3) == .normal)
        #expect(PodcastSpeed(stored: 0) == .normal)
    }
}

// MARK: - Photos

@Suite("Photos")
struct PhotoBrowseTests {
    func asset(_ id: String, _ t: Double?) -> PhotoAssetRef {
        PhotoAssetRef(id: id, created: t.map(Date.init(timeIntervalSince1970:)), pixelWidth: 4032, pixelHeight: 3024)
    }

    @Test("Menu: All Photos, Favourites, then albums by title; empty albums hidden")
    func menu() {
        let all = [asset("a", 1), asset("b", 2)]
        let rows = PhotoMenu.rows(allPhotos: all, albums: [
            PhotoAlbumRef(id: "z", title: "Zoo", assetIDs: ["a"]),
            PhotoAlbumRef(id: "e", title: "Empty", assetIDs: []),
            PhotoAlbumRef(id: "f", title: "Favourites", kind: .favourites, assetIDs: ["b"]),
            PhotoAlbumRef(id: "b", title: "beach", assetIDs: ["a", "b"]),
        ])
        #expect(rows.count == 4)
        #expect(rows.first == .allPhotos(count: 2))
        let titles = rows.dropFirst().compactMap { if case let .album(a) = $0 { a.title } else { nil } }
        #expect(titles == ["Favourites", "beach", "Zoo"])
        // Limited access with nothing picked: no rows (the screen shows No Photos).
        #expect(PhotoMenu.rows(allPhotos: [], albums: [PhotoAlbumRef(id: "z", title: "Zoo", assetIDs: [])]).isEmpty)
        #expect(PhotoAccess.limited.canRead && !PhotoAccess.denied.canRead && !PhotoAccess.notDetermined.canRead)
    }

    @Test("All Photos oldest first, undated last")
    func order() {
        let o = PhotoMenu.allPhotosOrder([asset("c", nil), asset("b", 5), asset("a", 5), asset("d", 1)])
        #expect(o.map(\.id) == ["d", "a", "b", "c"])
    }

    @Test("Slideshow in order from the photo on screen; ends without Repeat")
    func slideshowOrder() {
        var p = SlideshowPlan(count: 4, startAt: 2, settings: SlideshowSettings())
        #expect(p.current == 2)
        let a1 = p.advance(), a2 = p.advance()
        #expect(a1 == 3 && a2 == nil)
        var r = SlideshowPlan(count: 3, startAt: 1, settings: SlideshowSettings(repeats: true))
        let steps = (0..<4).map { _ in r.advance() }
        #expect(steps == [2, 0, 1, 2])
        let back = r.back()
        #expect(back == 1)
        var one = SlideshowPlan(count: 1, startAt: 5, settings: SlideshowSettings())
        let oneBack = one.back()
        #expect(one.current == 0 && oneBack == 0)
        var none = SlideshowPlan(count: 0, startAt: 0, settings: SlideshowSettings(repeats: true))
        let noneNext = none.advance()
        #expect(none.current == nil && noneNext == nil)
    }

    @Test("Shuffle shows every photo once a round, starting at the one on screen")
    func slideshowShuffle() {
        var g = SeededGenerator(seed: 7)
        var p = SlideshowPlan(count: 10, startAt: 4, settings: SlideshowSettings(repeats: true, shuffle: true), using: &g)
        var seen = [p.current!]
        for _ in 0..<9 { seen.append(p.advance(using: &g)!) }
        #expect(seen.first == 4)
        #expect(Set(seen) == Set(0..<10))
        let last = seen.last
        let nextRound = p.advance(using: &g)
        #expect(nextRound != nil && nextRound != last)
        // Time Per Slide only takes the firmware's values.
        #expect(SlideshowSettings(timePerSlide: 7).timePerSlide == 3)
        #expect(SlideshowSettings(timePerSlide: 20).timePerSlide == 20)
    }

    @Test("Image sizes fit the canvas and never upscale")
    func sizes() {
        let p = PhotoImageSizing.fullScreen(photoWidth: 4032, photoHeight: 3024, pixelsPerUnit: 3, landscape: false)
        #expect(p.width == 720 && p.height == 540)
        let l = PhotoImageSizing.fullScreen(photoWidth: 4032, photoHeight: 3024, pixelsPerUnit: 3, landscape: true)
        #expect(l.height == 720 && l.width == 960)
        let small = PhotoImageSizing.fullScreen(photoWidth: 300, photoHeight: 200, pixelsPerUnit: 3, landscape: false)
        #expect(small.width == 300 && small.height == 200)
        #expect(PhotoImageSizing.fullScreen(photoWidth: 0, photoHeight: 10, pixelsPerUnit: 3, landscape: false).width == 0)
        #expect(PhotoImageSizing.thumbnail(pixelsPerUnit: 2.5).width == 150)
        #expect(PhotoImageSizing.cacheBudget(pixelsPerUnit: 3) > 0)
    }
}

/// Deterministic generator for shuffle tests (SplitMix64).
struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
