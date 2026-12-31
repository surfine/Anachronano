import AVFoundation
import NanoOnWatchCore
import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif

/// Photos and Videos: content itself is shown as usual; the light comes from
/// the currently selected photo or video thumbnail through the same cover
/// palette algorithm. No pivot, no rings, corner glass only.
struct ClioPhotosView: View {
    @Bindable var runtime: ClioRuntime
    var initialTab: Int = 0

    @Environment(\.clioStackNamespace) private var stackNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var photoGridColumns: [GridItem] {
        if horizontalSizeClass == .regular {
            return [GridItem(.adaptive(minimum: 160), spacing: 6)]
        }
        return Array(repeating: GridItem(.flexible(), spacing: 4), count: 3)
    }

    @State private var demoPhoto: Int?
    @State private var demoVideo: Int?
    @State private var lightPalette = ClioLightName.dawn.palette
    @State private var lightSourceID = ClioLightName.dawn.rawValue
    private var triage: ClioPhotoTriage { .shared }
    private var front: ClioFront { runtime.front }
    private var menuIndex: Int {
        get { runtime.drafts.photoMenu }
        nonmutating set { runtime.drafts.photoMenu = newValue }
    }

    private var photos: PlayerPhotoLibrary { runtime.photos }
    private var isDemo: Bool {
        #if os(iOS)
        #if DEBUG
        ClioDebug.isDemo || ClioDebug.photosDemo
        #else
        false
        #endif
        #else
        // Mac and TV keep Photos and Videos empty: no demo grid (U4).
        false
        #endif
    }

    /// Whether the page reads the photo library. The Mac and TV stay on the
    /// shared empty page and ask for no library access (U4); a photo library
    /// that was given access is still read as it is.
    private var showsLibrary: Bool {
        #if os(iOS)
        photos.access.canRead
        #else
        true
        #endif
    }
    private var isVideos: Bool { initialTab == 1 }

    private var lightKey: String {
        let ref = isVideos ? "none" : (runtime.drafts.lastPhoto ?? photos.allPhotos.first)?.id ?? "none"
        return "\(initialTab)|\(ref)|\(demoPhoto ?? -1)|\(demoVideo ?? -1)|\(runtime.videos.videos.count)|\(isDemo)"
    }

    @State private var canvas = CGSize.zero
    @State private var source = CGRect.zero
    @State private var frames: [String: CGRect] = [:]

    private var viewerTransition: AnyTransition {
        guard !reduceMotion, canvas.width > 0, canvas.height > 0, source.width > 0 else { return .opacity }
        let scale = min(source.width / canvas.width, source.height / canvas.height)
        return .scale(scale: scale)
            .combined(with: .offset(x: source.midX - canvas.width / 2, y: source.midY - canvas.height / 2))
            .combined(with: .opacity)
    }

    /// Any viewer layer is up: the page's own back button steps aside.
    private var viewerUp: Bool {
        demoVideo != nil
    }

