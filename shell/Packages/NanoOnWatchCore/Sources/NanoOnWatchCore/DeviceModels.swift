import Foundation

public enum MusicCategory: String, CaseIterable, Hashable, Sendable {
    case playlists
    case artists
    case albums
    case songs
    case genres
    case composers
    case podcasts
    case audiobooks
    case itunesU
    case geniusMixes
    case compilations
}

public enum PlayerRoute: Hashable, Sendable {
    case clock
    case musicMenu
    case musicList(MusicCategory)
    case nowPlaying
    /// Ticket B: remote control of the iPhone's Now Playing.
    case iphoneRemote
    case radio
    case fitness
    case photos
    case photoDetail(Int)
    case voiceMemos
    case settings
    case settingsGeneral
    case settingsAbout
    /// 外觀（使用者要求的擴充，非韌體）: nano 6 or ClioPod.
    case settingsFace
    case settingsHomeScreen
    case settingsAccessibility
    case settingsMusic
    case settingsRadio
    case settingsClockFace
    case settingsWallpaper
    case settingsDateTime
    case settingsPasscode
    case settingsBrightness
    case settingsBacklight
    case settingsLanguage
    case settingsVolumeLimit
    case settingsSleepWake
    case settingsEQ
    case settingsReset
    case settingsResetLanguage
    /// The albums of one artist or genre (`TMusicAlbumsCntlr`).
    case musicAlbums(MusicAlbumScope)
    /// The songs of an album, artist, composer, playlist or spoken-word collection.
    case musicTracks(MusicTrackScope)
    /// The Genius playlist made from a song, not saved yet.
    case genius(seed: String)
    /// ⓘ on Now Playing: the rating and the songs of the album.
    case nowPlayingAlbum
    /// The categories while songs are being added to a playlist.
    case playlistAdd
    /// "Add to Playlist": which one.
    case playlistPick(trackID: String)
    case radioMenu
    case radioLocalStations
    case radioPresets
    case radioTags
    case radioHistory
    case radioBandSelection
    case radioHDPrograms
    case settingsPhotos
    case photosCollection(PhotoCollection)
    case settingsFitness
    case settingsPowerSong
    case settingsWeight
    case settingsCalibrationReset
    case fitnessCalibration
    /// The firmware's goal presets for a time, distance or calorie run.
    case fitnessGoals(WorkoutGoal.Kind)
    case fitnessPage(FitnessPage)
    case settingsLegal
    case voiceMemoList
    case voiceMemo(String)
    case voiceMemoLabel(String)
    /// ⓘ on the timer: what happens when it ends.
    case timerEnd
    case lapSummary
}

/// `TSilverContextualMenuOverlayCntlr`: the menu shown by a long press on a song.
public struct ContextualMenuState: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case track(String)
    }
    public var kind: Kind
    public var title: String

    public init(kind: Kind, title: String) {
        self.kind = kind
        self.title = title
    }
}

/// A small informational overlay (`TRadioInformationalOverlayCntlr`, `TSilverContextualOverlayCntlr`).
public struct InformationalOverlayState: Equatable, Sendable {
    public var title: String
    public var message: String

    public init(title: String, message: String) {
        self.title = title
        self.message = message
    }
}

public enum RadioRegion: String, CaseIterable, Codable, Sendable {
    case americas = "Americas"
    case asia = "Asia"
    case australia = "Australia"
    case europe = "Europe"
    case japan = "Japan"

    public var minFreq: Double { self == .japan ? 76.0 : 87.5 }
    public var maxFreq: Double {
        switch self {
        case .japan: 90.0
        case .americas, .australia: 107.9
        case .asia, .europe: 108.0
        }
    }
    public var stepMHz: Double {
        switch self {
        case .americas, .australia: 0.2
        case .asia, .europe, .japan: 0.1
        }
    }
}

public struct StopwatchState: Equatable, Sendable {
    public var isRunning: Bool = false
    public var elapsed: TimeInterval = 0
    public var laps: [TimeInterval] = []
    private var lastLapMark: TimeInterval = 0

    public init() {}

    /// A stopwatch kept elsewhere: `lapTimes` are the times on the watch when each lap
    /// ended, newest first (`laps` are the laps' own lengths).
    public init(isRunning: Bool, elapsed: TimeInterval, lapTimes: [TimeInterval]) {
        self.isRunning = isRunning
        self.elapsed = elapsed
        laps = zip(lapTimes, Array(lapTimes.dropFirst()) + [0]).map { $0 - $1 }
        lastLapMark = lapTimes.first ?? 0
    }

    public var lapTimes: [TimeInterval] {
        var total: TimeInterval = 0
        return laps.reversed().map { total += $0; return total }.reversed()
    }

    public mutating func toggleStartStop() {
        isRunning.toggle()
    }

