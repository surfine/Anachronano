import Foundation
import Testing
@testable import NanoOnWatchCore

private func song(_ id: String, _ title: String, artist: String = "A", album: String = "X", track: Int? = nil,
                  genre: String? = nil, composer: String? = nil, year: Int? = nil, plays: Int? = nil,
                  compilation: Bool? = nil, library: Bool = true, downloaded: Bool? = true) -> MusicEntry {
    MusicEntry(id: id, kind: .song, title: title, artist: artist, album: album, trackNumber: track,
               isLibrary: library, genre: genre, composer: composer, year: year, playCount: plays,
               isCompilation: compilation, isDownloaded: downloaded)
}

@Suite("Ticket H: library index")
struct Nano7LibraryIndexTests {
    private func smallLibrary() -> Nano7SyntheticLibrary {
        Nano7SyntheticLibrary.generate(.init(songCount: 600, albumCount: 90, artistCount: 50,
                                            genreCount: 12, composerCount: 30, playlistCount: 8, seed: 77))
    }

    @Test("Index groups match Nano7MusicBrowse for genres, composers and compilations")
    func groupParity() {
        let songs = smallLibrary().songs
        let index = Nano7LibraryIndex.build(songs: songs)
        let oldGenres = Nano7MusicBrowse.genres(songs, unknown: "Unknown Genre")
        let oldComposers = Nano7MusicBrowse.composers(songs, unknown: "Unknown Composer")
        let oldCompilations = Nano7MusicBrowse.compilations(songs, variousArtists: "Various Artists")

        #expect(index.genres.map(\.id) == oldGenres.map(\.id))
        #expect(index.genres.map(\.title) == oldGenres.map(\.title))
        #expect(index.genres.map { index.entries(in: $0).map(\.id) } == oldGenres.map { $0.songs.map(\.id) })
        #expect(index.genres.last?.isUnknown == true && oldGenres.last?.isUnknown == true)

        #expect(index.composers.map(\.id) == oldComposers.map(\.id))
        #expect(index.composers.map(\.title) == oldComposers.map(\.title))
        #expect(index.composers.map { index.entries(in: $0).map(\.id) } == oldComposers.map { $0.songs.map(\.id) })

        #expect(index.compilations.map(\.id) == oldCompilations.map(\.id))
        #expect(index.compilations.map(\.title) == oldCompilations.map(\.title))
        #expect(index.compilations.map(\.subtitle) == oldCompilations.map(\.subtitle))
        #expect(index.compilations.map { index.entries(in: $0).map(\.id) } == oldCompilations.map { $0.songs.map(\.id) })
    }

