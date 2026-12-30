import Foundation

// The nano 7 body as triangle meshes, built from its measured shape
// (docs/NANO7-PHONE-SKIN.md, "階段 D"): a slab whose long sides are full half-rounds,
// whose top and bottom ends are flat with small round-overs, with the glass set into
// the front, a concave Home key, one capsule key on the left side (volume up,
// play/pause scoop, volume down), the Sleep/Wake key on the top, the headphone jack
// and the Lightning port on the bottom, and the antenna window on the back wrapping
// onto the bottom. Pure geometry: positions and normals in body millimetres
// (`Nano7BodySpec` frame: x right, y up, z out of the glass, origin at the centre).
// RealityKit turns the meshes into geometry on the iPhone (Nano7BodyRealityMesh.swift).

/// A small 3D vector for the mesh builder.
public struct Nano7Vec: Equatable, Sendable {
    public var x, y, z: Double
    public init(_ x: Double, _ y: Double, _ z: Double) { self.x = x; self.y = y; self.z = z }
    static func + (a: Self, b: Self) -> Self { Self(a.x + b.x, a.y + b.y, a.z + b.z) }
    static func - (a: Self, b: Self) -> Self { Self(a.x - b.x, a.y - b.y, a.z - b.z) }
    static func * (a: Self, s: Double) -> Self { Self(a.x * s, a.y * s, a.z * s) }
    public func dot(_ b: Self) -> Double { x * b.x + y * b.y + z * b.z }
    public func cross(_ b: Self) -> Self { Self(y * b.z - z * b.y, z * b.x - x * b.z, x * b.y - y * b.x) }
    public var length: Double { (x * x + y * y + z * z).squareRoot() }
    public var normalized: Self { let l = length; return l > 1e-12 ? self * (1 / l) : self }
}

/// A triangle mesh: per-vertex position, normal, texture coordinate and tangent
/// (xyz plus handedness), and triangles wound counter-clockwise seen from outside.
public struct Nano7Mesh: Sendable {
    public private(set) var positions: [Float] = []
    public private(set) var normals: [Float] = []
    public private(set) var uvs: [Float] = []
    public private(set) var tangents: [Float] = []
    public private(set) var indices: [UInt32] = []

    public init() {}

    public var vertexCount: Int { positions.count / 3 }
    public var triangleCount: Int { indices.count / 3 }

    public func position(_ i: Int) -> Nano7Vec {
        Nano7Vec(Double(positions[3 * i]), Double(positions[3 * i + 1]), Double(positions[3 * i + 2]))
    }

    public func normal(_ i: Int) -> Nano7Vec {
        Nano7Vec(Double(normals[3 * i]), Double(normals[3 * i + 1]), Double(normals[3 * i + 2]))
    }

    @discardableResult
    mutating func add(_ p: Nano7Vec, _ n: Nano7Vec, uv: (Double, Double), tangent t: Nano7Vec) -> UInt32 {
        let n = n.normalized
        // Tangent: made perpendicular to the normal (Gram-Schmidt).
        var tt = (t - n * t.dot(n)).normalized
        if tt.length < 0.5 { tt = (abs(n.x) < 0.9 ? Nano7Vec(1, 0, 0) : Nano7Vec(0, 1, 0)).cross(n).normalized }
        positions += [Float(p.x), Float(p.y), Float(p.z)]
        normals += [Float(n.x), Float(n.y), Float(n.z)]
        uvs += [Float(uv.0), Float(uv.1)]
        tangents += [Float(tt.x), Float(tt.y), Float(tt.z), 1]
        return UInt32(vertexCount - 1)
    }

    /// A triangle, turned so its face agrees with its vertices' normals.
    mutating func triangle(_ a: UInt32, _ b: UInt32, _ c: UInt32) {
        let pa = position(Int(a)), pb = position(Int(b)), pc = position(Int(c))
        let face = (pb - pa).cross(pc - pa)
        guard face.length > 1e-12 else { return }
        let n = normal(Int(a)) + normal(Int(b)) + normal(Int(c))
        indices += face.dot(n) >= 0 ? [a, b, c] : [a, c, b]
    }

    /// Two triangles for a quad a-b-c-d (in order around it).
    mutating func quad(_ a: UInt32, _ b: UInt32, _ c: UInt32, _ d: UInt32) {
        triangle(a, b, c)
        triangle(a, c, d)
    }

    /// Joins rows of vertices made with `add` into quads. `rows[i][j]`; `closed` joins
    /// the last column to the first.
    mutating func stitch(_ rows: [[UInt32]], closed: Bool) {
        for i in 0..<(rows.count - 1) {
            let a = rows[i], b = rows[i + 1]
            let n = min(a.count, b.count)
            let last = closed ? n : n - 1
            for j in 0..<last {
                let k = (j + 1) % n
                quad(a[j], a[k], b[k], b[j])
            }
        }
    }

    /// A fan from a centre vertex to a closed ring.
    mutating func fan(centre: UInt32, ring: [UInt32]) {
        for j in 0..<ring.count { triangle(centre, ring[j], ring[(j + 1) % ring.count]) }
    }

