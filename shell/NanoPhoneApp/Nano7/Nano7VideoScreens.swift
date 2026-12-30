import NanoOnWatchCore
import SwiftUI

// The Videos app's screens (iPod nano 7 1.1.2), replacing the placeholder views:
// the Videos menu, the empty state, Films, TV Programmes › Series › Episodes,
// Music Videos › artist › songs, the Apple Music music videos, the landscape player
// (`NowPlaying_Video_Screen_Overlay`, user guide 2015 p.27–28) and the chapter list
// (`NowPlaying_Video_Screen_ChapterList`). Evidence and measurements are in
// docs/NANO7-PHONE-SKIN.md「影片 UI（工單 E）」.

// MARK: - Strings

@MainActor
enum Nano7VideoStrings {
    static func s(_ key: UInt32, _ en: String) -> String { Nano7Assets.shared.string(key, en) }

    static func videos(_ n: Int) -> String {
        n == 1 ? s(0x0dad_0c85, "1 Video") : String(format: s(0x0dad_0c86, "%d Videos"), n)
    }

    /// 0x0dad0c8f "%d Series" (the shows list subtitle; Chinese "%d 季").
    static func series(_ n: Int) -> String { String(format: s(0x0dad_0c8f, "%d Series"), n) }

    /// 0x0dad0c90 "Series %d".
    static func season(_ n: Int) -> String { String(format: s(0x0dad_0c90, "Series %d"), n) }

    static func episodes(_ n: Int) -> String {
        n == 1 ? s(0x0dad_0c8e, "1 Episode") : String(format: s(0x0dad_0c8d, "%d Episodes"), n)
    }

    static func unknownArtist() -> String { s(0x0dad_0ca2, "Unknown Artist") }

    // App-specific words (not in the firmware): the empty state must not mention
    // iTunes, and the Apple Music hand-off has no firmware screen.
    static var zh: Bool { Nano7Assets.shared.language == "zh_TW" }
    static var emptyMessage: String { zh ? "點一下，從「檔案」匯入影片" : "Tap to import videos from Files" }
    static var fullVersionHint: String { zh ? "完整版會在「音樂」App 播放" : "Full video plays in the Music app" }
    static var switchingToMusic: String { zh ? "正在切換到「音樂」App⋯" : "Opening the Music app…" }
    static var importedVideos: String { zh ? "匯入的影片" : "Imported Videos" }
    static var appleMusic: String { "Apple Music" }
}

// MARK: - App

struct Nano7VideosApp: View {
    let router: Nano7Router
    let playback: PlayerPlayback
    let store: ImportedVideoStore
    let appleMusic: AppleMusicVideoSource
    let canvasHeight: Double
    @State private var scroll = ScrollPosition(edge: .top)

