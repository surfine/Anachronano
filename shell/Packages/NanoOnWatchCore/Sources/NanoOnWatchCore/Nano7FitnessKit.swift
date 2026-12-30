import Foundation

// The nano 7 Fitness app's pure rules (iPhone app, docs/NANO7-PHONE-SKIN.md "日用 4：健身").
// Sources: the firmware's SilverDB strings and `Resources/TrainerTemplates/*.xml`
// (goal and voice-prompt schedule of every run), the voice packs in
// `Resources/Voices/` (phrase → clip tables), and the 2012/2015 user guide, chapter 7.
// Numbers come from HealthKit and Core Motion in the app; nothing here makes any up.

// MARK: - Units and the firmware's number formats

public enum Nano7DistanceUnit: String, Codable, CaseIterable, Sendable {
    case miles, kilometres

    public static let kmPerMile = 1.609344

    /// One unit in kilometres.
    public var kilometres: Double { self == .miles ? Self.kmPerMile : 1 }

    public func fromKilometres(_ km: Double) -> Double { km / kilometres }
    public func toKilometres(_ value: Double) -> Double { value * kilometres }

    /// The guide: distances in miles or kilometres; the nano's default follows the region.
    public static func `default`(usesMetric: Bool) -> Self { usesMetric ? .kilometres : .miles }
}

/// "Units of Measure": English (lb, ft/in) or Metric (kg, cm).
public enum Nano7MeasureSystem: String, Codable, CaseIterable, Sendable {
    case english, metric

    public static let kgPerPound = 0.45359237
    public static let cmPerInch = 2.54

    public static func `default`(usesMetric: Bool) -> Self { usesMetric ? .metric : .english }

    /// Weight shown in this system, rounded to whole units (firmware `%d kg` / `%d lbs`).
    public func weight(fromKilograms kg: Double) -> Int {
        Int((self == .metric ? kg : kg / Self.kgPerPound).rounded())
    }

    public func kilograms(fromWeight value: Int) -> Double {
        self == .metric ? Double(value) : Double(value) * Self.kgPerPound
    }

    /// Weight on the 0.5 dial. The firmware gives the half a separate string next to
    /// the whole units (`0x0dad0f79` ".5", `0x0dad0f7a` ".0") and formats the row with
    /// `%s kg` / `%s lbs` (0x0dad0f21 / 0f22). One half unit is 0.5 kg (metric) or
    /// 0.5 lb (English).
    public func weightHalfUnits(fromKilograms kg: Double) -> Int {
        let units = self == .metric ? kg : kg / Self.kgPerPound
        return Int((units * 2).rounded())
    }

    public func kilograms(fromHalfUnits half: Int) -> Double {
        let units = Double(half) / 2
        return self == .metric ? units : units * Self.kgPerPound
    }

    /// Whole units and whether the half shows, for the dial and `%s kg` / `%s lbs`.
    public func weightParts(halfUnits: Int) -> (whole: Int, half: Bool) {
        let h = max(0, halfUnits)
        return (h / 2, h % 2 == 1)
    }

    /// Height: centimetres, or feet and inches (firmware `%d ft %d in`).
    public func height(fromCentimetres cm: Double) -> (Int, Int) {
        switch self {
        case .metric: return (Int(cm.rounded()), 0)
        case .english:
            let inches = Int((cm / Self.cmPerInch).rounded())
            return (inches / 12, inches % 12)
        }
    }

    public func centimetres(feet: Int, inches: Int) -> Double {
        Double(feet * 12 + inches) * Self.cmPerInch
    }

    /// The dial's range: 50–500 lb / 23–227 kg; 3 ft–8 ft 11 in / 91–272 cm (inferred:
    /// no firmware table found, chosen to cover adults).
    public var weightRange: ClosedRange<Int> { self == .metric ? 23...227 : 50...500 }
    /// The same range in the 0.5 dial's half units (23.0–227.0 kg / 50.0–500.0 lb).
    public var weightRangeHalfUnits: ClosedRange<Int> { self == .metric ? 46...454 : 100...1000 }
    public var heightRangeCentimetres: ClosedRange<Int> { 91...272 }
}

public enum Nano7FitnessFormat {
    /// The firmware's C formats (`%s`, `%ld`, `%u`, `%02d`) through `String(format:)`:
    /// `%s` would read a C string, so it becomes `%@`.
    public static func c(_ format: String, _ args: CVarArg...) -> String {
        String(format: format.replacingOccurrences(of: "%s", with: "%@"), arguments: args)
    }

    /// The Walk page's big step count: at least three digits ("000", "007"; guide
    /// screenshots), no grouping separator (the LED face writes 2819 the same way).
    public static func bigSteps(_ steps: Int) -> String {
        String(format: "%03d", max(0, steps))
    }

    /// Duration in the firmware's minute/second marks: under an hour `short`
    /// (0x0dad0fce `%02d’%02d”`), else `long` (0x0dad0fcd `%02d:%02d’%02d”`;
    /// zh_TW `%02d’%02d:%02d”`, same argument order: hours, minutes, seconds).
    public static func duration(_ seconds: TimeInterval, short: String, long: String) -> String {
        let s = max(0, Int(seconds.isFinite ? seconds : 0))
        if s < 3600 { return c(short, Int32(s / 60), Int32(s % 60)) }
        return c(long, Int32(s / 3600), Int32(s / 60 % 60), Int32(s % 60))
    }

