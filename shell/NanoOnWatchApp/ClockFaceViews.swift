import NanoOnWatchCore
import SwiftUI
import UIKit

/// Draws one clock face from its model on the 240x240 canvas, in the order the firmware
/// composites it: plate, layers, glyph fields, hands, caps.
struct ClockFaceCanvas: View {
    let model: ClockFaceModel
    let angles: ClockAngles
    let is24Hour: Bool
    let steps: Int

    var body: some View {
        // Only the layers and hands change from frame to frame. The plate, the fields
        // and the caps are separate views that SwiftUI skips while their inputs (the
        // face, and the whole second for the fields) stay the same.
        ZStack(alignment: .topLeading) {
            ClockFacePlate(model: model).equatable()

            let layerAngles = model.layerAngles(angles)
            ForEach(Array(model.layers.enumerated()), id: \.offset) { index, layer in
                ClockRotatedBitmap(
                    asset: layer.asset, width: layer.width, height: layer.height,
                    pivotX: layer.pivotX, pivotY: layer.pivotY,
                    centerX: layer.centerX, centerY: layer.centerY,
                    degrees: layerAngles[index], tintHex: layer.tintHex
                )
                .modifier(ClockCircleClip(clip: layer.clip))
            }

            ClockFaceFields(model: model, second: angles.wholeSecond, is24Hour: is24Hour, steps: steps)
                .equatable()

            let handAngles = model.handAngles(angles)
            ForEach(Array(model.hands.enumerated()), id: \.offset) { index, hand in
                ClockRotatedBitmap(
                    asset: hand.asset, width: hand.width, height: hand.height,
                    pivotX: hand.pivotX, pivotY: hand.pivotY,
                    centerX: hand.centerX, centerY: hand.centerY,
                    degrees: handAngles[index], tintHex: hand.tintHex
                )
            }

            ClockFaceCaps(model: model).equatable()
        }
        .frame(width: 240, height: 240)
    }
}

/// Black under the plate, then the plate.
private struct ClockFacePlate: View, Equatable {
    let model: ClockFaceModel

    static func == (a: Self, b: Self) -> Bool { a.model.id == b.model.id }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black
            if let plate = model.plate {
                ClockBitmap(asset: plate, width: 240, height: 240, tintHex: nil)
            }
        }
        .frame(width: 240, height: 240)
    }
}

/// Glyph and text fields. They change only on whole seconds (`ClockAngles.wholeSecond`
/// gives the same fields as the exact moment; tested for every face).
private struct ClockFaceFields: View, Equatable {
    let model: ClockFaceModel
    let second: Date
    let is24Hour: Bool
    let steps: Int

    static func == (a: Self, b: Self) -> Bool {
        a.model.id == b.model.id && a.second == b.second && a.is24Hour == b.is24Hour && a.steps == b.steps
    }

    var body: some View {
        let angles = ClockAngles(date: second)
        ZStack(alignment: .topLeading) {
            ForEach(Array(model.glyphs(angles, is24Hour: is24Hour, steps: steps).enumerated()), id: \.offset) { _, glyph in
                ClockPlacedBitmap(glyph: glyph)
            }

            ForEach(Array(model.texts(angles, is24Hour: is24Hour, steps: steps).enumerated()), id: \.offset) { _, text in
                ClockPlacedText(text: text)
            }
        }
        .frame(width: 240, height: 240, alignment: .topLeading)
    }
}

/// The caps over the hands' pivots; they never move.
private struct ClockFaceCaps: View, Equatable {
    let model: ClockFaceModel

    static func == (a: Self, b: Self) -> Bool { a.model.id == b.model.id }

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(Array(model.caps.enumerated()), id: \.offset) { _, cap in
                ClockPlacedBitmap(
                    glyph: ClockGlyph(
                        asset: cap.asset, x: cap.x, y: cap.y,
                        width: cap.width, height: cap.height, tintHex: cap.tintHex
                    )
                )
            }
        }
        .frame(width: 240, height: 240, alignment: .topLeading)
    }
}

/// Masks a layer to the circular window the firmware shows it through.
private struct ClockCircleClip: ViewModifier {
    let clip: ClockClipCircle?

    func body(content: Content) -> some View {
        if let clip {
            content
                .frame(width: 240, height: 240, alignment: .topLeading)
                .mask(
                    Circle()
                        .frame(width: clip.radius * 2, height: clip.radius * 2)
                        .position(x: clip.centerX, y: clip.centerY)
                )
        } else {
            content
        }
    }
}

/// A bitmap at its native size, or stretched to an explicit size, optionally filled
/// with a solid colour that keeps the asset's alpha.
private struct ClockBitmap: View {
    let asset: String
    let width: Double?
    let height: Double?
    let tintHex: UInt32?

    var body: some View {
        if let ui = NanoAssetLoader.shared.uiImage(named: asset) {
            bitmap(ui)
        }
    }

