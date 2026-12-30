import Foundation

/// Which tracks a song list shows.
public enum MusicTrackScope: Hashable, Sendable {
    /// Every song (`media_kind` song), A–Z.
    case allSongs
    /// One album, by `MusicCatalog.albumKey`.
    case album(String)
    /// Every song by one artist, by artist key.
    case artist(String)
    case composer(String)
    case playlist(String)
    /// A podcast show, an audiobook or an iTunes U collection, by album key.
    case collection(MediaKind, String)
}

/// Which albums an album list shows.
public enum MusicAlbumScope: Hashable, Sendable {
    case artist(String)
    case genre(String)
}

/// One row of a grouped list (an artist, album, genre, composer, playlist, show…).
public struct LibraryGroup: Identifiable, Hashable, Sendable {
    /// The key a route carries; language independent.
    public let id: String
    public let title: String
    public let subtitle: String?
    public let trackIDs: [String]
    /// At least one of its tracks is on the watch.
    public let isPlayable: Bool
    public let indexLetter: String
    public let source: TrackSource
}

/// A letter of the list index and the first row that starts with it.
public struct LibraryIndexSection: Hashable, Codable, Sendable {
    public let letter: String
    public let firstRow: Int
}

/// Sort keys and index letters, the way iTunes sorts a library.
public enum LibrarySort {
    /// iTunes ignores a leading "The", "A" or "An" and sorts without case or accents.
    public static func sortKey(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        for article in ["the ", "a ", "an "] where t.lowercased().hasPrefix(article) && t.count > article.count {
            t = String(t.dropFirst(article.count)).trimmingCharacters(in: .whitespaces)
            break
        }
        return t.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    /// "A"…"Z" for a key that starts with a Latin letter, otherwise "#".
    public static func indexLetter(_ s: String) -> String {
        guard let first = sortKey(s).unicodeScalars.first else { return "#" }
        let upper = Character(first).uppercased()
        if upper.count == 1, let scalar = upper.unicodeScalars.first,
           scalar.value >= 65, scalar.value <= 90 {
            return upper
        }
        return "#"
    }

    /// Letters A–Z first, then everything under "#"; within a letter, by sort key
    /// with numbers compared numerically; ties broken by the raw string so the order
    /// is total.
    public static func precedes(_ a: String, _ b: String) -> Bool {
        let la = indexLetter(a), lb = indexLetter(b)
        if la != lb {
            if la == "#" { return false }
            if lb == "#" { return true }
            return la < lb
        }
        let ka = sortKey(a), kb = sortKey(b)
        switch ka.compare(kb, options: [.numeric, .literal]) {
        case .orderedAscending: return true
        case .orderedDescending: return false
        case .orderedSame: return a < b
        }
    }

    /// Index sections for rows already sorted with `precedes`.
    public static func sections(forSortedTitles titles: [String]) -> [LibraryIndexSection] {
        var out: [LibraryIndexSection] = []
        for (row, title) in titles.enumerated() {
            let letter = indexLetter(title)
            if out.last?.letter != letter {
                out.append(LibraryIndexSection(letter: letter, firstRow: row))
            }
        }
        return out
    }
}

/// The library sorted and grouped for the nano's music lists. Built once when the
/// library changes, so list screens that redraw on every playback tick only read.
public struct MusicCatalog: Sendable {
    public let language: PlayerLanguage
    public let library: MusicLibrary
    private let byID: [String: MusicTrack]

    /// Songs only (podcasts, audiobooks and iTunes U have their own lists), A–Z.
    public let songs: [MusicTrack]
    public let artists: [LibraryGroup]
    public let albums: [LibraryGroup]
    public let genres: [LibraryGroup]
    public let composers: [LibraryGroup]
    public let playlists: [LibraryGroup]
    public let podcasts: [LibraryGroup]
    public let audiobooks: [LibraryGroup]
    public let iTunesU: [LibraryGroup]

