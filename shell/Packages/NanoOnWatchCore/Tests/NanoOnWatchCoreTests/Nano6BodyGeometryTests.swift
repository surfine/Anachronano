import Foundation
import Testing
@testable import NanoOnWatchCore

// The nano 6 body's meshes: section, closed and outward-facing surfaces, and the
// dimensions of every part.

private typealias S = Nano6BodySpec
private typealias P = Nano6Profile
private typealias M = Nano6BodyMeshes

private func bounds(_ m: Nano7Mesh) -> (lo: Nano7Vec, hi: Nano7Vec) {
    var lo = Nano7Vec(.infinity, .infinity, .infinity), hi = Nano7Vec(-.infinity, -.infinity, -.infinity)
    for i in 0..<m.vertexCount {
        let p = m.position(i)
        lo = Nano7Vec(min(lo.x, p.x), min(lo.y, p.y), min(lo.z, p.z))
        hi = Nano7Vec(max(hi.x, p.x), max(hi.y, p.y), max(hi.z, p.z))
    }
    return (lo, hi)
}

private func worstFaceAgreement(_ m: Nano7Mesh) -> Double {
    var worst = 1.0
    for t in 0..<m.triangleCount {
        let i = (0..<3).map { Int(m.indices[3 * t + $0]) }
        let a = m.position(i[0]), b = m.position(i[1]), c = m.position(i[2])
        let f = (b - a).cross(c - a).normalized
        for k in i { worst = min(worst, f.dot(m.normal(k))) }
    }
    return worst
}

private func openEdges(_ m: Nano7Mesh) -> Int {
    var id: [String: Int] = [:]
    func key(_ i: Int) -> Int {
        let p = m.position(i)
        let k = String(format: "%.4f,%.4f,%.4f", p.x, p.y, p.z)
        if let v = id[k] { return v }
        id[k] = id.count
        return id.count - 1
    }
    var edges: [Int64: Int] = [:]
    for t in 0..<m.triangleCount {
        let v = (0..<3).map { key(Int(m.indices[3 * t + $0])) }
        for e in 0..<3 {
            let a = v[e], b = v[(e + 1) % 3]
            edges[Int64(a) << 32 | Int64(b), default: 0] += 1
        }
    }
    var bad = 0
    for (e, n) in edges {
        let rev = (e & 0xffff_ffff) << 32 | (e >> 32)
        if n != 1 || edges[rev] != 1 { bad += 1 }
    }
    return bad
}

private func signedVolume(_ m: Nano7Mesh) -> Double {
    var v = 0.0
    for t in 0..<m.triangleCount {
        let a = m.position(Int(m.indices[3 * t])), b = m.position(Int(m.indices[3 * t + 1]))
        let c = m.position(Int(m.indices[3 * t + 2]))
        v += a.dot(b.cross(c)) / 6
    }
    return v
}

private func finite(_ m: Nano7Mesh) -> Bool {
    m.positions.allSatisfy { $0.isFinite } && m.normals.allSatisfy { $0.isFinite } && m.uvs.allSatisfy { $0.isFinite }
}