    var body: some View {
        ZStack {
            ClioLight(palette: lightPalette, sourceID: lightSourceID)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ClioScreenTitle(title: isVideos ? String(localized: "videos") : String(localized: "photos"))
                        .clioMatched(id: isVideos ? "clio-word-videos" : "clio-word-photos",
                                     namespace: stackNamespace, reduceMotion: reduceMotion)
                        .padding(.top, ClioLayout.titleBelowBar)
                    if isVideos {
                        videoContent
                    } else {
                        photoContent
                    }
                }
                .padding(.leading, ClioLayout.leading)
                .padding(.trailing, ClioLayout.leading)
                .padding(.bottom, ClioLayout.sectionGap)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .modifier(ClioKeepsRow(list: isVideos ? "videos" : "photos|\(menuIndex)", places: runtime.places))
            .scrollIndicators(.hidden)
            .clioPageBar(title: isVideos ? String(localized: "videos") : String(localized: "photos"),
                         isCovered: viewerUp || demoPhoto != nil)
            .clioBottomBar {
                HStack {
                    // The Mac imports from its open panel; the TV has no file
                    // picker, so its empty state keeps the words only.
                    #if !os(tvOS)
                    ClioGlassCapsuleButton(systemName: "square.and.arrow.down",
                                           title: String(localized: "import")) {
                        front.picksFiles = true
                    }
                    #endif
                    Spacer()
                    if !isVideos && !triage.marked.isEmpty {
                        ClioGlassCapsuleButton(systemName: "trash",
                                               title: String(format: String(localized: "%lld to delete"),
                                                             triage.marked.count),
                                           keepsTitle: true) {
                            triage.showsMarked = true
                        }
                    }
                }
            }
        }
        .onChange(of: lightSourceID, initial: true) {
            if !isVideos { triage.pageLight = (lightPalette, lightSourceID) }
        }
        .accessibilityHidden(viewerUp || demoPhoto != nil)
        .overlay {
            if let index = demoPhoto {
                ClioDemoLargeView(seed: "clio-photo-\(index)",
                                  title: String(format: String(localized: "Photo %lld"), index + 1),
                                  palette: lightPalette, sourceID: lightSourceID) {
                    demoPhoto = nil
                }
                .clioPullToClose { demoPhoto = nil }
                .transition(viewerTransition)
                .zIndex(20)
            }
            if let index = demoVideo {
                ClioDemoVideoView(index: index, palette: lightPalette, sourceID: lightSourceID) {
                    demoVideo = nil
                }
                .clioPullToClose { demoVideo = nil }
                .transition(viewerTransition)
                .zIndex(20)
            }
        }
        .clioHidesBack(viewerUp || demoPhoto != nil)
        .animation(ClioMotion.animation(reduceMotion: reduceMotion), value: demoVideo)
        .onChange(of: photos.allPhotos.count) { _, _ in
            if photos.loaded && !isDemo { triage.prune(existing: photos.allPhotos) }
        }
        .animation(ClioMotion.animation(reduceMotion: reduceMotion),
                   value: demoPhoto)
        .coordinateSpace(name: "media")
        .onGeometryChange(for: CGSize.self) { $0.size } action: { canvas = $0 }
        .task {
            #if os(iOS)
            if !isDemo && !isVideos { await photos.open() }
            #else
            // Mac and TV: Photos asks for no library access (U4).
            #endif
        }
        .task(id: lightKey) { await refreshLight() }
    }

    // MARK: Light

    private func refreshLight() async {
        if !isVideos, let ref = runtime.drafts.lastPhoto,
           let image = await photos.thumbnail(ref.id, pixelsPerUnit: 2),
           let sampled = ClioLightSampler.palette(from: image, cacheKey: ref.id) {
            guard !Task.isCancelled else { return }
            lightPalette = sampled
            lightSourceID = ref.id
            return
        }
        if let index = demoPhoto {
            let seed = "clio-photo-\(index)"
            lightPalette = ClioLightSampler.palette(seed: seed, cacheKey: seed)
            lightSourceID = "photo:" + seed
            return
        }
        if isDemo, !isVideos {
            let seed = "clio-photo-0"
            lightPalette = ClioLightSampler.palette(seed: seed, cacheKey: seed)
            lightSourceID = "photo:" + seed
            return
        }
        if let index = demoVideo {
            let seed = "clio-video-\(index)"
            lightPalette = ClioLightSampler.palette(seed: seed, cacheKey: seed)
            lightSourceID = "video:" + seed
            return
        }
        if isVideos {
            if let first = runtime.videos.videos.first {
                let seed = ClioArtwork.seed(title: first.title, artist: "")
                lightPalette = ClioLightSampler.palette(seed: seed, cacheKey: seed)
                lightSourceID = "video:" + first.id
            } else {
                lightPalette = ClioLightName.night.palette
                lightSourceID = ClioLightName.night.rawValue
            }
            return
        }
        if let first = photos.allPhotos.first {
            if let image = await photos.thumbnail(first.id, pixelsPerUnit: 2),
               let sampled = ClioLightSampler.palette(from: image, cacheKey: first.id) {
                lightPalette = sampled
                lightSourceID = first.id
                return
            }
        }
        lightPalette = ClioLightName.dawn.palette
        lightSourceID = ClioLightName.dawn.rawValue
    }

    // MARK: Photos

    @ViewBuilder
    private var photoContent: some View {
        if isDemo {
            LazyVGrid(columns: photoGridColumns, spacing: horizontalSizeClass == .regular ? 6 : 4) {
                ForEach(0..<15, id: \.self) { i in
                    Button {
                        source = frames["demo-\(i)"] ?? .zero
                        demoPhoto = i
                    } label: {
                        ClioCoverView(seed: "clio-photo-\(i)", cornerRadius: 0)
                    }
                    .buttonStyle(.plain)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("media")) } action: { frames["demo-\(i)"] = $0 }
                    .accessibilityLabel(Text(String(format: String(localized: "Photo %lld"), i + 1)))
                }
            }
            .clioRise(index: 1)
            .padding(.top, 24)
        } else if showsLibrary {
            VStack(alignment: .leading, spacing: 0) {
                menuRow
                if photos.access == .limited {
                    HStack(spacing: 8) {
                        Text(String(localized: "Limited access"))
                            .font(ClioType.secondary15())
                            .clioOnLight(.glow)
                        ClioFilledButton(title: String(localized: "more")) {
                            photos.presentLimitedPicker()
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.top, 8)
                }
                let refs = runtime.shownPhotos
                if refs.isEmpty {
                    emptyText(String(localized: "No photos yet"))
                } else {
                    LazyVGrid(columns: photoGridColumns, spacing: horizontalSizeClass == .regular ? 6 : 4) {
                        ForEach(refs) { ref in
                            Button {
                                runtime.drafts.lastPhoto = ref
                                front.photo = ref
                            } label: {
                                ClioPhotoThumb(library: photos, ref: ref,
                                               favorite: triage.isFavorite(ref.id, in: photos))
                            }
                            .buttonStyle(.plain)
                            .clioMatchedSource(id: ref.id, namespace: stackNamespace, reduceMotion: false)
                            .clioPlaced(ref.id)
                            .accessibilityIdentifier("clio.photoTile")
                        }
                    }
                    .clioRise(index: 1)
                    .padding(.top, 12)
                }
            }
        } else {
            // Import stays on the buoy at the bottom; here, only the way to access.
            // Once access is turned off, asking again shows nothing: Settings it is.
            let off = photos.access == .denied || photos.access == .restricted
            VStack(alignment: .leading, spacing: 12) {
                Text(off ? String(localized: "Photo access is off.")
                         : String(localized: "Allow ClioPod to show your photos."))
                    .font(ClioType.row22())
                    .clioOnLight(.secondary)
                if off {
                    ClioFilledButton(title: String(localized: "open settings")) {
                        #if os(iOS)
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                        #elseif os(macOS)
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security") {
                            NSWorkspace.shared.open(url)
                        }
                        #endif
                    }
                } else {
                    ClioFilledButton(title: String(localized: "allow")) {
                        Task { await photos.open() }
                    }
                }
            }
            .padding(.top, 24)
        }
    }

    @ViewBuilder
    private var menuRow: some View {
        let rows = photos.menu
        if rows.count > 1 {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .firstTextBaseline, spacing: 24) {
                        ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                            let raw = menuTitle(row)
                            let shown = ClioType.containsCJK(raw) ? raw : raw.lowercased()
                            let current = index == menuIndex
                            Button {
                                guard !current else { return }
                                withAnimation(ClioMotion.animation(reduceMotion: reduceMotion)) {
                                    menuIndex = index
                                }
                            } label: {
                                Text(shown)
                                    .font(ClioType.display(shown, size: 30))
                                    .tracking(ClioType.stackTracking(shown, size: 30))
                                    .lineLimit(1)
                                    .fixedSize()
                                    .clioOnLight(current ? .focus : .glow)
                            }
                            .buttonStyle(ClioPressWord())
                            .id(index)
                            .accessibilityAddTraits(current ? [.isHeader, .isSelected] : [])
                        }
                    }
                    .padding(.vertical, 4)
                }
                .onChange(of: menuIndex) { _, idx in
                    withAnimation(ClioMotion.animation(reduceMotion: reduceMotion)) {
                        proxy.scrollTo(idx, anchor: .leading)
                    }
                }
            }
            .clioHorizontal()
            .sensoryFeedback(.selection, trigger: menuIndex)
            .padding(.top, 10)
        }
    }

    private func menuTitle(_ row: PhotoMenuRow) -> String {
        switch row {
        case .allPhotos: String(localized: "all photos")
        case .album(let a): a.title
        }
    }

    private func emptyText(_ text: String) -> some View {
        Text(text)
            .font(ClioType.row22())
            .clioOnLight(.glow)
            .padding(.top, 24)
    }

    // MARK: Videos

    @ViewBuilder
    private var videoContent: some View {
        let list = runtime.videos.videos
        if horizontalSizeClass == .regular, !list.isEmpty || isDemo {
            videoFrames(list)
        } else if !list.isEmpty {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(list.enumerated()), id: \.element.id) { index, video in
                    let seed = ClioArtwork.seed(title: video.title, artist: "")
                    ClioListRow(title: video.title,
                                subtitle: ClioTime.playback(video.duration),
                                coverSeed: seed,
                                cover: AnyView(ClioVideoThumbnail(url: runtime.videos.fileURL(video), seed: seed))) {
                        source = frames["video-\(index)"] ?? .zero
                        runtime.playVideos(at: index)
                        front.showsVideo = true
                    }
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("media")) } action: { frames["video-\(index)"] = $0 }
                    .clioRise(index: index)
                }
            }
            .padding(.top, 12)
        } else if isDemo {
            ClioListRow(title: String(localized: "Demo clip one"), subtitle: "0:12",
                        coverSeed: "clio-video-0") { source = frames["video-0"] ?? .zero; demoVideo = 0 }
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("media")) } action: { frames["video-0"] = $0 }
                .padding(.top, 12)
            ClioListRow(title: String(localized: "Demo clip two"), subtitle: "0:08",
                        coverSeed: "clio-video-1") { source = frames["video-1"] ?? .zero; demoVideo = 1 }
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("media")) } action: { frames["video-1"] = $0 }
        } else {
            #if os(tvOS)
            // The TV has no file picker, so its words do not point at one.
            emptyText(String(localized: "No videos yet"))
            #else
            emptyText(String(localized: "No videos yet. Tap Import to add some."))
            #endif
        }
        if let message = runtime.lastMessage {
            Text(message)
                .font(ClioType.secondary15())
                .clioOnLight(.glow)
                .padding(.top, 12)
        }
    }
}

