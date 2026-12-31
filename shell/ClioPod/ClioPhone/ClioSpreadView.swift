import NanoOnWatchCore
import SwiftUI

/// The app where two or three pages fit side by side: iPhone on its side, an
/// open iPhone Duo, iPad. The pages are one row. The lit row on a page is the
/// title of the page to its right, whose content follows it at once. Swipe
/// left for the next page, right to go back; the row moves with the finger.
///
/// The pages are the ones an upright iPhone shows one at a time, each in its
/// own `NavigationStack`, so its toolbar and scroll edges come from the system.
struct ClioSpreadView: View {
    @Bindable var runtime: ClioRuntime
    /// 0 when nothing plays. The mini player itself stands at the foot of the
    /// leading page, in `ClioRootView`.
    var miniPlayerHeight: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lights = ClioSharedLight()
    /// Where rows start under a page's bar on an iPhone on its side.
    @State private var barBottom: CGFloat = 78
    #if os(tvOS)
    /// The remote's focus among the shared rows.
    @FocusState private var tvFocus: String?
    /// Set once the opening focus has been placed, so the system's first
    /// focus (the first word) does not move the page on launch.
    @State private var tvReady = false
    #endif

    private nonisolated enum Page: Hashable {
        case home, word(ClioRoute), list, tracks, episodes, setting
    }

    private var spread: ClioSpread { runtime.spread }

    /// Where the row really is. Not observed: nothing is drawn from it.
    private final class Offset {
        var x: CGFloat = 0
        /// A finger moves it, or just let go.
        var held = false
    }
    @State private var offset = Offset()

    #if os(tvOS)
    /// Where the remote starts: a QA focus request, else the lit home word.
    private var initialTVFocus: String {
        #if DEBUG
        if let id = UserDefaults.standard.string(forKey: "clioMTFocus"), !id.isEmpty { return id }
        #endif
        return "word:\(spread.word.rawValue)"
    }
    #endif

    private var pages: [Page] {
        let route = spread.word.route
        var row: [Page] = [.home, .word(route)]
        switch route {
        case .library: row += runtime.libraryTrail.drill == nil ? [.list] : [.list, .tracks]
        case .podcasts where !runtime.podcasts.library.isEmpty: row.append(.episodes)
        case .settings: row.append(.setting)
        default: break
        }
        return row
    }

