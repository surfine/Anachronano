import NanoOnWatchCore
import SwiftUI
import UIKit

// Podcast screens (docs/NANO7-PHONE-SKIN.md「影片、Podcast、照片：基礎層」→
//「UI 工單要做的畫面」› Podcast):
// - MediaList_MediaBrowser_Podcasts_Screen: 58-high rows with the show's square cover
//   (57×57, left), bold 20 title, blue unplayed dot n7_1258 + small video glyph +
//   grey 17 episode count, chevron n7_0003 (manual p.20 figure, measured).
// - NoContent_Screen_NoPodcasts: n7_1189 + 0x0dad0ccc; tapping opens the iPhone sheet.
// - MediaLists_PodcastEpisodes_Screen_Plain: oldest first, blue dot on unplayed.
// - Touch_NowPlaying_Screen_Overlay_Podcasts: the Music layout (shared header, artwork,
//   progress bar, bottom panel) with the podcast second row: repeat, 30-second rewind
//   (n7_1301), speed (n7_1298–1300) and the episode list (n7_1297); no shuffle or Genius.
//   The overlay's centre line is 0x0dad0cd7 "Episode %d of %d".

struct Nano7PodcastsApp: View {
    let router: Nano7Router
    let playback: PlayerPlayback
    let model: PlayerPodcastModel
    let canvasHeight: Double

    var body: some View {
        Nano7Stack(router: router, stack: router.podcastStack, canvasHeight: canvasHeight) {
            Nano7PodcastListScreen(playback: playback, model: model,
                                   open: { router.push(Nano7PodcastRoute.episodes($0)) },
                                   addPodcast: { router.sheet = .podcastSearch })
        } screen: { route in
            switch route {
            case let .episodes(id):
                Nano7PodcastEpisodesScreen(playback: playback, model: model, subscriptionID: id) {
                    router.push(Nano7PodcastRoute.episodePlayer)
                }
            case .episodePlayer:
                Nano7PodcastNowPlayingScreen(playback: playback, canvasHeight: canvasHeight)
            }
        }
        .frame(width: 240, height: canvasHeight, alignment: .topLeading)
        .background(Color.white)
    }
}

// MARK: - Podcasts list

struct Nano7PodcastListScreen: View {
    let playback: PlayerPlayback
    let model: PlayerPodcastModel
    let open: (String) -> Void
    let addPodcast: () -> Void
    @State private var scroll = ScrollPosition(edge: .top)

    var body: some View {
        let a = Nano7Assets.shared
        VStack(spacing: 0) {
            Nano7TitleBar(title: a.string(0x0dad_0ac5, "Podcasts"), playback: playback)
                .onTapGesture { withAnimation { scroll.scrollTo(edge: .top) } }
            if model.library.sorted.isEmpty {
                Nano7NoMusic(height: nil, icon: 1189, title: a.string(0x0dad_0ccc, "No Podcasts"))
                    .contentShape(.rect)
                    .onTapGesture { addPodcast() }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(a.string(0x0dad_0ccc, "No Podcasts"))
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { addPodcast() }
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(model.library.sorted) { s in
                            Nano7PodcastShowRow(subscription: s) { open(s.id) }
                        }
                    }
                }
                .scrollPosition($scroll)
            }
        }
        .background(Color.white)
        .task { await model.refreshAll(manual: false) }
    }
}

/// "17 Episodes" / "1 Episode" (0x0dad0c8d / 0x0dad0c8e).
@MainActor
func nano7EpisodeCount(_ n: Int) -> String {
    let a = Nano7Assets.shared
    if n == 1 { return a.string(0x0dad_0c8e, "1 Episode") }
    return String(format: a.string(0x0dad_0c8d, "%d Episodes"), n)
}

struct Nano7PodcastShowRow: View {
    let subscription: PodcastSubscription
    let action: () -> Void
    @Environment(Nano7Router.self) private var router
    @State private var marquee = 0
    @State private var swiping = false

