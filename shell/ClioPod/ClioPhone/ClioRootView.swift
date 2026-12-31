import OSLog
import NanoOnWatchCore
import SwiftUI

/// ClioPod's iPhone shell: three layers on every screen — light, words, ice.
/// The home screen is the eight-word stack; screens replace it with a
/// matchedGeometryEffect title, and Now Playing lifts over everything.
struct ClioRootView: View {
    @Bindable var runtime: ClioRuntime
    @Namespace private var stackNamespace
    @Namespace private var nowPlayingNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    #if os(iOS)
    #if !PUBLIC_EDITION
    @Bindable private var composer = ClioPassComposer.shared
    #endif
    @SceneStorage("clio.navigationPath") private var savedPathRaw: String = ""
    @State private var restoredPath = false
    /// True while the pages restored at launch are on screen.
    @State private var restoredPages = false
    #endif
    /// The mini player's height, for the pages' bottom fade and margin.
    @State private var miniPlayerHeight: CGFloat = 0
    /// The window has been measured, so it is known whether there is one page
    /// or a row of them. Nothing is shown or presented before that.
    @State private var measured = false
    /// The window was turned, unfolded or resized since launch, so new pages
    /// take the place of others.
    @State private var turned = false

    #if os(iOS) && !PUBLIC_EDITION
    /// The pass sheet's draft for one of its two hosts: Now Playing while it
    /// is open, the root otherwise.
    private func passDraft(inNowPlaying: Bool) -> Binding<ClioPassDraft?> {
        Binding(get: { runtime.showNowPlaying == inNowPlaying ? composer.draft : nil },
                set: { composer.draft = $0 })
    }
    #endif

