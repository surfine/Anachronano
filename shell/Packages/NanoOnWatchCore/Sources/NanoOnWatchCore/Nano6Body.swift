import Foundation

// The iPod nano 6 (6th generation, 2010) body: its measured shape.
//
// Sources (docs/NANO6-PHONE-SKIN.md):
// - Apple's NX drawing "IPOD NANO 6TH GEN" of 2010-08-31 (dimensions in millimetres,
//   general tolerance ±0.2): 40.9 × 37.5 × 5.5, 8.8 with the clip, front glass 36.3 × 36.3,
//   display 27.7 × 27.7, clip plate 35.5 × 35.5 with 4× R6.1, 23.0 clip bracket, two
//   Ø3.9 volume buttons at 2.7 and 10.4 from the left end, the 9.1 × 3.9 Sleep/Wake key
//   0.8 from the right end, the 22.1 wide 30-pin connector centred on the bottom end
//   (opening 3.1 high), the Ø4.1 headphone jack at the right.
// - End views: 5.5 across the metal, 0.4 glass projection, keys 0.5 proud.
//   The 6.5 callout belongs to the open clip detail. The 2.3 side margin is
//   measured to the glass, not the centre of the curved end.
// - Apple's connector picture of the bottom end (specs_connector20100901.jpg) for the
//   small visible details. The aperture measures about Ø3.6 and the centre
//   2.63 from the right edge. Keep the drawing's 2.7 centre offset.
//
//// Frame: x right, y up, z out of the front glass; origin at the centre of the
// 40.9 × 37.5 × 5.5 body (the clip sits behind, at -z).

public enum Nano6BodySpec {
    public static let width = 40.9
    public static let height = 37.5
    public static let depth = 5.5
    // A continuous half-round. The key and socket centres are within 0.05 mm
    // of its axis. Only a narrow break at the cut ends interrupts the extrusion.
    public static let shoulderSide = depth / 2
    public static let shoulderEnd = 0.16
    public static let planCorner = shoulderEnd
    /// The body and clip together (Apple's specification: 8.78 mm).
    public static let totalDepth = 8.8

    // The front glass: 36.3 × 36.3, centred (2.3 from each side, 0.6 from the top and
    // bottom). Its corners are 2.3 mm: an arc fitted to the drawing's front view
    // (2.1–2.3) and to the product picture's front view (2.3).
    public static let glassWidth = 36.3
    public static let glassHeight = 36.3
    public static let glassCorner = 2.3
    /// Projection above the metal in the top view.
    public static let glassTop = depth / 2 + 0.4
    public static let glassEdge = 0.18
    public static let glassWall = 0.5

    // The display: 27.7 × 27.7, centred (6.6 from each side, 4.9 from the top and bottom).
    public static let displayWidth = 27.7
    public static let displayHeight = 27.7
    public static var displayCentre: CGPoint { CGPoint(x: 0, y: 0) }

    // The built-in clip on the back: a 35.5 square plate, 4× R6.1, 1.0 from the top and
    // bottom, 2.7 from the sides, held 2.05 off the back by its bracket.
    public static let clipWidth = 35.5
    public static let clipHeight = 35.5
    public static let clipCorner = 6.1
    public static let clipThickness = 0.85
    public static let clipGap = totalDepth - glassTop - depth / 2 - clipThickness
    /// The plate's inner face (towards the body).
    public static var clipInnerZ: Double { -depth / 2 - clipGap }
    /// The plate's outer face (the back of the iPod): the deepest point of the body.
    public static var clipOuterZ: Double { clipInnerZ - clipThickness }
    /// The clip opens up to 15° (the drawing).
    public static let clipOpenMax = 15.0

    public struct Bracket: Sendable {
        /// The bracket between the back and the clip plate (the drawing's 23.0 CLIP).
        /// From the top-end picture: the pivot is under Sleep, the lip under Volume.
        public let width = 5.8, length = 23.0
        public let pivotX = 10.55, lipX = -16.0, lipWidth = 2.1
        public let edge = 0.15
    }
    public static let bracket = Bracket()

    // The keys on the top end: two Ø3.9 volume buttons (2.7 and 10.4 from the left end
    // to their centres) and the 9.1 × 3.9 Sleep/Wake key (0.8 from the right end).
    public struct VolumeKeys: Sendable {
        public let diameter = 3.9
        public let firstCentreX = -width / 2 + 2.7
        public let secondCentreX = -width / 2 + 10.4
        public let rise = 0.5, bevel = 0.2, gap = 0.105, sink = 0.4
    }
    public static let volumeKeys = VolumeKeys()

