import Foundation

/// The round Home button below the nano 7 screen on the iPhone.
///
/// Behaviour, from the iPod nano (7th generation) User Guide: press once to go to the
/// Home screen, press twice to go to Now Playing, press three times for the
/// accessibility shortcut (Settings › General › Accessibility › Triple-click Home,
/// off by default). The guide gives the Home button held alone no action of its own
/// (only Sleep/Wake + Home for six seconds resets the iPod), and on the 1.1.2
/// emulator a 2-second hold returned to the Home screen like a short press
/// (build/pixo-glm/home-input/fix2-01, trial 6). So a hold is a press, acted on at
/// release, and it starts a new click sequence.
public struct Nano7HomeButton: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case goHome
        case nowPlaying
        case accessibilityShortcut
    }

    /// The next press counts as a double or triple click if it starts this soon after
    /// the previous release (iOS's double-click interval).
    public static let multiClickInterval: TimeInterval = 0.5
    /// A press held longer than this is a single press (it ends a click sequence).
    public static let holdThreshold: TimeInterval = 0.5

    public private(set) var isDown = false
    private var downAt: TimeInterval = 0
    private var lastUp: TimeInterval?
    public private(set) var clickCount = 0

    public init() {}

    public mutating func press(at time: TimeInterval) {
        guard !isDown else { return }
        isDown = true
        if let last = lastUp, time - last <= Self.multiClickInterval, time >= last {
            clickCount += 1
        } else {
            clickCount = 1
        }
        downAt = time
    }

    /// What the release does. `hasNowPlaying`: something is playing or paused.
    /// `shortcutEnabled`: the Triple-click Home setting is not Off.
    public mutating func release(at time: TimeInterval, hasNowPlaying: Bool,
                                 shortcutEnabled: Bool = false) -> Action? {
        guard isDown else { return nil }
        isDown = false
        if time - downAt > Self.holdThreshold {
            clickCount = 1
            lastUp = nil
            return .goHome
        }
        lastUp = time
        switch clickCount {
        case 1:
            return .goHome
        case 2:
            return hasNowPlaying ? .nowPlaying : nil
        case 3:
            return shortcutEnabled ? .accessibilityShortcut : nil
        default:
            clickCount = 1
            return .goHome
        }
    }

    /// The touch was cancelled (for example the app went to the background).
    public mutating func cancel() {
        isDown = false
        clickCount = 0
        lastUp = nil
    }
}

/// Every duration and curve of the iPhone's nano 7 screens, in one table.
///
/// The `PixoTiming` rows are read from the 1.1.2 OS (`Nano7PixoAnimation.swift`; table
/// and addresses in docs/NANO7-PHONE-SKIN.md, "Pixo OS 動畫參數（韌體）"). The
/// `NanoTiming` rows have no counterpart that was found in the firmware (paging, jiggle,
/// the Home button's highlight, a swipe back that is let go early): they are not
/// evidence, only the app's own values. `Nano7TransitionTimingTests` pins each row.
public enum Nano7Transitions {
    /// A list pushes or pops: the screen slides 240 px (`fullscreen_slide_transitions`,
    /// T10N 0x0dad1859 in / 0x0dad185c out).
    public static let navigationPush = PixoTiming(270, .linear, resource: 0x0dad_1859)
    /// An app opens: its frame grows from the icon's rect to the screen
    /// (`springboard_launch_transition`, T10N 0x0dad1874).
    public static let appOpen = PixoTiming(270, .quadEaseOut, resource: 0x0dad_1874)
    /// The Home button closes an app: its frame shrinks to the icon's rect while it
    /// fades out (`poptotop_transition`, T10N 0x0dad1875).
    public static let appClose = PixoTiming(245, .linear, resource: 0x0dad_1875)
    /// Now Playing turns to the album's track list and back. The OS has no 3D flip here:
    /// `Touch_NowPlaying_Backside_Transitions` slides the list in from +240 px over the
    /// held front (T10N 0x0dad1859 in, 0x0dad185d out to +240).
    public static let trackListSlide = PixoSlide(
        timing: PixoTiming(270, .linear, resource: 0x0dad_1859), distance: 240)
    /// Now Playing's controls appear on tap (`Touch_NowPlaying_Overlay_Transitions`
    /// trigger 8, T10N 0x0dad1870).
    public static let nowPlayingControlsShow = PixoTiming(120, .linear, resource: 0x0dad_1870)
    /// … and hide (T10N 0x0dad1871).
    public static let nowPlayingControlsHide = PixoTiming(300, .linear, resource: 0x0dad_1871)
    /// The radio's controls appear (`Touch_NowPlayingRadio_OverlayControls`, T10N
    /// 0x0dad189f: 175 ms after a 175 ms delay).
    public static let radioControlsShow = PixoTiming(175, .quadEaseOut, delayMS: 175, resource: 0x0dad_189f)
    /// … and hide (T10N 0x0dad18a0).
    public static let radioControlsHide = PixoTiming(120, .quadEaseIn, resource: 0x0dad_18a0)
    /// A released swipe back that goes back: the screen slides off to the right, as a
    /// pop does (T10N 0x0dad185d). Which transition the OS runs after a swipe was not
    /// traced; this is the pop's.
    public static let swipeBackFinish = PixoTiming(270, .linear, resource: 0x0dad_185d)

