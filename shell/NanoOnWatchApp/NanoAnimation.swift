import NanoOnWatchCore
import SwiftUI

// Turns rows of `PlayerTransitions` (the single timing table in Core) into SwiftUI values.
// Screens read their durations and curves only through these two helpers.

extension Animation {
    static func nano(_ timing: PlayerTiming) -> Animation {
        let base: Animation
        switch timing.curve {
        case .easeIn: base = timing.duration.map { .easeIn(duration: $0) } ?? .easeIn
        case .easeOut: base = timing.duration.map { .easeOut(duration: $0) } ?? .easeOut
        case .quadraticEaseOut:
            base = timing.duration.map {
                .timingCurve(1.0 / 3.0, 2.0 / 3.0, 2.0 / 3.0, 1.0, duration: $0)
            } ?? .easeOut
        case .easeInOut: base = timing.duration.map { .easeInOut(duration: $0) } ?? .easeInOut
        case .linear: base = timing.duration.map { .linear(duration: $0) } ?? .linear
        case .snappy: base = timing.duration.map { .snappy(duration: $0) } ?? .snappy
        case .systemDefault: base = .default
        }
        let repeated = timing.repeatsAutoreversing ? base.repeatForever(autoreverses: true) : base
        return timing.delay > 0 ? repeated.delay(timing.delay) : repeated
    }
}

extension AnyTransition {
    /// `direction` matters only for `slideByDirection`: after a push the new screen
    /// comes in from the right and the old one leaves to the left; after a pop the
    /// reverse (nano 6 `fullscreen_menu_transitions`).
    static func nano(_ kind: PlayerTransitionKind, direction: PlayerNavigationDirection = .push) -> AnyTransition {
        switch kind {
        case .moveFromTrailing: .move(edge: .trailing)
        case .slideByDirection:
            direction == .push
                ? .asymmetric(insertion: .move(edge: .trailing), removal: .move(edge: .leading))
                : .asymmetric(insertion: .move(edge: .leading), removal: .move(edge: .trailing))
        case .opacity: .opacity
        }
    }
}

/// The route stack's motion. A launch from a home icon grows the app screen from the
/// icon's frame to the full canvas (`springboard_launch_transition` T10N 0x0dad1a20);
/// going home fades the app out (`poptotop_transition` T10N 0x0dad1a21); every other
/// push and pop slides x ±240 (`fullscreen_menu_transitions`).
///
/// It reads the store's direction and depth when the transition runs, not when the
/// leaving view was last drawn, so a pop right after a push still moves the right way.
struct NanoRouteTransition: Transition {
    let store: PlayerOSStore
    let launchFrame: CGRect?
    let canvasHeight: CGFloat
    let reduceMotion: Bool
    var width: CGFloat = 240

    func body(content: Content, phase: TransitionPhase) -> some View {
        let motion = motion(for: phase)
        return content
            .scaleEffect(x: motion.scaleX, y: motion.scaleY, anchor: .center)
            .offset(x: motion.offsetX, y: motion.offsetY)
            .opacity(motion.opacity)
    }

    private struct Motion {
        var scaleX: CGFloat = 1
        var scaleY: CGFloat = 1
        var offsetX: CGFloat = 0
        var offsetY: CGFloat = 0
        var opacity: Double = 1
    }

    private func motion(for phase: TransitionPhase) -> Motion {
        switch phase {
        case .identity:
            return Motion()
        case .willAppear:
            if store.navigationDirection == .push, store.navigationStack.count == 1,
               let frame = launchFrame, width > 0, canvasHeight > 0 {
                if reduceMotion { return Motion(opacity: 0) }
                return Motion(
                    scaleX: frame.width / width,
                    scaleY: frame.height / canvasHeight,
                    offsetX: frame.midX - width / 2,
                    offsetY: frame.midY - canvasHeight / 2
                )
            }
            let push = store.navigationDirection == .push
            return Motion(offsetX: push ? width : -width)
        case .didDisappear:
            if store.navigationStack.isEmpty { return Motion(opacity: 0) }
            let push = store.navigationDirection == .push
            return Motion(offsetX: push ? -width : width)
        }
    }
}

/// A contextual menu panel sliding in from y = +240 and back out (firmware
/// `ButtonContextualMenu_Template` T10N 0x0dad18fc, linear 270 ms). With reduce motion
/// it is a plain fade instead.
struct NanoPanelTransition: Transition {
    let reduceMotion: Bool
    var height: CGFloat = 240

    func body(content: Content, phase: TransitionPhase) -> some View {
        content
            .offset(y: reduceMotion ? 0 : (phase == .identity ? 0 : height))
            .opacity(reduceMotion && phase != .identity ? 0 : 1)
    }
}

/// An alert card scaling up from 0.8 while fading in, and fading out on dismissal
/// (firmware `Notification_Overlay` T10N 0x0dad1a14). The pop keyframes were not
/// decoded, so the 0.8 scale start is NOT FROM FIRMWARE. With reduce motion it is a
/// plain fade.
struct NanoAlertCardTransition: Transition {
    let reduceMotion: Bool

    func body(content: Content, phase: TransitionPhase) -> some View {
        content
            .scaleEffect(scale(phase))
            .opacity(phase == .identity ? 1 : 0)
    }

    private func scale(_ phase: TransitionPhase) -> CGFloat {
        if phase == .willAppear && !reduceMotion { return 0.8 }
        return 1
    }
}
