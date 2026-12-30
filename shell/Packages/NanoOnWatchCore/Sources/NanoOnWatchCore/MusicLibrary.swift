import Foundation

// The watch-side music library. Its shape follows the nano's Library.itdb
// (`item`, `album`, `artist`, `genre_map`, `composer`, `container`,
// `item_to_container.physical_order`, `item_stats`): see
// build/nano6-exp/re/osos_strings.txt for the firmware's own queries.
// SwiftData persistence and AVFoundation playback live in the app target; this
// file is the pure part that both the watch and the iPhone sync code share.

/// `item.media_kind`, reduced to the kinds the nano's music menu lists.
public enum MediaKind: String, CaseIterable, Codable, Hashable, Sendable {
    case song
    case podcast
    case audiobook
    case iTunesU

    /// Podcasts, audiobooks and iTunes U are spoken word: they keep a bookmark,
    /// offer half/double speed and a 30-second skip back, and are left out of
    /// "Shuffle" on the Songs list (user guide p.21).
    public var isSpokenWord: Bool { self != .song }

    /// The firmware's 240x240 "no artwork" pictures (n6_1082 note, n6_1084 book,
    /// n6_1086 podcast, n6_1087 iTunes U).
    public var placeholderArtwork: String {
        switch self {
        case .song: "n6_1082"
        case .audiobook: "n6_1084"
        case .podcast: "n6_1086"
        case .iTunesU: "n6_1087"
        }
    }
}

/// Where a library entry came from. Only `.local` entries with a file can play:
/// MusicKit's players are unavailable on watchOS, so Apple Music entries are
/// browse-only (docs/NANO6-WATCH-REAL-DATA.md).
public enum TrackSource: String, Codable, Hashable, Sendable {
    case local
    case appleMusic
}

public struct MusicTrack: Identifiable, Hashable, Codable, Sendable {
    /// Stable across syncs (the iPhone's persistent ID, or a MusicKit ID).
    public let id: String
    public var title: String
    public var artist: String
    public var albumArtist: String
    public var album: String
    public var genre: String
    public var composer: String
    public var duration: TimeInterval
    /// A bundled nano picture; empty means "use the placeholder for the kind".
    public var artworkAsset: String
    /// An artwork file inside the library folder, if the sync sent one.
    public var artworkFile: String?
    public var lyrics: String
    /// The song has lyrics the iPhone did not send (too long, `TrackTags.syncLyrics`).
    public var lyricsUnavailable: Bool = false
    /// Part of a compilation album.
    public var isCompilation: Bool = false
    public var rating: Int
    public var mediaKind: MediaKind
    public var trackNumber: Int
    public var discNumber: Int
    /// `item_stats.play_count_user`: plays known to the iPhone at the last sync
    /// plus plays on the watch since then.
    public var playCount: Int
    /// Plays on the watch not yet reported back to the iPhone.
    public var playsSinceSync: Int
    /// The rating was changed on the watch and should be sent back.
    public var ratingEditedOnWatch: Bool
    public var lastPlayed: Date?
    public var releaseDate: Date?
    /// `remember_bookmark`: where a spoken-word item was left.
    public var bookmark: TimeInterval
    /// Optional `sort_title` / `sort_artist` / `sort_album` from the source.
    public var sortTitle: String?
    public var sortArtist: String?
    public var sortAlbum: String?
    /// The audio file, relative to the library folder; nil when not on the watch.
    public var fileName: String?
    public var source: TrackSource

