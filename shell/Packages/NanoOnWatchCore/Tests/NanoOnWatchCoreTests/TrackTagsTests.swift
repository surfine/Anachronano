import Foundation
import Testing
@testable import NanoOnWatchCore

@Suite("Song details from tags, ratings and lyrics")
struct TrackTagsTests {

    // MARK: Ratings

    @Test("POPM bytes map to the stars taggers write", arguments: [
        (0, 0), (1, 1), (31, 1), (64, 2), (95, 2), (128, 3), (159, 3), (196, 4), (223, 4), (224, 5), (255, 5),
    ])
    func popmStars(byte: Int, stars: Int) {
        #expect(TrackTags.stars(popmByte: byte) == stars)
    }

    @Test("A POPM frame body gives the byte after the e-mail")
    func popmFrame() {
        var d = Data("Windows Media Player 9 Series".utf8)
        d.append(0)
        d.append(196)
        d.append(contentsOf: [0, 0, 0, 7])
        #expect(TrackTags.popmRating(frame: d) == 196)
        #expect(TrackTags.popmRating(frame: Data([0, 255])) == 255)
        #expect(TrackTags.popmRating(frame: Data("no-terminator".utf8)) == nil)
        #expect(TrackTags.popmRating(frame: Data([0x61, 0])) == nil)
    }

    @Test("MPMediaItem ratings are clamped to 0–5")
    func mediaItemStars() {
        #expect(TrackTags.stars(mediaItemRating: -1) == 0)
        #expect(TrackTags.stars(mediaItemRating: 3) == 3)
        #expect(TrackTags.stars(mediaItemRating: 9) == 5)
    }

    // MARK: Numbers

    @Test("ID3 TRCK/TPOS text")
    func numberText() {
        #expect(TrackTags.numberPair("3/12") == (3, 12))
        #expect(TrackTags.numberPair(" 03 / 12 ") == (3, 12))
        #expect(TrackTags.numberPair("7") == (7, nil))
        #expect(TrackTags.numberPair("0/0") == (nil, nil))
        #expect(TrackTags.numberPair("x") == (nil, nil))
        #expect(TrackTags.numberPair(nil) == (nil, nil))
    }

    @Test("MP4 trkn/disk data")
    func numberData() {
        #expect(TrackTags.numberPair(mp4Data: Data([0, 0, 0, 3, 0, 12, 0, 0])) == (3, 12))
        #expect(TrackTags.numberPair(mp4Data: Data([0, 0, 0, 2, 0, 2])) == (2, 2))
        #expect(TrackTags.numberPair(mp4Data: Data([0, 0, 1, 0])) == (256, nil))
        #expect(TrackTags.numberPair(mp4Data: Data([0, 0])) == (nil, nil))
    }

    // MARK: Lyrics

    private func uslt(encoding: UInt8, descriptor: Data, text: Data, terminator: Data) -> Data {
        var d = Data([encoding])
        d.append(contentsOf: Array("eng".utf8))
        d.append(descriptor)
        d.append(terminator)
        d.append(text)
        return d
    }

    @Test("USLT in Latin-1, UTF-8, UTF-16 with BOM and UTF-16BE")
    func usltEncodings() {
        let latin = uslt(encoding: 0, descriptor: Data("desc".utf8),
                         text: "Caf\u{e9}\r\nline two".data(using: .isoLatin1)!, terminator: Data([0]))
        #expect(TrackTags.usltText(frame: latin) == "Café\nline two")

        let utf8 = uslt(encoding: 3, descriptor: Data(), text: Data("週波數\n第二行\n".utf8), terminator: Data([0]))
        #expect(TrackTags.usltText(frame: utf8) == "週波數\n第二行")

        let bom = Data([0xFF, 0xFE])
        let utf16 = uslt(encoding: 1, descriptor: bom + "d".data(using: .utf16LittleEndian)!,
                         text: bom + "Hello\rworld".data(using: .utf16LittleEndian)! + Data([0, 0]),
                         terminator: Data([0, 0]))
        #expect(TrackTags.usltText(frame: utf16) == "Hello\nworld")

        let be = uslt(encoding: 2, descriptor: Data(), text: "歌詞".data(using: .utf16BigEndian)!,
                      terminator: Data([0, 0]))
        #expect(TrackTags.usltText(frame: be) == "歌詞")
    }

