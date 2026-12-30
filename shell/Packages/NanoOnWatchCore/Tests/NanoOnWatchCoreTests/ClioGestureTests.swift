import Testing
import NanoOnWatchCore

struct ClioGestureTests {
    typealias G = ClioGesture
    @Test func projection() {
        #expect(abs(G.project(x: 100, v: 800) - 499.2) < 0.5)
    }
    @Test func returnBoundary() {
        #expect(!G.returns(x: 150, v: 100, width: 400))
        #expect(G.returns(x: 151, v: 100, width: 400))
        #expect(!G.returns(x: 200, v: 0, width: 400))
    }
    @Test func collapseBoundary() {
        #expect(!G.collapses(y: 190, v: 100, height: 800))
        #expect(G.collapses(y: 191, v: 100, height: 800))
    }
    @Test func resistance() {
        #expect(G.rubberBand(0) == 0)
        #expect(abs(G.rubberBand(100) - 25.1) < 0.1)
        #expect(G.rubberBand(-100) == -G.rubberBand(100))
    }
    @Test func directionLock() {
        #expect(G.axis(dx: 9, dy: 0) == nil)
        let axis = G.axis(dx: 12, dy: 3)
        #expect(axis == .horizontal)
        #expect(G.axis(dx: 3, dy: 12) == .vertical)
        #expect(G.axis(dx: 3, dy: 12, locked: axis) == .horizontal)
    }
    @Test func springVelocity() {
        #expect(G.initialVelocity(v: 100, remaining: -10) == -10)
        #expect(G.initialVelocity(v: 800, remaining: 1) == 30)
        #expect(G.initialVelocity(v: -800, remaining: 1) == -30)
        #expect(G.initialVelocity(v: 800, remaining: 0) == 0)
    }
}
