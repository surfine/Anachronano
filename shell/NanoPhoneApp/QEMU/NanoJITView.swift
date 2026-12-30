#if NANO_QEMU
import SwiftUI
import UniformTypeIdentifiers

private func ft(_ key: String.LocalizationValue) -> String { FirmwareText.t(key) }

/// Shown in place of the screen while the emulator waits for JIT.
struct NanoJITWait: View {
    var compact = false
    private var jit: NanoJIT { .shared }

    var body: some View {
        VStack(spacing: compact ? 10 : 16) {
            if case .failed(let why) = jit.phase {
                Text(why).fontWeight(.medium)
                if jit.diedLastTime {
                    Button(ft("Try Again")) { jit.retry() }.buttonStyle(.borderedProminent)
                } else if jit.method == .builtIn && !jit.vpnUp && jit.hasPairing {
                    Button(ft("Connect LocalDevVPN")) { jit.connectVPN() }.buttonStyle(.borderedProminent)
                } else if jit.method == .builtIn && !jit.hasPairing || jit.method == .off {
                    Button(ft("Set Up JIT")) { jit.showsSettings = true }.buttonStyle(.borderedProminent)
                } else {
                    Button(ft("Try Again")) { jit.retry() }.buttonStyle(.borderedProminent)
                }
                Button(ft("Start Without JIT")) { jit.skip() }.buttonStyle(.bordered)
            } else {
                ProgressView()
                Text(jit.waitingText).fontWeight(.medium)
                if jit.phase == .connecting {
                    Button(ft("Start Without JIT")) { jit.skip() }.buttonStyle(.bordered)
                }
            }
        }
        .font(compact ? .system(size: 14) : .body)
        .buttonBorderShape(.capsule)
        .multilineTextAlignment(.center)
        .minimumScaleFactor(0.8)
        .padding(compact ? 14 : 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black)
        .environment(\.colorScheme, .dark)
    }
}

extension NanoJIT {
    var waitingText: String {
        if phase == .preparing { return ft("Turning on JIT…") }
        if let detail { return detail }
        switch method {
        case .stikDebug: return ft("Waiting for StikDebug…")
        case .external: return ft("Waiting for a debugger…")
        default: return ft("Turning on JIT…")
        }
    }
}

struct NanoJITView: View {
    let close: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var jit = NanoJIT.shared
    @State private var importing = false
    @State private var confirmsClose = false
    private var engine: NanoQEMUEngine { .shared }

    private var running: Bool { engine.state == .running || engine.state == .paused }
    private var working: Bool { jit.phase == .connecting || jit.phase == .preparing }

    var body: some View {
            Form {
                status
                if !jit.simulated && jit.allowed {
                    Section {
                        Picker(ft("Method"), selection: $jit.method) {
                            ForEach(jit.methods) { Text($0.title).tag($0) }
                        }
                        .disabled(working || jit.checking)
                        .accessibilityIdentifier("jit.method")
                    } footer: {
                        Text(footer)
                    }
                    if jit.method == .builtIn { builtIn }
                    if jit.method == .stikDebug { stikDebug }
                    if jit.method == .builtIn || jit.method == .stikDebug { vpn }
                    action
                }
            }
            .navigationTitle("JIT")
            .navigationBarTitleDisplayMode(.inline)
            .fileImporter(isPresented: $importing, allowedContentTypes: [.data, .propertyList, .xml]) {
                if case .success(let url) = $0 { jit.importPairing(url) }
            }
            .onAppear { jit.refresh() }
            .onChange(of: scenePhase) { _, p in if p == .active { jit.refresh() } }
    }

    private var statusText: String {
        if running { return engine.backend == .jit ? ft("On") : ft("Off") }
        if jit.phase == .ready { return ft("Ready") }
        return working ? jit.waitingText : ft("Off")
    }

