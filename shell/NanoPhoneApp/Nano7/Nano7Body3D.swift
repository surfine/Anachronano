import AVFoundation
import CoreMotion
import NanoOnWatchCore
import Observation
import Metal
import QuartzCore
import RealityKit
import SwiftUI
import UIKit

// The 3D iPod nano 7 body (docs/NANO7-PHONE-SKIN.md, "階段 C" and "階段 D"; the
// scene itself is Nano7BodyScene.swift).
//
// iOS has no way to put an interactive SwiftUI view on a 3D surface (RealityKit's
// ViewAttachmentComponent and RealityView attachments exist only on visionOS in the
// iOS 27.2 SDK). So: RealityKit draws the body underneath (階段 E), on demand only:
// `RealityRenderer` draws into a Metal layer when the scene changes, and not otherwise,
// so a still body costs no frames. Facing front, the nano
// screen is the ordinary native SwiftUI view on top, placed on the exact pixels where
// the camera puts the 3D display (Core `Nano7BodyCamera`). When a drag on the rim
// turns the body, the screen is captured once into the 3D display's texture, the
// native view is hidden, and it comes back when the body has sprung back to front.

/// The body's state: turning, tilt, colour, the side keys. The RealityKit scene follows it.
@MainActor
@Observable
final class Nano7BodyModel {
    private(set) var orbit = Nano7Orbit()
    private(set) var tilt = Nano7Tilt()
    private(set) var volumeKey: Nano7VolumeKeys.Key?
    var color = Nano7BodyColor.named(nil) {
        didSet { if color != oldValue { scene.apply(color: color) } }
    }

    /// The Home key is held down (the 3D key sinks and darkens).
    @ObservationIgnored var homePressed = false {
        didSet { if homePressed != oldValue { scene.apply(homePressed: homePressed) } }
    }

    /// The native nano screen is shown (body facing front and still).
    var showsNativeScreen: Bool { orbit.isFront }

    @ObservationIgnored let scene = Nano7BodyScene()
    @ObservationIgnored private var link: CADisplayLink?
    @ObservationIgnored private var lastStep: CFTimeInterval = 0
    @ObservationIgnored private var keys = Nano7VolumeKeys()
    @ObservationIgnored private let motion = CMMotionManager()
    @ObservationIgnored private var lastMotion: TimeInterval = 0
    @ObservationIgnored private var tiltWait: TimeInterval = 0
    @ObservationIgnored private var volume: NSKeyValueObservation?
    @ObservationIgnored private var routeObserver: NSObjectProtocol?
    @ObservationIgnored var appActive = true
    /// Captures the native screen (set by the shell).
    @ObservationIgnored var captureScreen: (() -> UIImage?)?
    @ObservationIgnored private var relight: Nano7MetalRelight?
    @ObservationIgnored private var relitPose = Nano7MetalPose()
    @ObservationIgnored private var relitAt: CFTimeInterval = 0
    @ObservationIgnored private var relightPending = false
    #if DEBUG
    @ObservationIgnored private var heldPose: (Double, Double)?
    #endif

    init() {
        #if DEBUG
        let d = UserDefaults.standard
        // `-nano7Orbit "yaw,pitch"`, `-nano7Tilt "x,y"`, `-nano7VolumeKey up|down`: still pictures.
        // A value may not start with "-" (it would read as a flag): angles over 180 mean
        // negative (280 = -80), tilts use "m" for minus (m0.5).
        if let v = Self.pair(d.string(forKey: "nano7Orbit")) {
            heldPose = (v.0 > 180 ? v.0 - 360 : v.0, v.1 > 180 ? v.1 - 360 : v.1)
        }
        if let v = Self.pair(d.string(forKey: "nano7Tilt")) {
            tilt = .posed(x: v.0, y: v.1)
            Nano7MetalLight.shared.fix(Nano7MetalPose(x: v.0, y: v.1))
        }
        if let k = d.string(forKey: "nano7VolumeKey").flatMap(Nano7VolumeKeys.Key.init(rawValue:)) { volumeKey = k }
        #endif
        scene.apply(color: color)
        scene.apply(orbit: orbit)
        scene.apply(tilt: tilt)
        scene.apply(volumeKey: volumeKey)
    }

    #if DEBUG
    private static func pair(_ s: String?) -> (Double, Double)? {
        guard let parts = s?.replacingOccurrences(of: "m", with: "-").split(separator: ","), parts.count == 2,
              let a = Double(parts[0]), let b = Double(parts[1]) else { return nil }
        return (a, b)
    }