    /// Two decimals, as on the Walk page ("0.00").
    public static func distance(km: Double, unit: Nano7DistanceUnit) -> String {
        String(format: "%.2f", max(0, unit.fromKilometres(km)))
    }

    /// Minutes and seconds per unit, nil when there is no distance yet.
    public static func pace(seconds: TimeInterval, km: Double, unit: Nano7DistanceUnit) -> (minutes: Int, seconds: Int)? {
        let d = unit.fromKilometres(km)
        guard d > 0.01, seconds > 0, seconds.isFinite else { return nil }
        let per = Int((seconds / d).rounded())
        guard per < 100 * 60 else { return nil }
        return (per / 60, per % 60)
    }
}

// MARK: - Step totals by day, week, month and all time

/// "Swipe left to see your steps for the day, week, month and total" (guide p.33).
public struct Nano7StepPeriods: Equatable, Sendable {
    public var day = 0
    public var week = 0
    public var month = 0
    public var total = 0

    public init(day: Int = 0, week: Int = 0, month: Int = 0, total: Int = 0) {
        self.day = day
        self.week = week
        self.month = month
        self.total = total
    }

    /// `daily`: steps per calendar day (any time inside the day identifies it).
    /// Week and month are the calendar's current week and month containing `now`.
    public init(daily: [(date: Date, steps: Int)], now: Date, calendar: Calendar) {
        let today = calendar.startOfDay(for: now)
        let week = calendar.dateInterval(of: .weekOfYear, for: now)
        let month = calendar.dateInterval(of: .month, for: now)
        for (date, steps) in daily where steps > 0 {
            let start = calendar.startOfDay(for: date)
            guard start <= today else { continue }
            total += steps
            if start == today { day += steps }
            if let week, week.contains(start) { self.week += steps }
            if let month, month.contains(start) { self.month += steps }
        }
    }
}

/// Daily step goal progress (Settings › Walk › Daily Step Goal).
public struct Nano7DailyGoal: Equatable, Codable, Sendable {
    public var isOn: Bool
    public var steps: Int

    public init(isOn: Bool = false, steps: Int = 10_000) {
        self.isOn = isOn
        self.steps = steps
    }

    /// The dial's values: 1,000 to 50,000 in hundreds (inferred).
    public static let range = stride(from: 1_000, through: 50_000, by: 100).map { $0 }

    /// What the Walk page's DAILY GOAL shows: the goal, or 0 when none is set
    /// (guide screenshot: "DAILY GOAL 0").
    public var shown: Int { isOn ? steps : 0 }

    public func progress(steps today: Int) -> Double {
        guard isOn, steps > 0 else { return 0 }
        return min(1, Double(max(0, today)) / Double(steps))
    }

    /// True once when `today` crosses the goal (from below `before`).
    public func justReached(before: Int, after: Int) -> Bool {
        isOn && steps > 0 && before < steps && after >= steps
    }
}

/// Shown once a day when the day's steps cross the Daily Step Goal. The firmware has
/// no visual congratulation string (only the voice packs' "you've reached your goal
/// of …"), so the wording and one-per-day rule are inferred; the crossing itself is
/// `Nano7DailyGoal.justReached`.
public struct Nano7GoalPrompt: Equatable, Sendable {
    /// Start of the day the prompt was last shown (nil: not yet).
    public private(set) var lastDay: Date?

    public init(lastDay: Date? = nil) {
        self.lastDay = lastDay
    }

    public mutating func shouldPrompt(goal: Nano7DailyGoal, before: Int, after: Int,
                                      now: Date, calendar: Calendar) -> Bool {
        guard goal.justReached(before: before, after: after) else { return false }
        let day = calendar.startOfDay(for: now)
        guard lastDay != day else { return false }
        lastDay = day
        return true
    }
}

// MARK: - The walk session (pedometer on/off)

/// The nano counts steps only after Walk › Start, until Stop. The iPhone counts all
/// the time (HealthKit); the session here is the nano's on/off and its DURATION
/// (time tracked today).
public struct Nano7WalkSession: Equatable, Codable, Sendable {
    public private(set) var startedAt: Date?
    /// Seconds tracked earlier today and the day they belong to.
    public private(set) var trackedSeconds: TimeInterval = 0
    public private(set) var trackedDay: Date?

    public init() {}

    public var isOn: Bool { startedAt != nil }

    public mutating func start(at now: Date) {
        guard startedAt == nil else { return }
        startedAt = now
    }

    public mutating func stop(at now: Date, calendar: Calendar) {
        guard let start = startedAt else { return }
        add(from: start, to: now, calendar: calendar)
        startedAt = nil
    }

    /// Seconds tracked today, counting a running session from its start or midnight.
    public func duration(at now: Date, calendar: Calendar) -> TimeInterval {
        let today = calendar.startOfDay(for: now)
        var total = trackedDay == today ? trackedSeconds : 0
        if let start = startedAt {
            total += max(0, now.timeIntervalSince(max(start, today)))
        }
        return total
    }

    private mutating func add(from start: Date, to end: Date, calendar: Calendar) {
        let today = calendar.startOfDay(for: end)
        if trackedDay != today {
            trackedDay = today
            trackedSeconds = 0
        }
        trackedSeconds += max(0, end.timeIntervalSince(max(start, today)))
    }
}

// MARK: - Run templates (firmware `TrainerTemplates`)

