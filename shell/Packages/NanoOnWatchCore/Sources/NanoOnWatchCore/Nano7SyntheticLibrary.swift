#if DEBUG
import Foundation

// A reproducible 50,000-song synthetic library for the scale work (ticket H).
// Debug/test-only: Release builds (app, watch app, widgets) do not carry it.
// Deterministic: the same spec always gives byte-identical entries, so timings
// and cache tests compare like with like.
//
// Shape of the default (`Spec.large`): 50,000 songs, 8,000 albums, 5,000 artists,
// 400 genres, 3,000 composers, 500 playlists. It mixes compilations, songs with
// missing tags, songs that exist only in the cloud (Sync Library), and text the
// real library has: CJK (Chinese, Japanese, Korean), emoji, very long names,
// names starting with "The"/"A"/"An", digits and symbols.

public struct PlayerSyntheticLibrary: Sendable {
    public struct Spec: Sendable, Equatable {
        public var songCount: Int
        public var albumCount: Int
        public var artistCount: Int
        public var genreCount: Int
        public var composerCount: Int
        public var playlistCount: Int
        public var seed: UInt64

        public init(songCount: Int = 50_000, albumCount: Int = 8_000, artistCount: Int = 5_000,
                    genreCount: Int = 400, composerCount: Int = 3_000, playlistCount: Int = 500,
                    seed: UInt64 = 0x4E414E4F37) {
            self.songCount = songCount
            self.albumCount = albumCount
            self.artistCount = artistCount
            self.genreCount = genreCount
            self.composerCount = composerCount
            self.playlistCount = playlistCount
            self.seed = seed
        }

        public static let large = Spec()
    }

    public let spec: Spec
    /// Every song, in generation order (use `PlayerLibraryIndex` to sort them).
    public let songs: [MusicEntry]
    /// Artist list entries (`syn-artist-…`), one per distinct generated artist.
    public let artists: [MusicEntry]
    /// Album list entries (`syn-album-…`), one per distinct generated album.
    public let albums: [MusicEntry]
    /// Playlist entries (`syn-playlist-…`).
    public let playlists: [MusicEntry]
    /// The songs of each playlist, by playlist id.
    public let playlistSongs: [String: [MusicEntry]]
    /// Distinct genre and composer names the generator used (for test checks).
    public let genreNames: [String]
    public let composerNames: [String]

    public var summary: String {
        "\(songs.count) songs, \(albums.count) albums, \(artists.count) artists, \(genreNames.count) genres, \(composerNames.count) composers, \(playlists.count) playlists"
    }
}

/// SplitMix64: small, fast, reproducible across platforms and Swift versions.
struct PlayerSplitMix64 {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func int(_ upper: Int) -> Int { upper <= 0 ? 0 : Int(next() % UInt64(upper)) }
    mutating func int(_ range: ClosedRange<Int>) -> Int { range.lowerBound + int(range.count) }
    mutating func chance(_ percent: Int) -> Bool { int(100) < percent }
}

extension PlayerSyntheticLibrary {
    public static let artworkTemplate = "https://is1-ssl.mzstatic.com/image/thumb/Music/{w}x{h}bb.jpg"

    /// Fixed vocabulary so the generator makes no locale-dependent strings.
    private static let cjkPieces = ["夜曲", "春風", "月光", "彩虹", "星塵", "東京", "서울", "雨の日", "さくら", "永遠",
                                    "晴れ", "바다", "花火", "故鄉", "stream", "旅人", "旋律", "心跳"]
    private static let emojiPieces = ["🌙", "🎧", "🔥", "✨", "💫", "🌸", "🎸", "🌊", "☀️", "🐈", "🚀", "🎹"]

