#if DEBUG
import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// One measured operation on the synthetic library (ticket H): how long it took,
/// the longest the main thread was blocked while it ran, and the memory footprint.
public struct Nano7ScaleSample: Codable, Equatable, Sendable {
    public var name: String
    /// Wall time of the operation itself, milliseconds.
    public var durationMs: Double
    /// Longest main-thread block seen by the heartbeat during the operation, ms.
    public var mainThreadStallMs: Double
    /// Longest main-thread wait seen while the main thread was idle just before the
    /// operation (machine load noise). The code's own stall is the difference.
    public var idleStallMs: Double
    /// Highest phys_footprint seen while the operation ran, bytes.
    public var peakMemoryBytes: UInt64
    /// phys_footprint when the operation started, bytes.
    public var startMemoryBytes: UInt64
    /// Notes for the report (build, what ran on which actor).
    public var note: String

    public init(name: String, durationMs: Double, mainThreadStallMs: Double,
                peakMemoryBytes: UInt64, startMemoryBytes: UInt64 = 0, note: String = "",
                idleStallMs: Double = 0) {
        self.name = name
        self.durationMs = durationMs
        self.mainThreadStallMs = mainThreadStallMs
        self.idleStallMs = idleStallMs
        self.peakMemoryBytes = peakMemoryBytes
        self.startMemoryBytes = startMemoryBytes
        self.note = note
    }

    enum CodingKeys: String, CodingKey {
        case name, durationMs, mainThreadStallMs, idleStallMs, peakMemoryBytes, startMemoryBytes, note
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        durationMs = try c.decode(Double.self, forKey: .durationMs)
        mainThreadStallMs = try c.decode(Double.self, forKey: .mainThreadStallMs)
        idleStallMs = try c.decodeIfPresent(Double.self, forKey: .idleStallMs) ?? 0
        peakMemoryBytes = try c.decode(UInt64.self, forKey: .peakMemoryBytes)
        startMemoryBytes = try c.decode(UInt64.self, forKey: .startMemoryBytes)
        note = try c.decode(String.self, forKey: .note)
    }

    /// Main-thread block above the idle noise measured just before the operation.
    public var stallOverIdleMs: Double { max(0, mainThreadStallMs - idleStallMs) }
    public var memoryDeltaBytes: Int64 {
        peakMemoryBytes >= startMemoryBytes ? Int64(peakMemoryBytes - startMemoryBytes) : -Int64(startMemoryBytes - peakMemoryBytes)
    }
    public var durationText: String { String(format: "%.1f ms", durationMs) }
    public var stallText: String {
        idleStallMs > 0 ? String(format: "%.1f ms（閒置基準 %.1f）", mainThreadStallMs, idleStallMs)
            : String(format: "%.1f ms", mainThreadStallMs)
    }
    public var memoryText: String { String(format: "%.1f MB", Double(peakMemoryBytes) / 1_048_576) }
    public var deltaText: String { String(format: "%+.1f MB", Double(memoryDeltaBytes) / 1_048_576) }
}

/// A saved set of samples and the markdown table the report uses.
public struct Nano7ScaleReport: Codable, Equatable, Sendable {
    public var title: String
    public var date: String
    public var samples: [Nano7ScaleSample]

    public init(title: String, date: String, samples: [Nano7ScaleSample]) {
        self.title = title
        self.date = date
        self.samples = samples
    }

    public func sample(_ name: String) -> Nano7ScaleSample? { samples.first { $0.name == name } }

    public var markdown: String {
        var out = "| 項目 | 時間 | 主執行緒最長卡頓 | 記憶體峰值（起始） | 備註 |\n|---|---|---|---|---|\n"
        for s in samples {
            out += "| \(s.name) | \(s.durationText) | \(s.stallText) | \(s.memoryText)（\(s.startMemoryBytes / 1_048_576) MB，\(s.deltaText)） | \(s.note) |\n"
        }
        return out
    }

    public func encoded() throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try e.encode(self)
    }

    public static func decode(_ data: Data) throws -> Nano7ScaleReport {
        try JSONDecoder().decode(Nano7ScaleReport.self, from: data)
    }
}