    public mutating func lap() {
        guard isRunning else { return }
        let split = elapsed - lastLapMark
        lastLapMark = elapsed
        laps.insert(split, at: 0)
    }

    public mutating func reset() {
        isRunning = false
        elapsed = 0
        lastLapMark = 0
        laps.removeAll()
    }

    public mutating func tick(dt: TimeInterval) {
        guard isRunning else { return }
        elapsed += dt
    }
}

public enum TimerAction: String, CaseIterable, Codable, Sendable {
    case alarm
    case sleepDevice
}

public struct TimerState: Equatable, Sendable {
    public var durationSeconds: Int = 300 // 5 min default
    public var remaining: TimeInterval = 300
    public var isRunning: Bool = false
    public var isRinging: Bool = false
    public var didTriggerSleep: Bool = false
    public var action: TimerAction = .alarm
    public var alarmTone: String = "Alarm.m4a"

    public static let availableTones = [
        "Alarm.m4a", "Digital.m4a", "Ascending.m4a", "Bell Tower.m4a", "Sonar.m4a"
    ]

    public init() {}

    public mutating func setDuration(seconds: Int) {
        let clamped = max(60, min(86340, seconds))
        durationSeconds = clamped
        if !isRunning {
            remaining = TimeInterval(clamped)
            isRinging = false
            didTriggerSleep = false
        }
    }

    public mutating func start() {
        if remaining <= 0 { remaining = TimeInterval(durationSeconds) }
        isRinging = false
        didTriggerSleep = false
        isRunning = true
    }

    public mutating func pause() {
        isRunning = false
    }

    public mutating func cancel() {
        isRunning = false
        isRinging = false
        didTriggerSleep = false
        remaining = TimeInterval(durationSeconds)
    }

    public mutating func tick(dt: TimeInterval) {
        guard isRunning else { return }
        remaining -= dt
        if remaining <= 0 {
            remaining = 0
            isRunning = false
            switch action {
            case .alarm: isRinging = true
            case .sleepDevice: didTriggerSleep = true
            }
        }
    }
}

public enum PlayerLanguage: String, CaseIterable, Codable, Sendable {
    case en
    case zhTW = "zh_TW"

    public var displayName: String {
        switch self {
        case .en: "English"
        case .zhTW: "繁體中文"
        }
    }
}

public enum EQPreset: String, CaseIterable, Codable, Sendable {
    case off = "Off"
    case acoustic = "Acoustic"
    case bassBooster = "Bass Booster"
    case bassReducer = "Bass Reducer"
    case classical = "Classical"
    case dance = "Dance"
    case deep = "Deep"
    case electronic = "Electronic"
    case flat = "Flat"
    case hipHop = "Hip Hop"
    case jazz = "Jazz"
    case latin = "Latin"
    case loudness = "Loudness"
    case lounge = "Lounge"
    case piano = "Piano"
    case pop = "Pop"
    case rnb = "R&B"
    case rock = "Rock"
    case smallSpeakers = "Small Speakers"
    case spokenWord = "Spoken Word"
    case trebleBooster = "Treble Booster"
    case trebleReducer = "Treble Reducer"
    case vocalBooster = "Vocal Booster"

    /// The preset list is the 0x0dad1065...0x0dad107b string run, in table order.
    public var title: String { rawValue }
}

/// `General.BacklightTimer` / `TCSettings_BacklightTimer`. The labels are the
/// 0x0dad1053...0x0dad105b string run.
public enum BacklightTimer: String, CaseIterable, Codable, Sendable {
    case off = "Off"
    case seconds2 = "2 Seconds"
    case seconds5 = "5 Seconds"
    case seconds10 = "10 Seconds"
    case seconds20 = "20 Seconds"
    case seconds30 = "30 Seconds"
    case onTap = "On Tap"
    case whilePlaying = "While Playing"
    case alwaysOn = "Always On"

    public var titleZhTW: String {
        switch self {
        case .off: "關閉"
        case .seconds2: "2 秒"
        case .seconds5: "5 秒"
        case .seconds10: "10 秒"
        case .seconds20: "20 秒"
        case .seconds30: "30 秒"
        case .onTap: "按下按鍵時"
        case .whilePlaying: "在播放時"
        case .alwaysOn: "保持開啟"
        }
    }

    public func title(_ language: PlayerLanguage) -> String {
        language == .zhTW ? titleZhTW : rawValue
    }
}

/// `General.SleepWakeButton` / `TCSettings_SleepWakeButton`: what a double-click
/// on the sleep/wake button does. The labels are 0x0dad1082...0x0dad1084.
public enum SleepWakeAction: String, CaseIterable, Codable, Sendable {
    case off = "Double Click OFF"
    case playPause = "Play/Pause"
    case nextTrack = "Next Track"

