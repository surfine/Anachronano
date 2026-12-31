import MusicKit
import NanoOnWatchCore
import SwiftUI

// Quickplay, after the Zune HD home screen: under the big words, a row of
// covers with what you pinned first, then what you played last. One tap plays
// it again. Albums, playlists, songs, stations and podcast shows.

nonisolated struct ClioQuickplayItem: Codable, Hashable, Identifiable, Sendable {
    enum Content: Codable, Hashable, Sendable {
        case music(MusicEntry)
        case station(RadioStation)
        case podcast(feed: String, title: String, author: String, artwork: URL?)
    }

    var content: Content
    var pinned = false
    var lastPlayed = Date.distantPast

    var id: String { Self.id(for: content) }

    static func id(for content: Content) -> String {
        switch content {
        case .music(let entry): "music:\(entry.kind.rawValue):\(entry.id)"
        case .station(let station): "station:\(station.id)"
        case .podcast(let feed, _, _, _): "podcast:\(feed)"
        }
    }

    var title: String {
        switch content {
        case .music(let entry): entry.title
        case .station(let station): station.name
        case .podcast(_, let title, _, _): title
        }
    }

    var subtitle: String {
        switch content {
        case .music(let entry): entry.kind == .artist ? "" : entry.artist
        case .station(let station): station.fmFrequency.map { String(format: "FM %.1f", $0) } ?? ""
        case .podcast(_, _, let author, _): author
        }
    }
}

@MainActor
@Observable
final class ClioQuickplay {
    static let shared = ClioQuickplay()

    /// Pinned items in the order they were pinned, then the rest.
    private(set) var items: [ClioQuickplayItem] = []

    /// Not everyone wants the row (it is like the share sheet's suggested
    /// people): Settings can take it off Home, and on Home it folds down to
    /// one line with a swipe down and opens again with a tap or a swipe up.
    var onHome: Bool = UserDefaults.standard.object(forKey: "clioQuickplay.onHome") as? Bool ?? true {
        didSet { if persists { UserDefaults.standard.set(onHome, forKey: "clioQuickplay.onHome") } }
    }
    /// True while a finger pulls the row down: the tile under it must not
    /// play when the finger lifts.
    var pulling = false
    var folded: Bool = UserDefaults.standard.bool(forKey: "clioQuickplay.folded") {
        didSet { if persists { UserDefaults.standard.set(folded, forKey: "clioQuickplay.folded") } }
    }

    static let historyLimit = 10
    static let pinLimit = 8
    private static let key = "clioQuickplay.v1"
    /// Demo runs never write to the real store.
    private let persists = !ClioDebug.isDemo

    private init() {
        guard persists,
              let data = UserDefaults.standard.data(forKey: Self.key),
              let saved = try? JSONDecoder().decode([ClioQuickplayItem].self, from: data) else { return }
        items = saved
    }

    var pins: [ClioQuickplayItem] { items.filter(\.pinned) }

    var history: [ClioQuickplayItem] {
        items.filter { !$0.pinned }.sorted { $0.lastPlayed > $1.lastPlayed }
    }

    var isEmpty: Bool { items.isEmpty }

    func isPinned(_ content: ClioQuickplayItem.Content) -> Bool {
        items.first { $0.id == ClioQuickplayItem.id(for: content) }?.pinned ?? false
    }

    var canPin: Bool { pins.count < Self.pinLimit }

    /// Something started playing: it moves to the front of the recent row (a
    /// pinned item keeps its place).
    func played(_ content: ClioQuickplayItem.Content) {
        let id = ClioQuickplayItem.id(for: content)
        if let index = items.firstIndex(where: { $0.id == id }) {
            items[index].content = content
            items[index].lastPlayed = Date()
        } else {
            items.append(ClioQuickplayItem(content: content, lastPlayed: Date()))
        }
        trim()
        save()
    }