    var body: some View {
        Nano7Stack(router: router, stack: router.videoStack, canvasHeight: canvasHeight) {
            root
                .frame(width: 240, height: canvasHeight, alignment: .topLeading)
                .background(Color.white)
        } screen: { route in
            screen(route)
                .frame(width: 240, height: canvasHeight, alignment: .topLeading)
                .background(Color.white)
        }
        .frame(width: 240, height: canvasHeight, alignment: .topLeading)
        .background(Color.white)
        .task {
            #if DEBUG
            // `-nano7ImportVideosFromDocuments YES`: the import path without the Files picker
            // (the Simulator's Files picker cannot list the app's folder headlessly).
            if UserDefaults.standard.bool(forKey: "nano7ImportVideosFromDocuments") {
                let docs = URL.documentsDirectory
                let files = (try? FileManager.default.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil)) ?? []
                await store.importFiles(files.filter { ["mp4", "m4v", "mov"].contains($0.pathExtension.lowercased()) })
            }
            #endif
            await appleMusic.load()
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "nano7DemoAppleMusicVideos") {
                appleMusic.debugInject(videoURLs: store.videos.prefix(2).map { store.fileURL($0) })
            }
            await debugPlay()
            #endif
        }
        // Leaving the player (Done, swipe back, a push that replaces it): stop and keep
        // the position. Pushing the chapter list keeps the player in the stack.
        .onChange(of: router.videoStack) { old, new in
            if old.contains(.player), !new.contains(.player), playback.source == .video {
                playback.video.stop()
            }
        }
    }

    #if DEBUG
    /// `-nano7DemoVideoPlay 0 [-nano7DemoVideoChapters YES]`: play that film from the
    /// start, for screenshots (the videos must already be imported).
    private func debugPlay() async {
        let d = UserDefaults.standard
        guard let i = d.object(forKey: "nano7DemoVideoPlay").flatMap({ Int("\($0)") }) else { return }
        let films = store.index.movies
        guard films.indices.contains(i) else { return }
        try? await Task.sleep(for: .milliseconds(350))
        playback.playVideos(films, at: i)
        router.push(.player)
        if d.bool(forKey: "nano7DemoVideoChapters") {
            for _ in 0..<20 where playback.video.chapters.isEmpty { try? await Task.sleep(for: .milliseconds(150)) }
            router.push(.chapterList)
        }
    }
    #endif

    // MARK: Root (MainMenus_Video_Screen)

    private var root: some View {
        let index = store.index
        let empty = index.isEmpty && appleMusic.items.isEmpty
        return VStack(spacing: 0) {
            Nano7TitleBar(title: Nano7VideoStrings.s(0x0dad_0ac7, "Videos"), playback: playback)
                .onTapGesture { withAnimation { scroll.scrollTo(edge: .top) } }
            if empty {
                Nano7VideoEmpty(height: canvasHeight - PlayerListMetrics.titleBarHeight) { router.importingVideos = true }
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(index.categories, id: \.self) { k in
                            Nano7Row(icon: nil, title: Nano7VideoStrings.s(k.titleKey, k.englishTitle), chevron: true) {
                                router.push(.category(k))
                            }
                        }
                        if !appleMusic.items.isEmpty {
                            Nano7Row(icon: nil, title: Nano7VideoStrings.appleMusic,
                                     subtitle: Nano7VideoStrings.s(0x0dad_0c73, "Music Videos"), chevron: true) {
                                router.push(.appleMusic)
                            }
                        }
                    }
                }
                .scrollPosition($scroll)
                .scrollIndicators(.automatic)
            }
        }
    }

    // MARK: Screens

    @ViewBuilder
    private func screen(_ route: Nano7VideoRoute) -> some View {
        switch route {
        case let .category(k):
            categoryScreen(k)
        case let .show(name):
            showScreen(name)
        case let .season(show, number):
            seasonScreen(show: show, number: number)
        case let .musicVideoArtist(name):
            artistScreen(name)
        case .appleMusic:
            Nano7AppleMusicVideoList(playback: playback, appleMusic: appleMusic) { router.push(.player) }
        case .player:
            Nano7VideoPlayerScreen(playback: playback, appleMusic: appleMusic, canvasHeight: canvasHeight,
                                   onDone: { router.back() }, onChapters: { router.push(.chapterList) })
        case .chapterList:
            Nano7VideoChapterList(playback: playback, onPick: { router.back() })
        }
    }

    // Films (MediaLists_Movies_Screen_WithTime), TV Programmes
    // (MediaLists_TVShows_Screen_WithEpisodeCount), Music Videos (MusicVideos_Artists).
    @ViewBuilder
    private func categoryScreen(_ kind: VideoKind) -> some View {
        let index = store.index
        switch kind {
        case .movie:
            Nano7VideoListPage(title: Nano7VideoStrings.s(kind.titleKey, kind.englishTitle), playback: playback) {
                ForEach(Array(index.movies.enumerated()), id: \.element.id) { i, v in
                    Nano7Row(icon: nil, title: v.title, subtitle: VideoTime.elapsed(v.duration), chevron: false) {
                        play(index.movies, i)
                    }
                }
            }
        case .tvShow:
            Nano7VideoListPage(title: Nano7VideoStrings.s(kind.titleKey, kind.englishTitle), playback: playback) {
                ForEach(index.shows, id: \.name) { show in
                    Nano7Row(icon: nil, title: show.name, subtitle: Nano7VideoStrings.series(show.seasons.count), chevron: true) {
                        router.push(.show(show.name))
                    }
                }
            }
        case .musicVideo:
            Nano7VideoListPage(title: Nano7VideoStrings.s(kind.titleKey, kind.englishTitle), playback: playback) {
                ForEach(index.musicVideoArtists, id: \.name) { artist in
                    Nano7Row(icon: nil,
                             title: artist.name.isEmpty ? Nano7VideoStrings.unknownArtist() : artist.name,
                             subtitle: Nano7VideoStrings.videos(artist.videos.count), chevron: true) {
                        router.push(.musicVideoArtist(artist.name))
                    }
                }
            }
        }
    }

    // MediaLists_TVSeasons: the show's seasons ("Series %d" / "%d Episodes").
    private func showScreen(_ name: String) -> some View {
        let show = store.index.shows.first { $0.name == name }
        return Nano7VideoListPage(title: name, playback: playback) {
            ForEach(Array((show?.seasons ?? []).enumerated()), id: \.offset) { i, season in
                Nano7Row(icon: nil, title: Nano7VideoStrings.season(season.number ?? i + 1),
                         subtitle: Nano7VideoStrings.episodes(season.episodes.count), chevron: true) {
                    router.push(.season(show: name, number: season.number))
                }
            }
        }
    }

    // TVEpisodes_Plain: the season's episodes; a tap plays from that episode on.
    private func seasonScreen(show name: String, number: Int?) -> some View {
        let season = store.index.shows.first { $0.name == name }?.seasons.first { $0.number == number }
        let eps = season?.episodes ?? []
        return Nano7VideoListPage(title: name, playback: playback) {
            ForEach(Array(eps.enumerated()), id: \.element.id) { i, v in
                Nano7Row(icon: nil, title: v.title, chevron: false) { play(eps, i) }
            }
        }
    }

    // MusicVideos_Songs_WithAlbumAndArtwork: the artist's songs, default cover n7_1264.
    private func artistScreen(_ name: String) -> some View {
        let vids = store.index.musicVideoArtists.first { $0.name == name }?.videos ?? []
        return Nano7VideoListPage(title: name.isEmpty ? Nano7VideoStrings.unknownArtist() : name, playback: playback) {
            ForEach(Array(vids.enumerated()), id: \.element.id) { i, v in
                Nano7Row(icon: nil, title: v.title, subtitle: v.artist.isEmpty ? nil : v.artist,
                         trailingImage: 1264, chevron: false) {
                    play(vids, i)
                }
            }
        }
    }

    private func play(_ list: [ImportedVideo], _ i: Int) {
        playback.playVideos(list, at: i)
        router.push(.player)
    }
}

