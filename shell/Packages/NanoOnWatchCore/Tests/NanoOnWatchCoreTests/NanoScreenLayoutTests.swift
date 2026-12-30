import CoreGraphics
import Testing
@testable import NanoOnWatchCore

@Suite("Reflowed screen layouts")
struct NanoScreenLayoutTests {
    static let s41 = CGSize(width: 176, height: 215)
    static let s46 = CGSize(width: 208, height: 248)

    @Test("At height 240 the layouts are the original ones")
    func originalAt240() {
        let home = NanoHomeLayout(canvasHeight: 240)
        #expect(home.pageHeight == 202)
        #expect(home.gridTop == 8)
        #expect(NanoNowPlayingLayout(canvasHeight: 240).pagerHeight == 170)
    }

    @Test("1:1 mode and a bare canvas need no corner clearance")
    func noClearanceWithoutCorners() {
        for size in [Self.s41, Self.s46] {
            let g = NanoCanvasGeometry(screenSize: size, mode: .square)
            let c = g.edgeClearance(horizontalPadding: 12)
            #expect(c.top == 0 && c.bottom == 0)
        }
        let bare = NanoCanvasGeometry(canvasHeight: 240).edgeClearance(horizontalPadding: 12)
        #expect(bare.top == 0 && bare.bottom == 0)
    }

    @Test("Fill mode: list text outside the clearance is not cut by the corners")
    func listClearance() {
        for size in [Self.s41, Self.s46] {
            let g = NanoCanvasGeometry(screenSize: size, mode: .fill)
            let c = g.edgeClearance(horizontalPadding: 12)
            #expect(c.bottom > 0 && c.bottom < 40)
            let y = g.canvasHeight - c.bottom - 1
            let i = g.safeInsets(canvasY0: y, canvasY1: y + 1)
            #expect(max(i.left, i.right) <= 10)
            let below = g.safeInsets(canvasY0: y + 1, canvasY1: y + 2)
            #expect(max(below.left, below.right) > 10)
        }
    }

    @Test("Fill mode: the status bar row lines up with the system time; none at 1:1")
    func statusBarOffset() {
        for size in [Self.s41, Self.s46] {
            let fill = NanoCanvasGeometry(screenSize: size, mode: .fill)
            let time = fill.systemTimeRect()!
            #expect(abs(fill.statusBarTopOffset + 11 - Double(time.midY)) <= 0.5)
            // The row's text band is far enough down that the corners leave room for it.
            let o = fill.statusBarTopOffset
            let i = fill.safeInsets(canvasY0: o + 4, canvasY1: o + 18)
            #expect(max(i.left, i.right) < 20)
            #expect(NanoCanvasGeometry(screenSize: size, mode: .square).statusBarTopOffset == 0)
        }
        #expect(NanoCanvasGeometry(canvasHeight: 240).statusBarTopOffset == 0)
    }

    /// The icon cells of the 2x2 home grid (104-wide columns from x 11, 72-pt icons with
    /// an 11-pt label under them) must sit inside the visible part of the mask.
    @Test("Fill mode: home icons and labels stay inside the mask")
    func homeIconsVisible() {
        for size in [Self.s41, Self.s46] {
            let g = NanoCanvasGeometry(screenSize: size, mode: .fill)
            let home = NanoHomeLayout(canvas: g)
            let rowHeight = 72.0 + 3 + 14
            for row in 0..<2 {
                let y0 = home.statusBarHeight + home.gridTop + Double(row) * (rowHeight + 8)
                let y1 = y0 + rowHeight
                #expect(y1 <= g.canvasHeight - NanoHomeLayout.dotsHeight)
                let span = g.safeSpan(canvasY0: y0, canvasY1: y1)
                // Icons start 16 in from the column edge at x 11; labels may use the column.
                #expect(span.lowerBound <= 11 && span.upperBound >= 229)
            }
        }
    }
    // MARK: - Second batch (settings, radio, fitness, photos, voice memos, passcode)

    @Test("At height 240 the second-batch layouts are the original ones")
    func secondBatchOriginalAt240() {
        var canvases = [NanoCanvasGeometry(canvasHeight: 240)]
        for size in [Self.s41, Self.s46] {
            canvases.append(NanoCanvasGeometry(screenSize: size, mode: .square))
        }
        for g in canvases {
            #expect(g.centredArtOffset() == 0)
            for inset in [8.0, 10, 12, 30, 48, 80] {
                #expect(g.bottomControlInset(contentInset: inset) == 0)
            }
            let radio = NanoRadioLayout(canvas: g)
            #expect(radio.dialOffset == 0)
            #expect(radio.barHeight == 34)
            let passcode = NanoPasscodeLayout(canvas: g)
            #expect(passcode.topInset == 0)
            #expect(passcode.keyHeight == 48)
        }
    }

