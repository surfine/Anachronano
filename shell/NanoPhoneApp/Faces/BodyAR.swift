#if NANO_QEMU
import ARKit
import AVFoundation
import NanoOnWatchCore
import RealityKit
import SwiftUI
import UIKit

private func ft(_ key: String.LocalizationValue) -> String { FirmwareText.t(key) }

/// Keep the replica mounted in its original window. Its window snapshot must
/// never include the camera feed, otherwise each frame captures the last one.
struct BodyARWindow: UIViewRepresentable {
    let face: AppFace

    final class Host: UIView {
        var face: AppFace = .nano
        var overlay: UIWindow?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            close()
            guard let scene = window?.windowScene else { return }
            let layer = UIWindow(windowScene: scene)
            layer.windowLevel = .normal + 1
            layer.rootViewController = UIHostingController(rootView: BodyARScreen(face: face))
            overlay = layer
            layer.isHidden = false
        }

        func close() {
            overlay?.isHidden = true
            overlay?.rootViewController = nil
            overlay = nil
        }
    }

    func makeUIView(context: Context) -> Host {
        let host = Host()
        host.face = face
        host.isUserInteractionEnabled = false
        return host
    }
    func updateUIView(_ view: Host, context: Context) {}
    static func dismantleUIView(_ view: Host, coordinator: ()) { view.close() }
}

/// Places the 3D body at true size on a detected surface, with the live screen.
struct BodyARScreen: View {
    let face: AppFace
    @State private var phase: Phase = .checking
    @State private var placed = false
    @State private var missed = false
    @State private var session = BodyARSession()

    private enum Phase {
        case checking, unsupported, denied, ready
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            switch phase {
            case .checking:
                ProgressView().tint(.white)
            case .unsupported:
                message(ft("AR needs a camera. Use it on iPhone."))
            case .denied:
                VStack(spacing: 16) {
                    Text(ft("Camera access is off. Turn it on in Settings."))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                    Button(ft("Open Settings")) {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    Button(ft("Close")) { close() }.buttonStyle(.bordered)
                }
                .foregroundStyle(.white)
            case .ready:
                BodyARView(face: face, session: session, placed: $placed, missed: $missed)
                    .ignoresSafeArea()
                VStack {
                    HStack {
                        Button(role: .close) { close() } label: { Image(systemName: "xmark").frame(width: 30, height: 30) }
                            .buttonStyle(.glass).buttonBorderShape(.circle)
                            .accessibilityLabel(Text(ft("Close")))
                        Spacer()
                            .allowsHitTesting(false)
                        if placed {
                            Button(ft("Reset")) { session.reset(); placed = false }.buttonStyle(.glass)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 12)
                    Spacer()
                        .allowsHitTesting(false)
                    if let hint {
                        Text(hint)
                            .font(.subheadline.weight(.medium))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(.regularMaterial, in: .capsule)
                            .padding(.horizontal, 24)
                            .padding(.bottom, 16)
                            .allowsHitTesting(false)
                    }
                    if placed && BodyFirmware.shared.runs(face) { keyStrip.padding(.bottom, 20) }
                }
                .foregroundStyle(.white)
            }
        }
        .environment(\.colorScheme, .dark)
        .statusBarHidden(true)
        .task { await prepare() }
        .onDisappear { session.stop() }
        .accessibilityIdentifier("body.ar.screen")
    }

    private var hint: String? {
        if !placed { return missed ? ft("No surface found there. Move iPhone slowly and try again.")
                                   : ft("Point the camera at a table, then tap to place.") }
        if NanoJIT.shared.holdsEngine { return ft("Close AR to finish turning on JIT.") }
        return ft("Drag to move. Twist to turn. Pinch outside the screen to resize.")
    }