    public var titleZhTW: String {
        switch self {
        case .off: "按兩下關閉"
        case .playPause: "播放∕暫停"
        case .nextTrack: "下一首"
        }
    }

    public func title(_ language: PlayerLanguage) -> String {
        language == .zhTW ? titleZhTW : rawValue
    }
}

/// `TPhotosSettingsCntlr` / `_Duration`: the slideshow interval options
/// (0x0dad0f26–0f2c, 0f27 manual).
public enum PhotoSlideshowDuration: String, CaseIterable, Codable, Sendable {
    case manual = "Manual"
    case seconds2 = "2 Seconds"
    case seconds3 = "3 Seconds"
    case seconds5 = "5 Seconds"
    case seconds10 = "10 Seconds"
    case seconds20 = "20 Seconds"

    /// nil for the manual setting, which waits for a tap.
    public var seconds: TimeInterval? {
        switch self {
        case .manual: nil
        case .seconds2: 2
        case .seconds3: 3
        case .seconds5: 5
        case .seconds10: 10
        case .seconds20: 20
        }
    }

    public var titleZhTW: String {
        switch self {
        case .manual: "手動"
        case .seconds2: "2 秒"
        case .seconds3: "3 秒"
        case .seconds5: "5 秒"
        case .seconds10: "10 秒"
        case .seconds20: "20 秒"
        }
    }

    public func title(_ language: PlayerLanguage) -> String {
        language == .zhTW ? titleZhTW : rawValue
    }
}

/// `TPhotosSettingsCntlr` / `_Transitions` (0x0dad0f2d–0f37).
public enum PhotoTransition: String, CaseIterable, Codable, Sendable {
    case off = "Off"
    case random = "Random"
    case fade = "Fade"
    case slide = "Slide"
    case push = "Push"
    case fadeToBlack = "Fade To Black"
    case zoom = "Zoom"
    case cube = "Cube"
    case flip = "Flip"
    case origami = "Origami"

    public var titleZhTW: String {
        switch self {
        case .off: "無"
        case .random: "隨機"
        case .fade: "融合"
        case .slide: "滑動"
        case .push: "推移"
        case .fadeToBlack: "黑畫面淡出淡入"
        case .zoom: "縮放"
        case .cube: "立方體"
        case .flip: "翻轉"
        case .origami: "摺紙"
        }
    }

    public func title(_ language: PlayerLanguage) -> String {
        language == .zhTW ? titleZhTW : rawValue
    }
}

/// `TPhotosSettingsCntlr` / `_TvOut` (0f38–0f3a, 0ad6).
public enum PhotoTVOut: String, CaseIterable, Codable, Sendable {
    case off = "Off"
    case on = "On"
    case ask = "Ask"

    public var titleZhTW: String {
        switch self {
        case .off: "關閉"
        case .on: "啟用"
        case .ask: "詢問"
        }
    }

    public func title(_ language: PlayerLanguage) -> String {
        language == .zhTW ? titleZhTW : rawValue
    }
}

/// `TPhotosSettingsCntlr` / `_TvSignal`. The table stores no localised label, so the
/// NTSC/PAL names are the standard ones.
public enum PhotoTVSignal: String, CaseIterable, Codable, Sendable {
    case ntsc = "NTSC"
    case pal = "PAL"
}

/// `TChargingModeCntlr` / `TChargingModeLowPowerCntlr` / `TShutdownScreenCntlr`.
public enum SystemScreen: String, Codable, Sendable {
    case charging
    case lowBattery
    case shutdown
}

/// The Photos top-level groups (`TPhotosMenuTopLevelCntlr`, `_Events`, `_Faces`).
public enum PhotoCollection: Hashable, Codable, Sendable {
    case all
    case album(Int)
    case events
    /// One day of synced photos (the Events list groups by day).
    case event(Int)
}

public struct PlayerSettings: Codable, Equatable, Sendable {
    public var clockFace: ClockFaceID = .classicWhite
    public var wallpaper: WallpaperID = .brushedSlate
    public var is24HourTime: Bool = false
    public var wakeToClock: Bool = false
    public var shakeToShuffle: Bool = true
    public var soundCheck: Bool = false
    public var crossfade: Bool = false
    public var whiteOnBlack: Bool = false
    public var monoAudio: Bool = false
    public var eqPreset: EQPreset = .off
    public var radioRegion: RadioRegion = .asia
    public var radioLivePause: Bool = true
    public var brightness: Double = 1.0
    public var backlight: BacklightTimer = .seconds10
    public var sleepWakeAction: SleepWakeAction = .playPause
    public var groupCompilations: Bool = false
    public var volumeLimit: Double = 1.0
    public var photoDuration: PhotoSlideshowDuration = .seconds3
    public var photoTransition: PhotoTransition = .fade
    public var photoRepeat: Bool = true
    public var photoShuffle: Bool = false
    public var photoTVOut: PhotoTVOut = .off
    public var photoTVSignal: PhotoTVSignal = .ntsc
    public var weightKg: Double = 65
    public var powerSongID: String?
    /// Goals of one's own, newest first ("My Workouts", user guide p.35).
    public var customWorkouts: [WorkoutGoal] = []
    public var language: PlayerLanguage = .zhTW
    /// `General.RequirePasscodeLock` — the 4-digit screen lock.
    public var requirePasscodeLock: Bool = false
    /// How the canvas sits on the watch: fill the screen (default) or the original 1:1.
    /// A watch-host setting, not a nano one: "Reset Settings" keeps it.
    public var displayMode: PlayerDisplayMode = .fill