    var body: some View {
        ZStack {
            if !measured {
                Color.clear
            } else if runtime.spread.isOn {
                ClioSpreadView(runtime: runtime, miniPlayerHeight: shownMiniPlayerHeight)
                    .modifier(ClioArrival(waits: turned))
            } else {
                onePage
                    .modifier(ClioArrival(waits: turned))
            }
        }
        #if os(iOS)
        // One mini player for every layout: Now Playing grows from it and goes
        // back into it, also when the iPhone was turned or the Duo opened in
        // between. An inset, not a bar: a bar's edge effect would draw a band
        // across every page beside the one it stands on. Pages soften their
        // own rows (`ClioMiniPlayerRoom`). On a table the flat half takes its
        // place, with all the controls.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let table {
                ClioTableDeck(runtime: runtime, table: table, namespace: nowPlayingNamespace)
            } else {
                ClioMiniPlayer(runtime: runtime, namespace: nowPlayingNamespace)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { miniPlayerHeight = $0 }
                    .frame(maxWidth: runtime.spread.isOn ? runtime.spread.pageWidth : .infinity)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        // Side by side, the keyboard belongs to one page. The other pages and
        // the mini player stay where they are.
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { runtime.spread.fullHeight = $0 }
        .ignoresSafeArea(runtime.spread.isOn ? .keyboard : [], edges: .bottom)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { runtime.spread.heightOverKeyboard = $0 }
        .background(ClioTouchWatcherInstaller().allowsHitTesting(false))
        .background { Color.clear.modifier(ClioShakeToShuffle(runtime: runtime)) }
        .background(ClioFrontHost(runtime: runtime, namespace: stackNamespace))
        #endif
        .preferredColorScheme(.dark)
        // The window decides how many pages there are, never the device.
        .onGeometryChange(for: ClioSpread.Fit.self) { geo in
            let table = ClioSpread.Table(geo)
            var fit = ClioSpread.fit(geo, count: ClioSpread.pages(geo, largeText: largeText, tabletop: table != nil))
            fit.table = table
            return fit
        } action: { fit in
            runtime.spread.measured = fit
            guard measured, runtime.spread.isOn != (fit.count > 1) else { return lay(out: fit) }
            // Now, before the old lists are laid out at the new width.
            runtime.places.keep()
            // The system turns the window inside its own animation. Pages made
            // in there grow from a corner, so they are made right after it.
            Task { @MainActor in
                guard let fit = runtime.spread.measured else { return }
                // Turned back at once: the same pages stay, and so do their lists.
                if runtime.spread.isOn == (fit.count > 1) { runtime.places.forget() } else { turned = true }
                lay(out: fit)
            }
        }
        #if os(iOS)
        // Now Playing grows from the mini player and goes back into it. The
        // system runs the drag down to close (1:1, interruptible) and turns
        // the zoom into a fade under Reduce Motion.
        .fullScreenCover(isPresented: Binding(get: { measured && runtime.showNowPlaying },
                                              set: { runtime.showNowPlaying = $0 }), onDismiss: {
            // iOS 27.2 can leave the stack with a safe area from halfway
            // through the zoom, under the status bar. The first layout after
            // a close can be the wrong one, so look for three seconds.
            Task { @MainActor in
                for _ in 0..<15 {
                    ClioStackSafeArea.repairIfStale()
                    try? await Task.sleep(for: .milliseconds(200))
                }
            }
        }) {
            NavigationStack {
                ClioNowPlayingView(runtime: runtime)
            }
            .navigationTransition(.zoom(sourceID: ClioMiniPlayer.transitionID, in: nowPlayingNamespace))
            // A pass made in Now Playing is presented from Now Playing: the
            // root below is already presenting this cover and cannot present
            // a sheet until the cover is gone (F4, 2026-12-21).
            #if !PUBLIC_EDITION
            .sheet(item: passDraft(inNowPlaying: true)) { draft in
                ClioPassSheet(draft: draft)
            }
            #endif
            .clioToast(runtime: runtime, active: runtime.showNowPlaying)
            .clioPlaylistSheets(runtime: runtime, active: runtime.showNowPlaying)
            .animation(ClioMotion.animation(reduceMotion: reduceMotion), value: runtime.toast)
            #if DEBUG
            .overlay {
                if ClioDebug.toastDemo {
                    Button("Demo toast") { runtime.toast = "Demo toast" }
                        .accessibilityIdentifier("clio.triggerToast")
                }
                if ClioDebug.shortcutDemo {
                    Button("Demo shortcut") { runtime.toggleNowPlayingAtOnce() }
                        .accessibilityIdentifier("clio.triggerShortcut")
                }
            }
            #endif
        }
        #endif
        // Shown here only while Now Playing is closed: the full-screen cover
        // sits above this overlay, so Now Playing shows its own (like the
        // pass sheet, F4).
        .clioToast(runtime: runtime, active: !runtime.showNowPlaying)
        #if os(iOS)
        .background { Color.clear.clioPlaylistSheets(runtime: runtime, active: !runtime.showNowPlaying) }
        #if !PUBLIC_EDITION
        .sheet(item: passDraft(inNowPlaying: false)) { draft in
            ClioPassSheet(draft: draft)
        }
        #endif
        #endif
        .animation(ClioMotion.animation(reduceMotion: reduceMotion), value: runtime.toast)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { runtime.screenHeight = $0 }
        #if os(iOS)
        .onAppear {
            guard !restoredPath else { return }
            restoredPath = true
            #if DEBUG
            if ClioDebug.route != nil { return }
            #endif
            guard runtime.navigationPath.isEmpty, !savedPathRaw.isEmpty else { return }
            let restored = savedPathRaw.split(separator: ",").compactMap { ClioRoute(rawValue: String($0)) }
            guard !restored.isEmpty else { return }
            // A page restored at launch never grew from its home word, and
            // with a zoom transition it could not be swiped back from the
            // left edge: restored pages use the standard push.
            restoredPages = true
            runtime.navigationPath = restored
        }
        .onChange(of: runtime.navigationPath) { _, newPath in
            savedPathRaw = newPath.map(\.rawValue).joined(separator: ",")
            if newPath.isEmpty { restoredPages = false }
            if !runtime.spread.isOn {
                if newPath.last != .library { runtime.libraryTrail.reset() }
                if newPath.last != .podcasts, newPath.last != .audiobooks { runtime.podcastShow = nil }
            }
        }
        #endif
        .environment(\.clioStackNamespace, stackNamespace)
        .environment(\.clioWindowLight, ClioWindowLight.shared)
        .animation(ClioMotion.animation(reduceMotion: reduceMotion), value: runtime.navigationPath)
    }

