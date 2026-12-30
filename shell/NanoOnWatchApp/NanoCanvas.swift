import NanoOnWatchCore
import Observation
import SwiftUI
#if os(watchOS)
import WatchKit
#else
import UIKit
#endif

private struct NanoCanvasKey: EnvironmentKey {
    static let defaultValue = NanoCanvasGeometry(canvasHeight: 240)
}

public extension EnvironmentValues {
    /// The canvas the current screen is laid out in: 240 units wide, `canvasHeight` tall,
    /// with the per-row safe insets measured from the watch's screen mask.
    var nanoCanvas: NanoCanvasGeometry {
        get { self[NanoCanvasKey.self] }
        set { self[NanoCanvasKey.self] = newValue }
    }
}

/// The coordinate space of the canvas, in canvas units (0...240 x 0...canvasHeight).
public enum NanoCanvasSpace {
    public static let name = "nanoCanvas"
}

/// Puts the 240-unit-wide nano canvas on the watch screen, scaled once as a whole.
///
/// `.fill`: the canvas covers the screen (240 x 240·h/w). `.square`: a 240 x 240 canvas
/// in the largest fully visible square, black around it. The size comes from
/// `WKInterfaceDevice.screenBounds`; the safe-area GeometryReader reports a shorter height.
/// SwiftUI hit-testing runs in the content's own (unscaled) coordinates, so a touch lands
/// at the canvas point `NanoCanvasGeometry.toCanvas` gives for it.
public struct NanoCanvas<Content: View>: View {
    private let mode: PlayerDisplayMode
    private let content: () -> Content

    public init(mode: PlayerDisplayMode, @ViewBuilder content: @escaping () -> Content) {
        self.mode = mode
        self.content = content
    }

    public var body: some View {
        #if os(iOS)
        content()
            .environment(\.nanoCanvas, NanoCanvasGeometry(canvasHeight: 240))
            .frame(width: 240, height: 240)
            .coordinateSpace(.named(NanoCanvasSpace.name))
            .clipped()
            .background(.black)
        #else
        let screen = WKInterfaceDevice.current().screenBounds.size
        let g = NanoCanvasGeometry(screenSize: screen, mode: mode)
        let w = NanoCanvasGeometry.canvasWidth
        ZStack {
            content()
                .environment(\.nanoCanvas, g)
                .frame(width: w, height: g.canvasHeight)
                .coordinateSpace(.named(NanoCanvasSpace.name))
                .clipped()
                .scaleEffect(g.scale)
                .frame(width: w * g.scale, height: g.canvasHeight * g.scale)
                .position(
                    x: g.origin.x + w * g.scale / 2,
                    y: g.origin.y + g.canvasHeight * g.scale / 2
                )
        }
        .frame(width: screen.width, height: screen.height)
        .background(Color.black)
        .ignoresSafeArea()
        .modifier(SystemTimeVisibility())
        .persistentSystemOverlays(.hidden)
        #endif
    }
}

/// Debug builds define NANO_PRIVATE_STATUSBAR and hide the system time with the private
/// `_statusBarHidden`. Release builds never reference it: the time stays, and
/// `NanoStatusBar` leaves its area empty (`NanoSystemTimeArea`).
private struct SystemTimeVisibility: ViewModifier {
    func body(content: Content) -> some View {
        #if NANO_PRIVATE_STATUSBAR
        content._statusBarHidden(true)
        #else
        content
        #endif
    }
}

/// One screen's list scroll position. A route owns one through `nanoScreenFrame`;
/// its title bar asks for the top and its list (`nanoListClearance`) binds its
/// `ScrollView` / `List` to it. Tapping the title bar therefore scrolls that screen's
/// list to the top with `PlayerTransitions.listScrollToTop`.
@MainActor
@Observable
final class NanoListScroller {
    /// The list writes back where it went. That is kept without telling anyone: a redraw for
    /// it would scroll the list again, which writes back again, and the app never came out
    /// of that. Only `move` is news.
    var position: ScrollPosition {
        get { access(keyPath: \.position); return kept }
        set { kept = newValue }
    }
    @ObservationIgnored private var kept = ScrollPosition(edge: .top)
    private func move(_ change: (inout ScrollPosition) -> Void) {
        withMutation(keyPath: \.position) { change(&kept) }
    }

    /// How far the list is scrolled, how far it can go, and where it shows on the canvas.
    @ObservationIgnored var offset = 0.0
    @ObservationIgnored var end = 0.0
    @ObservationIgnored var viewport: CGRect = .zero

    func scroll(by delta: Double) { scroll(to: offset + delta) }

    func scroll(to y: Double) {
        let goal = min(max(0, y), max(0, end))
        guard abs(goal - offset) > 0.5 else { return }
        offset = goal
        move { $0.scrollTo(y: goal) }
    }

    /// Brings a row on screen, with a row's height beyond it so the next one is drawn.
    func reveal(_ frame: CGRect) {
        let margin = 46.0
        if frame.minY < viewport.minY + margin {
            scroll(by: frame.minY - viewport.minY - margin)
        } else if frame.maxY > viewport.maxY - margin {
            scroll(by: frame.maxY - viewport.maxY + margin)
        }
    }

    /// Before the list is laid out: how far it can go is not known yet.
    func restore(to y: Double) { move { $0.scrollTo(y: y) } }

    func scrollToTop() {
        withAnimation(.nano(PlayerTransitions.listScrollToTop)) {
            move { $0.scrollTo(edge: .top) }
        }
    }
}

private struct NanoListScrollerKey: EnvironmentKey {
    static let defaultValue: NanoListScroller? = nil
}

extension EnvironmentValues {
    var nanoListScroller: NanoListScroller? {
        get { self[NanoListScrollerKey.self] }
        set { self[NanoListScrollerKey.self] = newValue }
    }
}

/// Sizes a screen to the canvas: 240 wide, `canvasHeight` tall, and gives it its own
/// list scroll controller.
private struct NanoScreenFrame: ViewModifier {
    @Environment(\.nanoCanvasHeight) private var canvasHeight
    let alignment: Alignment
    @Environment(\.nanoCrown) private var crown
    @Environment(\.nanoLayer) private var layer
    @State private var scroller = NanoListScroller()

    func body(content: Content) -> some View {
        content
            .frame(width: 240, height: canvasHeight, alignment: alignment)
            .environment(\.nanoListScroller, scroller)
            .onAppear {
                // Back from a deeper screen: the list is where it was.
                if let y = crown?.offset(layer: layer), y > 1 { scroller.restore(to: y) }
            }
    }
}

public extension View {
    func nanoScreenFrame(alignment: Alignment = .center) -> some View {
        modifier(NanoScreenFrame(alignment: alignment))
    }
}

/// Hands the current canvas geometry to a view builder, for views whose own
/// `@Environment` sits outside the canvas (the root view).
public struct NanoCanvasReader<Content: View>: View {
    @Environment(\.nanoCanvas) private var canvas
    private let content: (NanoCanvasGeometry) -> Content

    public init(@ViewBuilder content: @escaping (NanoCanvasGeometry) -> Content) {
        self.content = content
    }

    public var body: some View { content(canvas) }
}

public extension EnvironmentValues {
    /// How far a status bar at the top of a screen moves its row down
    /// (`NanoCanvasGeometry.statusBarTopOffset`).
    @Entry var nanoStatusBarOffset: CGFloat = 0
}

/// The height a reflowed screen lays itself out in.
public extension EnvironmentValues {
    var nanoCanvasHeight: CGFloat { CGFloat(nanoCanvas.canvasHeight) }
}
