import Foundation
import Testing
@testable import NanoOnWatchCore

private func song(_ id: String, _ title: String, artist: String = "A", album: String = "X", track: Int? = nil,
                  genre: String? = nil, composer: String? = nil, year: Int? = nil, plays: Int? = nil,
                  compilation: Bool? = nil, library: Bool = true) -> MusicEntry {
    MusicEntry(id: id, kind: .song, title: title, artist: artist, album: album, trackNumber: track,
               isLibrary: library, genre: genre, composer: composer, year: year, playCount: plays,
               isCompilation: compilation)
}

@Suite("Music: Genres, Composers, Compilations")
struct Nano7MusicBrowseTests {
    @Test("Genres merge spelling variants, sort A–Z ignoring 'The', unknown last")
    func genres() {
        let songs = [song("1", "b", genre: "Rock"), song("2", "a", genre: " rock "), song("3", "c", genre: nil),
                     song("4", "d", genre: "The Blues"), song("5", "e", genre: "Ambient"), song("6", "f", genre: "")]
        let g = Nano7MusicBrowse.genres(songs, unknown: "Unknown Genre")
        #expect(g.map(\.title) == ["Ambient", "The Blues", "Rock", "Unknown Genre"])
        #expect(g[2].songs.map(\.id).sorted() == ["1", "2"])
        #expect(g.last?.isUnknown == true && g.last?.songs.count == 2)
    }

    @Test("A genre opens its artists; a genre's songs play in album and track order")
    func genreArtists() {
        let songs = [song("1", "z", artist: "B", album: "Two", track: 1, genre: "Pop"),
                     song("2", "y", artist: "A", album: "One", track: 2, genre: "Pop"),
                     song("3", "x", artist: "A", album: "One", track: 1, genre: "Pop")]
        let pop = Nano7MusicBrowse.genres(songs, unknown: "?")[0]
        #expect(pop.songs.map(\.id) == ["3", "2", "1"])
        let artists = Nano7MusicBrowse.artists(in: pop, unknownArtist: "Unknown Artist")
        #expect(artists.map(\.title) == ["A", "B"])
        #expect(artists[0].songs.map(\.id) == ["3", "2"])
    }

    @Test("Composers: one album opens songs, several open albums (firmware Single/MultiAlbum)")
    func composers() {
        let songs = [song("1", "b", album: "One", composer: "Bach"), song("2", "a", album: "One", composer: "Bach"),
                     song("3", "c", album: "Two", composer: "Mozart"), song("4", "d", album: "Three", composer: "mozart"),
                     song("5", "e")]
        let c = Nano7MusicBrowse.composers(songs, unknown: "Unknown Composer")
        #expect(c.map(\.title) == ["Bach", "Mozart", "Unknown Composer"])
        #expect(Nano7MusicBrowse.drill(composer: c[0], variousArtists: "VA") == .songs([songs[1], songs[0]]))
        guard case let .albums(albums) = Nano7MusicBrowse.drill(composer: c[1], variousArtists: "VA") else {
            Issue.record("Mozart has two albums")
            return
        }
        #expect(albums.map(\.title) == ["Three", "Two"])
    }

    @Test("Compilations: only flagged songs, Various Artists when artists differ, track order")
    func compilations() {
        let songs = [song("1", "s1", artist: "P", album: "Hits", track: 2, compilation: true),
                     song("2", "s2", artist: "Q", album: "Hits", track: 1, compilation: true),
                     song("3", "s3", artist: "P", album: "Solo", track: 1, compilation: false),
                     song("4", "s4", artist: "R", album: "Duo", track: 1, compilation: true)]
        let c = Nano7MusicBrowse.compilations(songs, variousArtists: "Various Artists")
        #expect(c.map(\.title) == ["Duo", "Hits"])
        #expect(c[1].subtitle == "Various Artists" && c[0].subtitle == "R")
        #expect(c[1].songs.map(\.id) == ["2", "1"])
    }

