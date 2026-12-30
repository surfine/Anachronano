import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

// Podcast feeds: RSS 2.0 with Apple's iTunes namespace (the format Apple Podcasts
// requires), Podcasting 2.0 and Podlove chapters, and Atom 1.0 (RFC 4287) with
// `link rel="enclosure"`. Sources are cited in docs/NANO7-PHONE-SKIN.md
// 「影片、Podcast、照片：基礎層」.

public struct PodcastChapter: Codable, Equatable, Sendable {
    public var start: TimeInterval
    public var title: String
    public init(start: TimeInterval, title: String) {
        self.start = start
        self.title = title
    }
}

public struct PodcastEpisode: Codable, Equatable, Identifiable, Sendable {
    /// `guid`, else the enclosure URL, else link + title (RSS `guid` is optional).
    public var id: String
    public var title: String
    public var summary: String
    public var published: Date?
    public var duration: TimeInterval?
    public var enclosureURL: URL
    public var enclosureType: String
    public var enclosureLength: Int64?
    public var episodeNumber: Int?
    public var season: Int?
    /// `itunes:episodeType`: full, trailer, bonus.
    public var episodeType: String?
    public var imageURL: URL?
    /// Podlove Simple Chapters (inline).
    public var chapters: [PodcastChapter]
    /// Podcasting 2.0 `podcast:chapters` JSON, fetched when the episode plays.
    public var chaptersURL: URL?
    public var transcriptURLs: [URL]?
    public var language: String?

    public var isVideo: Bool {
        enclosureType.hasPrefix("video/") || ["mp4", "m4v", "mov"].contains(enclosureURL.pathExtension.lowercased())
    }

    public init(id: String, title: String, summary: String = "", published: Date? = nil, duration: TimeInterval? = nil,
                enclosureURL: URL, enclosureType: String = "audio/mpeg", enclosureLength: Int64? = nil,
                episodeNumber: Int? = nil, season: Int? = nil, episodeType: String? = nil, imageURL: URL? = nil,
                chapters: [PodcastChapter] = [], chaptersURL: URL? = nil) {
        self.id = id
        self.title = title
        self.summary = summary
        self.published = published
        self.duration = duration
        self.enclosureURL = enclosureURL
        self.enclosureType = enclosureType
        self.enclosureLength = enclosureLength
        self.episodeNumber = episodeNumber
        self.season = season
        self.episodeType = episodeType
        self.imageURL = imageURL
        self.chapters = chapters
        self.chaptersURL = chaptersURL
    }
}

public struct PodcastFeed: Codable, Equatable, Sendable {
    public var title: String
    public var author: String
    public var summary: String
    public var imageURL: URL?
    public var link: URL?
    /// `itunes:new-feed-url`: the feed moved; subscriptions follow it.
    public var newFeedURL: URL?
    /// Oldest first (user guide p.20: shown in release order).
    public var episodes: [PodcastEpisode]
}

public enum PodcastFeedError: Error, Equatable, Sendable {
    case notXML(String)
    case notAFeed
}

/// Parses an RSS or Atom document. Items without a playable enclosure are dropped
/// (the nano lists only what it can play).
public enum PodcastFeedParser {
    public static func parse(_ data: Data) throws -> PodcastFeed {
        let d = Delegate()
        let p = XMLParser(data: data)
        p.shouldProcessNamespaces = true
        p.delegate = d
        if !p.parse(), d.root == nil {
            throw PodcastFeedError.notXML(p.parserError.map { "\($0)" } ?? "unknown")
        }
        guard d.root == "rss" || d.root == "feed" || d.root == "RDF" else { throw PodcastFeedError.notAFeed }
        var feed = d.feed
        for index in feed.episodes.indices { feed.episodes[index].language = d.language }
        feed.episodes = feed.episodes.sorted(by: Self.releaseOrder)
        return feed
    }

    /// Oldest first; undated items keep their place after the dated ones.
    static func releaseOrder(_ a: PodcastEpisode, _ b: PodcastEpisode) -> Bool {
        switch (a.published, b.published) {
        case let (x?, y?): x < y
        case (_?, nil): true
        default: false
        }
    }

    // MARK: Values

