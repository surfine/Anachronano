import Foundation

/// Measures of the nano 6 screen, in its own 240x240 units, read off the 1:1 screen
/// pictures in the iPod nano (6th generation) user guide (docs/NANO6-SCREENS.md).
public enum Nano6Layout {
    /// The original screen is square.
    public static let side: Double = 240
    /// The silver bar with the title, the play sign and the battery.
    public static let titleBar: Double = 27
    /// The blue-grey strip with buttons under the title bar.
    public static let buttonBar: Double = 48
    public static let row: Double = 58
    /// Baselines of a row's title and second line.
    public static let titleBaseline: Double = 25
    public static let subtitleBaseline: Double = 46
    public static let singleBaseline: Double = 36
    /// Where a row's text starts: alone, after a category icon, after a picture.
    public static let textX: Double = 11
    public static let iconTextX: Double = 45
    public static let pictureTextX: Double = 66
    /// Titles fade out here, before the arrow and the index.
    public static let textEnd: Double = 207
    /// Centres of the three control buttons on the playing screens.
    public static let controlX: [Double] = [40, 120, 200]
}

public extension NanoCanvasGeometry {
    /// Where the original 240x240 screen starts. Filling the watch, the canvas is about
    /// 290 high: a black band on top holds the line watchOS writes its time on, and the
    /// whole original screen fits below it. 0 at 1:1 and on a bare canvas.
    var screenTop: Double {
        guard mode == .fill, mask != nil, let time = systemTimeRect() else { return 0 }
        return Double(time.maxY).rounded()
    }

    /// Height below the band; the original's 240 and what the watch has more.
    var screenHeight: Double { canvasHeight - screenTop }

    /// How far a control in a bottom corner moves in from its side so the rounded glass
    /// does not cut it. `y0..<y1`: its rows on the original screen, with `drop` the
    /// distance it moved down.
    func cornerInset(y0: Double, y1: Double, drop: Double = 0) -> Double {
        let i = safeInsets(canvasY0: screenTop + y0 + drop, canvasY1: screenTop + y1 + drop)
        return max(i.left, i.right)
    }
}
