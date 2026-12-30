#if DEBUG
import Foundation
import NanoOnWatchCore
import Observation

/// Debug only (`-nanoPhoneMusicDemo YES`): stands in for the device account in
/// Simulator screenshots, where MusicKit has no library and cannot play. The
/// music tab shows a "示範資料" banner while it is on. Nothing plays; Now Playing
/// only shows the chosen song. Not in Release.
@MainActor
@Observable
final class DemoMusicBackend: MusicAccountBackend {
    let kind = MusicAccountKind.device
    let capabilities = MusicCapabilities.device
    private(set) var access = MusicBackendAccess.ready
    private(set) var nowPlaying: NowPlayingInfo?
    private(set) var revision = 0
    private var playlists: [MusicEntry]
    private var playlistSongs: [String: [MusicEntry]]
    let songs: [MusicEntry]

    init() {
        // (title, artist, album, genre, composer, year, compilation)
        typealias Spec = (String, String, String, String?, String?, Int?, Bool)
        let specs: [Spec] = [
            ("示範歌曲一", "示範演出者", "示範專輯", "Pop", "示範作曲者", 2012, false),
            ("示範歌曲二", "示範演出者", "示範專輯", "Pop", "示範作曲者", 2012, false),
            ("Demo Song Three", "Demo Artist", "Demo Album", "Jazz", "Demo Composer", 1999, false),
            ("Demo Song Four", "Demo Artist", "Demo Album", "Jazz", nil, 1999, false),
            ("Demo Song Five", "Another Demo Artist", "Second Demo Album", "Polka", nil, 1975, false)]
        // `-nanoPhoneMusicDemoLarge YES`: 40 more songs across the alphabet (index list) and
        // one long title (title scroll), spread over genres, composers and one compilation
        // album, so Genres, Composers, Compilations, Genius and Genius Mixes have data.
        let large = UserDefaults.standard.bool(forKey: "nanoPhoneMusicDemoLarge")
        let names = ["Ash", "Birch", "Cedar", "Dune", "Elm", "Fern", "Grove", "Hazel", "Iris", "Juniper", "Kelp", "Linden",
                     "Maple", "Nettle", "Oak", "Pine", "Quince", "Rowan", "Sage", "Thyme", "Umber", "Vine", "Willow",
                     "Yarrow", "Zinnia", "Aspen", "Basil", "Clover", "Daisy", "Lotus", "Moss", "Poppy", "Reed", "Tansy",
                     "Violet", "1999", "Wren", "Heather", "Ivy"]
        let artists = ["Demo Artist", "Demo Trio", "Demo Quartet", "Demo Soloist"]
        let genres = ["Jazz", "Pop", "Jazz", "Classical"]
        var extra: [Spec] = large ? [("Song With A Very Long Title That Does Not Fit On One Row", "Demo Artist", "Demo Album",
                                      "Jazz", nil, 1999, false)] : []
        if large {
            for (i, n) in names.enumerated() {
                let compilation = i % 7 == 3
                extra.append(("\(n) (Demo)", artists[i % 4], compilation ? "Demo Hits" : "\(artists[i % 4]) Album",
                              genres[i % 4], i % 4 == 3 ? ["Bach", "Mozart", "Satie"][i % 3] : nil, 1990 + i % 12,
                              compilation))
            }
        }
        songs = (specs + extra).enumerated().map { i, s in
            MusicEntry(id: "demo-s\(i)", kind: .song, title: s.0, artist: s.1, album: s.2,
                       durationMs: 200_000 + i * 13_000, trackNumber: i + 1, isLibrary: true,
                       genre: s.3, composer: s.4, year: s.5, playCount: (i * 7) % 23, isCompilation: s.6 ? true : nil)
        }
        playlists = [MusicEntry(id: "demo-p1", kind: .playlist, title: "示範播放列表", isLibrary: true, canEdit: true),
                     MusicEntry(id: "demo-p2", kind: .playlist, title: "編輯精選（示範）", artist: "Apple Music",
                                isLibrary: true, canEdit: false)]
        playlistSongs = ["demo-p1": [songs[0], songs[2]], "demo-p2": [songs[4]]]
        if UserDefaults.standard.bool(forKey: "nanoPhoneNowPlayingDemo") {
            nowPlaying = NowPlayingInfo(title: songs[0].title, artist: songs[0].artist, album: songs[0].album,
                                        duration: 200, elapsed: 74, isPlaying: true)
        }
    }

