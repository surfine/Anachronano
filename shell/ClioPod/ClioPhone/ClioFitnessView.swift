import NanoOnWatchCore
import SwiftUI

/// Fitness: steps today, walks and runs saved to Health, and heart rate. Dawn
/// light, words in the three white brightnesses, actions as corner glass.
struct ClioFitnessView: View {
    @Bindable var runtime: ClioRuntime
    @Environment(\.clioStackNamespace) private var stackNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var showsPlan = false
    private var plan: ClioFitnessPlan { .shared }

    private var fitness: ClioFitnessModel { runtime.fitness }

    var body: some View {
        ZStack {
            ClioLight(palette: ClioLightName.dawn.palette, sourceID: ClioLightName.dawn.rawValue,
                      wash: fitness.isWorkingOut && fitness.isPaused ? .paused : nil)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ClioScreenTitle(title: String(localized: "fitness"))
                        .clioMatched(id: ClioHomeWord.fitness.matchedID,
                                     namespace: stackNamespace, reduceMotion: reduceMotion)
                        .padding(.top, ClioLayout.titleBelowBar)
                    // iPad: today on the left, recent workouts on the right.
                    ClioPageColumns(turnsLines: true) {
                        stepsBlock
                        if fitness.isWorkingOut {
                            liveBlock
                        } else {
                            planLine
                        }
                        if let message = fitness.message {
                            Text(message)
                                .font(ClioType.note13())
                                .clioOnLight(.glow)
                                .padding(.top, 12)
                        }
                    } secondary: {
                        if !fitness.isWorkingOut {
                            if !fitness.recent.isEmpty { recentBlock }
                            if !fitness.records.isEmpty { ClioWorkoutRecordsBlock(records: fitness.records) }
                        }
                    }
                }
                .padding(.horizontal, ClioLayout.leading)
                .padding(.bottom, ClioLayout.sectionGap)
                .clioReadableMeasure(maxWidth: clioWideMeasure)
            }
            .scrollIndicators(.hidden)
            .refreshable { await fitness.refresh() }
            .clioPageBar(title: String(localized: "fitness"))
            .clioBottomBar { actionBar }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: fitness.isWorkingOut)
        .sensoryFeedback(.success, trigger: fitness.goalReached) { _, now in now }
        .sheet(isPresented: $showsPlan) { ClioFitnessPlanSheet(runtime: runtime) }
        .task {
            await fitness.open()
            fitness.startLiveTodayUpdates()
            defer { fitness.stopLiveTodayUpdates() }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled else { break }
                if scenePhase == .active {
                    await fitness.refresh()
                }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                Task { await fitness.refresh() }
            }
        }
    }

    private var stepsBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: "steps today"))
                .font(ClioType.secondary15())
                .clioOnLight(.glow)
                .padding(.top, ClioLayout.titleGap)
            Text("\(fitness.stepsToday)")
                .font(ClioType.big72())
                .tracking(ClioType.stepsTracking)
                .monospacedDigit()
                .clioOnLight(.focus)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .contentTransition(.numericText())
            if plan.dailySteps > 0 {
                ClioGoalLine(fraction: Double(fitness.stepsToday) / Double(plan.dailySteps),
                             text: fitness.stepsToday >= plan.dailySteps ? String(localized: "goal reached")
                                 : String(localized: "\((plan.dailySteps - fitness.stepsToday).formatted()) to go"))
                    .padding(.bottom, 6)
            }
            HStack(spacing: 24) {
                metric(label: String(localized: "distance"), value: String(format: "%.1f km", fitness.distanceTodayKm))
                metric(label: String(localized: "heart"), value: fitness.restingHeartRate.map { "\($0) bpm" } ?? "—")
            }
        }
    }

    /// The goal and the sprint song as set: a tap changes them.
    private var planLine: some View {
        ClioTextToggle(title: plan.goal.map { String(localized: "goal: \(ClioGoal.text($0))") } ?? String(localized: "set a goal"),
                       active: plan.goal != nil) { showsPlan = true }
            .padding(.top, 16)
            .accessibilityIdentifier("clio.fitness.goal")
    }

    private func metric(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(ClioType.note13())
                .clioOnLight(.glow)
            Text(value)
                .font(ClioType.row22())
                .clioOnLight(.secondary)
                .monospacedDigit()
        }
    }

    private var liveBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: "workout"))
                .font(ClioType.secondary15())
                .clioOnLight(.glow)
                .padding(.top, 24)
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                Text(ClioClockModel.format(fitness.elapsed, hundredths: false))
                    .font(ClioType.title48())
                    .tracking(ClioType.workoutTracking)
                    .monospacedDigit()
                    .clioOnLight(.focus)
            }
            if let goal = fitness.goal {
                ClioGoalLine(fraction: goal.progress(elapsed: fitness.elapsed, distanceKm: fitness.liveKm, calories: Int(fitness.liveKcal)),
                             text: ClioGoal.left(goal, elapsed: fitness.elapsed, km: fitness.liveKm, kcal: Int(fitness.liveKcal)))
                    .padding(.bottom, 6)
            }
            HStack(spacing: 24) {
                metric(label: String(localized: "distance"), value: String(format: "%.2f km", fitness.liveKm))
                metric(label: String(localized: "steps"), value: "\(fitness.liveSteps)")
                metric(label: String(localized: "heart"), value: fitness.liveHeartRate.map { "\($0) bpm" } ?? "—")
            }
            if fitness.isPaused {
                Text(String(localized: "paused"))
                    .font(ClioType.secondary15())
                    .clioOnLight(.glow)
                    .padding(.top, 4)
            }
        }
    }

    private var recentBlock: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(String(localized: "recent workouts"))
                .font(ClioType.secondary15())
                .clioOnLight(.glow)
                .padding(.top, 24)
                .padding(.bottom, 8)
            ForEach(fitness.recent) { item in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.kind == .walk ? String(localized: "walk") : String(localized: "run"))
                            .font(ClioType.row22())
                            .clioOnLight(.focus)
                        Text(item.date.formatted(date: .abbreviated, time: .shortened))
                            .font(ClioType.secondary15())
                            .clioOnLight(.secondary)
                    }
                    Spacer(minLength: 8)
                    Text("\(Int(item.seconds / 60)) min  " + String(format: "%.1f km", item.km))
                        .font(ClioType.secondary15())
                        .clioOnLight(.glow)
                        .monospacedDigit()
                }
                .padding(.vertical, 12)
            }
        }
    }

    @ViewBuilder
    private var actionBar: some View {
        HStack {
            if fitness.isWorkingOut {
                if fitness.canPause {
                    ClioGlassCapsuleButton(systemName: fitness.isPaused ? "play.fill" : "pause.fill",
                                           title: fitness.isPaused ? String(localized: "resume") : String(localized: "pause")) {
                        fitness.togglePause()
                    }
                }
                Spacer()
                if let song = plan.sprint {
                    ClioGlassCapsuleButton(systemName: "bolt.fill", title: String(localized: "sprint")) {
                        runtime.play([song], startAt: 0)
                    }
                    Spacer()
                }
                ClioGlassCapsuleButton(systemName: "stop.fill", title: String(localized: "stop")) {
                    Task { await fitness.end() }
                }
            } else if fitness.access == .denied {
                Text(String(localized: "Health access is off."))
                    .font(ClioType.note13())
                    .clioOnLight(.secondary)
                    .padding(.leading, ClioLayout.leading)
                Spacer()
                ClioGlassCapsuleButton(systemName: nil, title: String(localized: "allow")) {
                    Task { await fitness.open() }
                }
            } else {
                ClioGlassCapsuleButton(systemName: "figure.walk", title: String(localized: "walk")) {
                    Task { await fitness.start(.walk) }
                }
                Spacer()
                ClioGlassCapsuleButton(systemName: "figure.run", title: String(localized: "run")) {
                    Task { await fitness.start(.run) }
                }
            }
        }
    }
}
