#if canImport(UIKit)
import AVKit
import MediaPlayer
import UIKit
#endif
#if os(macOS)
import AppKit
#endif
import MusicKit
import NanoOnWatchCore
import NaturalLanguage
import SwiftUI

/// Full-screen Now Playing: cover light, cover at 12 pt corners, title/artist/
/// album from the bottom left, the transport as one glass capsule in the bottom
/// right, output device in the top right. When the player pauses the light
/// freezes in place and turns to frost.
///
/// Three pages under one pivot (12-20, H1–H3): cover, lyrics, up next. Swipe
/// sideways anywhere to change page, except on the cover, where a swipe
/// changes the song; swipe right on the first page goes back. Tap the cover
/// for lyrics.
enum ClioNowPlayingPage: Hashable { case cover, lyrics, upNext }

struct ClioNowPlayingView: View {
    @Bindable var runtime: ClioRuntime
    /// Set when this is only the flat half of a Duo on a table, under Home's
    /// pages (`ClioTableDeck`): its cover and title open Now Playing.
    var deck: Namespace.ID? = nil
    /// The right page a Mac or TV screenshot scene opens on (nil on iPhone:
    /// the cover, with lyrics beside it where two pages fit).
    var startsOn: ClioNowPlayingPage? = nil
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var scenePhase

    @State private var coverPalette: ClioLightPalette?
    @State private var coverSourceID = "dawn"
    @State private var pageKind = ClioNowPlayingPage.cover
    @State private var openLyricsWhenReady = false
    @Namespace private var mixNamespace
    @State private var showMix = false
    @State private var showBooklet = false
    /// The playing song's album, for the booklet (empty until found).
    @State private var bookletAlbumSongs: [MusicEntry] = []
    @State private var hingeAngle: Angle? = nil
    private var readsHinge: Bool { scenePhase == .active && runtime.showNowPlaying }
    @State private var seekPreview: Double?
    /// The name of the moment just kept, shown in place of "save this moment" for a while.
    @State private var savedMoment: String?
    /// The stars stand in the title's place; how often one was given.
    @State private var rates = false
    @State private var ratedAt = 0
    @State private var savedMomentCount = 0
    #if SELF_EDITION && os(iOS)
    /// The star is held: a swipe up keeps the moment.
    @State private var saveArmed = false
    @State private var saveLift: CGFloat = 0
    @State private var starDown: Date?
    #endif
    /// Where the thumb was when the finger landed; the drag moves it from
    /// there, so touching the bar never makes it jump.
    @State private var scrubFrom: Double?
    /// The position just asked for, shown until playback gets there.
    @State private var seekTarget: Double?
    @State private var progressWidth: CGFloat = 1
    @GestureState private var scrubbing = false
    @State private var volumeWatch = ClioVolumeWatch()
    /// "x": the art's horizontal offset while a swipe changes the song.
    @State private var swipe = ClioMotionState()
    @State private var swipeAxis: ClioGesture.Axis?
    @State private var swipeOrigin: Double = 0
    @State private var draggingArtwork = false
    /// A song in up next is held by its handle.
    @State private var movingSong = false
    /// Where the stars and the progress line are, in the window. A drag that
    /// starts there is theirs and never turns the page.
    @State private var slideAreas: [CGRect] = []
    @State private var pivot = ClioPivotDrag()
    /// The song leaving with its cover, until the next cover comes in.
    @State private var leaving: ClioLeavingCover?
    @State private var handover: Task<Void, Never>?
    /// The page titles' lower edge on screen: a drag that starts below it on
    /// up next and goes left is a row's swipe to remove, not a page change.
    @State private var headerBottom: CGFloat = 0
    @State private var pageGestureAxis: ClioGesture.Axis?
    @State private var screenWidth: CGFloat = 400
    /// A Duo stands on a table: the words are behind the controls.
    @State private var onTable = false
    /// The right page where two stand side by side: lyrics (a transcript for
    /// podcasts) or what plays next. The left page never changes with it.
    @State private var rightPage = ClioNowPlayingPage.lyrics
    /// Two pages are side by side: a sideways swipe changes the right one.
    @State private var twoUp = false
    #if os(tvOS)
    /// The remote's focus inside Now Playing; the play key takes it on open.
    @FocusState private var tvFocus: String?
    /// Whether the control with this id holds the remote's focus.
    private func tvFocused(_ id: String?) -> Bool { id != nil && tvFocus == id }
    #else
    /// Nothing holds the remote's focus on the phone or the Mac.
    private func tvFocused(_ id: String?) -> Bool { false }
    #endif

    /// The colour of a control on the Apple TV: the system's focus plate is
    /// light, so the glyph on it is ink.
    private func tvInk(_ id: String?, _ normal: Color) -> Color {
        tvFocused(id) ? ClioColor.focusInk : normal
    }

    /// The room the Mac's transparent title bar and toolbar, or the Apple TV's
    /// overscan, take at the top. The shell's pages clear it with
    /// `ClioMTLayout.top`; the shared cover leaves the same room.
    private var topClearance: CGFloat {
        #if os(macOS)
        52
        #elseif os(tvOS)
        60
        #else
        0
        #endif
    }

    private var playback: PlayerPlayback { runtime.playback }
    private var info: NowPlayingInfo? { playback.nowPlaying }

    var body: some View {
        if deck == nil { whole } else if let info { flatHalf(info) }
    }

    private var whole: some View {
        let palette = coverPalette ?? ClioLightName.dawn.palette
        return ZStack {
            ZStack {
                ClioNowPlayingBackdrop(info: info,
                                       localArtwork: debugArtwork ?? playback.localArtwork,
                                       artwork: runtime.systemArtwork,
                                       palette: palette,
                                       sourceID: coverSourceID,
                                       paused: info != nil && !(info?.isPlaying ?? true),
                                       lineStarts: syncedLyrics?.lines.filter { !$0.text.isEmpty }.compactMap(\.time) ?? [],
                                       elapsed: { playback.elapsedForDisplay(at: $0) })
                if let info {
                    content(info)
                        .padding(.top, topClearance)
                } else {
                    ClioNothingPlaying(waiting: playback.isStarting, reason: playback.lastError)
                }
            }
            .clioGrabber(onClose: dismiss)
            .sensoryFeedback(.success, trigger: savedMomentCount)
            .sensoryFeedback(.success, trigger: runtime.radio.state.taggedSongs.count, condition: { $1 > $0 })
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
            #endif
            // Nothing sits at the top but the grabber (F8, 2026-12-21): every
            // action is a word in the row above the transport.
            .accessibilityHidden(showMix)
            // The backdrop takes no touches, so empty space (beside the page
            // titles, above the art) needs a shape for the pivot and
            // pull-down drags to start there.
            .contentShape(.rect)
            .onAppear {
                if startsOn == .upNext { rightPage = .upNext; pageKind = .upNext }
            }
            .onPreferenceChange(ClioSlideAreas.self) { slideAreas = $0 }
            #if os(iOS)
            .gesture(ClioHorizontalPan(ownsSideways: true, onChanged: pageDragChanged, onEnded: pageDragEnded))
            .gesture(ClioPullCatch(isBusy: { scrubbing || draggingArtwork || movingSong }, close: dismiss))
            #endif
        }
        .clioMixCover(isPresented: $showMix) {
            if let info {
                ClioMixview(runtime: runtime, artistName: info.artist, palette: palette,
                            sourceID: coverSourceID, isPresented: $showMix)
                    #if os(iOS) || os(tvOS)
                    .navigationTransition(.zoom(sourceID: "artist", in: mixNamespace))
                    #endif
            }
        }
        .task(id: taskKey) {
            await loadCoverLight()
        }
        #if os(iOS) && !PUBLIC_EDITION
        .task(id: passKey) {
            // Look up the song's catalog ID once it is on screen, so passing
            // it starts with nothing left to ask Apple Music (F4).
            guard info != nil else { return }
            try? await Task.sleep(for: .seconds(1))
            await ClioPassMaker.prefetchNowPlaying(runtime: runtime)
        }
        #endif
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { screenWidth = $0 }
        .onAppear { volumeWatch.start(ownAudioPlaying: ownAudioPlaying) }
        .onDisappear {
            volumeWatch.stop(ownAudioPlaying: ownAudioPlaying)
            pivot.stop()
            pageGestureAxis = nil
            draggingArtwork = false
        }
        .onChange(of: hasLyrics) { _, value in
            if !value, pageKind == .lyrics {
                pageKind = .cover
            } else if value, openLyricsWhenReady {
                openLyricsWhenReady = false
                pageKind = .lyrics
            }
        }
        .onChange(of: lyricsState) { _, state in
            if case let .ready(lyrics, _)? = state, lyrics.instrumental {
                openLyricsWhenReady = false
                if pageKind == .lyrics { pageKind = .cover }
            }
            if openLyricsWhenReady, state == .notFound || state == .failed {
                openLyricsWhenReady = false
                runtime.lastMessage = String(localized: "No lyrics for this song.")
            }
        }
        #if SELF_EDITION
        // 換外觀 opens the other face on the same page.
        .onChange(of: pageKind, initial: true) { _, page in
            if runtime.opensLyrics {
                runtime.opensLyrics = false
                if hasLyrics { pageKind = .lyrics } else { openLyricsWhenReady = true }
            }
            runtime.showsLyrics = pageKind == .lyrics
        }
        #endif
        .task(id: untimedLyrics) {
            guard let info, let untimedLyrics else { return }
            ClioLyricsTiming.shared.want(untimedLyrics, song: playback.currentSong?.id,
                                         title: info.title, artist: info.artist, duration: info.duration)
        }
        .task(id: lyricsKey) {
            openLyricsWhenReady = false
            guard podcastEpisode == nil, let info, !runtime.accounts.isDemo else { return }
            // The file's own words are used first: nothing to look up.
            if case .ready? = lyricsState { return }
            lyricsStore.request(title: info.title, artist: info.artist, duration: info.duration, album: info.album, priority: true)
        }
        #if DEBUG
        .onAppear {
            if runtime.showLyricsOnLaunch, hasLyrics {
                pageKind = .lyrics
                runtime.showLyricsOnLaunch = false
            }
        }
        .task(id: info?.title) {
            #if !PUBLIC_EDITION
            if ClioDebug.bookletPage != nil, info != nil, !showBooklet {
                try? await Task.sleep(for: .milliseconds(300))
                showBooklet = true
            }
            #endif
        }
        #endif
        .animation(ClioMotion.animation(reduceMotion: reduceMotion), value: pageKind)
        .onChange(of: info?.artist) { _, _ in
            showMix = runtime.openMixview && canMix
            runtime.openMixview = false
        }
        // The hinge drives an effect only, never the layout (Tech Talk 111464);
        // when it is not being read the effect goes back to flat.
        .modifier(ClioHingeReaderModifier(isEnabled: readsHinge, hingeAngle: $hingeAngle))
        .onChange(of: readsHinge) { _, reading in
            if !reading { hingeAngle = nil }
        }
        #if !PUBLIC_EDITION
        .sheet(isPresented: $showBooklet) {
            if let info {
                bookletSheet(for: info)
            }
        }
        .task(id: showBooklet) {
            guard showBooklet, let info else { return }
            bookletAlbumSongs = await albumSongs(for: info)
        }
        #endif
        #if os(tvOS)
        .defaultFocus($tvFocus, "play")
        // The shared rows inside Now Playing take the remote's focus from
        // here, the way the spread hands it to the rows on the Mac and the TV.
        .environment(\.clioTVRowFocus, $tvFocus)
        .environment(\.clioTVFocusedID, tvFocus)
        #endif
        #if DEBUG && os(tvOS)
        .task {
            // QA (-clioMTNowFocus <id>): the remote's focus is put on a
            // control of this screen, so its system plate can be captured.
            let wanted = UserDefaults.standard.string(forKey: "clioMTNowFocus")
            guard let wanted, !wanted.isEmpty else { return }
            let deadline = ContinuousClock.now + .seconds(8)
            while ContinuousClock.now < deadline, !Task.isCancelled {
                if tvFocus != wanted { tvFocus = wanted }
                var held = true
                for _ in 0..<3 {
                    try? await Task.sleep(for: .milliseconds(220))
                    guard !Task.isCancelled else { return }
                    if tvFocus != wanted { held = false; break }
                }
                if held { break }
            }
        }
        #endif
    }

