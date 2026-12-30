import Foundation

/// Playlists made on the watch itself, as on the nano 6 (user guide p.24–26). Their IDs
/// carry a prefix, so an iPhone sync — which removes playlists it does not know — never
/// sees them.
public enum WatchPlaylists {
    public static let prefix = "watch."
    /// A saved Genius playlist; its first song is the one it was made from.
    public static let geniusPrefix = "watch.genius."

    public static func isMadeHere(_ id: String) -> Bool { id.hasPrefix(prefix) }
    public static func isGenius(_ id: String) -> Bool { id.hasPrefix(geniusPrefix) }

    /// "New Playlist 1" (0x0dad0cf2), the smallest number that is free.
    public static func newName(existing: [String], language: PlayerLanguage) -> String {
        let formats = [PlayerPlaylistNaming.englishFormat, "新播放列表 %lu"]
        let n = PlayerPlaylistNaming.nextNumber(existing: existing, formats: formats)
        return PlayerPlaylistNaming.name(n, format: language == .zhTW ? formats[1] : formats[0])
    }
}

extension MusicTrack {
    /// What Genius compares (`PlayerGenius`).
    var geniusEntry: MusicEntry {
        MusicEntry(id: id, kind: .song, title: title, artist: artist, album: album,
                   isLibrary: true, genre: genre, composer: composer,
                   year: releaseDate.map { Calendar.current.component(.year, from: $0) }, playCount: playCount)
    }
}

/// The songs of a Genius Mix on the watch.
public struct WatchGeniusMix: Identifiable, Sendable {
    public let id: String
    public let title: String
    public let artists: [String]
    public let tracks: [MusicTrack]
    /// Up to four, from different albums.
    public let artwork: [MusicTrack]
}

public enum GeniusResult: Equatable, Sendable {
    case songs([MusicTrack])
    /// Fewer than ten songs go with it (user guide p.26).
    case unavailableForSong
    case unavailable
}

public extension MusicCatalog {
    /// Songs on the watch that go with `seed`; worked out from their tags, since the
    /// service the nano asked is gone.
    func genius(seedID: String, variation: UInt64 = 0) -> GeniusResult {
        guard let seed = track(id: seedID), seed.mediaKind == .song else { return .unavailableForSong }
        let entries = shuffleCandidates.map(\.geniusEntry)
        switch PlayerGenius.playlist(seed: seed.geniusEntry, library: entries, variation: variation) {
        case let .playlist(list): return .songs(list.compactMap { track(id: $0.id) })
        case .unavailableForSong: return .unavailableForSong
        case .unavailable: return .unavailable
        }
    }

    func geniusMixes() -> [WatchGeniusMix] {
        PlayerGeniusMix.mixes(shuffleCandidates.map(\.geniusEntry)).map { m in
            WatchGeniusMix(id: m.id, title: m.name, artists: m.artists,
                           tracks: m.songs.compactMap { track(id: $0.id) },
                           artwork: m.artworkSongs.compactMap { track(id: $0.id) })
        }
    }

    /// Compilation albums; empty unless the iPhone says an album is one.
    var compilations: [LibraryGroup] {
        let keys = Set(songs.filter(\.isCompilation).map(Self.albumKey))
        return keys.isEmpty ? [] : albums.filter { keys.contains($0.id) }
    }

    /// With "Group Compilations" on, an artist who is only on compilations is not listed.
    var artistsWithoutCompilations: [LibraryGroup] {
        let own = Set(songs.filter { !$0.isCompilation }.map(Self.artistKey))
        return artists.filter { own.contains($0.id) }
    }
}

/// Adding songs to a playlist: tap categories and songs, then Done (user guide p.24).
public struct PlaylistDraft: Equatable, Sendable {
    /// Nil: a new playlist.
    public let playlistID: String?
    public var trackIDs: [String]
    /// How many screens were open when it began; Done goes back there.
    public let depth: Int
}

@MainActor
public extension PlayerOSStore {
    private var playlistNames: [String] { localLibrary.playlists.map(\.name) }

