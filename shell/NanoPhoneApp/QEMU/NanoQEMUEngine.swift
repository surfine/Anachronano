#if NANO_QEMU
import CoreGraphics
import Darwin
import Foundation
import Accessibility
import Observation
import Photos
import UIKit

private func ft(_ key: String.LocalizationValue) -> String { FirmwareText.t(key) }

/// The real iPod nano 7 / nano 6 firmware, emulated in this process (self-use
/// app only; tools/self-qemu builds the library).
///
/// The boot files are the user's own and are never bundled: put them in
/// Files › On My iPhone › Anachronano › NanoQEMU (nano 7) or NanoQEMU6 (nano 6).
@MainActor
@Observable
final class NanoQEMUEngine {
    static let shared = NanoQEMUEngine()

    enum State: Equatable {
        case idle
        case missingFiles([String])
        case running
        case paused
        case stopped(Int32)
    }

    static let bootKey = "nanoQEMU.boot"
    private static let boostKey = "nanoQEMU.boost"
    static let reopenKey = "nanoQEMU.reopen"

    /// Active boot mode: `"nano7"` for nano 7G, or `"osos"` / `"disk"` / `"diag"` for nano 6G.
    private(set) var bootMode: String
    /// Whether 2× overclock profile (684 / 266 MHz) is enabled (takes effect live).
    private(set) var boostEnabled: Bool
    /// Lightweight auto-dismissing status toast for routine actions.
    private(set) var toast: String?
    /// Blocking alert message ONLY for genuine errors.
    var errorMessage: String?
    /// Non-nil while saving and closing for a 1-tap model switch.
    private(set) var switchingMessage: String?
    var busy = false

    private var mountedState = ""
    private var held = [Int32: Int32]()
    private var toastTask: Task<Void, Never>?

    /// "osos", "disk" or "diag". Both models start normally on the next launch.
    private(set) var selectedMode = "osos"
    /// When the snapshot was saved.
    private(set) var snapshotDate: Date?

    func hasMode(_ name: String) -> Bool { !isSix || Self.hasFiles(for: name) }

    func switchMode(_ name: String, restart: Bool = false) {
        guard let number = ["osos", "disk", "diag"].firstIndex(of: name),
              restart || name != selectedMode, state == .running, !busy,
              backend != .interpreter, hasMode(name) else { return }
        let active = backend, six = isSix, keeps = selectedMode == "osos" && hasVisibleFrame
        let dir = Self.folder(for: bootMode).path, nand = NanoLibraryBuilder.current.path
        busy = true
        ctrlQueue.async {
            // What is on screen now is where Normal comes back to.
            if six && keeps { _ = active.saveAndPause(false) }
            let ok: Int32
            var stateDir: String?
            if six {
                let st = "\(nano6_disk_mount(dir))/state-\(name)"
                try? FileManager.default.createDirectory(atPath: st, withIntermediateDirectories: true)
                setenv("NANO6_FIRMWARE", "\(dir)/\(name).dec", 1)
                setenv("NANO6_DFU_IMAGE", "\(dir)/\(name == "diag" ? "bootloader-diag.dec" : "bootloader-fs.dec")", 1)
                setenv("NANO6_STATE_DIR", st, 1)
                stateDir = st
                ok = active.control(Int32(NANO_N6_REBOOT), name == "osos" && !restart ? 1 : 0)
            } else {
                setenv("NANO7_NAND_RELOAD_PATH", nand, 1)
                stateDir = name == "osos" ? "\(dir)/state" : "\(dir)/state-\(name)"
                ok = active.control(Int32(NANO_N7_BOOT), Int32(number))
            }
            let moved = stateDir
            Task { @MainActor in
                self.busy = false
                if ok != 0 {
                    self.selectedMode = name
                    if let moved { self.mountedState = moved }
                    self.rebooted(ft("Restarting"))
                } else {
                    self.errorMessage = ft("Couldn't restart iPod. Close the app and open it again.")
                }
            }
        }
    }

    private func rebooted(_ text: String?) {
        hasVisibleFrame = false
        restoredDark = false
        seenVisible = false
        nano_qemu_bridge_reload_media()
        readSnapshotDate()
        if let text { showToast(text) }
        // A state that came back dark must not look like a start that hangs.
        let turn = UUID()
        bootTurn = turn
        Task {
            try? await Task.sleep(for: .seconds(20))
            if bootTurn == turn, !hasVisibleFrame { restoredDark = true }
        }
    }
    @ObservationIgnored private var bootTurn = UUID()

    private func readSnapshotDate() {
        let file = "\(mountedState)/manual/devices.vmstate"
        snapshotDate = (try? FileManager.default.attributesOfItem(atPath: file))?[.modificationDate] as? Date
    }