    private var largeText: Bool { typeSize.isAccessibilitySize }

    /// Puts the window's measure to use: how many pages, how wide, and whether
    /// it stands on a table.
    private func lay(out fit: ClioSpread.Fit) {
        let was = runtime.spread.isOn
        // Bent on a table with the app open: the words draw up into the
        // standing half and the controls come up on the flat one.
        let bent = measured && runtime.spread.table != fit.table
        let turns = was != (fit.count > 1)
        withAnimation(bent && !turns ? (reduceMotion ? ClioMotion.reduced : ClioMotion.curve(0.46)) : nil) {
            runtime.spread.count = fit.count
            runtime.spread.pageWidth = fit.width
            runtime.spread.table = fit.table
        }
        if turns {
            // Turned or unfolded: whatever was in front stays in view.
            runtime.spread.leading = fit.count > 1 && !runtime.navigationPath.isEmpty
                ? max(0, runtime.chosenDepth - (fit.count - 1)) : 0
            if was { runtime.libraryTrail.dropPreviews() }
        }
        measured = true
    }

    /// One page at a time: an upright iPhone.
    private var onePage: some View {
        NavigationStack(path: $runtime.steps) {
            ClioHomeView(runtime: runtime)
                .background(ClioTurnstilePost().allowsHitTesting(false))
                #if os(iOS)
                .toolbar(.hidden, for: .navigationBar)
                #endif
                .navigationDestination(for: ClioStep.self) { step in
                    if case .word(let route) = step {
                        destination(for: route)
                            #if os(iOS)
                            .toolbarColorScheme(.dark, for: .navigationBar)
                            .background(ClioTurnstilePost { runtime.navigationPath = [] }.allowsHitTesting(false))
                            .environment(\.clioHeaderBack) { ClioTurnstile.shared.back { runtime.navigationPath = [] } }
                            #else
                            // A single page on the Mac or TV stands clear of the
                            // toolbar or overscan, top and foot, as a page beside
                            // others does.
                            .padding(.top, ClioLayout.pageTop)
                            .padding(.bottom, ClioLayout.pageBottom)
                            #endif
                    } else {
                        ClioStepPage(step: step, runtime: runtime)
                            #if !os(iOS)
                            .padding(.top, ClioLayout.pageTop)
                            .padding(.bottom, ClioLayout.pageBottom)
                            #endif
                    }
                }
        }
        // The mini player sits over every level of the stack, so the way back
        // to Now Playing is there from any list; each page leaves it room.
        .environment(\.clioMiniPlayerHeight, shownMiniPlayerHeight)
    }

    private var shownMiniPlayerHeight: CGFloat {
        #if os(iOS)
        runtime.player.isShown && table == nil ? miniPlayerHeight : 0
        #else
        runtime.player.isShown ? ClioMTMetrics.miniBarHeight : 0
        #endif
    }

    /// Beside pages only: a narrow window on a table keeps the mini player.
    private var table: ClioSpread.Table? { runtime.spread.isOn ? runtime.spread.table : nil }

    @ViewBuilder
    private func destination(for route: ClioRoute) -> some View {
        switch route {
        case .home: ClioHomeView(runtime: runtime)
        case .library: ClioLibraryView(runtime: runtime)
        #if os(iOS)
        case .radio: ClioRadioView(runtime: runtime).clioHidesBack()
        case .podcasts: ClioPodcastsView(runtime: runtime).clioHidesBack()
        case .audiobooks: ClioPodcastsView(runtime: runtime, booksOnly: true).clioHidesBack()
        case .videos: ClioPhotosView(runtime: runtime, initialTab: 1)
        case .photos: ClioPhotosView(runtime: runtime, initialTab: 0)
        case .memos: ClioMemosView(runtime: runtime).clioHidesBack()
        case .clock: ClioClockView(runtime: runtime).clioHidesBack()
        case .fitness: ClioFitnessView(runtime: runtime).clioHidesBack()
        case .settings: ClioSettingsView(runtime: runtime).clioHidesBack()
        #else
        case .radio: ClioRadioView(runtime: runtime)
        case .podcasts: ClioPodcastsView(runtime: runtime)
        case .audiobooks: ClioPodcastsView(runtime: runtime, booksOnly: true)
        case .clock: ClioClockView(runtime: runtime)
        case .settings: ClioSettingsView(runtime: runtime)
        case .videos: ClioPhotosView(runtime: runtime, initialTab: 1)
        case .photos: ClioPhotosView(runtime: runtime, initialTab: 0)
        // Voice memos are recorded on the iPhone; the Mac and TV show the empty
        // page. There is no workout page on the Mac or TV: a route to it goes
        // back Home instead of an empty look-alike.
        case .memos: ClioMemosEmptyView()
        case .fitness: Color.clear.onAppear { runtime.route = .home }
        #endif
        }
    }
}

