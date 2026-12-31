import AppIntents
import Foundation
#if os(iOS)
import ActivityKit

/// A recording under way, on the Lock Screen and in the Dynamic Island. The system asks
/// for it: a recording started outside the app has to be seen for as long as it runs.
nonisolated struct ClioMemoAttributes: ActivityAttributes {
    typealias ContentState = ClioMemoState
    var title: String
}

nonisolated struct ClioMemoState: Codable, Hashable, Sendable {
    /// When it would have begun without its pauses.
    var from: Date
    /// Seconds so far, while it is paused.
    var pausedAt: TimeInterval?
}

/// Starts a memo, and stops it the next time: Control Center, Lock Screen, Action
/// Button and Shortcuts, without opening the app.
struct ClioRecordMemoIntent: AudioRecordingIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Record Voice Memo"
    static let description = IntentDescription("Start recording a voice memo. Run it again to stop.")
    static let supportedModes: IntentModes = [.background, .foreground(.dynamic)]

    @MainActor func perform() async throws -> some IntentResult {
        #if !NANO_WIDGET_EXTENSION
        let runtime = ClioRuntime.shared
        if runtime.memos.recorder.phase != .idle {
            runtime.memos.recorder.stop()
        } else {
            // The microphone is asked for once, and only on screen.
            if !MemoRecorder.isAllowed {
                try await continueInForeground(alwaysConfirm: false)
                runtime.route = .memos
            }
            await runtime.recordMemo()
        }
        #endif
        return .result()
    }
}

/// Pause and go on, on the recording's card.
struct ClioPauseMemoIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Pause Voice Memo"
    static let isDiscoverable = false

    @MainActor func perform() async throws -> some IntentResult {
        #if !NANO_WIDGET_EXTENSION
        let recorder = ClioRuntime.shared.memos.recorder
        recorder.phase == .paused ? recorder.resume() : recorder.pause()
        #endif
        return .result()
    }
}
#else
/// On the watch the app opens: speaking to a watch is done looking at it.
struct ClioRecordMemoIntent: AppIntent {
    static let title: LocalizedStringResource = "Record Voice Memo"
    static let description = IntentDescription("Start recording a voice memo. Run it again to stop.")
    static let supportedModes: IntentModes = .foreground

    @MainActor func perform() async throws -> some IntentResult {
        #if !NANO_WIDGET_EXTENSION
        ClioWatchModel.shared.toggleMemo()
        #endif
        return .result()
    }
}
#endif