    /// A flat face at height z (facing +z, or -z when `normal` is -1) from a closed edge
    /// ring (vertices already in the mesh) in to a round hole about the Home key's
    /// centre, then the hole's wall `depth` down, and with `closeBottom` its floor.
    /// The edge ring and the hole's circle are zipped by angle about the hole's centre
    /// (the edge must be convex around it), so the edge keeps its own vertices.
    mutating func faceWithHole(edge: [UInt32], z: Double, normal: Double, hole: Double, depth: Double,
                               closeBottom: Bool, uv: (Double, Double) -> (Double, Double), segments: Int = 96) {
        let c = Nano7BodySpec.homeCentre
        let up = Nano7Vec(0, 0, normal), t = Nano7Vec(1, 0, 0)
        func angle(_ p: Nano7Vec) -> Double { atan2(p.y - c.y, p.x - c.x) }
        // The edge, again with flat normals, from its point of smallest angle.
        var outer = edge.map { idx -> (Double, UInt32) in
            let p = position(Int(idx))
            return (angle(p), add(p, up, uv: uv(p.x, p.y), tangent: t))
        }
        let start = outer.indices.min { outer[$0].0 < outer[$1].0 }!
        outer = Array(outer[start...] + outer[..<start])
        if outer.count > 2, outer[1].0 < outer[0].0 { outer = [outer[0]] + outer[1...].reversed() }
        var inner: [(Double, UInt32)] = [], wallTop: [UInt32] = [], wallBottom: [UInt32] = []
        for k in 0..<segments {
            let a = -Double.pi + 2 * Double.pi * Double(k) / Double(segments)
            let q = Nano7Vec(c.x + hole * cos(a), c.y + hole * sin(a), z)
            inner.append((a, add(q, up, uv: uv(q.x, q.y), tangent: t)))
            let inward = Nano7Vec(-cos(a), -sin(a), 0)
            wallTop.append(add(q, inward, uv: uv(q.x, q.y), tangent: Nano7Vec(0, 0, 1)))
            wallBottom.append(add(Nano7Vec(q.x, q.y, z - normal * depth), inward, uv: uv(q.x, q.y), tangent: Nano7Vec(0, 0, 1)))
        }
        // Zip: walk both rings by angle (unrolled past π for the wrap).
        let n = outer.count, k = inner.count
        func oa(_ i: Int) -> Double { outer[i % n].0 + (i >= n ? 2 * .pi : 0) }
        func ia(_ j: Int) -> Double { inner[j % k].0 + (j >= k ? 2 * .pi : 0) }
        var i = 0, j = 0
        while i < n || j < k {
            if j >= k || (i < n && oa(i + 1) < ia(j + 1)) {
                triangle(outer[i % n].1, outer[(i + 1) % n].1, inner[j % k].1); i += 1
            } else {
                triangle(outer[i % n].1, inner[j % k].1, inner[(j + 1) % k].1); j += 1
            }
        }
        stitch([wallTop, wallBottom], closed: true)
        if closeBottom {
            let floor = wallBottom.map { idx -> UInt32 in
                let p = position(Int(idx))
                return add(p, up, uv: uv(p.x, p.y), tangent: t)
            }
            let zc = z - normal * depth
            fan(centre: add(Nano7Vec(c.x, c.y, zc), up, uv: uv(c.x, c.y), tangent: t), ring: floor)
        }
    }

    /// Joins two closed rings round a common centre (`outer` round `inner`) by angle: each
    /// given with its vertices' angles about the centre. Both must be star-shaped from it.
    mutating func zip(outer o: [(Double, UInt32)], inner i: [(Double, UInt32)]) {
        let outer = o.sorted { $0.0 < $1.0 }, inner = i.sorted { $0.0 < $1.0 }
        let n = outer.count, k = inner.count
        func oa(_ a: Int) -> Double { outer[a % n].0 + Double(a / n) * 2 * .pi }
        func ia(_ b: Int) -> Double { inner[b % k].0 + Double(b / k) * 2 * .pi }
        // Start the inner ring at the first vertex past the outer ring's first.
        var j0 = 0
        while j0 < k, inner[j0].0 < outer[0].0 { j0 += 1 }
        var a = 0, b = j0
        while a < n || b < j0 + k {
            if b >= j0 + k || (a < n && oa(a + 1) < ia(b + 1)) {
                triangle(outer[a % n].1, outer[(a + 1) % n].1, inner[b % k].1); a += 1
            } else {
                triangle(outer[a % n].1, inner[b % k].1, inner[(b + 1) % k].1); b += 1
            }
        }
    }

    mutating func append(_ m: Nano7Mesh) {
        let base = UInt32(vertexCount)
        positions += m.positions
        normals += m.normals
        uvs += m.uvs
        tangents += m.tangents
        indices += m.indices.map { $0 + base }
    }
}

// MARK: - Outline of a rounded rectangle

/// A rounded rectangle's outline sampled the same way at any size, so rings of
/// different sizes join into quads. A capsule is the case `radius == halfHeight`.
public struct Nano7RoundRect: Sendable {
    /// Samples: (segment 0...7, t 0..<1). Segments: right side, top-right corner, top,
    /// top-left corner, left side, bottom-left corner, bottom, bottom-right corner.
    let samples: [(Int, Double)]

    public init(side: Int, end: Int, corner: Int) {
        var s: [(Int, Double)] = []
        for seg in 0..<8 {
            let n = seg % 2 == 1 ? corner : (seg % 4 == 0 ? side : end)
            for i in 0..<max(1, n) { s.append((seg, Double(i) / Double(max(1, n)))) }
        }
        samples = s
    }

    public var count: Int { samples.count }

    /// Point `i` of the outline with half sizes `hx`, `hy` and corner radius `r`, and
    /// the outline's outward direction there (angle θ: 0 = +x, 90° = +y).
    public func point(_ i: Int, hx: Double, hy: Double, r: Double) -> (x: Double, y: Double, theta: Double) {
        let (seg, t) = samples[i]
        let cx = max(0, hx - r), cy = max(0, hy - r)
        let half = Double.pi / 2
        switch seg {
        case 0: return (cx + r, -cy + 2 * cy * t, 0)
        case 2: return (cx - 2 * cx * t, cy + r, half)
        case 4: return (-cx - r, cy - 2 * cy * t, 2 * half)
        case 6: return (-cx + 2 * cx * t, -cy - r, 3 * half)
        default:
            let th = Double(seg - 1) / 2 * half + t * half
            // The corner's centre, by segment (not by the sign of cos/sin, which is
            // ambiguous at the corner's first angle).
            let sx: Double = seg == 1 || seg == 7 ? 1 : -1, sy: Double = seg == 1 || seg == 3 ? 1 : -1
            return (sx * cx + r * cos(th), sy * cy + r * sin(th), th)
        }
    }
}

// MARK: - The shell's section

/// The aluminium shell's shape: the plan outline at height z.
public enum Nano7Profile {
    typealias S = Nano7BodySpec

    /// Radius of the long sides' half-round (half the thickness).
    public static var sideRadius: Double { S.depth / 2 }

    /// Half the width at height z (-depth/2...depth/2): the long sides are half-rounds.
    public static func halfWidth(z: Double) -> Double {
        let r = sideRadius, c = min(r, abs(z))
        return S.width / 2 - r + (r * r - c * c).squareRoot()
    }

    /// Half the height at height z: the flat ends, rounded over by `endRound` at the
    /// front and back faces.
    public static func halfHeight(z: Double) -> Double {
        S.height / 2 - endInset(z: z)
    }

    static func endInset(z: Double) -> Double {
        let re = S.endRound, start = sideRadius - re
        let over = min(re, abs(z) - start)
        guard over > 0 else { return 0 }
        return re - (re * re - over * over).squareRoot()
    }

    /// The round-over angle at the ends (0 on the flat end, 90° on the front or back face).
    static func endAngle(z: Double) -> Double {
        let re = S.endRound, start = sideRadius - re
        let over = min(re, abs(z) - start)
        guard over > 0 else { return 0 }
        return asin(min(1, over / re))
    }

    /// The flat part of the front (and back) face, half sizes.
    public static var faceHalfWidth: Double { halfWidth(z: sideRadius) }
    public static var faceHalfHeight: Double { halfHeight(z: sideRadius) }

