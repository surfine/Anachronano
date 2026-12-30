import Foundation

/// The animation curve of one transition. `snappy` and `systemDefault` are SwiftUI's own
/// presets (`Animation.snappy`, `Animation.default`) and carry no duration of their own.
public enum PlayerCurve: Equatable, Sendable {
    case easeIn
    case easeOut
    /// A quadratic ease-out: y = 2t - t², mapped to cubic-Bezier controls (1/3, 2/3) and (2/3, 1).
    case quadraticEaseOut
    case easeInOut
    case linear
    case snappy
    case systemDefault
}

/// One row of the timing table: a curve, its duration in seconds (nil for the system
/// presets), whether it repeats back and forth forever, and an optional start delay
/// in seconds (default 0).
public struct PlayerTiming: Equatable, Sendable {
    public let curve: PlayerCurve
    public let duration: Double?
    public let repeatsAutoreversing: Bool
    public let delay: Double

    public init(
        _ curve: PlayerCurve,
        _ duration: Double? = nil,
        repeatsAutoreversing: Bool = false,
        delay: Double = 0
    ) {
        self.curve = curve
        self.duration = duration
        self.repeatsAutoreversing = repeatsAutoreversing
        self.delay = delay
    }
}

/// How a screen enters and leaves.
public enum PlayerTransitionKind: Equatable, Sendable {
    /// Slides in from the trailing edge (a pushed route).
    case moveFromTrailing
    /// Push and pop as the nano 6 does (`fullscreen_menu_transitions`): a pushed screen
    /// comes in from x = +240 while the old one leaves to -240; a pop is the mirror.
    case slideByDirection
    /// Fades in and out (overlays above the route stack).
    case opacity
}

/// Which way the route stack last moved, for `slideByDirection`.
public enum PlayerNavigationDirection: Equatable, Sendable {
    case push
    case pop
}

/// The single source for every transition duration and curve in the watch app.
///
/// Rows marked "firmware" come from the nano 6 OS's own transition resources
/// (1.2 / 36B10147, `osos.dec`: the resource DB at file offset 0x70f358, types `TMap` →
/// `T10N` → `ANIM`, the same system as the nano 7; see docs/NANO6-WATCH-AUDIT-2026-12-19.md).
/// Rows marked "invented" have no resource behind them and keep the value the screen used
/// before they were gathered (decision 14). `NanoTransitionTimingTests` pins every row.
public enum PlayerTransitions {
    // MARK: Route stack and system overlays (RootView)

    /// A route is pushed or popped. Firmware: `fullscreen_menu_transitions`,
    /// T10N 0x0dad19de/19df/19e2/19e3, `TCAR` x ±240, linear (curve 2), 270 ms.
    public static let navigationStack = PlayerTiming(.linear, 0.27)
    /// The passcode screen appears or goes away. Firmware: `unlock_slide_transitions`
    /// has no animation in or out (T10N 0x0dad19db, 0 ms): it cuts.
    public static let passcode = PlayerTiming(.linear, 0)
    /// A swipe-back that does not pop springs back to x = 0. Invented (the drag-back
    /// controller `TSilverDragBackCntlr` is code, not a resource).
    public static let swipeBackSettle = PlayerTiming(.easeOut, 0.18)
    /// Tapping a home icon opens its app: the app screen's x/y/width/height grow from
    /// the icon's frame to the full 240-wide canvas. Firmware:
    /// `springboard_launch_transition`, T10N 0x0dad1a20, quadratic ease-out, 270 ms.
    public static let appLaunch = PlayerTiming(.quadraticEaseOut, 0.27)
    /// The home screen fades out under the launching app. Firmware:
    /// `springboard_launch_transition`, T10N 0x0dad19fe, alpha linear, 270 ms.
    public static let appLaunchHomeFade = PlayerTiming(.linear, 0.27)
    /// Going home from an app root or a pop-to-root: the app fades out over the home
    /// screen underneath. Firmware: `poptotop_transition`, T10N 0x0dad1a21, alpha
    /// linear, 245 ms.
    public static let popToTop = PlayerTiming(.linear, 0.245)
    /// The contextual menu button panel slides in from y = +240 to 0 and back out.
    /// Firmware: `ButtonContextualMenu_Template`, T10N 0x0dad18fc, y linear, 270 ms.
    public static let contextualMenuPanel = PlayerTiming(.linear, 0.27)
    /// The dim curtain behind the contextual menu fades in and out; it does not move
    /// with the panel. Firmware: T10N 0x0dad18fb, alpha linear, 270 ms.
    public static let contextualMenuCurtain = PlayerTiming(.linear, 0.27)
    /// Alerts (`InformationalOverlayView`) appear 200 ms later over 400 ms. Firmware:
    /// `Notification_Overlay`, T10N 0x0dad1a14; its pop scale keyframes were not
    /// decoded, so an ease-out scale from 0.8 is used and that 0.8 start is NOT FROM
    /// FIRMWARE. The fade is ease-out.
    public static let informationalOverlayAppear = PlayerTiming(.easeOut, 0.4, delay: 0.2)
    /// An alert leaves with a fade. Firmware: `Notification_Overlay`, T10N 0x0dad1a14,
    /// alpha linear, 270 ms.
    public static let informationalOverlayLeave = PlayerTiming(.linear, 0.27)
    /// Pushed routes slide in from the right and the old screen leaves to the left;
    /// pops are the mirror (firmware, see `navigationStack`).
    public static let routeTransition = PlayerTransitionKind.slideByDirection
    /// Passcode, contextual menu, informational overlay, first-run hint, system screen.
    public static let overlayTransition = PlayerTransitionKind.opacity

