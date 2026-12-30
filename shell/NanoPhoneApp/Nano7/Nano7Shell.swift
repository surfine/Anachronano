import NanoOnWatchCore
import Observation
import QuartzCore
import SwiftUI
import UIKit

enum Nano7SettingsRoute: Hashable {
    case account, watch, bodyColor, imported
    /// 外觀: nano 7 or ClioPod (使用者要求的擴充，非韌體).
    case face
    case importedSong(String)
    // The nano's own pages that make sense on an iPhone (docs: 日用 2).
    case general, about, dateTime, clockFace, worldClock, language
    // Settings › General › Wallpaper (guide p. 12), then one of them full screen.
    case wallpaper, wallpaperPreview(Int)
    // Settings › General › Accessibility, then VoiceOver (user guide ch.11 p.46–47;
    // shows the original's rows; a tap opens the iPhone's own Settings).
    case accessibility, voiceOver
    case music
    case worldRegion(slot: Int)
    case worldCity(slot: Int, region: String)
    // Settings › Radio (user guide 2015 p.31, p.33).
    case radio, radioRegions
    // Settings › Radio › Location (使用者要求的擴充，非韌體): country, then its states.
    case radioArea
    case radioAreaCountry(code: String)
    // Settings › Video (user guide 2015 p.27–28): Start Playing.
    case video, videoStartPlaying
    // Settings › Imported Videos (iPhone-only, like Imported Songs).
    case importedVideos
    // Settings › Photos (user guide 2015 p.38).
    case photos, photosTimePerSlide, photosTransitions
    // Settings › Bluetooth (user guide ch.12 p.50): current output route, AirPlay picker.
    case bluetooth
    // Settings › Combo Key (補充 2，使用者要求的擴充（非韌體）): headphones and press table.
    case comboKey
    case comboKeyHeadphone(String)
}

/// The native sheets the Settings rows open (only for what the system must show).
enum Nano7Sheet: String, Identifiable {
    /// Apple Music: library browsing and playlist editing (the earlier native screen).
    case playlists
    /// What syncs to the watch: music, voice memos, photos (the earlier native screen).
    case watchContent
    /// Podcasts: search Apple's directory and import OPML (no nano screen for this).
    case podcastSearch
    var id: String { rawValue }
}

/// Which nano 7 screen is up. The nano screen reads it; the Home button writes it.
@MainActor
@Observable
final class Nano7Router {
    enum App: Equatable {
        case music, settings, clock, radio, fitness
        case videos, podcasts, photos
        case audiobooks, voiceMemos

        var homeApp: PlayerHomeApp {
            switch self {
            case .music: .music
            case .settings: .settings
            case .clock: .clock
            case .radio: .radio
            case .fitness: .fitness
            case .videos: .videos
            case .podcasts: .podcasts
            case .photos: .photos
            case .audiobooks: .audiobooks
            case .voiceMemos: .voiceMemos
            }
        }
    }

    var openApp: App?
    /// The zoom between the open app's icon rect and the screen: the fixed point and
    /// the scale at the icon (Core `PlayerHomeLayout.launchZoom`).
    private(set) var openAnchor: UnitPoint = .center
    private(set) var openScale = (x: 1.0, y: 1.0)
    /// The Home screen's geometry for the current canvas (set by `Nano7Screen`).
    private(set) var homeLayout = PlayerHomeLayout(canvasHeight: 432)
    var homePage = 0
    var musicStack: [Nano7MusicRoute] = []
    var settingsStack: [Nano7SettingsRoute] = []
    /// Clock: the face is the root; stopwatch and timer are the next pages.
    var clockStack: [Nano7ClockRoute] = []
    /// Radio: the tuner (Now Playing) is the root; the Radio menu and its lists above it.
    var radioStack: [Nano7RadioRoute] = []
    var fitnessStack: [Nano7FitnessRoute] = []
    var videoStack: [Nano7VideoRoute] = []
    var podcastStack: [Nano7PodcastRoute] = []
    var photoStack: [Nano7PhotoRoute] = []
    /// Audiobooks: a podcast's screens, with books in them.
    var bookStack: [Nano7PodcastRoute] = []
    var memoStack: [Nano7MemoRoute] = []
    /// Settings › Reset Settings confirmation is up.
    var resetConfirm = false
    /// Jiggle mode on the Home screen (touch and hold an icon; Home ends it).
    var homeEditing = false
    var homeOrder: Nano7HomeOrder
    private(set) var hint: Nano7SwipeHint
    /// Swipe back in progress: the moving screen's offset, and whether it is the app's
    /// first screen (the Home screen shows behind it).
    var swipeOffset: Double = 0
    var swipeAtRoot = false
    private(set) var gate = Nano7TapGate()
    var sheet: Nano7Sheet?
    var importingFiles = false
    /// Videos: the Files picker for mp4, m4v and mov.
    var importingVideos = false
    @ObservationIgnored private var homeButton = Nano7HomeButton()
    @ObservationIgnored private var swipe = Nano7SwipeBack()

