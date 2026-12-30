import Foundation

// The nano 7 Music menu's Genres, Composers, Compilations, Genius and Genius Mixes,
// computed from the song lists the account backends and imported files give.
//
// Firmware evidence (1.1.2, docs/NANO7-PHONE-SKIN.md "Music 補齊"):
// - Music menu order from the OS menu resource: Now Playing, Genius Mixes, Playlists,
//   Artists, Albums, Songs, Genres, Composers, Compilations, Audiobooks, Podcasts, iTunes U.
// - The OS database creates "Unknown Genre" / "Unknown Composer" rows for songs without
//   one, with sort order 4294967295 (last).
// - `ComposerSelected_SingleAlbum` / `_MultiAlbum`: a composer with one album opens its
//   songs, with more opens the albums.
// - `genius_config.default_num_results` / `min_num_results`; the guide (p.23) says Genius
//   is unavailable when fewer than ten similar songs are in the library.

extension MusicEntry {
    var artistOrNil: String? { artist }
}

/// Text keys for comparing names: case, accents and outer spaces ignored.
enum PlayerName {
    static func key(_ s: String?) -> String {
        (s ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }
}

// MARK: - Genres, Composers, Compilations

public enum PlayerMusicBrowse {
    /// One row of the Genres, Composers or Compilations list (or a drill-down list).
    public struct Group: Identifiable, Hashable, Sendable {
        public var id: String
        public var title: String
        /// Album artist for an album row; nil otherwise.
        public var subtitle: String?
        /// The group's songs, in the order they play.
        public var songs: [MusicEntry]
        /// True for the "Unknown Genre" / "Unknown Composer" row.
        public var isUnknown: Bool

        public init(id: String, title: String, subtitle: String? = nil, songs: [MusicEntry], isUnknown: Bool = false) {
            self.id = id
            self.title = title
            self.subtitle = subtitle
            self.songs = songs
            self.isUnknown = isUnknown
        }

        /// Distinct albums in the group.
        public var albumCount: Int { Set(songs.map { PlayerName.key($0.album) }).count }
    }

    /// What tapping a composer opens (`ComposerSelected_SingleAlbum` / `_MultiAlbum`).
    public enum ComposerDrill: Equatable, Sendable {
        case songs([MusicEntry])
        case albums([Group])
    }

    /// The Genres list: one row per genre, A–Z; songs without a genre under `unknown`, last.
    public static func genres(_ songs: [MusicEntry], unknown: String) -> [Group] {
        grouped(songs.filter { $0.kind == .song }, prefix: "genre:", name: \.genre, unknown: unknown, order: albumOrder)
    }

    /// The Composers list, as Genres; a composer's songs in title order.
    public static func composers(_ songs: [MusicEntry], unknown: String) -> [Group] {
        grouped(songs.filter { $0.kind == .song }, prefix: "composer:", name: \.composer, unknown: unknown, order: titleOrder)
    }

    /// The Compilations list: albums whose songs are marked as part of a compilation,
    /// A–Z, each with its songs in disc/track order. Album artist under the title
    /// ("Various Artists" when the songs' artists differ).
    public static func compilations(_ songs: [MusicEntry], variousArtists: String) -> [Group] {
        albums(songs.filter { $0.kind == .song && $0.isCompilation == true }, prefix: "compilation:", variousArtists: variousArtists)
    }

    /// A genre opened: its artists A–Z, each with that artist's songs of the genre.
    public static func artists(in group: Group, unknownArtist: String) -> [Group] {
        grouped(group.songs, prefix: group.id + "/artist:", name: \.artistOrNil, unknown: unknownArtist, order: albumOrder)
    }

    /// A composer opened: one album → its songs; more → the albums.
    public static func drill(composer group: Group, variousArtists: String) -> ComposerDrill {
        let list = albums(group.songs, prefix: group.id + "/album:", variousArtists: variousArtists)
        return list.count <= 1 ? .songs(list.first?.songs ?? []) : .albums(list)
    }