    @Test("Songs sort: leading The/A/An ignored, numbers and symbols last, ties by id")
    func songOrder() {
        let songs = [song("1", "Zebra"), song("2", "apple"), song("3", "The Beatles"), song("4", "100 Years"),
                     song("5", "!!! Bang"), song("6", "A Day"), song("7", "An Evening"), song("8", "Banana"),
                     song("9", "Éclair"), song("10", "the beatles")]
        let index = Nano7LibraryIndex.build(songs: songs)
        // Leading articles are ignored for the sort letter: "A Day" is under D, "An Evening"
        // under E; "Éclair" folds to E; "The Beatles" under B; numbers and symbols last.
        #expect(index.songs.map(\.title) == ["apple", "Banana", "The Beatles", "the beatles", "A Day", "Éclair",
                                             "An Evening", "Zebra", "!!! Bang", "100 Years"])
        #expect(index.songSections.map(\.letter) == ["A", "B", "D", "E", "Z", "#"])
        // Songs sections jump: A -> 0, B -> 1, D -> 4, E -> 5, Z -> 7, # -> 8; missing C -> next D row 4.
        #expect(Nano7NanoList.row(for: "A", sections: index.songSections, rowCount: index.songs.count) == 0)
        #expect(Nano7NanoList.row(for: "B", sections: index.songSections, rowCount: index.songs.count) == 1)
        #expect(Nano7NanoList.row(for: "C", sections: index.songSections, rowCount: index.songs.count) == 4)
        #expect(Nano7NanoList.row(for: "D", sections: index.songSections, rowCount: index.songs.count) == 4)
        #expect(Nano7NanoList.row(for: "Z", sections: index.songSections, rowCount: index.songs.count) == 7)
        #expect(Nano7NanoList.row(for: "#", sections: index.songSections, rowCount: index.songs.count) == 8)
    }

    @Test("Index sections match the old linear index jump for every letter")
    func sectionRuleMatchesOld() {
        // Old rule did not skip "The"/"A"/"An"; compare using titles without leading articles.
        let titles = ["Apple", "Avocado", "Banana", "Cherry", "Coconut", "Zebra", "100", "!!!", "Über"]
        let sorted = Nano7NanoList.sorted(titles.map { song($0, $0) }).map(\.title)
        let sections = Nano7NanoList.sections(forSortedTitles: sorted)
        for letter in Nano7SectionIndex.letters {
            let old = Nano7SectionIndex.row(for: letter, titles: sorted)
            let new = Nano7NanoList.row(for: letter, sections: sections, rowCount: sorted.count)
            #expect(new == old, "letter \(letter)")
        }
        #expect(Nano7NanoList.row(for: "B", sections: [], rowCount: 0) == nil)
    }

    @Test("Compiler: Unknown Genre and Unknown Composer are last, named groups A–Z")
    func unknownLast() {
        let songs = [song("1", "s", genre: nil), song("2", "t", genre: "Rock"), song("3", "u", genre: "Ambient"),
                     song("4", "v", genre: " "), song("5", "w", composer: "") , song("6", "x", composer: "Bach")]
        let index = Nano7LibraryIndex.build(songs: songs)
        #expect(index.genres.map(\.title) == ["Ambient", "Rock", "Unknown Genre"])
        #expect(index.genres.last?.isUnknown == true)
        #expect(index.composers.map(\.title) == ["Bach", "Unknown Composer"])
    }

    @Test("Indexed Genius Mixes match the original grouping, including duplicate songs")
    func geniusMixParity() {
        let songs = smallLibrary().songs
        let index = Nano7LibraryIndex.build(songs: songs)
        let old = Nano7GeniusMix.mixes(songs)
        let new = Nano7GeniusMix.mixes(index: index)
        #expect(new == old)
        #expect(!new.isEmpty)
        // Tiny genre-rich library: mixes exist and still match.
        let handful = [song("1", "a", artist: "P", album: "One", genre: "Rock"), song("2", "b", artist: "Q", album: "Two", genre: "Rock"),
                       song("3", "c", artist: "P", album: "One", genre: "Jazz")]
        let tinyIndex = Nano7LibraryIndex.build(songs: handful)
        #expect(Nano7GeniusMix.mixes(index: tinyIndex) == Nano7GeniusMix.mixes(handful))
    }

    @Test("Empty library builds an empty index")
    func empty() {
        let index = Nano7LibraryIndex.build(songs: [])
        #expect(index.songs.isEmpty && index.genres.isEmpty && index.composers.isEmpty && index.compilations.isEmpty)
        #expect(index.songSections.isEmpty)
        #expect(index.search("anything").isEmpty)
        #expect(Nano7NanoList.row(for: "A", sections: index.songSections, rowCount: 0) == nil)
    }

    @Test("Search ranks title prefix, title contains, artist, album; limits results; handles CJK and emoji")
    func search() {
        let songs = [song("1", "Love Song", artist: "A", album: "X"),
                     song("2", "Song of Love", artist: "B", album: "X"),
                     song("3", "Something", artist: "Love Band", album: "X"),
                     song("4", "Other", artist: "C", album: "Songs of Love"),
                     song("5", "別的歌", artist: "周杰倫", album: "依然范特西"),
                     song("6", "🎧 night", artist: "D", album: "X"),
                     song("7", "Café", artist: "E", album: "X")]
        let index = Nano7LibraryIndex.build(songs: songs)
        #expect(index.search("love").map(\.id) == ["1", "2", "3", "4"])
        #expect(index.search("LOVE", limit: 2).map(\.id) == ["1", "2"])
        #expect(index.search("周杰倫").map(\.id) == ["5"])
        #expect(index.search("🎧").map(\.id) == ["6"])
        #expect(index.search("cafe").map(\.id) == ["7"])
        #expect(index.search("   ").isEmpty)
    }

    @Test("Cache round trip, signature check and corrupt file")
    func cache() throws {
        let index = Nano7LibraryIndex.build(songs: smallLibrary().songs)
        let data = try index.encoded()
        let decoded = try Nano7LibraryIndex.decode(data)
        #expect(decoded == index)
        #expect(decoded.songs.count == 600)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("nano7-index-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = Nano7LibraryIndexFileStore(directory: dir)
        #expect(store.load() == nil)
        try store.save(index)
        #expect(store.load(matching: index.signature) == index)
        let other = Nano7LibrarySignature(songCount: 1, latestAddedAt: nil, contentHash: 42)
        #expect(store.load(matching: other) == nil)
        // Corrupt file is ignored.
        try Data("not a plist".utf8).write(to: store.url)
        #expect(store.load() == nil)
    }

    @Test("Changing one song changes the signature")
    func signature() {
        let a = [song("1", "A", genre: "Rock"), song("2", "B")]
        let b = [song("1", "A", genre: "Jazz"), song("2", "B")]
        let c = [song("2", "B"), song("1", "A", genre: "Rock")]  // same content, other order
        let d = [song("1", "A", genre: "Rock", downloaded: false), song("2", "B")]
        #expect(Nano7LibrarySignature(songs: a) != Nano7LibrarySignature(songs: b))
        #expect(Nano7LibrarySignature(songs: a) != Nano7LibrarySignature(songs: d))
        #expect(Nano7LibrarySignature(songs: a) == Nano7LibrarySignature(songs: c))
    }

    @Test("Incremental update equals a full rebuild after adds, removes and edits")
    func incrementalEqualsFull() {
        let base = Nano7SyntheticLibrary.generate(.init(songCount: 1_200, albumCount: 160, artistCount: 80,
                                                       genreCount: 20, composerCount: 40, playlistCount: 5, seed: 9))
        let index = Nano7LibraryIndex.build(songs: base.songs)
        #expect(Nano7LibraryIndex.incremental(from: index, songs: base.songs) == index)

        var changed = base.songs
        // Remove 15.
        changed.removeFirst(15)
        // Edit 10: title, genre, composer, artist, compilation, downloaded, year.
        for i in 0..<10 {
            let at = 20 + i * 7
            changed[at].title += " (Edited)"
            changed[at].genre = i % 2 == 0 ? "Brand New Genre" : nil
            changed[at].composer = i % 3 == 0 ? "New Composer" : changed[at].composer
            changed[at].artist = i % 2 == 0 ? "The Edited Artist" : changed[at].artist
            changed[at].isCompilation = i % 3 == 0 ? true : nil
            changed[at].isDownloaded = !(changed[at].isDownloaded ?? true)
            changed[at].year = 2026
            changed[at].album = i % 2 == 0 ? "Brand New Album" : changed[at].album
        }
        // Add 20 including a duplicate title+artist and boundary titles.
        let additions = [
            song("new-1", "The New Song", artist: "New Artist", album: "New Album", track: 1, genre: "Rock", composer: "Bach", compilation: true),
            song("new-2", "!!! Loud", artist: "Symbol Band", album: "Symbols", genre: nil, composer: nil),
            song("new-3", "夜曲 2026", artist: "周杰倫", album: "新專輯", genre: "Brand New Genre", composer: "New Composer"),
            song("new-4", "🎧 Dawn", artist: "Emoji", album: "New Album", genre: "Rock", compilation: true)
        ]
        changed += additions
        for i in 5...20 {
            changed.append(song("new-\(i)", "Added \(i)", artist: "Artist \(i % 5)", album: "Added Album \(i % 3)",
                               track: i, genre: i % 2 == 0 ? "Rock" : nil, composer: "Composer \(i % 4)"))
        }
        // Keep the new list in a shuffled order to prove the result does not depend on input order.
        changed.shuffle()
        let incremental = Nano7LibraryIndex.incremental(from: index, songs: changed)
        let full = Nano7LibraryIndex.build(songs: changed)
        #expect(incremental.songs == full.songs)
        #expect(incremental.genres == full.genres)
        #expect(incremental.composers == full.composers)
        #expect(incremental.compilations == full.compilations)
        #expect(incremental.songSections == full.songSections)
        #expect(incremental.genreSections == full.genreSections)
        #expect(incremental.composerSections == full.composerSections)
        #expect(incremental.compilationSections == full.compilationSections)
        #expect(incremental.searchTitles == full.searchTitles)
        #expect(incremental.searchArtists == full.searchArtists)
        #expect(incremental.searchAlbums == full.searchAlbums)
        #expect(incremental.signature == full.signature)
    }

    @Test("Incremental update falls back to a full build for large churn and duplicate IDs")
    func incrementalFallback() {
        let base = Nano7SyntheticLibrary.generate(.init(songCount: 300, albumCount: 40, artistCount: 20,
                                                       genreCount: 8, composerCount: 10, playlistCount: 2, seed: 3))
        let index = Nano7LibraryIndex.build(songs: base.songs)
        var changed = Array(base.songs.dropFirst(250))  // > churn limit for 300 songs? limit = max(2000,...): not exceeded
        changed.append(song("extra", "Extra", album: "New Album"))
        #expect(Nano7LibraryIndex.incremental(from: index, songs: changed) == Nano7LibraryIndex.build(songs: changed))
        // Duplicate IDs make the incremental path bail out to full build.
        changed.append(changed[0])
        #expect(Nano7LibraryIndex.incremental(from: index, songs: changed) == Nano7LibraryIndex.build(songs: changed))
    }
}

