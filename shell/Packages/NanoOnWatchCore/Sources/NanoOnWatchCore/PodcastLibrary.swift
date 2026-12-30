import Foundation

// The Podcasts app's data: search (Apple's public iTunes Search API), subscriptions,
// episode state and refresh rules. Network and files stay in the app; everything
// here is pure and tested (PodcastTests.swift).

// MARK: - iTunes Search API

/// One search hit (`wrapperType` "track", `kind` "podcast").
public struct PodcastSearchResult: Codable, Equatable, Identifiable, Sendable {
    public var id: Int
    public var title: String
    public var author: String
    public var feedURL: URL
    public var artworkURL: URL?
    public var genre: String?
    public var episodeCount: Int?
}

/// https://performance-partners.apple.com/search-api : `GET itunes.apple.com/search`
/// with `media=podcast&entity=podcast`; no key; Apple states about 20 calls a minute.
/// Requests carry only the search words and the storefront country: no device or
/// account data, and a generic User-Agent.
public enum ITunesPodcastSearch {
    #if CLIO_STORE
    public static let userAgent = "ClioPod/1.0"
    #else
    public static let userAgent = "NanoOnWatch/1.0"
    #endif
    public static let callsPerMinute = 20
    public static let defaultLimit = 25

    public static func request(term: String, country: String?, limit: Int = defaultLimit) -> URLRequest? {
        let t = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        var c = URLComponents(string: "https://itunes.apple.com/search")!
        var q = [URLQueryItem(name: "term", value: t), URLQueryItem(name: "media", value: "podcast"),
                 URLQueryItem(name: "entity", value: "podcast"), URLQueryItem(name: "limit", value: String(min(200, max(1, limit))))]
        if let country, country.count == 2, country.allSatisfy(\.isLetter) {
            q.append(URLQueryItem(name: "country", value: country.lowercased()))
        }
        c.queryItems = q
        return make(c.url!)
    }

    /// `lookup?id=` for a podcast found by its Apple Podcasts ID (e.g. from a shared link).
    public static func lookup(id: Int) -> URLRequest {
        make(URL(string: "https://itunes.apple.com/lookup?id=\(id)&entity=podcast")!)
    }

    static func make(_ url: URL) -> URLRequest {
        var r = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        r.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        r.httpShouldHandleCookies = false
        return r
    }

    /// Results without a feed URL (Apple-only shows) cannot be subscribed and are dropped.
    public static func parse(_ data: Data) throws -> [PodcastSearchResult] {
        struct Response: Decodable {
            struct Item: Decodable {
                var collectionId: Int?
                var trackId: Int?
                var collectionName: String?
                var trackName: String?
                var artistName: String?
                var feedUrl: String?
                var artworkUrl600: String?
                var artworkUrl100: String?
                var primaryGenreName: String?
                var trackCount: Int?
            }
            var results: [Item]
        }
        return try JSONDecoder().decode(Response.self, from: data).results.compactMap { i in
            guard let id = i.collectionId ?? i.trackId, let raw = i.feedUrl,
                  let feed = PodcastFeedParser.Delegate.url(raw) else { return nil }
            return PodcastSearchResult(id: id, title: i.collectionName ?? i.trackName ?? "", author: i.artistName ?? "",
                                       feedURL: feed, artworkURL: (i.artworkUrl600 ?? i.artworkUrl100).flatMap(URL.init(string:)),
                                       genre: i.primaryGenreName, episodeCount: i.trackCount)
        }
    }
}

/// Sliding one-minute window under Apple's published limit.
public struct RequestThrottle: Equatable, Sendable {
    public let limit: Int
    public let window: TimeInterval
    private var sent: [TimeInterval] = []

    public init(limit: Int = ITunesPodcastSearch.callsPerMinute, window: TimeInterval = 60) {
        self.limit = limit
        self.window = window
    }

    /// Seconds to wait before the next call may go out (0 = now). Records the call when 0.
    public mutating func admit(at now: TimeInterval) -> TimeInterval {
        sent.removeAll { now - $0 >= window }
        if sent.count < limit {
            sent.append(now)
            return 0
        }
        return window - (now - sent[0])
    }
}

// MARK: - Episode state

/// The blue dot (0x0dad0cc1 "Unplayed item") is `unplayed`; the firmware has no
/// other mark in the list (user guide p.20).
public enum EpisodeState: Codable, Equatable, Sendable {
    case unplayed
    case inProgress(TimeInterval)
    case played