@Suite("nano 6 body: section")
struct Nano6ProfileTests {
    @Test("Half-round sides and the cut ends meet the front and back")
    func section() {
        let side = S.shoulderSide, end = S.shoulderEnd
        #expect(near(P.flatHalfDepth, S.depth / 2 - side))
        #expect(near(P.endFaceHalfDepth, S.depth / 2 - end))
        // The sides: full width at the midplane, 2.75 mm in at the faces.
        #expect(near(P.insetX(z: 0), 0))
        #expect(near(P.insetX(z: P.flatHalfDepth), 0))
        #expect(near(P.insetX(z: -P.flatHalfDepth), 0))
        #expect(near(P.insetX(z: S.depth / 2), side))
        #expect(near(P.insetX(z: -S.depth / 2), side))
        #expect(near(P.halfWidth(z: 0), S.width / 2))
        #expect(near(P.halfHeight(z: 0), S.height / 2))
        #expect(near(P.halfWidth(z: S.depth / 2), S.width / 2 - side))
        #expect(near(P.halfHeight(z: -S.depth / 2), S.height / 2 - end))
        // The ends: 0.16 mm in at the faces.
        #expect(near(P.insetY(z: S.depth / 2), end))
        #expect(near(P.insetY(z: P.endFaceHalfDepth), 0))
        // The plan corner is the same all the way through the thickness.
        #expect(near(P.corner(z: 0), S.planCorner))
        #expect(near(P.corner(z: S.depth / 2), S.planCorner))
        // A quarter circle: at 45° the inset is r (1 - cos 45°).
        let z45 = P.flatHalfDepth + side * sin(Double.pi / 4)
        #expect(near(P.insetX(z: z45), side * (1 - cos(Double.pi / 4)), 1e-9))
        #expect(near(P.edgeAngleX(z: z45), Double.pi / 4, 1e-9))
        #expect(near(P.edgeAngleX(z: 0), 0))
        #expect(near(P.edgeAngleX(z: S.depth / 2), Double.pi / 2, 1e-9))
        #expect(near(P.edgeAngleY(z: S.depth / 2), Double.pi / 2, 1e-9))
        #expect(near(P.edgeAngleY(z: P.endFaceHalfDepth), 0))
        // The glass overlaps the tangent line on each side.
        #expect(near(P.faceHalfWidth, 17.7))
        #expect(near(S.glassWidth / 2 - P.faceHalfWidth, 0.45))
        #expect(near(P.faceHalfHeight, S.height / 2 - end))
    }
}

@Suite("nano 6 body: meshes")
struct Nano6BodyMeshTests {
    @Test("Both end arcs share the key and socket axes to drawing precision")
    func concentric() {
        let axis = S.width / 2 - S.depth / 2
        let sleepEnd = S.sleepKey.centreX + (S.sleepKey.length - S.sleepKey.height) / 2
        #expect(near(axis, sleepEnd))
        #expect(near(-axis, S.volumeKeys.firstCentreX, 0.051))
        #expect(near(axis, S.jack.centreX, 0.051))
        for z in stride(from: -2.75, through: 2.75, by: 0.125) {
            #expect(near(hypot(P.halfWidth(z: z) - axis, z), 2.75, 1e-9))
        }
    }

    @Test("Shell is the 40.9 x 37.5 x 5.5 slab, closed, outward-facing and positive in volume")
    func shell() {
        let m = M.shell()
        let (lo, hi) = bounds(m)
        #expect(near(lo.x, -S.width / 2) && near(hi.x, S.width / 2))
        #expect(near(lo.y, -S.height / 2) && near(hi.y, S.height / 2))
        #expect(near(lo.z, -S.depth / 2) && near(hi.z, S.depth / 2))
        #expect(finite(m))
        #expect(openEdges(m) == 0)
        #expect(worstFaceAgreement(m) > 0.99)
        let v = signedVolume(m)
        // Less than the box (the corners and the round-over cut some off), more than 90% of it.
        let box = S.width * S.height * S.depth
        #expect(v > box * 0.9 && v < box)
    }