    var body: some View {
        let a = Nano7Assets.shared
        let count = nano7EpisodeCount(subscription.episodes.count)
        let dot = a.string(0x0dad_0cc0, "Contains unplayed items")
        Button {
            if swiping { swiping = false; return }
            router.tapRow(action)
        } label: {
            EmptyView()
        }
        .buttonStyle(Nano7PodcastShowRowStyle(subscription: subscription, marquee: marquee, suppressed: swiping))
        .accessibilityLabel(subscription.title)
        .accessibilityValue(subscription.hasUnplayed ? "\(count), \(dot)" : count)
        .accessibilityAddTraits(.isButton)
        .gesture(Nano7LightSwipe {
            swiping = true
        } ended: {
            marquee += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { swiping = false }
        })
    }
}

private struct Nano7PodcastShowRowStyle: ButtonStyle {
    let subscription: PodcastSubscription
    let marquee: Int
    let suppressed: Bool
    @Environment(\.nano7SwipeActive) private var swiping

    private func isPressed(_ configuration: Configuration) -> Bool {
        #if DEBUG
        if UserDefaults.standard.string(forKey: "nano7PressedRow") == subscription.title { return true }
        #endif
        return configuration.isPressed
    }

    /// A show with video episodes gets the small screen glyph (manual p.20 figure;
    /// no firmware bitmap found, drawn here).
    private var isVideoShow: Bool { subscription.episodes.contains(where: \.isVideo) }

    func makeBody(configuration: Configuration) -> some View {
        let on = Nano7TapGate.showsSelection(isPressed: isPressed(configuration) && !suppressed, swiping: swiping)
        let ink: Color = on ? .white : .black
        let grey: Color = on ? .white : Color(white: 0.5)
        return ZStack(alignment: .topLeading) {
            if on {
                Nano7SelectionFill().frame(height: 59).offset(y: -1)
            } else {
                Color.white
            }
            cover
                .frame(width: 57, height: 57)
                .clipped()
                .offset(x: 0, y: 0)
            Nano7MarqueeText(text: subscription.title, bold: true, size: 20, color: ink, width: 142, trigger: marquee, clips: true)
                .offset(x: 67, y: 9 + Nano7TextMetrics.capTopToBoxTop(size: 20))
            if subscription.hasUnplayed {
                N7Image(index: 1258).offset(x: 66, y: 35)
            }
            if isVideoShow {
                Nano7VideoPodcastGlyph(color: grey)
                    .frame(width: 13, height: 11)
                    .offset(x: 82, y: 35)
            }
            Text(nano7EpisodeCount(subscription.episodes.count))
                .nano7Text(bold: false, size: 17, color: grey)
                .lineLimit(1)
                .fixedSize()
                .offset(x: isVideoShow ? 102 : 85, y: 33.5 + Nano7TextMetrics.capTopToBoxTop(size: 17))
            N7Image(index: on ? 4 : 3).offset(x: 221, y: 22)
            if !on {
                Rectangle().fill(Color(white: PlayerListMetrics.separatorGray))
                    .frame(width: 240, height: 1).offset(y: 57)
            }
        }
        .frame(width: 240, height: 58, alignment: .topLeading)
        .contentShape(.rect)
    }

    @ViewBuilder
    private var cover: some View {
        if let url = subscription.artworkURL {
            AsyncImage(url: url) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                N7Image(index: 1265, width: 57, height: 57)
            }
        } else {
            N7Image(index: 1265, width: 57, height: 57)
        }
    }
}

/// The video-podcast mark on a show row: a 13×11 little monitor (manual p.20 figure).
/// No firmware bitmap matched it (docs: 影片小圖示沒找到), so it is drawn.
struct Nano7VideoPodcastGlyph: View {
    let color: Color

    var body: some View {
        Canvas { ctx, size in
            let w = size.width, h = size.height
            let line: CGFloat = 1.5
            let screen = Path(roundedRect: CGRect(x: line / 2, y: line / 2, width: w - line, height: 7.5),
                              cornerRadius: 1.2)
            ctx.stroke(screen, with: .color(color), lineWidth: line)
            ctx.fill(Path(CGRect(x: w / 2 - 1.5, y: 8, width: 3, height: 1.6)), with: .color(color))
            ctx.fill(Path(roundedRect: CGRect(x: w / 2 - 3.5, y: h - 1.5, width: 7, height: 1.5),
                          cornerRadius: 0.5), with: .color(color))
        }
    }
}