    public init(library: MusicLibrary, language: PlayerLanguage) {
        self.language = language
        self.library = library
        var map: [String: MusicTrack] = [:]
        for t in library.tracks where map[t.id] == nil { map[t.id] = t }
        byID = map

        let music = library.tracks.filter { $0.mediaKind == .song }
        songs = music.sorted { Self.titleOrder($0, $1, language) }

        artists = Self.group(music, language: language,
                             key: { Self.trim($0.artist) },
                             title: { $0.displayArtist(language) },
                             subtitle: { _ in nil },
                             order: { Self.albumOrder($0, $1, language) })
        albums = Self.group(music, language: language,
                            key: Self.albumKey,
                            title: { $0.displayAlbum(language) },
                            subtitle: { $0.first?.displayAlbumArtist(language) },
                            order: Self.discTrackOrder)
        genres = Self.group(music, language: language,
                            key: { Self.trim($0.genre) },
                            title: { $0.displayGenre(language) },
                            subtitle: { _ in nil },
                            order: { Self.albumOrder($0, $1, language) })
        composers = Self.group(music, language: language,
                               key: { Self.trim($0.composer) },
                               title: { $0.displayComposer(language) },
                               subtitle: { _ in nil },
                               order: { Self.titleOrder($0, $1, language) })
        podcasts = Self.collections(of: .podcast, in: library.tracks, language: language)
        audiobooks = Self.collections(of: .audiobook, in: library.tracks, language: language)
        iTunesU = Self.collections(of: .iTunesU, in: library.tracks, language: language)

        playlists = library.playlists
            .map { p in
                let ids = p.trackIDs.filter { map[$0] != nil }
                return LibraryGroup(
                    id: p.id, title: p.name, subtitle: nil, trackIDs: ids,
                    isPlayable: ids.contains { map[$0]?.isPlayable == true },
                    indexLetter: LibrarySort.indexLetter(p.name), source: p.source
                )
            }
            .sorted { LibrarySort.precedes($0.title, $1.title) }
    }

    public func track(id: String) -> MusicTrack? { byID[id] }

    public func groups(for category: MusicCategory) -> [LibraryGroup] {
        switch category {
        case .playlists: playlists
        case .artists: artists
        case .albums: albums
        case .genres: genres
        case .composers: composers
        case .podcasts: podcasts
        case .audiobooks: audiobooks
        case .itunesU: iTunesU
        case .compilations: compilations
        case .songs, .geniusMixes: []
        }
    }

    public func albums(in scope: MusicAlbumScope) -> [LibraryGroup] {
        let wanted: Set<String>
        switch scope {
        case let .artist(key):
            wanted = Set(songs.filter { Self.trim($0.artist) == key }.map(Self.albumKey))
        case let .genre(key):
            wanted = Set(songs.filter { Self.trim($0.genre) == key }.map(Self.albumKey))
        }
        return albums.filter { wanted.contains($0.id) }
    }

    public func tracks(in scope: MusicTrackScope) -> [MusicTrack] {
        switch scope {
        case .allSongs:
            return songs
        case let .album(key):
            return groupTracks(albums, key)
        case let .artist(key):
            return groupTracks(artists, key)
        case let .composer(key):
            return groupTracks(composers, key)
        case let .playlist(id):
            return groupTracks(playlists, id)
        case let .collection(kind, key):
            switch kind {
            case .podcast: return groupTracks(podcasts, key)
            case .audiobook: return groupTracks(audiobooks, key)
            case .iTunesU: return groupTracks(iTunesU, key)
            case .song: return groupTracks(albums, key)
            }
        }
    }

    public func title(of scope: MusicTrackScope) -> String {
        switch scope {
        case .allSongs: return language == .zhTW ? "歌曲" : "Songs"
        case let .album(key): return albums.first { $0.id == key }?.title ?? LibraryLabels.unknownAlbum(language)
        case let .artist(key): return artists.first { $0.id == key }?.title ?? LibraryLabels.unknownArtist(language)
        case let .composer(key): return composers.first { $0.id == key }?.title ?? LibraryLabels.unknownComposer(language)
        case let .playlist(id): return playlists.first { $0.id == id }?.title ?? ""
        case let .collection(kind, key):
            let list: [LibraryGroup] = kind == .podcast ? podcasts : kind == .audiobook ? audiobooks : kind == .iTunesU ? iTunesU : albums
            return list.first { $0.id == key }?.title ?? LibraryLabels.unknownAlbum(language)
        }
    }

    public func title(of scope: MusicAlbumScope) -> String {
        switch scope {
        case let .artist(key): artists.first { $0.id == key }?.title ?? LibraryLabels.unknownArtist(language)
        case let .genre(key): genres.first { $0.id == key }?.title ?? LibraryLabels.unknownGenre(language)
        }
    }

    /// "Shuffle" on the Songs list: every song on the watch, never spoken word.
    public var shuffleCandidates: [MusicTrack] {
        songs.filter(\.isPlayable)
    }

