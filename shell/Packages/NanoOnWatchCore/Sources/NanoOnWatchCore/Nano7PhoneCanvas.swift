import CoreGraphics
import Foundation

/// The nano 7 canvas: 240x432 units, the original display's pixels. Since phase C
/// it is always shown at that size inside the 3D body (`Nano7BodyLayout` places it);
/// the earlier "fill" mode is gone.
public enum PlayerPhoneCanvas {
    public static let canvasWidth: Double = 240
    /// The nano 7 display, 240x432 pixels.
    public static let originalHeight: Double = 432
    /// The ring printed on the Home key, as a share of the key's diameter, and its
    /// line width: measured on an iFixit photo of the original (docs/NANO7-PHONE-SKIN.md).
    public static let homeRingDiameter: Double = 0.44
    public static let homeRingLine: Double = 0.035
}

// MARK: - Home screen

/// The nano 7 1.1.2 Home screen apps, in the firmware's order.
///
/// Order and conditions: iPod nano (7th generation) User Guide, "The Home screen"
/// (page 1 Music, Videos, Fitness, Podcasts, Photos, Radio; second screen Clock,
/// Settings, then Audiobooks, iTunes U and Voice Memos only when they have content),
/// confirmed by the 1.1.2 emulator's two pages (docs/coldboot-evidence/20261202-mac-home.png,
/// run/nano7-phone-a/ref/02-home-page2.png).
public enum PlayerHomeApp: String, CaseIterable, Codable, Sendable {
    case music, videos, fitness, podcasts, photos, radio
    case clock, settings, audiobooks, iTunesU, voiceMemos

    /// SilverImagesDB index of the 112x112 icon (`n7_NNNN.png`).
    public var iconIndex: Int {
        switch self {
        case .music: 329
        case .videos: 338
        case .fitness: 333
        case .podcasts: 330
        case .photos: 331
        case .radio: 335
        case .clock: 336
        case .settings: 332
        case .audiobooks: 328
        case .iTunesU: 337
        case .voiceMemos: 334
        }
    }

    /// SilverDB string key of the icon label.
    public var labelKey: UInt32 {
        switch self {
        case .music: 0x0dad_0b3a
        case .videos: 0x0dad_0b46
        case .fitness: 0x0dad_0b45
        case .podcasts: 0x0dad_0b3c
        case .photos: 0x0dad_0b3d
        case .radio: 0x0dad_0b41
        case .clock: 0x0dad_0b42
        case .settings: 0x0dad_0b3e
        case .audiobooks: 0x0dad_0b37
        case .iTunesU: 0
        case .voiceMemos: 0x0dad_0b40
        }
    }

    /// The English label (also the fallback when the string table is missing).
    public var englishLabel: String {
        switch self {
        case .music: "Music"
        case .videos: "Videos"
        case .fitness: "Fitness"
        case .podcasts: "Podcasts"
        case .photos: "Photos"
        case .radio: "Radio"
        case .clock: "Clock"
        case .settings: "Settings"
        case .audiobooks: "Audiobooks"
        case .iTunesU: "iTunes U"
        case .voiceMemos: "Voice Memos"
        }
    }

    /// Apps this build can open.
    public static let implemented: Set<PlayerHomeApp> = [.music, .videos, .fitness, .podcasts, .photos, .radio, .clock, .settings,
                                                         .audiobooks, .voiceMemos]

    /// Icons on the Home screen. Clock is shown because the original's second page is
    /// Clock and Settings (user decision, phase B); Clock opens since 日用 2, Radio (page 1,
    /// last slot) since 日用 3, Fitness (page 1, third slot) since 日用 4. The rest are
    /// hidden until they have real data. Videos, Podcasts and Photos (page 1, slots 2, 4
    /// and 5) since the media foundation: imported videos, subscribed feeds, the photo
    /// library; their icons show even when empty, as on the device. Voice Memos shows
    /// where there is a microphone (guide p. 44), so always on an iPhone.
    public static let onHomeScreen: Set<PlayerHomeApp> = implemented.subtracting([.audiobooks])

    /// Audiobooks joins them once there is a book.
    public static func onHomeScreen(hasBooks: Bool) -> Set<PlayerHomeApp> { hasBooks ? implemented : onHomeScreen }

    /// The icons on the Home screen, in firmware order.
    public static func visible(implemented: Set<PlayerHomeApp> = implemented) -> [PlayerHomeApp] {
        allCases.filter { implemented.contains($0) }
    }
}

/// Home screen geometry as a function of the canvas height. At 432 it matches the
/// emulator capture: 112-pixel icons at x 8 / 120, rows at y 30 + 128n, labels with
/// their cap tops 103 below the icon, page dots 7 pixels at y 418.
public struct PlayerHomeLayout: Equatable, Sendable {
    public static let iconSize: Double = 112
    public static let columnsX: [Double] = [8, 120]
    public static let firstRowY: Double = 30
    public static let rowPitch: Double = 128
    /// Smallest pitch at which a label does not run into the next row's icon.
    public static let minimumRowPitch: Double = 110
    /// Icon top to the bottom of its label.
    public static let iconWithLabelHeight: Double = 118
    /// Label cap top, below the icon top.
    public static let labelCapTopOffset: Double = 103
    public static let dotSize: Double = 7
    public static let dotPitch: Double = 14
    /// From the dots' top to the canvas bottom.
    public static let dotsBottomInset: Double = 14
    /// Clear space between the last label and the dots.
    public static let labelToDots: Double = 2

