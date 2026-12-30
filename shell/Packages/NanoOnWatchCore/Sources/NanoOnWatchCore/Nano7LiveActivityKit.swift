import Foundation

// 使用者要求的擴充：系統整合（非韌體）. The nano 7 had no Lock Screen or Dynamic Island;
// these are the stopwatch's content state and the rules for the iPhone app's
// Live Activities and AlarmKit timer (docs/NANO7-PHONE-SKIN.md). ActivityKit itself
// stays in the app and the widget extension (SharedPhone); everything here is plain
// data with tests in `Nano7LiveActivityKitTests`.

// MARK: - Stopwatch

/// The stopwatch on the Lock Screen and in the Dynamic Island. Times are dates, so
/// `Text(timerInterval:pauseTime:countsDown:)` counts by itself: the app sends an
/// update only on Start, Stop and Lap.
public struct Nano7StopwatchActivityState: Codable, Hashable, Sendable {
    public var isRunning: Bool
    /// `now − elapsed`: the total counts up from here.
    public var totalFrom: Date
    /// `now − current lap`: the small lap time counts up from here.
    public var lapFrom: Date
    /// Stopped: the moment both times freeze at (`pauseTime`). Nil while running.
    public var frozenAt: Date?
    /// Laps finished so far ("lap %d" of the next one is `lapCount + 1`).
    public var lapCount: Int
    /// The newest finished lap's split.
    public var lastLap: TimeInterval?

    public init(_ w: Nano7Stopwatch, at now: Date) {
        isRunning = w.isRunning
        totalFrom = now.addingTimeInterval(-w.elapsed(at: now))
        lapFrom = now.addingTimeInterval(-w.currentLap(at: now))
        frozenAt = w.isRunning ? nil : now
        let laps = w.laps
        lapCount = laps.count
        lastLap = laps.first?.time
    }

    public func elapsed(at now: Date) -> TimeInterval { max(0, (frozenAt ?? now).timeIntervalSince(totalFrom)) }
    public func currentLap(at now: Date) -> TimeInterval { max(0, (frozenAt ?? now).timeIntervalSince(lapFrom)) }

    /// The upper end of the `timerInterval` range: far enough that it never stops.
    public var openEnd: Date { totalFrom.addingTimeInterval(Nano7LiveActivityPolicy.maximumLifetime * 4) }
}

// MARK: - Lifecycle

public enum Nano7LiveActivityPolicy {
    /// iOS ends a Live Activity after 8 hours.
    public static let maximumLifetime: TimeInterval = 8 * 3600
}

// MARK: - Timer ↔ AlarmKit

extension Nano7TimerDelivery {
    /// The AlarmKit alarm as the app sees it in `alarmUpdates` (Core has no AlarmKit).
    public enum AlarmSnapshot: Equatable, Sendable {
        case countdown, paused, alerting, gone
    }

    /// What the nano timer does when its alarm changed outside the nano screen (the
    /// Lock Screen or Dynamic Island buttons, or the alert's stop).
    public enum Reconcile: Equatable, Sendable { case none, pause, resume, reset }

    public static func reconcile(_ phase: Nano7CountdownTimer.Phase, alarm: AlarmSnapshot) -> Reconcile {
        switch (phase, alarm) {
        case (.running, .paused): .pause
        case (.paused, .countdown): .resume
        case (.running, .gone), (.paused, .gone): .reset
        default: .none
        }
    }
}