    /// A posed still picture needs the screen's texture once the shell can capture it.
    func captureForPose() {
        guard let p = heldPose else { return }
        captureForTurn()
        orbit = .posed(yaw: p.0, pitch: p.1)
        scene.apply(orbit: orbit)
        relightDisplay()
    }
    #endif

    // MARK: Turning

    private func captureForTurn() {
        let image = captureScreen?()?.cgImage
        scene.setDisplay(image)
        relight = nil
        #if NANO_QEMU
        if BodyFirmware.shared.isOn(.nano) { return }
        #endif
        let light = Nano7MetalLight.shared
        guard let image, light.isWanted else { return }
        relitPose = light.pose
        relitAt = 0
        relight = Nano7MetalRelight(capture: image, parts: Array(light.parts.values), pose: light.pose)
    }

    /// The metal on the captured screen follows the turn, at most 40 times a second.
    private func relightDisplay() {
        guard let relight, abs(orbit.yaw) < 100 else { return }
        let pose = Nano7MetalLight.shared.pose(turned: orbit)
        guard pose.distance(to: relitPose) > 0.004 else { return }
        let now = CACurrentMediaTime()
        if now - relitAt < 0.025 {
            guard !relightPending else { return }
            relightPending = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
                self?.relightPending = false
                self?.relightDisplay()
            }
            return
        }
        relitAt = now
        relitPose = pose
        scene.setLiveDisplay(width: relight.width, height: relight.height) { relight.render(pose, into: $0) }
        #if DEBUG
        Nano7FrameCounter.shared.layout["relights", default: 0] += 1
        Nano7FrameCounter.shared.layout["relightMs"] = (CACurrentMediaTime() - now) * 1000
        #endif
    }

    private func endTurn() {
        relight = nil
        scene.setDisplay(nil)
    }

    func dragChanged(dx: Double, dy: Double, bodyWidth: Double) {
        if !orbit.isDragging {
            if orbit.isFront { captureForTurn() }
            stopLink()
            orbit.begin()
        }
        orbit.drag(dx: dx, dy: dy, bodyWidth: bodyWidth)
        scene.apply(orbit: orbit)
        relightDisplay()
    }

    func dragEnded() {
        orbit.end()
        #if NANO_QEMU
        if BodyLook.shared.freeView {
            stopLink()
            if orbit.yaw == 0, orbit.pitch == 0 { endTurn() }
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
        let l = CADisplayLink(target: DisplayLinkTarget { [weak self] in self?.tick() }, selector: #selector(DisplayLinkTarget.fire))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        l.add(to: .main, forMode: .common)
        link = l
    }

    private func tick() {
        let now = CACurrentMediaTime()
        let moving = orbit.step(dt: now - lastStep)
        lastStep = now
        scene.apply(orbit: orbit)
        if moving { relightDisplay() }
        if !moving {
            stopLink()
            endTurn()
            Nano7Haptics.shared.cameToRest()
        }
    }

    private func stopLink() {
        link?.invalidate()
        link = nil
    }

    // MARK: Tilt and volume (only while the app is in front)

    func start() {
        appActive = true
        let light = Nano7MetalLight.shared
        // The metal's reflections want a smoother rate than the body's own tilt.
        light.onDemand = { [weak self] on in self?.motion.deviceMotionUpdateInterval = on ? 1.0 / 60 : 1.0 / 20 }
        if motion.isDeviceMotionAvailable, !motion.isDeviceMotionActive {
            motion.deviceMotionUpdateInterval = light.isWanted ? 1.0 / 60 : 1.0 / 20
            motion.startDeviceMotionUpdates(to: .main) { [weak self] m, _ in
                guard let self, let g = m?.gravity else { return }
                let t = m?.timestamp ?? 0
                let dt = self.lastMotion == 0 ? 0 : t - self.lastMotion
                self.lastMotion = t
                let light = Nano7MetalLight.shared
                if light.isWanted { light.update(gx: g.x, gy: g.y, gz: g.z, dt: dt, live: self.orbit.isFront) }
                // Nothing moves while the body is turned by hand.
                guard self.orbit.isFront else { return }
                self.tiltWait += dt
                guard dt == 0 || self.tiltWait > 0.045 else { return }
                let tiltStep = self.tiltWait
                self.tiltWait = 0
                if self.tilt.update(gravityX: g.x, gravityY: g.y, dt: tiltStep) { self.scene.apply(tilt: self.tilt) }
            }
        }
        startVolume()
    }

    func stop() {
        appActive = false
        motion.stopDeviceMotionUpdates()
        lastMotion = 0
        tiltWait = 0
        Nano7MetalLight.shared.reset()
        tilt.reset()
        scene.apply(tilt: tilt)
    }

    private func startVolume() {
        guard volume == nil else { return }
        let session = AVAudioSession.sharedInstance()
        // outputVolume is only reported to an active session. The default category
        // would stop other apps' audio on activation; ambient mixes with them. The
        // players set `.playback` themselves when they start, which is left alone.
        if session.category == .soloAmbient { try? session.setCategory(.ambient) }
        let active = (try? session.setActive(true)) != nil
        #if DEBUG
        Nano7FrameCounter.shared.layout["sessionActive"] = active ? 1 : 0
        Nano7FrameCounter.shared.layout["volumeAtStart"] = Double(session.outputVolume)
        #else
        _ = active
        #endif
        _ = keys.volumeChanged(to: Double(session.outputVolume), at: CACurrentMediaTime(), appActive: false)
        volume = session.observe(\.outputVolume, options: [.new]) { @Sendable [weak self] _, change in
            guard let v = change.newValue else { return }
            Task { @MainActor in self?.volumeChanged(Double(v)) }
        }
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.keys.routeChanged(at: CACurrentMediaTime()) }
        }
    }

    private func volumeChanged(_ v: Double) {
        let now = CACurrentMediaTime()
        #if DEBUG
        Nano7FrameCounter.shared.layout["volumeChanges", default: 0] += 1
        Nano7FrameCounter.shared.layout["volume"] = v
        #endif
        guard keys.volumeChanged(to: v, at: now, appActive: appActive) != nil else { return }
        #if DEBUG
        Nano7FrameCounter.shared.layout["keyPresses", default: 0] += 1
        #endif
        updateKey()
    }

    private func updateKey() {
        let now = CACurrentMediaTime()
        let k = keys.key(at: now)
        if k != volumeKey {
            if k != nil, volumeKey == nil { Nano7Haptics.shared.volumeKey() }
            volumeKey = k
            scene.apply(volumeKey: k)
        }
        if k != nil, let release = keys.releaseTime {
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0.01, release - now + 0.005)) { [weak self] in
                self?.updateKey()
            }
        }
    }
}

