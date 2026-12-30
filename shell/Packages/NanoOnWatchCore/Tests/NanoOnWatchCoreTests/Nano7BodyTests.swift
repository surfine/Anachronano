import CoreGraphics
import Foundation
import Testing
@testable import NanoOnWatchCore

// iPhone screens (portrait, points) with top/bottom safe areas and pixel scale; the
// first two are the iOS 27.2 simulators used for the screenshots.
private let phones: [(String, CGSize, Double, Double, Double)] = [
    ("iPhone 17", CGSize(width: 402, height: 874), 62, 34, 3),
    ("iPhone 17e", CGSize(width: 390, height: 844), 47, 34, 3),
    ("iPhone 17 Pro Max", CGSize(width: 440, height: 956), 62, 34, 3),
    ("iPhone SE 3", CGSize(width: 375, height: 667), 20, 0, 2),
]

private func near(_ a: Double, _ b: Double, _ tol: Double = 1e-6) -> Bool { abs(a - b) <= tol }

@Suite("nano 7 body: layout")
struct Nano7BodyLayoutTests {
    @Test("Display is 240:432 and the right physical size inside the body", arguments: phones)
    func display(_ p: (String, CGSize, Double, Double, Double)) {
        let l = Nano7BodyLayout(screenSize: p.1, safeTop: p.2, safeBottom: p.3, displayScale: p.4)
        let d = l.displayFrame, b = l.bodyFrame
        #expect(near(d.width / d.height, 240.0 / 432.0))
        #expect(near(d.width, 240.0 / 202.0 * 25.4 * l.ptPerMM))
        #expect(near(b.width / b.height, 39.6 / 76.5))
        #expect(b.contains(d))
        // Centred left to right, 5.5 mm from the top edge (to within the pixel snap).
        #expect(near(d.midX, b.midX, 1e-9))
        #expect(near(d.minY - b.minY, 5.5 * l.ptPerMM, 1e-9))
        // Origin on a device pixel: the canvas is not resampled at a fraction.
        #expect(near((d.minX * p.4).rounded(), d.minX * p.4, 1e-9))
        #expect(near((d.minY * p.4).rounded(), d.minY * p.4, 1e-9))
        #expect(near(l.canvasScale * 240, d.width))
    }

    @Test("Body inside the safe area with its margins; one pair of margins is tight", arguments: phones)
    func fits(_ p: (String, CGSize, Double, Double, Double)) {
        let (_, size, top, bottom, scale) = p
        let l = Nano7BodyLayout(screenSize: size, safeTop: top, safeBottom: bottom, displayScale: scale)
        let b = l.bodyFrame
        let snap = 1 / scale
        #expect(b.minX >= Nano7BodyLayout.sideMargin - snap)
        #expect(b.maxX <= Double(size.width) - Nano7BodyLayout.sideMargin + snap)
        #expect(b.minY >= top + Nano7BodyLayout.endMargin - snap)
        #expect(b.maxY <= Double(size.height) - bottom - Nano7BodyLayout.endMargin + snap)
        let sideTight = near(b.width, Double(size.width) - 2 * Nano7BodyLayout.sideMargin, 1e-6)
        let endTight = near(b.height, Double(size.height) - top - bottom - 2 * Nano7BodyLayout.endMargin, 1e-6)
        #expect(sideTight || endTight)
    }

    @Test("Home key below the display, inside the glass, centred", arguments: phones)
    func homeKey(_ p: (String, CGSize, Double, Double, Double)) {
        let l = Nano7BodyLayout(screenSize: p.1, safeTop: p.2, safeBottom: p.3, displayScale: p.4)
        let r = l.homeDiameter / 2
        #expect(l.homeCentre.y - r > l.displayFrame.maxY)
        #expect(l.homeCentre.y + r < l.bodyFrame.maxY)
        #expect(near(l.homeCentre.x, l.bodyFrame.midX, 1e-9))
        #expect(near(l.bodyFrame.maxY - l.homeCentre.y, Nano7BodySpec.homeFromBottom * l.ptPerMM, 1e-9))
    }