// MARK: - Episodes list (MediaLists_PodcastEpisodes_Screen_Plain)

struct Nano7PodcastEpisodesScreen: View {
    let playback: PlayerPlayback
    let model: PlayerPodcastModel
    let subscriptionID: String
    let openPlayer: () -> Void
    @State private var scroll = ScrollPosition(edge: .top)

    var body: some View {
        let s = model.library.subscription(subscriptionID)
        VStack(spacing: 0) {
            Nano7TitleBar(title: s?.title ?? "", playback: playback)
                .onTapGesture { withAnimation { scroll.scrollTo(edge: .top) } }
            if let s, !s.episodes.isEmpty {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        // Guide p.20: release order, oldest first (Core keeps them sorted).
                        ForEach(s.episodes) { e in
                            Nano7PodcastEpisodeRow(episode: e, unplayed: s.state(of: e.id).isUnplayed) {
                                playback.playPodcast(e, in: subscriptionID)
                                openPlayer()
                            }
                        }
                    }
                }
                .scrollPosition($scroll)
            } else {
                Color.white
            }
        }
        .background(Color.white)
    }
}

struct Nano7PodcastEpisodeRow: View {
    let episode: PodcastEpisode
    let unplayed: Bool
    let action: () -> Void
    @Environment(Nano7Router.self) private var router
    @State private var marquee = 0
    @State private var swiping = false

    var body: some View {
        let a = Nano7Assets.shared
        Button {
            if swiping { swiping = false; return }
            router.tapRow(action)
        } label: {
            EmptyView()
        }
        .buttonStyle(Nano7PodcastEpisodeRowStyle(episode: episode, unplayed: unplayed, marquee: marquee,
                                                  suppressed: swiping))
        .accessibilityLabel(episode.title)
        .accessibilityValue(unplayed ? a.string(0x0dad_0cc1, "Unplayed item") : "")
        .accessibilityAddTraits(.isButton)
        .gesture(Nano7LightSwipe {
            swiping = true
        } ended: {
            marquee += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { swiping = false }
        })
    }
}

private struct Nano7PodcastEpisodeRowStyle: ButtonStyle {
    let episode: PodcastEpisode
    let unplayed: Bool
    let marquee: Int
    let suppressed: Bool
    @Environment(\.nano7SwipeActive) private var swiping

    private func isPressed(_ configuration: Configuration) -> Bool {
        #if DEBUG
        if UserDefaults.standard.string(forKey: "nano7PressedRow") == episode.title { return true }
        #endif
        return configuration.isPressed
    }

    func makeBody(configuration: Configuration) -> some View {
        let on = Nano7TapGate.showsSelection(isPressed: isPressed(configuration) && !suppressed, swiping: swiping)
        let ink: Color = on ? .white : .black
        return ZStack(alignment: .topLeading) {
            if on {
                Nano7SelectionFill().frame(height: 59).offset(y: -1)
            } else {
                Color.white
            }
            if unplayed {
                N7Image(index: 1258).offset(x: 10, y: 24)
            }
            Nano7MarqueeText(text: episode.title, bold: true, size: 19, color: ink, width: 204, trigger: marquee, clips: true)
                .frame(width: 204, height: 57, alignment: .leading)
                .offset(x: 26, y: 0)
            if !on {
                Rectangle().fill(Color(white: PlayerListMetrics.separatorGray))
                    .frame(width: 240, height: 1).offset(y: 57)
            }
        }
        .frame(width: 240, height: 58, alignment: .topLeading)
        .contentShape(.rect)
    }
}

// MARK: - Podcast Now Playing (Touch_NowPlaying_Screen_Overlay_Podcasts)

