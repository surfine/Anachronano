import Foundation
import Testing
@testable import NanoOnWatchCore

// The 3D body's meshes (階段 D): the shell's section, closed and outward-facing
// surfaces, and every part where the photos put it.

private typealias S = Nano7BodySpec
private typealias P = Nano7Profile
private typealias M = Nano7BodyMeshes

/// Inside the aluminium solid: the plan outline (corner `planCorner`) at height z.
private func insideShell(_ p: Nano7Vec) -> Bool {
    guard abs(p.z) <= P.sideRadius else { return false }
    // The Home key's pocket in the front face.
    if hypot(p.x - S.homeCentre.x, p.y - S.homeCentre.y) < S.homeDiameter / 2, p.z > P.sideRadius - M.pocketDepth {
        return false
    }
    let hx = P.halfWidth(z: p.z), hy = P.halfHeight(z: p.z), r = S.planCorner
    let qx = abs(p.x) - (hx - r), qy = abs(p.y) - (hy - r)
    if qx <= 0 || qy <= 0 { return abs(p.x) <= hx && abs(p.y) <= hy }
    return qx * qx + qy * qy <= r * r
}

private func bounds(_ m: Nano7Mesh) -> (lo: Nano7Vec, hi: Nano7Vec) {
    var lo = Nano7Vec(.infinity, .infinity, .infinity), hi = Nano7Vec(-.infinity, -.infinity, -.infinity)
    for i in 0..<m.vertexCount {
        let p = m.position(i)
        lo = Nano7Vec(min(lo.x, p.x), min(lo.y, p.y), min(lo.z, p.z))
        hi = Nano7Vec(max(hi.x, p.x), max(hi.y, p.y), max(hi.z, p.z))
    }
    return (lo, hi)
}

/// Each triangle's face normal against its vertices' normals (smallest cosine).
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

/// Directed edges after welding vertices at the same position: a closed, consistently
/// turned surface has each directed edge once and its reverse once.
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

@Suite("nano 7 body: section")
struct Nano7ProfileTests {
    @Test("Size is Apple's published 76.5 x 39.6 x 5.4 mm (2012 and 2015 tech specs)")
    func published() {
        #expect(S.height == 76.5 && S.width == 39.6 && S.depth == 5.4)
    }

    @Test("Long sides are half-rounds of half the thickness; ends round over by endRound")
    func section() {
        let r = P.sideRadius
        #expect(abs(r - S.depth / 2) < 1e-12)
        #expect(abs(P.halfWidth(z: 0) - S.width / 2) < 1e-12)
        #expect(abs(P.halfWidth(z: r) - (S.width / 2 - r)) < 1e-12)
        #expect(abs(P.halfWidth(z: -r) - P.halfWidth(z: r)) < 1e-12)
        // A circle: (W/2 - r - halfWidth... ) at 45°.
        let z = r * sin(Double.pi / 4)
        #expect(abs(P.halfWidth(z: z) - (S.width / 2 - r + r * cos(Double.pi / 4))) < 1e-9)
        #expect(abs(P.halfHeight(z: 0) - S.height / 2) < 1e-12)
        #expect(abs(P.halfHeight(z: P.endFlatHalfDepth) - S.height / 2) < 1e-12)
        #expect(abs(P.halfHeight(z: r) - (S.height / 2 - S.endRound)) < 1e-12)
        // Monotonic towards the faces.
        var last = P.halfWidth(z: 0)
        for k in 1...50 {
            let w = P.halfWidth(z: r * Double(k) / 50)
            #expect(w <= last + 1e-12)
            last = w
        }
    }
}

@Suite("nano 7 body: meshes")
struct Nano7MeshTests {
    let shell = M.shell()

    @Test("Shell: 39.6 x 76.5 x 5.4 mm")
    func size() {
        let (lo, hi) = bounds(shell)
        #expect(abs(hi.x - lo.x - S.width) < 0.01)
        #expect(abs(hi.y - lo.y - S.height) < 0.01)
        #expect(abs(hi.z - lo.z - S.depth) < 1e-4)
        #expect(abs(hi.x + lo.x) < 1e-4 && abs(hi.y + lo.y) < 1e-4 && abs(hi.z + lo.z) < 1e-4)
    }

