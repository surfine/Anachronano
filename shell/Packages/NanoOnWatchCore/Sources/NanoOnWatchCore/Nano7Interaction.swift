import CoreGraphics
import Foundation

// How the nano 7 screens follow a finger, measured on the 1.1.2 firmware running in the
// Mac emulator (run/nano7-phone-b/emu/, docs/NANO7-PHONE-SKIN.md "階段 B"). The emulator
// runs the guest CPU far slower than a real nano, so distances and colours are measured
// and durations are not.

/// Swipe right to go back, following the finger.
///
/// Emulator, Settings: a 20-pixel move to the right neither moved the screen nor cleared
/// the pressed row; at 60 pixels the screen sat 40 pixels to the right, so the drag
/// starts after `slop`. Later points (110 → 50, 160 → 100, back to 30–40 → 0) do not
/// fit one line: the guest draws far slower than the finger moved, so frames lag. One
/// to one after the slop is inferred (iOS). Releasing at 40 pixels returned the screen. Behind an app's first screen
/// the Home screen shows, darkened: its grey 59 read 34 at offset 40 and 42 at offset
/// 100, i.e. black at `0.5 × (1 − offset / 240)`.
public struct Nano7SwipeBack: Equatable, Sendable {
    /// Rightward travel before the screen starts to move.
    public static let slop: Double = 20
    /// Released past this offset (half the screen), the swipe goes back. Inferred: the
    /// emulator only showed that 40 returns; iOS uses the same half-width rule.
    public static let commitOffset: Double = 120
    /// Or when the drag's predicted end (velocity included) is past this.
    public static let commitPredicted: Double = 120
    public static let width: Double = 240

    public private(set) var isTracking = false
    public private(set) var offset: Double = 0

    public init() {}

    /// Feed the drag's translation (canvas units). Returns the screen's offset.
    @discardableResult
    public mutating func update(dx: Double, dy: Double) -> Double {
        if !isTracking {
            // Starts only as a mostly-horizontal move to the right past the slop.
            guard dx > Self.slop, dx > abs(dy) else { return 0 }
            isTracking = true
        }
        offset = Self.offset(forTranslation: dx)
        return offset
    }

    /// Ends the drag. True: go back.
    public mutating func end(dx: Double, predictedDX: Double) -> Bool {
        defer { isTracking = false; offset = 0 }
        guard isTracking else { return false }
        return Self.offset(forTranslation: dx) > Self.commitOffset
            || Self.offset(forTranslation: predictedDX) > Self.commitPredicted
    }

    public mutating func cancel() {
        isTracking = false
        offset = 0
    }

    public static func offset(forTranslation dx: Double) -> Double {
        min(width, max(0, dx - slop))
    }

    /// Black drawn over the Home screen while an app's first screen is dragged away.
    public static func homeDimming(offset: Double) -> Double {
        0.5 * (1 - min(1, max(0, offset / width)))
    }
}

/// When a pressed list row shows its selection and when its tap still counts.
///
/// Emulator, Settings: the row turned blue while held (no delay visible at the
/// emulator's speed); moving the finger 14 pixels down started the list's scroll and
/// cleared the row, and the release then opened nothing; moving 20 pixels sideways kept
/// the row blue. On the iPhone the scroll's own touch handling (UIKit, slop about 10
/// points) clears a row when the list scrolls; this gate covers the other case: once a
/// swipe back starts, the row loses its selection and the release does not open it, and
/// a release that ends a swipe (or lands just after it) is ignored.
public struct Nano7TapGate: Equatable, Sendable {
    /// A row release this soon after a swipe ended belongs to the swipe.
    public static let afterSwipe: TimeInterval = 0.3

    public private(set) var isSwiping = false
    private var swipeEndedAt: TimeInterval?

    public init() {}

    public mutating func swipeBegan() { isSwiping = true }

    public mutating func swipeEnded(at time: TimeInterval) {
        isSwiping = false
        swipeEndedAt = time
    }

    /// The pressed row shows the selection colour.
    public func showsSelection(isPressed: Bool) -> Bool { isPressed && !isSwiping }

    /// A row was released at `time`: true when its action runs.
    public func allowsTap(at time: TimeInterval) -> Bool {
        guard !isSwiping else { return false }
        if let end = swipeEndedAt, time >= end, time - end < Self.afterSwipe { return false }
        return true
    }
}

/// The one-time "Swipe to the right to go back." box (SilverDB 0x0dad0b4c, button
/// "Dismiss" 0x0dad0aeb). On the emulator it covered the first app opened after a fresh
/// NAND (Music in one run, Settings in another) and did not come back after Dismiss.
public struct Nano7SwipeHint: Equatable, Sendable {
    public static let defaultsKey = "nano7.hint.swipeBack.dismissed"

    public private(set) var dismissed: Bool
    public private(set) var isShowing = false

    public init(dismissed: Bool) {
        self.dismissed = dismissed
    }

    /// An app opened. True when the box shows now.
    public mutating func appOpened() -> Bool {
        if !dismissed { isShowing = true }
        return isShowing
    }

    public mutating func dismiss() {
        isShowing = false
        dismissed = true
    }

    /// The app closed with the box still up: it shows again next time.
    public mutating func appClosed() {
        isShowing = false
    }
}