    var isSix: Bool { bootMode != "nano7" }
    
    var requiredFiles: [String] { Self.requiredFiles(for: bootMode) }

    static func requiredFiles(for mode: String) -> [String] {
        if mode == "nano7" {
            return ["vrom_skip2.bin", "N31.bootloader.rb3", "gid.tab", "nand.n7pg"]
        }
        let loader = mode == "diag" ? "bootloader-diag.dec" : "bootloader-fs.dec"
        return ["n6g_bootrom.bin", loader, "nand-full2.bin", mode + ".dec"]
    }

    static func folder(for mode: String) -> URL {
        let preferred = URL.documentsDirectory.appending(path: mode == "nano7" ? "NanoQEMU" : "NanoQEMU6",
                                                         directoryHint: .isDirectory)
        if filesPresent(in: preferred, mode: mode) { return preferred }
        // Older public installs kept the same boot files under nano / nano6.
        let legacy = URL.documentsDirectory.appending(path: mode == "nano7" ? "nano" : "nano6",
                                                      directoryHint: .isDirectory)
        if filesPresent(in: legacy, mode: mode) { return legacy }
        return preferred
    }

    static func hasFiles(for mode: String) -> Bool {
        filesPresent(in: folder(for: mode), mode: mode)
    }

    private static func filesPresent(in dir: URL, mode: String) -> Bool {
        requiredFiles(for: mode).allSatisfy { name in
            if FileManager.default.fileExists(atPath: dir.appending(path: name).path) { return true }
            // Public setup writes nand.factory.n7pg; this shell boots nand.n7pg.
            return name == "nand.n7pg"
                && FileManager.default.fileExists(atPath: dir.appending(path: "nand.factory.n7pg").path)
        }
    }

    /// Working nano 7 disk. A public factory image is cloned once to nand.n7pg.
    static func workingNAND(in dir: URL) -> String {
        let work = dir.appending(path: "nand.n7pg")
        if FileManager.default.fileExists(atPath: work.path) { return work.path }
        let factory = dir.appending(path: "nand.factory.n7pg")
        if FileManager.default.fileExists(atPath: factory.path) {
            factory.path.withCString { src in
                work.path.withCString { dst in
                    _ = clonefile(src, dst, 0)
                }
            }
            if FileManager.default.fileExists(atPath: work.path) { return work.path }
            return factory.path
        }
        return work.path
    }

    static var folder: URL { folder(for: shared.bootMode) }
    static var ipcFolder: URL { folder.appending(path: ".ipc", directoryHint: .isDirectory) }
    static var mediaFolder: URL { folder.appending(path: "media", directoryHint: .isDirectory) }

    private(set) var state: State = .idle
    private(set) var backend: NanoQEMUBackend = .jit
    var onFrame: ((_ seconds: Double, _ hash: UInt64, _ blank: Bool, _ image: CGImage) -> Void)?
    private(set) var launchedAt = Date()
    private(set) var hasVisibleFrame = false
    /// A saved state came back with its screen dark (the nano was asleep).
    private(set) var restoredDark = false
    private(set) var frameSize = CGSize(width: 240, height: 432)
    private(set) var appleMusicProxyActive = false
    private(set) var appleMusicTitle: String?

    private var statusTask: Task<Void, Never>?
    private var pauseBgTask: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private nonisolated(unsafe) var benchEnabled = false
    @ObservationIgnored private nonisolated(unsafe) var seenVisible = false
    @ObservationIgnored private let ctrlQueue = DispatchQueue(label: "me.aaronlau.nanoqemu.ctrl", qos: .userInitiated)

    private init() {
        let saved = UserDefaults.standard.string(forKey: Self.bootKey) ?? "nano7"
        let validSix = ["osos", "diag", "disk"].contains(saved) && !NanoQEMUBench.isRequested
        bootMode = validSix ? "osos" : "nano7"
        boostEnabled = UserDefaults.standard.bool(forKey: Self.boostKey)
        frameSize = validSix ? CGSize(width: 240, height: 240) : CGSize(width: 240, height: 432)
    }

    private(set) var toastIsError = false