    /// The flat part of the bottom (and top) end: |z| up to this.
    public static var endFlatHalfDepth: Double { sideRadius - S.endRound }

    /// A point on the shell surface: outline sample `i` of `outline` at profile angle
    /// φ (-90° back ... 0 side ... 90° front), with its outward normal.
    static func surface(_ outline: Nano7RoundRect, _ i: Int, phi: Double) -> (Nano7Vec, Nano7Vec) {
        let r = sideRadius
        let z = r * sin(phi)
        let p = outline.point(i, hx: halfWidth(z: z), hy: halfHeight(z: z), r: S.planCorner)
        let psi = endAngle(z: z)
        let cphi = cos(phi), sphi = sin(phi), cpsi = cos(psi), spsi = sin(psi) * (z < 0 ? -1 : 1)
        let ct = cos(p.theta), st = sin(p.theta)
        // Normal of the loft: (cosθ, sinθ, |cosθ| tanφ + |sinθ| tanψ), scaled by cosφ cosψ
        // (the outline moves out by |cosθ| dhx/dz + |sinθ| dhy/dz).
        var n = Nano7Vec(ct * cphi * cpsi, st * cphi * cpsi, abs(ct) * sphi * cpsi + abs(st) * spsi * cphi)
        if n.length < 1e-9 { n = Nano7Vec(0, 0, z >= 0 ? 1 : -1) }
        return (Nano7Vec(p.x, p.y, z), n.normalized)
    }

    /// Where a point of the bottom end face is (x across, z through the thickness) and
    /// whether it is on the flat part of that face, `margin` inside its edges.
    public static func onBottomFace(x: Double, z: Double, margin: Double = 0) -> Bool {
        abs(z) + margin <= endFlatHalfDepth && abs(x) + margin <= halfWidth(z: z) - S.planCorner
    }
}

// MARK: - The meshes

public enum Nano7BodyMeshes {
    typealias S = Nano7BodySpec
    typealias P = Nano7Profile

    /// Texture repeats every this many millimetres on the aluminium (the blasted grain).
    public static let grainTile = 1.5

    /// Depth of the pocket in the shell's front face under the Home key.
    public static let pocketDepth = 0.6

    /// The aluminium shell: the loft of the plan outline over the side profile, with
    /// flat front and back faces and the Home key's pocket. Closed (every edge shared
    /// by two triangles).
    public static func shell(profileSteps: Int = 72) -> Nano7Mesh {
        // The ends sampled every 0.8 mm across, so the ports' frames (below) have
        // vertices close to the openings.
        let outline = Nano7RoundRect(side: 6, end: 48, corner: 10)
        var m = Nano7Mesh()
        var rows: [[UInt32]] = []
        for j in 0...profileSteps {
            let phi = -Double.pi / 2 + Double.pi * Double(j) / Double(profileSteps)
            var row: [UInt32] = []
            for i in 0..<outline.count {
                let (p, n) = P.surface(outline, i, phi: phi)
                let th = outline.point(i, hx: 1, hy: 1, r: 0.5).theta
                let tangent = Nano7Vec(-sin(th), cos(th), 0)
                let u = perimeterLength(outline, upTo: i) / grainTile
                row.append(m.add(p, n, uv: (u, phi * P.sideRadius / grainTile), tangent: tangent))
            }
            rows.append(row)
        }
        // The bottom end's flat part around each port is left out here and built again
        // with the port's opening in it (`carve`).
        let regions = [S.jackPort, S.lightningPort].map { portRegion($0, rows: rows, outline: outline, mesh: m) }
        for j in 0..<(rows.count - 1) {
            for i in 0..<outline.count {
                if regions.contains(where: { $0.cols.contains(i) && $0.cols.contains(i + 1) && $0.rows.contains(j) && $0.rows.contains(j + 1) }) {
                    continue
                }
                let k = (i + 1) % outline.count
                m.quad(rows[j][i], rows[j][k], rows[j + 1][k], rows[j + 1][i])
            }
        }
        for (port, r) in zip([S.jackPort, S.lightningPort], regions) {
            carve(port, region: r, rows: rows, outline: outline, into: &m)
        }
        // Flat faces (separate vertices, flat normals): the back a fan; the front with
        // the pocket the Home key sits in (it goes down below the glass with the key).
        let ring = rows[0].map { idx -> UInt32 in
            let p = m.position(Int(idx))
            return m.add(p, Nano7Vec(0, 0, -1), uv: backUV(p.x, p.y), tangent: Nano7Vec(1, 0, 0))
        }
        m.fan(centre: m.add(Nano7Vec(0, 0, -P.sideRadius), Nano7Vec(0, 0, -1), uv: backUV(0, 0), tangent: Nano7Vec(1, 0, 0)),
              ring: ring)
        m.faceWithHole(edge: rows[profileSteps], z: P.sideRadius, normal: 1, hole: S.homeDiameter / 2,
                       depth: pocketDepth, closeBottom: true, uv: { ($0 / grainTile, $1 / grainTile) })
        return m
    }

    /// The back face's texture coordinates: once over the face, 0...1, v down from the
    /// top (its own material: the studio's top-to-bottom light, docs 階段 F).
    public static func backUV(_ x: Double, _ y: Double) -> (Double, Double) {
        (0.5 - x / S.width, 0.5 - y / S.height)
    }

    /// Columns and rows of the shell's loft replaced by a port's frame: a patch of the
    /// bottom end's flat part (all its rows inside |z| <= endFlatHalfDepth), with
    /// at least `margin` all round the port's outline.
    struct PortRegion { var cols: ClosedRange<Int>; var rows: ClosedRange<Int> }

    static func portRegion(_ p: S.Port, rows: [[UInt32]], outline: Nano7RoundRect, mesh m: Nano7Mesh,
                           margin: Double = 0.25) -> PortRegion {
        let first = outline.samples.firstIndex { $0.0 == 6 }!, last = outline.samples.firstIndex { $0.0 == 7 }!
        func z(_ j: Int) -> Double { m.position(Int(rows[j][first])).z }
        // Rows: bottom end faces -y; the loft runs back (-z) to front (+z).
        let ja = (0..<rows.count).last { z($0) <= -(p.hw + margin) }!
        let jb = (0..<rows.count).first { z($0) >= p.hw + margin }!
        precondition(abs(z(ja)) <= P.endFlatHalfDepth && abs(z(jb)) <= P.endFlatHalfDepth)
        func xs(_ i: Int) -> [Double] { (ja...jb).map { m.position(Int(rows[$0][i])).x } }
        let left = p.centreX - p.hl - margin, right = p.centreX + p.hl + margin
        let ia = (first...last).last { xs($0).max()! <= left } ?? first
        let ib = (first...last).first { xs($0).min()! >= right } ?? last
        return PortRegion(cols: ia...ib, rows: ja...jb)
    }

