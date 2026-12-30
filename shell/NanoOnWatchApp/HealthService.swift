import Foundation
import HealthKit
import NanoOnWatchCore
import Observation
import os

/// The Fitness app's real data: today's steps, distance and active energy since
/// midnight, saved workouts (this app's `HKWorkout`s), and the stride lengths the
/// watch has measured. Release has no simulated numbers: before HealthKit answers,
/// or when access is denied, the screens show zero.
@MainActor
@Observable
final class HealthService {
    nonisolated static let log = Logger(subsystem: AppIdentity.logSubsystem, category: "health")

    @ObservationIgnored let health = HKHealthStore()
    @ObservationIgnored private var store: PlayerOSStore?
    @ObservationIgnored private var observers: [HKObserverQuery] = []
    @ObservationIgnored private var started = false

    /// Latest walking step length and running stride length in metres (Apple Watch
    /// measures these during outdoor walks and runs; nil until it has).
    private(set) var walkingStepLength: Double?
    private(set) var runningStrideLength: Double?

    nonisolated static let steps = HKQuantityType(.stepCount)
    nonisolated static let distance = HKQuantityType(.distanceWalkingRunning)
    nonisolated static let energy = HKQuantityType(.activeEnergyBurned)
    nonisolated static let heartRate = HKQuantityType(.heartRate)
    nonisolated static let stepLength = HKQuantityType(.walkingStepLength)
    nonisolated static let strideLength = HKQuantityType(.runningStrideLength)

    static var readTypes: Set<HKObjectType> {
        [steps, distance, energy, heartRate, stepLength, strideLength, HKObjectType.workoutType()]
    }

    static var shareTypes: Set<HKSampleType> {
        var types: Set<HKSampleType> = [HKObjectType.workoutType(), distance, energy]
        #if DEBUG
        // The Debug sample writer (`-nano6DebugHealthSamples`) also writes steps.
        types.insert(steps)
        #endif
        return types
    }

    /// Screenshot launches pass `-nano6Debug*`; they skip HealthKit (its permission
    /// sheet would cover the capture) unless they ask for it with
    /// `-nano6DebugHealth YES` or `-nano6DebugHealthSamples YES`.
    static var shouldRun: Bool {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        let debug = args.contains { $0.hasPrefix("-nano6Debug") }
        return !debug || UserDefaults.standard.bool(forKey: "nano6DebugHealth")
            || UserDefaults.standard.bool(forKey: "nano6DebugHealthSamples")
        #else
        return true
        #endif
    }