    @ViewBuilder
    private func bitmap(_ ui: UIImage) -> some View {
        let base = Image(uiImage: ui)
        let size = (width: width ?? Double(ui.size.width), height: height ?? Double(ui.size.height))
        if let tintHex {
            base
                .renderingMode(.template)
                .resizable()
                .interpolation(.high)
                .frame(width: size.width, height: size.height)
                .foregroundStyle(Color(hex: tintHex))
        } else {
            base
                .resizable()
                .interpolation(.high)
                .frame(width: size.width, height: size.height)
        }
    }
}

/// A bitmap whose top-left corner sits at the glyph's position.
private struct ClockPlacedBitmap: View {
    let glyph: ClockGlyph

    var body: some View {
        if let ui = NanoAssetLoader.shared.uiImage(named: glyph.asset) {
            let w = glyph.width ?? Double(ui.size.width)
            let h = glyph.height ?? Double(ui.size.height)
            ClockBitmap(asset: glyph.asset, width: w, height: h, tintHex: glyph.tintHex)
                .position(x: glyph.x + w / 2, y: glyph.y + h / 2)
        }
    }
}

/// A string the firmware draws with a font, at a top-left position.
private struct ClockPlacedText: View {
    let text: ClockText

    var body: some View {
        Text(text.string)
            .font(.custom(text.fontName ?? "Helvetica", size: text.fontSize ?? 11))
            .foregroundStyle(text.tintHex.map { Color(hex: $0) } ?? Color.white)
            .fixedSize()
            .frame(width: 240, height: 240, alignment: .topLeading)
            .offset(x: text.x, y: text.y)
    }
}

/// A bitmap turned clockwise about its own pivot, with the pivot landing on the canvas
/// point the model gives.
private struct ClockRotatedBitmap: View {
    let asset: String
    let width: Double
    let height: Double
    let pivotX: Double
    let pivotY: Double
    let centerX: Double
    let centerY: Double
    let degrees: Double
    let tintHex: UInt32?

    var body: some View {
        ClockBitmap(asset: asset, width: width, height: height, tintHex: tintHex)
            .rotationEffect(
                .degrees(degrees),
                anchor: UnitPoint(x: pivotX / width, y: pivotY / height)
            )
            .position(x: centerX - pivotX + width / 2, y: centerY - pivotY + height / 2)
    }
}

/// Top and bottom rows of a clock plate, read once per plate.
enum ClockPlateEdges {
    struct Edges {
        let top: PlateEdge
        let bottom: PlateEdge
        let topRow: UIImage
        let bottomRow: UIImage
    }

    @MainActor private static var cache: [String: Edges] = [:]

    @MainActor static func edges(of asset: String) -> Edges? {
        if let hit = cache[asset] { return hit }
        guard let cg = NanoAssetLoader.shared.uiImage(named: asset)?.cgImage,
              cg.width > 0, cg.height > 1 else { return nil }
        func row(_ y: Int) -> ([UInt8], UIImage)? {
            guard let slice = cg.cropping(to: CGRect(x: 0, y: y, width: cg.width, height: 1)) else { return nil }
            var bytes = [UInt8](repeating: 0, count: cg.width * 4)
            let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
                guard let ctx = CGContext(
                    data: buffer.baseAddress, width: cg.width, height: 1, bitsPerComponent: 8,
                    bytesPerRow: cg.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ) else { return false }
                ctx.draw(slice, in: CGRect(x: 0, y: 0, width: cg.width, height: 1))
                return true
            }
            return drawn ? (bytes, UIImage(cgImage: slice)) : nil
        }
        guard let t = row(0), let b = row(cg.height - 1) else { return nil }
        let edges = Edges(top: PlateEdge(rgbaRow: t.0), bottom: PlateEdge(rgbaRow: b.0), topRow: t.1, bottomRow: b.1)
        cache[asset] = edges
        return edges
    }
}

/// The 240x240 face in a canvas of any height: plain plate edges are carried outward,
/// patterned ones end in black, and a light plate keeps black under the system time.
struct ClockFaceInCanvas<Face: View>: View {
    let plate: String?
    @ViewBuilder let face: () -> Face
    @Environment(\.nanoCanvas) private var canvas

    var body: some View {
        let edges = plate.flatMap { ClockPlateEdges.edges(of: $0) }
        let frame = ClockFaceFrame(
            canvasHeight: canvas.canvasHeight,
            top: edges?.top,
            bottom: edges?.bottom,
            systemTimeBottom: systemTimeBottom
        )
        VStack(spacing: 0) {
            band(frame.topFill, row: edges?.topRow, height: frame.topBand)
            face().frame(width: 240, height: 240)
            band(frame.bottomFill, row: edges?.bottomRow, height: frame.bottomBand)
        }
        .frame(width: 240, height: canvas.canvasHeight)
        .background(Color.black)
    }

    private var systemTimeBottom: Double? {
        #if NANO_PRIVATE_STATUSBAR
        nil
        #else
        canvas.systemTimeRect().map { Double($0.maxY) }
        #endif
    }

    @ViewBuilder
    private func band(_ fill: ClockFaceFrame.Fill, row: UIImage?, height: Double) -> some View {
        if height > 0 {
            if fill == .stretchEdge, let row {
                Image(uiImage: row).resizable().interpolation(.none).frame(width: 240, height: height)
            } else {
                Color.black.frame(width: 240, height: height)
            }
        }
    }
}
