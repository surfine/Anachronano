#if NANO_QEMU
import NanoOnWatchCore
import Observation
import SwiftUI
import UIKit

/// How the body is shown, besides replica or firmware: colour, free view, real
/// size, and AR. The bar under the body opens these; the shells read them.
@MainActor
@Observable
final class BodyLook {
    static let shared = BodyLook()

    var showsAR = false
    /// The replica's screen, taken just before AR covers it.
    @ObservationIgnored var captureScreen: (() -> CGImage?)?
    @ObservationIgnored var replicaScreen: CGImage?

    func openAR() {
        replicaScreen = BodyFirmware.shared.runs(FaceSwitch.shared.face) ? nil : captureScreen?()
        showsAR = true
    }
    /// Drag to turn, and the body stays where you leave it.
    var freeView: Bool {
        didSet { defaults.set(freeView, forKey: "body.freeView") }
    }
    /// The body at its true millimetre size on this iPhone's screen.
    var realSize: Bool {
        didSet { defaults.set(realSize, forKey: "body.realSize") }
    }
    /// Bumped when Free View turns off, so the shells spring the body home.
    private(set) var homeTick = 0

    @ObservationIgnored private let defaults = UserDefaults.standard

    private init() {
        freeView = defaults.bool(forKey: "body.freeView")
        realSize = defaults.bool(forKey: "body.realSize")
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-nanoAR") {
            Task { try? await Task.sleep(for: .seconds(4)); openAR() }
        }
        #endif
    }

    func setFreeView(_ on: Bool) {
        freeView = on
        if !on { homeTick += 1 }
    }

    func colorID(for face: AppFace) -> String {
        let key = face == .nano6 ? "nano6.body.color" : "nano7.body.color"
        if face == .nano6 { return Nano6BodyColor.named(defaults.string(forKey: key)).id }
        return Nano7BodyColor.named(defaults.string(forKey: key)).id
    }

    func setColorID(_ id: String, for face: AppFace) {
        if face == .nano6 {
            defaults.set(Nano6BodyColor.named(id).id, forKey: "nano6.body.color")
        } else {
            let named = Nano7BodyColor.named(id).id
            defaults.set(named, forKey: "nano7.body.color")
        }
    }

    /// Points per millimetre so 1 mm on the body is 1 mm on this screen.
    static func realPointsPerMM(scale: Double) -> Double {
        let screen = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }?.screen
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.screen
        let px = max(1.0, Double(screen?.nativeScale ?? CGFloat(scale)))
        let bounds = screen?.nativeBounds ?? .zero
        let nativeW = Int32((bounds.width > 0 ? bounds.width : 1179).rounded())
        let nativeH = Int32((bounds.height > 0 ? bounds.height : 2556).rounded())
        let ppi = Double(nano_qemu_device_ppi(nativeW, nativeH, px).rounded())
        return max(0.1, ppi / 25.4 / max(1, scale))
    }
}

/// Layout that can shrink the fitted body to true physical size.
enum BodyLayoutFit {
    static func nano7(screenSize: CGSize, safeTop: Double, safeBottom: Double, displayScale: Double,
                      realSize: Bool) -> Nano7BodyLayout {
        Nano7BodyLayout(screenSize: screenSize, safeTop: safeTop, safeBottom: safeBottom,
                        displayScale: displayScale,
                        maxPointsPerMM: realSize ? BodyLook.realPointsPerMM(scale: displayScale) : nil)
    }

    static func nano6(screenSize: CGSize, safeTop: Double, safeBottom: Double, displayScale: Double,
                      realSize: Bool) -> Nano6BodyLayout {
        Nano6BodyLayout(screenSize: screenSize, safeTop: safeTop, safeBottom: safeBottom,
                        displayScale: displayScale,
                        maxPointsPerMM: realSize ? BodyLook.realPointsPerMM(scale: displayScale) : nil)
    }
}
#endif
