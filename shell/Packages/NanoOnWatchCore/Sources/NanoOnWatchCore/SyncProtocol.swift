import Foundation

// The iPhone ↔ watch sync protocol. Both apps link this file, so there is one
// definition of every message. Everything here is plain Codable data; the
// WatchConnectivity adapters in the two apps only move it.
//
// Channels (docs/NANO6-WATCH-REAL-DATA.md, "同步協定"):
// - commands (`SyncMessage`) go through `transferUserInfo`: queued, in order,
//   delivered even if the other app is not running;
// - the watch's inventory is "latest wins", so it goes through the application
//   context (or a file when it is too large, see `InventoryDelivery`);
// - audio, artwork, photos and voice memos go through `transferFile`, with a
//   `TransferItem` in the metadata dictionary.

public enum SyncProtocol {
    /// Bumped when a message changes shape. A newer message is refused, not guessed at.
    public static let version = 1
    /// Key of the JSON payload in a userInfo / message / context dictionary.
    #if CLIO_STORE
    public static let messageKey = "clio.sync"
    #else
    public static let messageKey = "nano.sync"
    #endif
    /// Key of the JSON payload in a `transferFile` metadata dictionary.
    #if CLIO_STORE
    public static let transferKey = "clio.transfer"
    #else
    public static let transferKey = "nano.transfer"
    #endif
    /// Largest number of IDs or records in one command; bigger lists are split.
    public static let maxBatch = 200
    /// Byte budget for one command of track details. WatchConnectivity refuses a
    /// `sendMessage` payload over about 64 KB; lyrics make track details large.
    public static let maxMessageBytes = 48 * 1024
}

public enum SyncDecodeError: Error, Equatable, Sendable {
    /// The dictionary carries no sync payload (some other sender's dictionary).
    case notASyncPayload
    /// The other app speaks a newer protocol: it must be updated first.
    case unsupportedVersion(Int)
    case malformed
}

// MARK: - What the iPhone has

/// Why a track on the iPhone can or cannot be copied to the watch.
public enum TrackAvailability: String, Codable, Hashable, Sendable {
    /// A local, DRM-free file (`MPMediaItem.assetURL` is set).
    case transferable
    /// An Apple Music (DRM) item: `assetURL` is nil and the file cannot be read.
    case protected
    /// In the library but not downloaded to the iPhone.
    case notDownloaded
}

public struct PhoneTrack: Identifiable, Codable, Equatable, Sendable {
    public var metadata: TrackMetadata
    public var availability: TrackAvailability
    /// Size of the exported file, or an estimate from the duration before export.
    public var estimatedBytes: Int64
    public var hasArtwork: Bool
    public var id: String { metadata.id }

    public init(metadata: TrackMetadata, availability: TrackAvailability, estimatedBytes: Int64, hasArtwork: Bool) {
        self.metadata = metadata
        self.availability = availability
        self.estimatedBytes = estimatedBytes
        self.hasArtwork = hasArtwork
    }

    /// 256 kbit/s AAC, the iTunes Store bit rate, plus 4 KB of container.
    public static func estimatedBytes(duration: TimeInterval) -> Int64 {
        Int64(max(0, duration) * 256_000 / 8) + 4096
    }

    /// The name the artist lists group under: the album artist when there is one.
    public var artistKey: String {
        let a = metadata.albumArtist.trimmingCharacters(in: .whitespaces)
        return a.isEmpty ? metadata.artist.trimmingCharacters(in: .whitespaces) : a
    }

    /// Albums are told apart by their artist too (two "Greatest Hits" are two albums).
    public var albumKey: String { Self.albumKey(artist: artistKey, album: metadata.album) }

    public static func albumKey(artist: String, album: String) -> String {
        "\(artist)\u{1F}\(album.trimmingCharacters(in: .whitespaces))"
    }

    public var genreKey: String { metadata.genre.trimmingCharacters(in: .whitespaces) }
}

/// The iPhone's music library as the sync sees it.
public struct PhoneLibrary: Codable, Equatable, Sendable {
    public var tracks: [PhoneTrack]
    public var playlists: [PlaylistMetadata]

    public init(tracks: [PhoneTrack] = [], playlists: [PlaylistMetadata] = []) {
        self.tracks = tracks
        self.playlists = playlists
    }

    public func track(id: String) -> PhoneTrack? { byID[id] }