    public static func generate(_ spec: Spec = .large) -> PlayerSyntheticLibrary {
        var rng = PlayerSplitMix64(seed: spec.seed)
        let songCount = max(0, spec.songCount)
        let albumCount = max(1, min(spec.albumCount, max(1, songCount)))
        let artistCount = max(1, spec.artistCount)
        let genreCount = max(1, spec.genreCount)
        let composerCount = max(1, spec.composerCount)
        let playlistCount = max(0, spec.playlistCount)

        // Genres: 400 names; a few start with digits/symbols, CJK or emoji.
        let plainGenres = ["Rock", "Pop", "Jazz", "Classical", "Hip-Hop", "Country", "Electronic", "Folk",
                           "Blues", "R&B", "Metal", "Alternative", "Soundtrack", "World", "Reggae", "Latin"]
        var genreNames: [String] = []
        genreNames.reserveCapacity(genreCount)
        for i in 0..<genreCount {
            switch i {
            case 0..<plainGenres.count: genreNames.append(plainGenres[i])
            case plainGenres.count..<(plainGenres.count + 60): genreNames.append("\(cjkPieces[i % cjkPieces.count]) \(plainGenres[i % plainGenres.count])")
            case (plainGenres.count + 60)..<(plainGenres.count + 80): genreNames.append("\(emojiPieces[i % emojiPieces.count]) \(plainGenres[(i / 2) % plainGenres.count])")
            case (plainGenres.count + 80)..<(plainGenres.count + 90): genreNames.append("\(i - 80) Bit")
            default: genreNames.append("Genre \(String(format: "%03d", i))")
            }
        }

        // Composers: 3,000 names, traditional and pop writers.
        var composerNames: [String] = []
        composerNames.reserveCapacity(composerCount)
        for i in 0..<composerCount {
            switch i {
            case 0..<40:
                composerNames.append(["Bach", "Mozart", "Beethoven", "Chopin", "Debussy", "Satie", "Liszt", "Brahms"][i % 8] + " " + String(format: "%02d", i / 8))
            case 40..<120: composerNames.append("\(cjkPieces[i % cjkPieces.count]) 作曲 \(i)")
            case 120..<130: composerNames.append("\(emojiPieces[i % emojiPieces.count]) Composer")
            default: composerNames.append("Composer \(String(format: "%04d", i))")
            }
        }

        // Artists: 5,000 names. Leading "The"/"A"/"An", digits/symbols, CJK, emoji, long.
        var artistNames: [String] = []
        artistNames.reserveCapacity(artistCount)
        for i in 0..<artistCount {
            let base = "Artist \(String(format: "%04d", i))"
            switch i % 20 {
            case 0: artistNames.append("The \(base)")
            case 1: artistNames.append("A \(base)")
            case 2: artistNames.append("An \(base)")
            case 3: artistNames.append("\(1000 + i) \(base)")
            case 4: artistNames.append("!!! \(base)")
            case 5: artistNames.append("\(cjkPieces[i % cjkPieces.count])\(cjkPieces[(i + 3) % cjkPieces.count])")
            case 6: artistNames.append("\(emojiPieces[i % emojiPieces.count]) \(base)")
            case 7: artistNames.append("\(base) " + String(repeating: "Ensemble ", count: 8) + "Orchestra")
            case 8: artistNames.append(i == 8 ? "Various Artists" : "VA \(i)")
            default: artistNames.append(base)
            }
        }

        // Albums: 8,000 titles, each with a primary artist.
        var albumTitles: [String] = []
        var albumArtists: [Int] = []
        var albumIsCompilation: [Bool] = []
        albumTitles.reserveCapacity(albumCount)
        for i in 0..<albumCount {
            let base = "Album \(String(format: "%04d", i))"
            switch i % 25 {
            case 0: albumTitles.append("The \(base)")
            case 1: albumTitles.append("\(cjkPieces[i % cjkPieces.count]) \(cjkPieces[(i + 5) % cjkPieces.count]) \(i)")
            case 2: albumTitles.append("\(emojiPieces[i % emojiPieces.count]) \(base)")
            case 3: albumTitles.append("\(base) " + String(repeating: "Deluxe ", count: 10) + "Edition")
            case 4: albumTitles.append("\(i) Years of \(base)")
            case 5: albumTitles.append("(Untitled) \(base)")
            default: albumTitles.append(base)
            }
            albumArtists.append(i % artistCount)
            albumIsCompilation.append(i % 10 == 0)
        }

        // Songs per album: start with one each so every album exists, then deal the
        // rest to pseudo-random albums (compilations get a mix of artists).
        var perAlbum = [Int](repeating: 0, count: albumCount)
        var remaining = songCount
        if albumCount > 0 {
            for a in 0..<min(albumCount, remaining) { perAlbum[a] += 1; remaining -= 1 }
        }
        while remaining > 0 && albumCount > 0 {
            let a = rng.int(albumCount)
            let room = 30 - perAlbum[a]
            if room > 0 { perAlbum[a] += 1; remaining -= 1 }
        }
        // Any leftover when albums are full (tiny album counts): keep adding to album 0.
        if remaining > 0 { perAlbum[0] += remaining }

        var songs: [MusicEntry] = []
        songs.reserveCapacity(songCount)
        let baseDate = Date(timeIntervalSince1970: 1_325_376_000)  // 2012-01-01, the nano 7 era
        var index = 0
        for a in 0..<albumCount {
            let count = perAlbum[a]
            guard count > 0 else { continue }
            let compilation = albumIsCompilation[a]
            for track in 0..<count {
                let i = index
                index += 1
                let title: String
                switch i % 17 {
                case 0: title = "The \(cjkPieces[i % cjkPieces.count]) Song"
                case 1: title = "\(emojiPieces[i % emojiPieces.count]) \(cjkPieces[(i + 1) % cjkPieces.count])"
                case 2: title = "\(i). \(cjkPieces[(i + 2) % cjkPieces.count]) (Live)"
                case 3: title = "Song \(String(format: "%05d", i)) " + String(repeating: "Very Long Title ", count: 7) + "End"
                case 4: title = "A \(["Day", "Night", "Dream", "Memory"][i % 4])"
                case 5: title = "\(cjkPieces[i % cjkPieces.count])の\(cjkPieces[(i + 4) % cjkPieces.count])"
                default: title = "Song \(String(format: "%05d", i))"
                }
                let missingArtist = rng.chance(2)
                let artist: String = missingArtist ? "" : (compilation ? artistNames[rng.int(artistCount)] : artistNames[albumArtists[a]])
                let missingGenre = rng.chance(4)
                let genre: String? = missingGenre ? nil : genreNames[rng.int(genreCount)]
                let composer: String? = rng.chance(18) ? nil : composerNames[rng.int(composerCount)]
                let year: Int? = rng.chance(8) ? nil : 1960 + rng.int(67)
                let trackNumber: Int? = rng.chance(10) ? nil : track + 1
                let durationMs = (90 + rng.int(330)) * 1000
                let playCount = rng.int(4) == 0 ? 0 : rng.int(500)
                let downloaded = rng.int(100) < 60
                let added = baseDate.addingTimeInterval(Double(rng.int(400_000_000)))
                let hasArtwork = rng.chance(95)
                songs.append(MusicEntry(
                    id: "syn-s\(String(format: "%06d", i))", kind: .song, title: title, artist: artist,
                    album: albumTitles[a], durationMs: durationMs, trackNumber: trackNumber,
                    artworkTemplate: hasArtwork ? Self.artworkTemplate : nil, isLibrary: true,
                    genre: genre, composer: composer, year: year, playCount: playCount,
                    isCompilation: compilation ? true : nil, isDownloaded: downloaded, libraryAddedAt: added))
            }
        }

        // Some duplicate songs (same title+artist, another album), as real libraries have.
        if songs.count > 500 {
            for k in stride(from: 0, to: 500, by: 25) where !songs[k].artist.isEmpty {
                let j = k + 500
                if j < songs.count {
                    songs[j].title = songs[k].title
                    songs[j].artist = songs[k].artist
                }
            }
        }

        let artists: [MusicEntry] = (0..<artistCount).map { i in
            MusicEntry(id: "syn-artist-\(String(format: "%05d", i))", kind: .artist, title: artistNames[i],
                       isLibrary: true)
        }
        let albums: [MusicEntry] = (0..<albumCount).map { a in
            MusicEntry(id: "syn-album-\(String(format: "%05d", a))", kind: .album, title: albumTitles[a],
                       artist: albumIsCompilation[a] ? "Various Artists" : artistNames[albumArtists[a]],
                       artworkTemplate: Self.artworkTemplate, isLibrary: true)
        }

        var playlists: [MusicEntry] = []
        var playlistSongs: [String: [MusicEntry]] = [:]
        playlists.reserveCapacity(playlistCount)
        for p in 0..<playlistCount {
            let id = "syn-playlist-\(String(format: "%03d", p))"
            let name: String = p == 0 ? "示範播放列表"
                : p % 7 == 0 ? "\(emojiPieces[p % emojiPieces.count]) Mix \(p)"
                : p % 11 == 0 ? "\(cjkPieces[p % cjkPieces.count]) 精選 \(p)"
                : "Playlist \(p)"
            playlists.append(MusicEntry(id: id, kind: .playlist, title: name, artist: "",
                                        artworkTemplate: Self.artworkTemplate, isLibrary: true, canEdit: p % 2 == 0))
            let size = 10 + rng.int(90)
            var members: [MusicEntry] = []
            members.reserveCapacity(size)
            let start = rng.int(max(1, songs.count))
            for j in 0..<size where songs.count > 0 {
                members.append(songs[(start + j * 37) % songs.count])
            }
            playlistSongs[id] = members
        }

        return PlayerSyntheticLibrary(spec: spec, songs: songs, artists: artists, albums: albums,
                                     playlists: playlists, playlistSongs: playlistSongs,
                                     genreNames: genreNames, composerNames: composerNames)
    }
}
#endif

#if DEBUG && !CLIO_STORE
public typealias Nano7SyntheticLibrary = PlayerSyntheticLibrary
typealias Nano7SplitMix64 = PlayerSplitMix64
#endif