extension ClioPhotosView {
    /// A page as wide as two or more: the videos as frames, not rows.
    fileprivate func videoFrames(_ list: [ImportedVideo]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 240), spacing: 20, alignment: .top)], alignment: .leading, spacing: 28) {
            if list.isEmpty {
                videoFrame(0, title: String(localized: "Demo clip one"), time: "0:12", seed: "clio-video-0") { demoVideo = 0 }
                videoFrame(1, title: String(localized: "Demo clip two"), time: "0:08", seed: "clio-video-1") { demoVideo = 1 }
            } else {
                ForEach(Array(list.enumerated()), id: \.element.id) { index, video in
                    videoFrame(index, title: video.title, time: ClioTime.playback(video.duration),
                               seed: ClioArtwork.seed(title: video.title, artist: ""),
                               url: runtime.videos.fileURL(video)) {
                        runtime.playVideos(at: index)
                        front.showsVideo = true
                    }
                }
            }
        }
        .padding(.top, 24)
    }

    private func videoFrame(_ index: Int, title: String, time: String, seed: String, url: URL? = nil,
                            open: @escaping () -> Void) -> some View {
        Button {
            source = frames["video-\(index)"] ?? .zero
            open()
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Color.clear
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .overlay {
                        if let url {
                            ClioVideoThumbnail(url: url, seed: seed, wide: true)
                        } else {
                            ClioCoverView(seed: seed, cornerRadius: 0).scaledToFill()
                        }
                    }
                    .clipShape(.rect(cornerRadius: ClioLayout.coverSmallRadius, style: .continuous))
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("media")) } action: { frames["video-\(index)"] = $0 }
                    .padding(.bottom, 8)
                Text(title)
                    .font(ClioType.row22(title))
                    .clioOnLight(.focus)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Text(time)
                    .font(ClioType.secondary15(time))
                    .clioOnLight(.secondary)
            }
            .contentShape(.rect)
        }
        .buttonStyle(ClioPressWord())
        .accessibilityElement(children: .combine)
    }
}

