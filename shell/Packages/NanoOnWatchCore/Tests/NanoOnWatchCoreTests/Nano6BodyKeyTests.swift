import CoreGraphics
import Foundation
import Testing
@testable import NanoOnWatchCore

// The finger pads on the nano 6 body's top end: the hit areas for the two
// volume buttons and the Sleep/Wake key. A pad has to land on the key the body
// is drawn with, and it must never cover the glass.

private typealias K = Nano6BodySpec.Key

@Suite("nano 6 body: the key pads")
struct Nano6BodyKeyPadTests {
    /// A tall phone, an older phone, and a small one.
    private static let screens: [(size: CGSize, top: CGFloat, bottom: CGFloat)] = [
        (CGSize(width: 402, height: 874), 62, 34),
        (CGSize(width: 393, height: 852), 59, 34),
        (CGSize(width: 375, height: 667), 20, 0),
    ]

    /// Where the key stands on the screen, seen from the front: the band between
    /// the key's top edge and the body's top edge, at the key's front wall.
    private func sliver(_ key: K, layout: Nano6BodyLayout, camera: Nano6BodyCamera)
        -> (top: CGPoint, bottom: CGPoint) {
        let half = Nano6BodySpec.height / 2
        let top = camera.project(x: key.centreX, y: half + key.riseMM, z: key.depthMM)
        let bottom = camera.project(x: key.centreX, y: half, z: Nano6BodySpec.depth / 2)
        return (top, bottom)
    }

    @Test("A pad covers the key it belongs to, on the body's top edge")
    func padsCoverTheirKeys() {
        for s in Self.screens {
            let layout = Nano6BodyLayout(screenSize: s.size, safeTop: s.top, safeBottom: s.bottom, displayScale: 3)
            let camera = Nano6BodyCamera(layout: layout, viewSize: s.size)
            for key in K.allCases {
                let pad = layout.keyPad(key)
                let s = sliver(key, layout: layout, camera: camera)
                #expect(pad.minY <= s.top.y, "the pad reaches over the key's top edge")
                #expect(pad.maxY >= s.bottom.y, "the pad reaches down to the body's top edge")
                #expect(pad.minX <= s.top.x && pad.maxX >= s.top.x, "the pad is under the key")
            }
        }
    }

    @Test("The pad's centre is the key's centre")
    func padsAreCentred() {
        let s = Self.screens[0]
        let layout = Nano6BodyLayout(screenSize: s.size, safeTop: s.top, safeBottom: s.bottom, displayScale: 3)
        let camera = Nano6BodyCamera(layout: layout, viewSize: s.size)
        for key in K.allCases {
            let pad = layout.keyPad(key)
            let drawn = camera.project(x: key.centreX, y: Nano6BodySpec.height / 2, z: key.depthMM)
            // The perspective moves the key a fraction of a point from the flat
            // mapping; the pad may be that much off, but no more.
            #expect(abs(pad.midX - drawn.x) < 1.5)
        }
    }

    @Test("The pads do not touch each other and keep the glass clear")
    func padsStayApart() {
        for s in Self.screens {
            let layout = Nano6BodyLayout(screenSize: s.size, safeTop: s.top, safeBottom: s.bottom, displayScale: 3)
            let pads = K.allCases.map { layout.keyPad($0) }
            for i in pads.indices {
                for j in pads.indices where j > i {
                    #expect(!pads[i].intersects(pads[j]), "two pads share a finger")
                }
                // The glass begins 4.9 mm below the body's top edge; the pad
                // stops short of it, so the screen keeps its touches.
                #expect(pads[i].maxY <= layout.displayFrame.minY)
                #expect(pads[i].minY < layout.bodyFrame.minY)
            }
            // The keys keep the drawing's order: "−" then "+" on the left, the
            // sleep key on the right.
            #expect(pads[0].midX < pads[1].midX)
            #expect(pads[2].midX > pads[1].midX)
        }
    }
}
