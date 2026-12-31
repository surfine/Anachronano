import AVFoundation
import Foundation
import NanoOnWatchCore
import struct NanoOnWatchCore.MusicTrack
import NowPlaying
import Observation
import os
#if os(iOS)
import MediaPlayer
import UIKit
#endif

private func audioRate(_ track: MusicTrack, speed: PlaybackSpeed) -> Float {
    if track.mediaKind == .podcast {
        return Float(WatchRemoteMapping.podcastRate(UserDefaults.standard.object(forKey: "cliopod.podcast.speed") as? Double))
    }
    return Float(track.isSpokenWord ? speed.rawValue : 1)
}

/// One audio session for music and voice memos. Music on watchOS is long-form
/// audio: activation routes it to Bluetooth headphones and fails without them on a
/// real watch (`AVAudioSession activateWithOptions:` header). The simulator plays
/// through the Mac.
@MainActor
final class AudioSessionCoordinator {
    enum Use { case music, recording }

    static let shared = AudioSessionCoordinator()
    static let log = Logger(subsystem: AppIdentity.logSubsystem, category: "audio")

    private(set) var active: Use?

    func activate(for use: Use) async -> Bool {
        if active == use { return true }
        let session = AVAudioSession.sharedInstance()
        do {
            switch use {
            case .music:
                try session.setCategory(.playback, mode: .default, policy: .longFormAudio, options: [])
            case .recording:
                // Recording only: the speaker's side stays off.
                try session.setCategory(.record, mode: .default, options: [])
                try? session.setAllowHapticsAndSystemSoundsDuringRecording(true)
            }
            let ok: Bool
            if #available(iOS 27.0, *) {
                ok = try await session.activate(options: [])
            } else {
                try session.setActive(true)
                ok = true
            }
            Self.log.info("audio session \(String(describing: use), privacy: .public) activated=\(ok, privacy: .public)")
            active = ok ? use : nil
            return ok
        } catch {
            Self.log.error("audio session \(String(describing: use), privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            active = nil
            return false
        }
    }
}

/// Plays the library's files with AVAudioPlayer and keeps `store.playback` and the
/// system Now Playing session in step. The store says what should happen
/// (track, play/pause, seek, speed); `reconcile()` makes the player match and
/// reports time back. Called on every 0.1 s tick.
@MainActor
final class MusicEngine: NSObject, AVAudioPlayerDelegate {
    static let log = Logger(subsystem: AppIdentity.logSubsystem, category: "music")

    private let store: PlayerOSStore
    private let library: LibraryStore
    private var player: AVAudioPlayer?
    private var loadedToken = -1
    private var activating = false
    private var lastLoggedSecond = -1
    private let nowPlaying: PlayerNowPlayingSession?
    private var lastSignature = ""

    init(store: PlayerOSStore, library: LibraryStore, nowPlaying: PlayerNowPlayingSession) {
        self.store = store
        self.library = library
        self.nowPlaying = nowPlaying
    }

