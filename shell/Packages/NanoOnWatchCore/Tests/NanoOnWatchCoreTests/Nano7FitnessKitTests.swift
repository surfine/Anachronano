import Foundation
import Testing
@testable import NanoOnWatchCore

private let utc: Calendar = {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "UTC")!
    c.firstWeekday = 1 // Sunday
    return c
}()

private func day(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 12) -> Date {
    utc.date(from: DateComponents(year: y, month: m, day: d, hour: h))!
}

private func run(_ id: String, km: Double, minutes: Double, on date: Date = day(2026, 12, 1), mode: WorkoutMode = .runBasic,
                 kcal: Int = 0, steps: Int = 0) -> WorkoutRecord {
    WorkoutRecord(id: id, date: date, mode: mode, steps: steps, duration: minutes * 60, distanceKm: km, calories: kcal)
}

/// The 5K template as the firmware writes it (`TrainerTemplates/5k.xml`).
private let fiveK = Nano7TrainerTemplate(
    id: "5k", category: "dist", sortHint: 10, units: "km", goal: 5,
    prompts: [
        .init(trigger: "onDem", value: 0, ids: ["vpOnDemandDist"]),
        .init(trigger: "everyNdist", value: 1, ids: ["vpDistContext"]),
        .init(trigger: "atNdist", value: 2.5, ids: ["vpHalf", "vpDistRem"]),
        .init(trigger: "atNdist", value: 4.6, ids: ["vpFinalRushDistRem400"]),
        .init(trigger: "atNdist", value: 5, ids: ["vpGoal"]),
        .init(trigger: "onStop", value: 0, ids: ["vpEnd", "vpSummaryDist"]),
    ])

@Suite("nano 7 fitness: units and formats")
struct Nano7FitnessUnitTests {
    @Test("Miles and kilometres convert both ways")
    func distance() {
        #expect(abs(Nano7DistanceUnit.miles.fromKilometres(1.609344) - 1) < 1e-9)
        #expect(abs(Nano7DistanceUnit.miles.toKilometres(26.21875) - 42.195) < 0.001)
        #expect(Nano7DistanceUnit.kilometres.fromKilometres(5) == 5)
        #expect(Nano7FitnessFormat.distance(km: 1.609344, unit: .miles) == "1.00")
        #expect(Nano7FitnessFormat.distance(km: -3, unit: .kilometres) == "0.00")
    }

    @Test("Weight and height round-trip through English and metric")
    func bodyUnits() {
        #expect(Nano7MeasureSystem.english.weight(fromKilograms: 68) == 150)
        #expect(Nano7MeasureSystem.metric.weight(fromKilograms: 68.4) == 68)
        let kg = Nano7MeasureSystem.english.kilograms(fromWeight: 150)
        #expect(Nano7MeasureSystem.english.weight(fromKilograms: kg) == 150)
        let (ft, inch) = Nano7MeasureSystem.english.height(fromCentimetres: 180)
        #expect(ft == 5 && inch == 11)
        #expect(abs(Nano7MeasureSystem.english.centimetres(feet: 5, inches: 11) - 180.34) < 1e-9)
    }

    @Test("Durations use the firmware's marks; an hour switches to the long form")
    func durations() {
        let short = "%02d’%02d”", long = "%02d:%02d’%02d”"
        #expect(Nano7FitnessFormat.duration(31, short: short, long: long) == "00’31”")
        #expect(Nano7FitnessFormat.duration(3599, short: short, long: long) == "59’59”")
        #expect(Nano7FitnessFormat.duration(3723, short: short, long: long) == "01:02’03”")
        #expect(Nano7FitnessFormat.duration(.nan, short: short, long: long) == "00’00”")
        #expect(Nano7FitnessFormat.bigSteps(7) == "007")
        #expect(Nano7FitnessFormat.bigSteps(12345) == "12345")
        #expect(Nano7FitnessFormat.c("%s km", "2.5") == "2.5 km")
    }

    @Test("Pace per unit; none without distance")
    func pace() {
        let p = Nano7FitnessFormat.pace(seconds: 25 * 60, km: 5, unit: .kilometres)
        #expect(p?.minutes == 5 && p?.seconds == 0)
        let mi = Nano7FitnessFormat.pace(seconds: 600, km: 1.609344, unit: .miles)
        #expect(mi?.minutes == 10 && mi?.seconds == 0)
        #expect(Nano7FitnessFormat.pace(seconds: 60, km: 0, unit: .kilometres) == nil)
    }
}

