import CoreGraphics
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

// The RealityKit scene of the nano 7 body (docs/NANO7-PHONE-SKIN.md, "階段 E").
//
// Geometry: Core `Nano7BodyMeshes`, handed over as `MeshDescriptor`s
// (Nano7BodyRealityMesh.swift). Materials: `PhysicallyBasedMaterial` with the
// numbers read from Apple's own product USDZ files (anodised aluminium metallic 0.69,
// roughness 0.405, a fine-grain normal map; cover glass a dark base under a 0.25
// clear coat). Light: image-based only, as AR Quick Look lights those files: a soft
// photo studio drawn here as a floating-point environment (large soft boxes and thin
// strips, after three.js RoomEnvironment), no photo or third-party HDR file. Tone
// mapping is RealityKit's, on; the 3D display shows the captured screen unlit and
// outside the tone mapping.
//
// Drawn by `RealityRenderer` into a texture the caller gives, only when asked
// (`render(to:)`): a still body costs no frames. Only RealityKit, Metal and Core
// Graphics, so the same file renders on the Mac for the photo comparisons
// (run/nano7-phone-e/tools/render).

/// What the scene draws: the body, or flat masks for measuring against photos.
enum Nano7SceneMode: Sendable {
    case normal
    /// Everything white on black: the silhouette.
    case silhouette
    /// Aluminium red, the rest blue: where to measure the aluminium's colour.
    case materials
}

/// The body built in millimetres, origin at its centre, facing +z.
@MainActor
final class Nano7BodyScene {
    let renderer: RealityRenderer
    let camera = Entity()
    /// The body; its orientation is the turn (`apply(orbit:)`).
    let body = Entity()
    let mode: Nano7SceneMode
    /// Called whenever the picture changed and should be drawn again.
    var onChange: (() -> Void)?

    private let light = Entity()
    private var color = Nano7BodyColor.named(nil)
    private var homePressed = false
    private var keyShade: CGFloat = 1
    private let sideKeyPivot = Entity()
    private let homeKeyNode = Entity()
    private var models: [ModelEntity] = []
    private var shell = ModelEntity(), glass = ModelEntity(), sideKey = ModelEntity(), sleepKey = ModelEntity()
    private var homeKey = ModelEntity(), homeGap = ModelEntity(), window = ModelEntity(), display = ModelEntity()
    private var cover = ModelEntity()
    private var chamfers: [ModelEntity] = []
    private let grain: TextureResource?
    private let sideMarks: TextureResource?
    private let pocketOcclusion: TextureResource?
    private let pocketShade: TextureResource?
    private let sleepShade: TextureResource?
    private let sleepEdgeShade: TextureResource?
    private let backShade: TextureResource?

    init(mode: Nano7SceneMode = .normal) {
        self.mode = mode
        // RealityRenderer only fails without a Metal device; the app needs one anyway.
        renderer = try! RealityRenderer()
        renderer.cameraSettings.colorBackground = .color(CGColor(gray: 0, alpha: 1))
        renderer.cameraSettings.antialiasing = .multisample4X
        renderer.cameraSettings.isToneMappingEnabled = mode == .normal
        camera.components.set(PerspectiveCameraComponent(near: 10, far: 5000,
                                                         fieldOfViewInDegrees: Float(Nano7BodyCamera.fieldOfView),
                                                         fieldOfViewOrientation: .vertical))
        renderer.entities.append(camera)
        renderer.activeCamera = camera
        renderer.entities.append(body)
        if mode == .normal {
            grain = try? TextureResource(image: Self.grainNormalMap(), options: .init(semantic: .normal))
            sideMarks = try? TextureResource(image: Self.sideKeyMarks(), options: .init(semantic: .color))
            pocketOcclusion = try? TextureResource(image: Self.pocketOcclusion(), options: .init(semantic: .raw))
            pocketShade = try? TextureResource(image: Self.pocketShade(), options: .init(semantic: .color))
            sleepShade = try? TextureResource(image: Self.sleepKeyShade(), options: .init(semantic: .color))
            sleepEdgeShade = try? TextureResource(image: Self.sleepSlotShade(), options: .init(semantic: .color))
            backShade = try? TextureResource(image: Self.backGradient(), options: .init(semantic: .color))
            if let env = try? EnvironmentResource(equirectangular: Self.studio()) {
                light.components.set(ImageBasedLightComponent(source: .single(env), intensityExponent: Self.exposure))
            }
            renderer.entities.append(light)
        } else {
            grain = nil
            sideMarks = nil
            pocketOcclusion = nil
            pocketShade = nil
            sleepShade = nil
            sleepEdgeShade = nil
            backShade = nil
        }
        build()
        apply(tilt: Nano7Tilt())
        apply(color: color)
    }

    // MARK: Look (docs 階段 E: the numbers and where they come from)

