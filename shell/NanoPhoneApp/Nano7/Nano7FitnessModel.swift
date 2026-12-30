import AVFoundation
import CoreMotion
import HealthKit
import NanoOnWatchCore
import Observation
import os
import SwiftUI

/// Whether the nano is counting steps (Fitness › Walk › Start), for the status bar's
/// walk icon (user guide p.6, p.35). `Nano7FitnessModel` keeps it in step with
/// `settings.walk`.
@MainActor
@Observable
final class Nano7WalkStatus {
    static let shared = Nano7WalkStatus()
    var isCounting = false
    private init() {}
}

/// The Fitness app's state (docs/NANO7-PHONE-SKIN.md "日用 4：健身"). The nano counted
/// steps with its own accelerometer; here the numbers are the Health app's (steps,
/// walking + running distance, active energy, workouts), and a run started on the nano
/// screen is an `HKWorkoutSession` on the iPhone with live distance from `CMPedometer`.
/// The rules live in Core `Nano7FitnessKit.swift`.
@MainActor
@Observable
final class Nano7FitnessModel: ClioWorkoutPeer {
    /// One trainer for both faces: a run goes on when the face changes.
    static let shared = Nano7FitnessModel()

    enum Access: Equatable { case unknown, asking, ready, unavailable }

    var settings: Nano7FitnessSettings {
        didSet {
            save()
            Nano7WalkStatus.shared.isCounting = settings.walk.isOn
        }
    }
    private(set) var access: Access = .unknown
    private(set) var today = (steps: 0, km: 0.0, kcal: 0.0)
    private(set) var periods = Nano7StepPeriods()
    private(set) var workouts: [WorkoutRecord] = []
    /// Workouts this app saved (only these can be cleared from History).
    private(set) var ownWorkoutIDs: Set<String> = []
    let templates: [Nano7TrainerTemplate]

    // The run in progress.
    private(set) var machine = Nano7WorkoutMachine()
    private(set) var goal: Nano7RunGoal?
    private(set) var music: Nano7WorkoutMusic = .none
    /// Started from ClioPod's screens: no voice, no automatic pause, and the music
    /// is left alone, as ClioPod's runs are.
    private(set) var isPlain = false
    private(set) var liveRawKm = 0.0
    private(set) var liveSteps = 0
    /// The last finished run, for its summary.
    private(set) var lastRecord: WorkoutRecord?
    /// The newest heart-rate sample in Health (Apple Watch, or AirPods with heart rate).
    private(set) var latestHeartRate: Nano7HeartRateReading?
    /// Average and maximum heart rate during the last finished workout, from Health.
    private(set) var lastHeartRate: Nano7HeartRateSummary?
    /// The last finished workout was written to Health as a workout.
    private(set) var lastSavedToHealth = false
    private(set) var lastRawKm = 0.0
    private(set) var saveError: String?
    /// "No activity detected. Workout has been paused" (0x0dad0f2a) is up.
    private(set) var autoPaused = false
    /// The Daily Step Goal reached prompt is up.
    private(set) var goalPrompt = false

    @ObservationIgnored weak var playback: PlayerPlayback?
    @ObservationIgnored weak var accounts: MusicAccountModel?
    @ObservationIgnored private let store: HKHealthStore? = HKHealthStore.isHealthDataAvailable() ? HKHealthStore() : nil
    @ObservationIgnored private let pedometer = CMPedometer()
    @ObservationIgnored private var session: HKWorkoutSession?
    @ObservationIgnored private var builder: HKLiveWorkoutBuilder?
    @ObservationIgnored private let clio = ClioRuntime.shared.fitness
    @ObservationIgnored private let walkPedometer = CMPedometer()
    @ObservationIgnored private var walkTicker: Task<Void, Never>?
    @ObservationIgnored private var walkCount = (steps: 0, km: 0.0)
    @ObservationIgnored private var schedule: Nano7PromptSchedule?
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var observer: HKObserverQuery?
    @ObservationIgnored private var activity: Nano7ActivityMonitor?
    @ObservationIgnored private var goalPromptBook = Nano7GoalPrompt()
    @ObservationIgnored let voice = Nano7FitnessVoice()

    nonisolated static let log = Logger(subsystem: "me.aaronlau.Anachronano", category: "fitness7")
    nonisolated static let steps = HKQuantityType(.stepCount)
    nonisolated static let distance = HKQuantityType(.distanceWalkingRunning)
    nonisolated static let energy = HKQuantityType(.activeEnergyBurned)
    nonisolated static let heartRate = HKQuantityType(.heartRate)
    nonisolated static let bodyMass = HKQuantityType(.bodyMass)
    nonisolated static let height = HKQuantityType(.height)
    /// Marks this app's workouts; the same metadata keys as the watch app.
    nonisolated static let modeKey = "NanoWorkoutMode"
    nonisolated static let goalKey = "NanoWorkoutGoal"
    nonisolated static let stepsKey = "NanoWorkoutSteps"
    nonisolated static let templateKey = "Nano7Template"
    nonisolated static let goalPromptDayKey = "nano7.fitness.goalPromptDay"