/// Pages that take the place of others at a turn. Their lists go back to where
/// the reader was in the first moments, and the window is still turning, so they
/// come in once both are nearly done.
private struct ClioArrival: ViewModifier {
    let waits: Bool
    @State private var isHere = false

    func body(content: Content) -> some View {
        content
            .opacity(isHere || !waits ? 1 : 0)
            .task {
                try? await Task.sleep(for: .milliseconds(220))
                withAnimation(.easeOut(duration: 0.2)) { isHere = true }
            }
    }
}

/// What opens over a word's page, or over one of the pages side by side.
struct ClioStepPage: View {
    let step: ClioStep
    let runtime: ClioRuntime

    var body: some View {
        switch step {
        case .word: EmptyView()
        case .search: ClioSearchView(runtime: runtime)
        case .setting(let page): ClioSettingsPage(page: page, runtime: runtime)
        case .markedPhotos:
            let triage = ClioPhotoTriage.shared
            ClioMarkedPhotosView(library: runtime.photos, palette: triage.pageLight.palette,
                                 sourceID: triage.pageLight.sourceID) { triage.showsMarked = false }
        }
    }
}

/// The app's body runs again at every write to the defaults. The root view is
/// the same as long as the runtime is: it presents Now Playing, and drawing it
/// again ends a pull that is closing Now Playing.
extension ClioRootView: @MainActor Equatable {
    static func == (a: ClioRootView, b: ClioRootView) -> Bool { a.runtime === b.runtime }
}

/// Reads the active fold/hinge division from the system's reserved regions
/// without hardcoding any device-specific width.
#if os(iOS)
nonisolated enum ClioDivision {
    static func active(in geo: GeometryProxy) -> CGRect? {
        if #available(iOS 27.1, *) {
            return geo.reservedRegions(kind: .division).first(where: { $0.isActive })?.frame
        }
        return nil
    }

    /// True when the fold divides top and bottom (tabletop posture).
    static func isTabletop(in geo: GeometryProxy) -> Bool {
        guard let frame = active(in: geo) else { return false }
        return frame.width > frame.height
    }
}

extension View {
    /// Constrains scrolling content to a comfortable reading measure on regular
    /// width screens (iPad) while letting the surrounding ClioLight bleed edge-to-edge.
    func clioReadableMeasure(maxWidth: CGFloat = 720, alignment: Alignment = .leading) -> some View {
        modifier(ClioReadableMeasure(maxWidth: maxWidth, alignment: alignment))
    }
}

private struct ClioReadableMeasure: ViewModifier {
    let maxWidth: CGFloat
    let alignment: Alignment
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    func body(content: Content) -> some View {
        if horizontalSizeClass == .regular {
            content
                .frame(maxWidth: maxWidth, alignment: alignment)
                .frame(maxWidth: .infinity, alignment: alignment == .center ? .center : .leading)
        } else {
            content
        }
    }
}
#endif

/// The widest a page's columns may spread on a large iPad.
let clioWideMeasure: CGFloat = 1180

/// A page's two kinds of content. On a full iPad screen (regular width, no
/// hinge, at least 700 pt) they sit side by side under the page title, so the
/// page is one unit and nothing hides behind a tap; everywhere else the second
/// column follows the first, as on iPhone.
struct ClioPageColumns<Primary: View, Secondary: View>: View {
    /// When stacked (iPhone), put the second column first.
    var secondaryFirstWhenStacked = false
    /// The columns hold plain rows, which turn in one by one.
    var turnsLines = false
    @ViewBuilder var primary: () -> Primary
    @ViewBuilder var secondary: () -> Secondary
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var side = false

