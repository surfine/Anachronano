import Foundation

// iPhone → watch: the chosen account's Apple Music library, as a light catalog
// (names and IDs only) for the nano's browse-only Apple Music items.
//
// It travels on its own versioned key, `nano.catalog`, never inside a
// `SyncMessage` or `TransferItem`. An older watch app therefore sees a dictionary
// without `nano.sync` / `nano.transfer` and ignores it (`notASyncPayload`), and an
// older iPhone app simply never sends one: the watch then keeps reading its own
// MusicKit library as before.
//
// Channel: the application context (latest wins) when the compressed payload fits
// `InventoryDelivery.contextLimit`, otherwise `transferFile` with the same key in
// the metadata.

public struct AppleMusicCatalog: Codable, Equatable, Sendable {
    public static let version = 1
    #if CLIO_STORE
    public static let key = "clio.catalog"
    #else
    public static let key = "nano.catalog"
    #endif
    /// Most songs carried; the watch's own MusicKit browser reads the same number.
    public static let songLimit = 3000

    public struct Song: Codable, Equatable, Sendable {
        public var id: String
        public var title: String
        public var artist: String
        public var album: String
        /// Seconds.
        public var duration: Double
        /// Grouping fields: genres and composers get their own lists on the watch.
        public var genre: String?
        public var composer: String?
        public var trackNumber: Int?
        public var discNumber: Int?

        public init(id: String, title: String, artist: String, album: String, duration: Double,
                    genre: String? = nil, composer: String? = nil,
                    trackNumber: Int? = nil, discNumber: Int? = nil) {
            self.id = id
            self.title = title
            self.artist = artist
            self.album = album
            self.duration = duration
            self.genre = genre
            self.composer = composer
            self.trackNumber = trackNumber
            self.discNumber = discNumber
        }

        enum CodingKeys: String, CodingKey {
            case id, title = "t", artist = "a", album = "l", duration = "d"
            case genre = "g", composer = "c", trackNumber = "n", discNumber = "dn"
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            title = try c.decode(String.self, forKey: .title)
            artist = try c.decode(String.self, forKey: .artist)
            album = try c.decode(String.self, forKey: .album)
            duration = try c.decode(Double.self, forKey: .duration)
            genre = try c.decodeIfPresent(String.self, forKey: .genre)
            composer = try c.decodeIfPresent(String.self, forKey: .composer)
            trackNumber = try c.decodeIfPresent(Int.self, forKey: .trackNumber)
            discNumber = try c.decodeIfPresent(Int.self, forKey: .discNumber)
        }
    }

    public struct Playlist: Codable, Equatable, Sendable {
        public var id: String
        public var name: String
        public var songIDs: [String]

        public init(id: String, name: String, songIDs: [String]) {
            self.id = id
            self.name = name
            self.songIDs = songIDs
        }

        enum CodingKeys: String, CodingKey {
            case id, name = "n", songIDs = "s"
        }
    }

    public var account: MusicAccountKind
    public var songs: [Song]
    public var playlists: [Playlist]
    /// The library had more songs than `songLimit`.
    public var truncated: Bool
    public var generatedAt: Date

    public init(account: MusicAccountKind, songs: [Song], playlists: [Playlist], truncated: Bool = false,
                generatedAt: Date = Date()) {
        self.account = account
        self.songs = songs
        self.playlists = playlists
        self.truncated = truncated
        self.generatedAt = generatedAt
    }

    /// Build from what the iPhone read. Songs in playlists come first so every
    /// playlist the watch shows has its songs; the rest of the library fills up to
    /// `limit`. Duplicate IDs are dropped; playlist entries outside the catalog are
    /// dropped too (the watch could not show them).
    public static func make(account: MusicAccountKind, library: [MusicEntry],
                            playlists: [(playlist: MusicEntry, songs: [MusicEntry])],
                            limit: Int = songLimit, now: Date = Date()) -> AppleMusicCatalog {
        var seen = Set<String>()
        var songs: [Song] = []
        var truncated = false
        func add(_ e: MusicEntry) {
            guard e.kind == .song, !seen.contains(e.id) else { return }
            guard songs.count < max(0, limit) else { truncated = true; return }
            seen.insert(e.id)
            songs.append(Song(id: e.id, title: e.title, artist: e.artist, album: e.album,
                              duration: Double(e.durationMs ?? 0) / 1000,
                              genre: e.genre, composer: e.composer,
                              trackNumber: e.trackNumber, discNumber: e.discNumber))
        }
        for p in playlists { p.songs.forEach(add) }
        library.forEach(add)
        let lists = playlists.map { p in
            Playlist(id: p.playlist.id, name: p.playlist.title, songIDs: p.songs.map(\.id).filter(seen.contains))
        }
        return AppleMusicCatalog(account: account, songs: songs, playlists: lists, truncated: truncated, generatedAt: now)
    }

