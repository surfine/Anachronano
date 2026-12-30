import Foundation

/// What the iPhone sends with each audio file. It travels as JSON inside the
/// `WCSession.transferFile` metadata dictionary (`propertyList`), so both apps
/// share this one definition.
public struct TrackMetadata: Codable, Hashable, Sendable {
    /// Stable ID (the iPhone's persistent ID as a string). Imports are idempotent on it.
    public var id: String
    public var title: String
    public var artist: String
    public var albumArtist: String
    public var album: String
    public var genre: String
    public var composer: String
    public var duration: TimeInterval
    public var mediaKind: MediaKind
    public var trackNumber: Int
    public var discNumber: Int
    public var playCount: Int
    public var rating: Int
    public var lastPlayed: Date?
    public var releaseDate: Date?
    public var lyrics: String
    /// True when the song has lyrics too long to send (`TrackTags.syncLyrics`).
    /// Optional so metadata from older iPhone apps still decodes.
    public var lyricsUnavailable: Bool?
    public var sortTitle: String?
    public var sortArtist: String?
    public var sortAlbum: String?
    /// Part of a compilation album. Optional: older iPhone apps do not send it.
    public var isCompilation: Bool?

    public init(
        id: String, title: String, artist: String = "", albumArtist: String = "",
        album: String = "", genre: String = "", composer: String = "",
        duration: TimeInterval, mediaKind: MediaKind = .song,
        trackNumber: Int = 0, discNumber: Int = 0, playCount: Int = 0, rating: Int = 0,
        lastPlayed: Date? = nil, releaseDate: Date? = nil, lyrics: String = "",
        lyricsUnavailable: Bool? = nil,
        sortTitle: String? = nil, sortArtist: String? = nil, sortAlbum: String? = nil,
        isCompilation: Bool? = nil
    ) {
        self.isCompilation = isCompilation
        self.id = id
        self.title = title
        self.artist = artist
        self.albumArtist = albumArtist
        self.album = album
        self.genre = genre
        self.composer = composer
        self.duration = duration
        self.mediaKind = mediaKind
        self.trackNumber = trackNumber
        self.discNumber = discNumber
        self.playCount = playCount
        self.rating = rating
        self.lastPlayed = lastPlayed
        self.releaseDate = releaseDate
        self.lyrics = lyrics
        self.lyricsUnavailable = lyricsUnavailable
        self.sortTitle = sortTitle
        self.sortArtist = sortArtist
        self.sortAlbum = sortAlbum
    }

    /// The key under which `propertyList` stores the JSON.
    #if CLIO_STORE
    public static let transferKey = "clio.track.v1"
    #else
    public static let transferKey = "nano.track.v1"
    #endif

    /// A property-list dictionary for `WCSession.transferFile(_:metadata:)`.
    public func propertyList() throws -> [String: Data] {
        [Self.transferKey: try JSONEncoder().encode(self)]
    }

    public init?(propertyList: [String: Any]) {
        guard let data = propertyList[Self.transferKey] as? Data,
              let decoded = try? JSONDecoder().decode(TrackMetadata.self, from: data)
        else { return nil }
        self = decoded
    }
}

/// A playlist as the iPhone sends it: name and ordered track IDs.
public struct PlaylistMetadata: Codable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var trackIDs: [String]

    public init(id: String, name: String, trackIDs: [String]) {
        self.id = id
        self.name = name
        self.trackIDs = trackIDs
    }
}

/// What the watch reports back for one track at the next sync (iTunes takes the
/// nano's play counts and ratings the same way, user guide p.25).
public struct TrackStatsReport: Codable, Equatable, Sendable {
    public var id: String
    public var playsSinceSync: Int
    public var lastPlayed: Date?
    /// Set only when the rating was changed on the watch.
    public var rating: Int?
}

