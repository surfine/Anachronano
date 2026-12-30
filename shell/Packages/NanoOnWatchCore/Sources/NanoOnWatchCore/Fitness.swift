import Foundation

// The nano's Fitness app on real data (docs/NANO6-WATCH-REAL-DATA.md): daily totals
// and workouts come from HealthKit; this file holds the pure parts — workout kinds,
// the firmware's goal presets, goal progress and the history list.

public enum WorkoutMode: String, CaseIterable, Codable, Sendable {
    case walk
    case runBasic
    case runTime
    case runDistance
    case runCalories

    public var isRun: Bool { self != .walk }

    public var goalKind: WorkoutGoal.Kind? {
        switch self {
        case .walk, .runBasic: nil
        case .runTime: .time
        case .runDistance: .distance
        case .runCalories: .calories
        }
    }

    public func title(_ zh: Bool) -> String {
        switch self {
        case .walk: zh ? "步行" : "Walk"
        case .runBasic: zh ? "跑步：基本" : "Run: Basic"
        case .runTime: zh ? "跑步：時間目標" : "Run: Time Goal"
        case .runDistance: zh ? "跑步：距離目標" : "Run: Distance Goal"
        case .runCalories: zh ? "跑步：卡路里目標" : "Run: Calories Goal"
        }
    }
}

/// A run's goal, as the firmware's `TrainerTemplates` define them.
public enum WorkoutGoal: Hashable, Codable, Sendable {
    case time(seconds: TimeInterval)
    case distance(kilometres: Double)
    case calories(kilocalories: Int)

    public enum Kind: String, CaseIterable, Codable, Sendable {
        case time, distance, calories
    }

    public var kind: Kind {
        switch self {
        case .time: .time
        case .distance: .distance
        case .calories: .calories
        }
    }

    /// The goal's own quantity: seconds, kilometres or kilocalories.
    public var target: Double {
        switch self {
        case let .time(s): s
        case let .distance(km): km
        case let .calories(kcal): Double(kcal)
        }
    }

    public func achieved(elapsed: TimeInterval, distanceKm: Double, calories: Int) -> Double {
        switch self {
        case .time: max(0, elapsed)
        case .distance: max(0, distanceKm)
        case .calories: Double(max(0, calories))
        }
    }

    /// 0…1; a non-positive target counts as done.
    public func progress(elapsed: TimeInterval, distanceKm: Double, calories: Int) -> Double {
        guard target > 0 else { return 1 }
        return min(1, achieved(elapsed: elapsed, distanceKm: distanceKm, calories: calories) / target)
    }

    /// What is left in the goal's own unit, never negative.
    public func remaining(elapsed: TimeInterval, distanceKm: Double, calories: Int) -> Double {
        max(0, target - achieved(elapsed: elapsed, distanceKm: distanceKm, calories: calories))
    }

    public func isReached(elapsed: TimeInterval, distanceKm: Double, calories: Int) -> Bool {
        progress(elapsed: elapsed, distanceKm: distanceKm, calories: calories) >= 1
    }

    // MARK: Metadata (HKWorkout metadata keys, so the history shows what was run)

    public var metadataValue: String {
        switch self {
        case let .time(s): "time:\(s)"
        case let .distance(km): "distance:\(km)"
        case let .calories(k): "calories:\(k)"
        }
    }

    public init?(metadataValue: String) {
        let parts = metadataValue.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2, let v = Double(parts[1]), v.isFinite, v >= 0 else { return nil }
        switch parts[0] {
        case "time": self = .time(seconds: v)
        case "distance": self = .distance(kilometres: v)
        case "calories": self = .calories(kilocalories: Int(v))
        default: return nil
        }
    }
}

/// The pages of the nano 6's Fitness app under its menu (user guide p.33–37).
public enum FitnessPage: Hashable, Sendable {
    case run, walk, history, bests, totals
    case month(Date)
    case workout(String)
    /// A goal of one's own, and the ones made before.
    case custom(WorkoutGoal.Kind), saved
    /// What to listen to, then "Start Workout".
    case music(WorkoutMode, WorkoutGoal?)
    case ready(WorkoutMode, WorkoutGoal?, music: WorkoutMusic)
    /// "Change Music" during a workout.
    case changeMusic
}

public enum WorkoutMusic: Hashable, Sendable {
    case none, nowPlaying, shuffle, playlist(String)
}

