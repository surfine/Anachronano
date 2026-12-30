import NanoOnWatchCore
import Observation
import SwiftUI
import UIKit

// Photos app (iPod nano 7, Pixo OS 1.1.2): the firmware-faithful screens over
// `PlayerPhotoLibrary`. Evidence: docs/NANO7-PHONE-SKIN.md「影片、Podcast、照片：基礎層」
// and「### 照片」; user guide MA1624 p.5, p.37–38. Routes: `Nano7PhotoRoute`.

// MARK: - Settings store

/// Settings › Photos (Time Per Slide, Repeat, Shuffle Photos, Transitions), saved in
/// UserDefaults and feeding Core `SlideshowSettings`.
@MainActor
@Observable
final class Nano7PhotoSettings {
    static let shared = Nano7PhotoSettings()
    private static let timeKey = "nano7.photos.timePerSlide"
    private static let repeatKey = "nano7.photos.repeats"
    private static let shuffleKey = "nano7.photos.shuffle"
    private static let transitionKey = "nano7.photos.transition"

    var timePerSlide: TimeInterval {
        didSet { UserDefaults.standard.set(timePerSlide, forKey: Self.timeKey) }
    }
    var repeats: Bool {
        didSet { UserDefaults.standard.set(repeats, forKey: Self.repeatKey) }
    }
    var shuffle: Bool {
        didSet { UserDefaults.standard.set(shuffle, forKey: Self.shuffleKey) }
    }
    var transition: SlideshowTransition {
        didSet { UserDefaults.standard.set(transition.rawValue, forKey: Self.transitionKey) }
    }

    private init() {
        let d = UserDefaults.standard
        let t = d.double(forKey: Self.timeKey)
        timePerSlide = SlideshowSettings.timeOptions.contains(t) ? t : 3
        repeats = d.bool(forKey: Self.repeatKey)
        shuffle = d.bool(forKey: Self.shuffleKey)
        transition = d.string(forKey: Self.transitionKey).flatMap(SlideshowTransition.init(rawValue:)) ?? .dissolve
    }

    var settings: SlideshowSettings {
        get { SlideshowSettings(timePerSlide: timePerSlide, repeats: repeats, shuffle: shuffle, transition: transition) }
        set {
            timePerSlide = newValue.timePerSlide
            repeats = newValue.repeats
            shuffle = newValue.shuffle
            transition = newValue.transition
        }
    }
}

// MARK: - Photos app

struct Nano7PhotosApp: View {
    let router: Nano7Router
    let playback: PlayerPlayback
    let library: PlayerPhotoLibrary
    let canvasHeight: Double

    var body: some View {
        Nano7Stack(router: router, stack: router.photoStack, canvasHeight: canvasHeight) {
            Nano7PhotoMenuScreen(router: router, playback: playback, library: library, canvasHeight: canvasHeight)
        } screen: { route in
            switch route {
            case .albums:
                Nano7PhotoAlbumsScreen(router: router, playback: playback, library: library, canvasHeight: canvasHeight)
            case let .grid(albumID):
                Nano7PhotoGridScreen(router: router, playback: playback, library: library, albumID: albumID,
                                     canvasHeight: canvasHeight)
            case let .photo(albumID, index):
                Nano7PhotoViewerScreen(router: router, playback: playback, library: library, albumID: albumID,
                                       photos: photos(albumID), start: index)
            }
        }
        .frame(width: 240, height: canvasHeight, alignment: .topLeading)
        .background(Color.white)
        .task { await library.open() }
    }

    private func photos(_ albumID: String?) -> [PhotoAssetRef] {
        guard let albumID, let a = library.albums.first(where: { $0.id == albumID }) else { return library.allPhotos }
        return library.photos(in: .album(a))
    }
}

// MARK: - Menu

/// `TPhotosMenuTopLevelCntlr`: All Photos and Photo Albums with their counts, or
/// `NoContent_Screen_NoPhotos` (`n7_1187`).
struct Nano7PhotoMenuScreen: View {
    let router: Nano7Router
    let playback: PlayerPlayback
    let library: PlayerPhotoLibrary
    let canvasHeight: Double
    @State private var scroll = ScrollPosition(edge: .top)