struct Nano7PodcastNowPlayingScreen: View {
    let playback: PlayerPlayback
    let canvasHeight: Double
    @State private var showsControls = true
    @State private var backProgress = 0.0
    @State private var scrub: Double?
    @State private var scrubber: PlayerScrubber?
    @State private var marquee = 0

    private typealias L = PlayerNowPlayingLayout
    private var podcast: PlayerPodcastPlayer { playback.podcast }

    var body: some View {
        let n = podcast.nowPlaying
        let back = backProgress > 0.5
        ZStack(alignment: .topLeading) {
            Color.black
            Nano7SlideCard(progress: backProgress) {
                artwork(n)
                    .frame(width: L.artworkSize, height: L.artworkSize)
                    .clipped()
            } back: {
                if isBook, podcast.chapters.count > 1 {
                    Nano7ChapterListBack(podcast: podcast, height: canvasHeight - L.artworkTop,
                                         listHeight: canvasHeight - L.bottomPanelHeight - L.artworkTop)
                } else {
                    Nano7PodcastTrackListBack(playback: playback,
                                          height: canvasHeight - L.artworkTop,
                                          listHeight: canvasHeight - L.bottomPanelHeight - L.artworkTop)
                }
            }
            .offset(y: L.artworkTop)
            N7Image(index: L.headerImage).nano7Metal(.header, height: 104).allowsHitTesting(false)
            Color.clear
                .frame(width: 240, height: back ? L.textBandHeight : max(0, canvasHeight - L.bottomPanelHeight - L.textBandTop))
                .contentShape(.rect)
                .offset(y: L.textBandTop)
                .onTapGesture {
                    if back { flip() } else {
                        withAnimation(.nano7(showsControls ? Nano7Transitions.nowPlayingControlsHide
                                                          : Nano7Transitions.nowPlayingControlsShow)) {
                            showsControls.toggle()
                        }
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(Nano7Assets.shared.string(0x0dad_0b4f, "now playing")))
                .accessibilityHint(Text(Nano7Assets.shared.string(showsControls ? 0x0dad_0cef : 0x0dad_0cee,
                                                                  "Double-tap for playback controls")))
                .accessibilityAddTraits(.isButton)
                .accessibilityAction {
                    if back { flip() } else {
                        withAnimation(.nano7(showsControls ? Nano7Transitions.nowPlayingControlsHide
                                                          : Nano7Transitions.nowPlayingControlsShow)) {
                            showsControls.toggle()
                        }
                    }
                }
                .simultaneousGesture(
                    DragGesture(minimumDistance: PlayerMarquee.minSwipe)
                        .onEnded { v in
                            guard v.startLocation.y < L.textBandHeight,
                                  PlayerMarquee.isLightSwipe(dx: v.translation.width, dy: v.translation.height) else { return }
                            marquee += 1
                        }
                )
            songText(n)
            if showsControls, !back, let n {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: scrub != nil || !n.isPlaying)) { _ in
                    overlay(n)
                }
                    .offset(y: L.artworkTop)
                    .transition(.opacity)
            }
            N7Image(index: L.bottomPanelImage).nano7Metal(.controls, height: L.bottomPanelHeight)
                .offset(y: canvasHeight - L.bottomPanelHeight)
                .allowsHitTesting(false)
            transport(n)
            Nano7VolumeSlider()
                .frame(width: 240, height: 45)
                .offset(y: canvasHeight - L.volumeCenterFromBottom - 22.5)
            Nano7DarkStatusBar(playback: playback)
        }
        .frame(width: 240, height: canvasHeight, alignment: .topLeading)
    }

    private func flip() {
        let toBack = backProgress < 0.5
        withAnimation(.nano7(Nano7Transitions.trackListSlide.timing)) { backProgress = toBack ? 1 : 0 }
    }

    /// Show (grey), episode (white), show (grey): the Music Now Playing header with the
    /// podcast's own three lines (artist = show, album = show). Bold 16: guide p.20 figure
    /// "Good Job, Brain!" 127 px of ink, "21: Plants Are Messed Up" 194 (Helvetica Bold
    /// 16: 130, 195).
    private func songText(_ n: NowPlayingInfo?) -> some View {
        VStack(spacing: 0) {
            Nano7MarqueeText(text: n?.artist ?? "", bold: true, size: 16, color: Color(white: 0.75), width: 228,
                             alignment: .center, trigger: marquee)
                .frame(height: 17)
            Nano7MarqueeText(text: n?.title ?? "", bold: true, size: 16, color: .white, width: 228,
                             alignment: .center, trigger: marquee)
                .frame(height: 17)
            Nano7MarqueeText(text: n?.album ?? "", bold: true, size: 16, color: Color(white: 0.75), width: 228,
                             alignment: .center, trigger: marquee)
                .frame(height: 17)
        }
        .lineLimit(1)
        .frame(width: 240, height: L.textBandHeight)
        .offset(y: L.textBandTop)
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func artwork(_ n: NowPlayingInfo?) -> some View {
        if let url = n?.artworkURL {
            AsyncImage(url: url) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                placeholder
            }
            .id(url)
        } else {
            placeholder
        }
    }

    private var isBook: Bool { playback.playsBook }

    /// The firmware's no-artwork picture for podcasts (n7_1265, 240×240) and books (n7_1263).
    private var placeholder: some View {
        N7Image(index: isBook ? 1263 : 1265, width: 240, height: 240)
    }

    private func overlay(_ n: NowPlayingInfo) -> some View {
        let t = scrub ?? podcast.elapsed
        let fraction = n.duration > 0 ? t / n.duration : 0
        let top = L.artworkTop
        let a = Nano7Assets.shared
        return ZStack(alignment: .topLeading) {
            N7Image(index: L.overlayImage, width: 240, height: L.overlayHeight).nano7Metal(.overlay, height: L.overlayHeight)
            if let k = isBook ? podcast.chapterNumber : podcast.episodeNumber {
                Text(String(format: isBook ? a.string(0x0dad_0cd8, "Chapter %d of %d") : a.string(0x0dad_0cd7, "Episode %d of %d"),
                            k.index, k.count))
                    .nano7Text(bold: true, size: 14, color: Color(white: 0.8))
                    .fixedSize()
                    .frame(width: 240, height: 16)
                    .offset(y: L.trackCountCenterY - top - 8)
            }
            // p.20 figure: "00:10" 37 px, "-53:05" 42 px of ink (Bold 14: 36, 41), the
            // remaining time ending at x 226.
            Text(PlayerTrackTime.elapsed(t))
                .nano7Text(bold: true, size: 14, color: .white)
                .fixedSize()
                .frame(height: 16)
                .offset(x: 10, y: L.timeCenterY - top - 8)
            Text(PlayerTrackTime.remaining(elapsed: t, duration: n.duration))
                .nano7Text(bold: true, size: 14, color: .white)
                .fixedSize()
                .frame(width: 216, height: 16, alignment: .trailing)
                .offset(x: 10, y: L.timeCenterY - top - 8)
            scrubber(n, fraction: fraction)
                .offset(y: L.scrubberCenterY - top - 22.5)
            secondRow
                .offset(y: L.secondRowCenterY - top - 22)
        }
        .frame(width: 240, height: L.overlayHeight, alignment: .topLeading)
    }

    private func scrubber(_ n: NowPlayingInfo, fraction: Double) -> some View {
        Nano7SliderTrack(fraction: fraction, knob: scrubber == nil ? 1352 : 1353)
            .accessibilityElement()
            .accessibilityLabel(Nano7Assets.shared.string(0x0dad_0b16, "Track position"))
            .accessibilityValue(PlayerTrackTime.elapsed(scrub ?? podcast.elapsed))
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        guard n.duration > 0 else { return }
                        Nano7ControlDrag.isActive = true
                        if scrubber == nil {
                            scrubber = PlayerScrubber(value: podcast.elapsed, duration: n.duration,
                                                     trackWidth: PlayerSliderGeometry().width - 14,
                                                     startX: v.startLocation.x)
                        }
                        scrub = scrubber?.move(x: v.location.x, below: v.location.y - 45)
                    }
                    .onEnded { _ in
                        Nano7ControlDrag.isActive = false
                        if let s = scrub { podcast.seek(to: s) }
                        scrub = nil
                        scrubber = nil
                    }
            )
    }

    /// Repeat, 30-second rewind, speed (1X / 2X / ½X), episode list.
    private var secondRow: some View {
        let a = Nano7Assets.shared
        let x = L.secondRowX
        let rep = playback.repeatMode
        let speed = podcast.speed
        return ZStack(alignment: .topLeading) {
            Button { playback.cycleRepeat() } label: { Nano7MetalIcon(index: rep.imageIndex) }
                .accessibilityLabel(a.string(rep.accessibilityKey, rep.accessibilityEnglish))
                .offset(x: x[0])
            Button { podcast.rewind30() } label: { Nano7MetalIcon(index: 1301) }
                .accessibilityLabel(a.string(0x0dad_0cf4, "30-second rewind"))
                .offset(x: x[1])
            Button { podcast.cycleSpeed() } label: { Nano7PodcastSpeedButton(speed: speed) }
                .accessibilityLabel(speed.accessibilityLabel)
                .accessibilityHint(a.string(0x0dad_0cf8, "Double-tap to toggle playback speed"))
                .offset(x: x[2])
            Button { flip() } label: { Nano7MetalIcon(index: 1297) }
                .accessibilityLabel(a.string(0x0dad_0cf0, "Track Listing"))
                .offset(x: x[3])
        }
        .buttonStyle(.plain)
        .frame(width: 240, height: 44, alignment: .topLeading)
    }

    private func transport(_ n: NowPlayingInfo?) -> some View {
        let a = Nano7Assets.shared
        let y = canvasHeight - L.transportCenterFromBottom
        let cx = L.transportCenterX
        let playing = n?.isPlaying == true
        return ZStack(alignment: .topLeading) {
            Button { playback.previous() } label: { Nano7MetalIcon(index: 1317).frame(width: 79, height: 70) }
                .accessibilityLabel(a.string(0x0dad_0ce6, "Previous track"))
                .buttonStyle(Nano7IconPressStyle())
                .offset(x: cx[0] - 39.5, y: y - 35)
            Button { playback.togglePlayPause() } label: {
                Nano7MetalIcon(index: playing ? 1320 : 1319).frame(width: 81, height: 70)
            }
            .accessibilityLabel(playing ? a.string(0x0dad_0cec, "Pause") : a.string(0x0dad_0ceb, "Play"))
            .buttonStyle(Nano7IconPressStyle())
            .offset(x: cx[1] - 40.5, y: y - 35)
            Button { playback.skipForward() } label: { Nano7MetalIcon(index: 1318).frame(width: 78, height: 70) }
                .accessibilityLabel(a.string(0x0dad_0ce8, "Next track"))
                .buttonStyle(Nano7IconPressStyle())
                .offset(x: cx[2] - 39, y: y - 35)
        }
        .frame(width: 240, height: canvasHeight, alignment: .topLeading)
    }
}

