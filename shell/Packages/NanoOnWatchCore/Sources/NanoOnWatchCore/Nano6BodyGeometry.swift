import Foundation

// The iPod nano 6 body as triangle meshes. Pure geometry: positions and normals in
// body millimetres (Nano6BodySpec frame: x right, y up, z out of the front glass,
// origin at the centre). RealityKit turns the meshes into geometry in
// Nano6BodyRealityMesh.swift and the app's Nano6BodyScene.swift.
//
// The builders reuse the nano 7 toolkit in Nano7BodyGeometry.swift (Nano7Vec,
// Nano7Mesh, Nano7RoundRect, flatRoundRect, capsuleDistance, capsuleRing).

/// The shell's section at height z: a rounded-rectangle slab (half sizes width/2,
/// height/2, plan corner `planCorner`) whose front and back edges round over — by
/// `shoulderSide` at the device's left and right ends and by `shoulderEnd` at its
/// top and bottom ends. The glass projects slightly past the tangent lines.
public enum Nano6Profile {
    typealias S = Nano6BodySpec

    /// Half the body's depth.
    public static var halfDepth: Double { S.depth / 2 }

    /// Zero for a continuous half-round.
    public static var flatHalfDepth: Double { S.depth / 2 - S.shoulderSide }

    /// Half the depth of the flat top and bottom end faces (the keys and the ports
    /// sit on them): the end bevel starts here.
    public static var endFaceHalfDepth: Double { S.depth / 2 - S.shoulderEnd }

    /// How far the section at height z is inset from the full size along x (the
    /// device's left and right ends).
    public static func insetX(z: Double) -> Double { inset(z: z, radius: S.shoulderSide) }

    /// How far the section at height z is inset from the full size along y (the
    /// device's top and bottom ends).
    public static func insetY(z: Double) -> Double { inset(z: z, radius: S.shoulderEnd) }

    /// The round-over's inset at height z: 0 on the flat faces, `radius` at the
    /// front and back faces.
    static func inset(z: Double, radius: Double) -> Double {
        let over = min(radius, max(0, abs(z) - (S.depth / 2 - radius)))
        guard over > 0 else { return 0 }
        return radius - (radius * radius - over * over).squareRoot()
    }

    public static func halfWidth(z: Double) -> Double { S.width / 2 - insetX(z: z) }
    public static func halfHeight(z: Double) -> Double { S.height / 2 - insetY(z: z) }

    /// The plan corner: the same all the way through the thickness, so the body's
    /// vertical corners stay Apple's edge breaks.
    public static func corner(z: Double) -> Double { S.planCorner }

    /// The round-over's angle along x: 0 on the flat side face, 90° at the front or
    /// back face.
    public static func edgeAngleX(z: Double) -> Double { edgeAngle(z: z, radius: S.shoulderSide) }

    /// The round-over's angle along y.
    public static func edgeAngleY(z: Double) -> Double { edgeAngle(z: z, radius: S.shoulderEnd) }

    static func edgeAngle(z: Double, radius: Double) -> Double {
        let over = min(radius, max(0, abs(z) - (S.depth / 2 - radius)))
        return over > 0 ? asin(min(1, over / radius)) : 0
    }

    /// Half sizes of the flat front and back faces (at |z| = depth/2).
    public static var faceHalfWidth: Double { halfWidth(z: S.depth / 2) }
    public static var faceHalfHeight: Double { halfHeight(z: S.depth / 2) }
    public static var faceCorner: Double { corner(z: S.depth / 2) }

    /// How fast the section's half-width falls with z: 0 on the flat sides, and
    /// on the round-over it is the tangent of the shoulder angle.
    public static func widthSlope(z: Double) -> Double { slope(z: z, radius: S.shoulderSide) }

    /// How fast the section's half-height falls with z.
    public static func heightSlope(z: Double) -> Double { slope(z: z, radius: S.shoulderEnd) }

    static func slope(z: Double, radius: Double) -> Double {
        let over = abs(z) - (S.depth / 2 - radius)
        guard over > 0 else { return 0 }
        let d = over / (radius * radius - over * over).squareRoot()
        return z < 0 ? d : -d
    }

    /// A point on the shell: outline sample `i` of `outline` at height z, with its
    /// outward normal. The outline turns with z (the two round-overs have different
    /// radii), so the normal leans towards z by the section's rate of change.
    static func surface(_ outline: Nano7RoundRect, _ i: Int, z: Double) -> (Nano7Vec, Nano7Vec) {
        let p = outline.point(i, hx: halfWidth(z: z), hy: halfHeight(z: z), r: corner(z: z))
        if abs(z) >= halfDepth { return (Nano7Vec(p.x, p.y, z), Nano7Vec(0, 0, z < 0 ? -1 : 1)) }
        let ct = cos(p.theta), st = sin(p.theta)
        // The outline's corners keep their radius, so the section's corner centres
        // move with the sides and the ends; the normal leans towards z by as much
        // as the outline's own direction carries of the two.
        let n = Nano7Vec(ct, st, -(abs(ct) * widthSlope(z: z) + abs(st) * heightSlope(z: z)))
        return (Nano7Vec(p.x, p.y, z), n.length > 1e-9 ? n.normalized : Nano7Vec(0, 0, z < 0 ? -1 : 1))
    }
}

// MARK: - The faces keys and ports sit on

/// A flat end face of the body: the top (y = +height/2) or the bottom (y = -height/2).
/// Key coordinates: `a` along x from `centreX`, `b` across the face (top: +z; bottom:
/// -z, so b runs towards the back), `h` out of the face.
public struct Nano6KeyFace: Equatable, Sendable {
    public enum Side: Sendable { case top, bottom }
    public let side: Side
    public let centreX: Double
    /// The centre across the face (the dock connector's recess sits towards the back).
    public let centreB: Double
    /// How far inside the nominal face the coordinates start (a port's recess floor).
    public let offset: Double
    public init(side: Side, centreX: Double = 0, centreB: Double = 0, offset: Double = 0) {
        self.side = side; self.centreX = centreX; self.centreB = centreB; self.offset = offset
    }

