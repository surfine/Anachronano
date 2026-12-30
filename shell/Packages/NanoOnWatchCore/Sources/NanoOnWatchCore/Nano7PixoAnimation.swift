import Foundation

// The animation model of the iPod nano 7 OS (Pixo, 1.1.2 / 39A10023), read from the
// decrypted OS image `firmware/osos.dec`. Addresses are virtual (load base 0x08000000,
// file offset = address - 0x08000000 + 0x400). Notes and the parser: run/pixo-anim/.
//
// A screen's transition is data: a `TMap` resource lists, per layer, an in or out
// transition (`T10N`: duration ms, delay ms, curve) that points at an `ANIM` resource
// (which properties move, from where to where, and an optional curve per property).
// The OS turns each property into a node graph: a linear time ramp (0x081e4ac0), an
// optional curve node, and an interpolation from the start value to the end value.

/// A curve number as the OS stores it (the byte at `T10N`+0x18, or a sub-animation's
/// override at +0x10). The switch on it is at 0x081c19a0 and 0x081c17ec.
public enum PixoCurve: UInt8, Equatable, Sendable, CaseIterable {
    /// The value stays at its start until the transition ends (0x081d1624). The OS uses
    /// it to keep the screen underneath still while another screen covers it.
    case hold = 1
    /// value = from + t · (to - from) (0x081ebcae).
    case linear = 2
    /// t' = 1 - (1 - t)^2 (0x081ed216: `powf(1 - t, 2.0)`).
    case quadEaseOut = 3
    /// t' = t^2 (0x0820b31c: `powf(t, 2.0)`).
    case quadEaseIn = 4
    /// Piecewise-linear table of 33 points at 0x0872d64c (0x082264b2): a pop that
    /// overshoots to 1.0518 and settles.
    case popTable = 6
    /// Quadratic Bézier from → from·1.3 → to (0x081c1ac6, factor 0x3fa66666).
    case overshoot = 7

    /// Progress after the curve, for linear progress `t` in 0...1. For `overshoot` it is
    /// the Bézier weight of the end value with a start of 0 and an end of 1.
    public func value(_ t: Double) -> Double {
        let t = min(max(t, 0), 1)
        switch self {
        case .hold: return t < 1 ? 0 : 1
        case .linear: return t
        case .quadEaseOut: return 1 - (1 - t) * (1 - t)
        case .quadEaseIn: return t * t
        case .popTable: return PixoPopTable.value(t)
        case .overshoot:
            // lerp(lerp(a, 1.3a, t), lerp(1.3a, b, t), t) with a = 0, b = 1.
            return t * t
        }
    }

    /// Cubic Bézier control points (x1, y1, x2, y2) that reproduce the curve exactly, for
    /// SwiftUI's `timingCurve`. A quadratic t ↦ y(t) with x(s) = s is the cubic with
    /// control points (1/3, y1) and (2/3, y2) after degree elevation. Nil when no cubic
    /// fits (hold, the table).
    public var cubicControlPoints: (x1: Double, y1: Double, x2: Double, y2: Double)? {
        switch self {
        case .linear: return (1.0 / 3, 1.0 / 3, 2.0 / 3, 2.0 / 3)
        case .quadEaseOut: return (1.0 / 3, 2.0 / 3, 2.0 / 3, 1)
        case .quadEaseIn: return (1.0 / 3, 0, 2.0 / 3, 1.0 / 3)
        case .hold, .popTable, .overshoot: return nil
        }
    }

    /// The y of a cubic Bézier from (0,0) to (1,1) at x. The control x values used here
    /// are 1/3 and 2/3, so x(s) = s and the curve parameter is x itself.
    public static func cubicY(_ c: (x1: Double, y1: Double, x2: Double, y2: Double), at x: Double) -> Double {
        let s = min(max(x, 0), 1), u = 1 - s
        return 3 * u * u * s * c.y1 + 3 * u * s * s * c.y2 + s * s * s
    }
}

