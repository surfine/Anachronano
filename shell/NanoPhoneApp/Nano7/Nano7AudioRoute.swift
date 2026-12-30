import AVFoundation
import Observation
import SwiftUI

/// The iPhone's current audio output route (`AVAudioSession.currentRoute`). The nano's
/// Bluetooth list (Settings › Bluetooth, user guide ch.12 p.50) cannot be rebuilt from
/// public Bluetooth APIs, so that screen shows what is really reachable: the outputs
/// in use now, with the firmware's "Connected" status under each device name.
@MainActor
@Observable
final class Nano7AudioRoute {
    static let shared = Nano7AudioRoute()

    struct Output: Identifiable, Equatable, Sendable {
        let id: String
        let name: String
        /// `AVAudioSessionPortDescription.portType` raw value.
        let portType: String
    }

    private(set) var outputs: [Output] = []

    private init() {
        refresh()
        NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    func refresh() {
        outputs = AVAudioSession.sharedInstance().currentRoute.outputs.map {
            Output(id: $0.uid, name: $0.portName, portType: $0.portType.rawValue)
        }
    }
}