    public var normal: Nano7Vec { side == .top ? Nano7Vec(0, 1, 0) : Nano7Vec(0, -1, 0) }

    public func map(_ a: Double, _ b: Double, _ h: Double) -> Nano7Vec {
        switch side {
        case .top: return Nano7Vec(centreX + a, Nano6BodySpec.height / 2 - offset + h, centreB + b)
        case .bottom: return Nano7Vec(centreX + a, -Nano6BodySpec.height / 2 + offset - h, -(centreB + b))
        }
    }
}

// MARK: - The meshes

public enum Nano6BodyMeshes {
    typealias S = Nano6BodySpec
    typealias P = Nano6Profile

    /// Texture repeats every this many millimetres on the aluminium (the blasted grain).
    public static let grainTile = 1.5

    // MARK: Shell

    /// The outline the shell's loft is sampled on: the ends sampled finely (40
    /// samples across) so the bottom end's flat part has vertices close to the ports'
    /// outlines and room for the two carved port patches side by side.
    static let shellOutline = Nano7RoundRect(side: 8, end: 40, corner: 32)

    /// The aluminium shell: a loft of the rounded-rectangle section through its
    /// thickness with half-round sides. The front
    /// and back faces are flat. The bottom end's flat part
    /// is built with the dock connector's pocket and the headphone jack's bore cut into
    /// it (real depth: chamfer, walls, floor). Closed (every edge shared by two
    /// triangles).
    public static func shell(roundSteps: Int = 16, endSteps: Int = 16) -> Nano7Mesh {
        let outline = shellOutline
        let e = S.shoulderSide, ee = S.shoulderEnd
        // Sample both circular profiles by angle, keeping the shared rows once.
        let count = max(16, roundSteps)
        let endSteps = max(16, endSteps)
        var zs = (-count...count).map { e * sin(Double($0) / Double(count) * .pi / 2) }
        for k in 0...endSteps {
            let a = Double(k) / Double(endSteps) * .pi / 2
            zs.append(-(S.depth / 2 - ee + ee * sin(a)))
            zs.append(S.depth / 2 - ee + ee * sin(a))
        }
        var rows_z: [Double] = []
        for v in zs.sorted() where rows_z.last.map({ abs($0 - v) > 1e-6 }) ?? true { rows_z.append(v) }
        zs = rows_z
        var m = Nano7Mesh()
        var rows: [[UInt32]] = []
        for z in zs {
            var row: [UInt32] = []
            for i in 0..<outline.count {
                let (p, n) = P.surface(outline, i, z: z)
                let th = outline.point(i, hx: 1, hy: 1, r: 0.5).theta
                row.append(m.add(p, n, uv: (perimeter(outline, upTo: i) / grainTile, z / grainTile),
                                 tangent: Nano7Vec(-sin(th), cos(th), 0)))
            }
            rows.append(row)
        }
        // The bottom end's flat part round the ports is left out of the loft and built
        // again with the ports' pockets in it.
        let d = S.dock, j = S.jack
        let dockR = portRegion(centerX: 0, halfAlong: d.recessLength / 2, halfAcross: d.recessHeight / 2,
                               margin: 0.2, rows: rows, outline: outline, mesh: m, centreB: d.recessCentreB)
        let jackR = portRegion(centerX: j.centreX, halfAlong: j.ring / 2, halfAcross: j.ring / 2,
                               margin: 0.2, rows: rows, outline: outline, mesh: m, minCol: dockR.cols.upperBound)
        let regions = [dockR, jackR]
        for j in 0..<(rows.count - 1) {
            for i in 0..<outline.count {
                if regions.contains(where: { $0.cols.contains(i) && $0.cols.contains(i + 1) && $0.rows.contains(j) && $0.rows.contains(j + 1) }) {
                    continue
                }
                let k = (i + 1) % outline.count
                m.quad(rows[j][i], rows[j][k], rows[j + 1][k], rows[j + 1][i])
            }
        }
        carveDock(region: dockR, rows: rows, outline: outline, into: &m)
        carveJack(region: jackR, rows: rows, outline: outline, into: &m)
        // Front and back faces: flat rounded rectangles sampled on the loft's own
        // outline, so the caps' edges meet the loft's rows vertex for vertex. Their
        // texture coordinates span the face once (graded like the nano 7's back).
        cap(into: &m, outline: outline, z: S.depth / 2, front: true)
        cap(into: &m, outline: outline, z: -S.depth / 2, front: false)
        return m
    }

    static func cap(into m: inout Nano7Mesh, outline o: Nano7RoundRect, z: Double, front: Bool) {
        let n = Nano7Vec(0, 0, front ? 1 : -1)
        let hx = P.halfWidth(z: z), hy = P.halfHeight(z: z), r = P.corner(z: z)
        func uv(_ x: Double, _ y: Double) -> (Double, Double) { (0.5 + x / (2 * hx), 0.5 - y / (2 * hy)) }
        let ring = (0..<o.count).map { i -> UInt32 in
            let p = o.point(i, hx: hx, hy: hy, r: r)
            return m.add(Nano7Vec(p.x, p.y, z), n, uv: uv(p.x, p.y), tangent: Nano7Vec(1, 0, 0))
        }
        m.fan(centre: m.add(Nano7Vec(0, 0, z), n, uv: uv(0, 0), tangent: Nano7Vec(1, 0, 0)), ring: ring)
    }

    static func perimeter(_ o: Nano7RoundRect, upTo i: Int) -> Double {
        let hx = S.width / 2, hy = S.height / 2, r = S.planCorner
        var s = 0.0
        var prev = o.point(0, hx: hx, hy: hy, r: r)
        guard i > 0 else { return 0 }
        for k in 1...i {
            let cur = o.point(k % o.count, hx: hx, hy: hy, r: r)
            s += hypot(cur.x - prev.x, cur.y - prev.y)
            prev = cur
        }
        return s
    }

    // MARK: The bottom face's ports

