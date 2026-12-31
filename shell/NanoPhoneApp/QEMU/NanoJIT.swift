#if NANO_QEMU
import Foundation
import Observation
import UIKit

private func ft(_ key: String.LocalizationValue) -> String { FirmwareText.t(key) }

/// Gets executable memory for the emulator before it starts.
///
/// The memory is prepared and checked once per process. Whatever fails, the
/// emulator can still start with the interpreter.
@MainActor
@Observable
final class NanoJIT {
    static let shared = NanoJIT()

    enum Method: String, CaseIterable, Identifiable {
        case off, builtIn, stikDebug, external
        var id: String { rawValue }
        var title: String {
            switch self {
            case .off: ft("Off")
            case .builtIn: ft("Built-in")
            case .stikDebug: "StikDebug"
            case .external: ft("Wait for Debugger")
            }
        }
    }

    enum Phase: Equatable {
        case idle, connecting, preparing, ready
        case failed(String)
    }

    /// QEMU's code buffer (tb-size).
    static let megabytes = 32
    static let scheme = "nanojit"

    var method: Method {
        didSet {
            UserDefaults.standard.set(method.rawValue, forKey: "nanoJIT.method")
            if case .failed = phase { phase = .idle }
            check = nil
        }
    }
    private(set) var phase: Phase = .idle
    private(set) var vpnUp = false
    private(set) var hasPairing = false
    private(set) var checking = false
    private(set) var check: (ok: Bool, text: String)?
    /// The last run ended while JIT was starting.
    private(set) var diedLastTime = false
    /// The engine waits for an answer here.
    private(set) var holdsEngine = false
    var showsSettings = false
    /// What the helper is doing, when it takes a while.
    private(set) var detail: String?

    @ObservationIgnored private var resume: ((Bool) -> Void)?
    @ObservationIgnored private var waiter: Task<Void, Never>?
    @ObservationIgnored private var attempt = 0
    @ObservationIgnored private var retryAfterVPN = false
    @ObservationIgnored private var background: UIBackgroundTaskIdentifier = .invalid

    static var logFolder: URL { URL.documentsDirectory.appending(path: "Emulator Logs", directoryHint: .isDirectory) }
    static var pairingFile: URL { URL.documentsDirectory.appending(path: "StikJIT/pairingFile.plist") }

    let allowed = nano_jit_allowed()
    let inLiveContainer = getenv("LC_HOME_PATH") != nil
    let simulated: Bool

