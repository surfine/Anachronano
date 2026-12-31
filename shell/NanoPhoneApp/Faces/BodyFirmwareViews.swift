#if NANO_QEMU
import NanoOnWatchCore
import QuartzCore
import SwiftUI
import UIKit

private func ft(_ key: String.LocalizationValue) -> String { FirmwareText.t(key) }

/// The real firmware on a 3D body's glass, in the screen's own units (240 wide).
///
/// The emulator paints into an IOSurface and the surface is attached to this
/// view's layer (zero copy, the same path the flat view uses). Touches go to
/// the running machine.
struct BodyFirmwareScreen: View {
    let face: AppFace
    var flat = false
    @State private var waking = false
    private var engine: NanoQEMUEngine { .shared }
    private var firmware: BodyFirmware { .shared }
    private var canvas: CGSize { CGSize(width: 240, height: face == .nano6 ? 240 : 432) }

    var body: some View {
        ZStack {
            Color.black
            if firmware.runs(face) && flat == firmware.screenOnly {
                switch engine.state {
                case .missingFiles(let names):
                    note(String(format: ft("Put these files in Files › On My iPhone › %@ › %@:"),
                                Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Anachronano",
                                NanoQEMUEngine.folder.lastPathComponent),
                         detail: names.joined(separator: "\n"), action: ft("Try Again")) { firmware.reconcile() }
                case .stopped:
                    note(ft("The emulator stopped. Close the app and open it again."))
                default:
                    // One layer holds the surface.
                    if flat == firmware.screenOnly && !BodyLook.shared.showsAR {
                        BodyLCDSurface(size: canvas)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                    if !engine.hasVisibleFrame { Color.black }
                    NanoTouchArea(engine: engine, lcd: CGRect(origin: .zero, size: canvas))
                        .accessibilityElement()
                        .accessibilityLabel(Text(ft("Firmware Screen")))
                        .accessibilityAddTraits(.allowsDirectInteraction)
                        .accessibilityIdentifier("firmware.screen")
                    if NanoJIT.shared.holdsEngine {
                        NanoJITWait(compact: true)
                    } else if !engine.hasVisibleFrame {
                        if engine.restoredDark && !waking {
                            note(ft("The screen is asleep."), action: ft("Wake")) {
                                waking = true
                                engine.tap(1)
                            }
                        } else {
                            ProgressView()
                                .accessibilityLabel(Text(ft("Starting")))
                                .allowsHitTesting(false)
                        }
                    }
                }
            }
        }
        .frame(width: canvas.width, height: canvas.height)
        .clipped()
        .environment(\.colorScheme, .dark)
        .onChange(of: engine.hasVisibleFrame) { _, visible in if visible { waking = false } }
    }

    /// Content on the nano's own screen: plain, no glass.
    private func note(_ text: String, detail: String? = nil, action: String? = nil,
                      perform: @escaping () -> Void = {}) -> some View {
        VStack(spacing: 12) {
            Text(text).font(.system(size: 14, weight: .medium))
            if let detail {
                Text(detail).font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary)
            }
            if let action {
                Button(action, action: perform)
                    .font(.system(size: 14, weight: .semibold))
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .tint(.white)
                    .controlSize(.large)
            }
        }
        .foregroundStyle(.primary)
        .multilineTextAlignment(.center)
        .minimumScaleFactor(0.85)
        .padding(16)
    }
}

/// The emulator's surface, attached to a plain layer.
private struct BodyLCDSurface: UIViewRepresentable {
    let size: CGSize

    func makeUIView(context: Context) -> Host {
        let view = Host()
        view.size = size
        view.backgroundColor = .black
        view.attach()
        return view
    }

    func updateUIView(_ view: Host, context: Context) {}

    static func dismantleUIView(_ view: Host, coordinator: ()) {
        nano_qemu_surface_detach(view.layer)
    }

    final class Host: UIView {
        var size = CGSize.zero

        func attach() {
            nano_qemu_surface_attach(layer, Int32(size.width), Int32(size.height))
            nano_qemu_surface_set_pixelated(true)
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil, !BodyLook.shared.showsAR { attach() }
        }
    }
}

