#if DEBUG
import Foundation
import NanoOnWatchCore
import Observation

/// Debug-only stand-in account for screenshots and the Simulator, where MusicKit
/// has no library. Selected only when the launch arguments ask for it
/// (`-clioDemo YES`); Release builds never compile this file's contents.
@MainActor
@Observable
final class ClioDemoMusicBackend: MusicAccountBackend {
    let kind = MusicAccountKind.device
    let capabilities = MusicCapabilities.device
    private(set) var access = MusicBackendAccess.ready
    private(set) var nowPlaying: NowPlayingInfo?
    private(set) var revision = 0
    let songs: [MusicEntry]
    private var playlists: [MusicEntry]
    private var playlistSongs: [String: [MusicEntry]]
    private var queue = PlayerPlayQueue(items: [], startAt: 0)
    private var queueEntries: [MusicEntry] = []
    @ObservationIgnored private var clock: Task<Void, Never>?
    @ObservationIgnored private var nowPlayingObserver: ((NowPlayingInfo?) -> Void)?

    init() {
        typealias Spec = (String, String, String, String?, String?, Int?, Int, [PlayerAudioVariant])
        let specs: [Spec] = [
            ("Open Door", "Maple Avenue", "Morning Rooms", "Indie", "Ada Lin", 2019, 257, [.lossless]),
            ("長長的下午", "巷口樂團", "午後散步", "Mandopop", "林以安", 2021, 269, [.lossless]),
            ("Quiet Engines", "North Static", "Signal Hill", "Alternative", "Theo Marsh", 2018, 387, [.lossless, .dolbyAtmos]),
            ("海邊的信", "藍色公路", "潮汐", "Mandopop", "陳若帆", 2020, 268, [.lossless]),
            ("Slow Bloom", "June Avery", "Greenhouse", "R&B", "June Avery", 2022, 184, [.dolbyAtmos]),
            ("夜車", "白日夢工廠", "夜車", "Mandopop", "周以恆", 2019, 245, [.lossless]),
            ("Neon Weather", "Kite Season", "Neon Weather", "R&B", "Mara Quinn", 2023, 230, [.lossless]),
            ("First Light", "The Long Fields", "Fieldnotes", "Rock", "Sam Hollis", 2017, 185, [.lossless]),
        ] + [
            // A long album name and enough tracks to scroll: checks title wrapping
            // inside the safe area and the bar's collapsed title.
            "Harbour Lights", "Salt and Cedar", "The Ferry at Six", "Lantern Row", "Tidewater",
            "North Pier", "Low Fog", "Paper Boats", "Gull Song", "Last Crossing",
        ].enumerated().map { i, title in
            (title, "Marlow & the Quiet Hours", "Letters from the Northern Coast (Expanded Edition)",
             "Folk", "Ines Marlow", 2024, 200 + i * 13, [.lossless])
        }
        let popular = specs.enumerated().map { i, s in
            MusicEntry(id: "clio-s\(i)", kind: .song, title: s.0, artist: s.1, album: s.2,
                       durationMs: s.6 * 1000, trackNumber: i + 1, isLibrary: true,
                       genre: s.3, composer: s.4, year: s.5, playCount: (i * 7) % 23)
        }
        songs = popular + Self.classical(startIndex: popular.count) + Self.many(ClioDebug.demoSongs)
        playlists = [
            MusicEntry(id: "clio-p1", kind: .playlist, title: "late night", isLibrary: true, canEdit: true),
            MusicEntry(id: "clio-p2", kind: .playlist, title: "weekend", isLibrary: true, canEdit: true),
        ]
        playlistSongs = [
            "clio-p1": [songs[0], songs[4], songs[3]],
            "clio-p2": [songs[1], songs[2], songs[5]],
        ]
        variants = Dictionary(uniqueKeysWithValues: specs.enumerated().map { ($0.offset, $0.element.7) })
        if ClioDebug.nowPlaying {
            // -clioDemoTrack N starts on song N (the symphony starts at 18).
            let start = songs.indices.contains(ClioDebug.demoTrack) ? ClioDebug.demoTrack : 0
            startAt(songs[start], elapsed: ClioDebug.demoElapsed)
        }
    }