    /// The bottom end's flat part rebuilt round a port, then the port: the region's edge
    /// (the loft's own vertices) zipped to the port's outline, the chamfer, the cavity
    /// walls and floor. Closed together with the loft.
    static func carve(_ p: S.Port, region r: PortRegion, rows: [[UInt32]], outline: Nano7RoundRect, into m: inout Nano7Mesh) {
        let down = Nano7Vec(0, -1, 0)
        let surface = KeySurface.bottom(centreX: p.centreX)
        // The region's edge, once round (corners once).
        var edge: [UInt32] = []
        for i in r.cols { edge.append(rows[r.rows.lowerBound][i]) }
        for j in r.rows.dropFirst() { edge.append(rows[j][r.cols.upperBound]) }
        for i in r.cols.reversed().dropFirst() { edge.append(rows[r.rows.upperBound][i]) }
        for j in r.rows.reversed().dropFirst().dropLast() { edge.append(rows[j][r.cols.lowerBound]) }
        let outer = edge.map { idx -> UInt32 in
            m.add(m.position(Int(idx)), down, uv: (Double(m.uvs[2 * Int(idx)]), Double(m.uvs[2 * Int(idx) + 1])),
                  tangent: Nano7Vec(1, 0, 0))
        }
        // The port's outline and the rings below it, sampled alike.
        let o = Nano7RoundRect(side: 1, end: p.hl > p.hw ? 40 : 1, corner: 24)
        func ring(inset s: Double, depth h: Double, tilt a: Double, v: Double, grain: Bool) -> [UInt32] {
            (0..<o.count).map { i in
                let q = o.point(i, hx: p.hl - s, hy: p.hw - s, r: p.hw - s)
                let pos = surface.map(q.x, q.y, -h)
                // Outward across the end face, in body terms (a -> x, b -> -z).
                let outDir = Nano7Vec(cos(q.theta), 0, -sin(q.theta))
                let n = down * cos(a) + outDir * -sin(a)
                let uv = grain ? endUV(pos.x, pos.z) : (Double(i) / Double(o.count), v)
                return m.add(pos, n, uv: uv, tangent: Nano7Vec(1, 0, 0))
            }
        }
        let hole = ring(inset: 0, depth: 0, tilt: 0, v: 0, grain: true)
        func angle(_ idx: UInt32) -> Double {
            let q = m.position(Int(idx))
            return atan2(-q.z, q.x - p.centreX)
        }
        m.zip(outer: outer.map { (angle($0), $0) }, inner: hole.map { (angle($0), $0) })
        // Chamfer: round-over (tilt 0 -> 45°), straight 45°, round-over (45° -> 90°).
        let b = Double.pi / 4, rr = p.round
        let line = (p.chamfer - rr * sin(b) - rr * (1 - sin(b))) / cos(b)
        var profile: [(Double, Double, Double)] = []   // inset, depth, tilt
        for k in 0...4 { let a = b * Double(k) / 4; profile.append((rr * sin(a), rr * (1 - cos(a)), a)) }
        let s1 = rr * sin(b), h1 = rr * (1 - cos(b))
        let s2 = s1 + line * cos(b), h2 = h1 + line * sin(b)
        for k in 0...4 {
            let a = b + (Double.pi / 2 - b) * Double(k) / 4
            profile.append((s2 + rr * (sin(a) - sin(b)), h2 + rr * (cos(b) - cos(a)), a))
        }
        var rings = profile.map { ring(inset: $0.0, depth: $0.1, tilt: $0.2, v: 0, grain: true) }
        // Walls: texture v runs 0 at the chamfer's foot to 1 at the floor (darker deeper).
        let top = p.chamferDepth
        func wall(inset s: Double, from h0: Double, to h1: Double, v0: Double, v1: Double, steps: Int) -> [[UInt32]] {
            (0...steps).map { k in
                let t = Double(k) / Double(steps)
                return ring(inset: s, depth: h0 + (h1 - h0) * t * t, tilt: .pi / 2, v: v0 + (v1 - v0) * t, grain: false)
            }
        }
        var walls: [[[UInt32]]] = []
        // Texture v (one picture for both ports, `cavityV`): the jack's outer wall, its
        // sleeve's front, its inner wall; the Lightning cavity's wall.
        let v = Nano7BodyMeshes.cavityV
        if p.shelf > 0 {
            walls.append(wall(inset: p.chamfer, from: top, to: p.shelfDepth, v0: v.jackWall.0, v1: v.jackWall.1, steps: 2))
            let s0 = ring(inset: p.chamfer, depth: p.shelfDepth, tilt: 0, v: v.jackSleeve, grain: false)
            let s1 = ring(inset: p.chamfer + p.shelf, depth: p.shelfDepth, tilt: 0, v: v.jackSleeve, grain: false)
            walls.append([s0, s1])
            walls.append(wall(inset: p.chamfer + p.shelf, from: p.shelfDepth, to: p.depth, v0: v.jackInner.0,
                              v1: v.jackInner.1, steps: 5))
        } else {
            walls.append(wall(inset: p.chamfer, from: top, to: p.depth, v0: v.lightning.0, v1: v.lightning.1, steps: 6))
        }
        m.stitch([hole] + rings, closed: true)
        rings = []
        for w in walls { m.stitch(w, closed: true) }
        // Floor.
        let last = walls.last!.last!
        let floor = last.map { idx -> UInt32 in m.add(m.position(Int(idx)), down, uv: (0.5, v.floor), tangent: Nano7Vec(1, 0, 0)) }
        m.fan(centre: m.add(surface.map(0, 0, -p.depth), down, uv: (0.5, v.floor), tangent: Nano7Vec(1, 0, 0)), ring: floor)
    }

    /// Where each part of the ports' cavities reads the cavity picture (texture v; the
    /// floors read v = `floor`).
    public static let cavityV = (jackWall: (0.0, 0.1), jackSleeve: 0.13, jackInner: (0.16, 0.3), lightning: (0.35, 0.95), floor: 0.985)

    /// The loft's grain texture coordinates at a point of the bottom end's flat part.
    static func endUV(_ x: Double, _ z: Double) -> (Double, Double) {
        let outline = Nano7RoundRect(side: 6, end: 48, corner: 10)
        let first = outline.samples.firstIndex { $0.0 == 6 }!
        let cx = P.halfWidth(z: z) - S.planCorner, cx0 = S.width / 2 - S.planCorner
        let t = (x + cx) / (2 * cx)
        let u = (perimeterLength(outline, upTo: first) + t * 2 * cx0) / grainTile
        return (u, asin(max(-1, min(1, z / P.sideRadius))) * P.sideRadius / grainTile)
    }