/// The pop curve's table (0x0872d64c, 33 (t, value) float pairs, read by 0x082264b2).
public enum PixoPopTable {
    public static let points: [(t: Double, v: Double)] = [
        (0.0, 0.3576), (0.0882, 0.3576), (0.1176, 0.3692), (0.1471, 0.4061), (0.1765, 0.4694),
        (0.2059, 0.5544), (0.2353, 0.6496), (0.2647, 0.7426), (0.2941, 0.8249), (0.3235, 0.8932),
        (0.3529, 0.9473), (0.3824, 0.9883), (0.4118, 1.0179), (0.4412, 1.0374), (0.4706, 1.0484),
        (0.5, 1.0518), (0.5294, 1.038), (0.5588, 1.0251), (0.5882, 1.0129), (0.6176, 1.0018),
        (0.6471, 0.9917), (0.6765, 0.9832), (0.7059, 0.9769), (0.7353, 0.9741), (0.7647, 0.975),
        (0.7941, 0.9774), (0.8235, 0.9808), (0.8529, 0.9849), (0.8824, 0.9892), (0.9118, 0.9933),
        (0.9412, 0.9967), (0.9706, 0.9991), (1.0, 1.0),
    ]

    /// Linear interpolation between the table's points, as 0x082264b2 does.
    public static func value(_ t: Double) -> Double {
        let p = points
        guard t > p[0].t else { return p[0].v }
        for i in 1..<p.count where t <= p[i].t {
            let a = p[i - 1], b = p[i]
            return a.v + (t - a.t) / (b.t - a.t) * (b.v - a.v)
        }
        return p[p.count - 1].v
    }
}

/// One transition: duration and delay in milliseconds as the `T10N` resource stores
/// them (the OS clock counts milliseconds; the ms-to-tick factor at 0x08908b2c is 1),
/// the curve, and the resource it came from.
public struct PixoTiming: Equatable, Sendable {
    public let durationMS: Int
    public let delayMS: Int
    public let curve: PixoCurve
    /// The `T10N` resource ID (0x0dad1856…0x0dad18a2) the values come from.
    public let resource: UInt32

    public init(_ durationMS: Int, _ curve: PixoCurve, delayMS: Int = 0, resource: UInt32) {
        self.durationMS = durationMS
        self.delayMS = delayMS
        self.curve = curve
        self.resource = resource
    }

    /// Reads a 27-byte `T10N` resource as the OS does (0x084ab03c): little-endian words,
    /// duration at +0xc, delay at +0x10, resource ID at +0x8, curve byte at +0x18. A
    /// sub-animation's curve byte (`ANIM` sub +0x10) replaces the curve unless it is 0
    /// (0x083b81aa). Durations are milliseconds: the OS multiplies them by the word at
    /// 0x08908b2c, which is 1.
    public init?(t10n b: [UInt8], subCurve: UInt8 = 0) {
        guard b.count >= 27 else { return nil }
        func word(_ o: Int) -> UInt32 {
            UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24
        }
        guard let curve = PixoCurve(rawValue: subCurve != 0 ? subCurve : b[24]) else { return nil }
        self.init(Int(word(12)), curve, delayMS: Int(word(16)), resource: word(8))
    }

    public var duration: Double { Double(durationMS) / 1000 }
    public var delay: Double { Double(delayMS) / 1000 }

    /// Progress after the curve at `seconds` since the transition was started.
    public func progress(atSeconds seconds: Double) -> Double {
        guard durationMS > 0 else { return 1 }
        return curve.value((seconds - delay) / duration)
    }
}

/// A screen sliding across the 240-px-wide display (ANIM 2, 3, 6, 7: x from ±240 or to
/// ±240), as used for pushes, pops and the Now Playing track list.
public struct PixoSlide: Equatable, Sendable {
    public let timing: PixoTiming
    /// Distance in canvas px (the screen width).
    public let distance: Double

    public init(timing: PixoTiming, distance: Double) {
        self.timing = timing
        self.distance = distance
    }
}

/// List scrolling after a flick (TUIScrollViewEvaluator, 0x082817e4). Velocity is
/// multiplied by `decelerationPerMS` once per millisecond; past an edge it also decays
/// by `edgeDecayPerMS` (the code stores ln 0.99 = -0.01005 at 0x0827f868 and takes exp).
public enum PixoScroll {
    /// Default friction per millisecond (scroll-view constructor, 0x08026e42).
    public static let decelerationPerMS = 0.998
    /// A second rate the OS sets on another scroller (0x08013cac; which screen was not
    /// identified).
    public static let fastDecelerationPerMS = 0.975
    /// Extra decay per millisecond while past the content edge.
    public static let edgeDecayPerMS = 0.99

