import CoreGraphics
import Foundation
import Testing
@testable import NanoOnWatchCore

@Suite("Canvas geometry and screen masks")
struct NanoCanvasGeometryTests {
    let s41 = CGSize(width: 176, height: 215)
    let s46 = CGSize(width: 208, height: 248)

    @Test("The bundled mask table has every measured case size")
    func bundledTable() throws {
        let table = ScreenMaskTable.bundled
        #expect(table.version == 1)
        let names = Set(table.sizes.map(\.name))
        #expect(names.isSuperset(of: ["40mm", "41mm", "42mm", "44mm", "45mm", "46mm", "49mm"]))
        let m41 = try #require(table.measured(for: s41))
        let m46 = try #require(table.measured(for: s46))
        #expect(m41.leftInsetPt.count == 215)
        #expect(m46.leftInsetPt.count == 248)
        // Values from the --mask=alpha captures (run/nano6re/mask/measure.txt).
        #expect(m41.inscribedSquare.sidePt == 169)
        #expect(m46.inscribedSquare.sidePt == 194)
        #expect(Array(m46.leftInsetPt.prefix(3)) == [65, 45, 39.5])
        #expect(m41.leftInsetPt[23] == 3.5)
        // The corners are symmetric and the middle rows are fully visible.
        #expect(m46.leftInsetPt == m46.rightInsetPt)
        #expect(m46.leftInsetPt[124] == 0)
        // Top and bottom corners match to within one pixel row of rounding.
        #expect(abs((m46.leftInsetPt.last ?? 0) - m46.leftInsetPt[0]) <= 0.5)
    }

    @Test("Fill mode: scale is width/240 and height follows the screen aspect")
    func fillScaleAndHeight() {
        let g46 = NanoCanvasGeometry(screenSize: s46, mode: .fill)
        #expect(abs(g46.scale - 208.0 / 240.0) < 1e-9)
        #expect(abs(g46.canvasHeight - 240.0 * 248.0 / 208.0) < 1e-9) // 286.15
        #expect(g46.origin == .zero)
        #expect(g46.maskIsMeasured)

        let g41 = NanoCanvasGeometry(screenSize: s41, mode: .fill)
        #expect(abs(g41.scale - 176.0 / 240.0) < 1e-9)
        #expect(abs(g41.canvasHeight - 240.0 * 215.0 / 176.0) < 1e-9) // 293.18
        // The canvas covers the whole screen exactly.
        let corner = g41.toScreen(CGPoint(x: 240, y: g41.canvasHeight))
        #expect(abs(corner.x - 176) < 1e-9 && abs(corner.y - 215) < 1e-9)
    }

    @Test("Square mode: 240x240 in the measured inscribed square, centred")
    func squareMode() {
        let g46 = NanoCanvasGeometry(screenSize: s46, mode: .square)
        #expect(g46.canvasHeight == 240)
        #expect(abs(g46.scale - 194.0 / 240.0) < 1e-9)
        #expect(abs(Double(g46.origin.x) - 7) < 1e-9)
        #expect(abs(Double(g46.origin.y) - 27) < 1e-9)
        let g41 = NanoCanvasGeometry(screenSize: s41, mode: .square)
        #expect(abs(g41.scale - 169.0 / 240.0) < 1e-9)
        #expect(abs(Double(g41.origin.x) - 3.5) < 1e-9)
        #expect(abs(Double(g41.origin.y) - 23) < 1e-9)
    }

    @Test("Touch points map to canvas units and back, in both modes")
    func coordinateRoundTrip() {
        for mode in NanoDisplayMode.allCases {
            for size in [s41, s46] {
                let g = NanoCanvasGeometry(screenSize: size, mode: mode)
                for p in [CGPoint(x: 0, y: 0), CGPoint(x: 120, y: 120), CGPoint(x: 239, y: g.canvasHeight - 1)] {
                    let back = g.toCanvas(g.toScreen(p))
                    #expect(abs(back.x - p.x) < 1e-9 && abs(back.y - p.y) < 1e-9)
                }
            }
        }
        // The centre of the 46 mm screen is the centre of the canvas in both modes.
        let fill = NanoCanvasGeometry(screenSize: s46, mode: .fill)
        let c = fill.toCanvas(CGPoint(x: 104, y: 124))
        #expect(abs(c.x - 120) < 1e-9 && abs(c.y - fill.canvasHeight / 2) < 1e-9)
        let square = NanoCanvasGeometry(screenSize: s46, mode: .square)
        let cs = square.toCanvas(CGPoint(x: 104, y: 124))
        #expect(abs(cs.x - 120) < 1e-9 && abs(cs.y - 120) < 1e-9)
        // A touch on the black border of square mode lands outside the canvas.
        let border = square.toCanvas(CGPoint(x: 2, y: 124))
        #expect(border.x < 0)
    }