/// One run template, as `extract_nano_assets.py` writes it to `Fitness/templates.json`.
public struct Nano7TrainerTemplate: Codable, Equatable, Sendable, Identifiable {
    public struct Prompt: Codable, Equatable, Sendable {
        public let trigger: String
        public let value: Double
        public let ids: [String]

        public init(trigger: String, value: Double, ids: [String]) {
            self.trigger = trigger
            self.value = value
            self.ids = ids
        }
    }

    public let id: String
    public let category: String
    public let sortHint: Int
    /// "sec", "km", "mi" or "cal".
    public let units: String
    public let goal: Double
    public let title: [String: String]
    public let shortTitle: [String: String]
    public let prompts: [Prompt]

    public init(id: String, category: String, sortHint: Int = 0, units: String, goal: Double,
                title: [String: String] = [:], shortTitle: [String: String] = [:], prompts: [Prompt]) {
        self.id = id
        self.category = category
        self.sortHint = sortHint
        self.units = units
        self.goal = goal
        self.title = title
        self.shortTitle = shortTitle
        self.prompts = prompts
    }

    public var kind: Nano7RunKind? {
        switch category {
        case "basic": .basic
        case "time": .time
        case "dist": .distance
        case "calorie": .calories
        default: nil
        }
    }

    /// The `Adjust*` templates carry the voice schedule of a Custom goal.
    public var isCustomBase: Bool { id.hasPrefix("Adjust") }

    /// Presets shown for `kind`: Time and Calorie all; Distance only the presets in the
    /// chosen unit plus Half Marathon and Marathon (sortHint 30), as the nano does.
    public static func presets(_ all: [Self], kind: Nano7RunKind, unit: Nano7DistanceUnit) -> [Self] {
        all.filter { t in
            guard t.kind == kind, kind != .basic, !t.isCustomBase, t.category != "heartrate" else { return false }
            if kind == .distance, t.sortHint != 30 {
                return t.units == (unit == .miles ? "mi" : "km")
            }
            return true
        }
        .sorted { ($0.sortHint, $0.goal) < ($1.sortHint, $1.goal) }
    }
}

public enum Nano7RunKind: String, Codable, CaseIterable, Sendable {
    case basic, time, distance, calories
}

/// A run's goal in the template's own units.
public struct Nano7RunGoal: Codable, Hashable, Sendable {
    public let kind: Nano7RunKind
    /// Seconds, distance in `unit`, or kilocalories; 0 for Basic.
    public let value: Double
    public let unit: Nano7DistanceUnit?
    /// The template it came from ("5k", "AdjustDist", "Basic").
    public let templateID: String

    public init(kind: Nano7RunKind, value: Double, unit: Nano7DistanceUnit? = nil, templateID: String) {
        self.kind = kind
        self.value = value
        self.unit = unit
        self.templateID = templateID
    }

    public init(template t: Nano7TrainerTemplate) {
        self.init(kind: t.kind ?? .basic, value: t.goal,
                  unit: t.units == "mi" ? .miles : t.units == "km" ? .kilometres : nil, templateID: t.id)
    }

    public static func custom(_ kind: Nano7RunKind, value: Double, unit: Nano7DistanceUnit?) -> Self {
        let id = switch kind {
        case .basic: "Basic"
        case .time: "AdjustTime"
        case .distance: "AdjustDist"
        case .calories: "AdjustCals"
        }
        return Self(kind: kind, value: value, unit: kind == .distance ? unit : nil, templateID: id)
    }

    /// Progress in the goal's units.
    public func achieved(elapsed: TimeInterval, km: Double, kcal: Double) -> Double {
        switch kind {
        case .basic: 0
        case .time: max(0, elapsed)
        case .distance: max(0, (unit ?? .kilometres).fromKilometres(km))
        case .calories: max(0, kcal)
        }
    }

    public func fraction(elapsed: TimeInterval, km: Double, kcal: Double) -> Double {
        guard kind != .basic, value > 0 else { return 0 }
        return min(1, achieved(elapsed: elapsed, km: km, kcal: kcal) / value)
    }

    /// The HealthKit metadata form shared with the watch (`WorkoutGoal`, distances in km).
    public var workoutGoal: WorkoutGoal? {
        switch kind {
        case .basic: nil
        case .time: .time(seconds: value)
        case .distance: .distance(kilometres: (unit ?? .kilometres).toKilometres(value))
        case .calories: .calories(kilocalories: Int(value.rounded()))
        }
    }
}

/// Which prompts are due as a run goes on: `atN*` once when the progress reaches the
/// value, `everyN*` at each whole multiple (up to the goal, which has its own
/// prompt). Progress units: `*secs` seconds, `*dist` the template's distance unit,
/// `*calr` kilocalories. Firmware schedule; the "up to the goal" cut is inferred.
public struct Nano7PromptSchedule: Equatable, Sendable {
    public let prompts: [Nano7TrainerTemplate.Prompt]
    public let goal: Double
    private var fired: Set<String> = []

    public init(template: Nano7TrainerTemplate) {
        prompts = template.prompts
        goal = template.goal
    }

    public static func measure(of trigger: String) -> String? {
        if trigger.hasSuffix("secs") { return "time" }
        if trigger.hasSuffix("dist") { return "dist" }
        if trigger.hasSuffix("calr") { return "cal" }
        return nil
    }

