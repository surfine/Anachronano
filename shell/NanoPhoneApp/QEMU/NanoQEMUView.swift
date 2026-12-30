#if NANO_QEMU
import SwiftUI
import UIKit

private func ft(_ key: String.LocalizationValue) -> String { FirmwareText.t(key) }

/// The firmware's screen without the body, above the same bar. It turns with
/// the iPhone when orientation lock is off.
struct NanoScreenOnlyView: View {
    let face: AppFace
    let size: CGSize
    let insets: EdgeInsets
    @Environment(\.displayScale) private var displayScale
    @State private var turns = 0

    private var canvas: CGSize { CGSize(width: 240, height: face == .nano6 ? 240 : 432) }

    var body: some View {
        let top = insets.top
        let bottom = BodyFirmwareBar.centreY(screenHeight: size.height, safeBottom: insets.bottom) - BodyFirmwareBar.height / 2 - 8
        let area = CGSize(width: size.width, height: max(1, bottom - top))
        let side = turns % 2 != 0
        let box = side ? CGSize(width: area.height, height: area.width) : area
        let keys: CGFloat = 64
        let fit = min(box.width / canvas.width, (box.height - keys) / canvas.height)
        let ppi: CGFloat = face == .nano6 ? 220 : 202
        let real = CGFloat(BodyLook.realPointsPerMM(scale: displayScale)) * 25.4 / ppi
        let scale = BodyLook.shared.realSize ? min(fit, real) : fit
        ZStack {
            Color.black
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                BodyFirmwareScreen(face: face, flat: true)
                    .scaleEffect(scale)
                    .frame(width: canvas.width * scale, height: canvas.height * scale)
                Spacer(minLength: 0)
                keyRow.frame(height: keys)
            }
            .frame(width: box.width, height: box.height)
            .rotationEffect(.degrees(Double(turns * 90)))
            .animation(.easeOut(duration: 0.2), value: turns)
            .position(x: size.width / 2, y: top + area.height / 2)
        }
        .frame(width: size.width, height: size.height)
        .contentShape(.rect)
        .onAppear {
            UIDevice.current.beginGeneratingDeviceOrientationNotifications()
            follow()
        }
        .onDisappear { UIDevice.current.endGeneratingDeviceOrientationNotifications() }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in follow() }
    }

    private func follow() {
        switch UIDevice.current.orientation {
        case .portrait: turns = 0
        case .landscapeLeft: turns = 1
        case .landscapeRight: turns = 3
        default: break
        }
    }

    private var keyRow: some View {
        HStack(spacing: 8) {
            key(4, "speaker.minus", String(localized: "Volume Down"))
            if face == .nano {
                key(2, "playpause", ft("Play/Pause"))
                key(0, "circle", ft("Home"))
            }
            key(3, "speaker.plus", String(localized: "Volume Up"))
            key(1, "power", String(localized: "Sleep/Wake"))
        }
    }

    private func key(_ index: Int32, _ symbol: String, _ label: String) -> some View {
        Button { NanoQEMUEngine.shared.tap(index) } label: {
            Image(systemName: symbol)
                .font(.title3)
                .foregroundStyle(.white)
                .frame(width: 56, height: 48)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(label))
    }
}

/// Restore and restart lose what is on screen: both ask first.
struct NanoQEMUConfirm: ViewModifier {
    let engine: NanoQEMUEngine
    @Binding var pending: Int32

    func body(content: Content) -> some View {
        let loads = pending == Int32(NANO_LOAD)
        content.confirmationDialog(
            loads ? ft("Restore Snapshot?") : ft("Restart?"),
            isPresented: Binding(get: { pending != 0 }, set: { if !$0 { pending = 0 } }),
            titleVisibility: .visible, presenting: pending
        ) { cmd in
            Button(cmd == Int32(NANO_LOAD) ? ft("Restore") : ft("Restart"), role: cmd == Int32(NANO_LOAD) ? .destructive : nil) {
                pending = 0
                engine.control(cmd)
            }
            Button(String(localized: "Cancel"), role: .cancel) { pending = 0 }
        } message: { cmd in
            Text(cmd == Int32(NANO_LOAD) ? ft("Anything since the snapshot is lost.") : ft("iPod restarts. Music and files stay."))
        }
    }
}

struct NanoTouchArea: UIViewRepresentable {
    let engine: NanoQEMUEngine
    let lcd: CGRect
    func makeUIView(context: Context) -> Pad { Pad() }
    func updateUIView(_ view: Pad, context: Context) {
        view.pad = self
        view.isMultipleTouchEnabled = engine.isSix
    }
    final class Pad: UIView {
        var pad: NanoTouchArea?
        private var held = [UITouch]()
        private func send(_ set: Set<UITouch>, _ phase: Int32) {
            guard let pad else { return }
            let engine = pad.engine
            if phase == 1 { held.append(contentsOf: set.filter { !held.contains($0) }) }
            let first = held.first
            if phase == 0 { held.removeAll(where: set.contains) }
            func point(_ touch: UITouch) -> CGPoint {
                let p = touch.location(in: self)
                let x = (p.x-pad.lcd.minX)/max(1,pad.lcd.width)
                let y = (p.y-pad.lcd.minY)/max(1,pad.lcd.height)
                let size = engine.frameSize
                return CGPoint(x: max(0,min(size.width-1,x*size.width)), y: max(0,min(size.height-1,y*size.height)))
            }
            if engine.isSix { engine.fingers(held.prefix(2).map { point($0) }) }
            else if let first {
                let p = point(first)
                engine.touch(x: Int(p.x), y: Int(p.y), down: phase)
            }
        }
        override func touchesBegan(_ t: Set<UITouch>, with event: UIEvent?) { send(t, 1) }
        override func touchesMoved(_ t: Set<UITouch>, with event: UIEvent?) { send(t, -1) }
        override func touchesEnded(_ t: Set<UITouch>, with event: UIEvent?) { send(t, 0) }
        override func touchesCancelled(_ t: Set<UITouch>, with event: UIEvent?) { send(t, 0) }
    }
}
#endif
