import AVKit
import NanoOnWatchCore
import SwiftUI
import UIKit

/// The nano 7 Settings app. Bluetooth (the current audio output route, and the
/// system output picker) and the nano's own rows that have something real behind them
/// on an iPhone (General, Music, Video, Radio, Photos; Reset Settings) are shown, plus
/// one group of iPhone-only rows, all drawn as the original's rows. Lists open as nano
/// lists; only Apple's sign-in page, the Files picker and the playlist editor open
/// native iOS screens.
struct Nano7SettingsApp: View {
    let router: Nano7Router
    let playback: PlayerPlayback
    let accounts: MusicAccountModel
    let sync: PhoneSyncModel
    let imported: ImportedSongStore
    let clock: Nano7ClockModel
    @Binding var bodyColorID: String
    let canvasHeight: Double
    @AppStorage(PlayerMusicSettings.shakeToShuffleKey) private var shakeToShuffle = PlayerMusicSettings.shakeToShuffleDefault
    @State private var podcasts = PlayerPodcastModel.shared
    @State private var photoLibrary = PlayerPhotoLibrary.shared
    @State private var photoSettings = Nano7PhotoSettings.shared
    @State private var comboStore = ComboKeyHeadphoneStore.shared
    @State private var accessibilityRevision = 0

    var body: some View {
        Nano7Stack(router: router, stack: router.settingsStack, canvasHeight: canvasHeight) {
            root
        } screen: { route in
            screen(route)
        }
        .frame(width: 240, height: canvasHeight, alignment: .topLeading)
        .background(Color.white)
        .overlay {
            if router.resetConfirm {
                Nano7ResetSheet(cancel: { router.resetConfirm = false }, reset: {
                    clock.resetSettings()
                    shakeToShuffle = PlayerMusicSettings.shakeToShuffleDefault
                    router.resetHomeOrder()
                    UserDefaults.standard.removeObject(forKey: Nano7Wallpaper.defaultsKey)
                    router.resetConfirm = false
                })
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIAccessibility.voiceOverStatusDidChangeNotification)) { _ in
            accessibilityRevision += 1
        }
        .onReceive(NotificationCenter.default.publisher(for: UIAccessibility.monoAudioStatusDidChangeNotification)) { _ in
            accessibilityRevision += 1
        }
        .onReceive(NotificationCenter.default.publisher(for: UIAccessibility.invertColorsStatusDidChangeNotification)) { _ in
            accessibilityRevision += 1
        }
    }

    private var t: Nano7SettingsText { Nano7SettingsText(language: Nano7Assets.shared.language) }

    private var root: some View {
        Nano7GroupedScreen(title: Nano7Assets.shared.string(0x0dad_0ac8, "Settings"), playback: playback) {
            // Settings › Bluetooth (guide ch.12 p.50): the original's first group. On
            // the iPhone it shows the current audio output route.
            let route = Nano7AudioRoute.shared
            Nano7Group(rows: [
                (Nano7GroupedRowContent(title: Nano7Assets.shared.string(0x0dad_10b4, "Bluetooth"),
                                        subtitle: route.outputs.first?.name
                                            ?? Nano7Assets.shared.string(0x0dad_11f2, "Not Connected")),
                 { router.push(.bluetooth) }),
            ], router: router)
            Nano7GroupHeader(text: "iPhone")
            Nano7Group(rows: [
                (Nano7GroupedRowContent(title: t.musicAccount, subtitle: accountName(accounts.effectiveKind)),
                 { router.push(.account) }),
                (Nano7GroupedRowContent(title: Nano7Assets.shared.string(0x0dad_0aca, "Playlists"), subtitle: t.editInAppleMusic),
                 { router.sheet = .playlists }),
                (Nano7GroupedRowContent(title: "Apple Watch", subtitle: watchStatus),
                 { router.push(.watch) }),
                (Nano7GroupedRowContent(title: t.bodyColor, subtitle: currentColor.name(chinese: t.zh)),
                 { router.push(.bodyColor) }),
                // 換外觀：使用者要求的擴充（非韌體）。
                (Nano7GroupedRowContent(title: t.face, subtitle: FaceSwitch.shared.face.name),
                 { router.push(.face) }),
                (Nano7GroupedRowContent(title: t.importedSongs, subtitle: t.songCount(imported.library.songs.count)),
                 { router.push(.imported) }),
                (Nano7GroupedRowContent(title: t.importedVideos, subtitle: t.videoCount(ImportedVideoStore.shared.videos.count)),
                 { router.push(.importedVideos) }),
                // Podcasts: subscriptions live on the iPhone (iTunes search, OPML); the
                // sheet is iPhone-only and outside the nano screen (ticket F).
                (Nano7GroupedRowContent(title: t.podcasts, subtitle: t.subscriptions(podcasts.library.sorted.count)),
                 { router.sheet = .podcastSearch }),
                // 組合鍵（補充 2）：使用者要求的擴充（非韌體）。
                (Nano7GroupedRowContent(title: t.comboKey, subtitle: t.comboKeySubtitle(comboStore.headphones.count)),
                 { router.push(.comboKey) }),
            ], router: router)
            // Limited Photos access: adding more photos is an iPhone action, outside the
            // nano's screen (the firmware has no such row).
            if photoLibrary.access == .limited {
                Nano7Group(rows: [
                    (Nano7GroupedRowContent(title: t.selectMorePhotos, accessory: .none),
                     { photoLibrary.presentLimitedPicker() }),
                ], router: router)
            }
            // The nano's own rows (guide: Settings › General; Reset Settings).
            Nano7Group(rows: [
                (Nano7GroupedRowContent(title: Nano7Assets.shared.string(0x0dad_10b2, "General")), { router.push(.general) }),
                // 1.1.2 Settings: General, Music, Video, Radio, Photos (emulator capture).
                (Nano7GroupedRowContent(title: Nano7Assets.shared.string(0x0dad_109d, "Music")), { router.push(.music) }),
                (Nano7GroupedRowContent(title: Nano7Assets.shared.string(0x0dad_109e, "Video")), { router.push(.video) }),
                (Nano7GroupedRowContent(title: Nano7Assets.shared.string(0x0dad_10c6, "Radio")), { router.push(.radio) }),
                (Nano7GroupedRowContent(title: Nano7Assets.shared.string(0x0dad_109f, "Photos")), { router.push(.photos) }),
            ], router: router)
            Nano7Group(rows: [
                (Nano7GroupedRowContent(title: t.resetSettings, accessory: .none, centred: true),
                 { router.resetConfirm = true }),
            ], router: router)
        }
    }

