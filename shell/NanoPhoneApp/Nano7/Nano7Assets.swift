import CoreText
import NanoOnWatchCore
import SwiftUI
import UIKit

/// The nano 7 1.1.2 artwork, fonts and strings, rebuilt into the app bundle by
/// `Tools/extract_nano_assets.py --model nano7` (folder `NanoAssets7`, not in git).
@MainActor
final class Nano7Assets {
    static let shared = Nano7Assets()

    private let images = NSCache<NSNumber, UIImage>()
    private let base = Bundle.main.url(forResource: "NanoAssets7", withExtension: nil)
    private var fontDescriptors: [String: CTFontDescriptor] = [:]
    private var fonts: [String: Font] = [:]
    private(set) var strings: [String: [String: String]] = [:]
    /// "zh_TW" when the iPhone's first language is Traditional Chinese, else "en";
    /// Settings › General › Language can override it.
    private(set) var language: String
    private let systemLanguage: String

    private init() {
        images.countLimit = 200
        let first = Locale.preferredLanguages.first ?? "en"
        systemLanguage = (first.hasPrefix("zh-Hant") || first.hasPrefix("zh-TW") || first.hasPrefix("zh-HK")) ? "zh_TW" : "en"
        language = systemLanguage
        if let url = base?.appending(path: "strings_en_zhTW.json"),
           let data = try? Data(contentsOf: url),
           let table = try? JSONDecoder().decode([String: [String: String]].self, from: data) {
            strings = table
        }
        AppText.isTraditionalChinese = { Nano7Assets.shared.language == "zh_TW" }
        AppText.unknownGenre = { Nano7Assets.shared.string(Nano7StringKey.unknownGenre, "Unknown Genre") }
        AppText.unknownComposer = { Nano7Assets.shared.string(Nano7StringKey.unknownComposer, "Unknown Composer") }
        AppText.variousArtists = { Nano7Assets.shared.string(Nano7StringKey.variousArtists, "Various Artists") }
        AppText.receivedAlbumTitle = { Nano7Assets.shared.language == "zh_TW" ? "匯入項目" : "Imports" }
        AppText.videoChapterTitle = { _ in Nano7Assets.shared.string(0x0dad_0c9b, "Chapter %d") }
        AppText.radioCountryName = { code, fallback in
            let locale = Locale(identifier: Nano7Assets.shared.language == "zh_TW" ? "zh_Hant_TW" : "en_US")
            let system = locale.localizedString(forRegionCode: code)
            if let key = RadioAreaDirectory.firmwareCountryKey(code) {
                return Nano7Assets.shared.string(key, Locale(identifier: "en_US").localizedString(forRegionCode: code) ?? fallback)
            }
            return system ?? fallback
        }
    }

    /// The nano's language as a locale, for the app's own words. The firmware
    /// has English and Traditional Chinese only.
    var locale: Locale { Locale(identifier: language == "zh_TW" ? "zh_TW" : "en_US") }

    /// One of the app's own words, in the nano's language.
    func localized(_ key: String) -> String { String(localized: String.LocalizationValue(key), locale: locale) }

    /// Sets the nano's language ("en", "zh_TW", nil = the iPhone's). True if it changed.
    func setLanguageOverride(_ override: String?) -> Bool {
        let new = override.flatMap { ["en", "zh_TW"].contains($0) ? $0 : nil } ?? systemLanguage
        guard new != language else { return false }
        language = new
        return true
    }

    func image(_ index: Int) -> UIImage? {
        if let hit = images.object(forKey: index as NSNumber) { return hit }
        // Hi-res first (`ImagesHD/n7_NNNN@4x.png`, made by `extract_nano_assets.py --upscale`,
        // not in git): scale 4 keeps `size` equal to the 1x bitmap's, so layout never moves.
        if let hd = base?.appending(path: String(format: "ImagesHD/n7_%04d@4x.png", index)),
           let data = try? Data(contentsOf: hd),
           let src = UIImage(data: data)?.cgImage {
            let image = UIImage(cgImage: src, scale: 4, orientation: .up)
            images.setObject(image, forKey: index as NSNumber)
            return image
        }
        guard let url = base?.appending(path: String(format: "Images/n7_%04d.png", index)),
              let image = UIImage(contentsOfFile: url.path) else { return nil }
        images.setObject(image, forKey: index as NSNumber)
        return image
    }

    /// A SilverDB string in the nano's language, or `fallback`.
    func string(_ key: UInt32, _ fallback: String) -> String {
        guard key != 0, let row = strings[String(format: "0x%08x", key)],
              let value = row[language], !value.isEmpty else { return fallback }
        return value
    }