private extension PodcastSpeed {
    @MainActor var accessibilityLabel: String {
        let a = Nano7Assets.shared
        switch self {
        case .normal: return a.string(0x0dad_0cf5, "Playback speed, Normal")
        case .double: return a.string(0x0dad_0cf6, "Playback speed, Double")
        case .half: return a.string(0x0dad_0cf7, "Playback speed, Half")
        // User-requested speeds: no SilverDB string; written like 0x0dad0cf5–0cf7.
        case .oneAndQuarter, .oneAndHalf:
            return a.language == "zh_TW" ? "播放速度，\(label.dropLast()) 倍速" : "Playback speed, \(label.dropLast())×"
        }
    }
}

/// The speed button. Firmware speeds are their bitmaps (`n7_1298` 1X, `1299` 2X, `1300`
/// ½X). USER-REQUESTED, NOT FIRMWARE: 1.25X and 1.5X have no bitmap, so they are drawn
/// in the 2X button's style: its blue tile with the "2X" lettering removed (columns 0–12
/// and 29–41 of `n7_1299` kept, column 12 stretched between them) and the label in the
/// firmware's bold Helvetica, in the lettering's grey (48, 48, 48), sized to fit.
struct Nano7PodcastSpeedButton: View {
    let speed: PodcastSpeed

