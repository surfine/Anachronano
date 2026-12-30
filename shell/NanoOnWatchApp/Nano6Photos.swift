import NanoOnWatchCore
import SwiftUI

// Looks and measures: the user guide's 1:1 pictures, p.41 (docs/NANO6-SCREENS.md).

private let photoSampleIDs: [WallpaperID] = WallpaperID.allCases.filter { $0 != .black }

/// Sample photos and albums are only for the existing DEBUG screenshot runs; an
/// ordinary launch with no synced photos shows the empty state instead.
@MainActor
private func showingPhotoSamples() -> Bool {
    #if DEBUG
    guard let route = UserDefaults.standard.string(forKey: "nano6DebugRoute") else { return false }
    return ["photos", "photosEvents", "photosAll", "photoDetail"].contains(route)
    #else
    return false
    #endif
}

/// One photo in the Photos screens: a photo synced from the iPhone, or — until the
/// first photo sync in a DEBUG screenshot run — one of the bundled wallpapers standing
/// in as samples.
enum PhotoContent: Hashable {
    case sample(WallpaperID)
    case synced(SyncedPhoto)
}

/// The photos the Photos screens show, oldest first; `photoDetail(i)` indexes this.
@MainActor
func photoList(_ store: PlayerOSStore) -> [PhotoContent] {
    if store.photoLibrary.isEmpty {
        return showingPhotoSamples() ? photoSampleIDs.map(PhotoContent.sample) : []
    }
    return store.photoLibrary.photos.map(PhotoContent.synced)
}

/// Album names and members (indices into `photoList`).
@MainActor
private func photoAlbums(_ store: PlayerOSStore) -> [(name: String, indices: [Int])] {
    let zh = store.settings.language == .zhTW
    guard !store.photoLibrary.isEmpty else {
        guard showingPhotoSamples() else { return [] }
        let names = zh ? ["精選", "自然", "抽象"] : ["Favourites", "Nature", "Abstract"]
        return names.enumerated().map { album, name in
            (name, photoSampleIDs.indices.filter { $0 % 3 == album })
        }
    }
    let position = Dictionary(store.photoLibrary.photos.enumerated().map { ($0.element.id, $0.offset) },
                              uniquingKeysWith: { a, _ in a })
    return store.photoLibrary.visibleAlbums.map { entry in
        (entry.album.name, entry.photos.compactMap { position[$0.id] })
    }
}

/// Events: synced photos grouped by day, newest day first (indices into `photoList`).
@MainActor
private func photoEvents(_ store: PlayerOSStore) -> [(day: Date, indices: [Int])] {
    let position = Dictionary(store.photoLibrary.photos.enumerated().map { ($0.element.id, $0.offset) },
                              uniquingKeysWith: { a, _ in a })
    return store.photoLibrary.events().map { ($0.day, $0.photos.compactMap { position[$0.id] }) }
}

private func eventTitle(_ day: Date, _ zh: Bool) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: zh ? "zh_TW" : "en_US")
    f.setLocalizedDateFormatFromTemplate(zh ? "yMMMd" : "MMMdy")
    return f.string(from: day)
}

@MainActor
private func photos(in collection: PhotoCollection, _ store: PlayerOSStore) -> [(Int, PhotoContent)] {
    let list = photoList(store)
    func pick(_ indices: [Int]) -> [(Int, PhotoContent)] { indices.filter(list.indices.contains).map { ($0, list[$0]) } }
    switch collection {
    case .all:
        return Array(list.enumerated()).map { ($0.offset, $0.element) }
    case let .album(album):
        let albums = photoAlbums(store)
        return albums.indices.contains(album) ? pick(albums[album].indices) : []
    case let .event(event):
        let events = photoEvents(store)
        return events.indices.contains(event) ? pick(events[event].indices) : []
    case .events:
        return []
    }
}

/// A photo cell or full-screen photo.
struct PhotoContentImage: View {
    let content: PhotoContent
    var thumbnail = false
    var contentMode: ContentMode = .fill

    var body: some View {
        switch content {
        case let .sample(wp):
            NanoImage(wp.fullAsset, contentMode: contentMode)
        case let .synced(photo):
            #if os(iOS)
            Nano6PhonePhoto(id: photo.id, thumbnail: thumbnail, mode: contentMode)
            #else
            if let image = SyncedPhotoCache.shared.image(photo, thumbnail: thumbnail) {
                Image(uiImage: image).resizable().aspectRatio(contentMode: contentMode)
            } else {
                Color.black
            }
            #endif
        }
    }
}