    @Test("USLT that is empty or cut short gives nil")
    func usltMalformed() {
        #expect(TrackTags.usltText(frame: Data([3, 0x65, 0x6E])) == nil)
        #expect(TrackTags.usltText(frame: uslt(encoding: 3, descriptor: Data(), text: Data("  \n".utf8),
                                               terminator: Data([0]))) == nil)
        #expect(TrackTags.usltText(frame: uslt(encoding: 9, descriptor: Data(), text: Data("x".utf8),
                                               terminator: Data([0]))) == nil)
    }

    @Test("Lyrics within the cap travel; longer ones are flagged, not cut")
    func syncCap() {
        #expect(TrackTags.syncLyrics(nil) == ("", false))
        #expect(TrackTags.syncLyrics(" \r\n") == ("", false))
        #expect(TrackTags.syncLyrics("a\r\nb") == ("a\nb", false))
        let exact = String(repeating: "x", count: TrackTags.syncLyricsCap)
        #expect(TrackTags.syncLyrics(exact) == (exact, false))
        #expect(TrackTags.syncLyrics(exact + "y") == ("", true))
        // The cap counts UTF-8 bytes: 3 bytes per CJK character.
        let cjk = String(repeating: "歌", count: TrackTags.syncLyricsCap / 3 + 1)
        #expect(TrackTags.syncLyrics(cjk).unavailable)
    }

    // MARK: Now Playing extra screen (nano 6)

    @Test("The lyrics screen exists only with lyrics or a failed load")
    func extraInfo() {
        var t = MusicTrack(id: "a", title: "A", artist: "", album: "", duration: 1)
        #expect(NowPlayingExtraInfo.content(for: nil) == nil)
        #expect(NowPlayingExtraInfo.content(for: t) == nil)
        t.lyrics = " \n "
        #expect(NowPlayingExtraInfo.content(for: t) == nil)
        t.lyrics = "la la\r\nla"
        #expect(NowPlayingExtraInfo.content(for: t) == .lyrics("la la\nla"))
        t.lyrics = ""
        t.lyricsUnavailable = true
        #expect(NowPlayingExtraInfo.content(for: t) == .loadFailed)
    }
}

@Suite("Imported song tags reach the watch")
struct ImportedSongMetadataTests {
    private func song(lyrics: String? = nil) -> ImportedSong {
        ImportedSong(id: "file:1", storedName: "1.mp3", originalName: "a.mp3", title: "Song", artist: "Artist",
                     album: "Album", duration: 200, byteCount: 1000, contentHash: "h", addedAt: Date(timeIntervalSince1970: 0),
                     genre: "Jazz", composer: "Composer", year: 1999, isCompilation: true,
                     albumArtist: "Various", trackNumber: 3, discNumber: 2, rating: 4, lyrics: lyrics)
    }

    @Test("Every tag is in the track details")
    func metadata() {
        let m = ImportedSongLibrary.trackMetadata(song(lyrics: "words"))
        #expect(m.albumArtist == "Various" && m.genre == "Jazz" && m.composer == "Composer")
        #expect(m.trackNumber == 3 && m.discNumber == 2 && m.rating == 4)
        #expect(m.lyrics == "words" && m.lyricsUnavailable == nil)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        #expect(m.releaseDate.map { utc.component(.year, from: $0) } == 1999)
        let long = ImportedSongLibrary.trackMetadata(song(lyrics: String(repeating: "x", count: 9000)))
        #expect(long.lyrics.isEmpty && long.lyricsUnavailable == true)
    }

