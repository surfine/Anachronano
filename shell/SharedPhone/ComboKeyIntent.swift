import AppIntents
import AVFoundation
import Foundation
import NanoOnWatchCore

// 補充 2「組合鍵」：使用者要求的擴充（非韌體）。
// The App Intent reads one second of system volume key changes (the user's
// Action Button + volume keys habit), classifies them with NanoOnWatchCore,
// runs the playback action on whichever source Now Playing shows (補充 1), and
// returns the action, headphone slot and target noise control mode to Shortcuts.
// The shortcut pushes and restores the system volume; this app never sets it.

nonisolated enum ComboKeyText {
    static func actionName(_ action: ComboKeyAction) -> String {
        switch action {
        case .toggleNoiseControl: "切換降噪與通透"
        case .nextTrack: "下一首"
        case .previousTrack: "上一首"
        case .forward30: "快轉 30 秒"
        case .backward15: "倒退 15 秒"
        case .unknown: "無法判斷"
        }
    }

    static func modeName(_ mode: ComboKeyNoiseMode) -> String {
        switch mode {
        case .noiseCancellation: "降噪"
        case .transparency: "通透"
        }
    }
}

/// Returned to Shortcuts by the Combo Key intent.
struct ComboKeyResultEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "組合鍵結果")
    static let defaultQuery = ComboKeyResultQuery()

    let id: String
    @Property(title: "動作") var action: String
    @Property(title: "耳機欄位") var headphoneSlot: Int
    @Property(title: "目標模式") var targetMode: String

    init(id: String = UUID().uuidString, action: String, headphoneSlot: Int, targetMode: String) {
        self.id = id
        self.action = action
        self.headphoneSlot = headphoneSlot
        self.targetMode = targetMode
    }

    init(outcome: ComboKeyOutcome) {
        self.init(action: ComboKeyText.actionName(outcome.action),
                  headphoneSlot: outcome.headphoneSlot,
                  targetMode: outcome.targetModeValue)
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(action)")
    }
}

nonisolated struct ComboKeyResultQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [ComboKeyResultEntity] { [] }
    func suggestedEntities() async throws -> [ComboKeyResultEntity] { [] }
}

/// The App Intent exposed to Shortcuts as "Combo Key".
struct ComboKeyIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "組合鍵"
    static let description = IntentDescription("讀取一秒內的音量鍵操作，執行對應動作，並回傳動作、耳機欄位與目標降噪模式。")
    static let openAppWhenRun = false
    static let supportedModes: IntentModes = .background

    @Parameter(title: "起始音量")
    var initialVolume: Double

    init() {}

    init(initialVolume: Double) {
        self.initialVolume = initialVolume
    }

    static var parameterSummary: some ParameterSummary {
        Summary("起始音量 \(\.$initialVolume)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<ComboKeyResultEntity> {
        let outcome = await ComboKeyService.run(initialVolume: initialVolume)
        let entity = await MainActor.run { ComboKeyResultEntity(outcome: outcome) }
        return .result(value: entity)
    }
}