/// CADisplayLink keeps a strong reference to its target; this breaks the cycle.
/// Taptic feedback for the body's keys. UIKit's generators follow the System Haptics
/// setting by themselves. Each generator is prepared ahead so the tap lands with the
/// touch, not a frame later.
@MainActor
final class Nano7Haptics {
    static let shared = Nano7Haptics()
    private let press = UIImpactFeedbackGenerator(style: .rigid)
    private let release = UIImpactFeedbackGenerator(style: .light)
    private let rocker = UIImpactFeedbackGenerator(style: .light)
    private let rest = UIImpactFeedbackGenerator(style: .soft)

    /// Home key down: a firm click, like the switch under the key.
    func homeDown() { press.impactOccurred(intensity: 0.75); release.prepare() }
    /// Home key up: a lighter click, distinct from the press.
    func homeUp() { release.impactOccurred(intensity: 0.4); press.prepare() }
    /// About to touch the Home key (prepares the press).
    func prepareHome() { press.prepare() }
    /// A hardware volume key moved the side key.
    func volumeKey() { rocker.impactOccurred(intensity: 0.5); rocker.prepare() }
    /// The body sprang back to rest after a turn: barely there.
    func cameToRest() { rest.impactOccurred(intensity: 0.3) }
}

private nonisolated final class DisplayLinkTarget: NSObject {
    let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    @objc func fire() { action() }
}

extension UIColor {
    convenience init(_ c: Nano7RGB) {
        self.init(red: CGFloat(c.r) / 255, green: CGFloat(c.g) / 255, blue: CGFloat(c.b) / 255, alpha: 1)
    }
}

extension Color {
    init(_ c: Nano7RGB) {
        self.init(.sRGB, red: Double(c.r) / 255, green: Double(c.g) / 255, blue: Double(c.b) / 255)
    }
}

// MARK: - The RealityKit view

/// Draws only when the scene changes; never continuously.
struct Nano7BodySceneView: UIViewRepresentable {
    let model: Nano7BodyModel
    let camera: Nano7BodyCamera

    func makeUIView(context: Context) -> Nano7BodyMetalView {
        let v = Nano7BodyMetalView(scene: model.scene)
        v.isUserInteractionEnabled = false
        model.scene.place(camera: camera)
        return v
    }

