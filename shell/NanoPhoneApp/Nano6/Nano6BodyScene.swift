import CoreGraphics
import CoreText
import Foundation
import Metal
import NanoOnWatchCore
import RealityKit
import simd
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

// The RealityKit scene of the iPod nano 6 body (2010): the same pipeline as
// Nano7BodyScene.swift — Core meshes handed over as MeshDescriptors, PhysicallyBased
// materials with the nano 7 numbers (anodised aluminium 0.69 / 0.405 with the grain
// normal map, black glass under a held-down clear coat), and the same drawn-in
// studio (Nano7BodyScene.studio(), reused here as-is). Only the geometry, the parts
// and the seven 2010 colours are new.
//
// Drawn by RealityRenderer into a texture the caller gives, only when asked
// (render(to:)): a still body costs no frames. Only RealityKit, Metal and Core
// Graphics, so the same file renders on the Mac for the photo comparisons
// (run/nano6-body/tools/render).

@MainActor
final class Nano6BodyScene {
    let renderer: RealityRenderer
    let camera = Entity()
    /// The body; its orientation is the turn (apply(orbit:)).
    let body = Entity()
    let mode: Nano7SceneMode
    /// Called whenever the picture changed and should be drawn again.
    var onChange: (() -> Void)?

    private let light = Entity()
    private var color = Nano6BodyColor.named(nil)
    private var models: [ModelEntity] = []
    private var shell = ModelEntity(), glass = ModelEntity(), display = ModelEntity(), cover = ModelEntity()
    private var lip = ModelEntity(), pin = ModelEntity()
    private var clip = ModelEntity(), bracket = ModelEntity(), sleepKey = ModelEntity()
    private var gasket = ModelEntity()
    private var volumeKeys: [ModelEntity] = []
    private var volumeRings: [ModelEntity] = []
    private var sleepRing = ModelEntity()
    private var ports: [ModelEntity] = []
    private let grain: TextureResource?
    // The drawn-in looks: factors on the materials' base colours and the parts' depth
    // shading (no colour of their own, so built once).
    private let frontShadeTex: TextureResource?
    private let backShadeTex: TextureResource?
    private let clipShadeTex: TextureResource?
    private let recessTex: TextureResource?
    private let cavityTex: TextureResource?
    private let tongueTex: TextureResource?
    /// The two volume keys' faces, in `volumeKeys` order: "−" then "+".
    private let volumeKeyTex: [TextureResource?]
    private let sleepKeyTex: TextureResource?

    init(mode: Nano7SceneMode = .normal) {
        self.mode = mode
        renderer = try! RealityRenderer()
        renderer.cameraSettings.colorBackground = .color(CGColor(gray: 0, alpha: 1))
        renderer.cameraSettings.antialiasing = .multisample4X
        renderer.cameraSettings.isToneMappingEnabled = mode == .normal
        camera.components.set(PerspectiveCameraComponent(near: 10, far: 5000,
                                                         fieldOfViewInDegrees: Float(Nano6BodyCamera.fieldOfView),
                                                         fieldOfViewOrientation: .vertical))
        renderer.entities.append(camera)
        renderer.activeCamera = camera
        renderer.entities.append(body)
        if mode == .normal {
            grain = try? TextureResource(image: Nano7BodyScene.grainNormalMap(), options: .init(semantic: .normal))
            frontShadeTex = Self.texture(Self.frontShadeImage())
            backShadeTex = Self.texture(Self.backShadeImage())
            clipShadeTex = Self.texture(Self.clipShadeImage())
            recessTex = Self.texture(Self.recessImage())
            cavityTex = Self.texture(Self.cavityImage())
            tongueTex = Self.texture(Self.tongueImage())
            volumeKeyTex = [Self.texture(Self.volumeKeyImage(plus: false)), Self.texture(Self.volumeKeyImage(plus: true))]
            sleepKeyTex = Self.texture(Self.sleepKeyImage())
            if let env = try? EnvironmentResource(equirectangular: Nano7BodyScene.studio()) {
                light.components.set(ImageBasedLightComponent(source: .single(env), intensityExponent: Self.exposure))
            }
            renderer.entities.append(light)
        } else {
            grain = nil
            frontShadeTex = nil
            backShadeTex = nil
            clipShadeTex = nil
            recessTex = nil
            cavityTex = nil
            tongueTex = nil
            volumeKeyTex = []
            sleepKeyTex = nil
        }
        build()
        apply(color: color)
        apply(tilt: Nano7Tilt())
    }

