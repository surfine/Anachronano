#if os(iOS)
import AppIntents
import Foundation
import NanoOnWatchCore

/// Saves the current playback moment from anywhere: Control Center, Lock Screen,
/// Action Button, Siri, and Shortcuts (S16, S17).
struct ClioSaveMomentIntent: AppIntent {
    static let title: LocalizedStringResource = "Save This Moment"
    static let description = IntentDescription("Save the current song or episode at this second with its light and solar term.")
    static let supportedModes: IntentModes = .background

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        #if !NANO_WIDGET_EXTENSION
        let runtime = ClioRuntime.shared
        if runtime.playback.nowPlaying == nil {
            runtime.accounts.current.refreshSystemState()
            for _ in 0..<4 where runtime.playback.nowPlaying == nil {
                try? await Task.sleep(for: .milliseconds(75))
            }
        }
        if let saved = await runtime.saveMoment() {
            let name = ClioMomentText.name(saved)
            runtime.toast = String(localized: "Kept: \(name)")
            return .result(dialog: IntentDialog(stringLiteral: name))
        }
        return .result(dialog: IntentDialog(stringLiteral: String(localized: "Nothing playing")))
        #else
        return .result(dialog: IntentDialog(stringLiteral: String(localized: "Open ClioPod to save this moment.")))
        #endif
    }
}
#endif
