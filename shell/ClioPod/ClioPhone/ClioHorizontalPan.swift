import NanoOnWatchCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// A sideways drag that starts only when the finger moves more across than
/// down. A drag that starts downward never begins here, so the system keeps
/// it: in Now Playing that is the zoom's pull down to close. A SwiftUI
/// `DragGesture` on the same view took every drag and the pull never closed.
#if os(iOS)
struct ClioHorizontalPan: UIGestureRecognizerRepresentable {
    struct Value {
        /// In window coordinates, like `DragGesture`'s `.global` space.
        var startLocation: CGPoint
        var translation: CGSize
        var velocity: CGSize
    }

    /// Local navigation gets first refusal only for the directions it owns.
    var accepts: ((CGFloat) -> Bool)? = nil
    /// Now Playing: sideways is the page's (its pages, its songs). The system's
    /// zoom also closes the page on a swipe to the right, so a swipe back to the
    /// last page or song closed Now Playing instead; it waits here until the drag
    /// turns out to be a pull down. A swipe from the left edge stays the system's.
    var ownsSideways = false
    var onChanged: (Value) -> Void
    var onEnded: (Value) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        context.coordinator.accepts = accepts
        context.coordinator.ownsSideways = ownsSideways
        pan.delegate = context.coordinator
        pan.cancelsTouchesInView = accepts != nil
        pan.delaysTouchesEnded = accepts != nil
        return pan
    }

    func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
        context.coordinator.accepts = accepts
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        let window = pan.view?.window
        let t = pan.translation(in: window)
        let v = pan.velocity(in: window)
        switch pan.state {
        case .began:
            let now = pan.location(in: window)
            context.coordinator.start = CGPoint(x: now.x - t.x, y: now.y - t.y)
            onChanged(value(t, v, context))
        case .changed:
            onChanged(value(t, v, context))
        case .ended:
            onEnded(value(t, v, context))
        case .cancelled, .failed:
            onEnded(value(.zero, .zero, context))
        default:
            break
        }
    }

    private func value(_ t: CGPoint, _ v: CGPoint, _ context: Context) -> Value {
        Value(startLocation: context.coordinator.start,
              translation: CGSize(width: t.x, height: t.y),
              velocity: CGSize(width: v.x, height: v.y))
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var accepts: ((CGFloat) -> Bool)?
        var ownsSideways = false
        var start: CGPoint = .zero

        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return true }
            let v = pan.velocity(in: pan.view)
            if ownsSideways {
                let window = pan.view?.window
                guard pan.location(in: window).x - pan.translation(in: window).x > ClioGesture.edge else { return false }
            }
            return abs(v.x) > abs(v.y) && (accepts?(v.x) ?? true)
        }

        func gestureRecognizer(_ recognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            accepts == nil && !(ownsSideways && isSystems(other))
        }

        /// A pan that neither ClioPod nor a list put there.
        private func isSystems(_ other: UIGestureRecognizer) -> Bool {
            other is UIPanGestureRecognizer && !(other.view is UIScrollView)
                && !(other.delegate is Coordinator) && !(other.delegate is ClioPullCatch.Coordinator)
        }

        func gestureRecognizer(_ recognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            if ownsSideways, isSystems(other) { return true }
            guard accepts != nil, let view = recognizer.view else { return false }
            // Taps wait (SwiftUI's buttons are taps), or a swipe across a song would
            // also play it. A long press must not: this drag has not failed while the
            // finger rests, so the menu stayed shut and letting go counted as a tap.
            if other is UITapGestureRecognizer { return true }
            guard other is UIPanGestureRecognizer else { return false }
            var responder: UIResponder? = view
            while let next = responder?.next {
                if let controller = next as? UIViewController, let nav = controller.navigationController {
                    return other === nav.interactiveContentPopGestureRecognizer || other === nav.interactivePopGestureRecognizer
                }
                responder = next
            }
            return false
        }
    }
}

extension View {
    /// These pages are local state within one stack destination. A system pop
    /// here would skip the album list or the parent settings page.
    func clioLocalBack(enabled: Bool, action: @escaping () -> Void) -> some View {
        modifier(ClioLocalBack(enabled: enabled, action: action))
    }
}

private struct ClioLocalBack: ViewModifier {
    let enabled: Bool
    let action: () -> Void
    @State private var width: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .gesture(ClioHorizontalPan(accepts: { enabled && $0 > 0 }, onChanged: { _ in }, onEnded: { value in
                // Past the middle or with a flick, like every other way back.
                guard value.translation.width > 0,
                      ClioGesture.returns(x: value.translation.width, v: value.velocity.width, width: width) else { return }
                action()
            }))
    }
}

/// An upward-only vertical drag. Downward pulls never begin here, so the
/// system's `.fullScreenCover` pull-to-dismiss remains completely untouched,
/// and horizontal drags belong to `ClioHorizontalPan`.
struct ClioUpwardPan: UIGestureRecognizerRepresentable {
    var accepts: () -> Bool = { true }
    var onChanged: (ClioHorizontalPan.Value) -> Void
    var onEnded: (ClioHorizontalPan.Value) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        context.coordinator.accepts = accepts
        pan.delegate = context.coordinator
        pan.cancelsTouchesInView = true
        pan.delaysTouchesEnded = true
        return pan
    }

    func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
        context.coordinator.accepts = accepts
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        let window = pan.view?.window
        let t = pan.translation(in: window)
        let v = pan.velocity(in: window)
        switch pan.state {
        case .began:
            let now = pan.location(in: window)
            context.coordinator.start = CGPoint(x: now.x - t.x, y: now.y - t.y)
            onChanged(value(t, v, context))
        case .changed:
            onChanged(value(t, v, context))
        case .ended:
            onEnded(value(t, v, context))
        case .cancelled, .failed:
            onEnded(value(.zero, .zero, context))
        default:
            break
        }
    }

    private func value(_ t: CGPoint, _ v: CGPoint, _ context: Context) -> ClioHorizontalPan.Value {
        ClioHorizontalPan.Value(startLocation: context.coordinator.start,
                                translation: CGSize(width: t.x, height: t.y),
                                velocity: CGSize(width: v.x, height: v.y))
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var accepts: () -> Bool = { true }
        var start: CGPoint = .zero

        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return true }
            let v = pan.velocity(in: pan.view)
            return v.y < 0 && abs(v.y) > abs(v.x) * 1.15 && accepts()
        }
    }
}
#else
/// The Mac and Apple TV have no touch gestures: the same value and call sites,
/// never started (the keyboard, mouse and remote do the work there).
struct ClioHorizontalPan {
    struct Value {
        var startLocation: CGPoint
        var translation: CGSize
        var velocity: CGSize
    }
    var accepts: ((CGFloat) -> Bool)? = nil
    var ownsSideways = false
    var onChanged: (Value) -> Void
    var onEnded: (Value) -> Void
}

struct ClioUpwardPan {
    var accepts: () -> Bool = { true }
    var onChanged: (ClioHorizontalPan.Value) -> Void
    var onEnded: (ClioHorizontalPan.Value) -> Void
}

extension View {
    /// No sideways swipe back on the Mac or TV: the toolbar and keyboard do it.
    func clioLocalBack(enabled: Bool, action: @escaping () -> Void) -> some View { self }
}
#endif