    func setPinned(_ content: ClioQuickplayItem.Content, _ pinned: Bool) {
        if pinned { ClioQuickplayTip().invalidate(reason: .actionPerformed) }
        let id = ClioQuickplayItem.id(for: content)
        if let index = items.firstIndex(where: { $0.id == id }) {
            var item = items.remove(at: index)
            item.pinned = pinned
            item.content = content
            items.append(item)
        } else if pinned {
            items.append(ClioQuickplayItem(content: content, pinned: true))
        }
        trim()
        save()
    }

    /// The listener removed this station from Radio: it leaves the row too.
    func forget(_ station: RadioStation) {
        guard let item = items.first(where: { $0.id == ClioQuickplayItem.id(for: .station(station)) }) else { return }
        remove(item)
    }

    func remove(_ item: ClioQuickplayItem) {
        items.removeAll { $0.id == item.id }
        save()
    }

    #if DEBUG
    /// Demo screenshots: a few covers so the row is not empty.
    func seedDemo(_ contents: [ClioQuickplayItem.Content], pinnedCount: Int) {
        guard items.isEmpty else { return }
        let now = Date()
        items = contents.enumerated().map { index, content in
            ClioQuickplayItem(content: content, pinned: index < pinnedCount,
                              lastPlayed: now.addingTimeInterval(-Double(index) * 600))
        }
    }
    #endif

    private func trim() {
        let keep = Set(history.prefix(Self.historyLimit).map(\.id))
        items.removeAll { !$0.pinned && !keep.contains($0.id) }
    }

    private func save() {
        guard persists, let data = try? JSONEncoder().encode(items) else { return }
        UserDefaults.standard.set(data, forKey: Self.key)
        ClioRuntime.shared.sendPinnedStationsToWatch()
    }
}

extension ClioQuickplayItem.Content {
    /// The podcast show as quickplay keeps it.
    static func podcast(_ sub: PodcastSubscription) -> Self {
        .podcast(feed: sub.id, title: sub.title, author: sub.author, artwork: sub.artworkURL)
    }
}

// MARK: - Home row

/// QuickPlay beside other pages: covers in as many rows as they need, under
/// the music page's words. Nothing scrolls sideways here, because sideways
/// moves between pages.
struct ClioQuickplayGrid: View {
    let runtime: ClioRuntime
    @Environment(\.clioSlot) private var slot
    @Environment(\.clioTVRowFocus) private var tvRowFocus
    @Environment(\.clioTVFocusedID) private var tvFocusedID
    #if os(macOS)
    /// The cover under the pointer, as on the shared list rows.
    @State private var hoveredTile: String?
    #endif
    private var quickplay: ClioQuickplay { .shared }

