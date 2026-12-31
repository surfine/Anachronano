import CoreMotion
import Foundation
import HealthKit
import NanoOnWatchCore
import Observation
import os

#if SELF_EDITION
/// The nano's trainer, which runs every run of the personal edition, whichever
/// face started it, and keeps the nano's own step counting (Walk).
@MainActor
protocol ClioWorkoutPeer: AnyObject {
    func startPlainRun() async
    func toggleRunPause()
    func endRun() async
    /// ClioPod's walk began or ended.
    func walkChanged(startedAt: Date?)
    /// End a walk the nano began, and save it.
    func endCountedWalk()
}
#endif

/// Steps, walks and runs as workouts in Health, and heart rate. A lean replacement
/// for the original fitness model (which carries the nano trainer templates, voice
/// prompts and firmware assets).
@MainActor
@Observable
final class ClioFitnessModel: NSObject, HKWorkoutSessionDelegate, HKLiveWorkoutBuilderDelegate {
    enum Access: Equatable { case unknown, denied, ready }
    enum WorkoutKind: String, Sendable { case walk, run }

    static let log = Logger(subsystem: "me.aaronlau.ClioPod", category: "fitness")
    static let distanceType = HKQuantityType(.distanceWalkingRunning)
    static let energyType = HKQuantityType(.activeEnergyBurned)
    static let heartType = HKQuantityType(.heartRate)
    static let stepType = HKQuantityType(.stepCount)

    private(set) var access: Access = .unknown
    private(set) var stepsToday = 0
    private(set) var distanceTodayKm = 0.0
    private(set) var restingHeartRate: Int?
    private(set) var recent: [Summary] = []

    private(set) var isWorkingOut = false
    private(set) var isPaused = false
    private(set) var workoutKind: WorkoutKind?
    private(set) var elapsed: TimeInterval = 0
    private(set) var liveKm = 0.0
    private(set) var liveKcal = 0.0
    private(set) var liveHeartRate: Int?
    private(set) var liveSteps = 0
    private(set) var message: String?
    /// The goal this workout began with.
    private(set) var goal: WorkoutGoal?
    /// Bests and totals over every walk and run in Health.
    private(set) var records = WorkoutRecords([])

    var goalReached: Bool {
        goal?.isReached(elapsed: elapsed, distanceKm: liveKm, calories: Int(liveKcal)) == true
    }

    struct Summary: Identifiable, Equatable, Sendable {
        var id: UUID
        var kind: WorkoutKind
        var date: Date
        var seconds: TimeInterval
        var km: Double
    }

    @ObservationIgnored private let store = HKHealthStore()
    @ObservationIgnored private let pedometer = CMPedometer()
    @ObservationIgnored private let todayPedometer = CMPedometer()
    @ObservationIgnored private var todayBaselineSteps = 0
    @ObservationIgnored private var todayBaselineKm = 0.0
    @ObservationIgnored private var todayDayStart: Date?
    @ObservationIgnored private var todayUpdatesActive = false
    @ObservationIgnored private var session: HKWorkoutSession?
    @ObservationIgnored private var builder: HKLiveWorkoutBuilder?
    @ObservationIgnored private var timer: Timer?
    #if SELF_EDITION
    @ObservationIgnored weak var peer: (any ClioWorkoutPeer)?
    /// The workout on screen is the nano's: its numbers are copied here.
    private(set) var isFollowing = false
    #endif
    /// A walk the nano counts has no pause.
    var canPause: Bool {
        #if SELF_EDITION
        !(isFollowing && workoutKind == .walk)
        #else
        true
        #endif
    }
    @ObservationIgnored private var demoStart: Date?
    @ObservationIgnored private var demoStepsStart = 0
    @ObservationIgnored private var demoKmStart = 0.0
    @ObservationIgnored private var demoHeart = 72

    private var isDemo: Bool {
        #if DEBUG
        ClioDebug.isDemo || ClioDebug.photosDemo
        #else
        false
        #endif
    }