/// One preset from the firmware's `rsrc/Resources/TrainerTemplates/*.xml`
/// (goal value and the en-US / zh-TW short titles).
public struct WorkoutPreset: Identifiable, Hashable, Sendable {
    public let id: String
    public let goal: WorkoutGoal
    public let titleEN: String
    public let titleZH: String
    /// Distance presets in miles show only when the locale uses miles; km ones only
    /// with metric. Half Marathon and Marathon show in both.
    public let unitSystem: UnitSystem

    public enum UnitSystem: Sendable { case any, metric, imperial }

    public func title(_ zh: Bool) -> String { zh ? titleZH : titleEN }

    static let mile = 1.609344

    /// All firmware presets, in the order the nano lists them.
    public static let all: [WorkoutPreset] = [
        WorkoutPreset(id: "20Minutes", goal: .time(seconds: 1200), titleEN: "20 minutes", titleZH: "20 分鐘", unitSystem: .any),
        WorkoutPreset(id: "30Minutes", goal: .time(seconds: 1800), titleEN: "30 minutes", titleZH: "30 分鐘", unitSystem: .any),
        WorkoutPreset(id: "45Minutes", goal: .time(seconds: 2700), titleEN: "45 minutes", titleZH: "45 分鐘", unitSystem: .any),
        WorkoutPreset(id: "60Minutes", goal: .time(seconds: 3600), titleEN: "60 minutes", titleZH: "60 分鐘", unitSystem: .any),
        WorkoutPreset(id: "90Minutes", goal: .time(seconds: 5400), titleEN: "90 minutes", titleZH: "90 分鐘", unitSystem: .any),
        WorkoutPreset(id: "3k", goal: .distance(kilometres: 3), titleEN: "3K", titleZH: "3 公里", unitSystem: .metric),
        WorkoutPreset(id: "5k", goal: .distance(kilometres: 5), titleEN: "5K", titleZH: "5 公里", unitSystem: .metric),
        WorkoutPreset(id: "10k", goal: .distance(kilometres: 10), titleEN: "10K", titleZH: "10 公里", unitSystem: .metric),
        WorkoutPreset(id: "2Miles", goal: .distance(kilometres: 2 * mile), titleEN: "2 miles", titleZH: "2 英里", unitSystem: .imperial),
        WorkoutPreset(id: "5Miles", goal: .distance(kilometres: 5 * mile), titleEN: "5 miles", titleZH: "5 英里", unitSystem: .imperial),
        WorkoutPreset(id: "10Miles", goal: .distance(kilometres: 10 * mile), titleEN: "10 miles", titleZH: "10 英里", unitSystem: .imperial),
        WorkoutPreset(id: "HalfMarathon", goal: .distance(kilometres: 13.109375 * mile), titleEN: "Half Marathon", titleZH: "半程馬拉松", unitSystem: .any),
        WorkoutPreset(id: "Marathon", goal: .distance(kilometres: 26.21875 * mile), titleEN: "Marathon", titleZH: "馬拉松", unitSystem: .any),
        WorkoutPreset(id: "100Calories", goal: .calories(kilocalories: 100), titleEN: "100 calories", titleZH: "100 卡路里", unitSystem: .any),
        WorkoutPreset(id: "200Calories", goal: .calories(kilocalories: 200), titleEN: "200 calories", titleZH: "200 卡路里", unitSystem: .any),
        WorkoutPreset(id: "300Calories", goal: .calories(kilocalories: 300), titleEN: "300 calories", titleZH: "300 卡路里", unitSystem: .any),
        WorkoutPreset(id: "400Calories", goal: .calories(kilocalories: 400), titleEN: "400 calories", titleZH: "400 卡路里", unitSystem: .any),
        WorkoutPreset(id: "500Calories", goal: .calories(kilocalories: 500), titleEN: "500 calories", titleZH: "500 卡路里", unitSystem: .any),
        WorkoutPreset(id: "600Calories", goal: .calories(kilocalories: 600), titleEN: "600 calories", titleZH: "600 卡路里", unitSystem: .any),
        WorkoutPreset(id: "700Calories", goal: .calories(kilocalories: 700), titleEN: "700 calories", titleZH: "700 卡路里", unitSystem: .any),
        WorkoutPreset(id: "800Calories", goal: .calories(kilocalories: 800), titleEN: "800 calories", titleZH: "800 卡路里", unitSystem: .any),
    ]

    public static func presets(for kind: WorkoutGoal.Kind, metric: Bool) -> [WorkoutPreset] {
        all.filter { p in
            guard p.goal.kind == kind else { return false }
            switch p.unitSystem {
            case .any: return true
            case .metric: return metric
            case .imperial: return !metric
            }
        }
    }
}

