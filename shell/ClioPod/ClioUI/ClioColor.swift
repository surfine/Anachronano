import NanoOnWatchCore
import SwiftUI

/// Design tokens from docs/cliopod/design.html (補充 3). The palette is the light:
/// six-stop gradients defined in Core `ClioDesign.swift`. Only three text
/// brightnesses exist, all white, and one accent colour: ice blue.
nonisolated enum ClioColor {
    /// The only accent: live dot and an on switch.
    static let iceBlue = Color(clioHex: 0x8CC4F5)
    /// The icy wash laid over a frozen light (8% opacity).
    static let frostIce = Color(clioHex: 0xD6ECFF)
    static let white = Color.white
    static let buttonFill = Color.white.opacity(0.18)
    /// The ink on the Apple TV's focus plate: the system's plate is light, so
    /// the word on it is dark.
    static let focusInk = Color(clioHex: 0x14161C)

    static func color(_ rgb: ClioRGB) -> Color {
        Color(.sRGB, red: rgb.red, green: rgb.green, blue: rgb.blue)
    }

    static func color(_ palette: ClioLightPalette) -> [Color] {
        palette.stops.map(color(_:))
    }
}

extension Color {
    nonisolated init(clioHex hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: opacity)
    }
}

/// The three text brightnesses on light: focus 100%, secondary 92%, glow 80%.
/// Increase Contrast makes all three pure white.
enum ClioTextBrightness: CaseIterable, Sendable {
    case focus, secondary, glow

    func color(increasedContrast: Bool) -> Color {
        Color.white.opacity(alpha(increasedContrast: increasedContrast))
    }

    /// How much of the white shows. Applied to the word and its shadow as one
    /// layer, so a dimmer word is translucent white, never grey.
    func alpha(increasedContrast: Bool) -> Double {
        if increasedContrast { return 1 }
        switch self {
        case .focus: return 1
        case .secondary: return 0.92
        case .glow: return 0.62
        }
    }
}

/// Applies the on-light text style: one of the three white brightnesses and the
/// soft shadow (black 20%, radius 6; 40% when Increase Contrast is on).
struct ClioOnLightText: ViewModifier {
    var brightness: ClioTextBrightness = .focus
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.clioOnFocusPlate) private var onFocusPlate

    func body(content: Content) -> some View {
        let increased = contrast == .increased
        let alpha = brightness.alpha(increasedContrast: increased)
        if onFocusPlate {
            // The Apple TV's focus plate is light: ink on it, and no shadow.
            content
                .foregroundStyle(ClioColor.focusInk)
                .opacity(alpha)
        } else if alpha >= 1 {
            content
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(increased ? 0.4 : 0.2), radius: 6)
        } else {
            // Word and shadow are flattened first, then dimmed together: the
            // shadow never shows through the letters.
            content
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.2), radius: 6)
                .compositingGroup()
                .opacity(alpha)
        }
    }
}

extension View {
    func clioOnLight(_ brightness: ClioTextBrightness = .focus) -> some View {
        modifier(ClioOnLightText(brightness: brightness))
    }
}

extension EnvironmentValues {
    /// Apple TV: this text sits on the system's focus plate, which is light,
    /// so it is ink rather than white.
    @Entry var clioOnFocusPlate: Bool = false
}

/// The grid. Every screen uses these numbers and nothing else, so a control
/// never moves between screens.
///
/// - One column edge: words, lists, covers and corner glass all start 20 pt
///   from the screen edge, so a back button lines up with the title under it.
/// - A 4 pt unit with an 8 pt rhythm for vertical spacing.
/// - Corner glass sits 8 pt inside the safe area, top and bottom.
/// - The title's frame starts 72 pt below the safe area top
///   (8 + 44 control + 20 gap); content starts 16 pt under the title.
/// - Scrolling content stops 76 pt above the safe area bottom
///   (8 + 44 control + 24 gap) so the last row clears the bottom corners.
nonisolated enum ClioLayout {
    static let margin: CGFloat = 20
    static let leading: CGFloat = margin
    static let corner: CGFloat = margin
    static let cornerInsetY: CGFloat = 8
    static let cornerControlSize: CGFloat = 44
    static let titleTop: CGFloat = cornerInsetY + cornerControlSize + 20
    /// Height of the top bar that holds the corner controls on scrolling screens.
    static let barHeight: CGFloat = cornerInsetY + cornerControlSize
    /// The title's top inside a scroll view under that bar: same screen position as titleTop.
    /// On the Mac and TV the page itself starts clear of the toolbar or
    /// overscan, so only the prototype's small gap remains.
    static var titleBelowBar: CGFloat {
        #if os(macOS)
        8
        #elseif os(tvOS)
        36
        #else
        titleTop - barHeight
        #endif
    }
    /// Scroll distance after which the large title has passed under the bar
    /// and its word appears in the bar instead.
    static var titleCollapse: CGFloat { titleBelowBar + 40 }
    /// Room above and below the pages on the Mac (toolbar, lower margin) and
    /// the Apple TV (60 pt overscan); the phone's safe area does this itself.
    static var pageTop: CGFloat {
        #if os(macOS)
        52
        #elseif os(tvOS)
        60
        #else
        0
        #endif
    }
    static var pageBottom: CGFloat {
        #if os(macOS)
        14
        #elseif os(tvOS)
        60
        #else
        0
        #endif
    }
    /// Room at the left and right of the whole row of pages: none on the Mac,
    /// the TV's 80 pt overscan.
    static var pageSide: CGFloat {
        #if os(tvOS)
        80
        #else
        0
        #endif
    }
    /// The top of the words on a word page beside others: nothing on the
    /// phone (the safe area does it), the same line as the list pages on
    /// the Mac and TV.
    static var spreadContentTop: CGFloat {
        #if os(iOS)
        0
        #else
        titleBelowBar
        #endif
    }
    static let titleGap: CGFloat = 16
    static let sectionGap: CGFloat = 24
    static let contentBottom: CGFloat = cornerInsetY + cornerControlSize + 24
    /// Height of the fade at the bottom of a list page with no bottom bar.
    static let bottomFade: CGFloat = 44
    /// Touch height of the progress and volume lines; the line is drawn in its middle.
    static let lineTouch: CGFloat = 44
    /// Pulls the times (or the volume's speakers) up under the line, so they
    /// sit about 8 points below it rather than below the whole touch area.
    static let lineLabelGap: CGFloat = -12
    static let coverSmallRadius: CGFloat = 6
    static let coverLargeRadius: CGFloat = 12
    static let readingLineFraction: CGFloat = 0.38
}
