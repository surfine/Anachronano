#if NANO_QEMU
import CoreGraphics
import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// Launch argument `-nanoQEMUBench` (with `-nanoQEMU`): boots a fresh copy of
/// the NAND, then plays a fixed set of touches and button presses and writes
/// how long each took and how many frames the guest showed to
/// Documents/NanoQEMU/bench/<backend>-<time>.json, with a PNG of the screen
/// after each step. The same script as tools/self-qemu's Mac bench (bench.sh):
/// boot to the language screen, Done, then Home-screen paging, Music, Home.
///
/// Only the host measures; the guest's own timing is untouched.
@MainActor
final class NanoQEMUBench {
    static let shared = NanoQEMUBench()
    static var isRequested: Bool { ProcessInfo.processInfo.arguments.contains("-nanoQEMUBench") }

    static var idleSeconds: Double {
        let arguments = ProcessInfo.processInfo.arguments
        guard let i = arguments.firstIndex(of: "-nanoIdleSeconds"), i + 1 < arguments.count,
              let value = Double(arguments[i + 1]) else { return 10 }
        return value
    }

    /// Screen quiet for this long ends a step.
    static let quiet: Double = 3

    private struct Frame { let t: Double; let hash: UInt64; let blank: Bool }
    private var frames: [Frame] = []
    private var lastImage: CGImage?
    private var lastHash: UInt64 = 0
    /// Frames QEMU handed over, counting ones identical to the one before.
    private var callbacks = 0
    private var results: [[String: Any]] = []
    /// -nanoBenchLibrary: how the in-app library build went.
    private static var libraryResult: [String: Any] = [:]
    private var out: URL!

    static func prepareNAND(in folder: URL) -> String {
        let work = folder.appending(path: "bench-nand.n7pg")
        try? FileManager.default.removeItem(at: work)
        // From nand.pristine.n7pg when present (a never-booted copy; the user's
        // nand.n7pg changes as they use it). APFS clone: no extra space until
        // the guest writes.
        // -nanoBenchNAND <file>: another NAND in the same folder, e.g. one
        // made by tools/self-qemu/library/make-library-nand.sh.
        var pristine = folder.appending(path: UserDefaults.standard.string(forKey: "nanoBenchNAND")
                                        ?? "nand.pristine.n7pg")
        // -nanoBenchLibrary YES: first build a library NAND in the app, as 曲庫
        // does, from nand.pristine.n7pg and the songs in bench-library/Music
        // (put there with devicectl); the result is in the bench JSON.
        if UserDefaults.standard.bool(forKey: "nanoBenchLibrary") {
            let out = folder.appending(path: "bench-library.n7pg")
            let started = Date()
            let result = NanoLibraryBuilder.makeLibrary(
                base: folder.appending(path: "nand.pristine.n7pg").path,
                stage: folder.appending(path: "bench-library").path, out: out.path)
            Self.libraryResult = ["library_tracks": result.tracks, "library_error": result.error ?? "",
                             "library_build_s": Date().timeIntervalSince(started)]
            pristine = out
        }
        let source = FileManager.default.fileExists(atPath: pristine.path)
            ? pristine : folder.appending(path: "nand.n7pg")
        try? FileManager.default.copyItem(at: source, to: work)
        return work.path
    }

    static func prepareState(in folder: URL) -> String {
        let dir = folder.appending(path: "bench-state")
        try? FileManager.default.removeItem(at: dir)
        return dir.path
    }

    func run(engine: NanoQEMUEngine) {
        // A run takes minutes with no touches; auto-lock would pause the guest.
        UIApplication.shared.isIdleTimerDisabled = true
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
        out = NanoQEMUEngine.folder.appending(path: "bench/\(engine.backend.rawValue)-\(stamp)")
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        engine.onFrame = { [weak self] t, hash, blank, image in
            guard let self else { return }
            self.callbacks += 1
            guard hash != self.lastHash else { return }
            self.lastHash = hash
            self.lastImage = image
            self.frames.append(Frame(t: t, hash: hash, blank: blank))
        }
        Task { await script(engine) }
    }

    private func now(_ engine: NanoQEMUEngine) -> Double { Date().timeIntervalSince(engine.launchedAt) }

