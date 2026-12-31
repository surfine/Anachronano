import SwiftUI

/// How one page gives way to the next (Settings › Page changes).
@MainActor @Observable
final class ClioPageChange {
    enum Style: String, CaseIterable, Identifiable {
        /// The lines turn about a post at the left (`ClioTurnstile`).
        case turn
        /// What was tapped grows into the next page's header (`ClioZoom`).
        case zoom

        var id: String { rawValue }
        var name: String {
            switch self {
            case .turn: String(localized: "Turn")
            case .zoom: String(localized: "Zoom in")
            }
        }
    }

    static let shared = ClioPageChange()
    private static let key = "cliopod.pageChange"

    var style: Style { didSet { UserDefaults.standard.set(style.rawValue, forKey: Self.key) } }
    var zooms: Bool { style == .zoom }
    /// The finger is on the big header.
    var headerPressed = false

    private init() {
        style = UserDefaults.standard.string(forKey: Self.key).flatMap(Style.init) ?? .turn
    }
}

/// Where a page's rows are in depth, in the units of the screen the figures
/// were measured on: 272 wide, the reader 1000 away. See
/// docs/cliopod/turnstile.md before changing one.
nonisolated struct ClioDepthPose {
    var x: Double = 0, y: Double = 0
    /// Away from the reader; below zero, toward them.
    var z: Double = 0
    var scale: Double = 1
    var pivot = CGPoint.zero
    var opacity: Double = 1

    static let width: Double = 272
    /// Top of the rows on that screen.
    static let rowsTop: Double = 116

    static let here = ClioDepthPose()
    static let gone = ClioDepthPose(opacity: 0)
    /// Rows of a page that opens, and of one that closes.
    static let deep = ClioDepthPose(z: 300, opacity: 0)
    static let sinking = ClioDepthPose(z: 200, opacity: 0)
    /// Rows the reader goes past, and the same rows on the way back.
    static let passed = ClioDepthPose(z: -300, opacity: 0)
    static let near = ClioDepthPose(z: -50, opacity: 0)
    /// An album's songs come out of the lower right, and go back a little.
    static let album = ClioDepthPose(x: 200, y: 220, z: 600, scale: 0.4, opacity: 0)
    static let albumHere = ClioDepthPose(pivot: CGPoint(x: -200, y: 150))
    static let albumLeaving = ClioDepthPose(pivot: CGPoint(x: -200, y: 100))
    static let albumSinking = ClioDepthPose(x: 20, y: 10, z: 50, scale: 0.9, opacity: 0)

    static func between(_ a: ClioDepthPose, _ b: ClioDepthPose, _ t: Double) -> ClioDepthPose {
        func mix(_ p: Double, _ q: Double) -> Double { p + (q - p) * t }
        return ClioDepthPose(x: mix(a.x, b.x), y: mix(a.y, b.y), z: mix(a.z, b.z), scale: mix(a.scale, b.scale),
                             pivot: CGPoint(x: mix(a.pivot.x, b.pivot.x), y: mix(a.pivot.y, b.pivot.y)),
                             opacity: mix(a.opacity, b.opacity))
    }

    /// The pose on a page of this size: every point `p` goes to `p * scale + move`.
    func place(in page: CGSize) -> (scale: CGFloat, move: CGSize) {
        let unit = page.width / Self.width
        let near = 1000 / (1000 + z)
        let s = scale * near
        let eye = CGPoint(x: Self.width / 2, y: page.height / unit / 2)
        let dx = eye.x + (x + pivot.x - pivot.x * scale - eye.x) * near
        let dy = eye.y + (Self.rowsTop + y + pivot.y - (Self.rowsTop + pivot.y) * scale - eye.y) * near
        return (s, CGSize(width: dx * unit, height: dy * unit))
    }
}

/// Fast at first, then a long settle. The firmware names the ends and the
/// strength (0 to 100) of this curve but not its formula; the power is an
/// approximation.
nonisolated struct ClioSettleCurve: CustomAnimation {
    let duration: TimeInterval
    var strength: Double = 60

    static func progress(_ t: Double, strength: Double) -> Double {
        1 - pow(1 - min(1, max(0, t)), 1 + strength / 40)
    }

    func animate<V: VectorArithmetic>(value: V, time: TimeInterval, context: inout AnimationContext<V>) -> V? {
        guard time < duration else { return nil }
        return value.scaled(by: Self.progress(time / duration, strength: strength))
    }
}

