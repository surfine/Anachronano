import NanoOnWatchCore
import struct NanoOnWatchCore.MusicTrack
import SwiftUI

struct RootView: View {
    @Bindable private var store: PlayerOSStore
    private let services: NanoServices
    private let health: HealthService
    private let workout: WorkoutCoordinator
    @State private var dragOffset: CGFloat = 0
    @State private var launchIconFrame: CGRect?
    @State private var nowPlayingPage = 0
    @State private var swipeBackSuppressed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The Digital Crown and Double Tap (`NanoCrown`).
    @State private var crown = NanoCrown()
    @State private var shake = ShakeMonitor()
    @Environment(\.scenePhase) private var scenePhase

    init(store: PlayerOSStore, services: NanoServices, health: HealthService, workout: WorkoutCoordinator) {
        self.store = store
        self.services = services
        self.health = health
        self.workout = workout
    }

    /// What lies on top, for the crown.
    private var crownLayer: Int {
        if store.systemScreen != nil { return NanoCrown.Layer.system }
        if store.informationalOverlay != nil { return NanoCrown.Layer.alert }
        if store.contextualMenu != nil { return NanoCrown.Layer.menu }
        if store.passcodeSession != nil { return NanoCrown.Layer.passcode }
        if store.isShowingFirstRunHint { return NanoCrown.Layer.hint }
        return store.navigationStack.count
    }

