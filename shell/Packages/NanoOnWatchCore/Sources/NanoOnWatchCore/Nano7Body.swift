import CoreGraphics
import Foundation

// The 3D iPod nano (7th generation) body on the iPhone: dimensions, where the body
// and its 240x432 screen sit on the iPhone screen, the camera that makes the 3D
// front line up with the native screen on top of it, the drag that turns the body,
// the tilt that moves the reflections, the colours, and the side keys that follow
// the iPhone's volume buttons. Sources: docs/NANO7-PHONE-SKIN.md, "階段 C".

// MARK: - Dimensions

/// The body in millimetres. Front view, x to the right, y up, z out of the glass;
/// the origin is the body's centre.
///
/// Official (Apple tech specs, support.apple.com/112039): 76.5 x 39.6 x 5.4 mm, a
/// 2.5-inch 240x432 display at 202 ppi. The rest is measured on Apple's orthographic
/// tech-specs pictures (2012 "specs_dimensions" front and side, "specs_external_buttons",
/// the 2015 line drawings), Apple press pictures, iFixit teardown photos and Wikimedia
/// Commons photos; each value's source is in docs/NANO7-PHONE-SKIN.md, "階段 D".
/// Nothing comes from Apple CAD or a 3D model file.
public enum Nano7BodySpec {
    public static let height = 76.5
    public static let width = 39.6
    public static let depth = 5.4
    /// The long sides are full half-rounds (radius = half the thickness): Apple's 2015
    /// bottom-edge drawing is a stadium, so are iFixit's end-on photos.
    public static let sideRadius = depth / 2
    /// The flat top and bottom ends meet the front and back faces with this round-over.
    public static let endRound = 0.5
    /// Plan-view corner radius (front view, where a long side meets an end).
    public static let planCorner = 0.6

    /// The active display: 240 and 432 pixels at 202 ppi.
    public static let displayWidth = 240.0 / 202.0 * 25.4
    public static let displayHeight = 432.0 / 202.0 * 25.4
    /// Display top below the body's top edge (photo).
    public static let displayTop = 5.5
    /// The black mask around the display (Apple's front picture: 31.1 wide; ends 0.4 past the display).
    public static let maskWidth = 31.1
    public static let maskHeight = 55.1
    /// The front glass: centred, an aluminium band around it (Apple front picture:
    /// 1.95 at the sides, 2.45 at the ends).
    public static let glassWidth = 35.5
    public static let glassHeight = 71.6
    public static let glassCorner = 2.8
    /// Glass top: flush with the aluminium face (a hair above it, for the depth buffer);
    /// its edge eased by `glassEdge`.
    public static let glassTop = depth / 2 + 0.02
    public static let glassEdge = 0.18

    /// The Home key (Apple front picture): 9.0 across, centre 9.1 above the bottom
    /// edge; the printed ring is 0.44 of the key (phase B measurement). The face is a
    /// shallow dish; a dark gap separates it from the glass.
    public static let homeDiameter = 9.0
    public static let homeFromBottom = 9.1
    public static let homeRing = 0.44
    public static let homeRingLine = 0.035
    public static var homeKeyRadius: Double { homeDiameter / 2 - homeGap }
    public static let homeGap = 0.1
    public static let homeDish = 0.3
    public static var homeKeyTop: Double { glassTop - 0.01 }

