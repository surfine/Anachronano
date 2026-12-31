import NanoOnWatchCore
import SwiftUI
import CoreText

/// Type tokens from docs/cliopod/design.html. Inter Tight and Sarasa UI TC are
/// bundled OFL fonts; GenWanMin2 TC serves the Booklet and Iansui is reserved
/// for upcoming features. Every size scales with Dynamic Type.
nonisolated enum ClioType {
    enum Weight: String {
        case regular = "400"
        case medium = "500"
        case semibold = "600"

        var interPostScript: String {
            switch self {
            case .regular: "InterTight-Regular"
            case .medium: "InterTight-Regular_Medium"
            case .semibold: "InterTight-Regular_SemiBold"
            }
        }
        var pingFangSCPostScript: String {
            switch self {
            case .regular: "PingFangSC-Regular"
            case .medium, .semibold: "PingFangSC-Medium"
            }
        }
        var cjkPostScript: String {
            switch self {
            case .regular: "Sarasa-UI-TC-Regular"
            case .medium, .semibold: "Sarasa-UI-TC-SemiBold"
            }
        }
        /// GenWanMin2 TC has a regular and a semibold: the medium roles take
        /// the semibold, as the sans roles take Sarasa's semibold.
        var mingPostScript: String {
            let full = ClioFontRegistration.fullBookletFontsActive
            switch self {
            case .regular: return full ? "GenWanMin2TC-R" : "GenWanMin2TC-R-Common"
            case .medium, .semibold: return full ? "GenWanMin2TC-SB" : "GenWanMin2TC-SB-Common"
            }
        }
        var systemWeight: Font.Weight {
            switch self {
            case .regular: .regular
            case .medium: .medium
            case .semibold: .semibold
            }
        }
    }

    #if os(watchOS)
    static let titleSize: CGFloat = 26
    #else
    static let titleSize: CGFloat = 48
    #endif
    static let clockNumeralSize: CGFloat = 104
    static var icon: Font { .system(.body, weight: .medium) }
    static func lyric(_ text: String, current: Bool, classical: Bool = false, size: CGFloat = 30) -> Font {
        custom(current ? .medium : .regular, size: size, relativeTo: .title2, text: text, classical: classical)
    }
    static func lyricTracking(_ text: String) -> CGFloat { containsCJK(text) ? 0 : -0.6 }

    static func registerFonts() {
        _ = ClioFontRegistration.once
    }

    static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { s in
            (0x2E80...0x312F).contains(s.value) || (0x3400...0x9FFF).contains(s.value)
                || (0xF900...0xFAFF).contains(s.value) || (0xFF00...0xFFEF).contains(s.value)
        }
    }

    /// Custom font that switches to Sarasa UI TC for CJK text. Sarasa UI TC
    /// draws Taiwan glyph forms, so a Simplified Chinese interface uses the
    /// system's PingFang SC instead (the system font if that name is missing;
    /// either way the size follows Dynamic Type).
    static func custom(_ weight: Weight, size: CGFloat, relativeTo style: Font.TextStyle,
                       text: String? = nil, classical: Bool = false) -> Font {
        #if NANO_WIDGET_EXTENSION && os(iOS)
        // WidgetKit decodes the archive in another process. A font registered
        // by the containing app can leave the entire widget undecodable.
        return .system(size: scaled(size, style), weight: weight.systemWeight,
                       design: classical ? .serif : .default)
        #else
        if classical { return serif(weight, size: size, relativeTo: style, text: text) }
        registerFonts()
        let useCJK = text.map(containsCJK) ?? false
        if useCJK, simplifiedInterface {
            return .custom(weight.pingFangSCPostScript, size: size, relativeTo: style)
                .weight(weight == .regular ? .regular : .medium)
        }
        let name = useCJK ? weight.cjkPostScript : weight.interPostScript
        return .custom(name, size: size, relativeTo: style)
        #endif
    }

    /// The face for classical music (`ClassicalDetection`): New York for Latin
    /// text, GenWanMin2 TC (源雲明體) for Chinese, at the same sizes and
    /// weights as the sans roles. Chinese characters the bundled subset lacks
    /// come from the full fonts once the Booklet's font pack is on the device,
    /// and from the system font until then. Where the Ming font is not
    /// bundled (the watch), Chinese falls back to the system serif.
    static func serif(_ weight: Weight, size: CGFloat, relativeTo style: Font.TextStyle,
                      text: String? = nil) -> Font {
        registerFonts()
        if text.map(containsCJK) ?? false, mingAvailable {
            return .custom(weight.mingPostScript, size: size, relativeTo: style)
        }
        // New York has no public PostScript name (`UIFont(name:)` gives Times),
        // so it comes from the system font with the role's Dynamic Type scale.
        return .system(size: scaled(size, style), weight: weight.systemWeight, design: .serif)
    }

    /// The bundled Ming subset registered (the iPhone app, its widgets).
    static let mingAvailable: Bool = {
        _ = ClioFontRegistration.once
        let font = CTFontCreateWithName("GenWanMin2TC-R-Common" as CFString, 16, nil)
        return (CTFontCopyPostScriptName(font) as String) == "GenWanMin2TC-R-Common"
    }()

    #if canImport(UIKit)
    static func scaled(_ size: CGFloat, _ style: Font.TextStyle) -> CGFloat {
        let ui: UIFont.TextStyle = switch style {
        case .largeTitle:
            #if os(tvOS)
            .title1
            #else
            .largeTitle
            #endif
        case .title: .title1
        case .title2: .title2
        case .title3: .title3
        case .headline: .headline
        case .subheadline: .subheadline
        case .callout: .callout
        case .footnote: .footnote
        case .caption: .caption1
        case .caption2: .caption2
        default: .body
        }
        return UIFontMetrics(forTextStyle: ui).scaledValue(for: size)
    }
    #else
    static func scaled(_ size: CGFloat, _ style: Font.TextStyle) -> CGFloat { size }
    #endif

    /// The app's interface language is Simplified Chinese.
    static let simplifiedInterface: Bool = {
        let id = Bundle.main.preferredLocalizations.first ?? ""
        return id.hasPrefix("zh-Hans") || id == "zh-CN" || id == "zh-SG"
    }()

    /// Reserved handwriting font (Iansui / 芫荽, SIL OFL 1.1) for upcoming features.
    /// The common-character subset ships in the app; the full font replaces
    /// it once the "booklet-fonts-full" asset pack is on the device.
    static var iansuiPostScript: String {
        ClioFontRegistration.fullBookletFontsActive ? "Iansui-Regular" : "Iansui-Common"
    }

    static func iansui(size: CGFloat, relativeTo style: Font.TextStyle = .body) -> Font {
        registerFonts()
        return .custom(iansuiPostScript, size: size, relativeTo: style)
    }

    /// Big stack word: selected 500, others 400; lowercase Latin with -3%
    /// tracking, Chinese Sarasa UI TC with zero tracking; 48 pt iPhone,
    /// 26 pt watch.
    static func stackWord(_ text: String, selected: Bool, size: CGFloat = titleSize) -> Font {
        if containsCJK(text) {
            return custom(.medium, size: size, relativeTo: .largeTitle, text: text)
        }
        return custom(selected ? .medium : .regular, size: size, relativeTo: .largeTitle, text: text)
    }

    static func stackTracking(_ text: String, size: CGFloat = titleSize) -> CGFloat {
        containsCJK(text) ? 0 : -0.03 * size
    }

    static func display(_ text: String, size: CGFloat = titleSize, classical: Bool = false) -> Font {
        custom(.medium, size: size, relativeTo: .largeTitle, text: text, classical: classical)
    }

    /// Role-based type tokens. Every role scales from its own Dynamic Type style.
    static func watchRow(_ text: String? = nil, classical: Bool = false) -> Font {
        custom(.medium, size: 20, relativeTo: .headline, text: text, classical: classical)
    }

    static func watchClock() -> Font { custom(.medium, size: 52, relativeTo: .largeTitle) }
    static func watchWorkout() -> Font { custom(.medium, size: 40, relativeTo: .largeTitle) }
    static var smallIcon: Font { .system(.footnote, weight: .medium) }
    static func numberTracking(_ size: CGFloat) -> CGFloat { -0.02 * size }
    static let stepsTracking: CGFloat = -2.16
    static let workoutTracking: CGFloat = -1.44
    static let liveTracking: CGFloat = 0.78

    static func big72(_ text: String? = nil, classical: Bool = false) -> Font {
        custom(.medium, size: 72, relativeTo: .largeTitle, text: text, classical: classical)
    }

    static func title48(_ text: String? = nil, classical: Bool = false) -> Font {
        custom(.medium, size: 48, relativeTo: .largeTitle, text: text, classical: classical)
    }

    static func largeRow30(_ text: String? = nil, classical: Bool = false) -> Font {
        custom(.medium, size: 30, relativeTo: .title2, text: text, classical: classical)
    }

    static func row22(_ text: String? = nil, classical: Bool = false) -> Font {
        custom(.medium, size: 22, relativeTo: .title3, text: text, classical: classical)
    }

    static func body17(_ text: String? = nil, classical: Bool = false) -> Font {
        custom(.regular, size: 17, relativeTo: .body, text: text, classical: classical)
    }

    static func secondary15(_ text: String? = nil, classical: Bool = false) -> Font {
        custom(.regular, size: 15, relativeTo: .subheadline, text: text, classical: classical)
    }

    static func note13(_ text: String? = nil, classical: Bool = false) -> Font {
        custom(.regular, size: 13, relativeTo: .footnote, text: text, classical: classical)
    }

    // MARK: The shared pages on the Mac and Apple TV

    /// The list row's main line on the shared pages: the phone's 22, the
    /// Mac design's 15, the TV's 33.
    static func pageRow(_ text: String? = nil, classical: Bool = false) -> Font {
        #if os(tvOS)
        custom(.medium, size: 33, relativeTo: .title2, text: text, classical: classical)
        #elseif os(macOS)
        custom(.medium, size: 15, relativeTo: .body, text: text, classical: classical)
        #else
        row22(text, classical: classical)
        #endif
    }

    /// A track row's title on the shared pages: phone 22, Mac 14, TV 31.
    static func pageTrackTitle(_ text: String? = nil, classical: Bool = false) -> Font {
        #if os(tvOS)
        custom(.medium, size: 31, relativeTo: .title2, text: text, classical: classical)
        #elseif os(macOS)
        custom(.medium, size: 14, relativeTo: .body, text: text, classical: classical)
        #else
        row22(text, classical: classical)
        #endif
    }

    /// The row's second line: phone 15, Mac 12, TV 25.
    static func pageSecondary(_ text: String? = nil, classical: Bool = false) -> Font {
        #if os(tvOS)
        custom(.regular, size: 25, relativeTo: .title3, text: text, classical: classical)
        #elseif os(macOS)
        custom(.regular, size: 12, relativeTo: .footnote, text: text, classical: classical)
        #else
        secondary15(text, classical: classical)
        #endif
    }

    /// A small note or track number: phone 13, Mac 11, TV 25.
    static func pageNote(_ text: String? = nil, classical: Bool = false) -> Font {
        #if os(tvOS)
        custom(.regular, size: 25, relativeTo: .title3, text: text, classical: classical)
        #elseif os(macOS)
        custom(.regular, size: 11, relativeTo: .caption, text: text, classical: classical)
        #else
        note13(text, classical: classical)
        #endif
    }

    /// A row's trailing count or word: phone 15, Mac 12, TV 29.
    static func pageTrailing(_ text: String? = nil) -> Font {
        #if os(tvOS)
        custom(.regular, size: 29, relativeTo: .title3, text: text)
        #elseif os(macOS)
        custom(.regular, size: 12, relativeTo: .footnote, text: text)
        #else
        secondary15(text)
        #endif
    }

    /// The screen title on the shared pages: phone 48, Mac 26, TV 48.
    static func pageTitle(_ text: String? = nil, classical: Bool = false) -> Font {
        #if os(macOS)
        custom(.medium, size: 26, relativeTo: .title, text: text, classical: classical)
        #elseif os(tvOS)
        custom(.medium, size: 48, relativeTo: .largeTitle, text: text, classical: classical)
        #else
        display(text ?? "", classical: classical)
        #endif
    }

    static func numerals(size: CGFloat, text: String? = nil) -> Font {
        custom(.medium, size: size, relativeTo: .largeTitle, text: text)
    }

    static func listMain(size: CGFloat = 22, text: String? = nil, classical: Bool = false) -> Font {
        custom(.medium, size: size, relativeTo: .title3, text: text, classical: classical)
    }

    static func secondary(size: CGFloat = 14, text: String? = nil, classical: Bool = false) -> Font {
        custom(.regular, size: size, relativeTo: .footnote, text: text, classical: classical)
    }

    static func body(size: CGFloat = 16, text: String? = nil, classical: Bool = false) -> Font {
        custom(.regular, size: size, relativeTo: .body, text: text, classical: classical)
    }

    static func label(size: CGFloat = 15, text: String? = nil, classical: Bool = false) -> Font {
        custom(.medium, size: size, relativeTo: .subheadline, text: text, classical: classical)
    }

}