    public init(
        id: String,
        title: String,
        artist: String,
        album: String,
        genre: String = "",
        composer: String = "",
        duration: TimeInterval,
        artworkAsset: String = "",
        isSpokenWord: Bool = false,
        lyrics: String = "",
        lyricsUnavailable: Bool = false,
        rating: Int = 0,
        albumArtist: String = "",
        mediaKind: MediaKind? = nil,
        trackNumber: Int = 0,
        discNumber: Int = 0,
        playCount: Int = 0,
        playsSinceSync: Int = 0,
        ratingEditedOnWatch: Bool = false,
        lastPlayed: Date? = nil,
        releaseDate: Date? = nil,
        bookmark: TimeInterval = 0,
        sortTitle: String? = nil,
        sortArtist: String? = nil,
        sortAlbum: String? = nil,
        artworkFile: String? = nil,
        fileName: String? = nil,
        source: TrackSource = .local,
        isCompilation: Bool = false
    ) {
        self.id = id
        self.isCompilation = isCompilation
        self.title = title
        self.artist = artist
        self.albumArtist = albumArtist
        self.album = album
        self.genre = genre
        self.composer = composer
        self.duration = duration
        self.artworkAsset = artworkAsset
        self.artworkFile = artworkFile
        self.lyrics = lyrics
        self.lyricsUnavailable = lyricsUnavailable
        self.rating = max(0, min(5, rating))
        self.mediaKind = mediaKind ?? (isSpokenWord ? .podcast : .song)
        self.trackNumber = trackNumber
        self.discNumber = discNumber
        self.playCount = playCount
        self.playsSinceSync = playsSinceSync
        self.ratingEditedOnWatch = ratingEditedOnWatch
        self.lastPlayed = lastPlayed
        self.releaseDate = releaseDate
        self.bookmark = bookmark
        self.sortTitle = sortTitle
        self.sortArtist = sortArtist
        self.sortAlbum = sortAlbum
        self.fileName = fileName
        self.source = source
    }

    public var isSpokenWord: Bool { mediaKind.isSpokenWord }

    /// Only a synced file can play on the watch.
    public var isPlayable: Bool { source == .local && fileName != nil }

    /// The picture Now Playing shows when there is no artwork file.
    public var displayArtworkAsset: String {
        artworkAsset.isEmpty ? mediaKind.placeholderArtwork : artworkAsset
    }

    public func displayTitle(_ language: PlayerLanguage) -> String {
        Self.nonEmpty(title) ?? LibraryLabels.unknownTrack(language)
    }

    public func displayArtist(_ language: PlayerLanguage) -> String {
        Self.nonEmpty(artist) ?? LibraryLabels.unknownArtist(language)
    }

    /// `album_artist`, falling back to the track artist the way iTunes groups albums.
    public func displayAlbumArtist(_ language: PlayerLanguage) -> String {
        Self.nonEmpty(albumArtist) ?? displayArtist(language)
    }

    public func displayAlbum(_ language: PlayerLanguage) -> String {
        Self.nonEmpty(album) ?? LibraryLabels.unknownAlbum(language)
    }

    public func displayGenre(_ language: PlayerLanguage) -> String {
        Self.nonEmpty(genre) ?? LibraryLabels.unknownGenre(language)
    }

    public func displayComposer(_ language: PlayerLanguage) -> String {
        Self.nonEmpty(composer) ?? LibraryLabels.unknownComposer(language)
    }

    static func nonEmpty(_ s: String) -> String? {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// The firmware's own labels for missing tags (osos strings `Unknown Artist` …,
/// zh_TW 0x0dad0ce8…0x0dad0cec).
public enum LibraryLabels {
    public static func unknownArtist(_ l: PlayerLanguage) -> String { l == .zhTW ? "未知的演出者" : "Unknown Artist" }
    public static func unknownAlbum(_ l: PlayerLanguage) -> String { l == .zhTW ? "未知的專輯" : "Unknown Album" }
    public static func unknownTrack(_ l: PlayerLanguage) -> String { l == .zhTW ? "未知的音軌" : "Unknown Track" }
    public static func unknownGenre(_ l: PlayerLanguage) -> String { l == .zhTW ? "未知的樂曲類型" : "Unknown Genre" }
    public static func unknownComposer(_ l: PlayerLanguage) -> String { l == .zhTW ? "未知的作曲者" : "Unknown Composer" }
}

/// `container` + `item_to_container` ordered by `physical_order`.
public struct LibraryPlaylist: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public var name: String
    public var trackIDs: [String]
    public var source: TrackSource
    /// False for an Apple Music playlist whose entries have not been fetched yet.
    public var entriesLoaded: Bool

    public init(id: String, name: String, trackIDs: [String], source: TrackSource = .local, entriesLoaded: Bool = true) {
        self.id = id
        self.name = name
        self.trackIDs = trackIDs
        self.source = source
        self.entriesLoaded = entriesLoaded
    }
}

/// The raw library: every track and playlist, unsorted.
public struct MusicLibrary: Equatable, Sendable {
    public var tracks: [MusicTrack]
    public var playlists: [LibraryPlaylist]