    @ViewBuilder
    private func screen(_ route: Nano7SettingsRoute) -> some View {
        switch route {
        case .account: accountScreen
        case .watch: watchScreen
        case .bodyColor: colorScreen
        case .face: faceScreen
        case .imported: importedScreen
        case let .importedSong(id): importedSongScreen(id)
        case .general: generalScreen
        case .accessibility: accessibilityScreen
        case .voiceOver: voiceOverScreen
        case .music: musicScreen
        case .about: Nano7AboutScreen(router: router, playback: playback, accounts: accounts, imported: imported)
        case .dateTime: dateTimeScreen
        case .wallpaper: Nano7WallpaperGrid(router: router, bodyID: bodyColorID, playback: playback)
        case let .wallpaperPreview(choice): Nano7WallpaperPreview(router: router, choice: choice, bodyID: bodyColorID)
        case .clockFace: Nano7ClockFacePicker(router: router, clock: clock, bodyID: bodyColorID, playback: playback)
        case .worldClock: worldClockScreen
        case let .worldRegion(slot): worldRegionScreen(slot)
        case let .worldCity(slot, region): worldCityScreen(slot, region)
        case .language: languageScreen
        case .radio: radioScreen
        case .radioRegions: radioRegionsScreen
        case .radioArea: radioAreaScreen
        case let .radioAreaCountry(code): radioAreaCountryScreen(code)
        case .video: videoScreen
        case .videoStartPlaying: videoStartPlayingScreen
        case .importedVideos: importedVideosScreen
        case .photos: photosScreen
        case .photosTimePerSlide: photosTimeScreen
        case .photosTransitions: photosTransitionsScreen
        case .bluetooth: bluetoothScreen
        case .comboKey: Nano7ComboKeyScreen(router: router, playback: playback)
        case let .comboKeyHeadphone(id): Nano7ComboKeyHeadphoneScreen(router: router, playback: playback, id: id)
        }
    }

    // MARK: Bluetooth (user guide ch.12 p.50: Settings › Bluetooth)

    /// The nano's Bluetooth list screen (firmware strings 0x0dad10b4, 0x0dad11e9,
    /// 0x0dad11ee, 0x0dad0d07) shows what public APIs can really reach on an iPhone:
    /// the devices of the current output route (`AVAudioSession.currentRoute`), in
    /// the original list's rows. Public Bluetooth APIs cannot list every Bluetooth
    /// device, so the list holds the outputs in use now.
    private var bluetoothScreen: some View {
        let route = Nano7AudioRoute.shared
        let rows: [(content: Nano7GroupedRowContent, action: (() -> Void)?)] = route.outputs.isEmpty
            ? [(Nano7GroupedRowContent(title: s(0x0dad_11f2, "Not Connected"), accessory: .none), nil)]
            : route.outputs.map { output in
                (Nano7GroupedRowContent(title: output.name, subtitle: s(0x0dad_11ee, "Connected"), accessory: .none), nil)
            }
        return Nano7GroupedScreen(title: s(0x0dad_10b4, "Bluetooth"), playback: playback) {
            Nano7Group(rows: rows, router: router)
            // 使用者要求的擴充（非韌體）: opens the system's audio output picker
            // (AVRoutePickerView); the picker's look is the system's. Its words are
            // firmware strings: "Devices" 0x0dad11e9, "Select a device for sound
            // output" 0x0dad0d07.
            Nano7RoutePickerRow(title: s(0x0dad_11e9, "Devices"),
                                subtitle: s(0x0dad_0d07, "Select a device for sound output"))
        }
        .onAppear { route.refresh() }
    }

    // MARK: Video (user guide 2015 p.27–28: Settings > Video > Start Playing)

    /// Settings › Video. Of the original's rows only Start Playing has something real
    /// here (captions and TV output have no public hook); the others stay hidden.
    private var videoScreen: some View {
        let store = ImportedVideoStore.shared
        let current = store.startPlaying == .fromBeginning
            ? s(0x0dad_1107, "From Beginning") : s(0x0dad_1108, "Where Left Off")
        return Nano7GroupedScreen(title: s(0x0dad_109e, "Video"), playback: playback) {
            Nano7Group(rows: [
                (Nano7GroupedRowContent(title: s(0x0dad_1102, "Start Playing"), subtitle: current),
                 { router.push(.videoStartPlaying) }),
            ], router: router)
        }
    }

    // MARK: Photos (user guide 2015 p.38; firmware Photos_Settings_Screen,
    // PhotosSettingsDuration_Screen, TPhotosSettingsCntlr_Transitions)

    private var photosScreen: some View {
        let st = photoSettings.settings
        return Nano7GroupedScreen(title: s(0x0dad_100a, "Photos"), playback: playback) {
            Nano7Group(rows: [
                (Nano7GroupedRowContent(title: s(0x0dad_100b, "Time Per Slide"), subtitle: timeLabel(st.timePerSlide)),
                 { router.push(.photosTimePerSlide) }),
            ], router: router)
            Nano7Group(rows: [
                (Nano7GroupedRowContent(title: s(0x0dad_100c, "Repeat"), accessory: .toggle(st.repeats)),
                 { photoSettings.repeats.toggle() }),
                (Nano7GroupedRowContent(title: s(0x0dad_100d, "Shuffle Photos"), accessory: .toggle(st.shuffle)),
                 { photoSettings.shuffle.toggle() }),
            ], router: router)
            Nano7Group(rows: [
                (Nano7GroupedRowContent(title: s(0x0dad_100e, "Transitions"),
                                        subtitle: s(st.transition.titleKey, st.transition.englishTitle)),
                 { router.push(.photosTransitions) }),
            ], router: router)
        }
    }

    /// SettingsMenus_VideoStartPlaying_Screen: From Beginning (0x1107) or Where Left
    /// Off (0x1108); the tick is the firmware checkmark n7_0109 / n7_0110.
    private var videoStartPlayingScreen: some View {
        let store = ImportedVideoStore.shared
        return Nano7GroupedScreen(title: s(0x0dad_1102, "Start Playing"), playback: playback) {
            Nano7Group(rows: [
                (Nano7GroupedRowContent(title: s(0x0dad_1107, "From Beginning"),
                                        accessory: store.startPlaying == .fromBeginning ? .checkmark : .none),
                 { store.startPlaying = .fromBeginning }),
                (Nano7GroupedRowContent(title: s(0x0dad_1108, "Where Left Off"),
                                        accessory: store.startPlaying == .whereLeftOff ? .checkmark : .none),
                 { store.startPlaying = .whereLeftOff }),
            ], router: router)
        }
    }