    @Test("Track list: a compilation's songs by other artists count, another album with the same name does not")
    func albumTracks() {
        let songs = [song("1", "a", artist: "P", album: "Hits", track: 2, compilation: true),
                     song("2", "b", artist: "Q", album: "hits", track: 1, compilation: true),
                     song("3", "c", artist: "Z", album: "Hits", track: 1),
                     song("4", "d", artist: "P", album: "Other", track: 1),
                     song("5", "a", artist: "P", album: "Hits", track: 2, compilation: true)]
        #expect(Nano7MusicBrowse.albumTracks(album: "Hits", artist: "P", in: songs).map(\.id) == ["2", "1"])
        #expect(Nano7MusicBrowse.albumTracks(album: "Hits", artist: "Z", in: songs).map(\.id) == ["3"])
        #expect(Nano7MusicBrowse.albumTracks(album: "", artist: "P", in: songs).isEmpty)
    }
}

@Suite("Music: Genius")
struct Nano7GeniusTests {
    /// 30 songs: artist S (seed's) in Rock, other artists in Rock and Jazz.
    private func library() -> [MusicEntry] {
        var l: [MusicEntry] = []
        for i in 0..<6 { l.append(song("s\(i)", "Seed artist \(i)", artist: "S", album: "SA", genre: "Rock", year: 1990)) }
        for i in 0..<12 { l.append(song("r\(i)", "Rock \(i)", artist: "R\(i % 4)", album: "RA\(i % 4)", genre: "Rock", year: 1990 + i)) }
        for i in 0..<12 { l.append(song("j\(i)", "Jazz \(i)", artist: "J\(i % 3)", album: "JA", genre: "Jazz", year: 1960)) }
        return l
    }

    @Test("Seed first; related songs only; same artist and genre rank above genre-only")
    func ranking() throws {
        let lib = library()
        guard case let .playlist(list) = Nano7Genius.playlist(seed: lib[0], library: lib) else {
            Issue.record("expected a playlist")
            return
        }
        #expect(list.first?.id == "s0")
        #expect(!list.contains { $0.genre == "Jazz" })
        #expect(Set(list.map(\.id)).count == list.count)
        let seedArtist = list.dropFirst().filter { $0.artist == "S" }
        #expect(seedArtist.count == 5)  // capped at 5 though 5 more exist… and all rank high
        let s = Nano7Genius.score(lib[1], seed: lib[0], maxPlayCount: 0)
        let r = Nano7Genius.score(lib[6], seed: lib[0], maxPlayCount: 0)
        #expect(s > r && r > 0)
        #expect(Nano7Genius.score(lib[20], seed: lib[0], maxPlayCount: 0) == 0)
    }

    @Test("Per-artist cap and no back-to-back artist where avoidable")
    func variety() {
        let lib = library()
        guard case let .playlist(list) = Nano7Genius.playlist(seed: lib[0], library: lib) else {
            Issue.record("expected a playlist")
            return
        }
        let counts = Dictionary(grouping: list.dropFirst(), by: \.artist).mapValues(\.count)
        #expect(counts.filter { $0.key != "S" }.allSatisfy { $0.value <= 3 })
        let body = Array(list.dropFirst())
        #expect(zip(body, body.dropFirst()).allSatisfy { $0.artist != $1.artist })
    }

