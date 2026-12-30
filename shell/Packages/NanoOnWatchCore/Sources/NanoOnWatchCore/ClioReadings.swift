import Foundation

/// Reading aid mode for lyric lines (S18: 1.1 Zhuyin/Pinyin, 1.3 Jyutping/Furigana/Korean).
public enum ClioReadingMode: String, CaseIterable, Identifiable, Sendable {
    case off
    case zhuyin
    case pinyin
    case furigana
    case romanizedKorean
    case jyutping

    public var id: String { rawValue }
}

/// Extensible hook for Cantonese Jyutping without shipping an unverified dictionary.
public protocol ClioJyutpingProviding: Sendable {
    func jyutping(for text: String) -> String?
}

/// A paired base text and optional reading annotation for vertical ruby rendering.
public struct ClioRubySegment: Equatable, Sendable {
    public let base: String
    public let reading: String?

    public init(base: String, reading: String? = nil) {
        self.base = base
        self.reading = reading
    }
}

/// Offline reading generator powered by CoreFoundation (`kCFStringTransformMandarinLatin`,
/// `kCFStringTransformToLatin`, `kCFStringTransformLatinHiragana`) plus deterministic
/// Pinyin → Zhuyin conversion. Zero network calls.
public enum ClioReadings {
    /// Returns the reading line for `text` in the requested mode, or `nil`
    /// when `mode == .off`, no matching script exists, or no provider is supplied.
    public static func reading(
        for text: String,
        mode: ClioReadingMode,
        jyutpingProvider: (any ClioJyutpingProviding)? = nil
    ) -> String? {
        switch mode {
        case .off:
            return nil
        case .pinyin:
            guard containsHan(text) else { return nil }
            let out = toPinyin(text)
            return out.isEmpty ? nil : out
        case .zhuyin:
            guard containsHan(text) else { return nil }
            let out = pinyinToZhuyin(toPinyin(text))
            return out.isEmpty ? nil : out
        case .furigana:
            guard containsJapanese(text) else { return nil }
            let out = toHiragana(text)
            return out.isEmpty ? nil : out
        case .romanizedKorean:
            guard containsHangul(text) else { return nil }
            let out = toKoreanLatin(text)
            return out.isEmpty ? nil : out
        case .jyutping:
            guard containsHan(text), let jyutpingProvider else { return nil }
            return jyutpingProvider.jyutping(for: text)
        }
    }

    /// Pairs whitespace-delimited tokens or characters with their reading so
    /// vertical CoreText renderers can place interlinear ruby annotations cleanly.
    public static func rubySegments(
        for text: String,
        mode: ClioReadingMode,
        jyutpingProvider: (any ClioJyutpingProviding)? = nil
    ) -> [ClioRubySegment] {
        guard mode != .off else {
            return text.isEmpty ? [] : [ClioRubySegment(base: text)]
        }
        guard let readingLine = reading(for: text, mode: mode, jyutpingProvider: jyutpingProvider) else {
            return text.isEmpty ? [] : [ClioRubySegment(base: text)]
        }
        let tokens = readingLine.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let hanChars = text.filter { !$0.isWhitespace }
        guard mode == .zhuyin || mode == .pinyin, hanChars.count == tokens.count else {
            return [ClioRubySegment(base: text, reading: readingLine)]
        }
        return zip(hanChars, tokens).map { ClioRubySegment(base: String($0), reading: $1) }
    }

    public static func containsHan(_ text: String) -> Bool {
        text.unicodeScalars.contains { s in
            (0x4E00...0x9FFF).contains(s.value) || (0x3400...0x4DBF).contains(s.value)
        }
    }

    public static func containsJapanese(_ text: String) -> Bool {
        text.unicodeScalars.contains { s in
            (0x3040...0x30FF).contains(s.value) || (0x4E00...0x9FFF).contains(s.value)
        }
    }

    public static func containsHangul(_ text: String) -> Bool {
        text.unicodeScalars.contains { s in
            (0xAC00...0xD7AF).contains(s.value) || (0x1100...0x11FF).contains(s.value)
        }
    }