    /// Prompt IDs that became due, in schedule order. `progress` maps "time"/"dist"/"cal".
    public mutating func due(progress: [String: Double]) -> [String] {
        var out: [String] = []
        for (i, p) in prompts.enumerated() {
            guard let m = Self.measure(of: p.trigger), let now = progress[m], p.value > 0 else { continue }
            if p.trigger.hasPrefix("at") {
                let key = "\(i)"
                if now + 1e-9 >= p.value, !fired.contains(key) {
                    fired.insert(key)
                    out += p.ids
                }
            } else if p.trigger.hasPrefix("every") {
                // Multiples strictly below the goal (the goal has its own prompt).
                let count = goal > 0 && now + 1e-9 >= goal
                    ? Int((goal / p.value - 1e-9).rounded(.up)) - 1
                    : Int((now + 1e-9) / p.value)
                guard count >= 1 else { continue }
                for k in 1...count {
                    let key = "\(i)#\(k)"
                    if !fired.contains(key) {
                        fired.insert(key)
                        out += p.ids
                    }
                }
            }
        }
        return out
    }

    /// The onStop list (end and summary prompts).
    public var onStop: [String] {
        prompts.filter { $0.trigger == "onStop" }.flatMap(\.ids)
    }
}

// MARK: - The workout's state machine

/// Run states: Start Workout → running; the play/pause button or the screen's ❚❚
/// pauses (guide p.35), Resume continues, End Workout ends (from running or paused).
public struct Nano7WorkoutMachine: Equatable, Sendable {
    public enum State: Equatable, Sendable { case idle, running, paused, ended }
    public enum Event: Equatable, Sendable { case start, pause, resume, playPause, end }
    /// What the voice says on the change (firmware phrases).
    public enum Cue: String, Equatable, Sendable {
        case beginning = "beginning workout"
        case pausing = "pausing workout"
        case resuming = "Resuming workout"
        case stopping = "workout completed"
    }

    public private(set) var state: State = .idle
    public private(set) var startedAt: Date?
    public private(set) var pausedAt: Date?
    public private(set) var pausedTotal: TimeInterval = 0
    public private(set) var endedAt: Date?

    public init() {}

    /// Applies an event; returns the cue to speak, nil when the event does nothing here.
    @discardableResult
    public mutating func handle(_ event: Event, at now: Date) -> Cue? {
        switch (state, event) {
        case (.idle, .start):
            state = .running
            startedAt = now
            return .beginning
        case (.running, .pause), (.running, .playPause):
            state = .paused
            pausedAt = now
            return .pausing
        case (.paused, .resume), (.paused, .playPause):
            pausedTotal += max(0, now.timeIntervalSince(pausedAt ?? now))
            pausedAt = nil
            state = .running
            return .resuming
        case (.running, .end), (.paused, .end):
            if let p = pausedAt { pausedTotal += max(0, now.timeIntervalSince(p)) }
            pausedAt = nil
            endedAt = now
            state = .ended
            return .stopping
        default:
            return nil
        }
    }

    /// Active time: from start, without pauses.
    public func elapsed(at now: Date) -> TimeInterval {
        guard let start = startedAt else { return 0 }
        let end = endedAt ?? pausedAt ?? now
        return max(0, end.timeIntervalSince(start) - pausedTotal)
    }
}

// MARK: - No activity detected (auto-pause)

/// "No activity detected. Workout has been paused" (SilverDB 0x0dad0f2a).
///
/// The firmware's own rule and threshold are not in any readable file, so the detection
/// rule here is **inferred**: a running workout is idle once neither the step count nor
/// the distance has grown for `threshold` seconds. A new step or at least 1 m
/// (`minimumKm`) counts as activity and restarts the idle time. The app feeds the live
/// values once a second; Resume starts a fresh idle count.
public struct Nano7ActivityMonitor: Equatable, Sendable {
    /// Inferred: 10 seconds without a new step or metre.
    public static let defaultThreshold: TimeInterval = 10
    /// Movement is at least one metre (0.001 km) of new distance.
    public static let minimumKm: Double = 0.001

    public private(set) var steps: Int
    public private(set) var km: Double
    public private(set) var lastActive: Date
    public var threshold: TimeInterval

    public init(steps: Int = 0, km: Double = 0, at now: Date, threshold: TimeInterval = defaultThreshold) {
        self.steps = steps
        self.km = km
        self.lastActive = now
        self.threshold = threshold
    }

    /// Feeds the live totals; true when the workout has been idle for `threshold`.
    public mutating func pauseDue(steps: Int, km: Double, at now: Date) -> Bool {
        if steps > self.steps || km >= self.km + Self.minimumKm - 1e-9 {
            self.steps = max(steps, self.steps)
            self.km = max(km, self.km)
            lastActive = now
            return false
        }
        guard now > lastActive else { return false }
        return now.timeIntervalSince(lastActive) >= threshold
    }

    /// Resume: a fresh idle count from the current totals.
    public mutating func reset(steps: Int, km: Double, at now: Date) {
        self.steps = steps
        self.km = km
        lastActive = now
    }
}

// MARK: - Personal bests and totals

public struct Nano7PersonalBest: Equatable, Sendable, Identifiable {
    public let id: String
    public let km: Double
    /// Firmware string for the name.
    public let stringKey: UInt32
    public let fallback: String
    public var seconds: TimeInterval?
    public var date: Date?