    private func s(_ key: UInt32, _ en: String) -> String { Nano7Assets.shared.string(key, en) }

    var body: some View {
        let rows = PhotoMenu.topRows(allPhotos: library.allPhotos, albums: library.albums)
        VStack(spacing: 0) {
            Nano7TitleBar(title: s(0x0dad_0cc8, "Photos"), playback: playback)
                .onTapGesture { withAnimation { scroll.scrollTo(edge: .top) } }
            if library.loaded && rows.isEmpty {
                Nano7NoMusic(height: canvasHeight - PlayerListMetrics.titleBarHeight, icon: 1187,
                             title: s(0x0dad_0cc9, "No Photos"))
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                            switch row {
                            case let .allPhotos(count):
                                Nano7Row(icon: nil, title: s(PhotoMenu.allPhotosKey, "All Photos"),
                                         subtitle: countText(count, photos: true), chevron: true) {
                                    router.push(Nano7PhotoRoute.grid(albumID: nil))
                                }
                            case let .photoAlbums(count):
                                Nano7Row(icon: nil, title: s(PhotoMenu.albumsKey, "Photo Albums"),
                                         subtitle: countText(count, photos: false), chevron: true) {
                                    router.push(Nano7PhotoRoute.albums)
                                }
                            }
                        }
                    }
                }
                .scrollPosition($scroll)
                .scrollIndicators(.automatic)
            }
        }
        .background(Color.white)
    }

    private func countText(_ n: Int, photos: Bool) -> String {
        if photos {
            return String(format: s(PhotoMenu.photoCountKey(for: n), "%d Photos"), n)
        }
        return String(format: s(PhotoMenu.albumCountKey(for: n), "%d Albums"), n)
    }
}

/// `Touch_Photo_Albums_Screen`: the albums, Favourites first, each with its count.
struct Nano7PhotoAlbumsScreen: View {
    let router: Nano7Router
    let playback: PlayerPlayback
    let library: PlayerPhotoLibrary
    let canvasHeight: Double

    private func s(_ key: UInt32, _ en: String) -> String { Nano7Assets.shared.string(key, en) }

    var body: some View {
        let albums = PhotoMenu.albums(library.albums)
        VStack(spacing: 0) {
            Nano7TitleBar(title: s(0x0dad_0ffb, "Photo Albums"), playback: playback)
            if albums.isEmpty {
                Nano7NoMusic(height: canvasHeight - PlayerListMetrics.titleBarHeight, icon: 1187,
                             title: s(0x0dad_0cc9, "No Photos"))
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(albums) { a in
                            let n = a.assetIDs.count
                            Nano7Row(icon: nil, title: a.title,
                                     subtitle: String(format: s(PhotoMenu.photoCountKey(for: n), "%d Photos"), n),
                                     chevron: true) {
                                router.push(Nano7PhotoRoute.grid(albumID: a.id))
                            }
                        }
                    }
                }
            }
        }
        .background(Color.white)
    }
}

// MARK: - Thumbnail grid

/// `Touch_ThumbnailGrid_Screen`: four 60-unit square cells a row on black, scrolling
/// vertically (guide p.37: swipe up or down to see the thumbnails).
struct Nano7PhotoGridScreen: View {
    let router: Nano7Router
    let playback: PlayerPlayback
    let library: PlayerPhotoLibrary
    let albumID: String?
    let canvasHeight: Double
    @Environment(\.displayScale) private var scale

    private var photos: [PhotoAssetRef] {
        guard let albumID, let a = library.albums.first(where: { $0.id == albumID }) else { return library.allPhotos }
        return library.photos(in: .album(a))
    }