    /// Velocity (px/ms) after `ms` milliseconds.
    public static func velocity(_ v0: Double, afterMS ms: Double, rate: Double = decelerationPerMS) -> Double {
        v0 * pow(rate, ms)
    }

    /// Distance travelled after `ms` milliseconds: v0 · d · (1 - d^n) / (1 - d).
    public static func distance(_ v0: Double, afterMS ms: Double, rate: Double = decelerationPerMS) -> Double {
        v0 * rate * (1 - pow(rate, ms)) / (1 - rate)
    }
}

/// Jiggle (edit) mode of a Home screen icon, from `TSBItemView` (vtable 0x0879a2f0).
///
/// Turning edit mode on or off has no transition: 0x081b71f0 calls the start method
/// (vtable +0x2ac, 0x081b7798) or the stop method (+0x2b0, 0x081b76c8) directly, and stop
/// removes the three animations and sets rotation and offset back to 0 at once.
///
/// Start sets scale (property 0x13) to 1 and binds three looping keyframe animations
/// (class at 0x08226574, evaluated by 0x082266a0, linear between keyframes through the
/// lerp node 0x081ebcae):
/// - rotation (property 0x10, the property the edit circle turns 90° → 0 with), keyframes
///   −2.02° and +2.02°, 125 ms apart (0x081b79e4);
/// - x and y (properties 4 and 5), four keyframes each, 62 ms apart, each a random whole
///   pixel offset (0x081b7b38, offsets from 0x08130674).
/// All three start at the same random time offset, so each icon swings out of step.
public enum PixoJiggle {
    /// Rotation amplitude in degrees: the floats 0xc00147ae / 0x400147ae (pool 0x081b7af8
    /// and 0x081b7b04).
    public static let angleDegrees = Double(Float(bitPattern: 0x4001_47ae))
    /// Rotation keyframes in order; the loop runs from the last back to the first.
    public static var rotationKeyframes: [Double] { [-angleDegrees, angleDegrees] }
    /// Time from one rotation keyframe to the next (`movs r2, #0x7d` at 0x081b7a92).
    public static let rotationStepMS = 125
    /// Time from one offset keyframe to the next (`movs r4, #0x3e` at 0x081b7c04).
    public static let offsetStepMS = 62
    /// Offset keyframes per axis.
    public static let offsetKeyframeCount = 4

    /// One axis of one offset keyframe (0x08130674 with argument 1):
    /// floor(−0.25 + 2 · (random() % 1000) / 1000 · 0.25). Always −1 or 0.
    public static func offsetComponent(random: Int) -> Int {
        let r = Float(random % 1000) / 1000
        return Int(floor(Float(-0.25) + r * 2 * Float(0.25)))
    }

    /// The time of keyframe 0, in ms: ceil(((random() % 1000) + 1) · 0.2) · 0.05 · 1000
    /// (floats 0x3e4ccccc, 0x3d4ccccd, 0x447a0000 at 0x081b7b08), truncated as the OS's
    /// `vcvt.u32` does. A multiple of 50 from 50 to 10 000.
    public static func startOffsetMS(random: Int) -> Int {
        let k = ceil(Float(random % 1000 + 1) * Float(bitPattern: 0x3e4c_cccc))
        return Int(k * Float(bitPattern: 0x3d4c_cccd) * Float(bitPattern: 0x447a_0000))
    }

    /// The value of a looping keyframe track at `ms` (0x082266a0): keyframe i is at
    /// start + i · step; past the last one the track goes back to the first over one
    /// more step and repeats. Linear between keyframes.
    public static func value(_ keyframes: [Double], stepMS: Int, startMS: Int, atMS ms: Double) -> Double {
        guard keyframes.count > 1, stepMS > 0 else { return keyframes.first ?? 0 }
        let period = Double(keyframes.count * stepMS)
        var t = (ms - Double(startMS)).truncatingRemainder(dividingBy: period)
        if t < 0 { t += period }
        let i = Int(t / Double(stepMS)) % keyframes.count
        let f = (t - Double(i * stepMS)) / Double(stepMS)
        let a = keyframes[i], b = keyframes[(i + 1) % keyframes.count]
        return a + (b - a) * f
    }