    private init() {
        let metric = Locale.current.measurementSystem != .us
        settings = UserDefaults.standard.data(forKey: Nano7FitnessSettings.defaultsKey)
            .flatMap { try? JSONDecoder().decode(Nano7FitnessSettings.self, from: $0) }
            ?? Nano7FitnessSettings(usesMetric: metric)
        templates = Bundle.main.url(forResource: "NanoAssets7", withExtension: nil)
            .map { $0.appending(path: "Fitness/templates.json") }
            .flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode([Nano7TrainerTemplate].self, from: $0) } ?? []
        #if DEBUG
        // Simulator fixtures: `-nano7FitnessWalkOn YES` starts counting before the
        // first refresh, and `-nano7FitnessGoalSteps 1000` turns the Daily Step Goal on
        // at that count, so the goal-reached prompt can be captured.
        let d = UserDefaults.standard
        if d.bool(forKey: "nano7FitnessWalkOn") { settings.walk.start(at: Date()) }
        if d.object(forKey: "nano7FitnessGoalSteps") != nil {
            settings.dailyGoal = Nano7DailyGoal(isOn: true, steps: d.integer(forKey: "nano7FitnessGoalSteps"))
        }
        #endif
        goalPromptBook = Nano7GoalPrompt(lastDay: UserDefaults.standard.object(forKey: Self.goalPromptDayKey)
            .flatMap { $0 as? Double }.map { Date(timeIntervalSince1970: $0) })
        Nano7WalkStatus.shared.isCounting = settings.walk.isOn
        if store == nil { access = .unavailable }
        clio.peer = self
        followWalk()
    }

    private func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(settings), forKey: Nano7FitnessSettings.defaultsKey)
    }

    // MARK: Health access (asked the first time Fitness opens)

    static var readTypes: Set<HKObjectType> {
        [steps, distance, energy, heartRate, bodyMass, height, HKObjectType.workoutType()]
    }

    static var shareTypes: Set<HKSampleType> {
        var types: Set<HKSampleType> = [HKObjectType.workoutType(), distance, energy]
        #if DEBUG
        // The simulator seeder writes sample steps; the shipping app never writes steps.
        if UserDefaults.standard.bool(forKey: "nano7SeedHealth") { types.insert(steps) }
        #endif
        return types
    }

    func opened() async {
        guard let store else { return }
        var ask = !settings.askedHealth
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "nano7SeedHealth"),
           store.authorizationStatus(for: Self.steps) != .sharingAuthorized { ask = true }
        #endif
        if ask {
            access = .asking
            do {
                try await store.requestAuthorization(toShare: Self.shareTypes, read: Self.readTypes)
            } catch {
                Self.log.error("authorization: \(error.localizedDescription, privacy: .public)")
            }
            settings.askedHealth = true
        }
        access = .ready
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "nano7SeedHealth") { await Nano7FitnessSeeder.seed(store) }
        #endif
        await refresh()
        observe()
    }

    /// Whether writing workouts was allowed (reading permission cannot be checked).
    var canSaveWorkouts: Bool {
        store?.authorizationStatus(for: HKObjectType.workoutType()) == .sharingAuthorized
    }

    func refresh() async {
        guard let store else { return }
        let cal = Calendar.current
        let now = Date()
        let midnight = cal.startOfDay(for: now)
        async let s = sum(store, Self.steps, .count(), from: midnight)
        async let d = sum(store, Self.distance, .meterUnit(with: .kilo), from: midnight)
        async let e = sum(store, Self.energy, .kilocalorie(), from: midnight)
        async let daily = dailySteps(store, now: now)
        async let w = loadWorkouts(store)
        let before = today.steps
        today = (Int(await s), await d, await e)
        periods = Nano7StepPeriods(daily: await daily, now: now, calendar: cal)
        if settings.walk.isOn { checkGoalReached(before: before, after: today.steps) }
        let loaded = await w
        workouts = loaded.records
        ownWorkoutIDs = loaded.own
        if settings.weightKg == nil, let kg = await latest(store, Self.bodyMass, .gramUnit(with: .kilo)) {
            settings.weightKg = kg
        }
        if settings.heightCm == nil, let cm = await latest(store, Self.height, .meterUnit(with: .centi)) {
            settings.heightCm = cm
        }
        if let sample = await latestSample(store, Self.heartRate) {
            latestHeartRate = Nano7HeartRateReading(bpm: Int(sample.quantity.doubleValue(for: Self.bpm).rounded()),
                                                     date: sample.endDate)
        } else {
            latestHeartRate = nil
        }
    }

    /// "Daily Step Goal" reached while Walk is counting: a message box once a day
    /// (the firmware has no visual congratulation string, so the message uses its
    /// Daily Step Goal and steps strings; the wording is inferred).
    private func checkGoalReached(before: Int, after: Int) {
        let now = Date()
        guard goalPromptBook.shouldPrompt(goal: settings.dailyGoal, before: before, after: after,
                                          now: now, calendar: .current) else { return }
        UserDefaults.standard.set(goalPromptBook.lastDay?.timeIntervalSince1970 ?? now.timeIntervalSince1970,
                                  forKey: Self.goalPromptDayKey)
        goalPrompt = true
    }

    func dismissGoalPrompt() { goalPrompt = false }

    private func observe() {
        guard let store, observer == nil else { return }
        let q = HKObserverQuery(sampleType: Self.steps, predicate: nil) { @Sendable [weak self] _, done, _ in
            Task { @MainActor in await self?.refresh() }
            done()
        }
        observer = q
        store.execute(q)
    }

    private nonisolated func sum(_ store: HKHealthStore, _ type: HKQuantityType, _ unit: HKUnit, from start: Date,
                                 to end: Date? = nil) async -> Double {
        let p = HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate)
        let q = HKStatisticsQueryDescriptor(predicate: .quantitySample(type: type, predicate: p), options: .cumulativeSum)
        return (try? await q.result(for: store))?.sumQuantity()?.doubleValue(for: unit) ?? 0
    }

    /// Beats per minute, the unit Health stores heart rate in.
    nonisolated static let bpm = HKUnit.count().unitDivided(by: .minute())

    private nonisolated func latestSample(_ store: HKHealthStore, _ type: HKQuantityType) async -> HKQuantitySample? {
        let q = HKSampleQueryDescriptor(predicates: [.quantitySample(type: type)],
                                        sortDescriptors: [SortDescriptor(\.endDate, order: .reverse)], limit: 1)
        return (try? await q.result(for: store))?.first
    }

    /// Average and maximum of the heart-rate samples Health holds during a workout,
    /// nil when there are none (as when the nano had no heart-rate monitor linked).
    private nonisolated func heartRateSummary(_ store: HKHealthStore, from start: Date, to end: Date) async -> Nano7HeartRateSummary? {
        let p = HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate)
        let q = HKSampleQueryDescriptor(predicates: [.quantitySample(type: Self.heartRate, predicate: p)],
                                        sortDescriptors: [SortDescriptor(\.endDate)], limit: HKObjectQueryNoLimit)
        guard let samples = try? await q.result(for: store), !samples.isEmpty else { return nil }
        let values = samples.map { $0.quantity.doubleValue(for: Self.bpm) }.filter { $0 > 0 }
        guard !values.isEmpty else { return nil }
        let average = values.reduce(0, +) / Double(values.count)
        return Nano7HeartRateSummary(average: Int((average / 2).rounded()) * 2, max: Int(values.max()!.rounded()))
    }

    private nonisolated func latest(_ store: HKHealthStore, _ type: HKQuantityType, _ unit: HKUnit) async -> Double? {
        let q = HKSampleQueryDescriptor(predicates: [.quantitySample(type: type)],
                                        sortDescriptors: [SortDescriptor(\.endDate, order: .reverse)], limit: 1)
        return (try? await q.result(for: store))?.first?.quantity.doubleValue(for: unit)
    }

    /// Steps per day since the first day Health has (the TOTAL page).
    private nonisolated func dailySteps(_ store: HKHealthStore, now: Date) async -> [(date: Date, steps: Int)] {
        let cal = Calendar.current
        let start = cal.date(byAdding: .year, value: -5, to: cal.startOfDay(for: now)) ?? now
        let q = HKStatisticsCollectionQueryDescriptor(
            predicate: .quantitySample(type: Self.steps,
                                       predicate: HKQuery.predicateForSamples(withStart: start, end: nil)),
            options: .cumulativeSum, anchorDate: cal.startOfDay(for: now), intervalComponents: DateComponents(day: 1))
        guard let c = try? await q.result(for: store) else { return [] }
        var out: [(Date, Int)] = []
        c.enumerateStatistics(from: start, to: now) { s, _ in
            if let v = s.sumQuantity()?.doubleValue(for: .count()), v > 0 { out.append((s.startDate, Int(v.rounded()))) }
        }
        return out.map { (date: $0.0, steps: $0.1) }
    }

    private nonisolated func loadWorkouts(_ store: HKHealthStore) async -> (records: [WorkoutRecord], own: Set<String>) {
        let kinds = NSCompoundPredicate(orPredicateWithSubpredicates: [
            HKQuery.predicateForWorkouts(with: .running), HKQuery.predicateForWorkouts(with: .walking),
        ])
        let q = HKSampleQueryDescriptor(predicates: [.workout(kinds)],
                                        sortDescriptors: [SortDescriptor(\.startDate, order: .reverse)], limit: 500)
        guard let list = try? await q.result(for: store) else { return ([], []) }
        let me = HKSource.default().bundleIdentifier
        let own = Set(list.filter { $0.sourceRevision.source.bundleIdentifier == me }.map(\.uuid.uuidString))
        return (list.map(Self.record), own)
    }

    nonisolated static func record(_ w: HKWorkout) -> WorkoutRecord {
        let mode = (w.metadata?[modeKey] as? String).flatMap(WorkoutMode.init(rawValue:))
            ?? (w.workoutActivityType == .walking ? .walk : .runBasic)
        let goal = (w.metadata?[goalKey] as? String).flatMap(WorkoutGoal.init(metadataValue:))
        let km = w.statistics(for: distance)?.sumQuantity()?.doubleValue(for: .meterUnit(with: .kilo)) ?? 0
        let kcal = w.statistics(for: energy)?.sumQuantity()?.doubleValue(for: .kilocalorie()) ?? 0
        let steps = (w.metadata?[stepsKey] as? NSNumber)?.intValue ?? 0
        return WorkoutRecord(id: w.uuid.uuidString, date: w.startDate, mode: mode, steps: steps,
                             duration: w.duration, distanceKm: km, calories: Int(kcal.rounded()), goal: goal)
    }

    // MARK: Walk (the pedometer's Start / Stop)

    func toggleWalk() {
        var w = settings.walk
        let now = Date()
        if w.isOn {
            let start = w.startedAt
            if clio.isWorkingOut, !clio.isFollowing, clio.workoutKind == .walk {
                // ClioPod began this walk as a workout: it saves it.
                Task { await clio.end() }
                return
            }
            w.stop(at: now, calendar: .current)
            settings.walk = w
            followWalk()
            // Stop ends the walk session: like a finished run it becomes a workout in
            // Health, carrying its steps, distance and time.
            if let start { Task { await saveWalk(from: start, to: now) } }
        } else {
            w.start(at: now)
            settings.walk = w
            followWalk()
        }
    }

    // MARK: One workout, two faces (ClioWorkoutPeer)

    func endCountedWalk() {
        if settings.walk.isOn { toggleWalk() }
    }

    func walkChanged(startedAt: Date?) {
        var w = settings.walk
        if let startedAt { w.start(at: startedAt) } else { w.stop(at: Date(), calendar: .current) }
        settings.walk = w
        if startedAt == nil { Task { await refresh() } }
    }

    func startPlainRun() async {
        if access == .unknown { await opened() }
        await start(Nano7RunGoal(kind: .basic, value: 0, templateID: "Basic"), music: .nowPlaying, plain: true)
    }

    func toggleRunPause() { pauseOrResume() }

    func endRun() async { await end() }

    /// Shows ClioPod's screens the walk the nano counts.
    private func followWalk() {
        walkTicker?.cancel()
        walkTicker = nil
        walkPedometer.stopUpdates()
        guard let start = settings.walk.startedAt else {
            if !isWorkingOut { clio.follow(nil) }
            return
        }
        guard !isWorkingOut, !(clio.isWorkingOut && !clio.isFollowing) else { return }
        walkCount = (0, 0)
        if CMPedometer.isStepCountingAvailable() {
            walkPedometer.startUpdates(from: start) { @Sendable [weak self] data, _ in
                guard let data else { return }
                let count = (data.numberOfSteps.intValue, (data.distance?.doubleValue ?? 0) / 1000)
                Task { @MainActor in self?.walkCount = count }
            }
        }
        walkTicker = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.clio.follow(.init(kind: .walk, elapsed: Date().timeIntervalSince(start), km: self.walkCount.km,
                                       kcal: 0, steps: self.walkCount.steps, heartRate: self.latestHeartRate?.bpm))
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Shows ClioPod's screens the run in progress.
    private func followRun() {
        guard isWorkingOut else { return }
        let v = liveValues(at: Date())
        clio.follow(.init(kind: .run, elapsed: v.elapsed, km: v.km, kcal: v.kcal, steps: liveSteps,
                          heartRate: latestHeartRate?.bpm, isPaused: machine.state == .paused))
    }

    /// Writes a finished walk session to Health with HKWorkoutBuilder: a walking
    /// workout from Start to Stop, with the steps (metadata), distance and active
    /// energy Health recorded in that time.
    private func saveWalk(from start: Date, to end: Date) async {
        guard let store, end.timeIntervalSince(start) >= 1 else { return }
        async let stepsSum = sum(store, Self.steps, .count(), from: start, to: end)
        async let distanceSum = sum(store, Self.distance, .meter(), from: start, to: end)
        async let energySum = sum(store, Self.energy, .kilocalorie(), from: start, to: end)
        let (steps, meters, kcal) = await (stepsSum, distanceSum, energySum)
        let config = HKWorkoutConfiguration()
        config.activityType = .walking
        config.locationType = .outdoor
        let builder = HKWorkoutBuilder(healthStore: store, configuration: config, device: .local())
        do {
            try await builder.beginCollection(at: start)
            var samples: [HKSample] = [
                HKQuantitySample(type: Self.distance, quantity: HKQuantity(unit: .meter(), doubleValue: meters),
                                 start: start, end: end),
                HKQuantitySample(type: Self.energy, quantity: HKQuantity(unit: .kilocalorie(), doubleValue: kcal),
                                 start: start, end: end),
            ].filter { _ in meters > 0 }
            if kcal > 0 && meters <= 0 {
                samples.append(HKQuantitySample(type: Self.energy, quantity: HKQuantity(unit: .kilocalorie(), doubleValue: kcal),
                                                start: start, end: end))
            }
            if !samples.isEmpty { try await builder.addSamples(samples) }
            try await builder.addMetadata([Self.modeKey: WorkoutMode.walk.rawValue, Self.stepsKey: Int(steps.rounded())])
            try await builder.endCollection(at: end)
            lastSavedToHealth = try await builder.finishWorkout() != nil
            if lastSavedToHealth { saveError = nil }
        } catch {
            Self.log.error("save walk: \(error.localizedDescription, privacy: .public)")
            saveError = error.localizedDescription
            lastSavedToHealth = false
        }
        await refresh()
    }

    // MARK: Run

    var isWorkingOut: Bool { machine.state == .running || machine.state == .paused }

    /// Calories for a distance: about 1.0 kcal per kg per km running, 0.5 walking
    /// (ACSM rule of thumb; the nano's own formula is not in readable firmware).
    func estimatedKcal(km: Double, seconds: TimeInterval) -> Double {
        let kg = settings.weightKg ?? 70
        return kg * km * (Nano7Calibration.isWalkPace(seconds: seconds, km: km) ? 0.5 : 1.0)
    }

    var liveKm: Double { settings.calibration.apply(rawKm: liveRawKm, seconds: machine.elapsed(at: Date())) }

    func liveValues(at now: Date) -> (elapsed: TimeInterval, km: Double, kcal: Double) {
        let t = machine.elapsed(at: now)
        let km = settings.calibration.apply(rawKm: liveRawKm, seconds: t)
        return (t, km, estimatedKcal(km: km, seconds: t))
    }

    func template(for goal: Nano7RunGoal) -> Nano7TrainerTemplate? {
        templates.first { $0.id == goal.templateID }
    }

    func start(_ goal: Nano7RunGoal, music: Nano7WorkoutMusic, plain: Bool = false) async {
        guard !isWorkingOut else { return }
        // Two workout sessions cannot run together: ClioPod's walk is saved first.
        if clio.isWorkingOut, !clio.isFollowing { await clio.end() }
        walkTicker?.cancel()
        self.goal = goal
        self.music = music
        isPlain = plain
        if !plain {
            settings.savedWorkouts = Nano7SavedWorkout.remember(.init(goal: goal, music: music), in: settings.savedWorkouts)
        }
        liveRawKm = 0
        liveSteps = 0
        saveError = nil
        machine = Nano7WorkoutMachine()
        autoPaused = false
        let now = Date()
        activity = Nano7ActivityMonitor(steps: 0, km: 0, at: now)
        let cue = machine.handle(.start, at: now)
        schedule = template(for: goal).map(Nano7PromptSchedule.init(template:))
        if !plain { startMusic(music) }
        speak(cue)
        followRun()
        if let store {
            let config = HKWorkoutConfiguration()
            config.activityType = .running
            config.locationType = .outdoor
            do {
                let s = try HKWorkoutSession(healthStore: store, configuration: config)
                let b = s.associatedWorkoutBuilder()
                session = s
                builder = b
                s.startActivity(with: now)
                try await b.beginCollection(at: now)
            } catch {
                Self.log.error("session: \(error.localizedDescription, privacy: .public)")
                saveError = error.localizedDescription
            }
        }
        if CMPedometer.isDistanceAvailable() {
            pedometer.startUpdates(from: now) { @Sendable [weak self] data, _ in
                guard let data else { return }
                let km = (data.distance?.doubleValue ?? 0) / 1000
                let steps = data.numberOfSteps.intValue
                Task { @MainActor in self?.pedometerUpdate(km: km, steps: steps) }
            }
        }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                self?.tick()
            }
        }
    }

    #if DEBUG
    /// `-nano7FakeRun YES`: the simulator has no pedometer; 3.2 m/s.
    private var fakeRun: Bool { UserDefaults.standard.bool(forKey: "nano7FakeRun") }
    #endif

    private func pedometerUpdate(km: Double, steps: Int) {
        liveRawKm = km
        liveSteps = steps
    }

    private func tick() {
        defer { followRun() }
        guard machine.state == .running, let goal else { return }
        let now = Date()
        #if DEBUG
        if fakeRun { liveRawKm += 0.0032; liveSteps += 3 }
        #endif
        guard !isPlain else { return }
        if activity == nil { activity = Nano7ActivityMonitor(steps: liveSteps, km: liveRawKm, at: now) }
        if activity?.pauseDue(steps: liveSteps, km: liveRawKm, at: now) == true {
            autoPause(at: now)
            return
        }
        let v = liveValues(at: now)
        let distUnit = goal.unit ?? settings.distance
        let due = schedule?.due(progress: ["time": v.elapsed, "dist": distUnit.fromKilometres(v.km), "cal": v.kcal]) ?? []
        if !due.isEmpty { voice.say(due.map { script($0) }, settings: settings) }
    }

    private func script(_ id: String, averageHeartRate: Double? = nil) -> [String] {
        guard let goal else { return [] }
        let v = liveValues(at: Date())
        let c = Nano7VoiceScript.Context(goal: goal, unit: settings.distance, elapsed: v.elapsed, km: v.km, kcal: v.kcal,
                                         averageHeartRate: averageHeartRate)
        return Nano7VoiceScript.script(id, c, voice.language)
    }

    private func speak(_ cue: Nano7WorkoutMachine.Cue?) {
        guard let cue, !isPlain else { return }
        voice.say([[cue.rawValue]], settings: settings)
    }

    /// The play/pause button or ❚❚ on the screen (guide p.35).
    func pauseOrResume() {
        let now = Date()
        let cue = machine.handle(.playPause, at: now)
        speak(cue)
        if machine.state == .paused {
            autoPaused = false
            pausePlayback()
        } else if machine.state == .running {
            resumePlayback(at: now)
        }
        followRun()
    }

    private func pausePlayback() {
        session?.pause()
        if !isPlain, playback?.nowPlaying?.isPlaying == true { playback?.togglePlayPause() }
    }

    private func resumePlayback(at now: Date) {
        session?.resume()
        if !isPlain, playback?.nowPlaying?.isPlaying == false { playback?.togglePlayPause() }
        activity?.reset(steps: liveSteps, km: liveRawKm, at: now)
    }

    /// "No activity detected. Workout has been paused" (0x0dad0f2a): the Core monitor
    /// found no new step or metre for its threshold, so the run pauses as ❚❚ does.
    private func autoPause(at now: Date) {
        guard machine.state == .running else { return }
        let cue = machine.handle(.pause, at: now)
        speak(cue)
        guard machine.state == .paused else { return }
        autoPaused = true
        pausePlayback()
    }

    /// OK on the "No activity detected" message box (stays on the paused screen).
    func dismissAutoPause() { autoPaused = false }

    func playPowerSong() {
        guard let song = settings.powerSong, let playback else { return }
        Task {
            if song.isPlaylist, let accounts,
               let p = try? await accounts.current.library(.playlist).first(where: { $0.id == song.id }),
               let songs = try? await accounts.current.children(of: p), !songs.isEmpty {
                playback.play(songs, startAt: 0)
            } else if let accounts, let s = try? await accounts.current.library(.song).first(where: { $0.id == song.id }) {
                playback.play([s], startAt: 0)
            }
        }
    }

    func changeMusic(_ m: Nano7WorkoutMusic) {
        music = m
        startMusic(m)
    }

    private func startMusic(_ m: Nano7WorkoutMusic) {
        guard let playback, let accounts else { return }
        switch m {
        case .nowPlaying:
            if playback.nowPlaying?.isPlaying == false { playback.togglePlayPause() }
        case .none:
            if playback.nowPlaying?.isPlaying == true { playback.togglePlayPause() }
        case .shuffleSongs:
            Task {
                guard let songs = try? await accounts.current.library(.song), !songs.isEmpty else { return }
                let s = songs.shuffled()
                playback.play(s, startAt: 0)
            }
        case let .playlist(id, _):
            Task {
                guard let p = try? await accounts.current.library(.playlist).first(where: { $0.id == id }),
                      let songs = try? await accounts.current.children(of: p), !songs.isEmpty else { return }
                playback.play(songs, startAt: 0)
            }
        }
    }

    /// End Workout: stop counting, save to Health, speak the summary.
    func end() async {
        let now = Date()
        guard isWorkingOut, let goal else { return }
        ticker?.cancel()
        pedometer.stopUpdates()
        autoPaused = false
        activity = nil
        let cue = machine.handle(.end, at: now)
        let v = liveValues(at: now)
        let start = machine.startedAt ?? now
        // Heart rate during the workout, from the samples Health received (Apple
        // Watch, AirPods with heart rate); none when there is no monitor.
        let hr = store != nil ? await heartRateSummary(store!, from: start, to: now) : nil
        lastHeartRate = hr
        let ids = schedule?.onStop ?? ["vpEnd"]
        if !isPlain {
            voice.say([[cue?.rawValue ?? "workout completed"]]
                        + ids.filter { $0 != "vpEnd" }.map { script($0, averageHeartRate: hr.map { Double($0.average) }) },
                      settings: settings)
        }
        let mode: WorkoutMode = switch goal.kind {
        case .basic: .runBasic
        case .time: .runTime
        case .distance: .runDistance
        case .calories: .runCalories
        }
        var id = UUID().uuidString
        lastSavedToHealth = false
        if let session, let builder {
            session.end()
            do {
                let samples: [HKSample] = [
                    HKQuantitySample(type: Self.distance, quantity: HKQuantity(unit: .meter(), doubleValue: v.km * 1000),
                                     start: start, end: now),
                    HKQuantitySample(type: Self.energy, quantity: HKQuantity(unit: .kilocalorie(), doubleValue: v.kcal),
                                     start: start, end: now),
                ].filter { _ in v.km > 0 }
                if !samples.isEmpty { try await builder.addSamples(samples) }
                var meta: [String: Any] = [Self.modeKey: mode.rawValue, Self.stepsKey: liveSteps,
                                           Self.templateKey: goal.templateID]
                if let g = goal.workoutGoal { meta[Self.goalKey] = g.metadataValue }
                try await builder.addMetadata(meta)
                try await builder.endCollection(at: now)
                if let w = try await builder.finishWorkout() {
                    id = w.uuid.uuidString
                    lastSavedToHealth = true
                }
            } catch {
                Self.log.error("save: \(error.localizedDescription, privacy: .public)")
                saveError = error.localizedDescription
            }
        }
        session = nil
        builder = nil
        let record = WorkoutRecord(id: id, date: start, mode: mode, steps: liveSteps, duration: v.elapsed,
                                   distanceKm: v.km, calories: Int(v.kcal.rounded()), goal: goal.workoutGoal)
        let before = workouts
        lastRecord = record
        lastRawKm = liveRawKm
        if !isPlain { for pb in Nano7PersonalBest.newBests(record, before: before) {
            if let line = Nano7VoiceScript.attaboy(personalBest: pb) { voice.attaboy(line, settings: settings) }
        } }
        machine = Nano7WorkoutMachine()
        self.goal = nil
        clio.follow(nil)
        followWalk()
        await refresh()
    }

    /// Calibrate from the last run's summary: `actualKm` is the real distance.
    @discardableResult
    func calibrate(actualKm: Double) -> Bool {
        guard let r = lastRecord else { return false }
        var c = settings.calibration
        guard c.calibrate(measuredKm: r.distanceKm, actualKm: actualKm, seconds: r.duration) else { return false }
        settings.calibration = c
        return true
    }

    /// History › Clear: this app's workouts of that month (others' cannot be deleted).
    func clear(_ records: [WorkoutRecord]) async {
        guard let store else { return }
        let ids = records.map(\.id).filter { ownWorkoutIDs.contains($0) }.compactMap(UUID.init(uuidString:))
        guard !ids.isEmpty else { return }
        let q = HKSampleQueryDescriptor(predicates: [.workout(HKQuery.predicateForObjects(with: Set(ids)))],
                                        sortDescriptors: [])
        if let list = try? await q.result(for: store), !list.isEmpty {
            do { try await store.delete(list) } catch {
                Self.log.error("delete: \(error.localizedDescription, privacy: .public)")
            }
        }
        await refresh()
    }

    func canClear(_ records: [WorkoutRecord]) -> Bool { records.contains { ownWorkoutIDs.contains($0.id) } }
}

