import Foundation
import Testing
@testable import NanoOnWatchCore

@Suite("Widget shared snapshot and refresh throttle")
struct Nano7WidgetStateTests {
    let song = Nano7NowPlayingSnapshot(
        title: "Song A", artist: "Artist", album: "Album", isPlaying: true,
        artworkURL: URL(string: "https://example.com/a.jpg"), hasEmbeddedArtwork: false,
        updatedAt: Date(timeIntervalSince1970: 100))

    @Test("Snapshot encodes and decodes every field; bad data decodes to nil")
    func codec() throws {
        let data = try song.encoded()
        let back = Nano7NowPlayingSnapshot.decoded(from: data)
        #expect(back == song)
        #expect(Nano7NowPlayingSnapshot.decoded(from: Data("not json".utf8)) == nil)

        var local = song
        local.title = "匯入歌曲"
        local.artist = "演出者"
        local.album = ""
        local.isPlaying = false
        local.artworkURL = nil
        local.hasEmbeddedArtwork = true
        #expect(Nano7NowPlayingSnapshot.decoded(from: try local.encoded()) == local)
    }

    @Test("Display equality ignores updatedAt but not song, state or cover")
    func sameDisplay() {
        var later = song
        later.updatedAt = Date(timeIntervalSince1970: 500)
        #expect(song.sameDisplay(as: later))

        var pause = song
        pause.isPlaying = false
        #expect(!song.sameDisplay(as: pause))

        var otherSong = song
        otherSong.title = "Song B"
        #expect(!song.sameDisplay(as: otherSong))

        var otherCover = song
        otherCover.artworkURL = nil
        #expect(!song.sameDisplay(as: otherCover))

        var embedded = song
        embedded.hasEmbeddedArtwork = true
        #expect(!song.sameDisplay(as: embedded))

        #expect(Nano7NowPlayingSnapshot.empty.sameDisplay(as: nil))
        #expect(Nano7NowPlayingSnapshot.empty.sameDisplay(as: .empty))
        #expect(!song.sameDisplay(as: nil))
        #expect(!Nano7NowPlayingSnapshot.empty.sameDisplay(as: song))
    }

    @Test("Elapsed-time ticks never reload the widget")
    func elapsedTicks() {
        var gate = Nano7WidgetRefreshGate(minimumInterval: 1)
        #expect(gate.decide(for: song, now: 10) == .reload)
        for i in 1...20 {
            var tick = song
            tick.updatedAt = Date(timeIntervalSince1970: 100 + Double(i) * 0.5)
            #expect(gate.decide(for: tick, now: 10 + Double(i) * 0.5) == .unchanged)
        }
    }

    @Test("A song or play/pause change reloads, and clears reload too")
    func visibleChanges() {
        var gate = Nano7WidgetRefreshGate(minimumInterval: 1)
        #expect(gate.decide(for: .empty, now: 0) == .unchanged)
        #expect(gate.decide(for: song, now: 10) == .reload)
        #expect(gate.decide(for: song, now: 12) == .unchanged)

        var paused = song
        paused.isPlaying = false
        #expect(gate.decide(for: paused, now: 13) == .reload)

        var next = song
        next.title = "Song B"
        #expect(gate.decide(for: next, now: 14) == .reload)

        #expect(gate.decide(for: .empty, now: 15) == .reload)
        #expect(gate.decide(for: .empty, now: 16) == .unchanged)
    }

    @Test("Changes inside the minimum interval are throttled and retried afterwards")
    func throttle() {
        var gate = Nano7WidgetRefreshGate(minimumInterval: 1)
        #expect(gate.decide(for: song, now: 10) == .reload)
        var paused = song
        paused.isPlaying = false
        #expect(gate.decide(for: paused, now: 10.25) == .throttled(retryAfter: 0.75))
        // Still the old published state: the same pending pause is not dropped.
        #expect(gate.decide(for: paused, now: 10.5) == .throttled(retryAfter: 0.5))
        #expect(gate.decide(for: paused, now: 11.0) == .reload)
        #expect(gate.decide(for: paused, now: 11.2) == .unchanged)
    }

    @Test("A nil nowPlaying becomes the empty snapshot; embedded cover waits for its flag")
    func fromNowPlaying() {
        let info = NowPlayingInfo(title: "A", artist: "B", album: "C", isPlaying: false)
        let s = Nano7NowPlayingSnapshot(nowPlaying: info, hasEmbeddedArtwork: false, at: Date(timeIntervalSince1970: 42))
        #expect(s.title == "A" && s.artist == "B" && s.album == "C" && !s.isPlaying)
        #expect(!s.hasEmbeddedArtwork)
        #expect(s.updatedAt == Date(timeIntervalSince1970: 42))
        let none = Nano7NowPlayingSnapshot(nowPlaying: nil, hasEmbeddedArtwork: false, at: Date(timeIntervalSince1970: 43))
        #expect(none.isEmpty)
    }
}

