#if PUBLIC_EDITION
import AVFoundation
import CoreMotion
import Foundation
import HealthKit
@preconcurrency import MusicKit
import NanoOnWatchCore
import Observation
import SwiftUI
import UIKit

/// Cover and bitmap type used by the replica. The public shell does not ship ClioPod.
typealias ClioImage = UIImage

extension Image {
    init(clioImage image: ClioImage) { self.init(uiImage: image) }
}

extension ClioImage {
    nonisolated static func clio(cgImage cg: CGImage) -> ClioImage { UIImage(cgImage: cg) }
    nonisolated var clioCGImage: CGImage? { cgImage }
}

nonisolated enum ClioDebug {
    static var isDemo: Bool { false }
    static var radioURL: String? {
        #if DEBUG
        UserDefaults.standard.string(forKey: "clioRadioURL")
        #else
        nil
        #endif
    }
}

extension Error {
    var clioText: String {
        guard (self as NSError).domain == NSURLErrorDomain else { return localizedDescription }
        switch (self as NSError).code {
        case NSURLErrorNotConnectedToInternet, NSURLErrorDataNotAllowed, NSURLErrorInternationalRoamingOff:
            return String(localized: "You're offline. Connect to the internet and try again.")
        default:
            return String(localized: "Couldn't connect. Try again in a moment.")
        }
    }
}

nonisolated enum ClioWidgetKinds {
    static func reloadNowPlaying() {}
}

nonisolated enum ClioCarScreen {
    static var inUse: Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .carAudio }
    }
}

/// Apple Music tokens. The public shell uses MusicKit's automatic developer token.
final class ClioMusicToken: MusicUserTokenProvider, MusicDeveloperTokenProvider, @unchecked Sendable {
    static let shared = ClioMusicToken()
    static func install() { MusicDataRequest.tokenProvider = shared }
    var shippedToken: String? { nil }

    func developerToken(options: MusicTokenRequestOptions) async throws -> String {
        try await DefaultMusicTokenProvider().developerToken(options: options)
    }
}

@MainActor
enum ClioBackendFactory {
    static func device(demo: Bool) -> any MusicAccountBackend {
        #if DEBUG
        if demo { return DemoMusicBackend() }
        #endif
        return DeviceMusicBackend()
    }
}

/// Stopwatch and timer for the replica Clock. Times survive relaunch.
@MainActor
@Observable
final class ClioClockModel {
    static let shared = ClioClockModel()

    private(set) var stopwatchRunning = false
    private(set) var stopwatchStartedAt: Date?
    private(set) var stopwatchAccumulated: TimeInterval = 0
    private(set) var lapStartTotal: TimeInterval = 0
    private(set) var laps: [TimeInterval] = []

    enum TimerPhase: Equatable { case idle, running, paused, finished }
    private(set) var timerPhase: TimerPhase = .idle
    private(set) var timerEnd: Date?
    private(set) var timerRemaining: TimeInterval = 0
    private(set) var timerTotal: TimeInterval = 0
    private(set) var timerLabel = ""
    private(set) var timerStartDate: Date?
    private(set) var timerEnding = Ending()
    /// The replica plays the alert itself.
    private(set) var alarmsOff = true

    struct Ending: Codable, Equatable {
        var sound: String?
        var stopsMusic = false
    }

    @ObservationIgnored var stopMusic: (() -> Void)?
    @ObservationIgnored private var timerTask: Task<Void, Never>?
    private static let key = "anachronano.clock.v1"

    private struct Kept: Codable {
        struct Timer: Codable {
            var start: Date?
            var end: Date?
            var remaining: TimeInterval
            var total: TimeInterval
            var label: String
            var ending: Ending?
        }
        var startedAt: Date?
        var accumulated: TimeInterval = 0
        var lapStartTotal: TimeInterval = 0
        var laps: [TimeInterval] = []
        var timer: Timer?
    }

    private init() { restore() }