    var body: some View {
        Group {
            if side {
                HStack(alignment: .top, spacing: 56) {
                    VStack(alignment: .leading, spacing: 0) { ClioLines(turns: turnsLines, content: primary) }
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                    VStack(alignment: .leading, spacing: 0) { ClioLines(turns: turnsLines, content: secondary) }
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    if secondaryFirstWhenStacked {
                        secondary()
                        primary()
                    } else {
                        ClioLines(turns: turnsLines) {
                            primary()
                            secondary()
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: Bool.self) { geo in
            geo.size.width >= 700 && ClioDivision.active(in: geo) == nil
        } action: { wide in
            side = wide && horizontalSizeClass == .regular
        }
        .onChange(of: horizontalSizeClass) { _, size in
            if size != .regular { side = false }
        }
    }
}

/// Applies the system zoom navigation transition unless Reduce Motion is on.
struct ClioZoomTransition: ViewModifier {
    let sourceID: String
    let namespace: Namespace.ID
    let reduceMotion: Bool

    func body(content: Content) -> some View {
        if reduceMotion {
            content
        } else {
            #if os(iOS) || os(tvOS)
            content.navigationTransition(.zoom(sourceID: sourceID, in: namespace))
            #else
            content
            #endif
        }
    }
}

/// Remembers where the current screen grew from, so it shrinks back there.
@MainActor
final class ClioRouteZoom {
    private var route: ClioRoute?
    private var origin: UnitPoint = .center

    func origin(for route: ClioRoute) -> UnitPoint {
        if route != self.route {
            if route != .home { origin = ClioZoomOrigin.current }
            self.route = route
        }
        return origin
    }
}

/// Top-left corner back control (glass circle, fixed in the corner).
///
/// The button and the swipe are one control: it does what the enclosing
/// page's `.clioReturn` does and has no action of its own. A back button
/// with no return gesture behind it stops a simulator run the moment it
/// appears, so a page cannot ship with the button but not the swipe.
struct ClioBackCorner: View {
    static let log = Logger(subsystem: "me.aaronlau.ClioPod", category: "Gesture")
    @Environment(\.clioBack) private var back
    @Environment(\.clioDemoReturn) private var demo
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsWord = false
    @State private var held = false

    private var word: String { String(localized: "back") }

    var body: some View {
        // A buoy like the rest (12-20 I1, I4). Held, it says what it does and
        // the page shows the swipe that does the same (I8).
        Button {
            if held { held = false; return }
            back?()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.left")
                    .font(ClioType.icon)
                if showsWord {
                    Text(word)
                        .font(ClioType.secondary15())
                        .fixedSize()
                        .clioTransition(.opacity.combined(with: .scale(scale: 0.6, anchor: .leading)))
                }
            }
            .padding(.horizontal, showsWord ? 16 : 0)
            .frame(width: showsWord ? nil : 44, height: 44)
            .frame(minWidth: 44)
            .glassEffect(.regular, in: .capsule)
            // Hit area reaches the screen edge: 20 pt to the left, 16 pt up.
            .contentShape(Path(CGRect(x: -ClioLayout.corner, y: -16,
                                      width: 44 + ClioLayout.corner, height: 60)))
        }
        .buttonStyle(ClioBuoyPress(onPress: { down in if down { held = false } }))
        .environment(\.colorScheme, .dark)
        .clioGlassGlyph()
        #if os(iOS)
        .hoverEffect(.lift)
        #endif
        .simultaneousGesture(LongPressGesture(minimumDuration: 0.4).onEnded { _ in
            held = true
            demo?()
            withAnimation(reduceMotion ? ClioMotion.reduced : .spring(duration: 0.4, bounce: 0)) { showsWord = true }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.6))
                withAnimation(reduceMotion ? ClioMotion.reduced : .spring(duration: 0.4, bounce: 0)) { showsWord = false }
            }
        })
        .accessibilityLabel(Text(String(localized: "Back")))
        .accessibilityIdentifier("clio.buoy")
        .onAppear {
            guard back == nil else { return }
            // Stops a simulator run at once; on a phone it is only logged.
            #if DEBUG && targetEnvironment(simulator)
            assertionFailure("ClioBackCorner outside a .clioReturn page: the back button has no swipe behind it.")
            #else
            ClioBackCorner.log.fault("ClioBackCorner outside a .clioReturn page")
            #endif
        }
    }
}

