import NanoOnWatchCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Catches the pulls that the system's zoom lets go.
///
/// The system closes Now Playing under the finger. Its recogniser gives up
/// when the first steps of a drag are long, from under 10 pt to over 30 pt in
/// one event: a quick flick, or a frame that came late (iOS 27.2, measured
/// 2026-12-23: 4 of 16 pulls on an iPhone on its side). This one only
/// watches. When a pull ends and nothing is closing, it closes Now Playing.
#if os(iOS)
struct ClioPullCatch: UIGestureRecognizerRepresentable {
    /// Another drag has the finger (the progress line).
    var isBusy: () -> Bool
    var close: () -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = false
        pan.delegate = context.coordinator
        return pan
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        guard pan.state == .ended, !isBusy(), let window = pan.view?.window else { return }
        let moved = pan.translation(in: window).y
        let end = ClioGesture.project(x: Double(moved), v: Double(pan.velocity(in: window).y))
        guard moved > 0, end > Double(window.bounds.height) / 3 else { return }
        var top = window.rootViewController
        while let next = top?.presentedViewController { top = next }
        // A coordinator means the system has it: the page is following the
        // finger, closing, or still opening.
        guard let top, top.transitionCoordinator == nil, !top.isBeingDismissed else { return }
        close()
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return true }
            let v = pan.velocity(in: pan.view)
            return v.y > abs(v.x)
        }

        /// A list under the finger that has been scrolled scrolls back first.
        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            var view = touch.view
            while let now = view {
                if let list = now as? UIScrollView, list.contentOffset.y > -list.adjustedContentInset.top + 1 { return false }
                view = now.superview
            }
            return true
        }

        func gestureRecognizer(_ recognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
}
#else
/// No pull-to-close on the Mac or Apple TV: closing is Esc, the shell's Back
/// or the remote's Menu.
struct ClioPullCatch {
    var isBusy: () -> Bool
    var close: () -> Void
}
#endif