    /// The left side key (Apple side picture): one capsule from 5.7 to 34.2 mm below the
    /// top edge, 2.9 across the half-round, centred on it; "+" near the top, "−" near the
    /// bottom, play/pause a pocket in the middle (13.4 to 26.6) with round ends and a
    /// short, steep wall (Apple's side pictures; Formline's line art draws the same
    /// one-piece key with the play key in its middle).
    public struct SideKey: Sendable {
        public let start = 5.7, end = 34.2, width = 2.9, rise = 0.22, bevel = 0.22
        /// The middle (play/pause) segment: a pill `scoopDepth` lower, `scoopInset` in
        /// from the key's long edges, its ends round. Body polish 2 (the user's crop of
        /// Apple's 2012 silver side picture): the top end is a spoon, not a step: the face
        /// dips from the "+" segment's edge into the pill along a dish `scoopSpoonLength`
        /// half widths long (depth `1 - e^scoopSpoon`, e running from 1 on the rim to 0
        /// at the dish's foot), so it shows as a dark half disc lighter towards its foot. The
        /// rise to "−" is short (`scoopRampBottom`, an S-curve whose upper roll catches
        /// the light), the sides short (`scoopRampSide`).
        /// `scoopDepth` stays under the key's `rise`: the key is not cut into the housing,
        /// so a deeper floor sinks under the housing's own surface and disappears (up to
        /// body polish 1 it was 0.26, and the play/pause floor seen in the renders was the
        /// housing).
        public let scoopStart = 13.4, scoopEnd = 26.6, scoopDepth = 0.19, scoopInset = 0.3
        public let scoopSpoon = 2.6, scoopRampBottom = 0.55, scoopRampSide = 0.3
        /// The spoon's length along the key, in the pill's half widths (Apple's side
        /// pictures: the dark half disc is taller than the round end).
        public let scoopSpoonLength = 1.6
        public let plusAt = 9.7, minusAt = 30.1
    }
    public static let sideKey = SideKey()
    /// Dark gap around the edge keys.
    public static let keyGap = 0.08
    /// Polished chamfer round each key's slot, outside the gap (Apple's 2012 design
    /// pictures of the ends and the side; the iFixit top photo shows it as a bright band
    /// about a fiftieth of the sleep key's length, 0.16).
    public static let keyChamfer = 0.16

    /// Top end: Sleep/Wake, a capsule at the right (Apple front picture and iFixit top
    /// photo: 10.4 to 18.8 mm right of centre, 0.3 proud). 2.6 high: Apple's 2012
    /// design_silver picture of the top end, 24 px of a 78 px long key (8.6 at its
    /// scale), against 2.3 read earlier off the iFixit photo.
    public struct SleepKey: Sendable {
        public let centreX = 14.6, length = 8.4, height = 2.6, rise = 0.3, bevel = 0.2
    }
    public static let sleepKey = SleepKey()

    /// Bottom end, headphone jack at the left (iFixit end photo, Apple 2015 drawing):
    /// a bright metal ring 3.6 across round a 2.9 hole, nearly concentric with the
    /// left half-round.
    public struct Jack: Sendable {
        public let centreX = -17.3, ring = 3.6, hole = 2.9
    }
    public static let jack = Jack()

    /// Bottom end, Lightning at the right (iFixit end photo): a dark metal bezel 8.5 x 3.1
    /// round a 7.4 x 2.1 opening, centred 14.5 right of centre.
    public struct Lightning: Sendable {
        public let centreX = 14.5, bezelLength = 8.5, bezelHeight = 3.1, openingLength = 7.4, openingHeight = 2.1
    }
    public static let lightning = Lightning()