    /// The environment's brightness, as a power of two (ImageBasedLightComponent).
    static let exposure: Float = 1.0
    /// Anodised aluminium (Apple's iPhone 17 USDZ: metallic texture mean 0.692,
    /// roughness 0.405).
    static let aluminiumMetallic: Float = 0.69
    static let aluminiumRoughness: Float = 0.405
    /// The ends' round-over, a little polished (Apple's photos: a clean bright line).
    static let rimMetallic: Float = 0.85
    static let rimRoughness: Float = 0.2
    /// Cover glass over a print (Apple's USDZ cover glass: clear coat 0.25, clear-coat
    /// roughness 0.05).
    static let glassClearcoat: Float = 0.25
    static let glassClearcoatRoughness: Float = 0.05
    /// Black glass: Apple's photos keep it black at every angle; the coat's
    /// reflection of the studio's front box held down.
    static let blackGlassClearcoat: Float = 0.08
    /// White glass's print, held to Apple's 2012 front pictures (239–243 of 255).
    static let whiteGlassShade: Float = 0.56
    /// The back face's top-to-bottom light (docs 階段 F): Apple's back pictures fall by
    /// about 14 L* from top to bottom; the studio's box gives a flat face almost none at
    /// the camera's distance, so the face's colour is graded: `backTop` at the top,
    /// `backBottom` at the bottom (linear factors on its base colour). Body polish: twice
    /// the phase F grade (0.86 to 0.5), the mean kept about the same.
    static let backTop: Double = 0.95, backBottom: Double = 0.3

    // MARK: Building

    private func build() {
        typealias M = Nano7BodyMeshes
        typealias S = Nano7BodySpec
        func model(_ name: String, _ mesh: Nano7Mesh, parts: [UInt32]? = nil, into parent: Entity? = nil) -> ModelEntity {
            let r = try! MeshResource.generate(from: [mesh.meshDescriptor(name: name, parts: parts)])
            let m = ModelEntity(mesh: r, materials: [])
            m.name = name
            (parent ?? body).addChild(m)
            models.append(m)
            if let ibl = light.components[ImageBasedLightComponent.self].map({ _ in light }) {
                m.components.set(ImageBasedLightReceiverComponent(imageBasedLight: ibl))
            }
            return m
        }
        let s = M.shell()
        shell = model("shell", s, parts: s.shellParts())
        let g = M.glass()
        glass = model("glass", g, parts: g.glassParts())
        let gasket = model("glassGasket", M.glassGasket())
        let dc = S.displayCentre
        let mask = model("mask", M.flatRoundRect(cx: dc.x, cy: dc.y, hx: S.maskWidth / 2, hy: S.maskHeight / 2, r: 0.5,
                                                 z: S.glassTop + 0.003))
        display = model("display", M.flatRoundRect(cx: dc.x, cy: dc.y, hx: S.displayWidth / 2, hy: S.displayHeight / 2, r: 0,
                                                   z: Nano7BodyCamera.displayZ))
        // The cover glass over the 3D display: only its reflection shows. Seen only while the
        // body turns; facing front the live SwiftUI screen covers it.
        cover = model("cover", M.flatRoundRect(cx: dc.x, cy: dc.y, hx: S.displayWidth / 2, hy: S.displayHeight / 2, r: 0,
                                               z: Nano7BodyCamera.displayZ + 0.004))
        cover.components.set(OpacityComponent(opacity: 0))
        cover.isEnabled = false
        homeGap = model("homeGap", M.homeGap())
        body.addChild(homeKeyNode)
        homeKey = model("homeKey", M.homeKey(), into: homeKeyNode)
        // The side key turns about its middle when a volume key is pressed.
        let k = S.sideKey
        let pivot = SIMD3(Float(-S.width / 2), Float(S.height / 2 - (k.start + k.end) / 2), 0)
        sideKeyPivot.position = pivot
        body.addChild(sideKeyPivot)
        let sk = M.sideKey()
        sideKey = model("sideKey", sk, parts: sk.sideKeyParts(), into: sideKeyPivot)
        sideKey.position = -pivot
        let sideSlot = model("sideKeySlot", M.sideKeySlot())
        sleepKey = model("sleepKey", M.sleepKey())
        let sleepSlot = model("sleepKeySlot", M.sleepKeySlot())
        chamfers = [model("sideKeyChamfer", M.sideKeyChamfer()), model("sleepKeyChamfer", M.sleepKeyChamfer())]
        let tongue = model("lightningTongue", M.lightningTongue())
        let contacts = model("lightningContacts", M.lightningContacts())
        window = model("antennaWindow", M.antennaWindow())

        guard mode == .normal else {
            let alu = UnlitMaterial(color: .init(red: 1, green: 0, blue: 0, alpha: 1), applyPostProcessToneMap: false)
            let other = UnlitMaterial(color: mode == .silhouette ? .white : .init(red: 0, green: 0, blue: 1, alpha: 1),
                                      applyPostProcessToneMap: false)
            for m in models {
                let isAlu = mode == .materials && ([shell, sideKey, sleepKey] + chamfers).contains { $0 === m }
                let count = m === shell ? Nano7ShellPart.allCases.count : m === glass ? 2
                    : m === sideKey ? Nano7SideKeyPart.allCases.count : 1
                m.model?.materials = Array(repeating: isAlu ? alu : other, count: count)
            }
            // The cover glass is see-through: no silhouette of its own.
            cover.isEnabled = false
            return
        }
        mask.model?.materials = [Self.glass(tint: CGColor(srgbRed: 0.015, green: 0.015, blue: 0.017, alpha: 1), black: true)]
        sideSlot.model?.materials = [Self.plain(CGColor(srgbRed: 0.02, green: 0.02, blue: 0.022, alpha: 1), roughness: 0.8)]
        // The sleep key's slot: darker along its edge towards the back (Apple's 2012 top-end
        // pictures: the slot's upper edge in shadow, its lower edge a thin light line).
        var ss = Self.textured(Self.sleepSlotShade(), roughness: 0.8)
        ss.baseColor.tint = Self.color(CGColor(srgbRed: 0.02, green: 0.02, blue: 0.022, alpha: 1))
        sleepSlot.model?.materials = [ss]
        // The Lightning tongue (body polish 2): a pale insert with round ends, set back in
        // a near-black cavity (Apple's 2012 bottom picture; the iPhone SE model on
        // apple.com keeps its cavity near black, 0.005, and its walls matte black); its
        // contacts thin bronze ticks, darker than the insert (Apple's picture, iFixit).
        var t = Self.textured(Self.tongueImage(), metallic: 0.0, roughness: 0.55)
        t.specular = 0.3
        tongue.model?.materials = [t]
        contacts.model?.materials = [Self.plain(CGColor(srgbRed: 0.36, green: 0.28, blue: 0.19, alpha: 1), metallic: 0.7, roughness: 0.45)]
        gasket.model?.materials = [Self.plain(CGColor(srgbRed: 0.03, green: 0.03, blue: 0.035, alpha: 1), roughness: 0.7)]
        // Cover glass: clear, a glossy coat that shows the studio as the body turns.
        var c = PhysicallyBasedMaterial()
        c.baseColor = .init(tint: .black)
        c.metallic = 0.0
        c.roughness = 0.05
        c.specular = 0.3
        c.blending = .transparent(opacity: .init(floatLiteral: Self.coverOpacity))
        cover.model?.materials = [c]
        setDisplay(nil)
    }