    @Test("Shell parts: blasted sides, rim, front and back caps, and the carved ports")
    func shellParts() {
        let m = M.shell()
        let parts = m.nano6ShellParts()
        #expect(parts.count == m.triangleCount)
        var count: [Nano6ShellPart: Int] = [:]
        for (t, p) in parts.enumerated() {
            let part = Nano6ShellPart(rawValue: p)!
            count[part, default: 0] += 1
            let ks = (0..<3).map { Int(m.indices[3 * t + $0]) }
            let zs = ks.map { m.position($0).z }
            let ys = ks.map { m.position($0).y }
            if part == .back { #expect(zs.allSatisfy { near($0, -S.depth / 2, 1e-6) }) }
            if part == .front { #expect(zs.allSatisfy { near($0, S.depth / 2, 1e-6) }) }
            if part == .rim {
                let normal = ks.reduce(Nano7Vec(0, 0, 0)) { $0 + m.normal($1) }.normalized
                #expect(abs(normal.z) > 0.02)
                #expect(normal.z * zs.reduce(0, +) > 0)
            }
            if part == .portChamfer || part == .recess || part == .cavity || part == .jackRing {
                #expect(ys.allSatisfy { $0 >= -S.height / 2 - 1e-6 })
                #expect((ys[0] + ys[1] + ys[2]) / 3 > -S.height / 2 + 1e-6)
            }
        }
        for part in Nano6ShellPart.allCases { #expect((count[part] ?? 0) > 0, "\(part)") }
        let d = S.dock, j = S.jack
        var recessZ = (Double.infinity, -Double.infinity)
        for (t, p) in parts.enumerated() where p == Nano6ShellPart.recess.rawValue {
            for k in 0..<3 {
                let q = m.position(Int(m.indices[3 * t + k]))
                #expect(abs(q.x) <= d.recessLength / 2 + 1e-6
                         && abs(q.z + d.recessCentreB) <= d.recessHeight / 2 + 1e-6)
                #expect(q.y <= -S.height / 2 + d.recessDepth + 1e-6)
                recessZ = (min(recessZ.0, q.z), max(recessZ.1, q.z))
            }
        }
        // The black plastic (the recess's wall and floor) is centred towards the back
        // and is the recess less its chamfer.
        #expect(near((recessZ.0 + recessZ.1) / 2, -d.recessCentreB, 1e-6))
        #expect(near(recessZ.1 - recessZ.0, d.recessHeight - 2 * d.chamfer, 1e-6))
        var cavityX = (Double.infinity, -Double.infinity)
        for (t, p) in parts.enumerated() where p == Nano6ShellPart.cavity.rawValue {
            for k in 0..<3 {
                let q = m.position(Int(m.indices[3 * t + k]))
                #expect(hypot(q.x - j.centreX, q.z) <= j.bore / 2 + 1e-6)
                #expect(q.y <= -S.height / 2 + j.depth + 1e-6)
                cavityX = (min(cavityX.0, q.x), max(cavityX.1, q.x))
            }
        }
        // The bore's centre is 2.7 from the right end (Apple's connector picture).
        #expect(near((cavityX.0 + cavityX.1) / 2, j.centreX, 1e-6))
        #expect(near(S.width / 2 - (cavityX.0 + cavityX.1) / 2, 2.7, 1e-6))
        // The jack's white plastic ring: from the foot of the body's chamfer to the
        // Ø3.6 bore, entirely within the flat end.
        for (t, p) in parts.enumerated() where p == Nano6ShellPart.jackRing.rawValue {
            for k in 0..<3 {
                let q = m.position(Int(m.indices[3 * t + k]))
                #expect(hypot(q.x - j.centreX, q.z) <= j.ring / 2 - j.metalInset + 1e-6)
                #expect(hypot(q.x - j.centreX, q.z) >= j.bore / 2 - 1e-6)
                #expect(q.y <= -S.height / 2 + j.ringDepth + 1e-6)
            }
        }
        // Round the jack the face outside the Ø4.2 ring stays plain aluminium, and the
        // port parts inside it lie within the ring.
        for (t, p) in parts.enumerated() {
            let ks = (0..<3).map { Int(m.indices[3 * t + $0]) }
            let c = ks.reduce(Nano7Vec(0, 0, 0)) { $0 + m.position($1) } * (1.0 / 3)
            guard c.y < 0, c.x > d.recessLength / 2 + 1, abs(c.z) < P.endFaceHalfDepth - 0.01,
                  abs(c.x) < P.halfWidth(z: c.z) - S.planCorner - 0.01 else { continue }
            let r = hypot(c.x - j.centreX, c.z)
            let part = Nano6ShellPart(rawValue: p)!
            if r > j.ring / 2 + 1e-4 {
                #expect(part == .blasted)
            } else {
                #expect(part == .portChamfer || part == .jackRing || part == .cavity)
                #expect(r <= j.ring / 2 + 1e-6)
            }
        }
    }

    @Test("Glass is 36.3 square with the 2.3 corners, top at glassTop; its parts split top and edge")
    func glass() {
        let m = M.glass()
        let (lo, hi) = bounds(m)
        #expect(near(lo.x, -S.glassWidth / 2) && near(hi.x, S.glassWidth / 2))
        #expect(near(lo.y, -S.glassHeight / 2) && near(hi.y, S.glassHeight / 2))
        #expect(near(hi.z, S.glassTop))
        #expect(near(lo.z, S.glassTop - S.glassWall))
        #expect(finite(m))
        #expect(worstFaceAgreement(m) > 0.98)
        let parts = m.glassParts()
        #expect(parts.contains(Nano7GlassPart.top.rawValue))
        #expect(parts.contains(Nano7GlassPart.edge.rawValue))
        // The display area sits fully on the flat glass top.
        #expect(S.displayWidth / 2 < S.glassWidth / 2 - S.glassEdge)
    }

    @Test("Display is a flat 27.7 square at the display plane")
    func display() {
        let m = M.display()
        let (lo, hi) = bounds(m)
        let z = Nano6BodyCamera.displayZ
        #expect(near(lo.x, -S.displayWidth / 2) && near(hi.x, S.displayWidth / 2))
        #expect(near(lo.y, -S.displayHeight / 2) && near(hi.y, S.displayHeight / 2))
        #expect(near(lo.z, z) && near(hi.z, z))
        #expect(m.triangleCount > 0 && finite(m))
        let us = stride(from: 0, to: m.uvs.count, by: 2).map { m.uvs[$0] }
        let vs = stride(from: 1, to: m.uvs.count, by: 2).map { m.uvs[$0] }
        #expect(us.min()! <= 0.001 && us.max()! >= 0.999)
        #expect(vs.min()! <= 0.001 && vs.max()! >= 0.999)
    }

    @Test("An open gap separates the hinge under Sleep from the opposite lip")
    func hinge() {
        let b = S.bracket
        let hinge = M.clipBracket(), lip = M.clipLip()
        let (lo, hi) = bounds(lip)
        #expect(near(lo.z, S.clipInnerZ) && near(hi.z, -S.depth / 2))
        #expect(hi.x + b.lipX < -12 && bounds(hinge).lo.x + b.pivotX > 7)
        #expect(lo.x + b.lipX > -S.clipWidth / 2)
        #expect(bounds(hinge).hi.x + b.pivotX < S.clipWidth / 2)
        for piece in [hinge, lip] {
            #expect(openEdges(piece) == 0)
            #expect(worstFaceAgreement(piece) > 0.99)
            #expect(signedVolume(piece) > 0)
        }
    }

    @Test("Clip plate: 35.5 square, 0.85 thick, its back at clipOuterZ; bracket 23 long in the gap")
    func clip() {
        let plate = M.clipPlate()
        let (pl, ph) = bounds(plate)
        #expect(near(pl.x, -S.clipWidth / 2) && near(ph.x, S.clipWidth / 2))
        #expect(near(pl.y, -S.clipHeight / 2) && near(ph.y, S.clipHeight / 2))
        #expect(near(pl.z, S.clipOuterZ) && near(ph.z, S.clipInnerZ))
        #expect(finite(plate))
        #expect(openEdges(plate) == 0)
        #expect(worstFaceAgreement(plate) > 0.98)
        let area = S.clipWidth * S.clipHeight - (4 - Double.pi) * S.clipCorner * S.clipCorner
        let volume = signedVolume(plate)
        #expect(volume > area * S.clipThickness * 0.93 && volume < area * S.clipThickness)

        let bracket = M.clipBracket()
        let (bl, bh) = bounds(bracket)
        #expect(near(bl.x, -S.bracket.width / 2) && near(bh.x, S.bracket.width / 2))
        #expect(near(bl.y, -S.bracket.length / 2) && near(bh.y, S.bracket.length / 2))
        #expect(near(bl.z, S.clipInnerZ) && near(bh.z, -S.depth / 2))
        #expect(openEdges(bracket) == 0)
        #expect(signedVolume(bracket) > 0)
        // The clip plate's outer face is its own part, its texture coordinates 0...1.
        let parts = plate.nano6ClipParts()
        #expect(parts.count == plate.triangleCount)
        #expect(parts.filter { $0 == Nano6ClipPart.face.rawValue }.count > 0)
        #expect(parts.filter { $0 == Nano6ClipPart.edge.rawValue }.count > 0)
        for (t, p) in parts.enumerated() where p == Nano6ClipPart.face.rawValue {
            for k in 0..<3 {
                let i = Int(plate.indices[3 * t + k])
                #expect(near(plate.position(i).z, S.clipOuterZ, 1e-6))
                #expect(plate.uvs[2 * i] >= 0 && plate.uvs[2 * i] <= 1)
                #expect(plate.uvs[2 * i + 1] >= 0 && plate.uvs[2 * i + 1] <= 1)
            }
        }
    }

    @Test("Top keys stand 0.5 proud of the top face at the drawing's positions")
    func topKeys() {
        let v = S.volumeKeys, top = S.height / 2
        for cx in [v.firstCentreX, v.secondCentreX] {
            let k = M.volumeKey(centreX: cx)
            let (lo, hi) = bounds(k)
            #expect(near(hi.y, top + v.rise, 1e-3))
            #expect(near(hi.x - cx, (lo.x - cx) * -1, 1e-3))
            #expect(near(hi.x - cx, v.diameter / 2, 1e-3))
            #expect(near(hi.z, v.diameter / 2, 1e-3) && near(lo.z, -v.diameter / 2, 1e-3))
            #expect(finite(k) && worstFaceAgreement(k) > 0.9)
            let kp = k.nano6KeyParts(side: .top)
            #expect(kp.contains(Nano6KeyPart.face.rawValue) && kp.contains(Nano6KeyPart.edge.rawValue))
            let ring = M.volumeKeyRing(centreX: cx)
            let (rl, rh) = bounds(ring)
            #expect(near(rh.y, top + 0.004, 1e-6))
            #expect(near(rh.x - cx, v.diameter / 2 + v.gap, 1e-3))
            #expect(near(rl.x - cx, -(v.diameter / 2 + v.gap), 1e-3))
        }
        let s = S.sleepKey
        let k = M.sleepKey()
        let (lo, hi) = bounds(k)
        #expect(near(hi.x - lo.x, s.length, 0.02))
        #expect(near(hi.z - lo.z, s.height, 0.02))
        #expect(near(hi.y, top + s.rise, 1e-3))
        #expect(near((lo.x + hi.x) / 2, s.centreX, 0.02))
        let ring = M.sleepKeyRing()
        let (rl, rh) = bounds(ring)
        #expect(near(rh.x - rl.x, s.length + 2 * s.gap, 0.02))
        #expect(near((rl.x + rh.x) / 2, s.centreX, 0.02))
    }

    @Test("Bottom ports: the dock's socket, tongue and contacts sit in its recess; the glass seam is a ring")
    func bottomPorts() {
        let d = S.dock, bottom = -S.height / 2
        let slot = M.dockSlot()
        let (sl, sh) = bounds(slot)
        #expect(near(sh.x - sl.x, d.openingLength, 0.03))
        #expect(near(sh.z - sl.z, d.openingHeight, 0.03))
        #expect(near(sl.y, bottom + d.recessDepth - 0.006, 1e-6))
        #expect(sl.x > -d.recessLength / 2 && sh.x < d.recessLength / 2)

        let tongue = M.dockTongue()
        let (tl, th) = bounds(tongue)
        #expect(near(th.x - tl.x, d.tongueLength, 0.03))
        #expect(near(th.z - tl.z, d.tongueHeight, 0.03))
        #expect(tl.x > sl.x && th.x < sh.x && tl.z > sl.z && th.z < sh.z)
        #expect(near(tl.y, bottom + d.recessDepth - d.tongueRise, 1e-3))
        #expect(finite(tongue) && worstFaceAgreement(tongue) > 0.9)
        let kp = tongue.nano6KeyParts(side: .bottom)
        #expect(kp.contains(Nano6KeyPart.face.rawValue) && kp.contains(Nano6KeyPart.edge.rawValue))

        let contacts = M.dockContacts()
        #expect(contacts.triangleCount == d.contacts * 2)
        let (kl, kh) = bounds(contacts)
        #expect(kl.x > tl.x && kh.x < th.x)
        #expect(near((kl.x + kh.x) / 2, 0, 0.05))
        #expect(near(kh.y, bottom + d.recessDepth - d.tongueRise - 0.02, 1e-4))
        #expect(kh.y < tl.y)

        // The glass seam: a thin ring on the face round the glass outline.
        let gasket = M.glassGasket()
        let (gl, gh) = bounds(gasket)
        #expect(near(gh.x, S.glassWidth / 2 + 0.12, 1e-6) && near(gh.z, S.depth / 2 + 0.002, 1e-6))
        #expect(gl.x < -S.glassWidth / 2 && gh.y > S.glassHeight / 2)
        #expect(finite(gasket) && gasket.triangleCount > 0)
    }
}

private func near(_ a: Double, _ b: Double, _ tol: Double = 2e-4) -> Bool { abs(a - b) <= tol }