    @Test("Refresh: a new variation reorders, the same one repeats, unrelated songs stay out")
    func refresh() {
        let lib = library()
        let a = Nano7Genius.playlist(seed: lib[0], library: lib, variation: 0)
        let b = Nano7Genius.playlist(seed: lib[0], library: lib, variation: 7)
        #expect(Nano7Genius.playlist(seed: lib[0], library: lib, variation: 7) == b)
        #expect(a != b)
        if case let .playlist(l) = b { #expect(!l.contains { $0.genre == "Jazz" } && l.first?.id == "s0") }
    }

    @Test("Now Playing's bare seed is replaced by the library copy with its genre")
    func resolve() {
        let lib = library()
        let bare = MusicEntry(id: "np", kind: .song, title: "seed artist 0", artist: "s", isLibrary: false)
        #expect(Nano7Genius.resolve(bare, in: lib).id == "s0")
        let unknown = MusicEntry(id: "np", kind: .song, title: "nope", artist: "s", isLibrary: false)
        #expect(Nano7Genius.resolve(unknown, in: lib) == unknown)
    }

    @Test("Few artists: the caps give way so a related library still makes a playlist")
    func fewArtists() {
        let lib = (0..<8).map { song("a\($0)", "A\($0)", artist: "One", genre: "Jazz") }
            + (0..<8).map { song("b\($0)", "B\($0)", artist: "Two", genre: "Jazz") }
        guard case let .playlist(list) = Nano7Genius.playlist(seed: lib[0], library: lib) else {
            Issue.record("15 related songs by two artists make a playlist")
            return
        }
        #expect(list.count == 16)
    }

    @Test("With enough other artists, one prolific artist gets at most three songs")
    func capHolds() {
        let seed = song("seed", "Seed", artist: "Seeder", genre: "Rock")
        let big = (0..<10).map { song("a\($0)", "Big \($0)", artist: "Big", genre: "Rock") }
        let others = (0..<25).map { song("o\($0)", "Other \($0)", artist: "Other \($0)", genre: "Rock") }
        guard case let .playlist(list) = Nano7Genius.playlist(seed: seed, library: [seed] + big + others) else {
            Issue.record("expected a playlist")
            return
        }
        #expect(list.filter { $0.artist == "Big" }.count == 3)
    }

    @Test("Same artist outranks same genre alone")
    func artistOverGenre() {
        let seed = song("x", "x", artist: "S", genre: "Pop")
        let sameArtist = song("a", "a", artist: "S", genre: "Rock")
        let sameGenre = song("b", "b", artist: "T", genre: "Pop")
        #expect(Nano7Genius.score(sameArtist, seed: seed, maxPlayCount: 0) > Nano7Genius.score(sameGenre, seed: seed, maxPlayCount: 0))
    }

    @Test("Play count breaks a tie between otherwise equal songs")
    func playCount() {
        let seed = song("x", "x", artist: "S", genre: "Pop")
        let a = song("a", "a", artist: "T", genre: "Pop", plays: 50)
        let b = song("b", "b", artist: "T", genre: "Pop", plays: 1)
        #expect(Nano7Genius.score(a, seed: seed, maxPlayCount: 50) > Nano7Genius.score(b, seed: seed, maxPlayCount: 50))
    }

    @Test("Fewer than ten similar songs: unavailable for this song (guide p.23)")
    func tooFew() {
        var lib = library()
        lib.append(song("lone", "Lone", artist: "L", genre: "Polka"))
        #expect(Nano7Genius.playlist(seed: lib.last!, library: lib) == .unavailableForSong)
        // Nine related songs is still too few; ten is enough.
        let nine = (0..<9).map { song("p\($0)", "P\($0)", artist: "P\($0)", genre: "Polka") }
        #expect(Nano7Genius.playlist(seed: lib.last!, library: lib + nine) == .unavailableForSong)
        let ten = nine + [song("p9", "P9", artist: "P9", genre: "Polka")]
        if case let .playlist(l) = Nano7Genius.playlist(seed: lib.last!, library: lib + ten) {
            #expect(l.count == 11)
        } else {
            Issue.record("ten similar songs make a playlist")
        }
    }

    @Test("A tiny library without catalog is 'Genius Unavailable'; with catalog songs it works")
    func catalogFill() {
        let lib = (0..<4).map { song("l\($0)", "L\($0)", artist: "A", genre: "Pop") }
        #expect(Nano7Genius.playlist(seed: lib[0], library: lib) == .unavailable)
        let catalog = (0..<12).map { song("c\($0)", "C\($0)", artist: "Sim\($0)", library: false) }
            + [song("dup", "L1", artist: "A", library: false)]
        guard case let .playlist(list) = Nano7Genius.playlist(seed: lib[0], library: lib, catalog: catalog,
                                                              catalogAvailable: true) else {
            Issue.record("catalog songs fill the playlist")
            return
        }
        #expect(list.count == 16)  // seed + 3 library + 12 catalog (the duplicate dropped)
        #expect(!list.contains { $0.id == "dup" })        // the library copy is used instead
        #expect(Set(list.filter(\.isLibrary).map(\.id)) == ["l0", "l1", "l2", "l3"])  // library songs of the same artist first
    }
}

@Suite("Music: Genius Mixes and saved Genius playlists")
struct Nano7GeniusMixTests {
    @Test("One mix per genre with ten or more songs, biggest first, at most twelve")
    func mixes() {
        var lib: [MusicEntry] = []
        for g in 0..<14 { for i in 0..<(10 + g) { lib.append(song("g\(g)-\(i)", "T\(g)-\(i)", artist: "A\(i % 5)", album: "AL\(i % 6)", genre: "G\(g)")) } }
        lib += (0..<9).map { song("small\($0)", "S\($0)", genre: "Tiny") }
        let m = Nano7GeniusMix.mixes(lib)
        #expect(m.count == 12)
        #expect(m.first?.name == "G13 Mix" && !m.contains { $0.name == "Tiny Mix" })
        #expect(m[0].artworkSongs.count == 4 && Set(m[0].artworkSongs.map(\.album)).count == 4)
        #expect(m[0].artists.count == 5)
    }

