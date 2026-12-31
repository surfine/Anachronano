import NanoOnWatchCore
import SwiftUI

/// The words and lines for a workout's goal, on iPhone and Apple Watch.
enum ClioGoal {
    static let key = "cliopod.fitness.goal"
    static let stepsKey = "cliopod.fitness.dailySteps"
    /// 0: no daily goal.
    static let stepChoices = [0, 3_000, 5_000, 7_500, 10_000, 12_500, 15_000, 20_000]

    static var saved: WorkoutGoal? {
        get { UserDefaults.standard.string(forKey: key).flatMap(WorkoutGoal.init(metadataValue:)) }
        set { UserDefaults.standard.set(newValue?.metadataValue, forKey: key) }
    }

    /// The nano's presets, in the listener's own units.
    static func choices(_ kind: WorkoutGoal.Kind) -> [WorkoutGoal] {
        WorkoutPreset.presets(for: kind, metric: true).map(\.goal)
    }

    static func text(_ goal: WorkoutGoal) -> String {
        switch goal {
        case .time(let seconds): return String(localized: "\(Int(seconds / 60)) min")
        case .calories(let kcal): return String(localized: "\(kcal) kcal")
        case .distance(let km):
            if abs(km - 21.0975) < 0.05 { return String(localized: "half marathon") }
            if abs(km - 42.195) < 0.05 { return String(localized: "marathon") }
            return km.formatted(.number.precision(.fractionLength(0...1))) + " km"
        }
    }

    static func kindName(_ kind: WorkoutGoal.Kind) -> String {
        switch kind {
        case .time: String(localized: "time")
        case .distance: String(localized: "distance")
        case .calories: String(localized: "calories")
        }
    }

    /// The mode a run with this goal is saved as.
    static func runMode(_ goal: WorkoutGoal?) -> WorkoutMode {
        switch goal?.kind {
        case nil: .runBasic
        case .time: .runTime
        case .distance: .runDistance
        case .calories: .runCalories
        }
    }

    /// What is left, or that it is done.
    static func left(_ goal: WorkoutGoal, elapsed: TimeInterval, km: Double, kcal: Int) -> String {
        let rest = goal.remaining(elapsed: elapsed, distanceKm: km, calories: kcal)
        guard rest > 0 else { return String(localized: "goal reached") }
        let amount: String = switch goal {
        case .time: Duration.seconds(rest.rounded(.up)).formatted(.time(pattern: rest >= 3600 ? .hourMinuteSecond : .minuteSecond))
        case .distance: rest.formatted(.number.precision(.fractionLength(2))) + " km"
        case .calories: "\(Int(rest.rounded(.up))) kcal"
        }
        return String(localized: "\(amount) to go")
    }
}

/// The way to a goal: one line that fills, and what is left.
struct ClioGoalLine: View {
    let fraction: Double
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Capsule()
                .fill(.white.opacity(0.25))
                .frame(height: 3)
                .overlay(alignment: .leading) {
                    GeometryReader { geo in
                        Capsule().fill(.white).frame(width: geo.size.width * min(1, max(0, fraction)))
                    }
                }
            Text(text)
                .font(ClioType.note13())
                .monospacedDigit()
                .clioOnLight(.secondary)
        }
        .animation(.easeOut(duration: 0.4), value: fraction)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(text))
    }
}