    /// The songs of one album (title and artist of the playing song), in disc/track order:
    /// the Now Playing track list. Matches the album artist loosely: a compilation's songs
    /// have different artists, so any song of the same album with the same compilation
    /// flag counts; otherwise the artist must match.
    public static func albumTracks(album: String, artist: String, in songs: [MusicEntry]) -> [MusicEntry] {
        let a = PlayerName.key(album)
        guard !a.isEmpty else { return [] }
        let same = songs.filter { $0.kind == .song && PlayerName.key($0.album) == a }
        let compilation = same.contains { PlayerName.key($0.artist) == PlayerName.key(artist) && $0.isCompilation == true }
        let tracks = compilation ? same.filter { $0.isCompilation == true }
            : same.filter { PlayerName.key($0.artist) == PlayerName.key(artist) }
        return dedupe(tracks).sorted(by: trackOrder)
    }

    // MARK: Helpers

    static func albums(_ songs: [MusicEntry], prefix: String, variousArtists: String) -> [Group] {
        var buckets: [String: [MusicEntry]] = [:]
        for s in songs { buckets[PlayerName.key(s.album), default: []].append(s) }
        return buckets.map { key, members in
            let sorted = members.sorted(by: trackOrder)
            let artists = Set(members.map { PlayerName.key($0.artist) })
            let title = sorted.first?.album ?? ""
            return Group(id: prefix + key, title: title,
                         subtitle: artists.count > 1 ? variousArtists : sorted.first?.artist,
                         songs: sorted)
        }
        .sorted(by: groupOrder)
    }

    static func grouped(_ songs: [MusicEntry], prefix: String, name: KeyPath<MusicEntry, String?>, unknown: String,
                        order: (MusicEntry, MusicEntry) -> Bool) -> [Group] {
        var buckets: [String: [MusicEntry]] = [:]
        var titles: [String: String] = [:]
        for s in songs {
            let raw = (s[keyPath: name] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let k = PlayerName.key(raw)
            buckets[k, default: []].append(s)
            if titles[k] == nil { titles[k] = raw }
        }
        var known: [Group] = []
        var unknownGroup: Group?
        for (k, members) in buckets {
            let sorted = members.sorted(by: order)
            if k.isEmpty {
                unknownGroup = Group(id: prefix + "?", title: unknown, songs: sorted, isUnknown: true)
            } else {
                known.append(Group(id: prefix + k, title: titles[k] ?? k, songs: sorted))
            }
        }
        // The OS gives the unknown row sort order 4294967295: after every named one.
        return known.sorted(by: groupOrder) + (unknownGroup.map { [$0] } ?? [])
    }

    static func groupOrder(_ a: Group, _ b: Group) -> Bool {
        if a.title != b.title { return LibrarySort.precedes(a.title, b.title) }
        return a.id < b.id
    }

    static func titleOrder(_ a: MusicEntry, _ b: MusicEntry) -> Bool {
        if a.title != b.title { return LibrarySort.precedes(a.title, b.title) }
        return a.id < b.id
    }

    /// Disc, then track number (both missing last, as the watch's `MusicCatalog`), then title.
    static func trackOrder(_ a: MusicEntry, _ b: MusicEntry) -> Bool {
        let da = a.discNumber ?? Int.max, db = b.discNumber ?? Int.max
        if da != db { return da < db }
        let na = a.trackNumber ?? Int.max, nb = b.trackNumber ?? Int.max
        if na != nb { return na < nb }
        return titleOrder(a, b)
    }

    static func albumOrder(_ a: MusicEntry, _ b: MusicEntry) -> Bool {
        if PlayerName.key(a.album) != PlayerName.key(b.album) { return LibrarySort.precedes(a.album, b.album) }
        return trackOrder(a, b)
    }

    /// One entry per (title, artist, album): the device account and imported files can
    /// both hold the same song.
    static func dedupe(_ songs: [MusicEntry]) -> [MusicEntry] {
        var seen = Set<String>()
        return songs.filter { seen.insert(songKey($0)).inserted }
    }

    static func songKey(_ s: MusicEntry) -> String {
        PlayerName.key(s.title) + "\u{1F}" + PlayerName.key(s.artist)
    }
}

// MARK: - Genius

/// Genius playlists: "songs from your library that go great together" (guide p.22),
/// made from one seed song. iTunes' Genius data is gone, so similarity is computed
/// here from what the library knows (artist, genre, composer, album, year, play count),
/// optionally mixed with catalog songs the account's Apple Music API suggests.
public enum PlayerGenius {
    /// Songs in a new Genius playlist, seed included. iTunes' default (inferred: the
    /// value lived in the synced `genius_config.default_num_results`, not in firmware).
    public static let defaultCount = 25
    /// Guide p.23: Genius is unavailable when fewer than ten similar songs are found.
    public static let minimumSimilar = 10

