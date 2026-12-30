import AVFoundation
import Foundation
import NanoOnWatchCore
import Observation

/// 補充 2「組合鍵」：使用者要求的擴充（非韌體）。
///
/// Headphones seen on the current audio route, in first-seen order (slots 1–3),
/// each with its own remembered noise control mode. Stored in the App Group so
/// the App Intent and both apps' settings screens read the same list.
@MainActor
@Observable
final class ComboKeyHeadphoneStore {
    struct Headphone: Identifiable, Codable, Equatable, Sendable {
        var id: String
        var name: String
        var mode: ComboKeyNoiseMode
    }

    static let shared = ComboKeyHeadphoneStore()
    static let maxHeadphones = 3
    static let storageKey = "comboKey.headphones.v1"

    private(set) var headphones: [Headphone]
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults? = nil) {
        let suite = defaults ?? UserDefaults(suiteName: AppIdentity.appGroupID) ?? .standard
        self.defaults = suite
        self.headphones = []
        load()
    }

    private func load() {
        guard let data = defaults.data(forKey: Self.storageKey),
              let decoded = try? JSONDecoder().decode([Headphone].self, from: data) else { return }
        headphones = Array(decoded.filter { !$0.id.isEmpty && !$0.name.isEmpty }.prefix(Self.maxHeadphones))
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(headphones) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }

    /// Whether an audio route output is a Bluetooth headphone (AirPods and other
    /// Bluetooth earphones). Speaker, wired and CarPlay outputs are not recorded.
    static func isBluetoothHeadphone(_ output: AVAudioSessionPortDescription) -> Bool {
        switch output.portType {
        case .bluetoothA2DP, .bluetoothHFP, .bluetoothLE:
            return true
        default:
            return output.portType.rawValue.hasPrefix("Bluetooth")
        }
    }

    /// Reads the current audio route and remembers the first Bluetooth headphone.
    /// Returns slot 0 when none is connected (or a fourth headphone appears).
    @discardableResult
    func rememberCurrentRoute() -> (slot: Int, headphone: Headphone?) {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        guard let output = outputs.first(where: Self.isBluetoothHeadphone) else { return (0, nil) }
        let name = output.portName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return (0, nil) }
        let uid = output.uid.trimmingCharacters(in: .whitespacesAndNewlines)
        let slot = remember(id: uid.isEmpty ? name : uid, name: name)
        guard (1...Self.maxHeadphones).contains(slot) else { return (0, nil) }
        return (slot, headphones[slot - 1])
    }

    /// Slot 1...3, or 0 when the headphone is not recorded (the list is full or
    /// the name is empty). First sighting takes the next free slot.
    @discardableResult
    func remember(id: String, name: String) -> Int {
        guard !id.isEmpty, !name.isEmpty else { return 0 }
        if let index = headphones.firstIndex(where: { $0.id == id }) {
            if headphones[index].name != name {
                headphones[index].name = name
                save()
            }
            return index + 1
        }
        if let index = headphones.firstIndex(where: { $0.name == name }) {
            headphones[index].id = id
            save()
            return index + 1
        }
        guard headphones.count < Self.maxHeadphones else { return 0 }
        headphones.append(Headphone(id: id, name: name, mode: .noiseCancellation))
        save()
        return headphones.count
    }

    func headphone(atSlot slot: Int) -> Headphone? {
        guard (1...headphones.count).contains(slot) else { return nil }
        return headphones[slot - 1]
    }

    func slot(for id: String) -> Int {
        headphones.firstIndex(where: { $0.id == id }).map { $0 + 1 } ?? 0
    }

    func mode(for id: String) -> ComboKeyNoiseMode {
        headphones.first(where: { $0.id == id })?.mode ?? .noiseCancellation
    }

    func setMode(_ mode: ComboKeyNoiseMode, forID id: String) {
        guard let index = headphones.firstIndex(where: { $0.id == id }) else { return }
        guard headphones[index].mode != mode else { return }
        headphones[index].mode = mode
        save()
    }

    func moveUp(id: String) {
        guard let index = headphones.firstIndex(where: { $0.id == id }), index > 0 else { return }
        headphones.swapAt(index, index - 1)
        save()
    }

    func moveDown(id: String) {
        guard let index = headphones.firstIndex(where: { $0.id == id }), index < headphones.count - 1 else { return }
        headphones.swapAt(index, index + 1)
        save()
    }

    func remove(id: String) {
        guard let index = headphones.firstIndex(where: { $0.id == id }) else { return }
        headphones.remove(at: index)
        save()
    }

    /// The per-headphone mode memory the pure Core resolver works on.
    var modeState: ComboKeyModeState {
        var state = ComboKeyModeState()
        for headphone in headphones {
            state.set(headphone.mode, for: headphone.id)
        }
        return state
    }

    #if DEBUG
    /// Demo headphones for screenshots and launch-argument simulations.
    func seedDemoHeadphones() {
        headphones = [
            Headphone(id: "demo-airpods-pro", name: "AirPods Pro", mode: .noiseCancellation),
            Headphone(id: "demo-airpods-max", name: "AirPods Max", mode: .transparency),
            Headphone(id: "demo-airpods-4", name: "AirPods 4", mode: .noiseCancellation),
        ]
        save()
    }
    #endif
}