    var body: some View {
        // No NavigationStack: the app drives its own navigation stack, and a watchOS
        // navigation stack reserves title-bar space that clipped the bottom of the
        // 240x240 canvas and shrank the geometry the canvas measures itself against.
        NanoCanvas(mode: store.settings.displayMode) {
            NanoCanvasReader { canvas in
            ZStack {
                    HomeSpringBoardView(store: store) { app, frame in
                        if store.navigationStack.isEmpty, !store.springBoard.isEditing, !store.isScreenLocked {
                            launchIconFrame = frame
                        }
                        #if os(iOS)
                        if services.openPhonePlayer(for: app) { return }
                        #endif
                        store.openApp(app)
                    }
                    // Pulled aside, the screen in front shows it again.
                    .opacity(store.navigationStack.isEmpty || dragOffset > 0 ? 1 : 0)
                    .animation(
                        store.navigationStack.isEmpty
                            ? nil
                            : .nano(PlayerTransitions.appLaunchHomeFade),
                        value: store.navigationStack.isEmpty
                    )

                    if let route = store.currentRoute {
                        routeView(route)
                            // Going back lets go of the row under the finger.
                            .disabled(dragOffset > 0)
                            .environment(\.nanoLayer, store.navigationStack.count)
                            .offset(x: dragOffset)
                            .frame(width: 240, height: canvas.canvasHeight)
                            // One identity per depth, so every push and pop runs the transition.
                            .id(store.navigationStack.count)
                            .transition(NanoRouteTransition(
                                store: store,
                                launchFrame: launchIconFrame,
                                canvasHeight: CGFloat(canvas.canvasHeight),
                                reduceMotion: reduceMotion
                            ))
                            // Without an explicit zIndex the ZStack drops the leaving screen
                            // at once instead of sliding it out.
                            .zIndex(0.1)
                            .simultaneousGesture(swipeBackGesture)
                            .onLongPressGesture(minimumDuration: 0.7) {
                                if store.contextualMenu == nil && store.informationalOverlay == nil {
                                    store.popToHome()
                                }
                            }
                    }

                    // The passcode screen sits above everything: a locked device shows nothing else.
                    if store.passcodeSession != nil {
                        PasscodeScreenView(store: store)
                            .environment(\.nanoLayer, NanoCrown.Layer.passcode)
                            .transition(.nano(PlayerTransitions.overlayTransition))
                            .zIndex(1)
                    }

                    ContextualMenuOverlayView(store: store)
                        .environment(\.nanoLayer, NanoCrown.Layer.menu)
                        .zIndex(2)

                    InformationalOverlayView(store: store)
                        .environment(\.nanoLayer, NanoCrown.Layer.alert)
                        .zIndex(3)

                    TimerDoneView(store: store).zIndex(4)

                    if store.isShowingFirstRunHint {
                        FirstRunHintView(store: store)
                            .environment(\.nanoLayer, NanoCrown.Layer.hint)
                            .transition(.nano(PlayerTransitions.overlayTransition))
                            .zIndex(0.5)
                    }

                    if store.systemScreen != nil {
                        SystemScreenView(store: store)
                            .environment(\.nanoLayer, NanoCrown.Layer.system)
                            .transition(.nano(PlayerTransitions.overlayTransition))
                            .zIndex(5)
                    }

                    // `General.Brightness`: the panel dims below full brightness. Full
                    // brightness is the composite's own level, so the default leaves
                    // screenshot comparisons untouched.
                    if store.settings.brightness < 0.999 {
                        Color.black
                            .opacity(1.0 - store.settings.brightness)
                            .allowsHitTesting(false)
                    }
                }
                .modifier(NanoCrownLayer(crown: crown))
                // (A list's scroll phase says "interacting" for the crown as well.)
                .simultaneousGesture(TapGesture().onEnded { crown.tapped() })
                .simultaneousGesture(DragGesture(minimumDistance: 6).onChanged { _ in crown.tapped() })
                .environment(\.nanoCrown, crown)
                .onChange(of: crownLayer, initial: true) { _, layer in crown.rootLayer = layer }
                .onChange(of: store.navigationStack.count) { _, depth in
                    crown.stackChanged(depth: depth)
                    if depth != 1 { launchIconFrame = nil }
                }
                .onChange(of: store.currentRoute) { _, _ in nowPlayingPage = 0 }
                .modifier(WhiteOnBlackModifier(enabled: store.settings.whiteOnBlack))
                .environment(workout)
                .environment(health)
                .environment(services)
                .animation(routeAnimation, value: store.navigationStack)
                .animation(.nano(PlayerTransitions.passcode), value: store.passcodeSession != nil)
                .frame(width: 240, height: canvas.canvasHeight)
                .environment(\.nanoCanvas, canvas)
                .environment(\.nanoStatusBarOffset, CGFloat(canvas.statusBarTopOffset))
            }
        }
        // Shake to Shuffle, with the screen on (user guide p.21).
        .onChange(of: scenePhase == .active && store.settings.shakeToShuffle && store.playback.isPlaying, initial: true) { _, on in
            if on { shake.start { store.shakeToShuffle() } } else { shake.stop() }
        }
        .task {
            store.maybeShowFirstRunHint()
            #if os(watchOS)
            await health.start(store: store)
            #endif
        }
        #if DEBUG
        .onAppear {
            applyDebugLaunchFlags()
            DebugPerfDriver.start(store: store)
            DebugPerfDriver.rootAppeared()
        }
        #endif
    }

    /// Launching from an icon, going home, or one screen to the next.
    private var routeAnimation: Animation {
        if store.navigationStack.isEmpty { return .nano(PlayerTransitions.popToTop) }
        if store.navigationStack.count == 1, store.navigationDirection == .push,
           launchIconFrame != nil {
            return .nano(PlayerTransitions.appLaunch)
        }
        return .nano(PlayerTransitions.navigationStack)
    }

