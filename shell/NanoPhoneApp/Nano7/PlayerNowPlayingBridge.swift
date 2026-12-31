import AVFoundation
import MediaPlayer
import NanoOnWatchCore
import Observation
import os
#if canImport(UIKit)
import UIKit
#endif

#if os(iOS)
/// The app's audio session. The 3D body starts it as `.ambient` (mixes with other
/// apps, still reports the volume keys); the app's own players switch it to
/// `.playback` when they start, which keeps playing in the background and on the
/// lock screen (UIBackgroundModes audio).
enum PlayerAudioSession {
    static func activateForPlayback() {
        let s = AVAudioSession.sharedInstance()
        if s.category != .playback || s.mode != .default { try? s.setCategory(.playback, mode: .default) }
        try? s.setActive(true)
    }

    static var category: AudioSessionAfterInterruption.Category {
        switch AVAudioSession.sharedInstance().category {
        case .ambient: .ambient
        case .soloAmbient: .soloAmbient
        case .playback: .playback
        default: .other
        }
    }

    static func apply(_ decision: AudioSessionAfterInterruption) {
        let s = AVAudioSession.sharedInstance()
        switch decision {
        case .leave: return
        case .reactivate: break
        case .reactivateAmbient: try? s.setCategory(.ambient)
        }
        try? s.setActive(true)
    }
}
#endif

/// Lock screen / Control Center Now Playing, remote commands (including EarPods and
/// AirPods clicks) and, on iOS, audio session events for the sources this app plays
/// itself: the in-app Apple Music account (MusicKit JS), imported songs, radio and
/// podcasts. While the device account is the source, ApplicationMusicPlayer
/// publishes and takes commands itself, so this clears its own info and removes its
/// command targets. On the Mac and Apple TV the same info and commands reach
/// Control Center and the Mac's media keys; neither has AVAudioSession, and tvOS
/// has no playbackState or changePlaybackPosition command in its SDK.
/// Pattern: Apple's "Becoming a Now Playable App" sample (NowPlayable.swift).
@MainActor
final class PlayerNowPlayingBridge {
    static let log = Logger(subsystem: AppIdentity.logSubsystem, category: "now-playing")

    private struct Snapshot: Equatable, Sendable {
        var owns: Bool
        var info: NowPlayingInfo?
        var hasLocalArtwork: Bool
        var rate: Double = 1
    }

    private weak var playback: PlayerPlayback?
    private var published: NowPlayingInfo?
    private var publishedAt: TimeInterval = 0
    private var publishedArtwork: ClioImage?
    private var publishedRate: Double = 1
    private var urlArtwork: (url: URL, image: ClioImage)?
    private var artworkTask: Task<Void, Never>?
    private var targets: [(MPRemoteCommand, Any)] = []
    private var commandSource: PlayerPlayback.Source?
    #if os(iOS)
    private var observers: [NSObjectProtocol] = []
    #endif
    private var watch: Task<Void, Never>?

    init(playback: PlayerPlayback) {
        self.playback = playback
        #if os(iOS)
        observeSession()
        #endif
        watch = Task { [weak self, weak playback] in
            let snapshots = Observations {
                Snapshot(owns: playback?.appOwnsPlayback ?? false, info: playback?.nowPlaying,
                         hasLocalArtwork: playback?.localArtwork != nil, rate: playback?.playbackRate ?? 1)
            }
            for await s in snapshots {
                self?.update(s)
            }
        }
    }

    // MARK: Now Playing info

    private func update(_ s: Snapshot) {
        guard s.owns, let info = s.info else {
            setCommands(enabled: false)
            // Only clear what this app published: the device account's info is the system's.
            if published != nil {
                MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
                published = nil
                publishedArtwork = nil
            }
            return
        }
        if commandSource != playback?.source {
            setCommands(enabled: false)
            commandSource = playback?.source
        }
        setCommands(enabled: true)
        let artwork = artworkImage(for: info)
        let now = ProcessInfo.processInfo.systemUptime
        guard NowPlayingPublish.needsUpdate(published: published, publishedAt: publishedAt, current: info, now: now,
                                           rate: publishedRate)
            || artwork !== publishedArtwork || s.rate != publishedRate else { return }
        publishedRate = s.rate
        publish(info, artwork: artwork, at: now)
    }