    var byID: [String: PhoneTrack] {
        Dictionary(tracks.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    }

    public var artists: [String] { Self.distinct(tracks.map(\.artistKey)) }
    public var genres: [String] { Self.distinct(tracks.map(\.genreKey)) }
    /// (key, album title, artist) for each album.
    public var albums: [(key: String, title: String, artist: String)] {
        var seen = Set<String>()
        var out: [(String, String, String)] = []
        for t in tracks where !t.metadata.album.trimmingCharacters(in: .whitespaces).isEmpty {
            if seen.insert(t.albumKey).inserted {
                out.append((t.albumKey, t.metadata.album, t.artistKey))
            }
        }
        return out.sorted { LibrarySort.precedes($0.1, $1.1) }.map { (key: $0.0, title: $0.1, artist: $0.2) }
    }

    static func distinct(_ names: [String]) -> [String] {
        Array(Set(names.filter { !$0.isEmpty })).sorted { LibrarySort.precedes($0, $1) }
    }
}

// MARK: - Settings (iTunes' "Sync Music" vs "Manually manage music")

/// The two ways iTunes fills an iPod, mutually exclusive (user guide ch. 4).
public enum MusicSyncMode: String, Codable, CaseIterable, Sendable {
    case automatic
    case manual
}

/// What automatic sync copies: the entire library, or the chosen playlists,
/// artists, albums and genres.
public struct MusicSelection: Codable, Equatable, Sendable {
    public var entireLibrary: Bool
    public var playlists: Set<String>
    public var artists: Set<String>
    /// `PhoneTrack.albumKey` values.
    public var albums: Set<String>
    public var genres: Set<String>

    public init(entireLibrary: Bool = true, playlists: Set<String> = [], artists: Set<String> = [],
                albums: Set<String> = [], genres: Set<String> = []) {
        self.entireLibrary = entireLibrary
        self.playlists = playlists
        self.artists = artists
        self.albums = albums
        self.genres = genres
    }

    public var isEmpty: Bool {
        !entireLibrary && playlists.isEmpty && artists.isEmpty && albums.isEmpty && genres.isEmpty
    }
}

public struct MusicSyncSettings: Codable, Equatable, Sendable {
    public var mode: MusicSyncMode
    public var selection: MusicSelection
    /// Manual mode: the tracks the user put on the watch.
    public var manualTrackIDs: Set<String>

    public init(mode: MusicSyncMode = .automatic, selection: MusicSelection = MusicSelection(),
                manualTrackIDs: Set<String> = []) {
        self.mode = mode
        self.selection = selection
        self.manualTrackIDs = manualTrackIDs
    }

    /// Switch modes the way iTunes does. Going to manual starts from what is on the
    /// watch now, so nothing is removed by the switch itself; going to automatic
    /// keeps the selection (the next sync makes the watch match it, which the
    /// iPhone app asks the user to confirm).
    public func switching(to mode: MusicSyncMode, inventory: WatchInventory?) -> MusicSyncSettings {
        var s = self
        guard mode != self.mode else { return s }
        s.mode = mode
        if mode == .manual {
            s.manualTrackIDs = Set(inventory?.tracks.keys.map { $0 } ?? [])
        }
        return s
    }
}

// MARK: - Photos

public struct PhotoMetadata: Identifiable, Codable, Hashable, Sendable {
    /// The iPhone's PhotoKit local identifier.
    public var id: String
    public var date: Date
    public var estimatedBytes: Int64

    public init(id: String, date: Date, estimatedBytes: Int64 = PhotoDownscale.estimatedBytes) {
        self.id = id
        self.date = date
        self.estimatedBytes = estimatedBytes
    }
}

public struct PhotoAlbumMetadata: Identifiable, Codable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var photoIDs: [String]

    public init(id: String, name: String, photoIDs: [String]) {
        self.id = id
        self.name = name
        self.photoIDs = photoIDs
    }
}

/// The iPhone's photos the sync can choose from.
public struct PhonePhotoCatalog: Codable, Equatable, Sendable {
    public var photos: [PhotoMetadata]
    public var albums: [PhotoAlbumMetadata]

    public init(photos: [PhotoMetadata] = [], albums: [PhotoAlbumMetadata] = []) {
        self.photos = photos
        self.albums = albums
    }
}

public struct PhotoSyncSettings: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var albumIDs: Set<String>
    /// Photos picked one by one with PhotosPicker (they show in All Photos and Events).
    public var pickedPhotoIDs: [String]

    public init(enabled: Bool = false, albumIDs: Set<String> = [], pickedPhotoIDs: [String] = []) {
        self.enabled = enabled
        self.albumIDs = albumIDs
        self.pickedPhotoIDs = pickedPhotoIDs
    }
}