    /// "Personal Bests lists your best times for different running distances, from
    /// 1 km to marathon" (guide p.36). Names: SilverDB 0x0dad0f6d–0f74 (1K, 3K, 10K,
    /// 1 mile, 2 miles, 5 miles, Half Marathon, Marathon); 5K has no name there but is a
    /// firmware preset ("5k" template) and an attaboy congratulation, so it is listed
    /// too (inferred), named by the template. Order by distance (inferred).
    public static let distances: [(id: String, km: Double, key: UInt32, fallback: String)] = [
        ("1K", 1, 0x0dad_0f6d, "1K"),
        ("1mi", Nano7DistanceUnit.kmPerMile, 0x0dad_0f70, "1 mile"),
        ("3K", 3, 0x0dad_0f6e, "3K"),
        ("2mi", 2 * Nano7DistanceUnit.kmPerMile, 0x0dad_0f71, "2 miles"),
        ("5K", 5, 0, "5K"),
        ("5mi", 5 * Nano7DistanceUnit.kmPerMile, 0x0dad_0f72, "5 miles"),
        ("10K", 10, 0x0dad_0f6f, "10K"),
        ("half", 13.109375 * Nano7DistanceUnit.kmPerMile, 0x0dad_0f73, "Half Marathon"),
        ("marathon", 26.21875 * Nano7DistanceUnit.kmPerMile, 0x0dad_0f74, "Marathon"),
    ]

    /// Best time per distance over runs that covered it. HealthKit keeps a workout's
    /// totals, not its splits, so a run's time for a distance is its average pace times
    /// the distance (the nano used its own split log).
    public static func compute(_ records: [WorkoutRecord]) -> [Nano7PersonalBest] {
        distances.map { d in
            var best = Nano7PersonalBest(id: d.id, km: d.km, stringKey: d.key, fallback: d.fallback)
            for r in records where r.mode.isRun && r.distanceKm + 1e-6 >= d.km && r.duration > 0 {
                let t = r.duration * d.km / r.distanceKm
                if best.seconds.map({ t < $0 }) ?? true {
                    best.seconds = t
                    best.date = r.date
                }
            }
            return best
        }
    }

    /// Distances where `new` beat every earlier run (for the attaboy congratulation).
    public static func newBests(_ new: WorkoutRecord, before: [WorkoutRecord]) -> [String] {
        let old = compute(before.filter { $0.id != new.id })
        let now = compute(before.filter { $0.id != new.id } + [new])
        return zip(old, now).compactMap { o, n in
            n.date == new.date && n.seconds != nil && n.seconds != o.seconds ? n.id : nil
        }
    }
}

/// "Workout Totals": workouts, furthest run, run distance, time, calories, steps
/// (SilverDB 0x0dad0f67–0f6c).
public struct Nano7WorkoutTotals: Equatable, Sendable {
    public var workouts = 0
    public var furthestKm = 0.0
    public var runKm = 0.0
    public var seconds: TimeInterval = 0
    public var calories = 0
    public var steps = 0

    public init(_ records: [WorkoutRecord]) {
        for r in records {
            workouts += 1
            seconds += max(0, r.duration)
            calories += max(0, r.calories)
            steps += max(0, r.steps)
            if r.mode.isRun {
                runKm += max(0, r.distanceKm)
                furthestKm = max(furthestKm, r.distanceKm)
            }
        }
    }
}

/// History › months (newest first), each with its workouts newest first.
public enum Nano7HistoryGrouping {
    public static func months(_ records: [WorkoutRecord], calendar: Calendar) -> [(month: Date, records: [WorkoutRecord])] {
        let groups = Dictionary(grouping: records) { calendar.dateInterval(of: .month, for: $0.date)?.start ?? $0.date }
        return groups.keys.sorted(by: >).map { m in (m, groups[m]!.sorted { $0.date > $1.date }) }
    }
}

// MARK: - Calibration

/// "Walk or run at least a quarter mile (0.4 km), end the workout, then tap Calibrate"
/// (guide p.35). You enter the real distance; later distances are scaled by the
/// ratio, kept apart for walking and running pace. Reset Calibration clears one.
public struct Nano7Calibration: Equatable, Codable, Sendable {
    public var walkFactor: Double?
    public var runFactor: Double?

    public init(walkFactor: Double? = nil, runFactor: Double? = nil) {
        self.walkFactor = walkFactor
        self.runFactor = runFactor
    }

    public static let minimumKm = 0.4
    /// A factor outside this range is a typo, not a stride.
    public static let plausible: ClosedRange<Double> = 0.5...2.0

    public static func canCalibrate(measuredKm: Double) -> Bool { measuredKm >= minimumKm }

    /// Walking or running pace: slower than 9 min/km counts as a walk (inferred; the
    /// firmware's threshold is not in any readable file).
    public static func isWalkPace(seconds: TimeInterval, km: Double) -> Bool {
        guard km > 0 else { return true }
        return seconds / km > 9 * 60
    }

    /// Applies "the real distance was `actualKm`"; false if not allowed or implausible.
    @discardableResult
    public mutating func calibrate(measuredKm: Double, actualKm: Double, seconds: TimeInterval) -> Bool {
        guard Self.canCalibrate(measuredKm: measuredKm), actualKm > 0 else { return false }
        let old = Self.isWalkPace(seconds: seconds, km: measuredKm) ? walkFactor : runFactor
        // `measuredKm` is already scaled by the old factor; the new one replaces it.
        let raw = measuredKm / (old ?? 1)
        let f = actualKm / raw
        guard Self.plausible.contains(f) else { return false }
        if Self.isWalkPace(seconds: seconds, km: measuredKm) { walkFactor = f } else { runFactor = f }
        return true
    }

