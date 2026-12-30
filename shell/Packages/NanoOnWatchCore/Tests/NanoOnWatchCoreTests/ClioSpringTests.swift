import Testing
import NanoOnWatchCore

struct ClioSpringTests {
    @Test(arguments: [0.5, 0.86, 1.0, 1.4])
    func startsWhereAndHowFastItWasAsked(damping: Double) {
        let p = ClioSpringPath(from: 200, to: 0, velocity: -900, start: 10,
                               spring: ClioSpring(response: 0.38, damping: damping))
        #expect(abs(p.value(at: 10) - 200) < 1e-9)
        #expect(abs(p.velocity(at: 10) + 900) < 1e-6)
    }

    @Test(arguments: [0.86, 1.0, 1.4])
    func velocityIsTheDerivativeOfPosition(damping: Double) {
        let p = ClioSpringPath(from: -120, to: 300, velocity: 2400, start: 0,
                               spring: ClioSpring(response: 0.3, damping: damping))
        for t in stride(from: 0.05, through: 0.6, by: 0.05) {
            let h = 1e-5
            let numeric = (p.value(at: t + h) - p.value(at: t - h)) / (2 * h)
            #expect(abs(numeric - p.velocity(at: t)) < 0.05)
        }
    }

    @Test func criticalDampingNeverOvershoots() {
        let p = ClioSpringPath(from: 0, to: 400, start: 0, spring: .smooth)
        for t in stride(from: 0.0, through: 2, by: 1.0 / 120) {
            #expect(p.value(at: t) <= 400.0001)
        }
    }

    @Test func settlesNearTheTarget() {
        let p = ClioSpringPath(from: 0, to: 400, velocity: 1500, start: 3, spring: .thrown)
        let end = p.settleTime()
        #expect(end > 3 && end < 4.5)
        #expect(abs(p.value(at: end) - 400) < 0.5)
        #expect(p.isSettled(at: end))
        #expect(!p.isSettled(at: 3.05))
    }

    @Test func retargetKeepsPositionAndVelocity() {
        let p = ClioSpringPath(from: 0, to: 400, velocity: 0, start: 0)
        let now = 0.12
        let q = p.retarget(-50, at: now)
        #expect(abs(q.value(at: now) - p.value(at: now)) < 1e-9)
        #expect(abs(q.velocity(at: now) - p.velocity(at: now)) < 1e-6)
        let r = p.retarget(0, at: now, velocity: -700)
        #expect(abs(r.velocity(at: now) + 700) < 1e-6)
    }

    @Test func boundedRubberBand() {
        #expect(ClioGesture.rubberBand(0, limit: 400) == 0)
        #expect(ClioGesture.rubberBand(10, limit: 400) > 5)
        #expect(ClioGesture.rubberBand(100_000, limit: 400) < 400)
        #expect(ClioGesture.rubberBand(-80, limit: 400) == -ClioGesture.rubberBand(80, limit: 400))
        let a = ClioGesture.rubberBand(100, limit: 400), b = ClioGesture.rubberBand(200, limit: 400)
        #expect(b > a && b - a < a)
    }
}