/// 0x0dad0cdf, 0x0dad0ce0
private func itemCount(_ n: Int, _ zh: Bool) -> String { zh ? "\(n) 個項目" : n == 1 ? "1 Item" : "\(n) Items" }

/// `TPhotosMenuTopLevelCntlr`: All Photos, Events, then every album. Faces is left out:
/// PhotoKit does not tell apps about people.
public struct PhotosView: View {
    let store: PlayerOSStore

    public var body: some View {
        let zh = store.settings.language == .zhTW
        let list = photoList(store)
        if list.isEmpty {
            VStack(spacing: 0) {
                NanoStatusBar(store: store, titleOverride: zh ? "照片" : "Photos")
                Nano6Empty(sign: "n6_0990", title: zh ? "沒有照片" : "No Photos")
            }
            .nanoScreenFrame(alignment: .top)
        } else {
            let events = store.photoLibrary.isEmpty ? [] : photoEvents(store)
            let albums = photoAlbums(store)
            Nano6ListPage(store: store, title: zh ? "照片" : "Photos") {
                NanoListRow(title: zh ? "所有照片" : "All Photos", subtitle: itemCount(list.count, zh), sign: .picture("n6_0982")) {
                    store.push(.photosCollection(.all))
                }
                if let first = events.first {
                    NanoListRow(title: zh ? "事件" : "Events",
                                subtitle: zh ? "\(events.count) 個事件" : events.count == 1 ? "1 Event" : "\(events.count) Events",
                                sign: sign(first.indices, list)) { store.push(.photosCollection(.events)) }
                }
                ForEach(albums.indices, id: \.self) { i in
                    NanoListRow(title: albums[i].name, subtitle: itemCount(albums[i].indices.count, zh),
                                sign: sign(albums[i].indices, list)) { store.push(.photosCollection(.album(i))) }
                }
            }
        }
    }
}

private func sign(_ indices: [Int], _ list: [PhotoContent]) -> Nano6RowSign {
    guard let i = indices.first, list.indices.contains(i) else { return .picture("n6_0982") }
    return .photo(list[i])
}

/// A group's thumbnails, or the days of Events.
public struct PhotoCollectionView: View {
    let store: PlayerOSStore
    let collection: PhotoCollection

    private var title: String {
        let zh = store.settings.language == .zhTW
        switch collection {
        case .all: return zh ? "所有照片" : "All Photos"
        case let .album(i):
            let albums = photoAlbums(store)
            return albums.indices.contains(i) ? albums[i].name : (zh ? "相簿" : "Album")
        case let .event(i):
            let events = photoEvents(store)
            return events.indices.contains(i) ? eventTitle(events[i].day, zh) : (zh ? "事件" : "Events")
        case .events: return zh ? "事件" : "Events"
        }
    }

    public var body: some View {
        let zh = store.settings.language == .zhTW
        if collection == .events {
            let events = photoEvents(store)
            let list = photoList(store)
            Nano6ListPage(store: store, title: title) {
                ForEach(events.indices, id: \.self) { e in
                    NanoListRow(title: eventTitle(events[e].day, zh), subtitle: itemCount(events[e].indices.count, zh),
                                sign: sign(events[e].indices, list)) { store.push(.photosCollection(.event(e))) }
                }
            }
        } else {
            VStack(spacing: 0) {
                NanoStatusBar(store: store, titleOverride: title)
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(72), spacing: 4), count: 3), spacing: 4) {
                        ForEach(photos(in: collection, store), id: \.0) { index, content in
                            Button { store.push(.photoDetail(index)) } label: {
                                PhotoContentImage(content: content, thumbnail: true).frame(width: 72, height: 72).clipped()
                            }
                            .buttonStyle(NanoPlainStyle())
                            .nanoTarget("photo \(index)") { store.push(.photoDetail(index)) }
                            .accessibilityLabel(Text(zh ? "照片" : "Photo"))
                        }
                    }
                    .padding(8)
                }
                .nanoListClearance(horizontalPadding: 8)
            }
            .nanoScreenFrame(alignment: .top)
            .background(Color.black)
        }
    }
}

/// One picture (figure p.41). Swipe to the next, tap for the controls, double tap to zoom.
public struct PhotoDetailView: View {
    let store: PlayerOSStore
    /// The pictures of the group it was opened from.
    private let group: [PhotoContent]
    @State private var position: Int
    @State private var drag: CGFloat = 0
    @State private var isZoomed = false
    @State private var pan: CGSize = .zero
    @State private var panned: CGSize = .zero
    @State private var isSlideshow = false
    @State private var showControls = false
    @State private var transition: AnyTransition = .opacity
    @Environment(\.nanoCanvas) private var canvas