    /// A port cut into the bottom end (階段 F): its outline on the end face is a capsule
    /// (a circle when `hl == hw`), `hl` half long, `hw` half high, centred `centreX`
    /// across the end. A polished 45° chamfer `chamfer` wide, rounded over at both edges
    /// by `round`, leads into a cavity `depth` deep. The jack's cavity steps in by
    /// `shelf` at `shelfDepth` (the front of its inner sleeve).
    public struct Port: Sendable {
        public let centreX, hl, hw, chamfer, depth: Double
        public var shelf = 0.0, shelfDepth = 0.0
        public var round = 0.08
        /// The opening at the chamfer's foot.
        public var openHL: Double { hl - chamfer }
        public var openHW: Double { hw - chamfer }
        /// How far the chamfer (with its rounded edges) reaches below the end face.
        public var chamferDepth: Double {
            let b = Double.pi / 4
            let line = (chamfer - round * sin(b) - round * (1 - sin(b))) / cos(b)
            return round * (1 - cos(b)) + line * sin(b) + round * cos(b)
        }
    }
    /// Jack: chamfer from the 3.6 ring to the 2.9 hole; the sleeve's front 0.7 in, 0.25
    /// inside the hole (Apple's 2012 bottom picture: a bright ring, a dark gap, a grey
    /// ring, black). Lightning: chamfer from the 8.5 x 3.1 bezel to the opening, the
    /// cavity 4 deep with the connector's tongue in it.
    public static let jackPort = Port(centreX: jack.centreX, hl: jack.ring / 2, hw: jack.ring / 2,
                                      chamfer: (jack.ring - jack.hole) / 2, depth: 5.0, shelf: 0.25, shelfDepth: 0.7)
    public static let lightningPort = Port(centreX: lightning.centreX, hl: lightning.bezelLength / 2,
                                           hw: lightning.bezelHeight / 2,
                                           chamfer: (lightning.bezelHeight - lightning.openingHeight) / 2, depth: 4.0)
    /// The Lightning tongue: 6.0 long, 1.5 thick, its front 1.2 inside the end face
    /// (Apple's 2012 bottom picture, design_silver: the grey insert spans about 0.82 of
    /// the opening's length and 0.75 of its height, a dark gap all round it; set back so
    /// the port reads recessed).
    public struct Tongue: Sendable {
        public let length = 6.0, thickness = 1.5, front = 1.2
    }
    public static let tongue = Tongue()
    /// Its contacts: one row of eight along the side towards the front glass, 0.57 apart
    /// centre to centre (measured on Apple's 2012 bottom picture: 45 px apart on a 590 px
    /// opening, against the opening's 7.5), each 0.12 wide (body polish 2: Apple's picture
    /// and the iPhone SE model draw them as thin ticks, not pads), standing 0.04 proud of
    /// the face, 1.0 long from the front edge and wrapping 0.3 round it, so end-on they
    /// are a row of thin ticks along the tongue's upper edge.
    public struct Contacts: Sendable {
        public let count = 8, pitch = 0.57, width = 0.12, proud = 0.04, length = 1.0, wrap = 0.3
    }
    public static let contacts = Contacts()
    /// The dark line between the front glass and the aluminium: from 0.03 to 0.11 inside
    /// the glass outline, just above the aluminium face (Apple's front pictures).
    public static let gasketInset = 0.03, gasketWidth = 0.08

    /// Back: the antenna window, 18.6 wide, centred, 6.3 up the back from the bottom
    /// edge with rounded top corners, round the edge and up the bottom end to 1.5 mm
    /// in front of the middle (iFixit end photo: it stops 1.2 short of the front).
    /// The Apple logo and "iPod" text areas are left plain.
    public struct Antenna: Sendable {
        public let width = 18.6, backHeight = 6.3, cornerRadius = 1.0, bottomTo = 1.5, endCornerRadius = 0.6
    }
    public static let antenna = Antenna()

    /// Display centre relative to the body centre.
    public static var displayCentre: CGPoint {
        CGPoint(x: 0, y: height / 2 - displayTop - displayHeight / 2)
    }

    /// Home key centre relative to the body centre.
    public static var homeCentre: CGPoint {
        CGPoint(x: 0, y: -height / 2 + homeFromBottom)
    }
}

// MARK: - Layout on the iPhone

/// Where the body, its screen and its Home key sit on the iPhone screen, in points.
///
/// The body is as large as fits with `sideMargin` left and right and `endMargin`
/// above and below inside the safe area, centred. The nano screen is the display
/// rect: 240x432 canvas units scaled by `canvasScale`, its origin on a device pixel.
public struct Nano7BodyLayout: Equatable, Sendable {
    public static let sideMargin = 10.0
    public static let endMargin = 8.0

    /// Points per millimetre.
    public let ptPerMM: Double
    public let bodyFrame: CGRect
    public let displayFrame: CGRect
    public let homeCentre: CGPoint
    public let homeDiameter: Double