public extension MusicLibrary {
    /// Insert or update one synced track. Descriptive fields come from the iPhone;
    /// what happened on the watch since the last sync is kept: unreported plays are
    /// added on top of the iPhone's count, the later "last played" wins, and a
    /// rating changed on the watch beats the iPhone's until it has been reported.
    /// Applying the same metadata twice gives the same library.
    mutating func upsert(_ meta: TrackMetadata, fileName: String?, artworkFile: String?) {
        let existing = tracks.firstIndex { $0.id == meta.id }
        let old = existing.map { tracks[$0] }
        var t = MusicTrack(
            id: meta.id, title: meta.title, artist: meta.artist, album: meta.album,
            genre: meta.genre, composer: meta.composer, duration: meta.duration,
            lyrics: meta.lyrics, lyricsUnavailable: meta.lyricsUnavailable == true, rating: meta.rating, albumArtist: meta.albumArtist,
            mediaKind: meta.mediaKind, trackNumber: meta.trackNumber, discNumber: meta.discNumber,
            playCount: meta.playCount, lastPlayed: meta.lastPlayed, releaseDate: meta.releaseDate,
            sortTitle: meta.sortTitle, sortArtist: meta.sortArtist, sortAlbum: meta.sortAlbum,
            artworkFile: artworkFile ?? old?.artworkFile,
            fileName: fileName ?? old?.fileName, source: .local,
            isCompilation: meta.isCompilation == true
        )
        if let old {
            t.playsSinceSync = old.playsSinceSync
            t.playCount = meta.playCount + old.playsSinceSync
            switch (old.lastPlayed, meta.lastPlayed) {
            case let (a?, b?): t.lastPlayed = max(a, b)
            case let (a, b): t.lastPlayed = a ?? b
            }
            // Kept until the iPhone sends the same rating back.
            if old.ratingEditedOnWatch, old.rating != meta.rating {
                t.rating = old.rating
                t.ratingEditedOnWatch = true
            }
            t.bookmark = old.bookmark
            tracks[existing!] = t
        } else {
            tracks.append(t)
        }
    }

    /// Remove a track and drop it from every playlist. Returns the files the caller
    /// should delete.
    @discardableResult
    mutating func remove(trackID: String) -> [String] {
        guard let i = tracks.firstIndex(where: { $0.id == trackID }) else { return [] }
        let t = tracks.remove(at: i)
        for p in playlists.indices {
            playlists[p].trackIDs.removeAll { $0 == trackID }
        }
        return [t.fileName, t.artworkFile].compactMap { $0 }
    }

    mutating func upsert(_ playlist: PlaylistMetadata) {
        let p = LibraryPlaylist(id: playlist.id, name: playlist.name, trackIDs: playlist.trackIDs)
        if let i = playlists.firstIndex(where: { $0.id == playlist.id }) {
            playlists[i] = p
        } else {
            playlists.append(p)
        }
    }

    mutating func remove(playlistID: String) {
        playlists.removeAll { $0.id == playlistID }
    }

    /// Stats the iPhone has not seen yet.
    func pendingStatsReports() -> [TrackStatsReport] {
        tracks.compactMap { t in
            guard t.source == .local, t.playsSinceSync > 0 || t.ratingEditedOnWatch else { return nil }
            return TrackStatsReport(
                id: t.id, playsSinceSync: t.playsSinceSync, lastPlayed: t.lastPlayed,
                rating: t.ratingEditedOnWatch ? t.rating : nil
            )
        }
    }

    /// The iPhone confirmed it recorded these reports.
    mutating func markStatsReported(_ reports: [TrackStatsReport]) {
        for r in reports {
            guard let i = tracks.firstIndex(where: { $0.id == r.id }) else { continue }
            tracks[i].playsSinceSync = max(0, tracks[i].playsSinceSync - r.playsSinceSync)
            if r.rating != nil, r.rating == tracks[i].rating {
                tracks[i].ratingEditedOnWatch = false
            }
        }
    }
}

/// File names inside the watch's library folder.
public enum LibraryFiles {
    /// `<id>.<ext>`, with anything that is not a safe file-name character replaced,
    /// so an ID from another device can never climb out of the folder.
    public static func audioFileName(id: String, sourceExtension ext: String) -> String {
        let cleanExt = ext.lowercased().filter { $0.isLetter || $0.isNumber }
        return "\(safe(id)).\(cleanExt.isEmpty ? "m4a" : cleanExt)"
    }

    public static func artworkFileName(id: String) -> String {
        "\(safe(id))-art.jpg"
    }

    public static func safe(_ id: String) -> String {
        let mapped = id.unicodeScalars.map { s -> Character in
            let c = Character(s)
            return (c.isASCII && (c.isLetter || c.isNumber)) || c == "-" || c == "_" ? c : "_"
        }
        let s = String(mapped)
        return s.isEmpty ? "_" : s
    }
}
