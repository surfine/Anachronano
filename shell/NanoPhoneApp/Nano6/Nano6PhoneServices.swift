import AVFoundation
import MediaPlayer
import NanoOnWatchCore
import SwiftUI
import UIKit
import struct NanoOnWatchCore.MusicTrack

@MainActor @Observable
final class NanoServices {
    static let shared = NanoServices()
    let store = PlayerOSStore()
    let health = HealthService()
    let workout: WorkoutCoordinator
    let remote = WatchRemoteModel()
    let library: LibraryStore?
    let engine: MusicEngine?
    let recorder: VoiceMemoRecorder?
    let appleMusic: AppleMusicBrowser
    let radioDirectory: RadioDirectory
    let radio: RadioEngine
    let tagger: RadioTagger
    let nowPlaying: PlayerNowPlayingSession

    private let phone = PhoneWatchRemote()
    private var episodes: [String: (PodcastEpisode, String)] = [:]
    @ObservationIgnored private var lastTick = ContinuousClock.now

    private init() {
        workout = WorkoutCoordinator(healthService: health)
        let lib = try? LibraryStore(store: store)
        library = lib
        lib?.load()
        #if DEBUG
        // Watch NanoServices seeds here; the phone target compiles this class instead.
        if let lib, UserDefaults.standard.bool(forKey: "nano6DebugSeedLibrary") {
            DebugLibrarySeeder.seedIfEmpty(lib, store: store)
        }
        #endif
        nowPlaying = PlayerNowPlayingSession(store: store, library: lib)
        if let lib {
            engine = MusicEngine(store: store, library: lib, nowPlaying: nowPlaying)
            recorder = VoiceMemoRecorder(store: store, library: lib)
        } else {
            engine = nil
            recorder = nil
        }
        appleMusic = AppleMusicBrowser(store: store)
        radioDirectory = RadioDirectory(store: store)
        radioDirectory.loadCache()
        radio = RadioEngine(store: store, nowPlaying: nowPlaying)
        tagger = RadioTagger(store: store)
        // Phone lists come from imported files, not the watch LibraryStore.
        refreshLibrary()

        // Local loopback, independent of the real watch's WCSession.
        phone.nowPlayingSource = { $0.nowPlaying }
        phone.isLive = { $0.isRadio }
        phone.attach(ClioRuntime.shared.playback)
        phone.linkChanged(reachable: true)
        phone.sendHandler = { [weak remote] message in
            // Deliver after the caller has set its connecting state and timeout.
            Task { @MainActor in remote?.receive(message) }
            return remote != nil
        }
        remote.setSender { [weak phone] message in
            phone?.receive(message)
            return phone != nil
        }
        remote.linkChanged(activated: true, counterpartInstalled: true, isReachable: true)
        store.playEpisode = { [weak self] id in
            guard let self, let (episode, show) = self.episodes[id] else { return false }
            self.pauseLocal()
            ClioRuntime.shared.playback.playPodcast(episode, in: show)
            return true
        }
        store.playAppleMusicOnPhone = { [weak self] ids, index in
            self?.pauseLocal()
            return self?.remote.playAppleMusic(songIDs: ids, startAt: index) ?? false
        }
    }

    /// The face is left: what plays here goes on in the shared player, from the
    /// same place. `showing`: its Now Playing is on screen, so a paused song goes too.
    func handOver(showing: Bool) {
        let shared = ClioRuntime.shared.playback
        if store.radio.isPlaying, let station = store.radio.currentStation {
            shared.playRadio(station)
        } else if let track = store.playback.currentTrack, store.playback.isPlaying || showing {
            let byID = Dictionary(ImportedSongStore.shared.library.entries.map { ($0.id, $0) },
                                  uniquingKeysWith: { a, _ in a })
            let songs = store.playback.queue.compactMap { byID[$0.id] }
            if let index = songs.firstIndex(where: { $0.id == track.id }) {
                shared.adopt(songs, startAt: index, from: store.playback.elapsed, playing: store.playback.isPlaying)
                // Now the shared player's: the next visit opens its remote.
                var fresh = PlaybackState()
                fresh.volume = store.playback.volume
                fresh.repeatMode = store.playback.repeatMode
                store.playback = fresh
            }
        }
        pauseLocal()
        engine?.reconcile()
        radio.reconcile()
    }

    /// The show a song of the podcast or audiobook lists belongs to.
    func show(of tracks: [MusicTrack]) -> String? {
        tracks.lazy.compactMap { self.episodes[$0.id]?.1 }.first
    }

    func trackID(show: String) -> String? {
        episodes.first { $0.value.1 == show }?.key
    }

    private func pauseLocal() {
        store.playback.isPlaying = false
        store.radio.isPlaying = false
        store.voiceMemo.playingMemoID = nil
    }

