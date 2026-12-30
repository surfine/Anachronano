import Foundation

/// Precomputed, folded keys for a library, so Genius scoring does not fold every
/// artist / genre / composer / album string again on every request. The similarity
/// rules and ordering are exactly those of `PlayerGenius.playlist(seed:library:…) ›.
public struct PlayerGeniusContext: Sendable {
    public let songs: [MusicEntry]
    public let songKeys: [String]
    public let artistKeys: [String]
    public let genreKeys: [String]
    public let composerKeys: [String]
    public let albumKeys: [String]
    public let maxPlayCount: Int
    public let libraryKeys: Set<String>

    public init(library: [MusicEntry]) {
        let songs = PlayerMusicBrowse.dedupe(library.filter { $0.kind == .song })
        self.songs = songs
        var songKeys: [String] = []; songKeys.reserveCapacity(songs.count)
        var artistKeys: [String] = []; artistKeys.reserveCapacity(songs.count)
        var genreKeys: [String] = []; genreKeys.reserveCapacity(songs.count)
        var composerKeys: [String] = []; composerKeys.reserveCapacity(songs.count)
        var albumKeys: [String] = []; albumKeys.reserveCapacity(songs.count)
        var maxPlays = 0
        for s in songs {
            songKeys.append(PlayerMusicBrowse.songKey(s))
            artistKeys.append(PlayerName.key(s.artist))
            genreKeys.append(PlayerName.key(s.genre))
            composerKeys.append(PlayerName.key(s.composer))
            albumKeys.append(PlayerName.key(s.album))
            if let p = s.playCount, p > maxPlays { maxPlays = p }
        }
        self.songKeys = songKeys
        self.artistKeys = artistKeys
        self.genreKeys = genreKeys
        self.composerKeys = composerKeys
        self.albumKeys = albumKeys
        self.maxPlayCount = maxPlays
        self.libraryKeys = Set(songKeys)
    }
}

extension PlayerGenius {
    /// Same playlist as `playlist(seed:library:catalog:catalogAvailable:count:variation:)`,
    /// using a precomputed `PlayerGeniusContext` (built once per library change).
    public static func playlist(seed: MusicEntry, context: PlayerGeniusContext, catalog: [MusicEntry] = [],
                                catalogAvailable: Bool = false, count: Int = defaultCount,
                                variation: UInt64 = 0) -> Outcome {
        if context.songs.count <= minimumSimilar && !catalogAvailable { return .unavailable }
        let seedKey = PlayerMusicBrowse.songKey(seed)
        let seedArtist = PlayerName.key(seed.artist)
        let seedGenre = PlayerName.key(seed.genre)
        let seedComposer = PlayerName.key(seed.composer)
        let seedAlbum = PlayerName.key(seed.album)
        let maxPlays = context.maxPlayCount
        var scored: [(MusicEntry, Double)] = []
        scored.reserveCapacity(min(context.songs.count, 4_096))
        let n = context.songs.count
        for i in 0..<n {
            let s = context.songs[i]
            if context.songKeys[i] == seedKey { continue }
            var related = 0.0
            if !seedArtist.isEmpty && context.artistKeys[i] == seedArtist { related += 3 }
            if !seedGenre.isEmpty && context.genreKeys[i] == seedGenre { related += 2 }
            if !seedComposer.isEmpty && context.composerKeys[i] == seedComposer { related += 1.5 }
            guard related > 0 else { continue }
            var value = related
            if !seedAlbum.isEmpty && context.albumKeys[i] == seedAlbum { value += 0.5 }
            if let a = s.year, let b = seed.year { value += max(0, 1 - Double(abs(a - b)) / 10) }
            if maxPlays > 0, let p = s.playCount, p > 0 {
                value += 0.5 * log1p(Double(p)) / log1p(Double(maxPlays))
            }
            scored.append((s, value + jitter(s.id, variation)))
        }
        var catalogSeen = Set<String>()
        for c in catalog where c.kind == .song {
            let k = PlayerMusicBrowse.songKey(c)
            guard k != seedKey, !context.libraryKeys.contains(k), catalogSeen.insert(k).inserted else { continue }
            scored.append((c, 1.5 + score(c, seed: seed, maxPlayCount: 0) * 0.25 + jitter(c.id, variation)))
        }
        scored.sort { a, b in
            if a.1 != b.1 { return a.1 > b.1 }
            if a.0.isLibrary != b.0.isLibrary { return a.0.isLibrary }
            return a.0.id < b.0.id
        }
        var perArtist: [String: Int] = [:]
        var picked: [MusicEntry] = []
        picked.reserveCapacity(min(count, max(0, scored.count)))
        for (s, _) in scored where picked.count < count - 1 {
            let a = PlayerName.key(s.artist)
            let cap = a == seedArtist ? 5 : 3
            guard perArtist[a, default: 0] < cap else { continue }
            perArtist[a, default: 0] += 1
            picked.append(s)
        }
        if picked.count < count - 1 {
            let taken = Set(picked.map(\.id))
            for (s, _) in scored where picked.count < count - 1 && !taken.contains(s.id) {
                picked.append(s)
            }
        }
        guard picked.count >= minimumSimilar else { return .unavailableForSong }
        return .playlist([seed] + spread(picked))
    }
}