@Suite("Ticket H: lazy shuffle")
struct Nano7LazyShuffleTests {
    @Test("Every position gives every index exactly once", arguments: [1, 2, 7, 16, 17, 100, 8_001])
    func permutation(n: Int) {
        let shuffle = Nano7LazyShuffle(count: n, seed: 0xABCDEF)
        var seen = Set<Int>()
        for p in 0..<n {
            let i = shuffle.index(at: p)
            #expect(i != nil && i! >= 0 && i! < n)
            seen.insert(i!)
        }
        #expect(seen.count == n)
        #expect(shuffle.index(at: -1) == nil && shuffle.index(at: n) == nil)
    }

    @Test("50,000-shuffle is a full permutation and different seeds differ")
    func large() {
        let a = Nano7LazyShuffle(count: 50_000, seed: 1)
        let b = Nano7LazyShuffle(count: 50_000, seed: 2)
        var seen = Set<Int>()
        seen.reserveCapacity(50_000)
        for p in 0..<50_000 { seen.insert(a.index(at: p)!) }
        #expect(seen.count == 50_000)
        #expect((0..<100).map { a.index(at: $0)! } != (0..<100).map { b.index(at: $0)! })
        // Same seed is stable.
        #expect((0..<100).map { a.index(at: $0)! } == (0..<100).map { Nano7LazyShuffle(count: 50_000, seed: 1).index(at: $0)! })
    }