    func openPhonePlayer(for app: PlayerAppID) -> Bool {
        guard app == .nowPlaying, !store.isScreenLocked, !store.springBoard.isEditing,
              !store.playback.isPlaying, !store.radio.isPlaying,
              ClioRuntime.shared.playback.nowPlaying != nil else { return false }
        followSharedPlayer()
        store.push(.nowPlaying)
        return true
    }

    // Reference the existing files and feed entries. Never copy music into the
    // watch sync folders or treat a streaming URL as a local audio file.
    func refreshLibrary() {
        let imported = ImportedSongStore.shared.library
        var tracks = imported.songs.map {
            MusicTrack(id: $0.id, title: $0.title, artist: $0.artist, album: $0.album,
                       genre: $0.genre ?? "", composer: $0.composer ?? "", duration: $0.duration,
                       albumArtist: $0.albumArtist ?? "", trackNumber: $0.trackNumber ?? 0,
                       fileName: $0.storedName)
        }
        episodes.removeAll(keepingCapacity: true)
        for show in PlayerPodcastModel.shared.library.subscriptions {
            for episode in show.episodes {
                let id = "feed:\(show.id.utf8.count):\(show.id)\(episode.id)"
                guard episodes[id] == nil else { continue }
                episodes[id] = (episode, show.id)
                tracks.append(MusicTrack(id: id, title: episode.title, artist: show.author, album: show.title,
                                         duration: episode.duration ?? 0, isSpokenWord: true,
                                         mediaKind: show.isBook ? .audiobook : .podcast, releaseDate: episode.published))
            }
        }
        let lists = imported.playlists.map { LibraryPlaylist(id: $0.id, name: $0.name, trackIDs: $0.songIDs) }
        let own = store.localLibrary.playlists.filter { !ImportedPlaylist.isImportedID($0.id) }
        let previous = Dictionary(store.localLibrary.tracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for index in tracks.indices {
            guard let old = previous[tracks[index].id] else { continue }
            tracks[index].rating = old.rating
            tracks[index].playCount = old.playCount
            tracks[index].lastPlayed = old.lastPlayed
            tracks[index].bookmark = old.bookmark
        }
        store.localLibrary = MusicLibrary(tracks: tracks, playlists: own + lists)
    }

    func run() async {
        lastTick = .now
        refreshLibrary()
        var wasLocal = false
        var ticks = 0
        defer {
            if store.voiceMemo.isRecording { store.voiceMemoStop() }
            pauseLocal()
            engine?.reconcile()
            recorder?.reconcile()
            radio.reconcile()
            radioDirectory.saveIfNeeded()
            remote.viewInactive()
        }
        while !Task.isCancelled {
            ticks += 1
            if ticks.isMultiple(of: 10) { radioDirectory.saveIfNeeded() }
            let now = ContinuousClock.now
            let elapsed = (now - lastTick).components
            lastTick = now
            syncSharedFollow()
            let local = !store.holdsLocalEngine && (store.playback.isPlaying || store.radio.isPlaying || store.voiceMemo.isRecording
                || store.voiceMemo.playingMemoID != nil)
            if local && !wasLocal, ClioRuntime.shared.playback.nowPlaying?.isPlaying == true {
                ClioRuntime.shared.playback.togglePlayPause()
            }
            wasLocal = local
            store.tick(dt: Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18)
            engine?.reconcile()
            radio.reconcile()
            recorder?.reconcile()
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    private var loadedAccount: MusicAccountKind?

    func loadAppleMusicIfAllowed() async {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains(where: { $0.hasPrefix("-nano6Debug") }),
           !UserDefaults.standard.bool(forKey: "nano6DebugMusicKit") { return }
        #endif
        let backend = ClioRuntime.shared.accounts.current
        if loadedAccount != backend.kind {
            store.appleMusicLibrary = .empty
            store.appleMusicStatus = .notRequested
            loadedAccount = backend.kind
        }
        if backend.kind == .device {
            await appleMusic.loadIfNeeded()
            return
        }
        guard backend.access == .ready else { store.appleMusicStatus = .denied; return }
        do {
            let songs = try await backend.library(.song)
            var lists: [(playlist: MusicEntry, songs: [MusicEntry])] = []
            for list in try await backend.library(.playlist).prefix(100) {
                try Task.checkCancellation()
                lists.append((list, (try? await backend.children(of: list)) ?? []))
            }
            try Task.checkCancellation()
            guard loadedAccount == backend.kind else { return }
            let catalog = AppleMusicCatalog.make(account: backend.kind, library: songs, playlists: lists)
            store.appleMusicLibrary = catalog.musicLibrary()
            store.appleMusicStatus = .authorized(songCount: songs.count)
        } catch {
            if !Task.isCancelled { store.appleMusicStatus = .failed(error.localizedDescription) }
        }
    }
}

extension NanoServices {
    func openPhotos() async {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-nano6DebugRoute") { return }
        #endif
        await PlayerPhotoLibrary.shared.open()
        guard !Task.isCancelled else { return }
        takePhotos()
    }

    /// Show the shared player on the nano 6 Now Playing screen.
    func followSharedPlayer() {
        Nano6SharedFollow.shared.attach(store: store, services: self)
    }

    /// Now Playing crown and the debug crown hook: the replica follows the iPhone volume.
    func stepReplicaVolume(_ quarterTurns: Int) {
        guard quarterTurns != 0 else { return }
        let direction = quarterTurns > 0 ? 1 : -1
        for _ in 0..<abs(quarterTurns) { Nano6SystemVolume.step(direction) }
        store.showVolumeOverlay()
    }

    /// Screenshot hook: relaunching the app pauses the system player, so a shared-song
    /// check has to start it again. The song can arrive after the first second.
    /// Play, not toggle: a second Now Playing appearance must not pause it again.
    func resumeSharedIfPaused() {
        Task {
            let shared = ClioRuntime.shared.playback
            for _ in 0..<20 where shared.nowPlaying == nil {
                try? await Task.sleep(for: .milliseconds(150))
            }
            // The snapshot can still say playing after a relaunch, while the system
            // player is already paused. Ask the player itself.
            ClioRuntime.shared.accounts.current.resume()
            MPMusicPlayerController.systemMusicPlayer.play()
            try? await Task.sleep(for: .milliseconds(700))
            if shared.nowPlaying?.isPlaying != true {
                ClioRuntime.shared.accounts.current.resume()
                MPMusicPlayerController.systemMusicPlayer.play()
            }
        }
    }

    /// Each tick: keep the replica on the shared player, or give the screen back
    /// when a song on this replica starts.
    func syncSharedFollow() {
        Nano6SharedFollow.shared.tick(store: store, services: self)
    }

    func takePhotos() {
        let source = PlayerPhotoLibrary.shared
        store.photoLibrary = PhotoLibrary(photos: source.allPhotos.map {
            SyncedPhoto(id: $0.id, date: $0.created ?? .distantPast, fileName: "")
        }, albums: source.albums.map {
            PhotoAlbumMetadata(id: $0.id, name: $0.title, photoIDs: $0.assetIDs)
        })
    }
}

/// Mirrors `ClioRuntime.shared.playback` onto the nano 6 Now Playing screen.
/// The real nano shows the scrubber there; volume is the buttons on the top edge.
@MainActor @Observable
final class Nano6SharedFollow: Nano6SharedNowPlaying {
    static let shared = Nano6SharedFollow()
    private(set) var artwork: UIImage?
    private var artworkKey: String?
    private var artworkTask: Task<Void, Never>?
    private let sharedID = "shared-player"

    var queuePosition: (index: Int, count: Int)? {
        let playback = ClioRuntime.shared.playback
        if playback.source == .account, playback.accounts.current.tracksSystemQueue {
            return playback.accounts.current.systemTrackPosition()
        }
        return playback.trackNumber
    }

    var elapsedNow: TimeInterval {
        ClioRuntime.shared.playback.elapsedForDisplay(at: .now)
    }

    func attach(store: PlayerOSStore, services: NanoServices) {
        store.sharedNowPlaying = self
        store.holdsLocalEngine = true
        mirror(store: store, services: services)
    }

    func tick(store: PlayerOSStore, services: NanoServices) {
        let shared = ClioRuntime.shared.playback
        let localTookOver = store.holdsLocalEngine
            && store.playback.currentTrack?.fileName != sharedID
            && store.playback.currentTrack != nil
        if localTookOver {
            stop(store: store)
            return
        }
        // On the iPhone the old remote route is the nano's own Now Playing screen.
        let showing = store.currentRoute == .nowPlaying || store.currentRoute == .nowPlayingAlbum
            || store.currentRoute == .iphoneRemote
            || store.navigationStack.contains(.nowPlaying)
            || store.navigationStack.contains(.iphoneRemote)
        guard showing, shared.nowPlaying != nil || shared.isStarting else {
            if store.holdsLocalEngine, !showing { stop(store: store) }
            return
        }
        if !store.holdsLocalEngine, store.playback.isPlaying { return }
        attach(store: store, services: services)
    }

    private func stop(store: PlayerOSStore) {
        store.holdsLocalEngine = false
        if store.sharedNowPlaying === self { store.sharedNowPlaying = nil }
        artworkTask?.cancel()
        artwork = nil
        artworkKey = nil
    }

    private func mirror(store: PlayerOSStore, services: NanoServices) {
        let playback = ClioRuntime.shared.playback
        guard let info = playback.musicNowPlaying ?? playback.nowPlaying else { return }
        let spoken = playback.source == .podcast
        let track = MusicTrack(id: sharedID, title: info.title, artist: info.artist, album: info.album,
                               duration: max(info.duration, 0), isSpokenWord: spoken,
                               mediaKind: spoken ? .podcast : .song, fileName: sharedID)
        if store.playback.currentTrack?.id != sharedID || store.playback.currentTrack?.title != info.title {
            var fresh = PlaybackState()
            fresh.play([track])
            store.playback = fresh
        }
        store.playback.isPlaying = info.isPlaying
        store.playback.sync(elapsed: elapsedNow)
        store.playback.repeatMode = Self.repeatMode(playback.repeatMode)
        if store.playback.isShuffle != playback.shuffle { store.playback.toggleShuffle() }
        loadArtwork(info, playback: playback, services: services)
    }

    private func loadArtwork(_ info: NowPlayingInfo, playback: PlayerPlayback, services: NanoServices) {
        let key = info.title + "\u{1f}" + info.artist
        if artworkKey != key {
            artworkKey = key
            artwork = nil
            artworkTask?.cancel()
            artworkTask = nil
        }
        // Library covers come from the system player. The artwork URL often cannot
        // be downloaded, and the system image can arrive a moment after the title.
        if let image = playback.localArtwork {
            if artwork !== image { artwork = image }
            return
        }
        guard artwork == nil, artworkTask == nil, let url = info.artworkURL else { return }
        artworkTask = Task { [weak self] in
            let (data, _) = (try? await URLSession.shared.data(from: url)) ?? (Data(), URLResponse())
            guard !Task.isCancelled, let self, self.artworkKey == key else { return }
            self.artwork = UIImage(data: data)
            self.artworkTask = nil
        }
    }

    func togglePlayPause() { ClioRuntime.shared.playback.togglePlayPause() }
    func next() { ClioRuntime.shared.playback.skipForward() }
    func previous() { ClioRuntime.shared.playback.previous() }
    func seek(to seconds: TimeInterval) { ClioRuntime.shared.playback.seek(to: seconds) }
    func cycleRepeat() { ClioRuntime.shared.playback.cycleRepeat() }
    func toggleShuffle() { ClioRuntime.shared.playback.toggleShuffle() }
    func skipBackward30() {
        let playback = ClioRuntime.shared.playback
        playback.seek(to: max(0, elapsedNow - 30))
    }
    func cycleSpeed() {
        let playback = ClioRuntime.shared.playback
        guard playback.source == .podcast else { return }
        let next: Double = switch playback.podcast.rate {
        case 1: 2
        case 2: 0.5
        default: 1
        }
        playback.podcast.setPlaybackRate(next)
    }

    private static func repeatMode(_ mode: PlayerRepeatMode) -> RepeatMode {
        switch mode {
        case .off: .off
        case .all: .all
        case .one: .one
        }
    }
}

/// Sets the iPhone volume. A hidden `MPVolumeView` is the public way to move it.
@MainActor
enum Nano6SystemVolume {
    private static let view = MPVolumeView(frame: CGRect(x: -100, y: -100, width: 10, height: 10))

    static func install(in window: UIWindow?) {
        guard let window, view.superview !== window else { return }
        view.alpha = 0.01
        view.isUserInteractionEnabled = false
        window.addSubview(view)
    }

    static var fraction: Double { Double(AVAudioSession.sharedInstance().outputVolume) }

    static func step(_ direction: Int) {
        guard let slider = findSlider(view) else { return }
        let next = min(1, max(0, slider.value + Float(direction) / 16))
        slider.value = next
        slider.sendActions(for: .valueChanged)
    }

    private static func findSlider(_ view: UIView) -> UISlider? {
        for child in view.subviews {
            if let slider = child as? UISlider { return slider }
            if let slider = findSlider(child) { return slider }
        }
        return nil
    }
}

struct Nano6PhonePhoto: View {
    let id: String
    let thumbnail: Bool
    let mode: ContentMode
    @State private var image: UIImage?
    @Environment(\.displayScale) private var scale

    var body: some View {
        Color.black.overlay {
            if let image { Image(uiImage: image).resizable().aspectRatio(contentMode: mode) }
        }
        .task(id: id) {
            image = nil
            let source = PlayerPhotoLibrary.shared
            let result: UIImage?
            if thumbnail {
                result = await source.thumbnail(id, pixelsPerUnit: scale)
            } else if let ref = source.allPhotos.first(where: { $0.id == id }) {
                result = await source.fullScreen(ref, pixelsPerUnit: scale, landscape: false)
            } else { return }
            if !Task.isCancelled { image = result }
        }
    }
}
