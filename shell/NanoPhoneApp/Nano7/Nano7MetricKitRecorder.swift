import Foundation
import NanoOnWatchCore
import MetricKit

/// Keeps MetricKit's daily metric payloads and diagnostic reports (CPU time, energy
/// metrics, hangs, crashes) as JSON files in Documents/Diagnostics, pruning anything
/// older than 30 days. Local only: it writes files and never makes a network request.
/// The files are read from the Files app or Finder; there is no nano screen for them.
/// iPhone only: the watchOS SDK has no MetricKit framework.
/// Nonisolated: MetricKit delivers payloads on its own background queue (a main-actor
/// method there trapped on device, 2026-12-19); writes are serialized on `queue`.
nonisolated final class MetricKitRecorder: NSObject, @unchecked Sendable {
    static let shared = MetricKitRecorder()

    let store: DiagnosticRecordStore
    private let queue = DispatchQueue(label: "me.aaronlau.Anachronano.diagnostics")
    private var started = false

    private override init() {
        store = DiagnosticRecordStore(directory: DiagnosticRecordStore.defaultDirectory)
        super.init()
    }

    /// Call once at launch. Subscribes to MetricKit where available and prunes old
    /// records on every launch.
    func start() {
        guard !started else { return }
        started = true
        queue.async { [self] in
            try? FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
            _ = store.prune()
        }
        MXMetricManager.shared.add(self)
    }

    /// Serializes writes from MetricKit's callback queue and the main-thread wake
    /// sampler, then prunes the 30-day window.
    nonisolated func append(kind: DiagnosticRecordKind, data: Data, date: Date = Date()) {
        queue.sync {
            do {
                try store.write(kind: kind, data: data, date: date)
            } catch {
                // Local diagnostics are best effort; failing to write must never affect the app.
            }
            _ = store.prune(now: date)
        }
    }

}

// `nonisolated` on the extension's methods too: with the target's default MainActor
// isolation an extension is main-actor isolated even when the class is not, and the
// @objc thunk then traps on MetricKit's queue (device crash loop, 2026-12-19 09:30).
extension MetricKitRecorder: MXMetricManagerSubscriber {
    /// MetricKit calls this on a background queue, at least once a day when the app
    /// is running. Each payload's own JSON is stored unchanged.
    nonisolated func didReceive(_ payloads: [MXMetricPayload]) {
        for payload in payloads {
            append(kind: .metric, data: payload.jsonRepresentation())
        }
    }

    nonisolated func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads {
            append(kind: .diagnostic, data: payload.jsonRepresentation())
        }
    }
}
