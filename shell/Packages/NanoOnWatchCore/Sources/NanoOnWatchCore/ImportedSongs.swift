import Foundation

/// A song the user imported from the Files app. The file is copied into the app's
/// sandbox (`ImportedSongs/<storedName>`); it plays directly and is a sync candidate
/// for the watch like any DRM-free track.
public struct ImportedSong: Codable, Identifiable, Hashable, Sendable {
    /// `file:` + a UUID, so it never collides with MusicKit or MediaPlayer IDs.
    public var id: String
    /// The copy's file name inside the sandbox folder.
    public var storedName: String
    /// The name the file had in Files.
    public var originalName: String
    public var title: String
    public var artist: String
    public var album: String
    public var duration: TimeInterval
    public var byteCount: Int64
    /// SHA-256 of the file, hex; the same file imported twice is kept once.
    public var contentHash: String
    public var addedAt: Date
    // File tags for Genres, Composers, Compilations and Genius; nil in files imported
    // before these were read (decoded as missing).
    public var genre: String?
    public var composer: String?
    public var year: Int?
    public var isCompilation: Bool?
    // More file tags (`TrackTags`); nil in files imported before they were read.
    public var albumArtist: String?
    public var trackNumber: Int?
    public var discNumber: Int?
    /// ID3 POPM or none; MP4 files carry no user rating (`rtng` is the explicit flag).
    public var rating: Int?
    /// ID3 USLT or MP4 ©lyr, normalized (`TrackTags.normalizedLyrics`).
    public var lyrics: String?

    public init(id: String, storedName: String, originalName: String, title: String, artist: String = "",
                album: String = "", duration: TimeInterval, byteCount: Int64, contentHash: String, addedAt: Date,
                genre: String? = nil, composer: String? = nil, year: Int? = nil, isCompilation: Bool? = nil,
                albumArtist: String? = nil, trackNumber: Int? = nil, discNumber: Int? = nil,
                rating: Int? = nil, lyrics: String? = nil) {
        self.id = id
        self.storedName = storedName
        self.originalName = originalName
        self.title = title
        self.artist = artist
        self.album = album
        self.duration = duration
        self.byteCount = byteCount
        self.contentHash = contentHash
        self.addedAt = addedAt
        self.genre = genre
        self.composer = composer
        self.year = year
        self.isCompilation = isCompilation
        self.albumArtist = albumArtist
        self.trackNumber = trackNumber
        self.discNumber = discNumber
        self.rating = rating
        self.lyrics = lyrics
    }

    /// A year from a tag value: "1999", "1999-05-01", "1999-05-01T00:00:00Z".
    public static func year(fromTag value: String?) -> Int? {
        guard let v = value?.trimmingCharacters(in: .whitespaces), v.count >= 4,
              let y = Int(v.prefix(4)), (1000...9999).contains(y) else { return nil }
        return y
    }
}

/// A playlist imported from an .m3u / .m3u8 file in the Finder inbox. The name
/// comes from the playlist's file name; the song IDs are imported songs in play order.
public struct ImportedPlaylist: Codable, Identifiable, Hashable, Sendable {
    public static let idPrefix = "file-playlist:"

    public var id: String
    public var name: String
    public var songIDs: [String]

    public init(id: String = ImportedPlaylist.newID(), name: String, songIDs: [String]) {
        self.id = id
        self.name = name
        self.songIDs = songIDs
    }

    public static func newID(_ uuid: UUID = UUID()) -> String { idPrefix + uuid.uuidString }
    public static func isImportedID(_ id: String) -> Bool { id.hasPrefix(idPrefix) }

    /// The file name without its .m3u/.m3u8 extension, trimmed.
    public static func name(fromFileName fileName: String) -> String {
        let base = (fileName as NSString).lastPathComponent as NSString
        let stem = base.deletingPathExtension.trimmingCharacters(in: .whitespacesAndNewlines)
        return stem.isEmpty ? base as String : stem
    }
}

/// The imported songs, kept as one JSON file next to the audio files.
public struct ImportedSongLibrary: Codable, Equatable, Sendable {
    public static let idPrefix = "file:"
    public static let folderName = "ImportedSongs"
    public static let indexName = "index.json"
    /// Audio types AVFoundation plays on iOS.
    public static let supportedExtensions: Set<String> = ["mp3", "m4a", "m4b", "aac", "wav", "aif", "aiff", "aifc", "caf", "alac", "flac"]