    public init(screenSize: CGSize, safeTop: Double = 0, safeBottom: Double = 0, displayScale: Double = 3,
                maxPointsPerMM: Double? = nil) {
        let w = max(1, Double(screenSize.width))
        let h = max(1, Double(screenSize.height))
        let top = max(0, safeTop)
        let usable = max(1, h - top - max(0, safeBottom))
        var k = max(0.1, min((w - 2 * Self.sideMargin) / Nano7BodySpec.width,
                             (usable - 2 * Self.endMargin) / Nano7BodySpec.height))
        if let maxPointsPerMM { k = min(k, max(0.1, maxPointsPerMM)) }
        ptPerMM = k
        let px = max(1, displayScale)
        func snap(_ v: Double) -> Double { (v * px).rounded() / px }
        // The display drives everything: put its origin on a device pixel, then
        // derive the body from it, so the two never disagree.
        let bodyMidY = top + usable / 2
        let dc = Nano7BodySpec.displayCentre
        let dw = Nano7BodySpec.displayWidth * k
        let dh = Nano7BodySpec.displayHeight * k
        let dx = snap(w / 2 - dw / 2)
        let dy = snap(bodyMidY - dc.y * k - dh / 2)
        displayFrame = CGRect(x: dx, y: dy, width: dw, height: dh)
        let bodyCentre = CGPoint(x: dx + dw / 2 - dc.x * k, y: dy + dh / 2 + dc.y * k)
        bodyFrame = CGRect(x: bodyCentre.x - Nano7BodySpec.width * k / 2,
                           y: bodyCentre.y - Nano7BodySpec.height * k / 2,
                           width: Nano7BodySpec.width * k, height: Nano7BodySpec.height * k)
        let hc = Nano7BodySpec.homeCentre
        homeCentre = CGPoint(x: bodyCentre.x + hc.x * k, y: bodyCentre.y - hc.y * k)
        homeDiameter = Nano7BodySpec.homeDiameter * k
    }

    /// Screen points per canvas unit (the display is exactly 240 units wide).
    public var canvasScale: Double { displayFrame.width / Nano7PhoneCanvas.canvasWidth }

    public var bodyCentre: CGPoint { CGPoint(x: bodyFrame.midX, y: bodyFrame.midY) }

    /// A screen point in body millimetres (front view, y up).
    public func toBody(_ p: CGPoint) -> CGPoint {
        CGPoint(x: (p.x - bodyFrame.midX) / ptPerMM, y: (bodyFrame.midY - p.y) / ptPerMM)
    }

    /// A touch here turns the body: on the body, but not on the screen or the Home key.
    public func isBezel(_ p: CGPoint) -> Bool {
        guard bodyFrame.contains(p), !displayFrame.contains(p) else { return false }
        let dx = p.x - homeCentre.x, dy = p.y - homeCentre.y
        return dx * dx + dy * dy > (homeDiameter / 2) * (homeDiameter / 2)
    }
}

// MARK: - Camera

/// A pinhole camera on the body's axis that puts the 3D display exactly on the
/// layout's display rect when the body faces front. A perspective camera with a
/// vertical field of view `fov` over a view `viewSize` projects the plane at
/// distance L with `viewHeight / (2 L tan(fov/2))` points per millimetre; L is
/// chosen to give `ptPerMM` at the display plane, and the camera is shifted so the
/// body centre lands on the layout's body centre.
public struct Nano7BodyCamera: Equatable, Sendable {
    /// Narrow, so the body looks like an object held at arm's length (little
    /// perspective when it turns).
    public static let fieldOfView = 20.0
    /// The display plane: just above the glass top.
    public static let displayZ = Nano7BodySpec.glassTop + 0.01

    public let viewSize: CGSize
    /// Camera position in body millimetres; it looks straight down -z.
    public let position: (x: Double, y: Double, z: Double)

    public static func == (a: Self, b: Self) -> Bool {
        a.viewSize == b.viewSize && a.position == b.position
    }