    init() {
        let d = UserDefaults.standard
        hint = Nano7SwipeHint(dismissed: d.bool(forKey: Nano7SwipeHint.defaultsKey))
        homeOrder = d.data(forKey: Nano7HomeOrder.defaultsKey)
            .flatMap { try? JSONDecoder().decode(Nano7HomeOrder.self, from: $0) } ?? Nano7HomeOrder()
        defer { if let openApp { placeAtIcon(openApp) } }
        #if DEBUG
        // Screenshot routes: -nano7Route music | musicSongs | musicArtists | nowPlaying |
        // musicGenres | musicComposers | musicCompilations | musicGeniusMixes | musicPlaylists |
        // settings | settingsAccount | settingsWatch | settingsColor | settingsImported | home2
        switch d.string(forKey: "nano7Route") {
        case "music": openApp = .music
        case "musicSongs": openApp = .music; musicStack = [.category(.songs)]
        case "musicArtists": openApp = .music; musicStack = [.category(.artists)]
        case "musicAlbums": openApp = .music; musicStack = [.category(.albums)]
        case "nowPlaying": openApp = .music; musicStack = [.nowPlaying]
        case "musicGenres": openApp = .music; musicStack = [.category(.genres)]
        case "musicComposers": openApp = .music; musicStack = [.category(.composers)]
        case "musicCompilations": openApp = .music; musicStack = [.category(.compilations)]
        case "musicGeniusMixes": openApp = .music; musicStack = [.category(.geniusMixes)]
        case "musicPlaylists": openApp = .music; musicStack = [.category(.playlists)]
        case "settings": openApp = .settings
        case "settingsAccount": openApp = .settings; settingsStack = [.account]
        case "settingsWatch": openApp = .settings; settingsStack = [.watch]
        case "settingsColor": openApp = .settings; settingsStack = [.bodyColor]
        case "settingsImported": openApp = .settings; settingsStack = [.imported]
        // Screenshot routes for the 2026-12-19 additions (使用者要求的擴充): Bluetooth,
        // Accessibility and VoiceOver.
        case "settingsBluetooth": openApp = .settings; settingsStack = [.bluetooth]
        case "settingsCombo": openApp = .settings; settingsStack = [.comboKey]
        case "settingsComboHeadphone": openApp = .settings; settingsStack = [.comboKey, .comboKeyHeadphone("demo-airpods-pro")]
        case "settingsAccessibility": openApp = .settings; settingsStack = [.general, .accessibility]
        case "settingsVoiceOver": openApp = .settings; settingsStack = [.general, .accessibility, .voiceOver]
        case "home2": homePage = 1
        case "clock": openApp = .clock
        case "stopwatch": openApp = .clock; clockStack = [.stopwatch]
        case "timer": openApp = .clock; clockStack = [.stopwatch, .timer]
        case "timerEnd": openApp = .clock; clockStack = [.stopwatch, .timer, .timerEnd]
        case "settingsGeneral": openApp = .settings; settingsStack = [.general]
        case "settingsAbout": openApp = .settings; settingsStack = [.general, .about]
        case "settingsDateTime": openApp = .settings; settingsStack = [.general, .dateTime]
        case "settingsClockFace": openApp = .settings; settingsStack = [.general, .dateTime, .clockFace]
        case "settingsWorldClock": openApp = .settings; settingsStack = [.general, .dateTime, .worldClock]
        case "settingsLanguage": openApp = .settings; settingsStack = [.general, .language]
        case "settingsMusic": openApp = .settings; settingsStack = [.music]
        case "settingsReset": openApp = .settings; resetConfirm = true
        case "radio": openApp = .radio
        case "radioMenu": openApp = .radio; radioStack = [.menu]
        case "radioLocal": openApp = .radio; radioStack = [.menu, .localStations]
        case "radioFavourites": openApp = .radio; radioStack = [.menu, .favourites]
        case "radioTagged": openApp = .radio; radioStack = [.menu, .tagged]
        case "radioRecent": openApp = .radio; radioStack = [.menu, .recent]
        case "settingsRadio": openApp = .settings; settingsStack = [.radio]
        case "settingsRadioRegions": openApp = .settings; settingsStack = [.radio, .radioRegions]
        case "settingsRadioArea": openApp = .settings; settingsStack = [.radio, .radioArea]
        case let r? where r.hasPrefix("settingsRadioArea:"):
            openApp = .settings
            settingsStack = [.radio, .radioArea, .radioAreaCountry(code: String(r.dropFirst("settingsRadioArea:".count)))]
        case "settingsPhotos": openApp = .settings; settingsStack = [.photos]
        case "settingsPhotosTime": openApp = .settings; settingsStack = [.photos, .photosTimePerSlide]
        case "settingsPhotosTransitions": openApp = .settings; settingsStack = [.photos, .photosTransitions]
        // Fitness: -nano7Route fitness | fitnessWalk | fitnessWalkTotals | fitnessRun | fitnessGoals |
        // fitnessCustom | fitnessMusic | fitnessStart | fitnessMyWorkouts | fitnessHistory | fitnessBests |
        // fitnessTotals | fitnessSettings | fitnessPersonal | fitnessWeight | fitnessDailyGoal | fitnessRunSettings |
        // fitnessSportKit | fitnessReset
        case "fitness": openApp = .fitness
        case "fitnessWalk": openApp = .fitness; fitnessStack = [.walk]
        case "fitnessWalkTotals": openApp = .fitness; fitnessStack = [.walk, .walkTotals]
        case "fitnessRun": openApp = .fitness; fitnessStack = [.run]
        case "fitnessGoals": openApp = .fitness; fitnessStack = [.run, .goals(.distance)]
        case "fitnessCustom": openApp = .fitness; fitnessStack = [.run, .goals(.time), .custom(.time)]
        case "fitnessMusic": openApp = .fitness; fitnessStack = [.run, .music(.custom(.basic, value: 0, unit: nil))]
        case "fitnessStart":
            openApp = .fitness
            fitnessStack = [.run, .confirm(.init(kind: .distance, value: 5, unit: .kilometres, templateID: "5k"), .shuffleSongs)]
        case "fitnessMyWorkouts": openApp = .fitness; fitnessStack = [.run, .myWorkouts]
        case "fitnessHistory": openApp = .fitness; fitnessStack = [.history]
        case "fitnessBests": openApp = .fitness; fitnessStack = [.history, .bests]
        case "fitnessTotals": openApp = .fitness; fitnessStack = [.history, .totals]
        case "fitnessSettings": openApp = .fitness; fitnessStack = [.settings]
        case "fitnessPersonal": openApp = .fitness; fitnessStack = [.settings, .personal]
        case "fitnessWeight": openApp = .fitness; fitnessStack = [.settings, .personal, .weight]
        case "fitnessDailyGoal": openApp = .fitness; fitnessStack = [.settings, .walkSettings, .dailyGoal]
        case "fitnessRunSettings": openApp = .fitness; fitnessStack = [.settings, .runSettings]
        case "fitnessSportKit": openApp = .fitness; fitnessStack = [.settings, .sportKit]
        case "fitnessReset": openApp = .fitness; fitnessStack = [.settings, .resetCalibration]
        // Media foundation: -nano7Route videos | podcasts | photos | photoAlbums | allPhotos |
        // photoViewer [-nano7PhotoIndex N]
        case "videos": openApp = .videos
        case "videoFilms": openApp = .videos; videoStack = [.category(.movie)]
        case "videoTV": openApp = .videos; videoStack = [.category(.tvShow)]
        case "videoMusicVideos": openApp = .videos; videoStack = [.category(.musicVideo)]
        case "videoChapters": openApp = .videos; videoStack = [.player, .chapterList]
        case "settingsVideo": openApp = .settings; settingsStack = [.video]
        case "settingsVideoStartPlaying": openApp = .settings; settingsStack = [.video, .videoStartPlaying]
        case "settingsImportedVideos": openApp = .settings; settingsStack = [.importedVideos]
        case "podcasts": openApp = .podcasts
        case "photos": openApp = .photos
        case "audiobooks": openApp = .audiobooks
        case "voiceMemos": openApp = .voiceMemos
        case "memoList": openApp = .voiceMemos; memoStack = [.list]
        case "memoPlayer": openApp = .voiceMemos; memoStack = [.list, .player("demo-memo-1")]
        case "memoLabels": openApp = .voiceMemos; memoStack = [.list, .player("demo-memo-1"), .labels("demo-memo-1")]
        case "settingsWallpaper": openApp = .settings; settingsStack = [.general, .wallpaper]
        case "settingsWallpaperPreview": openApp = .settings; settingsStack = [.general, .wallpaper, .wallpaperPreview(3)]
        case "photoAlbums": openApp = .photos; photoStack = [.albums]
        case "allPhotos": openApp = .photos; photoStack = [.grid(albumID: nil)]
        case "photoViewer":
            openApp = .photos
            photoStack = [.grid(albumID: nil), .photo(albumID: nil, index: d.integer(forKey: "nano7PhotoIndex"))]
        default: break
        }
        // `-nano7ImportOPML shows.opml`: the search sheet's OPML import on a Documents file.
        if let name = d.string(forKey: "nano7ImportOPML") {
            let url = URL.documentsDirectory.appending(path: name)
            Task { await PlayerPodcastModel.shared.importOPML(url) }
        }
        // `-nano7Hint YES` shows the hint over the opened route; otherwise screenshots skip it.
        if d.object(forKey: "nano7Route") != nil {
            hint = Nano7SwipeHint(dismissed: !d.bool(forKey: "nano7Hint"))
            if openApp != nil { _ = hint.appOpened() }
        }
        if d.bool(forKey: "nano7HomeEditing") { homeEditing = true }
        // `-nano7SwipeOffset 100`: a swipe back held at that offset, for screenshots.
        if let off = d.object(forKey: "nano7SwipeOffset") as? String, let v = Double(off) {
            swipeOffset = v
            swipeAtRoot = stackDepth == 0
        }
        #endif
    }