// MARK: - Shared list page and empty state

/// Title bar (tap scrolls to the top) over a single plain nano list.
struct Nano7VideoListPage<Content: View>: View {
    let title: String
    let playback: PlayerPlayback
    @ViewBuilder let content: () -> Content
    @State private var scroll = ScrollPosition(edge: .top)

    var body: some View {
        VStack(spacing: 0) {
            // Guide: "Go to the top of a list: Tap the status bar at the top of the screen."
            Nano7TitleBar(title: title, playback: playback)
                .onTapGesture { withAnimation { scroll.scrollTo(edge: .top) } }
            ScrollView {
                LazyVStack(spacing: 0) { content() }
            }
            .scrollPosition($scroll)
            .scrollIndicators(.automatic)
        }
    }
}

/// NoContent_Screen_NoVideos: gradient, `n7_1188`, "No Videos" (0x0dad0cd4) and an
/// explanation of importing from Files (the firmware's 0x0dad0cd5 mentions iTunes and
/// is not used). Layout follows the radio empty screen (firmware picture, SilverDB
/// title and text); a tap opens the Files picker.
struct Nano7VideoEmpty: View {
    let height: Double
    let action: () -> Void

    var body: some View {
        ZStack(alignment: .top) {
            LinearGradient(colors: [.white, Color(white: 212.0 / 255.0)], startPoint: .top, endPoint: .bottom)
            VStack(spacing: 10) {
                N7Image(index: 1188)
                Text(Nano7VideoStrings.s(0x0dad_0cd4, "No Videos"))
                    .nano7Text(bold: true, size: 17, color: Color(red: 0.42, green: 0.46, blue: 0.53), shadow: .white)
                Text(Nano7VideoStrings.emptyMessage)
                    .nano7Text(bold: false, size: 14, color: Color(red: 0.42, green: 0.46, blue: 0.53), shadow: .white)
                    .multilineTextAlignment(.center)
                    .frame(width: 210)
            }
            .frame(width: 240)
            .offset(y: max(8, height / 2 - 130))
        }
        .frame(width: 240, height: height)
        .contentShape(.rect)
        .onTapGesture(perform: action)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(Nano7Assets.shared.string(0x0dad_0cd4, "No Videos")))
        .accessibilityHint(Text(Nano7SettingsText(language: Nano7Assets.shared.language).importFromFiles))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { action() }
    }
}