    // MARK: Look (the numbers are Nano7BodyScene's: docs/NANO7-PHONE-SKIN.md, 階段 E)

    /// The environment's brightness, as a power of two (ImageBasedLightComponent).
    static let exposure: Float = 1.0
    /// Anodised aluminium (Apple's iPhone 17 USDZ: metallic 0.692, roughness 0.405).
    static let aluminiumMetallic: Float = 0.69
    static let aluminiumRoughness: Float = 0.405
    /// The edge round-over, a little polished.
    static let rimMetallic: Float = 0.78
    static let rimRoughness: Float = 0.39
    /// The keys are neutral silver on every colour (Apple's 2010 studio pictures:
    /// mid-grey on the blue body), satin faces and polished rolled edges.
    static let keyEdge = CGColor(srgbRed: 0.62, green: 0.625, blue: 0.63, alpha: 1)
    static let keyFaceMetallic: Float = 0.70
    static let keyFaceRoughness: Float = 0.32
    /// Black glass: a dark coat whose reflection is held down (nano 7's black front).
    static let blackGlassClearcoat: Float = 0.045
    static let glassClearcoatRoughness: Float = 0.05
    /// The cover glass's opacity over the 3D display (its reflection is what shows).
    static let coverOpacity: Float = 0.06

    /// How much the front face's outer edge is lifted (linear, on the base colour): the
    /// shaded base is this times the side colour, graded down to `frontNearGlass` at
    /// the glass's edge (Apple's hero picture: about 129 by the glass rising to 218).
    static let frontLift: Double = 1.45
    static let frontNearGlass: Double = 0.45
    static let backLift: Double = 1.10, backBottom: Double = 0.50
    static let clipLift: Double = 1.08, clipBottom: Double = 0.60