    public func apply(rawKm: Double, seconds: TimeInterval) -> Double {
        let f = (Self.isWalkPace(seconds: seconds, km: rawKm) ? walkFactor : runFactor) ?? 1
        return rawKm * f
    }

    public var isCalibrated: Bool { walkFactor != nil || runFactor != nil }
}

// MARK: - Settings (Fitness › ⓘ)

public enum Nano7SpokenVoice: String, Codable, CaseIterable, Sendable {
    case male, female, off
}

public struct Nano7PowerSong: Codable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var isPlaylist: Bool

    public init(id: String, title: String, isPlaylist: Bool) {
        self.id = id
        self.title = title
        self.isPlaylist = isPlaylist
    }
}

/// What the Workout Music screen offers (SilverDB 0x0dad0f35–0f3d). Radio, Genius
/// Mixes, Podcasts and Audiobooks are hidden: the iPhone app has no such libraries.
public enum Nano7WorkoutMusic: Codable, Equatable, Sendable {
    case nowPlaying
    case playlist(id: String, title: String)
    case shuffleSongs
    case none
}

/// A workout set up on the nano, kept for "My Workouts" (guide p.34).
public struct Nano7SavedWorkout: Codable, Equatable, Sendable, Identifiable {
    public var goal: Nano7RunGoal
    public var music: Nano7WorkoutMusic

    public init(goal: Nano7RunGoal, music: Nano7WorkoutMusic) {
        self.goal = goal
        self.music = music
    }

    public var id: String { "\(goal.templateID)|\(goal.value)|\(goal.unit?.rawValue ?? "")" }

    /// Newest first, one entry per goal, at most `limit` (inferred).
    public static func remember(_ w: Self, in list: [Self], limit: Int = 20) -> [Self] {
        Array(([w] + list.filter { $0.id != w.id }).prefix(limit))
    }

    /// The firmware's name: "%ld Min Workout", "%ld Hr %ld Min Workout", "%sK Workout",
    /// "%s Mi Workout", "%ld Cal Workout" (0x0dad0ea3–0eb1); `string` looks up SilverDB.
    public func title(_ string: (UInt32, String) -> String) -> String {
        let g = goal
        switch g.kind {
        case .basic:
            return string(0x0dad_0e9d, "Basic")
        case .time:
            let m = Int((g.value / 60).rounded())
            if m < 60 { return Nano7FitnessFormat.c(string(0x0dad_0ea4, "%ld Min Workout"), m) }
            if m % 60 == 0 { return Nano7FitnessFormat.c(string(0x0dad_0ea5, "%ld Hour Workout"), m / 60) }
            return Nano7FitnessFormat.c(string(0x0dad_0ea3, "%ld Hr %ld Min Workout"), m / 60, m % 60)
        case .distance:
            let v = Self.number(g.value)
            if g.unit == .miles {
                return v == "1" ? string(0x0dad_0eaa, "1 Mi Workout") : Nano7FitnessFormat.c(string(0x0dad_0ea9, "%s Mi Workout"), v)
            }
            return v == "1" ? string(0x0dad_0eae, "1K Workout") : Nano7FitnessFormat.c(string(0x0dad_0ead, "%sK Workout"), v)
        case .calories:
            return Nano7FitnessFormat.c(string(0x0dad_0eb1, "%ld Cal Workout"), Int(g.value.rounded()))
        }
    }

    /// 5 → "5", 2.5 → "2.5", 13.109375 → "13.11".
    public static func number(_ v: Double) -> String {
        let r = (v * 100).rounded() / 100
        if r == r.rounded() { return String(Int(r)) }
        var s = String(format: "%.2f", r)
        while s.hasSuffix("0") { s.removeLast() }
        return s
    }
}

public struct Nano7FitnessSettings: Codable, Equatable, Sendable {
    public static let defaultsKey = "nano7.fitness.settings"

    public var weightKg: Double?
    public var heightCm: Double?
    public var measure: Nano7MeasureSystem
    public var distance: Nano7DistanceUnit
    public var dailyGoal = Nano7DailyGoal()
    public var voice: Nano7SpokenVoice = .male
    public var powerSong: Nano7PowerSong?
    public var calibration = Nano7Calibration()
    public var walk = Nano7WalkSession()
    public var savedWorkouts: [Nano7SavedWorkout] = []
    /// Fitness asked for Health access once (only on first open of Fitness).
    public var askedHealth = false

    public init(usesMetric: Bool) {
        measure = .default(usesMetric: usesMetric)
        distance = .default(usesMetric: usesMetric)
    }
}

// MARK: - Spoken feedback scripts

/// Builds the phrase keys (the English half of the firmware's `PhraseString`) for a
/// prompt in English (ENUS) or Mandarin (ZHCN: the firmware's only Chinese voice).
/// `-1` positions of the firmware phrases are where these numbers go; the sentence
/// shapes follow the phrase strings ("[x km mi m] to go", "已完成了 [x]"). Which
/// number-word variant the firmware picks (the "(final)" and tone forms) is inferred.
public enum Nano7VoiceScript {
    public enum Language: Sendable { case english, mandarin }

    public struct Context: Sendable {
        public var goal: Nano7RunGoal
        public var unit: Nano7DistanceUnit
        public var elapsed: TimeInterval
        public var km: Double
        public var kcal: Double
        public var averageHeartRate: Double?