    private var variants: [Int: [PlayerAudioVariant]] = [:]

    /// Filler for long lists: Latin and Chinese titles across the alphabet.
    private static func many(_ count: Int) -> [MusicEntry] {
        let hanzi = ["夜", "海", "風", "山", "春", "雨", "城", "月", "花", "路"]
        return (0..<max(0, count)).map { i in
            let letter = String(UnicodeScalar(UInt8(65 + i % 26)))
            let title = i % 7 == 0 ? "\(hanzi[i / 7 % 10])的第 \(i) 首" : "\(letter)-side \(i)"
            return MusicEntry(id: "clio-m\(i)", kind: .song, title: title, artist: "\(letter) Band \(i / 40)",
                              album: "\(letter) Album \(i / 10)", durationMs: 200_000, trackNumber: i % 10 + 1, isLibrary: true)
        }
    }

    /// A classical album, as MusicKit gives one: a four-movement symphony with
    /// its work and movement fields filled, then a one-movement overture. The
    /// orchestra and conductor are made up.
    private static func classical(startIndex: Int) -> [MusicEntry] {
        let work = "Symphony No. 7 in A Major, Op. 92"
        let movements: [(String, Int)] = [
            ("Poco sostenuto - Vivace", 820), ("Allegretto", 500),
            ("Presto - Assai meno presto", 525), ("Allegro con brio", 530),
        ]
        let numerals = ["I", "II", "III", "IV"]
        let album = "Beethoven: Symphony No. 7 · Coriolan Overture"
        let artist = "Harbour Chamber Orchestra & Elin Varga"
        var entries = movements.enumerated().map { i, m in
            MusicEntry(id: "clio-s\(startIndex + i)", kind: .song,
                       title: "\(work): \(numerals[i]). \(m.0)", artist: artist, album: album,
                       durationMs: m.1 * 1000, trackNumber: i + 1, isLibrary: true,
                       genre: "Classical", composer: "Ludwig van Beethoven", year: 2022,
                       playCount: 3, workName: work, movementName: m.0,
                       movementNumber: i + 1, movementCount: movements.count)
        }
        entries.append(MusicEntry(id: "clio-s\(startIndex + movements.count)", kind: .song,
                                  title: "Coriolan Overture, Op. 62", artist: artist, album: album,
                                  durationMs: 498 * 1000, trackNumber: movements.count + 1,
                                  isLibrary: true, genre: "Classical",
                                  composer: "Ludwig van Beethoven", year: 2022, playCount: 1))
        // A second recording of the same symphony, for the work page.
        let other = "Beethoven: Symphonies Nos. 7 & 8"
        let otherArtist = "Northfield Philharmonic & Tomas Reyes"
        let base = startIndex + entries.count
        entries += movements.enumerated().map { i, m in
            MusicEntry(id: "clio-s\(base + i)", kind: .song,
                       title: "\(work): \(numerals[i]). \(m.0)", artist: otherArtist, album: other,
                       durationMs: (m.1 - 20) * 1000, trackNumber: i + 1, isLibrary: true,
                       genre: "Classical", composer: "Ludwig van Beethoven", year: 1987,
                       playCount: 0, workName: work, movementName: m.0,
                       movementNumber: i + 1, movementCount: movements.count)
        }
        return entries
    }

    private static func info(_ s: MusicEntry, elapsed: TimeInterval, playing: Bool,
                             variants: [PlayerAudioVariant]?) -> NowPlayingInfo {
        NowPlayingInfo(title: s.title, artist: s.artist, album: s.album,
                       duration: Double(s.durationMs ?? 0) / 1000, elapsed: elapsed,
                       isPlaying: playing, audioVariants: variants, composer: s.composer,
                       workName: s.workName, movementName: s.movementName,
                       movementNumber: s.movementNumber, movementCount: s.movementCount,
                       genreNames: s.genre.map { [$0] })
    }

    private func variants(for entry: MusicEntry) -> [PlayerAudioVariant]? {
        guard let i = songs.firstIndex(where: { $0.id == entry.id }) else { return nil }
        return variants[i]
    }

