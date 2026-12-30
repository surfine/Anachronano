import Foundation
import simd
#if canImport(RealityKit) && !os(watchOS)
import RealityKit
#endif

// The body's meshes handed to RealityKit (docs/NANO7-PHONE-SKIN.md, "階段 E").
//
// Two things differ from the meshes as Core builds them:
// - Texture v: Core counts v down from the top of a picture (v = 0 is the image's
//   top row, as SceneKit reads it); RealityKit counts v up from the bottom row. The
//   descriptor flips it, or the captured screen would show upside down on the 3D display.
// - The shell is drawn with two materials: the blasted aluminium, and the slightly
//   polished 0.5 mm round-over at the two ends (Apple's photos show a clean bright
//   line there). Each triangle says which (`shellParts`).

/// The shell's materials, by index in the model's material list.
public enum Nano7ShellPart: UInt32, Sendable, CaseIterable {
    case blasted = 0
    /// The round-over between the flat ends and the front and back faces.
    case rim = 1
    /// The Lightning port's polished chamfer.
    case lightningChamfer = 2
    /// Inside the ports: walls and floors (darker deeper; texture v is the depth).
    case cavity = 3
    /// The flat back face (its texture coordinates span the face once).
    case back = 4
    /// The headphone jack's polished chamfer.
    case jackChamfer = 5
}

/// The front glass's materials: its flat top, and its polished eased edge.
public enum Nano7GlassPart: UInt32, Sendable {
    case top = 0
    case edge = 1
}

/// The side key's materials: the bead-blasted "+" and "−" segments, and the polished
/// play/pause segment between them (Apple's left-side pictures: the middle segment
/// brighter and glossier than the two volume ends).
public enum Nano7SideKeyPart: UInt32, Sendable, CaseIterable {
    case volume = 0
    case playPause = 1
}

extension Nano7Mesh {
    /// For the side key (`Nano7BodyMeshes.sideKey`): each triangle's part. A triangle is
    /// on the play/pause segment when the face there is lowered at all (more than 1% of
    /// the step), so the parts meet on the pill's rim, where its spoon and steps begin
    /// (read back from its texture coordinates, which span the key's length and width).
    public func sideKeyParts() -> [UInt32] {
        let s = Nano7BodySpec.sideKey, hl = (s.end - s.start) / 2, hw = s.width / 2
        return (0..<triangleCount).map { t in
            var u = 0.0, v = 0.0
            for k in 0..<3 {
                let i = Int(indices[3 * t + k])
                u += Double(uvs[2 * i]) / 3; v += Double(uvs[2 * i + 1]) / 3
            }
            let d = Nano7BodyMeshes.sideKeyPocket((u - 0.5) * 2 * hl, (v - 0.5) * 2 * hw).depth
            return (d > s.scoopDepth * 0.01 ? Nano7SideKeyPart.playPause : .volume).rawValue
        }
    }

    /// Texture coordinates as RealityKit reads them (v up from the picture's bottom row).
    public var realityUVs: [Float] {
        var out = uvs
        for i in stride(from: 1, to: out.count, by: 2) { out[i] = 1 - out[i] }
        return out
    }

