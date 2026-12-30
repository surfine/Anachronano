import Foundation

/// Layout values that the reflowed screens compute from the canvas height. Every value
/// equals the original 240x240 layout when the canvas is 240 high, so the 1:1 mode and
/// the firmware comparisons keep the exact original positions.
public extension NanoCanvasGeometry {
    /// Distance from the top and bottom canvas edges inside which the mask cuts more than
    /// `horizontalPadding - 2` canvas units from either side. Content whose text starts
    /// `horizontalPadding` in from the edge stays fully visible outside these bands.
    /// Zero on a canvas with no corner cut (1:1 mode, bare canvas).
    func edgeClearance(horizontalPadding: Double) -> (top: Double, bottom: Double) {
        let limit = max(0, horizontalPadding - 2)
        func fits(_ y: Double) -> Bool {
            let i = safeInsets(canvasY0: y, canvasY1: y + 1)
            return max(i.left, i.right) <= limit
        }
        var top = 0.0
        while top < canvasHeight / 2, !fits(top) { top += 1 }
        var bottom = 0.0
        while bottom < canvasHeight / 2, !fits(canvasHeight - bottom - 1) { bottom += 1 }
        return (top, bottom)
    }
}

public extension NanoCanvasGeometry {
    /// The status bar row is 22 high. In fill mode the top edge sits in the corner curve,
    /// so the row moves down until its centre lines up with the measured system time
    /// (the line native watchOS apps put their title on); the bar's background still
    /// reaches the top edge. Zero at 1:1 and on a bare canvas.
    var statusBarTopOffset: Double {
        guard mode == .fill, let time = systemTimeRect() else { return 0 }
        return max(0, (Double(time.midY) - 11).rounded())
    }
}

/// `SpringBoard` home screen: status bar, a page of four icons, page dots.
public struct NanoHomeLayout: Equatable, Sendable {
    public static let dotsHeight: Double = 16
    /// Height of the page area and top padding of the icon grid on the original screen.
    public static let originalPageHeight: Double = 202
    public static let originalGridTop: Double = 8

    public let canvasHeight: Double
    /// Status bar height including its fill-mode offset (`statusBarTopOffset`).
    public let statusBarHeight: Double

    public init(canvasHeight: Double, statusBarOffset: Double = 0) {
        self.canvasHeight = canvasHeight
        self.statusBarHeight = 22 + statusBarOffset
    }

    public init(canvas: NanoCanvasGeometry) {
        self.init(canvasHeight: canvas.canvasHeight, statusBarOffset: canvas.statusBarTopOffset)
    }

    /// Height of the paged icon area between the status bar and the page dots.
    public var pageHeight: Double { canvasHeight - statusBarHeight - Self.dotsHeight }
    /// The extra page height is split above and below the grid, so the grid stays
    /// centred and sits exactly where the original puts it at 240.
    public var gridTop: Double { Self.originalGridTop + (pageHeight - Self.originalPageHeight) / 2 }
}

/// Now Playing (`TNowPlayingCntlr`): art, title header, a control pager, page dots.
public struct NanoNowPlayingLayout: Equatable, Sendable {
    public static let headerHeight: Double = 34
    public static let dotsHeight: Double = 14

    public let canvasHeight: Double
    public let statusBarHeight: Double

    public init(canvasHeight: Double, statusBarOffset: Double = 0) {
        self.canvasHeight = canvasHeight
        self.statusBarHeight = 22 + statusBarOffset
    }

    public init(canvas: NanoCanvasGeometry) {
        self.init(canvasHeight: canvas.canvasHeight, statusBarOffset: canvas.statusBarTopOffset)
    }

    /// The control pager takes all the extra height; its transport block stays at the
    /// bottom of page 0, so only the art between header and controls grows.
    public var pagerHeight: Double {
        canvasHeight - statusBarHeight - Self.headerHeight - Self.dotsHeight
    }
}

public extension NanoCanvasGeometry {
    /// How far a block of controls anchored to the bottom edge is lifted so the corners
    /// do not cut it. `contentInset` is how far the block's outermost control sits from
    /// the left and right canvas edges. Zero at 1:1 and on a bare canvas.
    func bottomControlInset(contentInset: Double) -> Double {
        edgeClearance(horizontalPadding: contentInset).bottom
    }

    /// How far a fixed 240x240 drawing (the radio dial, the VU meter) moves down so it
    /// stays centred between the status bar, which moved down by `statusBarTopOffset`,
    /// and a bottom control block, which moved down with the canvas edge less
    /// `bottomInset`. Zero at height 240.
    func centredArtOffset(bottomInset: Double = 0) -> Double {
        (statusBarTopOffset + canvasHeight - Self.canvasWidth - bottomInset) / 2
    }
}

/// Radio tuner (`TRadioNowPlayingCntlr`): status bar and frequency row at the top, the
/// dial drawing, the transport bar at the bottom.
public struct NanoRadioLayout: Equatable, Sendable {
    /// Height of the transport bar's row of buttons on the original screen.
    public static let barContentHeight: Double = 34
    /// The buttons are centred and at most 180 wide, so they start 30 in from the edge.
    public static let barContentInset: Double = 30

    /// Space under the buttons that only the bar's background fills.
    public let barBottomInset: Double
    /// Added to every y of the dial drawing.
    public let dialOffset: Double

    public init(canvas: NanoCanvasGeometry) {
        barBottomInset = canvas.bottomControlInset(contentInset: Self.barContentInset)
        dialOffset = canvas.centredArtOffset(bottomInset: barBottomInset)
    }

    public var barHeight: Double { Self.barContentHeight + barBottomInset }
}

/// Passcode entry (`TUnlockScreenCntlr`): a title strip over a 3x4 keypad.
public struct NanoPasscodeLayout: Equatable, Sendable {
    public static let headerHeight: Double = 48
    public static let rows: Double = 4

    public let canvasHeight: Double
    /// Empty strip above the title. In fill mode the title starts under the line watchOS
    /// draws its time on, so a long prompt never runs into the time.
    public let topInset: Double

    public init(canvas: NanoCanvasGeometry) {
        canvasHeight = canvas.canvasHeight
        if canvas.mode == .fill, canvas.mask != nil, let time = canvas.systemTimeRect() {
            topInset = Double(time.maxY).rounded()
        } else {
            topInset = 0
        }
    }

    /// The keypad takes the rest of the height: 48 per row at height 240.
    public var keyHeight: Double { (canvasHeight - topInset - Self.headerHeight) / Self.rows }
}
