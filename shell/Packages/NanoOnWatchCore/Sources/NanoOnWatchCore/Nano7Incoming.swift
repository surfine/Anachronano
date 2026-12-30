import Foundation

// AirDrop, the share sheet and Files' "Open in iPod" all end in one importer
// (docs/NANO7-PHONE-SKIN.md「AirDrop 與分享：一個入口」). This file decides what each
// incoming item is, which nano app receives it, and which nano screen opens after
// the import. The app does the copying; nothing here touches the disk except
// `IncomingQueue`'s own file helpers.

// MARK: - Kinds

/// What an incoming item becomes inside the nano.
public enum IncomingKind: String, Codable, Sendable, CaseIterable {
    /// Music › Songs (ImportedSongStore).
    case song
    /// An m3u / m3u8 playlist (Music › Playlists, through the inbox importer).
    case playlist
    /// Videos (ImportedVideoStore).
    case video
    /// Photos, in the received album (ReceivedPhotoLibrary).
    case photo
    /// An OPML subscription list from another podcast app.
    case podcastList
    /// An Apple Podcasts, RSS or podcast-scheme link: subscribe in Podcasts.
    case podcastLink
    case unsupported
}

public enum IncomingRouting {
    /// The containers AVFoundation plays and the nano's Videos app lists.
    public static let videoExtensions: Set<String> = ["mp4", "m4v", "mov"]
    /// What ImageIO decodes on iPhone. RAW is left out: the nano showed JPEG-sized photos.
    public static let photoExtensions: Set<String> = ["heic", "heif", "jpg", "jpeg", "png", "gif", "tif", "tiff", "webp"]
    public static let podcastListExtensions: Set<String> = ["opml"]

    public static func kind(ofFileNamed name: String) -> IncomingKind {
        let ext = (name as NSString).pathExtension.lowercased()
        if ImportedSongLibrary.supportedExtensions.contains(ext) { return .song }
        if InboxScanner.playlistExtensions.contains(ext) { return .playlist }
        if videoExtensions.contains(ext) { return .video }
        if photoExtensions.contains(ext) { return .photo }
        if podcastListExtensions.contains(ext) { return .podcastList }
        return .unsupported
    }

    /// A file URL by its name; any other URL is a podcast link or nothing.
    public static func kind(of url: URL) -> IncomingKind {
        if url.isFileURL { return kind(ofFileNamed: url.lastPathComponent) }
        return PodcastLink.parse(url) == nil ? .unsupported : .podcastLink
    }

    /// The files of one delivery (an AirDrop of several items, a shared folder, a
    /// Live Photo package), each with its kind. The motion half of a Live Photo (a
    /// .mov with the same name as a photo in the same delivery) is dropped: the nano
    /// shows stills, and the clip is not a video the user sent.
    public static func plan(_ urls: [URL]) -> IncomingPlan {
        let photoNames = Set(urls.filter { kind(of: $0) == .photo }.map(baseName))
        var items: [IncomingPlan.Item] = []
        var motion: [URL] = []
        var seen = Set<URL>()
        for url in urls where seen.insert(url.standardizedFileURL).inserted {
            let k = kind(of: url)
            if k == .video, url.pathExtension.lowercased() == "mov", photoNames.contains(baseName(url)) {
                motion.append(url)
                continue
            }
            items.append(.init(url: url, kind: k))
        }
        return IncomingPlan(items: items, livePhotoMotion: motion)
    }

    static func baseName(_ url: URL) -> String {
        url.deletingPathExtension().lastPathComponent.lowercased()
    }
}

public struct IncomingPlan: Equatable, Sendable {
    public struct Item: Equatable, Sendable {
        public var url: URL
        public var kind: IncomingKind
        public init(url: URL, kind: IncomingKind) {
            self.url = url
            self.kind = kind
        }
    }

    public var items: [Item]
    /// Live Photo motion files that were left out.
    public var livePhotoMotion: [URL]

    public init(items: [Item], livePhotoMotion: [URL] = []) {
        self.items = items
        self.livePhotoMotion = livePhotoMotion
    }

    public func urls(_ kind: IncomingKind) -> [URL] { items.filter { $0.kind == kind }.map(\.url) }

