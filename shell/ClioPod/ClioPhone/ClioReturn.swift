import SwiftUI
import NanoOnWatchCore

private struct ClioBands: PreferenceKey {
    static let defaultValue: [CGRect] = []
    static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) {
        value += nextValue()
    }
}

extension EnvironmentValues {
    @Entry var clioPrevious: (@MainActor () -> AnyView)? = nil
    /// The back action of the nearest page that has the return gesture.
    /// `ClioBackCorner` takes its action from here, so a back button can only
    /// exist where swiping back does the same thing (see ClioBackCorner).
    @Entry var clioBack: (@MainActor () -> Void)? = nil
    /// Shows the page's return gesture once (12-20 I8): the page moves a
    /// little the way the swipe would take it and settles back. Holding the
    /// back buoy calls it, so the gesture behind the button can be seen again.
    @Entry var clioDemoReturn: (@MainActor () -> Void)? = nil
    /// How far the page is moved sideways while a finger drags it toward
    /// another pivot. Layers behind the page take some of it back, so they
    /// move less than the page (Now Playing's backdrop).
    @Entry var clioPivotShift: CGFloat = 0
}

#if os(tvOS)
/// No swipe back on the Apple TV: the remote's Menu and the Mac's keys are the
/// shell's back, so the shared pages need none of these.
extension View {
    func clioPullArea() -> some View { self }
    func clioHorizontal() -> some View { self }
    func clioReturn(home: ClioRuntime? = nil, vertical: Bool = false,
                    pivot: Binding<Int>? = nil, pivots: Int = 0,
                    action: @escaping () -> Void) -> some View { self }
}
#else
private struct ClioVerticalZone: PreferenceKey {
    static let defaultValue: CGRect = .null
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        value = value.union(nextValue())
    }
}

extension View {
    func clioPullArea() -> some View {
        background(GeometryReader { geo in
            Color.clear.preference(key: ClioVerticalZone.self, value: geo.frame(in: .global))
        })
    }

    func clioHorizontal() -> some View {
        background(GeometryReader { geo in
            Color.clear.preference(key: ClioBands.self, value: [geo.frame(in: .global)])
        })
    }

    /// The one back gesture of a page. Swipe right anywhere goes back (and
    /// the back button does the same, see `ClioBackCorner`); with `vertical`,
    /// pulling down inside `clioPullArea()` closes.
    ///
    /// A page with pivots (Zune's sections under one title) passes `pivot`:
    /// swipe left shows the next section, swipe right the one before, and
    /// only on the first section does swipe right go back. A swipe that
    /// starts at the left edge always goes back.
    func clioReturn(home: ClioRuntime? = nil, vertical: Bool = false,
                    pivot: Binding<Int>? = nil, pivots: Int = 0,
                    action: @escaping () -> Void) -> some View {
        modifier(ClioReturn(home: home, vertical: vertical, pivot: pivot, pivots: pivots, action: action))
    }
}

private final class Presentation {
    var offset = CGSize.zero
}

/// The whole screen as a card: the page's frame grown by the safe area, so
/// the light under the status bar stays, with the display's corners once it
/// moves. At rest it clips nothing.
private nonisolated struct ClioScreenCard: Shape {
    var rounded: Bool
    var insets: EdgeInsets

    func path(in rect: CGRect) -> Path {
        guard rounded else { return Path(rect.insetBy(dx: -2000, dy: -2000)) }
        let screen = CGRect(x: rect.minX - insets.leading, y: rect.minY - insets.top,
                            width: rect.width + insets.leading + insets.trailing,
                            height: rect.height + insets.top + insets.bottom)
        return Path(roundedRect: screen, cornerRadius: 55, style: .continuous)
    }
}

/// The page under the finger. Swiped back, it follows the finger and shrinks
/// a little with distance, the way it will shrink back into where it came
/// from (12-20 I5); pulled down, it only follows.
private struct MovingLayer: AnimatableModifier {
    var offset: CGSize
    let width: CGFloat
    let insets: EdgeInsets
    let presentation: Presentation
    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { .init(offset.width, offset.height) }
        set {
            offset = CGSize(width: newValue.first, height: newValue.second)
            presentation.offset = offset
        }
    }
    func body(content: Content) -> some View {
        let p = width > 0 ? min(1, max(0, offset.width / width)) : 0
        content
            .clipShape(ClioScreenCard(rounded: p > 0, insets: insets))
            .scaleEffect(1 - (1 - ClioPageTransition.deeper) * p)
            .offset(offset)
    }
}