    /// Imported videos from Files (the same iPhone-only pattern as Imported Songs; the
    /// Videos empty state points here and taps open the picker directly).
    private var importedVideosScreen: some View {
        let store = ImportedVideoStore.shared
        let videos = store.videos.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        return Nano7GroupedScreen(title: t.importedVideos, playback: playback) {
            Nano7Group(rows: [
                (Nano7GroupedRowContent(title: t.importFromFiles, accessory: .none, centred: true),
                 { router.importingVideos = true }),
            ], router: router)
            if !videos.isEmpty {
                Nano7Group(rows: videos.map { v in
                    (Nano7GroupedRowContent(title: v.title, subtitle: VideoTime.elapsed(v.duration), accessory: .none), nil)
                }, router: router)
            }
            if let r = store.lastResult {
                Nano7Group(rows: [(Nano7GroupedRowContent(title: r, accessory: .none), nil)], router: router)
            }
        }
    }

    private func timeLabel(_ t: TimeInterval) -> String {
        guard let i = SlideshowSettings.timeOptions.firstIndex(of: t) else { return "\(Int(t)) Seconds" }
        return s(SlideshowSettings.timeKeys[i], "\(Int(t)) Seconds")
    }

    private var photosTimeScreen: some View {
        let current = photoSettings.timePerSlide
        return Nano7GroupedScreen(title: s(0x0dad_1011, "Time Per Slide"), playback: playback) {
            Nano7Group(rows: SlideshowSettings.timeOptions.enumerated().map { i, option in
                (Nano7GroupedRowContent(title: s(SlideshowSettings.timeKeys[i], "\(Int(option)) Seconds"),
                                        accessory: current == option ? .checkmark : .none),
                 { photoSettings.timePerSlide = option })
            }, router: router)
        }
    }

    private var photosTransitionsScreen: some View {
        let current = photoSettings.transition
        return Nano7GroupedScreen(title: s(0x0dad_100e, "Transitions"), playback: playback) {
            Nano7Group(rows: SlideshowTransition.allCases.map { t in
                (Nano7GroupedRowContent(title: s(t.titleKey, t.englishTitle),
                                        accessory: current == t ? .checkmark : .none),
                 { photoSettings.transition = t })
            }, router: router)
        }
    }

    // MARK: Radio (user guide 2015 p.31 "Settings > Radio > Live Pause", p.33 "Radio Regions")

    private var radioScreen: some View {
        let radio = playback.radio
        return Nano7GroupedScreen(title: s(0x0dad_10c6, "Radio"), playback: playback) {
            Nano7Group(rows: [
                (Nano7GroupedRowContent(title: s(0x0dad_10a6, "Live Pause"), accessory: .toggle(radio.livePauseEnabled)),
                 { radio.livePauseEnabled.toggle() }),
            ], router: router)
            Nano7Group(rows: [
                (Nano7GroupedRowContent(title: s(0x0dad_10a5, "Radio Regions"),
                                        subtitle: s(radio.region.stringKey, radio.region.rawValue)),
                 { router.push(.radioRegions) }),
            ], router: router)
            // 使用者要求的擴充，非韌體: where Local Stations are from. Title is the
            // firmware's "Location" (0x0dad0ef7, Fitness › Personal Info).
            Nano7Group(rows: [
                (Nano7GroupedRowContent(title: s(0x0dad_0ef7, "Location"), subtitle: radioAreaName(RadioAreaStore.shared.area)),
                 { router.push(.radioArea) }),
            ], router: router)
        }
    }

    private func radioAreaName(_ area: RadioArea?) -> String {
        guard let area else { return t.automatic }
        if let state = area.state { return Nano7RadioAreaDirectory.stateName(state, countryCode: area.countryCode) }
        return Nano7RadioAreaDirectory.countryName(area.countryCode, fallback: area.country)
    }

    /// Settings › Radio › Location (使用者要求的擴充，非韌體): Automatic, then the
    /// directory's countries; built like Date & Time › World Clock › Town/City.
    private var radioAreaScreen: some View {
        let directory = Nano7RadioAreaDirectory.shared
        let current = RadioAreaStore.shared.area
        return Nano7GroupedScreen(title: s(0x0dad_0ef7, "Location"), playback: playback) {
            Nano7Group(rows: [
                (Nano7GroupedRowContent(title: t.automatic, accessory: current == nil ? .checkmark : .none),
                 { chooseRadioArea(nil, pops: 1) }),
            ], router: router)
            if !directory.countries.isEmpty {
                Nano7Group(rows: directory.sortedCountries().map { c in
                    (Nano7GroupedRowContent(title: Nano7RadioAreaDirectory.countryName(c.code, fallback: c.name)),
                     { router.push(.radioAreaCountry(code: c.code)) })
                }, router: router)
            }
        }
        .task { await directory.loadCountries() }
    }

    /// One country: "All" (firmware 0x0dad10d0) for the whole country, then its states.
    private func radioAreaCountryScreen(_ code: String) -> some View {
        let directory = Nano7RadioAreaDirectory.shared
        let country = directory.country(code)
        let current = RadioAreaStore.shared.area
        let name = Nano7RadioAreaDirectory.countryName(code, fallback: country?.name ?? code)
        return Nano7GroupedScreen(title: name, playback: playback) {
            if let country {
                Nano7Group(rows: [
                    (Nano7GroupedRowContent(title: s(0x0dad_10d0, "All"),
                                            accessory: current == RadioArea(countryCode: code, country: country.name) ? .checkmark : .none),
                     { chooseRadioArea(RadioArea(countryCode: code, country: country.name), pops: 2) }),
                ], router: router)
                if let states = directory.states[code], !states.isEmpty {
                    Nano7Group(rows: states.map { st in
                        let area = RadioArea(countryCode: code, country: country.name, state: st.name)
                        return (Nano7GroupedRowContent(title: Nano7RadioAreaDirectory.stateName(st.name, countryCode: code),
                                                       accessory: current == area ? .checkmark : .none),
                                { chooseRadioArea(area, pops: 2) })
                    }, router: router)
                }
            }
        }
        .task {
            await directory.loadCountries()
            if let c = directory.country(code) { await directory.loadStates(c) }
        }
    }

    /// Stores the choice (and sends it to the watch), finds Local Stations again and
    /// goes back to Settings › Radio, as the World Clock picker goes back.
    private func chooseRadioArea(_ area: RadioArea?, pops: Int) {
        RadioAreaStore.shared.area = area
        let radio = playback.radio
        Task { await radio.refresh() }
        for _ in 0..<pops { router.back() }
    }

    /// "Tap your region. A checkmark appears next to the region you select."
    private var radioRegionsScreen: some View {
        let radio = playback.radio
        return Nano7GroupedScreen(title: s(0x0dad_10a5, "Radio Regions"), playback: playback) {
            Nano7Group(rows: RadioRegion.allCases.map { r in
                (Nano7GroupedRowContent(title: s(r.stringKey, r.rawValue), accessory: radio.region == r ? .checkmark : .none),
                 { radio.region = r })
            }, router: router)
        }
    }

    // MARK: General (the nano's own)