    // MARK: Home screen

    /// Entering or leaving icon edit mode (long press, or the Done button). Invented:
    /// no SpringBoard edit or wobble resource exists (`Springboard_Transitions` only fades).
    public static let springBoardEditToggle = PlayerTiming(.easeInOut, 0.2)
    /// An icon moves one place left or right in edit mode.
    public static let springBoardIconMove = PlayerTiming(.snappy)
    /// The icon wobble while editing.
    public static let springBoardWobble = PlayerTiming(.easeInOut, 0.13, repeatsAutoreversing: true)
    /// The wobble settles when editing ends.
    public static let springBoardWobbleStop = PlayerTiming(.systemDefault)

    // MARK: Clock

    /// The clock pages (clock, stopwatch, timer) settle after a drag. Firmware:
    /// `Clock_Transitions`, `TCAR` x ±240, linear, 270 ms.
    public static let clockPageSettle = PlayerTiming(.linear, 0.27)
    /// The face-picker arrows show or hide on tap. Firmware: `Watch_Overlay_Transitions`,
    /// T10N 0x0dad19fd/19fe, `TOAR` alpha 0↔1, linear, 270 ms.
    public static let clockFaceArrows = PlayerTiming(.linear, 0.27)

    // MARK: Music

    /// Now Playing controls appear on tap. Firmware: `Touch_NowPlaying_Frontside_Transitions`
    /// IN trigger 7, T10N 0x0dad1a1a, `TOAR` 0→1, linear, 120 ms.
    public static let nowPlayingControlsShow = PlayerTiming(.linear, 0.12)
    /// Now Playing controls hide. Firmware: same map, OUT trigger 8, T10N 0x0dad1a1b,
    /// `TOAR` 1→0, linear, 300 ms.
    public static let nowPlayingControlsHide = PlayerTiming(.linear, 0.3)
    /// The Now Playing pages (controls, rating, lyrics) slide by x ±240. Firmware:
    /// `NowPlaying_ExtraInfo_Transitions`, T10N x ±240, linear, 270 ms.
    public static let nowPlayingPage = PlayerTiming(.linear, 0.27)
    /// The volume overlay leaves. Firmware: `Volume_Overlay_Transitions` has only an OUT
    /// row (T10N 0x0dad19fe, `TOAR` 1→0, linear, 270 ms); it appears at once.
    public static let volumeOverlayHide = PlayerTiming(.linear, 0.27)
    /// How long the volume overlay stays after the last crown step. Invented: the hold
    /// time is a code constant that was not found.
    public static let volumeOverlayHold: Double = 1.5

    // MARK: Photos

    /// The next or previous photo (swipe or slideshow). Invented: `Photos_Default_Transitions`
    /// only holds the layer; the slideshow look is a user setting.
    public static let photoAdvance = PlayerTiming(.easeInOut, 0.35)
    /// Double-tap zoom in or out. Invented.
    public static let photoZoom = PlayerTiming(.easeInOut, 0.2)

    // MARK: Voice Memos

    /// The VU needle follows the input level, one step per 0.1 s meter update. Invented.
    public static let vuNeedle = PlayerTiming(.linear, 0.1)

    // MARK: Lists

    /// Tapping the status bar scrolls the list back to the top. The behavior is in the
    /// nano 6 user guide (「前往列表的最上方：點一下螢幕最上方的狀態列」, user_guide.txt
    /// lines 238 and 504). No scroll-to-top row or string exists in the firmware's
    /// transition resources, so the motion is NOT FROM FIRMWARE: it reuses the
    /// firmware's default transition time (270 ms, linear). Check on a real nano 6.
    public static let listScrollToTop = PlayerTiming(.linear, 0.27)

    // MARK: Debug only

    /// `-nano6DebugPerfScroll`: one auto-scroll step.
    public static let debugAutoScroll = PlayerTiming(.linear, 0.1)

    /// Every named row, for the table in the docs and the tests.
    public static let table: [(name: String, timing: PlayerTiming)] = [
        ("navigationStack", navigationStack),
        ("passcode", passcode),
        ("swipeBackSettle", swipeBackSettle),
        ("appLaunch", appLaunch),
        ("appLaunchHomeFade", appLaunchHomeFade),
        ("popToTop", popToTop),
        ("contextualMenuPanel", contextualMenuPanel),
        ("contextualMenuCurtain", contextualMenuCurtain),
        ("informationalOverlayAppear", informationalOverlayAppear),
        ("informationalOverlayLeave", informationalOverlayLeave),
        ("springBoardEditToggle", springBoardEditToggle),
        ("springBoardIconMove", springBoardIconMove),
        ("springBoardWobble", springBoardWobble),
        ("springBoardWobbleStop", springBoardWobbleStop),
        ("clockPageSettle", clockPageSettle),
        ("clockFaceArrows", clockFaceArrows),
        ("nowPlayingControlsShow", nowPlayingControlsShow),
        ("nowPlayingControlsHide", nowPlayingControlsHide),
        ("nowPlayingPage", nowPlayingPage),
        ("volumeOverlayHide", volumeOverlayHide),
        ("photoAdvance", photoAdvance),
        ("photoZoom", photoZoom),
        ("vuNeedle", vuNeedle),
        ("listScrollToTop", listScrollToTop),
        ("debugAutoScroll", debugAutoScroll),
    ]
}

#if !CLIO_STORE
public typealias NanoCurve = PlayerCurve
public typealias NanoTiming = PlayerTiming
public typealias NanoTransitionKind = PlayerTransitionKind
public typealias NanoNavigationDirection = PlayerNavigationDirection
public typealias NanoTransitions = PlayerTransitions
#endif
