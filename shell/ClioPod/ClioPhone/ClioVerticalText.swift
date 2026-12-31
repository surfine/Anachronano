import CoreText
import NanoOnWatchCore
import NaturalLanguage
import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Detects whether a song's lyrics are primarily Chinese or Japanese so that
/// landscape iPhone and unfolded iPhone Duo layouts can switch to vertical text.
enum ClioLyricsLanguage {
    static func isVerticalPreferred(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(trimmed)
        let hypotheses = recognizer.languageHypotheses(withMaximum: 3)
        let cjkScore = (hypotheses[.traditionalChinese] ?? 0)
            + (hypotheses[.simplifiedChinese] ?? 0)
            + (hypotheses[.japanese] ?? 0)
        return cjkScore >= 0.35
    }

    /// The last song's answer: the pages ask on every update.
    @MainActor private static var last: (text: String, vertical: Bool)?

    @MainActor
    static func isVerticalPreferred(_ lyrics: TimedLyrics) -> Bool {
        let text = lyrics.lines.map(\.text).joined(separator: "\n")
        if let last, last.text == text { return last.vertical }
        let vertical = isVerticalPreferred(text)
        last = (text, vertical)
        return vertical
    }
}

/// Resolves the Booklet Ming font: the full GenWanMin2 TC (源雲明體, OFL) when
/// the "booklet-fonts-full" asset pack is on the device, otherwise the bundled
/// common-character subset, then Songti TC or the system font.
enum ClioBookletFont {
    #if canImport(UIKit)
    static func font(size: CGFloat, bold: Bool = false) -> UIFont {
        ClioType.registerFonts()
        ClioBookletFontPack.activateIfLocal()
        let candidates = bold
            ? ["GenWanMin2TC-SB", "GenWanMin2TC-SB-Common", "STSongti-TC-Bold", "Songti TC Bold"]
            : ["GenWanMin2TC-R", "GenWanMin2TC-R-Common", "STSongti-TC-Regular", "Songti TC"]
        for name in candidates {
            if let f = UIFont(name: name, size: size) { return f }
        }
        return .systemFont(ofSize: size, weight: bold ? .semibold : .regular)
    }

    static func swiftUIFont(size: CGFloat, bold: Bool = false) -> Font {
        Font(font(size: size, bold: bold))
    }

    static var isGenWanSerifAvailable: Bool {
        ClioType.registerFonts()
        return UIFont(name: "GenWanMin2TC-R", size: 16) != nil
            || UIFont(name: "GenWanMin2TC-R-Common", size: 16) != nil
    }
    #else
    static func nsFont(size: CGFloat, bold: Bool = false) -> NSFont {
        ClioType.registerFonts()
        ClioBookletFontPack.activateIfLocal()
        let candidates = bold
            ? ["GenWanMin2TC-SB", "GenWanMin2TC-SB-Common", "STSongti-TC-Bold", "Songti TC Bold"]
            : ["GenWanMin2TC-R", "GenWanMin2TC-R-Common", "STSongti-TC-Regular", "Songti TC"]
        for name in candidates {
            if let f = NSFont(name: name, size: size) { return f }
        }
        return .systemFont(ofSize: size, weight: bold ? .semibold : .regular)
    }

    static func swiftUIFont(size: CGFloat, bold: Bool = false) -> Font {
        Font(nsFont(size: size, bold: bold))
    }

    static var isGenWanSerifAvailable: Bool {
        ClioType.registerFonts()
        return NSFont(name: "GenWanMin2TC-R", size: 16) != nil
            || NSFont(name: "GenWanMin2TC-R-Common", size: 16) != nil
    }
    #endif
}

#if canImport(UIKit)
/// Core Text vertical text renderer (`CTFrameProgression.rightToLeft`).
/// CJK characters flow top-to-bottom in columns ordered right-to-left;
/// ASCII/Latin runs rotate 90° naturally in vertical glyph layout.
struct ClioVerticalTextView: UIViewRepresentable {
    let lines: [String]
    var activeIndex: Int? = nil
    var textColor: UIColor = .white
    var dimmedAlpha: CGFloat = 0.42
    var fontSize: CGFloat = 24
    var activeFontSize: CGFloat = 28
    var lineSpacing: CGFloat = 14
    var useBookletFont: Bool = false
    /// Set to lay long text out in tiers (段組み): each tier is this tall, its
    /// columns run right to left, and the next tier continues below it, so a
    /// vertical ScrollView can show text that is wider than the page.
    var tierHeight: CGFloat? = nil