#if os(iOS)
/// Full-screen video player: pure black cinema canvas, edge-to-edge video in
/// both portrait and landscape, double-tap Fit/Fill, single-tap auto-hiding
/// HUD with ±10s skip, interactive scrubber, AirPlay and pull-down dismiss.
struct ClioVideoPlayerView: View {
    @Bindable var runtime: ClioRuntime
    let close: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var controlsVisible = true
    @State private var fillScreen = false
    @State private var hideToken = 0
    @State private var scrubPreview: Double?
    @State private var scrubWidth: CGFloat = 1
    @State private var scrubbing = false
    /// Where the line was when the finger took it.
    @State private var scrubFrom: Double?
    /// How far the picture follows a pull down.
    @State private var pull: CGFloat = 0

    private var player: PlayerVideoPlayer { runtime.playback.video }
    private var isPlaying: Bool { player.nowPlaying?.isPlaying ?? false }

    var body: some View {
        GeometryReader { geo in
            let isLandscape = geo.size.width > geo.size.height
            ZStack {
                Color.black.ignoresSafeArea()

                PlayerVideoSurface(player: player.player, fill: fillScreen)
                    .ignoresSafeArea()
                    .contentShape(.rect)
                    .onTapGesture(count: 2) {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                            fillScreen.toggle()
                        }
                        bumpHideTimer()
                    }
                    .onTapGesture {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                            controlsVisible.toggle()
                        }
                        if controlsVisible { bumpHideTimer() }
                    }
                    // Pulled down it follows the finger and closes as Now Playing does.
                    .gesture(DragGesture(minimumDistance: 24, coordinateSpace: .global)
                        .onChanged { value in
                            let t = value.translation
                            if pull > 0 || t.height > abs(t.width) * 1.4 { pull = max(0, t.height - 24) }
                        }
                        .onEnded { value in
                            guard pull > 0 else { return }
                            if ClioGesture.collapses(y: Double(pull), v: Double(value.velocity.height),
                                                     height: Double(geo.size.height)) {
                                close()
                            } else {
                                withAnimation(reduceMotion ? ClioMotion.reduced
                                              : ClioMotion.release(velocity: Double(value.velocity.height),
                                                                   distance: Double(-pull))) { pull = 0 }
                            }
                        })

                if player.isLoading {
                    ProgressView()
                        .tint(.white)
                        .scaleEffect(1.2)
                        .allowsHitTesting(false)
                }

                if controlsVisible {
                    hudScrim
                        .transition(.opacity)
                        .allowsHitTesting(false)

                    VStack(spacing: 0) {
                        topBar(isLandscape: isLandscape)
                        Spacer(minLength: 0)
                        centerTransport(isLandscape: isLandscape)
                        Spacer(minLength: 0)
                        bottomScrubber(isLandscape: isLandscape)
                    }
                    .transition(.opacity)
                }
            }
            .offset(y: pull)
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(!controlsVisible)
        .persistentSystemOverlays(controlsVisible ? .automatic : .hidden)
        .task(id: "\(hideToken)-\(controlsVisible)-\(isPlaying)-\(scrubbing)") {
            guard controlsVisible, isPlaying, !scrubbing else { return }
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled, controlsVisible, isPlaying, !scrubbing else { return }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                controlsVisible = false
            }
        }
        .onChange(of: isPlaying) { _, playing in
            if !playing {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    controlsVisible = true
                }
            } else {
                bumpHideTimer()
            }
        }
    }

    private func bumpHideTimer() {
        hideToken += 1
    }

    private var hudScrim: some View {
        VStack(spacing: 0) {
            LinearGradient(colors: [.black.opacity(0.68), .clear], startPoint: .top, endPoint: .bottom)
                .frame(height: 130)
            Spacer(minLength: 0)
            LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .top, endPoint: .bottom)
                .frame(height: 160)
        }
        .ignoresSafeArea()
    }

    private func topBar(isLandscape: Bool) -> some View {
        HStack(spacing: 12) {
            ClioGlassIconButton(systemName: "xmark", label: String(localized: "Close")) {
                close()
            }
            if let current = player.current {
                Text(current.title)
                    .font(ClioType.body17(current.title))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.45), radius: 3, y: 1)
                    .lineLimit(isLandscape ? 1 : 2)
            }
            Spacer(minLength: 8)
            ClioGlassIconButton(
                systemName: fillScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                label: fillScreen ? String(localized: "Fit to screen") : String(localized: "Fill screen")
            ) {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                    fillScreen.toggle()
                }
                bumpHideTimer()
            }
            ClioGlassOutputButton()
        }
        .padding(.horizontal, isLandscape ? 24 : ClioLayout.corner)
        .padding(.top, isLandscape ? 12 : 8)
    }

    private func centerTransport(isLandscape: Bool) -> some View {
        HStack(spacing: isLandscape ? 52 : 40) {
            Button {
                let current = player.nowPlaying?.elapsed ?? 0
                player.seek(to: max(0, current - 10))
                bumpHideTimer()
            } label: {
                Image(systemName: "gobackward.10")
                    .font(.system(size: 28, weight: .medium))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.5), radius: 4, y: 1)
                    .frame(width: 52, height: 52)
                    .contentShape(.circle)
            }
            .buttonStyle(ClioPressFade())
            .accessibilityLabel(Text(String(localized: "Skip back 10 seconds")))

            Button {
                runtime.playback.togglePlayPause()
                bumpHideTimer()
            } label: {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 32, weight: .semibold))
                    .contentTransition(.symbolEffect(.replace))
                    .foregroundStyle(.white)
                    .frame(width: 68, height: 68)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .environment(\.colorScheme, .dark)
            }
            .buttonStyle(ClioPressFade())
            .accessibilityLabel(Text(isPlaying ? String(localized: "Pause") : String(localized: "Play")))

            Button {
                let current = player.nowPlaying?.elapsed ?? 0
                let duration = player.nowPlaying?.duration ?? 0
                player.seek(to: duration > 0 ? min(duration, current + 10) : current + 10)
                bumpHideTimer()
            } label: {
                Image(systemName: "goforward.10")
                    .font(.system(size: 28, weight: .medium))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.5), radius: 4, y: 1)
                    .frame(width: 52, height: 52)
                    .contentShape(.circle)
            }
            .buttonStyle(ClioPressFade())
            .accessibilityLabel(Text(String(localized: "Skip forward 10 seconds")))
        }
    }

    @ViewBuilder
    private func bottomScrubber(isLandscape: Bool) -> some View {
        if let info = player.nowPlaying {
            TimelineView(.animation(minimumInterval: 0.25, paused: !info.isPlaying && !scrubbing)) { _ in
                let duration = max(0, info.duration)
                let liveElapsed = max(0, info.elapsed)
                let shownElapsed = scrubPreview ?? liveElapsed
                let fraction = duration > 0 ? min(1, max(0, shownElapsed / duration)) : 0
                VStack(spacing: 6) {
                    ClioProgressBar(fraction: fraction, showsThumb: true, isDragging: scrubbing)
                        .frame(height: 32)
                        .contentShape(.rect)
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { scrubWidth = max(1, $0) }
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { value in
                                    guard duration > 0 else { return }
                                    // As in Now Playing, the line moves by as much as the finger does.
                                    let from = scrubFrom ?? fraction
                                    scrubFrom = from
                                    scrubbing = true
                                    scrubPreview = min(1, max(0, from + Double(value.translation.width / scrubWidth))) * duration
                                }
                                .onEnded { value in
                                    defer {
                                        scrubbing = false
                                        scrubPreview = nil
                                        scrubFrom = nil
                                        bumpHideTimer()
                                    }
                                    guard let scrubPreview, abs(value.translation.width) > 0 else { return }
                                    player.seek(to: scrubPreview)
                                }
                        )
                    HStack {
                        Text(ClioTime.playback(shownElapsed))
                        Spacer()
                        Text("−" + ClioTime.playback(max(0, duration - shownElapsed)))
                    }
                    .font(ClioType.note13())
                    .foregroundStyle(.white.opacity(0.85))
                    .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
                    .monospacedDigit()
                }
                .padding(.horizontal, isLandscape ? 28 : ClioLayout.corner)
                .padding(.bottom, isLandscape ? 12 : 16)
            }
        }
    }
}
#endif

