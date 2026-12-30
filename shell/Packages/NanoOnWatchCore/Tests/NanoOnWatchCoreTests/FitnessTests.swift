import Foundation
import Testing
@testable import NanoOnWatchCore

@Suite("Fitness goals, presets and history")
struct FitnessTests {
    @Test("Firmware presets: time, distance by unit system, calories")
    func presets() {
        #expect(WorkoutPreset.presets(for: .time, metric: true).map(\.titleEN) ==
                ["20 minutes", "30 minutes", "45 minutes", "60 minutes", "90 minutes"])
        #expect(WorkoutPreset.presets(for: .distance, metric: true).map(\.titleZH) ==
                ["3 公里", "5 公里", "10 公里", "半程馬拉松", "馬拉松"])
        #expect(WorkoutPreset.presets(for: .distance, metric: false).map(\.titleEN) ==
                ["2 miles", "5 miles", "10 miles", "Half Marathon", "Marathon"])
        #expect(WorkoutPreset.presets(for: .calories, metric: true).map(\.goal.target) ==
                [100, 200, 300, 400, 500, 600, 700, 800])
        let marathon = WorkoutPreset.all.first { $0.id == "Marathon" }!
        #expect(abs(marathon.goal.target - 42.195) < 0.01)
        #expect(Set(WorkoutPreset.all.map(\.id)).count == WorkoutPreset.all.count)
    }

    @Test("Goal progress and remaining")
    func goalMath() {
        let g = WorkoutGoal.distance(kilometres: 5)
        #expect(g.progress(elapsed: 0, distanceKm: 2.5, calories: 0) == 0.5)
        #expect(g.remaining(elapsed: 0, distanceKm: 2.5, calories: 0) == 2.5)
        #expect(!g.isReached(elapsed: 0, distanceKm: 4.99, calories: 0))
        #expect(g.isReached(elapsed: 0, distanceKm: 5, calories: 0))
        #expect(g.progress(elapsed: 0, distanceKm: 9, calories: 0) == 1)
        #expect(g.remaining(elapsed: 0, distanceKm: 9, calories: 0) == 0)
        #expect(WorkoutGoal.time(seconds: 1800).progress(elapsed: 450, distanceKm: 0, calories: 0) == 0.25)
        #expect(WorkoutGoal.calories(kilocalories: 200).remaining(elapsed: 0, distanceKm: 0, calories: 150) == 50)
        #expect(WorkoutGoal.time(seconds: 0).progress(elapsed: 0, distanceKm: 0, calories: 0) == 1)
        #expect(WorkoutGoal.calories(kilocalories: 100).progress(elapsed: 0, distanceKm: 0, calories: -20) == 0)
    }

    @Test("Progress is monotone in the achieved quantity and stays in 0…1", arguments: 0..<30)
    func goalProperty(seed: UInt64) {
        var rng = PropertyRNG(seed)
        let goals: [WorkoutGoal] = [.time(seconds: Double(rng.int(0...7200))),
                                    .distance(kilometres: Double(rng.int(0...50)) / 2),
                                    .calories(kilocalories: rng.int(0...900))]
        for g in goals {
            var last = -1.0
            var x = 0.0
            for _ in 0...40 {
                x += Double(rng.int(0...300))
                let p = g.progress(elapsed: x, distanceKm: x / 100, calories: Int(x))
                #expect(p >= 0 && p <= 1)
                #expect(p >= last)
                last = p
                let r = g.remaining(elapsed: x, distanceKm: x / 100, calories: Int(x))
                #expect(r >= 0)
                #expect((r == 0) == g.isReached(elapsed: x, distanceKm: x / 100, calories: Int(x)) || g.target <= 0)
            }
        }
    }

    @Test("Goal metadata round-trips and rejects junk")
    func metadata() {
        for p in WorkoutPreset.all {
            #expect(WorkoutGoal(metadataValue: p.goal.metadataValue) == p.goal)
        }
        #expect(WorkoutGoal(metadataValue: "pace:3") == nil)
        #expect(WorkoutGoal(metadataValue: "time:-1") == nil)
        #expect(WorkoutGoal(metadataValue: "time:nan") == nil)
        #expect(WorkoutGoal(metadataValue: "distance") == nil)
    }

    @Test("A workout's goal matches its kind; walk and basic runs have none")
    func startGoal() {
        var f = FitnessState()
        f.startWorkout(mode: .runDistance, goal: .time(seconds: 60))
        #expect(f.goal == nil)
        f.startWorkout(mode: .runBasic, goal: .distance(kilometres: 3))
        #expect(f.goal == nil)
        f.startWorkout(mode: .runCalories, goal: .calories(kilocalories: 100))
        #expect(f.goal == .calories(kilocalories: 100))
        #expect(f.isWorkoutActive)
    }

    @Test("Live values never go backwards and the goal is announced once")
    func live() {
        var f = FitnessState()
        f.startWorkout(mode: .runTime, goal: .time(seconds: 100))
        let v1 = f.updateLive(elapsed: 50, steps: 80, distanceKm: 0.1, calories: 9)
        #expect(!v1)
        #expect(f.goalProgress == 0.5)
        let v2 = f.updateLive(elapsed: 40, steps: 70, distanceKm: 0.05, calories: 5)
        #expect(!v2)
        #expect(f.workoutElapsed == 50 && f.workoutSteps == 80 && f.distanceKm == 0.1 && f.calories == 9)
        let v3 = f.updateLive(elapsed: 100)
        #expect(v3)
        let v4 = f.updateLive(elapsed: 120)
        #expect(!v4)
        let saved = WorkoutRecord(id: "w1", date: Date(timeIntervalSince1970: 50), mode: .runTime, steps: 80,
                                  duration: 120, distanceKm: 0.1, calories: 9, goal: .time(seconds: 100))
        f.finishWorkout(saved: saved)
        #expect(!f.isWorkoutActive)
        #expect(f.lastFinishedWorkout == saved)
        #expect(f.history == [saved])
        #expect(saved.goalReached == true)
        let v5 = f.updateLive(elapsed: 999)
        #expect(!v5, "no live updates without a workout")
        #expect(f.workoutElapsed == 0)
    }

    @Test("History merges by id, newest first; totals add up", arguments: 0..<20)
    func historyProperty(seed: UInt64) {
        var rng = PropertyRNG(seed)
        var f = FitnessState()
        var truth: [String: WorkoutRecord] = [:]
        for _ in 0..<rng.int(1...6) {
            let batch = (0..<rng.int(0...8)).map { _ in
                WorkoutRecord(id: "w\(rng.int(0...15))", date: Date(timeIntervalSince1970: Double(rng.int(0...1000))),
                              mode: rng.pick(WorkoutMode.allCases), steps: rng.int(0...9000),
                              duration: Double(rng.int(0...7200)), distanceKm: Double(rng.int(0...200)) / 10,
                              calories: rng.int(0...900))
            }
            f.mergeHistory(batch)
            for r in batch { truth[r.id] = r }
            #expect(Set(f.history.map(\.id)) == Set(truth.keys))
            #expect(f.history.count == truth.count)
            for (a, b) in zip(f.history, f.history.dropFirst()) { #expect(a.date >= b.date) }
        }
        let t = WorkoutTotals(f.history)
        #expect(t.count == truth.count)
        #expect(t.totalCalories == truth.values.reduce(0) { $0 + $1.calories })
        #expect(abs(t.totalDistanceKm - truth.values.reduce(0) { $0 + $1.distanceKm }) < 1e-9)
        #expect(t.longestRunKm == (truth.values.filter { $0.mode.isRun }.map(\.distanceKm).max() ?? 0))
    }

    @Test("Daily step goal progress")
    func stepGoal() {
        var f = FitnessState()
        f.steps = 2500
        #expect(f.stepGoalProgress == 0.25)
        f.steps = 50_000
        #expect(f.stepGoalProgress == 1)
        f.dailyStepGoal = 0
        #expect(f.stepGoalProgress == 0)
        #expect(FitnessState().steps == 0, "no made-up steps before HealthKit answers")
    }
}