    @Test("Random screens keep the invariants")
    func random() {
        var rng = SeededRandom(seed: 0xB0D7)
        for i in 0..<400 {
            let size = CGSize(width: rng.double(300...1100), height: rng.double(500...1500))
            let scale = [1.0, 2, 3][Int(rng.double(0...2.999))]
            let l = Nano7BodyLayout(screenSize: size, safeTop: rng.double(0...70), safeBottom: rng.double(0...40),
                                    displayScale: scale)
            #expect(l.bodyFrame.contains(l.displayFrame), "case \(i)")
            #expect(near(l.displayFrame.width / l.displayFrame.height, 240.0 / 432.0), "case \(i)")
            #expect(abs(l.displayFrame.midX - Double(size.width) / 2) <= 0.5 / scale + 1e-9, "case \(i)")
        }
    }

    @Test("Bezel: the rim turns the body; screen, Home key and outside do not")
    func bezel() {
        let l = Nano7BodyLayout(screenSize: CGSize(width: 402, height: 874), safeTop: 62, safeBottom: 34)
        let d = l.displayFrame, b = l.bodyFrame
        #expect(!l.isBezel(CGPoint(x: d.midX, y: d.midY)))
        #expect(!l.isBezel(l.homeCentre))
        #expect(!l.isBezel(CGPoint(x: b.minX - 2, y: b.midY)))
        #expect(l.isBezel(CGPoint(x: (b.minX + d.minX) / 2, y: d.midY)))
        #expect(l.isBezel(CGPoint(x: b.midX, y: (b.minY + d.minY) / 2)))
        // Beside the Home key, below the display.
        #expect(l.isBezel(CGPoint(x: l.homeCentre.x + l.homeDiameter, y: l.homeCentre.y)))
        // Body millimetres: the display centre.
        let c = l.toBody(CGPoint(x: d.midX, y: d.midY))
        #expect(near(c.x, 0, 1e-6) && abs(c.y - Nano7BodySpec.displayCentre.y) < 0.02)
    }
}

@Suite("nano 7 body: camera")
struct Nano7BodyCameraTests {
    @Test("Facing front, the 3D display lands exactly on the native screen", arguments: phones)
    func alignment(_ p: (String, CGSize, Double, Double, Double)) {
        let l = Nano7BodyLayout(screenSize: p.1, safeTop: p.2, safeBottom: p.3, displayScale: p.4)
        let cam = Nano7BodyCamera(layout: l, viewSize: p.1)
        let dc = Nano7BodySpec.displayCentre
        let hw = Nano7BodySpec.displayWidth / 2, hh = Nano7BodySpec.displayHeight / 2
        let z = Nano7BodyCamera.displayZ
        let tl = cam.project(x: dc.x - hw, y: dc.y + hh, z: z)
        let br = cam.project(x: dc.x + hw, y: dc.y - hh, z: z)
        let d = l.displayFrame
        #expect(near(tl.x, d.minX, 1e-6) && near(tl.y, d.minY, 1e-6))
        #expect(near(br.x, d.maxX, 1e-6) && near(br.y, d.maxY, 1e-6))
        // The Home key's top (0.02 mm behind the display plane): within 0.05 pt.
        let h = cam.project(x: 0, y: Nano7BodySpec.homeCentre.y, z: Nano7BodySpec.homeKeyTop)
        #expect(abs(h.x - l.homeCentre.x) < 0.05 && abs(h.y - l.homeCentre.y) < 0.05)
    }

    @Test("The back face is smaller than the front (perspective), by less than 3 %")
    func perspective() {
        let l = Nano7BodyLayout(screenSize: CGSize(width: 402, height: 874), safeTop: 62, safeBottom: 34)
        let cam = Nano7BodyCamera(layout: l, viewSize: CGSize(width: 402, height: 874))
        let f = cam.project(x: 19.8, y: 0, z: 2.7).x - cam.project(x: -19.8, y: 0, z: 2.7).x
        let b = cam.project(x: 19.8, y: 0, z: -2.7).x - cam.project(x: -19.8, y: 0, z: -2.7).x
        #expect(b < f && b > f * 0.97)
    }
}

@Suite("nano 7 body: turning")
struct Nano7OrbitTests {
    private let width = 380.0

