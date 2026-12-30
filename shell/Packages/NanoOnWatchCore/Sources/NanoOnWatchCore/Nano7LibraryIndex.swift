import Foundation
#if canImport(Darwin)
import Darwin
#endif

// Ticket H: the background-built library index that Music reads instead of
// sorting and grouping 50,000 songs on the main thread every time a screen opens.
//
// One index holds the Songs list (sorted in the nano's order), the Genres,
// Composers and Compilations groups (as indices into `songs`, not copies),
// precomputed A–Z sections for O(1) index-bar jumps, and folded search keys for
// keystroke-speed local search. It is Codable and cached to a file; a changed
// library is patched incrementally from the previous index.

/// What changed since an index was built: count, latest add date and a content
/// hash over the song fields that screens show.
public struct PlayerLibrarySignature: Codable, Equatable, Hashable, Sendable {
    public var songCount: Int
    public var latestAddedAt: Date?
    public var contentHash: UInt64

    public init(songCount: Int = 0, latestAddedAt: Date? = nil, contentHash: UInt64 = 0) {
        self.songCount = songCount
        self.latestAddedAt = latestAddedAt
        self.contentHash = contentHash
    }

    public init(songs: [MusicEntry]) {
        var latest: Date?
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for s in songs {
            if let d = s.libraryAddedAt, latest == nil || d > latest! { latest = d }
            var h: UInt64 = 0xcbf2_9ce4_8422_2325
            func mix(_ v: Int) {
                h ^= UInt64(bitPattern: Int64(v))
                h = h &* 0x100_0000_01b3
            }
            func mix(_ text: String) {
                for b in text.utf8 { h = (h ^ UInt64(b)) &* 0x100_0000_01b3 }
                h = (h ^ 0x1F) &* 0x100_0000_01b3
            }
            mix(s.kind.rawValue)
            mix(s.id)
            mix(s.title)
            mix(s.artist)
            mix(s.album)
            mix(s.genre ?? "")
            mix(s.composer ?? "")
            mix(s.year ?? Int.min)
            mix(s.playCount ?? Int.min)
            mix(s.trackNumber ?? Int.min)
            mix(s.discNumber ?? Int.min)
            mix(s.durationMs ?? Int.min)
            mix(s.isCompilation == true ? 1 : 0)
            mix(s.isDownloaded == true ? 1 : s.isDownloaded == false ? 0 : 2)
            mix(s.artworkTemplate ?? "")
            // Order-independent combine so the signature does not depend on fetch order.
            hash = hash &+ h
        }
        self.songCount = songs.count
        self.latestAddedAt = latest
        self.contentHash = hash
    }
}

/// A row of the Genres, Composers, Compilations, Artists or Albums lists. Its songs
/// are indices into `PlayerLibraryIndex.songs`, so the groups share one copy of the
/// entries instead of duplicating 50,000 structs per dimension.
public struct PlayerIndexedGroup: Identifiable, Hashable, Codable, Sendable {
    public var id: String
    public var title: String
    public var subtitle: String?
    public var isUnknown: Bool
    /// Indices into the index's sorted `songs`, in the group's play order.
    public var songIndices: [Int]

    public init(id: String, title: String, subtitle: String? = nil, isUnknown: Bool = false, songIndices: [Int]) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.isUnknown = isUnknown
        self.songIndices = songIndices
    }

    public var songCount: Int { songIndices.count }
}

/// Folded UTF-8 keys packed into one buffer with per-string offsets, for C-speed
/// substring search without allocating or re-folding on every keystroke.
public struct PlayerSearchBlob: Equatable, Sendable {
    public var bytes: Data
    /// `count + 1` boundaries into `bytes`.
    public var offsets: [UInt32]

    public init(strings: [String] = []) {
        var data = Data()
        data.reserveCapacity(strings.reduce(0) { $0 + $1.utf8.count })
        var offs: [UInt32] = []
        offs.reserveCapacity(strings.count + 1)
        offs.append(0)
        for s in strings {
            data.append(contentsOf: s.utf8)
            offs.append(UInt32(data.count))
        }
        self.bytes = data
        self.offsets = offs
    }

    public var count: Int { max(0, offsets.count - 1) }
}

public struct PlayerLibraryIndex: Equatable, Sendable {
    public static let schemaVersion = 1

