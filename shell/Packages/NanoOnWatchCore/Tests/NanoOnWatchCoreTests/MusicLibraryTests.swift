import Foundation
import Testing
@testable import NanoOnWatchCore

/// A small library with every case the lists must handle: articles, accents,
/// numbers, CJK, missing tags, two albums with one name, spoken word, Apple Music.
enum LibraryFixtures {
    static func song(_ id: String, _ title: String, artist: String, album: String, genre: String = "Electronic",
                     composer: String = "", track: Int = 0, disc: Int = 0, albumArtist: String = "",
                     file: Bool = true, source: TrackSource = .local, kind: MediaKind = .song,
                     released: Date? = nil) -> MusicTrack {
        MusicTrack(id: id, title: title, artist: artist, album: album, genre: genre, composer: composer,
                   duration: 30, albumArtist: albumArtist, mediaKind: kind, trackNumber: track, discNumber: disc,
                   releaseDate: released, fileName: file ? "\(id).m4a" : nil, source: source)
    }

    static let library = MusicLibrary(
        tracks: [
            song("s1", "Zebra Tone", artist: "The Oscillators", album: "Waves", track: 2, disc: 1),
            song("s2", "Alpha Tone", artist: "The Oscillators", album: "Waves", track: 1, disc: 1),
            song("s3", "Ångström", artist: "Sine Ensemble", album: "Greatest Hits", genre: "Classical", composer: "A. Tuner", track: 1),
            song("s4", "Bell", artist: "Square Wave Trio", album: "Greatest Hits", composer: "A. Tuner", track: 1),
            song("s5", "10 Hertz", artist: "4 Hertz", album: "Low End", track: 1),
            song("s6", "2 Hertz", artist: "4 Hertz", album: "Low End", track: 2),
            song("s7", "周波數", artist: "周波數樂團", album: "周波", genre: "Pop", track: 1),
            song("s8", "", artist: "", album: "", genre: "", track: 0),
            song("p1", "Episode 2", artist: "Tone Talk", album: "Tone Talk", genre: "Podcast", kind: .podcast,
                 released: Date(timeIntervalSince1970: 2_000_000)),
            song("p2", "Episode 1", artist: "Tone Talk", album: "Tone Talk", genre: "Podcast", kind: .podcast,
                 released: Date(timeIntervalSince1970: 1_000_000)),
            song("b1", "Part 1", artist: "Narrator", album: "A Book of Tones", track: 1, kind: .audiobook),
        ],
        playlists: [
            LibraryPlaylist(id: "pl1", name: "Evening", trackIDs: ["s4", "missing", "s1"]),
        ]
    )

    static let appleMusic = MusicLibrary(
        tracks: [
            // The same song as s2: only the local copy should show.
            song("am1", "ALPHA TONE", artist: "the oscillators", album: "waves", file: false, source: .appleMusic),
            song("am2", "Cloud Song", artist: "Sky Band", album: "Up There", file: false, source: .appleMusic),
        ],
        playlists: [LibraryPlaylist(id: "ampl", name: "Apple Mix", trackIDs: [], source: .appleMusic, entriesLoaded: false)]
    )

    static var playableSongs: [MusicTrack] { MusicCatalog(library: library, language: .en).songs.filter(\.isPlayable) }
}

/// Tiny deterministic random input for property tests.
struct PropertyRNG {
    var g: SeededGenerator
    init(_ seed: UInt64) { g = SeededGenerator(seed: seed) }
    mutating func int(_ r: ClosedRange<Int>) -> Int { Int.random(in: r, using: &g) }
    mutating func pick<T>(_ a: [T]) -> T { a[int(0...(a.count - 1))] }
    mutating func word() -> String {
        let parts = ["The ", "a ", "An ", "", "", "Å", "é", "Z", "b", "B", "1", "10", "2", "周", "#", " ", "x", "Y", "the"]
        return (0..<int(0...4)).map { _ in pick(parts) }.joined()
    }
}