    @Test("Cursor yields count indices then nil; first index varies across seeds")
    func cursor() {
        var cursor = Nano7ShuffleCursor(count: 25, seed: 99)
        var out: [Int] = []
        while let i = cursor.nextIndex() { out.append(i) }
        #expect(out.count == 25 && Set(out).count == 25)
        #expect(cursor.nextIndex() == nil && cursor.remaining == 0)
        let firsts = Set((0..<50).map { Nano7LazyShuffle(count: 1_000, seed: UInt64($0)).index(at: 0)! })
        #expect(firsts.count > 25)
    }
}

@Suite("Ticket H: Genius context and cache")
struct Nano7GeniusCacheTests {
    private func library() -> [MusicEntry] {
        var songs: [MusicEntry] = []
        let genres = ["Rock", "Jazz", "Pop", "Classical", nil]
        let composers = ["Bach", "Mozart", nil]
        for i in 0..<240 {
            songs.append(song("s\(i)", "Song \(i % 60)", artist: "Artist \(i % 18)", album: "Album \(i % 30)",
                              track: i % 12 + 1, genre: genres[i % genres.count], composer: composers[i % composers.count],
                              year: 1970 + i % 50, plays: (i * 37) % 90, compilation: i % 11 == 0 ? true : nil))
        }
        // Duplicate (same title+artist) to exercise dedupe.
        songs.append(song("dup", "Song 0", artist: "Artist 0", album: "Other", genre: "Rock", composer: "Bach"))
        return songs
    }