    private func keep() {
        var kept = Kept(startedAt: stopwatchStartedAt, accumulated: stopwatchAccumulated,
                        lapStartTotal: lapStartTotal, laps: laps)
        if timerPhase == .running || timerPhase == .paused {
            kept.timer = Kept.Timer(start: timerStartDate, end: timerEnd, remaining: timerRemaining,
                                    total: timerTotal, label: timerLabel, ending: timerEnding)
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
        if let timer = kept.timer, timer.end.map({ $0 > Date() }) ?? true {
            timerStartDate = timer.start
            timerEnd = timer.end
            timerRemaining = timer.remaining
            timerTotal = timer.total
            timerLabel = timer.label
            timerEnding = timer.ending ?? Ending()
            timerPhase = timer.end == nil ? .paused : .running
            if timer.end != nil { armTimerTask() }
        } else if kept.timer?.end != nil {
            timerPhase = .finished
            timerEnding = kept.timer?.ending ?? Ending()
        }
    }

    func elapsed(at now: Date = Date()) -> TimeInterval {
        stopwatchAccumulated + (stopwatchStartedAt.map { max(0, now.timeIntervalSince($0)) } ?? 0)
    }

    func start() {
        guard !stopwatchRunning else { return }
        stopwatchStartedAt = Date()
        stopwatchRunning = true
        keep()
    }

    func stop() {
        guard stopwatchRunning else { return }
        stopwatchAccumulated = elapsed()
        stopwatchStartedAt = nil
        stopwatchRunning = false
        keep()
    }

    func toggle() { stopwatchRunning ? stop() : start() }

    func lap() {
        guard stopwatchRunning else { return }
        let total = elapsed()
        laps.insert(max(0, total - lapStartTotal), at: 0)
        lapStartTotal = total
        keep()
    }

    func reset() {
        stopwatchRunning = false
        stopwatchStartedAt = nil
        stopwatchAccumulated = 0
        lapStartTotal = 0
        laps = []
        keep()
    }

    func adopt(_ stopwatch: PlayerStopwatch) {
        guard !stopwatchRunning, stopwatchAccumulated == 0, laps.isEmpty else { return }
        stopwatchStartedAt = stopwatch.runningSince
        stopwatchRunning = stopwatch.isRunning
        stopwatchAccumulated = stopwatch.banked
        laps = stopwatch.laps.map(\.time)
        lapStartTotal = stopwatch.lapMarks.last ?? 0
        keep()
    }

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
        startTimer(seconds: TimeInterval(min(max(minutes, 1), 1439) * 60), label: label)
    }

    func startTimer(seconds: TimeInterval, label: String = "", ending: Ending = Ending()) {
        dismissFinishedTimer()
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
        armTimerTask()
    }

    func pauseTimer() {
        guard timerPhase == .running else { return }
        timerRemaining = remaining()
        timerEnd = nil
        timerPhase = .paused
        timerTask?.cancel()
        keep()
    }

    func resumeTimer() {
        guard timerPhase == .paused else { return }
        let now = Date()
        timerStartDate = now
        timerEnd = now.addingTimeInterval(timerRemaining)
        timerPhase = .running
        keep()
        armTimerTask()
    }

    func cancelTimer() {
        timerTask?.cancel()
        timerTask = nil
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
        timerPhase = .idle
        timerRemaining = 0
        timerTotal = 0
        timerLabel = ""
        timerEnd = nil
        timerStartDate = nil
        keep()
    }

    func checkAlarms() { alarmsOff = true }

    private func armTimerTask() {
        timerTask?.cancel()
        guard let end = timerEnd else { return }
        timerTask = Task { [weak self] in
            let wait = max(0, end.timeIntervalSinceNow)
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            self?.finishTimer()
        }
    }

    private func finishTimer() {
        guard timerPhase == .running else { return }
        timerPhase = .finished
        timerRemaining = 0
        timerEnd = nil
        if timerEnding.stopsMusic { stopMusic?() }
        keep()
    }
}

@MainActor
protocol ClioWorkoutPeer: AnyObject {
    func startPlainRun() async
    func toggleRunPause()
    func endRun() async
    func walkChanged(startedAt: Date?)
    func endCountedWalk()
}

/// Health workouts the replica Fitness app starts, and the numbers it mirrors.
@MainActor
@Observable
final class ClioFitnessModel: NSObject, HKWorkoutSessionDelegate, HKLiveWorkoutBuilderDelegate {
    enum Access: Equatable { case unknown, denied, ready }
    enum WorkoutKind: String, Sendable { case walk, run }