    private var keyStrip: some View {
        HStack(spacing: 4) {
            key(String(localized: "Volume Down"), "speaker.minus.fill", 4)
            if face == .nano {
                key(ft("Play/Pause"), "playpause.fill", 2)
                key(ft("Home"), "circle", 0)
            }
            key(String(localized: "Sleep/Wake"), "power", 1)
            key(String(localized: "Volume Up"), "speaker.plus.fill", 3)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .glassEffect(.regular, in: .capsule)
    }

    private func key(_ title: String, _ symbol: String, _ index: Int32) -> some View {
        Button { NanoQEMUEngine.shared.tap(index) } label: {
            Image(systemName: symbol).font(.body.weight(.semibold)).frame(width: 48, height: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(title))
    }

    private func message(_ text: String) -> some View {
        VStack(spacing: 16) {
            Text(text)
                .font(.body)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Button(ft("Close")) { close() }
                .buttonStyle(.borderedProminent)
        }
        .foregroundStyle(.white)
    }

    private func close() {
        session.stop()
        BodyLook.shared.showsAR = false
    }

    private func prepare() async {
        #if targetEnvironment(simulator)
        phase = .unsupported
        return
        #else
        guard ARWorldTrackingConfiguration.isSupported else {
            phase = .unsupported
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            phase = .ready
        case .notDetermined:
            let ok = await AVCaptureDevice.requestAccess(for: .video)
            phase = ok ? .ready : .denied
        default:
            phase = .denied
        }
        #endif
    }
}

/// Holds the AR session so SwiftUI can reset and stop it.
@MainActor
final class BodyARSession {
    weak var controller: BodyARController?
    func reset() { controller?.resetPlacement() }
    func stop() { controller?.stop() }
}

struct BodyARView: UIViewRepresentable {
    let face: AppFace
    let session: BodyARSession
    @Binding var placed: Bool
    @Binding var missed: Bool

    func makeUIView(context: Context) -> BodyARTouchView {
        let view = BodyARTouchView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)
        let controller = BodyARController(face: face, view: view) { placed = $0; missed = false }
        controller.onMiss = { missed = true }
        view.controller = controller
        session.controller = controller
        view.isMultipleTouchEnabled = true
        view.session.delegate = controller
        return view
    }

    func updateUIView(_ view: BodyARTouchView, context: Context) {}

    static func dismantleUIView(_ view: BodyARTouchView, coordinator: ()) {
        view.controller?.stop()
        view.controller = nil
    }
}

/// Raw touches, so a press on the iPod's screen lasts as long as the finger stays.
final class BodyARTouchView: ARView {
    var controller: BodyARController?
    private let coach = ARCoachingOverlayView()

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        if coach.superview == nil {
            coach.session = session
            coach.goal = .horizontalPlane
            coach.activatesAutomatically = true
            coach.translatesAutoresizingMaskIntoConstraints = false
            addSubview(coach)
            NSLayoutConstraint.activate([
                coach.leadingAnchor.constraint(equalTo: leadingAnchor),
                coach.trailingAnchor.constraint(equalTo: trailingAnchor),
                coach.topAnchor.constraint(equalTo: topAnchor),
                coach.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        }
        controller?.start()
    }

    override func touchesBegan(_ t: Set<UITouch>, with e: UIEvent?) { controller?.began(t, e) }
    override func touchesMoved(_ t: Set<UITouch>, with e: UIEvent?) { controller?.moved(t, e) }
    override func touchesEnded(_ t: Set<UITouch>, with e: UIEvent?) { controller?.ended(t, cancelled: false) }
    override func touchesCancelled(_ t: Set<UITouch>, with e: UIEvent?) { controller?.ended(t, cancelled: true) }
}

/// World tracking, tap to place, drag to move, twist to turn, live screen, touch.
@MainActor
final class BodyARController: NSObject {
    let face: AppFace
    unowned let view: ARView
    let onPlaced: (Bool) -> Void
    var onMiss: (() -> Void)?

    private var seven: Nano7BodyScene?
    private var six: Nano6BodyScene?
    private var anchor: AnchorEntity?
    private let holder = Entity()
    private var body: Entity?
    private var screen = BoundingBox.empty
    private var displayLink: CADisplayLink?
    private var lastShot: CFTimeInterval = 0
    private var lastHash: UInt64 = 0
    private var yaw: Float = 0
    private var spot = SIMD3<Float>()

    private enum Grip { case none, place(CGPoint), screen, key, move(SIMD3<Float>) }
    private var grip = Grip.none
    private var finger: UITouch?
    private var last = (x: 0, y: 0)
    private var pressedAt: CFTimeInterval = 0

    private var live: Bool { BodyFirmware.shared.runs(face) }
    private var started = false

    init(face: AppFace, view: ARView, onPlaced: @escaping (Bool) -> Void) {
        self.face = face
        self.view = view
        self.onPlaced = onPlaced
    }

