#if os(watchOS)
import AppIntents

struct ClioWatchPlaybackIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play / Pause"
    static let isDiscoverable = false

    @MainActor func perform() async throws -> some IntentResult {
        #if !NANO_WIDGET_EXTENSION
        ClioWatchModel.shared.togglePlayPause()
        #endif
        return .result()
    }
}
#endif
