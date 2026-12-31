import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// The clock's large numerals: plain white type on the light, like the
/// system Clock app and every other large word in ClioPod. Inter Tight Light
/// with tabular digits, so a running stopwatch never shifts sideways. No
/// glass and no material: Liquid Glass stays on the controls.
struct ClioClockNumerals: View {
    let text: String
    var maxWidth: CGFloat? = nil
    var maxHeight: CGFloat? = nil
    /// Larger than the type scale where the dial has room (iPad); maxWidth and
    /// maxHeight still cap it.
    var grow: CGFloat = 1

    @ScaledMetric(relativeTo: .largeTitle) private var dynamicSize: CGFloat = ClioType.clockNumeralSize

    var body: some View {
        let size = resolvedSize
        Text(text)
            .font(Self.font(size: size))
            .tracking(ClioType.numberTracking(size))
            .clioOnLight(.focus)
            .lineLimit(1)
            .fixedSize()
            .accessibilityLabel(Text(text))
    }

    /// The type-scale size, shrunk only as far as maxWidth and maxHeight need.
    private var resolvedSize: CGFloat {
        let size = dynamicSize * grow
        let measured = Self.measure(text, size: size)
        var scale: CGFloat = 1
        if let maxWidth, measured.width > maxWidth, measured.width > 0 {
            scale = min(scale, maxWidth / measured.width)
        }
        if let maxHeight, measured.height > maxHeight, measured.height > 0 {
            scale = min(scale, maxHeight / measured.height)
        }
        return max(12, size * scale)
    }

    static func measure(_ text: String, size: CGFloat) -> CGSize {
        let font = uiFont(size: size)
        let bounds = (text as NSString).size(withAttributes: [
            .font: font, .kern: ClioType.numberTracking(size),
        ])
        #if os(macOS)
        let height = ceil(font.ascender - font.descender + font.leading)
        #else
        let height = ceil(font.lineHeight)
        #endif
        return CGSize(width: ceil(bounds.width), height: height)
    }

    /// Inter Tight at weight 300 with tabular figures. The size already
    /// follows Dynamic Type through @ScaledMetric, so the font is fixed-size.
    static func font(size: CGFloat) -> Font { Font(uiFont(size: size)) }

    #if os(macOS)
    /// The same face through AppKit: CoreText's variation axis and number spacing.
    static func uiFont(size: CGFloat) -> NSFont {
        ClioType.registerFonts()
        guard let base = NSFont(name: ClioType.Weight.regular.interPostScript, size: size) else {
            return .monospacedDigitSystemFont(ofSize: size, weight: .light)
        }
        let wght = 0x7767_6874 // 'wght'
        let descriptor = base.fontDescriptor.addingAttributes([
            .variation: [NSNumber(value: wght): NSNumber(value: 300)],
            .featureSettings: [[
                NSFontDescriptor.FeatureKey.typeIdentifier: kNumberSpacingType,
                NSFontDescriptor.FeatureKey.selectorIdentifier: kMonospacedNumbersSelector,
            ]],
        ])
        return NSFont(descriptor: descriptor, size: size) ?? base
    }
    #else
    static func uiFont(size: CGFloat) -> UIFont {
        ClioType.registerFonts()
        guard let base = UIFont(name: ClioType.Weight.regular.interPostScript, size: size) else {
            return .monospacedDigitSystemFont(ofSize: size, weight: .light)
        }
        let wght = 0x7767_6874 // 'wght'
        let descriptor = base.fontDescriptor.addingAttributes([
            UIFontDescriptor.AttributeName(rawValue: kCTFontVariationAttribute as String): [wght: 300],
            .featureSettings: [[
                UIFontDescriptor.FeatureKey.type: kNumberSpacingType,
                UIFontDescriptor.FeatureKey.selector: kMonospacedNumbersSelector,
            ]],
        ])
        return UIFont(descriptor: descriptor, size: size)
    }
    #endif
}