    private func s(_ key: UInt32, _ en: String) -> String { Nano7Assets.shared.string(key, en) }

    /// Guide: Brightness, Wallpaper, Date & Time, Language, Accessibility. Kept: the
    /// ones with an effect on an iPhone (docs: 日用 2, "設定").
    private var generalScreen: some View {
        Nano7GroupedScreen(title: s(0x0dad_10b2, "General"), playback: playback) {
            Nano7Group(rows: [
                (Nano7GroupedRowContent(title: s(0x0dad_109c, "About")), { router.push(.about) }),
            ], router: router)
            // Emulator (`run/nano7-phone-a/ref/05`): groups [About] [Brightness, Wallpaper,
            // Date & Time] [Language, Accessibility], no subtitles. Brightness is the
            // iPhone's own.
            Nano7Group(rows: [
                (Nano7GroupedRowContent(title: s(0x0dad_10b3, "Wallpaper")), { router.push(.wallpaper) }),
                (Nano7GroupedRowContent(title: s(0x0dad_10a7, "Date & Time")), { router.push(.dateTime) }),
            ], router: router)
            Nano7Group(rows: [
                (Nano7GroupedRowContent(title: s(0x0dad_10ae, "Language")), { router.push(.language) }),
                // Guide ch.11 p.46: Settings › General › Accessibility.
                (Nano7GroupedRowContent(title: s(0x0dad_10a2, "Accessibility")), { router.push(.accessibility) }),
            ], router: router)
        }
    }

    // MARK: Accessibility and VoiceOver (user guide ch.11 p.46–47)

    /// The iPhone's own Settings page (public UIApplication.openSettingsURLString).
    /// The nano had real VoiceOver (0x0dad0b04/0x0dad0b05, 0x0dad118d–1192); on the
    /// iPhone the screen reader is iOS's, so the original's screens are shown and a
    /// tap opens the system settings where VoiceOver is switched on and its options set.
    private func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    /// The firmware has no standalone "VoiceOver" string: the proper noun is kept in
    /// both languages in SilverDB ("VoiceOver On", "VoiceOver Language").
    private var voiceOverWord: String { "VoiceOver" }

    private var accessibilityScreen: some View {
        _ = accessibilityRevision
        let mono = UIAccessibility.isMonoAudioEnabled
        let invert = UIAccessibility.isInvertColorsEnabled
        let vo = UIAccessibility.isVoiceOverRunning
        return Nano7GroupedScreen(title: s(0x0dad_10a2, "Accessibility"), playback: playback) {
            Nano7Group(rows: [
                (Nano7GroupedRowContent(title: voiceOverWord,
                                        subtitle: vo ? s(0x0dad_110b, "On") : s(0x0dad_110a, "Off")),
                 { router.push(.voiceOver) }),
                (Nano7GroupedRowContent(title: s(0x0dad_1110, "Mono Audio"), accessory: .toggle(mono)),
                 { openSystemSettings() }),
                (Nano7GroupedRowContent(title: s(0x0dad_1113, "Invert Colours"), accessory: .toggle(invert)),
                 { openSystemSettings() }),
                (Nano7GroupedRowContent(title: s(0x0dad_1114, "Triple-click Home")),
                 { openSystemSettings() }),
            ], router: router)
        }
    }

    private var voiceOverScreen: some View {
        _ = accessibilityRevision
        let vo = UIAccessibility.isVoiceOverRunning
        return Nano7GroupedScreen(title: voiceOverWord, playback: playback) {
            Nano7Group(rows: [
                // Guide p.47: "Tap [the switch] to turn VoiceOver on."
                (Nano7GroupedRowContent(title: voiceOverWord, accessory: .toggle(vo)),
                 { openSystemSettings() }),
            ], router: router)
            Nano7Group(rows: [
                (Nano7GroupedRowContent(title: s(0x0dad_118d, "Speak Hints")), { openSystemSettings() }),
                (Nano7GroupedRowContent(title: s(0x0dad_118e, "Speaking Rate")), { openSystemSettings() }),
                (Nano7GroupedRowContent(title: s(0x0dad_118f, "Language"),
                                        subtitle: languageName(clock.settings.language)),
                 { openSystemSettings() }),
            ], router: router)
            Text(s(0x0dad_1185, "VoiceOver speaks items\non the screen"))
                .nano7Text(bold: false, size: 13, color: Color(red: 0.42, green: 0.46, blue: 0.53), shadow: .white)
                .multilineTextAlignment(.center)
                .frame(width: 220)
        }
    }

    /// Settings › Music. Of the original's rows (Shake to Shuffle, Sound Check, EQ, Volume
    /// Limit, Audio Crossfade, Group Compilations) only Shake to Shuffle has something
    /// real behind it on an iPhone; the rest are hidden like the other empty rows.
    private var musicScreen: some View {
        Nano7GroupedScreen(title: s(0x0dad_109d, "Music"), playback: playback) {
            Nano7Group(rows: [
                (Nano7GroupedRowContent(title: s(0x0dad_10a9, "Shake to Shuffle"), accessory: .toggle(shakeToShuffle)),
                 { shakeToShuffle.toggle() }),
            ], router: router)
        }
    }

    private var dateTimeScreen: some View {
        let st = clock.settings
        // Emulator (`run/nano7-phone-a/ref/07`): one group, Date, Time, Time Zone, 24 Hour
        // Clock, Time On Wake, Clock Face; Clock Face has no subtitle. Date, Time and
        // Time Zone are the iPhone's (left out, see the doc's Settings table).
        var rows: [(content: Nano7GroupedRowContent, action: (() -> Void)?)] = [
            (Nano7GroupedRowContent(title: s(0x0dad_0c4a, "24 Hour Clock"), accessory: .toggle(clock.use24Hour)),
             { clock.settings.use24Hour = !clock.use24Hour }),
            (Nano7GroupedRowContent(title: s(0x0dad_0b54, "Time On Wake"), accessory: .toggle(st.timeOnWake)),
             { clock.settings.timeOnWake.toggle() }),
            (Nano7GroupedRowContent(title: s(0x0dad_0c4e, "Clock Face")), { router.push(.clockFace) }),
        ]
        // Guide: "If iPod nano is set to any other clock face, World Clock doesn't appear".
        // Its place in the list was not seen on the emulator (inferred: last).
        if st.face == .world {
            rows.append((Nano7GroupedRowContent(title: s(0x0dad_0c51, "World Clock")), { router.push(.worldClock) }))
        }
        return Nano7GroupedScreen(title: s(0x0dad_10a7, "Date & Time"), playback: playback) {
            Nano7Group(rows: rows, router: router)
        }
    }