// MARK: - Apple Music music videos

/// The device account's music videos. Tapping one plays the 30-second preview in the
/// nano player; the full version is only in the Music app (no public API plays a
/// music video in-app), so before switching, a one-line nano-style hint says so.
struct Nano7AppleMusicVideoList: View {
    let playback: PlayerPlayback
    let appleMusic: AppleMusicVideoSource
    let openPlayer: () -> Void
    @State private var handoff: AppleMusicVideoSource.Item?

    var body: some View {
        Nano7VideoListPage(title: Nano7VideoStrings.appleMusic, playback: playback) {
            ForEach(appleMusic.items) { item in
                Nano7Row(icon: nil, title: item.title, subtitle: item.artist,
                         trailingImage: 1264, chevron: false) {
                    if item.previewURL != nil {
                        playback.playVideoPreview(item)
                        openPlayer()
                    } else {
                        handoff = item
                        Task { @MainActor in
                            try? await Task.sleep(for: .seconds(1.2))
                            if handoff?.id == item.id {
                                handoff = nil
                                appleMusic.play(item)
                            }
                        }
                    }
                }
            }
        }
        .overlay {
            if handoff != nil {
                Nano7VideoHintLine(text: Nano7VideoStrings.switchingToMusic)
                    .transition(.opacity)
            }
        }
    }
}

/// A one-line nano-style hint: bold Helvetica over a small dark rounded plate
/// (app-specific; the firmware has no Apple Music hand-off).
struct Nano7VideoHintLine: View {
    let text: String

    var body: some View {
        Text(text)
            .nano7Text(bold: true, size: 14, color: .white, shadow: Color(white: 0, opacity: 0.6))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 8, style: .circular))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .circular).strokeBorder(Color.white.opacity(0.45), lineWidth: 1))
    }
}

// MARK: - Landscape player

/// Positions in the player's landscape 432×240 canvas, measured from the guide figure
/// p.27 (the figure's 1350×751 screenshot × 0.32 = 432×240) and the bitmap sizes.
enum Nano7VideoLayout {
    static let width = 432.0
    static let height = 240.0
    /// The dark band across the top (Done, times, track position).
    static let topBandHeight = 50.0
    static let doneX = 5.0
    static let doneY = 8.0
    /// Centre line of the times and the track.
    static let timeCenterY = 22.0
    /// "4:12" ends at x 96, "-17:10" ends at x 426.
    static let elapsedX = 36.0
    static let remainingX = 366.0
    static let timeWidth = 60.0
    /// The track runs from x 122 to x 370 (bitmaps 1346–1351, knob 1353).
    static let slider = PlayerSliderGeometry(minX: 122, maxX: 370)
    /// Dragging surface: the track plus half a knob each side.
    static let sliderHitX = 99.5
    static let sliderHitWidth = 293.0
    /// The control box: x 97…335, y 181…233, 52 high.
    static let boxX = 97.0
    static let boxY = 181.0
    static let boxWidth = 238.0
    static let boxHeight = 52.0
    static let boxCorner = 11.0
    /// Buttons (45×45): row centre and the x centres with 3 or 4 controls.
    static let controlCenterY = 207.0
    static let controlSize = 45.0
    static let threeControls: [Double] = [136.67, 216, 295.33]
    static let fourControls: [Double] = [126.75, 186.25, 245.75, 305.25]
    /// The Apple Music full-version line sits just above the control box.
    static let hintTop = 148.0
}