    /// RFC 822 / RFC 2822 dates as feeds really write them (two- or four-digit year,
    /// named or numeric zone, no weekday, no seconds), then ISO 8601 (Atom).
    public static func date(_ raw: String) -> Date? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        for f in rfc822Formats {
            let df = DateFormatter()
            df.locale = Locale(identifier: "en_US_POSIX")
            df.timeZone = TimeZone(secondsFromGMT: 0)
            df.dateFormat = f
            // "yyyy" also reads a two-digit year as year 26 AD; leave those to the "yy" formats.
            if let d = df.date(from: s), !(f.contains("yyyy") && utc.component(.year, from: d) < 100) { return d }
        }
        let iso = ISO8601DateFormatter()
        for options: ISO8601DateFormatter.Options in [[.withInternetDateTime, .withFractionalSeconds], [.withInternetDateTime]] {
            iso.formatOptions = options
            if let d = iso.date(from: s) { return d }
        }
        return nil
    }

    static let rfc822Formats = [
        "EEE, d MMM yyyy HH:mm:ss zzz", "EEE, d MMM yyyy HH:mm:ss Z", "EEE, d MMM yyyy HH:mm zzz",
        "EEE, d MMM yyyy HH:mm Z", "d MMM yyyy HH:mm:ss zzz", "d MMM yyyy HH:mm:ss Z",
        "EEE, d MMM yy HH:mm:ss zzz", "EEE, d MMM yy HH:mm:ss Z", "EEE, d MMM yyyy HH:mm:ss",
    ]

    /// `itunes:duration`: seconds ("1830", "1830.5") or "H:MM:SS" / "MM:SS". Nil for nonsense.
    public static func duration(_ raw: String) -> TimeInterval? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        let parts = s.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count <= 3 else { return nil }
        var total = 0.0
        for p in parts {
            guard let v = Double(p), v >= 0, v.isFinite else { return nil }
            total = total * 60 + v
        }
        return total
    }

    /// Podlove `start`: "HH:MM:SS(.mmm)" or "MM:SS" or seconds.
    public static func chapterStart(_ raw: String) -> TimeInterval? { duration(raw) }

    /// Podcasting 2.0 chapters JSON (`{"version":"1.2.0","chapters":[{"startTime":0,"title":"…"}]}`).
    public static func chaptersJSON(_ data: Data) -> [PodcastChapter] {
        struct Doc: Decodable {
            struct C: Decodable {
                var startTime: Double
                var title: String?
                var toc: Bool?
            }
            var chapters: [C]
        }
        guard let doc = try? JSONDecoder().decode(Doc.self, from: data) else { return [] }
        return doc.chapters.filter { $0.toc != false && $0.startTime.isFinite && $0.startTime >= 0 }
            .map { PodcastChapter(start: $0.startTime, title: $0.title ?? "") }
            .sorted { $0.start < $1.start }
    }

    // MARK: SAX

    static let itunesNS = "http://www.itunes.com/dtds/podcast-1.0.dtd"
    static let atomNS = "http://www.w3.org/2005/Atom"
    static let podcastNS = "https://podcastindex.org/namespace/1.0"
    static let podloveNS = "http://podlove.org/simple-chapters"
    static let contentNS = "http://purl.org/rss/1.0/modules/content/"

    final class Delegate: NSObject, XMLParserDelegate {
        var language: String?
        var root: String?
        var feed = PodcastFeed(title: "", author: "", summary: "", imageURL: nil, link: nil, newFeedURL: nil, episodes: [])
        private var path: [String] = []
        private var text = ""
        private var item: ItemDraft?
        private var ids: Set<String> = []

        /// Some feeds repeat a guid. Those episodes go by their file's URL;
        /// the same file again is the same episode.
        private func add(_ episode: PodcastEpisode) {
            var episode = episode
            if !ids.insert(episode.id).inserted {
                episode.id = episode.enclosureURL.absoluteString
                guard ids.insert(episode.id).inserted else { return }
            }
            feed.episodes.append(episode)
        }

        struct ItemDraft {
            var guid: String?
            var title = ""
            var summary = ""
            var itunesSummary = ""
            var published: Date?
            var duration: TimeInterval?
            var enclosure: (url: URL, type: String, length: Int64?)?
            var link: String?
            var episode: Int?
            var season: Int?
            var episodeType: String?
            var image: URL?
            var chapters: [PodcastChapter] = []
            var chaptersURL: URL?
            var transcripts: [URL] = []

            func build() -> PodcastEpisode? {
                guard let e = enclosure else { return nil }
                let id = guid.flatMap { $0.isEmpty ? nil : $0 } ?? e.url.absoluteString
                var result = PodcastEpisode(id: id, title: title, summary: summary.isEmpty ? itunesSummary : summary,
                                      published: published, duration: duration, enclosureURL: e.url, enclosureType: e.type,
                                      enclosureLength: e.length, episodeNumber: episode, season: season,
                                      episodeType: episodeType, imageURL: image, chapters: chapters.sorted { $0.start < $1.start },
                                      chaptersURL: chaptersURL)
                if !transcripts.isEmpty { result.transcriptURLs = transcripts }
                return result
            }
        }

        private static func key(_ name: String, _ ns: String?) -> String {
            switch ns {
            case PodcastFeedParser.itunesNS?: "itunes:" + name
            case PodcastFeedParser.podcastNS?: "podcast:" + name
            case PodcastFeedParser.podloveNS?: "psc:" + name
            case PodcastFeedParser.contentNS?: "content:" + name
            case PodcastFeedParser.atomNS?: "atom:" + name
            default: name
            }
        }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI ns: String?,
                    qualifiedName: String?, attributes a: [String: String] = [:]) {
            let k = Self.key(name, ns)
            if root == nil { root = name }
            path.append(k)
            text = ""
            let isAtom = root == "feed"
            switch k {
            case "item", "atom:entry" where isAtom:
                item = ItemDraft()
            case "enclosure":
                if let u = a["url"].flatMap(Self.url) {
                    item?.enclosure = (u, a["type"] ?? "", a["length"].flatMap { Int64($0) })
                }
            case "atom:link":
                let rel = a["rel"] ?? "alternate"
                guard let u = a["href"].flatMap(Self.url) else { break }
                if item != nil, rel == "enclosure" {
                    item?.enclosure = (u, a["type"] ?? "", a["length"].flatMap { Int64($0) })
                } else if item != nil, rel == "alternate" {
                    item?.link = u.absoluteString
                } else if item == nil, rel == "alternate", isAtom {
                    feed.link = u
                }
            case "itunes:image":
                if let u = a["href"].flatMap(Self.url) {
                    if item != nil { item?.image = u } else { feed.imageURL = u }
                }
            case "psc:chapter":
                if let s = a["start"].flatMap(PodcastFeedParser.chapterStart) {
                    item?.chapters.append(PodcastChapter(start: s, title: a["title"] ?? ""))
                }
            case "podcast:transcript":
                if let url = a["url"].flatMap(Self.url),
                   !["text/html", "text/plain"].contains(a["type"]?.lowercased() ?? ""),
                   item?.transcripts.contains(url) == false {
                    item?.transcripts.append(url)
                }
            case "podcast:chapters":
                item?.chaptersURL = a["url"].flatMap(Self.url)
            default: break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

        func parser(_ parser: XMLParser, foundCDATA block: Data) { text += String(decoding: block, as: UTF8.self) }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI ns: String?, qualifiedName: String?) {
            let k = Self.key(name, ns)
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let parent = path.count >= 2 ? path[path.count - 2] : ""
            defer {
                path.removeLast()
                text = ""
            }
            if item != nil {
                switch k {
                case "item", "atom:entry":
                    if let e = item?.build() { add(e) }
                    item = nil
                case "title", "atom:title": if parent == "item" || parent == "atom:entry" { item?.title = t }
                case "guid", "atom:id": item?.guid = t
                case "pubDate", "atom:published": item?.published = PodcastFeedParser.date(t) ?? item?.published
                case "atom:updated": if item?.published == nil { item?.published = PodcastFeedParser.date(t) }
                case "description", "atom:summary", "content:encoded", "atom:content":
                    if item?.summary.isEmpty == true { item?.summary = t }
                case "itunes:summary": item?.itunesSummary = t
                case "itunes:duration": item?.duration = PodcastFeedParser.duration(t)
                case "itunes:episode": item?.episode = Int(t)
                case "itunes:season": item?.season = Int(t)
                case "itunes:episodeType": item?.episodeType = t.lowercased()
                default: break
                }
                return
            }
            let channelLevel = parent == "channel" || parent == "atom:feed"
            switch k {
            case "title", "atom:title": if channelLevel { feed.title = t }
            case "language": if channelLevel { language = t }
            case "itunes:author": feed.author = t
            case "managingEditor": if feed.author.isEmpty { feed.author = t }
            case "description", "atom:subtitle": if channelLevel, feed.summary.isEmpty { feed.summary = t }
            case "itunes:summary": if channelLevel { feed.summary = t }
            case "link": if channelLevel { feed.link = Self.url(t) }
            case "url": if parent == "image", feed.imageURL == nil { feed.imageURL = Self.url(t) }
            case "itunes:new-feed-url": feed.newFeedURL = Self.url(t)
            case "atom:name": if parent == "atom:author", feed.author.isEmpty { feed.author = t }
            default: break
            }
        }

        /// Absolute http(s) URLs only; spaces escaped (seen in hand-written feeds).
        static func url(_ s: String) -> URL? {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: " ", with: "%20")
            guard let u = URL(string: t), let scheme = u.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
                return nil
            }
            return u
        }
    }
}