    /// Every screen lays itself out in the canvas height (docs/NANO6-SCREENS.md).
    @ViewBuilder
    private func routeView(_ route: PlayerRoute) -> some View {
        switch route {
        case .clock:
            ClockAppView(store: store)
        case .musicMenu:
            MusicMenuView(store: store)
        case let .musicList(cat):
            MusicListView(store: store, category: cat, page: $nowPlayingPage)
        case .nowPlaying:
            NowPlayingView(store: store, controlPage: $nowPlayingPage)
        case .nowPlayingAlbum:
            NowPlayingAlbumView(store: store)
        case let .genius(seed):
            GeniusPlaylistView(store: store, seedID: seed)
        case .playlistAdd:
            PlaylistAddView(store: store)
        case let .playlistPick(id):
            PlaylistPickView(store: store, trackID: id)
        case .iphoneRemote:
            #if os(iOS)
            NowPlayingView(store: store, controlPage: $nowPlayingPage)
                .onAppear { NanoServices.shared.followSharedPlayer() }
            #else
            WatchRemoteView(store: store)
            #endif
        case .radio:
            RadioView(store: store, page: $nowPlayingPage)
        case .fitness:
            FitnessView(store: store)
                #if os(iOS)
                .task { await health.start(store: store) }
                #endif
        case .photos:
            PhotosView(store: store)
                #if os(iOS)
                .task { await services.openPhotos() }
                #endif
        case let .photoDetail(idx):
            PhotoDetailView(store: store, index: idx)
        case .voiceMemos:
            Nano6VoiceMemosView(store: store)
        case .settings:
            SettingsRootView(store: store)
        case .settingsGeneral:
            SettingsGeneralView(store: store)
        case .settingsAbout:
            SettingsAboutView(store: store)
        case .settingsFace:
            SettingsFaceView(store: store)
        case .settingsHomeScreen:
            SettingsHomeScreenView(store: store)
        case .settingsAccessibility:
            SettingsAccessibilityView(store: store)
        case .settingsMusic:
            SettingsMusicView(store: store)
        case .settingsRadio:
            SettingsRadioView(store: store)
        case .settingsClockFace:
            SettingsClockFacePickerView(store: store)
        case .settingsWallpaper:
            SettingsWallpaperPickerView(store: store)
        case .settingsDateTime:
            SettingsDateTimeView(store: store)
        case .settingsPasscode:
            SettingsPasscodeView(store: store)
        case .settingsBrightness:
            SettingsBrightnessView(store: store)
        case .settingsBacklight:
            SettingsBacklightView(store: store)
        case .settingsLanguage:
            SettingsLanguageView(store: store)
        case .settingsVolumeLimit:
            SettingsVolumeLimitView(store: store)
        case .settingsSleepWake:
            SettingsSleepWakeView(store: store)
        case .settingsEQ:
            SettingsEQView(store: store)
        case .settingsReset:
            SettingsResetView(store: store)
        case .settingsResetLanguage:
            SettingsResetLanguageView(store: store)
        case .settingsPhotos:
            SettingsPhotosView(store: store)
        case .settingsFitness:
            SettingsFitnessView(store: store)
        case .settingsPowerSong:
            SettingsPowerSongView(store: store)
        case .settingsWeight:
            SettingsWeightView(store: store)
        case .settingsCalibrationReset:
            SettingsCalibrationResetView(store: store)
        case let .fitnessGoals(kind):
            FitnessGoalsView(store: store, kind: kind)
        case .fitnessCalibration:
            FitnessCalibrationView(store: store)
        case .settingsLegal:
            SettingsLegalView(store: store)
        case let .photosCollection(collection):
            PhotoCollectionView(store: store, collection: collection)
        case let .musicAlbums(scope):
            MusicAlbumsView(store: store, scope: scope)
        case let .musicTracks(scope):
            MusicTracksView(store: store, scope: scope)
        case .radioMenu:
            RadioMenuView(store: store)
        case .radioLocalStations:
            RadioLocalStationsView(store: store)
        case .radioPresets:
            RadioPresetListView(store: store)
        case .radioTags:
            RadioTagListView(store: store)
        case .radioHistory:
            RadioHistoryView(store: store)
        case .radioBandSelection:
            RadioBandSelectionView(store: store)
        case .radioHDPrograms:
            RadioHDProgramsView(store: store)
        case let .fitnessPage(page):
            FitnessPageView(store: store, page: page)
        case .voiceMemoList:
            VoiceMemoListView(store: store)
        case let .voiceMemo(id):
            VoiceMemoPage(store: store, id: id)
        case let .voiceMemoLabel(id):
            VoiceMemoLabelView(store: store, id: id)
        case .timerEnd:
            TimerEndView(store: store)
        case .lapSummary:
            LapSummaryView(store: store)
        }
    }

