import NanoOnWatchCore
import SwiftUI

/// The pages in a row and which of them is at the left. An iPhone held
/// upright shows one page and does not use this; wider windows show two or
/// three side by side (`ClioSpreadView`).
@MainActor @Observable
final class ClioSpread {
    /// Pages side by side, from the window's width.
    var count = 1
    /// The depth of the leftmost page. Optional because the scroll view
    /// writes it while a finger moves the row.
    var leading: Int? = 0
    /// How many pages there are right now.
    var total = 1
    /// One page's width. The mini player is as wide as the leading page.
    var pageWidth: CGFloat = 0
    /// The room for the pages, and what a keyboard leaves of it.
    var fullHeight: CGFloat = 0
    var heightOverKeyboard: CGFloat = 0
    /// How far the keyboard reaches up over the pages; 0 without one. The row
    /// stays where it is and each page leaves the keyboard room.
    var keyboard: CGFloat { max(0, fullHeight - heightOverKeyboard) }
    /// The part of an iPhone Duo that lies flat on a table; the pages stand
    /// above it. Nil in every other posture.
    var table: Table?
    /// Home's lit word. The page beside Home is that word's page.
    var word: ClioHomeWord = .music

    /// The window's last measure. Read once the system has turned it.
    @ObservationIgnored var measured: Fit?

    var isOn: Bool { count > 1 }
    var first: Int { leading ?? 0 }

    /// The narrowest page a finger reads comfortably.
    nonisolated static var minimumPage: CGFloat {
        #if os(macOS) || os(tvOS)
        ClioMTMetrics.minimumPage
        #else
        330
        #endif
    }

    /// How many pages fit. Tall windows stop at two, wide ones at three; the
    /// accessibility text sizes need wider pages, so there are fewer. On a
    /// table the pages have only the standing half, as wide as the window.
    nonisolated static func pages(width: CGFloat, height: CGFloat, largeText: Bool, tabletop: Bool) -> Int {
        guard width > 0 else { return 1 }
        #if os(macOS) || os(tvOS)
        return ClioMTMetrics.pages(width: width, height: height)
        #else
        let fit = Int(width / (largeText ? minimumPage * 1.4 : minimumPage))
        return max(1, min(fit, tabletop || height > width ? 2 : 3))
        #endif
    }

    /// The flat half of a Duo on a table, and the fold above it.
    nonisolated struct Table: Equatable {
        var fold: CGFloat
        var height: CGFloat

        init?(_ geo: GeometryProxy) {
            guard ClioDivision.isTabletop(in: geo), let fold = ClioDivision.active(in: geo) else { return nil }
            self.fold = fold.height
            height = max(0, geo.size.height - fold.maxY)
        }
    }

    /// What the window has room for.
    nonisolated struct Fit: Equatable {
        var count: Int
        /// One page's width, and the distance from one page to the next.
        var width: CGFloat
        var stride: CGFloat
        var table: Table? = nil
    }

    /// The whole window, also under the keyboard and beside a camera.
    nonisolated static func window(_ geo: GeometryProxy) -> CGSize {
        let edges = geo.safeAreaInsets
        return CGSize(width: geo.size.width + edges.leading + edges.trailing,
                      height: geo.size.height + edges.top + edges.bottom)
    }

    /// The window decides; the accessibility text sizes need the room itself.
    nonisolated static func pages(_ geo: GeometryProxy, largeText: Bool, tabletop: Bool) -> Int {
        let window = window(geo)
        return pages(width: largeText ? geo.size.width : window.width, height: window.height,
                     largeText: largeText, tabletop: tabletop)
    }

    /// A phone on its side: too low for a fold, and for controls under a cover.
    nonisolated static func isLow(_ geo: GeometryProxy) -> Bool {
        #if os(iOS)
        let window = window(geo)
        return window.height < 500 && window.width > window.height
        #else
        // No fold on a Mac window or a TV screen.
        return false
        #endif
    }

    /// Two pages meet in the middle of the window, where a Duo folds. A page
    /// at rest never touches the notch or the status column: the system does
    /// not reliably update a page's safe area as it slides. A low window has
    /// no fold and may have a camera on one side only, so there the pages
    /// share the room between the safe edges.
    nonisolated static func fit(_ geo: GeometryProxy, count: Int) -> Fit {
        let edges = geo.safeAreaInsets
        #if os(iOS)
        guard count == 2, !isLow(geo) else {
            let width = geo.size.width / CGFloat(max(1, count))
            return Fit(count: count, width: width, stride: width)
        }
        let half = (geo.size.width + edges.leading + edges.trailing) / 2
        return Fit(count: 2, width: half - max(edges.leading, edges.trailing), stride: half - edges.leading)
        #else
        // No hinge in the middle: every page takes an equal share of the
        // room between the Mac's edges or the TV's overscan.
        let width = max(1, geo.size.width - ClioLayout.pageSide * 2) / CGFloat(max(1, count))
        return Fit(count: count, width: width, stride: width)
        #endif
    }