    func reconcile() {
        #if SELF_EDITION
        if store.holdsLocalEngine {
            if player != nil {
                player?.stop()
                player = nil
            }
            return
        }
        #endif
        let pb = store.playback
        guard let track = pb.currentTrack else {
            if player != nil {
                player?.stop()
                player = nil
                nowPlaying?.update(from: store)
            }
            loadedToken = pb.trackToken
            return
        }

        if pb.trackToken != loadedToken {
            loadedToken = pb.trackToken
            player?.stop()
            player = nil
            guard let url = library.audioURL(for: track), FileManager.default.fileExists(atPath: url.path) else {
                Self.log.error("no file for \(track.id, privacy: .public)")
                store.playback.isPlaying = false
                return
            }
            // Opening the file and priming the audio queue took about 20 ms on the main
            // thread per track (Time Profiler, docs/NANO6-PERF.md); do it off the main
            // actor and take the player only if this track is still the one wanted.
            let token = pb.trackToken
            Task {
                let opened = await Self.open(url)
                guard self.loadedToken == token else { return }
                switch opened {
                case let .success(box):
                    let p = box.player
                    p.delegate = self
                    self.player = p
                    Self.log.info("loaded \(track.id, privacy: .public) \(track.title, privacy: .public) duration=\(p.duration, format: .fixed(precision: 1))")
                    self.nowPlaying?.update(from: self.store)
                    self.reconcile()
                case let .failure(error):
                    Self.log.error("could not open \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    self.store.playback.isPlaying = false
                }
            }
            return
        }
        guard let player else { return }

        if let seek = store.playback.pendingSeek {
            player.currentTime = min(seek, max(0, player.duration - 0.05))
            store.playback.didApplySeek()
            nowPlaying?.update(from: store)
        }
        let requestedRate = audioRate(track, speed: pb.speed)
        if player.rate != requestedRate {
            player.rate = requestedRate
            Self.log.notice("Player rate \(player.rate, privacy: .public)")
        }
        #if os(iOS)
        // The replica follows the iPhone's own volume. The player stays at full scale.
        player.volume = 1
        #else
        player.volume = Float(min(pb.volume, store.settings.volumeLimit))
        #endif

        if pb.isPlaying && !player.isPlaying && !activating {
            activating = true
            Task {
                let ok = await AudioSessionCoordinator.shared.activate(for: .music)
                activating = false
                guard self.store.playback.isPlaying, let p = self.player else { return }
                if ok, p.play() {
                    Self.log.info("play \(track.id, privacy: .public) at \(p.currentTime, format: .fixed(precision: 1))")
                    await self.startNowPlayingIfNeeded()
                } else {
                    // No route (no Bluetooth headphones on a real watch): stay paused.
                    self.store.playback.isPlaying = false
                }
                self.nowPlaying?.update(from: self.store)
            }
        } else if !pb.isPlaying && player.isPlaying {
            player.pause()
            store.saveBookmarkIfNeeded()
            Self.log.info("pause at \(player.currentTime, format: .fixed(precision: 1))")
            nowPlaying?.update(from: store)
        }

        let signature = "\(track.id)|\(pb.isPlaying)|\(pb.isShuffle)|\(pb.repeatMode)|\(requestedRate)|\(track.rating)|\(pb.trackToken)"
        if signature != lastSignature {
            lastSignature = signature
            nowPlaying?.update(from: store)
        }

        if player.isPlaying {
            store.playback.sync(elapsed: player.currentTime)
            let second = Int(player.currentTime)
            if second % 5 == 0, second != lastLoggedSecond {
                lastLoggedSecond = second
                Self.log.info("elapsed \(player.currentTime, format: .fixed(precision: 1)) / \(player.duration, format: .fixed(precision: 1)) \(track.id, privacy: .public)")
            }
        }
    }

    /// An `AVAudioPlayer` handed from the opening task to the main actor; nothing else
    /// touches it in between.
    private struct OpenedPlayer: @unchecked Sendable { let player: AVAudioPlayer }

    @concurrent
    private static func open(_ url: URL) async -> Result<OpenedPlayer, any Error> {
        Result {
            let p = try AVAudioPlayer(contentsOf: url)
            p.enableRate = true
            p.prepareToPlay()
            return OpenedPlayer(player: p)
        }
    }

    private func startNowPlayingIfNeeded() async {
        await nowPlaying?.becomePrimary()
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let id = ObjectIdentifier(player)
        Task { @MainActor in
            guard let current = self.player, ObjectIdentifier(current) == id else { return }
            Self.log.info("finished track ok=\(flag, privacy: .public)")
            self.store.playbackTrackDidFinish()
            self.nowPlaying?.update(from: self.store)
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        let message = error?.localizedDescription ?? "unknown"
        Task { @MainActor in
            Self.log.error("decode error: \(message, privacy: .public)")
            self.store.playbackTrackDidFinish()
        }
    }
}

@MainActor
protocol NowPlayingBackend: AnyObject {
    func becomePrimary() async
    func update(from store: PlayerOSStore)
}

/// The app's entry in the system Now Playing. iOS 27 uses the Now Playing
/// framework; iOS 26 publishes the same song, station and controls through
/// MediaPlayer.
@MainActor
final class PlayerNowPlayingSession {
    private let backend: any NowPlayingBackend

    init(store: PlayerOSStore, library: LibraryStore?) {
        #if DEBUG
        // A QA launch argument (`-nanoLegacyNowPlaying YES`) exercises the iOS 26
        // path on a newer system.
        let legacy = UserDefaults.standard.bool(forKey: "nanoLegacyNowPlaying")
        #else
        let legacy = false
        #endif
        if #available(iOS 27.0, *), !legacy {
            backend = ModernNowPlayingBackend(store: store, library: library)
        } else {
            #if os(iOS)
            backend = LegacyNowPlayingBackend(store: store, library: library)
            #else
            backend = ModernNowPlayingBackend(store: store, library: library)
            #endif
        }
    }

    func becomePrimary() async {
        await backend.becomePrimary()
    }

    func update(from store: PlayerOSStore) {
        backend.update(from: store)
    }
}

/// The iOS 27 entry in the system Now Playing (NowPlaying framework): what is
/// playing, and the commands the Digital Crown, the Now Playing app and headphone
/// controls send back. One entry for the whole app: it shows the song while music
/// plays and the station while the radio is the audio source.
@available(iOS 27.0, *)
@MainActor
@Observable
final class ModernNowPlayingBackend: NowPlayingBackend, MediaSessionRepresentable {
    nonisolated let id = AppIdentity.logSubsystem + ".music"
    private(set) var content: (any MediaContentRepresentable)?
    private(set) var playbackSnapshot: MediaPlaybackSnapshot?
    private(set) var commands: [MediaCommand] = []