    /// A right swipe walks back through this screen's own pages first.
    private var pagingOnSwipeBack: Bool {
        (store.currentRoute == .clock && store.clockTab > 0)
            || nowPlayingPage > 0
    }

    /// Signature iPod nano 6G swipe-right gesture to pop back one screen.
    private var swipeBackGesture: some Gesture {
        DragGesture(minimumDistance: 24)
            .onChanged { value in
                if pagingOnSwipeBack || crown.keepsSwipe { swipeBackSuppressed = true }
                let horizontal = abs(value.translation.width) > abs(value.translation.height)
                if !swipeBackSuppressed, horizontal, value.translation.width > 0 {
                    dragOffset = value.translation.width
                }
            }
            .onEnded { value in
                let horizontal = abs(value.translation.width) > abs(value.translation.height)
                var poppedHome = false
                if horizontal, value.translation.width > 72, !swipeBackSuppressed {
                    // Inside the Clock app a right swipe walks back through its pages first;
                    // only the clock page itself pops the route.
                    if !pagingOnSwipeBack {
                        _ = store.pop()
                        poppedHome = store.navigationStack.isEmpty
                    }
                }
                swipeBackSuppressed = false
                withAnimation(.nano(
                    poppedHome ? PlayerTransitions.popToTop : PlayerTransitions.swipeBackSettle
                )) {
                    dragOffset = 0
                }
            }
    }

    #if DEBUG
    /// Start a list the way a tap does, for a screenshot.
    private func debugPlay(_ tracks: [MusicTrack], startAt index: Int) {
        guard !tracks.isEmpty else { store.push(.nowPlaying); return }
        store.playFromList(tracks, startAt: index)
        if UserDefaults.standard.bool(forKey: "nano6DebugPaused") { store.playback.isPlaying = false }
    }

