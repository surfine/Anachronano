import SwiftUI

/// The matchedGeometryEffect namespace shared between the home stack and the
/// screen titles, supplied by ClioRootView.
private struct ClioStackNamespaceKey: EnvironmentKey {
    static let defaultValue: Namespace.ID? = nil
}

extension EnvironmentValues {
    var clioStackNamespace: Namespace.ID? {
        get { self[ClioStackNamespaceKey.self] }
        set { self[ClioStackNamespaceKey.self] = newValue }
    }
}

extension View {
    /// Applies matchedGeometryEffect only when motion is allowed; Reduce Motion
    /// swaps movement for a 200 ms cross-fade.
    @ViewBuilder
    func clioMatched(id: String, namespace: Namespace.ID?, reduceMotion: Bool) -> some View {
        if let namespace, !reduceMotion {
            self.matchedGeometryEffect(id: id, in: namespace)
        } else {
            self
        }
    }

    @ViewBuilder
    func clioMatchedSource(id: String, namespace: Namespace.ID?, reduceMotion: Bool) -> some View {
        #if os(iOS)
        if let namespace, !reduceMotion {
            self.matchedTransitionSource(id: id, in: namespace)
        } else {
            self
        }
        #else
        self
        #endif
    }
}

struct ClioStackWord: Identifiable, Equatable {
    let id: String
    let title: String

    var displayTitle: String {
        ClioType.containsCJK(title) ? title : title.lowercased()
    }
}

/// One word in the big stack. Selected words use weight 500; reading-line focus
/// is full white while the others let the light through at 80% (glow).
struct ClioStackWordText: View {
    let word: ClioStackWord
    let selected: Bool
    let focused: Bool
    var action: (() -> Void)? = nil

    var body: some View {
        if let action {
            Button(action: action) {
                ClioStackWordLabel(word: word, selected: selected, focused: focused)
                    #if os(iOS)
                    .clioRowTarget()
                    #endif
            }
                .buttonStyle(ClioPressWord())
                .accessibilityLabel(Text(word.title))
        } else {
            ClioStackWordLabel(word: word, selected: selected, focused: focused)
        }
    }
}

private struct ClioStackWordLabel: View {
    let word: ClioStackWord
    let selected: Bool
    let focused: Bool
    @Environment(\.clioPressed) private var pressed
    @Environment(\.clioSingleSelection) private var singleSelection

    var body: some View {
        let text = word.displayTitle
        Text(text)
            .font(ClioType.stackWord(text, selected: selected))
            .tracking(ClioType.stackTracking(text))
            .lineSpacing(0)
            .clioOnLight(focused || (pressed && !singleSelection) ? .focus : .glow)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .clioZoomSource(word.title, size: ClioType.titleSize, relativeTo: .largeTitle, big: true)
            .accessibilityAddTraits(.isHeader)
    }
}

