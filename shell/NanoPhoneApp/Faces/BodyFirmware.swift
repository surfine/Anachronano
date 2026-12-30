#if NANO_QEMU
import Observation
import SwiftUI
import UIKit

/// What each nano body's screen shows: the SwiftUI replica or the real firmware
/// (使用者要求的擴充，非韌體).
///
/// - ClioPod's "emulator" word is the one way in: it opens the body used last,
///   running its real firmware.
/// - The bar under each body switches between replica and firmware and goes
///   back to where the firmware was entered from. Each body remembers its mode.
///
/// The machine runs only while its screen is in front; leaving saves and pauses it.
@MainActor
@Observable
final class BodyFirmware {
    static let shared = BodyFirmware()
    /// The emulator's word on ClioPod's Home.
    static let wordID = "emulator"

    private(set) var seven: Bool
    private(set) var six: Bool
    /// The body the emulator entries open.
    private(set) var last: AppFace
    /// The firmware's screen without the body around it.
    var screenOnly: Bool { didSet { defaults.set(screenOnly, forKey: "body.screenOnly") } }
    /// The other model is loaded in this process: switching asks first.
    var asksRestart: AppFace?
    var sheet: Sheet?
    var pendingCommand: Int32 = 0
    /// Where the firmware was entered from: ClioPod, or a body's replica.
    private(set) var origin: AppFace {
        didSet { defaults.set(origin.rawValue, forKey: Self.originKey) }
    }
    private static let originKey = "body.origin"

    enum Sheet: String, Identifiable {
        case sync, music, files, apps, settings, jit, colors
        var id: String { rawValue }
    }

    @ObservationIgnored private var active = true
    @ObservationIgnored private let defaults = UserDefaults.standard
    private var engine: NanoQEMUEngine { .shared }
    private var faces: FaceSwitch { .shared }

    private init() {
        let d = UserDefaults.standard
        seven = d.bool(forKey: Self.key(.nano))
        six = d.bool(forKey: Self.key(.nano6))
        let engine = NanoQEMUEngine.shared
        var last: AppFace = engine.isSix ? .nano6 : .nano
        // Nothing chosen yet and only one model's files are here: open that one.
        if d.string(forKey: NanoQEMUEngine.bootKey) == nil,
           !NanoQEMUEngine.hasFiles(for: "nano7"), NanoQEMUEngine.hasFiles(for: "osos") { last = .nano6 }
        self.last = last
        screenOnly = d.bool(forKey: "body.screenOnly")
        #if PUBLIC_EDITION
        origin = d.string(forKey: Self.originKey).flatMap(AppFace.init(rawValue:)) ?? .nano
        #else
        origin = d.string(forKey: Self.originKey).flatMap(AppFace.init(rawValue:)) ?? .clio
        #endif
        if d.bool(forKey: NanoQEMUEngine.reopenKey) {
            d.removeObject(forKey: NanoQEMUEngine.reopenKey)
            let face: AppFace = engine.isSix ? .nano6 : .nano
            store(true, for: face)
            FaceSwitch.shared.start(in: face)
        }
        let args = ProcessInfo.processInfo.arguments
        if args.contains("-nanoQEMU") {
            screenOnly = true
            d.removeObject(forKey: "body.screenOnly")
            store(true, for: last)
            FaceSwitch.shared.start(in: last)
        }
        #if DEBUG
        if let i = args.firstIndex(of: "-nanoSheet"), i + 1 < args.count, let s = Sheet(rawValue: args[i + 1]) {
            Task { try? await Task.sleep(for: .seconds(6)); sheet = s }
        }
        if args.contains("-nanoDisk") {
            Task {
                for _ in 0..<40 {
                    if NanoQEMUEngine.shared.state == .running, NanoQEMUEngine.shared.hasVisibleFrame { break }
                    try? await Task.sleep(for: .milliseconds(500))
                }
                sheet = .files
            }
        }
        #endif
    }

    private static func key(_ face: AppFace) -> String { face == .nano6 ? "nano6.emulator" : "nano7.emulator" }
    private static func mode(_ face: AppFace) -> String { face == .nano6 ? "osos" : "nano7" }
    private func loaded(_ face: AppFace) -> Bool { engine.isSix == (face == .nano6) }