/// The nano copies an "optimised" version of each photo (user guide ch. 8). The
/// watch draws a photo at most 240 pt wide at 2x, so the long side is capped at
/// 640 pixels; a smaller photo is never enlarged.
public enum PhotoDownscale {
    public static let maxLongSide = 640
    /// A 640x480 JPEG at quality 0.8 is about 60 KB; used before the file exists.
    public static let estimatedBytes: Int64 = 80_000

    public static func targetPixelSize(width: Int, height: Int, maxLongSide: Int = maxLongSide) -> (width: Int, height: Int) {
        guard width > 0, height > 0 else { return (0, 0) }
        let long = max(width, height)
        guard long > maxLongSide else { return (width, height) }
        let scale = Double(maxLongSide) / Double(long)
        let w = max(1, Int((Double(width) * scale).rounded()))
        let h = max(1, Int((Double(height) * scale).rounded()))
        return (min(w, maxLongSide), min(h, maxLongSide))
    }
}

// MARK: - What the watch has

public struct InventoryTrack: Codable, Equatable, Sendable {
    /// `SyncDigest.track` of the descriptive fields last imported.
    public var digest: String
    public var hasArtwork: Bool
    public var bytes: Int64

    public init(digest: String, hasArtwork: Bool, bytes: Int64) {
        self.digest = digest
        self.hasArtwork = hasArtwork
        self.bytes = bytes
    }
}

/// Storage on the watch, measured there (iTunes' capacity bar).
public struct WatchCapacity: Codable, Equatable, Sendable {
    public var totalBytes: Int64
    public var freeBytes: Int64
    public var musicBytes: Int64
    public var photoBytes: Int64
    public var memoBytes: Int64

    public init(totalBytes: Int64, freeBytes: Int64, musicBytes: Int64 = 0, photoBytes: Int64 = 0, memoBytes: Int64 = 0) {
        self.totalBytes = totalBytes
        self.freeBytes = freeBytes
        self.musicBytes = musicBytes
        self.photoBytes = photoBytes
        self.memoBytes = memoBytes
    }

    /// Everything else the volume holds (the system, other apps).
    public var otherBytes: Int64 { max(0, totalBytes - freeBytes - musicBytes - photoBytes - memoBytes) }
}

public struct WatchInventory: Codable, Equatable, Sendable {
    public var protocolVersion: Int
    public var tracks: [String: InventoryTrack]
    /// Playlist ID → `SyncDigest.playlist`.
    public var playlists: [String: String]
    public var photos: Set<String>
    /// Album ID → `SyncDigest.album`.
    public var photoAlbums: [String: String]
    public var memosAwaitingTransfer: Int
    public var capacity: WatchCapacity
    public var generatedAt: Date

    public init(protocolVersion: Int = SyncProtocol.version, tracks: [String: InventoryTrack] = [:],
                playlists: [String: String] = [:], photos: Set<String> = [], photoAlbums: [String: String] = [:],
                memosAwaitingTransfer: Int = 0, capacity: WatchCapacity, generatedAt: Date = Date()) {
        self.protocolVersion = protocolVersion
        self.tracks = tracks
        self.playlists = playlists
        self.photos = photos
        self.photoAlbums = photoAlbums
        self.memosAwaitingTransfer = memosAwaitingTransfer
        self.capacity = capacity
        self.generatedAt = generatedAt
    }

    /// The inventory a watch library describes. The watch app adds capacity it measured.
    public static func describing(library: MusicLibrary, photos: PhotoLibrary, memosAwaiting: Int,
                                  capacity: WatchCapacity, fileBytes: (String) -> Int64 = { _ in 0 },
                                  now: Date = Date()) -> WatchInventory {
        var tracks: [String: InventoryTrack] = [:]
        for t in library.tracks where t.source == .local && t.fileName != nil {
            tracks[t.id] = InventoryTrack(digest: SyncDigest.track(t), hasArtwork: t.artworkFile != nil,
                                          bytes: t.fileName.map(fileBytes) ?? 0)
        }
        var playlists: [String: String] = [:]
        for p in library.playlists where p.source == .local && !WatchPlaylists.isMadeHere(p.id) {
            playlists[p.id] = SyncDigest.playlist(PlaylistMetadata(id: p.id, name: p.name, trackIDs: p.trackIDs))
        }
        var albums: [String: String] = [:]
        for a in photos.albums { albums[a.id] = SyncDigest.album(a) }
        return WatchInventory(tracks: tracks, playlists: playlists, photos: Set(photos.photos.map(\.id)),
                              photoAlbums: albums, memosAwaitingTransfer: memosAwaiting,
                              capacity: capacity, generatedAt: now)
    }
}