    /// One permission request for the whole Fitness app (read + workouts).
    func requestAuthorization() async -> Bool {
        guard HKHealthStore.isHealthDataAvailable() else { return false }
        do {
            try await health.requestAuthorization(toShare: Self.shareTypes, read: Self.readTypes)
            return true
        } catch {
            Self.log.error("authorization failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    func start(store: PlayerOSStore) async {
        guard Self.shouldRun, HKHealthStore.isHealthDataAvailable(), !started else { return }
        started = true
        self.store = store
        let asked = await requestAuthorization()
        // Reading never reveals whether access was denied; "asked" is the most we know.
        store.fitness.healthAuthorized = asked
        Self.log.info("authorization requested: \(asked, privacy: .public)")
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "nano6DebugHealthSamples") {
            await DebugHealthSeeder.seedIfNeeded(health)
        }
        #endif
        await refreshAll()
        observeChanges()
    }

    func refreshAll() async {
        await refreshToday()
        await refreshWorkouts()
        await refreshStride()
    }

    /// Steps, distance and active energy since midnight.
    func refreshToday() async {
        guard let store else { return }
        let start = Calendar.current.startOfDay(for: Date())
        async let steps = sum(Self.steps, unit: .count(), from: start)
        async let km = sum(Self.distance, unit: .meterUnit(with: .kilo), from: start)
        async let kcal = sum(Self.energy, unit: .kilocalorie(), from: start)
        let (s, d, e) = await (steps, km, kcal)
        store.fitness.steps = Int(s.rounded())
        store.fitness.todayDistanceKm = d
        store.fitness.todayCalories = Int(e.rounded())
        Self.log.info("today: \(Int(s.rounded())) steps, \(d, format: .fixed(precision: 2)) km, \(Int(e.rounded())) kcal")
    }

    /// Steps today, this week, this month and ever, for the second Walk page (p.37).
    func stepTotals() async -> [Int] {
        guard started else { return [store?.fitness.steps ?? 0, 0, 0, 0] }
        let calendar = Calendar.current, now = Date()
        let starts = [calendar.startOfDay(for: now),
                      calendar.dateInterval(of: .weekOfYear, for: now)?.start ?? now,
                      calendar.dateInterval(of: .month, for: now)?.start ?? now, .distantPast]
        var totals: [Int] = []
        for start in starts { totals.append(Int(await sum(Self.steps, unit: .count(), from: start).rounded())) }
        return totals
    }

    /// "Clear" on a month of the history: only the workouts this app saved.
    func deleteWorkouts(inMonthOf date: Date) async {
        guard started, let month = Calendar.current.dateInterval(of: .month, for: date) else { return }
        let predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            HKQuery.predicateForObjects(from: HKSource.default()),
            HKQuery.predicateForSamples(withStart: month.start, end: month.end, options: .strictStartDate),
        ])
        do {
            _ = try await health.deleteObjects(of: HKObjectType.workoutType(), predicate: predicate)
        } catch {
            Self.log.error("delete workouts: \(error.localizedDescription, privacy: .public)")
        }
        await refreshWorkouts()
    }

    private func sum(_ type: HKQuantityType, unit: HKUnit, from start: Date) async -> Double {
        let predicate = HKQuery.predicateForSamples(withStart: start, end: nil, options: .strictStartDate)
        let descriptor = HKStatisticsQueryDescriptor(predicate: .quantitySample(type: type, predicate: predicate),
                                                     options: .cumulativeSum)
        do {
            return try await descriptor.result(for: health)?.sumQuantity()?.doubleValue(for: unit) ?? 0
        } catch {
            // No data yet, or no access: zero, never a made-up number.
            return 0
        }
    }

    /// Workouts this app saved, newest first.
    func refreshWorkouts() async {
        guard let store else { return }
        let predicate = HKQuery.predicateForObjects(from: HKSource.default())
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.workout(predicate)],
            sortDescriptors: [SortDescriptor(\.startDate, order: .reverse)],
            limit: 100
        )
        do {
            let workouts = try await descriptor.result(for: health)
            store.fitness.setHistory(workouts.map(Self.record))
            Self.log.info("workouts: \(workouts.count)")
        } catch {
            Self.log.error("workouts query: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func refreshStride() async {
        // The simulator's synthetic 70 m strides are dropped (`StrideSanity`).
        walkingStepLength = StrideSanity.accept(await latest(Self.stepLength))
        runningStrideLength = StrideSanity.accept(await latest(Self.strideLength))
    }

    private func latest(_ type: HKQuantityType) async -> Double? {
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.quantitySample(type: type)],
            sortDescriptors: [SortDescriptor(\.endDate, order: .reverse)],
            limit: 1
        )
        return (try? await descriptor.result(for: health))?.first?.quantity.doubleValue(for: .meter())
    }

    /// Keep today's numbers current while the app runs.
    private func observeChanges() {
        for type in [Self.steps, Self.distance, Self.energy] {
            let query = HKObserverQuery(sampleType: type, predicate: nil) { @Sendable [weak self] _, done, error in
                done()
                guard error == nil else { return }
                Task { @MainActor in await self?.refreshToday() }
            }
            health.execute(query)
            observers.append(query)
        }
    }

    // MARK: HKWorkout ↔ WorkoutRecord

    #if !SELF_EDITION
    nonisolated static let modeKey = "ClioWorkoutMode"
    #else
    nonisolated static let modeKey = "NanoWorkoutMode"
    #endif
    #if !SELF_EDITION
    nonisolated static let goalKey = "ClioWorkoutGoal"
    #else
    nonisolated static let goalKey = "NanoWorkoutGoal"
    #endif
    /// Steps counted by CMPedometer during the workout (HealthKit's own step samples
    /// are not attached to the workout).
    #if !SELF_EDITION
    nonisolated static let stepsKey = "ClioWorkoutSteps"
    #else
    nonisolated static let stepsKey = "NanoWorkoutSteps"
    #endif

    nonisolated static func record(_ w: HKWorkout) -> WorkoutRecord {
        func field(_ key: String) -> Any? {
            guard let metadata = w.metadata else { return nil }
            if let value = metadata[key] { return value }
            let matches = metadata.filter { $0.key.hasSuffix(String(key.dropFirst(4))) }
            return matches.count == 1 ? matches.first?.value : nil
        }
        let mode = (field(modeKey) as? String).flatMap(WorkoutMode.init(rawValue:))
            ?? (w.workoutActivityType == .walking ? .walk : .runBasic)
        let goal = (field(goalKey) as? String).flatMap(WorkoutGoal.init(metadataValue:))
        let km = w.statistics(for: distance)?.sumQuantity()?.doubleValue(for: .meterUnit(with: .kilo)) ?? 0
        let kcal = w.statistics(for: energy)?.sumQuantity()?.doubleValue(for: .kilocalorie()) ?? 0
        let stepCount = w.statistics(for: steps)?.sumQuantity()?.doubleValue(for: .count())
            ?? (field(stepsKey) as? NSNumber)?.doubleValue ?? 0
        return WorkoutRecord(id: w.uuid.uuidString, date: w.startDate, mode: mode, steps: Int(stepCount.rounded()),
                             duration: w.duration, distanceKm: km, calories: Int(kcal.rounded()), goal: goal)
    }
}
