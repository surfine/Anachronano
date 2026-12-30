import CoreMotion
import Foundation
import HealthKit
import NanoOnWatchCore
import Observation
import os
#if os(watchOS)
import WatchKit
#else
import UIKit
#endif

/// Runs the nano's walks and runs as real Apple Watch workouts: an
/// `HKWorkoutSession` with an `HKLiveWorkoutBuilder` for time, distance, active
/// energy and heart rate, and `CMPedometer` for the live step count. The finished
/// workout is saved to HealthKit with the nano mode and goal in its metadata, and the
/// summary and history read it back from there.
///
/// There is no simulated workout in Release: if HealthKit is unavailable or the
/// session cannot start, the app says so and stays on the Fitness menu.
@MainActor
@Observable
final class WorkoutCoordinator: NSObject, HKWorkoutSessionDelegate, HKLiveWorkoutBuilderDelegate {
    nonisolated static let log = HealthService.log

    @ObservationIgnored private var health: HKHealthStore { healthService.health }
    @ObservationIgnored private let healthService: HealthService
    @ObservationIgnored private let pedometer = CMPedometer()
    @ObservationIgnored private var session: HKWorkoutSession?
    @ObservationIgnored private var builder: HKLiveWorkoutBuilder?
    @ObservationIgnored private var store: PlayerOSStore?
    @ObservationIgnored private var elapsedTimer: Timer?
    @ObservationIgnored private var ending = false
    private(set) var isRunning = false
    private(set) var isPaused = false
    private var pausedSteps = 0
    private var lastSteps = 0

    func togglePause() {
        guard let session, !ending else { return }
        if session.state == .running { session.pause() }
        else if session.state == .paused { session.resume() }
    }

    func pause() { if session?.state == .running { session?.pause() } }
    func resume() { if session?.state == .paused { session?.resume() } }

    /// Segments marked with the Action Button (12-20 H12), counted from 1.
    private(set) var segments = 0
    @ObservationIgnored private var segmentStart: Date?

    /// Closes the segment since the last mark (or the start) as a segment event
    /// in the workout that goes to Health.
    func markSegment(at date: Date = Date()) {
        guard let builder, isRunning, !ending else { return }
        let start = segmentStart ?? builder.startDate ?? date
        guard date > start else { return }
        let event = HKWorkoutEvent(type: .segment, dateInterval: DateInterval(start: start, end: date), metadata: nil)
        segmentStart = date
        segments += 1
        builder.addWorkoutEvents([event]) { _, error in
            if let error { Self.log.error("segment: \(error.localizedDescription, privacy: .public)") }
        }
    }

    init(healthService: HealthService) {
        self.healthService = healthService
    }

    func start(mode: WorkoutMode, goal: WorkoutGoal? = nil, store: PlayerOSStore) {
        guard !isRunning else { return }
        self.store = store
        let zh = store.settings.language == .zhTW
        #if DEBUG
        // Screenshot launches without HealthKit show the running page with no data.
        if !HealthService.shouldRun {
            store.fitness.startWorkout(mode: mode, goal: goal)
            return
        }
        #endif
        guard HKHealthStore.isHealthDataAvailable() else {
            store.showInformationalOverlay(title: String(localized: "Fitness Unavailable"),
                                           message: String(localized: "Health data isn't available on this watch."))
            return
        }
        Task {
            guard await healthService.requestAuthorization() else {
                store.showInformationalOverlay(title: String(localized: "Health Access Needed"),
                                               message: AppText.healthPermissionMessage())
                return
            }
            do {
                try beginSession(mode: mode, goal: goal)
            } catch {
                Self.log.error("workout session failed: \(error.localizedDescription, privacy: .public)")
                store.fitness.cancelWorkout()
                store.showInformationalOverlay(title: String(localized: "Can't Start Workout"),
                                               message: error.localizedDescription)
            }
        }
    }

    func end(store: PlayerOSStore) {
        guard isRunning, let session else {
            store.fitness.cancelWorkout()
            return
        }
        ending = true
        session.end()
    }