    var body: some View {
        if let icon = speed.iconIndex {
            Nano7MetalIcon(index: icon)
        } else {
            ZStack {
                if let plate = Self.plate { Image(uiImage: plate) }
                // "2X" is rows 15–24 (cap height 10, bold 14); the longer labels are set
                // smaller to fit the tile's 26-pixel face.
                Text(speed.label)
                    .nano7Text(bold: true, size: speed == .oneAndQuarter ? 10 : 12, color: Color(white: 48 / 255))
                    .fixedSize()
                    .offset(y: -2)
            }
            .frame(width: 42, height: 44)
        }
    }

    @MainActor private static let plate: UIImage? = {
        guard let src = Nano7Assets.shared.image(1299), let cg = src.cgImage else { return nil }
        let k = src.scale
        func slice(_ x: Double, _ w: Double) -> UIImage? {
            cg.cropping(to: CGRect(x: x * k, y: 0, width: w * k, height: 44 * k))
                .map { UIImage(cgImage: $0, scale: k, orientation: .up) }
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = k
        return UIGraphicsImageRenderer(size: CGSize(width: 42, height: 44), format: format).image { _ in
            slice(0, 13)?.draw(in: CGRect(x: 0, y: 0, width: 13, height: 44))
            slice(12, 1)?.draw(in: CGRect(x: 13, y: 0, width: 16, height: 44))
            slice(29, 13)?.draw(in: CGRect(x: 29, y: 0, width: 13, height: 44))
        }
    }()
}

/// The episode list behind Now Playing (the list button n7_1297), the podcast form
/// of Touch_NowPlaying_Screen_AlbumList: dark background n7_1378, rows separated by
/// n7_1379, the playing episode marked with the firmware play/pause icon.
struct Nano7PodcastTrackListBack: View {
    let playback: PlayerPlayback
    let height: Double
    let listHeight: Double
    static let rowHeight = 37.0

