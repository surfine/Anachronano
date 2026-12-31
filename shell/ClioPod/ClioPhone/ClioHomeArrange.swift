import NanoOnWatchCore
import SwiftUI

/// The listener's own order of the Home words, and the ones put away.
@MainActor @Observable
final class ClioHomeOrder {
    static let shared = ClioHomeOrder()
    private static let key = "cliopod.home.words"
    private(set) var arrangement = WordArrangement()
    /// The words are being moved about.
    var isArranging = false

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode(WordArrangement.self, from: data) { arrangement = saved }
    }

    /// The existing words filtered for this platform: no Fitness on either the
    /// Mac or the TV, and no Settings on the Mac (it lives in the app menu).
    private static var names: [String] {
        ClioHomeWord.allCases.filter { word in
            #if os(macOS)
            return word != .fitness && word != .settings
            #elseif os(tvOS)
            return word != .fitness
            #else
            return true
            #endif
        }.map(\.rawValue)
    }

    /// A word whose page has nothing to show until the library holds something:
    /// audiobooks waits for the first imported book, as the nano 7 icon does.
    func waitsForContent(_ word: ClioHomeWord) -> Bool {
        word == .audiobooks && PlayerPodcastModel.shared.library.books.isEmpty
    }

    /// On Home. Settings always stays: it is where the others come back from.
    var words: [ClioHomeWord] {
        arrangement.shown(Self.names, keeping: ClioHomeWord.settings.rawValue)
            .compactMap(ClioHomeWord.init)
            .filter { !waitsForContent($0) }
    }

    var all: [ClioHomeWord] { arrangement.all(Self.names).compactMap(ClioHomeWord.init) }

    func isHidden(_ word: ClioHomeWord) -> Bool { arrangement.hidden.contains(word.rawValue) && word != .settings }

    func change(_ edit: (inout WordArrangement) -> Void) {
        edit(&arrangement)
        UserDefaults.standard.set(try? JSONEncoder().encode(arrangement), forKey: Self.key)
    }

    func move(from: Int, to: Int) { change { $0.move(from: from, to: to, in: Self.names) } }
    func toggle(_ word: ClioHomeWord) {
        let hides = !isHidden(word)
        change { $0.setHidden(word.rawValue, hides) }
    }
    func reset() { change { $0 = WordArrangement() } }
}

/// Home while its words are moved: every word, the ones put away dimmed, a
/// handle on each. It takes Home's place, so what you arrange is what you get.
struct ClioHomeArrange: View {
    /// The words' height beside other pages; nil at full size.
    var rowHeight: CGFloat? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let order = ClioHomeOrder.shared
        ClioReorderList(items: order.all, isEnabled: true) { from, to in
            order.move(from: from, to: to)
        } header: {
            HStack(spacing: 20) {
                if !order.arrangement.isDefault {
                    ClioFilledButton(title: String(localized: "reset")) {
                        withAnimation(reduceMotion ? ClioMotion.reduced : ClioMotion.snappy) { order.reset() }
                    }
                }
                Spacer(minLength: 0)
                ClioBuoy(systemName: "checkmark", label: String(localized: "Done")) { done() }
            }
            .padding(.top, 12)
            .padding(.bottom, 8)
        } row: { index, word in
            let hidden = order.isHidden(word)
            let waits = order.waitsForContent(word)
            HStack(spacing: 0) {
                Text(word.title)
                    .font(rowHeight == nil ? ClioType.display(word.title) : ClioType.largeRow30(word.title))
                    .tracking(ClioType.stackTracking(word.title))
                    .clioOnLight(.focus)
                    .opacity(hidden || waits ? 0.32 : 1)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .frame(maxWidth: .infinity, minHeight: rowHeight, alignment: .leading)
                if word != .settings {
                    if waits {
                        Text(String(localized: "Shows after you import an audiobook"))
                            .font(ClioType.note13())
                            .clioOnLight(.glow)
                            .multilineTextAlignment(.trailing)
                            .frame(maxWidth: 124, alignment: .trailing)
                    } else {
                    Button { withAnimation(reduceMotion ? ClioMotion.reduced : ClioMotion.snappy) { order.toggle(word) } } label: {
                        Image(systemName: hidden ? "eye.slash" : "eye")
                            .font(ClioType.icon)
                            .clioOnLight(hidden ? .glow : .secondary)
                            .contentTransition(.symbolEffect(.replace))
                            .frame(width: 44, height: 44)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(hidden ? String(localized: "Show \(word.title)") : String(localized: "Hide \(word.title)")))
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityAction(named: Text(String(localized: "Move up"))) {
                if index > 0 { order.move(from: index, to: index - 1) }
            }
            .accessibilityAction(named: Text(String(localized: "Move down"))) {
                if index + 1 < order.all.count { order.move(from: index, to: index + 2) }
            }
        }
        .contentMargins(.horizontal, ClioLayout.leading, for: .scrollContent)
        .contentMargins(.bottom, ClioLayout.contentBottom, for: .scrollContent)
        .scrollIndicators(.hidden)
        .accessibilityIdentifier("clio.home.arrange")
    }

    private func done() {
        withAnimation(ClioMotion.animation(reduceMotion: reduceMotion)) { ClioHomeOrder.shared.isArranging = false }
    }
}

extension View {
    /// Held, a Home word lets all of them be moved.
    func clioArrangesHome() -> some View {
        modifier(ClioArrangesHome())
    }
}

private struct ClioArrangesHome: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var held = 0

    func body(content: Content) -> some View {
        content
            .simultaneousGesture(LongPressGesture(minimumDuration: 0.5).onEnded { _ in arrange() })
            .sensoryFeedback(.impact(weight: .medium), trigger: held)
            .accessibilityAction(named: Text(String(localized: "Arrange Home"))) { arrange() }
    }

    private func arrange() {
        held += 1
        withAnimation(ClioMotion.animation(reduceMotion: reduceMotion)) { ClioHomeOrder.shared.isArranging = true }
    }
}
