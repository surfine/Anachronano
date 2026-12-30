import CoreMotion
import NanoOnWatchCore
import Observation
import Metal
import QuartzCore
import RealityKit
import SwiftUI
import UIKit

/// The body's state: turning, tilt, colour. The RealityKit scene follows it.
@MainActor
@Observable
final class Nano6BodyModel {
    private(set) var orbit = Nano7Orbit()
    private(set) var tilt = Nano7Tilt()
    var color = Nano6BodyColor.named(nil) {
        didSet { if color != oldValue { scene.apply(color: color) } }
    }

    @ObservationIgnored let scene = Nano6BodyScene()
    @ObservationIgnored private var link: CADisplayLink?
    @ObservationIgnored private var lastStep: CFTimeInterval = 0
    @ObservationIgnored private let motion = CMMotionManager()
    @ObservationIgnored private var lastMotion: TimeInterval = 0
    @ObservationIgnored var appActive = true

    init() {
        scene.apply(color: color)
        scene.apply(orbit: orbit)
        scene.apply(tilt: tilt)
    }

    // MARK: Turning

    func dragChanged(dx: Double, dy: Double, bodyWidth: Double) {
        if !orbit.isDragging {
            stopLink()
            orbit.begin()
        }
        orbit.drag(dx: dx, dy: dy, bodyWidth: bodyWidth)
        scene.apply(orbit: orbit)
    }

    func dragEnded() {
        orbit.end()
        #if NANO_QEMU
        if BodyLook.shared.freeView {
            stopLink()
            if orbit.yaw == 0, orbit.pitch == 0 { scene.setDisplay(nil) }
            return
        }
        #endif
        startSpring()
    }

    /// Springs the body back to the front (leaving Free View, or a normal turn).
    func returnHome() {
        guard !orbit.isFront else { return }
        if orbit.isDragging { orbit.end() }
        startSpring()
    }

    private func startSpring() {
        lastStep = CACurrentMediaTime()
        let l = CADisplayLink(target: Nano6DisplayLinkTarget { [weak self] in self?.tick() },
                              selector: #selector(Nano6DisplayLinkTarget.fire))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        l.add(to: .main, forMode: .common)
        link = l
    }

    private func tick() {
        let now = CACurrentMediaTime()
        let moving = orbit.step(dt: now - lastStep)
        lastStep = now
        scene.apply(orbit: orbit)
        if !moving {
            scene.setDisplay(nil)
            stopLink()
            Nano7Haptics.shared.cameToRest()
        }
    }

    private func stopLink() {
        link?.invalidate()
        link = nil
    }

    // MARK: Tilt (only while the app is in front)

    func start() {
        appActive = true
        if motion.isDeviceMotionAvailable, !motion.isDeviceMotionActive {
            motion.deviceMotionUpdateInterval = 1.0 / 20
            motion.startDeviceMotionUpdates(to: .main) { [weak self] m, _ in
                guard let self, let g = m?.gravity else { return }
                let t = m?.timestamp ?? 0
                let dt = self.lastMotion == 0 ? 0 : t - self.lastMotion
                self.lastMotion = t
                // Nothing moves while the body is turned by hand.
                guard self.orbit.isFront else { return }
                if self.tilt.update(gravityX: g.x, gravityY: g.y, dt: dt) { self.scene.apply(tilt: self.tilt) }
            }
        }
    }

    func stop() {
        appActive = false
        motion.stopDeviceMotionUpdates()
        lastMotion = 0
        tilt.reset()
        scene.apply(tilt: tilt)
    }
}

/// CADisplayLink keeps a strong reference to its target; this breaks the cycle.
private nonisolated final class Nano6DisplayLinkTarget: NSObject {
    let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    @objc func fire() { action() }
}

// MARK: - The RealityKit view

/// Draws only when the scene changes; never continuously.
struct Nano6BodySceneView: UIViewRepresentable {
    let model: Nano6BodyModel
    let camera: Nano6BodyCamera

