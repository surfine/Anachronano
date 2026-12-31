#if os(iOS) && !PUBLIC_EDITION
import AppIntents

/// Quickplay from the Action Button or Control Center (12-20 H17): plays the
/// first thing on the home row (a pin, else what played last) without opening
/// ClioPod. With nothing there yet, it resumes what was playing.
struct ClioQuickplayActionIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "QuickPlay"
    static let description = IntentDescription("Play the first item on ClioPod's QuickPlay row.")
    static let supportedModes: IntentModes = .background

    func perform() async throws -> some IntentResult {
        #if !NANO_WIDGET_EXTENSION
        await MainActor.run {
            let quickplay = ClioQuickplay.shared
            if let item = quickplay.pins.first ?? quickplay.history.first {
                ClioRuntime.shared.playQuickplay(item)
            } else {
                Task { await PlayerRuntime.shared.run(.setPlaying(true)) }
            }
        }
        #endif
        return .result()
    }
}
#endif