    public struct SleepKey: Sendable {
        public let length = 9.1, height = 3.9
        public let rightMargin = 0.8
        public let rise = 0.5, bevel = 0.2, gap = 0.105, sink = 0.4
        public var centreX: Double { width / 2 - rightMargin - length / 2 }
    }
    public static let sleepKey = SleepKey()

    /// The keys on the body's top end: the two volume buttons and Sleep/Wake.
    public enum Key: Int, CaseIterable, Sendable {
        case volumeDown
        case volumeUp
        case sleep

        /// The key's centre on the top end face, in body millimetres from the middle.
        public var centreX: Double {
            switch self {
            case .volumeDown: return Nano6BodySpec.volumeKeys.firstCentreX
            case .volumeUp: return Nano6BodySpec.volumeKeys.secondCentreX
            case .sleep: return Nano6BodySpec.sleepKey.centreX
            }
        }

        /// How wide the key is along the top edge, in millimetres.
        public var widthMM: Double {
            switch self {
            case .volumeDown, .volumeUp: return Nano6BodySpec.volumeKeys.diameter
            case .sleep: return Nano6BodySpec.sleepKey.length
            }
        }

        /// How far the key stands above the top face, in millimetres.
        public var riseMM: Double {
            switch self {
            case .volumeDown, .volumeUp: return Nano6BodySpec.volumeKeys.rise
            case .sleep: return Nano6BodySpec.sleepKey.rise
            }
        }

        /// How deep the key reaches across the top face, in millimetres: half
        /// of the face's width. Its front wall is what the front view shows.
        public var depthMM: Double {
            switch self {
            case .volumeDown, .volumeUp: return Nano6BodySpec.volumeKeys.diameter / 2
            case .sleep: return Nano6BodySpec.sleepKey.height / 2
            }
        }
    }

    // The 30-pin dock connector on the bottom end, as Apple's 2010 connector picture
    // shows it (4.74 px/mm): a black plastic insert 21.7 × 2.5 mm with a thin rim round
    // it, a 16.1 × 1.4 slot in it and the pale 15.6 × 0.65 tongue with 30 dark ticks
    // 0.51 mm apart. The insert's centre sits 0.7 mm towards the back of the end face
    // (the jack, by contrast, is on the centreline).
    public struct Dock: Sendable {
        /// The pocket's outline in the end face: the drawing's 22.1 long, its height
        /// the picture's, so that the black plastic floor (the bezel less the lip and
        /// the chamfer) comes out at 21.38 × 2.38, just inside the picture's 21.7 × 2.5.
        public let bezelLength = 22.1, bezelHeight = 3.1
        public let lip = 0.12
        public var recessLength: Double { bezelLength - 2 * lip }
        public var recessHeight: Double { bezelHeight - 2 * lip }
        /// The recess's centre across the end face, towards the back (the picture).
        public let recessCentreB = 0.7
        /// The recess's rounded corners (after Apple's connector picture).
        public let recessCorner = 0.5
        /// How far the recess floor sits in from the end face, and its polished 45°
        /// chamfer (cut into the end face). The black plastic the picture shows is the
        /// floor: recessLength - 2 * chamfer by recessHeight - 2 * chamfer.
        public let recessDepth = 0.42, chamfer = 0.24, chamferRound = 0.08
        public let openingLength = 16.1, openingHeight = 1.4
        /// The slot's and the tongue's small corner radii: in Apple's connector picture
        /// both are near-square rounded rectangles, not capsules.
        public let openingCorner = 0.35, tongueCorner = 0.15
        public let tongueLength = 15.6, tongueHeight = 0.65
        /// The tongue's top above the recess floor (the slot's walls are the recess's
        /// own floor around it).
        public let tongueRise = 0.16
        public let contacts = 30, contactPitch = 0.51, contactWidth = 0.2, contactLength = 0.45
    }
    public static let dock = Dock()

