import CoreGraphics
import Foundation

/// One case size from `ScreenMasks.json`, measured from
/// `xcrun simctl io <UDID> screenshot --mask=alpha` by Tools/screen-mask/measure_mask.py.
public struct ScreenMask: Codable, Equatable, Sendable {
    public struct InscribedSquare: Codable, Equatable, Sendable {
        public var sidePt: Double
        public var xPt: Double
        public var yPt: Double
    }

    public var name: String
    public var scale: Int
    public var widthPt: Double
    public var heightPt: Double
    /// Per point row: points from the left edge that are not fully visible.
    public var leftInsetPt: [Double]
    /// Per point row: points from the right edge that are not fully visible.
    public var rightInsetPt: [Double]
    public var inscribedSquare: InscribedSquare
    public var areaEquivalentCornerRadiusPt: Double

    /// Left and right insets (points) that hold for every point row in `y0..<y1`.
    public func insets(screenY0 y0: Double, screenY1 y1: Double) -> (left: Double, right: Double) {
        let rows = leftInsetPt.count
        guard rows > 0 else { return (0, 0) }
        let first = max(0, min(rows - 1, Int(floor(y0))))
        let last = max(first, min(rows - 1, Int(ceil(y1)) - 1))
        var left = 0.0, right = 0.0
        for row in first...last {
            left = max(left, leftInsetPt[row])
            right = max(right, rightInsetPt[row])
        }
        return (left, right)
    }

    /// The same mask stretched to another screen size; used only when the size was not measured.
    func scaled(to size: CGSize) -> ScreenMask {
        let sx = Double(size.width) / widthPt
        let sy = Double(size.height) / heightPt
        let rows = Int(ceil(Double(size.height)))
        func resample(_ source: [Double]) -> [Double] {
            (0..<rows).map { row in
                let from = Int(floor(Double(row) / sy))
                let to = Int(ceil(Double(row + 1) / sy))
                let slice = source[max(0, min(source.count - 1, from))...max(0, min(source.count - 1, to - 1))]
                return (slice.max() ?? 0) * sx
            }
        }
        let side = floor(inscribedSquare.sidePt * min(sx, sy))
        return ScreenMask(
            name: "\(name)-scaled",
            scale: scale,
            widthPt: Double(size.width),
            heightPt: Double(size.height),
            leftInsetPt: resample(leftInsetPt),
            rightInsetPt: resample(rightInsetPt),
            inscribedSquare: InscribedSquare(
                sidePt: side,
                xPt: (Double(size.width) - side) / 2,
                yPt: (Double(size.height) - side) / 2
            ),
            areaEquivalentCornerRadiusPt: areaEquivalentCornerRadiusPt * min(sx, sy)
        )
    }
}

public struct ScreenMaskTable: Codable, Equatable, Sendable {
    public var version: Int
    public var sizes: [ScreenMask]

    /// The table shipped in the package (`Resources/ScreenMasks.json`).
    public static let bundled: ScreenMaskTable = {
        guard let table = try? JSONDecoder().decode(ScreenMaskTable.self, from: ScreenMaskTables.screenMasks)
        else {
            return ScreenMaskTable(version: 0, sizes: [])
        }
        return table
    }()

    /// The measured mask for an exact screen size, if that size was measured.
    public func measured(for size: CGSize) -> ScreenMask? {
        sizes.first {
            abs($0.widthPt - Double(size.width)) < 0.5 && abs($0.heightPt - Double(size.height)) < 0.5
        }
    }

    /// The measured mask, or the nearest-aspect one stretched to this size.
    public func mask(for size: CGSize) -> (mask: ScreenMask, measured: Bool)? {
        if let exact = measured(for: size) { return (exact, true) }
        guard size.width > 0, size.height > 0 else { return nil }
        let aspect = Double(size.height / size.width)
        guard let nearest = sizes.min(by: {
            abs($0.heightPt / $0.widthPt - aspect) < abs($1.heightPt / $1.widthPt - aspect)
        }) else { return nil }
        return (nearest.scaled(to: size), false)
    }
}