    var stackDepth: Int {
        switch openApp {
        case .music: musicStack.count
        case .settings: settingsStack.count
        case .clock: clockStack.count
        case .radio: radioStack.count
        case .fitness: fitnessStack.count
        case .videos: videoStack.count
        case .podcasts: podcastStack.count
        case .photos: photoStack.count
        case .audiobooks: bookStack.count
        case .voiceMemos: memoStack.count
        case nil: 0
        }
    }

    func open(_ app: App) {
        guard !homeEditing else { return }
        placeAtIcon(app)
        withAnimation(.nano7(Nano7Transitions.appOpen)) {
            emptyStacks()
            openApp = app
            _ = hint.appOpened()
        }
    }

    /// The Home page behind an app is the page of its icon, and the app zooms out of
    /// and back into that icon (Core `PlayerHomeLayout.launchZoom`).
    private func placeAtIcon(_ app: App) {
        let z = homeLayout.launchZoom(slot: homeOrder.slot(of: app.homeApp))
        homePage = z.page
        openAnchor = UnitPoint(x: z.anchorX, y: z.anchorY)
        openScale = (z.scaleX, z.scaleY)
    }

    func setCanvasHeight(_ h: Double) {
        guard homeLayout.canvasHeight != h else { return }
        homeLayout = PlayerHomeLayout(canvasHeight: h)
        if let openApp { placeAtIcon(openApp) }
    }

    func push(_ route: Nano7MusicRoute) {
        withAnimation(.nano7(Nano7Transitions.navigationPush)) { musicStack.append(route) }
    }

    func push(_ route: Nano7SettingsRoute) {
        withAnimation(.nano7(Nano7Transitions.navigationPush)) { settingsStack.append(route) }
    }

    func push(_ route: Nano7ClockRoute) {
        withAnimation(.nano7(Nano7Transitions.navigationPush)) { clockStack.append(route) }
    }

    func push(_ route: Nano7RadioRoute) {
        withAnimation(.nano7(Nano7Transitions.navigationPush)) { radioStack.append(route) }
    }

    /// The antenna button and a picked station: back to the tuner.
    func popToRadioTuner() {
        withAnimation(.nano7(Nano7Transitions.navigationPush)) { radioStack = [] }
    }

