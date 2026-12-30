import CoreGraphics
import Foundation
import Metal
import NanoOnWatchCore
import Observation
import QuartzCore
import SwiftUI
import UIKit

/// The firmware's metal slider knobs, drawn as vectors so they stay sharp on the iPhone.
///
/// The firmware bitmaps are 45×45 px (`n7_1353` scrubber, `n7_1352` volume). On the
/// 3D body the nano canvas is scaled up about 1.7× and the iPhone draws at 3×, so the
/// bitmap was enlarged about 5× and its fine conical highlights blurred into smears. Every
/// value below is measured from those two bitmaps (pixel centre 22,22), not chosen:
/// - disc: opaque to r 8.5, edge at r 9 (alpha 230); brightest at the centre (255),
///   then a 4-fold conical shine sampled every 15° at r 4–7 (`shine`);
/// - edge at r 9: light at the top (246), dark at the bottom (117) in `n7_1352`;
/// - `n7_1353` halo: r 10 grey 110 at alpha 110, r 11–13 grey ~190 at alpha ~70, a white
///   ring peaking at r 15 (alpha 122), fading to 0 by r 22;
/// - `n7_1352` shadow: black, alpha 113 two px below the disc and 43 above it.
///
/// 使用者要求的擴充（非韌體）：the shine follows the body's angle, as the metal knobs of
/// iOS 6's Music app did (`Nano7MetalLight`). Facing straight on it is the measured one.
struct Nano7MetalKnob: View {
    enum Style { case scrubber, volume }
    let style: Style

    init(style: Style) { self.style = style }

    /// The bitmap index the knob replaces. Both sliders show 1352 at rest (user's device:
    /// the playhead looks like the volume knob); 1353, the same disc with a halo, is drawn
    /// only while a finger drags the knob. That pairing is inferred from the firmware having
    /// exactly these two knobs, as with iOS 6's normal and highlighted thumbs; no firmware
    /// code ties 1353 to the pressed state.
    init(firmwareIndex: Int) { style = firmwareIndex == 1352 ? .volume : .scrubber }

    /// Grey level every 15° clockwise from 3 o'clock, at r 4–7 of `n7_1353`.
    static let shine: [Double] = [1.0, 0.924, 0.786, 0.749, 0.821, 0.943, 1.0, 0.953, 0.836, 0.725, 0.649, 0.712,
                                  0.992, 0.953, 0.816, 0.749, 0.777, 0.914, 1.0, 0.934, 0.825, 0.733, 0.681, 0.743]

    var body: some View {
        let pose = Nano7MetalLight.shared.pose
        ZStack {
            if style == .scrubber { halo }
            Circle().fill(Color(white: 0.8))
                .frame(width: 18.6, height: 18.6)
                .shadow(color: style == .volume ? .black.opacity(0.75) : .clear, radius: 1.8,
                        x: -pose.x * 1.4, y: 1.5 + pose.y * 0.8)
            Nano7MetalLayer(part: .knob, size: CGSize(width: 20, height: 20))
        }
        .frame(width: 45, height: 45)
        .accessibilityHidden(true)
    }

    private var halo: some View {
        // Radii over the 22.5 px half-width, as RadialGradient locations.
        func s(_ r: Double, _ grey: Double, _ alpha: Double) -> Gradient.Stop {
            .init(color: Color(white: grey).opacity(alpha), location: r / 22.5)
        }
        return Circle().fill(RadialGradient(stops: [
            s(8.9, 0.43, 0), s(10, 0.43, 0.43), s(11, 0.64, 0.30), s(12, 0.73, 0.27), s(13, 0.81, 0.24),
            s(14, 0.93, 0.43), s(15, 0.96, 0.48), s(16, 0.98, 0.38), s(17, 1, 0.26), s(18, 1, 0.16),
            s(19, 1, 0.10), s(20, 1, 0.06), s(21, 1, 0.03), s(22.5, 1, 0),
        ], center: .center, startRadius: 0, endRadius: 22.5))
    }

    /// For `MPVolumeView`, which takes a bitmap: rendered at the device's final scale.
    @MainActor static func image(_ style: Style, scale: CGFloat) -> UIImage? {
        let r = ImageRenderer(content: Nano7MetalKnob(style: style).environment(\.nano7MetalCovered, true))
        r.scale = scale
        return r.uiImage
    }
}

// MARK: - Light

/// Where the light stands against the screen, -1…1 each way. `x` > 0: the body's right
/// edge is turned away; `y` > 0: its top edge is. (0, 0) leaves the firmware's look alone.
nonisolated struct Nano7MetalPose: Equatable, Sendable {
    var x = 0.0
    var y = 0.0

    var amount: Double { min(1, hypot(x, y)) }
    /// Grows in over the first few degrees, so nothing pops.
    var presence: Double { Nano7MetalPainter.smooth(0, 0.3, hypot(x, y)) }

    /// The same light seen by content turned 90° clockwise (the video player).
    var turned: Nano7MetalPose { Nano7MetalPose(x: y, y: -x) }

    func distance(to o: Nano7MetalPose) -> Double { max(abs(x - o.x), abs(y - o.y)) }
}

/// The angle the metal of the Now Playing screens reflects: how the iPhone is held, plus
/// how far the 3D body is turned by hand.
@MainActor
@Observable
final class Nano7MetalLight {
    static let shared = Nano7MetalLight()
    nonisolated static let space = "nano7.metal"