/// Stable digests (FNV-1a 64, not Swift's per-process `Hasher`) of what each side
/// describes, so the iPhone can tell an unchanged item from one to update without
/// sending the file again. Track digests cover only descriptive fields: play
/// counts, ratings and "last played" move on the watch and are merged, not compared.
public enum SyncDigest {
    public static func track(_ m: TrackMetadata) -> String {
        fnv([m.title, m.artist, m.albumArtist, m.album, m.genre, m.composer, number(m.duration),
             m.mediaKind.rawValue, "\(m.trackNumber)", "\(m.discNumber)", date(m.releaseDate), m.lyrics,
             m.sortTitle ?? "\u{0}", m.sortArtist ?? "\u{0}", m.sortAlbum ?? "\u{0}"]
            + lyricsFlag(m.lyricsUnavailable == true) + (m.isCompilation == true ? ["compilation"] : []))
    }

    public static func track(_ t: MusicTrack) -> String {
        fnv([t.title, t.artist, t.albumArtist, t.album, t.genre, t.composer, number(t.duration),
             t.mediaKind.rawValue, "\(t.trackNumber)", "\(t.discNumber)", date(t.releaseDate), t.lyrics,
             t.sortTitle ?? "\u{0}", t.sortArtist ?? "\u{0}", t.sortAlbum ?? "\u{0}"]
            + lyricsFlag(t.lyricsUnavailable) + (t.isCompilation ? ["compilation"] : []))
    }

    /// Added only when set, so digests of songs without the flag stay as before.
    private static func lyricsFlag(_ on: Bool) -> [String] { on ? ["lyrics-unavailable"] : [] }

    public static func playlist(_ p: PlaylistMetadata) -> String {
        fnv([p.name] + p.trackIDs)
    }

    public static func album(_ a: PhotoAlbumMetadata) -> String {
        fnv([a.name] + a.photoIDs)
    }

    static func number(_ d: Double) -> String { "\(d.bitPattern)" }
    static func date(_ d: Date?) -> String { d.map { "\($0.timeIntervalSinceReferenceDate.bitPattern)" } ?? "-" }

    /// Fields are joined with a unit separator and each is length-prefixed, so
    /// ("ab", "c") and ("a", "bc") differ.
    static func fnv(_ fields: [String]) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for f in fields {
            for b in "\(f.utf8.count):".utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
            for b in f.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
            h = (h ^ 0x1F) &* 0x100000001b3
        }
        return String(h, radix: 16)
    }
}

// MARK: - Messages

/// Commands and reports between the two apps.
public enum SyncMessage: Codable, Equatable, Sendable {
    /// iPhone → watch: publish your inventory (and send any waiting voice memos).
    case requestInventory
    /// Watch → iPhone.
    case inventory(WatchInventory)
    case removeTracks([String])
    /// New descriptive fields for tracks already on the watch (no file).
    case updateTracks([TrackMetadata])
    case upsertPlaylists([PlaylistMetadata])
    case removePlaylists([String])
    case removePhotos([String])
    case upsertPhotoAlbums([PhotoAlbumMetadata])
    case removePhotoAlbums([String])
    /// iPhone → watch: this memo is saved on the iPhone; the watch may now delete it.
    case memoReceived(String)
    /// iPhone → watch: the words of the latest memos, to read on the wrist.
    case memoNotes([MemoNote])

    struct Envelope: Codable {
        var v: Int
        var message: SyncMessage
    }

    public func dictionary() throws -> [String: Any] {
        [SyncProtocol.messageKey: try JSONEncoder().encode(Envelope(v: SyncProtocol.version, message: self))]
    }

    public init(dictionary: [String: Any]) throws {
        guard let data = dictionary[SyncProtocol.messageKey] as? Data else { throw SyncDecodeError.notASyncPayload }
        self = try Self.decode(data)
    }

