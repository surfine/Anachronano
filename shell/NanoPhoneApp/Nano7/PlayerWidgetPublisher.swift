import AVFAudio
import Foundation
import NanoOnWatchCore
import Observation
import UIKit
import WidgetKit

/// Keeps the App Group snapshot and cover in step with `PlayerPlayback`, and asks
/// WidgetKit / Control Center to redraw only when what they show changed (Core
/// `PlayerWidgetRefreshGate`: same song and same play/pause => nothing; at most one
/// reload per second).
@MainActor
final class PlayerWidgetPublisher {
    private struct Snapshot: Equatable, Sendable {
        var info: NowPlayingInfo?
        var hasLocalArtwork: Bool
        var source: PlayerNowPlayingSource?
        var lyrics: TimedLyrics?
        var next: [MusicEntry] = []
    }

    /// How many songs ahead the widgets are told of: about an hour of music.
    private static let songsAhead = 15

    private weak var playback: PlayerPlayback?
    private var gate = PlayerWidgetRefreshGate(minimumInterval: 1.0)
    private var lastStored = PlayerNowPlayingSnapshot.empty
    private var lastComing: ClioComing?
    /// The song `lastComing` was written under.
    private var lastSong: PlayerNowPlayingSnapshot?
    private var lastArtwork: UIImage?
    private var lastArtworkData: Data?
    private var lastPlayingForControl: Bool?
    private var pending: PlayerNowPlayingSnapshot?
    private var retry: Task<Void, Never>?
    private var watch: Task<Void, Never>?
    private var routeWatch: Task<Void, Never>?
    private var last: Snapshot?