    private func bookletSheet(for info: NowPlayingInfo) -> some View {
        let artwork = runtime.systemArtwork
        let paper = artwork?.backgroundColor.map { Color(cgColor: $0) }
            ?? ClioColor.color((coverPalette ?? ClioLightName.dawn.palette).stops[2])
        #if canImport(UIKit)
        let inkUI = artwork?.primaryTextColor.map { ClioPlatformColor(cgColor: $0) }
            ?? ClioPlatformColor(red: 0.95, green: 0.92, blue: 0.85, alpha: 1)
        #else
        let inkUI = artwork?.primaryTextColor.flatMap { ClioPlatformColor(cgColor: $0) }
            ?? ClioPlatformColor(red: 0.95, green: 0.92, blue: 0.85, alpha: 1)
        #endif
        let ink = Color(clioPlatform: inkUI)
        let currentSong = playback.currentSong ?? MusicEntry(
            id: info.title,
            kind: .song,
            title: info.title,
            artist: info.artist,
            album: info.album,
            isLibrary: false
        )
        // The whole album when the library has it; otherwise the playing song alone.
        let albumSongs = bookletAlbumSongs
        let inAlbum = albumSongs.contains { $0.id == currentSong.id || $0.title == currentSong.title }
        var songs = inAlbum ? albumSongs : [currentSong]
        var lyricsMap: [String: String] = [:]
        for song in songs where song.id != currentSong.id && song.title != currentSong.title {
            #if DEBUG
            if runtime.accounts.isDemo, let raw = ClioDemoData.lyrics(for: song.title) {
                lyricsMap[song.id] = ClioDemoData.timed(raw).lines.map(\.text).joined(separator: "\n")
                continue
            }
            #endif
            if let text = SongDetailsLoader.details(songID: song.id)?.lyrics, !text.isEmpty {
                lyricsMap[song.id] = text
            }
        }
        // The playing song: synced or plain lyrics, from the song itself or found online.
        if case let .ready(lyrics, _)? = lyricsState, !lyrics.isEmpty {
            let key = songs.first { $0.id == currentSong.id || $0.title == currentSong.title }?.id ?? currentSong.id
            lyricsMap[key] = lyrics.text
        }
        #if DEBUG
        if runtime.accounts.isDemo, let raw = ClioDemoData.lyrics(for: "長長的下午") {
            let demoCN = MusicEntry(
                id: "demo-cn-afternoon",
                kind: .song,
                title: "長長的下午",
                artist: "霧港",
                album: info.album.isEmpty ? "冬至" : info.album,
                isLibrary: false
            )
            if currentSong.title != demoCN.title, currentSong.classicalInfo == nil {
                songs.append(demoCN)
            }
            lyricsMap[demoCN.id] = ClioDemoData.timed(raw).lines.map(\.text).joined(separator: "\n")
        }
        let initialPage = ClioDebug.bookletPage ?? 0
        #else
        let initialPage = 0
        #endif
        var variants: [String] = []
        if info.hasLossless { variants.append(String(localized: "Lossless")) }
        if info.hasDolbyAtmos { variants.append(String(localized: "Dolby Atmos")) }
        let colophon = ClioBookletColophon(audioVariants: variants)
        return ClioBookletView(
            albumTitle: info.album.isEmpty ? info.title : info.album,
            artistName: info.artist,
            songs: songs,
            lyricsBySongID: lyricsMap,
            colophon: colophon,
            initialPageID: initialPage,
            currentSongID: songs.first { $0.id == currentSong.id }?.id ?? songs.first { $0.title == currentSong.title }?.id,
            paperColor: paper,
            inkColor: ink,
            inkUIColor: inkUI
        )
    }

    /// Debug builds only: `-clioDemoArt <file>` stands in for a cover, so the
    /// full-screen art can be checked with the demo library (which has none).
    private var debugArtwork: ClioImage? {
        #if DEBUG
        UserDefaults.standard.string(forKey: "clioDemoArt").flatMap { ClioDebug.demoArt(at: $0) }
        #else
        nil
        #endif
    }

    private var passKey: String {
        "\(info?.title ?? "")|\(info?.artist ?? "")|\(playback.source)"
    }

    private var taskKey: String {
        let i = info
        return "\(i?.title ?? "")|\(i?.artist ?? "")|\(i?.album ?? "")|\(i?.artworkURL?.absoluteString ?? "")|\(playback.localArtwork != nil ? "art" : "noart")|\(playback.source)"
    }

    private var lyricsStore: ClioLyricsStore { ClioLyricsStore.shared }

    private var podcastEpisode: PodcastEpisode? {
        playback.source == .podcast ? playback.podcast.episode : nil
    }

    private var lyricsKey: String {
        if let episode = podcastEpisode { return "podcast:" + episode.id }
        return "\(info?.title ?? "")|\(info?.artist ?? "")|\(Int(info?.duration ?? 0))|\(lyricsStore.online)"
    }

    /// The song's own lyrics first, then LRCLIB (ClioLyricsStore).
    private var lyricsState: ClioLyricsStore.State? {
        guard podcastEpisode == nil, let info else { return nil }
        #if DEBUG
        if runtime.accounts.isDemo, playback.currentSong?.id != ClioCarol.id {
            return ClioDemoData.lyrics(for: info.title).map { .ready(ClioDemoData.timed($0), .embedded) }
        }
        #endif
        let embedded = playback.currentSong.flatMap { SongDetailsLoader.details(songID: $0.id)?.lyrics }
        return lyricsStore.state(title: info.title, artist: info.artist, duration: info.duration, embedded: embedded)
    }

    private var untimedLyrics: TimedLyrics? {
        guard case let .ready(lyrics, _)? = lyricsState, !lyrics.isSynced, !lyrics.instrumental else { return nil }
        return lyrics
    }

    /// The songs of the playing song's album, in order, from the library.
    private func albumSongs(for info: NowPlayingInfo) async -> [MusicEntry] {
        guard !info.album.isEmpty else { return [] }
        let inAlbum = await runtime.accounts.library.songs().filter { $0.album == info.album }
        // Two albums can share a name; a compilation's songs have many artists.
        let compilation = inAlbum.contains { $0.isCompilation == true && $0.title == info.title }
        let songs = compilation ? inAlbum.filter { $0.isCompilation == true }
                                : inAlbum.filter { $0.artist == info.artist }
        return songs.sorted {
            ($0.discNumber ?? 1, $0.trackNumber ?? .max, $0.title) < ($1.discNumber ?? 1, $1.trackNumber ?? .max, $1.title)
        }
    }

    /// The song's synced lyrics, for the backdrop's line pulse and saved moments.
    private var syncedLyrics: TimedLyrics? {
        if case let .ready(lyrics, _)? = lyricsState, lyrics.isSynced { return lyrics }
        return nil
    }

    /// Instrumental tracks have no lyrics page at all: the lyrics tab is
    /// hidden (not dimmed), leaving only cover and up next.
    private var hidesLyricsForInstrumental: Bool {
        guard podcastEpisode == nil else { return false }
        if case let .ready(lyrics, _)? = lyricsState, lyrics.instrumental { return true }
        return false
    }

    private var hasLyrics: Bool {
        if podcastEpisode != nil { return true }
        if case let .ready(lyrics, _)? = lyricsState { return !lyrics.instrumental }
        return false
    }

    private func loadCoverLight() async {
        guard let info else {
            coverPalette = nil
            coverSourceID = ClioLightName.dawn.rawValue
            return
        }
        let light = await runtime.coverLight(for: info)
        guard !Task.isCancelled else { return }
        coverPalette = light.palette
        coverSourceID = light.sourceID
        ClioLightStore.save(palette: light.palette, sourceID: light.sourceID)
        ClioWidgetKinds.reloadNowPlaying()
    }

    private func playedFraction(_ info: NowPlayingInfo, at date: Date) -> Double {
        let duration = max(0, info.duration)
        return duration > 0 ? playback.elapsedForDisplay(at: date) / duration : info.progress
    }

    // MARK: Sideways: the next page

    private func isSlide(_ value: ClioHorizontalPan.Value) -> Bool {
        slideAreas.contains { $0.contains(value.startLocation) }
    }

    private func pageDragChanged(_ value: ClioHorizontalPan.Value) {
        // Never hijack artwork horizontal track-skipping drags.
        guard !draggingArtwork, !movingSong, !isSlide(value) else { return }
        let dx = value.translation.width, dy = value.translation.height
        if pageGestureAxis == nil {
            pageGestureAxis = ClioGesture.axis(dx: dx, dy: dy)
        }
        guard let axis = pageGestureAxis else { return }
        // Vertical drags belong to the system: the zoom closes
        // Now Playing when pulled down.
        if axis == .horizontal, value.startLocation.x > ClioGesture.edge, !scrubbing, !isRowSwipe(value) {
            if !twoUp { pivot.track(dx, reduceMotion: reduceMotion) }
        }
    }

    private func pageDragEnded(_ value: ClioHorizontalPan.Value) {
        let axis = pageGestureAxis
        pageGestureAxis = nil
        if draggingArtwork || isSlide(value) {
            pivot.stop()
            return
        }
        let dx = value.translation.width
        let vx = value.velocity.width
        if twoUp {
            let projected = ClioGesture.project(x: Double(dx), v: Double(vx))
            if axis == .horizontal, value.startLocation.x > ClioGesture.edge, !isRowSwipe(value), abs(projected) > ClioPivotDrag.line {
                rightPage = projected < 0 ? rightPages[rightPages.count - 1] : rightPages[0]
            }
        } else if axis == .horizontal, value.startLocation.x > ClioGesture.edge, pages.count > 1, !isRowSwipe(value) {
            let projected = ClioGesture.project(x: Double(dx), v: Double(vx))
            // Thrown back the way it came, the page stays.
            let turns = abs(projected) > Double(ClioPivotDrag.line) && (projected < 0) == (dx < 0)
            let count = pages.count
            let idx = pageIndex.wrappedValue
            let next = projected < 0 ? (idx + 1) % count : (idx - 1 + count) % count
            ClioPivotDrag.end($pivot, dx: dx, velocity: vx, turns: turns, reduceMotion: reduceMotion) {
                pageIndex.wrappedValue = next
            }
        } else {
            pivot.stop()
        }
    }

    /// The same as dragging down: the system zooms Now Playing back into
    /// the mini player.
    private func dismiss() {
        runtime.showNowPlaying = false
    }

    private func openLyrics() {
        guard hasLyrics else {
            if lyricsState == .loading {
                openLyricsWhenReady = true
                runtime.lastMessage = String(localized: "Looking for lyrics…")
            } else if let info, lyricsStore.online, !runtime.accounts.isDemo {
                openLyricsWhenReady = true
                lyricsStore.retry(title: info.title, artist: info.artist, duration: info.duration, album: info.album)
                runtime.lastMessage = String(localized: "Looking for lyrics…")
            } else {
                runtime.lastMessage = String(localized: "No lyrics for this song.")
            }
            return
        }
        openLyricsWhenReady = false
        pageKind = .lyrics
        rightPage = .lyrics
    }

    // MARK: Pages

    private var isRadio: Bool { playback.isRadio }

    private var pages: [ClioNowPlayingPage] {
        if isRadio { return [.cover, .upNext] }
        return hasLyrics ? [.cover, .lyrics, .upNext] : [.cover, .upNext]
    }

    /// The header always names all three pages in this order (F3, 2026-12-21):
    /// lyrics keeps its place while it is still loading or the song has none,
    /// shown fainter, and tapping it then says why. Radio uses dial / played.
    private var headerPages: [ClioNowPlayingPage] {
        if isRadio || hidesLyricsForInstrumental { return [.cover, .upNext] }
        return [.cover, .lyrics, .upNext]
    }

    private var headerIndex: Binding<Int> {
        Binding(get: { headerPages.firstIndex(of: pageKind) ?? 0 },
                set: { i in
                    guard headerPages.indices.contains(i) else { return }
                    if headerPages[i] == .lyrics { openLyrics() } else { pageKind = headerPages[i] }
                })
    }

    private var pageIndex: Binding<Int> {
        Binding(get: { pages.firstIndex(of: pageKind) ?? 0 },
                set: { i in if pages.indices.contains(i) { pageKind = pages[i] } })
    }

    private func pageTitle(_ page: ClioNowPlayingPage) -> String {
        if page == .lyrics, podcastEpisode != nil { return String(localized: "Transcript") }
        if isRadio {
            switch page {
            case .cover: return String(localized: "dial")
            case .lyrics: return String(localized: "lyrics")
            case .upNext: return String(localized: "played")
            }
        }
        switch page {
        case .cover: return String(localized: "cover")
        case .lyrics: return String(localized: "lyrics")
        case .upNext: return String(localized: "Up next")
        }
    }