    /// For the shell: each triangle's part. A triangle is on the end round-over when it
    /// lies in the round-over's depth band (beyond the flat end, |z| > `endFlatHalfDepth`)
    /// and its normal leans both along the length (towards an end) and through the
    /// thickness. The flat ends, the flat faces and the Home key's pocket have one of the
    /// two leans near zero; the long half-rounds' corners are outside the band.
    /// Inside a port (below the end face, within its outline): the chamfer down to
    /// `chamferDepth`, the cavity below it. The back face: flat, facing -z.
    public func shellParts(minLean: Double = 0.2) -> [UInt32] {
        typealias S = Nano7BodySpec
        let band = Nano7Profile.endFlatHalfDepth - 0.01
        return (0..<triangleCount).map { t in
            let a = Int(indices[3 * t]), b = Int(indices[3 * t + 1]), c = Int(indices[3 * t + 2])
            let n = (normal(a) + normal(b) + normal(c)).normalized
            let p = (position(a) + position(b) + position(c)) * (1.0 / 3)
            let depth = p.y + S.height / 2
            for (port, chamfer) in [(S.jackPort, Nano7ShellPart.jackChamfer), (S.lightningPort, .lightningChamfer)]
                where depth > 1e-4 && depth < port.depth + 0.01
                    && Nano7BodyMeshes.capsuleDistance(p.x - port.centreX, p.z, hl: port.hl, hw: port.hw) < 0.01 {
                return (depth < port.chamferDepth - 1e-4 ? chamfer : .cavity).rawValue
            }
            if n.z < -0.999, [a, b, c].allSatisfy({ position($0).z < -Nano7Profile.sideRadius + 1e-4 }) {
                return Nano7ShellPart.back.rawValue
            }
            // Whole quads of the loft: every corner in the band, and the leans taken as the
            // largest over the corners (each of a quad's two triangles has a corner on both
            // its rows, so the two agree; an average lets them differ: a sawtooth).
            let ny = [a, b, c].map { abs(normal($0).y) }.max()!, nz = [a, b, c].map { abs(normal($0).z) }.max()!
            let rim = [a, b, c].allSatisfy({ abs(position($0).z) > band }) && ny > minLean && nz > minLean
            return (rim ? Nano7ShellPart.rim : Nano7ShellPart.blasted).rawValue
        }
    }

    /// For the front glass: each triangle's part; the eased edge leans away from +z.
    public func glassParts() -> [UInt32] {
        (0..<triangleCount).map { t in
            let n = (0..<3).map { normal(Int(indices[3 * t + $0])) }.reduce(Nano7Vec(0, 0, 0), +).normalized
            return (n.z < 0.999 ? Nano7GlassPart.edge : Nano7GlassPart.top).rawValue
        }
    }
}

#if canImport(RealityKit) && !os(watchOS)
extension Nano7Mesh {
    /// The mesh for RealityKit: positions, normals, tangents and bitangents, texture
    /// coordinates (v flipped), triangles, and optionally each triangle's material.
    public func meshDescriptor(name: String, parts: [UInt32]? = nil) -> MeshDescriptor {
        var d = MeshDescriptor(name: name)
        var p: [SIMD3<Float>] = [], n: [SIMD3<Float>] = [], t: [SIMD3<Float>] = [], b: [SIMD3<Float>] = []
        var uv: [SIMD2<Float>] = []
        p.reserveCapacity(vertexCount); n.reserveCapacity(vertexCount); t.reserveCapacity(vertexCount)
        b.reserveCapacity(vertexCount); uv.reserveCapacity(vertexCount)
        let flipped = realityUVs
        for i in 0..<vertexCount {
            let pi = SIMD3(positions[3 * i], positions[3 * i + 1], positions[3 * i + 2])
            let ni = SIMD3(normals[3 * i], normals[3 * i + 1], normals[3 * i + 2])
            let ti = SIMD3(tangents[4 * i], tangents[4 * i + 1], tangents[4 * i + 2])
            p.append(pi); n.append(ni); t.append(ti)
            b.append(simd_cross(ni, ti) * tangents[4 * i + 3])
            uv.append(SIMD2(flipped[2 * i], flipped[2 * i + 1]))
        }
        d.positions = MeshBuffers.Positions(p)
        d.normals = MeshBuffers.Normals(n)
        d.tangents = MeshBuffers.Tangents(t)
        d.bitangents = MeshBuffers.Tangents(b)
        d.textureCoordinates = MeshBuffers.TextureCoordinates(uv)
        d.primitives = .triangles(indices)
        if let parts { d.materials = .perFace(parts) }
        return d
    }
}
#endif