    public var isUnplayed: Bool { self == .unplayed }
    public var resumePosition: TimeInterval {
        if case let .inProgress(t) = self { t } else { 0 }
    }
}

public enum EpisodeProgress {
    /// Inferred: the nano's thresholds are not documented. Within the last 30 s, or
    /// past 98 %, the episode is played; a stop in the first 5 s keeps it unplayed.
    public static let playedTail: TimeInterval = 30
    public static let playedShare = 0.98
    public static let startedAfter: TimeInterval = 5

    public static func state(position: TimeInterval, duration: TimeInterval?, previous: EpisodeState) -> EpisodeState {
        guard position.isFinite, position >= 0 else { return previous }
        if let d = duration, d > 0, d.isFinite, position >= min(d - playedTail, d * playedShare) { return .played }
        if position < startedAfter { return previous == .played ? .played : previous == .unplayed ? .unplayed : .inProgress(position) }
        return .inProgress(position)
    }
}

// MARK: - Subscriptions

public struct PodcastSubscription: Codable, Equatable, Identifiable, Sendable {
    /// The feed URL as subscribed (moves with `itunes:new-feed-url`).
    public var id: String { feedURL.absoluteString }
    public var feedURL: URL
    public var title: String
    public var author: String
    public var artworkURL: URL?
    /// Oldest first.
    public var episodes: [PodcastEpisode]
    public var states: [String: EpisodeState]
    public var refresh: FeedRefreshState

    public init(feedURL: URL, title: String, author: String = "", artworkURL: URL? = nil,
                episodes: [PodcastEpisode] = [], states: [String: EpisodeState] = [:], refresh: FeedRefreshState = .init()) {
        self.feedURL = feedURL
        self.title = title
        self.author = author
        self.artworkURL = artworkURL
        self.episodes = episodes
        self.states = states
        self.refresh = refresh
    }

    public func state(of episodeID: String) -> EpisodeState { states[episodeID] ?? .unplayed }

    /// An audiobook the listener imported: its "feed" is not on the web.
    public var isBook: Bool { feedURL.scheme == Self.bookScheme }
    static let bookScheme = "cliobook"
    public static func bookURL(_ id: String) -> URL { URL(string: "\(bookScheme)://\(id)")! }

    /// Show row blue dot: 0x0dad0cc0 "Contains unplayed items".
    public var hasUnplayed: Bool { episodes.contains { state(of: $0.id).isUnplayed } }

    /// Takes a fresh copy of the feed. States are kept by episode ID; episodes that
    /// left the feed are dropped with their state (the nano lists what iTunes synced).
    /// Returns the IDs that are new since the last refresh.
    @discardableResult
    public mutating func apply(_ feed: PodcastFeed) -> [String] {
        let known = Set(episodes.map(\.id))
        if !feed.title.isEmpty { title = feed.title }
        if !feed.author.isEmpty { author = feed.author }
        if let a = feed.imageURL { artworkURL = a }
        if let moved = feed.newFeedURL, moved != feedURL { feedURL = moved }
        // A feed may repeat a guid: keep the first.
        var seen: Set<String> = []
        episodes = feed.episodes.filter { seen.insert($0.id).inserted }
        states = states.filter { seen.contains($0.key) }
        return episodes.map(\.id).filter { !known.contains($0) }
    }
}

public struct PodcastLibrary: Codable, Equatable, Sendable {
    public private(set) var subscriptions: [PodcastSubscription] = []

    public init(subscriptions: [PodcastSubscription] = []) { self.subscriptions = subscriptions }

    /// The Podcasts list: by title, as the nano sorts lists.
    public var sorted: [PodcastSubscription] {
        subscriptions.filter { !$0.isBook }.sorted { LibrarySort.precedes($0.title, $1.title) }
    }

    /// The imported audiobooks, by title.
    public var books: [PodcastSubscription] {
        subscriptions.filter(\.isBook).sorted { LibrarySort.precedes($0.title, $1.title) }
    }