    private(set) var access: Access = .unknown
    private(set) var stepsToday = 0
    private(set) var distanceTodayKm = 0.0
    private(set) var isWorkingOut = false
    private(set) var isPaused = false
    private(set) var workoutKind: WorkoutKind?
    private(set) var elapsed: TimeInterval = 0
    private(set) var liveKm = 0.0
    private(set) var liveKcal = 0.0
    private(set) var liveHeartRate: Int?
    private(set) var liveSteps = 0
    private(set) var message: String?
    private(set) var isFollowing = false
    @ObservationIgnored weak var peer: (any ClioWorkoutPeer)?

    @ObservationIgnored private let store = HKHealthStore()
    @ObservationIgnored private let pedometer = CMPedometer()
    @ObservationIgnored private var session: HKWorkoutSession?
    @ObservationIgnored private var builder: HKLiveWorkoutBuilder?
    @ObservationIgnored private var timer: Timer?

    var canPause: Bool { !(isFollowing && workoutKind == .walk) }

    struct Followed {
        var kind: WorkoutKind
        var elapsed: TimeInterval
        var km: Double
        var kcal: Double
        var steps: Int
        var heartRate: Int?
        var isPaused = false
    }

    func open() async {
        message = nil
        guard HKHealthStore.isHealthDataAvailable() else {
            access = .denied
            message = String(localized: "Health data isn't available on this iPhone.")
            return
        }
        do {
            let types: Set<HKSampleType> = [
                HKObjectType.workoutType(),
                HKQuantityType(.distanceWalkingRunning),
                HKQuantityType(.activeEnergyBurned),
                HKQuantityType(.stepCount),
            ]
            try await store.requestAuthorization(toShare: types, read: types.union([HKQuantityType(.heartRate)]))
            access = .ready
        } catch {
            access = .denied
            message = error.localizedDescription
        }
        await refresh()
    }

    func refresh() async {
        guard access == .ready, HKHealthStore.isHealthDataAvailable() else { return }
        let start = Calendar.current.startOfDay(for: Date())
        stepsToday = Int(await sum(.stepCount, unit: .count(), from: start))
        distanceTodayKm = await sum(.distanceWalkingRunning, unit: .meterUnit(with: .kilo), from: start)
    }