    func push(_ route: Nano7FitnessRoute) {
        withAnimation(.nano7(Nano7Transitions.navigationPush)) { fitnessStack.append(route) }
    }

    func push(_ route: Nano7VideoRoute) {
        withAnimation(.nano7(Nano7Transitions.navigationPush)) { videoStack.append(route) }
    }

    func push(_ route: Nano7PodcastRoute) {
        withAnimation(.nano7(Nano7Transitions.navigationPush)) { podcastStack.append(route) }
    }

    func pushBook(_ route: Nano7PodcastRoute) {
        withAnimation(.nano7(Nano7Transitions.navigationPush)) { bookStack.append(route) }
    }

    func push(_ route: Nano7MemoRoute) {
        withAnimation(.nano7(Nano7Transitions.navigationPush)) { memoStack.append(route) }
    }

    /// The microphone button over the memo list: back to the recording screen.
    func popToRecorder() {
        withAnimation(.nano7(Nano7Transitions.navigationPush)) { memoStack = [] }
    }

    private func emptyStacks() {
        musicStack = []
        settingsStack = []
        clockStack = []
        radioStack = []
        fitnessStack = []
        videoStack = []
        podcastStack = []
        photoStack = []
        bookStack = []
        memoStack = []
    }

    func push(_ route: Nano7PhotoRoute) {
        withAnimation(.nano7(Nano7Transitions.navigationPush)) { photoStack.append(route) }
    }

    /// Time On Wake: the clock face when the iPhone screen comes back.
    func showClockFace() {
        homeEditing = false
        resetConfirm = false
        placeAtIcon(.clock)
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            emptyStacks()
            openApp = .clock
        }
    }

    /// Reset Settings: the Home screen's icon order back to the firmware's.
    func resetHomeOrder() {
        homeOrder = Nano7HomeOrder()
        UserDefaults.standard.removeObject(forKey: Nano7HomeOrder.defaultsKey)
    }

    /// Back one level; from an app's first screen, to the Home screen.
    func back() {
        guard openApp != nil else { return }
        if stackDepth == 0 {
            goHome()
            return
        }
        withAnimation(.nano7(Nano7Transitions.navigationPush)) { popOne() }
    }

    private func popOne() {
        switch openApp {
        case .music: _ = musicStack.popLast()
        case .settings: _ = settingsStack.popLast()
        case .clock: _ = clockStack.popLast()
        case .radio: _ = radioStack.popLast()
        case .fitness: _ = fitnessStack.popLast()
        case .videos: _ = videoStack.popLast()
        case .podcasts: _ = podcastStack.popLast()
        case .photos: _ = photoStack.popLast()
        case .audiobooks: _ = bookStack.popLast()
        case .voiceMemos: _ = memoStack.popLast()
        case nil: break
        }
    }

    func goHome() {
        if homeEditing {
            homeEditing = false   // no transition (Core `Nano7Transitions.homeEditToggleAnimates`)
            return
        }
        guard openApp != nil else { return }
        hint.appClosed()
        withAnimation(.nano7(Nano7Transitions.appClose)) {
            openApp = nil
            emptyStacks()
        }
    }

    // MARK: 換外觀（使用者要求的擴充，非韌體）

    /// Now Playing shows its lyrics page; and it should open with it (the other face did).
    @ObservationIgnored var showsLyrics = false
    @ObservationIgnored var opensLyrics = false

    /// Puts a screen up at once, without motion: `app` nil is the Home screen.
    func land(on app: App?, _ fill: (Nano7Router) -> Void = { _ in }) {
        homeEditing = false
        resetConfirm = false
        sheet = nil
        swipeOffset = 0
        swipeAtRoot = false
        if let app { placeAtIcon(app) }
        emptyStacks()
        openApp = app
        fill(self)
    }

    func dismissHint() {
        hint.dismiss()
        UserDefaults.standard.set(true, forKey: Nano7SwipeHint.defaultsKey)
    }

    func moveIcon(_ app: PlayerHomeApp, toSlot slot: Int) {
        homeOrder.move(app, toSlot: slot)
        UserDefaults.standard.set(try? JSONEncoder().encode(homeOrder), forKey: Nano7HomeOrder.defaultsKey)
    }

    // MARK: Swipe back

    func swipeChanged(dx: Double, dy: Double) {
        guard !Nano7ControlDrag.isActive else { return }
        guard openApp != nil, !hint.isShowing else { return }
        let was = swipe.isTracking
        let offset = swipe.update(dx: dx, dy: dy)
        if swipe.isTracking, !was {
            gate.swipeBegan()
            swipeAtRoot = stackDepth == 0
        }
        if swipe.isTracking { swipeOffset = offset }
    }

    func swipeEnded(dx: Double, predictedDX: Double) {
        let tracking = swipe.isTracking
        let goBack = swipe.end(dx: dx, predictedDX: predictedDX)
        guard tracking else { return }
        gate.swipeEnded(at: CACurrentMediaTime())
        if goBack {
            if swipeAtRoot {
                hint.appClosed()
                // The app slides the rest of the way off; then the Home screen is clean.
                withAnimation(.nano7(Nano7Transitions.swipeBackFinish)) { swipeOffset = 240 } completion: { [self] in
                    var t = Transaction()
                    t.disablesAnimations = true
                    withTransaction(t) {
                        openApp = nil
                        emptyStacks()
                        swipeOffset = 0
                        swipeAtRoot = false
                    }
                }
            } else {
                withAnimation(.nano7(Nano7Transitions.swipeBackFinish)) { swipeOffset = 240 } completion: { [self] in
                    var t = Transaction()
                    t.disablesAnimations = true
                    withTransaction(t) {
                        popOne()
                        swipeOffset = 0
                    }
                }
            }
        } else {
            withAnimation(.nano7(Nano7Transitions.swipeBackSettle)) { swipeOffset = 0 } completion: { [self] in
                swipeAtRoot = false
            }
        }
    }

    var isSwiping: Bool { gate.isSwiping }

    /// A list row was released: runs its action unless a swipe took the touch.
    func tapRow(_ action: () -> Void) {
        guard gate.allowsTap(at: CACurrentMediaTime()) else { return }
        action()
    }

    // MARK: Home button

    func homeButtonDown() {
        homeButton.press(at: CACurrentMediaTime())
    }

    func homeButtonUp(hasNowPlaying: Bool, radio: Bool = false, podcast: Bool = false, book: Bool = false) {
        switch homeButton.release(at: CACurrentMediaTime(), hasNowPlaying: hasNowPlaying) {
        case .goHome: goHome()
        case .nowPlaying where book:
            homeEditing = false
            placeAtIcon(.audiobooks)
            withAnimation(.nano7(Nano7Transitions.appOpen)) {
                openApp = .audiobooks
                emptyStacks()
                bookStack = [.episodePlayer]
            }
        case .nowPlaying where podcast:
            // A podcast's Now Playing is in the Podcasts app (inferred: the nano opens the
            // Now Playing of what plays).
            homeEditing = false
            placeAtIcon(.podcasts)
            withAnimation(.nano7(Nano7Transitions.appOpen)) {
                openApp = .podcasts
                emptyStacks()
                podcastStack = [.episodePlayer]
            }
        case .nowPlaying where radio:
            // The radio's Now Playing is its tuner screen.
            homeEditing = false
            placeAtIcon(.radio)
            withAnimation(.nano7(Nano7Transitions.appOpen)) {
                openApp = .radio
                emptyStacks()
            }
        case .nowPlaying:
            homeEditing = false
            placeAtIcon(.music)
            withAnimation(.nano7(Nano7Transitions.appOpen)) {
                openApp = .music
                emptyStacks()
                musicStack = [.nowPlaying]
            }
        case .accessibilityShortcut, nil: break
        }
    }
}