    var body: some View {
        let list = photos
        Group {
            if list.isEmpty && library.loaded {
                Nano7NoMusic(height: canvasHeight, icon: 1187,
                             title: Nano7Assets.shared.string(0x0dad_0cc9, "No Photos"))
                    .background(Color.white)
            } else {
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(PhotoImageSizing.gridCell), spacing: 0),
                                             count: PhotoImageSizing.gridColumns), spacing: 0) {
                        ForEach(Array(list.enumerated()), id: \.element.id) { i, p in
                            Nano7AsyncPhoto { await library.thumbnail(p.id, pixelsPerUnit: scale) }
                                .frame(width: PhotoImageSizing.gridCell, height: PhotoImageSizing.gridCell)
                                .clipped()
                                .contentShape(.rect)
                                .onTapGesture { router.push(Nano7PhotoRoute.photo(albumID: albumID, index: i)) }
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel(Text(Nano7Assets.shared.string(0x0dad_1027, "Photo image")))
                                .accessibilityHint(Text(Nano7Assets.shared.string(0x0dad_1026, "Double-tap to open")))
                                .accessibilityAddTraits(.isButton)
                                .accessibilityAction { router.push(Nano7PhotoRoute.photo(albumID: albumID, index: i)) }
                        }
                    }
                }
                .background(Color.black)
            }
        }
        .frame(width: 240, height: canvasHeight, alignment: .topLeading)
        .background(Color.black)
    }
}

// MARK: - Full-screen photo

/// `Touch_FullScreen_Screen_*`: the photo, the top bar (grid button, "12∕19") and the
/// bottom controls (← ▶ →) shown by a tap. Gestures: swipe left/right for the next and
/// previous photo (p.37–38), tap for controls, double tap to zoom, pinch to zoom, one
/// finger to pan when zoomed; a zoomed photo pans to its edge first and only then
/// changes photo. Landscape photos use the rotated landscape layout.
struct Nano7PhotoViewerScreen: View {
    let router: Nano7Router
    let playback: PlayerPlayback
    let library: PlayerPhotoLibrary
    let albumID: String?
    let photos: [PhotoAssetRef]
    @Environment(\.displayScale) private var scale

    @State private var index: Int
    @State private var controls = false
    @State private var zoom = PhotoZoom()
    @State private var slideshow: SlideshowPlan?
    @State private var playing = false
    @State private var transitionKind: PhotoChangeKind = .none
    @State private var lastDrag: CGSize = .zero
    @State private var overflowX: Double = 0
    @State private var pinchBase: Double?
    @State private var fadeBlack: Double = 0
    @State private var debugStarted = false

    init(router: Nano7Router, playback: PlayerPlayback, library: PlayerPhotoLibrary, albumID: String?,
         photos: [PhotoAssetRef], start: Int) {
        self.router = router
        self.playback = playback
        self.library = library
        self.albumID = albumID
        self.photos = photos
        _index = State(initialValue: start)
    }

    private enum PhotoChangeKind {
        case none, next, previous, dissolve, slide, push, fadeToBlack, zoom, cube, pageFlip, origami
    }

    private var current: PhotoAssetRef? { photos.indices.contains(index) ? photos[index] : nil }
    private var landscape: Bool {
        guard let p = current else { return false }
        return p.pixelWidth > p.pixelHeight
    }
    private var layoutSize: CGSize {
        landscape ? CGSize(width: PlayerPhoneCanvas.originalHeight, height: PlayerPhoneCanvas.canvasWidth)
                  : CGSize(width: PlayerPhoneCanvas.canvasWidth, height: PlayerPhoneCanvas.originalHeight)
    }

    private func s(_ key: UInt32, _ en: String) -> String { Nano7Assets.shared.string(key, en) }