    var body: some View {
        let p = playback.podcast
        let sub = p.subscriptionID.flatMap { p.model.library.subscription($0) }
        let episodes = sub?.episodes ?? []
        let current = p.episode?.id
        let playing = p.nowPlaying?.isPlaying == true
        ZStack(alignment: .topLeading) {
            N7Image(index: 1378, width: 240, height: max(345, height))
            ScrollView {
                VStack(spacing: 0) {
                    Color.clear.frame(height: 17)  // under the header's shadow
                    ForEach(Array(episodes.enumerated()), id: \.offset) { i, e in
                        Button {
                            if let id = sub?.id { playback.playPodcast(e, in: id) }
                        } label: {
                            row(e, number: i + 1, current: e.id == current, playing: playing)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(width: 240, height: max(0, listHeight))
        }
        .frame(width: 240, height: max(0, height), alignment: .topLeading)
        .clipped()
    }

    private func row(_ e: PodcastEpisode, number: Int, current: Bool, playing: Bool) -> some View {
        ZStack(alignment: .topLeading) {
            HStack(spacing: 6) {
                Group {
                    if current {
                        N7Image(index: playing ? 1232 : 1231, width: 14, height: 18)
                    } else {
                        Text("\(number)").nano7Text(bold: true, size: 13, color: Color(white: 0.6))
                    }
                }
                .frame(width: 24, alignment: .trailing)
                Text(e.title).nano7Text(bold: true, size: 14, color: .white).lineLimit(1)
                Spacer(minLength: 4)
                if let d = e.duration {
                    Text(PlayerTrackTime.elapsed(d))
                        .nano7Text(bold: true, size: 13, color: Color(white: 0.6))
                }
            }
            .padding(.trailing, 10)
            .frame(width: 240, height: Self.rowHeight)
            N7Image(index: 1379, width: 240, height: 2).offset(y: Self.rowHeight - 2)
        }
        .frame(width: 240, height: Self.rowHeight)
        .contentShape(.rect)
    }
}