/// The whole iPhone screen: the 3D nano 7 body (Nano7Body3D.swift) with the native
/// nano screen on its display and the round Home key on its glass. Under it, the bar
/// that switches the screen to the real firmware (`BodyFirmwareBar`); the other
/// iPhone-only features are rows in the nano's Settings. The iPhone status bar is
/// hidden with the public `.statusBarHidden()`.
struct Nano7Shell: View {
    let router: Nano7Router
    let playback: PlayerPlayback
    let accounts: MusicAccountModel
    let sync: PhoneSyncModel
    let imported: ImportedSongStore
    let clock: Nano7ClockModel
    let fitness: Nano7FitnessModel
    @AppStorage("nano7.body.color") private var bodyColorID = Nano7BodyColor.defaultID
    @State private var body3D = Nano7BodyModel()
    @State private var window: UIWindow?
    @State private var rimDrag: Nano7RimDrag?
    @Environment(\.displayScale) private var displayScale

    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        @Bindable var router = router
        GeometryReader { proxy in
            let insets = proxy.safeAreaInsets
            let full = CGSize(width: proxy.size.width + insets.leading + insets.trailing,
                              height: proxy.size.height + insets.top + insets.bottom)
            #if NANO_QEMU
            let bottom = BodyFirmwareBar.reserve(safeBottom: insets.bottom)
            #else
            let bottom = Double(insets.bottom)
            #endif
            #if NANO_QEMU
            let layout = BodyLayoutFit.nano7(screenSize: full, safeTop: Double(insets.top), safeBottom: bottom,
                                             displayScale: displayScale, realSize: BodyLook.shared.realSize)
            #else
            let layout = Nano7BodyLayout(screenSize: full, safeTop: insets.top, safeBottom: bottom,
                                         displayScale: displayScale)
            #endif
            let d = layout.displayFrame
            let front = body3D.showsNativeScreen
            ZStack(alignment: .topLeading) {
                Nano7BodySceneView(model: body3D, camera: Nano7BodyCamera(layout: layout, viewSize: full))
                    .frame(width: full.width, height: full.height)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                // The rim: drag to turn the body; the screen and the Home key are above it.
                Nano7BezelShape(layout: layout)
                    .fill(Color.clear)
                    .contentShape(Nano7BezelShape(layout: layout, whole: !front))
                    .frame(width: full.width, height: full.height)
                    .gesture(
                        DragGesture(minimumDistance: 6)
                            .onChanged { v in
                                if rimDrag == nil {
                                    rimDrag = Nano7RimDrag.classify(start: v.startLocation, translation: v.translation,
                                                                    display: d, canSwipeBack: front && !showsFirmware && router.openApp != nil)
                                }
                                switch rimDrag {
                                case .swipeBack:
                                    router.swipeChanged(dx: v.translation.width / layout.canvasScale,
                                                        dy: v.translation.height / layout.canvasScale)
                                default:
                                    body3D.dragChanged(dx: v.translation.width, dy: v.translation.height,
                                                       bodyWidth: layout.bodyFrame.width)
                                }
                            }
                            .onEnded { v in
                                if rimDrag == .swipeBack {
                                    router.swipeEnded(dx: v.translation.width / layout.canvasScale,
                                                      predictedDX: v.predictedEndTranslation.width / layout.canvasScale)
                                } else {
                                    body3D.dragEnded()
                                }
                                rimDrag = nil
                            }
                    )
                    .accessibilityHidden(true)
                Group {
                    #if NANO_QEMU
                    if showsFirmware {
                        BodyFirmwareScreen(face: .nano)
                    } else {
                        replica
                    }
                    #else
                    replica
                    #endif
                }
                    .frame(width: PlayerPhoneCanvas.canvasWidth, height: PlayerPhoneCanvas.originalHeight)
                    .clipShape(.rect)
                    .scaleEffect(layout.canvasScale, anchor: .topLeading)
                    .offset(x: d.minX, y: d.minY)
                    .opacity(front ? 1 : 0)
                    .allowsHitTesting(front)
                    .accessibilityHidden(!front)
                if front {
                    Nano7GlassGlare(tilt: body3D.tilt, size: d.size)
                        .offset(x: d.minX, y: d.minY)
                }
                Nano7HomeButtonView(router: router, playback: playback, diameter: layout.homeDiameter) {
                    body3D.homePressed = $0
                }
                    .position(layout.homeCentre)
                    .opacity(front ? 1 : 0)
                    .allowsHitTesting(front)
                #if NANO_QEMU
                if showsFirmware {
                    Nano7FirmwareKeys(layout: layout, model: body3D)
                        .allowsHitTesting(front || body3D.orbit.isDragging)
                } else if front {
                    Nano7BodyKeyLabels(layout: layout)
                }
                if BodyFirmware.shared.screenOnly && BodyFirmware.shared.runs(.nano) {
                    NanoScreenOnlyView(face: .nano, size: full, insets: insets)
                }
                BodyFirmwareBar(face: .nano)
                    .frame(width: full.width)
                    .position(x: full.width / 2, y: BodyFirmwareBar.centreY(screenHeight: full.height, safeBottom: insets.bottom))
                #else
                if front {
                    Nano7BodyKeyLabels(layout: layout)
                }
                #endif
            }
            .background { Nano7WindowReader { window = $0 } }
            .ignoresSafeArea()
            .onAppear {
                body3D.captureScreen = { [window] in Self.capture(window: window, rect: d) }
                #if DEBUG
                Nano7FrameCounter.shared.layout = ["displayX": d.minX, "displayY": d.minY, "displayW": d.width,
                                                   "displayH": d.height, "scale": layout.canvasScale,
                                                   "bodyX": layout.bodyFrame.minX, "bodyY": layout.bodyFrame.minY,
                                                   "bodyW": layout.bodyFrame.width, "bodyH": layout.bodyFrame.height,
                                                   "homeX": layout.homeCentre.x, "homeY": layout.homeCentre.y]
                Nano7FrameCounter.shared.startWriting()
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { body3D.captureForPose() }
                #endif
            }
            .onChange(of: d) { _, new in
                body3D.captureScreen = { Self.capture(window: window, rect: new) }
            }
            .onChange(of: window) { _, w in
                body3D.captureScreen = { Self.capture(window: w, rect: d) }
            }
        }
        .background(.black)
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .onChange(of: bodyColorID, initial: true) { _, id in body3D.color = Nano7BodyColor.named(id) }
        #if NANO_QEMU
        .onChange(of: BodyLook.shared.homeTick) { _, _ in body3D.returnHome() }
        .onAppear { [body3D] in
            BodyLook.shared.captureScreen = { [weak body3D] in
                body3D?.orbit.isFront == true ? body3D?.captureScreen?()?.cgImage : body3D?.scene.displayImage
            }
        }
        #endif
        .nano7ShakeToShuffle(playback: playback, accounts: accounts, imported: imported)
        .onChange(of: imported.library) { _, _ in
            Task { await sync.music.load() }
        }
        .onChange(of: scenePhase, initial: true) { old, phase in
            if phase == .active { body3D.start() } else { body3D.stop() }
            if phase == .active {
                // Settings › Date & Time › Time On Wake: back from the Lock Screen or
                // another app, the clock face first (the nano's wake from sleep).
                if old == .background, clock.settings.timeOnWake { router.showClockFace() }
                clock.becameActive()
            }
        }
        .sheet(item: $router.sheet) { sheet in
            switch sheet {
            case .playlists: MusicTabView(model: accounts)
            case .watchContent: IPodTab(model: sync)
            case .podcastSearch: Nano7PodcastSearchSheet(model: .shared)
            }
        }
        .sheet(isPresented: signInBinding) {
            if let popup = accounts.web?.player.signInPopup {
                NavigationStack {
                    SignInPopupView(webView: popup)
                        .ignoresSafeArea(edges: .bottom)
                        .navigationTitle("Apple Music")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("取消") { accounts.web?.player.signInPopup = nil }
                            }
                        }
                }
            }
        }
        .background {
            // A second importer on its own view: SwiftUI keeps one per view.
            Color.clear.fileImporter(isPresented: $router.importingVideos, allowedContentTypes: [.mpeg4Movie, .quickTimeMovie,
                                                                                             .init(filenameExtension: "m4v") ?? .movie],
                                     allowsMultipleSelection: true) { result in
                guard case let .success(urls) = result else { return }
                Task { await ImportedVideoStore.shared.importFiles(urls) }
            }
        }
        .fileImporter(isPresented: $router.importingFiles, allowedContentTypes: [.audio], allowsMultipleSelection: true) { result in
            guard case let .success(urls) = result else { return }
            Task {
                await imported.importFiles(urls)
                await sync.music.load()
            }
        }
    }

    private var replica: some View {
        Nano7Screen(router: router, playback: playback, accounts: accounts, sync: sync, imported: imported,
                    clock: clock, fitness: fitness, bodyColorID: $bodyColorID,
                    canvasHeight: PlayerPhoneCanvas.originalHeight)
            .id(clock.languageEpoch)
            .coordinateSpace(.named(Nano7MetalLight.space))
            .environment(\.nano7MetalVeiled, router.hint.isShowing)
    }

    private var showsFirmware: Bool {
        #if NANO_QEMU
        BodyFirmware.shared.isOn(.nano)
        #else
        false
        #endif
    }

    /// The native screen's pixels, once, for the 3D display while the body turns.
    private static func capture(window: UIWindow?, rect: CGRect) -> UIImage? {
        #if NANO_QEMU
        if BodyFirmware.shared.runs(.nano), NanoQEMUEngine.shared.hasVisibleFrame,
           let image = nano_qemu_surface_snapshot() { return UIImage(cgImage: image) }
        #endif
        guard let window, rect.width > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = window.screen.scale
        format.opaque = true
        return UIGraphicsImageRenderer(size: rect.size, format: format).image { _ in
            window.drawHierarchy(in: CGRect(origin: CGPoint(x: -rect.minX, y: -rect.minY), size: window.bounds.size),
                                 afterScreenUpdates: false)
        }
    }

    private var signInBinding: Binding<Bool> {
        Binding { accounts.web?.player.signInPopup != nil } set: { if !$0 { accounts.web?.player.signInPopup = nil } }
    }
}