    /// The kind that decides which nano screen opens: the most items, ties to the one
    /// that came first; nil when nothing importable arrived.
    public var leadingKind: IncomingKind? {
        var counts: [IncomingKind: Int] = [:]
        var order: [IncomingKind] = []
        for i in items where i.kind != .unsupported {
            if counts[i.kind] == nil { order.append(i.kind) }
            counts[i.kind, default: 0] += 1
        }
        return order.max { a, b in
            let ca = counts[a]!, cb = counts[b]!
            return ca != cb ? ca < cb : order.firstIndex(of: a)! > order.firstIndex(of: b)!
        }
    }
}

// MARK: - Deep links

/// The app's own URLs: the widgets' taps and the screen to show after an import.
/// `n7screen://<screen>`; a podcast carries its feed (`?feed=`).
public enum PlayerDeepLink: Equatable, Sendable {
    case home
    /// Music's Now Playing.
    case nowPlaying
    case songs
    case playlists
    case videos
    case photos
    /// Photos › the received album's thumbnails.
    case receivedPhotos
    case podcasts
    /// One podcast's episodes (subscription id = feed URL string).
    case podcast(feedID: String)
    /// Podcasts' Now Playing.
    case podcastNowPlaying
    /// The radio (its root is the radio's Now Playing).
    case radio
    case fitness
    /// Clock › Stopwatch and Clock › Timer: the stopwatch's and timers' Live
    /// Activities open them (使用者要求的擴充).
    case stopwatch
    case timer

    public static let scheme = "n7screen"
    /// ClioPod's widgets name their screens with this one.
    public static let clioScheme = "cliopod"

    public var url: URL {
        var c = URLComponents()
        c.scheme = Self.scheme
        switch self {
        case .home: c.host = "home"
        case .nowPlaying: c.host = "nowplaying"
        case .songs: c.host = "songs"
        case .playlists: c.host = "playlists"
        case .videos: c.host = "videos"
        case .photos: c.host = "photos"
        case .receivedPhotos: c.host = "received-photos"
        case .podcasts: c.host = "podcasts"
        case let .podcast(feedID):
            c.host = "podcast"
            c.queryItems = [URLQueryItem(name: "feed", value: feedID)]
        case .podcastNowPlaying: c.host = "podcast-nowplaying"
        case .radio: c.host = "radio"
        case .fitness: c.host = "fitness"
        case .stopwatch: c.host = "stopwatch"
        case .timer: c.host = "timer"
        }
        return c.url!
    }

    public init?(url: URL) {
        guard let scheme = url.scheme?.lowercased(), scheme == Self.scheme || scheme == Self.clioScheme,
              let c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        switch c.host?.lowercased() {
        case "home"?: self = .home
        case "nowplaying"?: self = .nowPlaying
        case "songs"?, "library"?: self = .songs
        case "playlists"?: self = .playlists
        case "videos"?: self = .videos
        case "photos"?: self = .photos
        case "received-photos"?: self = .receivedPhotos
        case "podcasts"?: self = .podcasts
        case "podcast"?:
            guard let feed = c.queryItems?.first(where: { $0.name == "feed" })?.value, !feed.isEmpty else { return nil }
            self = .podcast(feedID: feed)
        case "podcast-nowplaying"?: self = .podcastNowPlaying
        case "radio"?: self = .radio
        case "fitness"?: self = .fitness
        case "stopwatch"?, "clock"?: self = .stopwatch
        case "timer"?: self = .timer
        default: return nil
        }
    }

    /// The screen that shows what an import added.
    public static func after(importing kind: IncomingKind) -> PlayerDeepLink? {
        switch kind {
        case .song: .songs
        case .playlist: .playlists
        case .video: .videos
        case .photo: .receivedPhotos
        case .podcastList, .podcastLink: .podcasts
        case .unsupported: nil
        }
    }
}

// MARK: - Podcast links

/// A shared link that names a podcast.
public enum PodcastLink: Equatable, Hashable, Sendable {
    /// podcasts.apple.com (or the old itunes.apple.com) show page; `episodeID` is the
    /// `?i=` of an episode link. The feed comes from the iTunes lookup API.
    case apple(showID: Int, episodeID: Int?)
    /// An RSS feed (https, or a feed / pcast / itpc / podcast scheme turned into https).
    case feed(URL)

    private static let feedSchemes: Set<String> = ["feed", "pcast", "itpc", "podcast"]
    private static let appleSchemes: Set<String> = ["podcasts", "itms-podcasts", "itms-podcast", "itmss"]

