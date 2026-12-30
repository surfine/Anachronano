import Foundation

/// One edge row of a clock plate (the firmware's 240x240 face background), summarised
/// from its pixels so the face can be carried into a canvas taller than 240.
public struct PlateEdge: Equatable, Sendable {
    /// Mean and population standard deviation of Rec.601 luma (0-255) across the row.
    public var meanLuma: Double
    public var lumaSD: Double

    public init(meanLuma: Double, lumaSD: Double) {
        self.meanLuma = meanLuma
        self.lumaSD = lumaSD
    }

    /// Builds the summary from RGB(A) bytes of one row (4 bytes a pixel).
    public init(rgbaRow bytes: [UInt8]) {
        var lumas: [Double] = []
        lumas.reserveCapacity(bytes.count / 4)
        var i = 0
        while i + 2 < bytes.count {
            lumas.append(0.299 * Double(bytes[i]) + 0.587 * Double(bytes[i + 1]) + 0.114 * Double(bytes[i + 2]))
            i += 4
        }
        let mean = lumas.isEmpty ? 0 : lumas.reduce(0, +) / Double(lumas.count)
        let variance = lumas.isEmpty ? 0 : lumas.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(lumas.count)
        self.init(meanLuma: mean, lumaSD: variance.squareRoot())
    }

    /// Plain enough to repeat the row outward without visible streaks. Measured on the
    /// 37 plates: plain plates stay at or below 3.2, patterned ones start at 4.7.
    public static let plainSDLimit: Double = 4
    public var isPlain: Bool { lumaSD <= Self.plainSDLimit }
    /// Light enough that the white watchOS time would be hard to read on it.
    public static let lightLumaLimit: Double = 128
    public var isLight: Bool { meanLuma > Self.lightLumaLimit }
}

/// Where the 240x240 face sits in a taller canvas and what fills the bands above and
/// below it. At height 240 there are no bands and the face is at 0.
public struct ClockFaceFrame: Equatable, Sendable {
    public enum Fill: Equatable, Sendable {
        /// The plate's edge row repeated outward.
        case stretchEdge
        case black
    }

    public let faceTop: Double
    public let topBand: Double
    public let bottomBand: Double
    public let topFill: Fill
    public let bottomFill: Fill

    /// - Parameters:
    ///   - systemTimeBottom: canvas y of the bottom of the area watchOS draws its time
    ///     in, when the app shows it (Release); nil when the time is hidden.
    public init(canvasHeight: Double, top: PlateEdge?, bottom: PlateEdge?, systemTimeBottom: Double?) {
        let extra = max(0, canvasHeight - 240)
        var faceTop = extra / 2
        var topFill: Fill = (top?.isPlain ?? false) ? .stretchEdge : .black
        // A light plate under the white system time: keep the top band black and tall
        // enough to hold the time, moving the face down as far as the extra height allows.
        if let timeBottom = systemTimeBottom, let top, top.isLight, extra > 0 {
            topFill = .black
            faceTop = min(extra, max(faceTop, timeBottom + 2))
        }
        self.faceTop = faceTop
        self.topBand = faceTop
        self.bottomBand = extra - faceTop
        self.topFill = topFill
        self.bottomFill = (bottom?.isPlain ?? false) ? .stretchEdge : .black
    }
}