/// NowPlaying_Video_Screen_Overlay: the picture turned to landscape inside the portrait
/// canvas, with Done (0x0dad0cb8), elapsed / remaining, the track position
/// (1346–1353, finger down slows the scrub) and ⏮ ⏯ ⏭ (1317–1320, plus 1321 when the
/// file has chapters). Tap the picture to show/hide; double-tap fills or fits.
struct Nano7VideoPlayerScreen: View {
    let playback: PlayerPlayback
    let appleMusic: AppleMusicVideoSource
    let canvasHeight: Double
    let onDone: () -> Void
    let onChapters: () -> Void

    @State private var controls = true
    @State private var fill = false
    @State private var scrub: Double?
    @State private var scrubber: PlayerScrubber?
    @State private var switching = false

    private typealias T = Nano7VideoLayout

    var body: some View {
        let video = playback.video
        ZStack {
            Color.black
            // Turned 90° clockwise: the device is held with its Home button on the right (inferred).
            landscape(video)
                .environment(\.nano7MetalTurned, true)
                .frame(width: canvasHeight, height: 240)
                .rotationEffect(.degrees(90))
        }
        .frame(width: 240, height: canvasHeight)
        #if DEBUG
        .onAppear {
            // `-nano7VideoControls NO`: start with the controls hidden; `-nano7VideoFill YES`: fill.
            let d = UserDefaults.standard
            if d.object(forKey: "nano7VideoControls") != nil { controls = d.bool(forKey: "nano7VideoControls") }
            if d.bool(forKey: "nano7VideoFill") { fill = true }
        }
        #endif
        .onChange(of: video.isFinished) { _, done in
            if done { showControls() }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(video.current?.title ?? "Video")
    }

    private func landscape(_ video: PlayerVideoPlayer) -> some View {
        ZStack(alignment: .topLeading) {
            Color.black
            PlayerVideoSurface(player: video.player, fill: fill)
                .frame(width: T.width, height: T.height)
                .allowsHitTesting(false)
            // Guide p.9/p.27: tap toggles the playback controls; double-tap toggles fill.
            Color.clear
                .frame(width: T.width, height: T.height)
                .contentShape(.rect)
                .gesture(
                    TapGesture(count: 2).onEnded { fill.toggle() }
                        .exclusively(before: TapGesture(count: 1).onEnded { toggleControls() })
                )
            if showsLoading(video) {
                Text(Nano7VideoStrings.s(0x0dad_0d09, "Loading..."))
                    .nano7Text(bold: true, size: 15, color: .white, shadow: Color.black.opacity(0.8))
                    .frame(width: T.width, height: T.height)
                    .allowsHitTesting(false)
            }
            if controls {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: scrub != nil || video.nowPlaying?.isPlaying != true)) { _ in
                    controlsOverlay(video)
                }
                    .transition(.opacity)
            }
            if let item = video.appleMusicItem, controls {
                Button { switchToMusic(item) } label: {
                    Nano7VideoHintLine(text: Nano7VideoStrings.fullVersionHint)
                }
                .buttonStyle(.plain)
                .frame(width: T.width, alignment: .center)
                .offset(y: T.hintTop)
                .accessibilityLabel(Nano7VideoStrings.fullVersionHint)
            }
            if switching {
                Nano7VideoHintLine(text: Nano7VideoStrings.switchingToMusic)
                    .frame(width: T.width, height: T.height)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: T.width, height: T.height, alignment: .topLeading)
    }