    func showToast(_ text: String, error: Bool = false) {
        toastTask?.cancel()
        toast = text
        toastIsError = error
        AccessibilityNotification.Announcement(text).post()
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(error ? 4 : 2.2))
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }

    func start() {
        guard state == .idle || isWaiting else {
            if state == .paused { setPaused(false) }
            return
        }
        let dirURL = Self.folder(for: bootMode)
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: dirURL.appending(path: ".ipc", directoryHint: .isDirectory),
                                                 withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: dirURL.appending(path: "media", directoryHint: .isDirectory),
                                                 withIntermediateDirectories: true)
        if !isSix && !NanoQEMUBench.isRequested { NanoLibraryBuilder.prepareForLaunch() }
        let missing = requiredFiles.filter { name in
            if FileManager.default.fileExists(atPath: dirURL.appending(path: name).path) { return false }
            // ./anachronano setup writes nand.factory.n7pg; workingNAND clones it at launch.
            return !(name == "nand.n7pg"
                && FileManager.default.fileExists(atPath: dirURL.appending(path: "nand.factory.n7pg").path))
        }
        guard missing.isEmpty else {
            state = .missingFiles(missing)
            return
        }
        let arguments = ProcessInfo.processInfo.arguments
        let fallback: NanoQEMUBackend = arguments.contains("-nanoQEMUTCI") ? .interpreter : .threaded
        if NanoJIT.shared.simulated {
            launch(arguments.contains("-nanoQEMUTCTI") || arguments.contains("-nanoQEMUTCI") ? fallback : .jit)
        } else if fallback == .interpreter {
            launch(fallback)
        } else {
            state = .idle
            NanoJIT.shared.acquire { [weak self] jit in
                self?.launch(jit ? .jit : fallback)
                // The user may have left while JIT was being set up.
                Task { BodyFirmware.shared.reconcile() }
            }
        }
    }

    private func launch(_ chosen: NanoQEMUBackend) {
        guard state == .idle else { return }
        backend = isSix && chosen == .interpreter ? .threaded : chosen
        nano_log("start \(bootMode) with \(backend.rawValue)")
        if backend == .jit && !NanoJIT.shared.simulated {
            nano_log_stage("jit boot")
            Task {
                try? await Task.sleep(for: .seconds(10))
                nano_log_stage(nil)
            }
        }
        launch()
    }

    private var isWaiting: Bool {
        if case .missingFiles = state { return true }
        return false
    }

    var canSwitchModelImmediately: Bool { state == .idle || isWaiting }

    /// Switches model immediately before QEMU boots.
    func switchModelImmediately(to target: String) {
        guard canSwitchModelImmediately else { return }
        bootMode = target
        UserDefaults.standard.set(target, forKey: Self.bootKey)
        frameSize = target == "nano7" ? CGSize(width: 240, height: 432) : CGSize(width: 240, height: 240)
        state = .idle
        start()
    }

    /// 1-tap model switch while the other machine family is already running:
    /// saves slot0, sets the one-shot reopen flag, and exits cleanly so tapping
    /// the app icon lands straight back inside the newly chosen model.
    func saveAndSwitchModel(to target: String) {
        guard switchingMessage == nil else { return }
        switchingMessage = FirmwareText.t("Saving and closing…")
        UserDefaults.standard.set(target == "nano7" ? "nano7" : "osos", forKey: Self.bootKey)
        UserDefaults.standard.set(true, forKey: Self.reopenKey)
        UserDefaults.standard.synchronize()

        let activeBackend = backend
        let shouldSave = !NanoQEMUBench.isRequested && activeBackend != .interpreter
            && hasVisibleFrame && selectedMode == "osos"
        nano_log_stage(nil)
        nano_qemu_bridge_set_active(false)
        ctrlQueue.async {
            if shouldSave {
                _ = activeBackend.saveAndPause(true)
            } else {
                activeBackend.setPaused(1)
            }
            // Preferences and the guest checkpoint are synchronous above.
            // Running process destructors with QEMU threads alive crashes in pixman.
            DispatchQueue.main.async { Darwin._exit(0) }
        }
    }

    /// Boots the nano 6 from the disk that was just written.
    @discardableResult
    func hotReloadNano6Disk(toastText: String? = nil) async -> Bool {
        guard isSix, state == .running || state == .paused, backend != .interpreter else { return true }
        let dir = Self.folder(for: bootMode).path
        let active = backend
        busy = true
        let stateDir: String? = await withCheckedContinuation { c in
            ctrlQueue.async {
                let st = "\(nano6_disk_mount(dir))/state-osos"
                try? FileManager.default.createDirectory(atPath: st, withIntermediateDirectories: true)
                setenv("NANO6_FIRMWARE", "\(dir)/osos.dec", 1)
                setenv("NANO6_DFU_IMAGE", "\(dir)/bootloader-fs.dec", 1)
                setenv("NANO6_STATE_DIR", st, 1)
                active.setPaused(0)
                c.resume(returning: active.control(Int32(NANO_RELOAD_DISK), 0) != 0 ? st : nil)
            }
        }
        busy = false
        if state == .paused { ctrlQueue.async { active.setPaused(1) } }
        guard let stateDir else {
            errorMessage = ft("Couldn't restart iPod. Close the app and open it again.")
            return false
        }
        mountedState = stateDir
        selectedMode = "osos"
        rebooted(toastText ?? ft("Restarting"))
        return true
    }

    /// Writes what the nano 6 changed to disk, so reading the disk sees it.
    func flushSixDisk() async {
        guard isSix, state == .running || state == .paused, backend != .interpreter,
              selectedMode == "osos", hasVisibleFrame, !nano6_disk_is_original() else { return }
        let active = backend
        await withCheckedContinuation { c in
            ctrlQueue.async {
                _ = active.saveAndPause(false)
                c.resume()
            }
        }
    }

    private func editSixDisk(_ work: @escaping @Sendable () -> Bool) async -> Bool {
        guard !busy else { return false }
        busy = true
        await flushSixDisk()
        let ok = await Task.detached(priority: .userInitiated) { work() }.value
        busy = false
        return ok ? await hotReloadNano6Disk() : false
    }

    func replaceSixFiles(under path: String, with tree: URL?) async -> Bool {
        let source = tree?.path
        return await editSixDisk { nano6_disk_replace(path, source) }
    }

    func dropSixMusic() async -> Bool { await editSixDisk { nano6_disk_drop_music() } }

    func sixPhotoCount() async -> Int { await Task.detached { nano6_disk_photos() }.value }

    func sixRecordings() async -> [URL] {
        await flushSixDisk()
        return await Task.detached { nano6_disk_recordings().map { URL(fileURLWithPath: $0) } }.value
    }

    func readSixDisk(to folder: URL) async -> Bool {
        await flushSixDisk()
        let path = folder.path
        return await Task.detached(priority: .userInitiated) { nano6_disk_read(path) }.value
    }

    func writeSixDisk(from folder: URL) async -> Bool {
        let path = folder.path
        return await editSixDisk { nano6_disk_write(path) }
    }

    var sixUsesOriginalDisk: Bool { nano6_disk_is_original() }

    func useOriginalSixDisk() {
        Task {
            await flushSixDisk()
            nano6_disk_use_original()
            await hotReloadNano6Disk()
            NanoMusicSync.shared.refresh()
        }
    }

    /// Live in-process hot-reload of nano 7 NAND after Disk Mode / NAND Library rebuild — zero app restart!
    func hotReloadNano7NAND(toastText: String? = nil) {
        guard !isSix, (state == .running || state == .paused), backend != .interpreter else { return }
        NanoLibraryBuilder.prepareForLaunch()
        let nandPath = NanoLibraryBuilder.current.path
        let activeBackend = backend
        busy = true
        ctrlQueue.async {
            setenv("NANO7_NAND_RELOAD_PATH", nandPath, 1)
            let ok = activeBackend.control(Int32(NANO_RELOAD_DISK), 0)
            Task { @MainActor in
                self.busy = false
                if ok != 0 {
                    self.selectedMode = "osos"
                    self.mountedState = NanoQEMUEngine.folder(for: "nano7").appending(path: "state").path
                    self.rebooted(toastText ?? ft("Restarting"))
                } else {
                    self.errorMessage = ft("Couldn't restart iPod. Close the app and open it again.")
                }
            }
        }
    }

    /// Single-tap live performance toggle (off = stock 342/133, on = 2× 684/266).
    func toggleBoost() {
        let next = !boostEnabled
        boostEnabled = next
        UserDefaults.standard.set(next, forKey: Self.boostKey)
        guard (state == .running || state == .paused), backend != .interpreter else { return }
        let activeBackend = backend
        ctrlQueue.async {
            let ok = activeBackend.control(Int32(NANO_PROFILE), next ? 2 : 0)
            Task { @MainActor in
                if ok == 0 {
                    self.boostEnabled = !next
                    UserDefaults.standard.set(!next, forKey: Self.boostKey)
                    self.errorMessage = ft("The emulator isn't ready. Try again in a moment.")
                }
            }
        }
    }

    func setPaused(_ paused: Bool) {
        if paused {
            if state == .running { nano_log_stage(nil) }
            for key in held.values { backend.button(key, 0) }
            held.removeAll()
            if isSix { fingers([]) }
        }
        switch (state, paused) {
        case (.running, true):
            nano_qemu_bridge_set_active(false)
            state = .paused
            let activeBackend = backend
            let shouldSave = !NanoQEMUBench.isRequested && activeBackend != .interpreter
                && hasVisibleFrame && selectedMode == "osos"
            if shouldSave {
                endPauseBackgroundTask()
                pauseBgTask = UIApplication.shared.beginBackgroundTask(withName: "NanoQEMUSave") { [weak self] in
                    Task { @MainActor in self?.endPauseBackgroundTask() }
                }
                ctrlQueue.async {
                    let saved = activeBackend.saveAndPause(true)
                    nano_log(saved ? "saved and paused" : "paused, save failed")
                    Task { @MainActor [weak self] in self?.endPauseBackgroundTask() }
                }
            } else {
                nano_log("paused without saving")
                ctrlQueue.async { activeBackend.setPaused(1) }
            }
        case (.paused, false):
            let activeBackend = backend
            ctrlQueue.async { activeBackend.setPaused(0) }
            nano_qemu_bridge_set_active(true)
            state = .running
        default:
            break
        }
    }

    private func endPauseBackgroundTask() {
        if pauseBgTask != .invalid {
            UIApplication.shared.endBackgroundTask(pauseBgTask)
            pauseBgTask = .invalid
        }
    }

    func touch(x: Int, y: Int, down: Int32) {
        guard state == .running else { return }
        nano_qemu_bridge_touched()
        backend.touch(Int32(x), Int32(y), down)
    }

    @ObservationIgnored private var pressedAt = [Int32: Date]()

    /// 0 Home, 1 Power (Sleep/Wake), 2 Play, 3 Volume +, 4 Volume -.
    /// The firmware reads its keys now and then, so a key stays down at least 0.1 s.
    func button(_ index: Int32, down: Bool) {
        guard state == .running else { return }
        if down {
            guard held[index] == nil else { return }
            held[index] = index
            nano_qemu_bridge_touched()
            pressedAt[index] = Date()
            backend.button(index, 1)
        } else if held[index] != nil, let at = pressedAt[index] {
            let left = 0.1 - Date().timeIntervalSince(at)
            guard left > 0 else { return release(index) }
            Task {
                try? await Task.sleep(for: .seconds(left))
                if pressedAt[index] == at { release(index) }
            }
        }
    }

    private func release(_ index: Int32) {
        if let key = held.removeValue(forKey: index) { backend.button(key, 0) }
    }

    func tap(_ index: Int32) {
        guard held[index] == nil else { return }
        button(index, down: true)
        button(index, down: false)
    }

    func fingers(_ points: [CGPoint]) {
        guard state == .running, isSix else { return }
        let f = backend == .jit ? nano_ios_multitouch : nanotcti_ios_multitouch
        let a = points.first ?? .zero
        let b = points.count > 1 ? points[1] : .zero
        f(Int32(points.count), Int32(a.x), Int32(a.y), Int32(b.x), Int32(b.y), points.isEmpty ? 0 : 1)
    }

    func control(_ command: Int32, _ value: Int32 = 0) {
        if command == Int32(NANO_RESET), selectedMode != "osos" {
            switchMode(selectedMode, restart: true)
            return
        }
        guard state == .running, backend != .interpreter, !busy else {
            errorMessage = FirmwareText.t("The emulator isn't ready. Try again in a moment.")
            return
        }
        busy = true
        let mode = backend
        ctrlQueue.async {
            let ok = mode.control(command, value)
            Task { @MainActor in
                self.busy = false
                if ok == 0 {
                    self.errorMessage = command == Int32(NANO_LOAD)
                        ? FirmwareText.t("No snapshot for this mode. Save one first.")
                        : FirmwareText.t("That didn't work. Wait for startup to finish, then try again.")
                } else if command == Int32(NANO_SAVE) {
                    self.readSnapshotDate()
                    self.showToast(FirmwareText.t("Snapshot saved"))
                } else if command == Int32(NANO_LOAD) {
                    nano_qemu_bridge_reload_media()
                    self.showToast(FirmwareText.t("Snapshot restored"))
                } else if command == Int32(NANO_RESET) {
                    self.rebooted(ft("Restarting"))
                }
            }
        }
    }

    /// Whether the running nano 7 can take a changed app list.
    var takesApps: Bool {
        !isSix && state == .running && backend != .interpreter && selectedMode == "osos"
    }

    /// The same nano 7, paused for now.
    var holdsApps: Bool {
        !isSix && state == .paused && backend != .interpreter && selectedMode == "osos"
    }

    /// Queued ahead of the reload that follows, so the new start sees it.
    func appsBeforeReload(_ folder: String) {
        let active = backend
        ctrlQueue.async {
            setenv("NANO7_APPS", folder, 1)
            _ = active.control(Int32(NANO_APPS), 0)
        }
    }

    /// See NANO_APPS. `folder` is read when `what` is 0 or 3.
    func appsControl(_ what: Int32, folder: String? = nil) async -> Int32 {
        guard takesApps else { return 0 }
        let active = backend
        if what == 2 { busy = true }
        let result: Int32 = await withCheckedContinuation { c in
            ctrlQueue.async {
                if what == 0 || what == 3 {
                    if let folder { setenv("NANO7_APPS", folder, 1) } else { unsetenv("NANO7_APPS") }
                }
                c.resume(returning: active.control(Int32(NANO_APPS), what))
            }
        }
        if what == 2 {
            busy = false
            if result != 0 { rebooted(ft("Restarting")) }
        }
        return result
    }

    /// Into Photos, like any other screenshot on iPhone.
    func screenshot() {
        guard hasVisibleFrame, let image = nano_qemu_surface_snapshot(),
              let data = UIImage(cgImage: image).pngData() else {
            errorMessage = ft("The emulator isn't ready. Try again in a moment.")
            return
        }
        Task {
            let access = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard access == .authorized || access == .limited else {
                errorMessage = ft("Allow iPod to add photos in Settings.")
                return
            }
            do {
                try await Self.addToPhotos(data)
                showToast(ft("Screenshot saved to Photos"))
            } catch {
                errorMessage = ft("Couldn't save the screenshot. Try again.")
            }
        }
    }

    private nonisolated static func addToPhotos(_ data: Data) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil)
        }
    }

    private func launch() {
        let dirURL = Self.folder(for: bootMode)
        let dir = dirURL.path
        let ipc = dirURL.appending(path: ".ipc", directoryHint: .isDirectory).path
        let media = dirURL.appending(path: "media", directoryHint: .isDirectory).path
        let bench = NanoQEMUBench.isRequested
        let linkPath = "file:\(ipc)/link.shm"
        let audioPath = "file:\(ipc)/audio.shm"
        let nand = bench ? NanoQEMUBench.prepareNAND(in: dirURL) : Self.workingNAND(in: dirURL)
        let stateRoot = isSix ? nano6_disk_mount(dir) : dir
        let stateDir = bench ? NanoQEMUBench.prepareState(in: dirURL) : "\(stateRoot)/state" + (isSix ? "-" + bootMode : "")
        mountedState = stateDir
        let idxFile = "\(dir)/nand.idx"
        if ProcessInfo.processInfo.arguments.contains("-nanoResetState") {
            try? FileManager.default.removeItem(atPath: stateDir)
        }

        var env: [String: String] = [
            "NANO7_SKIP_BOOT_STATE": "1",
            "NANO7_V7_MMUOFF_UNALIGNED": "1",
            "NANO7_OS_ALIGN_OFF": "1",
            "NANO7_PPN_GEOM": "real",
            "NANO7_AES_GID_TABLE": "\(dir)/gid.tab",
            "NANO7_NANDC_FILE": "\(dir)/N31.bootloader.rb3",
            "NANO7_MEDIA": media,
            "TZ": TimeZone.current.identifier,
        ]
        if backend != .interpreter {
            env["NANO7_LINK"] = linkPath
            env["NANO7_NAND_OVERLAY"] = "1"
            env["NANO7_NAND_CACHE"] = "1"
            env["NANO7_NAND_INDEX"] = idxFile
            env["NANO7_STATE_GZ"] = "1"
            env["NANO7_KEEPAWAKE"] = "0"
            env["NANO7_TEMP"] = "24"
        }
        if isSix {
            // Libraries built before nano6_link.c started at "no forced level"
            // dim the panel to its minimum unless the link is open.
            env = [
                "NANO6_LINK": linkPath,
                "NANO6_FIRMWARE": "\(dir)/\(bootMode).dec",
                "NANO6_DFU_IMAGE": "\(dir)/bootloader-fs.dec",
                "NANO6_STATE_DIR": stateDir,
                "NANO7_TEMP": "24",
                "TZ": TimeZone.current.identifier,
            ]
        }
        if boostEnabled {
            env["NANO7_CLOCK_PROFILE"] = "max"
        } else {
            unsetenv("NANO7_CLOCK_PROFILE")
        }
        for (key, value) in env { setenv(key, value, 1) }
        readSnapshotDate()
        if !isSix && backend != .interpreter {
            nano_qemu_bridge_prepare_mic()
            NanoExtras.shared.refresh()
            if !bench, let apps = NanoApps.prepareForLaunch() { setenv("NANO7_APPS", apps, 1) }
        }
        tzset()

        let slot0 = "\(stateDir)/slot0/devices.vmstate"
        if !bench && backend != .interpreter && FileManager.default.fileExists(atPath: slot0) {
            if !isSix { setenv("NANO7_LOAD_STATE", "1", 1) }
            else if bootMode == "osos" { setenv("NANO6_LOAD_STATE", "1", 1) }
        } else {
            unsetenv("NANO7_LOAD_STATE")
            unsetenv("NANO6_LOAD_STATE")
        }

        let arguments = ProcessInfo.processInfo.arguments
        if let i = arguments.firstIndex(of: "-nanoRefreshMs"), i + 1 < arguments.count {
            setenv("NANO_IOS_REFRESH_MS", arguments[i + 1], 1)
        }
        if arguments.contains("-nanoFramesPoll") { setenv("NANO_IOS_FRAMES", "poll", 1) }
        for (i, arg) in arguments.enumerated() where arg == "-nanoEnv" && i + 1 < arguments.count {
            let pair = arguments[i + 1].split(separator: "=", maxSplits: 1).map(String.init)
            if pair.count == 2 { setenv(pair[0], pair[1], 1) }
        }
        try? FileManager.default.createDirectory(atPath: stateDir, withIntermediateDirectories: true)

        var machine = "nano7,bootrom=\(dir)/vrom_skip2.bin,nand-miss=blank,nand-store=\(nand),state-dir=\(stateDir)"
        if backend != .interpreter {
            if isSix {
                machine = "nano6,bootrom=\(dir)/n6g_bootrom.bin,dfu-image=\(dir)/bootloader-fs.dec,nand-store=\(dir)/nand-full2.bin,state-dir=\(stateDir)"
            }
            machine += ",rtc=host,audio-out=\(audioPath)"
        }
        let accel = backend == .jit
            ? "tcg,thread=single,tb-size=32,split-wx=on"
            : "tcg,thread=single,tb-size=32"
        let args = [
            "qemu-system-arm",
            "-M", machine,
            "-accel", accel,
            "-display", "none",
            "-serial", "none",
            "-monitor", "none",
        ] + (isSix ? ["-chardev", "null,id=semi", "-semihosting-config", "enable=on,target=native,chardev=semi"] : [])
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        let activeBackend = backend
        benchEnabled = bench
        seenVisible = false
        activeBackend.setFrameCallback(Self.frameCallback, ctx)
        activeBackend.setSurfaceCallback(nano_qemu_surface_lend)
        self.state = .running
        launchedAt = Date()
        if getenv("NANO7_LOAD_STATE") != nil || getenv("NANO6_LOAD_STATE") != nil {
            Task {
                try? await Task.sleep(for: .seconds(8))
                if !hasVisibleFrame { restoredDark = true }
            }
        }

        if activeBackend != .interpreter {
            if !isSix && !bench {
                nano_qemu_bridge_prepare_media(media, getenv("NANO7_LOAD_STATE") == nil)
            }
            nano_qemu_bridge_start(linkPath, audioPath, media)
            startStatusPolling()
        }

        if bench { NanoQEMUBench.shared.run(engine: self) }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-nanoKeyProbe") { NanoKeyProbe.run(self, state: stateDir) }
        if ProcessInfo.processInfo.arguments.contains("-nanoDrive") { NanoDrive.run(self) }
        #endif
        let thread = Thread {
            var cargs = args.map { strdup($0) }
            let status = cargs.withUnsafeMutableBufferPointer { buffer in
                activeBackend.main(Int32(buffer.count), buffer.baseAddress)
            }
            cargs.forEach { free($0) }
            Task { @MainActor in
                nano_qemu_bridge_set_active(false)
                nano_log("stopped with \(status)")
                NanoQEMUEngine.shared.state = .stopped(status)
            }
        }
        thread.name = "nano-qemu"
        thread.stackSize = 8 << 20
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private func startStatusPolling() {
        statusTask?.cancel()
        statusTask = Task { [weak self] in
            var played = false
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self else { return }
                // One player at a time: ClioPod's own sound gives way to the iPod's.
                let plays = self.state == .running && nano_qemu_bridge_playing()
                if plays, !played {
                    let clio = ClioRuntime.shared.playback
                    if clio.appOwnsPlayback, clio.nowPlaying?.isPlaying == true { clio.handle(.pause) }
                }
                played = plays
                let owns = nano_qemu_bridge_am_owns_playback()
                let title = nano_qemu_bridge_now_playing_title()
                if self.appleMusicProxyActive != owns { self.appleMusicProxyActive = owns }
                if self.appleMusicTitle != title { self.appleMusicTitle = title }
                if let notice = nano_qemu_bridge_take_notice() { self.showToast(notice, error: !nano_qemu_bridge_notice_calm()) }
            }
        }
    }

    private func recordFrame(width: Int, height: Int, hash: UInt64, blank: Bool,
                             benchImage: CGImage?, at time: Date) {
        if let benchImage {
            onFrame?(time.timeIntervalSince(launchedAt), hash, blank, benchImage)
        }
        if !blank && !hasVisibleFrame {
            hasVisibleFrame = true
            nano_log_stage(nil)
            nano_log(String(format: "first frame after %.1f s", time.timeIntervalSince(launchedAt)))
        }
        let newSize = CGSize(width: width, height: height)
        if frameSize != newSize { frameSize = newSize }
    }

    private nonisolated static let frameCallback: nano_frame_cb = { pixels, width, height, stride, ctx in
        guard let pixels, let ctx else { return }
        let engine = Unmanaged<NanoQEMUEngine>.fromOpaque(ctx).takeUnretainedValue()
        let wantStats = engine.benchEnabled || !engine.seenVisible
        var hash: UInt64 = 0
        var blank: ObjCBool = true
        guard nano_qemu_surface_commit(pixels, width, height, stride,
                                       wantStats, &hash, &blank) else { return }
        let isBlank = wantStats ? blank.boolValue : false
        if !isBlank { engine.seenVisible = true }
        let benchImage: CGImage? = engine.benchEnabled ? nano_qemu_surface_snapshot() : nil
        let time = Date()
        Task { @MainActor in
            engine.recordFrame(width: Int(width), height: Int(height),
                               hash: hash, blank: isBlank,
                               benchImage: benchImage, at: time)
        }
    }

    nonisolated static func hash(_ pixels: UnsafeRawPointer, count: Int) -> (UInt64, Bool) {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        var any: UInt64 = 0
        let words = pixels.assumingMemoryBound(to: UInt64.self)
        for i in 0..<(count / 8) {
            h = (h ^ words[i]) &* 0x0000_0100_0000_01b3
            any |= words[i]
        }
        return (h, any & 0x00ff_ffff_00ff_ffff == 0)
    }

    nonisolated static func makeImage(_ pixels: UnsafeRawPointer, _ width: Int, _ height: Int,
                                      _ stride: Int) -> CGImage? {
        guard width > 0, height > 0,
              let data = CFDataCreate(nil, pixels.assumingMemoryBound(to: UInt8.self), stride * height),
              let provider = CGDataProvider(data: data) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: stride, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue
                                                | CGBitmapInfo.byteOrder32Little.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
#endif

#if NANO_QEMU
/// The three QEMU builds linked into the self-use app (tools/self-qemu).
enum NanoQEMUBackend: String, Sendable {
    case jit
    case interpreter
    /// Threaded interpreter (TCTI): no executable memory, faster than TCI.
    case threaded

    var main: @Sendable (Int32, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32 {
        switch self {
        case .jit: { nano_qemu_main($0, $1) }
        case .interpreter: { nanotci_qemu_main($0, $1) }
        case .threaded: { nanotcti_qemu_main($0, $1) }
        }
    }

    func setFrameCallback(_ cb: nano_frame_cb, _ ctx: UnsafeMutableRawPointer) {
        switch self {
        case .jit: nano_ios_set_frame_cb(cb, ctx)
        case .interpreter: nanotci_ios_set_frame_cb(cb, ctx)
        case .threaded: nanotcti_ios_set_frame_cb(cb, ctx)
        }
    }

    func setSurfaceCallback(_ cb: @escaping nano_surface_cb) {
        switch self {
        case .jit: nano_ios_set_surface_cb(cb)
        case .threaded: nanotcti_ios_set_surface_cb(cb)
        case .interpreter: break
        }
    }

    func touch(_ x: Int32, _ y: Int32, _ down: Int32) {
        switch self {
        case .jit: nano_ios_touch(x, y, down)
        case .interpreter: nanotci_ios_touch(x, y, down)
        case .threaded: nanotcti_ios_touch(x, y, down)
        }
    }

    func button(_ index: Int32, _ down: Int32) {
        switch self {
        case .jit: nano_ios_button(index, down)
        case .interpreter: nanotci_ios_button(index, down)
        case .threaded: nanotcti_ios_button(index, down)
        }
    }

    func setPaused(_ paused: Int32) {
        switch self {
        case .jit: nano_ios_set_paused(paused)
        case .interpreter: nanotci_ios_set_paused(paused)
        case .threaded: nanotcti_ios_set_paused(paused)
        }
    }

    nonisolated func control(_ command: Int32, _ value: Int32) -> Int32 {
        switch self {
        case .jit: return nano_ios_control(command, value)
        case .threaded: return nanotcti_ios_control(command, value)
        case .interpreter: return 0
        }
    }

    nonisolated func saveAndPause(_ pauseAfter: Bool) -> Bool {
        switch self {
        case .jit: return nano_ios_save_and_pause(pauseAfter ? 1 : 0) != 0
        case .threaded: return nanotcti_ios_save_and_pause(pauseAfter ? 1 : 0) != 0
        case .interpreter:
            if pauseAfter { nanotci_ios_set_paused(1) }
            return false
        }
    }
}
#endif