    @Test("Shell: closed, turned outward, with the solid's volume")
    func closed() {
        #expect(openEdges(shell) == 0)
        let v = signedVolume(shell)
        // Area of the section: the rectangle between the half-rounds plus the half-rounds,
        // times the height, less the end round-overs and plan corners (under 0.5 %).
        let r = P.sideRadius
        let pocket = Double.pi * pow(S.homeDiameter / 2, 2) * M.pocketDepth
        // Less the two ports' cavities (their openings' areas times their depths).
        func capsuleArea(_ hl: Double, _ hw: Double) -> Double { 4 * hw * (hl - hw) + .pi * hw * hw }
        let j = S.jackPort, l = S.lightningPort
        let ports = capsuleArea(j.openHL, j.openHW) * j.shelfDepth + capsuleArea(j.openHL - j.shelf, j.openHW - j.shelf)
            * (j.depth - j.shelfDepth) + capsuleArea(l.openHL, l.openHW) * l.depth
        let ideal = ((S.width - 2 * r) * S.depth + .pi * r * r) * S.height - pocket - ports
        #expect(v > 0)
        #expect(abs(v - ideal) / ideal < 0.005)
    }

    @Test("Shell normals: unit, outward, and smooth with the faces")
    func normals() {
        for i in 0..<shell.vertexCount {
            let p = shell.position(i), n = shell.normal(i)
            #expect(abs(n.length - 1) < 1e-5)
            // The pocket's two sharp edges (rim and floor): a step along one face's normal
            // runs along the other face, so the test below cannot tell there.
            let onCircle = abs(hypot(p.x - S.homeCentre.x, p.y - S.homeCentre.y) - S.homeDiameter / 2) < 1e-3
            if onCircle && (abs(p.z - P.sideRadius) < 1e-3 || abs(p.z - (P.sideRadius - M.pocketDepth)) < 1e-3) { continue }
            // In a port (below the end face, within its outline): the normal faces into the
            // cavity: never up into the body, never away from the port's axis.
            if let port = [S.jackPort, S.lightningPort].first(where: { pt in
                p.y > -S.height / 2 + 1e-6 && p.y < -S.height / 2 + pt.depth + 1e-6 && M.capsuleDistance(p.x - pt.centreX, p.z, hl: pt.hl, hw: pt.hw) <= 1e-5 }) {
                let a = p.x - port.centreX, b = -p.z
                let q = max(abs(a) - (port.hl - port.hw), 0) * (a < 0 ? -1 : 1)
                let radial = Nano7Vec(q, 0, -b).normalized
                #expect(n.y <= 1e-6 && n.dot(radial) <= 1e-6, "port vertex \(i) at \(p) n \(n)")
                continue
            }
            let out = p + n * 0.05, back = p - n * 0.05
            #expect(!insideShell(out), "vertex \(i) at \(p) n \(n)")
            #expect(insideShell(back), "vertex \(i) at \(p) n \(n)")
        }
        // Neighbouring samples are no more than about 10° apart.
        #expect(worstFaceAgreement(shell) > 0.95)
    }

    static let parts: [String: @Sendable () -> Nano7Mesh] = [
        "glass": { M.glass() }, "home key": { M.homeKey() }, "home gap": { M.homeGap() },
        "side key": { M.sideKey() }, "sleep key": { M.sleepKey() }, "antenna": { M.antennaWindow() },
        "lightning tongue": { M.lightningTongue() }, "glass gasket": { M.glassGasket() },
        "lightning contacts": { M.lightningContacts() },
    ]

    @Test("Every part's faces agree with its normals", arguments: parts.keys.sorted())
    func faces(_ name: String) {
        let m = Self.parts[name]!()
        #expect(m.triangleCount > 0)
        #expect(worstFaceAgreement(m) > 0.5)
        #expect((0..<m.vertexCount).allSatisfy { abs(m.normal($0).length - 1) < 1e-5 })
    }

    @Test("Front: glass inside the outline, mask inside the glass, display inside the mask, Home below")
    func front() {
        let g = bounds(M.glass())
        #expect(g.hi.x <= P.halfWidth(z: 0) && g.hi.y <= P.faceHalfHeight)
        #expect(abs(g.hi.z - S.glassTop) < 1e-5)
        #expect(S.maskWidth < S.glassWidth && S.maskHeight < S.glassHeight)
        #expect(S.displayWidth < S.maskWidth && S.displayHeight < S.maskHeight)
        let home = S.homeCentre.y, hr = S.homeDiameter / 2
        let maskBottom = S.displayCentre.y - S.maskHeight / 2
        #expect(home + hr < maskBottom)
        #expect(home - hr > -S.glassHeight / 2)
        // The glass has a hole over the key: seen from the front, no glass face covers
        // any point of the key (so the key and its ring are what is seen there).
        let glass = M.glass()
        let keyPoints = (0..<12).flatMap { ring in (0..<24).map { k -> (Double, Double) in
            let r = S.homeKeyRadius * Double(ring) / 12, a = Double(k) * .pi / 12
            return (S.homeCentre.x + r * cos(a), S.homeCentre.y + r * sin(a))
        } }
        var covered = 0
        for t in 0..<glass.triangleCount {
            let v = (0..<3).map { glass.position(Int(glass.indices[3 * t + $0])) }
            guard (v[1] - v[0]).cross(v[2] - v[0]).normalized.z > 0.5 else { continue }
            for (x, y) in keyPoints {
                func side(_ a: Nano7Vec, _ b: Nano7Vec) -> Double { (b.x - a.x) * (y - a.y) - (b.y - a.y) * (x - a.x) }
                let d = [side(v[0], v[1]), side(v[1], v[2]), side(v[2], v[0])]
                if d.allSatisfy({ $0 > 1e-9 }) || d.allSatisfy({ $0 < -1e-9 }) { covered += 1 }
            }
        }
        #expect(covered == 0)
        let k = bounds(M.homeKey())
        #expect(k.hi.z <= S.glassTop + 1e-6)
        #expect(abs((k.hi.x - k.lo.x) / 2 - S.homeKeyRadius) < 1e-4)
    }