extension View {
    /// Puts a corner control on the grid: 20 pt from the side, 8 pt inside
    /// the safe area. Use it on every corner overlay.
    func clioCornerSlot() -> some View {
        self.padding(.horizontal, ClioLayout.corner)
            .padding(.vertical, ClioLayout.cornerInsetY)
    }

    /// The same position for a row of corner controls laid out at the top of
    /// a VStack (full-screen viewers, Now Playing).
    func clioTopBar() -> some View {
        self.padding(.horizontal, ClioLayout.corner)
            .padding(.top, ClioLayout.cornerInsetY)
            .frame(height: ClioLayout.cornerInsetY + ClioLayout.cornerControlSize, alignment: .bottom)
    }

}

// MARK: Page bars

/// Top bar for scrolling screens. The corner controls sit in a top safe-area
/// bar, so the system scroll edge effect softens rows as they pass under the
/// glass instead of rows running into it. Once the large title has scrolled
/// under the bar, its word fades in beside the back control: the title moves
/// up rather than disappearing, as a large title collapses into a navigation
/// bar.
struct ClioPageBar<Trailing: View>: ViewModifier {
    let title: String
    /// A classical album: the collapsed title in the serif face.
    var classical = false
    /// The big header is this instead of the title.
    var cover: AnyView?
    var showsTrailing = true
    /// Something lies over the page and has its own way out.
    var isCovered = false
    @ViewBuilder let trailing: () -> Trailing
    @State private var scrolled = ClioScrolled()
    @Environment(\.clioHeaderBack) private var back
    /// 0 while the large title is in view, 1 once it has gone under the bar.
    @State private var collapse: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.clioSlot) private var slot

    /// Side by side: only the leftmost page names itself, and on an iPhone on
    /// its side the name is always in the bar.
    private var shownCollapse: CGFloat {
        guard let slot else { return collapse }
        return slot.isLeading ? (slot.short ? 1 : collapse) : 0
    }

    private var word: String { ClioType.containsCJK(title) ? title : title.lowercased() }
    private var zooms: Bool { back != nil && ClioPageChange.shared.zooms }

    func body(content: Content) -> some View {
        #if os(iOS)
        content
            .modifier(ClioArrives())
            .scrollEdgeEffectStyle(.soft, for: .all)
            .modifier(ClioMiniPlayerRoom())
            .clioZoomPage(title: title, cover: cover, scroll: scrolled)
            .clioLocalBack(enabled: zooms) { back?() }
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text(word)
                        .font(ClioType.body17(word, classical: classical))
                        .clioOnLight(.focus)
                        .lineLimit(1)
                        .opacity(shownCollapse)
                        .offset(y: reduceMotion ? 0 : 8 * (1 - shownCollapse))
                        .accessibilityHidden(true)
                }
                // At rest the big header is the way back; under the rows it
                // is out of reach.
                if zooms, !isCovered, collapse > 0.5, let back {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(action: back) { Label(String(localized: "Back"), systemImage: "chevron.left") }
                    }
                }
                if showsTrailing, !(Trailing.self == EmptyView.self) {
                    ToolbarItem(placement: .topBarTrailing) {
                        trailing()
                    }
                }
            }
            .onScrollGeometryChange(for: CGFloat.self) { geo in
                ClioPageChange.shared.zooms ? min(400, geo.contentOffset.y + geo.contentInsets.top) : 0
            } action: { _, now in
                scrolled.by = now
            }
            .onScrollGeometryChange(for: CGFloat.self) { geo in
                let y = geo.contentOffset.y + geo.contentInsets.top
                let p = (y - (ClioLayout.titleCollapse - 28)) / 28
                return (min(1, max(0, p)) * 50).rounded() / 50
            } action: { _, now in
                if reduceMotion {
                    withAnimation(ClioMotion.reduced) { collapse = now < 0.5 ? 0 : 1 }
                } else {
                    collapse = now
                }
            }
        #else
        content
            .modifier(ClioArrives())
            .modifier(ClioMiniPlayerRoom())
            .clioZoomPage(title: title, cover: cover, scroll: scrolled)
            .clioLocalBack(enabled: zooms) { back?() }
        #endif
    }
}