    @Test("Safe insets come from the table and convert to canvas units")
    func safeInsetLookup() throws {
        let g = NanoCanvasGeometry(screenSize: s46, mode: .fill)
        let m = try #require(g.mask)
        // Canvas row 0 is screen row 0: 65 pt -> 75 canvas units.
        let top = g.safeInsets(canvasY0: 0, canvasY1: 1)
        #expect(abs(top.left - m.leftInsetPt[0] / g.scale) < 1e-9)
        #expect(abs(top.left - 75) < 1e-9)
        // A band takes the worst row: canvas 0..<24 covers screen rows 0...20.
        let band = g.safeInsets(canvasY0: 0, canvasY1: 24)
        #expect(abs(band.left - 75) < 1e-9)
        let lower = g.safeInsets(canvasY0: 12, canvasY1: 24) // screen rows 10.4..<20.8
        #expect(abs(lower.left - m.leftInsetPt[10] / g.scale) < 1e-9)
        // The middle of the canvas is fully visible.
        let mid = g.safeInsets(canvasY0: 130, canvasY1: 160)
        #expect(mid.left == 0 && mid.right == 0)
        #expect(g.safeSpan(canvasY0: 130, canvasY1: 160) == 0...240)
    }

    @Test("Square mode is fully visible: no row of the canvas needs an inset")
    func squareNeedsNoInset() {
        for size in [s41, s46] {
            let g = NanoCanvasGeometry(screenSize: size, mode: .square)
            for y in stride(from: 0.0, to: 240.0, by: 4.0) {
                let i = g.safeInsets(canvasY0: y, canvasY1: y + 4)
                #expect(i.left == 0 && i.right == 0, "row \(y) on \(size)")
            }
        }
    }

    @Test("An unmeasured size borrows the nearest mask, stretched, and says so")
    func unmeasuredFallback() throws {
        let odd = CGSize(width: 200, height: 240)
        let g = NanoCanvasGeometry(screenSize: odd, mode: .fill)
        #expect(!g.maskIsMeasured)
        let m = try #require(g.mask)
        #expect(m.leftInsetPt.count == 240)
        #expect(m.leftInsetPt[120] == 0)
        #expect(m.leftInsetPt[0] > 0)
    }

    @Test("A bare canvas height gives a scale-1 geometry with no insets")
    func bareCanvas() {
        let g = NanoCanvasGeometry(canvasHeight: 240)
        #expect(g.scale == 1 && g.canvasHeight == 240)
        #expect(g.safeInsets(canvasY0: 0, canvasY1: 240).left == 0)
    }

    @Test("Display mode persists and survives Reset Settings")
    @MainActor
    func displayModePersists() throws {
        let suite = "nano6.test.displayMode.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = NanoOSStore(defaults: defaults)
        #expect(store.settings.displayMode == .fill)
        store.settings.displayMode = .square
        let reloaded = NanoOSStore(defaults: defaults)
        #expect(reloaded.settings.displayMode == .square)
        reloaded.resetAllSettings()
        #expect(reloaded.settings.displayMode == .square)
        // A settings blob written before the key existed loads as fill.
        let old = try JSONDecoder().decode(NanoSettings.self, from: Data("{}".utf8))
        #expect(old.displayMode == .fill)
    }
}

@Suite("System time area")
struct SystemTimeAreaTests {
    @Test("Measured sizes load and convert to canvas units in both modes")
    func timeAreaInCanvas() throws {
        let table = SystemTimeArea.Table.bundled
        #expect(Set(table.sizes.map(\.name)).isSuperset(of: ["41mm", "46mm"]))
        let s46 = try #require(table.sizes.first { $0.name == "46mm" })
        // Release capture run/nano6re/timearea/46mm_Release.png: "6:19" at x160.5-191.5, y20-31.5 pt.
        #expect(s46.measuredGlyphRectPt.x == 160.5 && s46.measuredGlyphRectPt.y == 20)
        #expect(s46.reservedRectPt.width > s46.measuredGlyphRectPt.width)

        let fill = NanoCanvasGeometry(screenSize: CGSize(width: 208, height: 248), mode: .fill)
        let r = try #require(fill.systemTimeRect())
        // Fill: canvas = screen / (208/240).
        #expect(abs(r.maxX - 193.5 * 240 / 208) < 1e-6)
        #expect(abs(r.minY - 18 * 240 / 208) < 1e-6)

        let square = NanoCanvasGeometry(screenSize: CGSize(width: 208, height: 248), mode: .square)
        let rs = try #require(square.systemTimeRect())
        // Square: origin (7, 27), scale 194/240; the time sits partly above the canvas.
        #expect(abs(rs.minY - (18 - 27) * 240 / 194) < 1e-6)
        #expect(rs.minY < 0 && rs.maxY > 0)
    }

    @Test("An unmeasured size keeps the time's distance from the right edge")
    func unmeasuredTimeArea() throws {
        let g = NanoCanvasGeometry(screenSize: CGSize(width: 200, height: 240), mode: .fill)
        let r = try #require(g.systemTimeRect())
        #expect(r.maxX <= 240 && r.minX > 120)
    }
}