    public let version: Int
    public let signature: PlayerLibrarySignature
    /// Songs only, sorted in the nano's list order (leading The/A/An ignored, A–Z
    /// first, numbers and symbols last: `LibrarySort.precedes`).
    public let songs: [MusicEntry]
    public let genres: [PlayerIndexedGroup]
    public let composers: [PlayerIndexedGroup]
    public let compilations: [PlayerIndexedGroup]
    public let songSections: [LibraryIndexSection]
    public let genreSections: [LibraryIndexSection]
    public let composerSections: [LibraryIndexSection]
    public let compilationSections: [LibraryIndexSection]
    /// Folded search keys, parallel to `songs`, and their packed byte form.
    public let searchTitles: [String]
    public let searchArtists: [String]
    public let searchAlbums: [String]
    public let searchTitleBlob: PlayerSearchBlob
    public let searchArtistBlob: PlayerSearchBlob
    public let searchAlbumBlob: PlayerSearchBlob

    public static let empty = PlayerLibraryIndex(signature: .init(), songs: [], genres: [], composers: [],
                                                compilations: [], songSections: [], genreSections: [],
                                                composerSections: [], compilationSections: [],
                                                searchTitles: [], searchArtists: [], searchAlbums: [])

    public init(version: Int = PlayerLibraryIndex.schemaVersion, signature: PlayerLibrarySignature, songs: [MusicEntry],
                genres: [PlayerIndexedGroup], composers: [PlayerIndexedGroup], compilations: [PlayerIndexedGroup],
                songSections: [LibraryIndexSection], genreSections: [LibraryIndexSection],
                composerSections: [LibraryIndexSection], compilationSections: [LibraryIndexSection],
                searchTitles: [String], searchArtists: [String], searchAlbums: [String],
                searchTitleBlob: PlayerSearchBlob? = nil, searchArtistBlob: PlayerSearchBlob? = nil,
                searchAlbumBlob: PlayerSearchBlob? = nil) {
        self.version = version
        self.signature = signature
        self.songs = songs
        self.genres = genres
        self.composers = composers
        self.compilations = compilations
        self.songSections = songSections
        self.genreSections = genreSections
        self.composerSections = composerSections
        self.compilationSections = compilationSections
        self.searchTitles = searchTitles
        self.searchArtists = searchArtists
        self.searchAlbums = searchAlbums
        self.searchTitleBlob = searchTitleBlob ?? PlayerSearchBlob(strings: searchTitles)
        self.searchArtistBlob = searchArtistBlob ?? PlayerSearchBlob(strings: searchArtists)
        self.searchAlbumBlob = searchAlbumBlob ?? PlayerSearchBlob(strings: searchAlbums)
    }

    public var songCount: Int { songs.count }

    // MARK: Resolving groups back to entries

    public func entries(in group: PlayerIndexedGroup) -> [MusicEntry] {
        group.songIndices.lazy.filter { self.songs.indices.contains($0) }.map { self.songs[$0] }
    }

    public func browseGroup(_ group: PlayerIndexedGroup) -> PlayerMusicBrowse.Group {
        PlayerMusicBrowse.Group(id: group.id, title: group.title, subtitle: group.subtitle,
                               songs: entries(in: group), isUnknown: group.isUnknown)
    }

    // MARK: Search

    /// Local library search over titles, artists and albums. Title matches rank first
    /// (prefix before contains), then artist, then album; ties keep list order. Runs
    /// directly on packed UTF-8 keys (memmem / memcmp), so a keystroke on 50,000
    /// songs stays well under 100 ms even in a debug build.
    public func search(_ term: String, limit: Int = 50) -> [MusicEntry] {
        let qString = PlayerName.key(term)
        guard !qString.isEmpty, limit > 0, songs.count > 0 else { return [] }
        let q = Array(qString.utf8)
        let n = min(songs.count, min(searchTitleBlob.count, min(searchArtistBlob.count, searchAlbumBlob.count)))
        guard n > 0 else { return [] }
        let titleBlob = searchTitleBlob, artistBlob = searchArtistBlob, albumBlob = searchAlbumBlob
        var best: [(score: Int, index: Int)] = []
        best.reserveCapacity(limit + 1)
        titleBlob.bytes.withUnsafeBytes { (tRaw: UnsafeRawBufferPointer) in
            artistBlob.bytes.withUnsafeBytes { (aRaw: UnsafeRawBufferPointer) in
                albumBlob.bytes.withUnsafeBytes { (lRaw: UnsafeRawBufferPointer) in
                    let tp = tRaw.bindMemory(to: UInt8.self).baseAddress
                    let ap = aRaw.bindMemory(to: UInt8.self).baseAddress
                    let lp = lRaw.bindMemory(to: UInt8.self).baseAddress
                    let tOff = titleBlob.offsets, aOff = artistBlob.offsets, lOff = albumBlob.offsets
                    q.withUnsafeBufferPointer { qBuf in
                        guard let qp = qBuf.baseAddress else { return }
                        let qLen = qBuf.count
                        @inline(__always) func starts(_ base: UnsafePointer<UInt8>?, _ from: Int, _ to: Int) -> Bool {
                            guard let base, to - from >= qLen else { return false }
                            return memcmp(base + from, qp, qLen) == 0
                        }
                        @inline(__always) func contains(_ base: UnsafePointer<UInt8>?, _ from: Int, _ to: Int) -> Bool {
                            guard let base, to - from >= qLen else { return false }
                            #if canImport(Darwin)
                            return memmem(base + from, to - from, qp, qLen) != nil
                            #else
                            return true
                            #endif
                        }
                        for i in 0..<n {
                            var score = 99
                            let ts = Int(tOff[i]), te = Int(tOff[i + 1])
                            if starts(tp, ts, te) { score = 0 }
                            else if contains(tp, ts, te) { score = 1 }
                            else {
                                let as_ = Int(aOff[i]), ae = Int(aOff[i + 1])
                                if starts(ap, as_, ae) { score = 2 }
                                else if contains(ap, as_, ae) { score = 3 }
                                else {
                                    let ls = Int(lOff[i]), le = Int(lOff[i + 1])
                                    if contains(lp, ls, le) { score = 4 }
                                }
                            }
                            guard score < 99 else { continue }
                            if best.count == limit && score >= best[best.count - 1].score { continue }
                            var at = best.count
                            while at > 0 && best[at - 1].score > score { at -= 1 }
                            best.insert((score, i), at: at)
                            if best.count > limit { best.removeLast() }
                        }
                    }
                }
            }
        }
        return best.map { songs[$0.index] }
    }