struct ClioPhotoThumb: View {
    let library: PlayerPhotoLibrary
    let ref: PhotoAssetRef
    var favorite = false
    @State private var image: ClioImage?

    var body: some View {
        // The cell is a square set by the grid column; the photo fills it and is
        // cropped. Sizing the cell from the image instead lets panoramas and
        // tall screenshots push past their column.
        Color.white.opacity(0.12)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    Image(clioImage: image)
                        .resizable()
                        .scaledToFill()
                }
            }
            .clipped()
            .overlay(alignment: .bottomLeading) {
                if favorite {
                    Image(systemName: "heart.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.4), radius: 2)
                        .padding(6)
                }
            }
            .contentShape(.rect)
        .task(id: ref.id) {
            if image == nil {
                image = await library.thumbnail(ref.id, pixelsPerUnit: 3)
            }
        }
        .accessibilityLabel(Text(favorite ? String(localized: "Photo, favorite") : String(localized: "Photo")))
    }
}

/// Photos marked for deletion. Tap one to put it back; "delete" removes them
/// all in one request, so iOS asks once.
struct ClioMarkedPhotosView: View {
    let library: PlayerPhotoLibrary
    let palette: ClioLightPalette
    let sourceID: String
    let close: () -> Void
    @State private var deleting = false
    @State private var confirmImported = false

