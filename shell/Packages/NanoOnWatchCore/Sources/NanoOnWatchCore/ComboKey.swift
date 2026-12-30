import Foundation

/// One observed change of system output volume (補充 2「組合鍵」).
public struct ComboKeyVolumeChange: Equatable, Sendable {
    public let from: Double
    public let to: Double

    public init(from: Double, to: Double) {
        self.from = from
        self.to = to
    }
}

/// The action chosen from one second of volume key presses. The table is the
/// user's original shortcut, unchanged.
public enum ComboKeyAction: String, Sendable, Equatable, CaseIterable {
    case toggleNoiseControl
    case nextTrack
    case previousTrack
    case forward30
    case backward15
    case unknown
}

/// Noise control mode remembered separately for each headphone.
public enum ComboKeyNoiseMode: String, Codable, Sendable, Equatable, CaseIterable {
    case noiseCancellation
    case transparency

    public var toggled: ComboKeyNoiseMode {
        switch self {
        case .noiseCancellation: .transparency
        case .transparency: .noiseCancellation
        }
    }

    /// The value returned to Shortcuts as `targetMode`.
    public var shortcutValue: String {
        switch self {
        case .noiseCancellation: "降噪"
        case .transparency: "通透"
        }
    }
}

/// The playback effect that belongs to an action. The app executes it on the
/// source Now Playing shows (補充 1: system Music or ClioPod's own player).
public enum ComboKeyPlaybackEffect: Equatable, Sendable {
    case nextTrack
    case previousTrack
    case forward(TimeInterval)
    case backward(TimeInterval)
    case pause
    case resume
}

/// Pure per-headphone mode memory. A headphone starts in Noise Cancellation,
/// matching the original shortcut's default when its state file did not exist.
public struct ComboKeyModeState: Equatable, Sendable {
    private var modes: [String: ComboKeyNoiseMode]

    public init(modes: [String: ComboKeyNoiseMode] = [:]) {
        self.modes = modes
    }

    public func currentMode(for headphoneID: String) -> ComboKeyNoiseMode {
        modes[headphoneID] ?? .noiseCancellation
    }

    public func storedMode(for headphoneID: String) -> ComboKeyNoiseMode? {
        modes[headphoneID]
    }

    public mutating func set(_ mode: ComboKeyNoiseMode, for headphoneID: String) {
        modes[headphoneID] = mode
    }

    /// Toggles one headphone's mode and returns the target mode.
    @discardableResult
    public mutating func toggle(for headphoneID: String) -> ComboKeyNoiseMode {
        let target = currentMode(for: headphoneID).toggled
        modes[headphoneID] = target
        return target
    }
}

/// Classifies the press table from either an event stream or start/end volumes.
///
/// The original shortcut computed `D = initialVolume - volumeAfterOneSecond`.
/// When the initial volume is 1 or 0 the shortcut first pushes it to 0.9 or 0.1,
/// which is where the ±0.0375 and ±0.1625 differences come from.
public enum ComboKeyClassifier {
    /// One volume key press changes output volume by 1/16.
    public static let volumeStep: Double = 0.0625
    /// The shortcut pushes a 0 or 1 starting volume away by this much.
    public static let endpointPush: Double = 0.1
    private static let epsilon: Double = 0.005

    public static func action(events: [ComboKeyVolumeChange]) -> ComboKeyAction {
        var up = 0
        var down = 0
        for event in events {
            guard event.from.isFinite, event.to.isFinite,
                  (0...1).contains(event.from), (0...1).contains(event.to) else { return .unknown }
            let delta = event.to - event.from
            if abs(delta) < 1e-6 { continue }
            // KVO reports one change per press. If a coalesced change arrives,
            // its magnitude still counts whole 1/16 steps (a clamped endpoint
            // step such as 0.0375 counts as one press).
            let steps = max(1, Int((abs(delta) / volumeStep).rounded()))
            if steps > 2 { return .unknown }
            if delta > 0 { up += steps } else { down += steps }
            if up > 2 || down > 2 { return .unknown }
        }
        if up == 0 && down == 0 { return .toggleNoiseControl }
        if up == 0 && down == 1 { return .nextTrack }
        if up == 1 && down == 0 { return .previousTrack }
        if up == 0 && down == 2 { return .forward30 }
        if up == 2 && down == 0 { return .backward15 }
        return .unknown
    }