    static let tierGap: CGFloat = 28

    func makeUIView(context: Context) -> VerticalCanvasView {
        let view = VerticalCanvasView()
        view.backgroundColor = .clear
        view.isOpaque = false
        view.isUserInteractionEnabled = false
        view.contentMode = .redraw
        return view
    }

    func updateUIView(_ uiView: VerticalCanvasView, context: Context) {
        uiView.configure(
            lines: lines,
            activeIndex: activeIndex,
            textColor: textColor,
            dimmedAlpha: dimmedAlpha,
            fontSize: fontSize,
            activeFontSize: activeFontSize,
            lineSpacing: lineSpacing,
            useBookletFont: useBookletFont,
            tierHeight: tierHeight
        )
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: VerticalCanvasView, context: Context) -> CGSize? {
        guard let tierHeight, let width = proposal.width, width > 8 else { return nil }
        let text = Self.attributed(lines: lines, activeIndex: activeIndex, textColor: textColor,
                                   dimmedAlpha: dimmedAlpha, fontSize: fontSize, activeFontSize: activeFontSize,
                                   lineSpacing: lineSpacing, useBookletFont: useBookletFont)
        let height = Self.tierHeight(text, cap: tierHeight)
        let tiers = max(1, Self.tierRanges(text, width: width, tierHeight: height).count)
        return CGSize(width: width, height: CGFloat(tiers) * height + CGFloat(tiers - 1) * Self.tierGap)
    }

    static func attributed(lines: [String], activeIndex: Int?, textColor: UIColor, dimmedAlpha: CGFloat,
                           fontSize: CGFloat, activeFontSize: CGFloat, lineSpacing: CGFloat,
                           useBookletFont: Bool) -> NSAttributedString {
        let attributed = NSMutableAttributedString()
        for (index, line) in lines.enumerated() {
            let isActive = activeIndex == nil || activeIndex == index
            let size = (activeIndex != nil && activeIndex == index) ? activeFontSize : fontSize
            let font: UIFont = useBookletFont
                ? ClioBookletFont.font(size: size, bold: activeIndex == index)
                : .systemFont(ofSize: size, weight: activeIndex == index ? .semibold : .regular)
            let color = isActive ? textColor : textColor.withAlphaComponent(dimmedAlpha)

            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = lineSpacing
            paragraph.lineBreakMode = .byWordWrapping

            let segment = NSMutableAttributedString(string: line)
            let range = NSRange(location: 0, length: segment.length)
            segment.addAttribute(.font, value: font, range: range)
            segment.addAttribute(.foregroundColor, value: color, range: range)
            segment.addAttribute(.paragraphStyle, value: paragraph, range: range)

            // Apply vertical glyph forms to CJK/fullwidth characters while letting
            // Latin letters/words rotate 90° naturally in the vertical line box.
            let nsLine = line as NSString
            nsLine.enumerateSubstrings(in: range, options: .byComposedCharacterSequences) { sub, subRange, _, _ in
                guard let sub, let scalar = sub.unicodeScalars.first else { return }
                segment.addAttribute(
                    NSAttributedString.Key(kCTVerticalFormsAttributeName as String),
                    value: VerticalCanvasView.usesVerticalForm(scalar),
                    range: subRange
                )
            }

            attributed.append(segment)
            if index < lines.count - 1 {
                attributed.append(NSAttributedString(string: "\n"))
            }
        }
        return attributed
    }

    static let frameAttributes: CFDictionary = [
        kCTFrameProgressionAttributeName: CTFrameProgression.rightToLeft.rawValue
    ] as CFDictionary

    /// A tier is as tall as the longest line, at most `cap`, so the next tier
    /// starts right below short lines instead of a page further down.
    static func tierHeight(_ text: NSAttributedString, cap: CGFloat) -> CGFloat {
        var longest: CGFloat = 0
        (text.string as NSString).enumerateSubstrings(
            in: NSRange(location: 0, length: text.length), options: .byParagraphs
        ) { _, range, _, _ in
            longest = max(longest, text.attributedSubstring(from: range).size().width)
        }
        return min(cap, ceil(longest) + 12)
    }