    public init(layout: Nano7BodyLayout, viewSize: CGSize) {
        self.viewSize = viewSize
        let k = layout.ptPerMM
        let t = tan(Self.fieldOfView / 2 * .pi / 180)
        let distance = Double(viewSize.height) / (2 * k * t)
        let c = layout.bodyCentre
        position = ((Double(viewSize.width) / 2 - c.x) / k,
                    (c.y - Double(viewSize.height) / 2) / k,
                    Self.displayZ + distance)
    }

    /// Where a body point (millimetres, body facing front) lands in the view.
    public func project(x: Double, y: Double, z: Double) -> CGPoint {
        let t = tan(Self.fieldOfView / 2 * .pi / 180)
        let depth = position.z - z
        let s = Double(viewSize.height) / (2 * depth * t)
        return CGPoint(x: Double(viewSize.width) / 2 + (x - position.x) * s,
                       y: Double(viewSize.height) / 2 - (y - position.y) * s)
    }
}

// MARK: - Turning the body

/// Dragging on the body's rim turns it; letting go springs it back to the front.
///
/// A drag the body's width across turns it half way round (to the back); up and
/// down tilts it at most `maxPitch`. The return is a damped spring, interruptible:
/// a new drag starts from wherever the body is.
public struct Nano7Orbit: Equatable, Sendable {
    public static let maxPitch = 40.0
    public static let maxYaw = 180.0
    /// Spring: period and damping ratio (a little overshoot, settles in about 0.6 s).
    public static let response = 0.45
    public static let dampingRatio = 0.78
    /// Below these the body is at rest facing front.
    public static let restAngle = 0.05
    public static let restSpeed = 2.0

    public private(set) var yaw = 0.0
    public private(set) var pitch = 0.0
    public private(set) var yawSpeed = 0.0
    public private(set) var pitchSpeed = 0.0
    public private(set) var isDragging = false
    private var startYaw = 0.0
    private var startPitch = 0.0

    public init() {}

    /// True when the body faces front and nothing moves: the native screen is shown.
    public var isFront: Bool { !isDragging && yaw == 0 && pitch == 0 && yawSpeed == 0 && pitchSpeed == 0 }

    public mutating func begin() {
        isDragging = true
        startYaw = yaw
        startPitch = pitch
        yawSpeed = 0
        pitchSpeed = 0
    }

    /// `translation` in points since `begin`, `bodyWidth` in points.
    public mutating func drag(dx: Double, dy: Double, bodyWidth: Double) {
        if !isDragging { begin() }
        let perPoint = Self.maxYaw / max(1, bodyWidth)
        yaw = min(Self.maxYaw, max(-Self.maxYaw, startYaw + dx * perPoint))
        pitch = min(Self.maxPitch, max(-Self.maxPitch, startPitch - dy * perPoint))
    }

    public mutating func end() {
        isDragging = false
    }

    /// Advances the spring back to the front by `dt` seconds. Returns whether it is
    /// still moving (keep the display link running).
    @discardableResult
    public mutating func step(dt: Double) -> Bool {
        guard !isDragging else { return false }
        let omega = 2 * Double.pi / Self.response
        let k = omega * omega
        let c = 2 * Self.dampingRatio * omega
        // Semi-implicit Euler in small sub-steps: stable for any frame time.
        var remaining = max(0, min(dt, 0.1))
        while remaining > 0 {
            let h = min(remaining, 1.0 / 240)
            yawSpeed += (-k * yaw - c * yawSpeed) * h
            pitchSpeed += (-k * pitch - c * pitchSpeed) * h
            yaw += yawSpeed * h
            pitch += pitchSpeed * h
            remaining -= h
        }
        if abs(yaw) < Self.restAngle, abs(pitch) < Self.restAngle,
           abs(yawSpeed) < Self.restSpeed, abs(pitchSpeed) < Self.restSpeed {
            yaw = 0; pitch = 0; yawSpeed = 0; pitchSpeed = 0
            return false
        }
        return true
    }

    /// For still pictures: the body held at an angle.
    public static func posed(yaw: Double, pitch: Double) -> Nano7Orbit {
        var o = Nano7Orbit()
        o.yaw = min(maxYaw, max(-maxYaw, yaw))
        o.pitch = min(maxPitch, max(-maxPitch, pitch))
        o.isDragging = true
        return o
    }
}