    @Test("The list entry carries the track number for the album list")
    func entry() {
        #expect(ImportedSongLibrary.entry(for: song()).trackNumber == 3)
    }

    @Test("An index saved before these tags still decodes")
    func oldIndex() throws {
        let json = """
        {"playlists":[],"songs":[{"id":"file:1","storedName":"1.mp3","originalName":"a.mp3","title":"T",
        "artist":"","album":"","duration":1,"byteCount":1,"contentHash":"h","addedAt":"2026-01-01T00:00:00Z"}]}
        """
        let lib = try ImportedSongLibrary.decode(Data(json.utf8))
        #expect(lib.songs.first?.lyrics == nil && lib.songs.first?.trackNumber == nil)
    }
}

@Suite("Lyrics in the sync")
struct LyricsSyncTests {
    @Test("Digests of songs without the flag are unchanged; the flag changes it")
    func digest() {
        let base = TrackMetadata(id: "1", title: "T", duration: 10, lyrics: "")
        var flagged = base
        flagged.lyricsUnavailable = true
        var explicitFalse = base
        explicitFalse.lyricsUnavailable = false
        #expect(SyncDigest.track(base) == SyncDigest.track(explicitFalse))
        #expect(SyncDigest.track(base) != SyncDigest.track(flagged))
        // The watch's copy digests the same as what the iPhone sent.
        var lib = MusicLibrary(tracks: [], playlists: [])
        lib.upsert(flagged, fileName: "1.m4a", artworkFile: nil)
        #expect(lib.tracks.first?.lyricsUnavailable == true)
        #expect(SyncDigest.track(lib.tracks[0]) == SyncDigest.track(flagged))
    }

    @Test("Metadata from an older iPhone app (no flag) decodes")
    func oldMetadata() throws {
        let m = TrackMetadata(id: "1", title: "T", duration: 1)
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(m)) as! [String: Any]
        json.removeValue(forKey: "lyricsUnavailable")
        let data = try JSONSerialization.data(withJSONObject: json)
        #expect(try JSONDecoder().decode(TrackMetadata.self, from: data).lyricsUnavailable == nil)
    }

    @Test("The planner reads details only for songs it adds or compares")
    func detailOnlyForSyncedSongs() {
        let tracks = (0..<5).map { i in
            PhoneTrack(metadata: TrackMetadata(id: "t\(i)", title: "T\(i)", duration: 10),
                       availability: .transferable, estimatedBytes: 10, hasArtwork: false)
        }
        let library = PhoneLibrary(tracks: tracks)
        let settings = MusicSyncSettings(mode: .manual, manualTrackIDs: ["t1", "t2"])
        // t2 is already on the watch with the digest of its lyric-less details.
        let onWatch = TrackMetadata(id: "t2", title: "T2", duration: 10)
        let inventory = WatchInventory(
            tracks: ["t2": InventoryTrack(digest: SyncDigest.track(onWatch), hasArtwork: false, bytes: 10)],
            capacity: WatchCapacity(totalBytes: 1 << 30, freeBytes: 1 << 30))
        var asked: [String] = []
        let plan = SyncPlanner.plan(music: library, musicSettings: settings, inventory: inventory, reserveBytes: 0) { m in
            asked.append(m.id)
            var m = m
            m.lyrics = "lyrics of \(m.id)"
            return m
        }
        #expect(Set(asked) == ["t1", "t2"])
        #expect(plan.addTracks.map(\.lyrics) == ["lyrics of t1"])
        #expect(plan.updateTracks.map(\.id) == ["t2"])
    }

    @Test("Track updates with lyrics are split by size")
    func batchesBySize() {
        let big = String(repeating: "x", count: 8000)
        let items = (0..<20).map { TrackMetadata(id: "\($0)", title: "T", duration: 1, lyrics: big) }
        let messages = SyncMessage.batchedTrackUpdates(items)
        #expect(messages.count > 1)
        var total = 0
        for case let .updateTracks(batch) in messages {
            total += batch.count
            let bytes = try? JSONEncoder().encode(SyncMessage.updateTracks(batch)).count
            #expect((bytes ?? .max) < 64 * 1024)
        }
        #expect(total == 20)
        // Small details still go 200 to a command.
        let small = (0..<450).map { TrackMetadata(id: "\($0)", title: "T", duration: 1) }
        #expect(SyncMessage.batchedTrackUpdates(small).count == 3)
    }
}