/// Home screen paging.
///
/// Emulator: the icons followed the finger one to one (a 116-pixel drag moved them 116
/// pixels) and a slow release at 116 pixels settled back on the same page, so a page
/// turns past half a page or on a flick. Dragging past the first or last page is not
/// measured; it is damped by half (inferred, iOS paging).
public enum Nano7HomePaging {
    public static let pageWidth: Double = 240
    public static let edgeResistance: Double = 0.5

    /// Offset of the pages while dragging, from the current page's position.
    public static func dragOffset(translation: Double, page: Int, pages: Int) -> Double {
        let atStart = page <= 0 && translation > 0
        let atEnd = page >= pages - 1 && translation < 0
        return (atStart || atEnd) ? translation * edgeResistance : translation
    }

    /// The page to settle on.
    public static func settle(page: Int, pages: Int, translation: Double, predicted: Double) -> Int {
        let half = pageWidth / 2
        var target = page
        if translation < -half || predicted < -half { target = page + 1 }
        if translation > half || predicted > half { target = page - 1 }
        return min(max(0, target), max(0, pages - 1))
    }
}

/// Where each shown app sits: its slot in the firmware's full order, so hidden apps
/// leave their place empty and the pages break where the original's do (page 1 Music …
/// Radio, page 2 Clock, Settings). The order can be changed in jiggle mode and is kept.
public struct Nano7HomeOrder: Codable, Equatable, Sendable {
    public static let defaultsKey = "nano7.home.order"

    public private(set) var apps: [Nano7HomeApp]

    public init(apps: [Nano7HomeApp] = Nano7HomeApp.allCases) {
        // Keep only known apps once each, and append any missing ones in firmware order.
        var seen = Set<Nano7HomeApp>()
        var list = apps.filter { seen.insert($0).inserted }
        list += Nano7HomeApp.allCases.filter { !seen.contains($0) }
        self.apps = list
    }

    public func slot(of app: Nano7HomeApp) -> Int { apps.firstIndex(of: app) ?? 0 }

    /// Shown apps with their slots, in slot order.
    public func placements(visible: Set<Nano7HomeApp>) -> [(app: Nano7HomeApp, slot: Int)] {
        apps.enumerated().filter { visible.contains($0.element) }.map { ($0.element, $0.offset) }
    }

    /// Pages needed for the shown apps.
    public func pageCount(visible: Set<Nano7HomeApp>, iconsPerPage: Int) -> Int {
        let last = placements(visible: visible).map(\.slot).max() ?? 0
        return max(1, last / max(1, iconsPerPage) + 1)
    }

    /// Jiggle mode: `app` dropped on `slot` swaps with whatever is there (shown or not).
    public mutating func move(_ app: Nano7HomeApp, toSlot slot: Int) {
        guard let from = apps.firstIndex(of: app), apps.indices.contains(slot), from != slot else { return }
        apps.swapAt(from, slot)
    }
}

/// The nano 7 1.1.2 Settings screen, as far as this app shows it.
///
/// The original's first screen (emulator, run/nano7-phone-a/ref/03-settings-top.png):
/// Bluetooth; General, Music, Video, Radio, Photos; Reset Settings. None of them has
/// anything real behind it on an iPhone (no nano Bluetooth, no nano EQ, video or radio
/// settings, nothing to reset), so all are hidden. What the app shows is one group of
/// iPhone-only rows drawn exactly like the nano's rows.
public enum Nano7SettingsRow: String, CaseIterable, Codable, Sendable {
    case musicAccount, playlists, watchSync, display, importedSongs
}

/// The original's grouped-list geometry and colours (run/nano7-phone-a/ref/03, 04;
/// run/nano7-phone-b/emu/shots/s08 for the selection).
public enum Nano7GroupedList {
    /// Group frame: 1-pixel 157 grey border from x 5 to 234.
    public static let groupX: Double = 5
    public static let groupWidth: Double = 230
    public static let borderGray: Double = 157.0 / 255.0
    /// Corner radius of a group, read from the corner pixels.
    public static let cornerRadius: Double = 8
    /// First group's top border, below the title bar.
    public static let topMargin: Double = 5
    /// Space between groups.
    public static let groupGap: Double = 10
    /// A row: 58 pixels with its top line (border or 216-grey separator).
    public static let rowHeight: Double = 58
    /// Title text left edge.
    public static let textX: Double = 17
    /// Pinstripe background: one 7-pixel period, left to right.
    public static let pinstripe: [(Int, Int, Int)] = [
        (197, 204, 212), (197, 204, 212), (197, 204, 212), (196, 203, 211),
        (198, 205, 213), (203, 210, 218), (203, 210, 218),
    ]

    /// Height of a group of `rows` rows, borders included.
    public static func groupHeight(rows: Int) -> Double { rowHeight * Double(max(0, rows)) }
}

/// The pressed-row colours (emulator capture, Settings › Music held).
public enum Nano7Selection {
    /// Top and bottom of the 56-pixel vertical gradient.
    public static let top = (r: 9, g: 163, b: 225)
    public static let bottom = (r: 1, g: 100, b: 211)
    /// The line above the gradient (replaces the separator) and below it.
    public static let topLine = (r: 150, g: 197, b: 218)
    public static let bottomLine = (r: 0, g: 67, b: 134)
}