// MARK: - Tilt

/// The reflections follow small tilts of the iPhone. Input is the gravity vector in
/// device coordinates (CoreMotion); the output `x`, `y` in -1...1 is the tilt away
/// from a reference that slowly follows how the iPhone is held, so holding it still
/// at any angle settles back to 0 (and the body stops redrawing).
public struct Nano7Tilt: Equatable, Sendable {
    /// Gravity change (in g) that gives the full effect (about 17°).
    public static let span = 0.3
    /// Seconds for the reference to follow the way the iPhone is held.
    public static let followTime = 2.5
    /// Output smaller than this is 0; output moves in steps of `step` (no redraw for
    /// sensor noise).
    public static let deadband = 0.03
    public static let step = 0.02

    public private(set) var x = 0.0
    public private(set) var y = 0.0
    private var reference: (x: Double, y: Double)?

    public init() {}

    public static func == (a: Self, b: Self) -> Bool { a.x == b.x && a.y == b.y }

    /// Returns true when `x` or `y` changed (redraw).
    public mutating func update(gravityX gx: Double, gravityY gy: Double, dt: Double) -> Bool {
        guard gx.isFinite, gy.isFinite else { return false }
        guard var r = reference else {
            reference = (gx, gy)
            return false
        }
        let a = min(1, max(0, dt) / Self.followTime)
        r.x += (gx - r.x) * a
        r.y += (gy - r.y) * a
        reference = r
        let nx = Self.shape((gx - r.x) / Self.span)
        let ny = Self.shape((gy - r.y) / Self.span)
        let changed = nx != x || ny != y
        x = nx
        y = ny
        return changed
    }

    public mutating func reset() {
        reference = nil
        x = 0
        y = 0
    }

    static func shape(_ v: Double) -> Double {
        let c = min(1, max(-1, v))
        guard abs(c) >= deadband else { return 0 }
        return (c / step).rounded() * step
    }

    /// For still pictures.
    public static func posed(x: Double, y: Double) -> Nano7Tilt {
        var t = Nano7Tilt()
        t.x = shape(x)
        t.y = shape(y)
        return t
    }
}

// MARK: - Colours

/// An sRGB colour, 0–255 per channel.
public struct Nano7RGB: Equatable, Hashable, Sendable {
    public let r: UInt8, g: UInt8, b: UInt8
    public init(_ hex: UInt32) {
        r = UInt8((hex >> 16) & 0xff)
        g = UInt8((hex >> 8) & 0xff)
        b = UInt8(hex & 0xff)
    }

    /// Rec. 709 luma, 0–1.
    public var luma: Double { (0.2126 * Double(r) + 0.7152 * Double(g) + 0.0722 * Double(b)) / 255 }
}

/// The front of a model: white glass with a light Home key, or black glass with a
/// dark key (Slate and Space Gray). Measured on Apple's product images and Wikimedia
/// Commons photos (docs/NANO7-PHONE-SKIN.md, 階段 C, colour sources).
public enum Nano7Front: String, Codable, Sendable {
    case white, black

    public var key: Nano7RGB { self == .white ? Nano7RGB(0xe6e8ec) : Nano7RGB(0x1a1915) }
    /// The ring printed on the key (階段 D, Apple's 2012 "bump" photos, a line through the
    /// key's centre): a light grey line on the dark key (130–147 on 0–45), a slightly
    /// darker line on the light one (229–232 on 239–253).
    public var ring: Nano7RGB { self == .white ? Nano7RGB(0xd5d7db) : Nano7RGB(0x9c9ca0) }
}

