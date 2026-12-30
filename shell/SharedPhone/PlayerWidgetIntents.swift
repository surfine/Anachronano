import AppIntents
import Foundation

// The intents that the widget and Control Center buttons reference. They conform to
// AudioPlaybackIntent so the system runs them in the app's process, not the widget
// extension's (Apple, "Adding interactivity to widgets and Live Activities").
// The same source belongs to both targets; in the extension copy the runner is a
// no-op, and the app copy performs the command through PlayerPlayback.

enum PlayerSharedPlaybackCommand: Sendable {
    case togglePlayPause
    case nextTrack
    case setPlaying(Bool)
}

@MainActor
enum PlayerSharedIntentRunner {
    static func run(_ command: PlayerSharedPlaybackCommand) async {
        #if NANO_WIDGET_EXTENSION
        _ = command
        #else
        await PlayerRuntime.shared.run(command)
        #endif
    }
}

struct PlayerTogglePlaybackIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play / Pause"
    static let description = IntentDescription("Play or pause what ClioPod is playing.")
    static let supportedModes: IntentModes = .background

    func perform() async throws -> some IntentResult {
        await PlayerSharedIntentRunner.run(.togglePlayPause)
        return .result()
    }
}

struct PlayerNextTrackIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Next"
    static let description = IntentDescription("Play the next song in ClioPod.")
    static let supportedModes: IntentModes = .background

    func perform() async throws -> some IntentResult {
        await PlayerSharedIntentRunner.run(.nextTrack)
        return .result()
    }
}

/// Control Center's play/pause toggle sets a Bool. Not listed in Shortcuts.
struct PlayerSetPlaybackIntent: AudioPlaybackIntent, SetValueIntent {
    static let title: LocalizedStringResource = "Set Playback"
    static let description = IntentDescription("Start or pause ClioPod playback.")
    static let isDiscoverable = false
    static let supportedModes: IntentModes = .background

    @Parameter(title: "Play")
    var value: Bool

    init() {}

    init(value: Bool) {
        self.value = value
    }

    func perform() async throws -> some IntentResult {
        await PlayerSharedIntentRunner.run(.setPlaying(value))
        return .result()
    }
}

/// Opens the app from the Control Center button.
struct PlayerOpenAppIntent: AppIntent {
    static let title: LocalizedStringResource = "Open ClioPod"
    static let description = IntentDescription("Open the ClioPod app.")
    static let isDiscoverable = false
    static let supportedModes: IntentModes = .foreground

    func perform() async throws -> some IntentResult {
        return .result()
    }
}