    // MARK: Today

    func open() async {
        message = nil
        #if DEBUG
        if isDemo {
            access = .ready
            if stepsToday == 0 { stepsToday = 6824; distanceTodayKm = 4.8; restingHeartRate = 68 }
            if recent.isEmpty {
                recent = [
                    Summary(id: UUID(), kind: .walk, date: Date().addingTimeInterval(-3600 * 26), seconds: 1860, km: 2.1),
                    Summary(id: UUID(), kind: .run, date: Date().addingTimeInterval(-3600 * 50), seconds: 1520, km: 4.6),
                ]
                records = WorkoutRecords([
                    WorkoutRecord(id: "a", date: Date().addingTimeInterval(-3600 * 50), mode: .runBasic, steps: 4100, duration: 1520, distanceKm: 4.6, calories: 322),
                    WorkoutRecord(id: "b", date: Date().addingTimeInterval(-3600 * 26), mode: .walk, steps: 2900, duration: 1860, distanceKm: 2.1, calories: 118),
                    WorkoutRecord(id: "c", date: Date().addingTimeInterval(-3600 * 240), mode: .runBasic, steps: 9100, duration: 3410, distanceKm: 10.2, calories: 705),
                ])
            }
            return
        }
        #endif
        guard HKHealthStore.isHealthDataAvailable() else {
            access = .denied
            message = String(localized: "Health data isn't available on this iPhone.")
            return
        }
        do {
            try await store.requestAuthorization(toShare: Self.shareTypes, read: Self.readTypes)
            access = .ready
        } catch {
            access = .denied
            message = error.localizedDescription
        }
        await refresh()
    }

    private static var readTypes: Set<HKObjectType> {
        [stepType, distanceType, energyType, heartType, HKObjectType.workoutType()]
    }

    private static var shareTypes: Set<HKSampleType> {
        [HKObjectType.workoutType(), distanceType, energyType, stepType]
    }

    func refresh() async {
        guard access == .ready, !isDemo, HKHealthStore.isHealthDataAvailable() else { return }
        let start = Calendar.current.startOfDay(for: Date())
        async let steps = sum(Self.stepType, unit: .count(), from: start)
        async let distance = sum(Self.distanceType, unit: .meterUnit(with: .kilo), from: start)
        let (s, d) = await (steps, distance)
        let hkSteps = Int((s ?? 0).rounded())
        let hkKm = d ?? 0
        let isNewDay = todayDayStart != start
        todayDayStart = start
        todayBaselineSteps = hkSteps
        todayBaselineKm = hkKm
        stepsToday = isNewDay ? hkSteps : max(stepsToday, hkSteps)
        distanceTodayKm = isNewDay ? hkKm : max(distanceTodayKm, hkKm)
        if todayUpdatesActive {
            restartTodayPedometer(from: Date())
        }
        await latestHeartRate()
        await loadRecent()
        await loadRecords()
    }

    private func loadRecords() async {
        let walksAndRuns = NSCompoundPredicate(orPredicateWithSubpredicates: [
            HKQuery.predicateForWorkouts(with: .walking), HKQuery.predicateForWorkouts(with: .running),
        ])
        let found: [WorkoutRecord] = await withCheckedContinuation { cont in
            store.execute(HKSampleQuery(sampleType: HKObjectType.workoutType(), predicate: walksAndRuns,
                                        limit: HKObjectQueryNoLimit, sortDescriptors: nil) { _, samples, _ in
                cont.resume(returning: ((samples as? [HKWorkout]) ?? []).map { w in
                    WorkoutRecord(id: w.uuid.uuidString, date: w.startDate, mode: w.workoutActivityType == .walking ? .walk : .runBasic,
                                  steps: 0, duration: w.duration,
                                  distanceKm: w.statistics(for: Self.distanceType)?.sumQuantity()?.doubleValue(for: .meterUnit(with: .kilo)) ?? 0,
                                  calories: Int((w.statistics(for: Self.energyType)?.sumQuantity()?.doubleValue(for: .kilocalorie()) ?? 0).rounded()))
                })
            })
        }
        records = WorkoutRecords(found)
    }