    @Test("A drag the body's width turns it to the back; limits hold")
    func drag() {
        var o = Nano7Orbit()
        o.begin()
        o.drag(dx: width, dy: 0, bodyWidth: width)
        #expect(near(o.yaw, 180))
        o.drag(dx: width * 3, dy: 0, bodyWidth: width)
        #expect(o.yaw == 180)
        o.drag(dx: -width / 2, dy: -width, bodyWidth: width)
        #expect(near(o.yaw, -90) && o.pitch == Nano7Orbit.maxPitch)
        #expect(!o.isFront)
    }

    @Test("Released, it springs back to exactly front in under a second, with little overshoot")
    func springBack() {
        var o = Nano7Orbit()
        o.begin()
        o.drag(dx: width * 0.75, dy: 60, bodyWidth: width)
        let start = o.yaw
        o.end()
        var t = 0.0, minYaw = start
        while o.step(dt: 1.0 / 60) { t += 1.0 / 60; minYaw = min(minYaw, o.yaw); if t > 3 { break } }
        #expect(t < 1.0)
        #expect(o.isFront)
        #expect(o.yaw == 0 && o.pitch == 0)
        #expect(minYaw > -0.12 * start)
    }

    @Test("Frame time does not change where the spring goes (30, 60, 120 Hz)")
    func frameRate() {
        var ends: [Double] = []
        for hz in [30.0, 60, 120] {
            var o = Nano7Orbit()
            o.drag(dx: 200, dy: 0, bodyWidth: width)
            o.end()
            for _ in 0..<Int(0.2 * hz) { o.step(dt: 1 / hz) }
            ends.append(o.yaw)
        }
        #expect(abs(ends[0] - ends[2]) < 1.0)
    }

    @Test("A new drag during the spring starts where the body is; no spring while held")
    func interrupt() {
        var o = Nano7Orbit()
        o.drag(dx: 200, dy: 0, bodyWidth: width)
        o.end()
        o.step(dt: 0.1)
        let mid = o.yaw
        o.begin()
        o.drag(dx: 0, dy: 0, bodyWidth: width)
        #expect(near(o.yaw, mid))
        let stepped = o.step(dt: 0.5)
        #expect(!stepped)
        #expect(near(o.yaw, mid))
    }
}

@Suite("nano 7 body: tilt")
struct Nano7TiltTests {
    @Test("Tilting moves the reflections; holding still settles back to 0 and stops")
    func settle() {
        var t = Nano7Tilt()
        let first = t.update(gravityX: 0, gravityY: -0.7, dt: 1 / 30)
        #expect(!first)
        let r1 = t.update(gravityX: 0.15, gravityY: -0.7, dt: 1 / 30)
        #expect(r1)
        #expect(t.x > 0.4 && t.x <= 0.5 && t.y == 0)
        var changes = 0
        for i in 0..<(30 * 15) {
            if t.update(gravityX: 0.15, gravityY: -0.7, dt: 1 / 30) { changes += 1 }
            if i > 30 * 12 { #expect(t.x == 0) }
        }
        #expect(changes > 3)
        // Fully settled: no further changes, so no redraws.
        var after = 0
        for _ in 0..<300 where t.update(gravityX: 0.15, gravityY: -0.7, dt: 1 / 30) { after += 1 }
        #expect(after == 0)
    }

    @Test("Sensor noise below the deadband changes nothing; big tilts clamp at 1")
    func noise() {
        var t = Nano7Tilt()
        _ = t.update(gravityX: 0, gravityY: -1, dt: 1 / 30)
        var rng = SeededRandom(seed: 7)
        var changed = 0
        for _ in 0..<300 where t.update(gravityX: rng.double(-0.005...0.005), gravityY: -1 + rng.double(-0.005...0.005), dt: 1 / 30) {
            changed += 1
        }
        #expect(changed == 0)
        _ = t.update(gravityX: 0.9, gravityY: -0.2, dt: 1 / 30)
        #expect(t.x == 1 && t.y == 1)
    }
}

@Suite("nano 7 body: colours")
struct Nano7BodyColorTests {
    @Test("2012: eight colours, 2015: six, ids unique")
    func lists() {
        #expect(Nano7BodyColor.models2012.map(\.englishName) ==
                ["Slate", "Silver", "Purple", "Pink", "Yellow", "Green", "Blue", "(PRODUCT)RED"])
        #expect(Nano7BodyColor.models2015.map(\.englishName) ==
                ["Space Gray", "Silver", "Gold", "Pink", "Blue", "(PRODUCT)RED"])
        #expect(Set(Nano7BodyColor.all.map(\.id)).count == 14)
        #expect(Nano7BodyColor.models2012.allSatisfy { $0.year == 2012 && $0.id.hasPrefix("2012-") })
        #expect(Nano7BodyColor.models2015.allSatisfy { $0.year == 2015 && $0.id.hasPrefix("2015-") })
    }

    @Test("Dark models (Slate, Space Gray) have black glass and a dark key; the rest white and light")
    func homeKey() {
        for c in Nano7BodyColor.all {
            let dark = c.englishName == "Slate" || c.englishName == "Space Gray"
            #expect(c.front == (dark ? .black : .white), "\(c.id)")
            if dark {
                #expect(c.key.luma < 0.15 && c.glass.luma < 0.1 && c.ring.luma > c.key.luma, "\(c.id)")
            } else {
                // The ring is a darker line on the light key (Apple's photos).
                #expect(c.key.luma > 0.8 && c.glass.luma > 0.9 && c.ring.luma < c.key.luma, "\(c.id)")
            }
            #expect(c.highlight.luma >= c.aluminium.luma - 0.02, "\(c.id)")
        }
    }

    @Test("Unknown or missing id falls back to the default")
    func lookup() {
        #expect(Nano7BodyColor.named("2012-green").englishName == "Green")
        #expect(Nano7BodyColor.named(nil).id == Nano7BodyColor.defaultID)
        #expect(Nano7BodyColor.named("nano-6-graphite").id == Nano7BodyColor.defaultID)
    }
}