/// The rim of the body: the body minus the screen and the Home key (Core
/// `Nano7BodyLayout.isBezel`), in screen points.
nonisolated struct Nano7BezelShape: Shape {
    let layout: Nano7BodyLayout
    /// Turned away, the body can be grabbed anywhere.
    var whole = false

    func path(in rect: CGRect) -> Path {
        if whole { return Path(rect) }
        var p = Path(roundedRect: layout.bodyFrame, cornerRadius: Nano7BodySpec.planCorner * layout.ptPerMM)
        p.addRect(layout.displayFrame)
        let r = layout.homeDiameter / 2
        p.addEllipse(in: CGRect(x: layout.homeCentre.x - r, y: layout.homeCentre.y - r, width: 2 * r, height: 2 * r))
        return p.normalized(eoFill: true)
    }
}

/// The nano 7 Home key's touch area. The key itself is drawn by the 3D body (a dish
/// with its printed ring, Nano7BodyScene.swift); pressed, it sinks and darkens there,
/// with a light iOS impact for the click. Acts at release (`Nano7HomeButton`).
struct Nano7HomeButtonView: View {
    let router: Nano7Router
    let playback: PlayerPlayback
    let diameter: Double
    let onPress: (Bool) -> Void
    @State private var isPressed = false

    var body: some View {
        Color.clear
            .frame(width: diameter, height: diameter)
            .contentShape(.circle)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard !isPressed else { return }
                        // Down at once on touch, like the switch: no spring, no delay.
                        isPressed = true
                        onPress(true)
                        Nano7Haptics.shared.homeDown()
                        #if NANO_QEMU
                        if BodyFirmware.shared.isOn(.nano) {
                            if BodyFirmware.shared.runs(.nano) { NanoQEMUEngine.shared.button(0, down: true) }
                            return
                        }
                        #endif
                        router.homeButtonDown()
                    }
                    .onEnded { _ in
                        // Up at once on release; the action happens on release, as on the nano.
                        isPressed = false
                        onPress(false)
                        Nano7Haptics.shared.homeUp()
                        #if NANO_QEMU
                        if BodyFirmware.shared.isOn(.nano) {
                            NanoQEMUEngine.shared.button(0, down: false)
                            return
                        }
                        #endif
                        router.homeButtonUp(hasNowPlaying: playback.nowPlaying != nil, radio: playback.isRadio,
                                            podcast: playback.source == .podcast, book: playback.playsBook)
                    }
            )
            .onAppear { Nano7Haptics.shared.prepareHome() }
            .accessibilityElement()
            .accessibilityLabel(Text(Nano7Assets.shared.string(0x0dad_0b4b, "Home")))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                #if NANO_QEMU
                if BodyFirmware.shared.isOn(.nano) {
                    if BodyFirmware.shared.runs(.nano) { NanoQEMUEngine.shared.tap(0) }
                    return
                }
                #endif
                router.homeButtonDown()
                router.homeButtonUp(hasNowPlaying: playback.nowPlaying != nil, radio: playback.isRadio,
                                            podcast: playback.source == .podcast, book: playback.playsBook)
            }
    }
}