/// A finished workout, read back from HealthKit (`HKWorkout`).
public struct WorkoutRecord: Identifiable, Equatable, Codable, Sendable {
    public let id: String
    public let date: Date
    public let mode: WorkoutMode
    public let steps: Int
    public let duration: TimeInterval
    public let distanceKm: Double
    public let calories: Int
    public let goal: WorkoutGoal?

    public init(id: String, date: Date, mode: WorkoutMode, steps: Int, duration: TimeInterval,
                distanceKm: Double, calories: Int, goal: WorkoutGoal? = nil) {
        self.id = id
        self.date = date
        self.mode = mode
        self.steps = steps
        self.duration = duration
        self.distanceKm = distanceKm
        self.calories = calories
        self.goal = goal
    }

    public var goalReached: Bool? {
        goal?.isReached(elapsed: duration, distanceKm: distanceKm, calories: calories)
    }
}

/// "體能訓練總和" (user guide p.37).
public struct WorkoutTotals: Equatable, Sendable {
    public var count = 0
    public var totalDistanceKm = 0.0
    public var longestRunKm = 0.0
    public var totalDuration: TimeInterval = 0
    public var totalCalories = 0

    public init(_ records: [WorkoutRecord]) {
        for r in records {
            count += 1
            totalDistanceKm += max(0, r.distanceKm)
            totalDuration += max(0, r.duration)
            totalCalories += max(0, r.calories)
            if r.mode.isRun { longestRunKm = max(longestRunKm, r.distanceKm) }
        }
    }
}

/// Personal bests and totals from the workouts the app already keeps
/// (`TTrainer_Bests_Cntlr` / `TTrainer_Totals_Cntlr`, user guide p.37).
public struct WorkoutRecords: Equatable, Sendable {
    /// The stored workouts, newest first, so ties resolve to the newest workout.
    public let workouts: [WorkoutRecord]
    /// The farthest run; nil when no workout is a run.
    public let farthestRun: WorkoutRecord?
    /// The run with the longest duration; nil when no workout is a run.
    public let longestRun: WorkoutRecord?
    /// The workout that burned the most calories; nil when there are no workouts.
    public let mostCalories: WorkoutRecord?
    /// Fastest average pace over one mile (seconds), from runs that covered at
    /// least a mile. HealthKit keeps whole-workout totals, not splits, so a
    /// shorter run has no mile pace and is left out.
    public let fastestMilePace: TimeInterval?
    /// Fastest average pace over one kilometre (seconds), from runs that covered
    /// at least a kilometre.
    public let fastestKilometrePace: TimeInterval?
    /// Number of workouts, time, distance and calories.
    public let totals: WorkoutTotals

    public init(_ records: [WorkoutRecord]) {
        let ordered = records.sorted { a, b in
            a.date != b.date ? a.date > b.date : a.id < b.id
        }
        workouts = ordered
        totals = WorkoutTotals(records)

        let runs = ordered.filter(\.mode.isRun)
        func best(_ candidates: [WorkoutRecord], by value: (WorkoutRecord) -> Double) -> WorkoutRecord? {
            var result: WorkoutRecord?
            var bestValue = -Double.infinity
            for record in candidates {
                let v = value(record)
                if result == nil || v > bestValue {
                    result = record
                    bestValue = v
                }
            }
            return result
        }
        farthestRun = best(runs) { $0.distanceKm }
        longestRun = best(runs) { $0.duration }
        mostCalories = best(ordered) { Double($0.calories) }

        let mileKm = WorkoutPreset.mile
        var bestMile: TimeInterval?
        var bestKm: TimeInterval?
        for run in runs where run.distanceKm > 0 && run.duration > 0 {
            let pacePerKm = run.duration / run.distanceKm
            if run.distanceKm >= 1, bestKm.map({ pacePerKm < $0 }) ?? true {
                bestKm = pacePerKm
            }
            if run.distanceKm >= mileKm, bestMile.map({ pacePerKm * mileKm < $0 }) ?? true {
                bestMile = pacePerKm * mileKm
            }
        }
        fastestKilometrePace = bestKm
        fastestMilePace = bestMile
    }

    public var isEmpty: Bool { workouts.isEmpty }