    /// Columns and rows of the shell's loft replaced by a port's patch: the bottom
    /// end's flat part (rows within |z| <= endFaceHalfDepth) across the port's outline
    /// with at least `margin` all round.
    struct PortRegion { var cols: ClosedRange<Int>; var rows: ClosedRange<Int> }

    static func portRegion(centerX: Double, halfAlong: Double, halfAcross: Double, margin: Double,
                           rows: [[UInt32]], outline: Nano7RoundRect, mesh m: Nano7Mesh,
                           minCol: Int? = nil, centreB: Double = 0) -> PortRegion {
        let first = outline.samples.firstIndex { $0.0 == 6 }!, last = outline.samples.firstIndex { $0.0 == 7 }!
        // The patch must stop before the side face.
        let cornerEnd = outline.samples.lastIndex { $0.0 == 7 }!
        func z(_ j: Int) -> Double { m.position(Int(rows[j][first])).z }
        let ja = (0..<rows.count).last { z($0) <= -(halfAcross + margin) - centreB && z($0) >= -P.endFaceHalfDepth - 1e-9 }!
        let jb = (0..<rows.count).first { z($0) >= halfAcross + margin - centreB && z($0) <= P.endFaceHalfDepth + 1e-9 }!
        // Keep the full rectangular dock within the narrowest row. The circular
        // socket and the end arc both have their widest section at the midplane.
        let mid = centreB != 0 ? (abs(z(ja)) > abs(z(jb)) ? ja : jb) : (0..<rows.count).min { abs(z($0)) < abs(z($1)) }!
        func xs(_ i: Int) -> Double { m.position(Int(rows[mid][i])).x }
        let ia = max(minCol ?? first, (first...last).last { xs($0) <= centerX - halfAlong - margin }!)
        let ib = (first...cornerEnd).first { xs($0) >= centerX + halfAlong + margin }!
        precondition(ia < ib)
        return PortRegion(cols: ia...ib, rows: ja...jb)
    }

    /// The region's edge, once round (corners once).
    static func regionEdge(_ r: PortRegion, rows: [[UInt32]]) -> [UInt32] {
        var edge: [UInt32] = []
        for i in r.cols { edge.append(rows[r.rows.lowerBound][i]) }
        for j in r.rows.dropFirst() { edge.append(rows[j][r.cols.upperBound]) }
        for i in r.cols.reversed().dropFirst() { edge.append(rows[r.rows.upperBound][i]) }
        for j in r.rows.reversed().dropFirst().dropLast() { edge.append(rows[j][r.cols.lowerBound]) }
        return edge
    }

    /// The loft's grain texture coordinates at a point of the bottom end's flat part.
    static func bottomUV(x: Double, z: Double) -> (Double, Double) {
        let o = shellOutline
        let first = o.samples.firstIndex { $0.0 == 6 }!
        let p6 = perimeter(o, upTo: first)
        let start = P.halfWidth(z: z) - S.planCorner
        let xmin = -start
        // Round the plan corner the loft's coordinates follow the arc, not x.
        let dx = max(0, abs(x) - start)
        let arc = dx > 0 ? S.planCorner * asin(min(1, dx / S.planCorner)) : 0
        return ((p6 + x - xmin - dx + arc) / grainTile, z / grainTile)
    }

    /// One ring of a carved bottom-face port: outline sample `i` of `o` at `inset`
    /// inside the outline and `depth` into the end face, its normal tilted `tilt`
    /// (0 on the face, 90° a vertical wall). `grain`: the loft's grain coordinates
    /// (face-level rings), else texture (i/n, v) for the cavity's depth shading.
    static func portRing(into m: inout Nano7Mesh, o: Nano7RoundRect, centerX: Double, centerB: Double,
                         hl: Double, hw: Double, corner: Double, inset s: Double, depth d: Double, tilt a: Double,
                         v: Double, grain: Bool) -> [UInt32] {
        (0..<o.count).map { i in
            let q = o.point(i, hx: max(0, hl - s), hy: max(0, hw - s), r: max(0.01, corner - s))
            let x = centerX + q.x, z = -(centerB + q.y)
            let pos = Nano7Vec(x, -S.height / 2 + d, z)
            let outDir = Nano7Vec(cos(q.theta), 0, -sin(q.theta))
            let n = Nano7Vec(0, -1, 0) * cos(a) + outDir * -sin(a)
            let uv = grain ? bottomUV(x: x, z: z) : (Double(i) / Double(o.count), v)
            return m.add(pos, n, uv: uv, tangent: Nano7Vec(1, 0, 0))
        }
    }

    /// Duplicates the region's edge vertices with the surface's own normal and
    /// tangent there (-y on the flat part of the end, turned round the plan corner).
    static func regionOuter(_ r: PortRegion, rows: [[UInt32]], into m: inout Nano7Mesh) -> [UInt32] {
        regionEdge(r, rows: rows).map { idx in
            let k = Int(idx)
            let t = Nano7Vec(Double(m.tangents[4 * k]), Double(m.tangents[4 * k + 1]), Double(m.tangents[4 * k + 2]))
            return m.add(m.position(k), m.normal(k), uv: (Double(m.uvs[2 * k]), Double(m.uvs[2 * k + 1])), tangent: t)
        }
    }

    /// The 45° chamfer profile round a port's outline: a round-over into the slope,
    /// the slope itself, and a round-over up to the vertical wall. Returns rings from
    /// the face level (inset 0, depth 0) to the foot (inset `chamfer`, depth `chamfer`).
    static func chamferProfile(chamfer: Double, round rr: Double) -> [(inset: Double, depth: Double, tilt: Double)] {
        let b = Double.pi / 4
        let line = (chamfer - rr) / cos(b)
        var out: [(Double, Double, Double)] = []
        for k in 0...4 {
            let a = b * Double(k) / 4
            out.append((rr * sin(a), rr * (1 - cos(a)), a))
        }
        let s2 = rr * sin(b) + line * cos(b), h2 = rr * (1 - cos(b)) + line * sin(b)
        for k in 0...4 {
            let a = b + (Double.pi / 2 - b) * Double(k) / 4
            out.append((s2 + rr * (sin(a) - sin(b)), h2 + rr * (cos(b) - cos(a)), a))
        }
        return out
    }