    private func script(_ engine: NanoQEMUEngine) async {
        // Cold boot: from launch to the first frame that is not black (the
        // language screen; the boot ROM and bootloader draw nothing), then
        // until the screen is quiet. Each later step starts only after that.
        await step("boot", engine, start: 0, timeout: 240, untilDrawn: true) {}
        await step("done", engine) { await self.tap(engine, 200, 50) }
        await step("page2", engine) { await self.swipe(engine, from: (200, 220), to: (30, 220)) }
        await step("page1", engine) { await self.swipe(engine, from: (30, 220), to: (200, 220)) }
        // Idle on the home screen before any app has been opened
        // (-nanoIdleSeconds N: longer, for a power measurement).
        let idleHome = await idleCPU(engine, seconds: Self.idleSeconds)
        await step("music", engine) { await self.tap(engine, 64, 85) }
        await step("dismiss", engine) { await self.tap(engine, 120, 244) }
        await step("music-back", engine) { await self.swipe(engine, from: (12, 220), to: (228, 220)) }
        await step("page2b", engine) { await self.swipe(engine, from: (200, 220), to: (30, 220)) }
        await step("settings", engine) { await self.tap(engine, 176, 85) }
        await step("list-up", engine) { await self.swipe(engine, from: (120, 380), to: (120, 80)) }
        await step("list-down", engine) { await self.swipe(engine, from: (120, 80), to: (120, 380)) }
        await step("settings-back", engine) { await self.swipe(engine, from: (12, 220), to: (228, 220)) }
        await step("clock", engine) { await self.tap(engine, 64, 85) }
        await step("home", engine) { await self.press(engine, button: 0) }
        // Idle again, after Clock (it may keep work going in the background).
        let idle = await idleCPU(engine)
        let summary: [String: Any] = [
            "backend": engine.backend.rawValue,
            "device": deviceModel(),
            "refresh_ms": Self.env("NANO_IOS_REFRESH_MS") ?? "16",
            "frames_mode": Self.env("NANO_IOS_FRAMES") ?? "push",
            "tci_fast": Self.env("NANO_TCI_FAST") ?? "1",
            "tci_direct": Self.env("NANO_TCI_DIRECT") ?? "1",
            "idle_home_seconds": Self.idleSeconds,
            "idle_cpu_percent": round3(idle * 100),
            "idle_home_cpu_percent": round3(idleHome * 100),
            "steps": results,
        ].merging(Self.libraryResult) { a, _ in a }
        if let data = try? JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: out.appending(path: "bench.json"))
        }
        UIApplication.shared.isIdleTimerDisabled = false
    }

    /// CPU use of the whole app over 10 s with no input, as a fraction of one core.
    private func idleCPU(_ engine: NanoQEMUEngine, seconds: Double = 10) async -> Double {
        let cpu0 = Self.cpuSeconds(), t0 = now(engine)
        try? await Task.sleep(for: .seconds(seconds))
        return (Self.cpuSeconds() - cpu0) / (now(engine) - t0)
    }

    /// Runs `action`, then waits for the screen to change and settle.
    private func step(_ name: String, _ engine: NanoQEMUEngine, start: Double? = nil,
                      timeout: Double = 30, untilDrawn: Bool = false,
                      action: () async -> Void) async {
        let t0 = start ?? now(engine)
        let cpu0 = start == 0 ? 0 : Self.cpuSeconds()
        let firstIndex = frames.count
        let calls0 = callbacks
        await action()
        let deadline = t0 + timeout
        while now(engine) < deadline {
            try? await Task.sleep(for: .milliseconds(100))
            let changed = untilDrawn
                ? frames[firstIndex...].contains { !$0.blank }
                : frames.count > firstIndex
            if changed, let last = frames.last, now(engine) - last.t >= Self.quiet { break }
        }
        var burst = Array(frames[firstIndex...])
        if untilDrawn, let drawn = burst.firstIndex(where: { !$0.blank }) {
            burst.removeFirst(drawn)
        }
        var entry: [String: Any] = ["step": name, "frames": burst.count,
                                    "cpu_s": round3(Self.cpuSeconds() - cpu0),
                                    "callbacks": callbacks - calls0]
        if let first = burst.first, let last = burst.last {
            entry["first_s"] = round3(first.t - t0)
            entry["settled_s"] = round3(last.t - t0)
            if burst.count > 1, last.t > first.t {
                entry["fps"] = round3(Double(burst.count - 1) / (last.t - first.t))
                // Gaps between frames: a smooth animation has even gaps.
                let gaps = zip(burst.dropFirst(), burst).map { ($0.t - $1.t) * 1000 }.sorted()
                entry["gap_p50_ms"] = round3(gaps[gaps.count / 2])
                entry["gap_p95_ms"] = round3(gaps[min(gaps.count - 1, gaps.count * 95 / 100)])
                entry["gap_max_ms"] = round3(gaps.last!)
            }
        } else {
            entry["timeout"] = true
        }
        results.append(entry)
        if let image = lastImage { save(image, as: "\(results.count)-\(name).png") }
    }

    private func tap(_ engine: NanoQEMUEngine, _ x: Int, _ y: Int) async {
        engine.touch(x: x, y: y, down: 1)
        try? await Task.sleep(for: .milliseconds(80))
        engine.touch(x: x, y: y, down: 0)
    }

    private func swipe(_ engine: NanoQEMUEngine, from: (Int, Int), to: (Int, Int)) async {
        let steps = 12
        engine.touch(x: from.0, y: from.1, down: 1)
        for i in 1...steps {
            try? await Task.sleep(for: .milliseconds(16))
            engine.touch(x: from.0 + (to.0 - from.0) * i / steps, y: from.1 + (to.1 - from.1) * i / steps, down: -1)
        }
        engine.touch(x: to.0, y: to.1, down: 0)
    }

    private func press(_ engine: NanoQEMUEngine, button: Int32) async {
        engine.button(button, down: true)
        try? await Task.sleep(for: .milliseconds(120))
        engine.button(button, down: false)
    }

    private func save(_ image: CGImage, as name: String) {
        guard let dest = CGImageDestinationCreateWithURL(out.appending(path: name) as CFURL,
                                                         UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, image, nil)
        CGImageDestinationFinalize(dest)
    }

    /// getenv, not ProcessInfo: the engine sets these after launch.
    private static func env(_ name: String) -> String? {
        getenv(name).map { String(cString: $0) }
    }

    /// User plus system CPU time of the whole app so far, all threads.
    private static func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func s(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return s(usage.ru_utime) + s(usage.ru_stime)
    }

    private func round3(_ v: Double) -> Double { (v * 1000).rounded() / 1000 }

    private func deviceModel() -> String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}