    /// Adds a book, or its new parts to the book that is there, in part order.
    public mutating func add(book: PodcastSubscription) {
        guard let i = subscriptions.firstIndex(where: { $0.id == book.id }) else {
            subscriptions.append(book)
            return
        }
        for part in book.episodes where !subscriptions[i].episodes.contains(where: { $0.id == part.id }) {
            subscriptions[i].episodes.append(part)
        }
        subscriptions[i].episodes.sort {
            let (a, b) = (($0.season ?? 1, $0.episodeNumber ?? .max), ($1.season ?? 1, $1.episodeNumber ?? .max))
            return a == b ? $0.title.localizedStandardCompare($1.title) == .orderedAscending : a < b
        }
        if subscriptions[i].artworkURL == nil { subscriptions[i].artworkURL = book.artworkURL }
    }

    public var isEmpty: Bool { subscriptions.isEmpty }

    public func subscription(_ id: String) -> PodcastSubscription? { subscriptions.first { $0.id == id } }

    public func contains(feedURL: URL) -> Bool { subscriptions.contains { Self.same($0.feedURL, feedURL) } }

    /// http and https, a trailing slash and the host's case do not make a new feed.
    public static func same(_ a: URL, _ b: URL) -> Bool { normalised(a) == normalised(b) }

    static func normalised(_ u: URL) -> String {
        var s = u.absoluteString
        if let r = s.range(of: "://") { s = String(s[r.upperBound...]) }
        if let slash = s.firstIndex(of: "/") {
            s = s[..<slash].lowercased() + s[slash...]
        } else {
            s = s.lowercased()
        }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    /// False when already subscribed.
    @discardableResult
    public mutating func subscribe(_ s: PodcastSubscription) -> Bool {
        guard !contains(feedURL: s.feedURL) else { return false }
        subscriptions.append(s)
        return true
    }

    public mutating func unsubscribe(_ id: String) { subscriptions.removeAll { $0.id == id } }

    public mutating func update(_ id: String, _ change: (inout PodcastSubscription) -> Void) {
        guard let i = subscriptions.firstIndex(where: { $0.id == id }) else { return }
        change(&subscriptions[i])
    }

    public mutating func setState(_ state: EpisodeState, episode: String, in id: String) {
        update(id) { $0.states[episode] = state == .unplayed ? nil : state }
    }

    /// From an OPML import: feeds not yet subscribed, as empty subscriptions waiting for
    /// their first refresh.
    public mutating func add(_ feeds: [OPMLFeed]) -> [PodcastSubscription] {
        var added: [PodcastSubscription] = []
        for f in feeds where !contains(feedURL: f.feedURL) {
            let s = PodcastSubscription(feedURL: f.feedURL, title: f.title)
            subscriptions.append(s)
            added.append(s)
        }
        return added
    }

    /// What plays after `episode` ends (p.19: the next unplayed or partly played item
    /// starts): the next such episode in release order, nil at the end. With repeat
    /// all (`wrapping`), a show that ends starts over at its first unplayed or partly
    /// played episode, else at its first episode.
    public func next(after episode: String, in id: String, wrapping: Bool = false) -> PodcastEpisode? {
        guard let s = subscription(id), let i = s.episodes.firstIndex(where: { $0.id == episode }) else { return nil }
        if let next = s.episodes[(i + 1)...].first(where: { s.state(of: $0.id) != .played }) { return next }
        guard wrapping else { return nil }
        return s.episodes.first { s.state(of: $0.id) != .played } ?? s.episodes.first
    }
}

// MARK: - Refresh

/// Conditional GET and back-off for one feed.
public struct FeedRefreshState: Codable, Equatable, Sendable {
    public var lastAttempt: Date?
    public var lastSuccess: Date?
    public var etag: String?
    public var lastModified: String?
    public var failures: Int = 0

    public init() {}
}

/// When feeds are fetched. Inferred rules (the nano refreshed in iTunes on sync):
/// on opening Podcasts and on pull, a feed is fetched if its last success is older
/// than `staleAfter`; a failing feed backs off 15 min, 30 min, 1 h … up to a day;
/// a manual refresh ignores staleness but not back-off from the last 60 s.
public enum FeedRefreshPolicy {
    public static let staleAfter: TimeInterval = 60 * 60
    public static let baseBackoff: TimeInterval = 15 * 60
    public static let maxBackoff: TimeInterval = 24 * 60 * 60
    public static let manualMinimumGap: TimeInterval = 60
    public static let maxConcurrent = 4

    public static func backoff(failures: Int) -> TimeInterval {
        guard failures > 0 else { return 0 }
        return min(maxBackoff, baseBackoff * pow(2, Double(min(failures - 1, 16))))
    }