/// Under each body: back, replica or firmware, and More.
struct BodyFirmwareBar: View {
    let face: AppFace
    static let height: CGFloat = 48

    private static func floor(_ safeBottom: CGFloat) -> CGFloat { safeBottom > 0 ? max(safeBottom - 8, 16) : 8 }

    /// Where the bar's middle goes: at the bottom of the screen, under the thumb.
    static func centreY(screenHeight: CGFloat, safeBottom: CGFloat) -> CGFloat {
        screenHeight - floor(safeBottom) - height / 2
    }

    /// The bottom inset that keeps the body 12 pt above the bar (layouts add 8).
    static func reserve(safeBottom: CGFloat) -> Double { Double(floor(safeBottom) + height + 4) }

    var body: some View {
        @Bindable var firmware = BodyFirmware.shared
        let engine = NanoQEMUEngine.shared
        let on = firmware.isOn(face)
        HStack(spacing: 12) {
            #if PUBLIC_EDITION
            let back = ft("Back")
            #else
            let back = on && firmware.origin != .clio ? ft("Back") : ft("Back to ClioPod")
            #endif
            Button { firmware.back() } label: { symbol("chevron.backward") }
                .accessibilityLabel(Text(back))
                .accessibilityShowsLargeContentViewer { Label(back, systemImage: "chevron.backward") }
                .buttonStyle(.plain)
                .accessibilityIdentifier("body.clio")

            Spacer(minLength: 0)
            Picker(ft("Screen"), selection: Binding { on } set: { firmware.set($0, for: face) }) {
                Text(ft("Replica")).tag(false)
                Text(ft("Firmware")).tag(true)
            }
            .pickerStyle(.segmented)
            .controlSize(.large)
            .frame(maxWidth: 180)
            .accessibilityIdentifier("body.mode")
            Spacer(minLength: 0)

            Menu {
                if firmware.runs(face) {
                    let off = engine.busy || engine.state != .running
                    Section {
                        Button(ft("Sync"), systemImage: "arrow.triangle.2.circlepath") { firmware.sheet = .sync }
                            .disabled(off)
                        Button(ft("Files"), systemImage: "folder") { firmware.sheet = .files }
                            .disabled(off)
                        if face == .nano {
                            Button(ft("Apps"), systemImage: "square.grid.2x2") { firmware.sheet = .apps }
                                .disabled(off)
                        }
                        Button(ft("Take Screenshot"), systemImage: "camera") { engine.screenshot() }
                            .disabled(off)
                    }
                    Section {
                        Menu(ft("Display"), systemImage: "eye") { look(firmware: true) }
                        model
                        Button(ft("Settings"), systemImage: "gearshape") { firmware.sheet = .settings }
                    }
                    Section {
                        Button(ft("Restart…"), systemImage: "arrow.clockwise") {
                            firmware.pendingCommand = Int32(NANO_RESET)
                        }
                        .disabled(off)
                    }
                } else {
                    Section { look(firmware: false) }
                    if NanoQEMUEngine.hasFiles(for: face == .nano6 ? "osos" : "nano7") {
                        Section {
                            Button(ft("Sync"), systemImage: "arrow.triangle.2.circlepath") { firmware.sheet = .sync }
                            Button(ft("Files"), systemImage: "folder") { firmware.sheet = .files }
                        }
                    }
                    Section { model }
                }
            } label: { symbol("ellipsis") }
            .menuOrder(.fixed)
            .tint(.primary)
            .accessibilityLabel(Text(ft("More")))
            .accessibilityIdentifier("body.tools")
            .background {
                Color.clear.modifier(NanoQEMUConfirm(engine: engine, pending: $firmware.pendingCommand))
            }
        }
        .background { Color.clear.frame(width: 220).modifier(BodyRestartConfirm(active: true)) }
        .padding(.horizontal, 20)
        .frame(height: Self.height)
        .environment(\.colorScheme, .dark)
    }

