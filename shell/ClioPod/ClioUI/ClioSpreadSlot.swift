import NanoOnWatchCore
import SwiftUI

// TEMP DEBUG PROBE
enum ClioProbe {
    static var url: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("clio-probe.txt")
    }
    static func log(_ line: String) {
        let s = line + "\n"
        if let h = FileHandle(forWritingAtPath: url.path) {
            h.seekToEndOfFile(); h.write(s.data(using: .utf8)!); try? h.close()
        } else {
            try? s.data(using: .utf8)?.write(to: url)
        }
    }
}
extension View {
    func clioProbe(_ tag: String) -> some View {
        onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { r in
            ClioProbe.log("\(tag) x=\(Int(r.minX)) w=\(Int(r.width)) y=\(Int(r.minY)) h=\(Int(r.height))")
        }
    }
}

/// Where a page stands when several are side by side (`ClioSpreadView`).
/// Nil on a one-page screen, which draws every page as it always has.
nonisolated struct ClioSpreadSlot: Equatable {
    var depth: Int
    /// The leftmost page on screen. The lit row on its left would be its
    /// title, so only this page has to write its own.
    var isLeading: Bool
    /// iPhone on its side: titles go in the bar, never above the rows.
    var short: Bool
    /// Home's words fill the page; every word page uses this height.
    var rowHeight: CGFloat
    /// QuickPlay's covers in a row. Fixed, or they would jump from row to row
    /// as a page moves in from the edge.
    var tileColumns = 4
    var barBottom: CGFloat = 0
    /// A Duo standing on a table: QuickPlay and the controls lie on the flat
    /// half, so no page repeats them.
    var onTable = false

    var showsTitle: Bool { isLeading && !short }
}

/// The light of each page side by side. One light lies behind all of them, so
/// a page that has this in its environment tells it the colour and draws none.
@MainActor @Observable
final class ClioSharedLight {
    struct Entry: Equatable {
        var palette: ClioLightPalette
        var sourceID: String
        var paused: Bool
        var wash: ClioStateWash?
    }
    var entries: [Int: Entry] = [:]
}

/// What the window is where no page covers it. While the iPhone turns, the
/// system shows the window at its new size before the pages have it; plain, it
/// is black there. So it takes the colour of the light on screen.
@MainActor
final class ClioWindowLight {
    static let shared = ClioWindowLight()
    #if os(iOS)
    weak var window: UIWindow? { didSet { paint() } }
    private var color: UIColor?

    func show(_ palette: ClioLightPalette) {
        let middle = palette.darkening(by: 0.10).color(at: 0.44)
        color = UIColor(red: middle.red, green: middle.green, blue: middle.blue, alpha: 1)
        paint()
    }

    private func paint() {
        guard let color else { return }
        window?.backgroundColor = color
        window?.rootViewController?.view.backgroundColor = color
    }
    #else
    func show(_ palette: ClioLightPalette) {}
    #endif
}

extension EnvironmentValues {
    @Entry var clioWindowLight: ClioWindowLight? = nil
    @Entry var clioSlot: ClioSpreadSlot? = nil
    @Entry var clioSharedLight: ClioSharedLight? = nil
    /// Apple TV: the remote's focus position among the shared rows.
    @Entry var clioTVRowFocus: FocusState<String?>.Binding? = nil
    /// Apple TV: the id of the row that holds the remote's focus, so the row
    /// can draw a plate under itself even though it uses a custom button style.
    @Entry var clioTVFocusedID: String? = nil
}

/// Apple TV: lets the remote's focus land on a shared row, so the system
/// draws its focus plate there and the shell reads which row it is. Does
/// nothing where rows are clicked or touched.
struct ClioTVRowFocus: ViewModifier {
    let id: String?
    let binding: FocusState<String?>.Binding?

    @ViewBuilder func body(content: Content) -> some View {
        #if os(tvOS)
        if let id, let binding {
            content.focused(binding, equals: id)
        } else {
            content
        }
        #else
        content
        #endif
    }
}

extension View {
    /// The row whose content fills the page on the right: a pale plate stays
    /// under it, so it is plain where that page came from.
    func clioLitRow(_ lit: Bool) -> some View {
        background {
            if lit {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(.white.opacity(0.14))
                    .padding(.horizontal, -10)
                    .transition(.opacity)
            }
        }
        .accessibilityAddTraits(lit ? .isSelected : [])
    }
}

/// One big word on a page side by side with others. The height comes from the
/// page, so words on neighbouring pages stand on the same lines.
struct ClioSpreadWord: View {
    let title: String
    let lit: Bool
    let height: CGFloat
    /// Apple TV: this word's place in the remote's focus.
    var focusID: String? = nil
    var action: () -> Void

    @Environment(\.clioTVRowFocus) private var tvRowFocus
    @Environment(\.clioTVFocusedID) private var tvFocusedID
    #if os(macOS)
    @State private var hovered = false
    #endif

    var body: some View {
        let text = ClioType.containsCJK(title) ? title : title.lowercased()
        #if os(iOS)
        let size = min(60, max(26, height * 0.66))
        #else
        // Mac and TV: the prototype's 0.8 × the word line, so the eight words
        // fill the page.
        let size = min(80, max(26, height * 0.8))
        #endif
        let focused = focusID != nil && tvFocusedID == focusID
        #if os(macOS)
        let strong = lit || hovered
        #else
        let strong = lit || focused
        #endif
        Button(action: action) {
            Text(text)
                .font(ClioType.stackWord(text, selected: lit, size: size))
                .tracking(ClioType.stackTracking(text, size: size))
                .clioOnLight(strong ? .focus : .glow)
                .environment(\.clioOnFocusPlate, focused)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                #if DEBUG
                .clioProbe("text-\(text)")
                #endif
                .frame(maxWidth: .infinity, minHeight: height, alignment: .leading)
                .contentShape(.rect)
        }
        .clioPressWordStyle()
        #if DEBUG
        .background(Color.green.opacity(0.35))
        .overlay { Rectangle().strokeBorder(Color.yellow, lineWidth: 3) }
        .clioProbe("word-\(text)")
        #endif
        #if os(macOS)
        .onHover { hovered = $0 }
        #endif
        .modifier(ClioTVRowFocus(id: focusID, binding: tvRowFocus))
        .accessibilityLabel(Text(title))
        .accessibilityAddTraits(lit ? [.isHeader, .isSelected] : .isHeader)
    }
}