    var body: some View {
        #if os(iOS)
        let ice = ClioIce.shared.live
        let moments = Array(ClioMoments.shared.moments.prefix(3))
        let place = ClioPlaceShelf.shared.offer
        let carol = ClioCarol.shared.isWaiting
        #else
        // The Mac and Apple TV keep QuickPlay to Pinned and Recent: Ice,
        // Moments, Continue and the Carol wait on the iPhone.
        let ice: [IceBox.Ice] = []
        let moments: [ClioMoment] = []
        let place: ClioSpot? = nil
        let carol = false
        #endif
        let items = Array((quickplay.pins + quickplay.history).prefix(9))
        if quickplay.onHome, !items.isEmpty || !ice.isEmpty || !moments.isEmpty || place != nil || carol {
            VStack(alignment: .leading, spacing: 10) {
                // On its side an iPhone has room for the covers or their
                // heading, not both.
                if slot?.short != true {
                    Text(String(localized: "QuickPlay"))
                        .font(ClioType.secondary15())
                        .clioOnLight(.glow)
                        .accessibilityAddTraits(.isHeader)
                }
                #if os(tvOS)
                // Apple TV: rows of tiles in a plain VStack, not a LazyVGrid.
                // The tiles stand below the words, off screen at launch; a
                // lazy grid would not have them in the focus engine yet, so
                // the remote could neither start on nor move down to them.
                let columns = max(1, slot?.tileColumns ?? 4)
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(stride(from: 0, to: items.count, by: columns)), id: \.self) { start in
                        HStack(spacing: 10) {
                            ForEach(items[start..<min(start + columns, items.count)]) { item in
                                itemTile(item)
                            }
                        }
                        #if DEBUG
                        .clioProbe("qp-row")
                        #endif
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel(Text(String(localized: "QuickPlay")))
                #else
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(ClioQuickplayRow.tileSide), spacing: 10),
                                         count: slot?.tileColumns ?? 4),
                          alignment: .leading, spacing: 10) {
                    #if os(iOS)
                    if carol { ClioCarolTile(runtime: runtime, side: ClioQuickplayRow.tileSide) }
                    if let place { ClioPlaceTile(runtime: runtime, place: place, side: ClioQuickplayRow.tileSide) }
                    ForEach(ice) { ClioIceTile(runtime: runtime, ice: $0, side: ClioQuickplayRow.tileSide) }
                    #endif
                    ForEach(moments) { ClioMomentTile(runtime: runtime, moment: $0, side: ClioQuickplayRow.tileSide) }
                    ForEach(items) { item in
                        itemTile(item)
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel(Text(String(localized: "QuickPlay")))
                #if DEBUG
                .overlay { Rectangle().strokeBorder(Color.cyan, lineWidth: 3) }
                #endif
                #endif
            }
        }
    }

    /// One QuickPlay cover: a single click (Mac), touch (iPhone), or the
    /// remote's select (TV) plays it again.
    private func itemTile(_ item: ClioQuickplayItem) -> some View {
        Button { runtime.playQuickplay(item) } label: {
            ClioQuickplayCover(runtime: runtime, item: item)
                .frame(width: ClioQuickplayRow.tileSide, height: ClioQuickplayRow.tileSide)
                .contentShape(.rect)
                #if DEBUG
                .clioProbe("qp-tile")
                #endif
        }
        .clioPressFadeStyle()
        .modifier(ClioTVRowFocus(id: "qp:\(item.id)", binding: tvRowFocus))
        #if os(macOS)
        .background { hoverPlate(hoveredTile == item.id) }
        .onHover { inside in
            hoveredTile = inside ? item.id : (hoveredTile == item.id ? nil : hoveredTile)
        }
        #endif
        .accessibilityLabel(Text([item.title, item.subtitle].filter { !$0.isEmpty }.joined(separator: ", ")))
    }

    #if os(macOS)
    /// A cover under the pointer: the same pale plate the shared list rows
    /// draw (ClioListRow).
    @ViewBuilder private func hoverPlate(_ on: Bool) -> some View {
        if on {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.white.opacity(0.07))
                .padding(-4)
                .transition(.opacity)
        }
    }
    #endif
}