    /// "Loading..." (0x0dad0d09) until the item is ready; `-nano7VideoForceLoading YES`
    /// holds it on screen for a screenshot.
    private func showsLoading(_ video: PlayerVideoPlayer) -> Bool {
        if video.isLoading { return true }
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "nano7VideoForceLoading") { return true }
        #endif
        return false
    }

    private func showControls() {
        guard !controls else { return }
        withAnimation(.nano7(Nano7Transitions.nowPlayingControlsShow)) { controls = true }
    }

    private func toggleControls() {
        withAnimation(.nano7(controls ? Nano7Transitions.nowPlayingControlsHide : Nano7Transitions.nowPlayingControlsShow)) {
            controls.toggle()
        }
    }

    private func switchToMusic(_ item: AppleMusicVideoSource.Item) {
        guard !switching else { return }
        switching = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(900))
            appleMusic.play(item)
            switching = false
        }
    }

    // MARK: Overlay controls

    private func controlsOverlay(_ video: PlayerVideoPlayer) -> some View {
        let n = video.nowPlaying
        let t = scrub ?? video.elapsed
        let duration = n?.duration ?? 0
        let fraction = duration > 0 ? min(1, max(0, t / duration)) : 0
        return ZStack(alignment: .topLeading) {
            topBand
            doneButton
            elapsedText(t)
            remainingText(t, duration: duration)
            trackPosition(fraction: fraction, video: video)
            controlBox(video)
        }
        .frame(width: T.width, height: T.height, alignment: .topLeading)
    }

    /// The dark band of the guide figure above the picture.
    private var topBand: some View {
        LinearGradient(stops: [.init(color: .black.opacity(0.72), location: 0),
                               .init(color: .black.opacity(0.5), location: 0.6),
                               .init(color: .black.opacity(0), location: 1)],
                       startPoint: .top, endPoint: .bottom)
            .frame(width: T.width, height: T.topBandHeight)
            .allowsHitTesting(false)
    }

    /// Done (0x0dad0cb8): the same drawn bar button the radio's Done uses (no firmware bitmap matched).
    private var doneButton: some View {
        let label = Nano7VideoStrings.s(0x0dad_0cb8, "Done")
        return Button(action: onDone) {
            Text(label)
                .nano7Text(bold: true, size: 14, color: .white, shadow: Color(white: 0, opacity: 0.45))
                .lineLimit(1)
        }
        .buttonStyle(Nano7BarButtonStyle(done: true))
        .offset(x: T.doneX, y: T.doneY)
        .accessibilityLabel(label)
    }

    private func elapsedText(_ t: TimeInterval) -> some View {
        Text(VideoTime.elapsed(t))
            .nano7Text(bold: true, size: 13, color: .white, shadow: Color(white: 0, opacity: 0.55))
            .lineLimit(1)
            .fixedSize()
            .frame(width: T.timeWidth, height: 16, alignment: .trailing)
            .offset(x: T.elapsedX, y: T.timeCenterY - 8)
            .allowsHitTesting(false)
    }

    private func remainingText(_ t: TimeInterval, duration: TimeInterval) -> some View {
        Text(VideoTime.remaining(elapsed: t, duration: duration))
            .nano7Text(bold: true, size: 13, color: .white, shadow: Color(white: 0, opacity: 0.55))
            .lineLimit(1)
            .fixedSize()
            .frame(width: T.timeWidth, height: 16, alignment: .trailing)
            .offset(x: T.remainingX, y: T.timeCenterY - 8)
            .allowsHitTesting(false)
    }

    /// The track position control, bitmaps 1346–1351; knob 1352, 1353 (halo) while dragging.
    private func trackPosition(fraction: Double, video: PlayerVideoPlayer) -> some View {
        let n = video.nowPlaying
        return ZStack(alignment: .topLeading) {
            Nano7SliderTrack(fraction: fraction, knob: scrubber == nil ? 1352 : 1353, geometry: T.slider, containerWidth: T.width)
                .offset(y: T.timeCenterY - 22.5)
                .allowsHitTesting(false)
            Color.clear
                .frame(width: T.sliderHitWidth, height: 45)
                .contentShape(.rect)
                .offset(x: T.sliderHitX, y: T.timeCenterY - 22.5)
                .accessibilityElement()
                .accessibilityLabel(Nano7VideoStrings.s(0x0dad_0b16, "Track position"))
                .accessibilityValue(VideoTime.elapsed(scrub ?? video.elapsed))
                // Guide p.28: drag the playhead; slide the finger down to slow the rate.
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { v in
                            guard let n, n.duration > 0 else { return }
                            Nano7ControlDrag.isActive = true
                            if scrubber == nil {
                                scrubber = PlayerScrubber(value: video.elapsed, duration: n.duration,
                                                         trackWidth: T.slider.width - 14,
                                                         startX: v.startLocation.x + T.sliderHitX)
                            }
                            scrub = scrubber?.move(x: v.location.x + T.sliderHitX, below: v.location.y - 45)
                        }
                        .onEnded { _ in
                            Nano7ControlDrag.isActive = false
                            if let s = scrub { video.seek(to: s) }
                            scrub = nil
                            scrubber = nil
                        }
                )
        }
        .frame(width: T.width, height: T.height, alignment: .topLeading)
    }

    /// The rounded glass box and its controls (1317 ⏮, 1320 ❚❚ / 1319 ▶, 1318 ⏭, and
    /// 1321 chapter listing only when the file has chapters).
    private func controlBox(_ video: PlayerVideoPlayer) -> some View {
        let playing = video.nowPlaying?.isPlaying == true
        let hasChapters = !video.chapters.isEmpty
        var buttons: [(id: Int, label: String, action: () -> Void)] = [
            (1317, Nano7VideoStrings.s(0x0dad_0ce6, "Previous track"), { video.skipBackward() }),
            (playing ? 1320 : 1319,
             playing ? Nano7VideoStrings.s(0x0dad_0cec, "Pause") : Nano7VideoStrings.s(0x0dad_0ceb, "Play"),
             { playback.togglePlayPause() }),
            (1318, Nano7VideoStrings.s(0x0dad_0ce8, "Next track"), { video.skipForward() }),
        ]
        if hasChapters {
            buttons.append((1321, Nano7VideoStrings.s(0x0dad_0d02, "Chapter listing"), { onChapters() }))
        }
        let centers = buttons.count == 4 ? T.fourControls : T.threeControls
        let shape = RoundedRectangle(cornerRadius: T.boxCorner, style: .circular)
        return ZStack(alignment: .topLeading) {
            shape
                .fill(LinearGradient(colors: [Color(white: 0.55, opacity: 0.5), Color(white: 0.12, opacity: 0.62)],
                                     startPoint: .top, endPoint: .bottom))
                .overlay(
                    shape.fill(LinearGradient(colors: [Color.white.opacity(0.28), .clear], startPoint: .top, endPoint: .center))
                )
                .nano7Metal(.videoBox, width: T.boxWidth, height: T.boxHeight)
                .overlay(shape.strokeBorder(Color(white: 0.92, opacity: 0.8), lineWidth: 1.5))
                .frame(width: T.boxWidth, height: T.boxHeight)
                .offset(x: T.boxX, y: T.boxY)
                .allowsHitTesting(false)
            ForEach(Array(buttons.enumerated()), id: \.offset) { i, b in
                Button(action: b.action) { Nano7MetalIcon(index: b.id) }
                    .buttonStyle(Nano7IconPressStyle())
                    .accessibilityLabel(b.label)
                    .offset(x: centers[i] - T.controlSize / 2, y: T.controlCenterY - T.controlSize / 2)
            }
        }
        .frame(width: T.width, height: T.height, alignment: .topLeading)
    }
}

// MARK: - Chapter list

/// NowPlaying_Video_Screen_ChapterList: the current file's chapters (0x0dad0d02 title;
/// each row a chapter and its start time). Only reachable when the file has chapters
/// (the 1321 button). Picking one seeks there and returns to the picture.
struct Nano7VideoChapterList: View {
    let playback: PlayerPlayback
    let onPick: () -> Void

    var body: some View {
        let video = playback.video
        Nano7VideoListPage(title: Nano7VideoStrings.s(0x0dad_0d02, "Chapter listing"), playback: playback) {
            ForEach(Array(video.chapters.enumerated()), id: \.offset) { _, chapter in
                Nano7Row(icon: nil, title: chapter.title, subtitle: VideoTime.elapsed(chapter.start), chevron: false) {
                    video.seek(to: chapter.start)
                    onPick()
                }
            }
        }
    }
}