    func isOn(_ face: AppFace) -> Bool {
        switch face {
        case .nano: seven
        case .nano6: six
        case .clio: false
        }
    }

    /// The machine on this body's screen is the one that runs.
    func runs(_ face: AppFace) -> Bool { isOn(face) && loaded(face) }

    private func store(_ on: Bool, for face: AppFace) {
        switch face {
        case .nano: seven = on
        case .nano6: six = on
        case .clio: return
        }
        defaults.set(on, forKey: Self.key(face))
        if on { last = face }
    }

    // MARK: Ways in and out

    /// The other model holds this process: only a relaunch frees it.
    private func needsRestart(_ face: AppFace) -> Bool { !loaded(face) && !engine.canSwitchModelImmediately }

    /// The place on screen, remembered when the firmware is entered from outside it.
    private var here: AppFace? { isOn(faces.face) ? nil : faces.face }

    /// Opens a body on its real firmware.
    func open(_ face: AppFace? = nil) {
        let face = face ?? last
        if needsRestart(face) { asksRestart = face; return }
        let from = here
        guard faces.change(to: face, landing: .keep) else { return }
        if let from { origin = from }
        store(true, for: face)
        reconcile()
    }

    func set(_ on: Bool, for face: AppFace) {
        if on, needsRestart(face) { asksRestart = face; return }
        if on, let from = here { origin = from }
        store(on, for: face)
        reconcile()
    }

    /// The other body, in the same mode. A replica opens on the same page.
    func switchBody(to other: AppFace) {
        let face = faces.face
        guard other != face, other != .clio else { return }
        if isOn(face) { return open(other) }
        openReplica(other)
    }

    /// A body's replica, on the page that matches the one on screen.
    func openReplica(_ face: AppFace) {
        guard faces.change(to: face, landing: .samePage) else { return }
        store(false, for: face)
    }

    /// From the firmware, back to where it was entered; from a replica, to ClioPod
    /// on the same page.
    func back() {
        let face = faces.face
        guard isOn(face) else {
            #if PUBLIC_EDITION
            return
            #else
            faces.change(to: .clio, landing: .samePage)
            return
            #endif
        }
        let to = origin
        #if PUBLIC_EDITION
        origin = face
        if to != face { guard faces.change(to: to, landing: .keep) else { origin = to; return } }
        store(false, for: to)
        reconcile()
        return
        #else
        origin = .clio
        if to == .clio {
            faces.change(to: .clio, landing: .keep)
            return
        }
        #endif
        // The replica that was left is as it was.
        if to != face { guard faces.change(to: to, landing: .keep) else { origin = to; return } }
        store(false, for: to)
        reconcile()
    }

    func confirmRestart(_ face: AppFace) {
        asksRestart = nil
        if let from = here { origin = from }
        store(true, for: face)
        engine.saveAndSwitchModel(to: Self.mode(face))
    }

    // MARK: Running

    func sceneChanged(_ phase: ScenePhase) {
        active = phase == .active
        reconcile()
    }

    func reconcile() {
        let face = faces.face
        guard isOn(face) else {
            engine.setPaused(true)
            BodySensors.shared.reconcile()
            return
        }
        if !loaded(face) {
            // Reached some other way (the watch, a shortcut) with the other model loaded.
            guard engine.canSwitchModelImmediately else {
                engine.setPaused(true)
                if engine.switchingMessage == nil { store(false, for: face) }
                BodySensors.shared.reconcile()
                return
            }
            guard active else {
                BodySensors.shared.reconcile()
                return
            }
            engine.switchModelImmediately(to: Self.mode(face))
        }
        last = face
        if active { engine.start() } else { engine.setPaused(true) }
        BodySensors.shared.reconcile()
    }
}

/// The words of the emulator entries. They live in their own catalog, which only
/// this edition carries.
enum FirmwareText {
    static func t(_ key: String.LocalizationValue) -> String {
        String(localized: key, table: "SelfEdition")
    }
    static var emulator: String { t("emulator") }
}
#endif
