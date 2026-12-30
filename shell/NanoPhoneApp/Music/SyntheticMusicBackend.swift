#if DEBUG
import Foundation
import NanoOnWatchCore
import Observation

/// Debug only: -nanoPhoneMusicScale YES stands in the device account with the
/// 50,000-song synthetic library (ticket H, PlayerSyntheticLibrary), so the
/// simulator can exercise the large-library screens. -nano7AccountState
/// (cloudOnly | offline | expired | noAccess) puts the account into one of
/// the four Apple Music states for screenshots without MusicKit. Never in Release.
@MainActor
@Observable
final class SyntheticMusicBackend: MusicAccountBackend {
    let kind = MusicAccountKind.device
    let capabilities = MusicCapabilities.device
    private(set) var access: MusicBackendAccess
    private(set) var nowPlaying: NowPlayingInfo?
    private(set) var revision = 0
    private(set) var accountState: MusicAccountState

    @ObservationIgnored private var dataTask: Task<PlayerSyntheticLibrary, Never>?
    @ObservationIgnored private var data: PlayerSyntheticLibrary?
    @ObservationIgnored private var noticeHandler: ((MusicNotice) -> Void)?
    @ObservationIgnored private var cachedLibrary: [MusicEntryKind: [MusicEntry]] = [:]
    /// Playlists made on the nano (Add › Done) and their songs; the generated
    /// library itself stays fixed.
    @ObservationIgnored private var madePlaylists: [MusicEntry] = []
    @ObservationIgnored private var madeSongs: [String: [MusicEntry]] = [:]

    // Playback is a proxy (as DemoMusicBackend): no audio, Now Playing only.
    // Shuffle keeps a lazy cursor over the list instead of a shuffled copy.
    @ObservationIgnored private var playSource: [MusicEntry] = []
    @ObservationIgnored private var position = 0
    @ObservationIgnored private var shuffleCursor: PlayerShuffleCursor?
    @ObservationIgnored private var repeatMode: PlayerRepeatMode = .off
    @ObservationIgnored private var shuffleEnabled = false

    init(spec: PlayerSyntheticLibrary.Spec = .large) {
        let flag = UserDefaults.standard.string(forKey: "nano7AccountState")?.lowercased()
        let state: MusicAccountState
        switch flag {
        case "noaccess": state = .noAccess
        case "expired": state = .subscriptionExpired
        case "offline": state = .offline
        case "cloudonly": state = .cloudOnly
        default: state = .cloudOnly   // the synthetic library has cloud-only songs
        }
        accountState = state
        access = state == .noAccess ? .denied : .ready
        let storedSpec = spec
        dataTask = Task.detached(priority: .userInitiated) { PlayerSyntheticLibrary.generate(storedSpec) }
    }

    var libraryCacheName: String { "library-index-synthetic" }

    func setNoticeHandler(_ handler: ((MusicNotice) -> Void)?) { noticeHandler = handler }

    func authorize() async {
        if accountState == .noAccess { access = .ready }
    }
    func signOut() {}

    func libraryData() async -> PlayerSyntheticLibrary {
        if let data { return data }
        let value = await dataTask?.value ?? PlayerSyntheticLibrary.generate(PlayerSyntheticLibrary.Spec(songCount: 0, albumCount: 1, artistCount: 1, genreCount: 1, composerCount: 1, playlistCount: 0))
        data = value
        return value
    }

    // MARK: Browsing

    func library(_ kind: MusicEntryKind) async throws -> [MusicEntry] {
        if accountState == .noAccess { return [] }
        if let hit = cachedLibrary[kind] { return hit }
        let d = await libraryData()
        let list: [MusicEntry]
        switch kind {
        case .song: list = d.songs
        case .album: list = d.albums
        case .artist: list = d.artists
        case .playlist: list = d.playlists + madePlaylists
        }
        cachedLibrary[kind] = list
        return list
    }

    func children(of entry: MusicEntry) async throws -> [MusicEntry] {
        if accountState == .noAccess { return [] }
        let d = await libraryData()
        switch entry.kind {
        case .playlist:
            return madeSongs[entry.id] ?? d.playlistSongs[entry.id] ?? []
        case .album:
            let title = entry.title
            return await Task.detached(priority: .userInitiated) {
                d.songs.filter { $0.album == title }
            }.value
        case .artist:
            let name = entry.title
            return await Task.detached(priority: .userInitiated) {
                d.albums.filter { $0.artist == name }
            }.value
        case .song:
            return []
        }
    }

    func search(_ term: String) async throws -> MusicSearchResults {
        guard accountState != .noAccess, !term.isEmpty else { return MusicSearchResults() }
        let d = await libraryData()
        let t = term
        return await Task.detached(priority: .userInitiated) {
            let hits = d.songs.filter { $0.title.localizedCaseInsensitiveContains(t) }
                .prefix(25)
                .map { s -> MusicEntry in
                    var c = s
                    c.isLibrary = false
                    c.catalogID = s.id
                    return c
                }
            return MusicSearchResults(songs: Array(hits))
        }.value
    }

    func isEditable(_ playlist: MusicEntry) -> Bool { playlist.canEdit }

    // MARK: Playback

    private var isOffline: Bool { accountState == .offline }

    private func playable(_ list: [MusicEntry]) -> [MusicEntry] {
        isOffline ? list.filter { $0.isDownloaded != false } : list
    }

    private func skippedNotice() {
        // The nano skips unplayable songs silently; no notice (no firmware equivalent).
    }

