import Foundation
public enum ClioGesture {
    public enum Axis: Sendable { case horizontal, vertical }

    /// A swipe that starts this close to the left edge always goes back.
    public static let edge: Double = 32

    public static func axis(dx: Double, dy: Double, locked: Axis? = nil) -> Axis? {
        if let locked { return locked }
        guard dx * dx + dy * dy >= 100 else { return nil }
        return abs(dx) > abs(dy) ? .horizontal : .vertical
    }

    public static func project(x: Double, v: Double) -> Double { x + 0.499 * v }

    public static func returns(x: Double, v: Double, width: Double) -> Bool {
        project(x: x, v: v) > width / 2
    }

    public static func collapses(y: Double, v: Double, height: Double) -> Bool {
        project(x: y, v: v) > height * 0.3
    }

    public static func rubberBand(_ d: Double) -> Double {
        (d < 0 ? -1 : 1) * pow(abs(d), 0.7)
    }

    public static func initialVelocity(v: Double, remaining: Double) -> Double {
        guard remaining != 0 else { return 0 }
        return min(30, max(-30, v / remaining))
    }
}