    /// Joins the region's edge (outer, the rectangle round the port on the bottom
    /// face, its own duplicated vertices with the face's normal) to the port's
    /// face-level ring (`inner`, the smooth outline the chamfer rings start from).
    ///
    /// The cut end narrows at both faces. A locally short diagonal can trap
    /// the next step behind a corner. Find a complete path around the two
    /// loops using only outward triangles, minimizing squared diagonal lengths.
    static func stitchAnnulus(outer: [UInt32], inner: [UInt32], into m: inout Nano7Mesh) {
        func pt(_ idx: UInt32) -> (Double, Double) {
            let p = m.position(Int(idx))
            return (p.x, p.z)
        }
        var ring = Array(inner.reversed())
        // Start the inner ring at the vertex nearest the outer ring's first vertex: a
        // point on the visible chain, so the starting cut never crosses the port.
        let q0 = pt(outer[0])
        var nearest = 0
        var best = Double.infinity
        for (i, idx) in ring.enumerated() {
            let p = pt(idx)
            let d = (p.0 - q0.0) * (p.0 - q0.0) + (p.1 - q0.1) * (p.1 - q0.1)
            if d < best { best = d; nearest = i }
        }
        ring = Array(ring[nearest...] + ring[..<nearest])
        let n = outer.count, k = ring.count
        let stride = k + 1
        var cost = [Double](repeating: .infinity, count: (n + 1) * stride)
        var fromInner = [Bool](repeating: false, count: cost.count)
        cost[0] = 0
        let inside = ring.map(pt), outside = outer.map(pt)
        for a in 0...n {
            let q = outside[a % n]
            for b in 0...k {
                let idx = a * stride + b
                guard cost[idx].isFinite else { continue }
                let p = inside[b % k]
                let dx = q.0 - p.0, dz = q.1 - p.1
                let next = cost[idx] + dx * dx + dz * dz
                func forward(_ r: (Double, Double)) -> Bool {
                    dx * (r.1 - p.1) - dz * (r.0 - p.0) > 1e-10
                }
                if a < n, next < cost[idx + stride], forward(outside[(a + 1) % n]) {
                    cost[idx + stride] = next
                    fromInner[idx + stride] = false
                }
                if b < k, next < cost[idx + 1], forward(inside[(b + 1) % k]) {
                    cost[idx + 1] = next
                    fromInner[idx + 1] = true
                }
            }
        }
        precondition(cost.last!.isFinite, "No outward triangulation for port")
        var a = n, b = k
        while a > 0 || b > 0 {
            if fromInner[a * stride + b] {
                b -= 1
                m.triangle(ring[b], outer[a % n], ring[(b + 1) % k])
            } else {
                a -= 1
                m.triangle(ring[b % k], outer[a], outer[(a + 1) % n])
            }
        }
    }

    /// The bottom face round the dock connector rebuilt as its pocket: the 30-pin
    /// recess (rounded rectangle) with a polished 45° chamfer, a short wall and a
    /// floor `recessDepth` in.
    static func carveDock(region r: PortRegion, rows: [[UInt32]], outline: Nano7RoundRect, into m: inout Nano7Mesh) {
        let d = S.dock
        let down = Nano7Vec(0, -1, 0)
        let outer = regionOuter(r, rows: rows, into: &m)
        let o = Nano7RoundRect(side: 1, end: 40, corner: 24)
        let hl = d.recessLength / 2, hw = d.recessHeight / 2, rc = d.recessCorner
        func ring(_ s: Double, _ depth: Double, _ tilt: Double, _ v: Double, grain: Bool) -> [UInt32] {
            portRing(into: &m, o: o, centerX: 0, centerB: d.recessCentreB, hl: hl, hw: hw, corner: rc,
                     inset: s, depth: depth, tilt: tilt, v: v, grain: grain)
        }
        let rings = chamferProfile(chamfer: d.chamfer, round: d.chamferRound).map {
            ring($0.inset, $0.depth, $0.tilt, 0, grain: true)
        }
        stitchAnnulus(outer: outer, inner: rings[0], into: &m)
        // Wall from the chamfer's foot down to the recess floor. The wall and the floor
        // share one image: the wall in v 0...0.25, the floor in v 0.5...1 (u across the
        // length, v from the front edge at 0.5 to the back edge at 1).
        let foot = d.chamfer, steps = 3
        func floorUV(_ p: Nano7Vec) -> (Double, Double) {
            // Clamped short of 1: the sampler wraps at exactly 1.
            (0.5 + p.x / (2 * hl), min(0.995, 0.5 + 0.5 * (0.5 - (p.z + d.recessCentreB) / (2 * hw))))
        }
        var wall: [[UInt32]] = []
        for k in 0...steps {
            let t = Double(k) / Double(steps)
            wall.append(ring(d.chamfer, foot + (d.recessDepth - foot) * t, .pi / 2, 0.25 * t, grain: false))
        }
        m.stitch(rings + wall.dropFirst(), closed: true)
        let floor = wall.last!.map { idx -> UInt32 in
            let p = m.position(Int(idx))
            return m.add(p, down, uv: floorUV(p), tangent: Nano7Vec(1, 0, 0))
        }
        m.fan(centre: m.add(Nano7Vec(0, -S.height / 2 + d.recessDepth, -d.recessCentreB), down,
                            uv: floorUV(Nano7Vec(0, 0, -d.recessCentreB)), tangent: Nano7Vec(1, 0, 0)), ring: floor)
    }