// MARK: - Spoken feedback

/// Plays the firmware's voice clips (`Fitness/Voices/<voice>.json` + `.m4a`, each clip
/// a complete AAC file inside the pack). English uses `*_ENUS_voi`; Chinese the
/// firmware's only Chinese voice, Mandarin `*_ZHCN_voi` (the nano had no zh-TW voice).
@MainActor
final class Nano7FitnessVoice: NSObject, AVAudioPlayerDelegate {
    private struct Pack {
        let phrases: [String: [Int]]
        let paths: [Int: (Int, Int)]
        let audio: Data
    }

    private var packs: [String: Pack] = [:]
    private var queue: [Data] = []
    private var player: AVAudioPlayer?

    var language: Nano7VoiceScript.Language {
        Nano7Assets.shared.language == "zh_TW" ? .mandarin : .english
    }

    private func pack(_ name: String) -> Pack? {
        if let p = packs[name] { return p }
        guard let dir = Bundle.main.url(forResource: "NanoAssets7", withExtension: nil)?.appending(path: "Fitness/Voices"),
              let json = try? Data(contentsOf: dir.appending(path: "\(name).json")),
              let obj = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let phrases = obj["phrases"] as? [String: [Int]],
              let rawPaths = obj["paths"] as? [String: [Int]],
              let audio = try? Data(contentsOf: dir.appending(path: "\(name).m4a"), options: .mappedIfSafe)
        else { return nil }
        var paths: [Int: (Int, Int)] = [:]
        for (k, v) in rawPaths where v.count == 2 { if let i = Int(k) { paths[i] = (v[0], v[1]) } }
        let p = Pack(phrases: phrases, paths: paths, audio: audio)
        packs[name] = p
        return p
    }