    // The headphone jack on the bottom end, at the right, as Apple's 2010 connector
    // picture shows it: the Ø3.6 bore with a thin light ring out to Ø4.2. The picture
    // puts the bore's centre 2.63 mm from the right end; the drawing's 2.7 is used
    // (docs/NANO6-PHONE-SKIN.md). Cut into the end face: a 45° chamfer from the Ø4.2 ring, the
    // white plastic insert's ring down to the Ø3.6 bore, the sleeve's shelf, and the
    // bore `depth` deep.
    public struct Jack: Sendable {
        public let ring = 4.2, bore = 3.6, sleeveOuter = 1.55, sleeveInner = 1.15
        /// The bore's centre from the right end of the body.
        public let rightMargin = 2.7
        public let chamferRound = 0.03, shelfDepth = 0.9, depth = 2.6
        /// The white plastic insert's ring between the body's chamfer and the bore
        /// (Apple's pictures: a thin white ring, the body's metal right up to it).
        public let plasticRing = 0.22
        /// The fillet out of the chamfer's foot into the flat plastic ring.
        public let ringFillet = 0.06
        /// The body's chamfer: its inset from the Ø4.2 ring and its depth at the foot
        /// (a small round-over at the face, then 45°).
        public var metalInset: Double { (ring - bore) / 2 - plasticRing }
        public var metalDepth: Double { metalInset - chamferRound * (sin(Double.pi / 4) + cos(Double.pi / 4) - 1) }
        /// Where the plastic ring meets the bore's wall.
        public var ringDepth: Double { metalDepth + ringFillet * (1 - cos(Double.pi / 4)) }
        public var centreX: Double { width / 2 - rightMargin }
    }
    public static let jack = Jack()
}

// MARK: - Layout on the iPhone screen

/// Where the body sits on the screen, and the display rect inside it. Built the way
/// Nano7BodyLayout is (docs/NANO7-PHONE-SKIN.md, 階段 C): the 27.7 mm display drives
/// everything, its origin on a device pixel.
public struct Nano6BodyLayout: Equatable, Sendable {
    public static let sideMargin = 10.0
    public static let endMargin = 8.0

    public let ptPerMM: Double
    public let bodyFrame: CGRect
    public let displayFrame: CGRect

    /// How far the key pad reaches above the body's top edge, in millimetres:
    /// the key's own rise plus a little slack.
    public static let keyPadAbove = 0.4
    /// How far the key pad reaches down into the metal rim, in millimetres.
    /// The glass begins 4.9 mm below the top edge, so the pad stops short of it
    /// and never covers the screen.
    public static let keyPadBelow = 2.2

    public init(screenSize: CGSize, safeTop: Double = 0, safeBottom: Double = 0, displayScale: Double = 3,
                maxPointsPerMM: Double? = nil) {
        let w = max(1, Double(screenSize.width))
        let h = max(1, Double(screenSize.height))
        let top = max(0, safeTop)
        let usable = max(1, h - top - max(0, safeBottom))
        var k = max(0.1, min((w - 2 * Self.sideMargin) / Nano6BodySpec.width,
                             (usable - 2 * Self.endMargin) / Nano6BodySpec.height))
        if let maxPointsPerMM { k = min(k, max(0.1, maxPointsPerMM)) }
        ptPerMM = k
        let px = max(1, displayScale)
        func snap(_ v: Double) -> Double { (v * px).rounded() / px }
        let bodyMidY = top + usable / 2
        let dc = Nano6BodySpec.displayCentre
        let dw = Nano6BodySpec.displayWidth * k
        let dh = Nano6BodySpec.displayHeight * k
        let dx = snap(w / 2 - dw / 2)
        let dy = snap(bodyMidY - dc.y * k - dh / 2)
        displayFrame = CGRect(x: dx, y: dy, width: dw, height: dh)
        let bodyCentre = CGPoint(x: dx + dw / 2 - dc.x * k, y: dy + dh / 2 + dc.y * k)
        bodyFrame = CGRect(x: bodyCentre.x - Nano6BodySpec.width * k / 2,
                           y: bodyCentre.y - Nano6BodySpec.height * k / 2,
                           width: Nano6BodySpec.width * k, height: Nano6BodySpec.height * k)
    }

    public var bodyCentre: CGPoint { CGPoint(x: bodyFrame.midX, y: bodyFrame.midY) }

    /// A screen point in body millimetres (front view, y up).
    public func toBody(_ p: CGPoint) -> CGPoint {
        CGPoint(x: (p.x - bodyFrame.midX) / ptPerMM, y: (bodyFrame.midY - p.y) / ptPerMM)
    }

    /// A touch here turns the body: on it, but not on the glass's display.
    public func isRim(_ p: CGPoint) -> Bool {
        bodyFrame.contains(p) && !displayFrame.contains(p)
    }