    /// The bottom face round the headphone jack rebuilt as its bore: the body's 45°
    /// chamfer from the Ø4.2 ring, the white plastic insert's shallow ring down to the
    /// Ø3.6 bore, the bore's outer wall, the sleeve's shelf (a flat step in to the
    /// sleeve's radius) and the bore going `jack.depth` in. The entire mouth
    /// fits inside the flat end of the half-round, clear of the edge break.
    static func carveJack(region r: PortRegion, rows: [[UInt32]], outline: Nano7RoundRect, into m: inout Nano7Mesh) {
        let j = S.jack
        let down = Nano7Vec(0, -1, 0)
        let outer = regionOuter(r, rows: rows, into: &m)
        let rr0 = j.ring / 2
        let chamfer = (j.ring - j.bore) / 2
        let shelfWidth = j.bore / 2 - j.sleeveOuter
        let segments = 160
        func angle(_ k: Int) -> Double { 2 * Double.pi * Double(k) / Double(segments) }
        /// A point of the port: `s` in from the Ø4.2 ring, `depth` below the end face.
        func point(_ s: Double, _ a: Double, _ depth: Double) -> Nano7Vec {
            let rad = rr0 - s
            let x = j.centreX + rad * cos(a), z = -rad * sin(a)
            return Nano7Vec(x, -S.height / 2 + depth, z)
        }
        func add(_ p: Nano7Vec, _ n: Nano7Vec, _ v: Double, grain: Bool, _ k: Int) -> UInt32 {
            let uv = grain ? bottomUV(x: p.x, z: p.z) : (Double(k) / Double(segments), v)
            return m.add(p, n, uv: uv, tangent: Nano7Vec(1, 0, 0))
        }
        /// A ring of the port with its own tilt (0 on the face, 90° a wall).
        func ring(_ s: Double, _ depth: Double, _ tilt: Double, _ v: Double, grain: Bool) -> [UInt32] {
            (0..<segments).map { k in
                let a = angle(k)
                let n = down * cos(tilt) - Nano7Vec(cos(a), 0, -sin(a)) * sin(tilt)
                return add(point(s, a, depth), n, v, grain: grain, k)
            }
        }
        // The mouth: the body's own chamfer (a small round-over at the face, then 45°,
        // the polished bevel with the end face's grain) and the white plastic insert
        // (a small fillet out of the chamfer's foot, then a flat ring to the bore).
        let metal = j.metalInset, foot = j.metalDepth, quarter = Double.pi / 4
        var profile: [(s: Double, depth: Double, tilt: Double, v: Double, grain: Bool)] = []
        for k in 0...12 {
            let a = quarter * Double(k) / 12
            profile.append((j.chamferRound * sin(a), j.chamferRound * (1 - cos(a)), a, 0, true))
        }
        profile.append((metal, foot, quarter, 0, true))
        for k in 1...6 {
            let a = quarter * (1 - Double(k) / 6)
            profile.append((metal + j.ringFillet * (sin(quarter) - sin(a)),
                            foot + j.ringFillet * (cos(a) - cos(quarter)), a, 0, false))
        }
        profile.append((chamfer, j.ringDepth, 0, 0, false))
        let rings = profile.map { ring($0.s, $0.depth, $0.tilt, $0.v, grain: $0.grain) }
        stitchAnnulus(outer: outer, inner: rings[0], into: &m)
        // Outer wall of the bore down to the sleeve's shelf.
        var outerWall: [[UInt32]] = []
        let wsteps = 2
        for k in 0...wsteps {
            let t = Double(k) / Double(wsteps)
            outerWall.append(ring(chamfer, j.ringDepth + (j.shelfDepth - j.ringDepth) * t, .pi / 2,
                                 0.05 + 0.15 * t, grain: false))
        }
        // The sleeve's shelf: a flat step in to the sleeve's radius, facing out.
        let shelfIn = ring(chamfer, j.shelfDepth, 0, 0.25, grain: false)
        let shelfOut = ring(chamfer + shelfWidth, j.shelfDepth, 0, 0.45, grain: false)
        // The inner bore: wall down to the floor.
        let ist = 4
        var inner: [[UInt32]] = []
        for k in 0...ist {
            let t = Double(k) / Double(ist)
            inner.append(ring(chamfer + shelfWidth, j.shelfDepth + (j.depth - j.shelfDepth) * t, .pi / 2,
                              0.55 + 0.4 * t, grain: false))
        }
        // The plastic ring and the wall meet at a sharp edge: each has its own ring of
        // vertices there (a face normal on one side, a wall normal on the other).
        m.stitch(rings, closed: true)
        m.stitch(outerWall, closed: true)
        m.stitch([shelfIn, shelfOut], closed: true)
        m.stitch(inner, closed: true)
        // v just inside the image's last row: the sampler wraps at exactly 1.
        let floor = inner.last!.map { idx -> UInt32 in
            m.add(m.position(Int(idx)), down, uv: (0.5, 0.985), tangent: Nano7Vec(1, 0, 0))
        }
        m.fan(centre: m.add(Nano7Vec(j.centreX, -S.height / 2 + j.depth, 0), down, uv: (0.5, 0.985),
                            tangent: Nano7Vec(1, 0, 0)), ring: floor)
    }

    // MARK: Glass and display

    /// The front glass: a 36.3 square slab with the 4.3 mm corners and eased edges,
    /// its top `glassTop` (a hair over the aluminium face). Black all over, so the
    /// display area is the glass itself plus the unlit display quad above it.
    /// Texture coordinates: 0...1 over the glass, y down.
    public static func glass(steps: Int = 6) -> Nano7Mesh {
        let outline = Nano7RoundRect(side: 6, end: 6, corner: 14)
        let hx = S.glassWidth / 2, hy = S.glassHeight / 2, rc = S.glassCorner
        let top = S.glassTop, ease = S.glassEdge, wall = S.glassWall
        var m = Nano7Mesh()
        func uv(_ x: Double, _ y: Double) -> (Double, Double) { (x / S.glassWidth + 0.5, 0.5 - y / S.glassHeight) }
        var rows: [[UInt32]] = []
        for k in 0...steps + 1 {
            let a = k <= steps ? Double(k) / Double(steps) * .pi / 2 : .pi / 2
            let inset = ease * (1 - sin(a))
            let z = k <= steps ? top - ease * (1 - cos(a)) : top - wall
            var row: [UInt32] = []
            for i in 0..<outline.count {
                let p = outline.point(i, hx: hx - inset, hy: hy - inset, r: rc - inset)
                let n = Nano7Vec(cos(p.theta) * sin(a), sin(p.theta) * sin(a), cos(a))
                row.append(m.add(Nano7Vec(p.x, p.y, z), n, uv: uv(p.x, p.y), tangent: Nano7Vec(1, 0, 0)))
            }
            rows.append(row)
        }
        m.stitch(rows, closed: true)
        // The flat top: a fan from the top edge ring (the ring's normals are +z).
        m.fan(centre: m.add(Nano7Vec(0, 0, top), Nano7Vec(0, 0, 1), uv: uv(0, 0), tangent: Nano7Vec(1, 0, 0)), ring: rows[0])
        return m
    }