    static func perimeterLength(_ o: Nano7RoundRect, upTo i: Int) -> Double {
        var len = 0.0
        var prev = o.point(0, hx: S.width / 2, hy: S.height / 2, r: S.planCorner)
        for k in stride(from: 1, through: i, by: 1) {
            let p = o.point(k, hx: S.width / 2, hy: S.height / 2, r: S.planCorner)
            len += hypot(p.x - prev.x, p.y - prev.y)
            prev = p
        }
        return len
    }

    /// The front glass: a slab with eased edges, its top `glassTop` (flush with the
    /// aluminium face; the half-round sides fall away under its long edges), with a
    /// round hole for the Home key.
    /// Texture coordinates: 0...1 over the glass, y down (for a printed layer).
    public static func glass() -> Nano7Mesh {
        let outline = Nano7RoundRect(side: 4, end: 4, corner: 14)
        let hx = S.glassWidth / 2, hy = S.glassHeight / 2, rc = S.glassCorner
        let top = S.glassTop, ease = S.glassEdge, wall = 0.5
        var m = Nano7Mesh()
        func uv(_ x: Double, _ y: Double) -> (Double, Double) { (x / S.glassWidth + 0.5, 0.5 - y / S.glassHeight) }
        var rows: [[UInt32]] = []
        // Rings from the top's edge out and down: eased quarter round, then the wall.
        let steps = 6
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
        // The flat top, from its edge in to the round hole for the Home key.
        m.faceWithHole(edge: rows[0], z: top, normal: 1, hole: S.homeDiameter / 2, depth: wall, closeBottom: false,
                       uv: { uv($0, $1) })
        return m
    }

    /// A flat rounded rectangle at height z facing +z (the black mask under the glass).
    public static func flatRoundRect(cx: Double, cy: Double, hx: Double, hy: Double, r: Double, z: Double) -> Nano7Mesh {
        let o = Nano7RoundRect(side: 2, end: 2, corner: 8)
        var m = Nano7Mesh()
        let n = Nano7Vec(0, 0, 1), t = Nano7Vec(1, 0, 0)
        let ring = (0..<o.count).map { i -> UInt32 in
            let p = o.point(i, hx: hx, hy: hy, r: r)
            return m.add(Nano7Vec(cx + p.x, cy + p.y, z), n, uv: (p.x / (2 * hx) + 0.5, 0.5 - p.y / (2 * hy)), tangent: t)
        }
        m.fan(centre: m.add(Nano7Vec(cx, cy, z), n, uv: (0.5, 0.5), tangent: t), ring: ring)
        return m
    }

    /// The dark gap between the glass and the Home key: a thin ring on the glass.
    public static func homeGap() -> Nano7Mesh {
        annulus(cx: S.homeCentre.x, cy: S.homeCentre.y, inner: S.homeKeyRadius - 0.02,
                outer: S.homeKeyRadius + S.homeGap, z: S.glassTop + 0.004)
    }

    static func annulus(cx: Double, cy: Double, inner: Double, outer: Double, z: Double, segments: Int = 96) -> Nano7Mesh {
        var m = Nano7Mesh()
        var rows: [[UInt32]] = [[], []]
        for (k, r) in [inner, outer].enumerated() {
            for s in 0..<segments {
                let a = Double(s) / Double(segments) * 2 * .pi
                rows[k].append(m.add(Nano7Vec(cx + r * cos(a), cy + r * sin(a), z), Nano7Vec(0, 0, 1),
                                     uv: (Double(s) / Double(segments), Double(k)), tangent: Nano7Vec(-sin(a), cos(a), 0)))
            }
        }
        m.stitch(rows, closed: true)
        return m
    }

    /// The Home key: a disc whose face is a shallow dish (concave, `homeDish` deep in
    /// the middle), its rim eased into a short wall. Texture coordinates 0...1 across.
    public static func homeKey(rings: Int = 20, segments: Int = 96) -> Nano7Mesh {
        let rk = S.homeKeyRadius, d = S.homeDish, top = S.homeKeyTop, ease = 0.15
        let c = S.homeCentre
        var m = Nano7Mesh()
        func height(_ r: Double) -> Double { top - d + d * (r / rk) * (r / rk) }
        var rows: [[UInt32]] = []
        let flat = rk - ease
        for k in 0...rings + 4 {
            let r: Double, z: Double, slope: Double, side: Double
            if k <= rings {
                r = flat * Double(k) / Double(rings)
                z = height(r); slope = 2 * d * r / (rk * rk); side = 0
            } else if k < rings + 4 {
                let a = Double(k - rings) / 3 * .pi / 2
                r = flat + ease * sin(a); z = height(flat) - ease * (1 - cos(a)); slope = 0; side = a
            } else {
                r = rk; z = top - 0.6; slope = 0; side = .pi / 2
            }
            var row: [UInt32] = []
            for s in 0..<segments {
                let a = Double(s) / Double(segments) * 2 * .pi
                let radial = Nano7Vec(cos(a), sin(a), 0)
                let n: Nano7Vec = side > 0
                    ? radial * sin(side) + Nano7Vec(0, 0, cos(side))
                    : (Nano7Vec(0, 0, 1) - radial * slope).normalized
                let p = Nano7Vec(c.x + r * cos(a), c.y + r * sin(a), z)
                row.append(m.add(p, n, uv: (0.5 + r * cos(a) / (2 * rk), 0.5 - r * sin(a) / (2 * rk)),
                                 tangent: Nano7Vec(1, 0, 0)))
            }
            rows.append(row)
        }
        // The centre: a tiny first ring stands in for the point (r = 0 ring is degenerate).
        m.stitch(rows, closed: true)
        return m
    }

    // MARK: Keys on the edges

    /// Where a key sits: a map from key coordinates (a along the key, b across it,
    /// h out of the surface) to the body.
    public enum KeySurface: Sendable {
        /// The left side's half-round; a along +y from `centreY`, b around towards the front.
        case leftSide(centreY: Double)
        /// The top end face; a along +x from `centreX`, b along +z.
        case top(centreX: Double)
        /// The bottom end face; a along +x from `centreX`, b along +z.
        case bottom(centreX: Double)

        public func map(_ a: Double, _ b: Double, _ h: Double) -> Nano7Vec {
            switch self {
            case .leftSide(let cy):
                let r = P.sideRadius, ang = b / r
                return Nano7Vec(-(S.width / 2 - r) - (r + h) * cos(ang), cy + a, (r + h) * sin(ang))
            case .top(let cx):
                return Nano7Vec(cx + a, S.height / 2 + h, b)
            case .bottom(let cx):
                return Nano7Vec(cx + a, -S.height / 2 - h, -b)
            }
        }
    }