    public init(tracks: [MusicTrack] = [], playlists: [LibraryPlaylist] = []) {
        self.tracks = tracks
        self.playlists = playlists
    }

    public static let empty = MusicLibrary()

    public func track(id: String) -> MusicTrack? {
        tracks.first { $0.id == id }
    }

    /// Local synced items first; an Apple Music item that is already on the watch
    /// (same title, artist and album, ignoring case and accents) is dropped so a
    /// song shows once, playable. Apple Music playlists are kept as browse-only.
    public func merged(withAppleMusic apple: MusicLibrary) -> MusicLibrary {
        let localKeys = Set(tracks.map(Self.matchKey))
        let appleTracks = apple.tracks.filter { !localKeys.contains(Self.matchKey($0)) }
        let localIDs = Set(tracks.map(\.id))
        let localPlaylistIDs = Set(playlists.map(\.id))
        return MusicLibrary(
            tracks: tracks + appleTracks.filter { !localIDs.contains($0.id) },
            playlists: playlists + apple.playlists.filter { !localPlaylistIDs.contains($0.id) }
        )
    }

    static func matchKey(_ t: MusicTrack) -> String {
        [t.title, t.artist, t.album]
            .map { $0.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
                .trimmingCharacters(in: .whitespacesAndNewlines) }
            .joined(separator: "\u{1F}")
    }

    // MARK: - Stats written on the watch (`UPDATE item_stats …`)

    /// A track played to the end: `play_count_user + 1`, `date_played`.
    public mutating func recordPlay(id: String, at date: Date) {
        guard let i = tracks.firstIndex(where: { $0.id == id }) else { return }
        tracks[i].playCount += 1
        tracks[i].playsSinceSync += 1
        tracks[i].lastPlayed = date
    }

    public mutating func setRating(id: String, stars: Int) {
        guard let i = tracks.firstIndex(where: { $0.id == id }) else { return }
        tracks[i].rating = max(0, min(5, stars))
        tracks[i].ratingEditedOnWatch = true
    }

    public mutating func setBookmark(id: String, time: TimeInterval) {
        guard let i = tracks.firstIndex(where: { $0.id == id }) else { return }
        tracks[i].bookmark = max(0, time)
    }
}

/// What the store reports to the app so it can persist a change.
public enum LibraryEvent: Equatable, Sendable {
    case played(id: String, at: Date)
    case rated(id: String, stars: Int)
    case bookmarked(id: String, time: TimeInterval)
    case playlistSaved(LibraryPlaylist)
    case playlistDeleted(id: String)
}

/// MusicKit access, as the music lists need to describe it.
public enum AppleMusicStatus: Equatable, Sendable {
    /// Not asked yet (the app asks the first time Music opens).
    case notRequested
    case loading
    case authorized(songCount: Int)
    case denied
    case restricted
    /// The request failed (for example no MusicKit service on the App ID, or the
    /// simulator has no library); the message is for the log and the docs.
    case failed(String)

    /// The authorization request got no answer in time (the watchOS 27.2 simulator never
    /// answers): a status still loading gives up and the lists show synced music only.
    /// Any answer that already arrived is kept, and a later answer still replaces this.
    public func timedOut() -> AppleMusicStatus {
        self == .loading ? .failed("no authorization answer") : self
    }
}
