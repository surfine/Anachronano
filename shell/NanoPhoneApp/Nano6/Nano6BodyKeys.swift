#if NANO_QEMU
import NanoOnWatchCore
import SwiftUI

/// The machine's button behind each key on the nano 6 body's top end. The raw
/// values are the engine's button indices (0 Home, 1 Power, 2 Play, 3 Volume +,
/// 4 Volume -); the places come from the Core's body spec (Apple's drawing).
enum Nano6BodyButton: Int32, CaseIterable, Sendable {
    case volumeDown = 4
    case volumeUp = 3
    case sleep = 1

    /// The key on the body this button belongs to.
    var key: Nano6BodySpec.Key {
        switch self {
        case .volumeDown: return .volumeDown
        case .volumeUp: return .volumeUp
        case .sleep: return .sleep
        }
    }

    /// The key's name, in the app's language: the screen reader says it.
    var label: String {
        switch self {
        case .volumeDown: return String(localized: "Volume Down")
        case .volumeUp: return String(localized: "Volume Up")
        case .sleep: return String(localized: "Sleep/Wake")
        }
    }

    /// The name a test looks the key up by, whatever language the app is in.
    var identifier: String {
        switch self {
        case .volumeDown: return "nano6.volumeDown"
        case .volumeUp: return "nano6.volumeUp"
        case .sleep: return "nano6.sleep"
        }
    }

    /// Which of the scene's two volume keys this is, in the scene's order
    /// ("−" then "+"). The sleep key is not one of them.
    var volumeIndex: Int? {
        switch self {
        case .volumeDown: return 0
        case .volumeUp: return 1
        case .sleep: return nil
        }
    }
}

/// A key on a body's edge. A finger that holds still presses the machine's
/// key; a finger that moves turns the body instead, the way the rim does. The
/// short wait keeps a turn from also clicking the key.
struct BodyKeyPad: View {
    /// The engine's button index.
    let index: Int32
    let label: String
    let identifier: String
    let rect: CGRect
    /// The machine's key: down and up.
    let onPress: (Bool) -> Void
    /// The body starts to turn (the screen is captured before it goes dark).
    let onTurnStart: () -> Void
    let onTurn: (CGSize) -> Void
    let onTurnEnd: () -> Void

    @State private var pressed = false
    @State private var turning = false
    @State private var dwell: Task<Void, Never>?

    /// How long a finger has to hold still before it means "press the key".
    private static let dwellNanoseconds: UInt64 = 90_000_000
    /// How far a finger may drift before the gesture means "turn the body".
    private static let turnSlop: CGFloat = 6

    var body: some View {
        Color.clear
            .frame(width: rect.width, height: rect.height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        if turning {
                            onTurn(v.translation)
                            return
                        }
                        if abs(v.translation.width) > Self.turnSlop || abs(v.translation.height) > Self.turnSlop {
                            // It is a turn, not a press.
                            turning = true
                            dwell?.cancel()
                            dwell = nil
                            releasePress()
                            onTurnStart()
                            onTurn(v.translation)
                            return
                        }
                        if !pressed, dwell == nil { startDwell() }
                    }
                    .onEnded { _ in
                        dwell?.cancel()
                        dwell = nil
                        if turning {
                            turning = false
                            onTurnEnd()
                            return
                        }
                        // A quick tap lifts before the wait is over: press it now.
                        if !pressed { pressDown() }
                        releasePress()
                    }
            )
            .position(x: rect.midX, y: rect.midY)
            .accessibilityElement()
            .accessibilityLabel(Text(label))
            .accessibilityIdentifier(identifier)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { pressDown(); releasePress() }
            .onDisappear { dwell?.cancel(); releasePress() }
    }

    /// The key goes down: the machine hears it and the key sinks into its slot.
    private func pressDown() {
        guard !pressed else { return }
        pressed = true
        onPress(true)
        if index == 1 {
            Nano7Haptics.shared.homeDown()
        } else {
            Nano7Haptics.shared.volumeKey()
        }
    }

    /// The key comes up.
    private func releasePress() {
        guard pressed else { return }
        pressed = false
        onPress(false)
        if index == 1 { Nano7Haptics.shared.homeUp() }
    }

    private func startDwell() {
        dwell = Task { @MainActor in
            try? await Task.sleep(nanoseconds: Self.dwellNanoseconds)
            guard !Task.isCancelled, !turning else { return }
            pressDown()
        }
    }
}
#endif