    /// Screenshot hooks. A real device locks on sleep/wake, which a simulator cannot do, so
    /// these launch arguments put the app into the state a screenshot needs:
    /// `-nano6DebugForceLock YES`.
    private func applyDebugLaunchFlags() {
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: "nano6DebugForceLock") {
            if store.passcode == nil {
                store.beginPasscode(.set)
                for digit in [1, 2, 3, 4] { _ = store.passcodeTap(digit) }
                for digit in [1, 2, 3, 4] { _ = store.passcodeTap(digit) }
            }
            store.lockScreen()
            // `-nano6DebugTypedDigits <n>` pre-fills the field so a screenshot can check the slots.
            let typed = defaults.integer(forKey: "nano6DebugTypedDigits")
            for digit in [1, 2, 3, 4].prefix(typed) { _ = store.passcodeTap(digit) }
        }
        // `-nano6DebugDisplayMode fill|square` picks the canvas mode for a screenshot.
        if let raw = defaults.string(forKey: "nano6DebugDisplayMode"),
           let mode = PlayerDisplayMode(rawValue: raw) {
            store.settings.displayMode = mode
        }
        if let face = defaults.string(forKey: "nano6DebugClockFace"),
           let id = ClockFaceID(rawValue: face) {
            store.settings.clockFace = id
        }
        // `-nano6DebugSteps 24680` matches the fitness composite's step count.
        if defaults.object(forKey: "nano6DebugSteps") != nil {
            store.fitness.steps = defaults.integer(forKey: "nano6DebugSteps")
        }
        // `-nano6DebugClockRuns YES`: a stopwatch with two laps and a 14-second timer.
        if defaults.bool(forKey: "nano6DebugClockRuns") {
            store.stopwatch.toggleStartStop()
            store.stopwatch.tick(dt: 16.46); store.stopwatch.lap()
            store.stopwatch.tick(dt: 5.85); store.stopwatch.lap()
            store.timer.setDuration(seconds: 60); store.timer.start(); store.timer.tick(dt: 40)
        }
        // `-nano6DebugRoute <name>` opens a screen directly so a screenshot can check it.
        switch defaults.string(forKey: "nano6DebugRoute") {
        case "clock": store.push(.clock)
        case "musicMenu": store.push(.musicMenu)
        case "nowPlaying":
            // `-nano6DebugPlayTitle <title>` starts at that song instead of the first.
            let songs = store.catalog.songs
            let start = defaults.string(forKey: "nano6DebugPlayTitle").flatMap { t in songs.firstIndex { $0.title == t } }
            debugPlay(songs, startAt: start ?? 0)
        case "iphoneRemote": store.push(.iphoneRemote)
        case "nowPlayingPodcast":
            if let show = store.catalog.podcasts.first {
                debugPlay(store.catalog.tracks(in: .collection(.podcast, show.id)), startAt: 0)
            }
        case "musicPlaylists": store.push(.musicMenu); store.push(.musicList(.playlists))
        case "musicArtists": store.push(.musicMenu); store.push(.musicList(.artists))
        case "musicAlbums": store.push(.musicMenu); store.push(.musicList(.albums))
        case "musicGenres": store.push(.musicMenu); store.push(.musicList(.genres))
        case "musicComposers": store.push(.musicMenu); store.push(.musicList(.composers))
        case "musicPodcasts": store.push(.musicMenu); store.push(.musicList(.podcasts))
        case "musicAudiobooks": store.push(.musicMenu); store.push(.musicList(.audiobooks))
        case "musicITunesU": store.push(.musicMenu); store.push(.musicList(.itunesU))
        case "musicGenius": store.push(.musicMenu); store.push(.musicList(.geniusMixes))
        case "musicArtistAlbums":
            if let artist = store.catalog.artists.first(where: { $0.trackIDs.count > 2 }) ?? store.catalog.artists.first {
                store.push(.musicMenu); store.push(.musicList(.artists)); store.push(.musicAlbums(.artist(artist.id)))
            }
        case "musicAlbumTracks":
            if let album = store.catalog.albums.max(by: { $0.trackIDs.count < $1.trackIDs.count }) {
                store.push(.musicMenu); store.push(.musicList(.albums)); store.push(.musicTracks(.album(album.id)))
            }
        case "musicPlaylistTracks":
            if let list = store.catalog.playlists.first {
                store.push(.musicMenu); store.push(.musicList(.playlists)); store.push(.musicTracks(.playlist(list.id)))
            }
        case "musicPodcastEpisodes":
            if let show = store.catalog.podcasts.first {
                store.push(.musicMenu); store.push(.musicList(.podcasts)); store.push(.musicTracks(.collection(.podcast, show.id)))
            }
        case "settingsGeneral": store.push(.settingsGeneral)
        case "settingsPasscode": store.push(.settingsPasscode)
        case "settingsMusic": store.push(.settingsMusic)
        case "musicList": store.push(.musicMenu); store.push(.musicList(.songs))
        case "settingsBrightness": store.push(.settingsBrightness)
        case "settingsBacklight": store.push(.settingsBacklight)
        case "settingsLanguage": store.push(.settingsLanguage)
        case "settingsVolumeLimit": store.push(.settingsVolumeLimit)
        case "settingsSleepWake": store.push(.settingsSleepWake)
        case "settingsEQ": store.push(.settingsEQ)
        case "radio": store.push(.radio)
        case "radioMenu": store.push(.radio); store.push(.radioMenu)
        case "radioLocalStations": store.push(.radio); store.push(.radioLocalStations)
        case "radioPresets": store.push(.radio); store.push(.radioPresets)
        case "radioTags": store.push(.radio); store.push(.radioTags)
        case "radioHistory": store.push(.radio); store.push(.radioHistory)
        case "radioBandSelection" where NanoExperiments.radioBand:
            store.push(.radio); store.push(.radioBandSelection)
        case "radioHDPrograms" where NanoExperiments.radioBand:
            store.push(.radio); store.push(.radioHDPrograms)
        case "settingsPhotos": store.push(.settingsPhotos)
        case "settingsFitness": store.push(.settingsFitness)
        case "settingsPowerSong": store.push(.settingsFitness); store.push(.settingsPowerSong)
        case "settingsWeight": store.push(.settingsFitness); store.push(.settingsWeight)
        case "settingsCalibrationReset": store.push(.settingsFitness); store.push(.settingsCalibrationReset)
        case "settingsFace": store.push(.settingsGeneral); store.push(.settingsFace)
        case "settingsAbout": store.push(.settingsAbout)
        case "settingsLegal": store.push(.settingsAbout); store.push(.settingsLegal)
        case "fitness": store.push(.fitness)
        case "fitnessWalk": store.push(.fitness); store.push(.fitnessPage(.walk))
        case "fitnessRun": store.push(.fitness); store.push(.fitnessPage(.run))
        case "fitnessHistory": store.push(.fitness); store.push(.fitnessPage(.history))
        case "fitnessCustom": store.push(.fitness); store.push(.fitnessPage(.custom(.distance)))
        case "fitnessMusic": store.push(.fitness); store.push(.fitnessPage(.music(.runBasic, nil)))
        case "fitnessReady":
            store.push(.fitness); store.push(.fitnessPage(.ready(.runDistance, .distance(kilometres: 5), music: .shuffle)))
        case "stopwatch": store.push(.clock); store.clockTab = 1
        case "timer": store.push(.clock); store.clockTab = 2
        case "timerEnd": store.push(.clock); store.clockTab = 2; store.push(.timerEnd)
        case "lapSummary":
            store.push(.clock); store.clockTab = 1; store.push(.lapSummary)
        case "fitnessCalibration": store.push(.fitness); store.push(.fitnessCalibration)
        case "fitnessGoalsTime": store.push(.fitness); store.push(.fitnessGoals(.time))
        case "fitnessGoalsDistance": store.push(.fitness); store.push(.fitnessGoals(.distance))
        case "fitnessGoalsCalories": store.push(.fitness); store.push(.fitnessGoals(.calories))
        case "photos": store.push(.photos)
        case "photosEvents": store.push(.photos); store.push(.photosCollection(.events))
        case "photosAll": store.push(.photos); store.push(.photosCollection(.all))
        case "photoDetail": store.push(.photos); store.push(.photosCollection(.all)); store.push(.photoDetail(0))
        case "settingsReset": store.push(.settingsReset)
        case "settings": store.push(.settings)
        case "settingsHomeScreen": store.push(.settingsHomeScreen)
        case "settingsAccessibility": store.push(.settingsAccessibility)
        case "settingsRadio": store.push(.settingsRadio)
        case "settingsClockFace": store.push(.settingsClockFace)
        case "settingsWallpaper": store.push(.settingsWallpaper)
        case "settingsDateTime": store.push(.settingsDateTime)
        case "voiceMemos": store.push(.voiceMemos)
        case "settingsResetLanguage": store.push(.settingsResetLanguage)
        default: break
        }
        // `-nano6DebugCrownVolume <quarter turns>`: three seconds after launch, turn the
        // crown on Now Playing so a screenshot can catch the volume overlay.
        if defaults.object(forKey: "nano6DebugCrownVolume") != nil {
            let turns = defaults.integer(forKey: "nano6DebugCrownVolume")
            Task {
                try? await Task.sleep(for: .seconds(3))
                #if os(iOS)
                NanoServices.shared.stepReplicaVolume(turns)
                #else
                store.adjustPlaybackVolume(quarterTurns: turns)
                #endif
            }
        }
        #if os(iOS) && DEBUG
        // `-nano6DebugResumeShared YES`: start the shared song again after a relaunch.
        if defaults.bool(forKey: "nano6DebugResumeShared") {
            Task {
                try? await Task.sleep(for: .seconds(1))
                NanoServices.shared.followSharedPlayer()
                NanoServices.shared.resumeSharedIfPaused()
            }
        }
        #endif
        if defaults.bool(forKey: "nano6DebugContextualMenu"),
           let track = store.catalog.songs.first {
            store.openContextualMenu(for: track)
        }
        // `-nano6DebugAppleMusicSample YES` adds two browse-only stand-ins so a
        // screenshot can show how Apple Music items look next to synced ones. They
        // are labelled as samples and never reach a Release build.
        if defaults.bool(forKey: "nano6DebugAppleMusicSample") {
            store.appleMusicLibrary = MusicLibrary(
                tracks: [
                    MusicTrack(id: "am-sample-1", title: "Apple Music Sample 1", artist: "Sample Artist",
                               album: "Sample Album", genre: "Pop", duration: 200, source: .appleMusic),
                    MusicTrack(id: "am-sample-2", title: "Apple Music Sample 2", artist: "Sample Artist",
                               album: "Sample Album", genre: "Pop", duration: 180, source: .appleMusic),
                ],
                playlists: [LibraryPlaylist(id: "am-sample-pl", name: "Apple Music Sample List",
                                            trackIDs: ["am-sample-1"], source: .appleMusic)]
            )
        }
        if let raw = defaults.string(forKey: "nano6DebugSystemScreen"),
           let screen = SystemScreen(rawValue: raw) {
            store.systemScreen = screen
        }
        if defaults.bool(forKey: "nano6DebugShowHint") {
            store.isShowingFirstRunHint = true
        }
        // `-nano6DebugRadioTag YES` tags the two newest Recent Songs (real stream
        // metadata from an earlier run) so the Tagged Songs list has rows to show.
        if defaults.bool(forKey: "nano6DebugRadioTag") {
            for song in store.radio.history.prefix(2) { store.radio.tag(song) }
        }
        // `-nano6DebugRadioPresets N` saves the first N stations of the dial as favourites
        // (after the directory loads), so the Favourites list has rows to show.
        let presetCount = defaults.integer(forKey: "nano6DebugRadioPresets")
        if presetCount > 0 {
            Task {
                for _ in 0..<100 where store.radio.dialStations.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
                let home = store.radio.currentStation
                for station in store.radio.dialStations.prefix(presetCount) {
                    store.radio.tune(to: station)
                    if !store.radio.isCurrentPreset { _ = store.radio.togglePreset() }
                }
                if let home { store.radio.tune(to: home) }
            }
        }
        // `-nano6DebugRadioPlay YES` turns the radio on at the tuned station (after the
        // directory loads on a first launch).
        if defaults.bool(forKey: "nano6DebugRadioPlay") {
            Task {
                for _ in 0..<100 where store.radio.dialStations.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
                if store.radio.currentStation == nil { store.radio.seek(forward: true) }
                store.radio.isPlaying = true
                // `-nano6DebugRadioShazam YES` presses Tag after 10 s of playback.
                if defaults.bool(forKey: "nano6DebugRadioShazam") {
                    try? await Task.sleep(for: .seconds(10))
                    await services.tagger.tagCurrentSong()
                }
                // `-nano6DebugRadioLivePause YES` pauses for 20 s, then resumes behind live.
                if defaults.bool(forKey: "nano6DebugRadioLivePause") {
                    try? await Task.sleep(for: .seconds(8))
                    store.radio.livePause.pause(at: Date())
                    try? await Task.sleep(for: .seconds(20))
                    store.radio.livePause.resume(at: Date())
                }
            }
        }
        // Ticket B simulator check: the Simulator has no way to tap the remote
        // buttons or turn the Digital Crown headlessly, so a recipe steps through
        // the same model entry points the controls call once the link is online.
        // `-nano6DebugRemoteScript "pause,wait:2,next,wait:2,crown:-8,volume:0.25"`
        // Tokens: play|pause|toggle|next|previous|volume:<0...1>|crown:<turns>|wait:<s>
        if let script = defaults.string(forKey: "nano6DebugRemoteScript") {
            Task { @MainActor in
                var waited = 0
                while services.remote.connection != .online && waited < 300 {
                    try? await Task.sleep(for: .milliseconds(100))
                    waited += 1
                }
                guard services.remote.connection == .online else { return }
                try? await Task.sleep(for: .milliseconds(500))
                for raw in script.split(separator: ",") {
                    let token = raw.trimmingCharacters(in: .whitespaces)
                    if token.hasPrefix("wait:") {
                        if let seconds = Double(token.dropFirst("wait:".count)) {
                            try? await Task.sleep(for: .seconds(seconds))
                        }
                        continue
                    }
                    switch token {
                    case "play": services.remote.send(.play)
                    case "pause": services.remote.send(.pause)
                    case "toggle": services.remote.send(.togglePlayPause)
                    case "next": services.remote.send(.nextTrack)
                    case "previous": services.remote.send(.previousTrack)
                    case let c where c.hasPrefix("volume:"):
                        if let v = Double(c.dropFirst("volume:".count)) { services.remote.setVolume(fraction: v) }
                    case let c where c.hasPrefix("crown:"):
                        if let turns = Int(c.dropFirst("crown:".count)) { services.remote.adjustVolume(quarterTurns: turns) }
                    default: break
                    }
                }
            }
        }
        if defaults.bool(forKey: "nano6DebugInfoOverlay") {
            store.showInformationalOverlay(
                title: "無法使用 Genius",
                message: "請連接 iTunes 來啟用 Genius。"
            )
        }
    }
    #endif
}