/// Registers the bundled OFL fonts once per process using CoreText so
/// watchOS, iOS widgets and the app resolve the font faces reliably.
/// Extensions (widgets, Messages) carry no fonts of their own: they read the
/// ones in the app they ship inside, so the download holds one copy.
///
/// Booklet fonts: the app bundles subsets with common Traditional and
/// Simplified characters (PostScript names end in "-Common", made by
/// tools/cliopod/booklet-fonts.py). The full fonts come from the Apple-hosted
/// asset pack "booklet-fonts-full"; the app registers them with
/// `registerFullBookletFonts(at:)` once the pack is on the device.
nonisolated enum ClioFontRegistration {
    private static var searchBundles: [Bundle] {
        var list = [Bundle.main]
        let own = Bundle.main.bundleURL
        if own.pathExtension == "appex",
           let host = Bundle(url: own.deletingLastPathComponent().deletingLastPathComponent()) {
            list.append(host)
        }
        return list
    }

    static let once: Bool = {
        let bundles = searchBundles
        for (name, ext, subdir) in [("InterTight[wght]", "ttf", "Fonts"),
                                    ("SarasaUiTC-Regular", "ttf", "Fonts"),
                                    ("SarasaUiTC-SemiBold", "ttf", "Fonts"),
                                    ("GenWanMin2TC-R-Common", "otf", "BookletFonts"),
                                    ("GenWanMin2TC-SB-Common", "otf", "BookletFonts"),
                                    ("Iansui-Common", "ttf", "BookletFonts")] {
            let url = bundles.lazy.compactMap {
                $0.url(forResource: name, withExtension: ext, subdirectory: subdir)
                    ?? $0.url(forResource: name, withExtension: ext)
            }.first
            guard let url else { continue }
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
        return true
    }()

    /// File names of the full Booklet fonts inside the asset pack.
    static let fullBookletFontFiles = ["BookletFontsFull/GenWanMin2TC-R.otf",
                                       "BookletFontsFull/GenWanMin2TC-SB.otf",
                                       "BookletFontsFull/Iansui-Regular.ttf"]

    /// Where the app leaves a copy of the full fonts for its extensions, which
    /// can't read the asset pack themselves. On one volume it takes no space.
    static var sharedBookletFonts: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: AppIdentity.appGroupID)?
            .appending(path: "Fonts", directoryHint: .isDirectory)
    }

    /// An extension's way to the full fonts, once the app has downloaded them.
    static func activateShared() {
        guard !fullBookletFontsActive, let folder = sharedBookletFonts else { return }
        let urls = fullBookletFontFiles.map { folder.appending(path: ($0 as NSString).lastPathComponent) }
        guard urls.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) else { return }
        registerFullBookletFonts(at: urls)
    }

    /// Characters in `text` that the bundled Booklet subset cannot draw.
    static func missingCharacters(in text: String) -> [Character] {
        guard ClioType.mingAvailable, ClioType.containsCJK(text) else { return [] }
        let set = CTFontCopyCharacterSet(CTFontCreateWithName("GenWanMin2TC-R-Common" as CFString, 16, nil))
        var seen = Set<Character>()
        return text.filter { ch in
            // CJK and everything above it (extension B and later included).
            guard let scalar = ch.unicodeScalars.first, scalar.value >= 0x2E80,
                  !(0xFE00...0xFE0F).contains(scalar.value), !ch.unicodeScalars.contains(where: \.properties.isEmojiPresentation),
                  !(0xAC00...0xD7AF).contains(scalar.value), seen.insert(ch).inserted else { return false }
            return !CFCharacterSetIsLongCharacterMember(set, UTF32Char(scalar.value))
        }
    }

    private static let fullLock = NSLock()
    nonisolated(unsafe) private static var fullActive = false

    /// True once the full Booklet fonts (GenWanMin2TC-R, -SB, Iansui-Regular)
    /// are registered in this process.
    static var fullBookletFontsActive: Bool {
        fullLock.withLock { fullActive }
    }

    /// Registers the full Booklet fonts from the asset pack. Returns true when
    /// every file registered (or was already registered).
    @discardableResult
    static func registerFullBookletFonts(at urls: [URL]) -> Bool {
        fullLock.withLock {
            if fullActive { return true }
            var ok = !urls.isEmpty
            for url in urls {
                var error: Unmanaged<CFError>?
                if !CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error) {
                    let code = (error?.takeRetainedValue()).map { CFErrorGetCode($0) } ?? 0
                    if code != CTFontManagerError.alreadyRegistered.rawValue { ok = false }
                }
            }
            fullActive = ok
            return ok
        }
    }
}