    /// Signed distance from a capsule's outline (negative inside); `hl` half length
    /// along a, `hw` half width along b (= the end radius).
    public static func capsuleDistance(_ a: Double, _ b: Double, hl: Double, hw: Double) -> Double {
        let q = max(abs(a) - (hl - hw), 0)
        return hypot(q, b) - hw
    }

    /// A capsule-shaped key standing `rise` out of `surface`, its edge rounded by
    /// `bevel`, its wall going `sink` into the body. `scoop(a, b)` lowers the face (the
    /// play/pause hollow); `along` is the number of samples along the length, `across`
    /// (when not 0) the number of evenly spaced rings across the face inside the bevel.
    /// Texture coordinates: a, b over the key's length and width, 0...1.
    public static func capsuleKey(on surface: KeySurface, hl: Double, hw: Double, rise: Double, bevel: Double,
                                  sink: Double = 0.4, along: Int = 64, across: Int = 0,
                                  scoop: @Sendable (Double, Double) -> Double = { _, _ in 0 }) -> Nano7Mesh {
        let o = Nano7RoundRect(side: 1, end: along, corner: 24)
        var m = Nano7Mesh()
        func height(_ a: Double, _ b: Double) -> Double {
            let sd = capsuleDistance(a, b, hl: hl, hw: hw)
            let topH = rise - scoop(a, b)
            if sd <= -bevel { return topH }
            let t = min(bevel, sd + bevel)
            return topH - bevel + (max(0, bevel * bevel - t * t)).squareRoot()
        }
        func point(_ a: Double, _ b: Double) -> Nano7Vec { surface.map(a, b, height(a, b)) }
        func normal(_ a: Double, _ b: Double) -> Nano7Vec {
            let e = 1e-4
            let da = point(a + e, b) - point(a - e, b), db = point(a, b + e) - point(a, b - e)
            var n = da.cross(db).normalized
            if n.dot(surface.map(a, b, 1) - surface.map(a, b, 0)) < 0 { n = n * -1 }
            return n
        }
        func uv(_ a: Double, _ b: Double) -> (Double, Double) { (0.5 + a / (2 * hl), 0.5 + b / (2 * hw)) }
        // Rings inset from the outline: across the face (fine near the edge), then the wall.
        // (Fine across the face too: the side key's play/pause steps curve across it.)
        let even = (0..<across).map { hw - (hw - bevel * 1.6) * Double($0) / Double(across) }
        let insets: [Double] = across > 0
            ? (even + [bevel * 1.6, bevel * 1.2, bevel * 0.85, bevel * 0.55, bevel * 0.3, bevel * 0.12, 0.0005]).filter { $0 <= hw }
            : [hw, hw * 0.94, hw * 0.88, hw * 0.82, hw * 0.75, hw * 0.68, hw * 0.62, hw * 0.56, hw * 0.5,
                                hw * 0.45, hw * 0.4, hw * 0.35, hw * 0.3, bevel * 1.6, bevel * 1.2, bevel * 0.85,
                                bevel * 0.55, bevel * 0.3, bevel * 0.12, 0.0005].filter { $0 <= hw }
        var rows: [[UInt32]] = []
        for d in insets {
            var row: [UInt32] = []
            for i in 0..<o.count {
                let p = o.point(i, hx: max(0, hl - d), hy: max(0, hw - d), r: max(0, hw - d))
                let tan = surface.map(p.x + 1e-3, p.y, 0) - surface.map(p.x, p.y, 0)
                row.append(m.add(point(p.x, p.y), normal(p.x, p.y), uv: uv(p.x, p.y), tangent: tan))
            }
            rows.append(row)
        }
        // The wall: from the rounded edge straight down into the body.
        var wall: [UInt32] = []
        for i in 0..<o.count {
            let p = o.point(i, hx: hl, hy: hw, r: hw)
            let out = surface.map(p.x + cos(p.theta) * 1e-3, p.y + sin(p.theta) * 1e-3, 0) - surface.map(p.x, p.y, 0)
            wall.append(m.add(surface.map(p.x, p.y, -sink), out, uv: uv(p.x, p.y), tangent: out))
        }
        let edge = (0..<o.count).map { i -> UInt32 in
            let p = o.point(i, hx: hl, hy: hw, r: hw)
            let out = surface.map(p.x + cos(p.theta) * 1e-3, p.y + sin(p.theta) * 1e-3, 0) - surface.map(p.x, p.y, 0)
            return m.add(m.position(Int(rows[rows.count - 1][i])), out, uv: uv(p.x, p.y), tangent: out)
        }
        rows.append(edge)
        rows.append(wall)
        m.stitch(rows, closed: true)
        return m
    }

    /// A thin capsule ring just above a surface (the dark gap around a key, a port's bezel).
    public static func capsuleRing(on surface: KeySurface, hl: Double, hw: Double, width: Double,
                                   lift: Double = 0.004, innerHL: Double? = nil, innerHW: Double? = nil) -> Nano7Mesh {
        let o = Nano7RoundRect(side: 1, end: 48, corner: 24)
        var m = Nano7Mesh()
        let ihl = innerHL ?? max(0, hl - width), ihw = innerHW ?? max(0, hw - width)
        var rows: [[UInt32]] = []
        for (shl, shw) in [(ihl, ihw), (hl, hw)] {
            rows.append((0..<o.count).map { i in
                let p = o.point(i, hx: shl, hy: shw, r: shw)
                let n = surface.map(p.x, p.y, 1) - surface.map(p.x, p.y, 0)
                let tan = surface.map(p.x + 1e-3, p.y, 0) - surface.map(p.x, p.y, 0)
                return m.add(surface.map(p.x, p.y, lift), n, uv: (0.5 + p.x / (2 * hl), 0.5 + p.y / (2 * hw)), tangent: tan)
            })
        }
        m.stitch(rows, closed: true)
        return m
    }

    /// A filled capsule just above a surface (a port's opening). Texture: 0...1 across.
    public static func capsuleFill(on surface: KeySurface, hl: Double, hw: Double, lift: Double) -> Nano7Mesh {
        let o = Nano7RoundRect(side: 1, end: 48, corner: 24)
        var m = Nano7Mesh()
        func vertex(_ a: Double, _ b: Double) -> UInt32 {
            let n = surface.map(a, b, 1) - surface.map(a, b, 0)
            let tan = surface.map(a + 1e-3, b, 0) - surface.map(a, b, 0)
            return m.add(surface.map(a, b, lift), n, uv: (0.5 + a / (2 * hl), 0.5 + b / (2 * hw)), tangent: tan)
        }
        let ring = (0..<o.count).map { i -> UInt32 in
            let p = o.point(i, hx: hl, hy: hw, r: hw)
            return vertex(p.x, p.y)
        }
        m.fan(centre: vertex(0, 0), ring: ring)
        return m
    }