    func start() {
        guard !started else { return }
        started = true
        let config = ARWorldTrackingConfiguration()
        config.planeDetection = [.horizontal]
        config.environmentTexturing = .automatic
        view.session.delegate = self
        view.environment.background = .cameraFeed()
        view.session.run(config, options: [.resetTracking, .removeExistingAnchors])
        view.renderOptions.insert(.disableMotionBlur)

        let id = BodyLook.shared.colorID(for: face)
        let light: Entity
        let model: Entity
        if face == .nano6 {
            let scene = Nano6BodyScene()
            scene.apply(color: Nano6BodyColor.named(id))
            light = scene.detachBody()
            screen = scene.displayBounds
            model = scene.body
            six = scene
        } else {
            let scene = Nano7BodyScene()
            scene.apply(color: Nano7BodyColor.named(id))
            light = scene.detachBody()
            screen = scene.displayBounds
            model = scene.body
            seven = scene
        }
        body = model
        // The model is in millimetres. Lie on the table, glass up.
        let bounds = model.visualBounds(relativeTo: model)
        model.scale = SIMD3(repeating: 0.001)
        model.orientation = simd_quatf(angle: -.pi / 2, axis: [1, 0, 0])
        model.position = [0, -bounds.min.z * 0.001 + 0.0005, 0]
        holder.addChild(model)
        holder.addChild(light)
        if !live { show(BodyLook.shared.replicaScreen) }
        nano_log("ar: started, screen \(screen.extents)")

        let link = CADisplayLink(target: BodyARLinkTarget { [weak self] in self?.tick() },
                                 selector: #selector(BodyARLinkTarget.fire))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 10, maximum: 20, preferred: 15)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    func stop() {
        guard started else { return }
        started = false
        release()
        displayLink?.invalidate()
        displayLink = nil
        view.session.pause()
    }

    func resetPlacement() {
        release()
        twist = nil
        span = nil
        holder.scale = .one
        holder.removeFromParent()
        if let anchor { view.scene.removeAnchor(anchor) }
        anchor = nil
        onPlaced(false)
    }

    // MARK: Touches

    func began(_ touches: Set<UITouch>, _ event: UIEvent?) {
        let all = event?.allTouches?.filter { $0.phase != .ended && $0.phase != .cancelled } ?? []
        if all.count >= 2, anchor != nil {
            if case .screen = grip { return }
            guard all.count == 2 else { twist = nil; span = nil; return }
            let pair = Array(all)
            let overGlass = pair.contains { touch in
                onGlass(touch.location(in: view)).map(inside) ?? false
            }
            guard !overGlass else { return }
            span = distance(pair)
            release()
            grip = .none
            twist = angle(Array(all))
            return
        }
        guard finger == nil, let t = touches.first else { return }
        finger = t
        let p = t.location(in: view)
        guard anchor != nil else { grip = .place(p); return }
        if live, let mm = onGlass(p) {
            if inside(mm) {
                grip = .screen
                pressedAt = CACurrentMediaTime()
                send(mm, down: 1)
                return
            }
            if face == .nano {
                let h = Nano7BodySpec.homeCentre
                if hypot(Double(mm.x) - h.x, Double(mm.y) - h.y) <= Nano7BodySpec.homeDiameter / 2 + 1.5 {
                    grip = .key
                    NanoQEMUEngine.shared.button(0, down: true)
                    return
                }
            }
        }
        grip = onTable(p).map { .move(spot - $0) } ?? .none
    }

    private var twist: CGFloat?
    private var span: CGFloat?

    private func distance(_ touches: [UITouch]) -> CGFloat {
        let a = touches[0].location(in: view), b = touches[1].location(in: view)
        return hypot(a.x - b.x, a.y - b.y)
    }

    func moved(_ touches: Set<UITouch>, _ event: UIEvent?) {
        if let before = twist {
            let all = Array(event?.allTouches ?? []).filter { $0.phase != .ended && $0.phase != .cancelled }
            guard all.count == 2 else { return }
            let next = distance(all)
            if let span, span > 1, next > 1 {
                let scale = holder.scale.x * Float(next / span)
                holder.scale = SIMD3(repeating: min(10, max(0.5, scale)))
            }
            span = next
            let now = angle(all)
            var d = now - before
            if d > .pi { d -= 2 * .pi } else if d < -.pi { d += 2 * .pi }
            yaw -= Float(d)
            twist = now
            holder.orientation = simd_quatf(angle: yaw, axis: [0, 1, 0])
            return
        }
        guard let t = finger, touches.contains(t) else { return }
        let p = t.location(in: view)
        switch grip {
        case .screen: if let mm = onGlass(p) { send(mm, down: -1) }
        case .move(let offset):
            if let q = onTable(p) { spot = q + offset; holder.position = spot }
        default: break
        }
    }

    func ended(_ touches: Set<UITouch>, cancelled: Bool) {
        twist = nil
        span = nil
        guard let t = finger, touches.contains(t) else { return }
        if case .place(let start) = grip, !cancelled {
            let p = t.location(in: view)
            if hypot(p.x - start.x, p.y - start.y) < 20 { place(at: p) }
        }
        release()
    }

    private func angle(_ t: [UITouch]) -> CGFloat {
        let s = t.sorted { ObjectIdentifier($0) < ObjectIdentifier($1) }
        let a = s[0].location(in: view), b = s[1].location(in: view)
        return atan2(b.y - a.y, b.x - a.x)
    }

    private func release() {
        switch grip {
        case .screen:
            // The firmware polls its touch panel: a tap must last a moment.
            let wait = max(0, 0.08 - (CACurrentMediaTime() - pressedAt))
            let (x, y) = last
            let six = face == .nano6
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
                if six { NanoQEMUEngine.shared.fingers([]) } else { NanoQEMUEngine.shared.touch(x: x, y: y, down: 0) }
            }
        case .key: NanoQEMUEngine.shared.button(0, down: false)
        default: break
        }
        grip = .none
        finger = nil
    }