    /// Which firmware screen a Genius request ends on.
    public enum Outcome: Hashable, Sendable {
        /// `MediaLists_GeniusPlaylist_Screen`: seed first, then the similar songs.
        case playlist([MusicEntry])
        /// `Genius_Error_Screen_NoGeniusInfoForTrack`: "Genius is unavailable for the selected song".
        case unavailableForSong
        /// `Genius_Error_Screen_NoGenius`: nothing to draw from (library too small, no catalog).
        case unavailable
    }

    /// How alike `candidate` is to `seed`; 0 means not related at all. Artist matters
    /// most, then genre, composer, album, era; play count only breaks near-ties.
    public static func score(_ candidate: MusicEntry, seed: MusicEntry, maxPlayCount: Int) -> Double {
        func same(_ a: String?, _ b: String?) -> Bool {
            let ka = PlayerName.key(a), kb = PlayerName.key(b)
            return !ka.isEmpty && ka == kb
        }
        var related = 0.0
        if same(candidate.artist, seed.artist) { related += 3 }
        if same(candidate.genre, seed.genre) { related += 2 }
        if same(candidate.composer, seed.composer) { related += 1.5 }
        guard related > 0 else { return 0 }
        var s = related
        if same(candidate.album, seed.album) { s += 0.5 }
        if let a = candidate.year, let b = seed.year { s += max(0, 1 - Double(abs(a - b)) / 10) }
        if maxPlayCount > 0, let p = candidate.playCount, p > 0 {
            s += 0.5 * log1p(Double(p)) / log1p(Double(maxPlayCount))
        }
        return s
    }

    /// The Genius playlist for `seed`.
    /// - `library`: every song the user has (account and imported).
    /// - `catalog`: songs the Apple Music catalog relates to the seed (similar artists'
    ///   top songs); empty when no account can ask. A catalog song already in the
    ///   library is used from the library.
    /// - `catalogAvailable`: an account could be asked (decides "unavailable" vs
    ///   "unavailable for this song" when the library is tiny).
    /// - `variation`: 0 for a new playlist; Refresh passes another number so near-equal
    ///   songs swap places and the playlist changes (iTunes' Refresh gave a new list).
    public static func playlist(seed: MusicEntry, library: [MusicEntry], catalog: [MusicEntry] = [],
                                catalogAvailable: Bool = false, count: Int = defaultCount,
                                variation: UInt64 = 0) -> Outcome {
        let songs = PlayerMusicBrowse.dedupe(library.filter { $0.kind == .song })
        if songs.count <= minimumSimilar && !catalogAvailable { return .unavailable }
        let seedKey = PlayerMusicBrowse.songKey(seed)
        let maxPlays = songs.compactMap(\.playCount).max() ?? 0
        let libraryKeys = Set(songs.map(PlayerMusicBrowse.songKey))

        var scored: [(MusicEntry, Double)] = songs.compactMap { s in
            guard PlayerMusicBrowse.songKey(s) != seedKey else { return nil }
            let v = score(s, seed: seed, maxPlayCount: maxPlays)
            return v > 0 ? (s, v + jitter(s.id, variation)) : nil
        }
        // Catalog songs are related by Apple Music itself: they count as related even
        // without shared tags, a little below a same-genre library song.
        var catalogSeen = Set<String>()
        for c in catalog where c.kind == .song {
            let k = PlayerMusicBrowse.songKey(c)
            guard k != seedKey, !libraryKeys.contains(k), catalogSeen.insert(k).inserted else { continue }
            scored.append((c, 1.5 + score(c, seed: seed, maxPlayCount: 0) * 0.25 + jitter(c.id, variation)))
        }
        scored.sort { a, b in
            if a.1 != b.1 { return a.1 > b.1 }
            if a.0.isLibrary != b.0.isLibrary { return a.0.isLibrary }
            return a.0.id < b.0.id
        }
        // Variety (inferred, like iTunes' Genius): at most 5 songs of the seed's artist
        // and 3 of any other artist, while other related songs are left.
        var perArtist: [String: Int] = [:]
        let seedArtist = PlayerName.key(seed.artist)
        var picked: [MusicEntry] = []
        for (s, _) in scored where picked.count < count - 1 {
            let a = PlayerName.key(s.artist)
            let cap = a == seedArtist ? 5 : 3
            guard perArtist[a, default: 0] < cap else { continue }
            perArtist[a, default: 0] += 1
            picked.append(s)
        }
        // A library with few artists still makes a full playlist: after the capped pass,
        // fill from the remaining related songs in score order.
        if picked.count < count - 1 {
            let taken = Set(picked.map(\.id))
            for (s, _) in scored where picked.count < count - 1 && !taken.contains(s.id) {
                picked.append(s)
            }
        }
        guard picked.count >= minimumSimilar else { return .unavailableForSong }
        return .playlist([seed] + spread(picked))
    }