    public static func action(startVolume: Double, endVolume: Double) -> ComboKeyAction {
        guard startVolume.isFinite, endVolume.isFinite,
              (0...1).contains(startVolume), (0...1).contains(endVolume) else { return .unknown }
        let difference = startVolume - endVolume
        let atMax = abs(startVolume - 1) <= epsilon
        let atMin = abs(startVolume) <= epsilon
        func near(_ target: Double) -> Bool { abs(difference - target) <= epsilon }

        // No press (normal start, or a pushed endpoint start).
        if near(0) && !atMax && !atMin { return .toggleNoiseControl }
        if atMax && near(0.1) { return .toggleNoiseControl }
        if atMin && near(-0.1) { return .toggleNoiseControl }

        // Two presses at a clamped endpoint (the pushed 0.1/0.9 range clamps at 0/1).
        if atMax && near(0) { return .backward15 }
        if atMin && near(0) { return .forward30 }

        // Two presses away from the clamped side.
        if near(0.125) { return .forward30 }
        if near(-0.125) { return .backward15 }
        if atMax && near(0.225) { return .forward30 }
        if atMin && near(-0.225) { return .backward15 }

        // Volume up once → previous track (including the ±0.0375/±0.1625 endpoint values).
        if near(-0.0625) { return .previousTrack }
        if atMax && near(0.0375) { return .previousTrack }
        if atMin && near(-0.1625) { return .previousTrack }

        // Volume down once → next track.
        if near(0.0625) { return .nextTrack }
        if atMax && near(0.1625) { return .nextTrack }
        if atMin && near(-0.0375) { return .nextTrack }

        return .unknown
    }
}

/// Everything the App Intent returns after one second.
public struct ComboKeyOutcome: Equatable, Sendable {
    public let action: ComboKeyAction
    public let headphoneSlot: Int
    public let targetMode: ComboKeyNoiseMode?
    public let playback: ComboKeyPlaybackEffect?

    public init(action: ComboKeyAction, headphoneSlot: Int, targetMode: ComboKeyNoiseMode?, playback: ComboKeyPlaybackEffect?) {
        self.action = action
        self.headphoneSlot = headphoneSlot
        self.targetMode = targetMode
        self.playback = playback
    }

    /// Shortcuts value: 降噪, 通透, or empty.
    public var targetModeValue: String { targetMode?.shortcutValue ?? "" }
}

public enum ComboKeyResolver {
    /// Combines classification, per-headphone mode memory and the playback
    /// effect the app must run. An empty event list means KVO returned no
    /// events, so the start/end difference fallback is used (exactly the
    /// original shortcut's method).
    public static func resolve(initialVolume: Double,
                               events: [ComboKeyVolumeChange],
                               endVolume: Double,
                               headphoneID: String?,
                               headphoneSlot: Int,
                               modes: inout ComboKeyModeState) -> ComboKeyOutcome {
        let action = events.isEmpty
            ? ComboKeyClassifier.action(startVolume: initialVolume, endVolume: endVolume)
            : ComboKeyClassifier.action(events: events)
        let hasHeadphone = (1...3).contains(headphoneSlot) && headphoneID != nil
        let slot = hasHeadphone ? headphoneSlot : 0

        switch action {
        case .unknown:
            return ComboKeyOutcome(action: .unknown, headphoneSlot: slot, targetMode: nil, playback: nil)
        case .toggleNoiseControl:
            guard hasHeadphone, let headphoneID else {
                return ComboKeyOutcome(action: action, headphoneSlot: 0, targetMode: nil, playback: nil)
            }
            let target = modes.toggle(for: headphoneID)
            let effect: ComboKeyPlaybackEffect = target == .transparency ? .pause : .resume
            return ComboKeyOutcome(action: action, headphoneSlot: slot, targetMode: target, playback: effect)
        case .nextTrack:
            return ComboKeyOutcome(action: action, headphoneSlot: slot, targetMode: nil, playback: .nextTrack)
        case .previousTrack:
            return ComboKeyOutcome(action: action, headphoneSlot: slot, targetMode: nil, playback: .previousTrack)
        case .forward30:
            return ComboKeyOutcome(action: action, headphoneSlot: slot, targetMode: nil, playback: .forward(30))
        case .backward15:
            return ComboKeyOutcome(action: action, headphoneSlot: slot, targetMode: nil, playback: .backward(15))
        }
    }
}