    private func build() {
        typealias M = Nano6BodyMeshes
        typealias S = Nano6BodySpec
        func model(_ name: String, _ mesh: Nano7Mesh, parts: [UInt32]? = nil) -> ModelEntity {
            let r = try! MeshResource.generate(from: [mesh.meshDescriptor(name: name, parts: parts)])
            let m = ModelEntity(mesh: r, materials: [])
            m.name = name
            body.addChild(m)
            models.append(m)
            if light.components[ImageBasedLightComponent.self] != nil {
                m.components.set(ImageBasedLightReceiverComponent(imageBasedLight: light))
            }
            return m
        }
        let s = M.shell()
        shell = model("shell", s, parts: s.nano6ShellParts())
        let g = M.glass()
        glass = model("glass", g, parts: g.glassParts())
        gasket = model("glassGasket", M.glassGasket())
        display = model("display", M.display())
        cover = model("cover", M.display())
        cover.components.set(OpacityComponent(opacity: 0))
        cover.isEnabled = false
        let c = M.clipPlate()
        clip = model("clip", c, parts: c.nano6ClipParts())
        bracket = model("bracket", M.clipBracket())
        bracket.position.x = Float(S.bracket.pivotX)
        lip = model("clipLip", M.clipLip())
        lip.position.x = Float(S.bracket.lipX)
        pin = ModelEntity(mesh: .generateCylinder(height: Float(S.bracket.length + 0.12), radius: 0.42))
        pin.name = "hingePin"
        pin.position = [Float(S.bracket.pivotX), 0, Float(S.clipInnerZ + S.clipGap / 2)]
        body.addChild(pin)
        models.append(pin)
        if light.components[ImageBasedLightComponent.self] != nil {
            pin.components.set(ImageBasedLightReceiverComponent(imageBasedLight: light))
        }
        for cx in [S.volumeKeys.firstCentreX, S.volumeKeys.secondCentreX] {
            let vk = M.volumeKey(centreX: cx)
            volumeKeys.append(model("volumeKey", vk, parts: vk.nano6KeyParts(side: .top)))
            volumeRings.append(model("volumeKeyRing", M.volumeKeyRing(centreX: cx)))
        }
        let sk = M.sleepKey()
        sleepKey = model("sleepKey", sk, parts: sk.nano6KeyParts(side: .top))
        sleepRing = model("sleepKeyRing", M.sleepKeyRing())
        let tng = M.dockTongue()
        ports = [model("dockSlot", M.dockSlot()),
                 model("dockTongue", tng, parts: tng.nano6KeyParts(side: .bottom)),
                 model("dockContacts", M.dockContacts())]

        guard mode == .normal else {
            let alu = UnlitMaterial(color: .init(red: 1, green: 0, blue: 0, alpha: 1), applyPostProcessToneMap: false)
            let other = UnlitMaterial(color: mode == .silhouette ? .white : .init(red: 0, green: 0, blue: 1, alpha: 1),
                                      applyPostProcessToneMap: false)
            for m in models {
                let isAlu = mode == .materials && ([shell, clip, bracket, lip, pin, sleepKey] + volumeKeys).contains { $0 === m }
                let count: Int
                if m === shell { count = Nano6ShellPart.allCases.count }
                else if m === glass { count = 2 }
                else if m === clip { count = Nano6ClipPart.allCases.count }
                else if m === sleepKey || volumeKeys.contains(where: { $0 === m }) || m === ports[1] {
                    count = Nano6KeyPart.allCases.count
                } else { count = 1 }
                m.model?.materials = Array(repeating: isAlu ? alu : other, count: count)
            }
            cover.isEnabled = false
            return
        }
        // Cover glass: a clear glossy coat that shows the studio as the body turns.
        var cg = PhysicallyBasedMaterial()
        cg.baseColor = .init(tint: .black)
        cg.metallic = 0.0
        cg.roughness = 0.19
        cg.specular = 0.1
        cg.blending = .transparent(opacity: .init(floatLiteral: Self.coverOpacity))
        cover.model?.materials = [cg]
        // The seam where the glass meets the aluminium: a thin dark ring.
        gasket.model?.materials = [Self.plain(CGColor(srgbRed: 0.03, green: 0.03, blue: 0.035, alpha: 1), roughness: 0.7)]
        setDisplay(nil)
    }

    // MARK: Materials

    private static func plain(_ c: CGColor, metallic: Float = 0, roughness: Float) -> PhysicallyBasedMaterial {
        var m = PhysicallyBasedMaterial()
        m.baseColor = .init(tint: Self.color(c))
        m.metallic = .init(floatLiteral: metallic)
        m.roughness = .init(floatLiteral: roughness)
        return m
    }

    private static func textured(_ t: TextureResource?, fallback: CGColor = CGColor(gray: 0.22, alpha: 1),
                                 metallic: Float = 0, roughness: Float) -> PhysicallyBasedMaterial {
        var m = PhysicallyBasedMaterial()
        if let t { m.baseColor = .init(tint: .white, texture: .init(t)) }
        else { m.baseColor = .init(tint: Self.color(fallback)) }
        m.metallic = .init(floatLiteral: metallic)
        m.roughness = .init(floatLiteral: roughness)
        return m
    }

    private func aluminium(_ base: CGColor, metallic: Float, roughness: Float, texture: TextureResource? = nil,
                           grainy: Bool = true) -> PhysicallyBasedMaterial {
        var m = PhysicallyBasedMaterial()
        if let texture { m.baseColor = .init(tint: Self.color(base), texture: .init(texture)) }
        else { m.baseColor = .init(tint: Self.color(base)) }
        m.metallic = .init(floatLiteral: metallic)
        m.roughness = .init(floatLiteral: roughness)
        if grainy, let grain { m.normal = .init(texture: .init(grain)) }
        return m
    }