    private var model: some View {
        Picker(selection: Binding { face } set: { BodyFirmware.shared.switchBody(to: $0) }) {
            Text(verbatim: AppFace.nano.name).tag(AppFace.nano)
            Text(verbatim: AppFace.nano6.name).tag(AppFace.nano6)
        } label: {
            Label(ft("Model"), systemImage: "ipod")
        }
        .pickerStyle(.menu)
    }

    @ViewBuilder private func look(firmware: Bool) -> some View {
        let body = BodyFirmware.shared, look = BodyLook.shared
        let flat = firmware && body.screenOnly
        if !flat {
            Button(ft("Body Color"), systemImage: "paintpalette") { body.sheet = .colors }
        }
        Button(ft("Place in AR"), systemImage: "cube.transparent") { look.openAR() }
        Toggle(ft("Real Size"), systemImage: "ruler", isOn: Binding { look.realSize } set: { look.realSize = $0 })
        if !flat {
            Toggle(ft("Keep Rotation"), systemImage: "rotate.3d",
                   isOn: Binding { look.freeView } set: { look.setFreeView($0) })
        }
        if firmware {
            Toggle(ft("Screen Only"), systemImage: "rectangle.portrait",
                   isOn: Binding { body.screenOnly } set: { body.screenOnly = $0 })
        }
    }

    private func symbol(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(Color.primary)
            .frame(width: 44, height: 44)
            .contentShape(.circle)
            .glassEffect(.regular.interactive(), in: .circle)
    }
}

/// Switching to the other model closes the app: ask where the switch was made.
struct BodyRestartConfirm: ViewModifier {
    let active: Bool

    func body(content: Content) -> some View {
        let firmware = BodyFirmware.shared
        content.confirmationDialog(
            String(format: ft("Switch to %@?"), (firmware.asksRestart ?? .nano).name),
            isPresented: Binding { active && firmware.asksRestart != nil } set: { if !$0, active { firmware.asksRestart = nil } },
            titleVisibility: .visible, presenting: firmware.asksRestart
        ) { face in
            Button(ft("Save and Close")) { firmware.confirmRestart(face) }
            Button(String(localized: "Cancel"), role: .cancel) { firmware.asksRestart = nil }
        } message: { face in
            let loaded: AppFace = NanoQEMUEngine.shared.isSix ? .nano6 : .nano
            Text(String(format: ft("Only one model can run at a time. The app saves %1$@ and closes. Open it again to start %2$@."),
                        loaded.name, face.name))
        }
    }
}