private struct ClioReturn: ViewModifier {
    let home: ClioRuntime?
    let vertical: Bool
    let pivot: Binding<Int>?
    let pivots: Int
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var bands: [CGRect] = []
    @State private var axis: ClioGesture.Axis?
    @State private var offset = CGSize.zero
    @State private var origin = CGSize.zero
    @State private var size = CGSize.zero
    @State private var insets = EdgeInsets()
    @Environment(\.clioPrevious) private var previous
    @State private var zone = CGRect.null
    @State private var presentation = Presentation()
    @State private var generation = 0
    @State private var settling = false
    /// +1 or -1 while the drag moves between pivots instead of going back.
    @State private var pivotStep: Int?
    @State private var pivotDrag: CGFloat = 0
    @GestureState private var touching = false

    func body(content: Content) -> some View {
        let progress = min(1, max(0, offset.width / max(1, size.width)))
        content
            .environment(\.clioBack, { [reduced] in
                withAnimation(ClioMotion.animation(reduceMotion: reduced)) { action() }
            })
            .environment(\.clioDemoReturn, { demonstrate(.returning) })
            .environment(\.clioPivotShift, ClioGesture.rubberBand(pivotDrag))
            .modifier(ClioArrives())
            .disabled(offset != .zero)
            .onPreferenceChange(ClioVerticalZone.self) { zone = $0 }
            .onPreferenceChange(ClioBands.self) { bands = $0 }
            .offset(x: ClioGesture.rubberBand(pivotDrag))
            .modifier(MovingLayer(offset: offset, width: size.width, insets: insets, presentation: presentation))
            .background {
                if offset.width > 0 || settling {
                    Group {
                        if let home { ClioHomeView(runtime: home) }
                        else if let previous { previous() }
                    }
                        .environment(\.clioPrevious, nil)
                        .environment(\.clioStackNamespace, nil)
                        // A picture of the page below: its back button is drawn, never pressed.
                        .environment(\.clioBack, {})
                        .environment(\.clioDemoReturn, nil)
                        // The page above comes back from where the transition
                        // left it: a little swollen, settling to full size.
                        .scaleEffect(ClioPageTransition.shallower - (ClioPageTransition.shallower - 1) * progress)
                        .opacity(0.6 + 0.4 * progress)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
            .onGeometryChange(for: EdgeInsets.self) { $0.safeAreaInsets } action: { insets = $0 }
            .contentShape(Rectangle())
            .simultaneousGesture(DragGesture(minimumDistance: 10, coordinateSpace: .global)
                .updating($touching) { _, state, _ in state = true }
                .onChanged { value in
                    let d = value.translation
                    if axis == nil {
                        axis = ClioGesture.axis(dx: d.width, dy: d.height)
                        generation += 1
                        origin = settling ? presentation.offset : .zero
                        settling = false
                        pivotStep = axis == .horizontal ? pivotDirection(dx: d.width, startX: value.startLocation.x) : nil
                    }
                    if axis == .horizontal {
                        guard value.startLocation.x <= 24 || !bands.contains(where: { $0.contains(value.startLocation) }) else { return }
                        if pivotStep != nil {
                            pivotDrag = d.width
                            return
                        }
                        let x = origin.width + d.width
                        offset = CGSize(width: x < 0 ? ClioGesture.rubberBand(x) : x, height: 0)
                    } else if vertical && (zone.isNull || zone.contains(value.startLocation)) {
                        let y = origin.height + d.height
                        offset = CGSize(width: 0, height: y < 0 ? ClioGesture.rubberBand(y) : y)
                    }
                }
                .onEnded { finish($0.velocity) })
            .onChange(of: touching) { _, active in
                guard !active else { return }
                let token = generation
                Task { @MainActor in
                    await Task.yield()
                    if token == generation && axis != nil && !touching { finish(.zero, cancelled: true) }
                }
            }
            .accessibilityAction(.escape, action)
            .task {
                // The first time each gesture is met, it shows itself once.
                try? await Task.sleep(for: .milliseconds(900))
                guard !Task.isCancelled else { return }
                if !UserDefaults.standard.bool(forKey: returnDemoKey) {
                    UserDefaults.standard.set(true, forKey: returnDemoKey)
                    demonstrate(.returning)
                } else if pivot != nil, pivots > 1, !UserDefaults.standard.bool(forKey: Self.pivotDemoKey) {
                    UserDefaults.standard.set(true, forKey: Self.pivotDemoKey)
                    demonstrate(.pivot)
                }
            }
    }

    private enum Demo { case returning, pivot }
    private var returnDemoKey: String { vertical ? "clio.demo.close" : "clio.demo.back" }
    private static let pivotDemoKey = "clio.demo.pivot"

    /// Moves the page a little the way its gesture would, then lets it settle:
    /// right for back, down for close, left toward the next pivot.
    private func demonstrate(_ demo: Demo) {
        guard !reduced, axis == nil, offset == .zero, pivotDrag == 0, !settling else { return }
        let token = generation
        let out = Animation.spring(duration: 0.35, bounce: 0)
        let back = Animation.spring(duration: 0.55, bounce: 0)
        switch demo {
        case .pivot:
            withAnimation(out) { pivotDrag = -56 } completion: {
                guard generation == token else { return }
                withAnimation(back) { pivotDrag = 0 }
            }
        case .returning:
            settling = true
            withAnimation(out) {
                offset = vertical ? CGSize(width: 0, height: 72) : CGSize(width: 64, height: 0)
            } completion: {
                guard generation == token else { return }
                withAnimation(back) { offset = .zero } completion: {
                    guard generation == token else { return }
                    settling = false
                }
            }
        }
    }

    /// Which way a horizontal drag moves between pivots, or nil when it
    /// goes back: right on the first pivot, or from the left edge.
    private func pivotDirection(dx: CGFloat, startX: CGFloat) -> Int? {
        guard let pivot, pivots > 1 else { return nil }
        if dx < 0 { return pivot.wrappedValue < pivots - 1 ? 1 : nil }
        if startX <= 24 { return nil }
        return pivot.wrappedValue > 0 ? -1 : nil
    }

    private func finish(_ velocity: CGSize, cancelled: Bool = false) {
        defer { axis = nil; pivotStep = nil }
        if let step = pivotStep, let pivot {
            let d = pivotDrag
            let v = velocity.width
            let go = !cancelled && (step > 0 ? (d < -60 || v < -400) : (d > 60 || v > 400))
            withAnimation(ClioMotion.animation(reduceMotion: reduced)) {
                pivotDrag = 0
                if go { pivot.wrappedValue = min(pivots - 1, max(0, pivot.wrappedValue + step)) }
            }
            return
        }
        guard offset != .zero else { return }
        let down = axis == .vertical
        let v = down ? velocity.height : velocity.width
        let d = down ? offset.height : offset.width
        let leave = !cancelled && (down
            ? ClioGesture.collapses(y: d, v: v, height: size.height)
            : ClioGesture.returns(x: d, v: v, width: size.width))
        let target = leave ? (down ? size.height : size.width) : 0
        let token = generation
        presentation.offset = offset
        settling = true
        if reduced {
            offset = .zero
            settling = false
            if leave { withAnimation(ClioMotion.reduced) { action() } }
            return
        }
        // Either way it settles flat, as every page does; only the finger's speed goes on.
        withAnimation(ClioMotion.release(velocity: v, distance: target - d),
                      completionCriteria: .logicallyComplete) {
            offset = down ? CGSize(width: 0, height: target) : CGSize(width: target, height: 0)
        } completion: {
            guard generation == token else { return }
            // The page is already off screen: remove it as it is, with no
            // second exit animation, and put the layer back in place unseen.
            ClioQuiet.perform {
                settling = false
                offset = .zero
                if leave { action() }
            }
        }
    }
}
#endif
