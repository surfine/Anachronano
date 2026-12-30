import NanoOnWatchCore
import SwiftUI
import UIKit

/// The personal edition on iPhone. One engine (`ClioRuntime`), two faces: the iPod
/// nano 7 retail OS (1.1.2), recreated 1:1 in a 3D body that fills the screen, and
/// ClioPod's own screens. Everything only the iPhone has (sync to the watch, Apple
/// Music accounts and sign-in, playlist editing, the body colour, songs imported from
/// Files) is a group of rows in the nano's Settings (docs/NANO7-PHONE-SKIN.md, "階段 B").
@main
struct NanoPhoneApp: App {
    @UIApplicationDelegateAdaptor(SelfAppDelegate.self) private var appDelegate
    @State private var router = Nano7Router()
    @State private var faces = FaceSwitch.shared

    init() {
        ClioRuntime.prepareLaunch()
        #if NANO_QEMU
        // Before the first frame: a model switch that closed the app reopens on its body.
        _ = BodyFirmware.shared
        #endif
    }

    var body: some Scene {
        WindowGroup {
            FaceHost(router: router, faces: faces)
                .modifier(FaceCurtain())
                .modifier(NanoEngine(router: router, faces: faces))
                #if !PUBLIC_EDITION
                .modifier(ClioEngine())
                #endif
        }
        #if !PUBLIC_EDITION
        .commands {
            CommandMenu(String(localized: "Playback")) {
                ClioPlaybackCommands(runtime: .shared)
            }
        }
        #endif
    }
}

/// The face that is chosen; the other one is not in the window.
private struct FaceHost: View {
    let router: Nano7Router
    let faces: FaceSwitch
    private let runtime = ClioRuntime.shared
    /// What someone passed, over the nano screen: the nano has no place for it.
    @State private var passed: PassedItem?

    private struct PassedItem: Identifiable {
        let pass: PassPayload
        var id: String { pass.key }
    }

