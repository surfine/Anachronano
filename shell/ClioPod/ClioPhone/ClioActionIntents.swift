import AppIntents
import AVFoundation
import Foundation
import Observation

// Plain playback actions for the Action Button, Siri and Shortcuts (2026-12-19
// decision: ClioPod 1.0 ships these instead of Combo Key). Play / Pause and Next
// are the widget intents in SharedPhone/Nano7WidgetIntents.swift; these two add
// the rest. No parameters, and as AudioPlaybackIntents they run in ClioPod's
// process without opening a screen.

/// Remembers up to 5 Bluetooth/AirPods output devices and each device's last
/// noise-control mode in UserDefaults so the AirPods companion shortcut needs
/// zero file permissions and zero Bluetooth automations.
@MainActor
@Observable
final class ClioAirPodsStateStore {
    static let shared = ClioAirPodsStateStore()
    static let maxSlots = 5

    private static let slotsKey = "clio.airpods.slots.v1"
    private static let modePrefix = "clio.airpods.mode.v1."

    private(set) var slots: [String] = []

    private init() {
        slots = UserDefaults.standard.stringArray(forKey: Self.slotsKey) ?? []
    }

    func reload() {
        slots = UserDefaults.standard.stringArray(forKey: Self.slotsKey) ?? []
    }

    func clearSlots() {
        let defaults = UserDefaults.standard
        for name in slots {
            defaults.removeObject(forKey: Self.modePrefix + name)
        }
        defaults.removeObject(forKey: Self.modePrefix + "__default__")
        slots = []
        defaults.removeObject(forKey: Self.slotsKey)
    }

    /// Reads the currently connected headphone output, assigns/looks up its
    /// slot (1...5, or 0 when > 5), flips its saved mode, and returns `"<slot>:ANC"`
    /// or `"<slot>:TR"`.
    func toggleCurrentRoute() -> String {
        reload()
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        let headphonePorts: Set<AVAudioSession.Port> = [.bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .headphones]
        let connectedName = outputs.first { headphonePorts.contains($0.portType) }?.portName
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let slot: Int
        let modeKey: String
        if let name = connectedName, !name.isEmpty {
            modeKey = Self.modePrefix + name
            if let existing = slots.firstIndex(of: name) {
                slot = existing + 1
            } else if slots.count < Self.maxSlots {
                slots.append(name)
                UserDefaults.standard.set(slots, forKey: Self.slotsKey)
                slot = slots.count
            } else {
                slot = 0
            }
        } else {
            modeKey = Self.modePrefix + "__default__"
            slot = 1
        }

        let defaults = UserDefaults.standard
        let previous = defaults.string(forKey: modeKey) ?? "Noise Cancellation"
        if previous == "Transparency" {
            defaults.set("Noise Cancellation", forKey: modeKey)
            return "\(slot):ANC"
        } else {
            defaults.set("Transparency", forKey: modeKey)
            return "\(slot):TR"
        }
    }
}

/// Zero-permission state & device-slot resolver for the AirPods companion shortcut.
struct ClioAirPodsToggleStateIntent: AppIntent {
    static let title: LocalizedStringResource = "Toggle AirPods Noise State"
    static let description = IntentDescription("Detects the connected AirPods, remembers up to 5 slots, and toggles their saved noise control state without file permissions.")
    static let openAppWhenRun = false
    static let supportedModes: IntentModes = .background

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let token = await MainActor.run {
            ClioAirPodsStateStore.shared.toggleCurrentRoute()
        }
        return .result(value: token)
    }
}

/// Always the song before, even part-way through a song. Restart Song is its
/// own action, so one press never means two different things.
struct ClioPreviousActionIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Previous Song"
    static let description = IntentDescription("Play the song before this one in ClioPod.")
    static let supportedModes: IntentModes = .background

    func perform() async throws -> some IntentResult {
        await MainActor.run {
            let playback = PlayerRuntime.shared.playback
            guard playback.nowPlaying != nil else { return }
            playback.skipBackward()
        }
        return .result()
    }
}

struct ClioRestartActionIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Restart Song"
    static let description = IntentDescription("Play the current song in ClioPod from the beginning.")
    static let supportedModes: IntentModes = .background

    func perform() async throws -> some IntentResult {
        await MainActor.run {
            let playback = PlayerRuntime.shared.playback
            guard playback.nowPlaying != nil else { return }
            playback.seek(to: 0)
        }
        return .result()
    }
}