    /// Converts Han text to space-separated accented Pinyin via CoreFoundation.
    public static func toPinyin(_ text: String) -> String {
        let mutable = NSMutableString(string: text)
        CFStringTransform(mutable, nil, kCFStringTransformMandarinLatin, false)
        return (mutable as String)
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    /// Converts Japanese text (Kanji/Kana) into Hiragana via CoreFoundation.
    public static func toHiragana(_ text: String) -> String {
        let mutable = NSMutableString(string: text)
        CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
        CFStringTransform(mutable, nil, kCFStringTransformLatinHiragana, false)
        return (mutable as String).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Converts Korean Hangul into Latin romanization via CoreFoundation.
    public static func toKoreanLatin(_ text: String) -> String {
        let mutable = NSMutableString(string: text)
        CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
        return (mutable as String)
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    /// Converts tone-marked Pinyin syllables into Zhuyin (Bopomofo).
    public static func pinyinToZhuyin(_ pinyin: String) -> String {
        pinyin
            .split(whereSeparator: { $0.isWhitespace })
            .map { convertSyllable(String($0)) }
            .joined(separator: " ")
    }

    private static let toneMap: [Character: (Character, Int)] = [
        "ā": ("a", 1), "á": ("a", 2), "ǎ": ("a", 3), "à": ("a", 4),
        "ē": ("e", 1), "é": ("e", 2), "ě": ("e", 3), "è": ("e", 4),
        "ī": ("i", 1), "í": ("i", 2), "ǐ": ("i", 3), "ì": ("i", 4),
        "ō": ("o", 1), "ó": ("o", 2), "ǒ": ("o", 3), "ò": ("o", 4),
        "ū": ("u", 1), "ú": ("u", 2), "ǔ": ("u", 3), "ù": ("u", 4),
        "ǖ": ("v", 1), "ǘ": ("v", 2), "ǚ": ("v", 3), "ǜ": ("v", 4),
        "ü": ("v", 0),
        "ń": ("n", 2), "ň": ("n", 3), "ǹ": ("n", 4),
    ]

    private static let initials: [(String, String)] = [
        ("zh", "ㄓ"), ("ch", "ㄔ"), ("sh", "ㄕ"),
        ("b", "ㄅ"), ("p", "ㄆ"), ("m", "ㄇ"), ("f", "ㄈ"),
        ("d", "ㄉ"), ("t", "ㄊ"), ("n", "ㄋ"), ("l", "ㄌ"),
        ("g", "ㄍ"), ("k", "ㄎ"), ("h", "ㄏ"),
        ("j", "ㄐ"), ("q", "ㄑ"), ("x", "ㄒ"),
        ("r", "ㄖ"), ("z", "ㄗ"), ("c", "ㄘ"), ("s", "ㄙ"),
    ]

    private static let finals: [String: String] = [
        "a": "ㄚ", "o": "ㄛ", "e": "ㄜ", "ai": "ㄞ", "ei": "ㄟ",
        "ao": "ㄠ", "ou": "ㄡ", "an": "ㄢ", "en": "ㄣ", "ang": "ㄤ",
        "eng": "ㄥ", "er": "ㄦ",
        "i": "ㄧ", "ia": "ㄧㄚ", "ie": "ㄧㄝ", "iao": "ㄧㄠ", "iu": "ㄧㄡ",
        "iou": "ㄧㄡ", "ian": "ㄧㄢ", "in": "ㄧㄣ", "iang": "ㄧㄤ", "ing": "ㄧㄥ",
        "u": "ㄨ", "ua": "ㄨㄚ", "uo": "ㄨㄛ", "uai": "ㄨㄞ", "ui": "ㄨㄟ",
        "uei": "ㄨㄟ", "uan": "ㄨㄢ", "un": "ㄨㄣ", "uen": "ㄨㄣ", "uang": "ㄨㄤ",
        "ong": "ㄨㄥ", "ueng": "ㄨㄥ",
        "v": "ㄩ", "ve": "ㄩㄝ", "ue": "ㄩㄝ", "van": "ㄩㄢ", "vn": "ㄩㄣ",
        "iong": "ㄩㄥ",
    ]

    private static let toneMarks: [Int: String] = [
        0: "˙", 1: "", 2: "ˊ", 3: "ˇ", 4: "ˋ",
    ]

    private static let standaloneMap: [String: String] = [
        "zhi": "ㄓ", "chi": "ㄔ", "shi": "ㄕ", "ri": "ㄖ",
        "zi": "ㄗ", "ci": "ㄘ", "si": "ㄙ",
        "yi": "ㄧ", "ya": "ㄧㄚ", "yo": "ㄧㄛ", "ye": "ㄧㄝ",
        "yao": "ㄧㄠ", "you": "ㄧㄡ", "yan": "ㄧㄢ", "yin": "ㄧㄣ",
        "yang": "ㄧㄤ", "ying": "ㄧㄥ",
        "wu": "ㄨ", "wa": "ㄨㄚ", "wo": "ㄨㄛ", "wai": "ㄨㄞ",
        "wei": "ㄨㄟ", "wan": "ㄨㄢ", "wen": "ㄨㄣ", "wang": "ㄨㄤ",
        "weng": "ㄨㄥ",
        "yu": "ㄩ", "yue": "ㄩㄝ", "yuan": "ㄩㄢ", "yun": "ㄩㄣ",
        "yong": "ㄩㄥ",
    ]

    private static func convertSyllable(_ raw: String) -> String {
        let lower = raw.lowercased()
        var base = ""
        var tone = 0
        var hasLatin = false
        for ch in lower {
            if let mapped = toneMap[ch] {
                base.append(mapped.0)
                if mapped.1 > 0 { tone = mapped.1 }
                hasLatin = true
            } else if ch.isASCII && ch.isLetter {
                base.append(ch)
                hasLatin = true
            } else if !hasLatin {
                return raw
            }
        }
        guard hasLatin, !base.isEmpty else { return raw }

        let suffix = toneMarks[tone] ?? ""
        func format(_ body: String) -> String {
            tone == 0 ? (suffix + body) : (body + suffix)
        }

        if let direct = standaloneMap[base] { return format(direct) }

        for (prefix, bopomofoInitial) in initials where base.hasPrefix(prefix) {
            let rest = String(base.dropFirst(prefix.count))
            let normalizedRest: String
            if ["j", "q", "x"].contains(prefix) {
                switch rest {
                case "u": normalizedRest = "v"
                case "ue": normalizedRest = "ve"
                case "uan": normalizedRest = "van"
                case "un": normalizedRest = "vn"
                default: normalizedRest = rest
                }
            } else {
                normalizedRest = rest
            }
            if let bopomofoFinal = finals[normalizedRest] {
                return format(bopomofoInitial + bopomofoFinal)
            }
        }

        if let bopomofoFinal = finals[base] { return format(bopomofoFinal) }
        return raw
    }
}