    public let canvasHeight: Double
    public let rowsPerPage: Int
    public let pitch: Double

    public init(canvasHeight h: Double) {
        canvasHeight = h
        let room = h - Self.dotsBottomInset - Self.labelToDots - Self.firstRowY - Self.iconWithLabelHeight
        var rows = 1
        var pitch = 0.0
        for r in [3, 2] {
            let p = min(Self.rowPitch, room / Double(r - 1))
            if p >= Self.minimumRowPitch {
                rows = r
                pitch = p
                break
            }
        }
        rowsPerPage = rows
        self.pitch = rows == 1 ? Self.rowPitch : pitch
    }

    public var iconsPerPage: Int { rowsPerPage * Self.columnsX.count }

    public func pageCount(apps: Int) -> Int { max(1, (apps + iconsPerPage - 1) / iconsPerPage) }

    /// Top-left of the icon at `index` (counted across pages) within its page.
    public func iconOrigin(_ index: Int) -> CGPoint {
        let slot = index % iconsPerPage
        return CGPoint(x: Self.columnsX[slot % Self.columnsX.count],
                       y: Self.firstRowY + pitch * Double(slot / Self.columnsX.count))
    }

    public func page(of index: Int) -> Int { index / iconsPerPage }

    /// Where the app in `slot` opens from and closes into: the Home page its icon is
    /// on (the page the screen behind it shows) and the icon's centre as a unit point
    /// of the canvas (the zoom's anchor).
    public func launchPoint(slot: Int) -> (page: Int, x: Double, y: Double) {
        let o = iconOrigin(slot)
        return (page(of: slot),
                (o.x + Self.iconSize / 2) / PlayerPhoneCanvas.canvasWidth,
                (o.y + Self.iconSize / 2) / canvasHeight)
    }

    /// The app zoom as the OS draws it: x, y, width and height move together between
    /// the icon's rect and the screen (`springboard_launch_transition` /
    /// `poptotop_transition`, ANIM 30/31). A scale of the screen about `anchor` traces
    /// exactly those rects: with the icon's origin o and size s, the anchor is
    /// o / (screen − s) per axis and the start scale is s / screen.
    public func launchZoom(slot: Int) -> (page: Int, anchorX: Double, anchorY: Double, scaleX: Double, scaleY: Double) {
        let o = iconOrigin(slot), s = Self.iconSize, w = PlayerPhoneCanvas.canvasWidth
        return (page(of: slot), o.x / (w - s), o.y / (canvasHeight - s), s / w, s / canvasHeight)
    }

    public var dotsY: Double { canvasHeight - Self.dotsBottomInset }

    /// Holding an icon this long starts jiggle mode. Inferred: on the emulator a held
    /// icon was unchanged after 10 s of host time and the screen was animating
    /// continuously after 40 s (the emulator cannot draw the turned icons), and the
    /// guest runs far slower than a real nano; iOS SpringBoard waits about a second.
    public static let jiggleHold: TimeInterval = 1.0

    /// The slot on `page` whose icon cell contains `point` (canvas units), if any.
    public func slot(at point: CGPoint, page: Int) -> Int? {
        let col = point.x < Self.columnsX[1] ? 0 : 1
        guard point.x >= 0, point.x < PlayerPhoneCanvas.canvasWidth, point.y >= Self.firstRowY else { return nil }
        let row = Int(((point.y - Self.firstRowY) / pitch).rounded(.down))
        guard row >= 0, row < rowsPerPage else { return nil }
        return page * iconsPerPage + row * Self.columnsX.count + col
    }

    /// Left edge of the first page dot; the dots are centred (109 for two dots).
    public func firstDotX(pages: Int) -> Double {
        floor((PlayerPhoneCanvas.canvasWidth - (Self.dotPitch * Double(pages) - (Self.dotPitch - Self.dotSize))) / 2)
    }
}

// MARK: - Lists and bars

/// Metrics read from the 1.1.2 emulator's Settings lists (run/nano7-phone-a/ref/).
public enum PlayerListMetrics {
    /// Title bar: 26 rows of `n7_0006` gradient and a 1-pixel line (82,83,84).
    public static let titleBarHeight: Double = 27
    /// Title text: left 11, cap top 6.
    public static let titleX: Double = 11
    /// One list row, separator included.
    public static let rowHeight: Double = 58
    /// Row separator grey.
    public static let separatorGray: Double = 216.0 / 255.0
    /// Rows partly or fully visible under the title bar.
    public static func visibleRows(canvasHeight: Double) -> Int {
        max(0, Int(ceil((canvasHeight - titleBarHeight) / rowHeight)))
    }
    /// The battery on the right of both bars: 26x13 at x 209, y 7 (light bar `n7_0032`).
    public static let batteryOrigin = CGPoint(x: 209, y: 7)
}

/// Battery images for the light title bar: `n7_0010` (empty) … `n7_0032` (full).
public enum PlayerBattery {
    public static func lightBarImageIndex(level: Double) -> Int {
        guard level.isFinite else { return 32 }
        let clamped = min(1, max(0, level))
        return 10 + Int((clamped * 22).rounded())
    }
}

#if !CLIO_STORE
public typealias Nano7PhoneCanvas = PlayerPhoneCanvas
public typealias Nano7HomeApp = PlayerHomeApp
public typealias Nano7HomeLayout = PlayerHomeLayout
public typealias Nano7ListMetrics = PlayerListMetrics
public typealias Nano7Battery = PlayerBattery
#endif