    func makeUIView(context: Context) -> Nano6BodyMetalView {
        let v = Nano6BodyMetalView(scene: model.scene)
        v.isUserInteractionEnabled = false
        model.scene.place(camera: camera)
        return v
    }

    func updateUIView(_ v: Nano6BodyMetalView, context: Context) {
        model.scene.place(camera: camera)
    }
}

/// A Metal layer the scene draws into (the nano 7 view's Nano7BodyMetalView, for the
/// nano 6 scene). A change asks for a frame; frames are paced by a display link that
/// runs only while there is something to draw, so a still body draws nothing. After a
/// change one more frame follows: RealityKit draws a material replaced since the last
/// frame one frame late.
final class Nano6BodyMetalView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
    private let scene: Nano6BodyScene
    private let queue: MTLCommandQueue?
    private let event: MTLSharedEvent?
    private var eventValue: UInt64 = 0
    private var link: CADisplayLink?
    private var framesToDraw = 0

    init(scene: Nano6BodyScene) {
        self.scene = scene
        let device = MTLCreateSystemDefaultDevice()
        queue = device?.makeCommandQueue()
        event = device?.makeSharedEvent()
        super.init(frame: .zero)
        backgroundColor = .black
        isOpaque = true
        metalLayer.device = device
        metalLayer.pixelFormat = .bgra8Unorm_srgb
        metalLayer.framebufferOnly = false
        // RealityKit writes Display P3.
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.displayP3)
        metalLayer.isOpaque = true
        scene.onChange = { [weak self] in self?.setNeedsRender() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        // A view leaving its window must not leave its display link running.
        if newWindow == nil {
            link?.invalidate()
            link = nil
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if let s = window?.screen.scale { contentScaleFactor = s; metalLayer.contentsScale = s }
        setNeedsRender()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = CGSize(width: bounds.width * metalLayer.contentsScale, height: bounds.height * metalLayer.contentsScale)
        if size != metalLayer.drawableSize, size.width > 0, size.height > 0 {
            metalLayer.drawableSize = size
            setNeedsRender()
        }
    }

    func setNeedsRender() {
        framesToDraw = 2
        guard link == nil else { return }
        var made: CADisplayLink?
        let l = CADisplayLink(target: Nano6DisplayLinkTarget { [weak self] in
            guard let self else { made?.invalidate(); return }
            self.drawFrame()
        }, selector: #selector(Nano6DisplayLinkTarget.fire))
        made = l
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        l.add(to: .main, forMode: .common)
        link = l
    }

    private func drawFrame() {
        guard framesToDraw > 0 else {
            link?.invalidate()
            link = nil
            return
        }
        framesToDraw -= 1
        guard window != nil, UIApplication.shared.applicationState != .background, metalLayer.drawableSize.width > 0,
              let queue, let event, let drawable = metalLayer.nextDrawable() else { return }
        eventValue += 1
        do {
            try scene.render(to: drawable.texture, after: [.signal(event, value: eventValue)])
        } catch {
            return
        }
        guard let cb = queue.makeCommandBuffer() else { return }
        cb.encodeWaitForEvent(event, value: eventValue)
        cb.present(drawable)
        cb.commit()
    }
}

// MARK: - The face

struct Nano6Shell: View {
    @AppStorage("nano6.body.color") private var bodyColorID = Nano6BodyColor.defaultID
    private let services = NanoServices.shared
    @State private var window: UIWindow?
    @State private var body3D = Nano6BodyModel()
    @Environment(\.displayScale) private var displayScale
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        GeometryReader { proxy in
            let insets = proxy.safeAreaInsets
            let full = CGSize(width: proxy.size.width + insets.leading + insets.trailing,
                              height: proxy.size.height + insets.top + insets.bottom)
            #if NANO_QEMU
            let bottom = BodyFirmwareBar.reserve(safeBottom: insets.bottom)
            #else
            let bottom = Double(insets.bottom)
            #endif
            #if NANO_QEMU
            let layout = BodyLayoutFit.nano6(screenSize: full, safeTop: Double(insets.top), safeBottom: bottom,
                                             displayScale: displayScale, realSize: BodyLook.shared.realSize)
            #else
            let layout = Nano6BodyLayout(screenSize: full, safeTop: insets.top, safeBottom: bottom,
                                         displayScale: displayScale)
            #endif
            let d = layout.displayFrame
            let front = body3D.orbit.isFront
            ZStack(alignment: .topLeading) {
                Nano6BodySceneView(model: body3D, camera: Nano6BodyCamera(layout: layout, viewSize: full))
                    .frame(width: full.width, height: full.height)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                // The rim: drag to turn the body; the display handles its own gestures.
                Nano6BezelShape(layout: layout)
                    .fill(Color.clear)
                    .contentShape(Nano6BezelShape(layout: layout, whole: !front))
                    .frame(width: full.width, height: full.height)
                    .gesture(
                        DragGesture(minimumDistance: 6)
                            .onChanged { v in
                                captureScreen(d: d, window: window)
                                body3D.dragChanged(dx: v.translation.width, dy: v.translation.height,
                                                   bodyWidth: layout.bodyFrame.width)
                            }
                            .onEnded { _ in body3D.dragEnded() }
                    )
                    .accessibilityHidden(true)
                #if NANO_QEMU
                // The body's own keys: a finger on the top edge presses them.
                // The replica uses the same volume keys; the real nano changes volume there.
                ForEach(Nano6BodyButton.allCases, id: \.rawValue) { button in
                        BodyKeyPad(index: button.rawValue, label: button.label, identifier: button.identifier,
                                        rect: Self.pad(layout.keyPad(button.key)),
                                        onPress: { down in pressBodyKey(button, down) },
                                        onTurnStart: { captureScreen(d: d, window: window) },
                                        onTurn: { t in body3D.dragChanged(dx: t.width, dy: t.height,
                                                                     bodyWidth: layout.bodyFrame.width) },
                                        onTurnEnd: { body3D.dragEnded() })
                            .allowsHitTesting(front || body3D.orbit.isDragging)
                }
                #endif
                Group {
                    #if NANO_QEMU
                    if showsEmulator {
                        BodyFirmwareScreen(face: .nano6)
                    } else {
                        RootView(store: services.store, services: services, health: services.health, workout: services.workout)
                    }
                    #else
                    RootView(store: services.store, services: services, health: services.health, workout: services.workout)
                    #endif
                }
                    .frame(width: 240, height: 240)
                    .clipped()
                    .scaleEffect(d.width / 240, anchor: .topLeading)
                    .offset(x: d.minX, y: d.minY)
                    .opacity(front ? 1 : 0)
                    .allowsHitTesting(front)
                    .accessibilityHidden(!front)
                if front {
                    Nano7GlassGlare(tilt: body3D.tilt, size: d.size)
                        .offset(x: d.minX, y: d.minY)
                }
                #if NANO_QEMU
                if BodyFirmware.shared.screenOnly && BodyFirmware.shared.runs(.nano6) {
                    NanoScreenOnlyView(face: .nano6, size: full, insets: insets)
                }
                BodyFirmwareBar(face: .nano6)
                    .frame(width: full.width)
                    .position(x: full.width / 2, y: BodyFirmwareBar.centreY(screenHeight: full.height, safeBottom: insets.bottom))
                #endif
            }
            .background { Nano7WindowReader { window = $0 } }
            #if NANO_QEMU
            .onChange(of: window.map { _ in d }, initial: true) { _, rect in
                guard let rect else { return }
                let model = body3D
                BodyLook.shared.captureScreen = { [weak model, weak window] in
                    model?.orbit.isFront == true ? Self.grab(rect, window) : model?.scene.displayImage
                }
            }
            #endif
            .ignoresSafeArea()
        }
        .background(.black)
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .task { await services.run() }
        .onChange(of: window, initial: true) { _, window in
            Nano6SystemVolume.install(in: window)
        }
        .onDisappear { body3D.stop() }
        .onChange(of: bodyColorID, initial: true) { _, id in body3D.color = Nano6BodyColor.named(id) }
        #if NANO_QEMU
        .onChange(of: BodyLook.shared.homeTick) { _, _ in body3D.returnHome() }
        #endif
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active { body3D.start() } else { body3D.stop() }
        }
    }

