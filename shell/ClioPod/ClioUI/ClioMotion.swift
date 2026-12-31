import SwiftUI

/// Motion tokens. Everything that moves does so on critically damped springs, so it
/// can be interrupted and retargeted at any moment. Two things are timed instead: the
/// turnstile, whose curve was measured, and Reduce Motion's short fade.
nonisolated enum ClioMotion {
    static let wordRiseDuration: TimeInterval = 0.42
    static let wordFadeDuration: TimeInterval = 0.28
    static let readingLineDuration: TimeInterval = 0.28
    static let lightCrossfadeDuration: TimeInterval = 0.70
    static let freezeDuration: TimeInterval = 0.90
    static let thawDuration: TimeInterval = 0.60
    static let reducedDuration: TimeInterval = 0.20
    static let stackStagger: TimeInterval = 0.04
    static let stackRiseOffset: CGFloat = 24
    /// The turnstile. The figures are measured, not chosen: see
    /// docs/cliopod/turnstile.md before changing one. Degrees a line is turned
    /// before it arrives and after it leaves; how far left of the page its
    /// post stands, in page widths; the reader's distance (0.48 is 2.08 page
    /// widths away); and the times, in seconds.
    static let turnIn: Double = 80
    static let turnOut: Double = 50
    static let turnPost: CGFloat = 0.1
    static let turnPerspective: CGFloat = 0.48
    static let turnInDuration: TimeInterval = 0.35
    static let turnOutDuration: TimeInterval = 0.167
    static let turnInStagger: TimeInterval = 0.033
    static let turnOutStagger: TimeInterval = 0.02
    /// Rows wait this long after their page's title.
    static let turnRowsDelay: TimeInterval = 0.2
    /// The chosen line leaves this long after the first.
    static let turnChosenDelay: TimeInterval = 0.35
    /// Rows past this one go with it: they are below the screen.
    static let turnRows = 9

    /// A spring that is retargeted mid-flight
    /// keeps its speed, so a new tap or a new song never makes anything jump
    /// or brake. `duration` reads as the spring's response; nothing overshoots.
    static func curve(_ duration: TimeInterval) -> Animation {
        .spring(response: duration, dampingFraction: 1)
    }

    static var wordRise: Animation { .spring(response: wordRiseDuration, dampingFraction: 1) }
    static var wordFade: Animation { curve(wordFadeDuration) }
    static var fade: Animation { wordFade }
    static var readingLine: Animation { .spring(response: readingLineDuration, dampingFraction: 1) }
    static var lightCrossfade: Animation { curve(lightCrossfadeDuration) }
    static var freeze: Animation { curve(freezeDuration) }
    static var thaw: Animation { curve(thawDuration) }
    static var reduced: Animation { .easeOut(duration: reducedDuration) }
    /// A line leaving gathers speed; a line arriving is mostly there at once
    /// and settles slowly.
    static var turnAway: Animation { Animation(ClioTurnCurve(duration: turnOutDuration, arrives: false)) }
    static var turnArrive: Animation { Animation(ClioTurnCurve(duration: turnInDuration, arrives: true)) }
    /// A small thing answering a tap: quick, firm, no overshoot.
    static var snappy: Animation { .spring(response: 0.26, dampingFraction: 1) }

    /// The animation for a change, or none while a gesture is committing:
    /// whatever the finger already moved stays where it is.
    @MainActor
    static func animation(reduceMotion: Bool, duration: TimeInterval = wordRiseDuration) -> Animation? {
        if ClioQuiet.active { return nil }
        return reduceMotion ? reduced : curve(duration)
    }

    /// A spring that leaves at the finger's speed. `velocity` is points per
    /// second along the motion, `distance` is what is left to travel.
    static func release(velocity: Double, distance: Double, response: TimeInterval = 0.38,
                        damping: Double = 1) -> Animation {
        let omega = 2 * Double.pi / response
        let v = distance == 0 ? 0 : min(60, max(-60, velocity / distance))
        return .interpolatingSpring(mass: 1, stiffness: omega * omega,
                                    damping: 2 * damping * omega, initialVelocity: v)
    }
}

/// The turnstile's exponential curve, base 150. Arriving is leaving played
/// backwards.
nonisolated struct ClioTurnCurve: CustomAnimation {
    let duration: TimeInterval
    let arrives: Bool

    static func progress(_ t: Double, arrives: Bool) -> Double {
        arrives ? 1 - progress(1 - t, arrives: false) : (pow(150, t) - 1) / 149
    }

    func animate<V: VectorArithmetic>(value: V, time: TimeInterval, context: inout AnimationContext<V>) -> V? {
        guard time < duration else { return nil }
        return value.scaled(by: Self.progress(max(0, time / duration), arrives: arrives))
    }
}

extension EnvironmentValues {
    /// When the page around this view arrived. Rows that appear with the page
    /// rise into place; rows scrolled into view later are simply there.
    @Entry var clioArrival: Date = .distantPast
}

/// Set while a gesture hands over a change it has already animated (a page
/// swiped away, a sheet pulled down): navigation then happens in place, with
/// no second exit animation.
@MainActor
enum ClioQuiet {
    static var active = false