/// Metro-style big word stack, left aligned. Words crossing the reading line
/// (38% of the screen height) turn white within 280 ms; leaving turns them back
/// to glow. The title may run past the right edge.
struct ClioWordStack: View {
    let words: [ClioStackWord]
    var selectedID: String? = nil
    var topPadding: CGFloat = 132
    var bottomPadding: CGFloat = ClioLayout.contentBottom
    var matchedNamespace: Namespace.ID? = nil
    var matchedPrefix: String = "clio-word-"
    /// A page is open over the stack: the words have turned away.
    var away = false
    var onSelect: (ClioStackWord) -> Void
    var onReadingChange: ((String?) -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var readingID: String? = nil
    /// The reading line moves only once the reader scrolls. Layout passes
    /// before that (an iPad scene sizes itself twice at launch) keep the
    /// selected word, instead of whichever word happens to sit on the line.
    @State private var userScrolled = false
    #if SELF_EDITION && NANO_QEMU
    /// The emulator's tenth word: Chinese rows, taller than Latin ones, close up
    /// to the Latin pitch so Settings stays above the dock.
    @ScaledMetric(relativeTo: .largeTitle) private var cjkTrim: CGFloat = 4.5
    #endif

    var body: some View {
        GeometryReader { outer in
            let lineY = outer.size.height * ClioLayout.readingLineFraction
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(words.enumerated()), id: \.element.id) { place, word in
                        ClioStackWordText(word: word,
                                          selected: selectedID == word.id,
                                          focused: selectedID == word.id) {
                            userScrolled = false
                            onSelect(word)
                        }
                        .accessibilityAddTraits(selectedID == word.id ? .isSelected : [])
                        #if SELF_EDITION && NANO_QEMU
                        .padding(.vertical, words.count > 9 && ClioType.containsCJK(word.title) ? -cjkTrim : 0)
                        #endif
                        .modifier(ClioTurnsAway(away: away, chosen: selectedID == word.id, place: place))
                        .clioMatchedSource(id: word.id,
                                           namespace: matchedNamespace,
                                           reduceMotion: reduceMotion)
                        .background {
                            GeometryReader { g in
                                Color.clear.preference(key: ClioWordPositionKey.self,
                                                       value: [word.id: g.frame(in: .named("clioStack")).midY])
                            }
                        }
                    }
                }
                .padding(.leading, ClioLayout.leading)
                .padding(.top, topPadding)
                .padding(.bottom, bottomPadding)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.hidden)
            .scrollEdgeEffectStyle(.soft, for: .top)
            .environment(\.clioSingleSelection, true)
            .coordinateSpace(name: "clioStack")
            .onScrollPhaseChange { _, phase in
                if phase == .interacting { userScrolled = true }
            }
            .onPreferenceChange(ClioWordPositionKey.self) { positions in
                guard !positions.isEmpty else { return }
                guard userScrolled else { return }
                let nearest = positions.min { abs($0.value - lineY) < abs($1.value - lineY) }
                let candidate = nearest.flatMap { abs($0.value - lineY) < 70 ? $0.key : nil }
                if candidate != readingID {
                    withAnimation(reduceMotion ? ClioMotion.reduced : ClioMotion.readingLine) {
                        readingID = candidate
                        onReadingChange?(candidate)
                    }
                }
            }
        }
    }
}

private struct ClioWordPositionKey: PreferenceKey {
    static var defaultValue: [String: CGFloat] = [:]
    static func reduce(value: inout [String: CGFloat], nextValue: () -> [String: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

/// The screen title after a stack word is chosen. Same word, now a header; it
/// may extend past the right edge and truncates before touching corner glass.
struct ClioScreenTitle: View {
    let title: String
    var alignment: Alignment = .leading
    /// A classical album or work: the serif face at the same size.
    var classical = false
    /// The page's big header says something else, or says it cut short: an
    /// album's cover, a long name. The title is then still read here.
    var underHeader = false
    @Environment(\.clioSlot) private var slot
    @Environment(\.clioHeaderBack) private var back

    private var shown: String {
        ClioType.containsCJK(title) ? title : title.lowercased()
    }

    var body: some View {
        // Beside another page, the lit row there already says this.
        if slot?.showsTitle ?? true {
            if let back, ClioPageChange.shared.zooms {
                VStack(alignment: .leading, spacing: 0) {
                    ClioHeaderWay(title: underHeader ? nil : title, action: back)
                    if underHeader { large.padding(.top, 12) }
                }
            } else {
                large
                    .clioRise(index: -1)
                    .transition(.opacity)
            }
        }
    }

    private var large: some View {
        let text = shown
        // A title that fits keeps its natural width (no truncation while it
        // morphs from the home stack). A longer one (an album name) wraps to
        // two lines and may shrink, so it never widens the page past the
        // safe area.
        return ViewThatFits(in: .horizontal) {
            styled(text)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            styled(text)
                .lineLimit(2)
                .minimumScaleFactor(0.6)
                .fixedSize(horizontal: false, vertical: true)
        }
        #if DEBUG
        .clioProbe("screentitle")
        #endif
        .frame(maxWidth: .infinity, alignment: alignment)
        .accessibilityAddTraits(.isHeader)
    }

    private func styled(_ text: String) -> some View {
        Text(text)
            .font(ClioType.pageTitle(text, classical: classical))
            .tracking(ClioType.stackTracking(text))
            .lineSpacing(0)
            .clioOnLight(.focus)
            .multilineTextAlignment(alignment == .trailing ? .trailing : .leading)
    }
}

/// Where the title would stand: the part of the big header a finger reaches.
/// The header itself is drawn over the page (`ClioZoom`).
private struct ClioHeaderWay: View {
    /// Nothing when the title is read right under it.
    let title: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(verbatim: "M")
                .font(ClioType.display("M"))
                .dynamicTypeSize(.large)
                .hidden()
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
        }
        .buttonStyle(ClioHeaderPress())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title ?? String(localized: "Back")))
        .accessibilityHint(Text(title == nil ? "" : String(localized: "Back")))
        .accessibilityAddTraits(title == nil ? .isButton : [.isHeader, .isButton])
        .accessibilityIdentifier("clio.header")
    }
}