    #if canImport(UIKit)
    static func color(_ c: CGColor) -> UIColor { UIColor(cgColor: c) }
    #else
    static func color(_ c: CGColor) -> NSColor { NSColor(cgColor: c) ?? .black }
    #endif

    /// The colour c scaled by k in linear light (clamped to sRGB): lights a base colour
    /// above the sampled anodised tone before a ≤ 1 shade map takes it back down.
    private static func scaled(_ c: CGColor, _ k: Double) -> CGColor {
        guard let comps = c.components, comps.count >= 3 else { return c }
        func enc(_ v: Double) -> CGFloat {
            let x = min(1, max(0, v))
            return CGFloat(x <= 0.0031308 ? 12.92 * x : 1.055 * pow(x, 1 / 2.4) - 0.055)
        }
        func lin(_ v: CGFloat) -> Double {
            let x = Double(v)
            return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
        }
        return CGColor(srgbRed: enc(lin(comps[0]) * k), green: enc(lin(comps[1]) * k), blue: enc(lin(comps[2]) * k),
                       alpha: 1)
    }

    // MARK: State

    func place(camera c: Nano6BodyCamera) {
        let p = SIMD3(Float(c.position.x), Float(c.position.y), Float(c.position.z))
        guard camera.position != p else { return }
        camera.position = p
        if var pc = camera.components[PerspectiveCameraComponent.self] {
            pc.near = max(1, p.z - 80)
            pc.far = p.z + 80
            camera.components.set(pc)
        }
        onChange?()
    }

    /// For the Mac tools: the camera at distance on the axis, field of view fov.
    func place(distance: Float, fov: Float) {
        camera.position = [0, 0, distance]
        camera.components.set(PerspectiveCameraComponent(near: max(1, distance - 80), far: distance + 80,
                                                         fieldOfViewInDegrees: fov, fieldOfViewOrientation: .vertical))
    }