#endif

#if NANO_QEMU && DEBUG
/// `-nanoKeyProbe`: presses the body keys and pauses the engine the way going
/// to the background does, for devices without remote touch. Screens go to
/// Documents/Emulator Logs/keys.
enum NanoKeyProbe {
    static func run(_ e: NanoQEMUEngine, state: String) {
        let out = NanoJIT.logFolder.appending(path: "keys", directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: out)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        func wait(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
        func link() -> String {
            let f = NanoQEMUEngine.folder(for: e.bootMode).appending(path: ".ipc/link.shm")
            guard let d = try? Data(contentsOf: f), d.count >= 72 else { return "" }
            let v = d.withUnsafeBytes { b in (0..<18).map { b.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self) } }
            return " beat=\(v[2]) play=\(v[3]) vol=\(v[4]) screen=\(v[6])"
        }
        @discardableResult func look(_ name: String) -> Bool {
            guard let img = nano_qemu_surface_snapshot(), let data = img.dataProvider?.data as Data? else {
                nano_log("keys \(name): no frame\(link())"); return false
            }
            var lit = 0
            data.withUnsafeBytes { b in
                for i in stride(from: 0, to: b.count - 3, by: 4) where b[i] | b[i + 1] | b[i + 2] > 16 { lit += 1 }
            }
            try? UIImage(cgImage: img).pngData()?.write(to: out.appending(path: name + ".png"))
            nano_log("keys \(name): lit=\(lit)\(link())")
            return lit > 500
        }
        func saved() -> String {
            let a = try? FileManager.default.attributesOfItem(atPath: state + "/slot0/devices.vmstate")
            return (a?[.modificationDate] as? Date).map { "\($0.timeIntervalSince1970)" } ?? "none"
        }
        Task {
            nano_log("keys start save=\(saved())")
            await wait(15)
            if !look("0-start") { e.tap(1); await wait(6); look("0-woken") }
            e.tap(3); await wait(0.8); look("1-volup")
            await wait(3)
            e.tap(4); await wait(0.8); look("2-voldown")
            await wait(4)
            e.tap(1); await wait(6); look("3-sleep")
            e.tap(1); await wait(6); look("4-wake")
            e.setPaused(true); await wait(8)
            nano_log("keys paused save=\(saved())\(link())")
            await wait(3)
            nano_log("keys still paused\(link())")
            e.setPaused(false); await wait(6)
            look("5-resumed")
            nano_log("keys done")
        }
    }
}
#endif