/// The row under the home words. Hidden until something has been played or pinned.
struct ClioQuickplayRow: View {
    @Bindable var runtime: ClioRuntime
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.clioTVRowFocus) private var tvRowFocus
    @Environment(\.clioTVFocusedID) private var tvFocusedID
    /// How far the row follows a finger pulling it down to fold it.
    @State private var pull: CGFloat = 0
    #if os(macOS)
    /// The cover under the pointer, as on the shared list rows.
    @State private var hoveredTile: String?
    #endif
    private var quickplay: ClioQuickplay { .shared }

    static let tileSide: CGFloat = 64
    /// Past this (or flicked), letting go folds the row.
    private static let foldDistance: CGFloat = 44
    /// Header line, gap and tiles: the space the home words leave free for it.
    static let height: CGFloat = 18 + 8 + tileSide

    var body: some View {
        let pins = quickplay.pins
        let history = quickplay.history
        #if os(iOS)
        let ice = ClioIce.shared.live
        let moments = ClioMoments.shared.moments
        let place = ClioPlaceShelf.shared.offer
        let carol = ClioCarol.shared.isWaiting
        #else
        // The Mac and Apple TV keep QuickPlay to Pinned and Recent: Ice,
        // Moments, Continue and the Carol wait on the iPhone.
        let ice: [IceBox.Ice] = []
        let moments: [ClioMoment] = []
        let place: ClioSpot? = nil
        let carol = false
        #endif
        if quickplay.onHome, !pins.isEmpty || !history.isEmpty || !ice.isEmpty || !moments.isEmpty || place != nil || carol {
            if quickplay.folded {
                foldedLine
                    .transition(.opacity)
            } else {
                row(carol: carol, place: place, ice: ice, moments: moments, pins: pins, history: history)
                    // Only while Home itself is in front: Now Playing and
                    // pushed pages cover the row.
                    .popoverTip(runtime.showNowPlaying || !runtime.navigationPath.isEmpty
                                ? nil : ClioQuickplayTip(), arrowEdge: .bottom)
                    .tipViewStyle(ClioTipStyle())
                    .clioTransition(.opacity.combined(with: .offset(y: 24)))
            }
        }
    }

    /// The folded row: its name as an underlined word, where the row was.
    private var foldedLine: some View {
        // A name, written as styled (QuickPlay), not lowercased like the group headers.
        let title = String(localized: "QuickPlay")
        return Button { setFolded(false) } label: {
            Text(title)
                .font(ClioType.secondary15(title))
                .underline(true, color: .white.opacity(0.4))
                .clioOnLight(.glow)
                .clioRowTarget()
        }
        .clioPressFadeStyle()
        .modifier(ClioTVRowFocus(id: "quickplay:fold", binding: tvRowFocus))
        // The system's focus plate is light: the word on it is ink.
        .environment(\.clioOnFocusPlate, tvFocusedID == "quickplay:fold")
        .padding(.horizontal, ClioLayout.margin)
        .modifier(ClioUnfoldDrag { setFolded(false) })
        .accessibilityLabel(Text(String(localized: "QuickPlay")))
        .accessibilityHint(Text(String(localized: "Opens the row. Swipe the row down to fold it again.")))
    }

    private func setFolded(_ folded: Bool) {
        if folded { ClioQuickplayTip().invalidate(reason: .actionPerformed) }
        withAnimation(ClioMotion.animation(reduceMotion: reduceMotion)) {
            quickplay.folded = folded
            pull = 0
        }
    }

    private func row(carol: Bool, place: ClioSpot?, ice: [IceBox.Ice], moments: [ClioMoment], pins: [ClioQuickplayItem],
                     history: [ClioQuickplayItem]) -> some View {
        Group {
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 24) {
                    #if os(iOS)
                    if carol { carolGroup }
                    if let place { placeGroup(place) }
                    if !ice.isEmpty {
                        iceGroup(ice)
                    }
                    #endif
                    if !moments.isEmpty {
                        momentGroup(moments)
                    }
                    if !pins.isEmpty {
                        group(String(localized: "Pinned"), pins)
                    }
                    if !history.isEmpty {
                        group(String(localized: "Recent"), history)
                    }
                }
                .padding(.horizontal, ClioLayout.margin)
                .animation(ClioMotion.animation(reduceMotion: reduceMotion), value: [carol ? ClioCarol.id : "", place?.pass.title ?? ""] + ice.map(\.id) + moments.map(\.id) + pins.map(\.id) + history.map(\.id))
            }
            .scrollIndicators(.hidden)
            .scrollClipDisabled()
            .frame(height: Self.height)
        }
        // Pull down to fold: the row follows the finger and fades, and lets go
        // back into place unless it went far enough (or was flicked).
        .offset(y: pull)
        .opacity(1 - min(0.6, pull / (Self.foldDistance * 3)))
        .modifier(ClioFoldDrag(pull: $pull, foldDistance: Self.foldDistance,
                               reduceMotion: reduceMotion, setFolded: { setFolded($0) }))
        .accessibilityAction(named: Text(String(localized: "Fold QuickPlay"))) { setFolded(true) }
    }

    #if os(iOS)
    /// The song that comes with ClioPod, at Christmas.
    private var carolGroup: some View {
        let title = String(localized: "Merry Christmas")
        return VStack(alignment: .leading, spacing: 8) {
            Text(ClioType.containsCJK(title) ? title : title.lowercased())
                .font(ClioType.note13(title))
                .clioOnLight(.glow)
                .frame(height: 18, alignment: .leading)
                .fixedSize()
                .accessibilityAddTraits(.isHeader)
            ClioCarolTile(runtime: runtime, side: Self.tileSide)
        }
    }

    /// Where another of your devices stopped.
    private func placeGroup(_ place: ClioSpot) -> some View {
        let title = String(localized: "Continue")
        return VStack(alignment: .leading, spacing: 8) {
            Text(ClioType.containsCJK(title) ? title : title.lowercased())
                .font(ClioType.note13(title))
                .clioOnLight(.glow)
                .frame(height: 18, alignment: .leading)
                .accessibilityAddTraits(.isHeader)
            ClioPlaceTile(runtime: runtime, place: place, side: Self.tileSide)
        }
    }

    /// Passes you were handed, first: they melt, the rest stays.
    private func iceGroup(_ ice: [IceBox.Ice]) -> some View {
        let title = String(localized: "Ice")
        return VStack(alignment: .leading, spacing: 8) {
            Text(ClioType.containsCJK(title) ? title : title.lowercased())
                .font(ClioType.note13(title))
                .clioOnLight(.glow)
                .frame(height: 18, alignment: .leading)
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: 8) {
                ForEach(ice) { item in
                    ClioIceTile(runtime: runtime, ice: item, side: Self.tileSide)
                }
            }
        }
    }
    #endif

    /// Moments you kept (J4): after Ice, before what you pinned; they do not melt.
    private func momentGroup(_ moments: [ClioMoment]) -> some View {
        let title = String(localized: "Moments")
        return VStack(alignment: .leading, spacing: 8) {
            Text(ClioType.containsCJK(title) ? title : title.lowercased())
                .font(ClioType.note13(title))
                .clioOnLight(.glow)
                .frame(height: 18, alignment: .leading)
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: 8) {
                ForEach(moments) { moment in
                    ClioMomentTile(runtime: runtime, moment: moment, side: Self.tileSide)
                }
            }
        }
    }

    private func group(_ title: String, _ items: [ClioQuickplayItem]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(ClioType.containsCJK(title) ? title : title.lowercased())
                .font(ClioType.note13(title))
                .clioOnLight(.glow)
                .frame(height: 18, alignment: .leading)
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: 8) {
                ForEach(items) { item in
                    tile(item)
                }
            }
        }
    }

    private func tile(_ item: ClioQuickplayItem) -> some View {
        Button {
            play(item)
        } label: {
            ClioQuickplayCover(runtime: runtime, item: item)
                .frame(width: Self.tileSide, height: Self.tileSide)
                .contentShape(.rect)
        }
        .clioPressFadeStyle()
        .modifier(ClioTVRowFocus(id: "qp:\(item.id)", binding: tvRowFocus))
        #if os(macOS)
        .background {
            if hoveredTile == item.id {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(.white.opacity(0.07))
                    .padding(-4)
                    .transition(.opacity)
            }
        }
        .onHover { inside in
            hoveredTile = inside ? item.id : (hoveredTile == item.id ? nil : hoveredTile)
        }
        #endif
        .contextMenu {
            #if os(iOS)
            ClioPassMenuItem(content: item.content)
            #endif
            ClioPinMenuItem(content: item.content)
            Button(String(localized: "Remove from Recent"), systemImage: "minus.circle") {
                withAnimation(ClioMotion.animation(reduceMotion: reduceMotion)) {
                    quickplay.remove(item)
                }
            }
        }
        .accessibilityLabel(Text([item.title, item.subtitle].filter { !$0.isEmpty }.joined(separator: ", ")))
        .accessibilityHint(Text(String(localized: "Plays it again")))
    }

    private func play(_ item: ClioQuickplayItem) {
        guard !quickplay.pulling else { return }
        withAnimation(ClioMotion.animation(reduceMotion: reduceMotion)) {
            runtime.playQuickplay(item)
        }
    }
}

