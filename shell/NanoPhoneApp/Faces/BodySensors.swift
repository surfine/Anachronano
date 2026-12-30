#if NANO_QEMU
import CoreMotion
import Foundation

/// Feeds the iPhone's accelerometer to the nano 7 firmware while it asks for
/// samples. The C bridge is in NanoQEMUBridge; this file only reads Core Motion
/// and pushes samples in g on iOS axes.
@MainActor
final class BodySensors {
    static let shared = BodySensors()

    private let motion = CMMotionManager()
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.name = "nano.accel"
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInteractive
        return q
    }()
    private var poll: Timer?
    private var runningRate: UInt32 = 0

    private init() {}

    /// Starts or stops with the machine: call from `BodyFirmware.reconcile()`.
    func reconcile() {
        let firmware = BodyFirmware.shared
        let face = FaceSwitch.shared.face
        let engine = NanoQEMUEngine.shared
        let want = firmware.runs(face) && face == .nano && !engine.isSix && engine.state == .running
        if want { startPolling() } else { stop() }
    }

    private func startPolling() {
        guard poll == nil else { applyRate(); return }
        applyRate()
        poll = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.applyRate() }
        }
    }

    private func applyRate() {
        let rate = nano_qemu_bridge_accel_rate()
        if rate == 0 {
            if motion.isAccelerometerActive { motion.stopAccelerometerUpdates() }
            runningRate = 0
            return
        }
        guard motion.isAccelerometerAvailable else { return }
        if runningRate != rate {
            runningRate = rate
            motion.accelerometerUpdateInterval = 1.0 / Double(rate)
        }
        guard !motion.isAccelerometerActive else { return }
        motion.startAccelerometerUpdates(to: queue, withHandler: Self.handler())
    }

    /// Core Motion calls this off the main thread.
    private nonisolated static func handler() -> CMAccelerometerHandler {
        { data, _ in
            guard let a = data?.acceleration else { return }
            nano_qemu_bridge_accel_push(a.x, a.y, a.z)
        }
    }

    private func stop() {
        poll?.invalidate()
        poll = nil
        if motion.isAccelerometerActive { motion.stopAccelerometerUpdates() }
        runningRate = 0
    }
}
#endif