    // MARK: Sorting attributes

    struct SortAttrs: Equatable, Sendable {
        let letter: Int
        let key: String
        let raw: String
    }

    enum GroupSort { case album, title, track }

    static func attrs(_ raw: String) -> SortAttrs {
        let key = LibrarySort.sortKey(raw)
        return SortAttrs(letter: letterIndex(key), key: key, raw: raw)
    }

    static func letterIndex(_ key: String) -> Int {
        guard let first = key.unicodeScalars.first else { return 26 }
        let upper = String(Character(first)).uppercased()
        guard upper.count == 1, let sc = upper.unicodeScalars.first, sc.value >= 65, sc.value <= 90 else { return 26 }
        return Int(sc.value - 65)
    }

    static func precedes(_ a: SortAttrs, _ b: SortAttrs) -> Bool {
        if a.letter != b.letter { return a.letter < b.letter }
        switch a.key.compare(b.key, options: [.numeric, .literal]) {
        case .orderedAscending: return true
        case .orderedDescending: return false
        case .orderedSame: return a.raw < b.raw
        }
    }

    // MARK: Building

    /// Full build from any song entries (non-songs are ignored). Pure and safe to
    /// call off the main thread.
    public static func build(songs input: [MusicEntry], unknownGenre: String = "Unknown Genre",
                             unknownComposer: String = "Unknown Composer",
                             variousArtists: String = "Various Artists") -> PlayerLibraryIndex {
        let raw = input.filter { $0.kind == .song }
        // Titles keep the spelling of the first song seen in the input order (like
        // PlayerMusicBrowse.grouped), not the first song in the sorted list.
        var genreTitles: [String: String] = [:]
        var composerTitles: [String: String] = [:]
        for s in raw {
            let g = (s.genre ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let gk = PlayerName.key(s.genre)
            if !gk.isEmpty && genreTitles[gk] == nil { genreTitles[gk] = g }
            let c = (s.composer ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let ck = PlayerName.key(s.composer)
            if !ck.isEmpty && composerTitles[ck] == nil { composerTitles[ck] = c }
        }
        // Sort with precomputed fold keys: one fold per title instead of one per
        // comparison (the old path folded rows of strings inside every comparator).
        var pending: [(entry: MusicEntry, title: SortAttrs, album: SortAttrs)] = []
        pending.reserveCapacity(raw.count)
        for s in raw { pending.append((s, attrs(s.title), attrs(s.album))) }
        pending.sort { a, b in
            if a.title.raw != b.title.raw { return precedes(a.title, b.title) }
            return a.entry.id < b.entry.id
        }
        let songs = pending.map(\.entry)
        let signature = PlayerLibrarySignature(songs: songs)
        let keys = SongKeys(songs: songs, titleAttrs: pending.map(\.title), albumAttrs: pending.map(\.album))

        let genres = makeNamedGroups(songs: songs, keys: keys, prefix: "genre:", unknown: unknownGenre,
                                     sort: .album, rawTitles: genreTitles)
        let composers = makeNamedGroups(songs: songs, keys: keys, prefix: "composer:", unknown: unknownComposer,
                                        sort: .title, rawTitles: composerTitles)
        let compilations = makeCompilations(songs: songs, keys: keys, variousArtists: variousArtists)

        return PlayerLibraryIndex(
            signature: signature, songs: songs, genres: genres, composers: composers, compilations: compilations,
            songSections: sections(forSortedTitles: songs.map(\.title)),
            genreSections: sections(forSortedTitles: genres.map(\.title)),
            composerSections: sections(forSortedTitles: composers.map(\.title)),
            compilationSections: sections(forSortedTitles: compilations.map(\.title)),
            searchTitles: keys.title, searchArtists: keys.artist, searchAlbums: keys.album)
    }

    /// Patches `previous` for a changed library. Unchanged songs keep their group
    /// membership and folded search keys; only added, removed and edited songs are
    /// folded and re-slotted. Falls back to a full build for a large churn.
    public static func incremental(from previous: PlayerLibraryIndex, songs input: [MusicEntry],
                                   unknownGenre: String = "Unknown Genre",
                                   unknownComposer: String = "Unknown Composer",
                                   variousArtists: String = "Various Artists") -> PlayerLibraryIndex {
        let newRaw = input.filter { $0.kind == .song }
        let newSignature = PlayerLibrarySignature(songs: newRaw)
        if newSignature == previous.signature, previous.version == schemaVersion,
           newRaw.count == previous.songs.count { return previous }
        let oldSongs = previous.songs
        let churnLimit = max(2_000, oldSongs.count / 4)
        var newByID: [String: MusicEntry] = [:]
        newByID.reserveCapacity(newRaw.count)
        for s in newRaw where newByID[s.id] == nil { newByID[s.id] = s }
        // Duplicate IDs are not expected; fall back to a full build rather than guess.
        if newByID.count != newRaw.count {
            return build(songs: newRaw, unknownGenre: unknownGenre, unknownComposer: unknownComposer,
                         variousArtists: variousArtists)
        }
        let oldIDs = Set(oldSongs.map(\.id))
        var changedNewEntries: [MusicEntry] = []
        changedNewEntries.reserveCapacity(64)
        var staleOld = [Bool](repeating: false, count: oldSongs.count)
        for i in 0..<oldSongs.count {
            let old = oldSongs[i]
            guard let new = newByID[old.id] else { staleOld[i] = true; continue }  // removed
            if new != old {
                staleOld[i] = true
                changedNewEntries.append(new)  // edited
            }
        }
        for s in newRaw where !oldIDs.contains(s.id) { changedNewEntries.append(s) }  // added
        if staleOld.filter({ $0 }).count > churnLimit || changedNewEntries.count > churnLimit {
            return build(songs: newRaw, unknownGenre: unknownGenre, unknownComposer: unknownComposer,
                         variousArtists: variousArtists)
        }
        if staleOld.isEmpty && changedNewEntries.isEmpty { return previous }

        // New sorted song list: unchanged entries in old order, merged with added/changed.
        var mergedBase: [MusicEntry] = []
        mergedBase.reserveCapacity(oldSongs.count)
        for i in 0..<oldSongs.count where !staleOld[i] { mergedBase.append(oldSongs[i]) }
        let inserted = changedNewEntries.sorted(by: entryOrder)
        var songs: [MusicEntry] = []
        songs.reserveCapacity(mergedBase.count + inserted.count)
        var ia = 0, ib = 0
        while ia < mergedBase.count && ib < inserted.count {
            if entryOrder(mergedBase[ia], inserted[ib]) { songs.append(mergedBase[ia]); ia += 1 }
            else { songs.append(inserted[ib]); ib += 1 }
        }
        if ia < mergedBase.count { songs.append(contentsOf: mergedBase[ia...]) }
        if ib < inserted.count { songs.append(contentsOf: inserted[ib...]) }

        var newIndexByID: [String: Int] = [:]
        newIndexByID.reserveCapacity(songs.count)
        for (i, s) in songs.enumerated() where newIndexByID[s.id] == nil { newIndexByID[s.id] = i }
        var oldToNew = [Int](repeating: -1, count: oldSongs.count)
        for i in 0..<oldSongs.count where !staleOld[i] {
            oldToNew[i] = newIndexByID[oldSongs[i].id] ?? -1
        }
        var addedWithIndex: [(index: Int, entry: MusicEntry)] = []
        addedWithIndex.reserveCapacity(changedNewEntries.count)
        for e in changedNewEntries {
            if let i = newIndexByID[e.id] { addedWithIndex.append((i, e)) }
        }
        let addedKeys = SongKeys(songs: addedWithIndex.map(\.entry))

        let genres = patchNamedGroups(previous.genres, songs: songs, oldToNew: oldToNew, staleOld: staleOld,
                                      added: addedWithIndex, addedKeys: addedKeys.genre, prefix: "genre:",
                                      unknown: unknownGenre, sort: .album)
        let composers = patchNamedGroups(previous.composers, songs: songs, oldToNew: oldToNew, staleOld: staleOld,
                                         added: addedWithIndex, addedKeys: addedKeys.composer, prefix: "composer:",
                                         unknown: unknownComposer, sort: .title)
        let compilations = patchCompilations(previous.compilations, songs: songs, oldToNew: oldToNew,
                                             staleOld: staleOld, added: addedWithIndex, addedKeys: addedKeys,
                                             variousArtists: variousArtists)

        // Patch the folded search arrays in the same order as `songs`.
        var titles = [String](repeating: "", count: songs.count)
        var artists = [String](repeating: "", count: songs.count)
        var albums = [String](repeating: "", count: songs.count)
        for i in 0..<oldSongs.count where !staleOld[i] {
            let n = oldToNew[i]
            guard n >= 0, n < songs.count else { continue }
            titles[n] = previous.searchTitles[i]
            artists[n] = previous.searchArtists[i]
            albums[n] = previous.searchAlbums[i]
        }
        for (k, e) in addedWithIndex.enumerated() {
            guard k < addedKeys.title.count else { continue }
            let n = e.index
            guard n < songs.count else { continue }
            titles[n] = addedKeys.title[k]
            artists[n] = addedKeys.artist[k]
            albums[n] = addedKeys.album[k]
        }

        return PlayerLibraryIndex(
            signature: newSignature, songs: songs, genres: genres, composers: composers, compilations: compilations,
            songSections: sections(forSortedTitles: songs.map(\.title)),
            genreSections: sections(forSortedTitles: genres.map(\.title)),
            composerSections: sections(forSortedTitles: composers.map(\.title)),
            compilationSections: sections(forSortedTitles: compilations.map(\.title)),
            searchTitles: titles, searchArtists: artists, searchAlbums: albums)
    }

    // MARK: Comparators on entries (small lists) and on indexed arrays (large lists)

    static func entryOrder(_ a: MusicEntry, _ b: MusicEntry) -> Bool {
        if a.title != b.title { return LibrarySort.precedes(a.title, b.title) }
        return a.id < b.id
    }

    static func groupOrder(_ a: PlayerIndexedGroup, _ b: PlayerIndexedGroup) -> Bool {
        if a.isUnknown != b.isUnknown { return !a.isUnknown }  // Unknown Genre/Composer always last
        if a.title != b.title { return LibrarySort.precedes(a.title, b.title) }
        return a.id < b.id
    }

    static func sections(forSortedTitles titles: [String]) -> [LibraryIndexSection] {
        var out: [LibraryIndexSection] = []
        out.reserveCapacity(27)
        for (row, title) in titles.enumerated() {
            let letter = LibrarySort.indexLetter(title)
            if out.last?.letter != letter {
                out.append(LibraryIndexSection(letter: letter, firstRow: row))
            }
        }
        return out
    }

    // MARK: Group construction

    /// Folded keys and sort attributes per song, computed once per build/update.
    struct SongKeys {
        let title: [String]
        let artist: [String]
        let album: [String]
        let genre: [String]
        let composer: [String]
        let titleAttrs: [SortAttrs]
        let albumAttrs: [SortAttrs]
        let compilable: [Bool]

        init(songs: [MusicEntry], titleAttrs: [SortAttrs]? = nil, albumAttrs: [SortAttrs]? = nil) {
            var title: [String] = []; title.reserveCapacity(songs.count)
            var artist: [String] = []; artist.reserveCapacity(songs.count)
            var album: [String] = []; album.reserveCapacity(songs.count)
            var genre: [String] = []; genre.reserveCapacity(songs.count)
            var composer: [String] = []; composer.reserveCapacity(songs.count)
            var compilable: [Bool] = []; compilable.reserveCapacity(songs.count)
            let tAttrs = titleAttrs ?? songs.map { PlayerLibraryIndex.attrs($0.title) }
            let aAttrs = albumAttrs ?? songs.map { PlayerLibraryIndex.attrs($0.album) }
            for (i, s) in songs.enumerated() {
                title.append(PlayerName.key(s.title))
                artist.append(PlayerName.key(s.artist))
                album.append(PlayerName.key(s.album))
                genre.append(PlayerName.key(s.genre))
                composer.append(PlayerName.key(s.composer))
                compilable.append(s.isCompilation == true)
            }
            self.title = title; self.artist = artist; self.album = album
            self.genre = genre; self.composer = composer
            self.titleAttrs = tAttrs; self.albumAttrs = aAttrs; self.compilable = compilable
        }
    }

    static func titleOrderIdx(_ i: Int, _ j: Int, songs: [MusicEntry], keys: SongKeys) -> Bool {
        let a = keys.titleAttrs[i], b = keys.titleAttrs[j]
        if a.raw != b.raw { return precedes(a, b) }
        return songs[i].id < songs[j].id
    }

    static func trackOrderIdx(_ i: Int, _ j: Int, songs: [MusicEntry], keys: SongKeys) -> Bool {
        let da = songs[i].discNumber ?? Int.max, db = songs[j].discNumber ?? Int.max
        if da != db { return da < db }
        let na = songs[i].trackNumber ?? Int.max, nb = songs[j].trackNumber ?? Int.max
        if na != nb { return na < nb }
        return titleOrderIdx(i, j, songs: songs, keys: keys)
    }

    static func albumOrderIdx(_ i: Int, _ j: Int, songs: [MusicEntry], keys: SongKeys) -> Bool {
        if keys.album[i] != keys.album[j] { return precedes(keys.albumAttrs[i], keys.albumAttrs[j]) }
        return trackOrderIdx(i, j, songs: songs, keys: keys)
    }

    /// Sorts global song indices for a group. With `globalKeys` the attributes are
    /// shared; without it (incremental patch) only this group's members are folded.
    static func reorder(_ indices: [Int], songs: [MusicEntry], globalKeys: SongKeys?, sort: GroupSort) -> [Int] {
        if indices.count < 2 { return indices }
        func compare(_ i: Int, _ j: Int, _ s: [MusicEntry], _ k: SongKeys) -> Bool {
            switch sort {
            case .album: albumOrderIdx(i, j, songs: s, keys: k)
            case .title: titleOrderIdx(i, j, songs: s, keys: k)
            case .track: trackOrderIdx(i, j, songs: s, keys: k)
            }
        }
        if let globalKeys {
            return indices.sorted { compare($0, $1, songs, globalKeys) }
        }
        let localSongs = indices.map { songs[$0] }
        let localKeys = SongKeys(songs: localSongs)
        let order = (0..<indices.count).sorted { compare($0, $1, localSongs, localKeys) }
        return order.map { indices[$0] }
    }

    static func makeNamedGroups(songs: [MusicEntry], keys: SongKeys, prefix: String, unknown: String,
                                sort: GroupSort, rawTitles: [String: String] = [:]) -> [PlayerIndexedGroup] {
        var buckets: [String: [Int]] = [:]
        for i in 0..<songs.count {
            let k = fieldKey(keys, prefix: prefix, index: i)
            buckets[k, default: []].append(i)
        }
        var known: [PlayerIndexedGroup] = []
        known.reserveCapacity(buckets.count)
        var unknownGroup: PlayerIndexedGroup?
        for (k, members) in buckets {
            let sorted = reorder(members, songs: songs, globalKeys: keys, sort: sort)
            if k.isEmpty {
                unknownGroup = PlayerIndexedGroup(id: prefix + "?", title: unknown, isUnknown: true, songIndices: sorted)
            } else {
                let title = rawTitles[k] ?? rawTitle(for: prefix, entry: songs[members[0]])
                known.append(PlayerIndexedGroup(id: prefix + k, title: title, songIndices: sorted))
            }
        }
        known.sort(by: groupOrder)
        if let u = unknownGroup { known.append(u) }
        return known
    }

    static func fieldKey(_ keys: SongKeys, prefix: String, index: Int) -> String {
        switch prefix {
        case "genre:": keys.genre[index]
        case "composer:": keys.composer[index]
        default: keys.title[index]
        }
    }

    static func makeCompilations(songs: [MusicEntry], keys: SongKeys, variousArtists: String) -> [PlayerIndexedGroup] {
        var buckets: [String: [Int]] = [:]
        for i in 0..<songs.count where keys.compilable[i] { buckets[keys.album[i], default: []].append(i) }
        var out: [PlayerIndexedGroup] = []
        out.reserveCapacity(buckets.count)
        for (k, members) in buckets {
            let sorted = reorder(members, songs: songs, globalKeys: keys, sort: .track)
            let first = songs[sorted[0]]
            let artists = Set(members.map { keys.artist[$0] })
            let subtitle = artists.count > 1 ? variousArtists : first.artist
            out.append(PlayerIndexedGroup(id: "compilation:" + k,
                                         title: first.album.trimmingCharacters(in: .whitespacesAndNewlines),
                                         subtitle: subtitle, songIndices: sorted))
        }
        out.sort(by: groupOrder)
        return out
    }

    /// Reuses unchanged groups (remapping indices) and only re-slots added/changed songs.
    static func patchNamedGroups(_ old: [PlayerIndexedGroup], songs: [MusicEntry], oldToNew: [Int],
                                 staleOld: [Bool], added: [(index: Int, entry: MusicEntry)],
                                 addedKeys: [String], prefix: String, unknown: String,
                                 sort: GroupSort) -> [PlayerIndexedGroup] {
        var byID: [String: PlayerIndexedGroup] = [:]
        byID.reserveCapacity(old.count + 64)
        var touched = Set<String>()
        for g in old {
            var mapped: [Int] = []
            mapped.reserveCapacity(g.songIndices.count)
            for oldIdx in g.songIndices {
                guard oldIdx >= 0, oldIdx < oldToNew.count, !staleOld[oldIdx] else { touched.insert(g.id); continue }
                let n = oldToNew[oldIdx]
                if n >= 0 { mapped.append(n) } else { touched.insert(g.id) }
            }
            if mapped.isEmpty && !g.isUnknown { continue }
            byID[g.id] = PlayerIndexedGroup(id: g.id, title: g.title, subtitle: g.subtitle,
                                           isUnknown: g.isUnknown, songIndices: mapped)
        }
        for (k, item) in added.enumerated() {
            let key = addedKeys[k].trimmingCharacters(in: .whitespacesAndNewlines)
            let id = key.isEmpty ? prefix + "?" : prefix + key
            touched.insert(id)
            if var g = byID[id] {
                g.songIndices.append(item.index)
                byID[id] = g
            } else {
                let title = key.isEmpty ? unknown : rawTitle(for: prefix, entry: item.entry)
                byID[id] = PlayerIndexedGroup(id: id, title: title, isUnknown: key.isEmpty, songIndices: [item.index])
            }
        }
        for id in touched {
            guard var g = byID[id] else { continue }
            g.songIndices = reorder(g.songIndices, songs: songs, globalKeys: nil, sort: sort)
            if !g.isUnknown && g.songIndices.isEmpty { byID[id] = nil } else { byID[id] = g }
        }
        var out = Array(byID.values)
        out.sort(by: groupOrder)
        return out
    }

    static func patchCompilations(_ old: [PlayerIndexedGroup], songs: [MusicEntry], oldToNew: [Int],
                                  staleOld: [Bool], added: [(index: Int, entry: MusicEntry)], addedKeys: SongKeys,
                                  variousArtists: String) -> [PlayerIndexedGroup] {
        var byID: [String: PlayerIndexedGroup] = [:]
        var touched = Set<String>()
        for g in old {
            var mapped: [Int] = []
            mapped.reserveCapacity(g.songIndices.count)
            for oldIdx in g.songIndices {
                guard oldIdx >= 0, oldIdx < oldToNew.count, !staleOld[oldIdx] else { touched.insert(g.id); continue }
                let n = oldToNew[oldIdx]
                if n >= 0 { mapped.append(n) } else { touched.insert(g.id) }
            }
            if mapped.isEmpty { continue }
            byID[g.id] = PlayerIndexedGroup(id: g.id, title: g.title, subtitle: g.subtitle, songIndices: mapped)
        }
        for (k, item) in added.enumerated() where addedKeys.compilable[k] {
            let id = "compilation:" + addedKeys.album[k]
            touched.insert(id)
            if var g = byID[id] {
                g.songIndices.append(item.index)
                byID[id] = g
            } else {
                byID[id] = PlayerIndexedGroup(id: id,
                                             title: item.entry.album.trimmingCharacters(in: .whitespacesAndNewlines),
                                             songIndices: [item.index])
            }
        }
        for id in touched {
            guard var g = byID[id] else { continue }
            g.songIndices = reorder(g.songIndices, songs: songs, globalKeys: nil, sort: .track)
            if g.songIndices.isEmpty { byID[id] = nil; continue }
            let artists = Set(g.songIndices.map { PlayerName.key(songs[$0].artist) })
            let first = songs[g.songIndices[0]]
            g.subtitle = artists.count > 1 ? variousArtists : first.artist
            byID[id] = g
        }
        var out = Array(byID.values)
        out.sort(by: groupOrder)
        return out
    }
}

private func rawTitle(for prefix: String, entry: MusicEntry) -> String {
    switch prefix {
    case "genre:": (entry.genre ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    case "composer:": (entry.composer ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    default: entry.title
    }
}

// MARK: - Codable cache

extension PlayerLibraryIndex: Codable {
    private enum CodingKeys: String, CodingKey {
        case version, signature, songs, genres, composers, compilations
        case songSections, genreSections, composerSections, compilationSections
        case searchTitles, searchArtists, searchAlbums
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let version = try c.decode(Int.self, forKey: .version)
        guard version == Self.schemaVersion else {
            throw DecodingError.dataCorruptedError(forKey: .version, in: c, debugDescription: "index schema \(version)")
        }
        self.init(version: version,
                  signature: try c.decode(PlayerLibrarySignature.self, forKey: .signature),
                  songs: try c.decode([MusicEntry].self, forKey: .songs),
                  genres: try c.decode([PlayerIndexedGroup].self, forKey: .genres),
                  composers: try c.decode([PlayerIndexedGroup].self, forKey: .composers),
                  compilations: try c.decode([PlayerIndexedGroup].self, forKey: .compilations),
                  songSections: try c.decode([LibraryIndexSection].self, forKey: .songSections),
                  genreSections: try c.decode([LibraryIndexSection].self, forKey: .genreSections),
                  composerSections: try c.decode([LibraryIndexSection].self, forKey: .composerSections),
                  compilationSections: try c.decode([LibraryIndexSection].self, forKey: .compilationSections),
                  searchTitles: try c.decode([String].self, forKey: .searchTitles),
                  searchArtists: try c.decode([String].self, forKey: .searchArtists),
                  searchAlbums: try c.decode([String].self, forKey: .searchAlbums))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        try c.encode(signature, forKey: .signature)
        try c.encode(songs, forKey: .songs)
        try c.encode(genres, forKey: .genres)
        try c.encode(composers, forKey: .composers)
        try c.encode(compilations, forKey: .compilations)
        try c.encode(songSections, forKey: .songSections)
        try c.encode(genreSections, forKey: .genreSections)
        try c.encode(composerSections, forKey: .composerSections)
        try c.encode(compilationSections, forKey: .compilationSections)
        try c.encode(searchTitles, forKey: .searchTitles)
        try c.encode(searchArtists, forKey: .searchArtists)
        try c.encode(searchAlbums, forKey: .searchAlbums)
    }

    /// Binary property list: compact and much faster to read/write than JSON for
    /// 50,000 entries. The packed search blobs are rebuilt on decode (a byte copy,
    /// no refolding).
    public func encoded() throws -> Data {
        let e = PropertyListEncoder()
        e.outputFormat = .binary
        return try e.encode(self)
    }

    public static func decode(_ data: Data) throws -> PlayerLibraryIndex {
        try PropertyListDecoder().decode(PlayerLibraryIndex.self, from: data)
    }
}

/// The on-disk cache of the index file.
public struct PlayerLibraryIndexFileStore: Sendable {
    public let url: URL

    public init(url: URL) { self.url = url }

    public init(directory: URL, name: String = "library-index.plist") {
        self.url = directory.appendingPathComponent(name)
    }

    /// Loads the cached index when its schema and signature match `signature`
    /// (nil signature: any valid cache). Corrupt or stale files return nil.
    public func load(matching signature: PlayerLibrarySignature? = nil) -> PlayerLibraryIndex? {
        guard let data = try? Data(contentsOf: url),
              let index = try? PlayerLibraryIndex.decode(data) else { return nil }
        if let signature, index.signature != signature { return nil }
        return index
    }

    public func save(_ index: PlayerLibraryIndex) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try index.encoded().write(to: url, options: .atomic)
    }

    public func remove() { try? FileManager.default.removeItem(at: url) }
}

// MARK: - List helpers for artists / albums (built from backend lists)

public enum PlayerList {
    /// Nano order: leading The/A/An ignored, A–Z first, numbers and symbols last,
    /// ties by id. (Inferred from the original's index list; firmware does not state it.)
    public static func sorted(_ entries: [MusicEntry]) -> [MusicEntry] {
        entries.sorted { a, b in
            if a.title != b.title { return LibrarySort.precedes(a.title, b.title) }
            return a.id < b.id
        }
    }

    public static func sections(forSortedTitles titles: [String]) -> [LibraryIndexSection] {
        PlayerLibraryIndex.sections(forSortedTitles: titles)
    }

    /// The row to show for an index letter, using precomputed sections: zero work
    /// proportional to the list length. A missing letter jumps to the next later
    /// letter, else the end of the list (same rule as `PlayerSectionIndex.row`).
    public static func row(for letter: String, sections: [LibraryIndexSection], rowCount: Int) -> Int? {
        guard rowCount > 0, let target = PlayerSectionIndex.letters.firstIndex(of: letter) else { return nil }
        for s in sections {
            if s.letter == letter { return min(s.firstRow, rowCount - 1) }
            guard let idx = PlayerSectionIndex.letters.firstIndex(of: s.letter) else { continue }
            if idx > target { return min(s.firstRow, rowCount - 1) }
        }
        return rowCount - 1
    }
}

#if !CLIO_STORE
public typealias Nano7LibrarySignature = PlayerLibrarySignature
public typealias Nano7IndexedGroup = PlayerIndexedGroup
public typealias Nano7SearchBlob = PlayerSearchBlob
public typealias Nano7LibraryIndex = PlayerLibraryIndex
public typealias Nano7LibraryIndexFileStore = PlayerLibraryIndexFileStore
public typealias Nano7NanoList = PlayerList
#endif
