import Foundation

// Lock screen, Control Center and earphone control for the iPhone app's own players
// (the in-app Apple Music account and imported songs). The device account plays
// through ApplicationMusicPlayer, which publishes Now Playing and takes the remote
// commands itself, so none of this applies to it. Rules follow Apple's "Becoming a
// Now Playable App" sample and the Audio Session Programming Guide
// (docs/NANO7-PHONE-SKIN.md「日用 1：鎖定畫面與耳機控制」).

/// A command from the lock screen, Control Center, CarPlay or earphones. EarPods and
/// AirPods clicks arrive as these: one click toggle, two next, three previous.
public enum RemoteCommand: Equatable, Sendable {
    case play, pause, togglePlayPause, nextTrack, previousTrack
    case changePosition(TimeInterval)
}

/// What the player does.
public enum TransportAction: Equatable, Sendable {
    case none, resume, pause, next, previous, restart
    case seek(TimeInterval)
}

public enum NowPlayingRemote {
    /// Maps a command to what the nano's own Now Playing buttons do for the same press.
    /// ⏮ restarts a song that has played more than 3 s, else goes to the previous song
    /// (`PlayerPreviousButton`). Play while playing and pause while paused do nothing, so
    /// a command delivered twice cannot flip the state back.
    public static func action(for command: RemoteCommand, isPlaying: Bool,
                              elapsed: TimeInterval, duration: TimeInterval) -> TransportAction {
        switch command {
        case .play: isPlaying ? .none : .resume
        case .pause: isPlaying ? .pause : .none
        case .togglePlayPause: isPlaying ? .pause : .resume
        case .nextTrack: .next
        case .previousTrack:
            switch PlayerPreviousButton.action(elapsed: elapsed.isFinite ? elapsed : 0) {
            case .restart: .restart
            case .previous: .previous
            }
        case let .changePosition(t):
            t.isFinite ? .seek(clamp(t, duration: duration)) : .none
        }
    }

    static func clamp(_ t: TimeInterval, duration: TimeInterval) -> TimeInterval {
        duration > 0 && duration.isFinite ? min(max(0, t), duration) : max(0, t)
    }
}

/// When the lock screen's Now Playing info must be sent again. The system moves the
/// elapsed time on by itself from the last info at the published rate, so the app
/// only re-sends on a new song, play/pause, a new duration, or when the real
/// position is off from the system's estimate by more than `tolerance` (a seek, a
/// stall, a restart).
public enum NowPlayingPublish {
    public static let tolerance: TimeInterval = 1.5

    /// `rate` is the playback rate that was published (podcasts play at 2X or ½X):
    /// the system advances the elapsed time at that rate, so a 2X podcast is no more
    /// than 1.5 s off the system's estimate after 1.5 s of wall time either.
    public static func needsUpdate(published: NowPlayingInfo?, publishedAt: TimeInterval,
                                   current: NowPlayingInfo?, now: TimeInterval, rate: Double = 1) -> Bool {
        guard let p = published, let c = current else { return (published == nil) != (current == nil) }
        if p.title != c.title || p.artist != c.artist || p.album != c.album || p.artworkURL != c.artworkURL
            || p.isPlaying != c.isPlaying || abs(p.duration - c.duration) > 0.5 { return true }
        let r = rate.isFinite ? max(0, rate) : 1
        let expected = p.elapsed + (p.isPlaying ? max(0, now - publishedAt) * r : 0)
        return abs(expected - c.elapsed) > tolerance
    }
}

/// Audio session interruptions (a phone or FaceTime call, Siri, an alarm, another
/// app's non-mixable audio). iOS 27 replaced the interruption notification with
/// `didBecomeInactiveNotification` (began) and `resumptionRecommendationNotification`
/// (ended, with `.shouldResume` or `.shouldNotResume`). Resumes only when the app was playing when the
/// interruption began, the system says `shouldResume`, and the user did not press
/// play or pause meanwhile.
public struct PlaybackInterruptionPolicy: Equatable, Sendable {
    public private(set) var resumeWhenEnded = false

    public init() {}

    /// Who ended the session (iOS 27 `AVAudioSession.DeactivationContext.source`).
    public enum Deactivation: Equatable, Sendable { case system, app }

    /// iOS 27 reports every deactivation; only the system's is an interruption. The
    /// app's own `setActive(false)` must not arm a resume.
    public mutating func began(wasPlaying: Bool, by source: Deactivation) -> TransportAction {
        guard source == .system else { return .none }
        resumeWhenEnded = wasPlaying
        return wasPlaying ? .pause : .none
    }

    public mutating func ended(shouldResume: Bool) -> TransportAction {
        defer { resumeWhenEnded = false }
        return resumeWhenEnded && shouldResume ? .resume : .none
    }

    /// The user pressed play, pause, next… during the interruption: their choice wins.
    public mutating func userActed() { resumeWhenEnded = false }
}

/// Why the audio route changed (`AVAudioSession.RouteChangeReason`, the cases that matter).
public enum AudioRouteChangeReason: Equatable, Sendable {
    case newDeviceAvailable, oldDeviceUnavailable, other
}

public enum AudioRoutePolicy {
    /// Like an iPod: unplugging headphones or disconnecting Bluetooth/AirPlay pauses;
    /// a new device (AirPods connected, headphones plugged in) never starts playback.
    public static func action(for reason: AudioRouteChangeReason, isPlaying: Bool) -> TransportAction {
        reason == .oldDeviceUnavailable && isPlaying ? .pause : .none
    }
}

/// What to do with the app's audio session after an interruption ends and the app
/// does not resume. The session is inactive then, and the 3D body's volume keys
/// only see volume changes on an active session.
public enum AudioSessionAfterInterruption: Equatable, Sendable {
    /// Reactivate as it is (ambient mixes with other apps).
    case reactivate
    /// Switch to ambient, then reactivate: a playback session would stop other
    /// apps' audio while this app plays nothing.
    case reactivateAmbient
    /// Leave it: ApplicationMusicPlayer is the source and owns the playback state.
    case leave

    public enum Category: Equatable, Sendable { case ambient, soloAmbient, playback, other }

    public static func decide(category: Category, appOwnsPlayback: Bool) -> AudioSessionAfterInterruption {
        switch category {
        case .ambient: .reactivate
        case .soloAmbient: .reactivateAmbient
        case .playback, .other: appOwnsPlayback ? .reactivateAmbient : .leave
        }
    }
}