    /// Rotation in degrees at `ms`.
    public static func rotation(startMS: Int, atMS ms: Double) -> Double {
        value(rotationKeyframes, stepMS: rotationStepMS, startMS: startMS, atMS: ms)
    }
}

/// A title that scrolls to show all of itself (`TAppleMarqueeView_Base`, vtable
/// 0x087b071c; scroll set up at 0x08275f4a, run by 0x082752a8).
///
/// The OS draws the text, a gap, and the text again, and moves it left by text width +
/// gap, so the copy ends where the text began and the end looks like the start: there is
/// no pause and no jump back. The move is linear (TCAR x, curve 2) on a progress node
/// (0x082553d0) that adds 1 / distance once per display frame, so the text moves one
/// pixel per frame. It starts 17 ms after the call.
public enum PixoMarquee {
    /// Pixels per display frame (0x082752fc: rate = 1.0 / |distance|).
    public static let pxPerFrame = 1.0
    /// Gap between the text and its copy, in widths of the font's space (0x08275f72:
    /// space width · 3 · 2).
    public static let gapSpaces = 6
    /// Gap when the font has no space glyph (`movs r0, #0x18` at 0x08275f7a).
    public static let fallbackGapPX = 24.0
    /// Delay before the move starts (`adds r0, #0x11` at 0x08275352).
    public static let startDelayMS = 17
    /// NOT FROM FIRMWARE. Frames per second of the nano 7's compositor, which turns
    /// `pxPerFrame` into a speed. Inferred from the 17 ms start delay (one 60 Hz frame,
    /// rounded up); the frame rate itself was not found.
    public static let assumedFramesPerSecond = 60.0

    /// How far the text moves: its width plus the gap.
    public static func travel(textWidth: Double, gap: Double) -> Double {
        textWidth + gap
    }
}

/// The ON/OFF switch (`TSilverToggleSliderView`, typeinfo 0x087891b8, vtable 0x087b39fc).
///
/// Look (1.1.2 emulator, Settings › General › Date & Time, `run/nano7-phone-a/ref/07`):
/// a 57×33 window at x 172–228 of the screen, 11 below the row's top line. The track
/// `n7_0111` (91×33: 38 blue "ON", knob 38–52, 38 white "OFF"; `n7_0113` I/O for other
/// languages, `n7_0115` Japanese) sits at +3 when on and −38 when off. On top, the caps
/// frame `n7_0117` when on (pixel error 2.6 against the capture) and the knob-left frame
/// `n7_0118` when off (1.4). `n7_0119`–`0121`, `n7_0112` are the pressed looks.
///
/// Slide: the view's slide method (vtable +0x50, 0x082894d6) moves x (property 4, the
/// `movs r2, #4` at 0x08289586) with curve 2, linear (`movs r3, #2` at 0x082895a4),
/// over |distance| × 1000 / 500 ms (`mov.w r1, #500` at 0x0828952a; the multiply by
/// 1000 and divide at 0x08289540–44 and 0x08289608–0c), against a clock read in µs and
/// divided by 1000 (0x08289564–72). So 500 pixels per second, 2 ms per pixel.
public enum Nano7ToggleSlider {
    public static let windowWidth = 57.0
    public static let height = 33.0
    /// Window position inside a grouped row (screen x 172, 11 below the row's line).
    public static let rowX = 172.0
    public static let rowY = 11.0
    public static let trackOffsetOn = 3.0
    public static let trackOffsetOff = -38.0
    /// The knob inside the track bitmap: border to border.
    public static let knobInTrack = 38.0...52.0
    public static let pixelsPerSecond = 500.0

    public static var slideDistance: Double { trackOffsetOn - trackOffsetOff }

    /// The slide between on and off.
    public static var slide: PixoTiming {
        PixoTiming(Int((slideDistance * 1000 / pixelsPerSecond).rounded()), .linear, resource: 0)
    }

    /// Track offset for a switch state.
    public static func trackOffset(on: Bool) -> Double { on ? trackOffsetOn : trackOffsetOff }

    /// The track bitmap for the nano's language: ON/OFF in English, ｵﾝ/ｵﾌ in Japanese,
    /// I/O otherwise (manual MA1624 zh p.50 Bluetooth shows the I/O switch).
    public static func trackBitmap(language: String) -> Int {
        switch language {
        case "en": 111
        case "ja": 115
        default: 113
        }
    }
}