    /// The thin dark seam where the glass meets the aluminium face: a ring on the face
    /// just outside the glass outline (the glass's eased edge stands over its inner
    /// part).
    public static func glassGasket(width: Double = 0.12) -> Nano7Mesh {
        let outline = Nano7RoundRect(side: 6, end: 6, corner: 14)
        let hx = S.glassWidth / 2, hy = S.glassHeight / 2, rc = S.glassCorner
        let z = S.depth / 2 + 0.002
        var m = Nano7Mesh()
        let rows = [0.0, width].map { d in
            (0..<outline.count).map { i -> UInt32 in
                let p = outline.point(i, hx: hx + d, hy: hy + d, r: rc + d)
                return m.add(Nano7Vec(p.x, p.y, z), Nano7Vec(0, 0, 1), uv: (0, 0), tangent: Nano7Vec(1, 0, 0))
            }
        }
        m.stitch(rows, closed: true)
        return m
    }

    /// The display: a flat 27.7 square, centred, just above the glass top. Its texture
    /// coordinates span it once (u right, v down as Core counts v).
    public static func display() -> Nano7Mesh {
        Nano7BodyMeshes.flatRoundRect(cx: 0, cy: 0, hx: S.displayWidth / 2, hy: S.displayHeight / 2, r: 0,
                                      z: Nano6BodyCamera.displayZ)
    }

    // MARK: The clip

    /// A thin rounded-rectangle plate across the body: its outer face at `zOuter`
    /// (facing -z) with the rim eased by `ease`, its inner face at `zInner` (flat).
    static func slab(hx: Double, hy: Double, corner: Double, zOuter: Double, zInner: Double, ease: Double,
                     side: Int, end: Int, cornerSteps: Int, steps: Int = 5,
                     faceUV: ((Double, Double) -> (Double, Double))? = nil) -> Nano7Mesh {
        let o = Nano7RoundRect(side: side, end: end, corner: cornerSteps)
        var m = Nano7Mesh()
        // Millimetre for millimetre with the shell's grain tile (the grain map repeats).
        func uv(_ x: Double, _ y: Double) -> (Double, Double) { (x / grainTile, y / grainTile) }
        var rows: [[UInt32]] = []
        func row(inset: Double, z: Double, radial: Double, back: Double, face: Bool = false) {
            var r: [UInt32] = []
            for i in 0..<o.count {
                let p = o.point(i, hx: hx - inset, hy: hy - inset, r: max(0.01, corner - inset))
                let n = Nano7Vec(cos(p.theta) * radial, sin(p.theta) * radial, back)
                let t = face ? (faceUV?(p.x, p.y) ?? uv(p.x, p.y)) : uv(p.x, p.y)
                r.append(m.add(Nano7Vec(p.x, p.y, z), n, uv: t, tangent: Nano7Vec(1, 0, 0)))
            }
            rows.append(r)
        }
        row(inset: ease, z: zOuter, radial: 0, back: -1, face: true)
        for k in 1...steps {
            let a = Double(k) / Double(steps) * .pi / 2
            row(inset: ease * (1 - sin(a)), z: zOuter + ease * (1 - cos(a)), radial: sin(a), back: -cos(a))
        }
        row(inset: 0, z: zInner, radial: 1, back: 0)
        m.stitch(rows, closed: true)
        m.fan(centre: m.add(Nano7Vec(0, 0, zOuter), Nano7Vec(0, 0, -1), uv: faceUV?(0, 0) ?? uv(0, 0), tangent: Nano7Vec(1, 0, 0)), ring: rows[0])
        // The inner face: its own vertices at the wall's end (same positions, so the
        // mesh closes there), facing +z.
        let inner = (0..<o.count).map { i -> UInt32 in
            let p = o.point(i, hx: hx, hy: hy, r: corner)
            return m.add(Nano7Vec(p.x, p.y, zInner), Nano7Vec(0, 0, 1), uv: uv(p.x, p.y), tangent: Nano7Vec(1, 0, 0))
        }
        m.fan(centre: m.add(Nano7Vec(0, 0, zInner), Nano7Vec(0, 0, 1), uv: uv(0, 0), tangent: Nano7Vec(1, 0, 0)), ring: inner)
        return m
    }

    /// The built-in clip's plate: 35.5 square, 4× R6.1, 0.85 thick, its back at
    /// `clipOuterZ`.
    public static func clipPlate() -> Nano7Mesh {
        slab(hx: S.clipWidth / 2, hy: S.clipHeight / 2, corner: S.clipCorner, zOuter: S.clipOuterZ,
             zInner: S.clipInnerZ, ease: 0.28, side: 6, end: 12, cornerSteps: 12,
             faceUV: { x, y in (0.5 + x / S.clipWidth, 0.5 - y / S.clipHeight) })
    }

    /// The clip's hinge foot, in local coordinates. The scene places it at pivotX.
    public static func clipBracket() -> Nano7Mesh {
        let b = S.bracket
        // Extrude the rounded, tapered end profile along the hinge axis.
        let half = S.clipGap / 2
        let h = b.width / 2
        let profile = [(-h, -half), (h, -half), (h, -half + 0.3),
                       (h - 1.45, half), (-h + 1.45, half), (-h, -half + 0.3)]
        return clipExtrusion(profile, length: b.length, radius: b.edge)
    }