    private var worldClockScreen: some View {
        Nano7GroupedScreen(title: s(0x0dad_0c53, "World Clocks"), playback: playback) {
            Nano7Group(rows: [
                (Nano7GroupedRowContent(title: s(0x0dad_0c52, "Current Time Zone"),
                                        subtitle: Nano7WorldCities.name(TimeZone.current.identifier), accessory: .none), nil),
            ], router: router)
            Nano7Group(rows: clock.settings.worldClocks.prefix(2).enumerated().map { i, id in
                (Nano7GroupedRowContent(title: Nano7WorldCities.name(id),
                                        subtitle: TimeZone(identifier: id).map(gmt)), { router.push(.worldRegion(slot: i)) })
            }, router: router)
        }
    }

    private func gmt(_ z: TimeZone) -> String {
        let m = z.secondsFromGMT() / 60
        if m == 0 { return s(0x0dad_0c4d, "GMT") }
        let fmt = m < 0 ? s(0x0dad_0c4b, "GMT - %02d:%02d") : s(0x0dad_0c4c, "GMT + %02d:%02d")
        return String(format: fmt, abs(m) / 60, abs(m) % 60)
    }

    private func worldRegionScreen(_ slot: Int) -> some View {
        Nano7GroupedScreen(title: s(0x0dad_0b50, "Town/City"), playback: playback) {
            Nano7Group(rows: Nano7WorldCities.regions.map { r in
                (Nano7GroupedRowContent(title: s(r.key, r.english)), { router.push(.worldCity(slot: slot, region: r.english)) })
            }, router: router)
        }
    }

    private func worldCityScreen(_ slot: Int, _ region: String) -> some View {
        let current = clock.settings.worldClocks.indices.contains(slot) ? clock.settings.worldClocks[slot] : ""
        return Nano7GroupedScreen(title: s(0x0dad_0b50, "Town/City"), playback: playback) {
            Nano7Group(rows: Nano7WorldCities.cities(in: region).map { id in
                (Nano7GroupedRowContent(title: Nano7WorldCities.name(id), accessory: id == current ? .checkmark : .none), {
                    var list = clock.settings.worldClocks
                    while list.count < 2 { list.append("UTC") }
                    list[slot] = id
                    clock.settings.worldClocks = list
                    router.back()
                    router.back()
                })
            }, router: router)
        }
    }

    private func languageName(_ code: String?) -> String {
        switch code {
        case "en": s(0x0dad_0d12, "English")
        case "zh_TW": s(0x0dad_0d26, "Chinese (Traditional)")
        default: t.iPhoneLanguage
        }
    }

    /// The nano offers its languages; the app has the firmware strings in English and
    /// Traditional Chinese, so those two, or the iPhone's.
    private var languageScreen: some View {
        Nano7GroupedScreen(title: s(0x0dad_10ae, "Language"), playback: playback) {
            Nano7Group(rows: [nil, "en", "zh_TW"].map { (code: String?) in
                (Nano7GroupedRowContent(title: languageName(code),
                                        accessory: clock.settings.language == code ? .checkmark : .none),
                 { clock.settings.language = code })
            }, router: router)
        }
    }

    // MARK: Music Account

    private var accountScreen: some View {
        let web = accounts.availability(of: .web)
        let current = accounts.current
        return Nano7GroupedScreen(title: t.musicAccount, playback: playback) {
            Nano7Group(rows: [
                (Nano7GroupedRowContent(title: accountName(.device),
                                        accessory: accounts.effectiveKind == .device ? .checkmark : .none),
                 { accounts.choose(.device) }),
                (Nano7GroupedRowContent(title: accountName(.web),
                                        subtitle: web == .notConfigured ? t.notSetUp : nil,
                                        accessory: accounts.effectiveKind == .web ? .checkmark : .none,
                                        enabled: web != .notConfigured),
                 { chooseWeb() }),
            ], router: router)
            switch current.access {
            case .needsAuthorization, .failed:
                Nano7Group(rows: [
                    (Nano7GroupedRowContent(title: current.kind == .device ? t.allowAccess : t.signIn, accessory: .none, centred: true),
                     { Task { await current.authorize() } }),
                ], router: router)
            case .denied:
                Nano7Group(rows: [(Nano7GroupedRowContent(title: t.noAccess, subtitle: t.noAccessHint, accessory: .none), nil)],
                           router: router)
            case .authorizing, .ready, .notConfigured:
                EmptyView()
            }
            if let w = accounts.web, accounts.effectiveKind == .web, w.isSignedIn {
                Nano7Group(rows: [
                    (Nano7GroupedRowContent(title: t.signOut, accessory: .none, centred: true), { w.signOut() }),
                ], router: router)
            }
        }
    }

    private func chooseWeb() {
        // Like the native page did: choosing the in-app account selects it, and the
        // "Sign In" row below then opens Apple's page (native sheet).
        accounts.choose(.web)
    }

    private func accountName(_ kind: MusicAccountKind) -> String {
        kind == .device ? t.thisIPhone : t.inApp
    }

    // MARK: Apple Watch

    /// The watch's own storage, or nil: a simulated watch reports the Mac's disk
    /// (`WatchStorageDisplay`).
    private var storage: (total: Int64, free: Int64)? {
        #if targetEnvironment(simulator)
        let simulated = true
        #else
        let simulated = false
        #endif
        return WatchStorageDisplay.shown(sync.inventory?.capacity, reportedBySimulator: simulated)
    }

    private var watchStatus: String {
        if !sync.link.isPaired { return t.notPaired }
        if let s = storage { return t.available(CapacityBar.format(s.free)) }
        return sync.link.isReachable ? t.connected : t.paired
    }

    private var watchScreen: some View {
        Nano7GroupedScreen(title: "Apple Watch", playback: playback) {
            Nano7Group(rows: [
                (Nano7GroupedRowContent(title: Nano7Assets.shared.string(0x0dad_1079, "Capacity"),
                                        subtitle: storage.map { CapacityBar.format($0.total) } ?? "—",
                                        accessory: .none), nil),
                (Nano7GroupedRowContent(title: Nano7Assets.shared.string(0x0dad_1085, "Available"),
                                        subtitle: storage.map { CapacityBar.format($0.free) } ?? "—",
                                        accessory: .none), nil),
                (Nano7GroupedRowContent(title: t.lastSync,
                                        subtitle: sync.lastSyncDate?.formatted(date: .abbreviated, time: .shortened) ?? t.never,
                                        accessory: .none), nil),
                (Nano7GroupedRowContent(title: t.status, subtitle: sync.phase.text, accessory: .none), nil),
            ], router: router)
            Nano7Group(rows: [
                (Nano7GroupedRowContent(title: sync.isSyncing ? t.syncing : t.syncNow, accessory: .none, centred: true,
                                        enabled: !sync.isSyncing && !sync.watchNeedsNewerPhone),
                 { Task { await sync.syncNow() } }),
            ], router: router)
            Nano7Group(rows: [
                (Nano7GroupedRowContent(title: t.whatSyncs, subtitle: t.whatSyncsSubtitle), { router.sheet = .watchContent }),
            ], router: router)
        }
    }