    /// The library's copy of `seed` (same title and artist), which carries the genre,
    /// composer and play count Now Playing does not know; else `seed` itself.
    public static func resolve(_ seed: MusicEntry, in library: [MusicEntry]) -> MusicEntry {
        let k = PlayerMusicBrowse.songKey(seed)
        return library.first { $0.kind == .song && PlayerMusicBrowse.songKey($0) == k } ?? seed
    }

    /// 0 for variation 0; else a stable 0…0.6 from the song ID (FNV-1a), less than any
    /// tag's weight, so Refresh reorders near-ties but never lets an unrelated song in.
    static func jitter(_ id: String, _ variation: UInt64) -> Double {
        guard variation != 0 else { return 0 }
        var h: UInt64 = 0xcbf2_9ce4_8422_2325 ^ variation
        for b in id.utf8 { h = (h ^ UInt64(b)) &* 0x100_0000_01b3 }
        return Double(h % 1000) / 1000 * 0.6
    }

    /// Reorders so the same artist does not play twice in a row where avoidable,
    /// keeping the best-scored songs early.
    static func spread(_ songs: [MusicEntry]) -> [MusicEntry] {
        var rest = songs
        var out: [MusicEntry] = []
        while !rest.isEmpty {
            let last = out.last.map { PlayerName.key($0.artist) }
            let i = rest.firstIndex { PlayerName.key($0.artist) != last } ?? 0
            out.append(rest.remove(at: i))
        }
        return out
    }
}

/// A saved Genius playlist (guide p.23: "tap Save"; it keeps the seed's artist and
/// title; Refresh replaces it and the old one cannot be restored).
public struct PlayerSavedGenius: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var seed: MusicEntry
    public var songs: [MusicEntry]

    public init(id: String = UUID().uuidString, seed: MusicEntry, songs: [MusicEntry]) {
        self.id = id
        self.seed = seed
        self.songs = songs
    }

    /// Saving the same seed again replaces the earlier playlist; newest first.
    public static func saving(_ new: PlayerSavedGenius, into list: [PlayerSavedGenius]) -> [PlayerSavedGenius] {
        let k = PlayerMusicBrowse.songKey(new.seed)
        return [new] + list.filter { PlayerMusicBrowse.songKey($0.seed) != k }
    }
}

// MARK: - Genius Mixes

/// Genius Mixes: iTunes made up to 12 mixes of library songs that go together. Here a
/// mix is one genre with enough songs (inferred grouping; iTunes' own clustering is
/// unknown). Each play starts in a new random order (guide: "a different experience").
public struct PlayerGeniusMix: Identifiable, Equatable, Sendable {
    public var id: String
    /// "Rock Mix" (inferred: iTunes named mixes after their genre; no firmware string).
    public var name: String
    public var songs: [MusicEntry]
    /// Most-represented artists first.
    public var artists: [String]
    /// Up to four songs from different albums, for the 2×2 artwork
    /// (`GeniusMixes_MixGenerated_AlbumArt_UL/UR/LL/LR`).
    public var artworkSongs: [MusicEntry]

    public static let maxMixes = 12
    public static let minimumSongs = PlayerGenius.minimumSimilar