    private var includesImported: Bool {
        triage.marked.contains { ReceivedPhotoLibrary.isReceived($0) }
    }

    private func commitDeletion() {
        guard !deleting, !refs.isEmpty, refs.count == triage.marked.count else { return }
        deleting = true
        Task {
            _ = await triage.deleteMarked(library: library)
            deleting = false
        }
    }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var triage: ClioPhotoTriage { .shared }
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var photoGridColumns: [GridItem] {
        if horizontalSizeClass == .regular {
            return [GridItem(.adaptive(minimum: 160), spacing: 6)]
        }
        return Array(repeating: GridItem(.flexible(), spacing: 4), count: 3)
    }

    private var refs: [PhotoAssetRef] {
        let byID = Dictionary(library.allPhotos.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return triage.marked.compactMap { byID[$0] }
    }

    var body: some View {
        ZStack {
            ClioLight(palette: palette, sourceID: sourceID)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ClioScreenTitle(title: String(localized: "to delete"))
                        .padding(.top, ClioLayout.titleBelowBar)
                    Text(includesImported
                         ? String(localized: "Tap a photo to put it back. Imported photos are permanently deleted from ClioPod.")
                         : String(localized: "Tap a photo to put it back. Deleted photos stay in Recently Deleted in Photos for 30 days."))
                        .font(ClioType.secondary15())
                        .clioOnLight(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 8)
                    LazyVGrid(columns: photoGridColumns, spacing: horizontalSizeClass == .regular ? 6 : 4) {
                        ForEach(refs) { ref in
                            Button {
                                withAnimation(ClioMotion.animation(reduceMotion: reduceMotion)) { triage.unmark(ref.id) }
                            } label: {
                                ClioPhotoThumb(library: library, ref: ref)
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint(Text(String(localized: "Puts the photo back")))
                            .transition(.scale(scale: 0.8).combined(with: .opacity))
                        }
                    }
                    .padding(.top, 16)
                }
                .padding(.horizontal, ClioLayout.leading)
                .padding(.bottom, ClioLayout.sectionGap)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.hidden)
            .clioPageBar(title: String(localized: "to delete"))
            .clioBottomBar {
                HStack {
                    ClioGlassCapsuleButton(systemName: "arrow.uturn.backward", title: String(localized: "put all back")) {
                        withAnimation(ClioMotion.animation(reduceMotion: reduceMotion)) { triage.unmarkAll() }
                    }
                    Spacer()
                    ClioGlassCapsuleButton(systemName: "trash",
                                           title: String(format: String(localized: "delete %lld"), refs.count),
                                           keepsTitle: true) {
                        if includesImported { confirmImported = true }
                        else { commitDeletion() }
                    }
                    .disabled(refs.isEmpty || refs.count != triage.marked.count)
                    .confirmationDialog(String(localized: "Imported photos cannot be recovered."),
                                        isPresented: $confirmImported, titleVisibility: .visible) {
                        Button(String(format: String(localized: "delete %lld"), refs.count), role: .destructive) {
                            commitDeletion()
                        }
                        Button(String(localized: "Cancel"), role: .cancel) {}
                    }
                }
            }
        }
        .disabled(deleting)
        .onChange(of: triage.marked.isEmpty) { _, empty in if empty { close() } }
    }
}