    /// The cover glass's opacity over the 3D display (its reflection is what shows).
    static let coverOpacity: Float = 0.06

    private static func plain(_ c: CGColor, metallic: Float = 0, roughness: Float) -> PhysicallyBasedMaterial {
        var m = PhysicallyBasedMaterial()
        m.baseColor = .init(tint: Self.color(c))
        m.metallic = .init(floatLiteral: metallic)
        m.roughness = .init(floatLiteral: roughness)
        return m
    }

    private static func textured(_ image: CGImage, metallic: Float = 0, roughness: Float) -> PhysicallyBasedMaterial {
        var m = PhysicallyBasedMaterial()
        if let t = try? TextureResource(image: image, options: .init(semantic: .color)) {
            m.baseColor = .init(tint: .white, texture: .init(t))
        }
        m.metallic = .init(floatLiteral: metallic)
        m.roughness = .init(floatLiteral: roughness)
        return m
    }

    /// A print under cover glass: the print's colour, matte, under a glossy clear coat
    /// (no base reflection of its own).
    private static func glass(tint: CGColor, black: Bool) -> PhysicallyBasedMaterial {
        var m = PhysicallyBasedMaterial()
        m.baseColor = .init(tint: Self.color(tint))
        m.metallic = 0.0
        m.roughness = black ? 1.0 : 0.5
        m.specular = .init(floatLiteral: black ? 0 : 0.3)
        m.clearcoat = .init(floatLiteral: black ? Self.blackGlassClearcoat : Self.glassClearcoat)
        m.clearcoatRoughness = .init(floatLiteral: Self.glassClearcoatRoughness)
        return m
    }

    private func aluminium(_ base: CGColor, metallic: Float, roughness: Float, marks: TextureResource? = nil,
                           grainy: Bool = true) -> PhysicallyBasedMaterial {
        var m = PhysicallyBasedMaterial()
        if let marks { m.baseColor = .init(tint: Self.color(base), texture: .init(marks)) }
        else { m.baseColor = .init(tint: Self.color(base)) }
        m.metallic = .init(floatLiteral: metallic)
        m.roughness = .init(floatLiteral: roughness)
        if grainy, let grain { m.normal = .init(texture: .init(grain)) }
        return m
    }

    #if canImport(UIKit)
    private static func color(_ c: CGColor) -> UIColor { UIColor(cgColor: c) }
    #else
    private static func color(_ c: CGColor) -> NSColor { NSColor(cgColor: c) ?? .black }
    #endif

    // MARK: State

    func place(camera c: Nano7BodyCamera) {
        let p = SIMD3(Float(c.position.x), Float(c.position.y), Float(c.position.z))
        guard camera.position != p else { return }
        camera.position = p
        // Depth precision: the body is a few millimetres deep at hundreds of millimetres.
        if var pc = camera.components[PerspectiveCameraComponent.self] {
            pc.near = max(1, p.z - 80)
            pc.far = p.z + 80
            camera.components.set(pc)
        }
        onChange?()
    }

    /// For the Mac tools: the camera at `distance` on the axis, field of view `fov`.
    func place(distance: Float, fov: Float) {
        camera.position = [0, 0, distance]
        camera.components.set(PerspectiveCameraComponent(near: max(1, distance - 80), far: distance + 80,
                                                         fieldOfViewInDegrees: fov, fieldOfViewOrientation: .vertical))
    }

