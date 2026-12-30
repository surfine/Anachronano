import CoreGraphics
import Foundation
import Testing
@testable import NanoOnWatchCore

// The nano 6 body's numbers (Apple's NX drawing of 2010-08-31 and its 2010 product
// pictures): sizes, where glass, display, clip, keys and ports sit, the seven colours,
// the iPhone layout and the camera.

private typealias S = Nano6BodySpec

private func near(_ a: Double, _ b: Double, _ tol: Double = 1e-9) -> Bool { abs(a - b) <= tol }

@Suite("nano 6 body: dimensions")
struct Nano6BodySpecTests {
    @Test("Body is 40.9 x 37.5 x 5.5, 8.8 with the clip (drawing; Apple 8.78)")
    func body() {
        #expect(S.width == 40.9 && S.height == 37.5 && S.depth == 5.5)
        #expect(near(S.totalDepth, 8.8))
        #expect(near(S.glassTop + S.depth / 2 + S.clipGap + S.clipThickness, S.totalDepth))
        #expect(near(S.clipInnerZ, -S.depth / 2 - S.clipGap))
        #expect(near(S.clipOuterZ, S.glassTop - S.totalDepth))
        #expect(S.clipOpenMax == 15.0)
    }

    @Test("Glass 36.3 square, 2.3 from each side and 0.6 from top and bottom")
    func glass() {
        #expect(S.glassWidth == 36.3 && S.glassHeight == 36.3)
        #expect(near((S.width - S.glassWidth) / 2, 2.3))
        #expect(near((S.height - S.glassHeight) / 2, 0.6))
        #expect(near(S.glassTop - S.depth / 2, 0.4))
        #expect(S.glassCorner > S.planCorner)
    }

    @Test("Display 27.7 square, centred: 6.6 from each side and 4.9 from top and bottom")
    func display() {
        #expect(S.displayWidth == 27.7 && S.displayHeight == 27.7)
        #expect(near((S.width - S.displayWidth) / 2, 6.6))
        #expect(near((S.height - S.displayHeight) / 2, 4.9))
        #expect(near(S.displayCentre.x, 0) && near(S.displayCentre.y, 0))
    }

    @Test("Clip: 35.5 square, 4x R6.1, 2.7 from the sides and 1.0 from top and bottom")
    func clip() {
        #expect(S.clipWidth == 35.5 && S.clipHeight == 35.5 && S.clipCorner == 6.1)
        #expect(near((S.width - S.clipWidth) / 2, 2.7))
        #expect(near((S.height - S.clipHeight) / 2, 1.0))
        #expect(S.bracket.length == 23.0)
        #expect(S.clipThickness + S.clipGap + S.depth / 2 + S.glassTop > S.totalDepth - 1e-9)
    }

    @Test("Top keys: two Ø3.9 volume buttons at 2.7 and 10.4 from the left; sleep 9.1 x 3.9 at 0.8 from the right")
    func keys() {
        let v = S.volumeKeys
        #expect(v.diameter == 3.9)
        #expect(near(v.firstCentreX, -S.width / 2 + 2.7))
        #expect(near(v.secondCentreX, -S.width / 2 + 10.4))
        #expect(near(v.secondCentreX - v.firstCentreX, 10.4 - 2.7))
        let k = S.sleepKey
        #expect(k.length == 9.1 && k.height == 3.9)
        #expect(near(k.centreX, S.width / 2 - 0.8 - k.length / 2))
        #expect(near(k.centreX + k.length / 2, S.width / 2 - k.rightMargin))
        // The volume buttons and the sleep key leave a clear gap between them.
        #expect(v.secondCentreX + v.diameter / 2 < k.centreX - k.length / 2)
    }

    @Test("Bottom ports: 22.1 connector with its insert towards the back, jack 2.7 from the right")
    func ports() {
        let d = S.dock
        #expect(d.bezelLength == 22.1 && d.bezelHeight == 3.1)
        #expect(near((S.width - d.bezelLength) / 2, 9.4))
        #expect(d.bezelHeight < S.depth && d.openingHeight == 1.4)
        #expect(d.openingLength == 16.1 && d.openingLength < d.bezelLength)
        // Apple's connector picture: the black plastic is the recess floor inside the
        // chamfer, 21.4 x 2.4, its centre 0.7 towards the back of the end face.
        #expect(near(d.recessLength - 2 * d.chamfer, 21.38) && near(d.recessHeight - 2 * d.chamfer, 2.38))
        #expect(near(d.recessCentreB, 0.7))
        #expect(d.tongueLength == 15.6 && d.tongueHeight == 0.65 && d.contacts == 30)
        // The recess stays on the flat part of the end face.
        #expect(d.recessCentreB + d.recessHeight / 2 < Nano6Profile.endFaceHalfDepth)
        let j = S.jack
        #expect(j.bore == 3.6 && j.ring == 4.2 && j.ring > j.bore)
        // The picture: the bore's centre 2.63 from the right end; the drawing's 2.7 is used.
        #expect(near(j.centreX, S.width / 2 - 2.7))
        #expect(near(S.width / 2 - j.centreX, 2.7))
        #expect(j.ring / 2 < Nano6Profile.endFaceHalfDepth)
        // The jack ring does not touch the connector bezel.
        #expect(j.centreX - j.ring / 2 > d.bezelLength / 2)
    }
}

