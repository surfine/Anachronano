import Foundation
import simd
#if canImport(RealityKit) && !os(watchOS)
import RealityKit
#endif

// The nano 6 body's meshes handed to RealityKit. The descriptor and the texture
// coordinate flip are the nano 7 ones (`Nano7Mesh.meshDescriptor(name:parts:)` in
// Nano7BodyRealityMesh.swift); only the new material splits are here.

/// The nano 6 shell's materials, by index in the model's material list.
public enum Nano6ShellPart: UInt32, Sendable, CaseIterable {
    /// The bead-blasted aluminium: the flat side faces.
    case blasted = 0
    /// The slightly polished round-over between the sides and the front and back faces.
    case rim = 1
    /// The flat back face (its texture coordinates span the face once).
    case back = 2
    /// The flat front face round the glass (its texture coordinates span the face once).
    case front = 3
    /// The polished 45° chamfers cut round the dock connector and from the headphone
    /// jack's Ø4.2 ring.
    case portChamfer = 4
    /// Inside the dock connector's recess: its wall and floor (the black plastic insert).
    case recess = 5
    /// Inside the headphone jack: its bore's walls, the sleeve's shelf and its floor.
    case cavity = 6
    /// The headphone jack's white plastic insert: its shallow ring from the body's
    /// chamfer down to the Ø3.6 bore (Apple's pictures: a thin white ring).
    case jackRing = 7
}

/// The keys' materials: the satin face and the polished rolled edge.
public enum Nano6KeyPart: UInt32, Sendable, CaseIterable {
    case face = 0
    case edge = 1
}

/// The clip plate's materials: the body's blasted aluminium and the outer face (its
/// texture coordinates span the face once, graded like the back).
public enum Nano6ClipPart: UInt32, Sendable, CaseIterable {
    case edge = 0
    case face = 1
}

extension Nano7Mesh {
    /// For the nano 6 shell (`Nano6BodyMeshes.shell`): each triangle's part.
    /// - Inside a carved port (below the end face): the polished chamfer down to its
    ///   foot, then the dock's recess or the jack's white insert and bore.
    public func nano6ShellParts() -> [UInt32] {
        typealias S = Nano6BodySpec
        let d = S.dock, j = S.jack
        return (0..<triangleCount).map { t in
            let ids = (0..<3).map { Int(indices[3 * t + $0]) }
            let p = (position(ids[0]) + position(ids[1]) + position(ids[2])) * (1.0 / 3)
            let depth = p.y + S.height / 2
            // The mouth's first ring sits 0.0003 mm in, so the threshold is far below that.
            if depth > 1e-6 && depth < max(d.recessDepth, j.depth) + 0.01 {
                let inDock = depth < d.recessDepth + 0.01
                    && abs(p.x) <= d.recessLength / 2 + 0.01
                    && abs(p.z + d.recessCentreB) <= d.recessHeight / 2 + 0.01
                if inDock {
                    return (depth < d.chamfer - 1e-4 ? Nano6ShellPart.portChamfer : .recess).rawValue
                }
                let r = hypot(p.x - j.centreX, p.z)
                if r <= j.ring / 2 + 1e-4 {
                    // Outside the bore's radius: the body's chamfer, then the plastic ring.
                    if r > j.bore / 2 + 0.005 {
                        return (depth < j.metalDepth ? Nano6ShellPart.portChamfer : .jackRing).rawValue
                    }
                    return Nano6ShellPart.cavity.rawValue
                }
            }
            let n = (normal(ids[0]) + normal(ids[1]) + normal(ids[2])).normalized
            let cap = ids.allSatisfy { abs(abs(position($0).z) - S.depth / 2) < 1e-5 && abs(normal($0).z) > 0.999 }
            if cap { return (n.z < 0 ? Nano6ShellPart.back : Nano6ShellPart.front).rawValue }
            // The round-over (the shoulder round the front and back faces) leans
            // towards z; the flat side and end faces do not.
            let rim = abs(n.z) > 0.02
            return (rim ? Nano6ShellPart.rim : Nano6ShellPart.blasted).rawValue
        }
    }

    /// For a capsule key (`Nano6BodyMeshes.volumeKey`, `sleepKey`, `dockTongue`):
    /// each triangle's part. The flat face's triangles have all three normals along
    /// the face's outward normal (`side`); the rolled edge and the wall lean away.
    public func nano6KeyParts(side: Nano6KeyFace.Side) -> [UInt32] {
        let face: Nano7Vec = side == .top ? Nano7Vec(0, 1, 0) : Nano7Vec(0, -1, 0)
        return (0..<triangleCount).map { t in
            let flat = (0..<3).allSatisfy { normal(Int(indices[3 * t + $0])).dot(face) > 0.985 }
            return (flat ? Nano6KeyPart.face : Nano6KeyPart.edge).rawValue
        }
    }

    /// For the clip plate (`Nano6BodyMeshes.clipPlate`): the outer face (the fan at
    /// `clipOuterZ` facing -z) and the rest.
    public func nano6ClipParts() -> [UInt32] {
        (0..<triangleCount).map { t in
            let ids = (0..<3).map { Int(indices[3 * t + $0]) }
            let n = (normal(ids[0]) + normal(ids[1]) + normal(ids[2])).normalized
            let face = n.z < -0.999 && ids.allSatisfy { abs(position($0).z - Nano6BodySpec.clipOuterZ) < 1e-5 }
            return (face ? Nano6ClipPart.face : Nano6ClipPart.edge).rawValue
        }
    }
}