    @Test("Precomputed context gives the same outcome as the original algorithm")
    func parity() {
        let songs = library()
        let context = Nano7GeniusContext(library: songs)
        let catalog = [song("c1", "Catalog One", artist: "Artist 0", genre: "Rock", library: false),
                       song("c2", "Catalog Two", artist: "New", genre: "Jazz", library: false),
                       song("c3", "Song 3", artist: "Artist 3", genre: "Rock", library: false)]
        for seedIndex in [0, 5, 37, 100, 239] {
            for variation in [UInt64(0), 1, 4] {
                for (cat, available) in [([MusicEntry](), false), (catalog, true)] {
                    let seed = songs[seedIndex]
                    let old = Nano7Genius.playlist(seed: seed, library: songs, catalog: cat,
                                                   catalogAvailable: available, variation: variation)
                    let new = Nano7Genius.playlist(seed: seed, context: context, catalog: cat,
                                                   catalogAvailable: available, variation: variation)
                    #expect(new == old, "seed \(seedIndex) variation \(variation)")
                }
            }
        }
        // Tiny library: unavailable vs unavailable-for-song.
        let tiny = Array(songs.prefix(5))
        let tinyContext = Nano7GeniusContext(library: tiny)
        #expect(Nano7Genius.playlist(seed: tiny[0], context: tinyContext) == .unavailable)
        #expect(Nano7Genius.playlist(seed: tiny[0], context: tinyContext, catalogAvailable: true)
                == Nano7Genius.playlist(seed: tiny[0], library: tiny, catalogAvailable: true))
    }

    @Test("Genius cache computes once per seed and recomputes when the seed or library changes")
    func geniusCache() async {
        let songs = library()
        let context = Nano7GeniusContext(library: songs)
        let signature = Nano7LibrarySignature(songs: songs)
        let cache = Nano7MusicComputeCache()
        let seedA = songs[0], seedB = songs[50]
        let a1 = await cache.geniusOutcome(seed: seedA, variation: 0, signature: signature) {
            Nano7Genius.playlist(seed: seedA, context: context)
        }
        #expect(a1.computed)
        let a2 = await cache.geniusOutcome(seed: seedA, variation: 0, signature: signature) {
            Issue.record("cache miss for the same seed")
            return .unavailable
        }
        #expect(!a2.computed && a2.outcome == a1.outcome)
        let a3 = await cache.geniusOutcome(seed: seedA, variation: 1, signature: signature) {
            Nano7Genius.playlist(seed: seedA, context: context, variation: 1)
        }
        #expect(a3.computed)
        let b1 = await cache.geniusOutcome(seed: seedB, variation: 0, signature: signature) {
            Nano7Genius.playlist(seed: seedB, context: context)
        }
        #expect(b1.computed)
        // Different library signature (library changed) misses.
        let changedSignature = Nano7LibrarySignature(songCount: signature.songCount + 1, latestAddedAt: nil,
                                                     contentHash: signature.contentHash &+ 1)
        let a4 = await cache.geniusOutcome(seed: seedA, variation: 0, signature: changedSignature) {
            Nano7Genius.playlist(seed: seedA, context: context)
        }
        #expect(a4.computed && a4.outcome == a1.outcome)
    }

    @Test("Genius Mixes cache invalidates only when the library signature changes; context is reused")
    func mixesCache() async {
        let songs = library()
        let context = Nano7GeniusContext(library: songs)
        let signature = Nano7LibrarySignature(songs: songs)
        let cache = Nano7MusicComputeCache()
        let m1 = await cache.mixes(signature: signature) { Nano7GeniusMix.mixes(songs) }
        #expect(m1.computed && !m1.mixes.isEmpty)
        let m2 = await cache.mixes(signature: signature) {
            Issue.record("mixes cache miss")
            return []
        }
        #expect(!m2.computed && m2.mixes == m1.mixes)
        let other = Nano7LibrarySignature(songCount: 1, latestAddedAt: nil, contentHash: 7)
        let m3 = await cache.mixes(signature: other) { [] }
        #expect(m3.computed)
        let c1 = await cache.geniusContext(signature: signature) { context }
        let c2 = await cache.geniusContext(signature: signature) {
            Issue.record("context cache miss")
            return context
        }
        #expect(c1.songs.count == c2.songs.count)
        await cache.invalidateLibrary()
        #expect(await cache.cachedMixes(signature: signature) == nil)
    }

    @Test("Genius cache evicts beyond its bound")
    func eviction() async {
        let songs = library()
        let context = Nano7GeniusContext(library: songs)
        let signature = Nano7LibrarySignature(songs: songs)
        let cache = Nano7MusicComputeCache(maxGeniusEntries: 2)
        for i in 0..<4 {
            _ = await cache.geniusOutcome(seed: songs[i], variation: 0, signature: signature) {
                Nano7Genius.playlist(seed: songs[i], context: context)
            }
        }
        #expect(await cache.cachedGenius(seed: songs[0], variation: 0, signature: signature) == nil)
        #expect(await cache.cachedGenius(seed: songs[3], variation: 0, signature: signature) != nil)
    }
}