    @Test("'Based on music by' line: three names, then '& others'")
    func artistLine() {
        #expect(Nano7GeniusMix.artistLine(["A", "B"], separator: ", ", others: " & others") == "A, B")
        #expect(Nano7GeniusMix.artistLine(["A", "B", "C", "D"], separator: "、", others: "和其他項目。") == "A、B、C和其他項目。")
    }

    @Test("Saving the same seed again replaces the old playlist (Refresh cannot be undone)")
    func save() {
        let seed = song("1", "Song", artist: "A")
        let old = Nano7SavedGenius(id: "old", seed: seed, songs: [seed])
        let other = Nano7SavedGenius(id: "o", seed: song("2", "Other"), songs: [])
        let list = Nano7SavedGenius.saving(Nano7SavedGenius(id: "new", seed: seed, songs: [seed]), into: [old, other])
        #expect(list.map(\.id) == ["new", "o"])
    }
}

@Suite("Apple Music API: song details")
struct MusicAPIDetailTests {
    @Test("Library song: genre without 'Music', year, composer and compilation from the catalog relationship")
    func details() throws {
        let json = """
        {"data":[{"id":"i.1","type":"library-songs","attributes":{"name":"S","artistName":"A","albumName":"B",
        "genreNames":["Music","Jazz"],"releaseDate":"1959-08-17","playParams":{"id":"i.1","catalogId":"99"}},
        "relationships":{"catalog":{"data":[{"id":"99","type":"songs","attributes":{"composerName":"Miles Davis","isCompilation":false}}]}}}]}
        """
        let e = try #require(try MusicAPIParser.page(Data(json.utf8)).items.first)
        #expect(e.genre == "Jazz" && e.year == 1959 && e.composer == "Miles Davis" && e.isCompilation == false)
        #expect(e.catalogID == "99")
    }

    @Test("Artist view request path")
    func view() {
        #expect(MusicAPIRequest.artistView("123", "similar-artists", storefront: "tw", limit: 5).path
            == "/v1/catalog/tw/artists/123/view/similar-artists?limit=5")
        #expect(MusicAPIRequest.artistSearch("  ", storefront: "tw") == nil)
    }
}

@Suite("Imported songs: tags for browsing")
struct ImportedSongTagTests {
    @Test("An index written before genre/composer existed still loads; tags reach the list entries")
    func oldIndex() throws {
        let old = """
        {"songs":[{"id":"file:1","storedName":"1.mp3","originalName":"a.mp3","title":"A","artist":"B","album":"C",
        "duration":10,"byteCount":5,"contentHash":"h","addedAt":"2026-01-01T00:00:00Z"}]}
        """
        let lib = try ImportedSongLibrary.decode(Data(old.utf8))
        #expect(lib.songs.first?.genre == nil)
        var withTags = lib
        let s = ImportedSong(id: "file:2", storedName: "2.mp3", originalName: "b.mp3", title: "T", duration: 1,
                             byteCount: 1, contentHash: "h2", addedAt: Date(), genre: "Jazz", composer: "C", year: 1959,
                             isCompilation: true)
        _ = withTags.add(s)
        let e = try #require(withTags.entries.first { $0.id == "file:2" })
        #expect(e.genre == "Jazz" && e.composer == "C" && e.year == 1959 && e.isCompilation == true)
    }

    @Test("Year from ID3/MP4 date tags")
    func year() {
        #expect(ImportedSong.year(fromTag: "1999") == 1999)
        #expect(ImportedSong.year(fromTag: "2004-05-01T00:00:00Z") == 2004)
        #expect(ImportedSong.year(fromTag: "99") == nil)
        #expect(ImportedSong.year(fromTag: "abcd") == nil)
    }
}