private struct ClioHeaderPress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .onChange(of: configuration.isPressed) { _, now in ClioPageChange.shared.headerPressed = now }
    }
}

/// A line of a page turning about a post just left of the page, the way a
/// turnstile does: every line shares the post and the vanishing point, so
/// they move as one page that arrives line by line. Never a scroll view: the
/// system cannot place its edge effect in a turned one and stops the app
/// (iOS 27.2, 2026-12-25: a NaN layer position). Turn what is inside it.
///
/// A line is whole or not there: it never fades while it turns. It is hidden
/// only at the two ends, where it waits to come in or has gone.
private struct ClioTurned: ViewModifier, Animatable {
    /// Above zero the far end is away from the reader, below zero close by.
    var degrees: Double

    nonisolated var animatableData: Double {
        get { degrees }
        set { degrees = newValue }
    }

    private var gone: Bool {
        degrees >= ClioMotion.turnIn - 0.01 || degrees <= -ClioMotion.turnOut + 0.01
    }

    func body(content: Content) -> some View {
        let degrees = degrees
        content.opacity(gone ? 0 : 1).visualEffect { effect, proxy in
            let size = proxy.size
            // The list's own edges, so a page in a column turns about its column.
            let page = proxy.bounds(of: .scrollView) ?? CGRect(origin: .zero, size: size)
            let w = max(1, size.width), h = max(1, size.height)
            return effect.rotation3DEffect(
                .degrees(degrees), axis: (x: 0, y: 1, z: 0),
                anchor: UnitPoint(x: (page.minX - page.width * ClioMotion.turnPost) / w, y: page.midY / h),
                // SwiftUI measures perspective against the view's own size.
                perspective: ClioMotion.turnPerspective * max(w, h) / max(1, page.width))
        }
    }
}

/// Home's words leave toward the reader when a page opens and turn back when
/// it closes, one after another from the top. The chosen one goes last, by
/// itself, so the reader sees what was chosen.
private struct ClioTurnsAway: ViewModifier {
    let away: Bool
    let chosen: Bool
    let place: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let step = Double(min(place, ClioMotion.turnRows)) * ClioMotion.turnOutStagger
        content
            .modifier(ClioTurned(degrees: away && !reduceMotion && !ClioPageChange.shared.zooms ? -ClioMotion.turnOut : 0))
            .animation(turn(step), value: away)
    }

    /// Only what the reader sees turns. Under a page the words are put in
    /// place without moving; Home is not drawn while it is covered, so a
    /// transaction cannot say this: it is gone by the time Home is drawn.
    private func turn(_ step: Double) -> Animation? {
        guard !reduceMotion, away != ClioLeaving.shared.back else { return nil }
        return away ? ClioMotion.turnAway.delay(chosen ? ClioMotion.turnChosenDelay : step)
                    : ClioMotion.turnArrive.delay(step)
    }
}

/// Rows that arrive with their page turn into place: the title first, then
/// row by row. Rows scrolled into view later appear as they are. When the
/// page is left they turn away from the top down, the touched one last.
/// Reduce Motion: no turn.
struct ClioRising: ViewModifier {
    /// Below zero: the page's title, which leads its rows.
    let index: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.clioArrival) private var arrival
    @State private var shown: Bool?
    @State private var place = Place()

    /// Where the row is, kept out of the view's state: scrolling redraws nothing.
    private final class Place { var frame = CGRect.zero }

    func body(content: Content) -> some View {
        let leaving = ClioLeaving.shared.now
        let back = ClioLeaving.shared.back
        // In the other way of changing pages the rows move as one sheet.
        let isShown = shown ?? false || ClioPageChange.shared.zooms
        content
            .opacity(isShown || !reduceMotion ? 1 : 0)
            .modifier(ClioTurned(degrees: reduceMotion ? 0
                                 : leaving ? (back ? ClioMotion.turnIn : -ClioMotion.turnOut)
                                 : isShown ? 0
                                 : back ? -ClioMotion.turnOut : ClioMotion.turnIn))
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { place.frame = $0 }
            .onAppear {
                guard shown == nil else { return }
                let arriving = Date().timeIntervalSince(arrival) < 0.45 && !ClioPageChange.shared.zooms
                guard arriving else { shown = true; return }
                guard !reduceMotion else {
                    withAnimation(ClioMotion.animation(reduceMotion: true)) { shown = true }
                    return
                }
                let delay = index < 0 ? 0 : ClioMotion.turnRowsDelay
                    + Double(min(index, ClioMotion.turnRows)) * ClioMotion.turnInStagger
                withAnimation(ClioQuiet.active ? nil : ClioMotion.turnArrive.delay(delay)) { shown = true }
            }
            .animation(leaving ? ClioMotion.turnAway.delay(leaveDelay(back: back)) : nil, value: leaving)
    }

    private func leaveDelay(back: Bool) -> Double {
        if !back, let touch = ClioTouchPoint.lastDown, place.frame.contains(touch) { return ClioMotion.turnChosenDelay }
        let row = min(Double(ClioMotion.turnRows), max(0, place.frame.minY / 64))
        return row * ClioMotion.turnOutStagger
    }
}