    /// Streams live step & distance deltas from CoreMotion while the Fitness screen
    /// is visible, so the step counter ticks up immediately as you walk without
    /// waiting for HealthKit's batched flush.
    func startLiveTodayUpdates() {
        guard !isDemo, !todayUpdatesActive else { return }
        todayUpdatesActive = true
        todayBaselineSteps = stepsToday
        todayBaselineKm = distanceTodayKm
        restartTodayPedometer(from: Date())
    }

    func stopLiveTodayUpdates() {
        todayUpdatesActive = false
        todayPedometer.stopUpdates()
    }

    private func restartTodayPedometer(from anchor: Date) {
        todayPedometer.stopUpdates()
        guard CMPedometer.isStepCountingAvailable() else { return }
        todayPedometer.startUpdates(from: anchor) { @Sendable [weak self] data, _ in
            guard let data else { return }
            let deltaSteps = data.numberOfSteps.intValue
            let deltaKm = (data.distance?.doubleValue ?? 0) / 1000
            Task { @MainActor [weak self] in
                guard let self, self.todayUpdatesActive else { return }
                let nextSteps = self.todayBaselineSteps + deltaSteps
                if nextSteps > self.stepsToday {
                    self.stepsToday = nextSteps
                }
                let nextKm = self.todayBaselineKm + deltaKm
                if nextKm > self.distanceTodayKm {
                    self.distanceTodayKm = nextKm
                }
            }
        }
    }

    private func sum(_ type: HKQuantityType, unit: HKUnit, from start: Date) async -> Double? {
        let pred = HKQuery.predicateForSamples(withStart: start, end: Date(), options: .strictStartDate)
        return await withCheckedContinuation { cont in
            let query = HKStatisticsQuery(quantityType: type, quantitySamplePredicate: pred, options: .cumulativeSum) { _, result, _ in
                cont.resume(returning: result?.sumQuantity()?.doubleValue(for: unit))
            }
            store.execute(query)
        }
    }