    private init() {
        #if targetEnvironment(simulator)
        simulated = !ProcessInfo.processInfo.arguments.contains("-nanoJITPreview")
        #else
        simulated = false
        #endif
        method = Method(rawValue: UserDefaults.standard.string(forKey: "nanoJIT.method") ?? "") ?? .off
        if let died = nano_log_open(Self.logFolder.path) {
            diedLastTime = String(cString: died).hasPrefix("jit")
            // What the helper did before the app went away.
            if let f = Self.helperLog, let text = try? String(contentsOf: f, encoding: .utf8) {
                for line in text.split(separator: "\n") { nano_log("last helper: " + line) }
            }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.becameActive() }
        }
        if !allowed || (method == .builtIn && !builtInAvailable) { method = .off }
        refresh()
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-nanoJIT"), i + 1 < args.count, let m = Method(rawValue: args[i + 1]) {
            method = m
            forgive()
        }
        if args.contains("-nanoJITSettings") { showsSettings = true }
        #endif
    }

    // MARK: What this install can do

    private static let helper: String? = {
        guard let url = Bundle.main.builtInPlugInsURL?.appending(path: "NanoJITHelper.appex"),
              let bundle = Bundle(url: url) else { return nil }
        #if !targetEnvironment(simulator)
        guard bundle.url(forResource: "universal", withExtension: "js") != nil else { return nil }
        #endif
        return bundle.bundleIdentifier
    }()

    var builtInAvailable: Bool { Self.helper != nil && !inLiveContainer }
    var methods: [Method] { Method.allCases.filter { $0 != .builtIn || builtInAvailable } }
    var stikDebugInstalled: Bool { UIApplication.shared.canOpenURL(URL(string: "stikdebug://")!) }

    func refresh() {
        vpnUp = nano_jit_vpn_up()
        hasPairing = pairing != nil
    }

    /// The imported file, or one dropped into Documents.
    private var pairing: URL? {
        let fm = FileManager.default
        if fm.fileExists(atPath: Self.pairingFile.path) { return Self.pairingFile }
        let names = (try? fm.contentsOfDirectory(atPath: URL.documentsDirectory.path)) ?? []
        return names.first { $0.hasSuffix(".mobiledevicepairing") || $0.lowercased() == "pairingfile.plist" }
            .map { URL.documentsDirectory.appending(path: $0) }
    }

    // MARK: Engine

    /// Decides how the emulator starts. `go(true)` means JIT memory is ready.
    func acquire(_ go: @escaping (Bool) -> Void) {
        guard !holdsEngine else { return }
        if nano_jit_ready() { go(true); return }
        let attached = nano_jit_debugger_attached()
        guard allowed, attached || method != .off else { go(false); return }
        resume = go
        holdsEngine = true
        if diedLastTime {
            return fail(ft("The app closed unexpectedly while starting JIT last time."))
        }
        if attached { prepare() } else { begin() }
    }

    /// Starts the emulator without JIT this time.
    func skip() {
        cancel()
        phase = .idle
        release(false)
    }

    func retry() {
        diedLastTime = false
        guard !nano_jit_ready() else { phase = .ready; return }
        if nano_jit_debugger_attached() { prepare() } else { begin() }
    }

    func forgive() { diedLastTime = false }

    private func release(_ jit: Bool) {
        holdsEngine = false
        let go = resume
        resume = nil
        go?(jit)
    }

    private func cancel() {
        if case .connecting = phase { nano_log_stage(nil) }
        attempt += 1
        waiter?.cancel()
        waiter = nil
        retryAfterVPN = false
        nano_jit_helper_abandon()
        endBackground()
    }

    private func fail(_ text: String, _: String = "") {
        log("jit failed: \(text)")
        cancel()
        phase = .failed(text)
    }

    private func begin() {
        cancel()
        refresh()
        guard allowed else { return fail(ft("This copy of the app can't use JIT. Reinstall it with a development signature.")) }
        phase = .connecting
        detail = nil
        let mine = attempt
        log("jit: starting with \(method.rawValue)")
        switch method {
        case .off:
            fail(ft("Choose how to turn on JIT."))
        case .builtIn:
            guard let data = pairingData else { return fail(ft("Import a pairing file first.")) }
            Task {
                let reachable = await Self.reachable()
                guard mine == attempt else { return }
                vpnUp = reachable || nano_jit_vpn_up()
                guard vpnUp else { return fail(ft("Connect LocalDevVPN first.")) }
                nano_log_stage("jit connect")
                runHelper("enable", data) { [weak self] ok, message in
                    guard let self, mine == attempt, phase == .connecting else { return }
                    fail(ok ? ft("JIT didn't turn on. Try again.") : Self.explain(message), message)
                }
                wait(seconds: 180, mine)
            }
        case .stikDebug:
            guard stikDebugInstalled, let url = Self.stikDebugURL else {
                return fail(ft("Install StikDebug first."))
            }
            // Stay awake behind StikDebug so the handshake can finish there.
            background = UIApplication.shared.beginBackgroundTask(withName: "NanoJIT") { [weak self] in
                MainActor.assumeIsolated { self?.endBackground() }
            }
            UIApplication.shared.open(url) { [weak self] ok in
                guard let self, mine == attempt else { return }
                if ok { wait(seconds: 120, mine) } else { fail(ft("StikDebug couldn't be opened.")) }
            }
        case .external:
            wait(seconds: 300, mine)
        }
    }

    private func wait(seconds: Int, _ mine: Int) {
        waiter = Task { [weak self] in
            let start = Date.now, span = TimeInterval(seconds)
            // A first download can take minutes; wait while it moves.
            while true {
                try? await Task.sleep(for: .milliseconds(150))
                guard let self, !Task.isCancelled, mine == attempt else { return }
                followHelper()
                // The app is suspended behind StikDebug, so the clock can run
                // out while the handshake waits; an attached debugger wins.
                if nano_jit_debugger_attached() { return prepare() }
                if Date.now >= max(start, self.progressed ?? start).addingTimeInterval(span) { break }
            }
            guard let self, mine == attempt else { return }
            fail(ft("JIT didn't turn on in time. Check LocalDevVPN and try again."))
        }
    }

    private func prepare() {
        phase = .preparing
        let mine = attempt
        Task {
            let result = await Self.prepareMemory()
            endBackground()
            guard mine == attempt else {
                if result == NANO_JIT_OK { phase = .ready }
                return
            }
            switch Int(result) {
            case Int(NANO_JIT_OK):
                phase = .ready
                waiter = nil
                release(true)
            case Int(NANO_JIT_NO_DEBUGGER):
                fail(ft("The debugger disconnected. Try again."))
            case Int(NANO_JIT_NO_ANSWER):
                fail(ft("The debugger didn't respond. Use StikDebug with universal.js."))
            case Int(NANO_JIT_NO_MEMORY):
                fail(ft("There isn't enough memory for JIT. Close other apps and try again."))
            default:
                fail(ft("JIT memory couldn't be set up. Restart iPhone and try again."))
            }
        }
    }

    @concurrent private nonisolated static func prepareMemory() async -> Int32 {
        Int32(nano_jit_prepare(32 << 20))
    }

    @concurrent private nonisolated static func reachable() async -> Bool {
        nano_jit_reachable("10.7.0.1", 49152, 1500)
    }

    private func endBackground() {
        if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
        background = .invalid
    }

    static var stikDebugURL: URL? {
        var id = Bundle.main.bundleIdentifier ?? ""
        // Inside LiveContainer the process belongs to the host app.
        if getenv("LC_HOME_PATH") != nil, let exe = CommandLine.arguments.first,
           let host = Bundle(path: (exe as NSString).deletingLastPathComponent)?.bundleIdentifier { id = host }
        var c = URLComponents()
        c.scheme = "stikdebug"
        c.host = "enable-jit"
        c.queryItems = [.init(name: "bundle-id", value: id), .init(name: "pid", value: String(getpid())),
                        .init(name: "script-name", value: "universal.js")]
        return c.url
    }

    // MARK: LocalDevVPN

    func connectVPN() {
        retryAfterVPN = holdsEngine
        UIApplication.shared.open(URL(string: "localdevvpn://enable?scheme=\(Self.scheme)")!) { [weak self] ok in
            guard !ok else { return }
            self?.retryAfterVPN = false
            UIApplication.shared.open(URL(string: "https://apps.apple.com/app/id6755608044")!)
        }
    }

    func becameActive() {
        refresh()
        guard retryAfterVPN else { return }
        retryAfterVPN = false
        Task {
            try? await Task.sleep(for: .seconds(1))
            refresh()
            if holdsEngine, case .failed = phase { retry() }
        }
    }

    // MARK: Built-in helper

    private var pairingData: Data? { pairing.flatMap { try? Data(contentsOf: $0) } }

    private func runHelper(_ action: String, _ data: Data?, _ done: @escaping (Bool, String) -> Void) {
        guard let id = Self.helper else { return done(false, "unavailable") }
        if let f = Self.helperLog { try? FileManager.default.removeItem(at: f) }
        followed = 0
        nano_jit_helper(id, action, data) { [weak self] ok, message, lines in
            MainActor.assumeIsolated {
                self?.followHelper()
                for line in lines.split(separator: "\n") { nano_log("helper: " + line) }
                if let f = Self.helperLog { try? FileManager.default.removeItem(at: f) }
                nano_log("helper \(action): \(ok ? "ok" : message)")
                done(ok, message)
            }
        }
    }

    private static let helperLog = FileManager.default
        .containerURL(forSecurityApplicationGroupIdentifier: "group.me.aaronlau.Anachronano")?
        .appending(path: "nanojit.log")
    @ObservationIgnored private var followed = 0
    @ObservationIgnored private var progressed = Date.distantPast

    private func followHelper() {
        guard method == .builtIn || checking, let f = Self.helperLog,
              let text = try? String(contentsOf: f, encoding: .utf8) else { return }
        let lines = text.split(separator: "\n")
        guard lines.count > followed else { return }
        for line in lines[followed...] {
            nano_log("helper: " + line)
            progressed = .now
            if line.hasPrefix("downloadingDDI") { detail = ft("Downloading setup files…") }
            else if line.hasPrefix("mountingDDI") || line.hasPrefix("verifyingDDI") { detail = ft("Preparing iPhone…") }
            else if line == "ready" { detail = nil }
        }
        followed = lines.count
    }

    private static func explain(_ message: String) -> String {
        let m = message.lowercased()
        if m == "unavailable" { return ft("Built-in JIT isn't available in this copy of the app. Use StikDebug.") }
        if m == "interrupted" { return ft("JIT stopped unexpectedly. Try again.") }
        if m.contains("pairing file") { return ft("This pairing file doesn't work. Import a new one.") }
        if m.contains("timed out connecting") { return ft("Connect LocalDevVPN first.") }
        if m.contains("rsd tunnel") {
            return ft("Couldn't connect to this iPhone. Reconnect LocalDevVPN, or import a new pairing file.")
        }
        if m.contains("download developer disk image") {
            return ft("Couldn't download setup files. Check your internet connection and try again.")
        }
        return message.isEmpty ? ft("JIT didn't turn on. Try again.") : message
    }

    func importPairing(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url), data.count < 1_000_000,
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            check = (false, ft("That isn't a pairing file."))
            return
        }
        guard plist["private_key"] != nil, plist["public_key"] != nil else {
            check = (false, plist["HostID"] != nil
                ? ft("This pairing file is an older kind. Create a new one with iloader.")
                : ft("That isn't a pairing file."))
            return
        }
        do {
            var dir = Self.pairingFile.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? dir.setResourceValues(values)
            try data.write(to: Self.pairingFile, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            check = nil
            refresh()
        } catch {
            check = (false, error.localizedDescription)
        }
    }

    func removePairing() {
        if let pairing { try? FileManager.default.removeItem(at: pairing) }
        check = nil
        refresh()
    }

    /// Gets the developer files ready ahead of time, or clears them.
    func runCheck(reset: Bool = false) {
        guard !checking, phase != .connecting, phase != .preparing else { return }
        checking = true
        check = nil
        detail = nil
        Task {
            while checking { followHelper(); try? await Task.sleep(for: .milliseconds(400)) }
        }
        runHelper(reset ? "reset" : "prepare", reset ? nil : pairingData) { [weak self] ok, message in
            self?.checking = false
            let good = reset ? ft("Downloaded files removed.") : ft("Ready")
            self?.check = (ok, ok ? good : Self.explain(message))
        }
    }

    func log(_ line: String) { nano_log(line) }
}
#endif