    private func publish(_ n: NowPlayingInfo, artwork: ClioImage?, at now: TimeInterval) {
        var d: [String: Any] = [
            MPMediaItemPropertyTitle: n.title,
            MPMediaItemPropertyArtist: n.artist,
            MPMediaItemPropertyAlbumTitle: n.album,
            MPMediaItemPropertyPlaybackDuration: n.duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: n.elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: n.isPlaying ? (playback?.playbackRate ?? 1) : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: playback?.playbackRate ?? 1,
            MPNowPlayingInfoPropertyMediaType: (playback?.source == .video ? MPNowPlayingInfoMediaType.video
                                                : MPNowPlayingInfoMediaType.audio).rawValue,
        ]
        let live = playback?.source == .radio
        if live {
            // A radio station: the lock screen shows LIVE instead of a time line.
            d[MPNowPlayingInfoPropertyIsLiveStream] = true
            d[MPMediaItemPropertyPlaybackDuration] = nil
            d[MPNowPlayingInfoPropertyElapsedPlaybackTime] = nil
        }
        #if !os(tvOS)
        MPRemoteCommandCenter.shared().changePlaybackPositionCommand.isEnabled = !live
        #endif
        if let artwork {
            d[MPMediaItemPropertyArtwork] = Self.artwork(artwork)
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = d
        #if !os(tvOS)
        MPNowPlayingInfoCenter.default().playbackState = n.isPlaying ? .playing : .paused
        #endif
        published = n
        publishedAt = now
        publishedArtwork = artwork
        #if DEBUG
        Self.log.debug("published \(n.title, privacy: .public) artist=\(n.artist, privacy: .public) duration=\(n.duration, privacy: .public)s elapsed=\(n.elapsed, privacy: .public)s playing=\(n.isPlaying, privacy: .public)")
        self.logState()
        #endif
        #if DEBUG && !os(iOS)
        // The Mac and the Apple TV: what the system holds after a publish, on
        // stderr, so a QA run can see it without a log reader.
        let centre = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        let line = "CLIO-NOWPLAYING title=\(centre[MPMediaItemPropertyTitle] as? String ?? "-")"
            + " artist=\(centre[MPMediaItemPropertyArtist] as? String ?? "-")"
            + " duration=\(centre[MPMediaItemPropertyPlaybackDuration] as? Double ?? -1)"
            + " elapsed=\(centre[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double ?? -1)"
            + " rate=\(centre[MPNowPlayingInfoPropertyPlaybackRate] as? Double ?? 0)"
            + " skipBack=\(MPRemoteCommandCenter.shared().skipBackwardCommand.isEnabled)"
            + " skipFwd=\(MPRemoteCommandCenter.shared().skipForwardCommand.isEnabled)"
            + " play=\(MPRemoteCommandCenter.shared().playCommand.isEnabled)"
            + " pause=\(MPRemoteCommandCenter.shared().pauseCommand.isEnabled)"
            + " toggle=\(MPRemoteCommandCenter.shared().togglePlayPauseCommand.isEnabled)"
            + " next=\(MPRemoteCommandCenter.shared().nextTrackCommand.isEnabled)"
            + "\n"
        FileHandle.standardError.write(Data(line.utf8))
        #endif
    }

    #if DEBUG
    /// What the system Now Playing centre and the remote command centre hold after a
    /// publish: the keys the lock screen and Control Center read, and which commands
    /// answer. Debug builds only.
    private func logState() {
        let info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        let c = MPRemoteCommandCenter.shared()
        let rate = info[MPNowPlayingInfoPropertyPlaybackRate] as? Double ?? 0
        let elapsed = info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double ?? -1
        let duration = info[MPMediaItemPropertyPlaybackDuration] as? Double ?? -1
        let hasArt = info[MPMediaItemPropertyArtwork] != nil
        Self.log.debug("nowPlayingInfo title=\(info[MPMediaItemPropertyTitle] as? String ?? "-", privacy: .public) artist=\(info[MPMediaItemPropertyArtist] as? String ?? "-", privacy: .public) duration=\(duration, privacy: .public) elapsed=\(elapsed, privacy: .public) rate=\(rate, privacy: .public) artwork=\(hasArt, privacy: .public) commands play=\(c.playCommand.isEnabled, privacy: .public) pause=\(c.pauseCommand.isEnabled, privacy: .public) toggle=\(c.togglePlayPauseCommand.isEnabled, privacy: .public) next=\(c.nextTrackCommand.isEnabled, privacy: .public) previous=\(c.previousTrackCommand.isEnabled, privacy: .public) skipFwd=\(c.skipForwardCommand.isEnabled, privacy: .public) skipBack=\(c.skipBackwardCommand.isEnabled, privacy: .public) targets=\(self.targets.count, privacy: .public)")
    }
    #endif

    /// MediaPlayer asks for the image on its own queue: the closure must not be main-actor.
    nonisolated private static func artwork(_ image: ClioImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in image }
    }