public struct Nano7BodyColor: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let year: Int
    public let englishName: String
    public let chineseName: String
    /// Aluminium, flat and evenly lit (mid tone), and its lit highlight.
    public let aluminium: Nano7RGB
    public let highlight: Nano7RGB
    /// The aluminium's base colour for the physically based material, fitted so the
    /// render matches Apple's photo of this colour (mean of the aluminium, linear RGB;
    /// docs 階段 E lists the photo for each, under the RealityKit studio).
    public let base: Nano7RGB
    public let front: Nano7Front
    public let glass: Nano7RGB
    /// Values with no direct measurement of the back (see the document).
    public let inferred: Bool

    public var key: Nano7RGB { front.key }
    public var ring: Nano7RGB { front.ring }
    /// How much lighter (linear factor on `base`) the aluminium seen from the front is
    /// drawn than the back: the sides, ends and keys; the flat back keeps `base`. Apple
    /// lit its 2012 front pictures brighter than its back pictures, and the 2012 colours
    /// whose `base` was fitted to a back (Slate, Pink, Yellow, RED) came out too dark on
    /// the front (docs: body polish). Fitted to the front pictures of Slate, Pink and RED;
    /// Yellow has no front picture and takes Pink's. 1 for the rest.
    public var frontLift: Double {
        switch id {
        case "2012-slate": return 2.0
        case "2012-pink", "2012-yellow": return 2.8
        case "2012-red": return 2.0
        default: return 1
        }
    }
    /// The antenna window on the back: the front glass's colour (inferred).
    public var antenna: Nano7RGB { glass }

    public func name(chinese: Bool) -> String { chinese ? chineseName : englishName }

    /// The same colour with another material base (for calibrating against photos).
    public func withBase(_ b: Nano7RGB) -> Nano7BodyColor {
        Nano7BodyColor(id: id, year: year, englishName: englishName, chineseName: chineseName, aluminium: aluminium,
                       highlight: highlight, base: b, front: front, glass: glass, inferred: inferred)
    }

    static func m(_ year: Int, _ id: String, _ en: String, _ zh: String, _ alu: UInt32, _ hi: UInt32,
                  _ front: Nano7Front, inferred: Bool, base: UInt32? = nil) -> Nano7BodyColor {
        let glass: Nano7RGB = front == .black ? Nano7RGB(0x0b0a09) : year == 2012 ? Nano7RGB(0xf0f5fb) : Nano7RGB(0xf5f8fb)
        return Nano7BodyColor(id: "\(year)-\(id)", year: year, englishName: en, chineseName: zh,
                              aluminium: Nano7RGB(alu), highlight: Nano7RGB(hi), base: Nano7RGB(base ?? alu), front: front,
                              glass: glass, inferred: inferred)
    }

    /// October 2012: eight colours. `aluminium` and `highlight` (階段 C) are the front
    /// rim's top and bottom edges on Apple's "Identify your iPod" image and the side-view
    /// image (inferred). `base` (階段 E) is fitted to Apple's 2012 product pages: the
    /// backs of Slate, Green, Pink and Yellow, the fronts of Purple, Silver and Blue;
    /// (PRODUCT)RED to the back on Apple Store's 2012-ipodnano-product-red image, whose
    /// aluminium also gives its swatch (flat area above the logo and lower down).
    public static let models2012: [Nano7BodyColor] = [
        m(2012, "slate", "Slate", "石板灰", 0x525054, 0x6f6e73, .black, inferred: true, base: 0x1e252d),
        m(2012, "silver", "Silver", "銀色", 0xc4c6c4, 0xe2e4e2, .white, inferred: true, base: 0x8f9291),
        m(2012, "purple", "Purple", "紫色", 0x92548a, 0xb670a9, .white, inferred: true, base: 0x6f4a6d),
        m(2012, "pink", "Pink", "粉紅色", 0xf18a8e, 0xf8bbbe, .white, inferred: true, base: 0x661a1d),
        m(2012, "yellow", "Yellow", "黃色", 0xbec023, 0xdcdd35, .white, inferred: true, base: 0x6e7307),
        m(2012, "green", "Green", "綠色", 0x409462, 0x5fb17d, .white, inferred: true, base: 0x2e7555),
        m(2012, "blue", "Blue", "藍色", 0x2392b8, 0x36a8d3, .white, inferred: true, base: 0x077695),
        m(2012, "red", "(PRODUCT)RED", "(PRODUCT)RED", 0xf53d42, 0xfb4549, .white, inferred: false, base: 0x8a070c),
    ]

    /// July 2015: six colours, measured on the back in Apple's tech-specs image (the
    /// middle of the back; highlight from its upper part). RED's back is inferred.
    /// `base` (階段 E) is fitted to Apple's 2015 photos: the backs of Space Gray, Pink
    /// and Gold, the fronts of Silver, Blue and (PRODUCT)RED.
    public static let models2015: [Nano7BodyColor] = [
        m(2015, "spaceGray", "Space Gray", "太空灰", 0x59595e, 0x6f6f74, .black, inferred: false, base: 0x222327),
        m(2015, "silver", "Silver", "銀色", 0xd3d5d4, 0xe8eae9, .white, inferred: false, base: 0x686b6d),
        m(2015, "gold", "Gold", "金色", 0xe2d0ba, 0xf5e5d0, .white, inferred: false, base: 0xb89f85),
        m(2015, "pink", "Pink", "粉紅色", 0xf43a89, 0xfe4a97, .white, inferred: false, base: 0x84073c),
        m(2015, "blue", "Blue", "藍色", 0x377ed1, 0x4890e5, .white, inferred: false, base: 0x1d4d8f),
        m(2015, "red", "(PRODUCT)RED", "(PRODUCT)RED", 0xd42024, 0xd13945, .white, inferred: true, base: 0x912023),
    ]

    public static let all: [Nano7BodyColor] = models2012 + models2015
    public static let defaultID = "2015-spaceGray"

    /// The colour with `id`, or the default for an unknown or missing id.
    public static func named(_ id: String?) -> Nano7BodyColor {
        all.first { $0.id == id } ?? all.first { $0.id == defaultID }!
    }
}