/// Main-thread stall, wall time and memory meter (ticket H).
///
/// The heartbeat runs on its own dedicated OS thread (not a Swift concurrency task,
/// so a CPU-heavy background job cannot starve the meter itself) and hops onto the
/// main queue every 2 ms with `DispatchQueue.main.sync`. The time that hop waits is
/// the main-thread stall the user would feel. The same thread samples the process
/// footprint so the memory figure is a peak, not just the end state.
public enum Nano7ScaleMetrics {
    /// Current phys_footprint of the process in bytes (0 where unavailable).
    public static func footprintBytes() -> UInt64 {
        #if canImport(Darwin) && (os(macOS) || os(iOS) || os(visionOS) || os(tvOS))
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebound, &count)
            }
        }
        return result == KERN_SUCCESS ? UInt64(info.phys_footprint) : 0
        #else
        return 0
        #endif
    }

    private final class Heartbeat: @unchecked Sendable {
        /// Two independent OS threads hop onto the main queue; the smaller of their
        /// maxima is reported. If the main thread is really blocked, both see it; if
        /// one thread was merely descheduled by a busy machine, the other still saw
        /// a free main thread and the noise drops out.
        private static let lanes = 2
        private let lock = NSLock()
        private var running = true
        private var maxStallMs = [Double](repeating: 0, count: Heartbeat.lanes)
        private var idleStallMs = [Double](repeating: 0, count: Heartbeat.lanes)
        private var maxMemory: UInt64 = 0
        private let done = DispatchSemaphore(value: 0)
        private var threads: [Thread] = []
        private let clock = ContinuousClock()

        init() { maxMemory = Nano7ScaleMetrics.footprintBytes() }

        func start() {
            for lane in 0..<Self.lanes {
                let thread = Thread { [weak self] in
                    guard let self else { return }
                    while true {
                        self.lock.lock()
                        let alive = self.running
                        self.lock.unlock()
                        if !alive { break }
                        let start = self.clock.now
                        DispatchQueue.main.sync {}
                        let elapsed = start.duration(to: self.clock.now)
                        let ms = Double(elapsed.components.seconds) * 1000
                            + Double(elapsed.components.attoseconds) / 1e15
                        let mem = Nano7ScaleMetrics.footprintBytes()
                        self.lock.lock()
                        if ms > self.maxStallMs[lane] { self.maxStallMs[lane] = ms }
                        if mem > self.maxMemory { self.maxMemory = mem }
                        self.lock.unlock()
                        usleep(1_500)
                    }
                    self.done.signal()
                }
                thread.name = "Nano7ScaleHeartbeat\(lane)"
                thread.qualityOfService = .userInteractive
                threads.append(thread)
                thread.start()
            }
        }

        /// The idle calibration ends and the operation starts: keep the idle maxima
        /// separately and reset the operation maxima.
        func beginOperation() {
            lock.lock()
            idleStallMs = maxStallMs
            maxStallMs = [Double](repeating: 0, count: Self.lanes)
            lock.unlock()
        }

        func stop() -> (stallMs: Double, idleMs: Double, peakMemory: UInt64) {
            lock.lock()
            running = false
            lock.unlock()
            for _ in 0..<Self.lanes { _ = done.wait(timeout: .now() + .milliseconds(500)) }
            lock.lock()
            defer { lock.unlock() }
            return (maxStallMs.min() ?? 0, idleStallMs.min() ?? 0, maxMemory)
        }
    }

    private static func run<T: Sendable>(_ name: String, note: String, background: Bool,
                                         _ operation: @Sendable () async -> T) async -> (value: T, sample: Nano7ScaleSample) {
        let startMemory = footprintBytes()
        let hb = Heartbeat()
        hb.start()
        // Idle calibration: let the heartbeat hop on the free main thread for 80 ms to
        // measure machine load noise, then start measuring the operation itself.
        try? await Task.sleep(for: .milliseconds(80))
        hb.beginOperation()
        let clock = ContinuousClock()
        let opStart = clock.now
        _ = background
        let value = await operation()
        let opElapsed = opStart.duration(to: clock.now)
        let opMs = Double(opElapsed.components.seconds) * 1000 + Double(opElapsed.components.attoseconds) / 1e15
        // Give the heartbeat a chance to record the last hop.
        try? await Task.sleep(for: .milliseconds(8))
        let (stall, idle, peak) = hb.stop()
        let sample = Nano7ScaleSample(name: name, durationMs: opMs, mainThreadStallMs: stall,
                                      peakMemoryBytes: max(peak, footprintBytes()), startMemoryBytes: startMemory,
                                      note: note, idleStallMs: idle)
        return (value, sample)
    }

    /// Runs a synchronous main-actor operation (the app's old "build it on the main
    /// thread" path) and measures its stall.
    @MainActor
    public static func measure<T: Sendable>(_ name: String, note: String = "", _ operation: @MainActor () -> T) async -> (value: T, sample: Nano7ScaleSample) {
        await run(name, note: note, background: false) { await operation() }
    }

    /// Runs a main-actor async operation and measures its longest block.
    @MainActor
    public static func measureAsync<T: Sendable>(_ name: String, note: String = "", _ operation: @MainActor () async -> T) async -> (value: T, sample: Nano7ScaleSample) {
        await run(name, note: note, background: false, operation)
    }

    /// Runs an off-main background operation; the main thread should stay free, so
    /// `mainThreadStallMs` is what the UI would feel.
    public static func measureBackground<T: Sendable>(_ name: String, note: String = "",
                                                      _ operation: @Sendable () async -> T) async -> (value: T, sample: Nano7ScaleSample) {
        await run(name, note: note, background: true, operation)
    }

    /// Where benchmark JSON files go. `NANO7_BENCH_DIR` overrides; otherwise
    /// `<worktree>/run/ticket-h` derived from this file's path.
    public static func defaultBenchDirectory() -> URL {
        if let env = ProcessInfo.processInfo.environment["NANO7_BENCH_DIR"], !env.isEmpty {
            return URL(fileURLWithPath: env)
        }
        // .../watch/NanoOnWatch/Packages/NanoOnWatchCore/Sources/NanoOnWatchCore/Nano7ScaleMetrics.swift
        let source = URL(fileURLWithPath: #filePath)
        let worktree = source.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return worktree.appendingPathComponent("run/ticket-h", isDirectory: true)
    }
}
#endif