/// Pulling the row down folds it, and pulling the folded line up opens it.
/// The Apple TV remote has no drag: there only the accessibility action folds
/// the row and a tap opens it.
private struct ClioFoldDrag: ViewModifier {
    @Binding var pull: CGFloat
    let foldDistance: CGFloat
    let reduceMotion: Bool
    let setFolded: (Bool) -> Void

    func body(content: Content) -> some View {
        #if os(tvOS)
        content
        #else
        content.simultaneousGesture(DragGesture(minimumDistance: 12)
            .onChanged { value in
                let t = value.translation
                guard t.height > 0, t.height > abs(t.width) * 1.2 else { return }
                ClioQuickplay.shared.pulling = true
                pull = t.height * 0.6
            }
            .onEnded { value in
                Task { try? await Task.sleep(for: .milliseconds(300)); ClioQuickplay.shared.pulling = false }
                let t = value.translation
                let down = t.height > abs(t.width) * 1.2
                if down, t.height > foldDistance || value.predictedEndTranslation.height > 160 {
                    setFolded(true)
                } else {
                    withAnimation(reduceMotion ? ClioMotion.reduced
                                  : ClioMotion.release(velocity: Double(value.velocity.height) * 0.6,
                                                       distance: Double(-pull))) { pull = 0 }
                }
            })
        #endif
    }
}