@Suite("nano 7 body: volume keys")
struct Nano7VolumeKeysTests {
    @Test("A button step presses the key in its direction for a moment")
    func press() {
        var k = Nano7VolumeKeys()
        let r2 = k.volumeChanged(to: 0.5, at: 0, appActive: true)
        #expect(r2 == nil)
        #expect(k.key(at: 0.01) == nil)
        let r3 = k.volumeChanged(to: 0.5625, at: 1, appActive: true)
        #expect(r3 == .up)
        #expect(k.key(at: 1.1) == .up)
        #expect(k.key(at: 1 + Nano7VolumeKeys.hold + 0.01) == nil)
        let r4 = k.volumeChanged(to: 0.5, at: 2, appActive: true)
        #expect(r4 == .down)
        #expect(k.key(at: 2.05) == .down)
    }

    @Test("Holding a button repeats steps: the key stays down; switching direction switches keys")
    func hold() {
        var k = Nano7VolumeKeys()
        k.volumeChanged(to: 0.25, at: 0, appActive: true)
        var t = 1.0
        for i in 1...6 {
            k.volumeChanged(to: 0.25 + 0.0625 * Double(i), at: t, appActive: true)
            #expect(k.key(at: t + 0.1) == .up)
            t += 0.15
        }
        k.volumeChanged(to: 0.5625, at: t, appActive: true)
        #expect(k.key(at: t + 0.01) == .down)
        #expect(abs((k.releaseTime ?? 0) - (t + Nano7VolumeKeys.hold)) < 1e-9)
    }

    @Test("Not presses: inactive app, after a route change, big jumps")
    func ignored() {
        var k = Nano7VolumeKeys()
        k.volumeChanged(to: 0.5, at: 0, appActive: true)
        let r5 = k.volumeChanged(to: 0.5625, at: 1, appActive: false)
        #expect(r5 == nil)
        k.routeChanged(at: 2)
        let r6 = k.volumeChanged(to: 0.625, at: 2.3, appActive: true)
        #expect(r6 == nil)
        let r7 = k.volumeChanged(to: 0.6875, at: 2 + Nano7VolumeKeys.routeQuiet + 0.01, appActive: true)
        #expect(r7 == .up)
        let r8 = k.volumeChanged(to: 0.2, at: 4, appActive: true)
        #expect(r8 == nil)
        // The baseline still follows ignored changes: the next step is read from 0.2.
        let r9 = k.volumeChanged(to: 0.1375, at: 5, appActive: true)
        #expect(r9 == .down)
    }
}