    @ObservationIgnored private let store: PlayerOSStore
    @ObservationIgnored private let library: LibraryStore?
    @ObservationIgnored private var session: MediaSession<ModernNowPlayingBackend>?
    @ObservationIgnored private var contentTrackID: String?
    @ObservationIgnored private var contentRating = -1

    @ObservationIgnored private var contentStationKey: String?

    init(store: PlayerOSStore, library: LibraryStore?) {
        self.store = store
        self.library = library
        update(from: store)
    }

    func becomePrimary() async {
        if session == nil { session = MediaSession(self) }
        guard let session, !session.isApplicationPrimary else { return }
        do {
            try await session.requestToBecomeApplicationPrimary()
            MusicEngine.log.info("now playing session is primary")
        } catch {
            MusicEngine.log.error("now playing session: \(String(describing: error), privacy: .public)")
        }
    }

    /// Called on play, pause, seek and track changes (not every tick: the system
    /// extrapolates elapsed time from the snapshot's timestamp).
    func update(from store: PlayerOSStore) {
        if store.radio.isPlaying, let station = store.radio.currentStation {
            updateRadio(store.radio, station)
            return
        }
        contentStationKey = nil
        let pb = store.playback
        guard let track = pb.currentTrack else {
            content = nil
            playbackSnapshot = MediaPlaybackSnapshot(state: .stopped)
            commands = []
            contentTrackID = nil
            return
        }
        if contentTrackID != track.id || contentRating != track.rating || content is RadioContent {
            content = makeContent(track)
            contentTrackID = track.id
            contentRating = track.rating
        }
        let rate = audioRate(track, speed: pb.speed)
        playbackSnapshot = MediaPlaybackSnapshot(
            state: pb.isPlaying ? .playing(rate: rate) : .paused,
            defaultPlaybackRate: rate, elapsedTime: pb.elapsed, timestamp: Date()
        )
        commands = makeCommands(track, pb)
    }