/// Bottom corner controls of the same screens, in a bottom safe-area bar so
/// the list scrolls under them with the same edge softening.
struct ClioBottomBar<Bar: View>: ViewModifier {
    @ViewBuilder let bar: () -> Bar

    func body(content: Content) -> some View {
        // Reserve the player outside the controls, once per page. Otherwise
        // the inner scroll view avoids the player but its action bar does not.
        #if os(iOS)
        content
            .environment(\.clioMiniPlayerHeight, 0)
            .scrollEdgeEffectStyle(.soft, for: .all)
            .safeAreaBar(edge: .bottom, spacing: 0) {
                bar()
                    .padding(.horizontal, ClioLayout.corner)
                    .padding(.bottom, ClioLayout.cornerInsetY)
            }
            .modifier(ClioMiniPlayerRoom())
        #else
        // Mac and TV: the page scrolls above its action bar, which keeps the
        // corner controls every page with one has (Radio's tag and play, the
        // clock's lap, start and stop).
        VStack(spacing: 0) {
            content
                .environment(\.clioMiniPlayerHeight, 0)
                .modifier(ClioMiniPlayerRoom())
            bar()
                .padding(.horizontal, ClioLayout.corner)
                .padding(.bottom, ClioLayout.cornerInsetY)
        }
        #endif
    }
}

extension View {
    /// Use on the screen's ScrollView; start the content at `ClioLayout.titleBelowBar`.
    /// The top bar of a list page. Its back button does what the page's
    /// `.clioReturn` does, so put this inside a page that has one.
    func clioPageBar(title: String, classical: Bool = false, cover: AnyView? = nil, isCovered: Bool = false) -> some View {
        modifier(ClioPageBar(title: title, classical: classical, cover: cover, isCovered: isCovered, trailing: { EmptyView() }))
    }

    func clioPageBar<T: View>(title: String, showsTrailing: Bool = true,
                              @ViewBuilder trailing: @escaping () -> T) -> some View {
        modifier(ClioPageBar(title: title, showsTrailing: showsTrailing, trailing: trailing))
    }

    /// Use on the screen's ScrollView; end the content with `ClioLayout.sectionGap`.
    func clioBottomBar<B: View>(@ViewBuilder _ bar: @escaping () -> B) -> some View {
        modifier(ClioBottomBar(bar: bar))
    }
}

/// The pushed pages do not get the mini player (a bar outside the stack) in
/// their safe area, so the system's scroll edge effect never saw it and rows
/// ran into its words. An empty bar of the same height in each page gives
/// the page the room and the soft edge; the mini player itself stays one
/// view outside the stack, the only source of the zoom to Now Playing.
struct ClioMiniPlayerRoom: ViewModifier {
    @Environment(\.clioMiniPlayerHeight) private var miniPlayerHeight