    public init() {}

    /// Decoded field by field so a settings blob written before a key existed still loads.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        clockFace = try c.decodeIfPresent(ClockFaceID.self, forKey: .clockFace) ?? .classicWhite
        wallpaper = try c.decodeIfPresent(WallpaperID.self, forKey: .wallpaper) ?? .brushedSlate
        is24HourTime = try c.decodeIfPresent(Bool.self, forKey: .is24HourTime) ?? false
        wakeToClock = try c.decodeIfPresent(Bool.self, forKey: .wakeToClock) ?? false
        shakeToShuffle = try c.decodeIfPresent(Bool.self, forKey: .shakeToShuffle) ?? true
        soundCheck = try c.decodeIfPresent(Bool.self, forKey: .soundCheck) ?? false
        crossfade = try c.decodeIfPresent(Bool.self, forKey: .crossfade) ?? false
        whiteOnBlack = try c.decodeIfPresent(Bool.self, forKey: .whiteOnBlack) ?? false
        monoAudio = try c.decodeIfPresent(Bool.self, forKey: .monoAudio) ?? false
        eqPreset = try c.decodeIfPresent(EQPreset.self, forKey: .eqPreset) ?? .off
        radioRegion = try c.decodeIfPresent(RadioRegion.self, forKey: .radioRegion) ?? .asia
        radioLivePause = try c.decodeIfPresent(Bool.self, forKey: .radioLivePause) ?? true
        brightness = try c.decodeIfPresent(Double.self, forKey: .brightness) ?? 1.0
        backlight = try c.decodeIfPresent(BacklightTimer.self, forKey: .backlight) ?? .seconds10
        sleepWakeAction = try c.decodeIfPresent(SleepWakeAction.self, forKey: .sleepWakeAction) ?? .playPause
        groupCompilations = try c.decodeIfPresent(Bool.self, forKey: .groupCompilations) ?? false
        volumeLimit = try c.decodeIfPresent(Double.self, forKey: .volumeLimit) ?? 1.0
        photoDuration = try c.decodeIfPresent(PhotoSlideshowDuration.self, forKey: .photoDuration) ?? .seconds3
        photoTransition = try c.decodeIfPresent(PhotoTransition.self, forKey: .photoTransition) ?? .fade
        photoRepeat = try c.decodeIfPresent(Bool.self, forKey: .photoRepeat) ?? true
        photoShuffle = try c.decodeIfPresent(Bool.self, forKey: .photoShuffle) ?? false
        photoTVOut = try c.decodeIfPresent(PhotoTVOut.self, forKey: .photoTVOut) ?? .off
        photoTVSignal = try c.decodeIfPresent(PhotoTVSignal.self, forKey: .photoTVSignal) ?? .ntsc
        weightKg = try c.decodeIfPresent(Double.self, forKey: .weightKg) ?? 65
        powerSongID = try c.decodeIfPresent(String.self, forKey: .powerSongID)
        customWorkouts = try c.decodeIfPresent([WorkoutGoal].self, forKey: .customWorkouts) ?? []
        language = try c.decodeIfPresent(PlayerLanguage.self, forKey: .language) ?? .zhTW
        requirePasscodeLock = try c.decodeIfPresent(Bool.self, forKey: .requirePasscodeLock) ?? false
        displayMode = try c.decodeIfPresent(PlayerDisplayMode.self, forKey: .displayMode) ?? .fill
    }
}

/// How the 240-unit-wide nano canvas sits on the watch screen.
public enum PlayerDisplayMode: String, CaseIterable, Codable, Sendable {
    /// The canvas fills the whole screen: 240 wide, as tall as the screen's aspect allows.
    case fill
    /// The original 1:1 screen: a 240x240 canvas in the largest fully visible square,
    /// black around it.
    case square
}

#if !CLIO_STORE
public typealias NanoRoute = PlayerRoute
public typealias NanoLanguage = PlayerLanguage
public typealias NanoSettings = PlayerSettings
public typealias NanoDisplayMode = PlayerDisplayMode
#endif