    init(playback: PlayerPlayback) {
        self.playback = playback
        // Sound the app made itself ended with the last run. What that run left
        // on the widgets gives way to what plays now. The system's player may
        // still be playing, so its song stays until the player answers.
        let left = PlayerWidgetShared.loadSnapshot()
        if !left.isEmpty, left.ownAudio == true || left.playingSource != .music {
            lastStored = left
            lastComing = PlayerWidgetShared.loadComing()
            lastArtworkData = PlayerWidgetShared.loadArtwork()
            _ = gate.decide(for: left, now: ProcessInfo.processInfo.systemUptime - 10)
        }
        NotificationCenter.default.addObserver(forName: UIApplication.willTerminateNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.rest() }
        }
        watch = Task { [weak self, weak playback] in
            let updates = Observations {
                let info = playback?.nowPlaying
                return Snapshot(info: info, hasLocalArtwork: playback?.localArtwork != nil,
                                source: playback.map { Self.widgetSource($0.source) },
                                lyrics: info.flatMap { PlayerNowPlayingSnapshot.lyricsProvider?($0) },
                                next: playback?.upNext(limit: Self.songsAhead) ?? [])
            }
            for await s in updates {
                self?.update(info: s.info, localArtwork: playback?.localArtwork, source: s.source, lyrics: s.lyrics, next: s.next)
            }
        }
        routeWatch = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: AVAudioSession.routeChangeNotification) {
                self?.republish()
            }
        }
    }

    private static func widgetSource(_ s: PlayerPlayback.Source) -> PlayerNowPlayingSource {
        switch s {
        case .account, .imported: .music
        case .radio: .radio
        case .podcast: .podcast
        case .video: .video
        }
    }

    /// The sound moved to or from a car: lyrics leave the widgets, or return.
    private func republish() {
        guard let last else { return }
        update(info: last.info, localArtwork: playback?.localArtwork, source: last.source, lyrics: last.lyrics, next: last.next)
    }

    /// ClioPod is about to be suspended, or is back: the widgets start again
    /// from what plays now.
    func reloadNow() {
        guard let last else { return }
        lastStored = .empty
        update(info: last.info, localArtwork: playback?.localArtwork, source: last.source, lyrics: last.lyrics, next: last.next)
        ClioWidgetKinds.reloadNowPlaying()
    }

    /// The app is being closed while it plays: the widgets stop with it.
    private func rest() {
        var s = lastStored
        guard s.isPlaying, s.ownAudio == true || s.playingSource != .music else { return }
        let now = Date()
        if s.elapsed != nil { s.elapsed = s.elapsed(at: now) }
        s.isPlaying = false
        s.updatedAt = now
        lastStored = s
        PlayerWidgetShared.save(s)
        PlayerWidgetShared.save(nil as ClioComing?)
        ClioWidgetKinds.reloadNowPlaying()
    }

    private func update(info: NowPlayingInfo?, localArtwork: UIImage?, source: PlayerNowPlayingSource?, lyrics: TimedLyrics?,
                        next: [MusicEntry]) {
        last = Snapshot(info: info, hasLocalArtwork: localArtwork != nil, source: source, lyrics: lyrics, next: next)
        let lyrics = ClioCarScreen.inUse ? nil : lyrics
        if localArtwork !== lastArtwork || (localArtwork == nil && lastArtworkData != nil) {
            lastArtwork = localArtwork
            let data = localArtwork.flatMap { $0.jpegData(compressionQuality: 0.85) }
            if data != lastArtworkData {
                lastArtworkData = data
                PlayerWidgetShared.saveArtwork(data)
            }
        }
        let now = Date()
        var snapshot = PlayerNowPlayingSnapshot(nowPlaying: info, hasEmbeddedArtwork: localArtwork != nil, source: source, at: now,
                                               elapsed: playback?.elapsedForDisplay(at: now), lyrics: lyrics)
        if case .imported? = playback?.source { snapshot.ownAudio = true }
        if !snapshot.sameDisplay(as: lastStored) {
            lastStored = snapshot
            PlayerWidgetShared.save(snapshot)
        }
        let comingChanged = saveComing(next, after: snapshot)
        evaluate(snapshot)
        // Up next was edited while the same song plays on.
        if comingChanged, retry == nil { ClioWidgetKinds.reloadNowPlaying() }
    }

    /// True when the songs to come changed under the same song.
    private func saveComing(_ next: [MusicEntry], after snapshot: PlayerNowPlayingSnapshot) -> Bool {
        var coming: ClioComing?
        // Repeat One plays the same song again; what follows is not next.
        if !snapshot.isEmpty, snapshot.playingSource == .music, playback?.repeatMode != .one, !next.isEmpty {
            var after = snapshot
            after.lyrics = nil
            coming = ClioComing(after: after, songs: next.map(Self.snapshot))
        }
        // By the song, not by the lists: Repeat One and shuffle leave no list.
        let sameSong = lastSong?.isSameSong(as: snapshot) ?? false
        lastSong = snapshot
        guard coming?.songs != lastComing?.songs || coming?.after.title != lastComing?.after.title else { return false }
        lastComing = coming
        PlayerWidgetShared.save(coming)
        return sameSong
    }

    private static func snapshot(_ song: MusicEntry) -> PlayerNowPlayingSnapshot {
        let url = song.artworkTemplate.flatMap {
            URL(string: $0.replacingOccurrences(of: "{w}", with: "480").replacingOccurrences(of: "{h}", with: "480"))
        }
        let info = NowPlayingInfo(title: song.title, artist: song.artist, album: song.album, artworkURL: url,
                                  duration: song.durationMs.map { Double($0) / 1000 } ?? 0, elapsed: 0, isPlaying: false,
                                  composer: song.composer, workName: song.workName, movementName: song.movementName,
                                  movementNumber: song.movementNumber, movementCount: song.movementCount,
                                  genreNames: song.genre.map { [$0] })
        // A fixed date: the same songs are the same value.
        return PlayerNowPlayingSnapshot(nowPlaying: info, hasEmbeddedArtwork: false, source: .music,
                                       at: Date(timeIntervalSince1970: 0))
    }

    private func evaluate(_ snapshot: PlayerNowPlayingSnapshot) {
        let decision = gate.decide(for: snapshot, now: ProcessInfo.processInfo.systemUptime)
        switch decision {
        case .unchanged:
            break
        case .reload:
            retry?.cancel()
            retry = nil
            pending = nil
            ClioWidgetKinds.reloadNowPlaying()
            if lastPlayingForControl != snapshot.isPlaying {
                lastPlayingForControl = snapshot.isPlaying
                ControlCenter.shared.reloadControls(ofKind: PlayerWidgetShared.playbackControlKind)
            }
        case let .throttled(retryAfter: delay):
            pending = snapshot
            scheduleRetry(after: delay)
        }
    }

    private func scheduleRetry(after delay: TimeInterval) {
        guard retry == nil else { return }
        retry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0.05, delay)))
            guard !Task.isCancelled, let self else { return }
            self.retry = nil
            if let snapshot = self.pending {
                self.pending = nil
                self.evaluate(snapshot)
            }
        }
    }
}