    /// The watch's browse-only Apple Music library. IDs get the `am-` prefix the
    /// watch's MusicKit browser uses, so both sources look the same in the lists.
    public func musicLibrary() -> MusicLibrary {
        let tracks = songs.map {
            MusicTrack(id: "am-\($0.id)", title: $0.title, artist: $0.artist, album: $0.album,
                       genre: $0.genre ?? "", composer: $0.composer ?? "",
                       duration: $0.duration,
                       trackNumber: $0.trackNumber ?? 0, discNumber: $0.discNumber ?? 0,
                       source: .appleMusic)
        }
        let lists = playlists.map {
            LibraryPlaylist(id: "am-pl-\($0.id)", name: $0.name, trackIDs: $0.songIDs.map { "am-\($0)" },
                            source: .appleMusic, entriesLoaded: true)
        }
        return MusicLibrary(tracks: tracks, playlists: lists)
    }

    // MARK: Wire format

    struct Envelope: Codable {
        var v: Int
        var catalog: AppleMusicCatalog
    }

    public enum DecodeError: Error, Equatable {
        case notACatalogPayload
        case unsupportedVersion(Int)
        case malformed
    }

    /// LZFSE-compressed JSON of `{v, catalog}`.
    public func payload() throws -> Data {
        let json = try JSONEncoder().encode(Envelope(v: Self.version, catalog: self))
        return try (json as NSData).compressed(using: .lzfse) as Data
    }

    /// The dictionary for the application context or the file metadata.
    public func dictionary() throws -> [String: Any] {
        [Self.key: try payload()]
    }

    public static func decode(payload: Data) throws -> AppleMusicCatalog {
        guard let json = try? (payload as NSData).decompressed(using: .lzfse) as Data else { throw DecodeError.malformed }
        struct Version: Decodable { var v: Int }
        guard let version = try? JSONDecoder().decode(Version.self, from: json) else { throw DecodeError.malformed }
        guard version.v <= Self.version else { throw DecodeError.unsupportedVersion(version.v) }
        guard let env = try? JSONDecoder().decode(Envelope.self, from: json) else { throw DecodeError.malformed }
        return env.catalog
    }

    public init(dictionary: [String: Any]?) throws {
        guard let data = dictionary?[Self.key] as? Data else { throw DecodeError.notACatalogPayload }
        self = try Self.decode(payload: data)
    }

    /// Whether an arriving catalog should replace the one shown. WatchConnectivity
    /// hands the last application context over again at every activation, so an
    /// older context must not undo a newer catalog that came as a file.
    public static func shouldReplace(current: Date?, with incoming: AppleMusicCatalog) -> Bool {
        guard let current else { return true }
        return incoming.generatedAt > current
    }

    /// Context when it fits, else a file.
    public static func delivery(payloadBytes: Int) -> InventoryDelivery {
        InventoryDelivery.choose(encodedBytes: payloadBytes)
    }
}

/// Which Apple Music library the watch shows. A catalog from the iPhone is the
/// chosen account's library and wins; without one the watch reads its own
/// MusicKit library (and keeps the 15-second timeout and empty state).
public enum WatchAppleMusicSource: Equatable, Sendable {
    case phoneCatalog(MusicAccountKind)
    case watchMusicKit

    public static func resolve(phoneCatalog: AppleMusicCatalog?) -> WatchAppleMusicSource {
        phoneCatalog.map { .phoneCatalog($0.account) } ?? .watchMusicKit
    }

    /// Whether a MusicKit answer on the watch may replace what is shown.
    public var acceptsWatchMusicKit: Bool { self == .watchMusicKit }
}