/// The page in front is turning away (see `ClioTurnstile`).
@MainActor @Observable
final class ClioLeaving {
    static let shared = ClioLeaving()
    var now = false
    /// Toward the page before: the lines leave the way they came in, and the
    /// lines of that page come back from where they went.
    var back = false
}

extension View {
    /// Marks this view as a page: rows inside it rise when it first appears.
    func clioArrives() -> some View { modifier(ClioArrives()) }
}

struct ClioArrives: ViewModifier {
    @State private var arrival = Date()
    func body(content: Content) -> some View {
        content.environment(\.clioArrival, arrival)
    }
}

extension View {
    func clioRise(index: Int) -> some View {
        modifier(ClioRising(index: index))
    }
}

/// Each view in it is a line that turns in with its page.
struct ClioLines<Content: View>: View {
    var turns = true
    var first = 0
    @ViewBuilder var content: () -> Content

    var body: some View {
        if turns {
            Group(subviews: content()) { lines in
                ForEach(Array(lines.enumerated()), id: \.element.id) { place, line in
                    line.clioRise(index: first + place)
                }
            }
        } else {
            content()
        }
    }
}

/// Metro's pivot: the page names in one line at title size. The current one
/// is white and comes first; the others follow in glow and may run off the
/// right edge. Tap a name to go there.
/// A sideways drag between pages of one level. While the finger is down the
/// page goes with it; let go past the line, the old page carries on the way it
/// was thrown and the new one follows it in from the other side, both at the
/// finger's speed. A tap on a page's name only fades between them.
struct ClioPivotDrag: Equatable {
    /// Where the finger holds the page (0 at rest).
    private(set) var x: CGFloat = 0
    /// Which way the pages pass each other, and how far; 0 fades only.
    private var carry: CGFloat = 0

    static let line: CGFloat = 96
    private static let least: CGFloat = 96

    mutating func track(_ dx: CGFloat, reduceMotion: Bool) {
        x = dx
        carry = reduceMotion || dx == 0 ? 0 : max(abs(dx), Self.least) * (dx < 0 ? -1 : 1)
    }

    mutating func stop() { self = .init() }

    /// Lets go: `turn` changes the page when the throw reaches it.
    @MainActor
    static func end(_ drag: Binding<ClioPivotDrag>, dx: CGFloat, velocity: CGFloat, turns: Bool,
                    reduceMotion: Bool, turn: @escaping () -> Void) {
        let carry = drag.wrappedValue.carry
        // Measured from where the page that stays starts: the new one beyond
        // the edge, or the old one under the finger.
        let left = turns && carry != 0 ? 2 * carry - dx : -dx
        withAnimation(reduceMotion ? ClioMotion.reduced
                      : ClioMotion.release(velocity: Double(velocity), distance: Double(left))) {
            drag.wrappedValue.x = 0
            if turns { turn() }
        } completion: {
            // Not while another drag has begun.
            if drag.wrappedValue.x == 0 { drag.wrappedValue.carry = 0 }
        }
    }

    fileprivate var transition: AnyTransition {
        guard carry != 0 else { return .opacity }
        return .asymmetric(insertion: .offset(x: -2 * carry), removal: .offset(x: 2 * carry))
            .combined(with: .opacity)
    }
}

extension View {
    /// One of the pages `drag` moves between, named by `page`.
    func clioPivotPage<Page: Hashable>(_ page: Page, drag: ClioPivotDrag) -> some View {
        ZStack(alignment: .topLeading) {
            id(page).transition(drag.transition)
        }
        .offset(x: drag.x)
        .opacity(1 - 0.35 * min(1, abs(drag.x) / 280))
    }
}