    /// What the live screen shows. Held still while the body is turned by hand.
    private(set) var pose = Nano7MetalPose()

    @ObservationIgnored private var held = Nano7MetalPose()
    @ObservationIgnored private var pitchReference: Double?
    @ObservationIgnored private(set) var parts: [UUID: Nano7MetalPlaced] = [:]
    @ObservationIgnored var onDemand: ((Bool) -> Void)?
    #if DEBUG
    @ObservationIgnored private var fixed: Nano7MetalPose?
    @ObservationIgnored private var sweep: Timer?
    #endif

    var isWanted: Bool { !parts.isEmpty }

    private init() {
        #if DEBUG
        // `-nano7MetalSweep YES`: the light circles once every 6 s, for recordings.
        if UserDefaults.standard.bool(forKey: "nano7MetalSweep") {
            let start = CACurrentMediaTime()
            fixed = Nano7MetalPose()
            sweep = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { _ in
                MainActor.assumeIsolated {
                    let t = CACurrentMediaTime() - start
                    let r = min(1, t / 1.5) * 0.95
                    let a = t * 2 * .pi / 6
                    Nano7MetalLight.shared.pose = Nano7MetalPose(x: r * cos(a), y: r * 0.8 * sin(a))
                }
            }
        }
        #endif
    }

    #if DEBUG
    func fix(_ p: Nano7MetalPose) { fixed = p; held = p; pose = p }
    #endif

    /// Gravity in the iPhone's axes. Sideways the angle is absolute, so a held tilt keeps
    /// its reflection; forwards and back it is measured from how the iPhone is being held
    /// and settles only after a long while.
    func update(gx: Double, gy: Double, gz: Double, dt: Double, live: Bool) {
        #if DEBUG
        if fixed != nil { return }
        #endif
        guard gx.isFinite, gy.isFinite, gz.isFinite, !UIAccessibility.isReduceMotionEnabled else { return }
        let elevation = atan2(-gy, -gz) * 180 / .pi
        var ref = pitchReference ?? elevation
        let step = min(0.2, max(0, dt))
        var off = elevation - ref
        if off > 180 { off -= 360 } else if off < -180 { off += 360 }
        ref += off * min(1, step / 25)
        pitchReference = ref
        func shape(_ v: Double) -> Double {
            let m = max(0, abs(v) - 0.06) / 0.94
            // Soft limit: small tilts already show, large ones never hit a wall.
            return (v < 0 ? -1 : 1) * tanh(m * 1.5)
        }
        let target = Nano7MetalPose(x: shape(gx / 0.5), y: shape(-off / 28))
        let k = 1 - exp(-step / 0.07)
        held.x += (target.x - held.x) * k
        held.y += (target.y - held.y) * k
        guard live else { return }
        let shown = held.amount < 0.01 ? Nano7MetalPose() : held
        guard shown.distance(to: pose) > 0.006 || (shown == Nano7MetalPose() && pose != shown) else { return }
        pose = shown
        #if DEBUG
        Nano7FrameCounter.shared.layout["metalX"] = shown.x
        Nano7FrameCounter.shared.layout["metalY"] = shown.y
        #endif
    }

    func reset() {
        #if DEBUG
        if fixed != nil { return }
        #endif
        pitchReference = nil
        held = Nano7MetalPose()
        if pose != held { pose = held }
    }

    /// The light on the 3D display while the body is turned.
    func pose(turned o: Nano7Orbit) -> Nano7MetalPose {
        func clamp(_ v: Double) -> Double { min(1, max(-1, v)) }
        // Past 90° the screen faces away; fold back so the value stays continuous.
        let yaw = sin(o.yaw * .pi / 180)
        return Nano7MetalPose(x: clamp(pose.x + tanh(yaw * 2.2)), y: clamp(pose.y + tanh(o.pitch / 22)))
    }

    func place(_ id: UUID, _ part: Nano7MetalPlaced?) {
        let before = parts.isEmpty
        parts[id] = part
        if before != parts.isEmpty { onDemand?(!parts.isEmpty) }
    }
}

nonisolated struct Nano7MetalPlaced: Equatable, Sendable {
    var part: Nano7MetalPart
    var size: CGSize
    /// Bounds on the 240-wide canvas.
    var frame: CGRect
    var turned: Bool
}

extension EnvironmentValues {
    /// A screen under another one: its metal rests.
    @Entry var nano7MetalCovered = false
    /// Something lies over this part: it is not redrawn on the turned body.
    @Entry var nano7MetalVeiled = false
    @Entry var nano7MetalTurned = false
}

// MARK: - Parts

nonisolated enum Nano7MetalPanel: Equatable, Sendable {
    case header, overlay, controls, radioHeader, radioOverlay, radioControls, videoBox
}

nonisolated enum Nano7MetalPart: Equatable, Sendable {
    case panel(Nano7MetalPanel)
    case icon(Int)
    /// A slider track as wide as its layer, 10 high; filled up to `fill`.
    case track(fill: Double)
    case knob

    var order: Int {
        switch self {
        case .panel: 0
        case .track: 1
        case .icon: 2
        case .knob: 3
        }
    }
}