    func apply(color c: Nano6BodyColor) {
        color = c
        guard mode == .normal else { return }
        let side = c.base.cgColor
        let alu = { (metallic: Float, roughness: Float) in self.aluminium(side, metallic: metallic, roughness: roughness) }
        // By Nano6ShellPart: blasted, rim, back, front, dock chamfer, dock recess, jack
        // cavity, jack ring.
        let backMat = aluminium(Self.scaled(side, Self.backLift), metallic: Self.aluminiumMetallic,
                                roughness: Self.aluminiumRoughness, texture: backShadeTex, grainy: false)
        let frontMat = aluminium(Self.scaled(side, Self.frontLift), metallic: Self.aluminiumMetallic,
                                 roughness: Self.aluminiumRoughness, texture: frontShadeTex, grainy: false)
        let chamfer = aluminium(Self.scaled(side, 1.25), metallic: 0.5, roughness: 0.32)
        // The dock's recess: black plastic (Apple's connector picture), a little sheen.
        var recess = Self.textured(recessTex, metallic: 0, roughness: 0.7)
        recess.specular = 0.08
        // The jack's bore: the white sleeve's wall lit at the top, dark below.
        var cavity = Self.textured(cavityTex, metallic: 0, roughness: 0.9)
        cavity.specular = 0.0
        // The jack's ring: white plastic (Apple's hero picture), not the body's metal.
        var jackRing = Self.plain(CGColor(srgbRed: 0.56, green: 0.57, blue: 0.58, alpha: 1), roughness: 0.5)
        jackRing.specular = 0.35
        shell.model?.materials = [alu(Self.aluminiumMetallic, Self.aluminiumRoughness),
                                  alu(Self.rimMetallic, Self.rimRoughness),
                                  backMat, frontMat, chamfer, recess, cavity, jackRing]
        // The clip: its rim the body's blasted aluminium, its outer face graded like the back.
        let clipFace = aluminium(Self.scaled(side, Self.clipLift), metallic: Self.aluminiumMetallic,
                                 roughness: Self.aluminiumRoughness, texture: clipShadeTex, grainy: false)
        clip.model?.materials = [alu(Self.aluminiumMetallic, Self.aluminiumRoughness), clipFace]
        // The bracket in the gap sits in shadow: the body colour well down.
        bracket.model?.materials = [aluminium(Self.scaled(side, 0.55), metallic: Self.aluminiumMetallic, roughness: 0.5,
                                              grainy: false)]
        lip.model?.materials = bracket.model?.materials ?? []
        pin.model?.materials = [Self.plain(CGColor(gray: 0.45, alpha: 1), metallic: 0.84, roughness: 0.29)]
        // The keys: satin neutral-silver faces (the volume keys with their "−" and "+"
        // engraved) and polished rolled edges.
        for (i, k) in volumeKeys.enumerated() {
            var face = Self.textured(i < volumeKeyTex.count ? volumeKeyTex[i] : nil, fallback: CGColor(gray: 0.68, alpha: 1),
                                     metallic: Self.keyFaceMetallic, roughness: Self.keyFaceRoughness)
            face.specular = 0.45
            let edge = Self.plain(Self.keyEdge, metallic: 0.92, roughness: 0.18)
            k.model?.materials = [face, edge]
        }
        var sleepFace = Self.textured(sleepKeyTex, fallback: CGColor(gray: 0.68, alpha: 1),
                                      metallic: Self.keyFaceMetallic, roughness: Self.keyFaceRoughness)
        sleepFace.specular = 0.45
        sleepKey.model?.materials = [sleepFace, Self.plain(Self.keyEdge, metallic: 0.92, roughness: 0.18)]
        // The key slots: near black, with little reflection of their own.
        let dark = CGColor(srgbRed: 0.02, green: 0.02, blue: 0.022, alpha: 1)
        var ring = Self.plain(dark, roughness: 0.85)
        ring.specular = 0.08
        for r in volumeRings + [sleepRing] { r.model?.materials = [ring] }
        // Glass: black print under a dark coat (nano 7's black front), its eased edge glossier.
        var top = PhysicallyBasedMaterial()
        top.baseColor = .init(tint: Self.color(Self.scaled(c.glass.cgColor, 0.25)))
        top.metallic = 0.0
        top.roughness = 1.0
        top.specular = 0.0
        top.clearcoat = .init(floatLiteral: Self.blackGlassClearcoat)
        top.clearcoatRoughness = .init(floatLiteral: Self.glassClearcoatRoughness)
        var edge = PhysicallyBasedMaterial()
        edge.baseColor = .init(tint: Self.color(c.glass.cgColor))
        edge.metallic = 0.0
        edge.roughness = 0.1
        edge.specular = 0.8
        edge.clearcoat = .init(floatLiteral: 1.0)
        edge.clearcoatRoughness = .init(floatLiteral: Self.glassClearcoatRoughness)
        glass.model?.materials = [top, edge]
        // The bottom ports (Apple's 2010 pictures): the black socket, the pale tongue and
        // its 30 dark contacts, fine ticks across the light bar.
        var slot = Self.plain(CGColor(srgbRed: 0.045, green: 0.045, blue: 0.048, alpha: 1), roughness: 0.85)
        slot.specular = 0.0
        var tongueFace = Self.textured(tongueTex, fallback: CGColor(srgbRed: 0.40, green: 0.41, blue: 0.43, alpha: 1),
                                       metallic: 0, roughness: 0.72)
        tongueFace.specular = 0.12
        let tongueEdge = Self.plain(CGColor(srgbRed: 0.30, green: 0.31, blue: 0.33, alpha: 1), roughness: 0.62)
        var contacts = Self.plain(CGColor(srgbRed: 0.16, green: 0.16, blue: 0.17, alpha: 1), roughness: 0.5)
        contacts.specular = 0.3
        ports[0].model?.materials = [slot]
        ports[1].model?.materials = [tongueFace, tongueEdge]
        ports[2].model?.materials = [contacts]
        onChange?()
    }