    @Test("Fill mode: the radio dial stays between the top controls and the bar; the bar's buttons clear the corners")
    func radioInFill() {
        for size in [Self.s41, Self.s46] {
            let g = NanoCanvasGeometry(screenSize: size, mode: .fill)
            let radio = NanoRadioLayout(canvas: g)
            // The dial drawing spans y 87...192 on the original screen. Above it: status
            // bar, frequency row and RDS capsule (to 72 + the status bar offset).
            #expect(87 + radio.dialOffset >= 72 + g.statusBarTopOffset)
            #expect(192 + radio.dialOffset <= g.canvasHeight - radio.barHeight)
            let y1 = g.canvasHeight - radio.barBottomInset
            let span = g.safeSpan(canvasY0: y1 - NanoRadioLayout.barContentHeight, canvasY1: y1)
            #expect(span.lowerBound <= 30 && span.upperBound >= 210)
            // The dial's scale runs from x 20 to 220, its card from 12 to 228.
            let dial = g.safeSpan(canvasY0: 87 + radio.dialOffset, canvasY1: 192 + radio.dialOffset)
            #expect(dial.lowerBound <= 12 && dial.upperBound >= 228)
        }
    }

    @Test("Fill mode: passcode title sits under the system time and every key is inside the mask")
    func passcodeInFill() {
        for size in [Self.s41, Self.s46] {
            let g = NanoCanvasGeometry(screenSize: size, mode: .fill)
            let p = NanoPasscodeLayout(canvas: g)
            #expect(p.topInset >= Double(g.systemTimeRect()!.maxY) - 0.5)
            #expect(p.keyHeight >= 48 && p.keyHeight < 56)
            #expect(p.topInset + 48 + 4 * p.keyHeight == g.canvasHeight)
            // Title (at most 200 wide, centred) and the four slots.
            let header = g.safeSpan(canvasY0: p.topInset, canvasY1: p.topInset + 48)
            #expect(header.lowerBound <= 20 && header.upperBound >= 220)
            // Each key's glyph is centred in its 80-wide cell: digits about 16 wide and
            // 26 high, the delete key 25x20.
            for row in 0..<4 {
                let mid = p.topInset + 48 + (Double(row) + 0.5) * p.keyHeight
                let span = g.safeSpan(canvasY0: mid - 13, canvasY1: mid + 13)
                #expect(span.lowerBound <= 27 && span.upperBound >= 213)
            }
        }
    }

    @Test("Fill mode: bottom-anchored controls are lifted clear of the corners")
    func bottomControls() {
        for size in [Self.s41, Self.s46] {
            let g = NanoCanvasGeometry(screenSize: size, mode: .fill)
            // Photo slideshow bar: 28 high, buttons from x 80 to 160.
            let photo = g.bottomControlInset(contentInset: 80)
            var span = g.safeSpan(canvasY0: g.canvasHeight - photo - 28, canvasY1: g.canvasHeight - photo)
            #expect(span.lowerBound <= 80 && span.upperBound >= 160)
            // Voice memo buttons: 36 high, 12 above the edge, from x 48 to 192.
            let voice = g.bottomControlInset(contentInset: 48)
            let y1 = g.canvasHeight - 12 - voice
            span = g.safeSpan(canvasY0: y1 - 36, canvasY1: y1)
            #expect(span.lowerBound <= 48 && span.upperBound >= 192)
            // The VU meter plate spans the full width from y 45 to 165 of its drawing.
            let dy = g.centredArtOffset()
            span = g.safeSpan(canvasY0: 45 + dy, canvasY1: 165 + dy)
            #expect(span.lowerBound <= 4 && span.upperBound >= 236)
        }
    }

    @Test("Fill mode: grids and small text keep their own clearance")
    func gridClearance() {
        for size in [Self.s41, Self.s46] {
            let g = NanoCanvasGeometry(screenSize: size, mode: .fill)
            var last = 0.0
            // Legal text 8 in, photo grid 8 in, picker grids 10 in, list rows 12 in.
            for padding in [12.0, 10, 8] {
                let c = g.edgeClearance(horizontalPadding: padding).bottom
                #expect(c >= last)
                last = c
                let y = g.canvasHeight - c - 1
                let i = g.safeInsets(canvasY0: y, canvasY1: y + 1)
                #expect(max(i.left, i.right) <= padding - 2)
            }
        }
    }
}
