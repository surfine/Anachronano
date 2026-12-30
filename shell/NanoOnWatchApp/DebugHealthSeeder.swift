#if DEBUG
import Foundation
import HealthKit
import NanoOnWatchCore
import os

/// Debug only (`-nano6DebugHealthSamples YES`): the simulator's HealthKit store is
/// empty, so this writes labelled sample data into it once — today's steps, distance
/// and energy in hourly samples, and three workouts saved through `HKWorkoutBuilder`
/// with the nano metadata — so the real read paths have something to read. Every
/// sample carries `NanoDebugSample = YES`. Never compiled into Release.
enum DebugHealthSeeder {
    nonisolated static let markerKey = "NanoDebugSample"

    static func seedIfNeeded(_ health: HKHealthStore) async {
        let log = HealthService.log
        let marker = HKQuery.predicateForObjects(withMetadataKey: markerKey)
        let existing = HKSampleQueryDescriptor(predicates: [.quantitySample(type: HealthService.steps, predicate: marker)],
                                               sortDescriptors: [], limit: 1)
        if let found = try? await existing.result(for: health), !found.isEmpty {
            log.info("debug health samples: already present")
            return
        }
        let meta: [String: Any] = [markerKey: true]
        let cal = Calendar.current
        let midnight = cal.startOfDay(for: Date())
        let hoursSoFar = max(1, min(10, cal.component(.hour, from: Date())))
        var samples: [HKSample] = []
        // 7,342 steps across the morning; 0.75 m a step; 0.04 kcal a step.
        let perHour = 7342 / hoursSoFar
        for h in 0..<hoursSoFar {
            let start = midnight.addingTimeInterval(Double(h) * 3600 + 600)
            let end = start.addingTimeInterval(1800)
            let steps = Double(h == hoursSoFar - 1 ? 7342 - perHour * (hoursSoFar - 1) : perHour)
            samples.append(HKQuantitySample(type: HealthService.steps, quantity: HKQuantity(unit: .count(), doubleValue: steps),
                                            start: start, end: end, metadata: meta))
            samples.append(HKQuantitySample(type: HealthService.distance,
                                            quantity: HKQuantity(unit: .meter(), doubleValue: steps * 0.75),
                                            start: start, end: end, metadata: meta))
            samples.append(HKQuantitySample(type: HealthService.energy,
                                            quantity: HKQuantity(unit: .kilocalorie(), doubleValue: steps * 0.04),
                                            start: start, end: end, metadata: meta))
        }
        do {
            try await health.save(samples)
            log.info("debug health samples: wrote \(samples.count) samples")
        } catch {
            log.error("debug health samples: \(error.localizedDescription, privacy: .public)")
            return
        }
        // Three past workouts, as the app would have saved them.
        let workouts: [(WorkoutMode, WorkoutGoal?, Double, Double, Double, Int)] = [
            // mode, goal, days ago, minutes, km, steps
            (.walk, nil, 1, 32, 2.6, 3400),
            (.runDistance, .distance(kilometres: 5), 2, 28, 5.1, 4700),
            (.runTime, .time(seconds: 1800), 4, 30, 4.4, 4300),
        ]
        for (mode, goal, daysAgo, minutes, km, steps) in workouts {
            let config = HKWorkoutConfiguration()
            config.activityType = mode == .walk ? .walking : .running
            config.locationType = .outdoor
            let builder = HKWorkoutBuilder(healthStore: health, configuration: config, device: .local())
            let start = midnight.addingTimeInterval(-daysAgo * 86400 + 7 * 3600)
            let end = start.addingTimeInterval(minutes * 60)
            var wmeta: [String: Any] = [markerKey: true, HealthService.modeKey: mode.rawValue, HealthService.stepsKey: steps]
            if let goal { wmeta[HealthService.goalKey] = goal.metadataValue }
            do {
                try await builder.beginCollection(at: start)
                try await builder.addSamples([
                    HKQuantitySample(type: HealthService.distance, quantity: HKQuantity(unit: .meter(), doubleValue: km * 1000),
                                     start: start, end: end, metadata: [markerKey: true]),
                    HKQuantitySample(type: HealthService.energy,
                                     quantity: HKQuantity(unit: .kilocalorie(), doubleValue: km * (mode == .walk ? 55 : 68)),
                                     start: start, end: end, metadata: [markerKey: true]),
                ])
                try await builder.addMetadata(wmeta)
                try await builder.endCollection(at: end)
                _ = try await builder.finishWorkout()
            } catch {
                log.error("debug workout: \(error.localizedDescription, privacy: .public)")
            }
        }
        log.info("debug health samples: wrote \(workouts.count) workouts")
    }
}
#endif