// MARK: - OPML

public struct OPMLFeed: Equatable, Sendable {
    public var title: String
    public var feedURL: URL
}

/// OPML 1.0/2.0 subscription lists (the Podcasts app's export, most podcast apps'
/// import/export). Every `outline` with an `xmlUrl`, at any depth, once per URL.
public enum OPMLParser {
    public static func parse(_ data: Data) throws -> [OPMLFeed] {
        final class D: NSObject, XMLParserDelegate {
            var feeds: [OPMLFeed] = []
            var seen: Set<String> = []
            var root: String?
            func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                        qualifiedName: String?, attributes a: [String: String] = [:]) {
                if root == nil { root = name.lowercased() }
                guard name.lowercased() == "outline" else { return }
                let lower = Dictionary(a.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { x, _ in x })
                guard let raw = lower["xmlurl"], let u = PodcastFeedParser.Delegate.url(raw),
                      seen.insert(u.absoluteString).inserted else { return }
                feeds.append(OPMLFeed(title: lower["title"] ?? lower["text"] ?? "", feedURL: u))
            }
        }
        let d = D()
        let p = XMLParser(data: data)
        p.delegate = d
        if !p.parse(), d.root == nil { throw PodcastFeedError.notXML(p.parserError.map { "\($0)" } ?? "unknown") }
        guard d.root == "opml" else { throw PodcastFeedError.notAFeed }
        return d.feeds
    }
}