    /// The part of the text each tier holds.
    static func tierRanges(_ text: NSAttributedString, width: CGFloat, tierHeight: CGFloat) -> [CFRange] {
        let framesetter = CTFramesetterCreateWithAttributedString(text as CFAttributedString)
        let path = CGPath(rect: CGRect(x: 0, y: 0, width: width, height: tierHeight).insetBy(dx: 4, dy: 4), transform: nil)
        var ranges: [CFRange] = []
        var start = 0
        while start < text.length, ranges.count < 200 {
            let frame = CTFramesetterCreateFrame(framesetter, CFRangeMake(start, 0), path, frameAttributes)
            let visible = CTFrameGetVisibleStringRange(frame)
            guard visible.length > 0 else { break }
            ranges.append(visible)
            start = visible.location + visible.length
        }
        return ranges
    }

    final class VerticalCanvasView: UIView {
        private var lines: [String] = []
        private var activeIndex: Int?
        private var textColor: UIColor = .white
        private var dimmedAlpha: CGFloat = 0.42
        private var fontSize: CGFloat = 24
        private var activeFontSize: CGFloat = 28
        private var lineSpacing: CGFloat = 14
        private var useBookletFont: Bool = false
        private var tierHeight: CGFloat?

        func configure(
            lines: [String],
            activeIndex: Int?,
            textColor: UIColor,
            dimmedAlpha: CGFloat,
            fontSize: CGFloat,
            activeFontSize: CGFloat,
            lineSpacing: CGFloat,
            useBookletFont: Bool,
            tierHeight: CGFloat?
        ) {
            self.lines = lines
            self.activeIndex = activeIndex
            self.textColor = textColor
            self.dimmedAlpha = dimmedAlpha
            self.fontSize = fontSize
            self.activeFontSize = activeFontSize
            self.lineSpacing = lineSpacing
            self.useBookletFont = useBookletFont
            self.tierHeight = tierHeight
            setNeedsDisplay()
        }

        override func draw(_ rect: CGRect) {
            guard !lines.isEmpty, let ctx = UIGraphicsGetCurrentContext() else { return }
            ctx.saveGState()
            // Flip to Core Text coordinate space (origin bottom-left).
            ctx.textMatrix = .identity
            ctx.translateBy(x: 0, y: bounds.height)
            ctx.scaleBy(x: 1, y: -1)

            let attributed = ClioVerticalTextView.attributed(
                lines: lines, activeIndex: activeIndex, textColor: textColor, dimmedAlpha: dimmedAlpha,
                fontSize: fontSize, activeFontSize: activeFontSize, lineSpacing: lineSpacing,
                useBookletFont: useBookletFont)
            let framesetter = CTFramesetterCreateWithAttributedString(attributed as CFAttributedString)
            let attrs = ClioVerticalTextView.frameAttributes
            if let cap = tierHeight {
                let tierHeight = ClioVerticalTextView.tierHeight(attributed, cap: cap)
                let ranges = ClioVerticalTextView.tierRanges(attributed, width: bounds.width, tierHeight: tierHeight)
                for (i, range) in ranges.enumerated() {
                    let top = CGFloat(i) * (tierHeight + ClioVerticalTextView.tierGap)
                    let tier = CGRect(x: 0, y: bounds.height - top - tierHeight, width: bounds.width, height: tierHeight)
                    let path = CGPath(rect: tier.insetBy(dx: 4, dy: 4), transform: nil)
                    CTFrameDraw(CTFramesetterCreateFrame(framesetter, CFRangeMake(range.location, 0), path, attrs), ctx)
                }
            } else {
                let path = CGPath(rect: bounds.insetBy(dx: 4, dy: 4), transform: nil)
                CTFrameDraw(CTFramesetterCreateFrame(framesetter, CFRangeMake(0, 0), path, attrs), ctx)
            }
            ctx.restoreGState()
        }

        fileprivate static func usesVerticalForm(_ scalar: Unicode.Scalar) -> Bool {
            let v = scalar.value
            return (0x2E80...0x30FF).contains(v)
                || (0x3400...0x9FFF).contains(v)
                || (0xF900...0xFAFF).contains(v)
                || (0xFF00...0xFFEF).contains(v)
                || (0x20000...0x2A6DF).contains(v)
        }
    }
}

#endif