    /// The station as `RadioContent` (live duration); the RDS song is the program name.
    /// Play/pause is Live Pause; next/previous seek stations like ⏭ / ⏮.
    private func updateRadio(_ radio: RadioState, _ station: RadioStation) {
        let song = radio.nowPlayingSong
        let program = song.map { $0.artist.isEmpty ? $0.title : "\($0.title) — \($0.artist)" }
        let key = "\(station.id)|\(program ?? "")"
        if contentStationKey != key {
            contentStationKey = key
            contentTrackID = nil
            var art: Artwork?
            #if SELF_EDITION
            if let url = Bundle.main.url(forResource: "n6_1395", withExtension: "png", subdirectory: "\(ReplicaAssetFolder.name(nano6: true))/Images"),
               let data = try? Data(contentsOf: url) {
                art = Artwork(id: "radio-art") { _ in try ArtworkRepresentation(data: data) }
            }
            #endif
            content = RadioContent(id: "radio-\(station.id)", stationName: station.name, programName: program,
                                   artwork: art)
        }
        playbackSnapshot = MediaPlaybackSnapshot(state: radio.isLivePaused ? .paused : .playing(rate: 1.0))
        commands = [
            .togglePlayPause { [weak self] in self?.toggleLivePause() },
            .play { [weak self] in
                guard let self, self.store.radio.isLivePaused else { return }
                self.store.radio.livePause.resume(at: Date())
            },
            .pause { [weak self] in self?.pauseRadio() },
            .next { [weak self] in self?.store.radio.seek(forward: true) },
            .previous { [weak self] in self?.store.radio.seek(forward: false) },
        ]
    }

    private func toggleLivePause() {
        if store.radio.isLivePaused {
            store.radio.livePause.resume(at: Date())
        } else {
            pauseRadio()
        }
    }

    /// With Live Pause off in Settings, pausing turns the radio off.
    private func pauseRadio() {
        if store.radio.livePauseEnabled {
            store.radio.livePause.pause(at: Date())
        } else {
            store.radio.isPlaying = false
        }
    }

    private func makeContent(_ t: MusicTrack) -> any MediaContentRepresentable {
        let zh = store.settings.language
        let artwork = artwork(for: t)
        let duration = MediaDuration.finite(t.duration)
        switch t.mediaKind {
        case .song:
            var c = MusicContent(id: t.id, songTitle: t.displayTitle(zh), artistName: t.displayArtist(zh),
                                 albumName: t.displayAlbum(zh), type: .audio, duration: duration, artwork: artwork)
            c.composer = t.composer.isEmpty ? nil : t.composer
            c.genre = t.genre.isEmpty ? nil : t.genre
            return c
        case .podcast:
            return PodcastContent(id: t.id, episodeTitle: t.displayTitle(zh), showName: t.displayAlbum(zh),
                                  releaseDate: t.releaseDate, type: .audio, duration: duration, artwork: artwork)
        case .audiobook:
            return BookContent(id: t.id, title: t.displayAlbum(zh), authorName: t.displayArtist(zh),
                               duration: duration, artwork: artwork)
        case .iTunesU:
            return GenericContent(id: t.id, title: t.displayTitle(zh), subtitle: t.displayAlbum(zh),
                                  type: .audio, duration: duration, artwork: artwork)
        }
    }

    private func artwork(for t: MusicTrack) -> Artwork? {
        let data: Data?
        if let url = library?.artworkURL(for: t) {
            data = try? Data(contentsOf: url)
        } else {
            #if SELF_EDITION
            if let url = Bundle.main.url(forResource: t.displayArtworkAsset, withExtension: "png",
                                         subdirectory: "\(ReplicaAssetFolder.name(nano6: true))/Images") {
                data = try? Data(contentsOf: url)
            } else {
                data = nil
            }
            #else
            data = nil
            #endif
        }
        guard let data else { return nil }
        return Artwork(id: "\(t.id)-art") { _ in try ArtworkRepresentation(data: data) }
    }

