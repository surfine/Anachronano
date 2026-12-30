import NanoOnWatchCore
import SwiftUI

/// The Home screen. One big icon with its neighbours beside it, or four small ones: the
/// user guide's 1:1 pictures, p.9–10 (docs/NANO6-SCREENS.md).
public struct HomeSpringBoardView: View {
    @Bindable var store: PlayerOSStore
    /// Called with the tapped icon's frame in the 240-wide canvas when an app opens.
    var onOpenApp: (PlayerAppID, CGRect) -> Void
    @Environment(\.nanoCanvas) private var canvas
    @Environment(\.nanoStatusBarOffset) private var statusBarOffset
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.nanoCrown) private var crown
    /// The icon the crown stands on, counted over all pages.
    @State private var crownIcon = 0
    /// A finger moves the pages. Moved by the crown, the scroll view reports pages on
    /// its way, which are neither a touch nor the page to stay on.
    @State private var fingerScrolls = false
    /// The icon under the finger while the icons are being moved.
    @State private var held: (app: PlayerAppID, at: CGPoint, grip: CGSize)?
    @State private var edge = 0

    private var layout: NanoHomeLayout {
        NanoHomeLayout(canvasHeight: canvas.canvasHeight, statusBarOffset: Double(statusBarOffset))
    }
    private var isSmall: Bool { store.springBoard.useSmallIcons }
    private var page: Binding<Int?> {
        Binding { store.springBoard.currentPage } set: { if let page = $0, fingerScrolls { store.springBoard.currentPage = page } }
    }

    public var body: some View {
        let height = CGFloat(canvas.canvasHeight)
        ZStack(alignment: .top) {
            NanoImage(store.settings.wallpaper.fullAsset, contentMode: .fill)
                .frame(width: 240, height: height)
                .clipped()
            pages
                .frame(width: 240, height: height)
                .simultaneousGesture(moving, including: store.springBoard.isEditing ? .all : .subviews)
            NanoStatusBar(store: store, look: .clear)
            if isSmall {
                HStack(spacing: 6) {
                    ForEach(0..<store.springBoard.pageCount, id: \.self) {
                        NanoImage($0 == store.springBoard.currentPage ? "n6_0953" : "n6_0952").frame(width: 8, height: 8)
                    }
                }
                .frame(height: NanoHomeLayout.dotsHeight)
                .frame(height: height, alignment: .bottom)
                .accessibilityHidden(true)
                .allowsHitTesting(false)
            }
            if let held {
                HomeIcon(app: held.app, isSmall: isSmall)
                    .scaleEffect(1.08)
                    .opacity(0.8)
                    .position(x: held.at.x + held.grip.width, y: held.at.y + held.grip.height)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: 240, height: height)
        .onChange(of: store.springBoard.currentPage) { _, _ in
            NanoAssetLoader.shared.playSound(named: "VoiceOver_ScrollPage.wav")
        }
        .onAppear { crown?.turnHome = { turn($0) } }
        // The order is kept by the Sleep button, or by holding an icon again (p.10).
        .onChange(of: scenePhase) { _, phase in
            if phase != .active, store.springBoard.isEditing { store.springBoard.isEditing = false }
        }
        .onChange(of: store.springBoard.isEditing) { _, editing in if !editing { held = nil } }
        // Held at an edge, the icon goes on to the next page.
        .task(id: edge) {
            while edge != 0, held != nil, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(650))
                guard !Task.isCancelled, let held else { return }
                let board = store.springBoard
                let next = board.currentPage + edge
                guard next >= 0, next < board.pageCount else { return }
                fingerScrolls = false
                withAnimation {
                    store.springBoard.currentPage = next
                    store.placeHomeIcon(held.app, at: next * board.iconsPerPage)
                }
            }
        }
    }

    private var iconSize: CGFloat { isSmall ? 77 : 126 }

    @ViewBuilder private var pages: some View {
        let board = store.springBoard
        ScrollView(.horizontal) {
            LazyHStack(spacing: isSmall ? 0 : 29) {
                ForEach(0..<board.pageCount, id: \.self) { page in
                    Group {
                        if isSmall { grid(board.icons(onPage: page)) } else if let app = board.icons(onPage: page).first { big(app) }
                    }
                    .id(page)
                }
            }
            .scrollTargetLayout()
        }
        .scrollIndicators(.hidden)
        .contentMargins(.horizontal, isSmall ? 0 : 57, for: .scrollContent)
        .scrollTargetBehavior(.viewAligned(limitBehavior: .alwaysByOne))
        .scrollPosition(id: page, anchor: .center)
        .scrollDisabled(held != nil)
        .onScrollPhaseChange { _, phase in
            if phase == .idle, !fingerScrolls { crown?.takeBack() }
            guard phase == .tracking || phase == .interacting else { return }
            fingerScrolls = true
            crown?.touched()
        }
        .animation(.default, value: board.currentPage)
    }

    private func grid(_ icons: [PlayerAppID]) -> some View {
        LazyVGrid(columns: [GridItem(.fixed(105), spacing: 0), GridItem(.fixed(105), spacing: 0)], spacing: 5) {
            ForEach(icons) { cell($0, spacing: 1, font: 11) }
        }
        .padding(.top, layout.statusBarHeight + layout.gridTop)
        .frame(width: 240, height: canvas.canvasHeight, alignment: .top)
    }

    private func big(_ app: PlayerAppID) -> some View {
        cell(app, spacing: 15, font: 21)
            .frame(width: 126)
            .padding(.top, canvas.screenTop + 52 + (canvas.screenHeight - 240) / 2)
            .frame(height: canvas.canvasHeight, alignment: .top)
    }

    private func cell(_ app: PlayerAppID, spacing: CGFloat, font: CGFloat) -> some View {
        HomeIconCell(store: store, app: app, spacing: spacing, font: font, isHeld: held?.app == app, onOpenApp: onOpenApp)
    }

    // MARK: Moving the icons

    /// The icon's place on the page: which cell a point is in.
    private func cellIndex(_ p: CGPoint) -> Int {
        guard isSmall else { return 0 }
        let y = p.y - layout.statusBarHeight - layout.gridTop
        return (p.x < 120 ? 0 : 1) + (y < 92 ? 0 : 2)
    }

    private func cellCentre(_ cell: Int) -> CGPoint {
        guard isSmall else { return CGPoint(x: 120, y: canvas.screenTop + 115 + (canvas.screenHeight - 240) / 2) }
        return CGPoint(x: cell % 2 == 0 ? 67.5 : 172.5, y: layout.statusBarHeight + layout.gridTop + 36 + (cell > 1 ? 96 : 0))
    }

    private var moving: some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named(NanoCanvasSpace.name))
            .onChanged { v in
                let board = store.springBoard
                if held == nil {
                    let cell = cellIndex(v.startLocation), centre = cellCentre(cell)
                    let icons = board.icons(onPage: board.currentPage)
                    guard icons.indices.contains(cell), abs(v.startLocation.x - centre.x) < iconSize / 2 + 4,
                          abs(v.startLocation.y - centre.y) < iconSize / 2 + 12 else { return }
                    held = (icons[cell], v.location, CGSize(width: centre.x - v.startLocation.x, height: centre.y - v.startLocation.y))
                }
                guard var now = held else { return }
                now.at = v.location
                held = now
                let x = v.location.x + now.grip.width
                edge = x < (isSmall ? 24 : 70) ? -1 : x > (isSmall ? 216 : 170) ? 1 : 0
                guard isSmall else { return }
                let target = min(board.icons.count - 1, board.currentPage * board.iconsPerPage
                    + cellIndex(CGPoint(x: x, y: v.location.y + now.grip.height)))
                if board.icons.firstIndex(of: now.app) != target {
                    withAnimation(.nano(PlayerTransitions.springBoardIconMove)) { store.placeHomeIcon(now.app, at: target) }
                }
            }
            .onEnded { _ in
                edge = 0
                withAnimation(.nano(PlayerTransitions.springBoardIconMove)) { held = nil }
            }
    }

    /// The crown moves from icon to icon and on to the next page (使用者要求的擴充，非韌體).
    /// 0 steps: the icon last stood on, or the first of the page on screen.
    private func turn(_ steps: Int) -> AnyHashable? {
        let board = store.springBoard
        guard !board.isEditing, !board.icons.isEmpty else { return nil }
        let first = (0..<board.currentPage).reduce(0) { $0 + board.icons(onPage: $1).count }
        let here = first..<(first + board.icons(onPage: board.currentPage).count)
        if steps == 0, !here.contains(crownIcon) { crownIcon = first }
        crownIcon = min(max(0, crownIcon + steps), board.icons.count - 1)
        let page = crownIcon / board.iconsPerPage
        if page != board.currentPage {
            fingerScrolls = false
            withAnimation { store.springBoard.currentPage = page }
        }
        return AnyHashable("home." + board.icons[crownIcon].rawValue)
    }
}