// MARK: - Side keys following the volume buttons

/// The model's volume keys go down when the iPhone's own volume buttons are pressed.
///
/// iOS gives no button events, only the system volume (`AVAudioSession.outputVolume`).
/// A change while the app is active is read as a button press in its direction;
/// the key stays down `hold` seconds after the last change. iOS gives no release
/// either; a held button first waits, then repeats steps, so `hold` covers the wait
/// before the first repeat (inferred, about 0.45 s). Not presses: the first value, changes
/// while the app is not active (Control Center slider), changes within `routeQuiet`
/// of an audio route change (headphones change the volume), and changes bigger than
/// `maxStep` (anything but a button step of 1/16). At full or zero volume a press
/// changes nothing and cannot be seen.
public struct Nano7VolumeKeys: Equatable, Sendable {
    public enum Key: String, Sendable { case up, down }

    public static let hold = 0.45
    public static let routeQuiet = 0.6
    /// One button step is 1/16 = 0.0625.
    public static let maxStep = 0.07

    private var last: Double?
    private var pressed: Key?
    private var releaseAt = -Double.infinity
    private var quietUntil = -Double.infinity

    public init() {}

    /// The system volume is now `volume` (0–1). Returns the key that went down, if any.
    @discardableResult
    public mutating func volumeChanged(to volume: Double, at t: Double, appActive: Bool) -> Key? {
        defer { last = volume }
        guard let previous = last, appActive, t >= quietUntil else { return nil }
        let delta = volume - previous
        guard abs(delta) > 0.0005, abs(delta) <= Self.maxStep else { return nil }
        let key: Key = delta > 0 ? .up : .down
        pressed = key
        releaseAt = t + Self.hold
        return key
    }

    /// The audio route changed (headphones in or out): ignore volume changes for a while.
    public mutating func routeChanged(at t: Double) {
        quietUntil = t + Self.routeQuiet
    }

    /// The key down at time `t`.
    public func key(at t: Double) -> Key? {
        t < releaseAt ? pressed : nil
    }

    /// When the key that is down goes up (schedule a redraw then).
    public var releaseTime: Double? { pressed == nil ? nil : releaseAt }
}