    // MARK: Body colour

    private var currentColor: Nano7BodyColor { Nano7BodyColor.named(bodyColorID) }

    /// The 2012 and 2015 colours; the body behind the screen changes as soon as one
    /// is chosen.
    private var colorScreen: some View {
        Nano7GroupedScreen(title: t.bodyColor, playback: playback) {
            ForEach([Nano7BodyColor.models2012, Nano7BodyColor.models2015], id: \.first!.year) { models in
                Nano7GroupHeader(text: "\(models[0].year)")
                Nano7Group(rows: models.map { c in
                    (Nano7GroupedRowContent(title: c.name(chinese: t.zh),
                                            accessory: currentColor.id == c.id ? .checkmark : .none),
                     { bodyColorID = c.id })
                }, router: router)
            }
        }
    }

    // MARK: 外觀（使用者要求的擴充，非韌體）

    private var faceScreen: some View {
        Nano7GroupedScreen(title: t.face, playback: playback) {
            Nano7Group(rows: AppFace.choices.map { face in
                (Nano7GroupedRowContent(title: face.name,
                                        accessory: FaceSwitch.shared.face == face ? .checkmark : .none),
                 { FaceSwitch.shared.change(to: face) })
            }, router: router)
        }
    }

    // MARK: Imported songs

    private var importedScreen: some View {
        let songs = imported.library.sortedByTitle
        return Nano7GroupedScreen(title: t.importedSongs, playback: playback) {
            Nano7Group(rows: [
                (Nano7GroupedRowContent(title: t.importFromFiles, accessory: .none, centred: true),
                 { router.importingFiles = true }),
            ], router: router)
            if !songs.isEmpty {
                Nano7Group(rows: songs.map { s in
                    (Nano7GroupedRowContent(title: s.title, subtitle: s.artist.isEmpty ? s.originalName : s.artist),
                     { router.push(.importedSong(s.id)) })
                }, router: router)
            }
            if let r = imported.lastResult {
                Nano7Group(rows: [(Nano7GroupedRowContent(title: r, accessory: .none), nil)], router: router)
            }
        }
    }

    private func importedSongScreen(_ id: String) -> some View {
        let song = imported.library.songs.first { $0.id == id }
        return Nano7GroupedScreen(title: song?.title ?? "", playback: playback) {
            if let song {
                Nano7Group(rows: [
                    (Nano7GroupedRowContent(title: song.artist.isEmpty ? Nano7Assets.shared.string(Nano7StringKey.unknownArtist, "Unknown Artist") : song.artist,
                                            subtitle: song.originalName, accessory: .none), nil),
                    (Nano7GroupedRowContent(title: Nano7Clock.duration(song.duration),
                                            subtitle: CapacityBar.format(song.byteCount), accessory: .none), nil),
                ], router: router)
                Nano7Group(rows: [
                    (Nano7GroupedRowContent(title: Nano7Assets.shared.string(0x0dad_0b51, "Delete"), accessory: .none, centred: true), {
                        imported.delete(id: id)
                        Task { await sync.music.load() }
                        router.back()
                    }),
                ], router: router)
            }
        }
    }
}

/// The iPhone group's words. Not in the firmware (the nano has none of these
/// features); short, in the nano's wording style. Firmware strings are used where one
/// fits (Playlists, Capacity, Available, Delete, Settings).
struct Nano7SettingsText {
    let zh: Bool
    init(language: String) { zh = language == "zh_TW" }

    var musicAccount: String { zh ? "音樂帳號" : "Music Account" }
    var thisIPhone: String { zh ? "這台 iPhone" : "This iPhone" }
    var inApp: String { zh ? "App 內登入" : "In-App Account" }
    var notSetUp: String { zh ? "尚未設定" : "Not Set Up" }
    var allowAccess: String { zh ? "允許取用 Apple Music" : "Allow Apple Music" }
    var signIn: String { zh ? "登入" : "Sign In" }
    var signOut: String { zh ? "登出" : "Sign Out" }
    var noAccess: String { zh ? "無法取用 Apple Music" : "No Access" }
    var noAccessHint: String { zh ? "到 iPhone 的「設定」開啟" : "Turn on in iPhone Settings" }
    var editInAppleMusic: String { zh ? "在 Apple Music 編輯" : "Edit in Apple Music" }
    var face: String { zh ? "外觀" : "Appearance" }
    var bodyColor: String { zh ? "機身顏色" : "Color" }
    var importedSongs: String { zh ? "匯入的歌曲" : "Imported Songs" }
    var importedVideos: String { zh ? "匯入的影片" : "Imported Videos" }
    var importFromFiles: String { zh ? "從「檔案」匯入" : "Import from Files" }
    func songCount(_ n: Int) -> String { zh ? "\(n) 首" : (n == 1 ? "1 song" : "\(n) songs") }
    func videoCount(_ n: Int) -> String { zh ? "\(n) 部" : (n == 1 ? "1 video" : "\(n) videos") }
    var podcasts: String { zh ? "Podcast 訂閱" : "Podcasts" }
    func subscriptions(_ n: Int) -> String { zh ? "\(n) 個訂閱" : (n == 1 ? "1 subscription" : "\(n) subscriptions") }
    var notPaired: String { zh ? "沒有配對" : "Not Paired" }
    var paired: String { zh ? "已配對" : "Paired" }
    var connected: String { zh ? "已連線" : "Connected" }
    func available(_ s: String) -> String { zh ? "可用 \(s)" : "\(s) Available" }
    var lastSync: String { zh ? "上次同步" : "Last Sync" }
    var never: String { zh ? "從未" : "Never" }
    var status: String { zh ? "狀態" : "Status" }
    var syncNow: String { zh ? "立即同步" : "Sync Now" }
    var syncing: String { zh ? "正在同步…" : "Syncing…" }
    var whatSyncs: String { zh ? "同步的內容" : "What Syncs" }
    var whatSyncsSubtitle: String { zh ? "音樂、語音備忘錄、照片" : "Music, Voice Memos, Photos" }
    var resetSettings: String { zh ? "重置設定" : "Reset Settings" }
    var iPhoneLanguage: String { zh ? "與 iPhone 相同" : "Same as iPhone" }
    var stopMusic: String { zh ? "停止音樂" : "Stop Music" }
    var sleepTimerBody: String { zh ? "睡眠計時器結束。按「停止音樂」。" : "Sleep timer ended. Press Stop Music." }
    var iPhoneModel: String { zh ? "iPhone 型號" : "iPhone Model" }
    var selectMorePhotos: String { zh ? "選擇更多照片…" : "Select More Photos…" }
    /// Settings › Radio › Location's first row. 使用者要求的擴充，非韌體: the firmware has
    /// no "Automatic" string.
    var automatic: String { zh ? "自動" : "Automatic" }

