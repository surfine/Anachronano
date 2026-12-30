import Foundation
import Testing
@testable import NanoOnWatchCore

@Suite("Workout records: personal bests and totals")
struct WorkoutRecordsTests {
    private func record(_ id: String, day: TimeInterval, mode: WorkoutMode = .runBasic,
                        duration: TimeInterval, km: Double, kcal: Int) -> WorkoutRecord {
        WorkoutRecord(id: id, date: Date(timeIntervalSince1970: day), mode: mode, steps: 0,
                      duration: duration, distanceKm: km, calories: kcal)
    }

    @Test("Empty records have no bests and zero totals")
    func empty() {
        let r = WorkoutRecords([])
        #expect(r.isEmpty)
        #expect(r.farthestRun == nil)
        #expect(r.longestRun == nil)
        #expect(r.mostCalories == nil)
        #expect(r.fastestMilePace == nil)
        #expect(r.fastestKilometrePace == nil)
        #expect(r.totals.count == 0 && r.totals.totalDuration == 0)
        #expect(r.totals.totalDistanceKm == 0 && r.totals.totalCalories == 0)
    }

    @Test("One run is every best and pace, with its totals")
    func one() {
        let run = record("a", day: 100, duration: 1800, km: 5, kcal: 320)
        let r = WorkoutRecords([run])
        #expect(r.farthestRun == run)
        #expect(r.longestRun == run)
        #expect(r.mostCalories == run)
        #expect(r.fastestKilometrePace == 360)
        #expect(abs((r.fastestMilePace ?? 0) - 360 * 1.609344) < 1e-9)
        #expect(r.totals.count == 1)
        #expect(r.totals.totalDuration == 1800)
        #expect(r.totals.totalDistanceKm == 5)
        #expect(r.totals.totalCalories == 320)
    }

    @Test("Several workouts pick the right bests and add every total")
    func several() {
        let walk = record("w", day: 100, mode: .walk, duration: 3600, km: 4, kcal: 500)
        let shortRun = record("s", day: 200, duration: 900, km: 3, kcal: 200)
        let longRun = record("l", day: 300, duration: 2400, km: 6, kcal: 300)
        let r = WorkoutRecords([longRun, walk, shortRun])
        #expect(r.farthestRun == longRun)
        #expect(r.longestRun == longRun)
        #expect(r.mostCalories == walk, "most calories covers walks too")
        #expect(r.fastestKilometrePace == 300, "the 3 km run had the faster average pace")
        #expect(abs((r.fastestMilePace ?? 0) - 300 * 1.609344) < 1e-9)
        #expect(r.totals.count == 3)
        #expect(r.totals.totalDuration == 6900)
        #expect(r.totals.totalDistanceKm == 13)
        #expect(r.totals.totalCalories == 1000)
        #expect(r.workouts.map(\.id) == ["l", "s", "w"])
    }

    @Test("Ties keep the newest workout, whatever order the input arrived in")
    func ties() {
        let older = record("old", day: 100, duration: 1200, km: 4, kcal: 250)
        let newer = record("new", day: 200, duration: 1200, km: 4, kcal: 250)
        for input in [[older, newer], [newer, older]] {
            let r = WorkoutRecords(input)
            #expect(r.farthestRun == newer)
            #expect(r.longestRun == newer)
            #expect(r.mostCalories == newer)
            #expect(r.fastestKilometrePace == 300)
            #expect(abs((r.fastestMilePace ?? 0) - 300 * 1.609344) < 1e-9)
        }
        // Newer date with the same time and a lower id also resolves by date, not id.
        let lowID = record("a", day: 300, duration: 1200, km: 4, kcal: 250)
        #expect(WorkoutRecords([newer, lowID]).farthestRun == lowID)
    }

    @Test("Pace is left out unless a run really covers a kilometre or a mile")
    func paceNeedsDistance() {
        let short = record("short", day: 100, duration: 300, km: 0.5, kcal: 50)
        let metric = record("metric", day: 200, duration: 600, km: 1.5, kcal: 120)
        let r1 = WorkoutRecords([short])
        #expect(r1.fastestKilometrePace == nil && r1.fastestMilePace == nil)
        let r2 = WorkoutRecords([short, metric])
        #expect(r2.fastestKilometrePace == 400)
        #expect(r2.fastestMilePace == nil)
        let mile = record("mile", day: 300, duration: 1000, km: 2, kcal: 180)
        let r3 = WorkoutRecords([short, metric, mile])
        #expect(r3.fastestKilometrePace == 400)
        #expect(abs((r3.fastestMilePace ?? 0) - 500 * 1.609344) < 1e-9)
    }

    @Test("Walks alone have no run bests")
    func walksOnly() {
        let walk = record("w1", day: 100, mode: .walk, duration: 1800, km: 2, kcal: 90)
        let r = WorkoutRecords([walk])
        #expect(r.farthestRun == nil && r.longestRun == nil)
        #expect(r.fastestKilometrePace == nil && r.fastestMilePace == nil)
        #expect(r.mostCalories == walk)
        #expect(r.totals.count == 1)
    }
}