    private var status: some View {
        Section {
            LabeledContent(ft("Status")) {
                HStack(spacing: 8) {
                    if working { ProgressView() }
                    Text(statusText)
                }
            }
            if case .failed(let why) = jit.phase {
                Label(why, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            if jit.diedLastTime {
                if !jit.holdsEngine {
                    Text(ft("The app closed unexpectedly while starting JIT last time."))
                    Button(ft("Use JIT Again")) { jit.forgive() }
                }
            }
        } footer: {
            if jit.simulated {
                Text(ft("The simulator always uses JIT."))
            } else if !jit.allowed {
                Text(ft("This copy of the app can't use JIT. Reinstall it with a development signature."))
            } else {
                Text(ft("JIT makes the emulator faster. Without it, the emulator runs more slowly."))
            }
        }
    }

    private var footer: String {
        switch jit.method {
        case .off: ft("The emulator starts right away without JIT.")
        case .builtIn: ft("JIT turns on inside this app. You need Developer Mode, a pairing file, and LocalDevVPN.")
        case .stikDebug: ft("StikDebug opens briefly to turn on JIT, then brings you back.")
        case .external: ft("The emulator waits until a debugger attaches with the universal.js script.")
        }
    }

    private var builtIn: some View {
        Section {
            if jit.hasPairing {
                LabeledContent(ft("Pairing File"), value: ft("Imported"))
                Button(ft("Replace Pairing File")) { importing = true }
                Button(ft("Remove Pairing File"), role: .destructive) { jit.removePairing() }
                Button {
                    jit.runCheck()
                } label: {
                    HStack {
                        Text(jit.checking ? jit.detail ?? ft("Check Setup") : ft("Check Setup"))
                        if jit.checking { Spacer(); ProgressView() }
                    }
                }
                .disabled(jit.checking || working)
            } else {
                Button(ft("Import Pairing File")) { importing = true }
            }
            if let check = jit.check {
                Label(check.text, systemImage: check.ok ? "checkmark.circle" : "exclamationmark.triangle")
                    .foregroundStyle(check.ok ? Color.green : Color.orange)
            }
            if jit.check?.ok == false && jit.hasPairing {
                Button(ft("Remove Downloaded Files")) { jit.runCheck(reset: true) }
            }
        } footer: {
            Text(ft("Create a pairing file on a computer with iloader. The first time, setup files are downloaded."))
        }
    }

    private var stikDebug: some View {
        Section {
            if jit.stikDebugInstalled {
                LabeledContent("StikDebug", value: ft("Installed"))
            } else {
                Link(ft("Get StikDebug"), destination: URL(string: "https://github.com/StikDebug/StikDebug/releases")!)
            }
        } footer: {
            if jit.inLiveContainer { Text(ft("In LiveContainer, turn on Use LiveContainer's Bundle ID.")) }
        }
    }

    private var vpn: some View {
        Section {
            LabeledContent("LocalDevVPN", value: jit.vpnUp ? ft("Connected") : ft("Not Connected"))
            if !jit.vpnUp { Button(ft("Connect LocalDevVPN")) { jit.connectVPN() } }
        } footer: {
            Text(ft("Use Wi-Fi if you can. Without Wi-Fi, turn on cellular data, connect LocalDevVPN, then turn on Airplane Mode."))
        }
    }

    @ViewBuilder private var action: some View {
        if running {
            if (jit.method != .off) != (engine.backend == .jit) {
                Section {
                    Button(ft("Save and Close")) { confirmsClose = true }
                        .confirmationDialog(ft("Close the app?"), isPresented: $confirmsClose, titleVisibility: .visible) {
                            Button(ft("Save and Close")) { engine.saveAndSwitchModel(to: engine.bootMode) }
                        } message: {
                            Text(ft("The change applies the next time you open the app."))
                        }
                } footer: {
                    Text(ft("The change applies the next time you open the app."))
                }
            }
        } else if jit.phase == .connecting {
            Section { Button(ft("Start Without JIT")) { jit.skip(); close() } }
        } else if !working && jit.phase != .ready {
            Section {
                if jit.method != .off {
                    Button(ft("Turn On JIT")) {
                        jit.retry()
                        if jit.holdsEngine { close() }
                    }
                    .disabled(jit.checking || (jit.method == .builtIn && !jit.hasPairing))
                }
                if jit.holdsEngine { Button(ft("Start Without JIT")) { jit.skip(); close() } }
            }
        }
    }
}
#endif