/// The light on one part, over that part.
struct Nano7MetalLayer: View {
    let part: Nano7MetalPart
    let size: CGSize
    @Environment(\.nano7MetalCovered) private var covered
    @Environment(\.nano7MetalVeiled) private var veiled
    @Environment(\.nano7MetalTurned) private var turned
    @State private var id = UUID()
    @State private var frame = CGRect.null

    var body: some View {
        let light = Nano7MetalLight.shared
        let pose = covered ? Nano7MetalPose() : (turned ? light.pose.turned : light.pose)
        let origin = frame.isNull ? .zero : frame.origin
        let part = part
        Group {
            if part != .knob, pose.presence <= 0 {
                Color.clear
            } else {
                Canvas { ctx, size in
                    ctx.withCGContext { Nano7MetalPainter.draw(part, size: size, at: origin, pose: pose, in: $0) }
                }
            }
        }
        .frame(width: size.width, height: size.height)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Nano7MetalLight.space)) } action: { f in
            frame = f
            register(f)
        }
        .onChange(of: part) { register(frame) }
        .onChange(of: covered || veiled) { register(frame) }
        .onAppear { register(frame) }
        .onDisappear { light.place(id, nil) }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func register(_ f: CGRect) {
        guard !f.isNull else { return }
        Nano7MetalLight.shared.place(id, covered || veiled ? nil : Nano7MetalPlaced(part: part, size: size, frame: f, turned: turned))
    }
}

extension View {
    /// Lays the angle-following light over a panel bitmap of `size`.
    func nano7Metal(_ panel: Nano7MetalPanel, width: Double = 240, height: Double) -> some View {
        overlay(alignment: .topLeading) { Nano7MetalLayer(part: .panel(panel), size: CGSize(width: width, height: height)) }
    }
}

/// A firmware control glyph that catches the light.
struct Nano7MetalIcon: View {
    let index: Int

    var body: some View {
        N7Image(index: index)
            .overlay {
                if let s = Nano7Assets.shared.image(index)?.size { Nano7MetalLayer(part: .icon(index), size: s) }
            }
    }
}

// MARK: - Drawing

/// Draws every part's light, for the live screen and for the turned body's texture alike.
/// Contexts are y-down, in canvas units.
enum Nano7MetalPainter {
    nonisolated static func smooth(_ a: Double, _ b: Double, _ v: Double) -> Double {
        let t = min(1, max(0, (v - a) / (b - a)))
        return t * t * (3 - 2 * t)
    }
    private static func clamp(_ v: Double, _ lo: Double = -1, _ hi: Double = 1) -> Double { min(hi, max(lo, v)) }

    static let space = CGColorSpace(name: CGColorSpace.sRGB)!

    private static func gradient(_ stops: [(Double, Double, Double)]) -> CGGradient {
        var c: [CGFloat] = []
        for (_, g, a) in stops { c += [g, g, g, clamp(a, 0, 1)] }
        return CGGradient(colorSpace: space, colorComponents: c, locations: stops.map { CGFloat($0.0) }, count: stops.count)!
    }

    /// Signed light: white above 0, black below.
    private static func lit(_ stops: [(Double, Double)], gain: Double = 1, shade: Double = 1.8) -> CGGradient {
        gradient(stops.map { l, v in v >= 0 ? (l, 1, v * gain) : (l, 0, -v * gain * shade) })
    }

    private static func fill(_ ctx: CGContext, _ g: CGGradient, _ a: CGPoint, _ b: CGPoint) {
        ctx.drawLinearGradient(g, start: a, end: b, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }

    /// Clips to `r` through a soft vertical mask (grey 1 keeps).
    private static func mask(_ ctx: CGContext, _ r: CGRect, _ stops: [(Double, Double)]) {
        let n = 64
        var px = [UInt8](repeating: 0, count: n)
        for i in 0..<n {
            let t = (Double(i) + 0.5) / Double(n)
            var v = stops[stops.count - 1].1
            if t <= stops[0].0 { v = stops[0].1 } else {
                for j in 1..<stops.count where t <= stops[j].0 {
                    let (a, va) = stops[j - 1], (b, vb) = stops[j]
                    v = va + (vb - va) * (t - a) / max(1e-6, b - a)
                    break
                }
            }
            px[i] = UInt8(clamp(v, 0, 1) * 255)
        }
        guard let prov = CGDataProvider(data: Data(px) as CFData),
              let m = CGImage(width: 1, height: n, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: 1,
                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
                              provider: prov, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return }
        clip(ctx, r, m)
    }

    /// Clips through an upright mask in a y-down context.
    private static func clip(_ ctx: CGContext, _ r: CGRect, _ m: CGImage) {
        let flip = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: r.minX, ty: r.maxY)
        ctx.concatenate(flip)
        ctx.clip(to: CGRect(origin: .zero, size: r.size), mask: m)
        ctx.concatenate(flip.inverted())
    }

    static func draw(_ part: Nano7MetalPart, size: CGSize, at origin: CGPoint, pose: Nano7MetalPose, in ctx: CGContext) {
        ctx.saveGState()
        defer { ctx.restoreGState() }
        switch part {
        case .knob: knob(CGPoint(x: size.width / 2, y: size.height / 2), at: origin, pose: pose, in: ctx)
        case .panel(let p): if pose.presence > 0 { panel(p, size: size, pose: pose, in: ctx) }
        case .icon(let i): if pose.presence > 0 { icon(i, size: size, at: origin, pose: pose, in: ctx) }
        case .track(let f): if pose.presence > 0 { track(fill: f, width: size.width, pose: pose, in: ctx) }
        }
    }