    public static func parse(_ url: URL) -> PodcastLink? {
        guard let scheme = url.scheme?.lowercased() else { return nil }
        if feedSchemes.contains(scheme) {
            return feedURL(fromSchemeURL: url).map(PodcastLink.feed)
        }
        if appleSchemes.contains(scheme) {
            return apple(url)
        }
        guard scheme == "https" || scheme == "http", let host = url.host?.lowercased() else { return nil }
        if host == "podcasts.apple.com" || host == "itunes.apple.com" {
            return apple(url)
        }
        guard looksLikeFeed(url) else { return nil }
        return .feed(https(url))
    }

    /// Every podcast link in shared text (a share sheet often sends "Title\nURL").
    public static func links(in text: String) -> [PodcastLink] {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return [] }
        var out: [PodcastLink] = []
        let range = NSRange(text.startIndex..., in: text)
        for match in detector.matches(in: text, range: range) {
            if let url = match.url, let link = parse(url), !out.contains(link) { out.append(link) }
        }
        // NSDataDetector does not report custom schemes such as pcast://.
        for word in text.split(whereSeparator: { $0.isWhitespace }) {
            if let url = URL(string: String(word)), let s = url.scheme?.lowercased(), feedSchemes.contains(s) || appleSchemes.contains(s),
               let link = parse(url), !out.contains(link) {
                out.append(link)
            }
        }
        return out
    }

    /// A URL that parses back to this link (what the share extension queues).
    public var url: URL {
        switch self {
        case let .apple(show, episode):
            var c = URLComponents(string: "https://podcasts.apple.com/podcast/id\(show)")!
            if let episode { c.queryItems = [URLQueryItem(name: "i", value: String(episode))] }
            return c.url!
        case let .feed(u):
            return u
        }
    }

    private static func apple(_ url: URL) -> PodcastLink? {
        let parts = url.pathComponents
        guard let show = parts.reversed().lazy.compactMap(showID).first else { return nil }
        let episode = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "i" })?.value.flatMap(Int.init)
        return .apple(showID: show, episodeID: episode)
    }

    /// "id1234567" → 1234567.
    private static func showID(_ component: String) -> Int? {
        guard component.hasPrefix("id"), component.count > 2 else { return nil }
        let digits = component.dropFirst(2)
        guard digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber) else { return nil }
        return Int(digits)
    }

    /// feed://host/path, feed:https://host/path, pcast://host/path → https://host/path.
    private static func feedURL(fromSchemeURL url: URL) -> URL? {
        let raw = url.absoluteString
        guard let colon = raw.firstIndex(of: ":") else { return nil }
        var rest = String(raw[raw.index(after: colon)...])
        if rest.lowercased().hasPrefix("http://") || rest.lowercased().hasPrefix("https://") {
            return URL(string: rest).map(https)
        }
        while rest.hasPrefix("/") { rest.removeFirst() }
        guard !rest.isEmpty, let u = URL(string: "https://" + rest), u.host?.isEmpty == false else { return nil }
        return u
    }

    /// Feed hosts and paths seen in the wild: .rss/.xml, /feed, /rss, feeds.* hosts.
    private static func looksLikeFeed(_ url: URL) -> Bool {
        let host = url.host?.lowercased() ?? ""
        let path = url.path.lowercased()
        let ext = url.pathExtension.lowercased()
        if ["rss", "xml", "atom"].contains(ext) { return true }
        if host.hasPrefix("feeds.") || host.hasPrefix("feed.") || host.hasPrefix("rss.") { return true }
        let parts = Set(url.pathComponents.map { $0.lowercased() })
        return parts.contains("feed") || parts.contains("rss") || parts.contains("podcast.xml") || path.hasSuffix("/feed/podcast")
    }

    /// The app allows only https (ATS); every feed host we know serves both.
    private static func https(_ url: URL) -> URL {
        guard url.scheme?.lowercased() == "http", var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        c.scheme = "https"
        return c.url ?? url
    }
}