struct ClioPivotHeader: View {
    let titles: [String]
    @Binding var selection: Int
    var matchedID: String? = nil
    var matchedNamespace: Namespace.ID? = nil
    /// Title size by default; Now Playing uses a smaller one under its corners.
    var size: CGFloat = ClioType.titleSize
    /// Live horizontal drag distance from the parent pivot gesture (0 at rest).
    /// Moves the title strip at subtle Metro parallax while the finger drags.
    var dragOffset: CGFloat = 0
    /// Whether the current page moves to the front. Now Playing keeps its
    /// names in place, so they never swap under the finger.
    var rotates: Bool = true
    /// Apple TV: names this header's tabs for the remote's focus, so the
    /// remote moves among the tabs before it leaves the page.
    var focusPrefix: String? = nil
    /// Names shown fainter: a page that has nothing to show yet.
    var dimmed: Set<Int> = []
    /// The names shrink until they fit the width, instead of being cut off at
    /// the edge of a narrow window (the Mac and the Apple TV).
    var shrinksToFit: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.clioTVRowFocus) private var tvRowFocus
    @Environment(\.clioTVFocusedID) private var tvFocusedID

    /// The names are lower than a finger: each takes taps this much above and
    /// below its word, 44 pt in all, and moves nothing around it.
    private func reach(_ size: CGFloat) -> CGFloat { max(0, (44 - size * 1.2) / 2) }

    /// The current page first, then the rest in their usual order; or, with
    /// `rotates` off, always the usual order.
    private var order: [Int] {
        guard rotates, titles.indices.contains(selection) else { return Array(titles.indices) }
        return Array(selection..<titles.count) + Array(0..<selection)
    }

    var body: some View {
        Group {
            if shrinksToFit {
                // The names step down in size until they fit: a page name cut
                // off at the edge of the window names no page at all.
                ViewThatFits(in: .horizontal) {
                    row(size: size, spacing: 28)
                    row(size: size * 0.82, spacing: 18)
                    row(size: size * 0.68, spacing: 12)
                    row(size: size * 0.56, spacing: 8)
                }
            } else {
                row(size: size, spacing: 28)
            }
        }
        .offset(x: dragOffset * 0.35)
        // The names stay on one line, so they stop growing where they fill it.
        .dynamicTypeSize(...(titles.count > 2 ? DynamicTypeSize.xxxLarge : .accessibility2))
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipped()
        .sensoryFeedback(.selection, trigger: selection)
    }

    /// The names at one size: the current page first, then the rest in their
    /// usual order; or, with `rotates` off, always the usual order.
    private func row(size: CGFloat, spacing: CGFloat) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: spacing) {
            ForEach(order, id: \.self) { index in
                let title = titles[index]
                let shown = ClioType.containsCJK(title) ? title : title.lowercased()
                let current = index == selection
                let tabFocusID = focusPrefix.map { "\($0):\(index)" }
                let focused = tabFocusID != nil && tvFocusedID == tabFocusID
                Button {
                    guard !current else { return }
                    withAnimation(ClioMotion.animation(reduceMotion: reduceMotion)) { selection = index }
                } label: {
                    Text(shown)
                        .font(ClioType.display(shown, size: size))
                        .tracking(ClioType.stackTracking(shown, size: size))
                        .lineLimit(1)
                        .fixedSize()
                        .clioOnLight(current ? .focus : .glow)
                        .environment(\.clioOnFocusPlate, focused)
                        .opacity(dimmed.contains(index) && !current ? 0.45 : 1)
                        .padding(.vertical, reach(size))
                        .contentShape(.rect)
                }
                .clioPressWordStyle()
                .padding(.vertical, -reach(size))
                .modifier(PivotMatch(active: current && matchedID != nil,
                                     id: matchedID ?? "", namespace: matchedNamespace))
                #if os(tvOS)
                .modifier(ClioTVRowFocus(id: tabFocusID, binding: tvRowFocus))
                #endif
                .accessibilityAddTraits(current ? [.isHeader, .isSelected] : [])
            }
        }
    }

    private struct PivotMatch: ViewModifier {
        let active: Bool
        let id: String
        let namespace: Namespace.ID?
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        func body(content: Content) -> some View {
            if active {
                content.clioMatched(id: id, namespace: namespace, reduceMotion: reduceMotion)
            } else {
                content
            }
        }
    }
}

private extension EnvironmentValues {
    @Entry var clioSingleSelection = false
}