    var body: some View {
        GeometryReader { geo in
            let onTable = spread.table != nil
            let short = onTable || ClioSpread.isLow(geo)
            let pages = pages
            let edges = geo.safeAreaInsets
            let fit = ClioSpread.fit(geo, count: spread.count)
            let width = fit.width, stride = fit.stride
            let tiles = max(3, Int((width - 2 * ClioLayout.leading + 10) / (ClioQuickplayRow.tileSide + 10)))
            let mini = miniPlayerHeight
            // The bar, the space over the words, and the mini player are not
            // rows. On its side an iPhone always leaves room for the mini
            // player, so no word moves when music starts. On a table the last
            // word stops short of the fold.
            let rowHeight = wordLine(geo, mini: mini, onTable: onTable, short: short)
            ZStack {
                light(pages.count)
                ScrollViewReader { row in
                ScrollView(.horizontal) {
                    HStack(spacing: stride - width) {
                        ForEach(Array(pages.enumerated()), id: \.offset) { depth, page in
                            let slot = ClioSpreadSlot(depth: depth, isLeading: depth == spread.first,
                                                      short: short, rowHeight: rowHeight, tileColumns: tiles,
                                                      barBottom: barBottom, onTable: onTable)
                            // A last page with room beside it takes the room.
                            let spare: Int = depth == pages.count - 1 ? max(1, spread.count - depth) : 1
                            let pageWidth: CGFloat = width + stride * CGFloat(spare - 1)
                            let shown: Bool = depth >= spread.first && depth < spread.first + spread.count
                            pageColumn(page, slot: slot, depth: depth, pageWidth: pageWidth,
                                       shown: shown, mini: mini, onTable: onTable)
                        }
                    }
                    .scrollTargetLayout()
                }
                .scrollTargetBehavior(.viewAligned(limitBehavior: .alwaysByOne))
                .scrollPosition(id: Bindable(spread).leading, anchor: .leading)
                // A new row ignores the position it is given and starts at its
                // left end.
                .onAppear { row.scrollTo(spread.first, anchor: .leading) }
                // So does one that changes width with the same page in front: an
                // iPad turned upright went back to Home.
                .onChange(of: geo.size.width) { Task { row.scrollTo(spread.first, anchor: .leading) } }
                // A page can join the row after the row was told to go to it: the
                // row stopped at its old end, an album's page left outside.
                // Once the slide is over, a row that is not where it should be
                // goes there.
                .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.x + $0.contentInsets.leading } action: { _, x in
                    offset.x = x
                }
                .onScrollPhaseChange { _, phase in
                    offset.held = phase == .interacting || phase == .tracking || phase == .decelerating
                }
                .task(id: [spread.first, pages.count]) {
                    for wait in [120, 600, 600] {
                        try? await Task.sleep(for: .milliseconds(wait))
                        guard !Task.isCancelled else { return }
                        guard !offset.held, abs(offset.x - CGFloat(spread.first) * stride) > 2 else { continue }
                        withAnimation(reduceMotion ? ClioMotion.reduced : ClioMotion.curve(0.46)) {
                            row.scrollTo(spread.first, anchor: .leading)
                        }
                    }
                }
                .scrollIndicators(.hidden)
                #if !os(iOS)
                .padding(.horizontal, ClioLayout.pageSide)
                #endif
                .scrollBounceBehavior(.basedOnSize)
                // On a table the pages end at the fold. A point short of it:
                // a page that touches the flat half's inset would run on
                // under the controls lying there.
                .padding(.bottom, onTable ? 1 : 0)
                .ignoresSafeArea(.container, edges: onTable ? .top : .vertical)
                // Pages leave and arrive at the safe edges, not under the notch.
                .mask {
                    VStack(spacing: 0) {
                        Rectangle()
                        if onTable {
                            LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: 28)
                        }
                    }
                    .ignoresSafeArea(.container, edges: onTable ? .top : .vertical)
                }
                }
            }
            .onChange(of: pages.count, initial: true) { _, count in
                spread.total = count
                if spread.first > max(0, count - spread.count) { spread.leading = max(0, count - spread.count) }
            }
            .onChange(of: spread.count) { old, _ in spread.refit(from: old, chosen: runtime.chosenDepth) }
            #if os(tvOS)
            .environment(\.clioTVRowFocus, $tvFocus)
            .environment(\.clioTVFocusedID, tvFocus)
            .task {
                // The system gives the first word focus before the row has
                // settled, and a page opened a moment later (a QA scene, a
                // heavier page) has no row to hold it yet. Keep asking for the
                // opening row (a QA focus request, else the lit home word)
                // until the system holds it for a moment, so an ask that found
                // nothing never leaves the remote on Home's first word.
                let deadline = ContinuousClock.now + .seconds(8)
                var placed = false
                while ContinuousClock.now < deadline, !Task.isCancelled {
                    if tvFocus != initialTVFocus { tvFocus = initialTVFocus }
                    var held = true
                    for _ in 0..<3 {
                        try? await Task.sleep(for: .milliseconds(220))
                        guard !Task.isCancelled else { return }
                        if tvFocus != initialTVFocus { held = false; break }
                    }
                    if held { placed = true; break }
                }
                guard !Task.isCancelled else { return }
                if tvFocus != initialTVFocus { tvFocus = initialTVFocus }
                tvReady = true
                if placed, let id = tvFocus { ClioMTShellState.shared.tvFocusMoved(id) }
            }
            .onChange(of: tvFocus) { _, id in
                guard tvReady, let id else { return }
                ClioMTShellState.shared.tvFocusMoved(id)
            }
            #endif
        }
        .onChange(of: runtime.navigationPath, initial: true) { _, path in
            guard let route = path.last, let word = ClioHomeWord.allCases.first(where: { $0.route == route }),
                  word != spread.word else { return }
            // Opened from somewhere else (a link, the watch, a search).
            spread.word = word
            spread.leading = 0
        }
    }

    /// The height of one word line: home's words fill the page, and every
    /// other word page stands on the same lines.
    private func wordLine(_ geo: GeometryProxy, mini: CGFloat, onTable: Bool, short: Bool) -> CGFloat {
        #if os(iOS)
        #if SELF_EDITION && NANO_QEMU
        let words = CGFloat(max(6, ClioHomeOrder.shared.words.count + 1))
        #else
        let words = CGFloat(max(6, ClioHomeOrder.shared.words.count))
        #endif
        let edges = geo.safeAreaInsets
        if onTable { return max(34, min(60, ((geo.size.height - 28) / words).rounded(.down))) }
        if short { return max(34, min(40, ((geo.size.height + edges.top + edges.bottom - 96) / words).rounded(.down))) }
        return max(36, (geo.size.height + mini - 54 - ClioLayout.titleBelowBar - (mini > 0 ? mini + 22 : 12)) / words)
        #else
        // Mac and TV: eight word lines fill the page between the top inset
        // and the foot, the way the prototype's geo() works it out.
        let television = ClioMTMetrics.isTV
        let foot: CGFloat = television ? 60 + 116 : 14 + 88
        let line: CGFloat = ((geo.size.height - ClioLayout.pageTop - ClioLayout.titleBelowBar - foot) / 8).rounded()
        return min(max(line, television ? 46 : 40), television ? 98 : 64)
        #endif
    }

    /// One page of the row, with the slot and the light it shares.
    private func pageColumn(_ page: Page, slot: ClioSpreadSlot, depth: Int, pageWidth: CGFloat,
                            shown: Bool, mini: CGFloat, onTable: Bool) -> AnyView {
        let stack = NavigationStack(path: steps(over: page)) {
            pageBody(page, slot: slot, depth: depth)
        }
        .environment(\.horizontalSizeClass, pageWidth >= 700 ? .regular : .compact)
        .environment(\.clioSlot, slot)
        .environment(\.clioSharedLight, lights)
        // On a table rows soften, and buttons stop, before the fold.
        // The last rows of a page can be scrolled clear of the keyboard.
        .environment(\.clioMiniPlayerHeight, onTable ? 16
            : max(slot.isLeading ? mini : 0, depth > 0 ? spread.keyboard : 0))
        .frame(width: pageWidth)
        .mask { ClioPageFeather() }
        #if DEBUG
        .overlay { Rectangle().strokeBorder(Color.red, lineWidth: 3) }
        .clioProbe("page-\(depth)")
        #endif
        .accessibilityElement(children: .contain)
        .accessibilityHidden(!shown)
        .accessibilityAction(.escape) { spread.back(reduceMotion: reduceMotion) }
        return AnyView(stack)
    }

    /// The inside of one page: its own light, the margins beside the window
    /// or the TV's overscan, and what is opened over it.
    @ViewBuilder
    private func pageBody(_ page: Page, slot: ClioSpreadSlot, depth: Int) -> some View {
        view(for: page)
            // A page at rest is clear of both edges; a margin here is left
            // over from the slide.
            .ignoresSafeArea(.container, edges: .horizontal)
            #if !os(iOS)
            // Clear of the Mac's toolbar and the TV's overscan, top and bottom.
            .padding(.top, ClioLayout.pageTop)
            .padding(.bottom, ClioLayout.pageBottom)
            #endif
            .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: {
                if case .word = page, slot.short, $0 > 40 { barBottom = $0 }
            }
            #if os(iOS)
            .toolbar { if slot.isLeading, depth > 0 { backButton } }
            .toolbarColorScheme(.dark, for: .navigationBar)
            .containerBackground(.clear, for: .navigation)
            #endif
            .navigationDestination(for: ClioStep.self) { step in
                // The one light behind the row shows through, so the page
                // fades in rather than sliding over the words.
                ClioStepPage(step: step, runtime: runtime)
                    #if os(iOS)
                    .containerBackground(.clear, for: .navigation)
                    .clioNavigationCrossFade()
                    #endif
            }
    }

    /// What is open over a page: search over music, a font's license over
    /// About. A settings page is not over the list here but beside it.
    private func steps(over page: Page) -> Binding<[ClioStep]> {
        Binding {
            switch page {
            case .word(.settings): []
            case .word(let route):
                #if os(iOS)
                runtime.steps(over: route)
                #else
                // The Mac and TV draw search in the library's own page: a
                // stack push leaves the words page showing under the search.
                []
                #endif
            case .setting: runtime.settingsPath.dropFirst().map(ClioStep.setting)
            default: []
            }
        } set: { steps in
            switch page {
            case .word(.library), .word(.photos):
                #if os(iOS)
                runtime.keepSteps(steps + runtime.settingsPath.map(ClioStep.setting))
                #endif
            case .setting where steps.isEmpty: runtime.settingsPath = Array(runtime.settingsPath.prefix(1))
            default: break
            }
        }
    }

    #if os(iOS)
    @ToolbarContentBuilder
    private var backButton: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button { spread.back(reduceMotion: reduceMotion) } label: {
                Label(String(localized: "Back"), systemImage: "chevron.left")
            }
            .keyboardShortcut("[", modifiers: .command)
        }
    }
    #endif

    /// One light behind the whole row: the playing cover's at Home, then the
    /// page the reader is on.
    @ViewBuilder
    private func light(_ count: Int) -> some View {
        if spread.first == 0, spread.word == .music, runtime.playback.musicNowPlaying != nil {
            ClioHomeLight(runtime: runtime, word: .music, covered: runtime.showNowPlaying)
                .transition(.opacity)
        } else {
            let entry = lights.entries[min(spread.first + 1, count - 1)]
            ClioLight(palette: entry?.palette ?? ClioLightName.dawn.palette,
                      sourceID: entry?.sourceID ?? ClioLightName.dawn.rawValue,
                      paused: entry?.paused ?? false,
                      wash: entry?.wash)
                .transition(.opacity)
        }
    }

    @ViewBuilder
    private func view(for page: Page) -> some View {
        switch page {
        case .home: ClioSpreadHome(runtime: runtime)
        case .word(let route): word(route).id(route).transition(.opacity)
        case .list: ClioLibraryView(runtime: runtime, level: .list)
        case .tracks: ClioLibraryView(runtime: runtime, level: .tracks)
        case .episodes: ClioPodcastsView(runtime: runtime, showsEpisodes: true)
        case .setting:
            let page = runtime.settingsPath.first ?? ClioSettingsView.firstPage
            ClioSettingsPage(page: page, runtime: runtime).id(page).transition(.opacity)
        }
    }

    @ViewBuilder
    private func word(_ route: ClioRoute) -> some View {
        switch route {
        case .home: ClioLibraryView(runtime: runtime, level: .words)
        case .library:
            #if os(iOS)
            ClioLibraryView(runtime: runtime, level: .words)
            #else
            if runtime.libraryTrail.showSearch {
                ClioSearchView(runtime: runtime).id("search").transition(.opacity)
            } else {
                ClioLibraryView(runtime: runtime, level: .words)
            }
            #endif
        case .radio: ClioRadioView(runtime: runtime)
        case .podcasts: ClioPodcastsView(runtime: runtime)
        case .audiobooks: ClioPodcastsView(runtime: runtime, booksOnly: true)
        case .clock: ClioClockView(runtime: runtime)
        case .settings: ClioSettingsView(runtime: runtime)
        case .videos: ClioPhotosView(runtime: runtime, initialTab: 1)
        case .photos: ClioPhotosView(runtime: runtime, initialTab: 0)
        #if os(iOS)
        case .memos: ClioMemosView(runtime: runtime)
        case .fitness: ClioFitnessView(runtime: runtime)
        #else
        // Voice memos are recorded on the iPhone: the Mac and TV show the empty
        // page. Neither has a workout page: an old route to it goes back Home.
        case .memos: ClioMemosEmptyView()
        case .fitness:
            Color.clear.onAppear { leaveFitnessRoute() }
        #endif
        }
    }

    /// There is no workout page on the Mac or Apple TV: a route to it (an old
    /// link, a QA launch argument) returns to Home's music page instead of an
    /// empty look-alike.
    private func leaveFitnessRoute() {
        withAnimation(ClioMotion.animation(reduceMotion: reduceMotion, duration: 0.30)) {
            runtime.spread.word = .music
            runtime.route = .home
        }
    }
}

/// The outer 14 pt of a page are empty. Faded, a page's soft bottom edge ends
/// there without a line between it and the page beside it.
private struct ClioPageFeather: View {
    var body: some View {
        HStack(spacing: 0) {
            LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing).frame(width: 14)
            Rectangle()
            LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: 14)
        }
        .ignoresSafeArea(.container, edges: .vertical)
    }
}