    /// A narrower return lip bears on the opposite edge of the case.
    public static func clipLip() -> Nano7Mesh {
        let h = S.bracket.lipWidth / 2, z = S.clipGap / 2
        return clipExtrusion([(-h, -z), (h, -z), (h, z), (-h, z)], length: S.bracket.length, radius: 0.18)
    }

    /// Rounded convex section in x/z. Duplicate the cap vertices for a crisp cut end.
    private static func clipExtrusion(_ profile: [(Double, Double)], length: Double, radius: Double) -> Nano7Mesh {
        let mid = S.clipInnerZ + S.clipGap / 2
        var outline: [(Double, Double, Nano7Vec)] = []
        for i in profile.indices {
            let (x, z) = profile[i]
            let prev = profile[(i + profile.count - 1) % profile.count]
            let next = profile[(i + 1) % profile.count]
            let a = Nano7Vec(z - prev.1, 0, prev.0 - x).normalized
            let b = Nano7Vec(next.1 - z, 0, x - next.0).normalized
            let inset = (a + b) * (radius / (1 + a.dot(b)))
            let angle = atan2(a.z, a.x)
            let sweep = acos(min(1, max(-1, a.dot(b))))
            for k in 0...12 {
                let t = angle + sweep * Double(k) / 12
                let n = Nano7Vec(cos(t), 0, sin(t))
                outline.append((x - inset.x + radius * n.x, mid + z - inset.z + radius * n.z, n))
            }
        }
        var mesh = Nano7Mesh()
        var walls: [[UInt32]] = []
        for sign in [-1.0, 1.0] {
            let y = sign * length / 2
            let normal = Nano7Vec(0, sign, 0)
            let tangent = Nano7Vec(1, 0, 0)
            var cap = [UInt32](), row = [UInt32]()
            for (x, z, n) in outline {
                let p = Nano7Vec(x, y, z)
                cap.append(mesh.add(p, normal, uv: (x, z), tangent: tangent))
                row.append(mesh.add(p, n, uv: (y, z), tangent: Nano7Vec(0, 1, 0)))
            }
            mesh.fan(centre: mesh.add(Nano7Vec(0, y, mid), normal, uv: (0, mid), tangent: tangent), ring: cap)
            walls.append(row)
        }
        mesh.stitch(walls, closed: true)
        return mesh
    }

    // MARK: Keys

    /// The signed distance from (a, b) to a rounded rectangle of half sizes hl, hw and
    /// corner radius r (negative inside).
    static func roundRectDistance(_ a: Double, _ b: Double, hl: Double, hw: Double, r: Double) -> Double {
        let qx = abs(a) - (hl - r), qy = abs(b) - (hw - r)
        return hypot(max(qx, 0), max(qy, 0)) + min(max(qx, qy), 0) - r
    }

    /// A capsule-shaped key standing `rise` out of a face, its edge rounded by
    /// `bevel`, its wall going `sink` into the body (the nano 7 builder
    /// `Nano7BodyMeshes.capsuleKey` on a Nano6KeyFace). A round key is the case
    /// `hl == hw`; `corner` below hw makes it a rounded rectangle instead (the dock
    /// tongue). Texture coordinates: a, b over the key, 0...1.
    public static func capsuleKey(on face: Nano6KeyFace, hl: Double, hw: Double, rise: Double, bevel: Double,
                                  sink: Double = 0.4, along: Int = 64, corner: Double? = nil) -> Nano7Mesh {
        let o = Nano7RoundRect(side: 1, end: along, corner: 24)
        let r0 = min(hw, corner ?? hw)
        var m = Nano7Mesh()
        func height(_ a: Double, _ b: Double) -> Double {
            let sd = r0 < hw ? roundRectDistance(a, b, hl: hl, hw: hw, r: r0)
                : Nano7BodyMeshes.capsuleDistance(a, b, hl: hl, hw: hw)
            if sd <= -bevel { return rise }
            let t = min(bevel, sd + bevel)
            return rise - bevel + max(0, bevel * bevel - t * t).squareRoot()
        }
        func point(_ a: Double, _ b: Double) -> Nano7Vec { face.map(a, b, height(a, b)) }
        func normal(_ a: Double, _ b: Double) -> Nano7Vec {
            let e = 1e-4
            let da = point(a + e, b) - point(a - e, b), db = point(a, b + e) - point(a, b - e)
            var n = da.cross(db).normalized
            if n.dot(face.map(a, b, 1) - face.map(a, b, 0)) < 0 { n = n * -1 }
            return n
        }
        func uv(_ a: Double, _ b: Double) -> (Double, Double) { (0.5 + a / (2 * hl), 0.5 + b / (2 * hw)) }
        // Inwards only: a small key (the dock tongue) has its bevel steps overtake the
        // proportional ones.
        var insets: [Double] = []
        for d in [hw, hw * 0.92, hw * 0.84, hw * 0.76, hw * 0.68, hw * 0.6, hw * 0.52,
                  hw * 0.44, hw * 0.36, hw * 0.28, bevel * 1.6, bevel * 1.2, bevel * 0.85,
                  bevel * 0.55, bevel * 0.3, bevel * 0.12, 0.0005]
        where d <= hw && (insets.last.map { d < $0 - 1e-9 } ?? true) {
            insets.append(d)
        }
        var rows: [[UInt32]] = []
        for d in insets {
            var row: [UInt32] = []
            for i in 0..<o.count {
                let p = o.point(i, hx: max(0, hl - d), hy: max(0, hw - d), r: max(0, r0 - d))
                let tan = face.map(p.x + 1e-3, p.y, 0) - face.map(p.x, p.y, 0)
                row.append(m.add(point(p.x, p.y), normal(p.x, p.y), uv: uv(p.x, p.y), tangent: tan))
            }
            rows.append(row)
        }
        // The wall: from the rounded edge straight down into the body.
        var wall: [UInt32] = []
        var edge: [UInt32] = []
        for i in 0..<o.count {
            let p = o.point(i, hx: hl, hy: hw, r: r0)
            let out = face.map(p.x + cos(p.theta) * 1e-3, p.y + sin(p.theta) * 1e-3, 0) - face.map(p.x, p.y, 0)
            wall.append(m.add(face.map(p.x, p.y, -sink), out, uv: uv(p.x, p.y), tangent: out))
            edge.append(m.add(m.position(Int(rows[rows.count - 1][i])), out, uv: uv(p.x, p.y), tangent: out))
        }
        rows.append(edge)
        rows.append(wall)
        m.stitch(rows, closed: true)
        return m
    }

