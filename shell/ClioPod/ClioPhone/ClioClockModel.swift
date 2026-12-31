#if os(iOS)
import ActivityKit
import AlarmKit
#endif
import Foundation
import NanoOnWatchCore
import Observation
import UserNotifications

/// ClioPod's Clock: a stopwatch and an AlarmKit timer, each with one Live Activity
/// (and nothing else). Every face and every intent uses this one stopwatch and
/// this one timer.
///
/// The system may end the app while a stopwatch or a timer runs on the Lock
/// Screen, and starts it again when a button there is pressed. So every change
/// is written down, and a new process goes on from there.
@MainActor
@Observable
final class ClioClockModel {
    static let shared = ClioClockModel()

    // MARK: Stopwatch
    private(set) var stopwatchRunning = false
    private(set) var stopwatchStartedAt: Date?
    private(set) var stopwatchAccumulated: TimeInterval = 0
    private(set) var lapStartTotal: TimeInterval = 0
    /// Newest first.
    private(set) var laps: [TimeInterval] = []

    // MARK: Timer
    enum TimerPhase: Equatable { case idle, running, paused, finished }
    private(set) var timerPhase: TimerPhase = .idle
    private(set) var timerEnd: Date?
    private(set) var timerRemaining: TimeInterval = 0
    private(set) var timerTotal: TimeInterval = 0
    private(set) var timerLabel: String = ""
    private(set) var timerStartDate: Date?
    private(set) var timerEnding = Ending()
    /// Alarms are turned off for ClioPod: the time still runs, but cannot ring.
    private(set) var alarmsOff = false

    /// How a timer ends: it rings, with a sound of the app's own when `sound`
    /// names a file in Library/Sounds, or it only stops the music.
    struct Ending: Codable, Equatable {
        var sound: String?
        var stopsMusic = false
    }

    /// Set by the runtime: what a timer that stops the music does at its end.
    @ObservationIgnored var stopMusic: (() -> Void)?

    @ObservationIgnored private var alarmID: UUID?
    @ObservationIgnored private var timerTask: Task<Void, Never>?
    @ObservationIgnored private let activity = ClioLiveActivities.shared
    /// False for the screenshot stand-in, which must not outlive its launch.
    @ObservationIgnored private var persists = true
    @ObservationIgnored private var broughtBack = false

    private init() {
        restore()
    }

    // MARK: Across launches

    private struct Kept: Codable {
        struct Timer: Codable {
            var start: Date?
            var end: Date?
            var remaining: TimeInterval
            var total: TimeInterval
            var label: String
            var alarmID: UUID?
            var ending: Ending?
        }

        var startedAt: Date?
        var accumulated: TimeInterval = 0
        var lapStartTotal: TimeInterval = 0
        var laps: [TimeInterval] = []
        var timer: Timer?
    }

    private static let key = "clioClock.v1"

    private func keep() {
        guard persists else { return }
        var kept = Kept(startedAt: stopwatchStartedAt, accumulated: stopwatchAccumulated,
                        lapStartTotal: lapStartTotal, laps: laps)
        if timerPhase == .running || timerPhase == .paused {
            kept.timer = Kept.Timer(start: timerStartDate, end: timerEnd, remaining: timerRemaining,
                                    total: timerTotal, label: timerLabel, alarmID: alarmID,
                                    ending: timerEnding)
        }
        UserDefaults.standard.set(try? JSONEncoder().encode(kept), forKey: Self.key)
    }