@Suite("Disc numbers in album order")
struct DiscOrderTests {
    private func song(_ id: String, disc: Int?, track: Int?) -> MusicEntry {
        MusicEntry(id: id, kind: .song, title: "T\(id)", artist: "A", album: "Double", trackNumber: track,
                   isLibrary: true, discNumber: disc)
    }

    @Test("An album lists disc 1, then disc 2, each by track")
    func albumTracks() {
        let songs = [song("d2t1", disc: 2, track: 1), song("d1t2", disc: 1, track: 2),
                     song("d2t2", disc: 2, track: 2), song("d1t1", disc: 1, track: 1), song("none", disc: nil, track: 3)]
        #expect(Nano7MusicBrowse.albumTracks(album: "Double", artist: "A", in: songs).map(\.id)
            == ["d1t1", "d1t2", "d2t1", "d2t2", "none"])
    }

    @Test("The library index orders an album the same way")
    func indexOrder() {
        let songs = [song("d2t1", disc: 2, track: 1), song("d1t2", disc: 1, track: 2), song("d1t1", disc: 1, track: 1)]
        let keys = Nano7LibraryIndex.SongKeys(songs: songs)
        let order = songs.indices.sorted { Nano7LibraryIndex.trackOrderIdx($0, $1, songs: songs, keys: keys) }
        #expect(order.map { songs[$0].id } == ["d1t1", "d1t2", "d2t1"])
    }

    @Test("Disc number from the Apple Music API and from imported tags")
    func sources() throws {
        let json = """
        {"data":[{"id":"i.1","type":"library-songs","attributes":{"name":"S","trackNumber":4,"discNumber":2}}]}
        """
        let e = try #require(try MusicAPIParser.page(Data(json.utf8)).items.first)
        #expect(e.discNumber == 2 && e.trackNumber == 4)
        let s = ImportedSong(id: "file:1", storedName: "1", originalName: "1", title: "T", duration: 1, byteCount: 1,
                             contentHash: "h", addedAt: Date(), trackNumber: 4, discNumber: 2)
        #expect(ImportedSongLibrary.entry(for: s).discNumber == 2)
    }

    @Test("A disc number change changes the library signature")
    func signature() {
        let a = Nano7LibrarySignature(songs: [song("x", disc: 1, track: 1)])
        let b = Nano7LibrarySignature(songs: [song("x", disc: 2, track: 1)])
        #expect(a != b)
    }
}

@Suite("nano 7: nano 6 lyrics page port (user-requested)")
struct Nano7LyricsPageTests {
    @Test("No lyrics, no page")
    func content() {
        #expect(Nano7LyricsPage.content(nil) == nil)
        #expect(Nano7LyricsPage.content(" \r\n") == nil)
        #expect(Nano7LyricsPage.content("a\r\nb") == "a\nb")
    }

    @Test("Left opens, right closes; vertical or short moves do neither")
    func swipes() {
        #expect(Nano7LyricsPage.isOpenSwipe(dx: -60, dy: 10))
        #expect(!Nano7LyricsPage.isOpenSwipe(dx: -30, dy: 0))
        #expect(!Nano7LyricsPage.isOpenSwipe(dx: -60, dy: 50))
        #expect(!Nano7LyricsPage.isOpenSwipe(dx: 60, dy: 0))
        #expect(Nano7LyricsPage.isCloseSwipe(dx: 60, dy: -10))
        #expect(!Nano7LyricsPage.isCloseSwipe(dx: -60, dy: 0))
        #expect(Nano7LyricsPage.slideSeconds == 0.27)
    }
}