    var body: some View {
        Group {
            if current != nil {
                viewer
                    .frame(width: layoutSize.width, height: layoutSize.height, alignment: .topLeading)
                    .rotationEffect(.degrees(landscape ? 90 : 0))
                    .frame(width: PlayerPhoneCanvas.canvasWidth, height: PlayerPhoneCanvas.originalHeight, alignment: .center)
                    .clipped()
            } else {
                Color.black.frame(width: 240, height: PlayerPhoneCanvas.originalHeight)
            }
        }
        .frame(width: 240, height: PlayerPhoneCanvas.originalHeight, alignment: .topLeading)
        .background(Color.black)
        .onAppear { Nano7ControlDrag.isActive = true }
        .onDisappear {
            playing = false
            Nano7ControlDrag.isActive = false
        }
        .onChange(of: photos.count, initial: true) { _, count in
            guard count > 0 else { return }
            if index >= count { index = max(0, count - 1) }
            applyDebugStart(count: count)
        }
        .task(id: playing) {
            guard playing else { return }
            while !Task.isCancelled {
                let wait = slideshow?.settings.timePerSlide ?? Nano7PhotoSettings.shared.timePerSlide
                try? await Task.sleep(for: .seconds(wait))
                guard !Task.isCancelled, playing else { return }
                await advanceSlideshow()
            }
        }
    }

    // MARK: Layout