/// Rows of a page on their way through depth, all as one sheet.
struct ClioDepthEffect: ViewModifier, Animatable {
    var progress: Double
    let from: ClioDepthPose
    let to: ClioDepthPose

    nonisolated var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        let pose = ClioDepthPose.between(from, to, progress)
        content
            .opacity(pose.opacity)
            .visualEffect { effect, proxy in
                let frame = proxy.frame(in: .global)
                let page = CGSize(width: max(1, frame.width), height: max(1, frame.minY + frame.height))
                let (scale, move) = pose.place(in: page)
                return effect
                    .scaleEffect(scale, anchor: .topLeading)
                    .offset(x: move.width + frame.minX * (scale - 1), y: move.height + frame.minY * (scale - 1))
            }
    }
}

extension EnvironmentValues {
    /// Set on a page whose header is the big word (`ClioZoom`): a tap on the
    /// word goes back. The page's own title then only keeps its place.
    @Entry var clioHeaderBack: (() -> Void)?
}

/// What on screen can grow into a header: a word, or an album's cover.
@MainActor
final class ClioZoomPlace {
    fileprivate(set) var frame = CGRect.zero
    fileprivate(set) var text = ""
    /// Point size of the text; 0 for a cover.
    fileprivate(set) var size: CGFloat = 0
    /// One of the big words, not a row in a list.
    fileprivate(set) var isBig = false
    /// The whole row it stands in.
    fileprivate(set) var row: ClioRowFrame?

    private struct Weak { weak var place: ClioZoomPlace? }
    private static var all: [ObjectIdentifier: Weak] = [:]

    fileprivate func enter() { Self.all[ObjectIdentifier(self)] = Weak(place: self) }
    fileprivate func leave() { Self.all[ObjectIdentifier(self)] = nil }

    /// The one named `word`, else the one the finger last came down on.
    static func touched(word: String?, cover: Bool) -> ClioZoomPlace? {
        all = all.filter { $0.value.place != nil }
        let touch = ClioTouchPoint.lastDown
        func away(_ place: ClioZoomPlace) -> CGFloat {
            guard let touch else { return 0 }
            return max(0, place.frame.minY - touch.y, touch.y - place.frame.maxY)
        }
        let here = all.values.compactMap(\.place).filter { ($0.size == 0) == cover && $0.frame.width > 1 }
        if let word { return here.filter { $0.text == word && $0.isBig }.min { away($0) < away($1) } }
        guard touch != nil, let nearest = here.min(by: { away($0) < away($1) }), away(nearest) < 24 else { return nil }
        return nearest
    }
}

/// Where a row is on screen; kept out of the view's state, so scrolling draws
/// nothing again.
@MainActor
final class ClioRowFrame { fileprivate(set) var frame = CGRect.zero }

extension EnvironmentValues {
    @Entry fileprivate var clioRowFrame: ClioRowFrame?
}

private struct ClioZoomRow: ViewModifier {
    @State private var row = ClioRowFrame()

    func body(content: Content) -> some View {
        content
            .environment(\.clioRowFrame, row)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { row.frame = $0 }
    }
}

private struct ClioZoomSource: ViewModifier {
    let text: String
    let size: CGFloat
    let style: Font.TextStyle
    let isBig: Bool
    @State private var place = ClioZoomPlace()
    @Environment(\.clioRowFrame) private var row

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                place.frame = frame
                place.text = text
                place.size = size == 0 ? 0 : ClioType.scaled(size, style)
                place.isBig = isBig
            }
            .onAppear { place.row = row; place.enter() }
            .onDisappear { place.leave() }
    }
}

extension View {
    /// This word can grow into the next page's header.
    func clioZoomSource(_ text: String, size: CGFloat, relativeTo style: Font.TextStyle, big: Bool = false) -> some View {
        modifier(ClioZoomSource(text: text, size: size, style: style, isBig: big))
    }

    /// The row around such a word or cover.
    func clioZoomRow() -> some View { modifier(ClioZoomRow()) }

    /// This cover can.
    func clioZoomCover() -> some View {
        modifier(ClioZoomSource(text: "", size: 0, style: .body, isBig: false))
    }
}