        public init(goal: Nano7RunGoal, unit: Nano7DistanceUnit, elapsed: TimeInterval, km: Double, kcal: Double,
                    averageHeartRate: Double? = nil) {
            self.goal = goal
            self.unit = unit
            self.elapsed = elapsed
            self.km = km
            self.kcal = kcal
            self.averageHeartRate = averageHeartRate
        }

        var goalUnit: Nano7DistanceUnit { goal.unit ?? unit }
    }

    // MARK: Numbers

    static let ones = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
                       "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen",
                       "nineteen"]
    static let tens = ["", "", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety"]

    /// Whole number words; the last word takes its "(final)" form when `final`.
    public static func integer(_ n: Int, _ lang: Language, final: Bool = false) -> [String] {
        let n = max(0, min(n, 99_999))
        var words = lang == .english ? englishInteger(n) : mandarinInteger(n)
        if final, lang == .english, let last = words.last, last != "point" {
            words[words.count - 1] = last + " (final)"
        }
        return words
    }

    private static func englishInteger(_ n: Int) -> [String] {
        if n < 20 { return [ones[n]] }
        if n < 100 { return [tens[n / 10]] + (n % 10 == 0 ? [] : [ones[n % 10]]) }
        if n < 1000 { return [ones[n / 100], "hundred"] + (n % 100 == 0 ? [] : englishInteger(n % 100)) }
        return englishInteger(n / 1000) + ["thousand"] + (n % 1000 == 0 ? [] : englishInteger(n % 1000))
    }

    /// 2 before 百/千/万 is 两 ("two-alternate-third-tone"); a gap is 零; 1x after a
    /// hundred is 一十 ("(one hundred) ten").
    private static func mandarinInteger(_ n: Int) -> [String] {
        if n < 20 { return [ones[n]] }
        if n < 100 { return [tens[n / 10]] + (n % 10 == 0 ? [] : [ones[n % 10]]) }
        let units: [(Int, String)] = [(10_000, "ten thousand"), (1000, "thousand"), (100, "hundred")]
        var out: [String] = []
        var rest = n
        var gap = false
        for (size, word) in units where rest >= size || !out.isEmpty {
            let d = rest / size
            rest %= size
            if d == 0 { gap = true; continue }
            if gap { out.append("zero"); gap = false }
            out += [d == 2 ? "two-alternate-third-tone" : ones[d], word]
        }
        if rest == 0 { return out }
        if gap || rest < 10 { out.append("zero") }
        if rest < 10 { return out + [ones[rest]] }
        if rest < 20 { return out + ["(one hundred) ten"] + (rest == 10 ? [] : [ones[rest - 10]]) }
        return out + [tens[rest / 10]] + (rest % 10 == 0 ? [] : [ones[rest % 10]])
    }

    /// Up to two decimals, trailing zeros dropped: 2.5 → two point five.
    public static func decimal(_ v: Double, _ lang: Language) -> [String] {
        let r = (max(0, v) * 100).rounded() / 100
        let whole = Int(r)
        var frac = Int(((r - Double(whole)) * 100).rounded())
        var words = integer(whole, lang)
        guard frac > 0 else { return words }
        var digits = [frac / 10, frac % 10]
        if frac % 10 == 0 { digits = [frac / 10]; frac /= 10 }
        words.append("point")
        words += digits.map { ones[$0] }
        return words
    }

    // MARK: Units

    static func distanceUnit(_ u: Nano7DistanceUnit, plural: Bool, _ lang: Language) -> String {
        switch (u, lang) {
        case (.kilometres, .english): plural ? "kilometers" : "kilometer"
        case (.miles, .english): plural ? "miles" : "mile"
        case (.kilometres, .mandarin): "kilometer"
        case (.miles, .mandarin): "mile"
        }
    }

    static func time(_ seconds: TimeInterval, _ lang: Language) -> [String] {
        let s = max(0, Int(seconds.rounded()))
        let h = s / 3600, m = s / 60 % 60, sec = s % 60
        var out: [String] = []
        func part(_ v: Int, _ one: String, _ many: String) {
            guard v > 0 else { return }
            out += integer(v, lang) + [lang == .english ? (v == 1 ? one : many) : one]
        }
        part(h, "hour", "hours")
        part(m, "minute", "minutes")
        part(sec, "second", "seconds")
        if out.isEmpty { out = integer(0, lang) + [lang == .english ? "seconds" : "second"] }
        return out
    }

    // MARK: Prompts

    /// The phrase keys for one prompt ID (`vpHalf`, `vpDistRem`, …); empty when the
    /// prompt has nothing to say (heart rate without a monitor, on-demand prompts).
    public static func script(_ id: String, _ c: Context, _ lang: Language) -> [String] {
        let en = lang == .english
        let u = c.goalUnit
        let distDone = u.fromKilometres(c.km)
        switch id {
        case "vpHalf": return ["halfway point"]
        case "vpGoal":
            switch c.goal.kind {
            case .calories:
                let n = integer(Int(c.goal.value.rounded()), lang)
                return en ? ["you’ve reached your goal of burning"] + n + ["calories"]
                    : ["you’ve reached (%d miles of your goal)"] + n + ["calorie", "(you’ve reached %d calories) of burning"]
            case .distance:
                let n = decimal(c.goal.value, lang)
                return (en ? ["you’ve reached your goal of"] : ["you’ve reached (%d miles of your goal)"]) + n
                    + [distanceUnit(u, plural: c.goal.value != 1, lang)]
                    + (en ? [] : ["(you’ve reached %d miles) of your goal"])
            case .time:
                return (en ? ["you’ve reached your goal of"] : ["you’ve reached (%d miles of your goal)"])
                    + time(c.goal.value, lang) + (en ? [] : ["(you’ve reached %d miles) of your goal"])
            case .basic: return []
            }
        case "vpDistRem":
            let left = max(0, c.goal.value - distDone)
            if en, abs(left - 1) < 0.005 { return [u == .miles ? "one mile to go" : "one kilometer to go"] }
            return en ? decimal(left, lang) + [u == .miles ? "miles to go" : "kilometers to go"]
                : ["to go (% mile)"] + decimal(left, lang) + [distanceUnit(u, plural: true, lang)]
        case "vpTimeRem":
            let minutes = max(0, Int(((c.goal.value - c.elapsed) / 60).rounded()))
            if en, minutes == 1 { return ["one minute remaining"] }
            return en ? integer(minutes, lang) + ["minutes remaining"] : ["remaining"] + integer(minutes, lang) + ["minute"]
        case "vpCalRem":
            let left = max(0, Int((c.goal.value - c.kcal).rounded()))
            if en, left == 1 { return ["one calorie to go"] }
            return en ? integer(left, lang) + ["calories to go"] : ["calories to go"] + integer(left, lang)
        case "vpDistContext":
            let done = (distDone * 100).rounded() / 100
            if en, abs(done - 1) < 0.005 { return [u == .miles ? "one mile completed" : "one kilometer completed"] }
            return en ? decimal(done, lang) + [u == .miles ? "miles completed" : "kilometers completed"]
                : ["completed (plur)"] + decimal(done, lang) + [distanceUnit(u, plural: true, lang)]
        case "vpTimeContext":
            let minutes = Int((c.elapsed / 60).rounded())
            if en, minutes == 1 { return ["one minute completed"] }
            return en ? integer(minutes, lang) + ["minutes completed"] : ["completed (plur)"] + integer(minutes, lang) + ["minute"]
        case "vpCalContext", "vpSummaryCal":
            let n = Int(c.kcal.rounded())
            if en { return n == 1 ? ["one calorie burned"] : integer(n, lang) + ["calories Burned"] }
            return ["already burned (%d calories)"] + integer(n, lang) + ["calorie"]
        case "vpSummaryDist":
            let d = u.fromKilometres(c.km)
            return ["workout distance"] + decimal(d, lang) + [distanceUnit(u, plural: d != 1, lang)]
        case "vpSummaryTime":
            return ["workout time"] + time(c.elapsed, lang)
        case "vpSummaryPace":
            guard let p = Nano7FitnessFormat.pace(seconds: c.elapsed, km: c.km, unit: u) else { return [] }
            if en {
                // "five oh nine per kilometer": the firmware has "oh one"…"oh nine".
                let secs = p.seconds == 0 ? [] : p.seconds < 10 ? ["oh " + ones[p.seconds]] : integer(p.seconds, lang)
                return ["average pace"] + integer(p.minutes, lang) + secs
                    + [u == .miles ? "per mile" : "per kilometer"]
            }
            return ["average pace", u == .miles ? "every mile (%d)" : "every kilometer (%d)"]
                + integer(p.minutes, lang) + ["minute"] + (p.seconds == 0 ? [] : integer(p.seconds, lang) + ["second"])
        case "vpSummaryHeartRate":
            guard let hr = c.averageHeartRate, hr > 0 else { return [] }
            return en ? ["average heart rate"] + integer(Int(hr.rounded()), lang) + ["beats per minute"]
                : ["average heart rate is per minute"] + integer(Int(hr.rounded()), lang) + ["beat"]
        case "vpEnd": return ["workout completed"]
        default:
            // The fixed final-rush phrases.
            let fixed: [String: String] = [
                "vpFinalRushDistRem400": "400 meters to go", "vpFinalRushDistRem300": "300 meters to go",
                "vpFinalRushDistRem200": "200 meters to go", "vpFinalRushDistRem100": "100 meters to go",
                "vpFinalRushTimeRem4": "four minutes remaining", "vpFinalRushTimeRem3": "three minutes remaining",
                "vpFinalRushTimeRem2": "two minutes remaining", "vpFinalRushTimeRem1": "one minute remaining",
                "vpFinalRushCalRem80": "80 calories to go", "vpFinalRushCalRem60": "60 calories to go",
                "vpFinalRushCalRem40": "40 calories to go", "vpFinalRushCalRem30": "30 calories to go",
                "vpFinalRushCalRem20": "20 calories to go", "vpFinalRushCalRem10": "10 calories to go",
            ]
            return fixed[id].map { [$0] } ?? []
        }
    }

    /// The attaboy congratulation for a new personal best (attaboy voice packs).
    public static func attaboy(personalBest id: String) -> String? {
        switch id {
        case "1mi": "congratulations, you have just recorded your fastest mile"
        case "5K": "congratulations, you have just recorded a new personal best for the 5K"
        case "10K": "congratulations, you have just recorded a new personal best for the 10K"
        case "half": "congratulations, you just recorded a new personal best for the half marathon"
        case "marathon": "congratulations, you just recorded a new personal best for the marathon"
        default: nil
        }
    }
}