    /// The imported file's cover, or the account's artwork URL (fetched once per song).
    private func artworkImage(for info: NowPlayingInfo) -> ClioImage? {
        if let image = playback?.localArtwork { return image }
        guard let url = info.artworkURL else { return nil }
        if let cached = urlArtwork, cached.url == url { return cached.image }
        artworkTask?.cancel()
        artworkTask = Task { [weak self] in
            guard let (data, _) = try? await URLSession.shared.data(from: url),
                  let image = ClioImage(data: data), !Task.isCancelled, let self else { return }
            urlArtwork = (url, image)
            if let p = playback { update(Snapshot(owns: p.appOwnsPlayback, info: p.nowPlaying, hasLocalArtwork: false)) }
        }
        return nil
    }

    // MARK: Remote commands

    private func setCommands(enabled: Bool) {
        if !enabled {
            MPRemoteCommandCenter.shared().skipBackwardCommand.isEnabled = false
            MPRemoteCommandCenter.shared().skipForwardCommand.isEnabled = false
            for (command, target) in targets { command.removeTarget(target) }
            targets = []
            return
        }
        guard targets.isEmpty else { return }
        let c = MPRemoteCommandCenter.shared()
        add(c.playCommand) { _ in .play }
        add(c.pauseCommand) { _ in .pause }
        add(c.togglePlayPauseCommand) { _ in .togglePlayPause }
        add(c.nextTrackCommand) { _ in .nextTrack }
        add(c.previousTrackCommand) { _ in .previousTrack }
        #if !os(tvOS)
        add(c.changePlaybackPositionCommand) { e in
            (e as? MPChangePlaybackPositionCommandEvent).map { .changePosition($0.positionTime) }
        }
        #endif
        // Podcasts: back 15 seconds, forward 30 (firmware PodcastTransport).
        for (command, delta) in [(c.skipForwardCommand, 30.0), (c.skipBackwardCommand, -15.0)] {
            command.isEnabled = playback?.source == .podcast
            command.preferredIntervals = [NSNumber(value: abs(delta))]
            let target = command.addTarget(handler: Self.onMain { [weak self] _ in
                guard let p = self?.playback, p.source == .podcast, let info = p.nowPlaying else {
                    return .noActionableNowPlayingItem
                }
                p.podcast.seek(to: max(0, info.elapsed + delta))
                return .success
            })
            targets.append((command, target))
        }
    }

