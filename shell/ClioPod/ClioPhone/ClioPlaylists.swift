import NanoOnWatchCore

/// The playlists as Library shows them: without those hidden in the app, and with
/// the edits kept there (`PlaylistEdits`; only the personal edition makes any).
@MainActor
enum ClioPlaylists {
    static func shown(_ library: MusicLibraryModel) -> [MusicEntry] {
        PlaylistEdits.shared.overlay.visiblePlaylists(library.playlists)
    }

    static func songs(_ songs: [MusicEntry], of entry: MusicEntry) -> [MusicEntry] {
        entry.kind == .playlist ? PlaylistEdits.shared.overlay.apply(to: songs, playlist: entry.id) : songs
    }
}