    /// Where a finger can hit the key on the body's top edge. Seen from the front
    /// the key is a sliver above the body's top edge (it stands rise proud of
    /// the top face), so the pad covers that sliver and reaches a little way
    /// down into the metal rim.
    public func keyPad(_ key: Nano6BodySpec.Key) -> CGRect {
        let k = ptPerMM
        let w = key.widthMM * k
        let x = bodyFrame.midX + key.centreX * k
        let above = (key.riseMM + Self.keyPadAbove) * k
        return CGRect(x: x - w / 2,
                      y: bodyFrame.minY - above,
                      width: w,
                      height: above + Self.keyPadBelow * k)
    }
}

// MARK: - Camera

/// A pinhole camera on the body's axis that puts the 3D display exactly on the
/// layout's display rect when the body faces front (the same construction as
/// Nano7BodyCamera).
public struct Nano6BodyCamera: Equatable, Sendable {
    public static let fieldOfView = 20.0
    /// The display plane: just above the glass top.
    public static let displayZ = Nano6BodySpec.glassTop + 0.01

    public let viewSize: CGSize
    public let position: (x: Double, y: Double, z: Double)

    public static func == (a: Self, b: Self) -> Bool {
        a.viewSize == b.viewSize && a.position == b.position
    }

    public init(layout: Nano6BodyLayout, viewSize: CGSize) {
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

// MARK: - Colours

/// The seven colours of October 2010. All have black front glass (Apple's
/// design_colors picture of 2010-09-01: every colour shows the same black glass and
/// dark bezel; the aluminium differs, and the clip is the body colour).
/// Aluminium and highlight are the lit and the bright tone of the anodised metal
/// sampled from that picture; base is the material's colour for the physically based
/// render, fitted against the pictures under the studio (docs/NANO6-PHONE-SKIN.md).
public struct Nano6BodyColor: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let englishName: String
    public let chineseName: String
    public let aluminium: Nano7RGB
    public let highlight: Nano7RGB
    public let base: Nano7RGB
    public let glass: Nano7RGB
    public let inferred: Bool

    public func name(chinese: Bool) -> String { chinese ? chineseName : englishName }

    public func withBase(_ b: Nano7RGB) -> Nano6BodyColor {
        Nano6BodyColor(id: id, englishName: englishName, chineseName: chineseName, aluminium: aluminium,
                       highlight: highlight, base: b, glass: glass, inferred: inferred)
    }

    static func m(_ id: String, _ en: String, _ zh: String, _ alu: UInt32, _ hi: UInt32, _ base: UInt32,
                  inferred: Bool = false) -> Nano6BodyColor {
        Nano6BodyColor(id: "2010-\(id)", englishName: en, chineseName: zh, aluminium: Nano7RGB(alu),
                       highlight: Nano7RGB(hi), base: Nano7RGB(base), glass: Nano7RGB(0x0b0a09), inferred: inferred)
    }

    /// aluminium / highlight: the mid and the bright tone of the anodised slats in
    /// Apple's design_colors picture of 2010-09-01 (sampled; green, pink and red partly
    /// shadowed there); base: fitted so the render under the studio matches them
    /// (silver measured, the rest inferred from that one picture).
    public static let models2010: [Nano6BodyColor] = [
        m("silver", "Silver", "銀色", 0xb2b3b4, 0xd8d8d9, 0x66686a),
        m("graphite", "Graphite", "石墨色", 0x82868f, 0xa2a6ae, 0x4a4c50, inferred: true),
        m("blue", "Blue", "藍色", 0x548bb7, 0x81addd, 0x2d4e66, inferred: true),
        m("green", "Green", "綠色", 0x8fb542, 0xb9d96a, 0x4e6a1c, inferred: true),
        m("orange", "Orange", "橘色", 0xd99a3a, 0xf0b344, 0x80581a, inferred: true),
        m("pink", "Pink", "粉紅色", 0xe06aa2, 0xfd92cb, 0x8c3a60, inferred: true),
        m("red", "(PRODUCT)RED", "(PRODUCT)RED", 0xc23a38, 0xde5550, 0x7a1416, inferred: true),
    ]

    public static let all: [Nano6BodyColor] = models2010
    public static let defaultID = "2010-silver"

    /// The colour with `id`, or the default for an unknown or missing id.
    public static func named(_ id: String?) -> Nano6BodyColor {
        guard let id else { return models2010[0] }
        return all.first { $0.id == id } ?? all.first { $0.id == defaultID } ?? models2010[0]
    }
}