    public init(store: PlayerOSStore, index: Int) {
        self.store = store
        var items = photos(in: .all, store)
        if case let .photosCollection(collection) = store.navigationStack.dropLast().last {
            let inside = photos(in: collection, store)
            if inside.contains(where: { $0.0 == index }) { items = inside }
        }
        group = items.map(\.1)
        _position = State(initialValue: items.firstIndex { $0.0 == index } ?? 0)
    }

    public var body: some View {
        let zh = store.settings.language == .zhTW
        let height = canvas.canvasHeight
        ZStack {
            Color.black
            if group.indices.contains(position) {
                if isSlideshow {
                    picture(position).id(position).transition(transition)
                } else {
                    ForEach(max(0, position - 1)...min(group.count - 1, position + 1), id: \.self) { i in
                        picture(i)
                            .scaleEffect(isZoomed && i == position ? 2 : 1)
                            .offset(isZoomed ? pan : .zero)
                            .offset(x: CGFloat(i - position) * 250 + drag)
                    }
                }
            }
        }
        .frame(width: 240, height: height)
        .clipped()
        .contentShape(.rect)
        .onTapGesture(count: 2) {
            guard !isSlideshow else { return }
            withAnimation(.nano(PlayerTransitions.photoZoom)) {
                isZoomed.toggle()
                (pan, panned) = (.zero, .zero)
            }
        }
        .onTapGesture {
            // A tap stops a slideshow (p.42); otherwise it shows or hides the controls.
            if isSlideshow { isSlideshow = false; show(true) } else { show(!showControls) }
        }
        .gesture(swipe)
        .nanoKeepsSwipe(isZoomed || position > 0)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(zh ? "照片" : "Photo"))
        .accessibilityValue(Text("\(position + 1)/\(group.count)"))
        .accessibilityAdjustableAction { turn($0 == .increment ? 1 : -1) }
        .overlay { if showControls { controls(zh).transition(.opacity) } }
        .nanoScreenFrame()
        .nanoDial { turn($0 > 0 ? 1 : -1) }
        .nanoPress { toggleSlideshow() }
        .nanoTurnsWithWrist()
        .task(id: isSlideshow) {
            guard let seconds = store.settings.photoDuration.seconds else { isSlideshow = false; return }
            while isSlideshow, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(seconds))
                guard isSlideshow, !Task.isCancelled else { return }
                next()
            }
        }
        #if DEBUG
        .onAppear { showControls = UserDefaults.standard.bool(forKey: "nano6DebugControls") }
        #endif
    }

    private func picture(_ i: Int) -> some View {
        // Like the Now Playing art: the photo fills the canvas height.
        PhotoContentImage(content: group[i]).frame(width: 240, height: canvas.canvasHeight).clipped()
    }

    @ViewBuilder private func controls(_ zh: Bool) -> some View {
        let top = canvas.screenTop, drop = canvas.screenHeight - 240
        let y = top + 216 + drop
        let inset = max(0, canvas.cornerInset(y0: 206, y1: 226, drop: drop) - 6)
        ZStack {
            VStack(spacing: 0) {
                Color.black.opacity(0.6).frame(height: top)
                Nano6Slice(name: "n6_1257").frame(height: 47)
                Spacer()
                Nano6Slice(name: "n6_1256").frame(height: 51)
            }
            .allowsHitTesting(false)
            Button { _ = store.pop() } label: { NanoImage("n6_1258").frame(width: 35, height: 35).frame(width: 48, height: 47).contentShape(.rect) }
                .buttonStyle(NanoPlainStyle())
                .accessibilityLabel(Text(zh ? "縮覽圖" : "Thumbnails"))
                .at(27.5, top + 23.5)
            Text("\(position + 1)/\(group.count)").font(.nanoBold(15)).foregroundStyle(.white)
                .shadow(color: .black.opacity(0.5), radius: 0, y: 1)
                .at(120, top + 21)
            arrow("n6_1260", zh ? "上一張照片" : "Previous Photo", -1).at(26 + inset, y)
            Button { toggleSlideshow() } label: {
                NanoImage(isSlideshow ? "n6_1272" : "n6_1262").frame(width: 27, height: 28).frame(width: 60, height: 51).contentShape(.rect)
            }
            .buttonStyle(NanoPlainStyle())
            .accessibilityLabel(Text(isSlideshow ? (zh ? "暫停幻燈片" : "Pause Slideshow") : (zh ? "播放幻燈片" : "Play Slideshow")))
            .at(123, y)
            arrow("n6_1261", zh ? "下一張照片" : "Next Photo", 1).at(215 - inset, y)
        }
        .frame(width: 240, height: canvas.canvasHeight)
    }

    /// The arrows sit low in their 73x73 bitmaps.
    private func arrow(_ bitmap: String, _ label: String, _ delta: Int) -> some View {
        Button { turn(delta) } label: { NanoImage(bitmap).frame(width: 73, height: 73).offset(y: -2).frame(width: 60, height: 51).contentShape(.rect) }
            .buttonStyle(NanoPlainStyle())
            .accessibilityLabel(Text(label))
            .disabled(!group.indices.contains(position + delta) && !store.settings.photoRepeat)
    }

    private var swipe: some Gesture {
        DragGesture(minimumDistance: 8)
            .onChanged { v in
                if isZoomed {
                    pan = CGSize(width: panned.width + v.translation.width, height: panned.height + v.translation.height)
                } else if !isSlideshow, abs(v.translation.width) > abs(v.translation.height), position > 0 || v.translation.width < 0 {
                    drag = v.translation.width
                }
            }
            .onEnded { v in
                if isZoomed {
                    // The picture's edges stop at the screen's.
                    let reach = CGSize(width: 120, height: canvas.canvasHeight / 2)
                    withAnimation(.nano(PlayerTransitions.photoZoom)) {
                        pan = CGSize(width: min(reach.width, max(-reach.width, pan.width)), height: min(reach.height, max(-reach.height, pan.height)))
                    }
                    panned = pan
                    return
                }
                let delta = drag < -60 || v.predictedEndTranslation.width < -150 ? 1 : drag > 60 || v.predictedEndTranslation.width > 150 ? -1 : 0
                withAnimation(.nano(PlayerTransitions.photoAdvance)) {
                    if delta != 0, drag != 0, group.indices.contains(position + delta) { position += delta }
                    drag = 0
                }
            }
    }

    private func show(_ on: Bool) {
        // Firmware `Photos_FullScreen_Fade_Transitions` is the same alpha transition as
        // `Touch_NowPlaying_Frontside_Transitions`: linear 120 ms in, 300 ms out.
        withAnimation(.nano(on ? PlayerTransitions.nowPlayingControlsShow : PlayerTransitions.nowPlayingControlsHide)) { showControls = on }
    }

    private func toggleSlideshow() {
        isSlideshow.toggle()
        (isZoomed, pan, panned) = (false, .zero, .zero)
        if isSlideshow { show(false) }
    }

    /// By hand: one on or back, round again when Repeat is on.
    private func turn(_ delta: Int) {
        guard !group.isEmpty else { return }
        (isZoomed, pan, panned) = (false, .zero, .zero)
        transition = .opacity
        let target = position + delta
        withAnimation(.nano(PlayerTransitions.photoAdvance)) {
            position = store.settings.photoRepeat ? (target + group.count) % group.count : min(group.count - 1, max(0, target))
        }
    }

    /// `TPhotosSettingsCntlr` drives the slideshow's shuffle, repeat and transition.
    private func next() {
        guard group.count > 1 else { return }
        transition = slideshowTransition(store.settings.photoTransition, forward: true)
        var target = position + 1
        if store.settings.photoShuffle {
            repeat { target = Int.random(in: group.indices) } while target == position
        } else if target >= group.count {
            guard store.settings.photoRepeat else { isSlideshow = false; show(true); return }
            target = 0
        }
        withAnimation(.nano(PlayerTransitions.photoAdvance)) { position = target }
    }
}

/// The slideshow's Transitions setting (`TPhotosSettingsCntlr_Transitions`), mapped to
/// the transitions SwiftUI offers. The manual advance path does not use this.
private func slideshowTransition(_ setting: PhotoTransition, forward: Bool) -> AnyTransition {
    switch setting {
    case .off:
        return .identity
    case .random:
        let choices: [PhotoTransition] = [.fade, .slide, .push, .fadeToBlack, .zoom, .cube, .flip, .origami]
        return slideshowTransition(choices.randomElement() ?? .fade, forward: forward)
    case .fade, .fadeToBlack:
        // The full-screen photo sits on black, so a fade passes through black.
        return .opacity
    case .slide:
        return .slide
    case .push:
        return .push(from: forward ? .trailing : .leading)
    case .zoom:
        return .scale(scale: 0.8)
    case .cube, .flip, .origami:
        // SwiftUI has no built-in cube/flip/origami transition; use its scale
        // transition rather than inventing a custom one.
        return .scale(scale: 0.9)
    }
}