/// Thread-safe collector for KVO volume changes during the one-second window.
nonisolated final class ComboVolumeRecorder: @unchecked Sendable {
    private let session: AVAudioSession
    private let lock = NSLock()
    private var storage: [ComboKeyVolumeChange] = []
    private var observation: NSKeyValueObservation?

    init(session: AVAudioSession) {
        self.session = session
    }

    func start() {
        lock.lock()
        storage = []
        lock.unlock()
        observation = session.observe(\.outputVolume, options: [.old, .new]) { [weak self] _, change in
            guard let self, let old = change.oldValue, let new = change.newValue, old != new else { return }
            self.append(ComboKeyVolumeChange(from: Double(old), to: Double(new)))
        }
    }

    private func append(_ change: ComboKeyVolumeChange) {
        lock.lock()
        storage.append(change)
        lock.unlock()
    }

    func stop() {
        observation?.invalidate()
        observation = nil
    }

    var events: [ComboKeyVolumeChange] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

@MainActor
enum ComboKeyService {
    static let measureDuration: Duration = .seconds(1)

    /// Runs one Combo Key press: activates the audio session without stopping
    /// other apps' playback, records KVO volume changes for one second, falls
    /// back to the start/end difference when none arrive, then resolves and
    /// executes the action.
    static func run(initialVolume: Double) async -> ComboKeyOutcome {
        let session = AVAudioSession.sharedInstance()
        let wasPlaying = isPlaybackPlaying()
        let previousCategory = session.category
        let previousMode = session.mode
        let previousOptions = session.categoryOptions
        var configured = false
        if previousCategory != .playback || previousMode != .default || !previousOptions.contains(.mixWithOthers) {
            do {
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
                configured = true
            } catch {
                // Keep the current session; KVO may still report volume keys.
            }
        }
        var activated = false
        do {
            try session.setActive(true)
            activated = true
        } catch {
            // Without an active session the start/end fallback still works.
        }
        let route = ComboKeyHeadphoneStore.shared.rememberCurrentRoute()
        let recorder = ComboVolumeRecorder(session: session)
        recorder.start()
        try? await Task.sleep(for: measureDuration)
        recorder.stop()
        let events = recorder.events
        let endVolume = Double(session.outputVolume)
        if configured {
            try? session.setCategory(previousCategory, mode: previousMode, options: previousOptions)
        }
        if activated {
            let stillPlaying = wasPlaying || isPlaybackPlaying()
            if !stillPlaying && configured {
                try? session.setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
        return evaluate(initialVolume: initialVolume, events: events, endVolume: endVolume,
                        headphone: route.headphone, slot: route.slot)
    }

    /// Pure evaluation plus the app-side effects (mode memory and playback).
    static func evaluate(initialVolume: Double, events: [ComboKeyVolumeChange], endVolume: Double,
                         headphone: ComboKeyHeadphoneStore.Headphone?, slot: Int) -> ComboKeyOutcome {
        let store = ComboKeyHeadphoneStore.shared
        var modes = store.modeState
        let outcome = ComboKeyResolver.resolve(initialVolume: initialVolume, events: events, endVolume: endVolume,
                                               headphoneID: headphone?.id, headphoneSlot: slot, modes: &modes)
        if let mode = outcome.targetMode, outcome.headphoneSlot != 0, let id = headphone?.id {
            store.setMode(mode, forID: id)
        }
        runPlayback(outcome.playback)
        return outcome
    }

    private static func isPlaybackPlaying() -> Bool {
        PlayerRuntime.shared.playback.nowPlaying?.isPlaying ?? false
    }

    static func runPlayback(_ effect: ComboKeyPlaybackEffect?) {
        guard let effect else { return }
        let runtime = PlayerRuntime.shared
        switch effect {
        case .nextTrack: runtime.comboNext()
        case .previousTrack: runtime.comboPrevious()
        case let .forward(seconds): runtime.comboSkip(by: seconds)
        case let .backward(seconds): runtime.comboSkip(by: -seconds)
        case .pause: runtime.comboPause()
        case .resume: runtime.comboResume()
        }
    }
}

#if DEBUG
/// Debug-only launch arguments: `-clioComboDemo YES` / `-nano7ComboDemo YES`
/// seed three headphones, and `-clioComboSim <scenario>` / `-nano7ComboSim`
/// runs the intent's evaluation on a simulated press set and writes the result
/// to Documents/combo-sim-result.txt. Compiled out of Release builds.
@MainActor
enum ComboKeyDebug {
    static var demoFlag: Bool {
        UserDefaults.standard.bool(forKey: "nano7ComboDemo")
    }

    static var simScenario: String? {
        UserDefaults.standard.string(forKey: "nano7ComboSim")
    }

    static func applyLaunchArgumentsIfNeeded() {
        if demoFlag { ComboKeyHeadphoneStore.shared.seedDemoHeadphones() }
    }

    static func runSimulationIfNeeded() async {
        guard let scenario = simScenario, !scenario.isEmpty else { return }
        let store = ComboKeyHeadphoneStore.shared
        if demoFlag { store.seedDemoHeadphones() }
        guard let input = Self.input(for: scenario) else {
            write("scenario=\(scenario)\nerror=unknown-scenario\n")
            return
        }
        let headphone: ComboKeyHeadphoneStore.Headphone? = input.useHeadphone
            ? (store.headphones.first ?? .init(id: "sim-headphone", name: "Sim Headphone", mode: .noiseCancellation))
            : nil
        let slot = headphone == nil ? 0 : 1
        let outcome = ComboKeyService.evaluate(initialVolume: input.initial, events: input.events,
                                               endVolume: input.end, headphone: headphone, slot: slot)
        let text = [
            "scenario=\(scenario)",
            "action=\(outcome.action.rawValue)",
            "actionName=\(ComboKeyText.actionName(outcome.action))",
            "headphoneSlot=\(outcome.headphoneSlot)",
            "targetMode=\(outcome.targetModeValue)",
            "playback=\(Self.playbackName(outcome.playback))",
            "",
        ].joined(separator: "\n")
        write(text)
    }

    static func playbackName(_ effect: ComboKeyPlaybackEffect?) -> String {
        switch effect {
        case nil: "none"
        case .nextTrack: "nextTrack"
        case .previousTrack: "previousTrack"
        case let .forward(seconds): "forward(\(Int(seconds)))"
        case let .backward(seconds): "backward(\(Int(seconds)))"
        case .pause: "pause"
        case .resume: "resume"
        }
    }

    private static func write(_ text: String) {
        let url = URL.documentsDirectory.appending(path: "combo-sim-result.txt")
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }

    private static func input(for scenario: String)
        -> (initial: Double, events: [ComboKeyVolumeChange], end: Double, useHeadphone: Bool)? {
        let step = ComboKeyClassifier.volumeStep
        func change(_ from: Double, _ to: Double) -> ComboKeyVolumeChange { .init(from: from, to: to) }
        switch scenario {
        case "none": return (0.5, [], 0.5, true)
        case "down1":
            let a = 0.5, b = a - step
            return (a, [change(a, b)], b, true)
        case "up1":
            let a = 0.5, b = a + step
            return (a, [change(a, b)], b, true)
        case "down2":
            let a = 0.5, b = a - step, c = b - step
            return (a, [change(a, b), change(b, c)], c, true)
        case "up2":
            let a = 0.5, b = a + step, c = b + step
            return (a, [change(a, b), change(b, c)], c, true)
        case "unknown":
            let a = 0.5, b = a - step, c = b - step, d = c - step
            return (a, [change(a, b), change(b, c), change(c, d)], d, true)
        case "fallbackDown1":
            let a = 0.5, b = a - step
            return (a, [], b, true)
        case "endpoint1Up1": return (1, [], 0.9625, true)
        case "endpoint1Down1": return (1, [], 0.8375, true)
        case "endpoint0Down1": return (0, [], 0.0375, true)
        case "endpoint0Up1": return (0, [], 0.1625, true)
        case "noHeadphone": return (0.5, [], 0.5, false)
        default: return nil
        }
    }
}
#endif