/// Where the 240-unit nano canvas sits on a watch screen, and what part of it is visible.
///
/// The canvas is always 240 units wide and scaled once as a whole. In `.fill` it is as tall
/// as the screen's aspect (`240 * height / width`); in `.square` it is 240x240 inside the
/// largest fully visible square. Layout code reads `canvasHeight` and the per-row insets,
/// so one layout serves both modes.
public struct NanoCanvasGeometry: Equatable, Sendable {
    public static let canvasWidth: Double = 240

    public let screenSize: CGSize
    public let mode: NanoDisplayMode
    /// Screen points per canvas unit.
    public let scale: Double
    public let canvasHeight: Double
    /// Top-left of the canvas on the screen, in points.
    public let origin: CGPoint
    public let mask: ScreenMask?
    /// False when `mask` was stretched from another size instead of measured.
    public let maskIsMeasured: Bool

    public init(screenSize: CGSize, mode: NanoDisplayMode, masks: ScreenMaskTable = .bundled) {
        self.screenSize = screenSize
        self.mode = mode
        let found = masks.mask(for: screenSize)
        self.mask = found?.mask
        self.maskIsMeasured = found?.measured ?? false
        let w = Double(screenSize.width)
        let h = Double(screenSize.height)
        switch mode {
        case .fill:
            scale = w / Self.canvasWidth
            canvasHeight = Self.canvasWidth * h / w
            origin = .zero
        case .square:
            let side = found?.mask.inscribedSquare.sidePt ?? min(w, h)
            scale = side / Self.canvasWidth
            canvasHeight = Self.canvasWidth
            origin = CGPoint(x: (w - side) / 2, y: (h - side) / 2)
        }
    }

    /// A geometry with no screen around it: a plain 240 x `height` canvas at scale 1.
    /// Lets layout code and previews run at any canvas height.
    public init(canvasHeight height: Double) {
        screenSize = CGSize(width: Self.canvasWidth, height: height)
        mode = .fill
        scale = 1
        canvasHeight = height
        origin = .zero
        mask = nil
        maskIsMeasured = false
    }

    /// Screen point (touch location) to canvas units.
    public func toCanvas(_ p: CGPoint) -> CGPoint {
        CGPoint(
            x: (Double(p.x) - Double(origin.x)) / scale,
            y: (Double(p.y) - Double(origin.y)) / scale
        )
    }

    /// Canvas units to screen points.
    public func toScreen(_ p: CGPoint) -> CGPoint {
        CGPoint(
            x: Double(p.x) * scale + Double(origin.x),
            y: Double(p.y) * scale + Double(origin.y)
        )
    }

    /// Left and right insets in canvas units that keep a band of canvas rows `y0..<y1`
    /// fully visible. Text, icons and controls in that band must stay inside them;
    /// backgrounds may run to the canvas edge.
    public func safeInsets(canvasY0 y0: Double, canvasY1 y1: Double) -> (left: Double, right: Double) {
        guard let mask else { return (0, 0) }
        let sy0 = y0 * scale + Double(origin.y)
        let sy1 = y1 * scale + Double(origin.y)
        let screen = mask.insets(screenY0: sy0, screenY1: sy1)
        let left = max(0, screen.left - Double(origin.x)) / scale
        let rightEdgeGap = Double(screenSize.width) - (Double(origin.x) + Self.canvasWidth * scale)
        let right = max(0, screen.right - rightEdgeGap) / scale
        return (left, right)
    }

    /// The horizontal span (canvas units) that is fully visible across rows `y0..<y1`.
    public func safeSpan(canvasY0 y0: Double, canvasY1 y1: Double) -> ClosedRange<Double> {
        let insets = safeInsets(canvasY0: y0, canvasY1: y1)
        let lo = insets.left
        let hi = max(lo, Self.canvasWidth - insets.right)
        return lo...hi
    }
}