    @ViewBuilder
    private func page(_ info: NowPlayingInfo) -> some View {
        switch pageKind {
        case .cover:
            VStack(alignment: .leading, spacing: 0) {
                if !isRadio {
                    header(info)
                        .clioPullArea()
                        .padding(.top, 10)
                }
                // The words take the height they need; the cover has the rest.
                artArea(info)
                    .padding(.vertical, 12)
                    .layoutPriority(-1)
                if !isRadio, let lyrics = syncedLyrics {
                    ClioCoverLyricMarquee(runtime: runtime, lyrics: lyrics, paused: !info.isPlaying) {
                        openLyrics()
                    }
                    .padding(.top, 2)
                    .padding(.bottom, 16)
                } else if let episode = podcastEpisode {
                    Group {
                        let cues = ClioTranscriptStore.shared.cues(for: episode.id)
                        if !cues.isEmpty {
                            let timed = TimedLyrics(lines: cues.map { TimedLyrics.Line(time: $0.start, text: $0.text) })
                            ClioCoverLyricMarquee(runtime: runtime, lyrics: timed, paused: !info.isPlaying) {
                                openLyrics()
                            }
                            .padding(.top, 2)
                            .padding(.bottom, 16)
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 14) {
                    if runtime.fitness.isWorkingOut {
                        ownWorkoutLine
                    }
                    titleActionRow(info)
                    progressOrVolume(info)
                }
                .padding(.bottom, 6)
            }
        case .lyrics:
            if let episode = podcastEpisode {
                ClioTranscript(episode: episode, playback: playback, embedded: true)
                    .id(episode.enclosureURL)
            } else if case let .ready(lyrics, source)? = lyricsState, !lyrics.instrumental {
                ClioLyricsView(runtime: runtime,
                               lyrics: lyrics,
                               source: source,
                               palette: coverPalette ?? ClioLightName.dawn.palette,
                               sourceID: coverSourceID,
                               paused: !info.isPlaying,
                               isPresented: .constant(true),
                               embedded: true)
                    .id(lyricsKey)
            } else {
                ClioUpNextPage(runtime: runtime, holding: $movingSong)
            }
        case .upNext:
            ClioUpNextPage(runtime: runtime, holding: $movingSong)
        }
    }

    // MARK: Content

    /// ClioPod's own player (radio, podcasts, imported files, video) is playing,
    /// so the audio session is already active and must be left alone.
    private var ownAudioPlaying: Bool {
        playback.source != .account && (info?.isPlaying ?? false)
    }

    /// After Zune HD's Now Playing: artist and album on the title line under the
    /// corner controls; the cover as a square card on the left column; progress
    /// right under the cover; then the song title; shuffle and repeat as underlined words; the transport as three
    /// buoys along the bottom, play in the middle and one size up. The
    /// whole screen behind is the same cover, blurred. With no cover (radio or
    /// a podcast without art) the light shows through and the words drop to
    /// just above the controls.
    @ViewBuilder
    private func content(_ info: NowPlayingInfo) -> some View {
        GeometryReader { geo in
            // Measured by the root view: this one is still growing out of the
            // cover when it opens, and has no fold until it is in place.
            let table = runtime.spread.table
            // A low window has the words beside the cover, whatever the text size.
            let wide = ClioSpread.isLow(geo)
                || ClioSpread.pages(geo, largeText: typeSize.isAccessibilitySize, tabletop: table != nil) > 1
            Group {
                if let table {
                    // On a table the left page lies flat, where it also lies
                    // under Home, and the right page stands behind it.
                    VStack(spacing: 0) {
                        standingHalf(info)
                        flatHalf(info)
                            .frame(height: table.height)
                            .padding(.top, table.fold)
                    }
                } else if wide {
                    twoPages(info, size: geo.size, edges: geo.safeAreaInsets)
                } else {
                    compactContent(info)
                }
            }
            .foregroundStyle(.white)
            .onChange(of: table != nil, initial: true) { _, now in onTable = now }
            // Turned or unfolded: up next stays up next.
            .onChange(of: wide || table != nil, initial: true) { was, now in
                twoUp = now
                if now, pageKind == .upNext { rightPage = .upNext }
                if was, !now {
                    if rightPage == .upNext { pageKind = .upNext } else if pageKind == .upNext { pageKind = .cover }
                }
            }
        }
    }

    /// Two pages, as everywhere on a wide window: the record on the left with
    /// its controls at the bottom, its words on the right. The seam is the
    /// middle, where an open iPhone Duo folds. Changing the right page moves
    /// nothing on the left.
    private func twoPages(_ info: NowPlayingInfo, size: CGSize, edges: EdgeInsets) -> some View {
        let short = size.height < 500
        // Low windows have no fold, and may have a camera on one side only:
        // there the pages share the room between the safe edges.
        let left = short ? size.width / 2 : (size.width + edges.trailing - edges.leading) / 2
        return HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                if !short, !isRadio {
                    header(info)
                        .clioPullArea()
                        .padding(.bottom, 12)
                }
                if hasCover(info) || isRadio {
                    // The cover is as large as the room over the controls lets
                    // it be, on the left edge like every cover and word.
                    artArea(info)
                        .aspectRatio(isRadio ? nil : 1, contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                } else {
                    artArea(info)
                }
                VStack(alignment: .leading, spacing: 0) {
                    if runtime.fitness.isWorkingOut { ownWorkoutLine }
                    if short {
                        landscapeCompactTitleRow(info)
                    } else {
                        titleActionRow(info)
                    }
                    progressOrVolume(info)
                        .padding(.top, short ? 0 : 10)
                    fiveKeyTransport(info, compact: short)
                        .padding(.top, short ? 0 : 4)
                }
                .padding(.top, short ? 4 : 16)
            }
            .padding(.horizontal, short ? 16 : 28)
            .frame(width: left)
            VStack(alignment: .leading, spacing: 0) {
                rightHeader(info)
                rightContent(info, lyricSize: min(40, max(20, size.height * 0.038)))
                    .id(shownRightPage)
                    .transition(.opacity)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .padding(.horizontal, short ? 16 : 28)
            .frame(width: size.width - left)
            .modifier(ClioHingeFlipModifier(angle: hingeAngle, foldEdge: .leading, reduceMotion: reduceMotion))
        }
        .padding(.top, short ? 12 : 24)
        .padding(.bottom, short ? 4 : 20)
        .animation(ClioMotion.animation(reduceMotion: reduceMotion), value: rightPage)
        .animation(ClioMotion.animation(reduceMotion: reduceMotion), value: hasLyrics)
    }

    /// Lyrics when there are any; radio has only what it played, and on a
    /// table its dial, which stands up to be seen.
    private var rightPages: [ClioNowPlayingPage] {
        if isRadio { return onTable ? [.cover, .upNext] : [.upNext] }
        #if os(tvOS)
        // The Apple TV has no Speech: a podcast's transcript cannot be made
        // there, so the page is not offered.
        if podcastEpisode != nil { return [.upNext] }
        #endif
        return hasLyrics ? [.lyrics, .upNext] : [.upNext]
    }

    private var shownRightPage: ClioNowPlayingPage {
        rightPages.contains(rightPage) ? rightPage : rightPages[0]
    }

    /// The names of the right pages, and the booklet as a book.
    private func rightHeader(_ info: NowPlayingInfo) -> some View {
        HStack(alignment: .center, spacing: 8) {
            ClioPivotHeader(titles: rightPages.map(pageTitle),
                            selection: Binding(get: { rightPages.firstIndex(of: shownRightPage) ?? 0 },
                                               set: { if rightPages.indices.contains($0) { rightPage = rightPages[$0] } }),
                            size: 22, rotates: false,
                            focusPrefix: "np-right",
                            shrinksToFit: shrinksHeaderToFit)
            #if !PUBLIC_EDITION
            if !isRadio, podcastEpisode == nil, !info.album.isEmpty {
                Button { showBooklet = true } label: {
                    Image(systemName: "book")
                        .font(.system(size: 19, weight: .medium))
                        .foregroundStyle(tvInk("booklet", Color.white.opacity(0.92)))
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .clioPlainStyle()
                #if os(tvOS)
                .modifier(ClioTVRowFocus(id: "booklet", binding: $tvFocus))
                #endif
                .accessibilityLabel(Text(String(localized: "Booklet")))
            }
            #endif
        }
        .frame(minHeight: 44)
    }

    private var verticalLyrics: TimedLyrics? {
        guard podcastEpisode == nil, case let .ready(lyrics, _)? = lyricsState, !lyrics.instrumental,
              ClioLyricsLanguage.isVerticalPreferred(lyrics) else { return nil }
        return lyrics
    }

    /// `lyricSize` is for vertical lyrics; without it the lines are the large
    /// ones that stand on a table.
    @ViewBuilder
    private func rightContent(_ info: NowPlayingInfo, lyricSize: CGFloat?) -> some View {
        if shownRightPage == .upNext {
            ClioUpNextPage(runtime: runtime, holding: $movingSong)
        } else if shownRightPage == .cover {
            artArea(info)
        } else if let lyricSize, let lyrics = verticalLyrics {
            ClioVerticalLyrics(runtime: runtime, lyrics: lyrics, standardSize: lyricSize)
                .padding(.top, 8)
                .id(lyricsKey)
        } else {
            lyricsPage(info, stage: lyricSize == nil)
        }
    }

    /// The words that scroll with the song: a transcript or the lyrics.
    @ViewBuilder
    private func lyricsPage(_ info: NowPlayingInfo, stage: Bool) -> some View {
        if let episode = podcastEpisode {
            ClioTranscript(episode: episode, playback: playback, embedded: true)
                .id(episode.enclosureURL)
        } else if case let .ready(lyrics, source)? = lyricsState, !lyrics.instrumental {
            ClioLyricsView(runtime: runtime,
                           lyrics: lyrics,
                           source: source,
                           palette: coverPalette ?? ClioLightName.dawn.palette,
                           sourceID: coverSourceID,
                           paused: !info.isPlaying,
                           isPresented: .constant(true),
                           embedded: true,
                           stage: stage)
                .id(lyricsKey)
        }
    }

    /// Compact 2-line title + artist/album row with bookmark & AirPlay on the
    /// right so the landscape hero cover gets maximum vertical room. The flat
    /// half of a Duo on a table has room for larger words (`roomy`).
    private func landscapeCompactTitleRow(_ info: NowPlayingInfo, roomy: Bool = false) -> some View {
        let artist = info.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let album = info.album.trimmingCharacters(in: .whitespacesAndNewlines)
        let work = info.classicalInfo
        let title = work?.work ?? info.title
        // With a work above them the performers have the line to themselves,
        // and so does an artist in the largest text. The booklet has the album.
        let showAlbum = work == nil && !typeSize.isAccessibilitySize
            && !album.isEmpty && album.caseInsensitiveCompare(artist) != .orderedSame
        let small: (String) -> Font = {
            roomy ? ClioType.secondary15($0, classical: info.isClassical) : ClioType.note13($0, classical: info.isClassical)
        }
        return HStack(alignment: .center, spacing: 6) {
            VStack(alignment: .leading, spacing: roomy ? 3 : 1) {
                Text(title)
                    .font((roomy ? ClioType.row22(title, classical: info.isClassical)
                                 : ClioType.body17(title, classical: info.isClassical)).weight(.semibold))
                    .clioOnLight(.focus)
                    .lineLimit(roomy || work != nil || typeSize.isAccessibilitySize ? 2 : 1)
                    .minimumScaleFactor(typeSize.isAccessibilitySize ? 0.75 : 1)
                    .opacity(passTitleOpacity)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
                    // The same touch and hold as the upright title (Pass).
                    .clioPassTitleGesture()
                if let line = work.flatMap(ClioClassicalText.movementLine) {
                    Text(line)
                        .font(small(line))
                        .clioOnLight(.secondary)
                        .lineLimit(2)
                }
                if !artist.isEmpty || showAlbum {
                    HStack(spacing: 12) {
                        if !artist.isEmpty {
                            Button {
                                if canMix { showMix = true } else { openName(artist, composer: false) }
                            } label: {
                                Text(artist)
                                    .font(small(artist))
                                    .clioOnLight(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        if showAlbum {
                            #if PUBLIC_EDITION
                            Text(album)
                                .font(small(album))
                                .clioOnLight(.glow)
                            #else
                            Button { showBooklet = true } label: {
                                Text(album)
                                    .font(small(album))
                                    .clioOnLight(.glow)
                            }
                            .buttonStyle(.plain)
                            #endif
                        }
                    }
                    .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .allowsHitTesting(deck == nil)
            .accessibilityHidden(deck != nil)
            .overlay {
                if deck != nil {
                    Button { runtime.showNowPlaying = true } label: { Color.clear.contentShape(.rect) }
                        .accessibilityLabel(Text([title, artist].filter { !$0.isEmpty }.joined(separator: ", ")))
                        .accessibilityHint(Text(String(localized: "Opens Now Playing")))
                }
            }
            .clioPullArea()

            if !isRadio, podcastEpisode == nil {
                rateControl(info)
            }
            if isRadio {
                Button { tagRadioSong() } label: {
                    Image(systemName: runtime.radio.isTagging ? "tag.fill" : "tag")
                        .opacity(runtime.radio.isTagging ? 0.55 : 1)
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .accessibilityLabel(Text(runtime.radio.isTagging ? String(localized: "listening…") : String(localized: "tag")))
            } else {
                momentOrFace(width: 44)
            }
            Button { ClioAirPlayTrigger.present() } label: {
                Image(systemName: "airplayaudio")
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
            }
            .accessibilityLabel(Text(ClioOutputRoute.shared.name))
        }
        .font(.system(size: 17, weight: .medium))
        .foregroundStyle(.white.opacity(0.86))
        .buttonStyle(.plain)
    }

    /// On a table, the half that stands: the right page, its lyrics large
    /// enough to read from a chair.
    private func standingHalf(_ info: NowPlayingInfo) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            rightHeader(info)
            rightContent(info, lyricSize: nil)
                .id(shownRightPage)
                .transition(.opacity)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(.horizontal, ClioLayout.margin)
        // The lines are large already; the largest text sizes would leave
        // room for a word or two.
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .animation(ClioMotion.animation(reduceMotion: reduceMotion), value: rightPage)
        .animation(ClioMotion.animation(reduceMotion: reduceMotion), value: hasLyrics)
    }

    /// The half that lies flat: the cover, and the controls beside it.
    private func flatHalf(_ info: NowPlayingInfo) -> some View {
        HStack(spacing: 28) {
            if let deck {
                Button { runtime.showNowPlaying = true } label: {
                    ClioNowPlayingCover(info: info, localArtwork: coverImage, artwork: runtime.systemArtwork,
                                        seed: ClioArtwork.seed(title: info.title, artist: info.artist, album: info.album))
                }
                .buttonStyle(ClioPressFade())
                .matchedTransitionSource(id: ClioMiniPlayer.transitionID, in: deck)
                .frame(width: 236, height: 236)
                .accessibilityHidden(true)
            } else {
                artArea(info, card: true)
                    .frame(width: 236, height: 236)
            }
            VStack(alignment: .leading, spacing: 0) {
                if runtime.fitness.isWorkingOut { ownWorkoutLine }
                landscapeCompactTitleRow(info, roomy: true)
                progressOrVolume(info)
                    .padding(.top, 10)
                fiveKeyTransport(info)
                    .padding(.top, 4)
            }
        }
        .foregroundStyle(.white)
        .frame(maxWidth: 760)
        .padding(.horizontal, ClioLayout.margin)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Title on the left, contextual action (tag for radio, bookmark for music)
    /// and AirPlay flush on the right — shared by portrait, landscape, Duo and iPad.
    private func titleActionRow(_ info: NowPlayingInfo) -> some View {
        HStack(alignment: .center, spacing: 4) {
            if rates {
                ClioStarRow(stars: stars(info)) { n in
                    StarStore.shared.set(n, title: info.title, artist: info.artist)
                    ratedAt += 1
                }
                .clioSlideArea()
                .transition(.opacity)
            } else {
                titleBlock(info)
                    .transition(.opacity)
            }
            Spacer(minLength: 8)
            if !isRadio, podcastEpisode == nil {
                rateControl(info)
            }
            if isRadio {
                Button { tagRadioSong() } label: {
                    Image(systemName: runtime.radio.isTagging ? "tag.fill" : "tag")
                        .foregroundStyle(tvInk("tag", Color.white.opacity(0.86 * (runtime.radio.isTagging ? 0.55 : 1))))
                        .frame(width: 40, height: 44)
                        .contentShape(.rect)
                }
                .clioPlainStyle()
                #if os(tvOS)
                .modifier(ClioTVRowFocus(id: "tag", binding: $tvFocus))
                #endif
                .accessibilityLabel(Text(runtime.radio.isTagging ? String(localized: "listening…") : String(localized: "tag")))
            } else {
                momentOrFace(width: 40)
            }
            Button { ClioAirPlayTrigger.present() } label: {
                Image(systemName: "airplayaudio")
                    .foregroundStyle(tvInk("airplay", Color.white.opacity(0.86)))
                    .frame(width: 36, height: 44, alignment: .trailing)
                    .contentShape(.rect)
            }
            .clioPlainStyle()
            #if os(tvOS)
            .modifier(ClioTVRowFocus(id: "airplay", binding: $tvFocus))
            #endif
            .accessibilityLabel(Text(ClioOutputRoute.shared.name))
        }
        .font(.system(size: 19, weight: .medium))
        .foregroundStyle(.white.opacity(0.86))
        .buttonStyle(.plain)
        .onChange(of: info.title) { showStars(false) }
        .task(id: "\(rates)\(ratedAt)") {
            guard rates else { return }
            // Given, they go after a moment; not given, a little later.
            try? await Task.sleep(for: .seconds(ratedAt > 0 ? 1.4 : 6))
            guard !Task.isCancelled else { return }
            showStars(false)
        }
        .onChange(of: rates) { _, now in if now { ratedAt = 0 } }
    }

    /// Bookmark, or in the personal edition the face switch that took its place.
    @ViewBuilder private func momentOrFace(width: CGFloat) -> some View {
        #if SELF_EDITION && os(iOS)
        if runtime.openReplica != nil {
            faceSwitch(width: width)
        } else if runtime.canSaveMoment {
            bookmarkButton(width: width)
        }
        #else
        if runtime.canSaveMoment { bookmarkButton(width: width) }
        #endif
    }

    private func bookmarkButton(width: CGFloat) -> some View {
        Button { saveMoment() } label: {
            Image(systemName: savedMoment == nil ? "bookmark" : "bookmark.fill")
                .foregroundStyle(tvInk("bookmark", Color.white.opacity(0.86)))
                .frame(width: width, height: 44)
                .contentShape(.rect)
        }
        .clioPlainStyle()
        #if os(tvOS)
        .modifier(ClioTVRowFocus(id: "bookmark", binding: $tvFocus))
        #endif
        .accessibilityLabel(Text(String(localized: "save this moment")))
    }

    #if SELF_EDITION && os(iOS)
    /// Tap opens the replica used last; hold to pick nano 7 or nano 6.
    private func faceSwitch(width: CGFloat) -> some View {
        Menu {
            Button("nano 7") { runtime.openReplica?("nano") }
            Button("nano 6") { runtime.openReplica?("nano6") }
        } label: {
            Image(systemName: "ipod")
                .foregroundStyle(Color.white.opacity(0.86))
                .frame(width: width, height: 44)
                .contentShape(.rect)
        } primaryAction: {
            runtime.openReplica?(runtime.lastReplica())
        }
        .menuOrder(.fixed)
        .accessibilityLabel(Text(FaceText.appearance))
        .accessibilityIdentifier("clio.face")
    }
    #endif

    @ViewBuilder private func rateControl(_ info: NowPlayingInfo) -> some View {
        let n = stars(info)
        let star = Image(systemName: savedMoment != nil ? "bookmark.fill" : rates ? "checkmark" : n > 0 ? "star.fill" : "star")
            .contentTransition(.symbolEffect(.replace))
            .foregroundStyle(tvInk("rate", Color.white.opacity(0.86)))
            .frame(width: 40, height: 44)
            .contentShape(.rect)
            #if SELF_EDITION && os(iOS)
            .offset(y: saveLift)
            #endif
            .accessibilityElement()
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(Text(rates ? String(localized: "Done") : String(localized: "Rate")))
            .accessibilityValue(Text(ClioStars.spoken(n)))
            .accessibilityIdentifier("clio.rate")
            .accessibilityAction { showStars(!rates) }
        #if os(tvOS)
        Button { showStars(!rates) } label: { star }
            .clioPlainStyle()
            .modifier(ClioTVRowFocus(id: "rate", binding: $tvFocus))
        #elseif SELF_EDITION && os(iOS)
        star
            .highPriorityGesture(starGesture)
            .accessibilityHint(Text(runtime.canSaveMoment
                                    ? String(localized: "Hold, then swipe up to save this moment")
                                    : ""))
            .accessibilityAction(named: Text(String(localized: "save this moment"))) {
                if runtime.canSaveMoment { saveMoment() }
            }
        #else
        star.onTapGesture { showStars(!rates) }
        #endif
    }

    #if SELF_EDITION && os(iOS)
    /// Tap rates. Hold, then swipe up, keeps the moment.
    private var starGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if starDown == nil { starDown = .now }
                guard runtime.canSaveMoment, let down = starDown,
                      Date.now.timeIntervalSince(down) >= 0.28 else { return }
                if !saveArmed {
                    saveArmed = true
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
                saveLift = min(0, value.translation.height) * 0.35
            }
            .onEnded { value in
                let held = starDown.map { Date.now.timeIntervalSince($0) >= 0.28 } ?? false
                let moved = hypot(value.translation.width, value.translation.height)
                starDown = nil
                saveArmed = false
                withAnimation(ClioMotion.animation(reduceMotion: reduceMotion, duration: 0.18)) { saveLift = 0 }
                if held, runtime.canSaveMoment, value.translation.height < -28 {
                    saveMoment()
                } else if moved < 12 {
                    showStars(!rates)
                }
            }
    }
    #endif

    private func stars(_ info: NowPlayingInfo) -> Int { StarStore.shared.stars(title: info.title, artist: info.artist) }

    /// Five stars in the title's place, for as long as it takes to give them.
    private func showStars(_ on: Bool) {
        withAnimation(ClioMotion.animation(reduceMotion: reduceMotion, duration: 0.2)) { rates = on }
    }

    /// Frameless 5-key symmetric transport bar shared across portrait,
    /// landscape, iPhone Duo and iPad — adapting its outer keys for music
    /// (shuffle/repeat), radio (pin/sleep), and podcasts (speed/−15 s/+30 s/sleep).
    private func fiveKeyTransport(_ info: NowPlayingInfo, compact: Bool = false) -> some View {
        let outerSize: CGFloat = compact ? 18 : 19
        let skipSize: CGFloat = compact ? 24 : 27
        let playSize: CGFloat = compact ? 34 : 40
        let keyHeight: CGFloat = compact ? 50 : 64
        let isPodcast = podcastEpisode != nil
        return HStack(spacing: 0) {
            if isRadio {
                #if PUBLIC_EDITION
                Color.clear.frame(width: 46, height: keyHeight)
                #else
                let station = runtime.radio.currentStation
                let pinned = station.map { ClioQuickplay.shared.isPinned(.station($0)) } ?? false
                transportKey(pinned ? "pin.fill" : "pin",
                             pinned ? String(localized: "pinned") : String(localized: "pin"),
                             size: outerSize, height: keyHeight, active: pinned, focusID: "pin") {
                    guard let station else { return }
                    ClioQuickplay.shared.setPinned(.station(station), !pinned)
                    runtime.sendPinnedStationsToWatch()
                }
                .disabled(station == nil)
                #endif
            } else if isPodcast {
                let rate = playback.podcast.rate
                let speeds: [Double] = [0.75, 1, 1.25, 1.5, 2]
                let label = ClioSpeedLabel.label(rate)
                let active = abs(rate - 1.0) > 0.01
                Button {
                    let idx = speeds.firstIndex(where: { abs($0 - rate) < 0.01 }) ?? 1
                    let next = speeds[(idx + 1) % speeds.count]
                    playback.podcast.setPlaybackRate(next)
                } label: {
                    Text(label)
                        .font(.system(size: compact ? 14 : 15, weight: .semibold).monospacedDigit())
                        .foregroundStyle(tvInk("speed", Color.white.opacity(active ? 1 : 0.65)))
                        .frame(width: 48, height: keyHeight)
                        .overlay(alignment: .bottom) {
                            if active {
                                Circle().fill(tvFocused("speed") ? ClioColor.focusInk : .white)
                                    .frame(width: 4, height: 4).padding(.bottom, keyHeight < 56 ? 3 : 6)
                            }
                        }
                        .contentShape(.rect)
                }
                .clioPlainStyle()
                #if os(tvOS)
                .modifier(ClioTVRowFocus(id: "speed", binding: $tvFocus))
                #endif
                .accessibilityLabel(Text("\(String(localized: "speed")) \(label)"))
            } else {
                transportKey("shuffle", String(localized: "shuffle"),
                             size: outerSize, height: keyHeight, active: runtime.shuffleOn, focusID: "shuffle") {
                    runtime.toggleShuffle()
                }
            }
            Spacer(minLength: 2)
            if isPodcast {
                transportKey("gobackward.15", String(localized: "Back 15 seconds"),
                             size: skipSize, height: keyHeight, focusID: "prev") { playback.podcast.rewind15() }
            } else {
                transportKey("backward.fill", String(localized: "Previous"),
                             size: skipSize, height: keyHeight, focusID: "prev") { playback.previous() }
            }
            Spacer(minLength: 2)
            transportKey(info.isPlaying ? "pause.fill" : "play.fill",
                         info.isPlaying ? String(localized: "Pause") : String(localized: "Play"),
                         size: playSize, height: keyHeight, focusID: "play") { playback.togglePlayPause() }
                #if os(iOS)
                // While the cover is up, Space does not reach the menu's Pause.
                // The Mac shell's own key handling answers the space bar there.
                .keyboardShortcut(.space, modifiers: [])
                #endif
            Spacer(minLength: 2)
            if isPodcast {
                transportKey("goforward.30", String(localized: "Forward 30 seconds"),
                             size: skipSize, height: keyHeight, focusID: "next") {
                    let current = playback.podcast.nowPlaying?.elapsed ?? 0
                    let duration = playback.podcast.nowPlaying?.duration ?? 0
                    playback.podcast.seek(to: duration > 0 ? min(duration, current + 30) : current + 30)
                }
            } else {
                transportKey("forward.fill", String(localized: "Next"),
                             size: skipSize, height: keyHeight, focusID: "next") { playback.skipForward() }
            }
            Spacer(minLength: 2)
            // Set from the radio, a podcast or the watch, the timer also stops music:
            // while it runs, its key stands where repeat does.
            if isRadio || isPodcast || runtime.sleepTimer.isActive {
                let sleepMins = runtime.sleepTimer.chosenMinutes
                transportKey(sleepMins != nil ? "moon.fill" : "moon",
                             sleepMins.map { "\(String(localized: "sleep")) \($0)m" } ?? String(localized: "sleep"),
                             size: outerSize, height: keyHeight, active: sleepMins != nil, focusID: "sleep") {
                    let options: [Int?] = [nil, 15, 30, 60]
                    let idx = options.firstIndex(where: { $0 == sleepMins }) ?? 0
                    let next = options[(idx + 1) % options.count]
                    runtime.sleepTimer.set(minutes: next) { [weak runtime] in
                        _ = runtime?.playback.handle(.pause)
                    }
                    runtime.toast = next.map { "\(String(localized: "sleep")) \($0)m" } ?? String(localized: "off")
                }
            } else {
                transportKey(playback.repeatMode == .one ? "repeat.1" : "repeat",
                             repeatLabel, size: outerSize, height: keyHeight, active: playback.repeatMode != .off,
                             focusID: "repeat") {
                    playback.cycleRepeat()
                }
            }
        }
        .frame(maxWidth: 430)
        .frame(maxWidth: .infinity)
    }

    /// The Mac and the Apple TV shrink the page names until they fit the
    /// window; the phone keeps the size it ships with.
    private var shrinksHeaderToFit: Bool {
        #if os(iOS)
        return false
        #else
        return true
        #endif
    }

    /// The page titles and the controls are bars over the page (F10,
    /// 2026-12-21): lyrics and up next scroll on under them, and the system
    /// blurs what passes beneath, instead of the lines being cut off at the
    /// edges. The cover page sits between the bars as before.
    private func compactContent(_ info: NowPlayingInfo) -> some View {
        page(info)
            .clioPivotPage(pageKind, drag: pivot)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .transition(.opacity)
            .safeAreaBar(edge: .top, spacing: 0) {
                ClioPivotHeader(titles: headerPages.map(pageTitle), selection: headerIndex, size: 30,
                                dragOffset: pivot.x, rotates: false,
                                focusPrefix: "np-header",
                                dimmed: hasLyrics ? [] : [1],
                                shrinksToFit: shrinksHeaderToFit)
                    // Clear of the grabber, now that no buttons sit beside it (F8).
                    .padding(.top, ClioLayout.cornerInsetY + 28)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: { headerBottom = $0 }
                    // Pulling down closes from this row on every page. Without a
                    // marked area the pull applied anywhere on the lyrics and up
                    // next pages and raced their scrolling: a slow or slanted
                    // drag on a lyric could close Now Playing instead of scrolling.
                    // Lyrics never close by scrolling (2026-12-20 checklist).
                    .clioPullArea()
            }
            .safeAreaBar(edge: .bottom, spacing: 0) {
                fiveKeyTransport(info)
                    .padding(.top, 12)
                    .padding(.bottom, 14)
            }
            .padding(.horizontal, ClioLayout.margin)
            .foregroundStyle(.white)
    }

    private func transportKey(_ symbol: String, _ name: String, size: CGFloat, height: CGFloat = 64,
                              active: Bool? = nil, focusID: String? = nil, action: @escaping () -> Void) -> some View {
        // Apple TV: the system's focus plate is light, so the glyph on it is ink.
        let focused = tvFocused(focusID)
        return Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(focused ? ClioColor.focusInk : Color.white.opacity(active == false ? 0.58 : 1))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: size > 30 ? 64 : 46, height: height)
                .overlay(alignment: .bottom) {
                    if active == true {
                        Circle().fill(focused ? ClioColor.focusInk : .white)
                            .frame(width: 4, height: 4).padding(.bottom, height < 56 ? 3 : 6)
                    }
                }
                .contentShape(.rect)
        }
        .clioPlainStyle()
        #if os(tvOS)
        .modifier(ClioTVRowFocus(id: focusID, binding: $tvFocus))
        #endif
        .accessibilityLabel(Text(name))
        .accessibilityAddTraits(active == true ? .isSelected : [])
    }

    private var coverImage: ClioImage? { debugArtwork ?? playback.localArtwork }

    /// Mixview needs the Apple Music catalog, and only songs have an artist to centre on.
    private var canMix: Bool {
        playback.musicNowPlaying != nil && playback.currentSong?.id != ClioCarol.id && ClioMixSource.isAvailable(runtime)
    }

    private func hasCover(_ info: NowPlayingInfo) -> Bool {
        coverImage != nil || runtime.systemArtwork != nil
            || info.artworkURL?.scheme?.hasPrefix("http") == true
    }

    /// The cover card (or, with no cover, open space over the light): tap for
    /// lyrics, swipe sideways to change the song, pull down to close. `card`
    /// draws a card for radio and for a song without a cover too.
    @ViewBuilder
    private func artArea(_ info: NowPlayingInfo, card: Bool = false) -> some View {
        Group {
            if card || hasCover(info) {
                ClioMotionView(motion: swipe) { now in
                    let x = swipe.value("x", at: now)
                    let shown = leaving ?? ClioLeavingCover(info: info, image: coverImage, artwork: runtime.systemArtwork)
                    ClioNowPlayingCover(info: shown.info,
                                        localArtwork: shown.image,
                                        artwork: shown.artwork,
                                        seed: ClioArtwork.seed(title: shown.info.title, artist: shown.info.artist,
                                                               album: shown.info.album))
                        .offset(x: x)
                        .opacity(1 - 0.4 * min(1, abs(x) / max(1, screenWidth)))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                .layoutPriority(-1)
            } else if isRadio {
                ClioMotionView(motion: swipe) { now in
                    let x = swipe.value("x", at: now)
                    ClioRadioDialFace(radio: runtime.radio)
                        .offset(x: x)
                        .opacity(1 - 0.4 * min(1, abs(x) / max(1, screenWidth)))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .layoutPriority(-1)
            } else {
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .layoutPriority(-1)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { if hasLyrics { openLyrics() } }
        .clioPullArea()
        .clioHorizontal()
        #if os(iOS)
        .gesture(ClioHorizontalPan(ownsSideways: true, onChanged: swipeChanged, onEnded: swipeEnded))
        #endif
        .accessibilityElement()
        .accessibilityLabel(Text(info.title))
        .accessibilityHint(Text(String(localized: "Swipe left or right to change the song")))
        .accessibilityAction(named: Text(String(localized: "Next"))) { playback.skipForward() }
        .accessibilityAction(named: Text(String(localized: "Previous"))) { playback.previous() }
    }

    private func swipeChanged(_ value: ClioHorizontalPan.Value) {
        let d = value.translation
        if swipeAxis == nil {
            swipeAxis = ClioGesture.axis(dx: d.width, dy: d.height)
            if swipeAxis == .horizontal, value.startLocation.x > ClioGesture.edge {
                draggingArtwork = true
                pivot.stop()
                // Taken again on its way out: the cover in the hand is the new song's.
                handover?.cancel()
                leaving = nil
                swipeOrigin = swipe.grab("x") - d.width
            }
        }
        guard swipeAxis == .horizontal, value.startLocation.x > ClioGesture.edge else { return }
        swipe.track("x", swipeOrigin + d.width)
    }

    /// Past half the width (counting where the throw would carry it) the art
    /// leaves on the side it was thrown and the next art comes in from the
    /// other side; short of that it springs back.
    private func swipeEnded(_ value: ClioHorizontalPan.Value) {
        defer {
            swipeAxis = nil
            draggingArtwork = false
        }
        guard swipeAxis == .horizontal, swipe.isHeld("x") else { return }
        let x = swipe.value("x")
        let v = value.velocity.width
        let w = Double(screenWidth)
        let rest = ClioGesture.project(x: x, v: v)
        guard abs(rest) > w / 2 else {
            swipe.animate("x", to: 0, velocity: v)
            return
        }
        let forward = rest < 0
        if reduceMotion {
            swipe.set("x", 0)
            forward ? playback.skipForward() : playback.previous()
            return
        }
        // The music changes as the finger lifts; the cover it leaves with is still its own.
        leaving = info.map { ClioLeavingCover(info: $0, image: coverImage, artwork: runtime.systemArtwork) }
        swipe.animate("x", to: forward ? -w : w, velocity: v, spring: .snappy)
        forward ? playback.skipForward() : playback.previous()
        handover?.cancel()
        handover = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled else { return }
            leaving = nil
            swipe.set("x", forward ? w * 0.4 : -w * 0.4)
            swipe.animate("x", to: 0, velocity: 0)
        }
    }

    /// Why the episode stopped, and the way to try again.
    private func episodeFailure(_ message: String) -> some View {
        HStack(spacing: 12) {
            Text(message)
                .font(ClioType.note13())
                .clioOnLight(.secondary)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            ClioTextToggle(title: String(localized: "Retry"), active: true) {
                playback.togglePlayPause()
            }
            // The transcript beside it can have a Retry of its own.
            .accessibilityIdentifier("clio-episode-retry")
        }
    }

    private func progressOrVolume(_ info: NowPlayingInfo) -> some View {
        let volumeShown = volumeWatch.revealed
        // Top-aligned: the two lines lie on exactly the same y.
        return ZStack(alignment: .top) {
            Group {
                if isRadio {
                    radioLiveStatus(info)
                } else if podcastEpisode != nil, let error = playback.podcast.playbackError {
                    VStack(alignment: .leading, spacing: 4) {
                        progress(info)
                        episodeFailure(error)
                    }
                } else {
                    progress(info)
                }
            }
            .opacity(volumeShown ? 0 : 1)
            .allowsHitTesting(!volumeShown)
            .accessibilityHidden(volumeShown)
            if volumeShown {
                ClioRevealedVolumeBar(volume: volumeWatch.volume)
                    .clioHorizontal()
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? ClioMotion.reduced : ClioMotion.snappy, value: volumeShown)
    }

    private func radioLiveStatus(_ info: NowPlayingInfo) -> some View {
        let playing = info.isPlaying
        let behind = runtime.radio.behind
        return HStack(spacing: 8) {
            let live = playing && behind <= 2
            if live { ClioLiveDot(size: 7) }
            Text(live ? String(localized: "LIVE") : playing ? "−" + ClioTime.playback(behind) : String(localized: "paused"))
                .font(ClioType.note13())
                .monospacedDigit()
                .clioOnLight(playing ? .focus : .glow)
                .tracking(live ? ClioType.liveTracking : 0)
            Spacer()
            if runtime.radio.canLivePause, runtime.radio.recorded - behind > 5 {
                ClioTextToggle(title: String(localized: "30 seconds back"), focusID: "np:skipback") { runtime.radio.skipBack() }
            }
            if behind > 2 {
                ClioTextToggle(title: String(localized: "back to live"), active: true, focusID: "np:backlive") {
                    if runtime.radio.isPaused { runtime.radio.togglePause() }
                    if runtime.radio.canLivePause {
                        runtime.radio.setBehind(0)
                    } else if let s = runtime.radio.currentStation {
                        runtime.radio.tune(to: s)
                    }
                }
            }
        }
        .frame(height: 28)
    }

    /// Zune's heading: who, then which record. Radio shows the station's
    /// name here in place of an album. A classical movement names the
    /// composer first, then the performers.
    private func header(_ info: NowPlayingInfo) -> some View {
        let composer = info.classicalInfo?.composer
        let serif = info.isClassical
        return VStack(alignment: .leading, spacing: 2) {
            if let composer {
                // Composer and performer open their songs (stance: explore
                // without getting lost; back returns here).
                Button { openName(composer, composer: true) } label: {
                    Text(composer)
                        .font(ClioType.row22(composer, classical: serif))
                        .fontWeight(.semibold)
                        .clioOnLight(.focus)
                        .environment(\.clioOnFocusPlate, tvFocused("composer"))
                        .contentShape(.rect)
                }
                .clioPressWordStyle()
                #if os(tvOS)
                .modifier(ClioTVRowFocus(id: "composer", binding: $tvFocus))
                #endif
                .accessibilityHint(Text(String(localized: "Shows this person's songs")))
            }
            if !info.artist.isEmpty {
                if canMix {
                    // Zune's Mixview: the artist's name opens their circle.
                    Button { showMix = true } label: {
                        HStack(spacing: 6) {
                            Text(info.artist)
                                .font(ClioType.row22(info.artist, classical: serif))
                                .fontWeight(.semibold)
                            Image(systemName: "circle.hexagongrid")
                                .font(ClioType.note13())
                                .accessibilityHidden(true)
                        }
                        .clioOnLight(.focus)
                        .environment(\.clioOnFocusPlate, tvFocused("artist"))
                        .contentShape(.rect)
                    }
                    .clioPressWordStyle()
                    #if os(tvOS)
                    .modifier(ClioTVRowFocus(id: "artist", binding: $tvFocus))
                    #endif
                    .accessibilityIdentifier("clio.mixArtist")
                    .matchedTransitionSource(id: "artist", in: mixNamespace)
                    .accessibilityHint(Text(String(localized: "Shows similar artists")))
                } else {
                    Button { openName(info.artist, composer: false) } label: {
                        Text(info.artist)
                            .font(ClioType.row22(info.artist, classical: serif))
                            .fontWeight(composer == nil ? .semibold : .regular)
                            .clioOnLight(composer == nil ? .focus : .secondary)
                            .environment(\.clioOnFocusPlate, tvFocused("artist"))
                            .contentShape(.rect)
                    }
                    .clioPressWordStyle()
                    #if os(tvOS)
                    .modifier(ClioTVRowFocus(id: "artist", binding: $tvFocus))
                    #endif
                    .accessibilityHint(Text(String(localized: "Shows this person's songs")))
                }
            }
            if composer == nil, !info.album.isEmpty,
               info.album.trimmingCharacters(in: .whitespacesAndNewlines)
                   .caseInsensitiveCompare(info.artist.trimmingCharacters(in: .whitespacesAndNewlines)) != .orderedSame {
                #if PUBLIC_EDITION
                Text(info.album)
                    .font(ClioType.row22(info.album, classical: serif))
                    .clioOnLight(.secondary)
                    .environment(\.clioOnFocusPlate, tvFocused("album"))
                    .contentShape(.rect)
                #else
                Button { showBooklet = true } label: {
                    Text(info.album)
                        .font(ClioType.row22(info.album, classical: serif))
                        .clioOnLight(.secondary)
                        .environment(\.clioOnFocusPlate, tvFocused("album"))
                        .contentShape(.rect)
                }
                .clioPressWordStyle()
                #if os(tvOS)
                .modifier(ClioTVRowFocus(id: "album", binding: $tvFocus))
                #endif
                .accessibilityHint(Text(String(localized: "Booklet")))
                #endif
            }
        }
        .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func openName(_ name: String, composer: Bool) {
        // The song that comes with ClioPod has no others beside it in the library.
        #if !PUBLIC_EDITION
        if playback.currentSong?.id == ClioCarol.id { return showBooklet = true }
        #endif
        runtime.libraryJump = ClioLibraryJump(name: name, composer: composer)
        runtime.route = .library
        runtime.showNowPlaying = false
    }

    /// A classical movement shows its work above the movement name.
    private func titleBlock(_ info: NowPlayingInfo) -> some View {
        let badges = [info.hasLossless ? String(localized: "Lossless") : nil,
                      info.hasDolbyAtmos ? String(localized: "Dolby Atmos") : nil].compactMap { $0 }
        let classical = info.classicalInfo
        let title = classical?.work ?? info.title
        let serif = info.isClassical
        return VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(ClioType.largeRow30(title, classical: serif))
                .clioOnLight(.focus)
                .lineLimit(2)
                .minimumScaleFactor(0.8)
                // Dimmed while the card is being made (F4).
                .opacity(passTitleOpacity)
                .animation(ClioMotion.animation(reduceMotion: reduceMotion, duration: 0.15),
                           value: passTitleOpacity)
                // Touch and hold the title to pass the song (Pass, 2026-12-20).
                .clioPassTitleGesture()
                // Below the title, so it never covers the progress bar above
                // it; anchored on the whole row so it sits centred. Only on
                // the cover page: the outgoing page must not carry it onto
                // lyrics or up next while they fade in.
                .frame(maxWidth: .infinity, alignment: .leading)
                #if !PUBLIC_EDITION
                .popoverTip(pageKind == .cover ? ClioTips.nowPlaying.currentTip as? ClioPassTitleTip : nil,
                            arrowEdge: .top)
                #endif
                .tipViewStyle(ClioTipStyle())
                .accessibilityIdentifier("clio.title")
            if let line = classical.flatMap(ClioClassicalText.movementLine) {
                Text(line)
                    .font(ClioType.body17(line, classical: serif))
                    .clioOnLight(.secondary)
                    .lineLimit(2)
            }
            if !badges.isEmpty {
                Text(badges.joined(separator: "  "))
                    .font(ClioType.note13())
                    .clioOnLight(.glow)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Own workouts started in ClioPod's Fitness screen only.
    private var ownWorkoutLine: some View {
        let kind: String = switch runtime.fitness.workoutKind {
        case .walk: String(localized: "walk")
        case .run: String(localized: "run")
        case nil: String(localized: "workout")
        }
        return HStack(spacing: 4) {
            Text(kind)
            Text(ClioTime.playback(runtime.fitness.elapsed)).monospacedDigit()
        }
        .font(ClioType.note13())
        .clioOnLight(.glow)
    }

    private func progress(_ info: NowPlayingInfo) -> some View {
        let duration = max(0, info.duration)
        return VStack(spacing: 0) {
            // Redrawn with the display while playing, so the thumb glides.
            TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !info.isPlaying || seekPreview != nil)) { tick in
                let fraction = seekPreview ?? seekTarget ?? playedFraction(info, at: tick.date)
                ClioProgressBar(fraction: fraction, isDragging: scrubbing)
            }
            .frame(height: ClioLayout.lineTouch)
            .contentShape(Rectangle())
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { progressWidth = max(1, $0) }
            .clioHorizontal()
            .clioSlideArea()
            #if !os(tvOS)
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .local)
                .updating($scrubbing) { _, active, _ in active = true }
                .onChanged { v in
                    guard v.startLocation.x > 24 - ClioLayout.margin, duration > 0 else { return }
                    let from = scrubFrom ?? (seekTarget ?? playedFraction(info, at: .now))
                    scrubFrom = from
                    // Past either end the thumb gives a little, then stops.
                    let raw = from + v.translation.width / progressWidth
                    let held = min(1, max(0, raw))
                    let over = ClioGesture.rubberBand((raw - held) * progressWidth, limit: 16)
                    seekPreview = held + over / progressWidth
                }
                .onEnded { _ in
                    defer { scrubFrom = nil; seekPreview = nil }
                    guard let preview = seekPreview, duration > 0 else { return }
                    let target = min(1, max(0, preview))
                    seekTarget = target
                    playback.seek(to: target * duration)
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        if seekTarget == target { seekTarget = nil }
                    }
                })
            #endif
            .onChange(of: scrubbing) { _, active in
                if !active { scrubFrom = nil; seekPreview = nil }
            }
            .onChange(of: playback.elapsedForDisplay(at: .now).rounded()) {
                // Playback has caught up with the seek: follow it again.
                if let target = seekTarget, abs(playedFraction(info, at: .now) - target) * duration < 1.5 {
                    seekTarget = nil
                }
            }
            TimelineView(.periodic(from: .now, by: 1)) { tick in
                let shown = seekPreview ?? seekTarget
                let elapsed = shown.map { min(1, max(0, $0)) * duration } ?? playback.elapsedForDisplay(at: tick.date)
                HStack {
                    Text(ClioTime.playback(elapsed))
                    Spacer()
                    Text("−" + ClioTime.playback(max(0, duration - elapsed)))
                }
                .font(ClioType.note13())
                .clioOnLight(.glow)
                .monospacedDigit()
            }
            .padding(.top, ClioLayout.lineLabelGap)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(String(localized: "Playback position")))
        .accessibilityValue(Text(ClioTime.playback(playback.elapsedForDisplay(at: .now))))
        .accessibilityAdjustableAction { direction in
            guard duration > 0 else { return }
            let step: Double = direction == .increment ? 15 : -15
            playback.seek(to: max(0, min(duration, playback.elapsedForDisplay(at: .now) + step)))
        }
    }

    private func tagRadioSong() {
        Task {
            guard let outcome = await runtime.radio.tagCurrentSong() else { return }
            switch outcome {
            case let .added(song):
                runtime.toast = String(format: String(localized: "Tagged “%@” by %@."), song.title, song.artist)
            case let .alreadyTagged(song):
                runtime.toast = String(format: String(localized: "“%@” is already in Tagged songs."), song.title)
            case .notRecognised:
                runtime.toast = String(localized: "Couldn't tell what's playing. Try again once the song has played a little longer.")
            }
        }
    }

    /// On up next, a leftward drag that starts on the list removes a song
    /// (F9b); only rightward drags there go back a page.
    private func isRowSwipe(_ value: ClioHorizontalPan.Value) -> Bool {
        // Vertical lyrics move sideways themselves.
        if twoUp, !onTable, shownRightPage == .lyrics, verticalLyrics != nil,
           value.startLocation.x > screenWidth / 2, value.startLocation.y > 70 { return true }
        return (twoUp ? shownRightPage : pageKind) == .upNext && playback.upNextEditing == .available
            && value.translation.width < 0 && value.startLocation.y > headerBottom
    }

    /// Keeps this second as a moment (J3); the words say where it went.
    private func saveMoment() {
        Task {
            guard let moment = await runtime.saveMoment(lyrics: syncedLyrics) else { return }
            let name = ClioMomentText.cellName(moment.cell)
            withAnimation(ClioMotion.animation(reduceMotion: reduceMotion)) { savedMoment = name }
            savedMomentCount += 1
            #if canImport(UIKit)
            UIAccessibility.post(notification: .announcement,
                                 argument: String(localized: "Kept as \(ClioMomentText.name(moment)), in QuickPlay."))
            #endif
            let count = savedMomentCount
            try? await Task.sleep(for: .seconds(2.4))
            guard count == savedMomentCount else { return }
            withAnimation(ClioMotion.animation(reduceMotion: reduceMotion)) { savedMoment = nil }
        }
    }

    /// The title dims while the share card is being made (iPhone only).
    private var passTitleOpacity: Double {
        #if os(iOS)
        ClioPassComposer.shared.busy ? 0.5 : 1
        #else
        1
        #endif
    }

    private var repeatLabel: String {
        switch playback.repeatMode {
        case .off: String(localized: "repeat")
        case .all: String(localized: "repeat all")
        case .one: String(localized: "repeat one")
        }
    }

}

/// A cover on its way out keeps showing its own song.
private struct ClioLeavingCover {
    let info: NowPlayingInfo
    let image: ClioImage?
    let artwork: Artwork?
}

/// Now Playing without a song. The words come only once it is sure: music that
/// was asked for, or that the player loses for an instant, never meets them.
private struct ClioNothingPlaying: View {
    /// Music was asked for and is on its way.
    var waiting: Bool
    /// Why the last play failed, in the system's words.
    var reason: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sure = false

    var body: some View {
        VStack(spacing: 16) {
            Spacer()
            if !waiting, let reason {
                Text(String(localized: "Couldn't play this."))
                    .font(ClioType.row22())
                    .clioOnLight(.glow)
                Text(reason)
                    .font(ClioType.secondary15(reason))
                    .clioOnLight(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, ClioLayout.margin)
                if reason == PlayerAccountStrings.noAccess {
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
                }
            } else if sure {
                Text(waiting ? String(localized: "Loading…") : String(localized: "Nothing playing"))
                    .font(ClioType.row22())
                    .clioOnLight(.glow)
                    .contentTransition(.opacity)
                    .transition(.opacity)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .task(id: waiting) {
            guard !sure else { return }
            try? await Task.sleep(for: .milliseconds(waiting ? 1500 : 600))
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? ClioMotion.reduced : ClioMotion.fade) { sure = true }
        }
    }
}

/// Cover: embedded artwork, downloaded URL artwork, or the gradient stand-in.
/// 12 pt corners, never circular, no border.
struct ClioNowPlayingCover: View {
    let info: NowPlayingInfo
    let localArtwork: ClioImage?
    var artwork: Artwork? = nil
    let seed: String
    var radius: CGFloat = ClioLayout.coverLargeRadius

    var body: some View {
        Group {
            if let localArtwork {
                Color.clear.overlay {
                    Image(clioImage: localArtwork).resizable().scaledToFill()
                }
            } else if let artwork {
                // Library artwork has a musicKit:// URL only the system can draw.
                GeometryReader { geo in
                    ArtworkImage(artwork, width: geo.size.width, height: geo.size.height)
                }
            } else if let url = info.artworkURL, url.scheme?.hasPrefix("http") == true {
                AsyncImage(url: url) { phase in
                    if let image = phase.image {
                        image.resizable().aspectRatio(contentMode: .fill)
                    } else {
                        ClioCoverView(seed: seed, cornerRadius: ClioLayout.coverLargeRadius)
                    }
                }
            } else {
                ClioCoverView(seed: seed, cornerRadius: ClioLayout.coverLargeRadius)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .accessibilityLabel(Text(info.title))
    }
}

/// The AirPlay corner control. A tap opens the system's own audio output
/// menu, the same popup Control Center shows, anchored to the button: the
/// glass circle and glyph are ClioPod's, the touch goes to the system's
/// `AVRoutePickerView` laid over them with its own drawing hidden. No sheet
/// of ClioPod's in between, so output names, battery levels and HomePods are
/// always the system's.
/// Standard toolbar button that triggers the system AirPlay route picker,
/// so iOS 27's vertical bar on iPhone Duo groups it cleanly inside the bar
/// capsule instead of floating a custom UIViewRepresentable beside it.
extension View {
    /// The presentation handles the drag. VoiceOver and the visible affordance
    /// always dismiss the same layer.
    func clioGrabber(top: CGFloat? = nil, color: Color = .white, onClose: @escaping () -> Void) -> some View {
        overlay(alignment: .top) {
            ClioGrabber(top: top, color: color, onClose: onClose)
        }
        .accessibilityAction(.escape) { onClose() }
    }
}

/// The grabber of a screen that rises from below and is pulled down to close
/// (F8, 2026-12-21): the only thing at its top. Touches pass through to the
/// pull; VoiceOver reads it as a Close button. `top` is its centre's distance
/// from the screen's top edge (nil: 9 pt under the top safe area, as Music).
struct ClioGrabber: View {
    var top: CGFloat? = nil
    /// White on ClioPod's light; a Booklet page passes its ink.
    var color: Color = .white
    var onClose: () -> Void

    var body: some View {
        #if canImport(UIKit)
        let safeTop = (UIApplication.shared.connectedScenes.first as? UIWindowScene)?
            .keyWindow?.safeAreaInsets.top ?? 20
        #elseif os(macOS)
        let safeTop: CGFloat = 52
        #else
        let safeTop: CGFloat = 60
        #endif
        Capsule()
            .fill(color.opacity(0.45))
            .frame(width: 36, height: 5)
            // A target VoiceOver can find; touches still go to the pull.
            .frame(width: 88, height: 24)
            .padding(.top, (top ?? safeTop + 9) - 12)
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .accessibilityElement()
            .accessibilityLabel(Text(String(localized: "Close")))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { onClose() }
    }
}

/// The audio output as a word, named like the system names it ("iPhone",
/// "AirPods Pro"); tapping it opens the system's output picker (F8).
struct ClioOutputToggle: View {
    @State private var route = ClioOutputRoute.shared

    var body: some View {
        ClioTextToggle(title: route.name, keepsCase: true) {
            ClioAirPlayTrigger.present()
        }
        .accessibilityLabel(Text(String(localized: "Output: \(route.name)")))
        .onAppear { route.refresh() }
    }
}

/// The current audio output's name, kept up to date as routes change.
@MainActor
@Observable
final class ClioOutputRoute {
    static let shared = ClioOutputRoute()
    private(set) var name: String = ClioOutputRoute.defaultName

    private init() {
        #if os(iOS)
        NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification,
                                               object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { ClioOutputRoute.shared.refresh() }
        }
        #endif
        refresh()
    }

    private static var defaultName: String {
        #if os(iOS)
        UIDevice.current.model
        #elseif os(tvOS)
        "Apple TV"
        #else
        "Mac"
        #endif
    }

    func refresh() {
        #if os(iOS)
        // The phone's own speaker is named after the phone, as Music does.
        if let output = AVAudioSession.sharedInstance().currentRoute.outputs.first,
           output.portType != .builtInSpeaker, output.portType != .builtInReceiver {
            name = output.portName
        } else {
            name = Self.defaultName
        }
        #else
        name = Self.defaultName
        #endif
    }
}

/// A line of words that wraps onto the next line, left aligned, instead of
/// truncating.
struct ClioWrapRow: Layout {
    var spacing: CGFloat = 16
    var lineSpacing: CGFloat = 0

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let width = rows.map { $0.width }.max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + lineSpacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: proposal.width ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for (index, size) in row.items {
                subviews[index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + lineSpacing
        }
    }

    private struct Row { var items: [(Int, CGSize)] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var row = Row()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let needed = row.items.isEmpty ? size.width : row.width + spacing + size.width
            if !row.items.isEmpty, needed > width {
                rows.append(row)
                row = Row()
            }
            row.width = row.items.isEmpty ? size.width : row.width + spacing + size.width
            row.height = max(row.height, size.height)
            row.items.append((index, size))
        }
        if !row.items.isEmpty { rows.append(row) }
        return rows
    }
}

extension ClioRuntime {
    /// The light of the song's cover: Now Playing's backdrop and the mini
    /// player's line both use it. Sampled once per track (cached); with no
    /// cover, a light seeded from the song's names.
    func coverLight(for info: NowPlayingInfo) async -> (palette: ClioLightPalette, sourceID: String) {
        let seed = ClioArtwork.seed(title: info.title, artist: info.artist, album: info.album)
        let trackID: String = {
            if let song = playback.currentSong, !song.id.isEmpty { return song.id }
            return "track:\(seed)"
        }()
        var palette: ClioLightPalette?
        if let local = playback.localArtwork {
            palette = ClioLightSampler.palette(from: local, cacheKey: trackID)
        }
        if palette == nil, let url = info.artworkURL, url.scheme?.hasPrefix("http") == true,
           let (data, _) = try? await URLSession.shared.data(from: url) {
            palette = ClioLightSampler.palette(from: data, cacheKey: trackID)
        }
        if palette == nil { palette = systemArtworkPalette(trackID: trackID) }
        if let palette { return (palette, trackID) }
        return (ClioLightSampler.palette(seed: seed, cacheKey: seed), "track:\(seed)")
    }
}

struct ClioToolbarOutputButton: View {
    var body: some View {
        Button {
            ClioAirPlayTrigger.present()
        } label: {
            Label(String(localized: "AirPlay"), systemImage: "airplayaudio")
        }
    }
}

#if canImport(UIKit)
@MainActor
private enum ClioAirPlayTrigger {
    private static let picker = AVRoutePickerView(frame: .zero)

    static func present() {
        picker.prioritizesVideoDevices = false
        if let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows)
            .first(where: \.isKeyWindow),
           picker.superview !== window {
            picker.removeFromSuperview()
            picker.isHidden = true
            window.addSubview(picker)
        }
        for subview in picker.subviews {
            if let button = subview as? UIButton {
                button.sendActions(for: .touchUpInside)
                return
            }
        }
    }
}
#else
@MainActor
private enum ClioAirPlayTrigger {
    static func present() {}
}
#endif

struct ClioGlassOutputButton: View {
    var body: some View {
        ZStack {
            Image(systemName: "airplayaudio")
                .font(ClioType.icon)
                .clioGlassGlyph()
                .accessibilityHidden(true)
            ClioRoutePickerView()
        }
        .frame(width: ClioLayout.cornerControlSize, height: ClioLayout.cornerControlSize)
        .contentShape(.circle)
        .glassEffect(.regular, in: .circle)
        .environment(\.colorScheme, .dark)
        #if os(iOS)
        .hoverEffect(.lift)
        #endif
    }
}

#if canImport(UIKit)
struct ClioRoutePickerView: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        // Drawn by ClioGlassOutputButton underneath; the picker only takes the tap.
        view.tintColor = .clear
        view.activeTintColor = .clear
        view.prioritizesVideoDevices = false
        return view
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}
#else
struct ClioRoutePickerView: View {
    var body: some View { EmptyView() }
}
#endif

enum ClioTime {
    /// "1:46" (minutes, seconds). Hours appear only when needed.
    static func playback(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%d:%02d", m, s)
    }
}

/// Volume: the same line as progress, drawn by the system volume view so the
/// person sets the volume with their own finger; ClioPod never sets it.
/// The simulator has no system volume slider, so it shows a still stand-in.
#if canImport(UIKit)
struct ClioSystemVolumeView: UIViewRepresentable {
    /// MPVolumeView puts its slider at the top of its bounds and insets it;
    /// this one spans the full width and sits in the middle, where the
    /// progress line is drawn.
    final class Centered: MPVolumeView {
        override func volumeSliderRect(forBounds bounds: CGRect) -> CGRect {
            let r = super.volumeSliderRect(forBounds: bounds)
            return CGRect(x: bounds.minX, y: bounds.midY - r.height / 2, width: bounds.width, height: r.height)
        }
    }

    func makeUIView(context: Context) -> MPVolumeView {
        let view = Centered(frame: .zero)
        view.setMinimumVolumeSliderImage(Self.line(UIColor.white), for: .normal)
        view.setMaximumVolumeSliderImage(Self.line(UIColor.white.withAlphaComponent(0.32)), for: .normal)
        view.setVolumeThumbImage(Self.thumb(), for: .normal)
        view.setVolumeThumbImage(Self.thumb(), for: .highlighted)
        return view
    }

    func updateUIView(_ uiView: MPVolumeView, context: Context) {}

    private static func line(_ color: UIColor) -> UIImage {
        let size = CGSize(width: 4, height: 2)
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            color.setFill()
            UIBezierPath(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 1).fill()
        }
        return image.resizableImage(withCapInsets: UIEdgeInsets(top: 0, left: 1, bottom: 0, right: 1))
    }

    private static func thumb() -> UIImage {
        let side = ClioProgressBar.thumbSize
        let pad: CGFloat = 4
        let size = CGSize(width: side + pad * 2, height: side + pad * 2)
        return UIGraphicsImageRenderer(size: size).image { ctx in
            ctx.cgContext.setShadow(offset: CGSize(width: 0, height: 1), blur: 2,
                                    color: UIColor.black.withAlphaComponent(0.18).cgColor)
            UIColor.white.setFill()
            UIBezierPath(ovalIn: CGRect(x: pad, y: pad, width: side, height: side)).fill()
        }
    }
}
#else
/// The Mac and Apple TV set their volume with the system's own keys.
struct ClioSystemVolumeView: View {
    var body: some View { EmptyView() }
}
#endif

/// Rotates the right-hand lyrics page from the fold edge as a hinged device
/// opens. Flat when there is no hinge; fades in under Reduce Motion.
private struct ClioHingeFlipModifier: ViewModifier {
    let angle: Angle?
    /// The page's edge at the fold: it turns on that edge.
    var foldEdge: HorizontalEdge = .leading
    let reduceMotion: Bool

    /// Flat from 90°: a device held open like a book (90°–130°) shows the
    /// whole page, nothing turned away (Tech Talk 111463: content stays
    /// visible when partly folded).
    private var openFraction: Double {
        guard let angle else { return 1 }
        return min(1, max(0, (angle.degrees - 15) / 75))
    }

    func body(content: Content) -> some View {
        if angle == nil {
            content
        } else if reduceMotion {
            content
                .opacity(openFraction)
                .animation(.easeOut(duration: 0.2), value: openFraction)
        } else {
            content
                .rotation3DEffect(.degrees((1 - openFraction) * (foldEdge == .leading ? -75 : 75)),
                                  axis: (x: 0, y: 1, z: 0),
                                  anchor: foldEdge == .leading ? .leading : .trailing,
                                  perspective: 0.5)
                .opacity(0.25 + 0.75 * openFraction)
        }
    }
}

// MARK: - Dedicated Radio Dial Face

/// Radio's center focal point in place of album artwork: large tabular FM
/// frequency numerals and a minimal linear dial scale with station markers when
/// the station's name gives its frequency, otherwise the name itself; then live
/// track/stream metadata.
private struct ClioRadioDialFace: View {
    let radio: PlayerRadio

    private var frequency: Double { radio.currentStation?.fmFrequency ?? 0 }

    private var stationFrequencies: [Double] {
        radio.state.dialStations.compactMap(\.fmFrequency)
    }

    private var technicalMeta: String? {
        guard let station = radio.currentStation else { return nil }
        var parts: [String] = []
        let codec = station.codec.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if !codec.isEmpty, codec != "UNKNOWN" { parts.append(codec) }
        if station.bitrate > 0 { parts.append("\(station.bitrate) kbps") }
        return parts.isEmpty ? nil : parts.joined(separator: "  ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer(minLength: 12)
            if frequency > 0 {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(String(format: "%.1f", frequency))
                    .font(ClioType.numerals(size: 86))
                    .tracking(ClioType.numberTracking(86))
                    .monospacedDigit()
                    .clioOnLight(.focus)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .contentTransition(.numericText())
                Text("MHz")
                    .font(ClioType.row22())
                    .clioOnLight(.glow)
            }
            dialScale
                .frame(height: 44)
                .padding(.top, 16)
            } else if let name = radio.currentStation?.name {
                Text(name)
                    .font(ClioType.title48(name))
                    .clioOnLight(.focus)
                    .lineLimit(3)
                    .minimumScaleFactor(0.6)
            }
            if let song = radio.song, !song.title.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text(song.title)
                        .font(ClioType.row22(song.title))
                        .clioOnLight(.focus)
                        .lineLimit(2)
                    if !song.artist.isEmpty {
                        Text(song.artist)
                            .font(ClioType.secondary15(song.artist))
                            .clioOnLight(.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(.top, 20)
            } else if let meta = technicalMeta {
                Text(meta)
                    .font(ClioType.note13())
                    .clioOnLight(.glow)
                    .padding(.top, 18)
            }
            Spacer(minLength: 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    /// Minimal linear FM scale centered on the active frequency (±3.0 MHz window).
    private var dialScale: some View {
        Canvas { ctx, size in
            let span: Double = 6.0 // ±3.0 MHz visible across width
            let centerX = size.width / 2
            let pxPerMHz = size.width / span
            let minTick = Int(floor((frequency - span / 2) * 5))
            let maxTick = Int(ceil((frequency + span / 2) * 5))

            for tick in minTick...maxTick {
                let f = Double(tick) / 5.0
                guard f >= 87.0 && f <= 108.5 else { continue }
                let x = centerX + (f - frequency) * pxPerMHz
                guard x >= 0 && x <= size.width else { continue }
                let edgeFade = min(1, min(x, size.width - x) / 28)
                let isMajor = tick % 5 == 0
                let tickH: CGFloat = isMajor ? 18 : 9
                let yBottom = size.height - 6
                let path = Path { p in
                    p.move(to: CGPoint(x: x, y: yBottom - tickH))
                    p.addLine(to: CGPoint(x: x, y: yBottom))
                }
                ctx.stroke(path, with: .color(.white.opacity((isMajor ? 0.52 : 0.24) * edgeFade)), lineWidth: 1)
            }

            // Station signal dots above the scale.
            for sf in stationFrequencies {
                let x = centerX + (sf - frequency) * pxPerMHz
                guard x >= 6 && x <= size.width - 6 else { continue }
                let edgeFade = min(1, min(x, size.width - x) / 24)
                let active = abs(sf - frequency) < 0.06
                let r: CGFloat = active ? 3.0 : 2.0
                let dot = Path(ellipseIn: CGRect(x: x - r, y: 8 - r, width: r * 2, height: r * 2))
                ctx.fill(dot, with: .color(.white.opacity((active ? 0.95 : 0.45) * edgeFade)))
            }

            // Center needle.
            let needle = Path { p in
                p.move(to: CGPoint(x: centerX, y: 14))
                p.addLine(to: CGPoint(x: centerX, y: size.height - 2))
            }
            ctx.stroke(needle, with: .color(.white.opacity(0.95)), lineWidth: 1.5)
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Single-line Cover Lyrics Ticker (Marquee)

/// One-line synced lyric ticker tucked between the cover and the progress bar.
/// Lines rise smoothly on change; if a single line is wider than the available
/// measure, it glides horizontally like a quiet marquee with soft edge fades.
private struct ClioCoverLyricMarquee: View {
    let runtime: ClioRuntime
    let lyrics: TimedLyrics
    let paused: Bool
    let openLyrics: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var currentIndex = -1
    @State private var lineStart = Date()

    var body: some View {
        let text = Self.lineText(lyrics, at: currentIndex)
        Button(action: openLyrics) {
            ZStack(alignment: .leading) {
                if let text {
                    MarqueeLine(text: text,
                                lineID: currentIndex,
                                startedAt: lineStart,
                                paused: paused || reduceMotion)
                        .id(currentIndex)
                        .transition(reduceMotion ? .opacity : .asymmetric(
                            insertion: .move(edge: .bottom).combined(with: .opacity),
                            removal: .move(edge: .top).combined(with: .opacity)))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: 24)
            .clipped()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(reduceMotion ? ClioMotion.reduced : ClioMotion.readingLine, value: currentIndex)
        .accessibilityLabel(Text(text ?? String(localized: "lyrics")))
        .accessibilityHint(Text(String(localized: "Shows all the lyrics.")))
        .task(id: lyrics) {
            while !Task.isCancelled {
                let t = runtime.playback.elapsedForDisplay(at: Date()) + 0.15
                let idx = lyrics.index(at: t)
                if idx != currentIndex {
                    currentIndex = idx
                    lineStart = Date()
                }
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
    }

    private static func lineText(_ lyrics: TimedLyrics, at index: Int) -> String? {
        guard lyrics.lines.indices.contains(index) else { return nil }
        let s = lyrics.lines[index].text.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    private struct MarqueeLine: View {
        let text: String
        let lineID: Int
        let startedAt: Date
        let paused: Bool

        @State private var containerWidth: CGFloat = 0
        @State private var textWidth: CGFloat = 0

        private var overflow: CGFloat { max(0, textWidth - containerWidth) }

        var body: some View {
            // Color.clear takes only the parent's proposed width so `.fixedSize`
            // inside the overlay can never blow out the enclosing VStack width.
            Color.clear
                .frame(maxWidth: .infinity)
                .frame(height: 24)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { containerWidth = $0 }
                .overlay(alignment: .leading) {
                    TimelineView(.animation(minimumInterval: 1.0 / 30, paused: paused || overflow <= 2)) { ctx in
                        let offset = scrollOffset(at: ctx.date)
                        Text(text)
                            .font(ClioType.secondary15(text))
                            .clioOnLight(.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { textWidth = $0 }
                            .offset(x: -offset)
                    }
                }
                .clipped()
                .mask {
                    if overflow > 2 {
                        HStack(spacing: 0) {
                            LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
                                .frame(width: 10)
                            Color.black
                            LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                                .frame(width: 16)
                        }
                    } else {
                        Color.black
                    }
                }
        }

        private func scrollOffset(at now: Date) -> CGFloat {
            guard overflow > 2, !paused else { return 0 }
            let hold: TimeInterval = 0.8
            let speed: CGFloat = 42 // pt/s
            let elapsed = max(0, now.timeIntervalSince(startedAt) - hold)
            return min(overflow + 4, CGFloat(elapsed) * speed)
        }
    }
}

private struct ClioHingeReaderModifier: ViewModifier {
    let isEnabled: Bool
    @Binding var hingeAngle: Angle?

    @ViewBuilder func body(content: Content) -> some View {
        #if os(iOS)
        if #available(iOS 27.1, *) {
            content.onHingeChange(isEnabled: isEnabled) { _, newContext in
                // A closed Duo shows this on its outer screen, where nothing folds.
                hingeAngle = newContext.hinge.flatMap { $0.angle.degrees < 1 ? nil : $0.angle }
            }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

private struct ClioSlideAreas: PreferenceKey {
    static let defaultValue: [CGRect] = []
    static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) { value += nextValue() }
}

private extension View {
    /// Marks a control that slides sideways, so the page leaves it alone.
    func clioSlideArea() -> some View {
        background(GeometryReader { geo in
            Color.clear.preference(key: ClioSlideAreas.self, value: [geo.frame(in: .global)])
        })
    }
}

extension View {
    /// Touch and hold the title to pass the song: Pass exists on the iPhone.
    @ViewBuilder func clioPassTitleGesture() -> some View {
        #if os(iOS) && !PUBLIC_EDITION
        onLongPressGesture(minimumDuration: 0.45) {
            ClioPassTitleTip().invalidate(reason: .actionPerformed)
            ClioPassComposer.shared.composeNowPlaying()
        }
        .accessibilityAction(named: Text(String(localized: "Pass"))) {
            ClioPassComposer.shared.composeNowPlaying()
        }
        #else
        self
        #endif
    }

    /// Mixview rises full screen on the iPhone and tvOS; on the Mac it is a sheet.
    @ViewBuilder func clioMixCover<Content: View>(isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Content) -> some View {
        #if os(macOS)
        sheet(isPresented: isPresented, content: content)
        #else
        fullScreenCover(isPresented: isPresented, content: content)
        #endif
    }
}

extension ClioLightSampler {
    /// Cover light from the colours MusicKit ships with an artwork (its
    /// background and text colours), for covers that cannot be sampled as an
    /// image. Nil when the artwork carries no colours.
    static func palette(artwork: Artwork, cacheKey: String) -> ClioLightPalette? {
        let colors = [artwork.backgroundColor, artwork.primaryTextColor, artwork.secondaryTextColor,
                      artwork.tertiaryTextColor, artwork.quaternaryTextColor].compactMap { $0 }
        guard artwork.backgroundColor != nil else { return nil }
        let rgb = colors.compactMap { cg -> ClioRGB? in
            guard let c = cg.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil),
                  let p = c.components, p.count >= 3 else { return nil }
            return ClioRGB(red: Double(p[0]), green: Double(p[1]), blue: Double(p[2]))
        }
        guard !rgb.isEmpty else { return nil }
        return palette(dominants: rgb, cacheKey: cacheKey)
    }
}

extension ClioRuntime {
    /// Cover light from the system player's MusicKit artwork colours, for a
    /// streamed track whose cover MediaPlayer does not hand out as an image.
    func systemArtworkPalette(trackID: String) -> ClioLightPalette? {
        guard let artwork = systemArtwork else { return nil }
        return ClioLightSampler.palette(artwork: artwork, cacheKey: "artwork:" + trackID)
    }

    /// The current cover as MusicKit artwork: the system player's, or the
    /// library's while the song asked for is still on its way.
    var systemArtwork: Artwork? {
        guard playback.source == .account, let device = accounts.current as? DeviceMusicBackend else { return nil }
        if let song = playback.startingSong { return device.artwork(for: song) }
        return device.systemArtwork
    }
}
