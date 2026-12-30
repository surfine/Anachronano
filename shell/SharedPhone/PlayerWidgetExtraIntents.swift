import AppIntents
import Foundation

// Widget-only buttons added with the widget redesign. Kept apart from
// Nano7WidgetIntents.swift; same rule: AudioPlaybackIntent runs in the app's
// process, and the extension's copy does nothing.

/// The large and medium widgets' ⏮ (the nano's rule: past 3 s restarts the song).
struct PlayerPreviousTrackWidgetIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Previous"
    static let description = IntentDescription("Restart the song, or go to the previous song if under 3 seconds.")
    static let isDiscoverable = false
    static let supportedModes: IntentModes = .background

    func perform() async throws -> some IntentResult {
        #if !NANO_WIDGET_EXTENSION
        await MainActor.run { PlayerRuntime.shared.previous() }
        #endif
        return .result()
    }
}