    /// NOT FROM FIRMWARE. The Home screen settles on a page after a swipe. The OS pages
    /// with its scroll view (`PixoScroll`), whose snap was not found.
    public static let homePageSettle = NanoTiming(.easeOut, 0.3)
    /// NOT FROM FIRMWARE. The Home button's pressed highlight (a hardware button on the
    /// original).
    public static let homeButtonHighlight = NanoTiming(.easeOut, 0.1)
    /// NOT FROM FIRMWARE. A released swipe back that does not go back.
    public static let swipeBackSettle = NanoTiming(.easeOut, 0.25)
    /// Jiggle mode turns on and off with no transition (TSBItemView 0x081b71f0 starts or
    /// stops the swing directly); the swing itself is `PixoJiggle`.
    public static let homeEditToggleAnimates = false
    /// NOT FROM FIRMWARE. A dragged icon dropped in jiggle mode moves to its slot (the
    /// OS's drop was not traced).
    public static let homeIconDrop = NanoTiming(.easeInOut, 0.2)
    /// Pushed lists slide in from the trailing edge.
    public static let pushTransition = NanoTransitionKind.moveFromTrailing

    // MARK: Photos (Touch_FullScreen_Screen_Overlays_*, Touch_ThumbnailGrid_Screen)

    /// The full-screen photo's controls appear on tap (T10N 0x0dad1870, the same
    /// resource as Now Playing's overlay controls).
    public static let photoControlsShow = PixoTiming(120, .linear, resource: 0x0dad_1870)
    /// … and hide (T10N 0x0dad1871).
    public static let photoControlsHide = PixoTiming(300, .linear, resource: 0x0dad_1871)
    /// The next photo slides in from the trailing edge and the old one out to the
    /// leading edge (T10N 0x0dad1859 x +240 → 0, 0x0dad185c x 0 → −240).
    public static let photoSlideInFromTrailing = PixoTiming(270, .linear, resource: 0x0dad_1859)
    public static let photoSlideOutToLeading = PixoTiming(270, .linear, resource: 0x0dad_185c)
    /// The previous photo, the other way (T10N 0x0dad1858 x −240 → 0, 0x0dad185d
    /// x 0 → +240).
    public static let photoSlideInFromLeading = PixoTiming(270, .linear, resource: 0x0dad_1858)
    public static let photoSlideOutToTrailing = PixoTiming(270, .linear, resource: 0x0dad_185d)
    /// Dissolve: the new photo fades in (T10N 0x0dad1869, alpha 0 → 256) over the old
    /// out (T10N 0x0dad186a, alpha 256 → 0).
    public static let photoDissolveIn = PixoTiming(270, .linear, resource: 0x0dad_1869)
    public static let photoDissolveOut = PixoTiming(270, .linear, resource: 0x0dad_186a)
    /// Slideshow Zoom transition: T10N 0x0dad1896 (ANIM 66: T3DP scale and TCAR x/y,
    /// 300 ms ease-out after a 50 ms delay).
    public static let photoZoom = PixoTiming(300, .quadEaseOut, delayMS: 50, resource: 0x0dad_1896)
    /// NOT FROM FIRMWARE. Double-tap zoom in and out on a full-screen photo.
    public static let photoZoomToggle = NanoTiming(.easeOut, 0.25)
    /// NOT FROM FIRMWARE. Slideshow Cube, Page Flip and Origami: the firmware strings
    /// offer them (0x0dad101e, 101f, 1021) but no transition resource of theirs was
    /// identified in the animation tables.
    public static let photoCube = NanoTiming(.easeInOut, 0.35)
    public static let photoPageFlip = NanoTiming(.easeInOut, 0.35)
    public static let photoOrigami = NanoTiming(.easeInOut, 0.35)
}

// MARK: - Music menu

