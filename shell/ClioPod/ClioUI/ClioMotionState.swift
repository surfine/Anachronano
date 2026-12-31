import NanoOnWatchCore
import SwiftUI

/// Values that a finger moves and springs settle, readable at any instant.
/// Each value is either under a finger (`track`) or on a spring path; a finger
/// that lands mid-flight takes it from exactly where it is on screen (`grab`),
/// and letting go hands the finger's speed to the spring (`animate`).
///
/// Draw with `ClioMotionView`, which redraws with the display only while
/// something moves.
@MainActor @Observable
final class ClioMotionState {
    private var paths: [String: ClioSpringPath] = [:]
    private var held: [String: Double] = [:]
    private var until: Double = 0
    /// Bumped when the last spring settles, so the display link can pause.
    private(set) var settled = 0
    @ObservationIgnored private var wake: Task<Void, Never>?

    static var now: Double { Date.timeIntervalSinceReferenceDate }

    func value(_ key: String, at time: Double = ClioMotionState.now) -> Double {
        if let v = held[key] { return v }
        return paths[key]?.value(at: time) ?? 0
    }

    func velocity(_ key: String, at time: Double = ClioMotionState.now) -> Double {
        held[key] != nil ? 0 : (paths[key]?.velocity(at: time) ?? 0)
    }

    var isMoving: Bool { !held.isEmpty || ClioMotionState.now < until }

    /// Under a finger (or stopped by one) right now.
    func isHeld(_ key: String) -> Bool { held[key] != nil }

    func isMoving(_ key: String) -> Bool {
        held[key] != nil || (paths[key].map { !$0.isSettled(at: ClioMotionState.now) } ?? false)
    }

    /// Stops the value where it is on screen and returns that position.
    @discardableResult
    func grab(_ key: String) -> Double {
        let v = value(key)
        held[key] = v
        return v
    }

    /// The finger has it here.
    func track(_ key: String, _ value: Double) {
        held[key] = value
    }

    /// Jumps there with no motion.
    func set(_ key: String, _ value: Double) {
        held[key] = nil
        paths[key] = .at(value, time: ClioMotionState.now)
    }

    /// Springs from wherever the value is to `target`. With no `velocity`
    /// it keeps its current speed (so retargeting mid-flight never brakes).
    func animate(_ key: String, to target: Double, velocity: Double? = nil,
                 spring: ClioSpring = .smooth, from start: Double? = nil) {
        let t = ClioMotionState.now
        let from = start ?? value(key, at: t)
        let v = velocity ?? self.velocity(key, at: t)
        held[key] = nil
        let path = ClioSpringPath(from: from, to: target, velocity: v, start: t, spring: spring)
        paths[key] = path
        extend(to: path.settleTime())
    }

    private func extend(to end: Double) {
        guard end > until else { return }
        until = end
        wake?.cancel()
        wake = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, end - ClioMotionState.now) + 0.02))
            guard !Task.isCancelled, let self else { return }
            self.settled += 1
        }
    }
}

/// Redraws its content every frame while `motion` moves; still otherwise.
struct ClioMotionView<Content: View>: View {
    let motion: ClioMotionState
    @ViewBuilder let content: (Double) -> Content

    var body: some View {
        let _ = motion.settled
        TimelineView(.animation(paused: !motion.isMoving)) { context in
            content(context.date.timeIntervalSinceReferenceDate)
        }
    }
}