/// Debug stand-in photo viewer (gradient tile, no photo library needed).
struct ClioDemoLargeView: View {
    let seed: String
    let title: String
    let palette: ClioLightPalette
    let sourceID: String
    let close: () -> Void

    var body: some View {
        ZStack {
            ClioLight(palette: palette, sourceID: sourceID)
            VStack(alignment: .leading, spacing: 12) {
                ClioCoverView(seed: seed, cornerRadius: 0)
                    .padding(.horizontal, 24)
                Text(title)
                    .font(ClioType.row22(title))
                    .clioOnLight(.secondary)
                    .padding(.horizontal, ClioLayout.leading)
                Spacer()
            }
        }
    }
}

struct ClioDemoVideoView: View {
    let index: Int
    let palette: ClioLightPalette
    let sourceID: String
    let close: () -> Void

    var body: some View {
        ZStack {
            ClioLight(palette: palette, sourceID: sourceID)
            VStack(alignment: .leading, spacing: 12) {
                Text(index == 0 ? String(localized: "Demo clip one") : String(localized: "Demo clip two"))
                    .font(ClioType.row22())
                    .clioOnLight(.focus)
                    .padding(.horizontal, ClioLayout.leading)
                let p = ClioArtwork.palette(seed: "clio-video-\(index)")
                LinearGradient(colors: [ClioColor.color(p.top), ClioColor.color(p.bottom)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .padding(.horizontal, ClioLayout.leading)
                Spacer()
            }
        }
    }
}

// MARK: - Video thumbnail

/// A frame from the video itself (one second in, or the first frame of a
/// shorter clip), cropped square. The seeded stand-in shows until it is ready
/// and stays if the file cannot be read.
struct ClioVideoThumbnail: View {
    let url: URL
    let seed: String
    /// A frame that fills the space it is given, not a row's square.
    var wide = false
    @State private var image: ClioImage?

    private static let cache = NSCache<NSString, ClioImage>()

    @ViewBuilder
    private var picture: some View {
        if !wide {
            ClioArtworkCover(image: image, seed: seed)
        } else if let image {
            Color.clear.overlay { Image(clioImage: image).resizable().scaledToFill() }.clipped()
        } else {
            ClioCoverView(seed: seed, cornerRadius: 0).scaledToFill()
        }
    }

    var body: some View {
        picture
            .task(id: url) {
                let key = "\(url.absoluteString)|\(wide)" as NSString
                if let cached = Self.cache.object(forKey: key) {
                    image = cached
                    return
                }
                let asset = AVURLAsset(url: url)
                let generator = AVAssetImageGenerator(asset: asset)
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = wide ? CGSize(width: 960, height: 960) : CGSize(width: 176, height: 176)
                let seconds = (try? await asset.load(.duration).seconds) ?? 0
                let time = CMTime(seconds: min(1, max(0, seconds / 2)), preferredTimescale: 600)
                guard let frame = try? await generator.image(at: time).image else { return }
                let thumb = ClioImage.clio(cgImage: frame)
                Self.cache.setObject(thumb, forKey: key)
                image = thumb
            }
    }
}

private extension View {
    /// A pull down closes the viewer. Without a drag of its own the pull goes
    /// to the zoom transition of the page below, which closes the whole page
    /// (the photo viewer's deck has its own drag and needs none).
    @ViewBuilder
    func clioPullToClose(_ close: @escaping () -> Void) -> some View {
        #if os(tvOS)
        // The Apple TV remote has no pull down; the close action stays VoiceOver's.
        contentShape(.rect)
            .clioGrabber(onClose: close)
        #else
        contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 10).onEnded { value in
                if value.translation.height > 120,
                   abs(value.translation.height) > abs(value.translation.width) { close() }
            })
            .clioGrabber(onClose: close)
        #endif
    }
}