/// The 3D body's physical keys as VoiceOver elements: the left side key (volume
/// control, 0x0dad0b17) and the Sleep/Wake key (the firmware's sleep wording,
/// 0x0dad0c32 "Sleep iPod"). The Home key is the touchable Nano7HomeButtonView above.
/// Laid over the body's left and top edges from the Core body geometry; they take no
/// touches (the rim stays draggable) and only serve the screen reader.
struct Nano7BodyKeyLabels: View {
    let layout: Nano7BodyLayout

    init(layout: Nano7BodyLayout) { self.layout = layout }

    var body: some View {
        let k = layout.ptPerMM
        let b = layout.bodyFrame
        let key = Nano7BodySpec.sideKey
        let sleep = Nano7BodySpec.sleepKey
        let sideW = max(28, 6 * k)
        let sideH = (key.end - key.start) * k
        // Local coordinates: this view's origin sits at (body.minX - 40, body.minY - 40).
        let sideX = 44 - sideW / 2
        let sideY = 40 + key.start * k + sideH / 2
        let sleepW = max(44, (sleep.length + 2) * k)
        let sleepX = b.width / 2 + sleep.centreX * k + 40
        ZStack(alignment: .topLeading) {
            // Left side: the one-piece volume/play key.
            Color.clear
                .frame(width: sideW, height: sideH)
                .contentShape(.rect)
                .position(x: sideX, y: sideY)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(Nano7Assets.shared.string(0x0dad_0b17, "Volume control")))
            // Top end: the Sleep/Wake key (10.4–18.8 mm right of centre).
            Color.clear
                .frame(width: sleepW, height: max(18, 3 * k))
                .contentShape(.rect)
                .position(x: sleepX, y: 36)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(Nano7Assets.shared.string(0x0dad_0c32, "Sleep iPod")))
        }
        .frame(width: b.width + 80, height: b.height + 80, alignment: .topLeading)
        .offset(x: b.minX - 40, y: b.minY - 40)
        .allowsHitTesting(false)
    }
}

