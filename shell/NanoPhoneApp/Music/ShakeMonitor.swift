import CoreMotion
import NanoOnWatchCore

/// Tells when the iPhone or the watch is shaken. The accelerometer runs at 30 Hz between
/// `start` and `stop`, and needs no permission.
@MainActor
final class ShakeMonitor {
    private let motion = CMMotionManager()
    private var detector = PlayerShakeDetector()

    func start(_ onShake: @escaping @MainActor () -> Void) {
        guard motion.isAccelerometerAvailable, !motion.isAccelerometerActive else { return }
        detector = PlayerShakeDetector()
        motion.accelerometerUpdateInterval = 1.0 / 30
        motion.startAccelerometerUpdates(to: .main) { [weak self] data, _ in
            guard let self, let a = data?.acceleration, let t = data?.timestamp else { return }
            MainActor.assumeIsolated {
                if self.detector.add(x: a.x, y: a.y, z: a.z, at: t) { onShake() }
            }
        }
    }

    func stop() {
        if motion.isAccelerometerActive { motion.stopAccelerometerUpdates() }
    }
}