    static func decode(_ data: Data) throws -> SyncMessage {
        struct Version: Decodable { var v: Int }
        guard let version = try? JSONDecoder().decode(Version.self, from: data) else { throw SyncDecodeError.malformed }
        guard version.v <= SyncProtocol.version else { throw SyncDecodeError.unsupportedVersion(version.v) }
        guard let env = try? JSONDecoder().decode(Envelope.self, from: data) else { throw SyncDecodeError.malformed }
        return env.message
    }

    /// Track details in commands of at most `maxBatch` entries and about
    /// `maxBytes` of text each (a single larger entry still goes alone).
    public static func batchedTrackUpdates(_ items: [TrackMetadata], batch: Int = SyncProtocol.maxBatch,
                                           maxBytes: Int = SyncProtocol.maxMessageBytes) -> [SyncMessage] {
        var out: [SyncMessage] = []
        var current: [TrackMetadata] = []
        var bytes = 0
        for m in items {
            let size = estimatedBytes(m)
            if !current.isEmpty && (current.count >= max(1, batch) || bytes + size > maxBytes) {
                out.append(.updateTracks(current))
                current = []
                bytes = 0
            }
            current.append(m)
            bytes += size
        }
        if !current.isEmpty { out.append(.updateTracks(current)) }
        return out
    }

    /// Rough JSON size of one track's details: its text plus field names.
    static func estimatedBytes(_ m: TrackMetadata) -> Int {
        let text = [m.id, m.title, m.artist, m.albumArtist, m.album, m.genre, m.composer, m.lyrics,
                    m.sortTitle ?? "", m.sortArtist ?? "", m.sortAlbum ?? ""]
        // JSON escapes (newlines in lyrics become two characters) and ~300 bytes of keys.
        return text.reduce(300) { $0 + $1.utf8.count + $1.utf8.count / 8 }
    }

    /// Split a long list into commands of at most `SyncProtocol.maxBatch` entries.
    public static func batched<T>(_ items: [T], batch: Int = SyncProtocol.maxBatch, _ make: ([T]) -> SyncMessage) -> [SyncMessage] {
        guard !items.isEmpty else { return [] }
        return stride(from: 0, to: items.count, by: max(1, batch)).map {
            make(Array(items[$0..<min($0 + max(1, batch), items.count)]))
        }
    }
}

/// What a transferred file is.
public enum TransferItem: Codable, Equatable, Hashable, Sendable {
    case track(TrackMetadata)
    case artwork(trackID: String)
    case photo(PhotoMetadata)
    case voiceMemo(VoiceMemoRecord)
    /// The watch's inventory, when it is too large for the application context.
    case inventory

    /// One key per item: the same item queued twice has the same key, so an
    /// interrupted sync can tell what is still in flight.
    public var key: String {
        switch self {
        case let .track(m): "track:\(m.id)"
        case let .artwork(id): "artwork:\(id)"
        case let .photo(p): "photo:\(p.id)"
        case let .voiceMemo(m): "memo:\(m.id)"
        case .inventory: "inventory"
        }
    }

    struct Envelope: Codable {
        var v: Int
        var item: TransferItem
    }

    public func metadata() throws -> [String: Any] {
        [SyncProtocol.transferKey: try JSONEncoder().encode(Envelope(v: SyncProtocol.version, item: self))]
    }

    public init(metadata: [String: Any]?) throws {
        guard let data = metadata?[SyncProtocol.transferKey] as? Data else { throw SyncDecodeError.notASyncPayload }
        struct Version: Decodable { var v: Int }
        guard let version = try? JSONDecoder().decode(Version.self, from: data) else { throw SyncDecodeError.malformed }
        guard version.v <= SyncProtocol.version else { throw SyncDecodeError.unsupportedVersion(version.v) }
        guard let env = try? JSONDecoder().decode(Envelope.self, from: data) else { throw SyncDecodeError.malformed }
        self = env.item
    }

    public static func trackKey(_ id: String) -> String { "track:\(id)" }
    public static func artworkKey(_ id: String) -> String { "artwork:\(id)" }
    public static func photoKey(_ id: String) -> String { "photo:\(id)" }
    public static func memoKey(_ id: String) -> String { "memo:\(id)" }
}



/// How the watch sends its inventory. The application context has a size limit
/// (WCErrorCodePayloadTooLarge); a large library goes as a file instead.
public enum InventoryDelivery: Equatable, Sendable {
    case context
    case file

    /// Comfortably under the limit the framework enforces on context payloads.
    public static let contextLimit = 48 * 1024

    public static func choose(encodedBytes: Int) -> InventoryDelivery {
        encodedBytes <= contextLimit ? .context : .file
    }
}