    private var viewer: some View {
        let size = layoutSize
        return ZStack(alignment: .topLeading) {
            Color.black
            photoLayer(size: size)
            Color.black.opacity(fadeBlack).allowsHitTesting(false)
            interactionLayer(size: size)
            if controls {
                controlsLayer(size: size)
                    .transition(.opacity)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .clipped()
    }

    @ViewBuilder
    private func photoLayer(size: CGSize) -> some View {
        if let p = current {
            let content = fitSize(p, in: size)
            ZStack {
                Nano7PhotoImageView(library: library, photo: p, pixelsPerUnit: scale,
                                    landscape: landscape, zoomed: zoom.isZoomed)
                    .frame(width: content.width, height: content.height)
                    .scaleEffect(zoom.scale)
                    .offset(x: zoom.offsetX, y: zoom.offsetY)
                    .accessibilityLabel(s(0x0dad_1027, "Photo image"))
            }
            .frame(width: size.width, height: size.height)
            .clipped()
            .id(index)
            .transition(photoTransition)
        }
    }

    private var photoTransition: AnyTransition {
        switch transitionKind {
        case .none, .fadeToBlack:
            return .identity
        case .next, .push:
            return .asymmetric(insertion: .move(edge: .trailing), removal: .move(edge: .leading))
        case .previous:
            return .asymmetric(insertion: .move(edge: .leading), removal: .move(edge: .trailing))
        case .dissolve:
            return .opacity
        case .slide:
            return .asymmetric(insertion: .move(edge: .trailing), removal: .identity)
        case .zoom:
            return .asymmetric(insertion: .scale(scale: 0.85).combined(with: .opacity),
                               removal: .scale(scale: 1.15).combined(with: .opacity))
        case .cube:
            return .asymmetric(
                insertion: .modifier(active: PhotoTurnModifier(angle: -90, axis: (0, 1, 0), anchor: .leading),
                                     identity: PhotoTurnModifier()),
                removal: .modifier(active: PhotoTurnModifier(angle: 90, axis: (0, 1, 0), anchor: .trailing),
                                   identity: PhotoTurnModifier()))
        case .pageFlip:
            return .asymmetric(
                insertion: .modifier(active: PhotoTurnModifier(angle: -90, axis: (1, 0, 0), anchor: .bottom),
                                     identity: PhotoTurnModifier()),
                removal: .modifier(active: PhotoTurnModifier(angle: 90, axis: (1, 0, 0), anchor: .top),
                                   identity: PhotoTurnModifier()))
        case .origami:
            return .asymmetric(
                insertion: .modifier(active: PhotoTurnModifier(angle: -70, axis: (1, 1, 0), anchor: .center),
                                     identity: PhotoTurnModifier()),
                removal: .modifier(active: PhotoTurnModifier(angle: 70, axis: (1, 1, 0), anchor: .center),
                                   identity: PhotoTurnModifier()))
        }
    }

    private static func animation(for kind: PhotoChangeKind) -> Animation? {
        switch kind {
        case .none, .fadeToBlack: nil
        case .next, .slide, .push: .nano7(Nano7Transitions.photoSlideInFromTrailing)
        case .previous: .nano7(Nano7Transitions.photoSlideInFromLeading)
        case .dissolve: .nano7(Nano7Transitions.photoDissolveIn)
        case .zoom: .nano7(Nano7Transitions.photoZoom)
        case .cube: .nano7(Nano7Transitions.photoCube)
        case .pageFlip: .nano7(Nano7Transitions.photoPageFlip)
        case .origami: .nano7(Nano7Transitions.photoOrigami)
        }
    }

    private func fitSize(_ p: PhotoAssetRef, in size: CGSize) -> CGSize {
        let w = Double(max(p.pixelWidth, 1))
        let h = Double(max(p.pixelHeight, 1))
        let k = min(size.width / w, size.height / h)
        return CGSize(width: w * k, height: h * k)
    }

    // MARK: Controls

    @ViewBuilder
    private func controlsLayer(size: CGSize) -> some View {
        let w = size.width
        let h = size.height
        let midY = h - PhotoViewerLayout.bottomBarHeight / 2
        ZStack(alignment: .topLeading) {
            // Top bar (guide p.37 figure: rows 0…46 dark over the photo) with the
            // 34×34 grid button (drawn; n7_1471 / 1472 inside) and the counter.
            Color.black.opacity(0.38)
                .frame(width: w, height: PhotoViewerLayout.topBarHeight)
                .allowsHitTesting(false)
            Color.black.opacity(0.55)
                .frame(width: w, height: 1)
                .offset(y: PhotoViewerLayout.topBarHeight - 1)
                .allowsHitTesting(false)
            Nano7PhotoGridButton { router.back() }
                .offset(x: PhotoViewerLayout.gridButtonOrigin.x, y: PhotoViewerLayout.gridButtonOrigin.y)
            Text(String(format: s(0x0dad_1009, "%d\u{2215}%d"), index + 1, photos.count))
                .nano7Text(bold: true, size: PhotoViewerLayout.counterFontSize, color: .white,
                           shadow: Color(white: 0, opacity: 0.55))
                .fixedSize()
                .frame(width: w)
                .offset(y: PhotoViewerLayout.counterCapTop
                        + Nano7TextMetrics.capTopToBoxTop(size: PhotoViewerLayout.counterFontSize))
                .allowsHitTesting(false)
            // Bottom bar (guide p.37 figure: rows 382…431, glossy grey over the photo).
            LinearGradient(colors: [Color(white: 0.88, opacity: 0.60), Color(white: 0.60, opacity: 0.68),
                                    Color(white: 0.36, opacity: 0.82)],
                           startPoint: .top, endPoint: .bottom)
                .frame(width: w, height: PhotoViewerLayout.bottomBarHeight)
                .overlay(alignment: .top) {
                    Color.white.opacity(0.45).frame(height: 1)
                }
                .offset(y: h - PhotoViewerLayout.bottomBarHeight)
                .allowsHitTesting(false)
            // ← ▶ → (73×73 / 27×28 firmware bitmaps; centres from the p.37 figure).
            let half = PhotoViewerLayout.controlBitmapSize / 2
            Nano7PhotoIconButton(normal: 1473, pressed: 1479, halo: 1477, size: 73,
                                 label: s(0x0dad_1023, "Previous Photo")) {
                switchPhoto(.previous)
            }
            .offset(x: PhotoViewerLayout.previousCenterX - half, y: midY - half)
            Nano7PhotoIconButton(normal: 1475, pressed: 1476, halo: 1519, size: 28,
                                 label: s(0x0dad_1024, "Play Slideshow"),
                                 width: 27, height: 28) {
                playPressed()
            }
            .offset(x: w / 2 - 13.5, y: midY - 14)
            Nano7PhotoIconButton(normal: 1474, pressed: 1478, halo: 1477, size: 73,
                                 label: s(0x0dad_1022, "Next Photo")) {
                switchPhoto(.next)
            }
            .offset(x: w - PhotoViewerLayout.previousCenterX - half, y: midY - half)
        }
        .frame(width: w, height: h, alignment: .topLeading)
    }

    // MARK: Gestures

    private func interactionLayer(size: CGSize) -> some View {
        Color.clear
            .frame(width: size.width, height: size.height)
            .contentShape(.rect)
            .onTapGesture(count: 2) { doubleTap(at: CGPoint(x: size.width / 2, y: size.height / 2)) }
            .onTapGesture { singleTap() }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(s(0x0dad_1027, "Photo image")))
            .accessibilityValue(Text(String(format: s(0x0dad_1009, "%d∕%d"), index + 1, photos.count)))
            .accessibilityHint(Text(s(0x0dad_1025, "Double-tap for photo controls")))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { singleTap() }
            .gesture(
                DragGesture(minimumDistance: 8)
                    .onChanged { handleDragChanged($0, size: size) }
                    .onEnded { handleDragEnded($0, size: size) }
            )
            .simultaneousGesture(
                MagnifyGesture()
                    .onChanged { handlePinch($0, size: size) }
                    .onEnded { _ in pinchBase = nil }
            )
    }

    private func handleDragChanged(_ v: DragGesture.Value, size: CGSize) {
        guard zoom.isZoomed, let p = current else {
            lastDrag = v.translation
            return
        }
        let delta = CGSize(width: v.translation.width - lastDrag.width,
                           height: v.translation.height - lastDrag.height)
        lastDrag = v.translation
        let content = fitSize(p, in: size)
        let over = zoom.pan(dx: delta.width, dy: delta.height, contentWidth: content.width,
                            contentHeight: content.height, canvasWidth: size.width, canvasHeight: size.height)
        if abs(over.x) > 0.0001 { overflowX += over.x } else { overflowX = 0 }
    }

    private func handleDragEnded(_ v: DragGesture.Value, size: CGSize) {
        if zoom.isZoomed {
            let d = PhotoSwipe.edgeSwitch(overflowX: overflowX)
            overflowX = 0
            lastDrag = .zero
            if let d { switchPhoto(d) }
        } else {
            let d = PhotoSwipe.direction(dx: v.translation.width, predictedDX: v.predictedEndTranslation.width)
            lastDrag = .zero
            if let d { switchPhoto(d) }
        }
    }

    private func handlePinch(_ v: MagnifyGesture.Value, size: CGSize) {
        guard let p = current else { return }
        let base = pinchBase ?? zoom.scale
        pinchBase = base
        let content = fitSize(p, in: size)
        zoom.setScale(base * Double(v.magnification), contentWidth: content.width, contentHeight: content.height,
                      canvasWidth: size.width, canvasHeight: size.height)
    }

    private func doubleTap(at point: CGPoint) {
        guard let p = current else { return }
        let content = fitSize(p, in: layoutSize)
        withAnimation(.nano7(Nano7Transitions.photoZoomToggle)) {
            zoom.toggleDoubleTap(atX: point.x, y: point.y, contentWidth: content.width, contentHeight: content.height,
                                 canvasWidth: layoutSize.width, canvasHeight: layoutSize.height)
        }
    }

    private func singleTap() {
        if playing {
            playing = false
            setControls(true)
        } else {
            setControls(!controls)
        }
    }

    private func setControls(_ visible: Bool) {
        guard controls != visible else { return }
        withAnimation(.nano7(visible ? Nano7Transitions.photoControlsShow : Nano7Transitions.photoControlsHide)) {
            controls = visible
        }
    }

    private func switchPhoto(_ direction: PhotoSwipeDirection) {
        let next = direction == .next ? index + 1 : index - 1
        guard photos.indices.contains(next) else { return }
        if slideshow != nil {
            slideshow = nil
            playing = false
        }
        zoom.reset()
        overflowX = 0
        changePhoto(to: next, kind: direction == .next ? .next : .previous)
    }

    // MARK: Slideshow

    private func playPressed() {
        guard !playing, !photos.isEmpty else { return }
        if slideshow == nil {
            let s = Nano7PhotoSettings.shared.settings
            slideshow = SlideshowPlan(count: photos.count, startAt: index, settings: s)
        }
        playing = true
        setControls(false)
    }

    @MainActor
    private func advanceSlideshow() async {
        guard var plan = slideshow else {
            playing = false
            return
        }
        let settings = plan.settings
        guard let next = plan.advance() else {
            slideshow = nil
            playing = false
            setControls(true)
            return
        }
        slideshow = plan
        if next != index {
            let kind = slideshowKind(SlideshowTransition.resolve(settings.transition))
            changePhoto(to: next, kind: kind)
        }
    }

    private func slideshowKind(_ t: SlideshowTransition) -> PhotoChangeKind {
        switch t {
        case .none: .none
        case .random, .dissolve: .dissolve
        case .slide: .slide
        case .push: .push
        case .fadeToBlack: .fadeToBlack
        case .zoom: .zoom
        case .cube: .cube
        case .pageFlip: .pageFlip
        case .origami: .origami
        }
    }

    private func changePhoto(to newIndex: Int, kind: PhotoChangeKind) {
        guard photos.indices.contains(newIndex), newIndex != index else { return }
        guard kind != .fadeToBlack else {
            fadeToBlackChange(to: newIndex)
            return
        }
        transitionKind = kind
        if let a = Self.animation(for: kind) {
            withAnimation(a) { index = newIndex }
        } else {
            index = newIndex
        }
        library.preheat(Array(photos.dropFirst(newIndex).prefix(3)), pixelsPerUnit: scale)
    }

    /// Fade To Black: fade the photo out to black, change it, fade the new one in.
    /// Both halves use the firmware's fade timings (T10N 0x0dad186a out, 0x0dad1869 in).
    private func fadeToBlackChange(to newIndex: Int) {
        let out = Nano7Transitions.photoDissolveOut
        let inn = Nano7Transitions.photoDissolveIn
        Task { @MainActor in
            withAnimation(.nano7(out)) { fadeBlack = 1 }
            try? await Task.sleep(for: .milliseconds(Int(out.duration * 1000)))
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) {
                transitionKind = .none
                index = newIndex
            }
            library.preheat(Array(photos.dropFirst(newIndex).prefix(3)), pixelsPerUnit: scale)
            try? await Task.sleep(for: .milliseconds(20))
            withAnimation(.nano7(inn)) { fadeBlack = 0 }
        }
    }