@Suite("nano 7 fitness: steps by day, week, month")
struct Nano7StepPeriodTests {
    @Test("Day, week, month and total add the right days")
    func periods() {
        // Wed 2026-12-16 is "now"; the week (Sunday first) starts on 13 December.
        let daily: [(Date, Int)] = [
            (day(2026, 12, 16, 8), 4000), (day(2026, 12, 16, 20), 1000), // today, two samples
            (day(2026, 12, 13), 3000),   // Sunday, this week
            (day(2026, 12, 12), 2000),   // Saturday, last week, this month
            (day(2026, 11, 30), 500),    // last month
            (day(2026, 12, 17), 9999),   // tomorrow: ignored
        ]
        let p = Nano7StepPeriods(daily: daily.map { (date: $0.0, steps: $0.1) }, now: day(2026, 12, 16, 15), calendar: utc)
        #expect(p == Nano7StepPeriods(day: 5000, week: 8000, month: 10000, total: 10500))
    }

    @Test("A week across the month boundary still counts its earlier days")
    func weekAcrossMonths() {
        let daily = [(date: day(2026, 11, 29), steps: 700), (date: day(2026, 12, 1), steps: 300)]
        let p = Nano7StepPeriods(daily: daily, now: day(2026, 12, 2), calendar: utc)
        #expect(p.week == 1000)
        #expect(p.month == 300)
    }

    @Test("Daily goal: shown as 0 when off; reached once on the crossing")
    func dailyGoal() {
        var g = Nano7DailyGoal()
        #expect(g.shown == 0 && g.progress(steps: 5000) == 0)
        g.isOn = true
        g.steps = 8000
        #expect(g.shown == 8000)
        #expect(g.progress(steps: 4000) == 0.5)
        #expect(g.progress(steps: 9000) == 1)
        #expect(g.justReached(before: 7999, after: 8000))
        #expect(!g.justReached(before: 8000, after: 8100))
    }

    @Test("Walk session duration: today only, sessions added, midnight cut")
    func walkSession() {
        var w = Nano7WalkSession()
        w.start(at: day(2026, 12, 16, 9))
        #expect(w.duration(at: day(2026, 12, 16, 10), calendar: utc) == 3600)
        w.stop(at: day(2026, 12, 16, 10), calendar: utc)
        w.start(at: day(2026, 12, 16, 11))
        #expect(w.duration(at: day(2026, 12, 16, 11).addingTimeInterval(600), calendar: utc) == 4200)
        // Left on overnight: tomorrow counts from midnight only.
        #expect(w.duration(at: day(2026, 12, 17, 1), calendar: utc) == 3600)
    }
}

@Suite("nano 7 fitness: run templates and voice prompts")
struct Nano7PromptTests {

    @Test("Distance presets follow the unit; marathons in both")
    func presets() {
        let t = [
            Nano7TrainerTemplate(id: "5k", category: "dist", sortHint: 10, units: "km", goal: 5, prompts: []),
            Nano7TrainerTemplate(id: "2Miles", category: "dist", sortHint: 20, units: "mi", goal: 2, prompts: []),
            Nano7TrainerTemplate(id: "Marathon", category: "dist", sortHint: 30, units: "mi", goal: 26.21875, prompts: []),
            Nano7TrainerTemplate(id: "3k", category: "dist", sortHint: 10, units: "km", goal: 3, prompts: []),
            Nano7TrainerTemplate(id: "AdjustDist", category: "dist", units: "km", goal: 0, prompts: []),
            Nano7TrainerTemplate(id: "30Minutes", category: "time", units: "sec", goal: 1800, prompts: []),
        ]
        #expect(Nano7TrainerTemplate.presets(t, kind: .distance, unit: .kilometres).map(\.id) == ["3k", "5k", "Marathon"])
        #expect(Nano7TrainerTemplate.presets(t, kind: .distance, unit: .miles).map(\.id) == ["2Miles", "Marathon"])
        #expect(Nano7TrainerTemplate.presets(t, kind: .time, unit: .miles).map(\.id) == ["30Minutes"])
    }