    private func packName(_ kind: String, _ settings: Nano7FitnessSettings) -> String? {
        guard settings.voice != .off else { return nil }
        return "\(kind)_\(settings.voice == .male ? "male" : "female")_\(language == .english ? "ENUS" : "ZHCN")_voi"
    }

    /// Each inner list is one prompt's phrase keys, spoken in order.
    func say(_ prompts: [[String]], settings: Nano7FitnessSettings) {
        guard let name = packName("sports", settings), let p = pack(name) else { return }
        enqueue(prompts.flatMap { $0 }, p)
    }

    func attaboy(_ phrase: String, settings: Nano7FitnessSettings) {
        guard let name = packName("attaboy", settings), let p = pack(name) else { return }
        // The Chinese pack's keys are the English text up to the first "!" or ",".
        let key = p.phrases.keys.first { $0.caseInsensitiveCompare(phrase) == .orderedSame }
            ?? p.phrases.keys.first { $0.lowercased().hasSuffix(phrase.split(separator: ",").last.map(String.init)?.lowercased() ?? "") }
        if let key { enqueue([key], p) }
    }

    private func enqueue(_ keys: [String], _ p: Pack) {
        for k in keys {
            for id in p.phrases[k] ?? [] where id >= 0 {
                guard let (off, len) = p.paths[id], off + len <= p.audio.count else { continue }
                queue.append(p.audio.subdata(in: off..<(off + len)))
            }
        }
        if player == nil { next() }
    }