    /// The left side key: one capsule from volume up to volume down, the middle
    /// (play/pause) a pocket cut into it. The pocket's ends are round like the key's
    /// (Apple's side pictures: a dark crescent at its top, a bright one at its bottom).
    public static func sideKey() -> Nano7Mesh {
        let s = S.sideKey
        let hl = (s.end - s.start) / 2, hw = s.width / 2
        let mid = S.height / 2 - (s.start + s.end) / 2
        return capsuleKey(on: .leftSide(centreY: mid), hl: hl, hw: hw, rise: s.rise, bevel: s.bevel, along: 400, across: 36) { a, b in
            sideKeyPocket(a, b).depth
        }
    }

    /// The play/pause segment at a point of the side key (`a` up its length from its
    /// middle, `b` across): how far its face is lowered, and how far the point is past
    /// the pill's top outline (`belowTop`) and short of the rise to "−" (`aboveBottom`),
    /// in mm. The segment is a pill `scoopInset` inside the key's long edges, its ends
    /// round. Its top end is a spoon (`scoopSpoon`): depth grows with the distance from
    /// the round end's rim towards its centre, steep at the rim and level at the
    /// centre. The rise to "−" and the sides are S-curves (`scoopRampBottom`,
    /// `scoopRampSide`).
    /// The width of the round on the spoon's rim (mm).
    static let spoonRim = 0.12

    /// The play/pause spoon at `b` across the key: where its rim is (`a` up from the
    /// key's middle) and how long the dish runs down from it.
    public static func spoonRim(_ b: Double) -> (rim: Double, length: Double) {
        let s = S.sideKey, hw = s.width / 2 - s.scoopInset
        let mid = S.height / 2 - (s.start + s.end) / 2
        let centre = S.height / 2 - s.scoopStart - hw - mid
        let reach = max(0.55 * hw, (hw * hw - min(b * b, hw * hw)).squareRoot())
        return (centre + reach, s.scoopSpoonLength * reach)
    }

    public static func sideKeyPocket(_ a: Double, _ b: Double) -> (depth: Double, belowTop: Double, aboveBottom: Double) {
        let s = S.sideKey, hw = s.width / 2 - s.scoopInset
        let mid = S.height / 2 - (s.start + s.end) / 2
        let pocketMid = S.height / 2 - (s.scoopStart + s.scoopEnd) / 2 - mid
        let half = (s.scoopEnd - s.scoopStart) / 2
        // Round ends, their curve flattened at the pill's sides so the steps never turn
        // sideways.
        let bb = min(b * b, 0.7 * hw * hw)
        let round = hw - (hw * hw - bb).squareRoot()
        let belowTop = pocketMid + half - round - a, aboveBottom = a - (pocketMid - half + round)
        func ease(_ x: Double, _ ramp: Double) -> Double {
            x <= 0 ? 0 : x >= ramp ? 1 : 0.5 * (1 - cos(.pi * x / ramp))
        }
        // The spoon: along the key, e runs from 1 on the round end's rim to 0 at the
        // dish's foot, `scoopSpoonLength` times the rim's reach above the round end's
        // centre at this b (that reach at least 0.55 hw, so the spoon is never steeper
        // than its sides).
        let (rim, length) = spoonRim(b)
        let e = min(1, max(0, (a - (rim - length)) / length))
        // Its rim eased over `spoonRim` mm so the edge is a tight round, not a crease.
        let spoon = (1 - pow(e, s.scoopSpoon)) * ease((1 - e) * length, spoonRim)
        let side = ease(hw - abs(b), s.scoopRampSide)
        return (s.scoopDepth * spoon * ease(aboveBottom, s.scoopRampBottom) * side, belowTop, aboveBottom)
    }

    /// The Lightning tongue's contacts: `contacts.count` small boxes on the face towards
    /// the front glass, from its front edge back, wrapping round the edge.
    public static func lightningContacts() -> Nano7Mesh {
        let t = S.tongue, c = S.contacts, p = S.lightningPort
        let y0 = -S.height / 2 + t.front - c.proud, y1 = -S.height / 2 + t.front + c.length, hz = t.thickness / 2
        var m = Nano7Mesh()
        func box(_ lo: Nano7Vec, _ hi: Nano7Vec) {
            let xs = [lo.x, hi.x], ys = [lo.y, hi.y], zs = [lo.z, hi.z]
            // Six faces, each its own four corners (flat normals).
            for axis in 0..<3 {
                for side in 0..<2 {
                    var n = [0.0, 0, 0]; n[axis] = side == 0 ? -1 : 1
                    let others = [0, 1, 2].filter { $0 != axis }
                    var corners: [Nano7Vec] = []
                    for (i, j) in [(0, 0), (1, 0), (1, 1), (0, 1)] {
                        var q = [0.0, 0, 0]
                        q[axis] = [xs, ys, zs][axis][side]
                        q[others[0]] = [xs, ys, zs][others[0]][i]
                        q[others[1]] = [xs, ys, zs][others[1]][j]
                        corners.append(Nano7Vec(q[0], q[1], q[2]))
                    }
                    let idx = corners.map { m.add($0, Nano7Vec(n[0], n[1], n[2]), uv: (0.5, 0.5), tangent: Nano7Vec(1, 0, 0)) }
                    // Wind outward-facing.
                    let e1 = corners[1] - corners[0], e2 = corners[2] - corners[0]
                    if e1.cross(e2).dot(Nano7Vec(n[0], n[1], n[2])) > 0 { m.quad(idx[0], idx[1], idx[2], idx[3]) }
                    else { m.quad(idx[0], idx[3], idx[2], idx[1]) }
                }
            }
        }
        for k in 0..<c.count {
            let x = p.centreX + (Double(k) - Double(c.count - 1) / 2) * c.pitch
            box(Nano7Vec(x - c.width / 2, y0, hz - c.wrap), Nano7Vec(x + c.width / 2, y1, hz + c.proud))
        }
        return m
    }

    public static func sideKeySlot() -> Nano7Mesh {
        let s = S.sideKey
        return capsuleRing(on: .leftSide(centreY: S.height / 2 - (s.start + s.end) / 2),
                           hl: (s.end - s.start) / 2 + S.keyGap, hw: s.width / 2 + S.keyGap, width: S.keyGap + 0.02)
    }

    /// The machined edge of a key's slot: a thin polished band on the housing just
    /// outside the dark gap (Apple's end and side pictures show a bright line there).
    public static func sideKeyChamfer() -> Nano7Mesh {
        let s = S.sideKey, w = S.keyChamfer
        return capsuleRing(on: .leftSide(centreY: S.height / 2 - (s.start + s.end) / 2),
                           hl: (s.end - s.start) / 2 + S.keyGap + w, hw: s.width / 2 + S.keyGap + w, width: w, lift: 0.003)
    }