    #if NANO_QEMU
    /// The empty space over the body widens each key's target to 44 pt.
    private static func pad(_ r: CGRect) -> CGRect {
        let w = max(r.width, 56), h = max(r.height, 64)
        return CGRect(x: max(0, r.midX - w / 2), y: r.maxY - h, width: w, height: h)
    }

    /// The glass shows the real firmware, or what keeps it from starting.
    private var showsEmulator: Bool { BodyFirmware.shared.isOn(.nano6) }
    #endif

    #if NANO_QEMU
    /// The body's own keys reach the machine: the engine's button, and the key
    /// sinking into its slot. These are the nano 6's keys, so a nano 7 running
    /// in the emulator does not answer them.
    private func pressBodyKey(_ button: Nano6BodyButton, _ down: Bool) {
        if button == .sleep {
            body3D.scene.apply(sleepPressed: down)
        } else if let index = button.volumeIndex {
            body3D.scene.apply(volumePressed: index, down)
        }
        guard BodyFirmware.shared.runs(.nano6) else {
            if down, button == .volumeUp || button == .volumeDown {
                Nano6SystemVolume.install(in: window)
                Nano6SystemVolume.step(button == .volumeUp ? 1 : -1)
                services.store.showVolumeOverlay()
            }
            return
        }
        NanoQEMUEngine.shared.button(button.rawValue, down: down)
    }
    #endif