@Suite("Library sorting and index letters")
struct LibrarySortTests {
    @Test("iTunes article and accent rules")
    func sortKeys() {
        #expect(LibrarySort.sortKey("The Oscillators") == "oscillators")
        #expect(LibrarySort.sortKey("A Book of Tones") == "book of tones")
        #expect(LibrarySort.sortKey("An Echo") == "echo")
        #expect(LibrarySort.sortKey("The") == "the", "a bare article is a word, not an article")
        #expect(LibrarySort.sortKey("Ångström") == "angstrom")
        #expect(LibrarySort.indexLetter("The Oscillators") == "O")
        #expect(LibrarySort.indexLetter("Ångström") == "A")
        #expect(LibrarySort.indexLetter("4 Hertz") == "#")
        #expect(LibrarySort.indexLetter("周波數") == "#")
        #expect(LibrarySort.indexLetter("") == "#")
    }

    @Test("Numbers compare as numbers inside a letter group")
    func numeric() {
        #expect(LibrarySort.precedes("2 Hertz", "10 Hertz"))
        #expect(LibrarySort.precedes("Zebra", "1 Up"), "letters come before #")
    }

    @Test("precedes is a strict total order", arguments: [UInt64(1), 7, 42, 2026])
    func totalOrder(seed: UInt64) {
        var rng = PropertyRNG(seed)
        let words = (0..<60).map { _ in rng.word() }
        for a in words {
            #expect(!LibrarySort.precedes(a, a))
            for b in words where a != b {
                #expect(LibrarySort.precedes(a, b) != LibrarySort.precedes(b, a), "\(a) vs \(b)")
            }
        }
        let sorted = words.sorted(by: LibrarySort.precedes)
        for i in sorted.indices.dropLast() {
            #expect(!LibrarySort.precedes(sorted[i + 1], sorted[i]))
        }
        // Sections: letters appear once each, in A–Z then # order, pointing at rows that start them.
        let sections = LibrarySort.sections(forSortedTitles: sorted)
        #expect(Set(sections.map(\.letter)).count == sections.count)
        #expect(sections.map(\.firstRow) == sections.map(\.firstRow).sorted())
        for s in sections { #expect(LibrarySort.indexLetter(sorted[s.firstRow]) == s.letter) }
        if let hash = sections.firstIndex(where: { $0.letter == "#" }) { #expect(hash == sections.count - 1) }
    }
}

@Suite("Music catalog")
struct MusicCatalogTests {
    let en = MusicCatalog(library: LibraryFixtures.library, language: .en)

    @Test("Songs list holds songs only, A–Z with # last")
    func songs() {
        #expect(en.songs.map(\.id) == ["s2", "s3", "s4", "s8", "s1", "s6", "s5", "s7"])
        #expect(!en.songs.contains { $0.isSpokenWord })
    }

    @Test("Missing tags use the firmware's Unknown labels in both languages")
    func unknownLabels() {
        #expect(en.artists.contains { $0.title == "Unknown Artist" })
        #expect(en.albums.contains { $0.title == "Unknown Album" })
        #expect(en.genres.contains { $0.title == "Unknown Genre" })
        #expect(en.composers.contains { $0.title == "Unknown Composer" })
        #expect(en.songs.contains { $0.displayTitle(.en) == "Unknown Track" })
        let zh = MusicCatalog(library: LibraryFixtures.library, language: .zhTW)
        #expect(zh.artists.contains { $0.title == "未知的演出者" })
        #expect(zh.albums.contains { $0.title == "未知的專輯" })
    }

    @Test("Two albums with the same name by different artists stay apart")
    func albumKeys() {
        let hits = en.albums.filter { $0.title == "Greatest Hits" }
        #expect(hits.count == 2)
        #expect(Set(hits.compactMap(\.subtitle)) == ["Sine Ensemble", "Square Wave Trio"])
    }

    @Test("Album songs in disc and track order; artist albums; genre albums")
    func drillDown() {
        let waves = en.albums.first { $0.title == "Waves" }!
        #expect(en.tracks(in: .album(waves.id)).map(\.id) == ["s2", "s1"])
        #expect(en.albums(in: .artist("4 Hertz")).map(\.title) == ["Low End"])
        #expect(en.tracks(in: .album(en.albums(in: .artist("4 Hertz"))[0].id)).map(\.id) == ["s5", "s6"])
        #expect(en.albums(in: .genre("Classical")).map(\.subtitle) == ["Sine Ensemble"])
        #expect(en.tracks(in: .composer("A. Tuner")).map(\.id) == ["s3", "s4"])
        #expect(en.title(of: MusicAlbumScope.artist("")) == "Unknown Artist")
    }

    @Test("Playlists keep their order and skip missing items")
    func playlists() {
        #expect(en.tracks(in: .playlist("pl1")).map(\.id) == ["s4", "s1"])
    }

    @Test("Podcast episodes in release order; audiobooks in their own list")
    func spokenWord() {
        #expect(en.podcasts.count == 1)
        #expect(en.tracks(in: .collection(.podcast, en.podcasts[0].id)).map(\.id) == ["p2", "p1"])
        #expect(en.audiobooks.map(\.title) == ["A Book of Tones"])
        #expect(en.audiobooks[0].indexLetter == "B")
        #expect(en.iTunesU.isEmpty)
    }

    @Test("Apple Music is merged browse-only and a song already on the watch shows once")
    func merge() {
        let merged = LibraryFixtures.library.merged(withAppleMusic: LibraryFixtures.appleMusic)
        let c = MusicCatalog(library: merged, language: .en)
        #expect(!c.songs.contains { $0.id == "am1" })
        let cloud = c.songs.first { $0.id == "am2" }!
        #expect(!cloud.isPlayable)
        let sky = c.artists.first { $0.title == "Sky Band" }!
        #expect(!sky.isPlayable && sky.source == .appleMusic)
        #expect(c.playlists.contains { $0.id == "ampl" && !$0.isPlayable })
        #expect(!c.shuffleCandidates.contains { $0.id == "am2" })
        // Merging is idempotent and never loses a local track.
        #expect(merged.merged(withAppleMusic: LibraryFixtures.appleMusic) == merged)
        #expect(Set(LibraryFixtures.library.tracks.map(\.id)).isSubset(of: Set(merged.tracks.map(\.id))))
    }

    @Test("Every song appears in exactly one artist group and one album group", arguments: [UInt64(3), 99])
    func partition(seed: UInt64) {
        var rng = PropertyRNG(seed)
        let tracks = (0..<80).map { i in
            LibraryFixtures.song("r\(i)", rng.word(), artist: rng.pick(["", "X", "The X", "y", "周"]),
                                 album: rng.pick(["", "A", "B", "a"]), genre: rng.pick(["", "G", "H"]),
                                 track: rng.int(0...3), disc: rng.int(0...2),
                                 albumArtist: rng.pick(["", "", "Comp"]), file: rng.int(0...1) == 1,
                                 kind: rng.pick([.song, .song, .podcast]))
        }
        let c = MusicCatalog(library: MusicLibrary(tracks: tracks), language: .en)
        let songIDs = c.songs.map(\.id).sorted()
        #expect(c.artists.flatMap(\.trackIDs).sorted() == songIDs)
        #expect(c.albums.flatMap(\.trackIDs).sorted() == songIDs)
        #expect(c.genres.flatMap(\.trackIDs).sorted() == songIDs)
        for g in c.artists { #expect(g.isPlayable == g.trackIDs.contains { c.track(id: $0)!.isPlayable }) }
        #expect(c.shuffleCandidates.allSatisfy { $0.isPlayable && !$0.isSpokenWord })
    }
}

@Suite("Playback queue")
struct PlaybackQueueTests {
    let songs = LibraryFixtures.playableSongs

    @Test("Starting a list leaves out items that cannot play")
    func skipsUnplayable() {
        var all = songs
        all.insert(LibraryFixtures.song("x", "Cloud", artist: "", album: "", file: false, source: .appleMusic), at: 1)
        var pb = PlaybackState(seed: 1)
        pb.play(all, startAt: 2)
        #expect(pb.queue.count == songs.count)
        #expect(pb.currentTrack?.id == all[2].id)
        #expect(pb.isPlaying)
    }

    @Test("Previous restarts after 3 s, goes back before")
    func previous() {
        var pb = PlaybackState(seed: 1)
        pb.play(songs, startAt: 2)
        pb.sync(elapsed: 10)
        let token = pb.trackToken
        pb.previousTrack()
        #expect(pb.currentIndex == 2 && pb.elapsed == 0 && pb.trackToken != token)
        pb.previousTrack()
        #expect(pb.currentIndex == 1)
    }

    @Test("End of the queue stops unless repeat all")
    func endOfQueue() {
        var pb = PlaybackState(seed: 1)
        pb.play(songs, startAt: songs.count - 1)
        pb.trackDidFinish()
        #expect(!pb.isPlaying && pb.currentIndex == 0)
        pb.play(songs, startAt: songs.count - 1)
        pb.repeatMode = .all
        pb.trackDidFinish()
        #expect(pb.isPlaying && pb.currentIndex == 0)
    }

    @Test("Shuffle is reproducible from its seed and keeps the current song first")
    func shuffleOrder() {
        let a = PlaybackState.shuffledOrder(songs, keepingFirst: songs[3].id, seed: 9)
        let b = PlaybackState.shuffledOrder(songs, keepingFirst: songs[3].id, seed: 9)
        #expect(a == b)
        #expect(a.first?.id == songs[3].id)
        #expect(a.map(\.id).sorted() == songs.map(\.id).sorted())
    }

    @Test("Random transport sequences keep the queue consistent", arguments: Array(UInt64(1)...UInt64(25)))
    func randomOperations(seed: UInt64) {
        var rng = PropertyRNG(seed)
        var pb = PlaybackState(seed: seed)
        pb.play(songs, startAt: rng.int(0...(songs.count - 1)))
        for _ in 0..<200 {
            let before = pb.currentTrack?.id
            switch rng.int(0...8) {
            case 0: pb.nextTrack()
            case 1: pb.previousTrack()
            case 2: pb.trackDidFinish()
            case 3:
                pb.toggleShuffle()
                #expect(pb.currentTrack?.id == before, "shuffle never changes the song that is playing")
            case 4: pb.repeatMode.cycle()
            case 5: pb.sync(elapsed: Double(rng.int(0...40)))
            case 6:
                pb.seek(to: Double(rng.int(-10...60)))
                #expect(pb.elapsed >= 0 && pb.elapsed <= (pb.currentTrack?.duration ?? 0))
                pb.didApplySeek()
            case 7: pb.togglePlayPause()
            default: pb.play(songs, startAt: rng.int(0...(songs.count - 1)), shuffled: rng.int(0...3) == 0)
            }
            #expect(pb.queue.indices.contains(pb.currentIndex))
            #expect(pb.queue.map(\.id).sorted() == pb.listOrder.map(\.id).sorted())
            #expect(Set(pb.queue.map(\.id)).count == pb.queue.count)
            if !pb.isShuffle { #expect(pb.queue == pb.listOrder) }
        }
    }

    @Test("Refreshing after a sync drops removed files and keeps the current song")
    func refresh() {
        var pb = PlaybackState(seed: 1)
        pb.play(songs, startAt: 1)
        let current = pb.currentTrack!.id
        let gone = songs[0].id
        pb.refresh { id in id == gone ? nil : LibraryFixtures.library.track(id: id) }
        #expect(pb.currentTrack?.id == current)
        #expect(!pb.queue.contains { $0.id == gone })
        pb.refresh { _ in nil }
        #expect(pb.currentTrack == nil && !pb.isPlaying)
    }
}

@Suite("Library sync metadata")
struct LibrarySyncTests {
    let meta = TrackMetadata(id: "pid-1", title: "Tone", artist: "Sine", album: "Waves", duration: 31,
                             playCount: 4, rating: 3, lastPlayed: Date(timeIntervalSince1970: 100))

    @Test("Metadata survives the transferFile property list")
    func roundTrip() throws {
        let plist: [String: Any] = try meta.propertyList()
        #expect(TrackMetadata(propertyList: plist) == meta)
        #expect(TrackMetadata(propertyList: ["other": 1]) == nil)
    }

    @Test("Import is idempotent and keeps what happened on the watch")
    func upsert() {
        var lib = MusicLibrary()
        lib.upsert(meta, fileName: "pid-1.m4a", artworkFile: nil)
        let once = lib
        lib.upsert(meta, fileName: "pid-1.m4a", artworkFile: nil)
        #expect(lib == once)
        lib.recordPlay(id: "pid-1", at: Date(timeIntervalSince1970: 500))
        lib.setRating(id: "pid-1", stars: 5)
        var again = meta
        again.title = "Tone (Remastered)"
        lib.upsert(again, fileName: nil, artworkFile: nil)
        let t = lib.track(id: "pid-1")!
        #expect(t.title == "Tone (Remastered)")
        #expect(t.fileName == "pid-1.m4a", "an update without a file keeps the file")
        #expect(t.playCount == 5 && t.playsSinceSync == 1)
        #expect(t.lastPlayed == Date(timeIntervalSince1970: 500))
        #expect(t.rating == 5 && t.ratingEditedOnWatch)
        let reports = lib.pendingStatsReports()
        #expect(reports == [TrackStatsReport(id: "pid-1", playsSinceSync: 1, lastPlayed: Date(timeIntervalSince1970: 500), rating: 5)])
        lib.markStatsReported(reports)
        #expect(lib.pendingStatsReports().isEmpty)
        #expect(lib.tracks.count == 1)
    }

    @Test("Removing a track removes it from playlists and returns its files")
    func remove() {
        var lib = LibraryFixtures.library
        #expect(lib.remove(trackID: "s4") == ["s4.m4a"])
        #expect(lib.playlists[0].trackIDs == ["missing", "s1"])
        #expect(lib.remove(trackID: "nope").isEmpty)
        lib.upsert(PlaylistMetadata(id: "pl1", name: "Late", trackIDs: ["s1"]))
        #expect(lib.playlists.count == 1 && lib.playlists[0].name == "Late")
        lib.remove(playlistID: "pl1")
        #expect(lib.playlists.isEmpty)
    }

    @Test("File names from another device stay inside the library folder", arguments: ["../../etc", "a/b", "", "周", "ok-1_2", ".."])
    func safeNames(id: String) {
        let name = LibraryFiles.audioFileName(id: id, sourceExtension: "M4A/../x")
        #expect(!name.contains("/") && !name.hasPrefix("."))
        #expect(name.hasSuffix(".m4ax") || name.hasSuffix(".m4a"))
        #expect(!LibraryFiles.artworkFileName(id: id).contains("/"))
    }
}

@MainActor
@Suite("Store and the library")
struct StoreLibraryTests {
    func makeStore() -> NanoOSStore {
        let store = NanoOSStore(defaults: UserDefaults(suiteName: "NanoLib-\(UUID().uuidString)")!)
        store.localLibrary = LibraryFixtures.library
        store.appleMusicLibrary = LibraryFixtures.appleMusic
        return store
    }

    @Test("Tapping an Apple Music item explains it and leaves playback alone")
    func browseOnly() {
        let store = makeStore()
        let songs = store.catalog.songs
        let cloud = songs.firstIndex { $0.id == "am2" }!
        #expect(!store.playFromList(songs, startAt: cloud))
        #expect(store.playback.currentTrack == nil)
        #expect(store.informationalOverlay != nil)
        #expect(store.playFromList(songs, startAt: 0))
        #expect(store.currentRoute == .nowPlaying)
    }

    @Test("A finished track counts a play and a rating is saved")
    func stats() {
        let store = makeStore()
        var events: [LibraryEvent] = []
        store.onLibraryEvent = { events.append($0) }
        store.playFromList(store.catalog.songs, startAt: 0)
        let id = store.playback.currentTrack!.id
        store.playbackTrackDidFinish(at: Date(timeIntervalSince1970: 9))
        store.playFromList(store.catalog.songs, startAt: 0)
        store.rateCurrentTrack(7)
        #expect(store.localLibrary.track(id: id)?.playCount == 1)
        #expect(store.localLibrary.track(id: id)?.rating == 5)
        #expect(store.playback.currentTrack?.rating == 5)
        #expect(events == [.played(id: id, at: Date(timeIntervalSince1970: 9)), .rated(id: id, stars: 5)])
    }

    @Test("Now Playing with nothing loaded shuffles the songs on the watch")
    func nowPlayingShuffles() {
        let store = makeStore()
        store.openApp(.nowPlaying)
        #expect(store.playback.isPlaying && store.playback.isShuffle)
        #expect(store.playback.queue.allSatisfy { $0.isPlayable && !$0.isSpokenWord })
    }

    @Test("Only accepted feed episodes open the phone remote")
    func phoneEpisode() throws {
        let store = makeStore()
        let local = try #require(store.catalog.library.tracks.first { $0.isPlayable && $0.isSpokenWord })
        let feed = MusicTrack(id: "feed:1:a7", title: "Stream", artist: "Host", album: "Show",
                              duration: 60, isSpokenWord: true, mediaKind: .podcast)
        var requests: [String] = []
        store.playEpisode = { id in
            requests.append(id)
            return id == feed.id
        }
        let items = [local, feed]
        #expect(!store.playFromList(items, startAt: items.count))
        #expect(store.playFromList(items, startAt: 1))
        #expect(store.currentRoute == .iphoneRemote)
        #expect(store.playback.currentTrack == nil)
        #expect(store.playFromList(items, startAt: 0))
        #expect(store.currentRoute == .nowPlaying)
        #expect(store.playback.currentTrack?.id == local.id)
        #expect(requests == [feed.id, local.id])
    }

    @Test("A spoken-word item resumes from its bookmark")
    func bookmark() {
        let store = makeStore()
        let podcasts = store.catalog.tracks(in: .collection(.podcast, store.catalog.podcasts[0].id))
        store.playFromList(podcasts, startAt: 0)
        store.playback.sync(elapsed: 12)
        store.playFromList(store.catalog.songs, startAt: 0)
        #expect(store.localLibrary.track(id: podcasts[0].id)?.bookmark == 12)
        store.playFromList(podcasts, startAt: 0)
        #expect(store.playback.elapsed == 12 && store.playback.pendingSeek == 12)
    }

    @Test("Changing the language relabels unknown tags")
    func language() {
        let store = makeStore()
        store.settings.language = .en
        #expect(store.catalog.artists.contains { $0.title == "Unknown Artist" })
        store.settings.language = .zhTW
        #expect(store.catalog.artists.contains { $0.title == "未知的演出者" })
    }
}

@Suite("Voice memos")
struct VoiceMemoTests {
    func state() -> VoiceMemoState {
        var vm = VoiceMemoState()
        for i in 0..<3 {
            vm.toggleRecord()
            vm.elapsed = 5
            vm.stopAndSave(id: "m\(i)", date: Date(timeIntervalSince1970: Double(i) * 60), fileName: "m\(i).m4a")
        }
        return vm
    }

    @Test("Memos leave the watch only after the iPhone confirms")
    func transfer() {
        var vm = state()
        #expect(vm.pendingTransfers.map(\.id) == ["m0", "m1", "m2"])
        #expect(vm.confirmTransferred(id: "m0") == nil, "never sent: a stray confirmation deletes nothing")
        vm.markSending(id: "m0")
        #expect(vm.pendingTransfers.map(\.id) == ["m1", "m2"])
        vm.transferFailed(id: "m0")
        #expect(vm.pendingTransfers.first?.id == "m0")
        vm.markSending(id: "m0")
        #expect(vm.confirmTransferred(id: "m0")?.fileName == "m0.m4a")
        #expect(vm.memos.map(\.id) == ["m2", "m1"])
    }

    @Test("Random transfer events never lose an unconfirmed memo", arguments: Array(UInt64(1)...UInt64(10)))
    func transferProperty(seed: UInt64) {
        var rng = PropertyRNG(seed)
        var vm = state()
        var confirmed: Set<String> = []
        for _ in 0..<60 {
            let id = rng.pick(["m0", "m1", "m2", "zz"])
            switch rng.int(0...2) {
            case 0: vm.markSending(id: id)
            case 1: vm.transferFailed(id: id)
            default: if vm.confirmTransferred(id: id) != nil { confirmed.insert(id) }
            }
            #expect(Set(vm.memos.map(\.id)).union(confirmed) == ["m0", "m1", "m2"])
            #expect(Set(vm.memos.map(\.id)).isDisjoint(with: confirmed))
        }
    }

    @Test("A tap shorter than 0.2 s saves nothing")
    func tooShort() {
        var vm = VoiceMemoState()
        vm.toggleRecord()
        vm.elapsed = 0.1
        #expect(vm.stopAndSave() == nil)
        #expect(vm.memos.isEmpty && !vm.isRecording)
    }

    @Test("Labels cycle through all six and file names sort by date")
    func labelsAndNames() {
        var tag = VoiceMemoTag.memo
        var seen: [VoiceMemoTag] = []
        for _ in 0..<6 { seen.append(tag); tag = tag.next }
        #expect(seen == VoiceMemoTag.nano6 && tag == .memo)
        #expect(VoiceMemoTag.presentation.next == .memo)
        let a = VoiceMemoNaming.fileName(for: Date(timeIntervalSince1970: 100), id: "../x")
        let b = VoiceMemoNaming.fileName(for: Date(timeIntervalSince1970: 200), id: "y")
        #expect(a < b && !a.contains("/"))
        #expect(VoiceMemoNaming.duration(75) == "1:15")
        #expect(VoiceMemoNaming.duration(3725) == "1:02:05")
        let utc = TimeZone(identifier: "UTC")!
        #expect(VoiceMemoNaming.dateTime(Date(timeIntervalSince1970: 0), .en, timeZone: utc) == "1/1/70 12:00 AM")
        #expect(VoiceMemoNaming.dateTime(Date(timeIntervalSince1970: 13 * 3600), .zhTW, timeZone: utc) == "1970/1/1 下午1:00")
    }

    @Test("The VU needle follows the printed scale, is monotonic and stays on the plate")
    func needle() {
        for mark in VUMeter.scale {
            #expect(abs(VUMeter.needleDegrees(forDB: mark.db) - mark.degrees) < 1e-9)
        }
        #expect(VUMeter.needleDegrees(forDB: -160) == VUMeter.scale.first!.degrees)
        #expect(VUMeter.needleDegrees(forDB: 6) == VUMeter.scale.last!.degrees)
        #expect(VUMeter.needleDegrees(forDB: -.infinity) == VUMeter.scale.first!.degrees)
        var last = -Double.infinity
        for step in 0...700 {
            let a = VUMeter.needleDegrees(forDB: -70 + Double(step) * 0.1)
            #expect(a >= last)
            last = a
        }
        var needle = -53.0
        for _ in 0..<50 {
            let next = VUMeter.smoothed(current: needle, target: 20, dt: 0.1)
            #expect(next >= needle && next <= 20)
            needle = next
        }
        #expect(abs(needle - 20) < 0.01)
    }
}

@MainActor
@Suite("Store voice memo intents")
struct StoreVoiceMemoTests {
    @Test("Recording pauses music, saves under its start time and reports every change")
    func intents() {
        let store = NanoOSStore(defaults: UserDefaults(suiteName: "NanoMemo-\(UUID().uuidString)")!)
        store.localLibrary = LibraryFixtures.library
        var events: [VoiceMemoEvent] = []
        store.onVoiceMemoEvent = { events.append($0) }
        store.playFromList(store.catalog.songs, startAt: 0)
        store.voiceMemoRecordButton()
        #expect(!store.playback.isPlaying && store.voiceMemo.isRecording)
        let file = store.voiceMemo.recordingFileName
        #expect(file?.hasSuffix(".aac") == true)
        store.voiceMemoRecordButton()
        #expect(store.voiceMemo.isPaused)
        store.voiceMemo.elapsed = 4
        store.voiceMemoStop()
        let memo = store.voiceMemo.memos[0]
        #expect(memo.fileName == file && memo.duration == 4 && memo.transfer == .pending)
        store.cycleVoiceMemoLabel(id: memo.id)
        store.toggleVoiceMemoPlayback(id: memo.id)
        #expect(store.voiceMemo.playingMemoID == memo.id)
        store.deleteVoiceMemo(id: memo.id)
        #expect(store.voiceMemo.playingMemoID == nil && store.voiceMemo.memos.isEmpty)
        var labelled = memo
        labelled.tag = .podcast
        #expect(events == [.saved(memo), .updated(labelled), .deleted(labelled)])
    }
}