    @Test("Side key on the left half-round, between the ends; scoop lower than the ends")
    func sideKey() {
        let m = M.sideKey(), b = bounds(m)
        #expect(b.hi.x < -(S.width / 2 - P.sideRadius))
        #expect(b.lo.x >= -S.width / 2 - S.sideKey.rise - 1e-6)
        #expect(b.hi.y <= S.height / 2 - S.sideKey.start + 1e-6)
        #expect(b.lo.y >= S.height / 2 - S.sideKey.end - 1e-6)
        #expect(b.hi.z < P.sideRadius && b.lo.z > -P.sideRadius)
        // Furthest out at the volume marks, less far in the scoop.
        func reach(atY y: Double) -> Double {
            var best = 0.0
            for i in 0..<m.vertexCount where abs(m.position(i).y - y) < 0.4 { best = max(best, -m.position(i).x) }
            return best
        }
        let plus = reach(atY: S.height / 2 - S.sideKey.plusAt)
        let mid = reach(atY: S.height / 2 - (S.sideKey.scoopStart + S.sideKey.scoopEnd) / 2)
        #expect(plus - mid > S.sideKey.scoopDepth * 0.8)
    }

    @Test("Slot chamfers ring each key just outside its gap, without touching the key")
    func keyChamfers() {
        let k = S.sideKey, c = bounds(M.sideKeyChamfer()), key = bounds(M.sideKey())
        let out = S.keyGap + S.keyChamfer
        #expect(abs(c.hi.y - (S.height / 2 - k.start + out)) < 1e-3)
        #expect(abs(c.lo.y - (S.height / 2 - k.end - out)) < 1e-3)
        #expect(c.hi.y > key.hi.y + S.keyGap && c.lo.y < key.lo.y - S.keyGap)
        let t = S.sleepKey, sc = bounds(M.sleepKeyChamfer()), sk = bounds(M.sleepKey())
        #expect(abs(sc.hi.x - (t.centreX + t.length / 2 + out)) < 1e-3)
        #expect(sc.lo.x < sk.lo.x - S.keyGap && sc.hi.x > sk.hi.x + S.keyGap)
        // On the housing: nothing of the ring stands proud like the key.
        #expect(sc.hi.y < sk.hi.y)
    }

    @Test("Openings and the sleep key on the flat end faces")
    func ends() {
        func circle(_ cx: Double, _ r: Double) -> Bool {
            (0..<72).allSatisfy { k in
                let a = Double(k) * .pi / 36
                return P.onBottomFace(x: cx + r * cos(a), z: r * sin(a))
            }
        }
        func capsule(_ cx: Double, _ hl: Double, _ hw: Double) -> Bool {
            circle(cx - (hl - hw), hw) && circle(cx + (hl - hw), hw)
        }
        #expect(circle(S.jack.centreX, S.jack.ring / 2))
        #expect(capsule(S.lightning.centreX, S.lightning.bezelLength / 2, S.lightning.bezelHeight / 2))
        #expect(capsule(S.sleepKey.centreX, S.sleepKey.length / 2 + S.keyGap, S.sleepKey.height / 2 + S.keyGap))
        // Jack and Lightning do not touch.
        #expect(S.jack.centreX + S.jack.ring / 2 < S.lightning.centreX - S.lightning.bezelLength / 2)
        // The sleep key sits on the top end, the openings on the bottom end.
        // (its wall goes on into the slot, below the end face).
        let sleep = bounds(M.sleepKey())
        #expect(abs(sleep.hi.y - (S.height / 2 + S.sleepKey.rise)) < 0.01)
        #expect(sleep.lo.y < S.height / 2)
        // The tongue sits inside the Lightning cavity, short of the end face.
        let t = bounds(M.lightningTongue()), l = S.lightningPort
        #expect(abs(t.lo.y - (-S.height / 2 + S.tongue.front)) < 1e-4 && t.hi.y <= -S.height / 2 + l.depth + 1e-4)
        #expect(t.lo.x > l.centreX - l.openHL && t.hi.x < l.centreX + l.openHL && t.hi.z < l.openHW)
        // Its contacts: one row at the set pitch on the front-glass side, proud of the
        // tongue, inside the opening.
        let c = bounds(M.lightningContacts()), k = S.contacts
        #expect(M.lightningContacts().triangleCount == k.count * 12)
        #expect(c.lo.z > 0)
        #expect(abs((c.hi.x - c.lo.x) - (Double(k.count - 1) * k.pitch + k.width)) < 1e-4)
        #expect(abs(c.hi.z - (S.tongue.thickness / 2 + k.proud)) < 1e-4 && c.hi.z < l.openHW)
        #expect(c.lo.y < t.lo.y && c.lo.y > -S.height / 2)
    }