    public static func mixes(_ library: [MusicEntry]) -> [PlayerGeniusMix] {
        let songs = PlayerMusicBrowse.dedupe(library.filter { $0.kind == .song })
        let genres = PlayerMusicBrowse.genres(songs, unknown: "").filter { !$0.isUnknown && $0.songs.count >= minimumSongs }
        return genres
            .sorted { a, b in a.songs.count != b.songs.count ? a.songs.count > b.songs.count : PlayerMusicBrowse.groupOrder(a, b) }
            .prefix(maxMixes)
            .map { g in
                var counts: [String: (name: String, n: Int)] = [:]
                for s in g.songs where !s.artist.isEmpty {
                    let k = PlayerName.key(s.artist)
                    counts[k] = (s.artist, (counts[k]?.n ?? 0) + 1)
                }
                let artists = counts.values.sorted { $0.n != $1.n ? $0.n > $1.n : LibrarySort.precedes($0.name, $1.name) }.map(\.name)
                var albumsSeen = Set<String>()
                let art = g.songs.filter { albumsSeen.insert(PlayerName.key($0.album)).inserted }.prefix(4)
                return PlayerGeniusMix(id: g.id, name: "\(g.title) Mix", songs: g.songs, artists: artists, artworkSongs: Array(art))
            }
    }

    /// "Based on music by:" line two: the first three artists joined by the firmware's
    /// separator (0x0dad0cb2 ", "), then " & others" (0x0dad0cb3) when there are more.
    public static func artistLine(_ artists: [String], separator: String, others: String, limit: Int = 3) -> String {
        let shown = artists.prefix(limit).joined(separator: separator)
        return artists.count > limit ? shown + others : shown
    }
}

extension PlayerGeniusMix {
    /// Same mixes and order as `mixes(_: [MusicEntry])`, computed from the background
    /// library index: the folded title/artist keys and genre groups are already built,
    /// so only the dedupe check and the top genres' album keys do any work.
    public static func mixes(index: PlayerLibraryIndex) -> [PlayerGeniusMix] {
        let songs = index.songs
        var seen = Set<String>()
        seen.reserveCapacity(songs.count)
        var keep = [Bool](repeating: false, count: songs.count)
        for i in 0..<songs.count {
            let key = index.searchTitles[i] + "\u{1F}" + index.searchArtists[i]
            keep[i] = seen.insert(key).inserted
        }
        struct Candidate { var group: PlayerIndexedGroup; var members: [Int]; var title: String }
        var candidates: [Candidate] = []
        for g in index.genres where !g.isUnknown {
            let members = g.songIndices.filter { keep[$0] }
            guard members.count >= minimumSongs else { continue }
            candidates.append(Candidate(group: g, members: members, title: g.title))
        }
        candidates.sort { a, b in
            if a.members.count != b.members.count { return a.members.count > b.members.count }
            return PlayerLibraryIndex.groupOrder(a.group, b.group)
        }
        return candidates.prefix(maxMixes).map { c in
            var counts: [String: (name: String, n: Int)] = [:]
            for i in c.members {
                let s = songs[i]
                guard !s.artist.isEmpty else { continue }
                let k = PlayerName.key(s.artist)
                counts[k] = (s.artist, (counts[k]?.n ?? 0) + 1)
            }
            let artists = counts.values.sorted { $0.n != $1.n ? $0.n > $1.n : LibrarySort.precedes($0.name, $1.name) }.map(\.name)
            var albumsSeen = Set<String>()
            var art: [MusicEntry] = []
            for i in c.members {
                let s = songs[i]
                if albumsSeen.insert(PlayerName.key(s.album)).inserted {
                    art.append(s)
                    if art.count == 4 { break }
                }
            }
            return PlayerGeniusMix(id: c.group.id, name: "\(c.title) Mix", songs: c.members.map { songs[$0] },
                                  artists: artists, artworkSongs: art)
        }
    }
}


#if !CLIO_STORE
typealias Nano7Name = PlayerName
public typealias Nano7MusicBrowse = PlayerMusicBrowse
public typealias Nano7Genius = PlayerGenius
public typealias Nano7SavedGenius = PlayerSavedGenius
public typealias Nano7GeniusMix = PlayerGeniusMix
#endif