    private func makeCommands(_ t: MusicTrack, _ pb: PlaybackState) -> [MediaCommand] {
        var list: [MediaCommand] = [
            .togglePlayPause { [weak self] in self?.store.playback.togglePlayPause() },
            .play { [weak self] in self?.store.playback.isPlaying = true },
            .pause { [weak self] in self?.store.playback.isPlaying = false },
            .next { [weak self] in self?.store.playback.nextTrack() },
            .previous { [weak self] in self?.store.playback.previousTrack() },
            .seekToPosition { [weak self] time in self?.store.playback.seek(to: time) },
        ]
        if t.isSpokenWord {
            #if SELF_EDITION
            let back: TimeInterval = 30 // the firmware's
            #else
            let back: TimeInterval = 15 // the system podcast player's
            #endif
            list.append(.skipBackward(preferredIntervals: [back]) { [weak self] seconds in
                self?.store.playback.skipBackward(seconds: seconds)
            })
            list.append(.changePlaybackRate(supported: [0.5, 1.0, 2.0]) { [weak self] rate in
                self?.store.playback.speed = PlaybackSpeed(rawValue: Double(rate)) ?? .normal
            })
        } else {
            let repeatMode: MediaCommand.RepeatMode = switch pb.repeatMode {
            case .off: .off
            case .one: .one
            case .all: .all
            }
            list.append(.changeRepeatMode(current: repeatMode) { [weak self] mode in
                self?.store.playback.repeatMode = switch mode {
                case .one: .one
                case .all: .all
                default: .off
                }
            })
            list.append(.changeShuffleMode(current: pb.isShuffle ? .items : .off, supported: [.off, .items]) { [weak self] mode in
                guard let self else { return }
                if (mode != .off) != self.store.playback.isShuffle { self.store.playback.toggleShuffle() }
            })
        }
        return list
    }
}

#if os(iOS)
/// The iOS 26 entry in the system Now Playing through MediaPlayer: the same song,
/// station and controls as `ModernNowPlayingBackend`, published to the lock
/// screen, Control Center and headphone controls directly.
@MainActor
final class LegacyNowPlayingBackend: NowPlayingBackend {
    private let store: PlayerOSStore
    private let library: LibraryStore?
    private var targets: [(MPRemoteCommand, Any)] = []
    private var artworkKey = ""
    private var artworkImage: UIImage?

    init(store: PlayerOSStore, library: LibraryStore?) {
        self.store = store
        self.library = library
        update(from: store)
    }

    func becomePrimary() async {}

    func update(from store: PlayerOSStore) {
        if store.radio.isPlaying, let station = store.radio.currentStation {
            publishRadio(store.radio, station)
            return
        }
        guard let track = store.playback.currentTrack else {
            clear()
            return
        }
        publishTrack(track, store.playback)
    }

    // MARK: Publishing

    private func clear() {
        removeTargets()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        artworkKey = ""
        artworkImage = nil
    }

    private func publishTrack(_ t: MusicTrack, _ pb: PlaybackState) {
        let zh = store.settings.language
        let rate = audioRate(t, speed: pb.speed)
        let title: String
        let artist: String
        let album: String
        switch t.mediaKind {
        case .song:
            title = t.displayTitle(zh)
            artist = t.displayArtist(zh)
            album = t.displayAlbum(zh)
        case .podcast, .iTunesU:
            title = t.displayTitle(zh)
            artist = t.displayAlbum(zh)
            album = t.displayAlbum(zh)
        case .audiobook:
            title = t.displayAlbum(zh)
            artist = t.displayArtist(zh)
            album = t.displayAlbum(zh)
        }
        let duration = max(0, t.duration)
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: artist,
            MPMediaItemPropertyAlbumTitle: album,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: min(max(0, pb.elapsed), duration),
            MPNowPlayingInfoPropertyPlaybackRate: pb.isPlaying ? Double(rate) : 0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: Double(rate),
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        if !t.composer.isEmpty { info[MPMediaItemPropertyComposer] = t.composer }
        if !t.genre.isEmpty { info[MPMediaItemPropertyGenre] = t.genre }
        if let art = artwork(for: t) { info[MPMediaItemPropertyArtwork] = art }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = pb.isPlaying ? .playing : .paused
        configureTrackCommands(t, pb)
        #if DEBUG
        MusicEngine.log.debug("legacy now playing \(title, privacy: .public) playing=\(pb.isPlaying, privacy: .public) rate=\(rate, privacy: .public)")
        #endif
    }