    // MARK: - Keys

    /// Albums are told apart by name and album artist, so two "Greatest Hits" stay apart.
    public static func albumKey(_ t: MusicTrack) -> String {
        "\(trim(t.album))\u{1F}\(trim(t.albumArtist.isEmpty ? t.artist : t.albumArtist))"
    }

    public static func artistKey(_ t: MusicTrack) -> String { trim(t.artist) }
    public static func genreKey(_ t: MusicTrack) -> String { trim(t.genre) }

    static func trim(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Ordering

    static func titleOrder(_ a: MusicTrack, _ b: MusicTrack, _ l: PlayerLanguage) -> Bool {
        let ta = a.sortTitle ?? a.displayTitle(l), tb = b.sortTitle ?? b.displayTitle(l)
        if ta != tb { return LibrarySort.precedes(ta, tb) }
        return a.id < b.id
    }

    /// `disc_number`, `track_number`, then title; a missing number (0) goes last.
    static func discTrackOrder(_ a: MusicTrack, _ b: MusicTrack) -> Bool {
        let da = a.discNumber == 0 ? Int.max : a.discNumber
        let db = b.discNumber == 0 ? Int.max : b.discNumber
        if da != db { return da < db }
        let na = a.trackNumber == 0 ? Int.max : a.trackNumber
        let nb = b.trackNumber == 0 ? Int.max : b.trackNumber
        if na != nb { return na < nb }
        return titleOrder(a, b, .en)
    }

    static func albumOrder(_ a: MusicTrack, _ b: MusicTrack, _ l: PlayerLanguage) -> Bool {
        let aa = a.sortAlbum ?? a.displayAlbum(l), ab = b.sortAlbum ?? b.displayAlbum(l)
        if albumKey(a) != albumKey(b) {
            if aa != ab { return LibrarySort.precedes(aa, ab) }
            return albumKey(a) < albumKey(b)
        }
        return discTrackOrder(a, b)
    }

    /// Podcast episodes and iTunes U items in release order (user guide p.21);
    /// audiobook parts in track order.
    static func collectionOrder(_ kind: MediaKind) -> (MusicTrack, MusicTrack) -> Bool {
        if kind == .audiobook { return discTrackOrder }
        return { a, b in
            switch (a.releaseDate, b.releaseDate) {
            case let (x?, y?) where x != y: return x < y
            case (.some, nil): return true
            case (nil, .some): return false
            default: return discTrackOrder(a, b)
            }
        }
    }

    // MARK: - Grouping

    private static func group(
        _ tracks: [MusicTrack],
        language: PlayerLanguage,
        key: (MusicTrack) -> String,
        title: (MusicTrack) -> String,
        subtitle: ([MusicTrack]) -> String?,
        order: (MusicTrack, MusicTrack) -> Bool
    ) -> [LibraryGroup] {
        var buckets: [String: [MusicTrack]] = [:]
        var firstSeen: [String] = []
        for t in tracks {
            let k = key(t)
            if buckets[k] == nil { firstSeen.append(k) }
            buckets[k, default: []].append(t)
        }
        return firstSeen.compactMap { k -> LibraryGroup? in
            guard let members = buckets[k]?.sorted(by: order), let first = members.first else { return nil }
            let name = title(first)
            let playable = members.contains(where: \.isPlayable)
            return LibraryGroup(
                id: k, title: name, subtitle: subtitle(members),
                trackIDs: members.map(\.id), isPlayable: playable,
                indexLetter: LibrarySort.indexLetter(name),
                source: members.contains { $0.source == .local } ? .local : .appleMusic
            )
        }
        .sorted { a, b in
            if a.title != b.title { return LibrarySort.precedes(a.title, b.title) }
            return a.id < b.id
        }
    }

    private static func collections(of kind: MediaKind, in tracks: [MusicTrack], language: PlayerLanguage) -> [LibraryGroup] {
        group(tracks.filter { $0.mediaKind == kind }, language: language,
              key: albumKey,
              title: { $0.displayAlbum(language) },
              subtitle: { $0.first?.displayAlbumArtist(language) },
              order: collectionOrder(kind))
    }

    private func groupTracks(_ groups: [LibraryGroup], _ key: String) -> [MusicTrack] {
        guard let g = groups.first(where: { $0.id == key }) else { return [] }
        return g.trackIDs.compactMap { byID[$0] }
    }
}