    /// A thin capsule ring just above `face` (the dark gap round a key, a port's bezel).
    public static func capsuleRing(on face: Nano6KeyFace, hl: Double, hw: Double, width: Double,
                                   lift: Double = 0.004) -> Nano7Mesh {
        let o = Nano7RoundRect(side: 1, end: 48, corner: 24)
        var m = Nano7Mesh()
        var rows: [[UInt32]] = []
        for (shl, shw) in [(max(0, hl - width), max(0, hw - width)), (hl, hw)] {
            rows.append((0..<o.count).map { i in
                let p = o.point(i, hx: shl, hy: shw, r: shw)
                let tan = face.map(p.x + 1e-3, p.y, 0) - face.map(p.x, p.y, 0)
                return m.add(face.map(p.x, p.y, lift), face.normal, uv: (0.5 + p.x / (2 * hl), 0.5 + p.y / (2 * hw)),
                             tangent: tan)
            })
        }
        m.stitch(rows, closed: true)
        return m
    }

    /// A filled capsule just above `face` (a port's opening); `corner` below hw makes
    /// it a rounded rectangle.
    public static func capsuleFill(on face: Nano6KeyFace, hl: Double, hw: Double, lift: Double,
                                   corner: Double? = nil) -> Nano7Mesh {
        let o = Nano7RoundRect(side: 1, end: 48, corner: 24)
        let r0 = min(hw, corner ?? hw)
        var m = Nano7Mesh()
        let n = face.normal
        func v(_ a: Double, _ b: Double) -> UInt32 {
            m.add(face.map(a, b, lift), n, uv: (0.5 + a / (2 * hl), 0.5 + b / (2 * hw)), tangent: Nano7Vec(1, 0, 0))
        }
        let ring = (0..<o.count).map { i -> UInt32 in
            let p = o.point(i, hx: hl, hy: hw, r: r0)
            return v(p.x, p.y)
        }
        m.fan(centre: v(0, 0), ring: ring)
        return m
    }

    /// The two round volume buttons on the top end, Ø3.9, 0.5 proud.
    public static func volumeKey(centreX: Double) -> Nano7Mesh {
        let k = S.volumeKeys
        return capsuleKey(on: Nano6KeyFace(side: .top, centreX: centreX), hl: k.diameter / 2, hw: k.diameter / 2,
                          rise: k.rise, bevel: k.bevel, sink: k.sink, along: 48)
    }

    public static func volumeKeyRing(centreX: Double) -> Nano7Mesh {
        let k = S.volumeKeys, r = k.diameter / 2 + k.gap
        return capsuleRing(on: Nano6KeyFace(side: .top, centreX: centreX), hl: r, hw: r, width: k.gap + 0.03)
    }

    /// The Sleep/Wake key on the top end, 9.1 × 3.9, 0.5 proud.
    public static func sleepKey() -> Nano7Mesh {
        let k = S.sleepKey
        return capsuleKey(on: Nano6KeyFace(side: .top, centreX: k.centreX), hl: k.length / 2, hw: k.height / 2,
                          rise: k.rise, bevel: k.bevel, sink: k.sink, along: 64)
    }

    public static func sleepKeyRing() -> Nano7Mesh {
        let k = S.sleepKey
        return capsuleRing(on: Nano6KeyFace(side: .top, centreX: k.centreX), hl: k.length / 2 + k.gap,
                           hw: k.height / 2 + k.gap, width: k.gap + 0.03)
    }

    // MARK: The bottom end's ports

    static func bottomFace(centreX: Double = 0, centreB: Double = 0, offset: Double = 0) -> Nano6KeyFace {
        Nano6KeyFace(side: .bottom, centreX: centreX, centreB: centreB, offset: offset)
    }

    /// The connector's socket: the near-black capsule on the recess floor that the
    /// tongue sits in.
    public static func dockSlot() -> Nano7Mesh {
        let d = S.dock
        return capsuleFill(on: bottomFace(centreB: d.recessCentreB, offset: d.recessDepth), hl: d.openingLength / 2,
                           hw: d.openingHeight / 2, lift: 0.006, corner: d.openingCorner)
    }

    /// The 30-pin tongue: a low rounded bar standing `tongueRise` above the recess floor.
    public static func dockTongue() -> Nano7Mesh {
        let d = S.dock
        return capsuleKey(on: bottomFace(centreB: d.recessCentreB, offset: d.recessDepth), hl: d.tongueLength / 2,
                          hw: d.tongueHeight / 2, rise: d.tongueRise, bevel: 0.05, sink: 0.01, along: 64,
                          corner: d.tongueCorner)
    }

    /// The tongue's 30 contacts: small raised ticks on its face, darker than the tongue.
    public static func dockContacts() -> Nano7Mesh {
        let d = S.dock, face = bottomFace(centreB: d.recessCentreB, offset: d.recessDepth)
        var m = Nano7Mesh()
        let half = Double(d.contacts - 1) / 2
        let lift = d.tongueRise + 0.02
        for k in 0..<d.contacts {
            let a0 = (Double(k) - half) * d.contactPitch - d.contactWidth / 2
            let a1 = a0 + d.contactWidth
            let b0 = -d.contactLength / 2, b1 = d.contactLength / 2
            let corners = [face.map(a0, b0, lift), face.map(a1, b0, lift),
                           face.map(a1, b1, lift), face.map(a0, b1, lift)]
            let idx = corners.map { m.add($0, face.normal, uv: (0.5, 0.5), tangent: Nano7Vec(1, 0, 0)) }
            m.quad(idx[0], idx[1], idx[2], idx[3])
        }
        return m
    }
}