    // MARK: Geometry

    private func place(at p: CGPoint) {
        let hit = view.raycast(from: p, allowing: .existingPlaneGeometry, alignment: .horizontal).first
        guard let hit else {
            nano_log("ar: no surface")
            onMiss?()
            return
        }
        let c = hit.worldTransform.columns.3
        let a = AnchorEntity(world: SIMD3(c.x, c.y, c.z))
        // The top of the iPod points away from the viewer.
        let cam = view.cameraTransform.translation
        yaw = atan2(cam.x - c.x, cam.z - c.z)
        holder.orientation = simd_quatf(angle: yaw, axis: [0, 1, 0])
        spot = .zero
        holder.position = spot
        a.addChild(holder)
        view.scene.addAnchor(a)
        anchor = a
        lastHash = 0
        onPlaced(true)
        nano_log("ar: placed")
        tick()
    }

    /// Where the ray through `p` meets the table, relative to the anchor.
    private func onTable(_ p: CGPoint) -> SIMD3<Float>? {
        guard let anchor, let ray = view.ray(through: p), ray.direction.y < -0.01 else { return nil }
        let o = anchor.position(relativeTo: nil)
        let t = (o.y - ray.origin.y) / ray.direction.y
        guard t > 0, t < 5 else { return nil }
        return ray.origin + ray.direction * t - o
    }

    /// Where the ray through `p` meets the glass, in the body's millimetres.
    private func onGlass(_ p: CGPoint) -> SIMD2<Float>? {
        guard let body, let ray = view.ray(through: p) else { return nil }
        let o = body.convert(position: ray.origin, from: nil)
        let d = body.convert(direction: ray.direction, from: nil)
        guard d.z < -1e-5 else { return nil }
        let t = (screen.center.z - o.z) / d.z
        guard t > 0 else { return nil }
        let q = o + d * t
        return [q.x, q.y]
    }

    private func inside(_ mm: SIMD2<Float>) -> Bool {
        mm.x >= screen.min.x && mm.x <= screen.max.x && mm.y >= screen.min.y && mm.y <= screen.max.y
    }

    private func send(_ mm: SIMD2<Float>, down: Int32) {
        let size = NanoQEMUEngine.shared.frameSize
        let u = min(max((mm.x - screen.min.x) / screen.extents.x, 0), 0.999)
        let v = min(max((screen.max.y - mm.y) / screen.extents.y, 0), 0.999)
        last = (Int(u * Float(size.width)), Int(v * Float(size.height)))
        if face == .nano6 {
            NanoQEMUEngine.shared.fingers([CGPoint(x: last.x, y: last.y)])
        } else {
            NanoQEMUEngine.shared.touch(x: last.x, y: last.y, down: down)
        }
    }

    // MARK: Screen

    private func show(_ image: CGImage?) {
        seven?.setDisplay(image)
        six?.setDisplay(image)
    }

    private func tick() {
        let now = CACurrentMediaTime()
        guard anchor != nil, now - lastShot > 1.0 / 16 else { return }
        if !live {
            lastShot = now
            if let image = BodyLook.shared.captureScreen?() { show(image) }
            return
        }
        guard NanoQEMUEngine.shared.hasVisibleFrame,
              let image = nano_qemu_surface_snapshot() else { return }
        lastShot = now
        if let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) {
            let h = NanoQEMUEngine.hash(bytes, count: CFDataGetLength(data)).0
            guard h != lastHash else { return }
            lastHash = h
        }
        show(image)
    }
}

extension BodyARController: ARSessionDelegate {
    nonisolated func session(_ session: ARSession, didFailWithError error: Error) {
        let text = error.localizedDescription
        Task { @MainActor in nano_log("ar: failed \(text)") }
    }

    nonisolated func sessionWasInterrupted(_ session: ARSession) {
        Task { @MainActor in nano_log("ar: interrupted") }
    }

    nonisolated func sessionInterruptionEnded(_ session: ARSession) {
        Task { @MainActor in
            guard self.started else { return }
            let config = ARWorldTrackingConfiguration()
            config.planeDetection = [.horizontal]
            self.view.session.run(config, options: [.resetTracking, .removeExistingAnchors])
            nano_log("ar: resumed")
        }
    }
}

private final class BodyARLinkTarget: NSObject {
    let fireBlock: () -> Void
    init(_ fireBlock: @escaping () -> Void) { self.fireBlock = fireBlock }
    @objc func fire() { fireBlock() }
}
#endif
