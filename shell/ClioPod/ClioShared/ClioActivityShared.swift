#if os(iOS)
import ActivityKit
import AlarmKit
import AppIntents
#endif
import Foundation

#if os(iOS)
/// Live Activity content for the stopwatch and the timer. The
/// third is a recording (ClioRecordMemoIntent.swift). All follow docs/cliopod/design.html (clock light on the
/// Lock Screen with no bokeh, black Dynamic Island with a light dot, words and
/// filled buttons; no Liquid Glass anywhere in the extension).

nonisolated struct ClioStopwatchAttributes: ActivityAttributes {
    typealias ContentState = ClioStopwatchState
    var title: String
    var lapFormat: String
    /// Name of the clock preset light captured when the activity starts.
    var lightName: String
}

nonisolated struct ClioStopwatchState: Codable, Hashable, Sendable {
    var isRunning: Bool
    var totalFrom: Date
    var lapFrom: Date
    var frozenAt: Date?
    var lapCount: Int
    var lastLap: TimeInterval?

    var openEnd: Date { totalFrom.addingTimeInterval(8 * 3600 * 4) }
    func elapsed(at now: Date) -> TimeInterval { max(0, (frozenAt ?? now).timeIntervalSince(totalFrom)) }
    func currentLap(at now: Date) -> TimeInterval { max(0, (frozenAt ?? now).timeIntervalSince(lapFrom)) }
}

nonisolated struct ClioTimerAttributes: ActivityAttributes {
    typealias ContentState = ClioTimerState
    var title: String
    var label: String
    /// Name of the clock preset light captured when the activity starts.
    var lightName: String
}

nonisolated struct ClioTimerState: Codable, Hashable, Sendable {
    enum Phase: String, Codable, Hashable, Sendable { case running, paused, finished }
    var phase: Phase
    var startDate: Date?
    var endDate: Date?
    /// Seconds left while paused (or at finish).
    var remaining: TimeInterval
    /// Total duration of this timer, for the remaining-proportion ring.
    var total: TimeInterval

    var openEnd: Date { (endDate ?? Date()).addingTimeInterval(8 * 3600 * 4) }

    func remaining(at now: Date) -> TimeInterval {
        switch phase {
        case .running:
            guard let endDate else { return max(0, remaining) }
            return max(0, endDate.timeIntervalSince(now))
        case .paused, .finished:
            return max(0, remaining)
        }
    }

    /// With the app closed nobody tells the card that the time is up: the
    /// system marks it out of date at that moment, and it says so itself.
    func shown(stale: Bool) -> ClioTimerState {
        guard stale, phase == .running else { return self }
        return ClioTimerState(phase: .finished, startDate: nil, endDate: nil, remaining: 0, total: total)
    }
}

/// AlarmKit asks for a type; the alarm carries nothing but its title.
nonisolated struct ClioTimerMetadata: AlarmMetadata {}

nonisolated enum ClioTimerAction: String, Sendable {
    case pause, resume, cancel
    /// The ringing alarm was stopped on the system's own screen.
    case silence
}

/// Pause, Resume and Cancel on the timer's Lock Screen card and expanded
/// Dynamic Island, and the end of its alarm. Runs in the app's process
/// (LiveActivityIntent).
struct ClioTimerActionIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Timer"
    static let isDiscoverable = false

    @Parameter(title: "Action") var action: String
    @Parameter(title: "Timer") var timerID: String

    init() {}

    init(_ action: ClioTimerAction, timerID: String) {
        self.action = action.rawValue
        self.timerID = timerID
    }

    func perform() async throws -> some IntentResult {
        #if !NANO_WIDGET_EXTENSION
        if let a = ClioTimerAction(rawValue: action) {
            await ClioClockModel.shared.handleTimerAction(a, timerID: timerID)
        }
        #endif
        return .result()
    }
}

nonisolated enum ClioStopwatchAction: String, Sendable {
    case lap, stop, start, reset
}

/// Lap and Stop, or Reset and Start, on the stopwatch's Lock Screen card and expanded Dynamic
/// Island. Runs in the app's process (LiveActivityIntent).
struct ClioStopwatchActionIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Stopwatch"
    static let isDiscoverable = false

    @Parameter(title: "Action") var action: String

    init() {}

    init(_ action: ClioStopwatchAction) {
        self.action = action.rawValue
    }

    func perform() async throws -> some IntentResult {
        #if !NANO_WIDGET_EXTENSION
        if let a = ClioStopwatchAction(rawValue: action) {
            await ClioClockModel.shared.handleStopwatchAction(a)
        }
        #endif
        return .result()
    }
}

/// Pauses or resumes the stopwatch from the watch smart-stack small activity.
struct ClioStopwatchToggleIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Stopwatch"
    static let isDiscoverable = false

    init() {}

    func perform() async throws -> some IntentResult {
        #if !NANO_WIDGET_EXTENSION
        await ClioClockModel.shared.toggle()
        #endif
        return .result()
    }
}
#endif

#if !os(iOS)
/// The clock states without Live Activities: the Mac and TV clock read the same types.
nonisolated struct ClioStopwatchState: Codable, Hashable, Sendable {
    var isRunning: Bool
    var totalFrom: Date
    var lapFrom: Date
    var frozenAt: Date?
    var lapCount: Int
    var lastLap: TimeInterval?

    var openEnd: Date { totalFrom.addingTimeInterval(8 * 3600 * 4) }
    func elapsed(at now: Date) -> TimeInterval { max(0, (frozenAt ?? now).timeIntervalSince(totalFrom)) }
    func currentLap(at now: Date) -> TimeInterval { max(0, (frozenAt ?? now).timeIntervalSince(lapFrom)) }
}

nonisolated struct ClioTimerState: Codable, Hashable, Sendable {
    enum Phase: String, Codable, Hashable, Sendable { case running, paused, finished }
    var phase: Phase
    var startDate: Date?
    var endDate: Date?
    var remaining: TimeInterval
    var total: TimeInterval

    var openEnd: Date { (endDate ?? Date()).addingTimeInterval(8 * 3600 * 4) }

    func remaining(at now: Date) -> TimeInterval {
        switch phase {
        case .running:
            guard let endDate else { return max(0, remaining) }
            return max(0, endDate.timeIntervalSince(now))
        case .paused, .finished:
            return max(0, remaining)
        }
    }

    func shown(stale: Bool) -> ClioTimerState {
        guard stale, phase == .running else { return self }
        return ClioTimerState(phase: .finished, startDate: nil, endDate: nil, remaining: 0, total: total)
    }
}

nonisolated enum ClioTimerAction: String, Sendable {
    case pause, resume, cancel
    case silence
}

nonisolated enum ClioStopwatchAction: String, Sendable {
    case lap, stop, start, reset
}
#endif

nonisolated enum ClioTimeFormat {
    /// "M:SS" or "H:MM:SS" — the countdown shown by the timer widget.
    static func clock(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%d:%02d", m, s)
    }

    static func minutesSeconds(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}
