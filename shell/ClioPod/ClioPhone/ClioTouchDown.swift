import SwiftUI
import UIKit

/// Reports a finger landing, at the moment it lands, and then steps aside:
/// it fails at once, so every other gesture on the view still works.
struct ClioTouchDown: UIGestureRecognizerRepresentable {
    let action: (CGPoint) -> Void

    func makeUIGestureRecognizer(context: Context) -> Recognizer {
        let recognizer = Recognizer()
        recognizer.cancelsTouchesInView = false
        recognizer.delaysTouchesBegan = false
        recognizer.delaysTouchesEnded = false
        return recognizer
    }

    func updateUIGestureRecognizer(_ recognizer: Recognizer, context: Context) {
        recognizer.onTouch = { [action] point in action(point) }
    }

    func handleUIGestureRecognizerAction(_ recognizer: Recognizer, context: Context) {}

    final class Recognizer: UIGestureRecognizer {
        var onTouch: ((CGPoint) -> Void)?

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            if let touch = touches.first, let view {
                onTouch?(touch.location(in: view))
            }
            state = .failed
        }

        override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
        override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    }
}