    func apply(color c: Nano7BodyColor) {
        color = c
        guard mode == .normal else { return }
        let base = c.base.cgColor
        // The sides, ends and keys: `frontLift` times the back's base (linear).
        let lift = c.frontLift
        func lin(_ v: UInt8) -> Double { let x = Double(v) / 255; return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4) }
        func srgb(_ x: Double) -> CGFloat { let v = min(1, x); return CGFloat(v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055) }
        let side = CGColor(srgbRed: srgb(lin(c.base.r) * lift), green: srgb(lin(c.base.g) * lift), blue: srgb(lin(c.base.b) * lift), alpha: 1)
        // By `Nano7ShellPart`: blasted, rim, Lightning chamfer, cavity, back, jack chamfer.
        var back = PhysicallyBasedMaterial()
        if let backShade { back.baseColor = .init(tint: Self.color(base), texture: .init(backShade)) }
        back.metallic = .init(floatLiteral: Self.aluminiumMetallic)
        back.roughness = .init(floatLiteral: Self.aluminiumRoughness)
        // No specular: the studio's front box would light the floor grey.
        var cavity = Self.textured(Self.cavityImage(), roughness: 0.9)
        cavity.specular = 0.0
        shell.model?.materials = [aluminium(side, metallic: Self.aluminiumMetallic, roughness: Self.aluminiumRoughness),
                                  aluminium(side, metallic: Self.rimMetallic, roughness: Self.rimRoughness),
                                  Self.plain(CGColor(srgbRed: 0.8, green: 0.8, blue: 0.81, alpha: 1), metallic: 1, roughness: 0.14),
                                  cavity, back,
                                  aluminium(side, metallic: 0.9, roughness: 0.16)]
        sleepKey.model?.materials = [aluminium(side, metallic: Self.aluminiumMetallic, roughness: Self.aluminiumRoughness,
                                               marks: sleepShade)]
        chamfers[0].model?.materials = [aluminium(side, metallic: Self.rimMetallic, roughness: Self.rimRoughness)]
        chamfers[1].model?.materials = [aluminium(side, metallic: Self.rimMetallic, roughness: Self.rimRoughness,
                                                  marks: sleepEdgeShade)]
        // Volume segments bead-blasted like the housing. The play/pause segment (body
        // polish 2, the user's crop of Apple's 2012 silver side picture): a soft satin
        // face, not a polished one; its look comes from the shape (the spoon at its top
        // faces away from the studio's top light and reads dark, the roll at its bottom
        // catches it), with only the spoon's occlusion drawn (`pocketOcclusion`): the
        // studio light casts no shadows.
        var middle = aluminium(side, metallic: Self.pocketMetallic, roughness: Self.pocketRoughness, marks: pocketShade,
                               grainy: false)
        if let pocketOcclusion { middle.ambientOcclusion = .init(texture: .init(pocketOcclusion)) }
        // Little sharp reflection: the studio's long side strips would otherwise light
        // the floor to white and cut the spoon's shading off in a hard line.
        middle.specular = .init(floatLiteral: Self.pocketSpecular)
        sideKey.model?.materials = [aluminium(side, metallic: Self.aluminiumMetallic, roughness: Self.aluminiumRoughness,
                                              marks: sideMarks), middle]
        let black = c.front == .black
        let g = c.glass
        let shade = CGFloat(black ? 1 : Self.whiteGlassShade)
        let tint = CGColor(srgbRed: CGFloat(g.r) / 255 * shade, green: CGFloat(g.g) / 255 * shade,
                           blue: CGFloat(g.b) / 255 * shade, alpha: 1)
        // The eased edge: polished, it catches a thin line of light (Apple's front pictures).
        var edge = Self.glass(tint: tint, black: black)
        edge.roughness = 0.1
        edge.specular = 0.8
        edge.clearcoat = 1.0
        glass.model?.materials = [Self.glass(tint: tint, black: black), edge]
        // The antenna window: the front glass's colour, less glossy than the aluminium round
        // it (Apple's slate back shows it dark).
        var w = Self.plain(c.antenna.cgColor, roughness: 0.6)
        w.specular = 0.2
        window.model?.materials = [w]
        // The gap round the Home key: dark on black glass, a light grey line on white
        // (Apple's 2012 front pictures).
        homeGap.model?.materials = [Self.plain(CGColor(gray: black ? 0.02 : 0.62, alpha: 1), roughness: 0.6)]
        var key = Self.textured(Self.keyImage(c), roughness: black ? 0.5 : 0.3)
        key.specular = .init(floatLiteral: black ? 0.0 : 0.5)
        keyShade = black ? 1 : CGFloat(Self.whiteGlassShade)
        key.baseColor.tint = Self.color(CGColor(gray: keyShade * (homePressed ? 0.86 : 1), alpha: 1))
        // A thin gloss only: Apple's turned pictures show no sharp studio streak on the key
        // (none on black; a faint one on white).
        key.clearcoat = .init(floatLiteral: black ? 0.0 : 0.35)
        key.clearcoatRoughness = 0.05
        homeKey.model?.materials = [key]
        onChange?()
    }

    func apply(orbit o: Nano7Orbit) {
        body.orientation = simd_quatf(angle: Float(o.yaw * .pi / 180), axis: [0, 1, 0])
            * simd_quatf(angle: Float(-o.pitch * .pi / 180), axis: [1, 0, 0])
        coverShows(turn: o.isFront ? 0 : max(abs(o.yaw), abs(o.pitch)))
        onChange?()
    }

    /// The cover glass's sheen over the 3D display grows in over the first 25° of a turn;
    /// none facing front (the live screen is untouched).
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

    /// A volume key pressed rocks the side key about its middle: the pressed end goes
    /// 0.15 mm in.
    func apply(volumeKey k: Nano7VolumeKeys.Key?) {
        let s = Nano7BodySpec.sideKey
        let angle = Float(0.15 / ((s.end - s.start) / 2))
        sideKeyPivot.orientation = simd_quatf(angle: k == .up ? -angle : k == .down ? angle : 0, axis: [0, 0, 1])
        onChange?()
    }

    /// Sleep/Wake pressed. iOS tells an app nothing about the phone's own side button, so
    /// in the app nothing calls this yet; the Mac tool uses it for the close-ups.
    func apply(sleepPressed: Bool) {
        // Sleep/Wake pressed: the key sinks 0.2 mm into its slot (its rise is 0.3).
        sleepKey.position.y = sleepPressed ? -0.2 : 0
        onChange?()
    }

    /// The Home key pressed: in by 0.15 mm and its dish a little darker (the SwiftUI key on top
    /// only takes the touch). Down at once on touch, up at once on release: no spring.
    func apply(homePressed: Bool) {
        self.homePressed = homePressed
        homeKeyNode.position.z = homePressed ? -0.15 : 0
        if mode == .normal, var key = homeKey.model?.materials.first as? PhysicallyBasedMaterial {
            key.baseColor.tint = Self.color(CGColor(gray: keyShade * (homePressed ? 0.86 : 1), alpha: 1))
            homeKey.model?.materials = [key]
        }
        onChange?()
    }

    /// The 3D display shows `image` (the captured screen) or black, as it is: unlit and
    /// outside the tone mapping.
    private(set) var displayImage: CGImage?
    private var liveDisplay: LowLevelTexture?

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
        liveDisplay = nil
        var m = UnlitMaterial(applyPostProcessToneMap: false)
        if let image, let t = try? TextureResource(image: image, options: .init(semantic: .color)) {
            m.color = .init(tint: .white, texture: .init(t))
        } else {
            m.color = .init(tint: .black)
        }
        display.model?.materials = [m]
        onChange?()
    }

    /// Shows pixels drawn on the GPU in place of the captured screen, until the next
    /// `setDisplay`. `draw` fills an 8-bit RGBA texture holding sRGB values.
    func setLiveDisplay(width: Int, height: Int, draw: ((MTLCommandBuffer) -> MTLTexture) -> Void) {
        guard mode == .normal else { return }
        if liveDisplay == nil {
            let d = LowLevelTexture.Descriptor(pixelFormat: .rgba8Unorm_srgb, width: width, height: height,
                                               textureUsage: [.shaderRead])
            guard let t = try? LowLevelTexture(descriptor: d), let r = try? TextureResource(from: t) else { return }
            liveDisplay = t
            draw { t.replace(using: $0) }
            var m = UnlitMaterial(applyPostProcessToneMap: false)
            m.color = .init(tint: .white, texture: .init(r))
            display.model?.materials = [m]
        } else if let t = liveDisplay {
            draw { t.replace(using: $0) }
        }
        onChange?()
    }

    // MARK: Drawing

    /// Draws the body into `texture` (a render target; the colours come out in Display P3).
    func render(to texture: MTLTexture, after: [RealityRenderer.MetalEventAction] = [],
                onComplete: (@Sendable (RealityRenderer) -> Void)? = nil) throws {
        let output = try RealityRenderer.CameraOutput(.singleProjection(colorTexture: texture))
        try renderer.updateAndRender(deltaTime: 0, cameraOutput: output, onComplete: onComplete, actionsAfterRender: after)
    }

    // MARK: Pictures drawn here

    private static func context(_ w: Int, _ h: Int) -> CGContext {
        CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    }

    /// The Home key face: key colour with the printed ring (Core `Nano7Front`).
    static func keyImage(_ c: Nano7BodyColor) -> CGImage {
        // Apple's front pictures (docs 階段 F, sampled): the dish shows a horizon at its
        // middle, the studio's top light seen in the concave face. Black key: the upper
        // half black, the lower half a grey that lightens towards the bottom (sRGB about
        // 45 to 105). White key: the upper half a shade darker than the lower (about 237
        // against 247). The glyph is a flat printed ring: mid grey on black (about 90),
        // a light grey a little darker than the key on white.
        let size = 512
        let g = context(size, size)
        let s = Double(size)
        let black = c.front == .black
        let key = c.key
        func gray(_ k: Nano7RGB, _ f: Double) -> CGColor {
            CGColor(srgbRed: CGFloat(Double(k.r) / 255 * f), green: CGFloat(Double(k.g) / 255 * f),
                    blue: CGFloat(Double(k.b) / 255 * f), alpha: 1)
        }
        g.setFillColor(black ? CGColor(gray: 0, alpha: 1) : gray(key, 0.93))
        g.fill(CGRect(x: 0, y: 0, width: s, height: s))
        // The lower half (CG's y is up: the picture's top is y = s).
        let horizon = s * 0.5
        let lower = black ? [CGColor(gray: 0.055, alpha: 1), CGColor(gray: 0.13, alpha: 1)]
                          : [gray(key, 0.965), gray(key, 0.975)]
        let grad = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!, colors: lower as CFArray,
                              locations: [0, 1])!
        g.saveGState()
        g.clip(to: CGRect(x: 0, y: 0, width: s, height: horizon))
        g.drawLinearGradient(grad, start: CGPoint(x: 0, y: horizon), end: CGPoint(x: 0, y: 0), options: [])
        g.restoreGState()
        // The ring glyph, slightly raised (Apple's 2012 and 2015 front pictures): shaded as
        // a low rounded bead lit from above, so its outer edge is light at the top and dark
        // at the bottom, its inner edge the other way round.
        let d = s * Nano7BodySpec.homeRing, line = s * Nano7BodySpec.homeRingLine
        let ringR = (d - line) / 2, half = line / 2
        let flat = black ? 0.18 : 0.86, relief = black ? 0.18 : 0.2
        let data = g.data!.assumingMemoryBound(to: UInt8.self)
        let row = g.bytesPerRow
        for y in 0..<size {
            for x in 0..<size {
                // Row 0 is the picture's top.
                let dx = Double(x) + 0.5 - s / 2, dy = Double(y) + 0.5 - s / 2
                let r = (dx * dx + dy * dy).squareRoot()
                let t = (r - ringR) / half
                guard abs(t) < 1 + 1 / half, r > 0 else { continue }
                let cover = min(1, max(0, (1 - abs(t)) * half + 0.5))
                let up = -dy / r
                let bead = max(-1, min(1, t)) * up
                let f = flat + relief * bead
                let o = y * row + x * 4
                for ch in 0..<3 {
                    let k = black ? 1.0 : Double([key.r, key.g, key.b][ch]) / 255
                    let v = min(1, max(0, black ? f : k * f))
                    data[o + ch] = UInt8((Double(data[o + ch]) * (1 - cover) + v * 255 * cover).rounded())
                }
            }
        }
        return g.makeImage()!
    }

    /// "+" and "−" on the side key, multiplied onto its colour (texture u along the key
    /// from its bottom end, v across it).
    static func sideKeyMarks() -> CGImage {
        let s = Nano7BodySpec.sideKey
        let w = 1024, h = 128
        let g = context(w, h)
        g.setFillColor(CGColor(gray: 1, alpha: 1))
        g.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let len = s.end - s.start
        func u(_ fromTop: Double) -> Double { (s.end - fromTop) / len * Double(w) }
        g.setFillColor(CGColor(gray: 0.32, alpha: 1))
        let cy = Double(h) / 2, pxPerMM = Double(w) / len
        let armLen = 0.55 * pxPerMM, armW = 0.07 * pxPerMM * 2.2
        let plus = u(s.plusAt), minus = u(s.minusAt)
        let across = Double(h) / s.width
        g.fill(CGRect(x: plus - armLen, y: cy - armW / pxPerMM * across / 2, width: 2 * armLen, height: armW / pxPerMM * across))
        g.fill(CGRect(x: plus - armW / 2, y: cy - 0.55 * across, width: armW, height: 1.1 * across))
        g.fill(CGRect(x: minus - armW / 2, y: cy - 0.55 * across, width: armW, height: 1.1 * across))
        return g.makeImage()!
    }

    /// The play/pause segment's satin face (body polish 2): Apple's anodised numbers
    /// without the blasted grain, a little smoother.
    static let pocketMetallic: Float = 0.6
    static let pocketRoughness: Float = 0.5
    static let pocketSpecular: Float = 0.5

    /// The play/pause segment's ambient occlusion (texture u along the key from its
    /// bottom end, v across): the spoon at its top end is shadowed by its own rim,
    /// most at the rim's foot; the floor along the long sides a little.
    static func pocketOcclusion() -> CGImage {
        let s = Nano7BodySpec.sideKey, len = s.end - s.start, hw = s.width / 2
        let hwp = hw - s.scoopInset
        return pixels(1024, 128) { x, y in
            let a = (Double(x) + 0.5) / 1024 * len - len / 2
            let b = ((Double(y) + 0.5) / 128 - 0.5) * 2 * hw
            let p = Nano7BodyMeshes.sideKeyPocket(a, b)
            guard p.depth > 0 else { return (1, 1, 1) }
            // How much of the sky the rim above hides: grows with depth below the rim
            // and with nearness to it.
            let nearTop = exp(-max(0, p.belowTop) / (0.9 * hwp))
            let nearSide = exp(-max(0, hwp - abs(b)) / 0.35)
            let k = p.depth / s.scoopDepth
            let o = 1 - Self.pocketOcclusionStrength * k * (0.75 * nearTop + 0.25 * nearSide)
            return (o, o, o)
        }
    }
    static let pocketOcclusionStrength = 0.55

    /// The light the studio cannot give the spoon (it has no light from straight above
    /// along the body): Apple's side pictures show the spoon as a dark half disc, darkest
    /// at its rim and fading to the floor's colour a little below the spoon's foot, and a
    /// thin dark line down each long side. Multiplied onto the segment's colour: the
    /// spoon down to `pocketShadeStrength` less at its rim, the long sides' walls darkened
    /// by `pocketSideShade` at their steepest. The bright rim at the "−" end is the
    /// geometry's own rise catching the studio.
    static let pocketShadeStrength = 0.7
    static let pocketSideShade = 0.45
    static func pocketShade() -> CGImage {
        let s = Nano7BodySpec.sideKey, len = s.end - s.start, hw = s.width / 2
        let hwp = hw - s.scoopInset
        let below = 0.5 * hwp
        return pixels(1024, 128) { x, y in
            let a = (Double(x) + 0.5) / 1024 * len - len / 2
            let b = ((Double(y) + 0.5) / 128 - 0.5) * 2 * hw
            let p = Nano7BodyMeshes.sideKeyPocket(a, b)
            guard p.depth > 0 else { return (1, 1, 1) }
            let (rim, length) = Nano7BodyMeshes.spoonRim(b)
            let t = min(1, max(0, (a - (rim - length - below)) / (length + below)))
            let e = 0.01
            // The long sides' short walls: a thin dark line down each side of the pill
            // (Apple's side pictures).
            let wall = abs(Nano7BodyMeshes.sideKeyPocket(a, b + e).depth - Nano7BodyMeshes.sideKeyPocket(a, b - e).depth) / (2 * e)
            let side = min(1, wall / (Double.pi / 2 * s.scoopDepth / s.scoopRampSide))
            let f = (1 - Self.pocketShadeStrength * pow(t * t * (3 - 2 * t), 1.1)) * (1 - Self.pocketSideShade * side)
            return (f, f, f)
        }
    }

    /// The sleep key's slot and chamfer, across (texture v; v < 0.5 towards the back):
    /// the shadow heavier on the back side (`sleepShadowBack`).
    static let sleepShadowBack = false
    static func sleepSlotShade() -> CGImage {
        pixels(4, 128) { _, y in
            let v = (Double(y) + 0.5) / 128
            let heavy = sleepShadowBack ? 1 - v : v
            let k = min(1, max(0, (heavy - 0.35) / 0.4))
            let f = 1 - 0.65 * k * k * (3 - 2 * k)
            return (f, f, f)
        }
    }

    /// The sleep key's face: a soft shadow along its edge on the heavy side.
    static func sleepKeyShade() -> CGImage {
        pixels(4, 128) { _, y in
            let v = (Double(y) + 0.5) / 128
            let e = sleepShadowBack ? v : 1 - v
            let f = 1 - 0.45 * exp(-pow(e / 0.12, 2))
            return (f, f, f)
        }
    }

    /// A picture made pixel by pixel: `f(x, y)` gives sRGB 0...1 for column x, row y
    /// (row 0 at the top).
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

    /// The ports' cavities, by texture v (Core `Nano7BodyMeshes.cavityV`). There is no
    /// shadowing in the studio light, so the depth's darkening is drawn: the jack's outer
    /// wall dark, its sleeve's front grey, then black inside; the Lightning cavity light
    /// grey at its mouth (Apple's 2012 bottom picture) going dark at the floor.
    static func cavityImage() -> CGImage {
        let v = Nano7BodyMeshes.cavityV
        return pixels(4, 256) { _, y in
            let t = (Double(y) + 0.5) / 256
            func ramp(_ r: (Double, Double), _ a: Double, _ b: Double) -> Double {
                a + (b - a) * min(1, max(0, (t - r.0) / (r.1 - r.0)))
            }
            let g: Double
            // Jack (Apple's 2012 bottom picture, sampled: a charcoal inside, about sRGB 40,
            // its sleeve step only a little lighter): wall, sleeve, inner bore.
            if t < v.jackWall.1 + 0.015 { g = ramp(v.jackWall, 0.1, 0.05) }
            else if t < v.jackInner.0 - 0.012 { g = 0.12 }
            else if t < v.jackInner.1 + 0.025 { g = ramp(v.jackInner, 0.06, 0.012) }
            // Lightning (body polish 2, after the iPhone SE model): dark from the mouth,
            // near black at the floor, so the pale tongue stands out.
            else if t < 0.97 { g = ramp(v.lightning, 0.07, 0.01) }
            else { g = 0.1 }
            return (g, g, g * 1.02)
        }
    }

    /// The Lightning tongue (Core `lightningTongue`'s texture): its front face pale
    /// grey (Apple's 2012 bottom picture, about sRGB 200 in the opening), its sides a
    /// shade darker (the contacts are their own model, `lightningContacts`).
    static func tongueImage() -> CGImage {
        pixels(4, 128) { _, y in
            let v = (Double(y) + 0.5) / 128
            let g = v < 0.2 ? 0.36 : 0.3
            return (g, g, g * 1.03)
        }
    }

    /// The back face's grade, top to bottom (texture v down; `backTop`, `backBottom`,
    /// linear, eased).
    static func backGradient() -> CGImage {
        pixels(4, 256) { _, y in
            let t = (Double(y) + 0.5) / 256
            let s = t * t * (3 - 2 * t) * 0.5 + t * 0.5
            let lin = backTop + (backBottom - backTop) * s
            let g = lin <= 0.0031308 ? 12.92 * lin : 1.055 * pow(lin, 1 / 2.4) - 0.055
            return (g, g, g)
        }
    }

    /// The bead-blasted grain as a tangent-space normal map: fine random bumps, a little
    /// longer along u than across. Tilt spread as in Apple's USDZ grain map (x and y
    /// standard deviation about 0.048).
    static func grainNormalMap() -> CGImage {
        let n = 256
        var height = [Double](repeating: 0, count: n * n)
        var rng: UInt64 = 0x5EED_0A11
        func next() -> Double {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            return Double(rng >> 11) / Double(1 << 53)
        }
        for i in 0..<(n * n) { height[i] = next() }
        func blur(_ src: [Double], dx: Int, dy: Int) -> [Double] {
            var out = src
            for y in 0..<n {
                for x in 0..<n {
                    var s = 0.0, c = 0.0
                    for k in -max(dx, dy)...max(dx, dy) {
                        let xx = (x + (dx > 0 ? k : 0) + n) % n, yy = (y + (dy > 0 ? k : 0) + n) % n
                        s += src[yy * n + xx]; c += 1
                    }
                    out[y * n + x] = s / c
                }
            }
            return out
        }
        height = blur(blur(height, dx: 2, dy: 0), dx: 0, dy: 1)
        let g = context(n, n)
        let data = g.data!.assumingMemoryBound(to: UInt8.self)
        let row = g.bytesPerRow
        // Slope scale: gives a tilt spread of about 0.048 (measured over the map).
        let k = 0.55
        for y in 0..<n {
            for x in 0..<n {
                let hx = height[y * n + (x + 1) % n] - height[y * n + (x - 1 + n) % n]
                let hy = height[((y + 1) % n) * n + x] - height[((y - 1 + n) % n) * n + x]
                let v = Nano7Vec(-hx * k, -hy * k, 1).normalized
                let o = y * row + x * 4
                data[o] = UInt8((v.x * 0.5 + 0.5) * 255)
                data[o + 1] = UInt8((v.y * 0.5 + 0.5) * 255)
                data[o + 2] = UInt8((v.z * 0.5 + 0.5) * 255)
                data[o + 3] = 255
            }
        }
        return g.makeImage()!
    }

    // MARK: The studio

    /// One light of the studio: a soft-edged rectangle on the sphere round the body,
    /// centred at azimuth `az` (degrees from the camera's direction, positive towards +x)
    /// and elevation `el`, `w` by `h` degrees, `level` times white (linear; above 1 is
    /// brighter than the room). `top` > 0 makes it brighter at its top (a graded box).
    struct Light: Sendable {
        var az: Double, el: Double, w: Double, h: Double, level: Double
        var feather = 0.25, top = 0.0
    }

    /// The studio (in the camera's terms; the body faces the camera). After three.js
    /// RoomEnvironment (MIT): a dim grey room, a few lights far brighter than it.
    /// Tuned against Apple's product pictures (docs 階段 E).
    static let lights: [Light] = [
        // Large graded box in front, above the camera: the faces' top-to-bottom gradient.
        Light(az: 0, el: 18, w: 150, h: 84, level: 2.0, feather: 0.45, top: 0.8),
        // Tall strips left and right in front: the long half-round sides' bright line.
        Light(az: -40, el: 6, w: 14, h: 80, level: 14, feather: 0.35),
        Light(az: 40, el: 6, w: 14, h: 80, level: 14, feather: 0.35),
        // A long strip high above: the top end's round-over line; one low in front for the bottom's.
        Light(az: 0, el: 62, w: 150, h: 8, level: 8, feather: 0.4),
        Light(az: 0, el: -50, w: 120, h: 8, level: 3, feather: 0.4),
        // Rim strips behind, for the sides and back as the body turns.
        Light(az: -150, el: 8, w: 14, h: 80, level: 6, feather: 0.35),
        Light(az: 150, el: 8, w: 14, h: 80, level: 6, feather: 0.35),
        // Large soft boxes behind, above: the back's light when turned round.
        Light(az: 180, el: 25, w: 100, h: 60, level: 1.3, feather: 0.45, top: 0.6),
    ]
    /// The room: ceiling, horizon, floor (linear).
    static let room = (ceiling: 0.5, horizon: 0.38, floor: 0.08)

    /// The studio as a floating-point equirectangular picture. RealityKit's mapping
    /// (measured with a mirror ball): u = 0 faces the camera (+z), u = 0.25 is -x,
    /// u = 0.75 is +x; the top row is straight up.
    static func studio(width w: Int = 1024) -> CGImage {
        let h = w / 2
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 32, bytesPerRow: w * 16,
                            space: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue
                                | CGBitmapInfo.byteOrder32Little.rawValue)!
        let f = ctx.data!.bindMemory(to: Float.self, capacity: w * h * 4)
        let rowFloats = ctx.bytesPerRow / 4
        for y in 0..<h {
            let el = 90 - (Double(y) + 0.5) / Double(h) * 180
            let up = el / 90
            let roomLevel = up >= 0 ? room.horizon + (room.ceiling - room.horizon) * up
                                    : room.horizon + (room.floor - room.horizon) * min(1, -up * 3)
            for x in 0..<w {
                let u = (Double(x) + 0.5) / Double(w)
                var az = -u * 360
                if az < -180 { az += 360 }
                var v = roomLevel
                for l in lights {
                    var da = az - l.az
                    if da > 180 { da -= 360 } else if da < -180 { da += 360 }
                    // Width on the sphere shrinks towards the poles.
                    let dx = abs(da) * cos(el * .pi / 180) / (l.w / 2), dy = abs(el - l.el) / (l.h / 2)
                    let edge = max(dx, dy)
                    guard edge < 1 + l.feather else { continue }
                    let t = edge <= 1 - l.feather ? 1 : max(0, (1 + l.feather - edge) / (2 * l.feather))
                    let s = t * t * (3 - 2 * t)
                    let grade = 1 + l.top * ((el - l.el) / (l.h / 2))
                    v = max(v, l.level * max(0.2, grade) * s + roomLevel * (1 - s))
                }
                let i = y * rowFloats + x * 4
                f[i] = Float(v); f[i + 1] = Float(v); f[i + 2] = Float(v); f[i + 3] = 1
            }
        }
        return ctx.makeImage()!
    }
}

extension Nano7RGB {
    var cgColor: CGColor {
        CGColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
    }
}