    func start(_ kind: WorkoutKind) async {
        guard !isWorkingOut else { return }
        message = nil
        if kind == .run, let peer {
            await peer.startPlainRun()
            return
        }
        if access != .ready { await open() }
        guard access == .ready, store.authorizationStatus(for: HKObjectType.workoutType()) != .sharingDenied else {
            message = AppText.healthPermissionMessage()
            return
        }
        do {
            let config = HKWorkoutConfiguration()
            config.activityType = kind == .walk ? .walking : .running
            config.locationType = .outdoor
            let session = try HKWorkoutSession(healthStore: store, configuration: config)
            session.delegate = self
            let builder = session.associatedWorkoutBuilder()
            builder.dataSource = HKLiveWorkoutDataSource(healthStore: store, workoutConfiguration: config)
            builder.delegate = self
            self.session = session
            self.builder = builder
            workoutKind = kind
            isWorkingOut = true
            elapsed = 0
            liveKm = 0
            liveKcal = 0
            liveHeartRate = nil
            liveSteps = 0
            let now = Date()
            session.startActivity(with: now)
            try await builder.beginCollection(at: now)
            if CMPedometer.isStepCountingAvailable() {
                pedometer.startUpdates(from: now) { [weak self] data, _ in
                    guard let data else { return }
                    let steps = data.numberOfSteps.intValue
                    let km = (data.distance?.doubleValue ?? 0) / 1000
                    Task { @MainActor in
                        self?.liveSteps = steps
                        if km > 0 { self?.liveKm = km }
                    }
                }
            }
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, let builder = self.builder else { return }
                    self.elapsed = builder.elapsedTime
                }
            }
            peer?.walkChanged(startedAt: now)
        } catch {
            message = error.localizedDescription
        }
    }

    func togglePause() {
        guard isWorkingOut else { return }
        if isFollowing {
            if workoutKind == .run { peer?.toggleRunPause() }
            return
        }
        guard let session else { return }
        if session.state == .running { session.pause(); isPaused = true }
        else if session.state == .paused { session.resume(); isPaused = false }
    }

    func end() async {
        guard isWorkingOut else { return }
        if isFollowing {
            if workoutKind == .run { await peer?.endRun() } else { peer?.endCountedWalk() }
            return
        }
        session?.end()
    }

    func follow(_ now: Followed?) {
        guard let now else {
            guard isFollowing else { return }
            isFollowing = false
            reset()
            Task { await refresh() }
            return
        }
        guard isFollowing || !isWorkingOut else { return }
        isFollowing = true
        isWorkingOut = true
        workoutKind = now.kind
        isPaused = now.isPaused
        elapsed = now.elapsed
        liveKm = now.km
        liveKcal = now.kcal
        liveSteps = now.steps
        liveHeartRate = now.heartRate
    }

    nonisolated func workoutSession(_ workoutSession: HKWorkoutSession, didChangeTo toState: HKWorkoutSessionState,
                                    from fromState: HKWorkoutSessionState, date: Date) {
        Task { @MainActor in
            if toState == .ended { await self.finishSession() }
        }
    }

    nonisolated func workoutSession(_ workoutSession: HKWorkoutSession, didFailWithError error: Error) {
        Task { @MainActor in self.message = error.localizedDescription }
    }

    nonisolated func workoutBuilder(_ workoutBuilder: HKLiveWorkoutBuilder, didCollectDataOf collectedTypes: Set<HKSampleType>) {
        Task { @MainActor in self.apply(workoutBuilder) }
    }

    nonisolated func workoutBuilderDidCollectEvent(_ workoutBuilder: HKLiveWorkoutBuilder) {}

    private func finishSession() async {
        guard let builder else { reset(); return }
        pedometer.stopUpdates()
        timer?.invalidate()
        timer = nil
        do {
            try await builder.endCollection(at: Date())
            _ = try await builder.finishWorkout()
        } catch {
            message = error.localizedDescription
        }
        reset()
        await refresh()
    }

    private func apply(_ builder: HKLiveWorkoutBuilder) {
        liveKm = builder.statistics(for: HKQuantityType(.distanceWalkingRunning))?
            .sumQuantity()?.doubleValue(for: .meterUnit(with: .kilo)) ?? liveKm
        liveKcal = builder.statistics(for: HKQuantityType(.activeEnergyBurned))?
            .sumQuantity()?.doubleValue(for: .kilocalorie()) ?? liveKcal
        if let bpm = builder.statistics(for: HKQuantityType(.heartRate))?
            .mostRecentQuantity()?.doubleValue(for: HKUnit.count().unitDivided(by: .minute())) {
            liveHeartRate = Int(bpm.rounded())
        }
        if let steps = builder.statistics(for: HKQuantityType(.stepCount))?.sumQuantity()?.doubleValue(for: .count()) {
            liveSteps = Int(steps.rounded())
        }
        elapsed = builder.elapsedTime
    }

    private func reset() {
        if workoutKind == .walk, session != nil { peer?.walkChanged(startedAt: nil) }
        session = nil
        builder = nil
        isWorkingOut = false
        isPaused = false
        workoutKind = nil
        elapsed = 0
        liveKm = 0
        liveKcal = 0
        liveHeartRate = nil
        liveSteps = 0
    }

    private func sum(_ id: HKQuantityTypeIdentifier, unit: HKUnit, from start: Date) async -> Double {
        await withCheckedContinuation { continuation in
            let predicate = HKQuery.predicateForSamples(withStart: start, end: Date())
            let query = HKStatisticsQuery(quantityType: HKQuantityType(id), quantitySamplePredicate: predicate,
                                          options: .cumulativeSum) { _, stats, _ in
                continuation.resume(returning: stats?.sumQuantity()?.doubleValue(for: unit) ?? 0)
            }
            store.execute(query)
        }
    }
}

/// Voice memos recorded on this iPhone. The replica lists and plays them from the store.
@MainActor
@Observable
final class ClioMemos {
    let store: ReceivedMemoStore
    let recorder: MemoRecorder
    var latest: String?

    init(store: ReceivedMemoStore) {
        self.store = store
        recorder = MemoRecorder(store: store)
        store.onReceived = { [weak self] in self?.open() }
    }

    func open() { store.load() }
}
#endif