    /// Brings a page into view, moving the row no further than it must.
    func reveal(_ depth: Int, reduceMotion: Bool) {
        guard isOn else { return }
        let target = depth < first ? depth : max(first, depth - (count - 1))
        guard target != first else { return }
        // The page may have been added by the same tap: let it take its place
        // in the row first, or there is nowhere to scroll to.
        Task { @MainActor in
            withAnimation(reduceMotion ? ClioMotion.reduced : ClioMotion.curve(0.46)) { self.leading = target }
        }
    }

    /// The window has room for more or fewer pages than it had: the deepest
    /// page the reader chose, if it was in view, stays there. Not on the way to
    /// a single page, where the pages that leave are told as well.
    func refit(from old: Int, chosen: Int) {
        guard isOn else { return }
        let last = min(first + old, total) - 1
        let front = min(last, max(chosen, first))
        leading = min(max(first, front - (count - 1)), max(0, total - count))
    }

    func back(reduceMotion: Bool) {
        guard first > 0 else { return }
        withAnimation(reduceMotion ? ClioMotion.reduced : ClioMotion.curve(0.46)) { leading = first - 1 }
    }
}

/// The row at the top of each list on screen. A list built anew for another
/// layout starts there; one the reader opens starts at its top.
@MainActor
final class ClioPlaces {
    /// The rows that came to the top of a list, newest last, back to the one
    /// that was there a moment ago. No row: the list is at its start.
    private var tops: [String: [(row: ClioPlace?, at: ContinuousClock.Instant)]] = [:]
    private var kept: [String: (place: ClioPlace, until: ContinuousClock.Instant?)] = [:]
    private static let moment = Duration.milliseconds(300)

    fileprivate func moved(_ row: ClioPlace, in list: String, to side: ClioRowSide) {
        var rows = tops[list, default: []]
        let now = ContinuousClock.now
        switch side {
        case .top: rows.append((row, now))
        // The first row, with the page's title over it again.
        case .below where rows.last?.row?.id == row.id: rows.append((nil, now))
        default: return
        }
        while rows.count > 1, now - rows[1].at > Self.moment { rows.removeFirst() }
        tops[list] = rows
    }

    /// The pages are about to be replaced. The new width may already have
    /// moved the rows of the old lists, so this takes the ones before that.
    func keep() {
        let now = ContinuousClock.now
        kept = tops.compactMapValues { rows in
            (rows.last { now - $0.at > Self.moment } ?? rows.first)?.row.map { ($0, nil) }
        }
    }

    /// The reader goes somewhere else.
    func forget() { kept = [:] }

    /// The row a list that has just appeared goes to, if it is one built anew.
    /// The system can make the same page twice while it lays out and keep
    /// either one, so the place stays for a second after it is first taken.
    func take(_ list: String) -> ClioPlace? {
        let now = ContinuousClock.now
        guard let (place, until) = kept[list], until.map({ now < $0 }) ?? true else {
            kept[list] = nil
            tops[list] = nil
            return nil
        }
        kept[list] = (place, until ?? now + .seconds(1))
        tops[list] = [(place, now)]
        return place
    }
}

/// A row a list can go back to.
struct ClioPlace {
    let id: AnyHashable
    let scroll: (ScrollViewProxy) -> Void

    init(_ id: some Hashable) {
        self.id = AnyHashable(id)
        scroll = { $0.scrollTo(id, anchor: .top) }
    }
}

/// Where a row is, seen from the top of its list.
private nonisolated enum ClioRowSide { case above, top, below }

/// The list a row stands in.
struct ClioPlacedList: Equatable {
    let name: String
    let places: ClioPlaces

    static func == (a: Self, b: Self) -> Bool { a.name == b.name && a.places === b.places }
}

extension EnvironmentValues {
    @Entry var clioPlacedList: ClioPlacedList? = nil
}