/// `TChargingModeCntlr` / `TChargingModeLowPowerCntlr` / `TShutdownScreenCntlr`.
private struct SystemScreenView: View {
    @Bindable var store: PlayerOSStore
    @Environment(\.nanoCanvasHeight) private var canvasHeight

    var body: some View {
        if let screen = store.systemScreen {
            let zh = store.settings.language == .zhTW
            ZStack {
                Color.black
                switch screen {
                case .charging:
                    NanoImage("n6_1210")
                        .frame(width: 240, height: 213)
                        .position(x: 120, y: canvasHeight / 2)
                    // 0x0dad1139 正在充電, 0x0dad0b12 使用交流電源.
                    systemContent(
                        symbol: "battery.100.bolt", color: Color(hex: 0x8BE84A),
                        title: zh ? "正在充電" : "Charging",
                        subtitle: zh ? "使用交流電源" : "On AC power"
                    )
                case .lowBattery:
                    NanoImage("n6_1211")
                        .frame(width: 240, height: 213)
                        .position(x: 120, y: canvasHeight / 2)
                    // 0x0dad113b 電力不足, 0x0dad113c 請接上電源.
                    systemContent(
                        symbol: "battery.25", color: Color(hex: 0xFF453A),
                        title: zh ? "電力不足" : "Low Battery",
                        subtitle: zh ? "請接上電源" : "Please connect to power"
                    )
                case .shutdown:
                    NanoImage("n6_1246")
                        .frame(width: 240, height: 213)
                        .position(x: 120, y: canvasHeight / 2)
                    // 0x0dad113e iPod 正在關機.
                    systemContent(
                        symbol: "power", color: .white,
                        title: zh ? "iPod 正在關機" : "iPod shutting down",
                        subtitle: ""
                    )
                }
            }
            .frame(width: 240, height: canvasHeight)
            .onTapGesture { store.systemScreen = nil }
            .nanoTarget("system") { store.systemScreen = nil }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { store.systemScreen = nil }
        }
    }

    private func systemContent(symbol: String, color: Color, title: String, subtitle: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 54, weight: .regular))
                .foregroundStyle(color)
                .symbolRenderingMode(.hierarchical)
            Text(title)
                .font(.custom("Helvetica-Bold", size: 17))
                .foregroundStyle(.white)
            Text(subtitle)
                .font(.custom("Helvetica", size: 10))
                .foregroundStyle(.white.opacity(0.65))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
        }
    }
}

/// `TSwipeHintOverlayCntlr`: the one-time gesture hint on first launch.
private struct FirstRunHintView: View {
    let store: PlayerOSStore

    var body: some View {
        let zh = store.settings.language == .zhTW
        // 0x0dad0b64
        Nano6Alert(title: zh ? "往右滑動來返回。" : "Swipe to the right to go back.") {
            Nano6Button(title: zh ? "好" : "OK", look: .alert, width: 202) { store.dismissFirstRunHint() }
        }
    }
}

private struct WhiteOnBlackModifier: ViewModifier {
    let enabled: Bool
    func body(content: Content) -> some View {
        if enabled {
            content.colorInvert()
        } else {
            content
        }
    }
}