    private func save(_ playlist: LibraryPlaylist) {
        var library = localLibrary
        library.upsert(PlaylistMetadata(id: playlist.id, name: playlist.name, trackIDs: playlist.trackIDs))
        localLibrary = library
        onLibraryEvent?(.playlistSaved(playlist))
    }

    /// "Add" above the playlists, or in the edit bar of a playlist made here.
    func beginAddingToPlaylist(_ id: String? = nil) {
        playlistDraft = PlaylistDraft(playlistID: id, trackIDs: [], depth: navigationStack.count)
        push(.playlistAdd)
    }

    func addToDraft(_ ids: [String]) {
        playlistDraft?.trackIDs += ids
    }

    func finishAddingToPlaylist() {
        guard let draft = playlistDraft else { return }
        playlistDraft = nil
        if !draft.trackIDs.isEmpty {
            if let id = draft.playlistID { addToPlaylist(id, trackIDs: draft.trackIDs) } else { createPlaylist(trackIDs: draft.trackIDs) }
        }
        navigationStack = Array(navigationStack.prefix(draft.depth))
    }

    @discardableResult
    func createPlaylist(trackIDs: [String]) -> String {
        let id = WatchPlaylists.prefix + UUID().uuidString
        save(LibraryPlaylist(id: id, name: WatchPlaylists.newName(existing: playlistNames, language: settings.language),
                             trackIDs: trackIDs))
        return id
    }

    func addToPlaylist(_ id: String, trackIDs: [String]) {
        guard var p = localLibrary.playlists.first(where: { $0.id == id }), WatchPlaylists.isMadeHere(id) else { return }
        p.trackIDs += trackIDs
        save(p)
    }

    func setPlaylist(_ id: String, trackIDs: [String]) {
        guard var p = localLibrary.playlists.first(where: { $0.id == id }), WatchPlaylists.isMadeHere(id) else { return }
        p.trackIDs = trackIDs
        save(p)
    }

    func deletePlaylist(_ id: String) {
        guard WatchPlaylists.isMadeHere(id) else { return }
        var library = localLibrary
        library.remove(playlistID: id)
        localLibrary = library
        onLibraryEvent?(.playlistDeleted(id: id))
    }

    /// Start Genius from a song: its playlist, or the firmware's message.
    func startGenius(from trackID: String) {
        closeContextualMenu()
        let zh = settings.language == .zhTW
        switch catalog.genius(seedID: trackID) {
        case .songs:
            lastGeniusSeed = trackID
            push(.genius(seed: trackID))
        case .unavailableForSong:
            // 0x0dad0abb, 0x0dad0abc
            showInformationalOverlay(title: zh ? "嘗試其他歌曲" : "Try Another Song",
                                     message: zh ? "Genius 無法用於所選的歌曲。" : "Genius is unavailable for the selected song.")
        case .unavailable:
            // 0x0dad0ab9 without "connect to iTunes": there is none to connect to.
            showInformationalOverlay(title: zh ? "無法使用 Genius" : "Genius Unavailable", message: "")
        }
    }

    /// Save under the song it was made from; saving that song again replaces the list.
    func saveGenius(seedID: String, trackIDs: [String]) {
        guard let seed = catalog.track(id: seedID) else { return }
        save(LibraryPlaylist(id: WatchPlaylists.geniusPrefix + seedID, name: seed.displayTitle(settings.language),
                             trackIDs: trackIDs))
    }

    func playGeniusMix(_ mix: WatchGeniusMix) {
        guard !mix.tracks.isEmpty else { return }
        saveBookmarkIfNeeded()
        playback.play(mix.tracks, shuffled: true)
        push(.nowPlaying)
    }

    /// Shake to Shuffle (user guide p.21): on to a song picked at random.
    func shakeToShuffle() {
        guard settings.shakeToShuffle, playback.isPlaying, !fitness.isWorkoutActive, !voiceMemo.isRecording,
              playback.currentTrack?.isSpokenWord == false else { return }
        if !playback.isShuffle { playback.toggleShuffle() }
        playback.nextTrack()
    }
}