    public static func sleepKeyChamfer() -> Nano7Mesh {
        let k = S.sleepKey, w = S.keyChamfer
        return capsuleRing(on: .top(centreX: k.centreX), hl: k.length / 2 + S.keyGap + w, hw: k.height / 2 + S.keyGap + w,
                           width: w, lift: 0.003)
    }

    public static func sleepKey() -> Nano7Mesh {
        let k = S.sleepKey
        return capsuleKey(on: .top(centreX: k.centreX), hl: k.length / 2, hw: k.height / 2, rise: k.rise, bevel: k.bevel)
    }

    public static func sleepKeySlot() -> Nano7Mesh {
        let k = S.sleepKey
        return capsuleRing(on: .top(centreX: k.centreX), hl: k.length / 2 + S.keyGap, hw: k.height / 2 + S.keyGap,
                           width: S.keyGap + 0.02)
    }

    /// The Lightning connector's tongue in its cavity: a slab from the floor to
    /// `tongue.front` inside the end face, its ends round (seen end on, a stadium like
    /// the opening round it: Apple's 2012 bottom picture, iFixit's photo, and the
    /// iPhone SE model on apple.com). Texture: v 0...0.2 its front face, 0.2...1 its
    /// sides (0.2...0.6 the half towards the front glass); u along it.
    public static func lightningTongue(segments: Int = 12) -> Nano7Mesh {
        let t = S.tongue, p = S.lightningPort
        let r = t.thickness / 2, x0 = p.centreX - t.length / 2, x1 = p.centreX + t.length / 2
        let y0 = -S.height / 2 + t.front, y1 = -S.height / 2 + p.depth
        // The section, round: right end (from -z up to +z), then the left end back down.
        var section: [(x: Double, z: Double, nx: Double, nz: Double)] = []
        for k in 0...segments {
            let a = -Double.pi / 2 + Double.pi * Double(k) / Double(segments)
            section.append((x1 - r + r * cos(a), r * sin(a), cos(a), sin(a)))
        }
        for k in 0...segments {
            let a = Double.pi / 2 + Double.pi * Double(k) / Double(segments)
            section.append((x0 + r + r * cos(a), r * sin(a), cos(a), sin(a)))
        }
        var m = Nano7Mesh()
        func u(_ x: Double) -> Double { (x - x0) / t.length }
        var rows: [[UInt32]] = []
        for y in [y0, y1] {
            rows.append(section.map { q in
                m.add(Nano7Vec(q.x, y, q.z), Nano7Vec(q.nx, 0, q.nz), uv: (u(q.x), q.z >= 0 ? 0.4 : 0.8),
                      tangent: Nano7Vec(0, 1, 0))
            })
        }
        m.stitch(rows, closed: true)
        // The front face, facing out of the port.
        let cap = section.map { q in m.add(Nano7Vec(q.x, y0, q.z), Nano7Vec(0, -1, 0), uv: (u(q.x), 0.1), tangent: Nano7Vec(1, 0, 0)) }
        m.fan(centre: m.add(Nano7Vec(p.centreX, y0, 0), Nano7Vec(0, -1, 0), uv: (0.5, 0.1), tangent: Nano7Vec(1, 0, 0)),
              ring: cap.reversed())
        return m
    }

    /// The dark line round the front glass where it meets the aluminium: a thin rounded-
    /// rectangle band inside the glass outline, a hair above the aluminium face (the
    /// glass's eased edge stands over its inner part).
    public static func glassGasket() -> Nano7Mesh {
        let o = Nano7RoundRect(side: 4, end: 4, corner: 14)
        let hx = S.glassWidth / 2, hy = S.glassHeight / 2, rc = S.glassCorner
        let z = P.sideRadius + 0.003
        var m = Nano7Mesh()
        let rows = [S.gasketInset + S.gasketWidth, S.gasketInset].map { d in
            (0..<o.count).map { i -> UInt32 in
                let p = o.point(i, hx: hx - d, hy: hy - d, r: rc - d)
                return m.add(Nano7Vec(p.x, p.y, z), Nano7Vec(0, 0, 1), uv: (0, 0), tangent: Nano7Vec(1, 0, 0))
            }
        }
        m.stitch(rows, closed: true)
        return m
    }

    /// The antenna window: on the back at the bottom (top corners rounded), over the
    /// round-over and onto the bottom end, `lift` above the aluminium.
    public static func antennaWindow(lift: Double = 0.006, across: Int = 24, along: Int = 40) -> Nano7Mesh {
        let a = S.antenna
        let hw = a.width / 2, rc = a.cornerRadius
        let backEdge = P.halfHeight(z: -P.sideRadius)          // where the back's flat face ends
        let backLen = backEdge - (S.height / 2 - a.backHeight)  // window length on the back face
        let re = S.endRound
        let arcLen = re * .pi / 2
        let endStart = -P.endFlatHalfDepth                     // bottom face, from the back's round-over
        let endLen = a.bottomTo - endStart
        let total = backLen + arcLen + endLen
        var m = Nano7Mesh()
        func spot(_ x: Double, _ s: Double) -> (Nano7Vec, Nano7Vec) {
            if s <= backLen {
                return (Nano7Vec(x, -(S.height / 2 - a.backHeight) - s, -P.sideRadius - lift), Nano7Vec(0, 0, -1))
            } else if s <= backLen + arcLen {
                let ang = (s - backLen) / re                   // 0 on the back face, 90° on the end
                let n = Nano7Vec(0, -sin(ang), -cos(ang))
                let c = Nano7Vec(x, -backEdge, -P.endFlatHalfDepth)
                return (c + n * (re + lift), n)
            } else {
                return (Nano7Vec(x, -S.height / 2 - lift, endStart + (s - backLen - arcLen)), Nano7Vec(0, -1, 0))
            }
        }
        var rows: [[UInt32]] = []
        for k in 0...along {
            let s = total * Double(k) / Double(along)
            // Rounded corners at both ends: the top of the window on the back, its front
            // end on the bottom face (iFixit end photo).
            let rf = a.endCornerRadius, toEnd = total - s
            let w = s < rc ? hw - rc + (max(0, rc * rc - (rc - s) * (rc - s))).squareRoot()
                : toEnd < rf ? hw - rf + (max(0, rf * rf - (rf - toEnd) * (rf - toEnd))).squareRoot() : hw
            rows.append((0...across).map { i in
                let x = -w + 2 * w * Double(i) / Double(across)
                let (p, n) = spot(x, s)
                return m.add(p, n, uv: (x / a.width + 0.5, s / total), tangent: Nano7Vec(1, 0, 0))
            })
        }
        m.stitch(rows, closed: false)
        return m
    }
}