    // MARK: Knob

    private static func measured(_ a: Double) -> Double {
        let s = Nano7MetalKnob.shine
        var u = (a / (2 * .pi)).truncatingRemainder(dividingBy: 1)
        if u < 0 { u += 1 }
        let f = u * 24, i = Int(f) % 24, t = f - Double(Int(f))
        return s[i] + (s[(i + 1) % 24] - s[i]) * t
    }

    /// Spun metal: two pairs of highlights that turn against each other as the body tilts,
    /// so the pattern itself changes shape. Each knob sees the light from its own place.
    static func knobShine(_ a: Double, pose p: Nano7MetalPose, phase: Double) -> Double {
        let rest = measured(a)
        let e = p.presence
        guard e > 0 else { return rest }
        let r1 = (p.x * 1.5 - p.y * 1.1) + phase * e
        let r2 = (p.x * 0.9 + p.y * 1.6) + .pi / 2 - phase * 0.6 * e
        let sharp = 2.0 + 3.0 * p.amount
        let l1 = pow(0.5 + 0.5 * cos(2 * (a - r1)), sharp)
        let l2 = pow(0.5 + 0.5 * cos(2 * (a - r2)), sharp + 1.5)
        let w2 = 0.55 + 0.4 * p.y
        let facing = atan2(-1 + p.y * 1.2, -p.x * 1.4)
        let side = cos(a - facing)
        let v = 0.52 + 0.50 * max(l1, l2 * w2) + 0.10 * min(l1, l2) + 0.11 * side
        return clamp(rest + (v - rest) * e, 0.4, 1)
    }

