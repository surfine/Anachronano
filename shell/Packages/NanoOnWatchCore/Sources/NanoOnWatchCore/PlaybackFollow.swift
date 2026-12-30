import Foundation

/// Which player's content Now Playing shows while ClioPod's iPhone app follows the
/// system Music player (補充 1「播放中跟隨系統音樂」).
public enum PlaybackFollowSource: String, Sendable, Equatable, CaseIterable {
    case none
    case system
    case imported
    case radio
    case podcast
    case video

    /// Sources ClioPod plays itself (AirDrop/Files imports, Radio, Podcasts, Videos).
    public var isOwnPlayer: Bool {
        switch self {
        case .imported, .radio, .podcast, .video: true
        case .none, .system: false
        }
    }
}

/// What the app must do to the other player when ownership changes.
public enum PlaybackFollowAction: Equatable, Sendable {
    /// Pause the system Music player.
    case pauseSystem
    /// Stop/pause one of ClioPod's own players.
    case stopOwn(PlaybackFollowSource)
}

/// Inputs the policy reacts to. System events come from observable system-player
/// state or notifications; own events come from ClioPod's own player callbacks.
public enum PlaybackFollowEvent: Equatable, Sendable {
    /// The system player's current item/playing state was read or changed.
    case system(hasItem: Bool, isPlaying: Bool)
    /// ClioPod started (or resumed) one of its own sources.
    case ownStarted(PlaybackFollowSource)
    /// ClioPod paused one of its own sources (the item is still loaded).
    case ownPaused(PlaybackFollowSource)
    /// One of ClioPod's own sources finished or stopped.
    case ownStopped(PlaybackFollowSource)
}

public struct PlaybackFollowState: Equatable, Sendable {
    /// The last-started source, as Now Playing should show it.
    public var displayed: PlaybackFollowSource
    public var systemHasItem: Bool
    public var systemPlaying: Bool
    public var ownSource: PlaybackFollowSource?
    public var ownPlaying: Bool

    public init(displayed: PlaybackFollowSource = .none,
                systemHasItem: Bool = false,
                systemPlaying: Bool = false,
                ownSource: PlaybackFollowSource? = nil,
                ownPlaying: Bool = false) {
        self.displayed = displayed
        self.systemHasItem = systemHasItem
        self.systemPlaying = systemPlaying
        self.ownSource = ownSource
        self.ownPlaying = ownPlaying
    }
}

/// Pure ownership rules for the iPhone Now Playing screen:
///
/// 1. Launch / foreground: show the system track whenever the system player has a
///    current item (playing or paused).
/// 2. Starting an own source pauses the system player and shows the own source.
/// 3. Starting system music stops any own source and shows the system player. This
///    also applies when the system player starts outside ClioPod (Music app or
///    Control Center) while an own source is playing or paused.
/// 4. Pausing an own source keeps it displayed while the system player is paused.
/// 5. When an own source stops, fall back to the system player only if it is still
///    playing; otherwise show nothing (or another own source still active).
/// 6. System state changes that only reflect our own pause do not steal the display.
public struct PlaybackFollowPolicy: Equatable, Sendable {
    public private(set) var state: PlaybackFollowState

    public init(state: PlaybackFollowState = PlaybackFollowState()) {
        self.state = state
    }

    @discardableResult
    public mutating func handle(_ event: PlaybackFollowEvent) -> [PlaybackFollowAction] {
        switch event {
        case let .system(hasItem, isPlaying):
            let wasPlaying = state.systemPlaying
            state.systemHasItem = hasItem
            state.systemPlaying = hasItem && isPlaying
            if state.systemPlaying && !wasPlaying {
                var actions: [PlaybackFollowAction] = []
                if let own = state.ownSource {
                    actions.append(.stopOwn(own))
                    state.ownSource = nil
                    state.ownPlaying = false
                }
                state.displayed = .system
                return actions
            }
            if !hasItem {
                if state.displayed == .system {
                    if let own = state.ownSource, state.ownPlaying {
                        state.displayed = own
                    } else {
                        state.displayed = .none
                    }
                }
                return []
            }
            if state.displayed == .none {
                state.displayed = .system
            }
            return []

        case let .ownStarted(source):
            guard source.isOwnPlayer else { return [] }
            var actions: [PlaybackFollowAction] = []
            if state.systemPlaying {
                actions.append(.pauseSystem)
                state.systemPlaying = false
            }
            if let previous = state.ownSource, previous != source {
                actions.append(.stopOwn(previous))
            }
            state.ownSource = source
            state.ownPlaying = true
            state.displayed = source
            return actions

        case let .ownPaused(source):
            guard state.ownSource == source else { return [] }
            state.ownPlaying = false
            state.displayed = state.systemPlaying ? .system : source
            return []

        case let .ownStopped(source):
            if state.ownSource == source {
                state.ownSource = nil
                state.ownPlaying = false
            }
            if state.displayed == source {
                if state.systemPlaying {
                    state.displayed = .system
                } else if let own = state.ownSource {
                    state.displayed = own
                } else {
                    state.displayed = .none
                }
            }
            return []
        }
    }
}