    private func publishRadio(_ radio: RadioState, _ station: RadioStation) {
        let song = radio.nowPlayingSong
        let program = song.map { $0.artist.isEmpty ? $0.title : "\($0.title) — \($0.artist)" }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: station.name,
            MPNowPlayingInfoPropertyIsLiveStream: true,
            MPNowPlayingInfoPropertyPlaybackRate: radio.isLivePaused ? 0 : 1,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        if let program, !program.isEmpty {
            info[MPMediaItemPropertyArtist] = program
            info[MPMediaItemPropertyAlbumTitle] = station.name
        }
        if let art = radioArtwork() { info[MPMediaItemPropertyArtwork] = art }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = radio.isLivePaused ? .paused : .playing
        configureRadioCommands()
        #if DEBUG
        MusicEngine.log.debug("legacy now playing radio \(station.name, privacy: .public) paused=\(radio.isLivePaused, privacy: .public)")
        #endif
    }

    // MARK: Artwork

    nonisolated private static func mediaArtwork(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in image }
    }

    private func artwork(for t: MusicTrack) -> MPMediaItemArtwork? {
        let key = "\(t.id)|\(t.artworkAsset)|\(t.artworkFile ?? "")"
        if key != artworkKey {
            artworkKey = key
            artworkImage = loadArtwork(t)
        }
        guard let artworkImage else { return nil }
        return Self.mediaArtwork(artworkImage)
    }

    private func loadArtwork(_ t: MusicTrack) -> UIImage? {
        if let url = library?.artworkURL(for: t), let data = try? Data(contentsOf: url),
           let image = UIImage(data: data) {
            return image
        }
        #if SELF_EDITION
        if let url = Bundle.main.url(forResource: t.displayArtworkAsset, withExtension: "png",
                                     subdirectory: "\(ReplicaAssetFolder.name(nano6: true))/Images"),
           let image = UIImage(contentsOfFile: url.path) {
            return image
        }
        #endif
        return nil
    }

    private func radioArtwork() -> MPMediaItemArtwork? {
        #if SELF_EDITION
        if artworkKey != "radio" {
            artworkKey = "radio"
            artworkImage = Bundle.main.url(forResource: "n6_1395", withExtension: "png",
                                           subdirectory: "\(ReplicaAssetFolder.name(nano6: true))/Images")
                .flatMap { UIImage(contentsOfFile: $0.path) }
        }
        guard let artworkImage else { return nil }
        return Self.mediaArtwork(artworkImage)
        #else
        return nil
        #endif
    }

    // MARK: Remote commands

    private func removeTargets() {
        let c = MPRemoteCommandCenter.shared()
        for (command, target) in targets { command.removeTarget(target) }
        targets = []
        let commands: [MPRemoteCommand] = [
            c.playCommand, c.pauseCommand, c.togglePlayPauseCommand,
            c.nextTrackCommand, c.previousTrackCommand, c.changePlaybackPositionCommand,
            c.skipBackwardCommand, c.changePlaybackRateCommand,
            c.changeRepeatModeCommand, c.changeShuffleModeCommand,
        ]
        for command in commands { command.isEnabled = false }
    }

