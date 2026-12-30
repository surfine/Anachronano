import Foundation

// Pass (遞): one person hands another a song, a line of lyrics, a station, a
// podcast moment, an album, a playlist or an artist's Mixview. Only a pointer
// travels, never audio: the receiver plays it from their own services. There is
// no server: the payload rides inside the link or the small file the card carries.

public struct PassPayload: Codable, Equatable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case song, album, playlist, artist, station, episode
    }

    public static let version = 1
    public static let noteLimit = 60
    public static let lyricLimit = 160
    public static let textLimit = 200

    public var v: Int
    public var kind: Kind
    /// Catalog ID (song, album, playlist, artist), station directory UUID, or episode GUID.
    public var id: String
    public var title: String
    /// Artist, show, or station frequency.
    public var subtitle: String
    /// Apple Music artwork template (`{w}x{h}`) or a plain image URL.
    public var artwork: String?
    /// Apple Music storefront the IDs come from ("tw", "us").
    public var storefront: String?
    /// Where to start, in seconds (a lyric line, a podcast moment).
    public var start: Double?
    public var lyric: String?
    public var note: String?
    public var sender: String?
    public var sent: Date
    /// Station stream, or episode audio.
    public var stream: String?
    /// Podcast feed URL.
    public var feed: String?

    public init(kind: Kind, id: String, title: String, subtitle: String = "", artwork: String? = nil,
                storefront: String? = nil, start: Double? = nil, lyric: String? = nil, note: String? = nil,
                sender: String? = nil, sent: Date = Date(), stream: String? = nil, feed: String? = nil) {
        v = Self.version
        self.kind = kind
        self.id = id
        self.title = Self.clip(title, Self.textLimit)
        self.subtitle = Self.clip(subtitle, Self.textLimit)
        self.artwork = artwork
        self.storefront = storefront
        self.start = start.map { max(0, $0) }
        self.lyric = lyric.map { Self.clip($0, Self.lyricLimit) }.flatMap { $0.isEmpty ? nil : $0 }
        self.note = note.map { Self.clip($0, Self.noteLimit) }.flatMap { $0.isEmpty ? nil : $0 }
        self.sender = sender.map { Self.clip($0, 40) }.flatMap { $0.isEmpty ? nil : $0 }
        // Whole seconds keep links short and compare equal after a round trip.
        self.sent = Date(timeIntervalSince1970: sent.timeIntervalSince1970.rounded(.down))
        self.stream = stream
        self.feed = feed
    }

    static func clip(_ s: String, _ limit: Int) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.count <= limit ? t : String(t.prefix(limit))
    }

    /// Same thing from the same person: a second pass replaces the first.
    public var key: String { "\(kind.rawValue):\(id):\(sender ?? "")" }

    // MARK: Encoding

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .secondsSince1970
        e.outputFormatting = [.sortedKeys]
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .secondsSince1970
        return d
    }()

    public func encoded() -> String {
        let data = (try? Self.encoder.encode(self)) ?? Data()
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func decode(_ token: String) -> PassPayload? {
        var b64 = token.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard token.count < 8_000, let data = Data(base64Encoded: b64),
              let p = try? decoder.decode(PassPayload.self, from: data),
              p.v <= version, !p.id.isEmpty, !p.title.isEmpty else { return nil }
        return p
    }

    public static func decode(data: Data) -> PassPayload? {
        guard data.count < 16_000, let p = try? decoder.decode(PassPayload.self, from: data),
              p.v <= version, !p.id.isEmpty, !p.title.isEmpty else { return nil }
        return p
    }

    public func fileData() -> Data { (try? Self.encoder.encode(self)) ?? Data() }

    public static let queryName = "cliopass"

    /// `cliopod://pass?cliopass=…`: opens ClioPod and drops the pass into Ice.
    public var appURL: URL {
        var c = URLComponents()
        c.scheme = "cliopod"
        c.host = "pass"
        c.queryItems = [URLQueryItem(name: Self.queryName, value: encoded())]
        return c.url!
    }

    /// Reads a pass from ClioPod's own link, or from any link that carries the
    /// `cliopass` query item (the web fallback a Messages card uses).
    public static func from(url: URL) -> PassPayload? {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let token = items.first(where: { $0.name == queryName })?.value else { return nil }
        return decode(token)
    }

    /// Where someone without ClioPod lands: Apple Music for catalog items, the
    /// stream or episode audio for the rest.
    public var webURL: URL? {
        switch kind {
        case .song, .album, .playlist, .artist:
            guard id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }) else { return nil }
            let path = kind == .song ? "song" : kind.rawValue
            return URL(string: "https://music.apple.com/\(storefront ?? "us")/\(path)/\(id)")
        case .station, .episode:
            guard let stream, let url = URL(string: stream), url.scheme == "https" || url.scheme == "http" else { return nil }
            return url
        }
    }

    /// The web link with the pass attached, for a Messages card: Apple Music
    /// ignores the extra query item, ClioPod's Messages extension reads it.
    public var webURLCarryingPass: URL? {
        guard let web = webURL, var c = URLComponents(url: web, resolvingAgainstBaseURL: false) else { return nil }
        c.queryItems = (c.queryItems ?? []) + [URLQueryItem(name: Self.queryName, value: encoded())]
        return c.url
    }
}

/// Passes you were handed and have not kept. Each one melts seven days after it
/// arrived; keeping it moves it out of here (into Quickplay).
public struct IceBox: Codable, Equatable, Sendable {
    /// WatchConnectivity key of the iPhone's Ice, sent whole to the watch.
    public static let syncKey = "clio.ice"

    public func payload() -> Data? {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .secondsSince1970
        return try? e.encode(self)
    }

    public static func decode(payload: Data) -> IceBox? {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .secondsSince1970
        return try? d.decode(IceBox.self, from: payload)
    }

    public struct Ice: Codable, Equatable, Identifiable, Sendable {
        public var pass: PassPayload
        public var received: Date
        public var id: String { pass.key }

        public func melts(at life: TimeInterval = IceBox.lifetime) -> Date { received.addingTimeInterval(life) }

        /// 1 when it just arrived, 0 when it melts.
        public func remaining(now: Date, life: TimeInterval = IceBox.lifetime) -> Double {
            max(0, min(1, melts(at: life).timeIntervalSince(now) / life))
        }

        /// Whole days left, rounded up (1 on the last day).
        public func daysLeft(now: Date, life: TimeInterval = IceBox.lifetime) -> Int {
            max(0, Int((melts(at: life).timeIntervalSince(now) / 86_400).rounded(.up)))
        }
    }

    public static let lifetime: TimeInterval = 7 * 86_400
    public static let limit = 30

    public private(set) var items: [Ice] = []

    public init() {}

    /// Newest first. Handing the same thing again refreshes it.
    @discardableResult
    public mutating func receive(_ pass: PassPayload, at now: Date = Date()) -> Ice {
        items.removeAll { $0.id == pass.key }
        let ice = Ice(pass: pass, received: now)
        items.insert(ice, at: 0)
        if items.count > Self.limit { items.removeLast(items.count - Self.limit) }
        return ice
    }

    /// Drops what has melted. True when anything changed.
    @discardableResult
    public mutating func melt(now: Date = Date()) -> Bool {
        let before = items.count
        items.removeAll { $0.melts() <= now }
        return items.count != before
    }

    public mutating func remove(_ id: String) {
        items.removeAll { $0.id == id }
    }

    public func live(now: Date = Date()) -> [Ice] { items.filter { $0.melts() > now } }
}