    var body: some View {
        Group {
            switch faces.face {
            case .nano:
                Nano7Shell(router: router, playback: runtime.playback, accounts: runtime.accounts,
                           sync: runtime.watchSync, imported: runtime.imported, clock: .shared, fitness: .shared)
                    // The nano's type does not grow with the iPhone's text size: its
                    // rows have fixed heights.
                    .dynamicTypeSize(.large)
            case .nano6:
                Nano6Shell()
                    .dynamicTypeSize(.large)
            case .clio:
                #if PUBLIC_EDITION
                Nano7Shell(router: router, playback: runtime.playback, accounts: runtime.accounts,
                           sync: runtime.watchSync, imported: runtime.imported, clock: .shared, fitness: .shared)
                    .dynamicTypeSize(.large)
                #else
                ClioFace()
                #endif
            }
        }
        .onChange(of: faces.face, initial: true) { _, face in connect(face) }
        #if NANO_QEMU
        .modifier(BodyFirmwareHost(faces: faces))
        #endif
        #if !PUBLIC_EDITION
        .sheet(item: $passed) { item in
            VStack(spacing: 24) {
                ClioPassCard(pass: item.pass, artwork: nil)
                    .frame(width: 270, height: 337.5)
                Button("播放") {
                    passed = nil
                    Task { await runtime.playPass(item.pass) }
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
            }
            .presentationDetents([.medium, .large])
        }
        #endif
    }

    /// Links, widgets and shared files open in the face that is on.
    private func connect(_ face: AppFace) {
        SelfAppDelegate.apply(face)
        switch face {
        case .nano:
            runtime.linkReceiver = { [router, runtime] in
                #if NANO_QEMU
                // A link names a page of the replica.
                if BodyFirmware.shared.isOn(.nano) { BodyFirmware.shared.set(false, for: .nano) }
                #endif
                router.show($0, playback: runtime.playback)
            }
            runtime.passShown = { passed = PassedItem(pass: $0) }
        case .clio, .nano6:
            // The nano 6 face takes no links or passes.
            passed = nil
            runtime.linkReceiver = nil
            runtime.passShown = nil
        }
    }
}

/// What only the personal edition runs behind its faces, whichever is on.
private struct NanoEngine: ViewModifier {
    let router: Nano7Router
    let faces: FaceSwitch
    private let runtime = ClioRuntime.shared
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .background {
                // MusicKit JS runs in this web view; it must be in the window.
                if let web = runtime.accounts.web {
                    MusicKitWebPlayerHost(player: web.player)
                        .frame(width: 1, height: 1)
                        .opacity(0.01)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .task {
                MetricKitRecorder.shared.start()
                let sync = runtime.watchSync
                Nano7ClockModel.shared.playback = runtime.playback
                Nano7FitnessModel.shared.playback = runtime.playback
                Nano7FitnessModel.shared.accounts = runtime.accounts
                // Settings › Radio area (使用者要求的擴充): the watch uses the iPhone's choice.
                RadioAreaStore.shared.onChange = { [transport = sync.transport] in transport.sendRadioArea($0) }
                let landing = FaceLanding(router: router, runtime: runtime)
                runtime.openReplica = { id in
                    guard let face = AppFace(rawValue: id), face != .clio else { return }
                    FaceSwitch.shared.change(to: face, landing: .samePage)
                }
                runtime.lastReplica = {
                    let id = UserDefaults.standard.string(forKey: "self.face.lastReplica")
                    return id == "nano6" ? "nano6" : "nano"
                }
                faces.land = { face, place in
                    #if NANO_QEMU
                    // Five taps on Version open Settings, which only the replica has.
                    let firmware = BodyFirmware.shared
                    if place == .settings, firmware.isOn(face) { firmware.set(false, for: face) }
                    // The replica under a running firmware was never on screen.
                    if place == .samePage, firmware.isOn(faces.face) { return landing.land(on: face, .home) }
                    #endif
                    landing.land(on: face, place)
                }
                faces.tellOther = { [transport = sync.transport] in transport.sendFace($0) }
                // A change made while the watch was out of reach.
                let reachable = sync.onWatchReachable
                sync.onWatchReachable = { [faces] in
                    reachable?()
                    faces.tellAgain()
                }
                sync.transport.onClio = { [faces] key, data in
                    if key == FaceChoice.syncKey { faces.receive(data) }
                }
                #if DEBUG
                ComboKeyDebug.applyLaunchArgumentsIfNeeded()
                await ComboKeyDebug.runSimulationIfNeeded()
                #if !PUBLIC_EDITION
                await FaceWalk(router: router, runtime: runtime).runIfAsked()
                #endif
                #endif
            }
            .onChange(of: scenePhase, initial: true) { _, phase in
                Nano7WakeSampler.shared.setActive(phase == .active)
                if phase == .active {
                    ImportedSongStore.shared.becameActive()
                    faces.applyPending()
                } else if phase == .background {
                    ImportedSongStore.shared.becameInactive()
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    runtime.watchSync.becameActive()
                    runtime.accounts.schedulePublish()
                }
            }
    }
}

/// ClioPod's app delegate, and the turning of the screen: the nano stands upright.
#if PUBLIC_EDITION
final class SelfAppDelegate: PublicAppDelegate {
    @objc(application:supportedInterfaceOrientationsForWindow:)
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        .portrait
    }

    static func apply(_ face: AppFace) {
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for window in scene.windows { window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations() }
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait))
        }
    }
}
#else
final class SelfAppDelegate: ClioAppDelegate {
    @objc(application:supportedInterfaceOrientationsForWindow:)
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        FaceSwitch.shared.face == .clio ? .allButUpsideDown : .portrait
    }

    static func apply(_ face: AppFace) {
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for window in scene.windows { window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations() }
            if face != .clio { scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) }
        }
    }
}
#endif

/// Shown at the top of every tab while Debug demo data stands in for empty
/// Simulator libraries.
struct DemoBanner: View {
    let model: PhoneSyncModel

    var body: some View {
        if model.isDemo {
            Label("示範資料（Debug）：模擬器的音樂與照片資料庫是空的，這裡顯示的是測試用內容。", systemImage: "testtube.2")
                .font(.footnote)
                .foregroundStyle(.orange)
                .listRowBackground(Color.orange.opacity(0.12))
        }
    }
}

extension PhoneSyncEngine.Phase {
    /// In the iPhone's language (Traditional Chinese or English), like the nano screens.
    var text: String { PhoneSyncText.status(self, zh: Nano7Assets.shared.language == "zh_TW") }
}