    @Test("Each prompt fires once, at its distance; every-km context stops before the goal")
    func schedule() {
        var s = Nano7PromptSchedule(template: fiveK)
        do { let d = s.due(progress: ["dist": 0.9]); #expect(d.isEmpty) }
        do { let d = s.due(progress: ["dist": 1.0]); #expect(d == ["vpDistContext"]) }
        do { let d = s.due(progress: ["dist": 1.5]); #expect(d.isEmpty) }
        // A jump (GPS catching up) fires everything it passed, in order.
        do { let d = s.due(progress: ["dist": 2.6]); #expect(d == ["vpDistContext", "vpHalf", "vpDistRem"]) }
        do { let d = s.due(progress: ["dist": 2.6]); #expect(d.isEmpty) }
        do { let d = s.due(progress: ["dist": 5.2]); #expect(d == ["vpDistContext", "vpDistContext", "vpFinalRushDistRem400", "vpGoal"]) }
        do { let d = s.due(progress: ["dist": 7]); #expect(d.isEmpty) }
        #expect(s.onStop == ["vpEnd", "vpSummaryDist"])
        // Time progress does not move a distance schedule.
        var t = Nano7PromptSchedule(template: fiveK)
        do { let d = t.due(progress: ["time": 9999]); #expect(d.isEmpty) }
    }

    @Test("Workout state machine: pauses do not count, end from paused")
    func machine() {
        let t0 = day(2026, 12, 16, 7)
        var m = Nano7WorkoutMachine()
        do { let r = m.handle(.pause, at: t0); #expect(r == nil) }
        do { let r = m.handle(.start, at: t0); #expect(r == .beginning) }
        do { let r = m.handle(.start, at: t0); #expect(r == nil) }
        do { let r = m.handle(.playPause, at: t0.addingTimeInterval(60)); #expect(r == .pausing) }
        #expect(m.elapsed(at: t0.addingTimeInterval(500)) == 60)
        do { let r = m.handle(.resume, at: t0.addingTimeInterval(120)); #expect(r == .resuming) }
        #expect(m.elapsed(at: t0.addingTimeInterval(180)) == 120)
        do { let r = m.handle(.pause, at: t0.addingTimeInterval(200)); #expect(r == .pausing) }
        do { let r = m.handle(.end, at: t0.addingTimeInterval(300)); #expect(r == .stopping) }
        #expect(m.state == .ended)
        #expect(m.elapsed(at: t0.addingTimeInterval(9999)) == 140)
        do { let r = m.handle(.resume, at: t0.addingTimeInterval(400)); #expect(r == nil) }
    }

    @Test("Goal fraction in the goal's own unit")
    func goalFraction() {
        let mi = Nano7RunGoal(kind: .distance, value: 2, unit: .miles, templateID: "2Miles")
        #expect(abs(mi.fraction(elapsed: 0, km: 1.609344, kcal: 0) - 0.5) < 1e-9)
        #expect(mi.workoutGoal == .distance(kilometres: 2 * 1.609344))
        let cal = Nano7RunGoal.custom(.calories, value: 150, unit: .miles)
        #expect(cal.unit == nil && cal.templateID == "AdjustCals")
        #expect(cal.fraction(elapsed: 0, km: 0, kcal: 300) == 1)
        #expect(Nano7RunGoal.custom(.basic, value: 0, unit: nil).fraction(elapsed: 100, km: 1, kcal: 1) == 0)
    }
}

@Suite("nano 7 fitness: spoken numbers and scripts")
struct Nano7VoiceScriptTests {
    @Test("English numbers")
    func english() {
        #expect(Nano7VoiceScript.integer(0, .english) == ["zero"])
        #expect(Nano7VoiceScript.integer(42, .english) == ["forty", "two"])
        #expect(Nano7VoiceScript.integer(305, .english) == ["three", "hundred", "five"])
        #expect(Nano7VoiceScript.integer(2019, .english) == ["two", "thousand", "nineteen"])
        #expect(Nano7VoiceScript.integer(20, .english, final: true) == ["twenty (final)"])
        #expect(Nano7VoiceScript.decimal(2.5, .english) == ["two", "point", "five"])
        #expect(Nano7VoiceScript.decimal(3.05, .english) == ["three", "point", "zero", "five"])
        #expect(Nano7VoiceScript.decimal(4.0, .english) == ["four"])
    }

    @Test("Mandarin numbers: 两 before units, 零 for gaps, 一十 after hundreds")
    func mandarin() {
        #expect(Nano7VoiceScript.integer(15, .mandarin) == ["fifteen"])
        #expect(Nano7VoiceScript.integer(200, .mandarin) == ["two-alternate-third-tone", "hundred"])
        #expect(Nano7VoiceScript.integer(105, .mandarin) == ["one", "hundred", "zero", "five"])
        #expect(Nano7VoiceScript.integer(110, .mandarin) == ["one", "hundred", "(one hundred) ten"])
        #expect(Nano7VoiceScript.integer(1005, .mandarin) == ["one", "thousand", "zero", "five"])
        #expect(Nano7VoiceScript.integer(1234, .mandarin) == ["one", "thousand", "two-alternate-third-tone", "hundred", "thirty", "four"])
    }

    @Test("Prompt scripts put the numbers where the firmware phrases have them")
    func scripts() {
        let g = Nano7RunGoal(kind: .distance, value: 5, unit: .kilometres, templateID: "5k")
        let c = Nano7VoiceScript.Context(goal: g, unit: .miles, elapsed: 1500, km: 2.5, kcal: 180.4)
        #expect(Nano7VoiceScript.script("vpDistRem", c, .english) == ["two", "point", "five", "kilometers to go"])
        #expect(Nano7VoiceScript.script("vpDistRem", c, .mandarin) == ["to go (% mile)", "two", "point", "five", "kilometer"])
        #expect(Nano7VoiceScript.script("vpGoal", c, .english) == ["you’ve reached your goal of", "five", "kilometers"])
        #expect(Nano7VoiceScript.script("vpSummaryPace", c, .english) == ["average pace", "ten", "per kilometer"])
        #expect(Nano7VoiceScript.script("vpSummaryCal", c, .english) == ["one", "hundred", "eighty", "calories Burned"])
        #expect(Nano7VoiceScript.script("vpSummaryTime", c, .english) == ["workout time", "twenty", "five", "minutes"])
        #expect(Nano7VoiceScript.script("vpSummaryHeartRate", c, .english).isEmpty)
        #expect(Nano7VoiceScript.script("vpFinalRushCalRem80", c, .english) == ["80 calories to go"])
        let t = Nano7RunGoal(kind: .time, value: 1800, templateID: "30Minutes")
        let tc = Nano7VoiceScript.Context(goal: t, unit: .kilometres, elapsed: 1740, km: 4, kcal: 0)
        #expect(Nano7VoiceScript.script("vpTimeRem", tc, .english) == ["one minute remaining"])
        let pc = Nano7VoiceScript.Context(goal: t, unit: .kilometres, elapsed: 5 * 60 + 9, km: 1, kcal: 0)
        #expect(Nano7VoiceScript.script("vpSummaryPace", pc, .english) == ["average pace", "five", "oh nine", "per kilometer"])
    }
}

@Suite("nano 7 fitness: bests, totals, history, calibration")
struct Nano7FitnessRecordTests {
    @Test("Personal bests: only runs that covered the distance, at their average pace")
    func bests() {
        let records = [
            run("a", km: 5.2, minutes: 26),          // 5K in 25:00
            run("b", km: 10, minutes: 55),           // 5K in 27:30, 10K in 55
            run("w", km: 8, minutes: 32, mode: .walk), // walks never count, even when faster
            run("c", km: 0.9, minutes: 3),           // short of 1K
        ]
        let pb = Dictionary(uniqueKeysWithValues: Nano7PersonalBest.compute(records).map { ($0.id, $0) })
        #expect(abs((pb["5K"]?.seconds ?? 0) - 1500) < 1e-6)
        #expect(abs((pb["10K"]?.seconds ?? 0) - 3300) < 1e-6)
        #expect(abs((pb["1K"]?.seconds ?? 0) - 300) < 1e-6)
        #expect(pb["half"]?.seconds == nil)
        let faster = run("d", km: 5, minutes: 24, on: day(2026, 12, 5))
        #expect(Nano7PersonalBest.newBests(faster, before: records).contains("5K"))
        #expect(!Nano7PersonalBest.newBests(faster, before: records).contains("10K"))
    }

    @Test("Workout totals: run distance and furthest from runs only")
    func totals() {
        let t = Nano7WorkoutTotals([run("a", km: 5, minutes: 30, kcal: 300, steps: 5000),
                                    run("w", km: 3, minutes: 40, mode: .walk, kcal: 150, steps: 4000)])
        #expect(t.workouts == 2 && t.runKm == 5 && t.furthestKm == 5)
        #expect(t.seconds == 4200 && t.calories == 450 && t.steps == 9000)
    }

    @Test("History groups by month, newest first")
    func months() {
        let g = Nano7HistoryGrouping.months([run("a", km: 1, minutes: 5, on: day(2026, 11, 3)),
                                             run("b", km: 1, minutes: 5, on: day(2026, 12, 1)),
                                             run("c", km: 1, minutes: 5, on: day(2026, 12, 9))], calendar: utc)
        #expect(g.map { $0.records.map(\.id) } == [["c", "b"], ["a"]])
    }

    @Test("Calibration: needs 0.4 km, separate walk and run factors, replaces the old one")
    func calibration() {
        var c = Nano7Calibration()
        do { let ok = c.calibrate(measuredKm: 0.39, actualKm: 0.4, seconds: 120); #expect(!ok) }
        // Run pace (5 min/km): measured 1.0, really 1.1.
        do { let ok = c.calibrate(measuredKm: 1.0, actualKm: 1.1, seconds: 300); #expect(ok) }
        #expect(abs((c.runFactor ?? 0) - 1.1) < 1e-9 && c.walkFactor == nil)
        #expect(abs(c.apply(rawKm: 2, seconds: 600) - 2.2) < 1e-9)
        // Walk pace is untouched by the run factor.
        #expect(c.apply(rawKm: 1, seconds: 720) == 1)
        // Re-calibrating a run already scaled by 1.1: measured 1.1 (raw 1.0), real 1.0.
        do { let ok = c.calibrate(measuredKm: 1.1, actualKm: 1.0, seconds: 330); #expect(ok) }
        #expect(abs((c.runFactor ?? 0) - 1.0) < 1e-9)
        do { let ok = c.calibrate(measuredKm: 1, actualKm: 5, seconds: 300); #expect(!ok) } // typo
    }

    @Test("My Workouts: newest first, one per goal; names from the firmware formats")
    func savedWorkouts() {
        let five = Nano7SavedWorkout(goal: .init(kind: .distance, value: 5, unit: .kilometres, templateID: "5k"), music: .none)
        let half = Nano7SavedWorkout(goal: .init(kind: .distance, value: 13.109375, unit: .miles, templateID: "HalfMarathon"), music: .shuffleSongs)
        let time = Nano7SavedWorkout(goal: .init(kind: .time, value: 5400, templateID: "90Minutes"), music: .nowPlaying)
        var list = Nano7SavedWorkout.remember(five, in: [])
        list = Nano7SavedWorkout.remember(half, in: list)
        list = Nano7SavedWorkout.remember(five, in: list)
        #expect(list.map(\.id) == [five.id, half.id])
        let s: (UInt32, String) -> String = { _, f in f }
        #expect(five.title(s) == "5K Workout")
        #expect(half.title(s) == "13.11 Mi Workout")
        #expect(time.title(s) == "1 Hr 30 Min Workout")
        let cal = Nano7SavedWorkout(goal: .custom(.calories, value: 250, unit: nil), music: .none)
        #expect(cal.title(s) == "250 Cal Workout")
    }

    @Test("Settings survive encoding")
    func settingsCodable() throws {
        var s = Nano7FitnessSettings(usesMetric: false)
        #expect(s.distance == .miles && s.measure == .english)
        s.weightKg = 70
        s.calibration.runFactor = 1.05
        s.savedWorkouts = [Nano7SavedWorkout(goal: .custom(.time, value: 600, unit: nil), music: .playlist(id: "p", title: "Run"))]
        let back = try JSONDecoder().decode(Nano7FitnessSettings.self, from: JSONEncoder().encode(s))
        #expect(back == s)
    }
}

@Suite("nano 7 fitness: 0.5 weight dial")
struct Nano7WeightHalfUnitTests {
    @Test("Half units round to 0.5 kg / 0.5 lb and convert back")
    func halfUnits() {
        let m = Nano7MeasureSystem.metric
        #expect(m.weightHalfUnits(fromKilograms: 70.5) == 141)
        #expect(m.weightHalfUnits(fromKilograms: 70.25) == 141)
        #expect(m.weightHalfUnits(fromKilograms: 70.2) == 140)
        #expect(m.kilograms(fromHalfUnits: 141) == 70.5)
        #expect(m.weightParts(halfUnits: 141) == (70, true))
        #expect(m.weightParts(halfUnits: 140) == (70, false))
        let e = Nano7MeasureSystem.english
        let kg = e.kilograms(fromHalfUnits: 301)
        #expect(abs(kg - 150.5 * Nano7MeasureSystem.kgPerPound) < 1e-9)
        #expect(e.weightHalfUnits(fromKilograms: kg) == 301)
        #expect(e.weightParts(halfUnits: 301) == (150, true))
    }

    @Test("Half-unit ranges cover the whole-unit ranges at both ends")
    func ranges() {
        #expect(Nano7MeasureSystem.metric.weightRangeHalfUnits == 46...454)
        #expect(Nano7MeasureSystem.english.weightRangeHalfUnits == 100...1000)
        #expect(Nano7MeasureSystem.metric.weightRangeHalfUnits.contains(140))
        #expect(Nano7MeasureSystem.english.weightRangeHalfUnits.contains(309))
    }
}

@Suite("nano 7 fitness: daily goal prompt and no-activity auto-pause")
struct Nano7AutoPauseTests {
    @Test("Daily goal prompt fires on the crossing and only once that day")
    func goalPromptOnceADay() {
        let goal = Nano7DailyGoal(isOn: true, steps: 8000)
        var p = Nano7GoalPrompt()
        let t1 = day(2026, 12, 16, 9)
        let notYet = p.shouldPrompt(goal: goal, before: 7900, after: 7999, now: t1, calendar: utc)
        #expect(!notYet)
        let crossed = p.shouldPrompt(goal: goal, before: 7900, after: 8000, now: t1, calendar: utc)
        #expect(crossed)
        let sameDay = p.shouldPrompt(goal: goal, before: 7900, after: 8000, now: t1.addingTimeInterval(3600), calendar: utc)
        #expect(!sameDay)
        let next = day(2026, 12, 17, 7)
        let nextDay = p.shouldPrompt(goal: goal, before: 0, after: 12_000, now: next, calendar: utc)
        #expect(nextDay)
        // Goal off: never prompts.
        var off = Nano7GoalPrompt()
        let offResult = off.shouldPrompt(goal: Nano7DailyGoal(isOn: false, steps: 8000), before: 0, after: 9000, now: t1, calendar: utc)
        #expect(!offResult)
    }

    @Test("No activity for the threshold pauses; a new step or metre restarts the count")
    func monitorIdle() {
        let t0 = day(2026, 12, 16, 9)
        var m = Nano7ActivityMonitor(steps: 100, km: 0.5, at: t0)
        var r = m.pauseDue(steps: 100, km: 0.5, at: t0.addingTimeInterval(9))
        #expect(!r)
        r = m.pauseDue(steps: 100, km: 0.5, at: t0.addingTimeInterval(10))
        #expect(r)
        r = m.pauseDue(steps: 100, km: 0.5, at: t0.addingTimeInterval(12))
        #expect(r)
        // A step restarts the count.
        r = m.pauseDue(steps: 101, km: 0.5, at: t0.addingTimeInterval(12))
        #expect(!r)
        r = m.pauseDue(steps: 101, km: 0.5, at: t0.addingTimeInterval(21))
        #expect(!r)
        r = m.pauseDue(steps: 101, km: 0.5, at: t0.addingTimeInterval(22))
        #expect(r)
    }

    @Test("Distance movement counts only at a metre or more; reset starts fresh")
    func monitorDistance() {
        let t0 = day(2026, 12, 16, 9)
        var m = Nano7ActivityMonitor(steps: 0, km: 1.0, at: t0)
        // 0.5 m is not activity.
        var r = m.pauseDue(steps: 0, km: 1.0005, at: t0.addingTimeInterval(5))
        #expect(!r)
        r = m.pauseDue(steps: 0, km: 1.0005, at: t0.addingTimeInterval(10))
        #expect(r)
        // A full metre restarts the clock.
        r = m.pauseDue(steps: 0, km: 1.001, at: t0.addingTimeInterval(11))
        #expect(!r)
        r = m.pauseDue(steps: 0, km: 1.001, at: t0.addingTimeInterval(20))
        #expect(!r)
        r = m.pauseDue(steps: 0, km: 1.001, at: t0.addingTimeInterval(21))
        #expect(r)
        // Resume: idle count from the resume instant, not from the old deadline.
        m.reset(steps: 0, km: 1.001, at: t0.addingTimeInterval(30))
        r = m.pauseDue(steps: 0, km: 1.001, at: t0.addingTimeInterval(39))
        #expect(!r)
        r = m.pauseDue(steps: 0, km: 1.001, at: t0.addingTimeInterval(40))
        #expect(r)
        // A clock that goes backwards never pauses.
        r = m.pauseDue(steps: 0, km: 1.001, at: t0.addingTimeInterval(5))
        #expect(!r)
    }
}