    private func latestHeartRate() async {
        let pred = HKQuery.predicateForSamples(withStart: Date().addingTimeInterval(-3600 * 24), end: Date(), options: .strictStartDate)
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let query = HKSampleQuery(sampleType: Self.heartType, predicate: pred, limit: 1,
                                      sortDescriptors: [NSSortDescriptor(key: HKSampleSortIdentifierEndDate, ascending: false)]) { [weak self] _, samples, _ in
                if let sample = samples?.first as? HKQuantitySample {
                    let bpm = sample.quantity.doubleValue(for: HKUnit.count().unitDivided(by: .minute()))
                    Task { @MainActor in self?.restingHeartRate = Int(bpm.rounded()) }
                }
                cont.resume()
            }
            store.execute(query)
        }
    }

    private func loadRecent() async {
        let pred = HKQuery.predicateForSamples(withStart: Date().addingTimeInterval(-3600 * 24 * 14), end: Date(), options: .strictStartDate)
        let query = HKSampleQuery(sampleType: HKObjectType.workoutType(), predicate: pred, limit: 6,
                                  sortDescriptors: [NSSortDescriptor(key: HKSampleSortIdentifierEndDate, ascending: false)]) { _, samples, _ in
            let workouts = (samples as? [HKWorkout]) ?? []
            let items: [Summary] = workouts.compactMap { w in
                let kind: WorkoutKind? = switch w.workoutActivityType {
                case .walking: .walk
                case .running: .run
                default: nil
                }
                guard let kind else { return nil }
                let km = w.statistics(for: Self.distanceType)?.sumQuantity()?
                    .doubleValue(for: .meterUnit(with: .kilo)) ?? 0
                return Summary(id: w.uuid, kind: kind, date: w.endDate, seconds: w.duration, km: km)
            }
            Task { @MainActor [weak self] in self?.recent = items }
        }
        store.execute(query)
    }

    // MARK: Workout

    func start(_ kind: WorkoutKind) async {
        guard !isWorkingOut else { return }
        message = nil
        goal = ClioFitnessPlan.shared.goal
        #if SELF_EDITION
        if kind == .run, let peer {
            await peer.startPlainRun()
            return
        }
        #endif
        #if DEBUG
        if isDemo {
            beginDemo(kind)
            return
        }
        #endif
        if access != .ready { await open() }
        guard HKHealthStore.isHealthDataAvailable() else {
            message = String(localized: "Health data isn't available on this iPhone.")
            return
        }
        // Asking for a session without leave to write sends people to Settings
        // with no word why.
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
            builder.beginCollection(withStart: now) { @Sendable ok, error in
                Self.log.info("beginCollection \(ok, privacy: .public) \(error?.localizedDescription ?? "-", privacy: .public)")
            }
            if CMPedometer.isStepCountingAvailable() {
                pedometer.startUpdates(from: now) { @Sendable [weak self] data, _ in
                    guard let d = data else { return }
                    let steps = d.numberOfSteps.intValue
                    let km = d.distance?.doubleValue ?? 0
                    Task { @MainActor [weak self] in
                        self?.liveSteps = steps
                        if km > 0 { self?.liveKm = km / 1000 }
                    }
                }
            }
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { @Sendable [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, let builder = self.builder else { return }
                    self.elapsed = builder.elapsedTime
                }
            }
            #if SELF_EDITION
            peer?.walkChanged(startedAt: now)
            #endif
        } catch {
            message = error.localizedDescription
            Self.log.error("start workout failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func togglePause() {
        guard isWorkingOut else { return }
        #if SELF_EDITION
        if isFollowing {
            if workoutKind == .run { peer?.toggleRunPause() }
            return
        }
        #endif
        guard let session else {
            #if DEBUG
            isPaused.toggle()
            #endif
            return
        }
        if session.state == .running { session.pause(); isPaused = true }
        else if session.state == .paused { session.resume(); isPaused = false }
    }

    func end() async {
        guard isWorkingOut else { return }
        #if SELF_EDITION
        if isFollowing {
            if workoutKind == .run { await peer?.endRun() } else { peer?.endCountedWalk() }
            return
        }
        #endif
        #if DEBUG
        if let start = demoStart {
            let summary = Summary(id: UUID(), kind: workoutKind ?? .walk, date: Date(),
                                  seconds: Date().timeIntervalSince(start), km: liveKm)
            recent.insert(summary, at: 0)
            stopDemo()
            return
        }
        #endif
        session?.end()
    }

    private func finishSession() {
        guard let builder else { reset(); return }
        let end = Date()
        pedometer.stopUpdates()
        timer?.invalidate()
        timer = nil
        #if !SELF_EDITION
        let goalMetadata = goal.map { ["ClioWorkoutGoal": $0.metadataValue] }
        #else
        let goalMetadata = goal.map { ["NanoWorkoutGoal": $0.metadataValue] }
        #endif
        Task { [weak self] in
            do {
                if let goalMetadata { try await builder.addMetadata(goalMetadata) }
                try await builder.endCollection(at: end)
                if try await builder.finishWorkout() != nil {
                    Self.log.info("workout saved")
                }
            } catch {
                Self.log.error("finish workout failed: \(error.localizedDescription, privacy: .public)")
            }
            await MainActor.run {
                self?.reset()
                Task { await self?.refresh() }
            }
        }
    }

    #if SELF_EDITION
    /// What the nano's trainer measures, for ClioPod's screens; nil when it is over.
    struct Followed {
        var kind: WorkoutKind
        var elapsed: TimeInterval
        var km: Double
        var kcal: Double
        var steps: Int
        var heartRate: Int?
        var isPaused = false
    }

    func follow(_ now: Followed?) {
        guard let now else {
            guard isFollowing else { return }
            isFollowing = false
            reset()
            Task { await refresh() }
            return
        }
        // A walk of ClioPod's own is in progress: it stays on screen.
        guard isFollowing || !isWorkingOut else { return }
        isFollowing = true
        isWorkingOut = true
        if workoutKind != now.kind { workoutKind = now.kind }
        if isPaused != now.isPaused { isPaused = now.isPaused }
        elapsed = now.elapsed
        liveKm = now.km
        liveKcal = now.kcal
        liveSteps = now.steps
        liveHeartRate = now.heartRate
    }
    #endif

    private func reset() {
        #if SELF_EDITION
        if workoutKind == .walk, session != nil { peer?.walkChanged(startedAt: nil) }
        #endif
        session = nil
        builder = nil
        isWorkingOut = false
        isPaused = false
        workoutKind = nil
        goal = nil
        elapsed = 0
        liveKm = 0
        liveKcal = 0
        liveHeartRate = nil
        liveSteps = 0
    }

    private func applyStatistics(from builder: HKLiveWorkoutBuilder) {
        liveKm = builder.statistics(for: Self.distanceType)?.sumQuantity()?
            .doubleValue(for: .meterUnit(with: .kilo)) ?? liveKm
        liveKcal = builder.statistics(for: Self.energyType)?.sumQuantity()?
            .doubleValue(for: .kilocalorie()) ?? liveKcal
        if let bpm = builder.statistics(for: Self.heartType)?.mostRecentQuantity()?
            .doubleValue(for: HKUnit.count().unitDivided(by: .minute())) {
            liveHeartRate = Int(bpm.rounded())
        }
        if let steps = builder.statistics(for: Self.stepType)?.sumQuantity()?.doubleValue(for: .count()) {
            liveSteps = Int(steps.rounded())
        }
        elapsed = builder.elapsedTime
    }

    // MARK: Demo (Debug only)

    #if DEBUG
    private func beginDemo(_ kind: WorkoutKind) {
        workoutKind = kind
        isWorkingOut = true
        elapsed = 0
        liveKm = 0
        liveKcal = 0
        liveSteps = 0
        liveHeartRate = 118
        demoStart = Date()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { @Sendable [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let start = self.demoStart else { return }
                let t = Date().timeIntervalSince(start)
                self.elapsed = t
                self.liveKm = t * (self.workoutKind == .run ? 0.0028 : 0.0013)
                self.liveKcal = t * (self.workoutKind == .run ? 0.15 : 0.07)
                self.liveSteps = Int(t * (self.workoutKind == .run ? 2.7 : 1.9))
                self.liveHeartRate = 112 + Int((sin(t / 9) + 1) * 18)
            }
        }
    }

    private func stopDemo() {
        timer?.invalidate()
        timer = nil
        demoStart = nil
        reset()
    }
    #endif

    // MARK: Delegates (system callbacks are nonisolated)

    nonisolated func workoutSession(_ workoutSession: HKWorkoutSession, didChangeTo toState: HKWorkoutSessionState,
                                    from fromState: HKWorkoutSessionState, date: Date) {
        Task { @MainActor [weak self] in
            if toState == .ended { self?.finishSession() }
            if toState == .paused { self?.isPaused = true }
            if toState == .running { self?.isPaused = false }
        }
    }

    nonisolated func workoutSession(_ workoutSession: HKWorkoutSession, didFailWithError error: Error) {
        let text = error.localizedDescription
        Task { @MainActor [weak self] in
            self?.message = text
            if self?.isWorkingOut == true { self?.finishSession() }
        }
    }

    nonisolated func workoutBuilder(_ workoutBuilder: HKLiveWorkoutBuilder, didCollectDataOf collectedTypes: Set<HKSampleType>) {
        Task { @MainActor [weak self] in self?.applyStatistics(from: workoutBuilder) }
    }

    nonisolated func workoutBuilderDidCollectEvent(_ workoutBuilder: HKLiveWorkoutBuilder) {}
}