    static func perform(_ change: () -> Void) {
        var quiet = Transaction()
        quiet.disablesAnimations = true
        active = true
        defer { active = false }
        withTransaction(quiet, change)
    }
}

/// Where a deeper page grows from: the point the finger last came down,
/// as a fraction of the window (12-20 I5: tap something and the next page
/// grows out of it; going back, it shrinks back into the same place).
@MainActor
enum ClioZoomOrigin {
    private static var memo: [String: UnitPoint] = [:]

    static var current: UnitPoint {
        guard let p = ClioTouchPoint.lastDown, let windowSize = ClioTouchPoint.windowSize,
              windowSize.width > 0, windowSize.height > 0 else { return .center }
        return UnitPoint(x: min(1, max(0, p.x / windowSize.width)),
                         y: min(1, max(0, p.y / windowSize.height)))
    }

    /// The origin of a two-level stack named `key`: recorded when the deeper
    /// page opens, kept while it is open, handed back once as it closes.
    static func origin(_ key: String, open: Bool) -> UnitPoint {
        if open {
            if let o = memo[key] { return o }
            let o = current
            memo[key] = o
            return o
        }
        defer { memo[key] = nil }
        return memo[key] ?? current
    }

    /// For a deeper page that is only in the tree while open: call as it leaves.
    static func forget(_ key: String) { memo[key] = nil }
}

/// Depth (12-20 I5). Going deeper, the new page grows out of what was
/// tapped while the page above it swells a little and fades, as if passed
/// through; going back plays it backwards, so the page shrinks into the
/// place it came from. Sideways movement is kept for pages of the same level
/// (pivots), so the two never look alike.
struct ClioPageTransition: Transition {
    /// Scale before the page appears and after it leaves.
    var enter: CGFloat
    var leave: CGFloat
    var origin: UnitPoint

    static let deeper: CGFloat = 0.88
    static let shallower: CGFloat = 1.06

    init(forward: Bool, origin: UnitPoint) {
        enter = forward ? Self.deeper : Self.shallower
        leave = forward ? Self.shallower : Self.deeper
        self.origin = origin
    }

    /// For a page that only ever trades places with one level above or
    /// below it.
    init(deep: Bool, origin: UnitPoint) {
        enter = deep ? Self.deeper : Self.shallower
        leave = enter
        self.origin = origin
    }

    func body(content: Content, phase: TransitionPhase) -> some View {
        let scale: CGFloat = switch phase {
        case .identity: 1
        case .willAppear: enter
        case .didDisappear: leave
        }
        // Only the deeper page fades. The page above it stays opaque and
        // only swells, so nothing behind the two ever shows through; the
        // deeper page must be drawn on top (give it the higher zIndex).
        return content
            .scaleEffect(scale, anchor: origin)
            .opacity(scale < 1 ? 0 : 1)
    }
}

extension AnyTransition {
    /// A page in a two-level stack (a list and its detail), named by `key`.
    static func clioPage(deep: Bool, key: String, reduceMotion: Bool) -> AnyTransition {
        reduceMotion ? .opacity
            : AnyTransition(ClioPageTransition(deep: deep, origin: ClioZoomOrigin.origin(key, open: deep)))
    }
}

/// Drives page pushes and pops so the page leaving knows which way it goes:
/// the direction is set first, and the page changes on the next update.
/// Each push remembers where it grew from, so its pop shrinks back there.
@MainActor @Observable
final class ClioPager {
    private(set) var forward = true
    private(set) var token = 0
    @ObservationIgnored private var pending: (() -> Void)?
    @ObservationIgnored private var origins: [UnitPoint] = []

    func go(forward: Bool, _ change: @escaping () -> Void) {
        if forward { origins.append(ClioZoomOrigin.current) }
        if ClioQuiet.active {
            change()
            if !forward, !origins.isEmpty { origins.removeLast() }
            return
        }
        self.forward = forward
        pending = change
        token += 1
    }

    fileprivate func flush(reduceMotion: Bool) {
        guard let change = pending else { return }
        pending = nil
        withAnimation(ClioMotion.animation(reduceMotion: reduceMotion), change)
        if !forward, !origins.isEmpty { origins.removeLast() }
    }

    func transition(reduceMotion: Bool) -> AnyTransition {
        reduceMotion ? .opacity
            : AnyTransition(ClioPageTransition(forward: forward, origin: origins.last ?? .center))
    }
}

extension View {
    func clioPager(_ pager: ClioPager, reduceMotion: Bool) -> some View {
        onChange(of: pager.token) { pager.flush(reduceMotion: reduceMotion) }
    }
}

/// A transition that moves or scales, and becomes a plain fade when Reduce
/// Motion is on.
private struct ClioMotionTransition: ViewModifier {
    let transition: AnyTransition
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.transition(reduceMotion ? .opacity : transition)
    }
}

extension View {
    func clioTransition(_ transition: AnyTransition) -> some View {
        modifier(ClioMotionTransition(transition: transition))
    }
}
