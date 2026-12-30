import Foundation
import NanoOnWatchCore
import Observation
import OSLog

/// What the app did to playlists that Apple Music cannot do or does not tell:
/// which ones it made (only those can be changed through MusicKit), and, in the
/// personal edition, removals and orders kept in the app. Shared by every face.
@MainActor
@Observable
final class PlaylistEdits {
    static let shared = PlaylistEdits()
    private static let key = PlayerPreferences.key("music.playlistOverlay", generation: 7)
    private static let log = Logger(subsystem: AppIdentity.logSubsystem, category: "playlist-edit")

    private(set) var overlay = PlayerPlaylistOverlay()

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode(PlayerPlaylistOverlay.self, from: data) {
            overlay = saved
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(overlay) { UserDefaults.standard.set(data, forKey: Self.key) }
    }

    func isOwn(_ playlist: String) -> Bool { overlay.createdByApp.contains(playlist) }

    /// Makes a playlist and remembers that this app may change it. Returns its ID.
    @discardableResult
    func create(_ name: String, songs: [MusicEntry], backend: any MusicAccountBackend) async throws -> String? {
        let id = try await backend.createPlaylistReturningID(name: name, songs: songs)
        if let id {
            overlay.createdByApp.insert(id)
            persist()
        }
        return id
    }

    /// Replaces the songs in Apple Music; false when the playlist is not this app's.
    func replace(_ playlist: MusicEntry, with songs: [MusicEntry], backend: any MusicAccountBackend) async -> Bool {
        guard !ImportedPlaylist.isImportedID(playlist.id) else { return false }
        do {
            guard try await backend.replaceItems(of: playlist, with: songs) else { return false }
        } catch {
            Self.log.info("not editable: \(error.localizedDescription, privacy: .public)")
            return false
        }
        overlay.createdByApp.insert(playlist.id)
        overlay.clearLocalEdits(for: playlist.id)
        persist()
        return true
    }

    /// Hidden here; it stays in Apple Music, which lets no app delete a playlist.
    func hide(_ playlist: String) {
        overlay.hide(playlist: playlist)
        persist()
    }

    /// The songs after a remove or a move: Apple Music first, else kept in the app.
    func commit(_ songs: [MusicEntry], removed: String?, playlist: MusicEntry, backend: any MusicAccountBackend) async {
        if await replace(playlist, with: songs, backend: backend) { return }
        if let removed {
            overlay.remove(song: removed, from: playlist.id)
            if overlay.order[playlist.id] != nil { overlay.setOrder(songs.map(\.id), for: playlist.id) }
        } else {
            overlay.setOrder(songs.map(\.id), for: playlist.id)
        }
        persist()
    }
}
