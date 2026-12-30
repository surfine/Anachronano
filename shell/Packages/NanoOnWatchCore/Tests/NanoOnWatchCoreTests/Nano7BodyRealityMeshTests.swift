import Foundation
import Testing
@testable import NanoOnWatchCore
#if canImport(RealityKit)
import RealityKit
#endif

// The meshes handed to RealityKit (階段 E): texture v flipped (or the captured screen
// shows upside down while the body turns), the shell's polished end round-over picked
// out, and the converted mesh still the official size.

private typealias S = Nano7BodySpec
private typealias M = Nano7BodyMeshes

@Suite struct Nano7BodyRealityMeshTests {
    @Test func displayPictureTopIsAtTheBodysTop() {
        // RealityKit samples the picture's top row at v = 1.
        let dc = S.displayCentre
        let m = M.flatRoundRect(cx: dc.x, cy: dc.y, hx: S.displayWidth / 2, hy: S.displayHeight / 2, r: 0, z: 1)
        let uv = m.realityUVs
        var topV = -Double.infinity, bottomV = Double.infinity, leftU = Double.infinity
        for i in 0..<m.vertexCount {
            let p = m.position(i)
            if p.y > dc.y + S.displayHeight / 2 - 0.01 { topV = max(topV, Double(uv[2 * i + 1])) }
            if p.y < dc.y - S.displayHeight / 2 + 0.01 { bottomV = min(bottomV, Double(uv[2 * i + 1])) }
            if p.x < dc.x - S.displayWidth / 2 + 0.01 { leftU = min(leftU, Double(uv[2 * i])) }
        }
        #expect(abs(topV - 1) < 1e-4)
        #expect(abs(bottomV) < 1e-4)
        #expect(abs(leftU) < 1e-4)
    }

    @Test func rimIsOnlyTheEndRoundOver() {
        let shell = M.shell()
        let parts = shell.shellParts()
        #expect(parts.count == shell.triangleCount)
        var rim = [0, 0, 0, 0]   // top front, top back, bottom front, bottom back
        var area = (rim: 0.0, all: 0.0)
        for t in 0..<shell.triangleCount {
            let v = (0..<3).map { shell.position(Int(shell.indices[3 * t + $0])) }
            let c = (v[0] + v[1] + v[2]) * (1.0 / 3)
            let a = (v[1] - v[0]).cross(v[2] - v[0]).length / 2
            area.all += a
            guard parts[t] == Nano7ShellPart.rim.rawValue else { continue }
            area.rim += a
            // Within the round-over (plus the plan corner) of an end, and off the flat end.
            #expect(abs(c.y) > S.height / 2 - S.endRound - S.planCorner - 0.05)
            #expect(abs(c.z) > Nano7Profile.endFlatHalfDepth - 0.05)
            rim[(c.y > 0 ? 0 : 2) + (c.z > 0 ? 0 : 1)] += 1
        }
        // All four round-overs, and only a thin band of the shell.
        #expect(rim.allSatisfy { $0 > 20 })
        #expect(area.rim / area.all > 0.003 && area.rim / area.all < 0.05)
    }

    #if canImport(RealityKit)
    @MainActor @Test func convertedShellKeepsTheOfficialSize() throws {
        let shell = M.shell()
        let d = shell.meshDescriptor(name: "shell", parts: shell.shellParts())
        #expect(d.positions.count == shell.vertexCount)
        #expect(d.normals?.count == shell.vertexCount)
        #expect(d.textureCoordinates?.count == shell.vertexCount)
        let mesh = try MeshResource.generate(from: [d])
        let e = mesh.bounds.extents
        #expect(abs(Double(e.x) - S.width) < 0.01)
        #expect(abs(Double(e.y) - S.height) < 0.01)
        #expect(abs(Double(e.z) - S.depth) < 0.01)
        // Every material is used: blasted, rim, the ports' chamfers and cavities, the back.
        if case let .perFace(p)? = Optional(d.materials) {
            #expect(Set(p) == Set(Nano7ShellPart.allCases.map(\.rawValue)))
        } else {
            Issue.record("shell has no per-face materials")
        }
    }
    #endif
}