    private func restore() {
        let kept = UserDefaults.standard.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode(Kept.self, from: $0) } ?? Kept()
        stopwatchStartedAt = kept.startedAt
        stopwatchRunning = kept.startedAt != nil
        stopwatchAccumulated = kept.accumulated
        lapStartTotal = kept.lapStartTotal
        laps = kept.laps
        // A timer that ended while the app was gone has rung by itself.
        if let timer = kept.timer, timer.end.map({ $0 > Date() }) ?? true {
            timerStartDate = timer.start
            timerEnd = timer.end
            timerRemaining = timer.remaining
            timerTotal = timer.total
            timerLabel = timer.label
            alarmID = timer.alarmID
            timerEnding = timer.ending ?? Ending()
            timerPhase = timer.end == nil ? .paused : .running
            if timer.end != nil { armTimerTask() }
        }
        // Cards on the Lock Screen that nothing stands behind any more.
        Task { [self] in
            if !stopwatchRunning, stopwatchAccumulated == 0 { activity.endStopwatch() }
            if timerPhase == .idle { activity.endTimer() }
        }
    }

    /// An update of the app takes its Live Activities away. They come back with
    /// the first launch after it, and can only start while the app is in front.
    func bringBackCards() {
        guard !broughtBack else { return }
        broughtBack = true
        if stopwatchRunning { activity.updateStopwatch(self) }
        if timerPhase == .running || timerPhase == .paused { activity.updateTimer(self) }
    }

    // MARK: Stopwatch API

    func elapsed(at now: Date = Date()) -> TimeInterval {
        stopwatchAccumulated + (stopwatchStartedAt.map { max(0, now.timeIntervalSince($0)) } ?? 0)
    }

    func currentLap(at now: Date = Date()) -> TimeInterval {
        max(0, elapsed(at: now) - lapStartTotal)
    }

    func start() {
        guard !stopwatchRunning else { return }
        stopwatchStartedAt = Date()
        stopwatchRunning = true
        keep()
        activity.updateStopwatch(self)
    }

    func stop() {
        guard stopwatchRunning else { return }
        stopwatchAccumulated = elapsed()
        stopwatchStartedAt = nil
        stopwatchRunning = false
        keep()
        activity.updateStopwatch(self)
    }

    func toggle() { stopwatchRunning ? stop() : start() }

    func lap() {
        guard stopwatchRunning else { return }
        let now = Date()
        let total = elapsed(at: now)
        let split = max(0, total - lapStartTotal)
        laps.insert(split, at: 0)
        lapStartTotal = total
        keep()
        activity.updateStopwatch(self)
    }

    func handleStopwatchAction(_ action: ClioStopwatchAction) {
        switch action {
        case .lap: lap()
        case .stop: stop()
        case .start: start()
        case .reset: if !stopwatchRunning { reset() }
        }
    }

    func reset() {
        stopwatchRunning = false
        stopwatchStartedAt = nil
        stopwatchAccumulated = 0
        lapStartTotal = 0
        laps = []
        keep()
        activity.endStopwatch()
    }

    var stopwatchState: ClioStopwatchState {
        let now = Date()
        let total = elapsed(at: now)
        let lap = max(0, total - lapStartTotal)
        return ClioStopwatchState(isRunning: stopwatchRunning,
                                  totalFrom: now.addingTimeInterval(-total),
                                  lapFrom: now.addingTimeInterval(-lap),
                                  frozenAt: stopwatchRunning ? nil : now,
                                  lapCount: laps.count,
                                  lastLap: laps.first)
    }

    /// Takes over a stopwatch that was kept elsewhere; one already in use stays.
    func adopt(_ stopwatch: PlayerStopwatch) {
        guard !stopwatchRunning, stopwatchAccumulated == 0, laps.isEmpty else { return }
        stopwatchStartedAt = stopwatch.runningSince
        stopwatchRunning = stopwatch.isRunning
        stopwatchAccumulated = stopwatch.banked
        laps = stopwatch.laps.map(\.time)
        lapStartTotal = stopwatch.lapMarks.last ?? 0
        keep()
    }

    // MARK: Timer API

    func remaining(at now: Date = Date()) -> TimeInterval {
        switch timerPhase {
        case .running:
            guard let timerEnd else { return 0 }
            return max(0, timerEnd.timeIntervalSince(now))
        case .paused, .finished:
            return max(0, timerRemaining)
        case .idle:
            return 0
        }
    }

    func startTimer(minutes: Int, label: String = "") {
        let clamped = min(max(minutes, 1), 1439)
        startTimer(seconds: TimeInterval(clamped * 60), label: label)
    }

    func startTimer(seconds: TimeInterval, label: String = "", ending: Ending = Ending()) {
        dismissFinishedTimer()
        cancelAlarm()
        timerEnding = ending
        let total = max(1, seconds)
        let now = Date()
        timerTotal = total
        timerLabel = label
        timerRemaining = total
        timerStartDate = now
        timerEnd = now.addingTimeInterval(total)
        timerPhase = .running
        keep()
        activity.updateTimer(self)
        scheduleAlarm()
        armTimerTask()
    }

    func pauseTimer() {
        guard timerPhase == .running else { return }
        timerRemaining = remaining()
        timerEnd = nil
        timerPhase = .paused
        timerTask?.cancel()
        cancelAlarm()
        keep()
        activity.updateTimer(self)
    }

    func resumeTimer() {
        guard timerPhase == .paused else { return }
        let now = Date()
        timerStartDate = now
        timerEnd = now.addingTimeInterval(timerRemaining)
        timerPhase = .running
        keep()
        activity.updateTimer(self)
        scheduleAlarm()
        armTimerTask()
    }

    func cancelTimer() {
        timerTask?.cancel()
        timerTask = nil
        cancelAlarm()
        activity.endTimer()
        timerPhase = .idle
        timerEnd = nil
        timerRemaining = 0
        timerTotal = 0
        timerLabel = ""
        timerStartDate = nil
        keep()
    }

    func dismissFinishedTimer() {
        guard timerPhase == .finished else { return }
        #if os(iOS)
        if let alarmID { try? AlarmManager.shared.stop(id: alarmID) }
        #endif
        alarmID = nil
        timerPhase = .idle
        timerRemaining = 0
        timerTotal = 0
        timerLabel = ""
        timerEnd = nil
        timerStartDate = nil
    }

    func handleTimerAction(_ action: ClioTimerAction, timerID: String) {
        switch action {
        case .pause: pauseTimer()
        case .resume: resumeTimer()
        case .cancel: cancelTimer()
        case .silence:
            // An older timer's alarm says nothing about the one that runs now.
            guard alarmID?.uuidString == timerID else { return }
            if timerPhase == .running { finishTimer() }
            dismissFinishedTimer()
        }
    }

    var timerState: ClioTimerState {
        let now = Date()
        switch timerPhase {
        case .running:
            return ClioTimerState(phase: .running, startDate: timerStartDate, endDate: timerEnd, remaining: remaining(at: now), total: timerTotal)
        case .paused:
            return ClioTimerState(phase: .paused, startDate: nil, endDate: nil, remaining: timerRemaining, total: timerTotal)
        case .finished:
            return ClioTimerState(phase: .finished, startDate: nil, endDate: nil, remaining: 0, total: timerTotal)
        case .idle:
            return ClioTimerState(phase: .paused, startDate: nil, endDate: nil, remaining: 0, total: 0)
        }
    }

    private func armTimerTask() {
        timerTask?.cancel()
        let end = timerEnd ?? Date()
        timerTask = Task { [weak self] in
            let wait = max(0.05, end.timeIntervalSinceNow)
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled, let self else { return }
            guard self.timerPhase == .running, let timerEnd = self.timerEnd,
                  timerEnd.timeIntervalSinceNow <= 0.5 else { return }
            self.finishTimer()
        }
    }

    private func finishTimer() {
        timerPhase = .finished
        timerRemaining = 0
        timerEnd = nil
        keep()
        activity.endTimer()
        if timerEnding.stopsMusic {
            stopMusic?()
            dismissFinishedTimer()
            return
        }
        #if !os(tvOS)
        let content = UNMutableNotificationContent()
        content.title = String(localized: "Timer Done")
        content.sound = .default
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "cliopod.timer.\(UUID().uuidString)", content: content, trigger: nil))
        #endif
    }

    // MARK: AlarmKit

    /// The alarm only rings when the time is up. The time left is on this app's
    /// own Live Activity, so the alarm has no countdown: AlarmKit would want a
    /// second card for it, and may drop an alarm whose card it cannot draw.
    private func scheduleAlarm() {
        #if os(iOS)
        guard let end = timerEnd, !timerEnding.stopsMusic else { return }
        let sound: AlertConfiguration.AlertSound = timerEnding.sound.map { .named($0) } ?? .default
        if #available(iOS 26.1, *) {
            Task { [weak self] in
                let manager = AlarmManager.shared
                var state = manager.authorizationState
                if state == .notDetermined {
                    state = (try? await manager.requestAuthorization()) ?? .denied
                }
                self?.alarmsOff = state == .denied
                guard state == .authorized else { return }
                let id = UUID()
                let config = AlarmManager.AlarmConfiguration<ClioTimerMetadata>.alarm(
                    schedule: .fixed(max(end, Date().addingTimeInterval(1))),
                    attributes: Self.alarmAttributes(),
                    stopIntent: ClioTimerActionIntent(.silence, timerID: id.uuidString), sound: sound)
                if let alarm = try? await manager.schedule(id: id, configuration: config) {
                    await MainActor.run {
                        guard let self, self.timerPhase == .running, self.timerEnd == end else {
                            try? AlarmManager.shared.cancel(id: id)
                            return
                        }
                        self.alarmID = alarm.id
                        self.keep()
                    }
                }
            }
        }
        #endif
    }

    func checkAlarms() {
        #if os(iOS)
        alarmsOff = AlarmManager.shared.authorizationState == .denied
        #else
        alarmsOff = true
        #endif
    }

    private func cancelAlarm() {
        #if os(iOS)
        if let alarmID { try? AlarmManager.shared.cancel(id: alarmID) }
        #endif
        alarmID = nil
    }

    #if os(iOS)
    @available(iOS 26.1, *)
    private static func alarmAttributes() -> AlarmAttributes<ClioTimerMetadata> {
        let alert = AlarmPresentation.Alert(title: LocalizedStringResource(stringLiteral: String(localized: "Timer Done")))
        return AlarmAttributes(presentation: AlarmPresentation(alert: alert),
                               tintColor: .init(red: 0.24, green: 0.56, blue: 0.87))
    }
    #endif

    #if DEBUG
    /// Screenshot stand-in: the stopwatch at 02:14.37 with three laps, and a
    /// running six-minute-forty timer. Only when `-clioClockDemo YES`.
    func loadDemo() {
        persists = false
        stopwatchAccumulated = 0
        stopwatchStartedAt = Date().addingTimeInterval(-134.37)
        stopwatchRunning = true
        lapStartTotal = 134.37 - 41.08
        laps = [41.08, 46.90, 46.39]
        updateAllActivities()
        startTimer(seconds: 400, label: String(localized: "Pasta"))
    }

    private func updateAllActivities() {
        ClioLiveActivities.shared.updateStopwatch(self)
    }
    #endif

    // MARK: Formatting

    nonisolated static func format(_ t: TimeInterval, hundredths: Bool = true) -> String {
        let total = max(0, t)
        let h = Int(total) / 3600
        let m = (Int(total) % 3600) / 60
        let s = Int(total) % 60
        if hundredths {
            let cs = Int((total - floor(total)) * 100)
            if h > 0 { return String(format: "%d:%02d:%02d.%02d", h, m, s, cs) }
            return String(format: "%02d:%02d.%02d", m, s, cs)
        }
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%02d:%02d", m, s)
    }
}