    /// The picture the glass keeps while the body is turned. It is taken before
    /// the live controls go away, so the turned body still shows them.
    private func captureScreen(d: CGRect, window: UIWindow?) {
        guard body3D.orbit.isFront else { return }
        if let image = screenImage(d: d, window: window) {
            body3D.scene.setDisplay(image)
        }
    }

    /// What the glass keeps while the body is turned: the emulator's last frame
    /// when the real firmware is on the glass, otherwise the live screen drawn
    /// into an image.
    private func screenImage(d: CGRect, window: UIWindow?) -> CGImage? {
        #if NANO_QEMU
        if BodyFirmware.shared.runs(.nano6), NanoQEMUEngine.shared.hasVisibleFrame,
           let image = nano_qemu_surface_snapshot() {
            return image
        }
        #endif
        return Self.grab(d, window)
    }

    private static func grab(_ d: CGRect, _ window: UIWindow?) -> CGImage? {
        guard let window else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let size = CGSize(width: 240, height: 240)
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            context.cgContext.scaleBy(x: 240 / d.width, y: 240 / d.height)
            window.drawHierarchy(in: CGRect(origin: CGPoint(x: -d.minX, y: -d.minY),
                                            size: window.bounds.size), afterScreenUpdates: false)
        }
        return image.cgImage
    }
}

/// The rim of the nano 6 body: the body minus the display (Core `Nano6BodyLayout.isRim`),
/// in screen points.
nonisolated struct Nano6BezelShape: Shape {
    let layout: Nano6BodyLayout
    var whole = false

    func path(in rect: CGRect) -> Path {
        if whole { return Path(rect) }
        var p = Path(roundedRect: layout.bodyFrame, cornerRadius: Nano6BodySpec.planCorner * layout.ptPerMM)
        p.addRect(layout.displayFrame)
        return p.normalized(eoFill: true)
    }
}