    private func add(_ command: MPRemoteCommand,
                     _ handle: @escaping @MainActor (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus) {
        command.isEnabled = true
        targets.append((command, command.addTarget(handler: Self.onMain(handle))))
    }

    /// MediaPlayer documents no queue for command handlers: run on the main actor
    /// whichever thread calls.
    nonisolated private static func onMain(_ body: @escaping @MainActor (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus)
        -> (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus {
        { @Sendable event in
            nonisolated(unsafe) let e = event
            if Thread.isMainThread { return MainActor.assumeIsolated { body(e) } }
            return DispatchQueue.main.sync { MainActor.assumeIsolated { body(e) } }
        }
    }

    private func configureRadioCommands() {
        removeTargets()
        let c = MPRemoteCommandCenter.shared()
        add(c.togglePlayPauseCommand) { [weak self] _ in
            guard let self else { return .noActionableNowPlayingItem }
            self.toggleLivePause()
            return .success
        }
        add(c.playCommand) { [weak self] _ in
            guard let self, self.store.radio.isLivePaused else { return .noActionableNowPlayingItem }
            self.store.radio.livePause.resume(at: Date())
            return .success
        }
        add(c.pauseCommand) { [weak self] _ in
            guard let self else { return .noActionableNowPlayingItem }
            self.pauseRadio()
            return .success
        }
        add(c.nextTrackCommand) { [weak self] _ in
            guard let self else { return .noActionableNowPlayingItem }
            self.store.radio.seek(forward: true)
            return .success
        }
        add(c.previousTrackCommand) { [weak self] _ in
            guard let self else { return .noActionableNowPlayingItem }
            self.store.radio.seek(forward: false)
            return .success
        }
    }

    private func configureTrackCommands(_ t: MusicTrack, _ pb: PlaybackState) {
        removeTargets()
        let c = MPRemoteCommandCenter.shared()
        add(c.playCommand) { [weak self] _ in
            guard let self else { return .noActionableNowPlayingItem }
            self.store.playback.isPlaying = true
            return .success
        }
        add(c.pauseCommand) { [weak self] _ in
            guard let self else { return .noActionableNowPlayingItem }
            self.store.playback.isPlaying = false
            return .success
        }
        add(c.togglePlayPauseCommand) { [weak self] _ in
            guard let self else { return .noActionableNowPlayingItem }
            self.store.playback.togglePlayPause()
            return .success
        }
        add(c.nextTrackCommand) { [weak self] _ in
            guard let self else { return .noActionableNowPlayingItem }
            self.store.playback.nextTrack()
            return .success
        }
        add(c.previousTrackCommand) { [weak self] _ in
            guard let self else { return .noActionableNowPlayingItem }
            self.store.playback.previousTrack()
            return .success
        }
        add(c.changePlaybackPositionCommand) { [weak self] event in
            guard let self, let e = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            self.store.playback.seek(to: e.positionTime)
            return .success
        }
        if t.isSpokenWord {
            #if SELF_EDITION
            let back: TimeInterval = 30 // the firmware's
            #else
            let back: TimeInterval = 15 // the system podcast player's
            #endif
            c.skipBackwardCommand.preferredIntervals = [NSNumber(value: back)]
            add(c.skipBackwardCommand) { [weak self] event in
                guard let self, let e = event as? MPSkipIntervalCommandEvent else { return .commandFailed }
                self.store.playback.skipBackward(seconds: e.interval)
                return .success
            }
            c.changePlaybackRateCommand.supportedPlaybackRates = [0.5, 1.0, 2.0].map { NSNumber(value: $0) }
            add(c.changePlaybackRateCommand) { [weak self] event in
                guard let self, let e = event as? MPChangePlaybackRateCommandEvent else { return .commandFailed }
                self.store.playback.speed = PlaybackSpeed(rawValue: Double(e.playbackRate)) ?? .normal
                return .success
            }
        } else {
            c.changeRepeatModeCommand.currentRepeatType = switch pb.repeatMode {
            case .off: .off
            case .one: .one
            case .all: .all
            }
            add(c.changeRepeatModeCommand) { [weak self] event in
                guard let self, let e = event as? MPChangeRepeatModeCommandEvent else { return .commandFailed }
                self.store.playback.repeatMode = switch e.repeatType {
                case .one: .one
                case .all: .all
                default: .off
                }
                return .success
            }
            c.changeShuffleModeCommand.currentShuffleType = pb.isShuffle ? .items : .off
            add(c.changeShuffleModeCommand) { [weak self] event in
                guard let self, let e = event as? MPChangeShuffleModeCommandEvent else { return .commandFailed }
                if (e.shuffleType != .off) != self.store.playback.isShuffle { self.store.playback.toggleShuffle() }
                return .success
            }
        }
    }

    // MARK: Radio

    private func toggleLivePause() {
        if store.radio.isLivePaused {
            store.radio.livePause.resume(at: Date())
        } else {
            pauseRadio()
        }
    }

    /// With Live Pause off in Settings, pausing turns the radio off.
    private func pauseRadio() {
        if store.radio.livePauseEnabled {
            store.radio.livePause.pause(at: Date())
        } else {
            store.radio.isPlaying = false
        }
    }
}
#endif