    public private(set) var songs: [ImportedSong]
    public private(set) var playlists: [ImportedPlaylist]

    public init(songs: [ImportedSong] = [], playlists: [ImportedPlaylist] = []) {
        self.songs = songs
        self.playlists = playlists
    }

    private enum CodingKeys: String, CodingKey {
        case songs, playlists
    }

    /// Older indexes have no `playlists` key; decode them with no playlists.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        songs = try c.decode([ImportedSong].self, forKey: .songs)
        playlists = try c.decodeIfPresent([ImportedPlaylist].self, forKey: .playlists) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(songs, forKey: .songs)
        try c.encode(playlists, forKey: .playlists)
    }

    public enum AddResult: Equatable, Sendable {
        case added(ImportedSong)
        /// The same file (by content) is already there; nothing changed.
        case duplicate(ImportedSong)
    }

    public static func isImportedID(_ id: String) -> Bool { id.hasPrefix(idPrefix) }

    public static func newID(_ uuid: UUID = UUID()) -> String { idPrefix + uuid.uuidString }

    /// `<uuid>.<ext>` with the original's lower-cased extension; nil if the type
    /// cannot be played.
    public static func storedName(id: String, originalName: String) -> String? {
        let ext = (originalName as NSString).pathExtension.lowercased()
        guard supportedExtensions.contains(ext) else { return nil }
        let base = id.hasPrefix(idPrefix) ? String(id.dropFirst(idPrefix.count)) : id
        let safe = base.filter { $0.isLetter || $0.isNumber || $0 == "-" }
        guard !safe.isEmpty else { return nil }
        return safe + "." + ext
    }

    /// The file's own title tag, or its name without the extension.
    public static func displayTitle(metadataTitle: String?, originalName: String) -> String {
        if let t = metadataTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { return t }
        let base = ((originalName as NSString).lastPathComponent as NSString).deletingPathExtension
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return base.isEmpty ? originalName : base
    }

    public func song(id: String) -> ImportedSong? { songs.first { $0.id == id } }

    public mutating func add(_ song: ImportedSong) -> AddResult {
        if let existing = songs.first(where: { $0.contentHash == song.contentHash }) {
            return .duplicate(existing)
        }
        if let i = songs.firstIndex(where: { $0.id == song.id }) {
            songs[i] = song
        } else {
            songs.append(song)
        }
        return .added(song)
    }

    @discardableResult
    public mutating func remove(id: String) -> ImportedSong? {
        guard let i = songs.firstIndex(where: { $0.id == id }) else { return nil }
        let removed = songs.remove(at: i)
        for p in playlists.indices {
            playlists[p].songIDs.removeAll { $0 == id }
        }
        return removed
    }

    /// Adds a playlist or replaces an imported playlist with the same name
    /// (case- and accent-insensitive), keeping its ID.
    @discardableResult
    public mutating func addPlaylist(name: String, songIDs: [String]) -> ImportedPlaylist {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = trimmed.isEmpty ? "Playlist" : trimmed
        if let i = playlists.firstIndex(where: {
            $0.name.compare(title, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }) {
            playlists[i].name = title
            playlists[i].songIDs = songIDs
            return playlists[i]
        }
        let p = ImportedPlaylist(name: title, songIDs: songIDs)
        playlists.append(p)
        return p
    }

    @discardableResult
    public mutating func removePlaylist(id: String) -> ImportedPlaylist? {
        guard let i = playlists.firstIndex(where: { $0.id == id }) else { return nil }
        return playlists.remove(at: i)
    }

    /// The nano's Songs order: by title, case- and accent-insensitive, then by ID.
    public var sortedByTitle: [ImportedSong] {
        songs.sorted {
            let order = $0.title.compare($1.title, options: [.caseInsensitive, .diacriticInsensitive, .numeric])
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    public static func entry(for song: ImportedSong) -> MusicEntry {
        MusicEntry(id: song.id, kind: .song, title: song.title, artist: song.artist, album: song.album,
                   durationMs: Int((song.duration * 1000).rounded()), trackNumber: song.trackNumber, isLibrary: true,
                   genre: song.genre, composer: song.composer, year: song.year, isCompilation: song.isCompilation,
                   discNumber: song.discNumber)
    }

    /// The songs as list entries (title order).
    public var entries: [MusicEntry] {
        sortedByTitle.map(Self.entry(for:))
    }

    /// The imported playlists as Music › Playlists rows, in title order.
    public var playlistEntries: [MusicEntry] {
        playlists
            .map { MusicEntry(id: $0.id, kind: .playlist, title: $0.name, isLibrary: true) }
            .sorted {
                if $0.title != $1.title { return LibrarySort.precedes($0.title, $1.title) }
                return $0.id < $1.id
            }
    }

    /// One imported playlist's songs, in its own order (missing IDs are skipped).
    public func songs(inPlaylist id: String) -> [ImportedSong] {
        guard let p = playlists.first(where: { $0.id == id }) else { return [] }
        let byID = Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return p.songIDs.compactMap { byID[$0] }
    }

    public func entries(inPlaylist id: String) -> [MusicEntry] {
        songs(inPlaylist: id).map(Self.entry(for:))
    }

    /// Sync candidates for the watch: always transferable (the file is ours).
    public var phoneTracks: [PhoneTrack] {
        sortedByTitle.map { s in
            PhoneTrack(metadata: Self.trackMetadata(s), availability: .transferable,
                       estimatedBytes: s.byteCount, hasArtwork: false)
        }
    }

    /// What the watch receives for an imported song: its file tags, lyrics capped
    /// for the transfer (`TrackTags.syncLyrics`), the year as 1 January UTC.
    public static func trackMetadata(_ s: ImportedSong) -> TrackMetadata {
        let lyrics = TrackTags.syncLyrics(s.lyrics)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        return TrackMetadata(
            id: s.id, title: s.title, artist: s.artist, albumArtist: s.albumArtist ?? "", album: s.album,
            genre: s.genre ?? "", composer: s.composer ?? "", duration: s.duration,
            trackNumber: s.trackNumber ?? 0, discNumber: s.discNumber ?? 0,
            rating: TrackTags.stars(mediaItemRating: s.rating ?? 0),
            releaseDate: s.year.flatMap { year in
                var start = NSDateComponents() as DateComponents
                start.year = year
                start.month = 1
                start.day = 1
                return utc.date(from: start)
            },
            lyrics: lyrics.text, lyricsUnavailable: lyrics.unavailable ? true : nil)
    }

    public func encoded() throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return try e.encode(self)
    }

    public static func decode(_ data: Data) throws -> ImportedSongLibrary {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return try d.decode(ImportedSongLibrary.self, from: data)
    }
}

/// The library merged with Apple Music lists for the nano's Songs, Artists and Albums.
public enum PlayerLibraryMerge {
    /// Account songs followed by imported songs not already listed, in title order.
    public static func songs(account: [MusicEntry], imported: ImportedSongLibrary) -> [MusicEntry] {
        let merged = account + imported.entries
        return merged.sorted {
            let order = $0.title.compare($1.title, options: [.caseInsensitive, .diacriticInsensitive, .numeric])
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    /// Artist names that only imported songs have, as artist entries (`file-artist:` IDs).
    public static func importedArtists(_ imported: ImportedSongLibrary, excluding names: Set<String>) -> [MusicEntry] {
        let lower = Set(names.map { $0.lowercased() })
        var seen = Set<String>()
        var out: [MusicEntry] = []
        for s in imported.sortedByTitle where !s.artist.isEmpty {
            let key = s.artist.lowercased()
            guard !lower.contains(key), seen.insert(key).inserted else { continue }
            out.append(MusicEntry(id: "file-artist:" + s.artist, kind: .artist, title: s.artist, isLibrary: true))
        }
        return out
    }

    /// The imported songs of one artist (by name, case-insensitive).
    public static func importedSongs(artist: String, in imported: ImportedSongLibrary) -> [MusicEntry] {
        imported.entries.filter { $0.artist.caseInsensitiveCompare(artist) == .orderedSame }
    }
}

#if !CLIO_STORE
public typealias Nano7LibraryMerge = PlayerLibraryMerge
#endif