    /// The history's date list: months, newest first, each with its workouts.
    public func months(calendar: Calendar = .current) -> [(month: Date, workouts: [WorkoutRecord])] {
        Dictionary(grouping: workouts) { calendar.dateInterval(of: .month, for: $0.date)?.start ?? $0.date }
            .sorted { $0.key > $1.key }
            .map { ($0.key, $0.value) }
    }
}

/// What the Fitness screens show. Every number comes from HealthKit or CoreMotion
/// through the app; nothing here makes up steps.
public struct FitnessState: Equatable, Sendable {
    /// Today's totals since midnight (HealthKit statistics).
    public var steps: Int = 0
    public var todayDistanceKm: Double = 0
    public var todayCalories: Int = 0
    public var dailyStepGoal: Int = 10_000
    public var healthAuthorized: Bool?

    public private(set) var mode: WorkoutMode = .walk
    public private(set) var goal: WorkoutGoal?
    public private(set) var isWorkoutActive: Bool = false
    /// Live workout values, written by the workout session.
    public var workoutElapsed: TimeInterval = 0
    public var workoutSteps: Int = 0
    public var distanceKm: Double = 0
    public var calories: Int = 0
    public var heartRate: Double?
    /// The goal was reached during this workout (announced once).
    public private(set) var goalReached = false

    /// Saved workouts, newest first (from HealthKit).
    public private(set) var history: [WorkoutRecord] = []
    /// The workout that just ended, for the summary.
    public private(set) var lastFinishedWorkout: WorkoutRecord?

    public init() {}

    public var stepGoalProgress: Double {
        dailyStepGoal > 0 ? min(1, Double(max(0, steps)) / Double(dailyStepGoal)) : 0
    }

    public var goalProgress: Double? {
        goal?.progress(elapsed: workoutElapsed, distanceKm: distanceKm, calories: calories)
    }

    public mutating func startWorkout(mode: WorkoutMode, goal: WorkoutGoal? = nil) {
        self.mode = mode
        self.goal = goal?.kind == mode.goalKind ? goal : nil
        workoutElapsed = 0
        workoutSteps = 0
        distanceKm = 0
        calories = 0
        heartRate = nil
        goalReached = false
        isWorkoutActive = true
    }

    /// Fresh live values; returns true the first time the goal is reached.
    @discardableResult
    public mutating func updateLive(elapsed: TimeInterval? = nil, steps: Int? = nil, distanceKm: Double? = nil,
                                    calories: Int? = nil, heartRate: Double? = nil) -> Bool {
        guard isWorkoutActive else { return false }
        if let elapsed { workoutElapsed = max(workoutElapsed, elapsed) }
        if let steps { workoutSteps = max(workoutSteps, steps) }
        if let distanceKm { self.distanceKm = max(self.distanceKm, distanceKm) }
        if let calories { self.calories = max(self.calories, calories) }
        if let heartRate { self.heartRate = heartRate }
        if let goal, !goalReached,
           goal.isReached(elapsed: workoutElapsed, distanceKm: self.distanceKm, calories: self.calories) {
            goalReached = true
            return true
        }
        return false
    }

    /// The session ended. `saved` is the workout as HealthKit stored it (nil when it
    /// was not saved, e.g. ended before any time passed).
    public mutating func finishWorkout(saved: WorkoutRecord?) {
        isWorkoutActive = false
        if let saved {
            lastFinishedWorkout = saved
            mergeHistory([saved])
        }
        workoutElapsed = 0
        workoutSteps = 0
        distanceKm = 0
        calories = 0
        heartRate = nil
        goal = nil
        goalReached = false
    }

    /// A session that failed to start.
    public mutating func cancelWorkout() {
        finishWorkout(saved: nil)
    }

    /// Records from HealthKit replace or add by id; newest first.
    public mutating func mergeHistory(_ records: [WorkoutRecord]) {
        var byID = Dictionary(history.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for r in records { byID[r.id] = r }
        history = byID.values.sorted { $0.date != $1.date ? $0.date > $1.date : $0.id < $1.id }
    }

    public mutating func setHistory(_ records: [WorkoutRecord]) {
        history = []
        mergeHistory(records)
    }
}

/// HealthKit step length and stride, as shown under Calibrate. A human step or stride
/// is well under 3 m; the watchOS simulator's synthetic workouts write values like
/// 70 m, which are left out rather than shown.
public enum StrideSanity {
    public static let plausibleMeters: ClosedRange<Double> = 0.2...3.0

    public static func accept(_ meters: Double?) -> Double? {
        meters.flatMap { plausibleMeters.contains($0) ? $0 : nil }
    }
}