    // MARK: DEBUG screenshots

    private func applyDebugStart(count: Int) {
        #if DEBUG
        let d = UserDefaults.standard
        if !controls, d.bool(forKey: "nano7PhotoControls") { controls = true }
        if zoom.scale <= 1, let raw = d.object(forKey: "nano7PhotoZoom") as? String, let v = Double(raw), v > 1,
           let p = current {
            let content = fitSize(p, in: layoutSize)
            zoom.scale = min(max(v, 1), PhotoZoom.maxScale)
            if let px = d.object(forKey: "nano7PhotoPanX") as? String, let x = Double(px) { zoom.offsetX = x }
            if let py = d.object(forKey: "nano7PhotoPanY") as? String, let y = Double(py) { zoom.offsetY = y }
            zoom.clamp(contentWidth: content.width, contentHeight: content.height,
                       canvasWidth: layoutSize.width, canvasHeight: layoutSize.height)
        }
        if !debugStarted, count > 0, d.bool(forKey: "nano7PhotoSlideshow") {
            debugStarted = true
            slideshow = SlideshowPlan(count: photos.count, startAt: min(index, count - 1),
                                      settings: Nano7PhotoSettings.shared.settings)
            playing = true
            controls = false
        }
        #endif
    }
}

/// Rotation used by the Cube, Page Flip and Origami slideshow transitions (drawn with a
/// 3D rotation; their firmware animations were not identified: Core `photoCube` etc.).
private struct PhotoTurnModifier: ViewModifier, Animatable {
    var angle: Double = 0
    let axis: (x: CGFloat, y: CGFloat, z: CGFloat)
    let anchor: UnitPoint

