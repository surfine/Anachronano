import Foundation
import NanoOnWatchCore
import Observation

/// The radio area chosen by hand in nano Settings › Radio (使用者要求的擴充，非韌體).
/// nil is Automatic: the approximate location (`RadioLocator`). Stored as a JSON string
/// in UserDefaults (`RadioArea.defaultsKey`). The iPhone sends each change to the watch (`RadioArea.syncKey`); the
/// watch has no picker of its own and uses the iPhone's choice.
@MainActor
@Observable
final class RadioAreaStore {
    static let shared = RadioAreaStore()

    /// Called after a change made on this device (the iPhone sends it to the watch).
    @ObservationIgnored var onChange: ((RadioArea?) -> Void)?

    private var current: RadioArea?
    /// The last three areas chosen on this device, newest first (ClioPod's
    /// city picker, F7 2026-12-21).
    private(set) var recent: [RadioArea] = []
    private static let recentKey = "radio.area.recent.v1"

    private init() {
        current = UserDefaults.standard.string(forKey: RadioArea.defaultsKey).flatMap { RadioArea.decode(Data($0.utf8)) }
        recent = UserDefaults.standard.data(forKey: Self.recentKey)
            .flatMap { try? JSONDecoder().decode([RadioArea].self, from: $0) } ?? []
    }

    var area: RadioArea? {
        get { current }
        set {
            guard newValue != current else { return }
            store(newValue)
            if let newValue { remember(newValue) }
            onChange?(newValue)
        }
    }

    private func remember(_ area: RadioArea) {
        recent = Array(([area] + recent.filter { $0 != area }).prefix(3))
        UserDefaults.standard.set(try? JSONEncoder().encode(recent), forKey: Self.recentKey)
    }

    /// A choice received from the iPhone: stored, not sent back.
    func apply(_ area: RadioArea?) {
        store(area)
    }

    private func store(_ area: RadioArea?) {
        current = area
        let data = RadioArea.payload(area)
        if data.isEmpty {
            UserDefaults.standard.removeObject(forKey: RadioArea.defaultsKey)
        } else {
            UserDefaults.standard.set(String(decoding: data, as: UTF8.self), forKey: RadioArea.defaultsKey)
        }
    }

    var signature: String { RadioArea.signature(area) }
}