    func apply(orbit o: Nano7Orbit) {
        body.orientation = simd_quatf(angle: Float(o.yaw * .pi / 180), axis: [0, 1, 0])
            * simd_quatf(angle: Float(-o.pitch * .pi / 180), axis: [1, 0, 0])
        coverShows(turn: o.isFront ? 0 : max(abs(o.yaw), abs(o.pitch)))
        onChange?()
    }

    /// The cover glass's sheen over the 3D display grows in over the first 25° of a turn.
    func coverShows(turn degrees: Double) {
        guard mode == .normal else { return }
        let a = Float(min(1, max(0, (degrees - 2) / 23)))
        cover.isEnabled = a > 0
        cover.components.set(OpacityComponent(opacity: a * a * (3 - 2 * a)))
    }

    /// The reflections move with the tilt: the studio turns a little (at most 14° and 10°).
    func apply(tilt t: Nano7Tilt) {
        let yaw = Float(t.x * 14 * .pi / 180), pitch = Float(t.y * 10 * .pi / 180)
        light.orientation = simd_quatf(angle: yaw, axis: [0, 1, 0]) * simd_quatf(angle: pitch, axis: [1, 0, 0])
        onChange?()
    }

    /// Sleep/Wake pressed: the key sinks 0.2 mm into its slot (its rise is 0.5).
    func apply(sleepPressed: Bool) {
        sleepKey.position.y = sleepPressed ? -0.2 : 0
        onChange?()
    }

    /// A volume key pressed: the key sinks 0.2 mm into its slot (its rise is
    /// 0.5). The keys are in the order "−" then "+".
    func apply(volumePressed index: Int, _ pressed: Bool) {
        guard volumeKeys.indices.contains(index) else { return }
        volumeKeys[index].position.y = pressed ? -0.2 : 0
        onChange?()
    }

    /// The 3D display shows the image or black, as it is: unlit, outside the tone mapping.
    private(set) var displayImage: CGImage?

    /// Takes the body out of this renderer for another scene (AR), lit by the
    /// same studio. Returns the light, which must go into that scene too.
    func detachBody() -> Entity {
        renderer.entities.remove(body)
        renderer.entities.remove(light)
        body.removeFromParent()
        return light
    }

    /// The display's face in the body's own units.
    var displayBounds: BoundingBox { display.visualBounds(relativeTo: body) }

    func setDisplay(_ image: CGImage?) {
        guard mode == .normal else { return }
        displayImage = image
        var m = UnlitMaterial(applyPostProcessToneMap: false)
        if let image, let t = try? TextureResource(image: image, options: .init(semantic: .color)) {
            m.color = .init(tint: .white, texture: .init(t))
        } else {
            m.color = .init(tint: .black)
        }
        display.model?.materials = [m]
        onChange?()
    }

    // MARK: Drawing

    /// Draws the body into the texture (a render target; the colours come out in Display P3).
    func render(to texture: MTLTexture, after: [RealityRenderer.MetalEventAction] = [],
                onComplete: (@Sendable (RealityRenderer) -> Void)? = nil) throws {
        let output = try RealityRenderer.CameraOutput(.singleProjection(colorTexture: texture))
        try renderer.updateAndRender(deltaTime: 0, cameraOutput: output, onComplete: onComplete, actionsAfterRender: after)
    }

    // MARK: Drawn-in looks

    private static func texture(_ image: CGImage) -> TextureResource? {
        try? TextureResource(image: image, options: .init(semantic: .color))
    }

    private static func context(_ w: Int, _ h: Int) -> CGContext {
        CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    }

    /// A picture made pixel by pixel: f(x, y) gives sRGB 0...1 for column x, row y
    /// (row 0 at the top, texture v = 0).
    private static func pixels(_ w: Int, _ h: Int, _ f: (Int, Int) -> (Double, Double, Double)) -> CGImage {
        let g = context(w, h)
        let data = g.data!.assumingMemoryBound(to: UInt8.self)
        let row = g.bytesPerRow
        for y in 0..<h {
            for x in 0..<w {
                let c = f(x, y), o = y * row + x * 4
                data[o] = UInt8(max(0, min(1, c.0)) * 255); data[o + 1] = UInt8(max(0, min(1, c.1)) * 255)
                data[o + 2] = UInt8(max(0, min(1, c.2)) * 255); data[o + 3] = 255
            }
        }
        return g.makeImage()!
    }