/// The nano screen in canvas units (240 wide): the Home screen, the open app over it
/// (zooming from its icon), the swipe back and the one-time hint.
struct Nano7Screen: View {
    let router: Nano7Router
    let playback: PlayerPlayback
    let accounts: MusicAccountModel
    let sync: PhoneSyncModel
    let imported: ImportedSongStore
    let clock: Nano7ClockModel
    let fitness: Nano7FitnessModel
    @Binding var bodyColorID: String
    let canvasHeight: Double
    @State private var appleMusicVideos = AppleMusicVideoSource()

    var body: some View {
        let rootSwipe = router.swipeAtRoot
        ZStack(alignment: .topLeading) {
            Nano7HomeScreen(router: router, playback: playback, canvasHeight: canvasHeight)
            if router.openApp != nil, rootSwipe {
                Color.black.opacity(Nano7SwipeBack.homeDimming(offset: router.swipeOffset))
                    .allowsHitTesting(false)
            }
            if let app = router.openApp {
                appView(app)
                    .frame(width: 240, height: canvasHeight, alignment: .topLeading)
                    .clipped()
                    .offset(x: rootSwipe ? router.swipeOffset : 0)
                    // Opening grows the app out of its icon's rect; closing shrinks it back
                    // while it fades (ANIM 30 / ANIM 31).
                    .transition(.asymmetric(
                        insertion: zoom,
                        removal: zoom.combined(with: .opacity)))
                    .zIndex(1)
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 8)
                            .onChanged { v in
                                router.swipeChanged(dx: v.translation.width, dy: v.translation.height)
                            }
                            .onEnded { v in
                                router.swipeEnded(dx: v.translation.width, predictedDX: v.predictedEndTranslation.width)
                            }
                    )
                if router.hint.isShowing {
                    Nano7SwipeHintView(canvasHeight: canvasHeight) { router.dismissHint() }
                        .transition(.opacity)
                        .zIndex(2)
                }
            }
        }
        .onChange(of: canvasHeight, initial: true) { _, h in router.setCanvasHeight(h) }
        .environment(\.nano7SwipeActive, router.isSwiping)
        .environment(router)
        .environment(\.colorScheme, .light)
    }

    private var zoom: AnyTransition {
        .modifier(
            active: Nano7ZoomModifier(scaleX: router.openScale.x, scaleY: router.openScale.y, anchor: router.openAnchor),
            identity: Nano7ZoomModifier(scaleX: 1, scaleY: 1, anchor: router.openAnchor))
    }

    @ViewBuilder
    private func appView(_ app: Nano7Router.App) -> some View {
        switch app {
        case .music:
            Nano7MusicApp(router: router, playback: playback, accounts: accounts, imported: imported,
                          canvasHeight: canvasHeight)
        case .settings:
            Nano7SettingsApp(router: router, playback: playback, accounts: accounts, sync: sync, imported: imported,
                             clock: clock, bodyColorID: $bodyColorID, canvasHeight: canvasHeight)
        case .clock:
            Nano7ClockApp(router: router, playback: playback, clock: clock, canvasHeight: canvasHeight)
        case .radio:
            Nano7RadioApp(router: router, playback: playback, radio: playback.radio, canvasHeight: canvasHeight)
        case .fitness:
            Nano7FitnessApp(router: router, playback: playback, fitness: fitness, accounts: accounts,
                            canvasHeight: canvasHeight)
        case .videos:
            Nano7VideosApp(router: router, playback: playback, store: .shared, appleMusic: appleMusicVideos,
                           canvasHeight: canvasHeight)
        case .podcasts:
            Nano7PodcastsApp(router: router, playback: playback, model: .shared, canvasHeight: canvasHeight)
        case .photos:
            Nano7PhotosApp(router: router, playback: playback, library: .shared, canvasHeight: canvasHeight)
        case .audiobooks:
            Nano7AudiobooksApp(router: router, playback: playback, model: .shared, canvasHeight: canvasHeight)
        case .voiceMemos:
            Nano7VoiceMemosApp(router: router, playback: playback, memos: ClioRuntime.shared.memos, canvasHeight: canvasHeight)
        }
    }
}

/// A stack of screens with the top one following a swipe back: the root at the bottom,
/// pushed screens sliding in from the right, the top one offset while it is dragged.
struct Nano7Stack<Route: Hashable, Root: View, Screen: View>: View {
    let router: Nano7Router
    let stack: [Route]
    let canvasHeight: Double
    @ViewBuilder let root: () -> Root
    @ViewBuilder let screen: (Route) -> Screen

    var body: some View {
        ZStack(alignment: .topLeading) {
            root()
                .transformEnvironment(\.nano7MetalCovered) { [covered = !stack.isEmpty] in $0 = $0 || covered }
                .frame(width: 240, height: canvasHeight, alignment: .topLeading)
                .zIndex(0)
            ForEach(Array(stack.enumerated()), id: \.offset) { depth, route in
                let isTop = depth == stack.count - 1
                screen(route)
                    .transformEnvironment(\.nano7MetalCovered) { $0 = $0 || !isTop }
                    .frame(width: 240, height: canvasHeight, alignment: .topLeading)
                    .offset(x: isTop && !router.swipeAtRoot ? router.swipeOffset : 0)
                    .zIndex(Double(depth + 1))
                    .transition(.move(edge: .trailing))
            }
        }
    }
}