@Suite("nano 6 body: colours")
struct Nano6BodyColorTests {
    @Test("Seven colours of 2010, all with black glass")
    func colours() {
        #expect(Nano6BodyColor.all.count == 7)
        #expect(Nano6BodyColor.all.map(\.englishName) ==
                ["Silver", "Graphite", "Blue", "Green", "Orange", "Pink", "(PRODUCT)RED"])
        for c in Nano6BodyColor.all {
            #expect(c.id.hasPrefix("2010-"))
            #expect(c.glass.r < 30 && c.glass.g < 30 && c.glass.b < 30)
            #expect(c.aluminium.luma > 0.1 && c.aluminium.luma < 0.95)
            #expect(c.base.luma < c.highlight.luma)
        }
        #expect(Set(Nano6BodyColor.all.map(\.id)).count == 7)
    }

    @Test("Unknown or missing id falls back to the default (silver)")
    func lookup() {
        #expect(Nano6BodyColor.named(nil).id == Nano6BodyColor.defaultID)
        #expect(Nano6BodyColor.named("bogus").id == Nano6BodyColor.defaultID)
        #expect(Nano6BodyColor.named("2010-blue").englishName == "Blue")
        #expect(Nano6BodyColor.named("2010-blue").chineseName == "藍色")
    }
}

private let phones: [(String, CGSize, Double, Double, Double)] = [
    ("iPhone 17", CGSize(width: 402, height: 874), 62, 34, 3),
    ("iPhone 17e", CGSize(width: 390, height: 844), 47, 34, 3),
    ("iPhone 17 Pro Max", CGSize(width: 440, height: 956), 62, 34, 3),
    ("iPhone SE 3", CGSize(width: 375, height: 667), 20, 0, 2),
]

@Suite("nano 6 body: layout and camera")
struct Nano6BodyLayoutTests {
    @Test("Display is a 27.7 square inside the 40.9 x 37.5 body, on a device pixel", arguments: phones)
    func layout(_ p: (String, CGSize, Double, Double, Double)) {
        let l = Nano6BodyLayout(screenSize: p.1, safeTop: p.2, safeBottom: p.3, displayScale: p.4)
        let d = l.displayFrame, b = l.bodyFrame
        #expect(near(d.width, d.height))
        #expect(near(d.width, S.displayWidth * l.ptPerMM))
        #expect(near(b.width / b.height, S.width / S.height))
        #expect(near(d.midX, b.midX, 1e-9))
        #expect(near(d.midY, b.midY, 1e-9))
        #expect(near(d.width / b.width, S.displayWidth / S.width))
        #expect(near(d.height / b.height, S.displayHeight / S.height))
        #expect(b.contains(d))
        // The display's origin sits on a device pixel.
        #expect(near(d.minX * p.4, (d.minX * p.4).rounded(), 1e-6))
        #expect(near(d.minY * p.4, (d.minY * p.4).rounded(), 1e-6))
        // toBody inverts the front projection.
        let pt = CGPoint(x: d.midX + 5, y: d.midY - 7)
        let mm = l.toBody(pt)
        #expect(near(mm.x * l.ptPerMM, 5))
        #expect(near(mm.y * l.ptPerMM, 7))
        #expect(l.isRim(CGPoint(x: b.minX + 2, y: b.midY)))
        #expect(!l.isRim(CGPoint(x: d.midX, y: d.midY)))
    }

    @Test("Camera puts the 3D display on the layout's display rect", arguments: phones)
    func camera(_ p: (String, CGSize, Double, Double, Double)) {
        let l = Nano6BodyLayout(screenSize: p.1, safeTop: p.2, safeBottom: p.3, displayScale: p.4)
        let api = Nano6BodyCamera(layout: l, viewSize: p.1)
        let z = Nano6BodyCamera.displayZ
        let hw = S.displayWidth / 2, hh = S.displayHeight / 2
        let d = l.displayFrame
        let corners = [(-hw, hh), (hw, hh), (hw, -hh), (-hw, -hh)]
        for (x, y) in corners {
            let q = api.project(x: x, y: y, z: z)
            let expected = CGPoint(x: d.midX + x * l.ptPerMM, y: d.midY - y * l.ptPerMM)
            #expect(near(q.x, expected.x, 1e-6))
            #expect(near(q.y, expected.y, 1e-6))
        }
        #expect(api.position.z > z)
        #expect(near(api.position.x, 0, 1e-9) == near(l.bodyCentre.x, Double(p.1.width) / 2, 1e-9))
    }
}