#if NANO_QEMU && DEBUG
/// `-nanoDrive`: runs lines from Documents/Emulator Logs/drive, for devices
/// without remote touch. Results go to the log, screens to `drive-<name>.png`.
enum NanoDrive {
    static func run(_ e: NanoQEMUEngine) {
        let dir = NanoJIT.logFolder, file = dir.appending(path: "drive")
        func wait(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
        func say(_ s: String) { nano_log("drive \(s)") }
        Task {
            say("ready")
            while true {
                await wait(0.3)
                guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
                try? FileManager.default.removeItem(at: file)
                for line in text.split(separator: "\n") {
                    let w = line.split(separator: " ").map(String.init)
                    guard let cmd = w.first else { continue }
                    let a = w.count > 1 ? w[1] : ""
                    func n(_ i: Int) -> Int { i < w.count ? Int(w[i]) ?? 0 : 0 }
                    @MainActor func touch(_ x: Int, _ y: Int, _ down: Bool) {
                        if e.isSix { e.fingers(down ? [CGPoint(x: x, y: y)] : []) } else { e.touch(x: x, y: y, down: down ? 1 : 0) }
                    }
                    switch cmd {
                    case "wait": await wait(Double(a) ?? 1)
                    case "key": e.tap(Int32(n(1)))
                    case "tap":
                        touch(n(1), n(2), true); await wait(0.12); touch(n(1), n(2), false)
                    case "swipe":
                        touch(n(1), n(2), true)
                        for i in 1...12 {
                            await wait(0.025)
                            let x = n(1) + (n(3) - n(1)) * i / 12, y = n(2) + (n(4) - n(2)) * i / 12
                            if e.isSix { touch(x, y, true) } else { e.touch(x: x, y: y, down: -1) }
                        }
                        touch(n(3), n(4), false)
                    case "shot":
                        if let img = nano_qemu_surface_snapshot() {
                            try? UIImage(cgImage: img).pngData()?.write(to: dir.appending(path: "drive-\(a).png"))
                        }
                    case "ctl": e.control(Int32(n(1))); await wait(0.5); while e.busy { await wait(0.3) }
                        say("ctl \(a) snapshot=\(e.snapshotDate.map { "\($0)" } ?? "none") toast=\(e.toast ?? "")")
                    case "mode": e.switchMode(a); await wait(0.5); while e.busy { await wait(0.3) }
                        say("mode \(e.selectedMode)")
                    case "boost": e.toggleBoost(); await wait(1); say("boost \(e.boostEnabled)")
                    case "sheet": BodyFirmware.shared.sheet = BodyFirmware.Sheet(rawValue: a)
                    case "flat": BodyFirmware.shared.screenOnly = n(1) == 1
                    case "screenshot": e.screenshot(); await wait(3); say("screenshot \(e.toast ?? "")")
                    case "timer":
                        let r = a == "start" ? nano_clock_timer_start(UInt32(n(2))) : a == "pause" ? nano_clock_timer_pause()
                            : a == "resume" ? nano_clock_timer_resume() : a == "cancel" ? nano_clock_timer_cancel() : 0
                        await wait(2)
                        say("timer \(a) r=\(r) state=\(nano_clock_timer_state()) left=\(nano_clock_timer_remain_ms()) ack=\(nano_clock_timer_acked()) fail=\(nano_clock_timer_failed())")
                    case "watch":
                        let r = a == "toggle" ? nano_clock_watch_toggle() : a == "second" ? nano_clock_watch_secondary() : 0
                        await wait(2)
                        say("watch \(a) r=\(r) state=\(nano_clock_watch_state()) total=\(nano_clock_watch_total_ms()) laps=\(nano_clock_watch_laps()) ack=\(nano_clock_watch_acked()) fail=\(nano_clock_watch_failed())")
                    case "set":
                        let r = w.count > 2 ? nano_clock_set_toggle(Int32(n(1)), Int32(n(2))) : 0
                        await wait(2)
                        say("set \(a) r=\(r) now=\(nano_clock_setting(Int32(n(1)))) ack=\(nano_clock_setting_acked()) fail=\(nano_clock_setting_failed())")
                    case "hand":
                        say("hand dir=\(nano_handoff_direction()) auto=\(nano_qemu_bridge_handoff_auto_ready())")
                        if a == "auto" { say("hand auto \(nano_qemu_bridge_handoff_auto())") }
                        else if !a.isEmpty {
                            let r = nano_handoff_start(Int32(n(1)))
                            await wait(1)
                            for _ in 0..<60 where nano_handoff_status() == Int32(NANO_HAND_WORK) { await wait(0.5) }
                            say("hand r=\(r) status=\(nano_handoff_status()) result=\(nano_handoff_result())")
                        }
                    case "count":
                        let six = e.isSix ? await e.sixPhotoCount() : 0
                        say("count photos=\(nano_extras_photo_count()) six=\(six) videos=\(nano_extras_video_count()) pim=\(nano_extras_pim_mask()) last=\(nano_extras_pim_last())")
                    case "photos":
                        let imgs = (0..<n(1)).map { i in
                            UIGraphicsImageRenderer(size: CGSize(width: 800, height: 600)).jpegData(withCompressionQuality: 0.9) { c in
                                UIColor(hue: CGFloat(i) / 6, saturation: 0.9, brightness: 0.9, alpha: 1).setFill()
                                c.fill(CGRect(x: 0, y: 0, width: 800, height: 600))
                                UIColor.white.setFill(); c.fill(CGRect(x: 300, y: 200, width: 200, height: 200))
                            }
                        }
                        await NanoExtras.shared.addPhotos(count: imgs.count) { imgs[$0] }
                        say("photos done")
                    case "nophotos": NanoExtras.shared.removePhotos(); await wait(1); while NanoExtras.shared.working { await wait(0.5) }
                    case "video":
                        await NanoExtras.shared.addVideo(temporary: false) { (dir.appending(path: a), "Test Video") }
                        say("video status=\(nano_extras_video_status())")
                    case "novideos": NanoExtras.shared.removeVideos(); await wait(1); while NanoExtras.shared.working { await wait(0.5) }
                    case "pim": NanoExtras.shared.setPersonal(n(1), n(2) == 1); await wait(2)
                    case "mic": nano_mic_set(Int32(n(1))); say("mic \(nano_extras_mic_on())")
                    case "rec":
                        let r = e.isSix ? await e.sixRecordings().map(\.lastPathComponent) : nano_extras_rec_files().compactMap { $0["name"] as? String }
                        say("rec \(r)")
                    case "app": NanoApps.shared.setEnabled(a + ".nanoapp", n(2) == 1)
                    case "apps":
                        let x = NanoApps.shared
                        await wait(1)
                        for _ in 0..<n(1) where x.status == .working { await wait(1) }
                        say("apps managed=\(x.managed) items=\(x.items.count) on=\(x.enabled.count) status=\(x.status) code=\(await e.appsControl(1))")
                    case "manage": NanoApps.shared.chooseManagedApps()
                    case "disk": NanoApps.shared.useDiskApps()
                    case "open": NanoApps.shared.open(String(line.dropFirst(5)) + ".nanoapp")
                    case "get":
                        do { say("get \(try NanoApps.shared.importApp(from: dir.appending(path: a)).title)") }
                        catch { say("get failed \(error)") }
                    case "js":
                        #if !APP_STORE_BUILD
                        say("js \(await NanoStore.debug?.run(String(line.dropFirst(3))) ?? "none")")
                        #else
                        say("js none")
                        #endif
                    case "apply": e.saveAndSwitchModel(to: e.bootMode)
                    default: say("unknown \(cmd)")
                    }
                }
                say("done")
            }
        }
    }
}
#endif
