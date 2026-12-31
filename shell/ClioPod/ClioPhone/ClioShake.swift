import NanoOnWatchCore
import SwiftUI

/// Settings › Shake to shuffle. Off until it is turned on: a run shakes an
/// iPhone too.
struct ClioShakeToShuffle: ViewModifier {
    static let key = "cliopod.shakeToShuffle"
    let runtime: ClioRuntime
    @AppStorage(key) private var enabled = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var monitor = ShakeMonitor()
    @State private var shakes = 0

    /// Not during a workout ClioPod records: the arm shakes all along.
    private var listens: Bool { enabled && scenePhase == .active && runtime.fitness.workoutKind == nil }

    func body(content: Content) -> some View {
        content
            .onChange(of: listens, initial: true) { _, on in
                if on { monitor.start(shake) } else { monitor.stop() }
            }
            .sensoryFeedback(.success, trigger: shakes)
    }

    private func shake() {
        shakes += 1
        Task { await runtime.playback.shakeToShuffle { await runtime.accounts.library.songs() } }
    }
}