    private func beginSession(mode: WorkoutMode, goal: WorkoutGoal?) throws {
        guard let store else { return }
        let config = HKWorkoutConfiguration()
        config.activityType = mode == .walk ? .walking : .running
        config.locationType = .outdoor
        let session = try HKWorkoutSession(healthStore: health, configuration: config)
        session.delegate = self
        let builder = session.associatedWorkoutBuilder()
        let source = HKLiveWorkoutDataSource(healthStore: health, workoutConfiguration: config)
        builder.dataSource = source
        builder.delegate = self
        self.session = session
        self.builder = builder
        store.fitness.startWorkout(mode: mode, goal: goal)
        let now = Date()
        session.startActivity(with: now)
        builder.beginCollection(withStart: now) { ok, error in
            if let error { Self.log.error("beginCollection: \(error.localizedDescription, privacy: .public)") }
            Self.log.info("workout collecting=\(ok, privacy: .public)")
        }
        isRunning = true
        ending = false
        Self.log.info("workout started: \(mode.rawValue, privacy: .public) goal=\(goal?.metadataValue ?? "none", privacy: .public)")

        if CMPedometer.isStepCountingAvailable() {
            pedometer.startUpdates(from: now) { @Sendable [weak self] data, _ in
                guard let steps = data?.numberOfSteps.intValue else { return }
                Task { @MainActor in self?.apply(steps: steps) }
            }
        }
        // The builder's elapsed time between data deliveries (once a second).
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let builder = self.builder else { return }
                self.apply(elapsed: builder.elapsedTime)
            }
        }
    }

    private func apply(steps: Int) {
        defer { lastSteps = steps }
        if isPaused {
            pausedSteps += max(0, steps - lastSteps)
            return
        }
        report(store?.fitness.updateLive(steps: max(0, steps - pausedSteps)) ?? false)
    }

    private func apply(elapsed: TimeInterval) {
        report(store?.fitness.updateLive(elapsed: elapsed) ?? false)
    }

    private func applyStatistics(from builder: HKLiveWorkoutBuilder) {
        guard let store else { return }
        let km = builder.statistics(for: HealthService.distance)?.sumQuantity()?.doubleValue(for: .meterUnit(with: .kilo))
        let kcal = builder.statistics(for: HealthService.energy)?.sumQuantity()?.doubleValue(for: .kilocalorie())
        let bpm = builder.statistics(for: HealthService.heartRate)?.mostRecentQuantity()?
            .doubleValue(for: HKUnit.count().unitDivided(by: .minute()))
        let steps = builder.statistics(for: HealthService.steps)?.sumQuantity()?.doubleValue(for: .count())
        report(store.fitness.updateLive(elapsed: builder.elapsedTime,
                                        steps: steps.map { Int($0.rounded()) },
                                        distanceKm: km, calories: kcal.map { Int($0.rounded()) }, heartRate: bpm))
    }

    /// The nano tells you when a goal is reached; on the watch that is a haptic.
    private func report(_ goalJustReached: Bool) {
        guard goalJustReached else { return }
        Self.log.info("workout goal reached")
        PlayerFeedback.play(.success)
    }

    private func finish() {
        guard let store, let builder else {
            reset()
            return
        }
        applyStatistics(from: builder)
        let fitness = store.fitness
        var metadata: [String: Any] = [
            HealthService.modeKey: fitness.mode.rawValue,
            HealthService.stepsKey: fitness.workoutSteps,
        ]
        if let goal = fitness.goal { metadata[HealthService.goalKey] = goal.metadataValue }
        let end = Date()
        pedometer.stopUpdates()
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        Task {
            var saved: WorkoutRecord?
            do {
                try await builder.addMetadata(metadata)
                try await builder.endCollection(at: end)
                if let workout = try await builder.finishWorkout() {
                    saved = HealthService.record(workout)
                    Self.log.info("workout saved: \(saved?.duration ?? 0, format: .fixed(precision: 0)) s, \(saved?.distanceKm ?? 0, format: .fixed(precision: 2)) km, \(saved?.calories ?? 0) kcal")
                }
            } catch {
                Self.log.error("workout save failed: \(error.localizedDescription, privacy: .public)")
            }
            store.fitness.finishWorkout(saved: saved)
            self.reset()
        }
    }

    private func reset() {
        session = nil
        builder = nil
        isPaused = false
        lastSteps = 0
        pausedSteps = 0
        segments = 0
        segmentStart = nil
        isRunning = false
        ending = false
    }

    nonisolated func workoutSession(_ workoutSession: HKWorkoutSession, didChangeTo toState: HKWorkoutSessionState,
                                    from fromState: HKWorkoutSessionState, date: Date) {
        Task { @MainActor in
            Self.log.info("workout session state \(toState.rawValue)")
            guard self.session === workoutSession else { return }
            self.isPaused = toState == .paused
            if toState == .running && fromState != .paused { PlayerFeedback.play(.start) }
            if toState == .ended { PlayerFeedback.play(.stop) }
            if toState == .ended { self.finish() }
        }
    }

    nonisolated func workoutSession(_ workoutSession: HKWorkoutSession, didFailWithError error: Error) {
        let message = error.localizedDescription
        Task { @MainActor in
            Self.log.error("workout session error: \(message, privacy: .public)")
            if self.isRunning { self.finish() } else { self.store?.fitness.cancelWorkout() }
        }
    }

    nonisolated func workoutBuilder(_ workoutBuilder: HKLiveWorkoutBuilder, didCollectDataOf collectedTypes: Set<HKSampleType>) {
        Task { @MainActor in self.applyStatistics(from: workoutBuilder) }
    }

    nonisolated func workoutBuilderDidCollectEvent(_ workoutBuilder: HKLiveWorkoutBuilder) {}
}