extension PodcastSearchResult {
    /// A subscription made from a feed the user shared (no iTunes entry). The id is
    /// derived from the feed URL so the same feed is the same result.
    public static func sharedFeed(_ feedURL: URL, title: String, author: String, artworkURL: URL?) -> PodcastSearchResult {
        var h: UInt32 = 2_166_136_261
        for b in feedURL.absoluteString.utf8 { h = (h ^ UInt32(b)) &* 16_777_619 }
        return PodcastSearchResult(id: Int(h & 0x7fff_ffff), title: title, author: author, feedURL: feedURL,
                                   artworkURL: artworkURL, genre: nil, episodeCount: nil)
    }
}

// MARK: - Received photos

/// One photo received through AirDrop / share / Files, stored as a file in
/// Application Support/ReceivedPhotos (the user's photo library is not written to).
public struct ReceivedPhoto: Codable, Equatable, Identifiable, Sendable {
    /// `received:<sha256>`; never a PhotoKit local identifier.
    public var id: String
    public var fileName: String
    public var pixelWidth: Int
    public var pixelHeight: Int
    /// When it was taken (EXIF), else nil.
    public var created: Date?
    public var added: Date

    public init(sha256: String, fileName: String, pixelWidth: Int, pixelHeight: Int, created: Date?, added: Date) {
        id = ReceivedPhotoLibrary.idPrefix + sha256
        self.fileName = fileName
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.created = created
        self.added = added
    }

    /// In All Photos a received photo sorts by when it was taken, or when it arrived.
    public var ref: PhotoAssetRef {
        PhotoAssetRef(id: id, created: created ?? added, pixelWidth: pixelWidth, pixelHeight: pixelHeight)
    }
}

public struct ReceivedPhotoLibrary: Codable, Equatable, Sendable {
    public static let folderName = "ReceivedPhotos"
    public static let idPrefix = "received:"
    #if CLIO_STORE
    public static let albumID = "clio.received-photos"
    #else
    public static let albumID = "nano7.received-photos"
    #endif

    public private(set) var photos: [ReceivedPhoto]

    public init(photos: [ReceivedPhoto] = []) { self.photos = photos }

    public static func isReceived(_ id: String) -> Bool { id.hasPrefix(idPrefix) }

    public func contains(sha256: String) -> Bool { photo(id: Self.idPrefix + sha256) != nil }

    public func photo(id: String) -> ReceivedPhoto? { photos.first { $0.id == id } }

    /// False when the same bytes are already here.
    @discardableResult
    public mutating func add(_ p: ReceivedPhoto) -> Bool {
        guard photo(id: p.id) == nil else { return false }
        photos.append(p)
        return true
    }

    public mutating func remove(id: String) { photos.removeAll { $0.id == id } }

    /// Keeps only photos whose file still exists.
    public mutating func keep(where exists: (ReceivedPhoto) -> Bool) { photos = photos.filter(exists) }

    /// The album the Photos app lists; nil when empty (empty albums are hidden).
    /// `title` is iOS Photos' own name for imported pictures, in the iPhone's language.
    public func album(title: String) -> PhotoAlbumRef? {
        guard !photos.isEmpty else { return nil }
        let ordered = PhotoMenu.allPhotosOrder(photos.map(\.ref))
        return PhotoAlbumRef(id: Self.albumID, title: title, kind: .user, assetIDs: ordered.map(\.id))
    }
}

// MARK: - Share extension queue

/// What the share extension leaves in the App Group for the app to import the next
/// time it is in front (a share extension cannot open its app). Files are copied
/// next to the queue file; links are kept as URLs.
public struct IncomingQueue: Codable, Equatable, Sendable {
    public enum Entry: Codable, Equatable, Hashable, Sendable {
        /// Path relative to the queue's folder.
        case file(String)
        case link(URL)
    }

    public static let folderName = "Incoming"
    public static let fileName = "queue.json"

    public private(set) var entries: [Entry]

    public init(entries: [Entry] = []) { self.entries = entries }

    public mutating func append(_ e: Entry) {
        if !entries.contains(e) { entries.append(e) }
    }

    public var isEmpty: Bool { entries.isEmpty }

    public func encoded() throws -> Data { try JSONEncoder().encode(self) }

    /// A missing or damaged file reads as empty (nothing to import).
    public static func decoded(_ data: Data?) -> IncomingQueue {
        guard let data, let q = try? JSONDecoder().decode(IncomingQueue.self, from: data) else { return IncomingQueue() }
        return q
    }
}

#if !CLIO_STORE
public typealias Nano7DeepLink = PlayerDeepLink
#endif
