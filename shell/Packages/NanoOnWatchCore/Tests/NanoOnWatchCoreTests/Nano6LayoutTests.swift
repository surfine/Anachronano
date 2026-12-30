import Foundation
import Testing
@testable import NanoOnWatchCore

@Suite("nano 6 layout")
struct Nano6LayoutTests {
    private let sizes = ScreenMaskTable.bundled.sizes.map { CGSize(width: $0.widthPt, height: $0.heightPt) }

    @Test("Every watch holds the whole original screen under the time band")
    func originalScreenFits() {
        #expect(!sizes.isEmpty)
        for size in sizes {
            let g = NanoCanvasGeometry(screenSize: size, mode: .fill)
            #expect(g.screenTop > 0)
            #expect(g.screenHeight >= Nano6Layout.side, "\(size)")
            if let time = g.systemTimeRect() { #expect(g.screenTop + 0.5 >= Double(time.maxY)) }
        }
    }

    @Test("At 1:1 nothing moves")
    func squareHasNoBand() {
        for size in sizes { #expect(NanoCanvasGeometry(screenSize: size, mode: .square).screenTop == 0) }
        #expect(NanoCanvasGeometry(canvasHeight: 240).screenTop == 0)
    }

    @Test("The title bar's text and battery stay clear of the corners")
    func titleBarIsClear() {
        for size in sizes {
            let g = NanoCanvasGeometry(screenSize: size, mode: .fill)
            #expect(g.cornerInset(y0: 0, y1: Nano6Layout.titleBar) <= Nano6Layout.textX, "\(size)")
        }
    }
}