    func updateUIView(_ v: Nano7BodyMetalView, context: Context) {
        model.scene.place(camera: camera)
    }
}

/// A Metal layer the scene draws into. A change asks for a frame; frames are paced by
/// a display link that runs only while there is something to draw, so a still body
/// draws nothing. After a change one more frame follows: RealityKit draws a material
/// replaced since the last frame one frame late.
final class Nano7BodyMetalView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
    private let scene: Nano7BodyScene
    private let queue: MTLCommandQueue?
    private let event: MTLSharedEvent?
    private var eventValue: UInt64 = 0
    private var link: CADisplayLink?
    private var framesToDraw = 0

    init(scene: Nano7BodyScene) {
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
        #if DEBUG
        Nano7FrameCounter.shared.requests += 1
        #endif
        framesToDraw = 2
        guard link == nil else { return }
        var made: CADisplayLink?
        let l = CADisplayLink(target: DisplayLinkTarget { [weak self] in
            // The view is gone: stop, or the link would fire for nothing forever.
            guard let self else { made?.invalidate(); return }
            self.drawFrame()
        }, selector: #selector(DisplayLinkTarget.fire))
        made = l
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        l.add(to: .main, forMode: .common)
        link = l
    }

    private func drawFrame() {
        #if DEBUG
        Nano7FrameCounter.shared.ticks += 1
        #endif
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
        #if DEBUG
        Nano7FrameCounter.shared.frameDrawn()
        #endif
    }
}

#if DEBUG
/// `-nano7BodyDebug YES`: counts the body's frames and writes them, with the layout,
/// to Documents/nano7-body.json every second (proves a still body draws nothing).
@MainActor
final class Nano7FrameCounter {
    static let shared = Nano7FrameCounter()
    private var frames = 0
    /// Render requests (scene changes) and display-link callbacks, to find what keeps a link alive.
    var requests = 0
    var ticks = 0
    var wakes = 0
    var layout: [String: Double] = [:]

    var count: Int { frames }
    func frameDrawn() { frames += 1 }

    func startWriting() {
        guard UserDefaults.standard.bool(forKey: "nano7BodyDebug") else { return }
        let url = URL.documentsDirectory.appending(path: "nano7-body.json")
        // Main run loop wake-ups: what an idle app should keep near the 1 s timer below.
        let obs = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue, true, 0) { _, _ in
            MainActor.assumeIsolated { Nano7FrameCounter.shared.wakes += 1 }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), obs, .commonModes)
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            MainActor.assumeIsolated {
                var d: [String: Double] = Nano7FrameCounter.shared.layout
                d["frames"] = Double(Nano7FrameCounter.shared.count)
                d["requests"] = Double(Nano7FrameCounter.shared.requests)
                d["ticks"] = Double(Nano7FrameCounter.shared.ticks)
                d["wakes"] = Double(Nano7FrameCounter.shared.wakes)
                d["time"] = Date().timeIntervalSince1970
                try? JSONSerialization.data(withJSONObject: d, options: [.sortedKeys]).write(to: url)
            }
        }
    }
}
#endif

/// Gives the shell its window, to capture the screen before the body turns.
struct Nano7WindowReader: UIViewRepresentable {
    let onWindow: (UIWindow?) -> Void

    func makeUIView(context: Context) -> WindowProbe {
        let v = WindowProbe()
        v.onWindow = onWindow
        v.isUserInteractionEnabled = false
        return v
    }

    func updateUIView(_ v: WindowProbe, context: Context) {}

    final class WindowProbe: UIView {
        var onWindow: ((UIWindow?) -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            onWindow?(window)
        }
    }
}

/// The glass catches the light as the iPhone tilts: a faint band over the screen that
/// slides against the tilt (parallax between the glass and the display under it).
/// Nothing at rest, so the screen's pixels are untouched when the iPhone is still.
struct Nano7GlassGlare: View {
    let tilt: Nano7Tilt
    let size: CGSize

    var body: some View {
        let amount = min(1, hypot(tilt.x, tilt.y))
        if amount > 0 {
            LinearGradient(stops: [.init(color: .white.opacity(0), location: 0),
                                   .init(color: .white.opacity(0.07 * amount), location: 0.5),
                                   .init(color: .white.opacity(0), location: 1)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
                .frame(width: size.width * 0.9, height: size.height * 1.6)
                .rotationEffect(.degrees(-20))
                .offset(x: -tilt.x * size.width * 0.35, y: tilt.y * size.height * 0.2)
                .frame(width: size.width, height: size.height)
                .clipped()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}