    init(angle: Double = 0, axis: (x: CGFloat, y: CGFloat, z: CGFloat) = (0, 1, 0), anchor: UnitPoint = .center) {
        self.angle = angle
        self.axis = axis
        self.anchor = anchor
    }

    var animatableData: Double {
        get { angle }
        set { angle = newValue }
    }

    func body(content: Content) -> some View {
        content.rotation3DEffect(.degrees(angle), axis: axis, anchor: anchor)
    }
}

// MARK: - Images and buttons

/// One full-screen photo's decoded image; asks for higher-resolution pixels while zoomed.
struct Nano7PhotoImageView: View {
    let library: PlayerPhotoLibrary
    let photo: PhotoAssetRef
    let pixelsPerUnit: Double
    let landscape: Bool
    let zoomed: Bool
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().aspectRatio(contentMode: .fill)
            } else {
                Color.clear
            }
        }
        .task(id: "\(photo.id)|\(landscape)|\(zoomed)") {
            image = await library.fullScreen(photo, pixelsPerUnit: pixelsPerUnit, landscape: landscape,
                                             zoom: zoomed ? PhotoZoom.maxScale : 1)
        }
    }
}

/// A grid cell's or placeholder's async photo.
struct Nano7AsyncPhoto: View {
    /// Fill (grid cells) or fit.
    var fill = true
    let load: () async -> UIImage?
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().aspectRatio(contentMode: fill ? .fill : .fit)
            } else {
                Color(white: 0.15)
            }
        }
        .task { image = await load() }
    }
}