/// Starts, updates and ends the ClioPod Live Activities.
#if os(iOS)
@MainActor
final class ClioLiveActivities {
    static let shared = ClioLiveActivities()
    private init() {}

    private var enabled: Bool { ActivityAuthorizationInfo().areActivitiesEnabled }

    private func detach<A: ActivityAttributes>(_ a: Activity<A>, _ op: @escaping @Sendable (Activity<A>) async -> Void)
        where A: SendableMetatype {
        nonisolated(unsafe) let a = a
        Task.detached { await op(a) }
    }

    private func endAll<A: ActivityAttributes>(_ type: A.Type) where A: SendableMetatype, A.ContentState: SendableMetatype {
        for a in Activity<A>.activities {
            detach(a) { await $0.end(nil, dismissalPolicy: .immediate) }
        }
    }

    func updateStopwatch(_ model: ClioClockModel) {
        let state = model.stopwatchState
        let existing = Activity<ClioStopwatchAttributes>.activities.first
        if let existing {
            let content = ActivityContent(state: state, staleDate: nil)
            detach(existing) { await $0.update(content) }
        } else if model.stopwatchRunning && enabled {
            let attrs = ClioStopwatchAttributes(title: String(localized: "Stopwatch"),
                                                lapFormat: String(localized: "Lap %lld"),
                                                lightName: ClioClockLight.clockPreset(for: Date()).rawValue)
            _ = try? Activity.request(attributes: attrs, content: ActivityContent(state: state, staleDate: nil))
        }
    }