    func authorize() async {}
    func signOut() {}

    func library(_ kind: MusicEntryKind) async throws -> [MusicEntry] {
        switch kind {
        case .song: songs
        case .playlist: playlists
        case .album: Dictionary(grouping: songs, by: \.album).keys.sorted().map { album in
            MusicEntry(id: "demo-al-\(album)", kind: .album, title: album,
                       artist: songs.first { $0.album == album }?.artist ?? "", isLibrary: true)
        }
        case .artist: Set(songs.map(\.artist)).sorted().map { MusicEntry(id: "demo-ar-\($0)", kind: .artist, title: $0, isLibrary: true) }
        }
    }

    func children(of entry: MusicEntry) async throws -> [MusicEntry] {
        switch entry.kind {
        case .playlist: playlistSongs[entry.id] ?? []
        case .album: songs.filter { $0.album == entry.title }
        case .artist: try await library(.album).filter { $0.artist == entry.title }
        case .song: []
        }
    }

    func search(_ term: String) async throws -> MusicSearchResults {
        let hits = songs.filter { $0.title.localizedCaseInsensitiveContains(term) }
            .map { var s = $0; s.isLibrary = false; s.catalogID = s.id; return s }
        return MusicSearchResults(songs: hits)
    }

    func isEditable(_ playlist: MusicEntry) -> Bool { playlist.canEdit }

    func play(_ list: [MusicEntry], startAt index: Int) async throws {
        guard list.indices.contains(index) else { return }
        var q = PlayerPlayQueue(items: list.map(\.id), startAt: index)
        q.repeatMode = queue.repeatMode
        if queue.shuffled { q.setShuffle(true) }
        queue = q
        queueEntries = list
        show(playing: true)
    }

    private var queue = PlayerPlayQueue(items: [], startAt: 0)
    private var queueEntries: [MusicEntry] = []

    private func show(playing: Bool) {
        guard let i = queue.currentItemIndex, queueEntries.indices.contains(i) else { return }
        let s = queueEntries[i]
        nowPlaying = NowPlayingInfo(title: s.title, artist: s.artist, album: s.album,
                                    duration: Double(s.durationMs ?? 0) / 1000, elapsed: 0, isPlaying: playing)
    }

    var trackNumber: (index: Int, count: Int)? { queue.trackNumber }

    func setPlaybackModes(repeat mode: PlayerRepeatMode, shuffle: Bool) {
        queue.repeatMode = mode
        queue.setShuffle(shuffle)
    }

    func shakeToRandom() {
        var g = SystemRandomNumberGenerator()
        queue.shakeToRandom(using: &g)
        show(playing: true)
    }

    func togglePlayPause() { nowPlaying?.isPlaying.toggle() }
    func resume() { nowPlaying?.isPlaying = true }
    func pause() { nowPlaying?.isPlaying = false }
    func skipForward() { if queue.skipForward() { show(playing: nowPlaying?.isPlaying ?? true) } }
    func skipBackward() { if queue.skipBackward() { show(playing: nowPlaying?.isPlaying ?? true) } }
    func seek(to seconds: TimeInterval) { nowPlaying?.elapsed = seconds }

    func createPlaylist(name: String, songs list: [MusicEntry]) async throws {
        _ = try await createPlaylistReturningID(name: name, songs: list)
    }

    func createPlaylistReturningID(name: String, songs list: [MusicEntry]) async throws -> String? {
        let p = MusicEntry(id: "demo-p-\(UUID().uuidString)", kind: .playlist, title: name, isLibrary: true, canEdit: true)
        playlists.append(p)
        playlistSongs[p.id] = list
        revision += 1
        return p.id
    }

    /// Same rule as MusicKit: only playlists made here (the editable ones) change.
    func replaceItems(of playlist: MusicEntry, with list: [MusicEntry]) async throws -> Bool {
        guard playlists.first(where: { $0.id == playlist.id })?.canEdit == true else { return false }
        playlistSongs[playlist.id] = list
        revision += 1
        return true
    }

    func add(_ list: [MusicEntry], to playlist: MusicEntry) async throws {
        playlistSongs[playlist.id, default: []] += list
        revision += 1
    }

    func addToLibrary(_ entries: [MusicEntry]) async throws { revision += 1 }
}
#endif
