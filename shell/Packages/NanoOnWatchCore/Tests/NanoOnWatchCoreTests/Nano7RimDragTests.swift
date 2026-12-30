import CoreGraphics
import Testing
@testable import NanoOnWatchCore

@Suite("Rim drag: swipe back or turn the body")
struct Nano7RimDragTests {
    let display = CGRect(x: 40, y: 100, width: 300, height: 400)

    @Test("Left strip, heading right, app open: swipe back")
    func swipeBack() {
        #expect(Nano7RimDrag.classify(start: CGPoint(x: 30, y: 300), translation: CGSize(width: 12, height: 2),
                                      display: display, canSwipeBack: true) == .swipeBack)
    }

    @Test("Everything else turns the body", arguments: [
        (CGPoint(x: 30, y: 300), CGSize(width: -12, height: 0), true),   // heading left
        (CGPoint(x: 30, y: 300), CGSize(width: 8, height: 10), true),    // diagonal
        (CGPoint(x: 30, y: 60), CGSize(width: 12, height: 0), true),     // above the screen
        (CGPoint(x: 360, y: 300), CGSize(width: 12, height: 0), true),   // right rim
        (CGPoint(x: 30, y: 300), CGSize(width: 12, height: 0), false),   // no app open / body turned
    ])
    func turn(start: CGPoint, t: CGSize, canSwipe: Bool) {
        #expect(Nano7RimDrag.classify(start: start, translation: t, display: display, canSwipeBack: canSwipe) == .turn)
    }
}