/// The icon in a frame of its own size; the bitmap's shadow lies outside it.
private struct HomeIcon: View {
    let app: PlayerAppID
    let isSmall: Bool

    var body: some View {
        let size: CGFloat = isSmall ? 77 : 126
        NanoImage(app.homeAsset(small: isSmall))
            .frame(width: isSmall ? 105 : 154, height: isSmall ? 105 : 164)
            .offset(y: isSmall ? 9 : 8)
            .frame(width: size, height: size)
    }
}

private struct HomeIconCell: View {
    let store: PlayerOSStore
    let app: PlayerAppID
    let spacing: CGFloat
    let font: CGFloat
    let isHeld: Bool
    let onOpenApp: (PlayerAppID, CGRect) -> Void
    @State private var wobble = false
    @State private var iconFrame: CGRect = .zero
    @Environment(\.nanoCrown) private var crown

    var body: some View {
        let editing = store.springBoard.isEditing
        VStack(spacing: spacing) {
            HomeIcon(app: app, isSmall: store.springBoard.useSmallIcons)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(NanoCanvasSpace.name)) } action: { iconFrame = $0 }
                .rotationEffect(.degrees(editing ? (wobble ? 2.2 : -2.2) : 0))
                .animation(editing ? .nano(PlayerTransitions.springBoardWobble) : .nano(PlayerTransitions.springBoardWobbleStop), value: wobble)
                .onChange(of: editing, initial: true) { _, editing in wobble = editing }
            Text(store.appTitle(app))
                .font(.nanoBold(font))
                .foregroundStyle(.white)
                .lineLimit(1)
                .fixedSize()
                .shadow(color: .black.opacity(0.9), radius: 1.5, y: 1)
        }
        .opacity(isHeld ? 0 : 1)
        .contentShape(Rectangle())
        .nanoTarget(store.appTitle(app), key: AnyHashable("home." + app.rawValue)) { openApp() }
        .onTapGesture {
            if !editing {
                crown?.touched()
                openApp()
            }
        }
        .onLongPressGesture(minimumDuration: 0.45) {
            withAnimation(.nano(PlayerTransitions.springBoardEditToggle)) { store.springBoard.isEditing.toggle() }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(store.appTitle(app)))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { if !editing { openApp() } }
        .accessibilityAction(named: Text(store.settings.language == .zhTW ? "往前移動" : "Move Earlier")) { store.moveHomeIcon(app, by: -1) }
        .accessibilityAction(named: Text(store.settings.language == .zhTW ? "往後移動" : "Move Later")) { store.moveHomeIcon(app, by: 1) }
    }

    private func openApp() {
        NanoAssetLoader.shared.playSound(named: "VoiceOver_Select.wav")
        onOpenApp(app, iconFrame)
    }
}