    private func next() {
        guard !queue.isEmpty else { player = nil; return }
        let clip = queue.removeFirst()
        player = try? AVAudioPlayer(data: clip, fileTypeHint: AVFileType.m4a.rawValue)
        player?.delegate = self
        if player?.play() != true { next() }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.next() }
    }
}

/// The newest heart-rate sample in Health, shown where the nano shows a linked monitor.
struct Nano7HeartRateReading: Equatable, Sendable {
    let bpm: Int
    let date: Date
}

/// Average and maximum heart rate during a workout.
struct Nano7HeartRateSummary: Equatable, Sendable {
    let average: Int
    let max: Int
}

#if DEBUG
/// `-nano7SeedHealth YES`: sample steps and runs in the simulator's Health, marked
/// with `NanoDebugSample` (written by this app, so History can clear them).
enum Nano7FitnessSeeder {
    static func seed(_ store: HKHealthStore) async {
        let key = "nano7.fitness.seeded"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        let cal = Calendar.current
        let now = Date()
        var samples: [HKSample] = []
        for d in 0..<40 {
            guard let day = cal.date(byAdding: .day, value: -d, to: cal.startOfDay(for: now)) else { continue }
            let steps = Double(3000 + (d * 1371) % 9000)
            let start = day.addingTimeInterval(9 * 3600)
            let end = d == 0 ? min(now, start.addingTimeInterval(3600)) : start.addingTimeInterval(3600)
            guard end > start else { continue }
            let meta = ["NanoDebugSample": true]
            samples.append(HKQuantitySample(type: Nano7FitnessModel.steps, quantity: HKQuantity(unit: .count(), doubleValue: steps),
                                            start: start, end: end, metadata: meta))
            samples.append(HKQuantitySample(type: Nano7FitnessModel.distance,
                                            quantity: HKQuantity(unit: .meter(), doubleValue: steps * 0.72),
                                            start: start, end: end, metadata: meta))
            samples.append(HKQuantitySample(type: Nano7FitnessModel.energy,
                                            quantity: HKQuantity(unit: .kilocalorie(), doubleValue: steps * 0.04),
                                            start: start, end: end, metadata: meta))
        }
        do { try await store.save(samples) } catch {
            Nano7FitnessModel.log.error("seed: \(error.localizedDescription, privacy: .public)")
            return
        }
        // Three runs: 5.3 km in 27 min, 10.2 km in 58 min, 3.1 km in 17 min.
        for (daysAgo, km, minutes) in [(2, 5.3, 27.0), (9, 10.2, 58.0), (31, 3.1, 17.0)] {
            guard let start = cal.date(byAdding: .day, value: -daysAgo, to: now) else { continue }
            let end = start.addingTimeInterval(minutes * 60)
            let config = HKWorkoutConfiguration()
            config.activityType = .running
            let b = HKWorkoutBuilder(healthStore: store, configuration: config, device: .local())
            do {
                try await b.beginCollection(at: start)
                try await b.addSamples([
                    HKQuantitySample(type: Nano7FitnessModel.distance, quantity: HKQuantity(unit: .meter(), doubleValue: km * 1000),
                                     start: start, end: end),
                    HKQuantitySample(type: Nano7FitnessModel.energy, quantity: HKQuantity(unit: .kilocalorie(), doubleValue: km * 70),
                                     start: start, end: end),
                ])
                try await b.addMetadata([Nano7FitnessModel.modeKey: WorkoutMode.runBasic.rawValue, "NanoDebugSample": true,
                                         Nano7FitnessModel.stepsKey: Int(km * 1300)])
                try await b.endCollection(at: end)
                _ = try await b.finishWorkout()
            } catch {
                Nano7FitnessModel.log.error("seed run: \(error.localizedDescription, privacy: .public)")
            }
        }
        UserDefaults.standard.set(true, forKey: key)
    }
}
#endif
