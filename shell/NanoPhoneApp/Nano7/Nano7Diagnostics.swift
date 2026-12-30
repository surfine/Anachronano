import Foundation
import NanoOnWatchCore

/// Lightweight main-run-loop wake sampler for the 3D nano body's idle cost. The old
/// Debug-only `wakes` counter in Nano7Body3D.swift only ran with `-nano7BodyDebug`;
/// this sampler runs in Release too: every 10 minutes it counts run-loop wake-ups for
/// 10 seconds and writes the rate to the local Diagnostics folder as JSON, where it
/// is kept for 30 days in Documents/Diagnostics (read it from the Files app or Finder).
///
/// The body is left untouched; this only observes the same main run loop with a
/// transient CFRunLoopObserver while a sample is running.
@MainActor
final class Nano7WakeSampler {
    static let shared = Nano7WakeSampler()

    /// Minutes between sample starts.
    static let interval: TimeInterval = 600
    /// Length of one wake-up count.
    static let duration: TimeInterval = 10
    /// First sample starts this soon after the app becomes active (so a device test
    /// gets a reading without waiting ten minutes; later samples are 10 minutes apart).
    static let firstDelay: TimeInterval = 5

    private var timer: Timer?
    private var observer: CFRunLoopObserver?
    private var finishTask: Task<Void, Never>?
    private var wakes = 0
    private var startedAt: Date?
    private var active = false
    private var token = UUID()

    private init() {}

    func setActive(_ active: Bool) {
        guard self.active != active else { return }
        self.active = active
        if active {
            schedule(after: Self.firstDelay)
        } else {
            stop()
        }
    }

    private func schedule(after delay: TimeInterval) {
        timer?.invalidate()
        let t = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.beginSample() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func beginSample() {
        timer = nil
        guard active, observer == nil else { return }
        wakes = 0
        startedAt = Date()
        let sampleToken = UUID()
        token = sampleToken
        let obs = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue, true, 0) {
            [weak self] _, _ in
            MainActor.assumeIsolated { self?.wakes += 1 }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), obs, .commonModes)
        observer = obs
        finishTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.duration))
            guard !Task.isCancelled, let self, self.token == sampleToken else { return }
            self.finishSample()
        }
    }

    private func finishSample() {
        finishTask = nil
        if let observer {
            CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes)
        }
        observer = nil
        guard active, let startedAt else { return }
        let record = WakeSampleRecord(startedAt: startedAt.timeIntervalSince1970,
                                      durationSeconds: Self.duration, wakes: wakes)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(record) {
            MetricKitRecorder.shared.append(kind: .wake, data: data)
        }
        self.startedAt = nil
        schedule(after: Self.interval - Self.duration)
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
        finishTask?.cancel()
        finishTask = nil
        if let observer {
            CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes)
        }
        observer = nil
        startedAt = nil
        wakes = 0
        token = UUID()
    }
}