/// Background-compute cache for Genius playlists and Genius Mixes (ticket H). A
/// Genius playlist is keyed by the seed song, the Refresh variation and the
/// library signature; it is recomputed only when the seed (or the library) changes.
/// Genius Mixes are keyed by the library signature only.
public actor PlayerMusicComputeCache {
    private var genius: [String: PlayerGenius.Outcome] = [:]
    private var geniusOrder: [String] = []
    private var mixes: [PlayerGeniusMix]?
    private var mixesSignature: PlayerLibrarySignature?
    private var contextSignature: PlayerLibrarySignature?
    private var context: PlayerGeniusContext?
    public let maxGeniusEntries: Int

    public init(maxGeniusEntries: Int = 64) {
        self.maxGeniusEntries = max(1, maxGeniusEntries)
    }

    static func geniusKey(seed: MusicEntry, variation: UInt64, signature: PlayerLibrarySignature) -> String {
        let s = PlayerMusicBrowse.songKey(seed)
        return "\(s)\u{1F}\(variation)\u{1F}\(signature.contentHash)\u{1F}\(signature.songCount)\u{1F}\(signature.latestAddedAt?.timeIntervalSince1970 ?? 0)"
    }

    public func cachedGenius(seed: MusicEntry, variation: UInt64,
                             signature: PlayerLibrarySignature) -> PlayerGenius.Outcome? {
        genius[Self.geniusKey(seed: seed, variation: variation, signature: signature)]
    }

    /// Returns the cached outcome when present; otherwise runs `compute` once and stores it.
    public func geniusOutcome(seed: MusicEntry, variation: UInt64, signature: PlayerLibrarySignature,
                              compute: @Sendable () -> PlayerGenius.Outcome) -> (outcome: PlayerGenius.Outcome, computed: Bool) {
        let key = Self.geniusKey(seed: seed, variation: variation, signature: signature)
        if let hit = genius[key] { return (hit, false) }
        let value = compute()
        genius[key] = value
        geniusOrder.append(key)
        while geniusOrder.count > maxGeniusEntries {
            let old = geniusOrder.removeFirst()
            genius[old] = nil
        }
        return (value, true)
    }

    public func cachedMixes(signature: PlayerLibrarySignature) -> [PlayerGeniusMix]? {
        mixesSignature == signature ? mixes : nil
    }

    public func mixes(signature: PlayerLibrarySignature,
                      compute: @Sendable () -> [PlayerGeniusMix]) -> (mixes: [PlayerGeniusMix], computed: Bool) {
        if mixesSignature == signature, let mixes { return (mixes, false) }
        let value = compute()
        mixes = value
        mixesSignature = signature
        return (value, true)
    }

    /// The folded-key Genius context for a library signature (reused across seeds).
    public func geniusContext(signature: PlayerLibrarySignature,
                              make: @Sendable () -> PlayerGeniusContext) -> PlayerGeniusContext {
        if contextSignature == signature, let context { return context }
        let value = make()
        context = value
        contextSignature = signature
        return value
    }

    public func invalidateLibrary() {
        genius.removeAll()
        geniusOrder.removeAll()
        mixes = nil
        mixesSignature = nil
        context = nil
        contextSignature = nil
    }
}

#if !CLIO_STORE
public typealias Nano7GeniusContext = PlayerGeniusContext
public typealias Nano7MusicComputeCache = PlayerMusicComputeCache
#endif
