import NanoOnWatchCore
import SwiftUI

/// What a held song, album or playlist offers in any list: the queue, its stars,
/// the songs that go with it, a playlist, Home, and passing it on.
struct ClioSongMenuItems: View {
    let entry: MusicEntry
    let runtime: ClioRuntime
    private var stars: Int { StarStore.shared.stars(entry) }

    var body: some View {
        ClioQueueMenuItems(entry: entry, playback: runtime.playback)
        if entry.kind == .song {
            Button(String(localized: "Start from This Song"), systemImage: "point.3.connected.trianglepath.dotted") {
                runtime.startSimilar(to: entry)
            }
            Menu {
                Picker(String(localized: "Rating"), selection: Binding(get: { stars }, set: { StarStore.shared.set($0, for: entry) })) {
                    ForEach((1...5).reversed(), id: \.self) { Text(ClioStars.text($0)).tag($0) }
                    Text(String(localized: "No stars")).tag(0)
                }
            } label: {
                Label(stars > 0 ? ClioStars.text(stars) : String(localized: "Rate"), systemImage: "star")
            }
            .accessibilityIdentifier("clio.menu.rate")
        }
        if entry.kind != .artist {
            Button(String(localized: "Add to Playlist…"), systemImage: "text.badge.plus") {
                Task { await runtime.addToPlaylist(entry) }
            }
        }
        if entry.kind == .song {
            Button(String(localized: "Use as Sprint Song"), systemImage: "bolt") { ClioFitnessPlan.shared.sprint = entry }
        }
        #if !PUBLIC_EDITION
        ClioPinMenuItem(content: .music(entry))
        ClioPassMenuItem(content: .music(entry))
        #endif
    }
}

extension ClioRuntime {
    /// The songs in ClioPod's own random order, from a random one.
    func playShuffled(_ songs: [MusicEntry]) {
        guard !songs.isEmpty else { return }
        play(songs, startAt: Int.random(in: songs.indices))
        if !shuffleOn { toggleShuffle() }
    }

    // MARK: The songs that go with one

    /// Lists the songs that go with `seed` and plays them, the seed first. If it
    /// is playing already it plays on, and they follow it.
    func startSimilar(to seed: MusicEntry) {
        show(similarList(to: seed, loading: true))
        Task { await loadSimilar(to: seed, variation: 0, plays: true) }
    }

    /// Another choice of songs for the same one.
    func refreshSimilar(_ drill: ClioLibraryView.Drill) {
        guard case let .similar(seed, variation) = drill.list else { return }
        Task { await loadSimilar(to: seed, variation: variation + 1, plays: false) }
    }

    private func similarList(to seed: MusicEntry, loading: Bool) -> ClioLibraryView.Drill {
        ClioLibraryView.Drill(id: "similar:\(seed.id)", title: seed.title, songs: [], loading: loading, albumSeed: nil,
                              list: .similar(seed: seed, variation: 0))
    }

    private func loadSimilar(to seed: MusicEntry, variation: UInt64, plays: Bool) async {
        let id = similarList(to: seed, loading: true).id
        let found = await PlayerMusicLibrary.genius(seed: seed, accounts: accounts, variation: variation)
        guard case .playlist(let songs) = found.outcome, songs.count > 1 else {
            // The page says so; elsewhere, or when it already has songs, a toast does.
            if libraryTrail.drill?.id == id, libraryTrail.drill?.songs.isEmpty == true { libraryTrail.drill?.loading = false }
            else { toast = String(localized: "Your library has too few songs like this one.") }
            return
        }
        if libraryTrail.drill?.id == id {
            libraryTrail.drill?.songs = songs
            libraryTrail.drill?.loading = false
            libraryTrail.drill?.list = .similar(seed: seed, variation: variation)
        }
        guard plays else { return }
        if let now = playback.currentSong, StarRatings.key(now) == StarRatings.key(seed),
           playback.nowPlaying?.isPlaying == true, playback.upNextEditing == .available {
            playback.removeUpNext(at: IndexSet(integersIn: 0..<playback.upNext(limit: .max).count))
            playback.enqueue(Array(songs.dropFirst()), next: true)
        } else {
            play(songs, startAt: 0)
        }
    }

    /// Opens a list on the music page, wherever the reader was.
    func show(_ drill: ClioLibraryView.Drill) {
        libraryDrill = drill
        route = .library
        showNowPlaying = false
    }

    // MARK: Playlists

    func addToPlaylist(_ entry: MusicEntry) async {
        if entry.kind == .song { front.playlist = .add([entry]); return }
        let songs = (try? await accounts.current.children(of: entry))?.filter { $0.kind == .song } ?? []
        guard !songs.isEmpty else { toast = String(localized: "No songs yet"); return }
        front.playlist = .add(songs)
    }

    /// Apple Music lets an app change only the playlists it made. For the others
    /// ClioPod offers a copy, and says so before anything is edited.
    func editPlaylist(_ playlist: MusicEntry, songs: [MusicEntry]) async {
        let mine = PlaylistEdits.shared.isOwn(playlist.id)
        // Made by ClioPod before it kept a list of them: putting the same songs
        // back changes nothing and tells.
        let works = mine ? true : await PlaylistEdits.shared.replace(playlist, with: songs, backend: accounts.current)
        if works { front.playlist = .edit(playlist, songs) } else { front.copies = .init(playlist: playlist, songs: songs) }
    }

    /// Saves a playlist in Apple Music and returns it as the library will list it.
    @discardableResult
    func makePlaylist(_ name: String, songs: [MusicEntry]) async -> MusicEntry? {
        let songs = songs.filter { !ImportedSongLibrary.isImportedID($0.id) }
        guard !songs.isEmpty else {
            toast = String(localized: "Songs from files can't go into an Apple Music playlist.")
            return nil
        }
        do {
            guard let id = try await PlaylistEdits.shared.create(name, songs: songs, backend: accounts.current) else { return nil }
            toast = String(localized: "Saved to Apple Music: \(name)")
            return MusicEntry(id: id, kind: .playlist, title: name, isLibrary: true, canEdit: true)
        } catch {
            toast = error.clioText
            return nil
        }
    }

    /// The copy of someone else's playlist, open for editing.
    func copyPlaylist(_ copy: ClioFront.Copy) {
        Task {
            guard let new = await makePlaylist(copy.playlist.title, songs: copy.songs) else { return }
            let songs = copy.songs.filter { !ImportedSongLibrary.isImportedID($0.id) }
            show(ClioLibraryView.Drill(id: new.id, title: new.title, songs: songs, loading: false, albumSeed: nil, source: new))
            front.playlist = .edit(new, songs)
        }
    }
}