/// Over the faces: the sheets and notices. It also tells `BodyFirmware` when
/// the face or the scene changes.
struct BodyFirmwareHost: ViewModifier {
    let faces: FaceSwitch
    @State private var firmware = BodyFirmware.shared
    @State private var engine = NanoQEMUEngine.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let onBody = firmware.isOn(faces.face) && !BodyLook.shared.showsAR
        let face: AppFace = faces.face == .nano6 ? .nano6 : .nano
        content
            .overlay(alignment: .bottom) {
                ZStack {
                    if onBody, let toast = engine.toast {
                        HStack(spacing: 8) {
                            if engine.toastIsError { Image(systemName: "exclamationmark.triangle.fill") }
                            Text(toast)
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.regularMaterial, in: .rect(cornerRadius: 20))
                        .environment(\.colorScheme, .dark)
                        .padding(.horizontal, 24)
                        .padding(.bottom, BodyFirmwareBar.height + 16)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.96, anchor: .bottom)))
                    }
                }
                .allowsHitTesting(false)
                .animation(.timingCurve(0.23, 1, 0.32, 1, duration: engine.toast == nil ? 0.15 : 0.22), value: engine.toast)
            }
            .overlay {
                if let message = engine.switchingMessage {
                    ZStack {
                        Color.black.opacity(0.6).ignoresSafeArea()
                        VStack(spacing: 12) {
                            ProgressView()
                            Text(message).font(.subheadline.weight(.medium))
                        }
                        .padding(24)
                        .background(.regularMaterial, in: .rect(cornerRadius: 24))
                        .environment(\.colorScheme, .dark)
                    }
                }
            }
            .background {
                if BodyLook.shared.showsAR { BodyARWindow(face: face).id(face) }
                Color.clear
                    .sheet(item: $firmware.sheet) { sheet in
                        Group {
                            switch sheet {
                            case .sync: NanoSyncView()
                            case .music: NanoSyncView(start: .music)
                            case .files:
                                NavigationStack {
                                    NanoDiskView()
                                        .toolbar {
                                            ToolbarItem(placement: .cancellationAction) {
                                                Button(role: .close) { firmware.sheet = nil }
                                            }
                                        }
                                }
                            case .apps: NanoAppsView()
                            case .settings: NanoSettingsView()
                            case .jit: NanoSettingsView(start: .jit)
                            case .colors: BodyColorPicker(face: face)
                            }
                        }
                        .preferredColorScheme(.dark)
                    }
                Color.clear
                    .modifier(BodyRestartConfirm(active: faces.face == .clio))
            }
            .onChange(of: engine.errorMessage) { _, message in
                // Nothing to decide: say it in place.
                guard onBody, let message else { return }
                engine.errorMessage = nil
                engine.showToast(message, error: true)
            }
            .onChange(of: NanoJIT.shared.showsSettings, initial: true) { _, shows in
                guard shows else { return }
                NanoJIT.shared.showsSettings = false
                firmware.sheet = .jit
            }
            // Every face is dark: menus and dialogs over them are too.
            .preferredColorScheme(.dark)
            .onChange(of: faces.face) { _, _ in firmware.reconcile() }
            .onChange(of: BodyLook.shared.showsAR) { _, _ in firmware.reconcile() }
            .onChange(of: engine.state) { _, _ in BodySensors.shared.reconcile() }
            .onChange(of: scenePhase, initial: true) { _, phase in firmware.sceneChanged(phase) }
    }
}

/// The nano 7 body's edge keys while the real firmware runs: volume up, play/pause
/// and volume down along the left side, Sleep/Wake on the top end.
struct Nano7FirmwareKeys: View {
    let layout: Nano7BodyLayout
    let model: Nano7BodyModel

    var body: some View {
        let k = layout.ptPerMM
        let b = layout.bodyFrame
        let key = Nano7BodySpec.sideKey
        let sleep = Nano7BodySpec.sleepKey
        // From the screen's edge to the display: the whole rim beside the key.
        let sideW = layout.displayFrame.minX
        let stops = [key.start - 1, key.scoopStart, key.scoopEnd, key.end + 1]
        let side = { (i: Int) in
            CGRect(x: 0, y: b.minY + stops[i] * k, width: sideW, height: (stops[i + 1] - stops[i]) * k)
        }
        let sleepW = (sleep.length + 3) * k
        let top = max(0, b.minY - 24)
        let sleepRect = CGRect(x: b.midX + sleep.centreX * k - sleepW / 2, y: top,
                               width: sleepW, height: layout.displayFrame.minY - top)
        pad(3, String(localized: "Volume Up"), "nano7.volumeUp", side(0))
        pad(2, FirmwareText.t("Play/Pause"), "nano7.play", side(1))
        pad(4, String(localized: "Volume Down"), "nano7.volumeDown", side(2))
        pad(1, String(localized: "Sleep/Wake"), "nano7.sleep", sleepRect)
    }

    private func pad(_ index: Int32, _ label: String, _ id: String, _ rect: CGRect) -> some View {
        BodyKeyPad(index: index, label: label, identifier: id, rect: rect,
                   onPress: { down in
                       switch index {
                       case 1: model.scene.apply(sleepPressed: down)
                       case 3: model.scene.apply(volumeKey: down ? .up : nil)
                       case 4: model.scene.apply(volumeKey: down ? .down : nil)
                       default: break
                       }
                       if BodyFirmware.shared.runs(.nano) { NanoQEMUEngine.shared.button(index, down: down) }
                   },
                   onTurnStart: {},
                   onTurn: { t in model.dragChanged(dx: t.width, dy: t.height, bodyWidth: layout.bodyFrame.width) },
                   onTurnEnd: { model.dragEnded() })
    }
}
#endif