extension View {
    /// Has a row say when it is at the top of its list. `id` is the one the
    /// row has in its `ForEach`. The system's own report of the rows on screen
    /// (`onScrollTargetVisibilityChange`) never comes for a list inside the row
    /// of pages, and lists them in any order after a turn (iOS 27.2).
    func clioPlaced(_ id: some Hashable) -> some View { modifier(ClioPlacedRow(place: ClioPlace(id))) }
}

private struct ClioPlacedRow: ViewModifier {
    @Environment(\.clioPlacedList) private var list
    let place: ClioPlace

    func body(content: Content) -> some View {
        content.onGeometryChange(for: ClioRowSide.self) { geo in
            let row = geo.frame(in: .scrollView(axis: .vertical))
            return row.maxY <= 1 ? .above : row.minY <= 1 ? .top : .below
        } action: { side in
            if let list { list.places.moved(place, in: list.name, to: side) }
        }
    }
}

/// Takes a list that has just appeared to its row, if it has one to go to.
struct ClioStartsAt: ViewModifier {
    let proxy: ScrollViewProxy
    let row: () -> ((ScrollViewProxy) -> Void)?
    @State private var isAtStart = true

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y + $0.contentInsets.top <= 1 } action: {
                isAtStart = $1
            }
            .onAppear {
                guard let scroll = row() else { return }
                scroll(proxy)
                Task {
                    scroll(proxy)
                    // When the system makes the page twice, the second list
                    // can miss both and stay at its start.
                    for _ in 0..<8 {
                        try? await Task.sleep(for: .milliseconds(50))
                        guard isAtStart else { return }
                        scroll(proxy)
                    }
                }
            }
    }
}

/// A list that goes back to its place by itself when it is built anew.
struct ClioKeepsRow: ViewModifier {
    let list: String
    let places: ClioPlaces

    func body(content: Content) -> some View {
        ScrollViewReader { proxy in
            content
                .modifier(ClioStartsAt(proxy: proxy) { places.take(list)?.scroll })
                .onChange(of: list) { _, list in _ = places.take(list) }
                .environment(\.clioPlacedList, ClioPlacedList(name: list, places: places))
        }
    }
}

/// Where the reader is in the music library. It lives outside the view, so
/// turning the iPhone or folding a Duo keeps the same album open.
@MainActor @Observable
final class ClioLibraryTrail {
    var category: Int?
    var drill: ClioLibraryView.Drill?
    var selectedAlbumID: String?
    var litSongID: String?
    var lightPalette = ClioLightName.dawn.palette
    var lightSourceID = ClioLightName.dawn.rawValue
    /// The row whose page was just left: the list comes back with it on screen.
    var returnRow: String?
    var showBooklet = false
    /// A classical work whose other recordings are shown.
    var workPage: ClioWorkPage?
    var showSearch = false {
        didSet {
            guard !showSearch else { return }
            searchQuery = ""
            searchTyping = false
            found = ClioSearchFound()
        }
    }
    /// The words in the search field: typed, or set before search opens.
    var searchQuery = ""
    /// What was found for them.
    var found = ClioSearchFound()
    /// The field has the keyboard, or had it when its page was replaced.
    @ObservationIgnored var searchTyping = false
    var lastSearchQuery: String?
    /// How the music page opens an album or artist picked in search, with the
    /// query that found it, so back returns to the results.
    @ObservationIgnored var openFromSearch: ((MusicEntry, String) -> Void)?
    /// The category shown before a name from Now Playing opened its songs.
    var categoryBeforeJump: Int?
    /// The list and album were filled in to have something beside the words;
    /// nobody picked them.
    var categoryIsPreview = false
    /// Songs of one genre each, for the library as it is now.
    var mixes: [PlayerGeniusMix] = []

    /// How deep the reader went by hand: the words, a list, or an album.
    var chosenDepth: Int {
        if let drill, !drill.isPreview { return 3 }
        return category != nil && !categoryIsPreview ? 2 : 1
    }

    /// Back to one page: what nobody picked goes away.
    func dropPreviews() {
        if drill?.isPreview == true {
            drill = nil
            // Its cover lit the pages. The list of albums keeps the light of
            // its lit row; the other lists had none.
            if category != 1 { selectedAlbumID = nil }
        }
        if categoryIsPreview, drill == nil {
            category = nil
            selectedAlbumID = nil
        }
        categoryIsPreview = false
        litSongID = nil
    }

    func reset() {
        category = nil
        drill = nil
        selectedAlbumID = nil
        litSongID = nil
        returnRow = nil
        categoryIsPreview = false
        lightPalette = ClioLightName.dawn.palette
        lightSourceID = ClioLightName.dawn.rawValue
    }
}