private struct ClioUnfoldDrag: ViewModifier {
    let unfold: () -> Void

    func body(content: Content) -> some View {
        #if os(tvOS)
        content
        #else
        content.simultaneousGesture(DragGesture(minimumDistance: 12).onEnded { value in
            if value.translation.height < -20 || value.predictedEndTranslation.height < -60 { unfold() }
        })
        #endif
    }
}

/// A quickplay cover: the item's own art when there is one, otherwise the
/// seeded stand-in (a station without a logo shows its frequency on it).
struct ClioQuickplayCover: View {
    @Bindable var runtime: ClioRuntime
    let item: ClioQuickplayItem

    var body: some View {
        switch item.content {
        case .music(let entry):
            let seed = ClioArtwork.seed(title: entry.title, artist: entry.artist)
            if entry.id == ClioCarol.id, let cover = ClioCarol.cover {
                Image(clioImage: cover)
                    .resizable()
                    .clipShape(.rect(cornerRadius: ClioLayout.coverSmallRadius, style: .continuous))
            } else if let backend = runtime.accounts.current as? DeviceMusicBackend,
               let artwork = backend.artwork(for: entry) {
                ClioArtworkCover(artwork: artwork, seed: seed)
            } else if let url = entry.artworkURL(side: 192) {
                ClioURLCover(url: url, seed: seed)
            } else {
                ClioCoverView(seed: seed)
            }
        case .station(let station):
            if let url = station.logoURL {
                ClioURLCover(url: url, seed: station.id, logo: true)
            } else {
                ClioCoverView(seed: station.id)
                    .overlay(alignment: .bottomLeading) {
                        if let fm = station.fmFrequency {
                            Text(String(format: "%.1f", fm))
                                .font(ClioType.note13())
                                .monospacedDigit()
                                .foregroundStyle(.white)
                                .padding(6)
                        }
                    }
            }
        case .podcast(let feed, _, _, let artwork):
            if let artwork {
                ClioURLCover(url: artwork, seed: feed)
            } else {
                ClioCoverView(seed: feed)
            }
        }
    }
}

/// "Pin to Home" / "Unpin from Home", for the context menu of any row that
/// can be played again from quickplay.
struct ClioPinMenuItem: View {
    let content: ClioQuickplayItem.Content
    private var quickplay: ClioQuickplay { .shared }

    var body: some View {
        if quickplay.isPinned(content) {
            Button(String(localized: "Unpin from Home"), systemImage: "pin.slash") {
                quickplay.setPinned(content, false)
            }
        } else if quickplay.canPin {
            Button(String(localized: "Pin to Home"), systemImage: "pin") {
                quickplay.setPinned(content, true)
            }
        }
    }
}