    private static func srgb(_ lin: Double) -> Double {
        let v = min(1, max(0, lin))
        return v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055
    }

    /// The narrow strips above and below the glass take the front grade.
    static func frontShadeImage() -> CGImage {
        verticalGrade(top: 1, bottom: frontNearGlass / frontLift)
    }

    /// A face graded top to bottom: top (1) to bottom (linear factors, eased like
    /// Nano7BodyScene.backGradient).
    private static func verticalGrade(top: Double, bottom: Double) -> CGImage {
        pixels(4, 256) { _, y in
            let t = (Double(y) + 0.5) / 256
            let s = t * t * (3 - 2 * t) * 0.5 + t * 0.5
            let g = srgb(top + (bottom - top) * s)
            return (g, g, g)
        }
    }

    /// The studio casts no contact shadows. Mask the footprint of the clip on
    /// the back, fading out across the 2.05 mm air gap at its rounded edge.
    static func backShadeImage() -> CGImage {
        typealias S = Nano6BodySpec
        return pixels(512, 512) { x, y in
            let t = (Double(y) + 0.5) / 512
            let dx = abs((Double(x) + 0.5) / 256 - 1) * Nano6Profile.faceHalfWidth - S.clipWidth / 2 + S.clipCorner
            let dy = abs(t * 2 - 1) * Nano6Profile.faceHalfHeight - S.clipHeight / 2 + S.clipCorner
            let distance = hypot(max(dx, 0), max(dy, 0)) - S.clipCorner
            let visibility = 0.18 + 0.82 / (1 + exp(-3 * distance / S.clipGap))
            let g = srgb((1 + (backBottom - 1) * t) * visibility)
            return (g, g, g)
        }
    }

    /// The teardown shows a single centred mark, roughly a third of the plate.
    /// Use the platform glyph. Back view looks down +z, so reverse texture x.
    static func clipShadeImage() -> CGImage {
        let g = context(1024, 1024)
        g.draw(verticalGrade(top: 1, bottom: clipBottom), in: CGRect(x: 0, y: 0, width: 1024, height: 1024))
        let font = CTFontCreateWithName("Helvetica" as CFString, 400, nil)
        var ch: UniChar = 0xf8ff, glyph: CGGlyph = 0
        if CTFontGetGlyphsForCharacters(font, &ch, &glyph, 1),
           let mark = CTFontCreatePathForGlyph(font, glyph, nil) {
            let box = mark.boundingBoxOfPath
            let k = 348 / box.width
            g.translateBy(x: 512, y: 512)
            g.scaleBy(x: -k, y: k)
            g.translateBy(x: -box.midX, y: -box.midY)
            g.addPath(mark)
            g.setFillColor(gray: 0.25, alpha: 0.44)
            g.fillPath()
        }
        return g.makeImage()!
    }