@Suite("Entity catalog filtering and sorting")
struct Nano7EntityCatalogTests {
    private func entry(_ id: String, _ title: String, _ artist: String = "", kind: MusicEntryKind = .playlist) -> MusicEntry {
        MusicEntry(id: id, kind: kind, title: title, artist: artist, isLibrary: true)
    }

    @Test("Entries are filtered by kind, blanks dropped, duplicate IDs kept once")
    func filterKind() {
        let list = [
            entry("p1", "The Best"),
            entry("p2", ""),
            entry("p3", "   "),
            entry("p4", "Another", kind: .album),
            entry("p1", "Duplicate"),
            entry("p5", "Alpha"),
        ]
        let playlists = Nano7EntityCatalog.entries(list, kind: .playlist)
        #expect(playlists.map(\.id) == ["p5", "p1"])
        #expect(playlists.map(\.title) == ["Alpha", "The Best"])
        #expect(Nano7EntityCatalog.entries(list, kind: .artist).isEmpty)
    }

    @Test("Sorting follows the nano's library order: articles, case, accents, numbers")
    func sortOrder() {
        let list = [
            entry("1", "track 10"),
            entry("2", "Track 2"),
            entry("3", "beta"),
            entry("4", "The Gamma"),
            entry("5", "alpha"),
            entry("6", "Éclair"),
            entry("7", "epsilon"),
        ]
        let sorted = Nano7EntityCatalog.entries(list, kind: .playlist).map(\.title)
        #expect(sorted == ["alpha", "beta", "Éclair", "epsilon", "The Gamma", "Track 2", "track 10"])
    }

    @Test("Search matches title or artist, ignoring case, accents and width")
    func search() {
        let list = [
            entry("p1", "Road Trip", "The Drivers"),
            entry("p2", "Café del Mar"),
            entry("p3", "工作時的音樂", "樂團"),
            entry("a1", "Road Trip", "", kind: .album),
        ]
        #expect(Nano7EntityCatalog.entries(list, kind: .playlist, matching: "ROAD").map(\.id) == ["p1"])
        #expect(Nano7EntityCatalog.entries(list, kind: .playlist, matching: "drivers").map(\.id) == ["p1"])
        #expect(Nano7EntityCatalog.entries(list, kind: .playlist, matching: "cafe").map(\.id) == ["p2"])
        #expect(Nano7EntityCatalog.entries(list, kind: .playlist, matching: "工作").map(\.id) == ["p3"])
        #expect(Nano7EntityCatalog.entries(list, kind: .playlist, matching: "nothing").isEmpty)
    }

    @Test("An artist's songs match the artist name and play in title order")
    func artistSongs() {
        let songs = [
            entry("s1", "Zebra", "Demo Artist", kind: .song),
            entry("s2", "Apple", "demo artist", kind: .song),
            entry("s3", "Other", "Someone", kind: .song),
            entry("s4", "Mango", "Éclair", kind: .song),
            entry("s5", "Dupe", "Demo Artist", kind: .song),
            entry("s5", "Dupe", "Demo Artist", kind: .song),
        ]
        #expect(Nano7EntityCatalog.songs(ofArtist: "DEMO ARTIST", in: songs).map(\.title) == ["Apple", "Dupe", "Zebra"])
        #expect(Nano7EntityCatalog.songs(ofArtist: "eclair", in: songs).map(\.title) == ["Mango"])
        #expect(Nano7EntityCatalog.songs(ofArtist: "", in: songs).isEmpty)
        #expect(Nano7EntityCatalog.songs(ofArtist: "Nobody", in: songs).isEmpty)
    }

    @Test("Radio favourites are filtered by name, deduplicated and sorted")
    func radioStations() {
        let a = RadioStation(id: "a", name: "ICRT", streamURL: "https://example.com/a")
        let b = RadioStation(id: "b", name: "Hit FM", streamURL: "https://example.com/b")
        let c = RadioStation(id: "c", name: "icrt", streamURL: "https://example.com/c")
        let d = RadioStation(id: "d", name: "  ", streamURL: "https://example.com/d")
        let e = RadioStation(id: "a", name: "Duplicate", streamURL: "https://example.com/e")
        let list = [a, b, c, d, e]
        #expect(Nano7EntityCatalog.radioStations(list).map(\.id) == ["b", "a", "c"])
        #expect(Nano7EntityCatalog.radioStations(list, matching: "hit").map(\.id) == ["b"])
        #expect(Nano7EntityCatalog.radioStations(list, matching: "ICRT").map(\.id) == ["a", "c"])
        #expect(Nano7EntityCatalog.radioStations(list, matching: "jazz").isEmpty)
    }
}
