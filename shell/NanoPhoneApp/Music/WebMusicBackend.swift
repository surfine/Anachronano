import Foundation
import NanoOnWatchCore
import Observation
import os

/// The in-app account: any Apple Music subscriber signs in with MusicKit JS;
/// browsing, search and playlist edits go to the Apple Music API from Swift
/// (developer token from the Worker + Music User Token from the Keychain);
/// playback runs in MusicKit JS. The API has no rename, delete or remove-track
/// for library playlists, so those buttons never show (`MusicCapabilities.webAPI`).
@MainActor
@Observable
final class WebMusicBackend: MusicAccountBackend {
    static let log = Logger(subsystem: "me.aaronlau.Anachronano", category: "music-web")

    let kind = MusicAccountKind.web
    let capabilities = MusicCapabilities.webAPI
    private(set) var access: MusicBackendAccess
    private(set) var revision = 0
    /// 使用者要求的擴充（非韌體）：`audioVariants` per catalog song id, fetched with
    /// `extend=audioVariants` when the playing item changes; not fetched = hidden.
    private var audioVariantsByID: [String: [PlayerAudioVariant]] = [:]
    @ObservationIgnored private var variantTask: Task<Void, Never>?
    @ObservationIgnored private var pendingVariantID: String?
    var nowPlaying: NowPlayingInfo? {
        guard var info = player.nowPlaying else { return nil }
        info.audioVariants = player.currentItemID.flatMap { audioVariantsByID[$0] }
        return info
    }
    var previewOnly: Bool { player.previewOnly }

    let player: MusicKitWebPlayer
    @ObservationIgnored private let api: MusicAPIClient

    init(worker: URL) {
        let token = MusicUserTokenStore.load()
        api = MusicAPIClient(worker: worker, userToken: token)
        player = MusicKitWebPlayer(origin: worker)
        access = token == nil ? .needsAuthorization : .ready
        api.onUserTokenRejected = { [weak self] in
            MusicUserTokenStore.delete()
            self?.access = .needsAuthorization
        }
        player.onItemIDChange = { [weak self] id in self?.loadAudioVariants(id: id) }
    }

    private func loadAudioVariants(id: String?) {
        guard let id, !id.isEmpty, access == .ready else { return }
        if audioVariantsByID[id] != nil || pendingVariantID == id { return }
        pendingVariantID = id
        variantTask?.cancel()
        variantTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.pendingVariantID == id { self.pendingVariantID = nil } }
            guard let sf = try? await self.api.currentStorefront(),
                  let data = try? await self.api.send(.catalogSongAudioVariants(id: id, storefront: sf)),
                  let list = MusicAPIParser.audioVariants(data) else { return }
            self.audioVariantsByID[id] = list
        }
    }

    var isSignedIn: Bool { access == .ready }

    private func configurePlayer() async throws {
        guard !player.isConfigured else { return }
        try await player.configure(developerToken: try await api.developerToken())
    }

    func authorize() async {
        guard access != .authorizing else { return }
        access = .authorizing
        do {
            try await configurePlayer()
            let token = try await player.authorize()
            MusicUserTokenStore.save(token)
            api.userToken = token
            access = .ready
            revision += 1
        } catch {
            Self.log.error("sign-in failed: \(error.localizedDescription, privacy: .public)")
            access = .failed(error.localizedDescription)
        }
    }

    func signOut() {
        MusicUserTokenStore.delete()
        api.userToken = nil
        access = .needsAuthorization
        Task { await player.unauthorize() }
    }

    // MARK: Browsing

    func library(_ kind: MusicEntryKind) async throws -> [MusicEntry] {
        let limit = kind == .song ? AppleMusicCatalog.songLimit : 1000
        let list = try await api.all(.library(kind), limit: limit)
        guard kind == .song else { return list }
        // Library songs have no compilation flag; the catalog album (`include=catalog`
        // on library albums) has `isCompilation`.
        let albums = (try? await api.all(.library(.album), limit: 1000)) ?? []
        let compilations = Set(albums.filter { $0.isCompilation == true }.map { $0.title.lowercased() })
        guard !compilations.isEmpty else { return list }
        return list.map { e in
            var e = e
            if compilations.contains(e.album.lowercased()) { e.isCompilation = true }
            return e
        }
    }

    /// Genius, catalog part: the seed artist's `top-songs` view and five
    /// `similar-artists`' top songs (Apple Music API artist views).
    func geniusCatalog(for seed: MusicEntry) async -> [MusicEntry] {
        guard access == .ready, let sf = try? await api.currentStorefront(),
              let find = MusicAPIRequest.artistSearch(seed.artist, storefront: sf),
              let data = try? await api.send(find),
              let artist = (try? MusicAPIParser.search(data))?.artists
                .first(where: { $0.title.lowercased() == seed.artist.lowercased() }) else { return [] }
        var out = (try? await api.page(.artistView(artist.id, "top-songs", storefront: sf, limit: 8)).items) ?? []
        let similar = (try? await api.page(.artistView(artist.id, "similar-artists", storefront: sf, limit: 5)).items) ?? []
        for a in similar.prefix(5) {
            out += (try? await api.page(.artistView(a.id, "top-songs", storefront: sf, limit: 4)).items) ?? []
        }
        return out
    }

    func children(of entry: MusicEntry) async throws -> [MusicEntry] {
        guard let r = MusicAPIRequest.children(of: entry, storefront: try await api.currentStorefront()) else { return [] }
        return try await api.all(r, limit: 1000)
    }

    func search(_ term: String) async throws -> MusicSearchResults {
        guard let r = MusicAPIRequest.search(term, storefront: try await api.currentStorefront()) else {
            return MusicSearchResults()
        }
        return try MusicAPIParser.search(try await api.send(r))
    }

    func isEditable(_ playlist: MusicEntry) -> Bool { playlist.kind == .playlist && playlist.isLibrary && playlist.canEdit }

    // MARK: Playback

    func play(_ songs: [MusicEntry], startAt index: Int) async throws {
        try await configurePlayer()
        try await player.play(ids: songs.map(\.playbackID), startAt: max(0, min(index, songs.count - 1)))
    }

    func playCatalogSong(_ id: String) async throws {
        try await configurePlayer()
        try await player.play(ids: [id], startAt: 0)
    }

    func addCatalogSongToLibrary(_ id: String) async throws {
        let entry = MusicEntry(id: id, kind: .song, title: "", catalogID: id, isLibrary: false)
        try await addToLibrary([entry])
    }

    func setVolume(_ value: Double) {
        player.setVolume(value)
    }

    func togglePlayPause() { player.togglePlayPause() }
    func resume() { player.resume() }
    func pause() { player.pause() }
    func skipForward() { player.next() }
    func skipBackward() { player.previous() }
    func seek(to seconds: TimeInterval) { player.seek(to: seconds) }
    func setPlaybackModes(repeat mode: PlayerRepeatMode, shuffle: Bool) {
        player.setModes(repeat: mode.rawValue, shuffle: shuffle)
    }

    // MARK: Editing

    func createPlaylist(name: String, songs: [MusicEntry]) async throws {
        _ = try await api.send(.createPlaylist(name: name, songs: songs))
        revision += 1
    }

    func add(_ songs: [MusicEntry], to playlist: MusicEntry) async throws {
        guard let r = MusicAPIRequest.addTracks(songs, to: playlist) else { return }
        _ = try await api.send(r)
        revision += 1
    }

    func addToLibrary(_ entries: [MusicEntry]) async throws {
        guard let r = MusicAPIRequest.addToLibrary(entries) else { return }
        _ = try await api.send(r)
        revision += 1
    }
}
