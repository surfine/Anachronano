import NanoOnWatchCore
import SwiftUI

/// What the listener set for their workouts: the goal, the steps for a day and
/// the song for the last stretch.
@MainActor
@Observable
final class ClioFitnessPlan {
    static let shared = ClioFitnessPlan()

    var goal: WorkoutGoal? = ClioGoal.saved { didSet { ClioGoal.saved = goal } }
    var dailySteps = UserDefaults.standard.integer(forKey: ClioGoal.stepsKey) {
        didSet { UserDefaults.standard.set(dailySteps, forKey: ClioGoal.stepsKey) }
    }
    var sprint: MusicEntry? {
        didSet { UserDefaults.standard.set(sprint.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.sprintKey) }
    }
    private static let sprintKey = "cliopod.fitness.sprint"

    private init() {
        sprint = UserDefaults.standard.data(forKey: Self.sprintKey).flatMap { try? JSONDecoder().decode(MusicEntry.self, from: $0) }
    }
}

/// The plan as a sheet: goal, day, and the song for the last stretch.
struct ClioFitnessPlanSheet: View {
    let runtime: ClioRuntime
    @Environment(\.dismiss) private var dismiss
    @Bindable private var plan = ClioFitnessPlan.shared

    var body: some View {
        ClioSheetPage(title: String(localized: "goals"), closeTitle: String(localized: "Done"), onClose: { dismiss() }) {
            section(String(localized: "workout goal"))
            choice(String(localized: "none"), on: plan.goal == nil) { plan.goal = nil }
            ForEach(WorkoutGoal.Kind.allCases, id: \.self) { kind in
                Text(ClioGoal.kindName(kind))
                    .font(ClioType.note13())
                    .clioOnLight(.glow)
                    .padding(.top, 4)
                ClioWrapRow(spacing: 18, lineSpacing: 6) {
                    ForEach(ClioGoal.choices(kind), id: \.self) { goal in
                        choice(ClioGoal.text(goal), on: plan.goal == goal) { plan.goal = goal }
                    }
                }
            }
            section(String(localized: "steps a day"))
            ClioWrapRow(spacing: 18, lineSpacing: 6) {
                ForEach(ClioGoal.stepChoices, id: \.self) { steps in
                    choice(steps == 0 ? String(localized: "none") : steps.formatted(), on: plan.dailySteps == steps) { plan.dailySteps = steps }
                }
            }
            section(String(localized: "sprint song"))
            if let song = plan.sprint {
                ClioListRow(title: song.title, subtitle: song.artist, trailing: String(localized: "remove"), trailingIsAction: true) {
                    plan.sprint = nil
                }
            } else {
                Text(String(localized: "Hold any song and choose Use as Sprint Song. During a workout, one tap plays it."))
                    .font(ClioType.body17())
                    .clioOnLight(.glow)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .sensoryFeedback(.selection, trigger: plan.goal)
        .sensoryFeedback(.selection, trigger: plan.dailySteps)
    }

    private func section(_ title: String) -> some View {
        Text(title)
            .font(ClioType.row22(title))
            .clioOnLight(.focus)
            .padding(.top, 16)
            .accessibilityAddTraits(.isHeader)
    }

    private func choice(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        ClioTextToggle(title: title, active: on, action: action)
            .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// Personal bests and totals, from the walks and runs in Health.
struct ClioWorkoutRecordsBlock: View {
    let records: WorkoutRecords

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            title(String(localized: "bests"))
            if let run = records.farthestRun, run.distanceKm > 0 {
                row(String(localized: "farthest run"), km(run.distanceKm), run.date)
            }
            if let run = records.longestRun { row(String(localized: "longest run"), time(run.duration), run.date) }
            if let pace = records.fastestKilometrePace { row(String(localized: "fastest kilometre"), time(pace), nil) }
            if let best = records.mostCalories, best.calories > 0 {
                row(String(localized: "most calories"), "\(best.calories) kcal", best.date)
            }
            title(String(localized: "totals"))
            row(String(localized: "workouts"), "\(records.totals.count)", nil)
            row(String(localized: "distance"), km(records.totals.totalDistanceKm), nil)
            row(String(localized: "time"), time(records.totals.totalDuration), nil)
            if records.totals.totalCalories > 0 { row(String(localized: "calories"), "\(records.totals.totalCalories) kcal", nil) }
        }
    }

    private func title(_ text: String) -> some View {
        Text(text)
            .font(ClioType.secondary15())
            .clioOnLight(.glow)
            .padding(.top, 24)
            .padding(.bottom, 4)
            .accessibilityAddTraits(.isHeader)
    }

    private func row(_ name: String, _ value: String, _ date: Date?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(name)
                .font(ClioType.body17())
                .clioOnLight(.focus)
            if let date {
                Text(date.formatted(date: .abbreviated, time: .omitted))
                    .font(ClioType.note13())
                    .clioOnLight(.glow)
            }
            Spacer(minLength: 8)
            Text(value)
                .font(ClioType.body17())
                .monospacedDigit()
                .clioOnLight(.secondary)
        }
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
    }

    private func km(_ value: Double) -> String { value.formatted(.number.precision(.fractionLength(1))) + " km" }
    private func time(_ seconds: TimeInterval) -> String { ClioTime.playback(seconds) }
}