    // 組合鍵（補充 2）：使用者要求的擴充（非韌體）。
    var comboKey: String { zh ? "組合鍵" : "Combo Key" }
    func comboKeySubtitle(_ n: Int) -> String {
        if n == 0 { return zh ? "設定音量鍵與操作按鈕" : "Action Button and volume keys" }
        if zh { return "\(n) 副耳機" }
        return n == 1 ? "1 headphone" : "\(n) headphones"
    }
    var noHeadphones: String { zh ? "尚未記住耳機" : "No Headphones Yet" }
    var maxHeadphonesText: String { zh ? "最多 3 副" : "Up to 3" }
    func modeName(_ mode: ComboKeyNoiseMode) -> String {
        switch mode {
        case .noiseCancellation: zh ? "降噪" : "Noise Cancellation"
        case .transparency: zh ? "通透" : "Transparency"
        }
    }
    func slotSubtitle(slot: Int, mode: String) -> String {
        zh ? "第 \(slot) 副・\(mode)" : "Slot \(slot) · \(mode)"
    }
    var currentMode: String { zh ? "目前模式" : "Current Mode" }
    var moveUp: String { zh ? "上移" : "Move Up" }
    var moveDown: String { zh ? "下移" : "Move Down" }
    var delete: String { zh ? "刪除" : "Delete" }
    var addToShortcuts: String { zh ? "加入捷徑" : "Add to Shortcuts" }
    var pressesHeader: String { zh ? "按法" : "Presses" }
    var pressRows: [(press: String, action: String)] {
        [
            (zh ? "沒按音量鍵" : "No volume press", zh ? "降噪與通透互切" : "Toggle noise control"),
            (zh ? "音量減 1 下" : "Volume down once", zh ? "下一首" : "Next Track"),
            (zh ? "音量加 1 下" : "Volume up once", zh ? "上一首" : "Previous Track"),
            (zh ? "音量減 2 下" : "Volume down twice", zh ? "快轉 30 秒" : "Forward 30 Seconds"),
            (zh ? "音量加 2 下" : "Volume up twice", zh ? "倒退 15 秒" : "Backward 15 Seconds"),
        ]
    }
    var comboEmptyHint: String {
        zh ? "接上藍牙耳機並用組合鍵一次後會記在這裡，最多 3 副。"
            : "Connect a Bluetooth headphone and use Combo Key once to remember it here (up to 3)."
    }
    var comboPauseNote: String {
        zh ? "切到通透時暫停播放，切回降噪時繼續播放。"
            : "Switching to Transparency pauses playback; back to Noise Cancellation resumes it."
    }
    var comboImportNote: String {
        zh ? "匯入後打開捷徑，把三個分支的「路徑」依序選成第 1、2、3 副耳機，順序要和本頁一致。targetMode 是空白時會跳過該步。"
            : "After importing, open the shortcut and choose the route for each of the three branches in the same order as slots 1, 2 and 3 on this page. The step is skipped when Target Mode is empty."
    }
    var comboSlotZeroNote: String {
        zh ? "沒接耳機時（欄位 0）切換靜音模式。"
            : "Slot 0 (no headphone) toggles Silent Mode."
    }
}

/// Settings › General › About: songs, capacity, available, version (guide: "Capacity
/// and amount of space available; number of songs…; serial number, model, and software
/// version"). Capacity is the iPhone's storage; the serial number is not readable.
struct Nano7AboutScreen: View {
    let router: Nano7Router
    let playback: PlayerPlayback
    let accounts: MusicAccountModel
    let imported: ImportedSongStore
    @State private var songs: Int?

    private func s(_ key: UInt32, _ en: String) -> String { Nano7Assets.shared.string(key, en) }

    var body: some View {
        let disk = Self.disk()
        Nano7GroupedScreen(title: s(0x0dad_109c, "About"), playback: playback) {
            Nano7Group(rows: [
                (Nano7GroupedRowContent(title: s(0x0dad_1076, "Songs"), subtitle: songs.map { "\($0)" } ?? "—", accessory: .none), nil),
            ], router: router)
            Nano7Group(rows: [
                (Nano7GroupedRowContent(title: s(0x0dad_1079, "Capacity"), subtitle: disk.map { CapacityBar.format($0.total) } ?? "—",
                                        accessory: .none), nil),
                (Nano7GroupedRowContent(title: s(0x0dad_1085, "Available"), subtitle: disk.map { CapacityBar.format($0.free) } ?? "—",
                                        accessory: .none), nil),
                (Nano7GroupedRowContent(title: s(0x0dad_1074, "Version"), subtitle: Self.version, accessory: .none), nil),
                (Nano7GroupedRowContent(title: s(0x0dad_1075, "Model"), subtitle: Self.model, accessory: .none), nil),
            ], router: router)
            // 使用者要求的擴充（非韌體）：連按「版本」五下換外觀。The row looks and
            // answers a touch as the original's: it does not light up.
            .overlay(alignment: .top) {
                Color.clear
                    .frame(width: Nano7GroupedList.groupWidth, height: 58)
                    .contentShape(.rect)
                    .onTapGesture { FaceSwitch.shared.versionTapped() }
                    .offset(y: 56 + 58)
                    .accessibilityHidden(true)
            }
            #if PUBLIC_EDITION
            Nano7Group(rows: [
                (Nano7GroupedRowContent(title: "ClioPod", subtitle: "App Store", accessory: .none), {
                    UIApplication.shared.open(URL(string: "https://apps.apple.com/us/app/cliopod/id6849781247")!)
                }),
            ], router: router)
            #endif
        }
        .task(id: accounts.current.revision) {
            let library = (try? await accounts.current.library(.song).count) ?? 0
            songs = library + imported.library.songs.count
        }
    }

    static func disk() -> (total: Int64, free: Int64)? {
        let url = URL(fileURLWithPath: NSHomeDirectory())
        guard let v = try? url.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey]),
              let total = v.volumeTotalCapacity, let free = v.volumeAvailableCapacityForImportantUsage else { return nil }
        return (Int64(total), free)
    }

    static var version: String {
        let i = Bundle.main.infoDictionary
        return "\(i?["CFBundleShortVersionString"] as? String ?? "?") (\(i?["CFBundleVersion"] as? String ?? "?"))"
    }

    /// The iPhone model name from its hardware identifier (Core `Nano7DeviceModel`);
    /// in the Simulator, the model it simulates (not `arm64`).
    static var model: String { Nano7DeviceModel.currentName() }
}