    func endStopwatch() {
        endAll(ClioStopwatchAttributes.self)
    }

    func updateTimer(_ model: ClioClockModel) {
        let state = model.timerState
        // Out of date once the time is up: see `ClioTimerState.shown(stale:)`.
        let content = ActivityContent(state: state, staleDate: state.phase == .running ? state.endDate : nil)
        let existing = Activity<ClioTimerAttributes>.activities.first
        if let existing {
            detach(existing) { await $0.update(content) }
        } else if model.timerPhase == .running || model.timerPhase == .paused {
            guard enabled else { return }
            let attrs = ClioTimerAttributes(title: String(localized: "Timer"),
                                            label: model.timerLabel,
                                            lightName: ClioClockLight.clockPreset(for: Date()).rawValue)
            _ = try? Activity.request(attributes: attrs, content: content)
        }
    }

    /// The card stands while a memo is recorded, wherever it was started.
    func updateMemo(_ recorder: MemoRecorder) {
        guard recorder.phase != .idle else { return endAll(ClioMemoAttributes.self) }
        let state = ClioMemoState(from: Date().addingTimeInterval(-recorder.elapsed),
                                  pausedAt: recorder.phase == .paused ? recorder.elapsed : nil)
        let content = ActivityContent(state: state, staleDate: nil)
        if let existing = Activity<ClioMemoAttributes>.activities.first {
            detach(existing) { await $0.update(content) }
        } else if enabled {
            _ = try? Activity.request(attributes: ClioMemoAttributes(title: String(localized: "recording")), content: content)
        }
    }

    func endTimer() {
        endAll(ClioTimerAttributes.self)
    }
}

#else
/// Live Activities exist on iOS only. On the Mac and Apple TV the timer and
/// stopwatch keep running without a Lock Screen card.
@MainActor
final class ClioLiveActivities {
    static let shared = ClioLiveActivities()
    private init() {}
    func updateStopwatch(_ model: ClioClockModel) {}
    func endStopwatch() {}
    func updateTimer(_ model: ClioClockModel) {}
    func endTimer() {}
}
#endif