    private static func knob(_ c: CGPoint, at o: CGPoint, pose p: Nano7MetalPose, in ctx: CGContext) {
        let r = 9.3, e = p.presence
        let disc = CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)
        let phase = (o.x - 120) / 120 * 0.5 + (o.y - 216) / 216 * 0.45
        let n = e > 0 ? 60 : 24
        let stops = (0...n).map { i -> (Double, Double, Double) in
            let u = Double(i) / Double(n)
            return (u, knobShine(u * 2 * .pi, pose: p, phase: phase), 1)
        }
        ctx.saveGState()
        ctx.addEllipse(in: disc)
        ctx.clip()
        CGContextDrawConicGradient(ctx, gradient(stops), c, 0)
        // The dome: the side away from the light falls off.
        let facing = atan2(-1 + p.y * 1.2, -p.x * 1.4)
        let dx = cos(facing), dy = sin(facing)
        if e > 0 {
            fill(ctx, gradient([(0, 1, 0.22 * e), (0.45, 1, 0), (0.55, 0, 0), (1, 0, 0.22 * e)]),
                 CGPoint(x: c.x + dx * r, y: c.y + dy * r), CGPoint(x: c.x - dx * r, y: c.y - dy * r))
        }
        // Centre sparkle: 255 at r 0, 230 at r 1, back to the shine by r 2.5.
        let s = CGPoint(x: c.x + dx * 0.8 * e, y: c.y + (dy + 1) * 0.8 * e)
        ctx.drawRadialGradient(gradient([(0, 1, 1), (1, 1, 0)]), startCenter: s, startRadius: 0, endCenter: s, endRadius: 2.5, options: [])
        // Bevelled edge.
        ctx.addEllipse(in: disc)
        ctx.addEllipse(in: disc.insetBy(dx: 0.6, dy: 0.6))
        ctx.clip(using: .evenOdd)
        fill(ctx, gradient([(0, 0.96 + 0.04 * e, 0.7 + 0.3 * e), (1, 0.46 - 0.12 * e, 0.7 + 0.2 * e)]),
             CGPoint(x: c.x + dx * r, y: c.y + dy * r), CGPoint(x: c.x - dx * r, y: c.y - dy * r))
        ctx.restoreGState()
    }

    // MARK: Panels

    /// One face of a panel. `nx`, `ny`: the way it leans, which decides at what angle it
    /// catches the light.
    private struct Face {
        var rect: CGRect
        var nx: Double
        var ny: Double
        var gain = 1.0
        /// Rows over which the light fades in at the top and out at the bottom.
        var fadeIn = 0.0
        var fadeOut = 0.0
        var bevel = true
        /// Where along the whole width the face sits, for the travelling streak.
        var span = 240.0
        var shift = 0.0
    }

    /// The opaque rows of a panel and the bitmap they come from.
    static func backing(_ p: Nano7MetalPanel) -> (image: Int?, rect: CGRect, opaque: Bool) {
        switch p {
        case .header: (1337, CGRect(x: 0, y: 0, width: 240, height: 86), true)
        case .controls: (1355, CGRect(x: 0, y: 21, width: 240, height: 104), true)
        case .overlay: (nil, CGRect(x: 0, y: 0, width: 240, height: 120), false)
        case .radioHeader: (1483, CGRect(x: 0, y: 0, width: 240, height: 92), true)
        case .radioControls: (1485, CGRect(x: 0, y: 0, width: 240, height: 79), true)
        case .radioOverlay: (nil, CGRect(x: 0, y: 0, width: 240, height: 137), false)
        case .videoBox: (nil, CGRect(x: 0, y: 0, width: 238, height: 52), false)
        }
    }

    private static func faces(_ p: Nano7MetalPanel, _ size: CGSize) -> (faces: [Face], dividers: [Double], rows: ClosedRange<Double>) {
        func r(_ x: Double, _ y: Double, _ w: Double, _ h: Double) -> CGRect { CGRect(x: x, y: y, width: w, height: h) }
        // One shared light across the keys, and each key's own, which grows in with the grooves.
        func cells(_ top: Double, _ h: Double, _ d: [Double], fadeOut: Double) -> [Face] {
            [Face(rect: r(0, top, 240, h), nx: 0.2, ny: 0.8, gain: 0.55, fadeOut: fadeOut),
             Face(rect: r(0, top, d[0], h), nx: -1.3, ny: 0.3, gain: 0.85, fadeIn: 16, fadeOut: fadeOut, bevel: false, shift: -0.10),
             Face(rect: r(d[0] + 1, top, d[1] - d[0] - 1, h), nx: 0.1, ny: 1.3, gain: 0.85, fadeIn: 16, fadeOut: fadeOut, bevel: false),
             Face(rect: r(d[1] + 1, top, 239 - d[1], h), nx: 1.3, ny: 0.3, gain: 0.85, fadeIn: 16, fadeOut: fadeOut, bevel: false, shift: 0.10)]
        }
        switch p {
        case .header:
            return ([Face(rect: r(0, 0, 240, 26), nx: 0.55, ny: 0.9, gain: 0.8, bevel: false, shift: 0.08),
                     Face(rect: r(0, 27, 240, 59), nx: -0.6, ny: 0.85, shift: -0.06)], [], 0...0)
        case .overlay:
            return ([Face(rect: r(0, 0, 240, 120), nx: 0.7, ny: -0.7, gain: 0.75, shift: 0.12)], [], 0...0)
        case .controls:
            return (cells(21, 72, [79, 161], fadeOut: 22)
                    + [Face(rect: r(0, 74, 240, 51), nx: -0.5, ny: -0.9, gain: 0.9, fadeIn: 20, bevel: false, shift: -0.15)],
                    [79, 161], 28...86)
        case .radioHeader:
            return ([Face(rect: r(0, 0, 240, 26), nx: 0.55, ny: 0.9, gain: 0.8, bevel: false, shift: 0.08),
                     Face(rect: r(0, 27, 240, 65), nx: -0.6, ny: 0.85, shift: -0.06)], [], 0...0)
        case .radioControls:
            return (cells(0, 79, [79, 161], fadeOut: 0), [79, 161], 14...68)
        case .radioOverlay:
            return ([Face(rect: r(0, 0, 240, 137), nx: 0.7, ny: -0.7, gain: 0.7, fadeIn: 50, bevel: false)], [], 0...0)
        case .videoBox:
            return ([Face(rect: CGRect(origin: .zero, size: size), nx: 0.6, ny: 0.8, gain: 0.9, bevel: false, span: size.width)], [], 0...0)
        }
    }

    /// How strongly a face leaning (nx, ny) reflects at this pose, -1…1.
    static func level(_ p: Nano7MetalPose, nx: Double, ny: Double) -> Double {
        clamp((p.x * nx + p.y * ny) * 1.25)
    }

    private static func panel(_ panel: Nano7MetalPanel, size: CGSize, pose p: Nano7MetalPose, in ctx: CGContext) {
        let e = p.presence
        let (faces, dividers, rows) = faces(panel, size)
        if panel == .videoBox {
            ctx.addPath(CGPath(roundedRect: CGRect(origin: .zero, size: size), cornerWidth: 11, cornerHeight: 11, transform: nil))
            ctx.clip()
        }
        for f in faces {
            let b = f.rect
            let lv = level(p, nx: f.nx, ny: f.ny)
            let g = f.gain * e
            ctx.saveGState()
            ctx.clip(to: b)
            if f.fadeIn > 0 || f.fadeOut > 0 {
                mask(ctx, b, [(0, f.fadeIn > 0 ? 0 : 1), (max(0.001, f.fadeIn / b.height), 1),
                              (min(0.999, 1 - f.fadeOut / b.height), 1), (1, f.fadeOut > 0 ? 0 : 1)])
            }
            let top = CGPoint(x: b.minX, y: b.minY), bottom = CGPoint(x: b.minX, y: b.maxY)

            // The whole face brightens or darkens; the lit end moves with the pitch.
            let base = lv * 0.15
            let lean = clamp(0.5 + p.y * 0.45, 0.1, 0.9)
            if base >= 0 {
                fill(ctx, lit([(0, base * (1.5 - lean)), (lean, base * 1.15), (1, base * (0.5 + lean))], gain: g), top, bottom)
            } else {
                fill(ctx, lit([(0, base * (0.6 + lean)), (1, base * (1.6 - lean))], gain: g, shade: 3.2), top, bottom)
            }

            // A soft streak of the room's light slides across, against the turn.
            let centre = f.span * (0.5 - p.x * 0.62 + f.shift + f.nx * 0.12)
            let half = f.span * (0.30 + 0.08 * p.y)
            let slant = 0.35 + p.x * 0.5
            let peak = (0.07 + 0.13 * max(0, lv) + 0.03 * (1 + lv)) * g
            let mid = CGPoint(x: centre, y: b.midY)
            let ux = 1 / hypot(1, slant), uy = slant / hypot(1, slant)
            let streak = gradient([(0, 1, 0), (0.25, 1, peak * 0.25), (0.42, 1, peak * 0.8), (0.5, 1, peak),
                                   (0.58, 1, peak * 0.8), (0.75, 1, peak * 0.25), (1, 1, 0)])
            ctx.saveGState()
            let reach = clamp(0.75 + p.y * 0.4, 0.35, 1)
            mask(ctx, b, [(0, 1), (reach * 0.6, 0.7), (1, 0.15 + 0.5 * max(0, p.y))])
            ctx.drawLinearGradient(streak, start: CGPoint(x: mid.x - ux * half, y: mid.y - uy * half),
                                   end: CGPoint(x: mid.x + ux * half, y: mid.y + uy * half), options: [])
            ctx.restoreGState()

            // The bevel along the top edge glints where the streak crosses it.
            if f.bevel {
                let edge = CGRect(x: b.minX, y: b.minY, width: b.width, height: 1)
                ctx.saveGState()
                ctx.clip(to: edge)
                let a = (0.25 + 0.45 * max(0, lv) + 0.15) * g
                fill(ctx, gradient([(0, 1, a * 0.2), (0.5, 1, a), (1, 1, a * 0.2)]),
                     CGPoint(x: centre - half * 1.3, y: 0), CGPoint(x: centre + half * 1.3, y: 0))
                ctx.restoreGState()
            }

            ctx.restoreGState()
        }
        // The grooves between the keys: the wall facing the light glints.
        for d in dividers {
            let a = abs(p.x) * 0.42 * e
            guard a > 0.005 else { continue }
            let x = p.x > 0 ? d + 1 : d - 1
            ctx.saveGState()
            ctx.clip(to: CGRect(x: x, y: rows.lowerBound, width: 1, height: rows.upperBound - rows.lowerBound))
            let at = clamp(0.45 + p.y * 0.3, 0.15, 0.85)
            fill(ctx, gradient([(0, 1, 0), (at, 1, a), (1, 1, 0)]),
                 CGPoint(x: x, y: rows.lowerBound), CGPoint(x: x, y: rows.upperBound))
            ctx.restoreGState()
        }
    }

    // MARK: Glyphs and tracks

    private struct Glyph { let mask: CGImage; let white: Bool }
    private static var glyphs: [Int: Glyph] = [:]

    /// The glyph's face without its drop shadow.
    private static func glyph(_ i: Int) -> Glyph? {
        if let g = glyphs[i] { return g }
        guard let cg = Nano7Assets.shared.image(i)?.cgImage else { return nil }
        let w = cg.width, h = cg.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        var sum = 0.0, count = 0.0
        let mask: CGImage? = px.withUnsafeMutableBytes { buf in
            guard let c = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            c.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            let q = buf.bindMemory(to: UInt8.self)
            for k in stride(from: 0, to: q.count, by: 4) {
                let a = Double(q[k + 3]) / 255
                let v = a > 0 ? Double(max(q[k], q[k + 1], q[k + 2])) / 255 / a : 0
                let m = a * smooth(0.25, 0.5, v)
                if m > 0.8 { sum += Double(min(q[k], q[k + 1], q[k + 2])) / 255 / a; count += 1 }
                let o = UInt8(clamp(m, 0, 1) * 255)
                q[k] = o; q[k + 1] = o; q[k + 2] = o; q[k + 3] = o
            }
            var grey = [UInt8](repeating: 0, count: w * h)
            for k in 0..<(w * h) { grey[k] = q[k * 4] }
            guard let prov = CGDataProvider(data: Data(grey) as CFData) else { return nil }
            return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w,
                           space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
                           provider: prov, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        }
        guard let mask else { return nil }
        let g = Glyph(mask: mask, white: count > 0 && sum / count > 0.9)
        glyphs[i] = g
        return g
    }

    /// Draws an image upright in a y-down context.
    static func image(_ img: CGImage, in r: CGRect, _ ctx: CGContext) {
        ctx.saveGState()
        ctx.translateBy(x: r.minX, y: r.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(img, in: CGRect(origin: .zero, size: r.size))
        ctx.restoreGState()
    }

    private static func icon(_ i: Int, size: CGSize, at o: CGPoint, pose p: Nano7MetalPose, in ctx: CGContext) {
        guard let g = glyph(i) else { return }
        let e = p.presence
        let b = CGRect(origin: .zero, size: size)
        // Each glyph leans the way its key does.
        let across = clamp((o.x + size.width / 2 - 120) / 80)
        let lv = level(p, nx: across * 1.1, ny: abs(across) < 0.4 ? 1.0 : 0.5)
        clip(ctx, b, g.mask)
        let at = clamp(0.5 + p.y * 0.28, 0.2, 0.8)
        let a = CGPoint(x: b.midX - p.x * b.width * 0.45, y: b.height * 0.12)
        let z = CGPoint(x: b.midX + p.x * b.width * 0.45, y: b.height * 0.88)
        if g.white {
            // White can only fall into shade: the far side and unlit glyphs dim.
            let dim = (0.12 + 0.30 * max(0, -lv) - 0.10 * max(0, lv)) * e
            fill(ctx, gradient([(0, 0, dim * 0.3), (at, 0, dim * 0.1), (1, 0, dim * 1.5)]), a, z)
        } else {
            let hi = (0.30 + 0.45 * max(0, lv)) * e
            let lo = (0.16 + 0.26 * max(0, -lv)) * e
            fill(ctx, gradient([(0, 0, lo * 0.5), (max(0.02, at - 0.3), 1, 0), (at, 1, hi),
                                (min(0.97, at + 0.04), 1, hi * 0.5), (min(0.98, at + 0.3), 0, lo * 0.6), (1, 0, lo)]), a, z)
        }
    }

    private static func track(fill f: Double, width w: Double, pose p: Nano7MetalPose, in ctx: CGContext) {
        let e = p.presence
        let b = CGRect(x: 0.5, y: 1, width: w - 1, height: 8)
        ctx.addPath(CGPath(roundedRect: b, cornerWidth: 4, cornerHeight: 4, transform: nil))
        ctx.clip()
        let centre = w * (0.5 - p.x * 0.55)
        let half = w * 0.22
        let lv = level(p, nx: 0.3, ny: 0.9)
        for filled in [true, false] {
            let r = filled ? CGRect(x: 0, y: 0, width: max(0, f), height: 10) : CGRect(x: f, y: 0, width: max(0, w - f), height: 10)
            guard r.width > 0 else { continue }
            ctx.saveGState()
            ctx.clip(to: r)
            let base = filled ? (lv >= 0 ? lv * 0.12 : lv * 0.2) - 0.05 : (lv >= 0 ? lv * 0.07 : lv * 0.16)
            let row = clamp(0.6 - p.y * 0.3, 0.25, 0.85)
            fill(ctx, lit([(0, base - 0.08), (row, base + 0.08), (1, base - 0.06)], gain: e, shade: 1.4),
                 CGPoint(x: 0, y: 1), CGPoint(x: 0, y: 9))
            let peak = (filled ? 0.45 : 0.2) * e
            ctx.drawLinearGradient(gradient([(0, 1, 0), (0.5, 1, peak), (1, 1, 0)]),
                                   start: CGPoint(x: centre - half, y: 0), end: CGPoint(x: centre + half, y: 0), options: [])
            ctx.restoreGState()
        }
    }
}