    func body(content: Content) -> some View {
        content
            .safeAreaBar(edge: .bottom, spacing: 0) {
                // Not clear: the system leaves a fully clear bar out of the
                // edge effect. 12 pt taller, so rows soften before the title.
                Rectangle().fill(.white.opacity(0.001))
                    .frame(height: miniPlayerHeight > 0 ? miniPlayerHeight + 12 : 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }
}

/// For a list under something that stays, such as a search field. Rows blur
/// and fade over the last points before it, so none is cut off at its edge or
/// shows through it. At rest the same strip keeps the first row clear of it.
/// With no height the rows go on under the bar.
struct ClioSoftTop: ViewModifier {
    let height: CGFloat

    func body(content: Content) -> some View {
        #if os(iOS)
        content
            .scrollEdgeEffectStyle(.soft, for: .all)
            .safeAreaBar(edge: .top, spacing: 0) {
                Rectangle().fill(.white.opacity(0.001))
                    .frame(height: height)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .mask {
                VStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                        .frame(height: height)
                    Rectangle()
                }
                .padding(.top, height == 0 ? -1000 : 0)
                // The list goes on under the mini player and the keyboard.
                .padding(.bottom, -1000)
            }
        #else
        content
        #endif
    }
}

extension EnvironmentValues {
    /// The mini player's height at the bottom of every page; 0 when nothing plays.
    @Entry var clioMiniPlayerHeight: CGFloat = 0
}


extension View {
    /// The one-line notice at the top (`runtime.toast`). Shown by whichever
    /// layer is in front, so Now Playing doesn't hide it.
    func clioToast(runtime: ClioRuntime, active: Bool) -> some View {
        modifier(ClioToastOverlay(runtime: runtime, active: active))
    }
}

private struct ClioToastOverlay: ViewModifier {
    let runtime: ClioRuntime
    let active: Bool

    func body(content: Content) -> some View {
        content.overlay(alignment: .top) {
            if active, let toast = runtime.toast {
                Text(toast)
                    .font(ClioType.secondary15(toast))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .glassEffect(.regular, in: .capsule)
                    .environment(\.colorScheme, .dark)
                    .padding(.horizontal, ClioLayout.margin)
                    .padding(.top, 8)
                    .transition(.opacity)
                    .accessibilityAddTraits(.updatesFrequently)
                    .accessibilityIdentifier("clio.toast")
                    .task(id: toast) {
                        #if canImport(UIKit)
                        UIAccessibility.post(notification: .announcement, argument: toast)
                        #endif
                        try? await Task.sleep(for: .seconds(3.5))
                        if runtime.toast == toast { runtime.toast = nil }
                    }
            }
        }
    }
}

/// Zoom moves the content card independently of its navigation bar. Keep
/// the bar out of the interactive transition, restoring it on cancellation too.
#if os(iOS)
private struct ClioPopObserver: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Observer { Observer() }
    func updateUIViewController(_ controller: Observer, context: Context) {}

    final class Observer: UIViewController {
        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            guard let nav = navigationController, let transition = nav.transitionCoordinator,
                  transition.isInteractive else { return }
            let bar = nav.navigationBar
            #if DEBUG
            Logger(subsystem: "ClioPod", category: "Pop").info("Interactive bar hidden")
            #endif
            let hidden = bar.layer.isHidden
            bar.layer.isHidden = true
            if !transition.animate(alongsideTransition: nil, completion: { _ in bar.layer.isHidden = hidden }) {
                bar.layer.isHidden = hidden
            }
        }
    }
}

/// Puts a stack back inside the safe area after Now Playing closes.
///
/// On iOS 27.2 the zoom that closes Now Playing sometimes leaves a navigation
/// controller with the safe area it had halfway through (24 pt at the top,
/// measured 2026-12-22, while the window and the root view both said 62), and
/// nothing updates it: a page's bar then sits under the status bar, and Home's
/// words move up. Moving the root's safe area by a point and back does.
enum ClioStackSafeArea {
    @MainActor static func repairIfStale() {
        guard let window = (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.keyWindow,
              let root = window.rootViewController, isStale(root, in: root.view) else { return }
        root.additionalSafeAreaInsets.top += 1
        root.view.layoutIfNeeded()
        root.additionalSafeAreaInsets.top -= 1
    }

    /// A stack that reaches the screen's top or bottom edge has at least the
    /// root's safe area there.
    @MainActor private static func isStale(_ controller: UIViewController, in root: UIView) -> Bool {
        if let view = (controller as? UINavigationController)?.viewIfLoaded, view.window != nil {
            let frame = view.convert(view.bounds, to: root), safe = view.safeAreaInsets
            return (frame.minY < 0.5 && safe.top < root.safeAreaInsets.top - 1)
                || (frame.maxY > root.bounds.maxY - 0.5 && safe.bottom < root.safeAreaInsets.bottom - 1)
        }
        return controller.children.contains { isStale($0, in: root) }
    }
}
#endif
