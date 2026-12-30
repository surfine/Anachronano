import CoreGraphics

/// What a drag on the 3D body's rim does.
///
/// The nano's swipe back starts anywhere on its screen and moves right (user guide:
/// "swipe right to go back"); on a body this size a thumb often lands on the rim just
/// left of the screen. So a drag that starts in that strip, level with the screen, and
/// heads right is the swipe back, when an app is open and the screen faces the user.
/// Every other rim drag turns the body. The decision is made once, on the drag's first
/// movement, and holds until the finger lifts: one gesture never does both.
public enum Nano7RimDrag: Equatable, Sendable {
    case turn, swipeBack

    /// Rightward must clearly dominate: a diagonal drag turns the body.
    public static let horizontalRatio: CGFloat = 1.5

    public static func classify(start: CGPoint, translation: CGSize, display: CGRect, canSwipeBack: Bool) -> Nano7RimDrag {
        guard canSwipeBack else { return .turn }
        let inLeftStrip = start.x < display.minX && start.y >= display.minY && start.y <= display.maxY
        let headsRight = translation.width > 0 && abs(translation.width) > abs(translation.height) * horizontalRatio
        return inLeftStrip && headsRight ? .swipeBack : .turn
    }
}