    /// The firmware's Helvetica, made straight from the file so iOS's own Helvetica
    /// (same PostScript name) is never picked instead.
    func font(bold: Bool, size: CGFloat) -> Font {
        let file = bold ? "HelveticaBold.ttf" : "Helvetica.ttf"
        let key = "\(file)|\(size)"
        if let f = fonts[key] { return f }
        let font: Font
        if let d = descriptor(file) {
            font = Font(CTFontCreateWithFontDescriptor(d, size, nil))
        } else {
            font = .system(size: size, weight: bold ? .bold : .regular)
        }
        fonts[key] = font
        return font
    }

    /// `ipod_glyphs.ttf`: the firmware's symbol font (U+F7F4 shuffle, U+F7F5 repeat, …).
    func glyphFont(size: CGFloat) -> Font {
        let key = "glyphs|\(size)"
        if let f = fonts[key] { return f }
        let font = descriptor("ipod_glyphs.ttf").map { Font(CTFontCreateWithFontDescriptor($0, size, nil)) }
            ?? .system(size: size)
        fonts[key] = font
        return font
    }

    private func descriptor(_ file: String) -> CTFontDescriptor? {
        if let d = fontDescriptors[file] { return d }
        guard let url = base?.appending(path: "Fonts/\(file)"),
              let data = try? Data(contentsOf: url),
              let list = CTFontManagerCreateFontDescriptorsFromData(data as CFData) as? [CTFontDescriptor],
              let d = list.first else { return nil }
        fontDescriptors[file] = d
        return d
    }
}

/// One firmware bitmap at its own size in canvas units (1 unit = 1 nano pixel).
struct N7Image: View {
    let index: Int
    var width: CGFloat?
    var height: CGFloat?

    var body: some View {
        if let ui = Nano7Assets.shared.image(index) {
            Image(uiImage: ui)
                .resizable()
                .frame(width: width ?? ui.size.width, height: height ?? ui.size.height)
        } else {
            Color.clear.frame(width: width ?? 0, height: height ?? 0)
        }
    }
}

extension View {
    /// Text in the firmware font with the nano's 1-pixel dark shadow below.
    func nano7Text(bold: Bool, size: CGFloat, color: Color, shadow: Color? = nil) -> some View {
        font(Nano7Assets.shared.font(bold: bold, size: size))
            .foregroundStyle(color)
            .shadow(color: shadow ?? .clear, radius: 0, x: 0, y: shadow == nil ? 0 : 1)
    }
}

extension Animation {
    /// A firmware transition (Core `PixoTiming`). Linear and the two quadratics are exact
    /// as cubic Béziers; the others run Core's curve function frame by frame.
    static func nano7(_ timing: PixoTiming) -> Animation {
        let base: Animation
        switch timing.curve {
        case .linear:
            base = .linear(duration: timing.duration)
        case .quadEaseOut, .quadEaseIn:
            let c = timing.curve.cubicControlPoints!
            base = .timingCurve(c.x1, c.y1, c.x2, c.y2, duration: timing.duration)
        case .hold, .popTable, .overshoot:
            base = Animation(PixoCurveAnimation(curve: timing.curve, duration: timing.duration))
        }
        return timing.delayMS > 0 ? base.delay(timing.delay) : base
    }

    static func nano7(_ timing: PlayerTiming) -> Animation {
        let d = timing.duration ?? 0.25
        switch timing.curve {
        case .easeIn: return .easeIn(duration: d)
        case .easeOut: return .easeOut(duration: d)
        case .quadraticEaseOut: return .timingCurve(1 / 3, 2 / 3, 2 / 3, 1, duration: d)
        case .easeInOut: return .easeInOut(duration: d)
        case .linear: return .linear(duration: d)
        case .snappy: return .snappy
        case .systemDefault: return .default
        }
    }
}

/// A firmware curve SwiftUI has no preset for (hold, the pop table, the 1.3 overshoot),
/// evaluated with Core's `PixoCurve.value`.
struct PixoCurveAnimation: CustomAnimation {
    let curve: PixoCurve
    let duration: TimeInterval

    func animate<V: VectorArithmetic>(value: V, time: TimeInterval, context: inout AnimationContext<V>) -> V? {
        guard time < duration else { return nil }
        return value.scaled(by: curve.value(time / duration))
    }
}

/// The app zoom's rect animation (Core `PlayerHomeLayout.launchZoom`): a separate x and y
/// scale about the anchor that maps the screen onto the icon's rect.
struct Nano7ZoomModifier: ViewModifier {
    let scaleX: Double
    let scaleY: Double
    let anchor: UnitPoint

    func body(content: Content) -> some View {
        content.scaleEffect(x: scaleX, y: scaleY, anchor: anchor)
    }
}