    private func startAt(_ entry: MusicEntry, elapsed: TimeInterval = 0) {
        guard let index = songs.firstIndex(where: { $0.id == entry.id }) else { return }
        queue = PlayerPlayQueue(items: songs.map(\.id), startAt: index)
        queueEntries = songs
        publish(Self.info(entry, elapsed: elapsed, playing: true, variants: variants(for: entry)))
        startClock()
    }

    private func publish(_ info: NowPlayingInfo?) {
        nowPlaying = info
        nowPlayingObserver?(info)
    }

    private func startClock() {
        clock?.cancel()
        clock = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.nowPlaying?.isPlaying == true else { continue }
                if self.nowPlaying!.elapsed < self.nowPlaying!.duration { self.nowPlaying!.elapsed += 1 }
            }
        }
    }

    func authorize() async {}
    func signOut() {}

    func library(_ kind: MusicEntryKind) async throws -> [MusicEntry] {
        switch kind {
        case .song: return songs
        case .playlist: return playlists
        case .album:
            var seen = Set<String>()
            return songs.compactMap { s in
                guard seen.insert(s.album).inserted else { return nil }
                return MusicEntry(id: "clio-al-\(s.album)", kind: .album, title: s.album, artist: s.artist, isLibrary: true)
            }
        case .artist:
            var seen = Set<String>()
            return songs.compactMap { s in
                guard seen.insert(s.artist).inserted else { return nil }
                return MusicEntry(id: "clio-ar-\(s.artist)", kind: .artist, title: s.artist, isLibrary: true)
            }
        }
    }

    func children(of entry: MusicEntry) async throws -> [MusicEntry] {
        switch entry.kind {
        case .playlist: return playlistSongs[entry.id] ?? []
        case .album: return songs.filter { $0.album == entry.title }
        case .artist:
            let albums = try await library(.album).filter { $0.artist == entry.title }
            var list: [MusicEntry] = []
            for a in albums { list += songs.filter { $0.album == a.title } }
            return list
        case .song: return []
        }
    }

    func search(_ term: String) async throws -> MusicSearchResults {
        let hits = songs.filter { song in
            song.title.localizedCaseInsensitiveContains(term)
                || song.workName.map { term.localizedCaseInsensitiveContains($0) } == true
        }
        return MusicSearchResults(songs: hits)
    }

    func isEditable(_ playlist: MusicEntry) -> Bool { playlist.canEdit }

    func play(_ list: [MusicEntry], startAt index: Int) async throws {
        // As the system player does: the song before stays, then nothing, then the song.
        if let delay = UserDefaults.standard.object(forKey: "clioStartDelay").flatMap({ Double("\($0)") }) {
            try? await Task.sleep(for: .seconds(delay / 2))
            clock?.cancel()
            publish(nil)
            try? await Task.sleep(for: .seconds(delay / 2))
        }
        guard list.indices.contains(index) else { return }
        var q = PlayerPlayQueue(items: list.map(\.id), startAt: index)
        q.repeatMode = queue.repeatMode
        if queue.shuffled { q.setShuffle(true) }
        queue = q
        queueEntries = list
        show(playing: true)
    }

    func playShuffled(_ list: [MusicEntry]) async throws {
        guard !list.isEmpty else { return }
        try await play(list, startAt: Int.random(in: list.indices))
        setPlaybackModes(repeat: queue.repeatMode, shuffle: true)
    }

    private func show(playing: Bool) {
        guard let i = queue.currentItemIndex, queueEntries.indices.contains(i) else { return }
        let s = queueEntries[i]
        publish(Self.info(s, elapsed: 0, playing: playing, variants: variants(for: s)))
        startClock()
    }

    func setPlaybackModes(repeat mode: PlayerRepeatMode, shuffle: Bool) {
        queue.repeatMode = mode
        queue.setShuffle(shuffle)
    }

    func shakeToRandom() {
        var g = SystemRandomNumberGenerator()
        queue.shakeToRandom(using: &g)
        show(playing: true)
    }

    func togglePlayPause() {
        nowPlaying?.isPlaying.toggle()
        nowPlayingObserver?(nowPlaying)
    }
    func resume() { nowPlaying?.isPlaying = true; startClock(); nowPlayingObserver?(nowPlaying) }
    func pause() { nowPlaying?.isPlaying = false; nowPlayingObserver?(nowPlaying) }
    func skipForward() { if queue.skipForward() { show(playing: nowPlaying?.isPlaying ?? true) } }
    func skipBackward() { if queue.skipBackward() { show(playing: nowPlaying?.isPlaying ?? true) } }
    func seek(to seconds: TimeInterval) {
        let duration = nowPlaying?.duration ?? seconds
        nowPlaying?.elapsed = min(max(0, seconds), duration)
    }

    // MARK: Following the system Music player (補充 1 debug stand-in)

    func setNowPlayingObserver(_ handler: ((NowPlayingInfo?) -> Void)?) {
        nowPlayingObserver = handler
        handler?(nowPlaying)
    }

    func refreshSystemState() {}

    func systemTrackEntry() -> MusicEntry? {
        guard let i = queue.currentItemIndex, queueEntries.indices.contains(i) else { return nil }
        return queueEntries[i]
    }

    func systemTrackPosition() -> (index: Int, count: Int)? { queue.trackNumber }

    func systemUpNext(limit: Int) -> [MusicEntry] {
        guard strangeQueue == nil else { return [] }
        return queue.upcoming(limit).compactMap { queueEntries.indices.contains($0) ? queueEntries[$0] : nil }
    }

    func currentPlaybackModes() -> (repeat: PlayerRepeatMode, shuffle: Bool)? {
        (queue.repeatMode, queue.shuffled)
    }

    /// `-clioDemoQueue foreign|shuffled`: as if the queue were not ClioPod's.
    private var strangeQueue: UpNextEditing? = switch UserDefaults.standard.string(forKey: "clioDemoQueue") {
    case "foreign": .foreignQueue
    case "shuffled": .systemShuffle
    default: nil
    }
    var tracksSystemQueue: Bool { true }
    var upNextEditing: UpNextEditing { strangeQueue ?? .available }
    func playUpNext(at offset: Int) { if queue.jump(toUpcoming: offset) { show(playing: true); revision += 1 } }
    func enqueue(_ songs: [MusicEntry], next: Bool) async throws {
        queueEntries += songs
        queue.enqueue(songs.map(\.id), next: next)
        revision += 1
    }
    func takeOverQueue() async throws { strangeQueue = nil }
    func moveUpNext(from: IndexSet, to: Int) { queue.moveUpcoming(from: from, to: to); revision += 1 }
    func removeUpNext(at offsets: IndexSet) { queue.removeUpcoming(at: offsets); revision += 1 }

    /// Debug launch argument stand-in for the system Music app starting playback
    /// while ClioPod's own source is on screen (simulator has no Music app).
    func simulateSystemPlayback(trackIndex: Int = 0, elapsed: TimeInterval = 106) {
        guard songs.indices.contains(trackIndex) else { return }
        startAt(songs[trackIndex], elapsed: elapsed)
    }

    func createPlaylist(name: String, songs list: [MusicEntry]) async throws {
        _ = try await createPlaylistReturningID(name: name, songs: list)
    }

    func createPlaylistReturningID(name: String, songs list: [MusicEntry]) async throws -> String? {
        let p = MusicEntry(id: "clio-p-\(UUID().uuidString)", kind: .playlist, title: name, isLibrary: true, canEdit: true)
        playlists.append(p)
        playlistSongs[p.id] = list
        revision += 1
        return p.id
    }

    func replaceItems(of playlist: MusicEntry, with songs: [MusicEntry]) async throws -> Bool {
        guard playlists.first(where: { $0.id == playlist.id })?.canEdit == true else { return false }
        playlistSongs[playlist.id] = songs
        revision += 1
        return true
    }

    func add(_ songs: [MusicEntry], to playlist: MusicEntry) async throws {
        playlistSongs[playlist.id, default: []] += songs
        revision += 1
    }

    func addToLibrary(_ entries: [MusicEntry]) async throws { revision += 1 }
}
#endif