    @Test("Side key: the play/pause segment a pill lower, inside the key's edges, a long spoon at the top, a short rise at the bottom")
    func sideKeySteps() {
        let s = S.sideKey, mid = S.height / 2 - (s.start + s.end) / 2
        let pm = S.height / 2 - (s.scoopStart + s.scoopEnd) / 2 - mid, half = (s.scoopEnd - s.scoopStart) / 2
        // Full depth across the pill's middle; none at the key's long edges or on the
        // volume segments.
        let inner = s.width / 2 - s.scoopInset - s.scoopRampSide
        for b in stride(from: -inner, through: inner, by: inner / 4) {
            #expect(abs(M.sideKeyPocket(pm, b).depth - s.scoopDepth) < 1e-9)
        }
        #expect(M.sideKeyPocket(pm, s.width / 2 - s.scoopInset).depth == 0)
        #expect(M.sideKeyPocket(S.height / 2 - s.plusAt - mid, 0).depth == 0)
        #expect(M.sideKeyPocket(S.height / 2 - s.minusAt - mid, 0).depth == 0)
        // Along the centre line: the top spoon reaches full depth only near the round
        // end's centre (more than half the pill's half width in), the bottom within
        // scoopRampBottom; the top is the longer. The spoon is steep near its rim: past
        // 40% of its depth a quarter of the way down, level at its foot.
        func run(_ from: Double, _ dir: Double) -> Double {
            var a = from
            while M.sideKeyPocket(a, 0).depth < s.scoopDepth * 0.99 { a += dir * 0.001 }
            return abs(a - from)
        }
        let top = run(pm + half, -1), bottom = run(pm - half, 1)
        let hwp = s.width / 2 - s.scoopInset
        #expect(top > 0.5 * hwp && top <= s.scoopSpoonLength * hwp && bottom <= s.scoopRampBottom && top > 1.3 * bottom)
        let rim = M.sideKeyPocket(pm + half - 0.25 * s.scoopSpoonLength * hwp, 0).depth, centre = M.sideKeyPocket(pm + half - s.scoopSpoonLength * hwp + 0.05, 0).depth
        #expect(rim > 0.4 * s.scoopDepth && s.scoopDepth - centre < 0.02 * s.scoopDepth)
        // The parts: both present; the play/pause triangles all lie between the steps.
        let key = M.sideKey(), parts = key.sideKeyParts()
        #expect(Set(parts) == Set(Nano7SideKeyPart.allCases.map(\.rawValue)))
        for t in 0..<key.triangleCount where parts[t] == Nano7SideKeyPart.playPause.rawValue {
            let y = key.position(Int(key.indices[3 * t])).y - mid
            #expect(y < pm + half + 0.1 && y > pm - half - 0.1)   // one sample along the key
        }
    }

    @Test("Antenna window: centred, on the back at the bottom, over onto the bottom end, outside the shell")
    func antenna() {
        let m = M.antennaWindow(), b = bounds(m)
        #expect(abs(b.hi.x + b.lo.x) < 1e-4)
        #expect(abs(b.hi.x - b.lo.x - S.antenna.width) < 1e-3)
        #expect(b.hi.x <= P.faceHalfWidth)
        #expect(abs(b.hi.y - (-S.height / 2 + S.antenna.backHeight)) < 1e-4)
        #expect(b.lo.y < -S.height / 2)
        #expect(abs(b.hi.z - S.antenna.bottomTo) < 1e-4)
        #expect(b.lo.z < -P.sideRadius)
        for i in 0..<m.vertexCount {
            let p = m.position(i)
            #expect(!insideShell(p), "\(p)")
            #expect(insideShell(p - m.normal(i) * 0.02), "\(p)")
        }
    }
}