/// Settings › General › Date & Time › Clock Face: the six faces as the firmware's
/// 117×200 thumbnails in the body's colour, the chosen one framed (`n7_1160`); tap
/// one, then Set (guide).
struct Nano7ClockFacePicker: View {
    let router: Nano7Router
    let clock: Nano7ClockModel
    let bodyID: String
    let playback: PlayerPlayback
    @State private var choice: PlayerClockFaceKind?

    var body: some View {
        let current = choice ?? clock.settings.face
        ZStack(alignment: .topLeading) {
            VStack(spacing: 0) {
                Nano7TitleBar(title: Nano7Assets.shared.string(0x0dad_0c4e, "Clock Face"), playback: playback)
                ScrollView {
                    LazyVGrid(columns: [GridItem(.fixed(117), spacing: 2), GridItem(.fixed(117), spacing: 2)], spacing: 2) {
                        ForEach(PlayerClockFaceKind.allCases, id: \.self) { f in
                            Button { choice = f } label: {
                                ZStack {
                                    N7Image(index: PlayerFaceTone.thumbnail(f, bodyID: bodyID), width: 117, height: 200)
                                    if f == current { N7Image(index: 1160, width: 117, height: 200) }
                                }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(String(format: Nano7Assets.shared.string(f == current ? 0x0dad_0c50 : 0x0dad_0c4f,
                                                                                        "Clock face %d"), f.rawValue + 1))
                        }
                    }
                    .padding(.vertical, 2)
                    Color.clear.frame(height: 60)
                }
                .background(Color.black)
            }
            Nano7ButtonBar(cancel: { router.back() }, set: {
                if let choice { clock.settings.face = choice }
                router.back()
            })
            .offset(y: 432 - 60)
        }
        .frame(width: 240, height: 432, alignment: .topLeading)
    }
}

/// Settings › General › Wallpaper (`Wallpaper_Grid_Screen`, guide p. 12): the thumbnails
/// in the clock face picker's grid; a tap shows the wallpaper full screen.
struct Nano7WallpaperGrid: View {
    let router: Nano7Router
    let bodyID: String
    let playback: PlayerPlayback
    @AppStorage(Nano7Wallpaper.defaultsKey) private var current = 0

    var body: some View {
        VStack(spacing: 0) {
            Nano7TitleBar(title: Nano7Assets.shared.string(0x0dad_10b3, "Wallpaper"), playback: playback)
            ScrollView {
                LazyVGrid(columns: [GridItem(.fixed(117), spacing: 2), GridItem(.fixed(117), spacing: 2)], spacing: 2) {
                    ForEach(0..<Nano7Wallpaper.count, id: \.self) { i in
                        Button { router.tapRow { router.push(.wallpaperPreview(i)) } } label: {
                            ZStack {
                                N7Image(index: Nano7Wallpaper.thumbnail(i, bodyID: bodyID), width: 117, height: 200)
                                if i == current { N7Image(index: 1160, width: 117, height: 200) }
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Nano7Assets.shared.string(0x0dad_10b3, "Wallpaper") + " \(i + 1)")
                        .accessibilityAddTraits(i == current ? .isSelected : [])
                    }
                }
                .padding(.vertical, 2)
            }
            .background(Color.black)
        }
        .frame(width: 240, height: 432, alignment: .topLeading)
    }
}

/// `Wallpaper_FullScreen_Screen`: the wallpaper, Cancel and Set.
struct Nano7WallpaperPreview: View {
    let router: Nano7Router
    let choice: Int
    let bodyID: String

    var body: some View {
        ZStack(alignment: .topLeading) {
            N7Image(index: Nano7Wallpaper.image(choice, bodyID: bodyID), width: 240, height: 432)
                .accessibilityHidden(true)
            Nano7ButtonBar(cancel: { router.back() }, set: {
                UserDefaults.standard.set(choice, forKey: Nano7Wallpaper.defaultsKey)
                router.back()
            })
            .offset(y: 432 - 60)
        }
        .frame(width: 240, height: 432, alignment: .topLeading)
    }
}

/// Reset Settings → Reset or Cancel (firmware 0x0dad0ae4 / 0x0dad0ae5), as a sheet
/// rising over the list (drawing inferred).
struct Nano7ResetSheet: View {
    let cancel: () -> Void
    let reset: () -> Void

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.opacity(0.4)
            LinearGradient(colors: [Color(white: 0.35, opacity: 0.96), Color(white: 0.1, opacity: 0.96)],
                           startPoint: .top, endPoint: .bottom)
                .frame(width: 240, height: 128)
                .offset(y: 304)
            Nano7FirmwareButton(title: Nano7Assets.shared.string(0x0dad_0ae4, "Reset"), style: .red, width: 226, action: reset)
                .offset(x: 7, y: 316)
            Nano7FirmwareButton(title: Nano7Assets.shared.string(0x0dad_0ae5, "Cancel"), style: .grey, width: 226, action: cancel)
                .offset(x: 7, y: 372)
        }
        .frame(width: 240, height: 432, alignment: .topLeading)
    }
}

/// 使用者要求的擴充（非韌體）. A grouped-list row that opens the system's audio output
/// picker: a transparent `AVRoutePickerView` lies over the row, so a tap anywhere on
/// the row asks the system for its device list; the picker's look is the system's.
private struct Nano7RoutePickerRow: View {
    let title: String
    let subtitle: String

    var body: some View {
        let r = Nano7GroupedList.cornerRadius
        let shape = RoundedRectangle(cornerRadius: r, style: .circular)
        ZStack {
            Nano7GroupedRowLabel(content: Nano7GroupedRowContent(title: title, subtitle: subtitle, accessory: .chevron),
                                 position: .single, selected: false)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            Nano7RoutePickerRepresentable(label: "\(title), \(subtitle)")
        }
        .frame(width: Nano7GroupedList.groupWidth - 2, height: Nano7GroupedList.rowHeight)
        .background(Color.white, in: shape)
        .clipShape(shape)
        .overlay(shape.strokeBorder(Color(white: Nano7GroupedList.borderGray), lineWidth: 1).padding(-1))
        .frame(width: 240)
    }
}

private struct Nano7RoutePickerRepresentable: UIViewRepresentable {
    let label: String

    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.prioritizesVideoDevices = false
        picker.tintColor = .clear
        // UIKit stops hit-testing a view at alpha ≤ 0.01; the glyph is hidden (clear
        // tint) and the row drawn underneath is what the user sees.
        picker.alpha = 0.02
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        // The row's words for VoiceOver (the drawn label is hidden from it); the
        // system picker's own button keeps its button trait.
        uiView.accessibilityLabel = label
        for v in uiView.subviews {
            v.accessibilityLabel = label
            v.accessibilityTraits = .button
        }
    }
}