    public static func isDue(_ s: FeedRefreshState, now: Date, manual: Bool) -> Bool {
        if let a = s.lastAttempt {
            let since = now.timeIntervalSince(a)
            if since < 0 { return true } // clock went back
            if manual { return since >= manualMinimumGap }
            if s.failures > 0, since < backoff(failures: s.failures) { return false }
        }
        guard let ok = s.lastSuccess else { return true }
        return manual || now.timeIntervalSince(ok) >= staleAfter || now < ok
    }

    /// Request headers for a conditional GET.
    public static func headers(_ s: FeedRefreshState) -> [String: String] {
        var h = ["User-Agent": ITunesPodcastSearch.userAgent]
        if let e = s.etag { h["If-None-Match"] = e }
        if let m = s.lastModified { h["If-Modified-Since"] = m }
        return h
    }

    public enum Outcome: Equatable, Sendable {
        case updated(etag: String?, lastModified: String?)
        case notModified
        case failed
    }

    public static func record(_ outcome: Outcome, into s: inout FeedRefreshState, at now: Date) {
        s.lastAttempt = now
        switch outcome {
        case let .updated(etag, lm):
            s.lastSuccess = now
            s.failures = 0
            s.etag = etag
            s.lastModified = lm
        case .notModified:
            s.lastSuccess = now
            s.failures = 0
        case .failed:
            s.failures += 1
        }
    }
}

// MARK: - Now Playing

/// The podcast Now Playing speed button (`n7_1298` 1X, `n7_1299` 2X, `n7_1300` ½X;
/// 0x0dad0cf5–0cf7; user guide p.21). The firmware cycle follows the bitmap order
/// (inferred): 1X → 2X → ½X.
///
/// USER-REQUESTED EXTENSION, NOT FIRMWARE: 1.25X and 1.5X, as in current podcast apps,
/// slot in between 1X and 2X (1X → 1.25X → 1.5X → 2X → ½X). They have no bitmap or
/// SilverDB string; the app draws them in the 2X button's style.
public enum PodcastSpeed: Double, Codable, CaseIterable, Sendable {
    case normal = 1, oneAndQuarter = 1.25, oneAndHalf = 1.5, double = 2, half = 0.5

    public var next: PodcastSpeed {
        switch self {
        case .normal: .oneAndQuarter
        case .oneAndQuarter: .oneAndHalf
        case .oneAndHalf: .double
        case .double: .half
        case .half: .normal
        }
    }

    /// False for the user-requested speeds.
    public var isFirmware: Bool { iconIndex != nil }

    /// The firmware bitmap; nil for 1.25X and 1.5X.
    public var iconIndex: Int? {
        switch self {
        case .normal: 1298
        case .double: 1299
        case .half: 1300
        case .oneAndQuarter, .oneAndHalf: nil
        }
    }

    /// The label drawn on a speed without a bitmap ("1.25X", "1.5X"), as the
    /// firmware writes "1X"/"2X".
    public var label: String {
        switch self {
        case .normal: "1X"
        case .oneAndQuarter: "1.25X"
        case .oneAndHalf: "1.5X"
        case .double: "2X"
        case .half: "½X"
        }
    }

    /// SilverDB accessibility string; nil for the user-requested speeds.
    public var accessibilityKey: UInt32? {
        switch self {
        case .normal: 0x0dad_0cf5
        case .double: 0x0dad_0cf6
        case .half: 0x0dad_0cf7
        case .oneAndQuarter, .oneAndHalf: nil
        }
    }

    /// A saved speed (UserDefaults stores the rate); anything else is 1X.
    public init(stored rate: Double?) {
        self = rate.flatMap { r in PodcastSpeed.allCases.first { $0.rawValue == r } } ?? .normal
    }
}

public enum PodcastTransport {
    /// `n7_1301`, 0x0dad0cf4 "30-second rewind".
    public static let rewindSeconds: TimeInterval = 30

    public static func rewind(from t: TimeInterval) -> TimeInterval { max(0, t - rewindSeconds) }

    /// The chapter `t` is in (chapters sorted by start).
    public static func chapterIndex(at t: TimeInterval, in chapters: [PodcastChapter]) -> Int? {
        chapters.lastIndex { $0.start <= t }
    }
}
