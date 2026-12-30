import Foundation

/// A damped spring in closed form, so a moving value can be read at any
/// instant: where it is and how fast it goes. That is what lets a finger grab
/// something mid-flight and carry on from exactly where it is on screen, and
/// what lets a release hand the finger's speed to the spring with no seam.
///
/// `response` is the period of the undamped spring in seconds (Apple's
/// "response"); `damping` is the damping ratio, 1 for no overshoot.
public struct ClioSpring: Sendable, Equatable {
    public var response: Double
    public var damping: Double

    public init(response: Double, damping: Double = 1) {
        self.response = max(0.01, response)
        self.damping = max(0.05, damping)
    }

    /// Settles without overshoot. For anything that was not thrown.
    public static let smooth = ClioSpring(response: 0.38, damping: 1)
    /// A little give, for things the finger threw.
    public static let thrown = ClioSpring(response: 0.38, damping: 0.86)
    /// Quick and firm, for small things that answer a tap.
    public static let snappy = ClioSpring(response: 0.26, damping: 1)

    var omega: Double { 2 * .pi / response }

    /// Offset from the target and its velocity, `t` seconds after starting
    /// at offset `x0` with velocity `v0`.
    public func state(x0: Double, v0: Double, t: Double) -> (x: Double, v: Double) {
        let t = max(0, t), w = omega, z = damping
        if z < 1 {
            let wd = w * (1 - z * z).squareRoot()
            let a = x0, b = (v0 + z * w * x0) / wd
            let e = exp(-z * w * t), c = cos(wd * t), s = sin(wd * t)
            let x = e * (a * c + b * s)
            let v = e * ((b * wd - z * w * a) * c - (a * wd + z * w * b) * s)
            return (x, v)
        }
        if z == 1 {
            let b = v0 + w * x0
            let e = exp(-w * t)
            return (e * (x0 + b * t), e * (b - w * (x0 + b * t)))
        }
        let r = w * (z * z - 1).squareRoot()
        let r1 = -z * w + r, r2 = -z * w - r
        let c2 = (v0 - r1 * x0) / (r2 - r1), c1 = x0 - c2
        let e1 = exp(r1 * t), e2 = exp(r2 * t)
        return (c1 * e1 + c2 * e2, c1 * r1 * e1 + c2 * r2 * e2)
    }
}

/// One value on its way to a target, started at a known time. Retargeting
/// starts a new path from the old one's position and velocity at that moment,
/// so the motion never jumps and never brakes to a stop.
public struct ClioSpringPath: Sendable, Equatable {
    public var from: Double
    public var to: Double
    public var velocity: Double
    public var start: Double
    public var spring: ClioSpring

    public init(from: Double, to: Double, velocity: Double = 0, start: Double, spring: ClioSpring = .smooth) {
        self.from = from
        self.to = to
        self.velocity = velocity
        self.start = start
        self.spring = spring
    }

    /// Resting at `value`.
    public static func at(_ value: Double, time: Double = 0) -> ClioSpringPath {
        ClioSpringPath(from: value, to: value, start: time)
    }

    public func value(at time: Double) -> Double {
        to + spring.state(x0: from - to, v0: velocity, t: time - start).x
    }

    public func velocity(at time: Double) -> Double {
        spring.state(x0: from - to, v0: velocity, t: time - start).v
    }

    /// Closer than half a point and slower than a point a second: done.
    public func isSettled(at time: Double) -> Bool {
        let s = spring.state(x0: from - to, v0: velocity, t: time - start)
        return abs(s.x) < 0.5 && abs(s.v) < 1
    }

    /// A new target from wherever this path is now, keeping its velocity
    /// unless one is given (the finger's, on release).
    public func retarget(_ target: Double, at time: Double, velocity: Double? = nil,
                         spring: ClioSpring? = nil) -> ClioSpringPath {
        ClioSpringPath(from: value(at: time), to: target, velocity: velocity ?? self.velocity(at: time),
                       start: time, spring: spring ?? self.spring)
    }

    /// When the value will be settled, searched in 1/120 s steps; at most 4 s.
    public func settleTime() -> Double {
        var t = 0.0
        while t < 4 {
            if isSettled(at: start + t) { return start + t }
            t += 1.0 / 120
        }
        return start + 4
    }
}

extension ClioGesture {
    /// Apple's rubber band: free at first, then ever stiffer, never past
    /// `limit`. `d` is how far past the edge the finger has gone.
    public static func rubberBand(_ d: Double, limit: Double) -> Double {
        guard limit > 0 else { return 0 }
        let c = 0.55
        let r = (1 - 1 / (abs(d) * c / limit + 1)) * limit
        return d < 0 ? -r : r
    }

    /// Where a flick at `v` points per second would come to rest, at the
    /// system's normal scroll deceleration.
    public static func projectedRest(x: Double, v: Double) -> Double { project(x: x, v: v) }
}