/// Where watchOS draws its time over the app in a Release build, per case size
/// (`Resources/SystemTimeArea.json`, from Tools/screen-mask/measure_time_area.py).
public struct SystemTimeArea: Codable, Equatable, Sendable {
    public struct Rect: Codable, Equatable, Sendable {
        public var x: Double
        public var y: Double
        public var width: Double
        public var height: Double
        public var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
    }

    public var name: String
    public var measuredGlyphRectPt: Rect
    public var measuredDigits: Int
    /// The area the app keeps clear: the measured glyphs widened to a 4-digit time.
    public var reservedRectPt: Rect
    public var reservedWidthIsExtrapolated: Bool

    public struct Table: Codable, Equatable, Sendable {
        public var version: Int
        public var sizes: [SystemTimeArea]

        public static let bundled: Table = {
            guard let table = try? JSONDecoder().decode(Table.self, from: ScreenMaskTables.systemTimeArea)
            else { return Table(version: 0, sizes: []) }
            return table
        }()

        /// The reserved screen rect for a measured size, by mask name; nil when not measured.
        public func reservedRect(forMask name: String?) -> CGRect? {
            guard let name else { return nil }
            return sizes.first { $0.name == name }?.reservedRectPt.cgRect
        }
    }
}

public extension NanoCanvasGeometry {
    /// The system time's reserved area in canvas units, or nil with no mask. A size whose
    /// time was not measured borrows the measured size closest in width, keeping the time's
    /// distance from the right and top edges.
    func systemTimeRect(_ table: SystemTimeArea.Table = .bundled) -> CGRect? {
        guard let mask else { return nil }
        let rect: CGRect
        if let exact = table.reservedRect(forMask: mask.name) {
            rect = exact
        } else {
            let widths = Dictionary(
                ScreenMaskTable.bundled.sizes.map { ($0.name, $0.widthPt) },
                uniquingKeysWith: { a, _ in a }
            )
            guard let source = table.sizes.min(by: {
                abs((widths[$0.name] ?? 0) - mask.widthPt) < abs((widths[$1.name] ?? 0) - mask.widthPt)
            }), let sourceWidth = widths[source.name] else { return nil }
            let r = source.reservedRectPt
            rect = CGRect(x: mask.widthPt - (sourceWidth - r.x), y: r.y, width: r.width, height: r.height)
        }
        let a = toCanvas(rect.origin)
        let b = toCanvas(CGPoint(x: rect.maxX, y: rect.maxY))
        return CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y)
    }
}

public extension NanoCanvasGeometry {
    /// Leading and trailing padding that keep a status bar's icons, title and battery
    /// inside the fully visible part of its row (screen-mask table) and, when watchOS
    /// shows its time (Release), out of the area the time is drawn in. `frameInCanvas`
    /// is the bar's frame; only the 22-high row under `topOffset` holds content. Each
    /// side is at least `base` and at most half the canvas, so a title always keeps the
    /// middle of the bar.
    func statusBarPadding(frameInCanvas f: CGRect, topOffset: Double, avoidsSystemTime: Bool,
                          base: Double = 8) -> (leading: Double, trailing: Double) {
        let band = (Double(f.minY) + topOffset, Double(f.maxY))
        let insets = safeInsets(canvasY0: band.0, canvasY1: band.1)
        var leading = max(base, insets.left - Double(f.minX) + 2)
        var trailing = max(base, insets.right - (Self.canvasWidth - Double(f.maxX)) + 2)
        if avoidsSystemTime, let time = systemTimeRect(),
           Double(time.minY) < band.1, Double(time.maxY) > band.0 {
            trailing = max(trailing, Double(f.maxX) - Double(time.minX) + 2)
        }
        leading = min(leading, Self.canvasWidth / 2)
        trailing = min(trailing, Self.canvasWidth / 2)
        return (leading, trailing)
    }
}