    func play(_ list: [MusicEntry], startAt index: Int) async throws {
        if accountState == .noAccess { throw MusicBackendError(message: PlayerAccountStrings.noAccessTitle) }
        if accountState == .subscriptionExpired {
            throw MusicBackendError(message: PlayerAccountStrings.expiredTitle, code: .subscriptionExpired)
        }
        let all = playable(list)
        guard !all.isEmpty else {
            // PlayerPlayback shows the message; no second notice here.
            throw MusicBackendError(message: PlayerAccountStrings.cloudOnlyOffline, code: .cloudOnlyOffline)
        }
        if isOffline, list.indices.contains(index), list[index].isDownloaded == false {
            skippedNotice()
        }
        shuffleCursor = nil
        playSource = all
        let wanted = list.indices.contains(index) ? list[index].id : nil
        var start = all.firstIndex { $0.id == wanted } ?? 0
        if let wanted, all[start].id != wanted {
            // The tapped song was cloud-only: start at the next playable song, else
            // wrap to the first one; never stall the queue.
            if let original = list.firstIndex(where: { $0.id == wanted }) {
                let next = list[(original + 1)...].first { $0.isDownloaded != false }
                if let next, let at = all.firstIndex(where: { $0.id == next.id }) { start = at }
            }
        }
        position = start
        show(playing: true)
    }

    func playShuffled(_ songs: [MusicEntry]) async throws {
        if accountState == .noAccess { throw MusicBackendError(message: PlayerAccountStrings.noAccessTitle) }
        if accountState == .subscriptionExpired {
            throw MusicBackendError(message: PlayerAccountStrings.expiredTitle, code: .subscriptionExpired)
        }
        let all = playable(songs)
        guard !all.isEmpty else {
            throw MusicBackendError(message: PlayerAccountStrings.cloudOnlyOffline, code: .cloudOnlyOffline)
        }
        if isOffline, all.count < songs.count { skippedNotice() }
        playSource = all
        var g = SystemRandomNumberGenerator()
        var cursor = PlayerShuffleCursor(count: all.count, seed: g.next())
        position = cursor.nextIndex() ?? 0
        shuffleCursor = cursor
        shuffleEnabled = true
        show(playing: true)
    }

    private func show(playing: Bool) {
        guard playSource.indices.contains(position) else { return }
        let s = playSource[position]
        nowPlaying = NowPlayingInfo(title: s.title, artist: s.artist, album: s.album,
                                    artworkURL: s.artworkURL(side: 600),
                                    duration: Double(s.durationMs ?? 0) / 1000, elapsed: 0, isPlaying: playing)
    }

    func togglePlayPause() { nowPlaying?.isPlaying.toggle() }
    func resume() { nowPlaying?.isPlaying = true }
    func pause() { nowPlaying?.isPlaying = false }

    func skipForward() {
        guard !playSource.isEmpty else { return }
        if shuffleEnabled {
            if shuffleCursor == nil {
                var g = SystemRandomNumberGenerator()
                shuffleCursor = PlayerShuffleCursor(count: playSource.count, seed: g.next())
            }
            if let next = shuffleCursor?.nextIndex() { position = next }
            else if repeatMode == .all {
                var g = SystemRandomNumberGenerator()
                shuffleCursor = PlayerShuffleCursor(count: playSource.count, seed: g.next())
                if let next = shuffleCursor?.nextIndex() { position = next }
            }
        } else {
            if position + 1 < playSource.count { position += 1 }
            else if repeatMode == .all { position = 0 }
        }
        show(playing: nowPlaying?.isPlaying ?? true)
    }

    func skipBackward() {
        guard !playSource.isEmpty else { return }
        if shuffleEnabled {
            show(playing: nowPlaying?.isPlaying ?? true)
        } else {
            position = max(0, position - 1)
            show(playing: nowPlaying?.isPlaying ?? true)
        }
    }

    func seek(to seconds: TimeInterval) { nowPlaying?.elapsed = seconds }

    func setPlaybackModes(repeat mode: PlayerRepeatMode, shuffle: Bool) {
        repeatMode = mode
        shuffleEnabled = shuffle
        if !shuffle { shuffleCursor = nil }
    }

    func shakeToRandom() {
        shuffleEnabled = true
        guard !playSource.isEmpty else { return }
        if playSource.count > 1 {
            var pick = position
            for _ in 0..<8 where pick == position { pick = Int.random(in: playSource.indices) }
            position = pick
        }
        show(playing: true)
    }

    func createPlaylist(name: String, songs list: [MusicEntry]) async throws {
        _ = try await createPlaylistReturningID(name: name, songs: list)
    }

    func createPlaylistReturningID(name: String, songs list: [MusicEntry]) async throws -> String? {
        let p = MusicEntry(id: "synthetic-made-\(UUID().uuidString)", kind: .playlist, title: name,
                           isLibrary: true, canEdit: true)
        madePlaylists.append(p)
        madeSongs[p.id] = list
        cachedLibrary[.playlist] = nil
        revision += 1
        return p.id
    }

    /// Only playlists made here change (the MusicKit rule).
    func replaceItems(of playlist: MusicEntry, with list: [MusicEntry]) async throws -> Bool {
        guard madeSongs[playlist.id] != nil else { return false }
        madeSongs[playlist.id] = list
        revision += 1
        return true
    }

    func add(_ list: [MusicEntry], to playlist: MusicEntry) async throws {
        if madeSongs[playlist.id] != nil { madeSongs[playlist.id]? += list }
        revision += 1
    }
    func addToLibrary(_ entries: [MusicEntry]) async throws { revision += 1 }
}
#endif