/// The grid button on the top bar: the drawn 34×34 dark rounded square (the p.37
/// figure) with the firmware's 30×30 dots (`n7_1471` / pressed `n7_1472`).
struct Nano7PhotoGridButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) { EmptyView() }
            .buttonStyle(Nano7PhotoGridButtonStyle())
            .accessibilityLabel(Nano7Assets.shared.string(0x0dad_0ff9, "All Photos"))
    }
}

private struct Nano7PhotoGridButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .circular)
                .fill(LinearGradient(colors: [Color(white: 0.48), Color(white: 0.17)],
                                     startPoint: .top, endPoint: .bottom))
            RoundedRectangle(cornerRadius: 8, style: .circular)
                .strokeBorder(Color(white: 0.78, opacity: pressed ? 0.3 : 0.55), lineWidth: 1)
            N7Image(index: pressed ? 1472 : 1471, width: 30, height: 30)
        }
        .frame(width: PhotoViewerLayout.gridButtonSize, height: PhotoViewerLayout.gridButtonSize)
        .contentShape(.rect)
    }
}

/// A bottom-bar photo control drawn from its firmware bitmaps (normal, pressed, and the
/// pressed glow `n7_1477` / `n7_1519`).
struct Nano7PhotoIconButton: View {
    let normal: Int
    let pressed: Int
    var halo: Int?
    let size: Double
    let label: String
    var width: Double?
    var height: Double?
    let action: () -> Void

    var body: some View {
        Button(action: action) { EmptyView() }
            .buttonStyle(Nano7PhotoIconButtonStyle(normal: normal, pressed: pressed, halo: halo, size: size,
                                                   width: width ?? size, height: height ?? size))
            .accessibilityLabel(label)
    }
}

private struct Nano7PhotoIconButtonStyle: ButtonStyle {
    let normal: Int
    let pressed: Int
    let halo: Int?
    let size: Double
    let width: Double
    let height: Double

    func makeBody(configuration: Configuration) -> some View {
        ZStack {
            if configuration.isPressed, let halo {
                N7Image(index: halo)
            }
            N7Image(index: configuration.isPressed ? pressed : normal, width: width, height: height)
        }
        .frame(width: size, height: size)
        .contentShape(.rect)
    }
}