// MARK: - The turned body

/// Relights the captured screen while the 3D body turns: the difference between the light
/// now and the light in the capture is added to it, sparing the text over the panels, and
/// the knobs are drawn anew. The light is soft, so it is drawn at a lower resolution.
@MainActor
final class Nano7MetalRelight {
    let width: Int, height: Int
    private let parts: [Nano7MetalPlaced]
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let fixed: [MTLTexture]
    private let panels: Layer, controls: Layer, knobs: Layer
    private let out: MTLTexture
    private var last: MTLCommandBuffer?

    private struct Layer {
        let ctx: CGContext
        let texture: MTLTexture
        let bounds: CGRect
    }

    private static var shared: (MTLDevice, MTLCommandQueue, MTLComputePipelineState)?

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;
    kernel void relight(texture2d<float, access::read> cap [[texture(0)]],
                        texture2d<float, access::read> ref [[texture(1)]],
                        texture2d<float> p0 [[texture(2)]],
                        texture2d<float> k0 [[texture(3)]],
                        texture2d<float> p1 [[texture(4)]],
                        texture2d<float> k1 [[texture(5)]],
                        texture2d<float, access::read> top [[texture(6)]],
                        texture2d<float, access::write> dst [[texture(7)]],
                        uint2 id [[thread_position_in_grid]]) {
        if (id.x >= dst.get_width() || id.y >= dst.get_height()) return;
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        float2 uv = (float2(id) + 0.5) / float2(dst.get_width(), dst.get_height());
        float3 c = cap.read(id).rgb;
        float4 r = ref.read(id);
        float4 a = p0.sample(s, uv), b = p1.sample(s, uv);
        float3 o = c;
        if (r.a > 0.75) {
            float3 was = a.rgb + r.rgb * (1 - a.a);
            float3 now = b.rgb + r.rgb * (1 - b.a);
            float3 e = abs(c - was);
            float w = 1 - smoothstep(0.07, 0.30, max(e.r, max(e.g, e.b)));
            o = c + (now - was) * w;
        } else if (r.a > 0.25) {
            float3 under = clamp((c - a.rgb) / max(0.2, 1 - a.a), 0.0, 1.0);
            float3 now = b.rgb + under * (1 - b.a);
            o = mix(now, c, smoothstep(0.62, 0.8, min(c.r, min(c.g, c.b))));
        }
        float4 m = k0.sample(s, uv), n = k1.sample(s, uv);
        if (m.a > 0 || n.a > 0) {
            float3 under = clamp((o - m.rgb) / max(0.2, 1 - m.a), 0.0, 1.0);
            o = n.rgb + under * (1 - n.a);
        }
        float4 t = top.read(id);
        dst.write(float4(t.rgb + clamp(o, 0.0, 1.0) * (1 - t.a), 1), id);
    }
    """

    init?(capture: CGImage, parts: [Nano7MetalPlaced], pose: Nano7MetalPose, canvasWidth: Double = 240) {
        guard !parts.isEmpty else { return nil }
        if Self.shared == nil, let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue(),
           let lib = try? d.makeLibrary(source: Self.source, options: nil), let f = lib.makeFunction(name: "relight"),
           let s = try? d.makeComputePipelineState(function: f) {
            Self.shared = (d, q, s)
        }
        guard let (d, q, s) = Self.shared else { return nil }
        let aspect = Double(capture.height) / Double(capture.width)
        func layer(_ k: Double) -> Layer? {
            let w = Int((canvasWidth * k).rounded()), h = Int((Double(w) * aspect).rounded())
            let t = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false)
            t.usage = [.shaderRead, .shaderWrite]
            t.storageMode = .shared
            guard let tex = d.makeTexture(descriptor: t),
                  let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                    space: Nano7MetalPainter.space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return nil }
            let kk = Double(w) / canvasWidth
            c.translateBy(x: 0, y: CGFloat(h))
            c.scaleBy(x: kk, y: -kk)
            return Layer(ctx: c, texture: tex, bounds: CGRect(x: 0, y: 0, width: canvasWidth, height: Double(h) / kk))
        }
        let full = min(Double(capture.width) / canvasWidth, 3)
        guard let cap = layer(full), let ref = layer(full), let p0 = layer(1), let k0 = layer(1.5),
              let p1 = layer(1), let k1 = layer(1.5), let top = layer(full), let o = layer(full) else { return nil }
        width = o.texture.width; height = o.texture.height
        queue = q; pipeline = s
        fixed = [cap.texture, ref.texture, p0.texture, k0.texture]
        panels = p1; controls = k1; knobs = top; out = o.texture
        self.parts = parts.sorted { (a: Nano7MetalPlaced, b: Nano7MetalPlaced) in a.part.order < b.part.order }

        Nano7MetalPainter.image(capture, in: cap.bounds, cap.ctx)
        Self.upload(cap)
        for p in self.parts {
            guard case .panel(let panel) = p.part else { continue }
            let b = Nano7MetalPainter.backing(panel)
            let c = ref.ctx
            Self.place(p, c) {
                c.clip(to: b.rect)
                if b.opaque, let i = b.image, let img = Nano7Assets.shared.image(i), let cg = img.cgImage {
                    Nano7MetalPainter.image(cg, in: CGRect(origin: .zero, size: img.size), c)
                } else {
                    c.setFillColor(CGColor(gray: 0, alpha: 0.5))
                    c.fill(b.rect)
                }
            }
        }
        Self.upload(ref)
        paint(p0, pose, 0...0)
        paint(k0, pose, 1...2)
        Self.upload(top)
    }

    private static func place(_ p: Nano7MetalPlaced, _ ctx: CGContext, _ body: () -> Void) {
        ctx.saveGState()
        if p.turned {
            ctx.translateBy(x: p.frame.maxX, y: p.frame.minY)
            ctx.rotate(by: .pi / 2)
        } else {
            ctx.translateBy(x: p.frame.minX, y: p.frame.minY)
        }
        body()
        ctx.restoreGState()
    }

    private static func upload(_ l: Layer, rows: Range<Int>? = nil) {
        guard let data = l.ctx.data else { return }
        let w = l.texture.width, r = rows ?? 0..<l.texture.height
        guard !r.isEmpty else { return }
        l.texture.replace(region: MTLRegionMake2D(0, r.lowerBound, w, r.count), mipmapLevel: 0,
                          withBytes: data + r.lowerBound * w * 4, bytesPerRow: w * 4)
    }

    private func paint(_ l: Layer, _ pose: Nano7MetalPose, _ orders: ClosedRange<Int>) {
        let k = Double(l.texture.width) / l.bounds.width
        for p in parts where orders.contains(p.part.order) {
            l.ctx.clear(p.frame.insetBy(dx: -1, dy: -1))
        }
        for p in parts where orders.contains(p.part.order) {
            Self.place(p, l.ctx) {
                Nano7MetalPainter.draw(p.part, size: p.size, at: p.frame.origin, pose: p.turned ? pose.turned : pose, in: l.ctx)
            }
        }
        for p in parts where orders.contains(p.part.order) {
            let a = max(0, Int((p.frame.minY - 1) * k)), b = min(l.texture.height, Int((p.frame.maxY + 1) * k) + 1)
            if a < b { Self.upload(l, rows: a..<b) }
        }
    }

    /// Encodes the relit screen into `target` (same size, 8-bit RGBA).
    func render(_ pose: Nano7MetalPose, into make: (MTLCommandBuffer) -> MTLTexture) {
        last?.waitUntilCompleted()
        paint(panels, pose, 0...0)
        paint(controls, pose, 1...2)
        paint(knobs, pose, 3...3)
        guard let cb = queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { return }
        enc.setComputePipelineState(pipeline)
        for (i, t) in (fixed + [panels.texture, controls.texture, knobs.texture, out]).enumerated() { enc.setTexture(t, index: i) }
        enc.dispatchThreads(MTLSize(width: width, height: height, depth: 1), threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        enc.endEncoding()
        let target = make(cb)
        if let blit = cb.makeBlitCommandEncoder() {
            blit.copy(from: out, to: target)
            blit.endEncoding()
        }
        cb.commit()
        last = cb
    }
}

#Preview {
    HStack { Nano7MetalKnob(style: .scrubber); Nano7MetalKnob(style: .volume) }
        .scaleEffect(5).padding(120).background(.black)
}
