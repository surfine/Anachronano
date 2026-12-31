#if NANO_QEMU
import SwiftUI

private func ft(_ key: String.LocalizationValue) -> String { FirmwareText.t(key) }

/// The policy is published in the repository and linked from App Store Connect.
private let privacyPolicyURL = URL(string: "https://github.com/surfine/Anachronano/blob/main/docs/privacy.md")!

/// One sheet for everything that moves between iPhone and iPod.
struct NanoSyncView: View {
    enum Page: Hashable { case music, recordings, clock }
    @Environment(\.dismiss) private var dismiss
    @State private var path: [Page]
    @State private var music = NanoMusicSync.shared
    private var six: Bool { NanoQEMUEngine.shared.isSix }

    init(start: Page? = nil) { _path = State(initialValue: start.map { [$0] } ?? []) }

    var body: some View {
        NavigationStack(path: $path) {
            Form {
                Section {
                    NavigationLink(value: Page.music) {
                        LabeledContent {
                            if music.phase == .idle {
                                Text(music.tracks > 0 ? music.tracks.formatted() : ft("Not Synced"))
                            } else {
                                ProgressView()
                            }
                        } label: {
                            Label(ft("Music"), systemImage: "music.note")
                        }
                    }
                    .accessibilityIdentifier("sync.music")
                    if !six { NanoHandoffRow() }
                }
                if NanoSyncView.sixPhotos || !six { NanoPhotosSection() }
                if !six {
                    NanoVideosSection()
                    NanoPersonalSection()
                }
                Section {
                    NavigationLink(value: Page.recordings) {
                        Label(six ? ft("Workouts") : ft("Recordings and Workouts"), systemImage: six ? "figure.run" : "waveform")
                    }
                    if !six {
                        NavigationLink(value: Page.clock) {
                            Label(ft("Timer and Stopwatch"), systemImage: "timer")
                        }
                    }
                } footer: {
                    if six {
                        Text(ft("iPod nano 6 doesn't support videos, contacts, or calendars."))
                    }
                }
            }
            .navigationTitle(ft("Sync"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(role: .close) { dismiss() } }
            }
            .navigationDestination(for: Page.self) { page in
                switch page {
                case .music: NanoLibraryView()
                case .recordings: NanoRecordingsView()
                case .clock: NanoClockView()
                }
            }
            .onAppear {
                music.peek()
                NanoExtras.shared.opened()
            }
        }
    }

    static let sixPhotos = true
}

/// How the emulator runs. Rarely needed, so it sits one level down.
struct NanoSettingsView: View {
    enum Page: Hashable { case jit }
    @Environment(\.dismiss) private var dismiss
    @State private var path: [Page]
    @State private var engine = NanoQEMUEngine.shared
    @State private var pending: Int32 = 0

    init(start: Page? = nil) { _path = State(initialValue: start.map { [$0] } ?? []) }

    private var running: Bool { engine.state == .running }

    var body: some View {
        NavigationStack(path: $path) {
            Form {
                Section(ft("Performance")) {
                    Toggle(ft("Performance Boost"), isOn: Binding { engine.boostEnabled } set: { _ in engine.toggleBoost() })
                    // JIT only works in a development-signed copy. The App Store build
                    // runs the interpreter, so it shows no JIT controls at all.
                    if NanoJIT.shared.allowed {
                        NavigationLink(value: Page.jit) {
                            LabeledContent("JIT", value: running && engine.backend == .jit ? ft("On") : ft("Off"))
                        }
                    }
                }
                if running {
                    Section {
                        Button(ft("Save Snapshot")) { engine.control(Int32(NANO_SAVE)) }
                        if let date = engine.snapshotDate {
                            Button { pending = Int32(NANO_LOAD) } label: {
                                LabeledContent(ft("Restore Snapshot…"),
                                               value: date.formatted(date: .abbreviated, time: .shortened))
                            }
                            .foregroundStyle(Color.accentColor)
                        }
                    } header: {
                        Text(ft("Snapshot"))
                    } footer: {
                        Text(ft("iPod saves automatically when you leave. A snapshot lets you come back to this moment."))
                    }
                    .disabled(engine.busy)
                    if !engine.isSix && engine.selectedMode == "osos" { NanoDeviceSettingsSection() }
                    Section {
                        Picker(ft("Boot Mode"), selection: Binding { engine.selectedMode } set: {
                            engine.switchMode($0)
                            dismiss()
                        }) {
                            Text(ft("Normal")).tag("osos")
                            if engine.hasMode("disk") { Text(ft("Disk Mode")).tag("disk") }
                            if engine.hasMode("diag") { Text(ft("Diagnostics")).tag("diag") }
                        }
                        .disabled(engine.busy)
                    }
                }
                let logs = ["run.log", "run.prev.log"].map { NanoJIT.logFolder.appending(path: $0) }
                    .filter { FileManager.default.fileExists(atPath: $0.path) }
                if !logs.isEmpty {
                    Section {
                        ShareLink(items: logs) { Label(ft("Share Logs"), systemImage: "square.and.arrow.up") }
                    }
                }
                Section {
                    Link(destination: privacyPolicyURL) {
                        Label(ft("Privacy Policy"), systemImage: "hand.raised")
                    }
                } header: {
                    Text(ft("About"))
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(ft("A cyber archaeology project: keeping the touch-screen iPod nano era and the software we grew up with running on today's devices."))
                        Text(ft("Firmware is not included; you supply your own firmware folder. Anachronano is not affiliated with, endorsed by, or sponsored by Apple Inc. iPod and iPod nano are trademarks of Apple Inc."))
                    }
                }
            }
            .navigationTitle(ft("Settings"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(role: .close) { dismiss() } }
            }
            .navigationDestination(for: Page.self) { _ in NanoJITView { dismiss() } }
            .background { Color.clear.modifier(NanoQEMUConfirm(engine: engine, pending: $pending)) }
            .overlay(alignment: .bottom) {
                if let toast = engine.toast {
                    Text(toast)
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.regularMaterial, in: .capsule)
                        .padding(.bottom, 16)
                        .allowsHitTesting(false)
                }
            }
        }
    }
}
#endif