    /// The dock connector's black plastic insert: one image for the recess's wall and
    /// floor (Core carveDock). v 0...0.25 is the wall, from the chamfer's foot down;
    /// v 0.5...1 is the floor, u across its length and v from the front edge (0.5) to
    /// the back edge (1). Apple's connector picture: charcoal (55...95), a little
    /// lighter along the front edge, with four small light ticks at the corners.
    static func recessImage() -> CGImage {
        let d = Nano6BodySpec.dock
        let hl = d.recessLength / 2, hw = d.recessHeight / 2
        return pixels(512, 256) { x, y in
            let v = (Double(y) + 0.5) / 256
            var g: Double
            if v < 0.25 {
                g = 0.11 + 0.06 * (v / 0.25)
            } else if v < 0.5 {
                g = 0.17
            } else {
                let u = (Double(x) + 0.5) / 512
                let px = (u - 0.5) * 2 * hl, pz = (0.5 - (v - 0.5) * 2) * 2 * hw
                g = 0.15 + 0.02 * (pz / hw)
                // The insert's rounded edge: lighter at the front, darker at the back.
                if pz > hw - 0.4 { g += 0.015 * (1 - (hw - pz) / 0.4) }
                if pz < -hw + 0.3 { g -= 0.02 * (1 - (hw + pz) / 0.3) }
                // The four corner ticks: 0.22 mm wide, 0.8 mm long, 0.6 mm in from the
                // side wall, running in from the front and back edges.
                let across = abs(abs(px) - (hl - 0.6))
                let along = hw - abs(pz)
                if along > 0.15 && along < 0.95 {
                    g += 0.16 * min(1, max(0, (0.11 - across) / 0.04 + 0.5))
                }
            }
            return (g, g, g * 1.03)
        }
    }

    /// The headphone jack's cavity by texture v (Core carveJack). Apple's hero picture
    /// shows a white plastic sleeve: its outer wall (v 0.05...0.20) and its inner wall
    /// (v 0.55...0.95) catch the light and fall off with depth, the shelf between them
    /// (v 0.25...0.45) sits in shadow, and the floor (v 1) is black: straight on, the
    /// hole reads black inside a thin light ring.
    static func cavityImage() -> CGImage {
        pixels(4, 256) { _, y in
            let t = (Double(y) + 0.5) / 256
            let g: Double
            if t < 0.225 { g = 0.62 - 0.22 * (t / 0.225) }
            else if t < 0.49 { g = 0.13 - 0.02 * ((t - 0.225) / 0.265) }
            else if t < 0.975 { g = 0.36 - 0.20 * ((t - 0.49) / 0.485) }
            else { g = 0.012 }
            return (g, g, g * 1.02)
        }
    }

    /// The dock connector's tongue (Core dockTongue's texture): pale grey, a shade
    /// darker at its sides towards the back.
    static func tongueImage() -> CGImage {
        pixels(4, 128) { _, y in
            let v = (Double(y) + 0.5) / 128
            let g: Double
            if v < 0.045 || v > 0.955 { g = 0.27 }
            else { g = 0.39 + 0.05 * v }
            return (g, g, g * 1.03)
        }
    }

    /// A volume key's face (texture u along x, v across from the back 0 to the front 1):
    /// neutral silver, a touch darker towards the back, with the engraved "−" or "+"
    /// (a 0.22 mm line 1.9 mm long, half a key's diameter).
    static func volumeKeyImage(plus: Bool) -> CGImage {
        let size = 256
        let half = Double(size) / 2
        let px = Nano6BodySpec.volumeKeys.diameter / Double(size)
        let arm = 0.95 / px, width = 0.11 / px, feather = 0.7
        return pixels(size, size) { x, y in
            let dx = Double(x) + 0.5 - half, dy = Double(y) + 0.5 - half
            let t = (Double(y) + 0.5) / Double(size)
            let base = 0.23 + 0.14 * t
            func bar(_ hx: Double, _ hy: Double) -> Double {
                let d = max(abs(dx) - hx, abs(dy) - hy)
                return min(1, max(0, 0.5 - d / feather))
            }
            var cover = bar(arm, width)
            if plus { cover = max(cover, bar(width, arm)) }
            // The lower bevel of a stamped mark catches the studio light.
            let lower = max(abs(dx) - arm, abs(dy - 1.8) - width)
            let lip = min(1, max(0, 0.5 - lower / feather)) * (1 - cover)
            let g = base * (1 - 0.78 * cover) + 0.22 * lip
            return (g, g, g)
        }
    }

    /// The Sleep/Wake key's face: the same satin silver, without a mark.
    static func sleepKeyImage() -> CGImage {
        pixels(4, 128) { _, y in
            let t = (Double(y) + 0.5) / 128
            let g = 0.23 + 0.14 * t
            return (g, g, g)
        }
    }
}