/// The rows of the nano 7 Music screen that this app can fill with real data.
///
/// Order, titles and icons from the 1.1.2 OS menu resource (osos.dec 0x8572ec: each row is
/// an icon pair then a SilverDB title): Now Playing, Genius Mixes, Playlists, Artists,
/// Albums, Songs, Genres, Composers, Compilations, Audiobooks, Podcasts, iTunes U.
/// iTunes U has no data on an iPhone, so it is not listed; Audiobooks lists the imported
/// books and is hidden without any; Podcasts opens the app's own subscriptions (ticket F).
public enum Nano7MusicCategory: String, CaseIterable, Codable, Sendable {
    case nowPlaying, geniusMixes, playlists, artists, albums, songs, genres, composers, compilations, audiobooks, podcasts

    public var titleKey: UInt32 {
        switch self {
        case .nowPlaying: 0x0dad_0ac9
        case .geniusMixes: 0x0dad_0ad2
        case .playlists: 0x0dad_0aca
        case .artists: 0x0dad_0acb
        case .albums: 0x0dad_0acc
        case .songs: 0x0dad_0ace
        case .genres: 0x0dad_0acf
        case .composers: 0x0dad_0ad0
        case .compilations: 0x0dad_0acd
        case .audiobooks: 0x0dad_0ad1
        case .podcasts: 0x0dad_0ac5
        }
    }

    public var englishTitle: String {
        switch self {
        case .nowPlaying: "Now Playing"
        case .geniusMixes: "Genius Mixes"
        case .playlists: "Playlists"
        case .artists: "Artists"
        case .albums: "Albums"
        case .songs: "Songs"
        case .genres: "Genres"
        case .composers: "Composers"
        case .compilations: "Compilations"
        case .audiobooks: "Audiobooks"
        case .podcasts: "Podcasts"
        }
    }

    /// 29x29 row icon (normal, highlighted), image IDs 0x0dad05f9… in the menu resource:
    /// speaker, atom, playlist, microphone, album, note, guitar, clef, people.
    public var iconIndex: (normal: Int, highlighted: Int) {
        switch self {
        case .nowPlaying: (1192, 1193)
        case .geniusMixes: (1199, 1200)
        case .playlists: (1203, 1204)
        case .artists: (1209, 1210)
        case .albums: (1207, 1208)
        case .songs: (1211, 1212)
        case .genres: (1215, 1216)
        case .composers: (1217, 1218)
        case .compilations: (1219, 1220)
        case .audiobooks: (1213, 1214)
        // 0x0dad0ac5 Podcasts: 1221 normal / 1222 highlighted (confirmed).
        case .podcasts: (1221, 1222)
        }
    }

    /// The backend list behind the row; nil for rows built from songs (Now Playing,
    /// Genius Mixes, Genres, Composers, Compilations).
    public var entryKind: MusicEntryKind? {
        switch self {
        case .playlists: .playlist
        case .artists: .artist
        case .albums: .album
        case .songs: .song
        case .nowPlaying, .geniusMixes, .genres, .composers, .compilations, .audiobooks, .podcasts: nil
        }
    }

    /// The Music screen's rows: Now Playing only while something is loaded, Audiobooks
    /// only when there are books.
    public static func menu(hasNowPlaying: Bool, hasBooks: Bool = false) -> [Nano7MusicCategory] {
        allCases.filter { ($0 != .nowPlaying || hasNowPlaying) && ($0 != .audiobooks || hasBooks) }
    }
}

/// SilverDB keys of other strings the Music screens use.
public enum Nano7StringKey {
    public static let shuffle: UInt32 = 0x0dad_0c7e
    public static let noMusic: UInt32 = 0x0dad_0cc3
    public static let unknownArtist: UInt32 = 0x0dad_0ca2
    public static let unknownAlbum: UInt32 = 0x0dad_0ca3
    public static let allSongs: UInt32 = 0x0dad_0c81
    public static let unknownGenre: UInt32 = 0x0dad_0ca5
    public static let unknownComposer: UInt32 = 0x0dad_0ca6
    public static let variousArtists: UInt32 = 0x0dad_0ca7
    public static let noCompilations: UInt32 = 0x0dad_0cd2
    public static let geniusPlaylist: UInt32 = 0x0dad_0c7c
    public static let geniusUnavailable: UInt32 = 0x0dad_0ad9
    public static let geniusUnavailableForSong: UInt32 = 0x0dad_0adc
    public static let tryAnotherSong: UInt32 = 0x0dad_0adb
    public static let geniusMixesUnavailable: UInt32 = 0x0dad_0cb1
    public static let basedOnMusicBy: UInt32 = 0x0dad_0cb4
    public static let listSeparator: UInt32 = 0x0dad_0cb2
    public static let andOthers: UInt32 = 0x0dad_0cb3
    public static let refresh: UInt32 = 0x0dad_0caf
    public static let save: UInt32 = 0x0dad_0cb9
    public static let trackListing: UInt32 = 0x0dad_0cf0
}