    private func add(_ command: MPRemoteCommand, _ map: @escaping (MPRemoteCommandEvent) -> RemoteCommand?) {
        command.isEnabled = true
        let handle: @MainActor (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus = { [weak self] event in
            guard let cmd = map(event) else { return .commandFailed }
            return self?.playback?.handle(cmd) == true ? .success : .noActionableNowPlayingItem
        }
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

    // MARK: Audio session events

    #if os(iOS)
    private func observeSession() {
        let nc = NotificationCenter.default
        if #available(iOS 27.0, *) {
            // iOS 27: an interruption is a system deactivation, then a resumption recommendation.
            observers.append(nc.addObserver(forName: AVAudioSession.didBecomeInactiveNotification, object: nil, queue: .main) { [weak self] n in
                let context = n.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext
                let source: PlaybackInterruptionPolicy.Deactivation = context?.source == .app ? .app : .system
                MainActor.assumeIsolated { self?.interruptionBegan(by: source) }
            })
            observers.append(nc.addObserver(forName: AVAudioSession.resumptionRecommendationNotification, object: nil, queue: .main) { [weak self] n in
                let context = n.userInfo?[AVAudioSession.resumptionContextKey] as? AVAudioSession.ResumptionContext
                let resume = context?.recommendation == .shouldResume
                MainActor.assumeIsolated { self?.interruptionEnded(shouldResume: resume) }
            })
        } else {
            // iOS 26: a call or another app's audio interrupts, then the system may
            // recommend resuming.
            observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] n in
                let raw = (n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) ?? 0
                let type = AVAudioSession.InterruptionType(rawValue: raw)
                let optionsRaw = (n.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt) ?? 0
                let shouldResume = AVAudioSession.InterruptionOptions(rawValue: optionsRaw).contains(.shouldResume)
                MainActor.assumeIsolated {
                    switch type {
                    case .began: self?.interruptionBegan(by: .system)
                    case .ended: self?.interruptionEnded(shouldResume: shouldResume)
                    default: break
                    }
                }
            })
        }
        observers.append(nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] n in
            let raw = (n.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt) ?? 0
            let reason: AudioRouteChangeReason = switch AVAudioSession.RouteChangeReason(rawValue: raw) {
            case .oldDeviceUnavailable?: .oldDeviceUnavailable
            case .newDeviceAvailable?: .newDeviceAvailable
            default: .other
            }
            MainActor.assumeIsolated {
                guard let p = self?.playback, p.appOwnsPlayback else { return }
                p.routeChanged(reason)
            }
        })
        observers.append(nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.mediaServicesReset() }
        })
    }

    private var owns: Bool { playback.map { $0.appOwnsPlayback && $0.nowPlaying != nil } ?? false }

    private func interruptionBegan(by source: PlaybackInterruptionPolicy.Deactivation) {
        Self.log.info("session inactive (\(source == .system ? "system" : "app", privacy: .public)) owns=\(self.owns, privacy: .public)")
        if owns { playback?.interruptionBegan(by: source) }
    }

    private func interruptionEnded(shouldResume: Bool) {
        Self.log.info("resumption recommended=\(shouldResume, privacy: .public) owns=\(self.owns, privacy: .public)")
        if owns, playback?.interruptionEnded(shouldResume: shouldResume) == true { return }
        // Not resuming: reactivate so the 3D body's volume keys keep working.
        PlayerAudioSession.apply(AudioSessionAfterInterruption.decide(category: PlayerAudioSession.category, appOwnsPlayback: owns))
    }

    /// Apple QA1749: every audio object is gone; rebuild them, set the session up
    /// again and republish.
    private func mediaServicesReset() {
        Self.log.error("media services were reset")
        guard let p = playback else { return }
        let owns = p.appOwnsPlayback
        if owns { p.mediaServicesReset() }
        PlayerAudioSession.apply(AudioSessionAfterInterruption.decide(category: PlayerAudioSession.category, appOwnsPlayback: owns))
        setCommands(enabled: false)
        published = nil
        update(Snapshot(owns: owns, info: p.nowPlaying, hasLocalArtwork: p.localArtwork != nil))
    }
    #endif
}
