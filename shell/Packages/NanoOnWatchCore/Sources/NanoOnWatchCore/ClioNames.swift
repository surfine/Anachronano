import Foundation
import NaturalLanguage

/// Names the recognizer writes by ear ("Anthrockic", "36克", "新建火箭").
///
/// The system's recognizer takes no hints, so the names are put back here: from
/// the episode's own notes first, then from a short list of names that turn up
/// in the news. A name is only put where something that sounds like it was
/// heard, and where the words around it speak of the same thing.
public struct ClioNames {
    struct Name: Sendable {
        var text: String
        /// Words that must be near it (any one). Empty: it stands for itself.
        var near: [String] = []
        /// Written like this by the recognizer, though it sounds less alike.
        var heard: [String] = []
        /// From the episode's notes: more trust.
        var fromNotes = false
    }

    private static let models = ["Anthropic", "Claude", "OpenAI", "ChatGPT", "Gemini", "DeepSeek", "Sonnet", "Opus", "Haiku", "GPT",
                                 "模型", "大模型", "人工智能", "人工智慧", "LLM", "AI"]
    private static let space = ["SpaceX", "Spacex", "Spacecs", "火箭", "马斯克", "馬斯克", "发射", "發射", "助推", "推器", "升空", "回收", "航天", "太空", "Starship", "NASA", "launch", "rocket"]
    private static let press = ["报道", "報道", "報導", "消息", "记者", "記者", "获悉", "獲悉", "网", "網", "周刊", "分析", "传媒", "傳媒"]
    private static let apple = ["Apple", "苹果", "蘋果", "iPhone", "iOS", "iPad", "Mac", "WWDC", "MagSafe", "OS"]

    /// Names in the news that the recognizer does not know.
    static let known: [Name] = [
        Name(text: "Anthropic", near: [], heard: ["anthope", "anthrop", "androp", "anthrockic"]),
        Name(text: "Claude", near: models, heard: ["claud", "cloude", "clode"]),
        Name(text: "Sonnet", near: models, heard: ["soni", "sonat", "sonnett", "sonet", "sonic"]),
        Name(text: "Opus", near: models, heard: ["opis", "opluss", "oppus", "opas", "oplus"]),
        Name(text: "Haiku", near: models), Name(text: "OpenAI"), Name(text: "ChatGPT"), Name(text: "Codex", near: models),
        Name(text: "Gemini", near: models), Name(text: "DeepMind"), Name(text: "DeepSeek"), Name(text: "Qwen", near: models, heard: ["kwen", "quen"]),
        Name(text: "Kimi", near: models), Name(text: "MiniMax", near: models), Name(text: "Mistral", near: models),
        Name(text: "Perplexity", near: models), Name(text: "Midjourney"), Name(text: "Nvidia", heard: ["envidia", "invidia"]),
        Name(text: "TSMC"), Name(text: "SpaceX", heard: ["spacecs", "spacex", "spaex", "spacexs"]),
        Name(text: "Starship", near: space), Name(text: "Starlink", near: space),
        Name(text: "visionOS"), Name(text: "watchOS"), Name(text: "macOS"), Name(text: "iPadOS"), Name(text: "MagSafe"), Name(text: "AirPods"),
        Name(text: "HomePod"), Name(text: "CarPlay"), Name(text: "SwiftUI"), Name(text: "TestFlight", near: apple), Name(text: "WWDC"),
        Name(text: "Daring Fireball"), Name(text: "John Gruber"), Name(text: "Stratechery", near: ["Ben", "Thompson", "Dithering"], heard: ["strategy", "stratechary", "stratekery"]),
        Name(text: "Ben Thompson"), Name(text: "Six Colors", near: ["Jason", "Snell"], heard: ["6colors", "sixcolours"]), Name(text: "Jason Snell"),
        Name(text: "MacStories"), Name(text: "Mark Gurman"), Name(text: "Ming-Chi Kuo"),
        Name(text: "星舰", near: space), Name(text: "星艦", near: space), Name(text: "助推器"), Name(text: "星链", near: space), Name(text: "星鏈", near: space),
        Name(text: "财新", near: press), Name(text: "財新", near: press), Name(text: "铜师傅"), Name(text: "銅師傅"), Name(text: "铜器", near: ["铜师傅", "同师傅", "工艺"]), Name(text: "銅器", near: ["銅師傅", "同師傅", "工藝"]),
        Name(text: "寿喜烧"), Name(text: "壽喜燒"),
    ]

    /// 36 grams is a weight; before these it is the news site.
    private static let kr = ["的分析", "分析", "报道", "報導", "的报道", "的報導", "获悉", "獲悉", "消息", "认为", "認為", "研究院", "记者", "記者", "独家", "獨家", "首发", "首發"]

    struct Piece: Equatable {
        var text: String
        /// 0...1 from the recognizer; nil in a publisher's transcript.
        var confidence: Double?
    }
    /// Pieces `range` become `words`.
    struct Change: Equatable {
        var range: Range<Int>
        var words: [String]
    }

    private struct Entry {
        var name: Name
        var words: [String]
        var isHan: Bool
        /// Latin: the letters as they sound. Han: one sound per character.
        var sound: String
        var sounds: [String]
        var plain: String
        var code: [UInt8] = []
    }
    private var latin: [Entry] = []
    /// Latin names by their letters, and by what they are heard as.
    private var byLetters: [String: [Int]] = [:]
    private var han: [Entry] = []
    private let noteText: String

    init(notes: [String]) {
        noteText = notes.joined(separator: "\n")
        var seen = Set<String>()
        for name in Self.names(in: noteText).map({ Name(text: $0, fromNotes: true) }) + Self.known {
            guard seen.insert(name.text).inserted else { continue }
            if name.text.allSatisfy({ Self.isHan(String($0)) }) {
                han.append(Entry(name: name, words: name.text.map(String.init), isHan: true, sound: "",
                                 sounds: name.text.map { Self.sound(ofHan: $0) }, plain: name.text))
            } else {
                let plain = Self.letters(name.text)
                latin.append(Entry(name: name, words: name.text.split(separator: " ").map(String.init), isHan: false,
                                   sound: Self.sound(ofLatin: plain), sounds: [], plain: plain,
                                   code: Array(Self.sound(ofLatin: plain).utf8)))
                for letters in [plain] + name.heard { byLetters[letters, default: []].append(latin.count - 1) }
            }
        }
    }

    /// Names whose own English form a translator does not know ("Master Tong").
    private static let latinForms = [("36氪", "36Kr"), ("铜师傅", "Tongshifu"), ("銅師傅", "Tongshifu"), ("财新", "Caixin"), ("財新", "Caixin"),
                                     ("寿喜烧", "sukiyaki"), ("壽喜燒", "sukiyaki")]
    public static func forTranslation(_ line: String, into language: String) -> String {
        guard !["zh", "ja", "ko", "yue"].contains(language) else { return line }
        return latinForms.reduce(line) { $0.replacingOccurrences(of: $1.0, with: " \($1.1) ") }
    }

    // MARK: Finding

    /// What to put right in `pieces` (a Chinese character or a Latin word each).
    /// Only pieces from `first` on: the ones before were looked at already.
    func changes(in pieces: [Piece], from first: Int = 0) -> [Change] {
        guard first < pieces.count else { return [] }
        // In Chinese speech a Latin word is a name more often than not.
        let hanCount = pieces.reduce(0) { $0 + (Self.isHan($1.text) ? 1 : 0) }
        let inChinese = hanCount * 2 > pieces.count
        // The recognizer writes one script throughout.
        let traditional = pieces.contains { "這們個來對時會說學國為過還進開關點問見後應".contains($0.text) }
        var out: [Change] = []
        var taken = IndexSet()
        func take(_ range: Range<Int>, _ words: [String]) {
            guard !taken.intersects(integersIn: range) else { return }
            taken.insert(integersIn: range)
            if pieces[range].map(\.text) != words { out.append(Change(range: range, words: words)) }
        }

        // The news site 36氪.
        for i in (first..<pieces.count).dropLast() where pieces[i].text == "36" && ["克", "课", "課", "刻", "氪", "K", "Kr"].contains(pieces[i + 1].text) {
            let rest = pieces[(i + 2)...].prefix(4).map(\.text).joined()
            if noteText.contains("36氪") || noteText.lowercased().contains("36kr") || Self.kr.contains(where: rest.hasPrefix) {
                take(i..<i + 2, ["36", "氪"])
            }
        }

        let sounds = pieces.indices.map { $0 >= first && Self.isHan(pieces[$0].text) ? Self.sound(ofHan: Character(pieces[$0].text)) : "" }
        for n in stride(from: 5, through: 2, by: -1) {
            for entry in han where entry.sounds.count == n && pieces.count - first >= n {
                let isTraditional = entry.name.text != Self.simplified(entry.name.text)
                if !entry.name.fromNotes, isTraditional != traditional, Self.hasBothScripts(entry.name.text) { continue }
                for i in first...(pieces.count - n) where sounds[i] == entry.sounds[0] {
                    let span = pieces[i..<i + n]
                    guard sounds[i..<i + n].elementsEqual(entry.sounds), near(entry.name, i..<i + n, in: pieces) else { continue }
                    // Two characters from the notes alone are too short to be sure of.
                    if n == 2, entry.name.near.isEmpty, (span.compactMap(\.confidence).min() ?? 1) > 0.9 { continue }
                    take(i..<i + n, entry.words)
                }
            }
        }

        var found: [(range: Range<Int>, words: [String], score: Double)] = []
        for n in 1...3 where pieces.count - first >= n {
            for i in first...(pieces.count - n) {
                let span = pieces[i..<i + n]
                guard span.allSatisfy({ Self.isLatin($0.text) }), span.contains(where: { $0.text.contains(where: \.isLetter) }),
                      !taken.intersects(integersIn: i..<i + n) else { continue }
                let heard = Self.letters(span.map(\.text).joined())
                guard heard.count >= 3 else { continue }
                let sure = span.compactMap(\.confidence).min()
                var best: (Entry, Double)?
                // Heard with confidence, a word is only a name if its letters say so.
                let certain = (sure ?? 0) > 0.93
                let sound = certain ? "" : Self.sound(ofLatin: heard)
                let candidates = certain ? byLetters[heard] ?? [] : Array(latin.indices)
                for index in candidates where abs(latin[index].words.count - n) <= 1 {
                    let entry = latin[index]
                    guard let score = score(entry, heard: heard, sound: sound, words: span.map(\.text), sure: sure,
                                            inChinese: inChinese, range: i..<i + n, pieces: pieces) else { continue }
                    if score > (best?.1 ?? 0) { best = (entry, score) }
                }
                if let best { found.append((i..<i + n, best.0.words, best.1)) }
            }
        }
        // The best fit first: "of 6 colors" sounds like Six Colors too, but not as much.
        for f in found.sorted(by: { ($0.score, $0.range.count) > ($1.score, $1.range.count) }) { take(f.range, f.words) }
        return out.sorted { $0.range.lowerBound < $1.range.lowerBound }
    }

    /// How well a name fits what was heard; nil when it does not.
    private func score(_ entry: Entry, heard: String, sound: String, words: [String], sure: Double?, inChinese: Bool,
                       range: Range<Int>, pieces: [Piece]) -> Double? {
        let name = entry.name
        let heardAs = name.heard.contains(heard)
        if entry.plain != heard, !heardAs {
            // Nothing alike: most of them, and near() is the slow part.
            guard entry.code.count >= 4, abs(entry.code.count - sound.utf8.count) * 4 <= max(entry.code.count, sound.utf8.count),
                  sound.utf8.first == entry.code[0] || entry.code.count >= 8 else { return nil }
        }
        let alike = entry.plain == heard || heardAs ? 1 : Self.alike(Array(sound.utf8), entry.code)
        guard alike >= 0.74 else { return nil }
        let isNear = near(name, range, in: pieces)
        if entry.plain == heard {
            // The right letters: only how it is written can be wrong. An everyday
            // word ("opus", "upgrade") needs a reason to be a name.
            let everyday = entry.words.count == 1 && entry.name.text.dropFirst().allSatisfy(\.isLowercase)
            return !everyday || (isNear && !name.near.isEmpty) || name.fromNotes && inChinese ? 2 : nil
        }
        if heardAs { return isNear ? 1.5 : nil }
        // A sure word, or one that is a word of its own, is what was said.
        if let sure, sure > 0.93 { return nil }
        let isWord = words.allSatisfy { Self.isEnglishWord($0) }
        if isWord, !(entry.words.count > 1 && words.first.map(Self.letters) == Self.letters(entry.words[0])) { return nil }
        let need = name.fromNotes ? 0.74 : inChinese ? (isNear && !name.near.isEmpty ? 0.74 : 0.84) : 0.84
        // A word more or less than the name has: only when the letters all but match.
        guard isNear, alike >= (words.count == entry.words.count ? need : 0.88) else { return nil }
        return alike
    }

    private func near(_ name: Name, _ range: Range<Int>, in pieces: [Piece]) -> Bool {
        guard !name.near.isEmpty, !name.fromNotes else { return true }
        let from = max(0, range.lowerBound - 45), to = min(pieces.count, range.upperBound + 45)
        let before = Self.joined(pieces[from..<range.lowerBound]), after = Self.joined(pieces[range.upperBound..<to])
        // The press is named right before what it reports.
        if name.near == Self.press { return Self.press.contains { after.prefix(8).contains($0) } }
        return name.near.contains { $0 != name.text && (before.contains($0) || after.contains($0) || noteText.contains($0)) }
    }

    // MARK: Text

    private static func joined(_ pieces: ArraySlice<Piece>) -> String {
        var s = ""
        for p in pieces { if let l = s.last, l.isASCII, p.text.first?.isASCII == true { s += " " }; s += p.text }
        return s
    }

    static func isHan(_ s: String) -> Bool {
        s.count == 1 && s.unicodeScalars.allSatisfy { (0x3400...0x9FFF).contains($0.value) }
    }

    private static func isLatin(_ s: String) -> Bool { !s.isEmpty && s.unicodeScalars.allSatisfy { $0.value < 0x250 } }

    /// "6 Colors", "vision OS" → "sixcolors"… the letters alone.
    static func letters(_ s: String) -> String {
        s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).filter { $0.isLetter || $0.isNumber }
    }

    /// Names in show notes: capitalized words in a row, and words written in no
    /// ordinary way (visionOS, OpenAI).
    static func names(in text: String) -> [String] {
        var out: [String] = []
        var run: [String] = []
        func flush() {
            if (2...4).contains(run.count) { out.append(run.joined(separator: " ")) }
            for word in run where word.count >= 4 && word.dropFirst().contains(where: \.isUppercase) && word.contains(where: \.isLowercase) { out.append(word) }
            // In Chinese notes a Latin word is a name by itself.
            if run.count == 1, let word = run.first, word.count >= 4, ClioSpeechTextRules.containsCJK(text) { out.append(word) }
            run = []
        }
        var word = ""
        func endWord() {
            defer { word = "" }
            guard !word.isEmpty else { return }
            let mixed = word.dropFirst().contains(where: \.isUppercase) && word.contains(where: \.isLowercase)
            if word.first?.isUppercase == true || mixed, word.count <= 24 { run.append(word) } else { flush() }
        }
        for c in text {
            if c.isASCII && (c.isLetter || c.isNumber) || c == "'" || c == "’" { word.append(c) } else {
                endWord()
                if c != " " { flush() }
            }
        }
        endWord()
        flush()
        var seen = Set<String>()
        return out.filter { seen.insert($0).inserted }.prefix(200).map { $0 }
    }

    private static func simplified(_ s: String) -> String { s.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? s }
    private static func hasBothScripts(_ s: String) -> Bool { known.contains { $0.text != s && simplified($0.text) == simplified(s) } }

    nonisolated(unsafe) private static let soundCache = NSCache<NSString, NSString>()

    /// Pinyin without tones, and without the differences many speakers and the
    /// recognizer do not make (xin/xing, zhu/zu).
    static func sound(ofHan c: Character) -> String {
        let key = String(c) as NSString
        if let known = soundCache.object(forKey: key) { return known as String }
        var s = String(c).applyingTransform(.mandarinToLatin, reverse: false)?
            .applyingTransform(.stripDiacritics, reverse: false)?.lowercased() ?? String(c)
        if s.hasSuffix("ng") { s.removeLast() }
        for (from, to) in [("zh", "z"), ("ch", "c"), ("sh", "s")] where s.hasPrefix(from) { s = to + s.dropFirst(2) }
        soundCache.setObject(s as NSString, forKey: key)
        return s
    }

    /// The letters as they sound, roughly.
    static func sound(ofLatin letters: String) -> String {
        var s = letters
        for (from, to) in [("6", "six"), ("ph", "f"), ("ck", "k"), ("th", "t"), ("ce", "se"), ("ci", "si"), ("cs", "ks"), ("x", "ks"),
                           ("q", "k"), ("c", "k"), ("z", "s"), ("y", "i"), ("w", "v")] {
            s = s.replacingOccurrences(of: from, with: to)
        }
        var out = ""
        for c in s where out.last != c { out.append(c) }
        return out
    }

    /// 1 for the same, 0 for nothing in common. A wrong vowel is half a mistake.
    static func alike(_ x: [UInt8], _ y: [UInt8]) -> Double {
        guard !x.isEmpty, !y.isEmpty else { return 0 }
        func vowel(_ c: UInt8) -> Bool { c == 97 || c == 101 || c == 105 || c == 111 || c == 117 }
        var row = (0...y.count).map(Double.init)
        for i in 1...x.count {
            var last = row[0]
            row[0] = Double(i)
            for j in 1...y.count {
                let swap = x[i - 1] == y[j - 1] ? 0 : vowel(x[i - 1]) && vowel(y[j - 1]) ? 0.5 : 1
                let new = min(row[j] + 1, row[j - 1] + 1, last + swap)
                last = row[j]
                row[j] = new
            }
        }
        return 1 - row[y.count] / Double(max(x.count, y.count))
    }

    nonisolated(unsafe) private static let english = NLEmbedding.wordEmbedding(for: .english)
    private static func isEnglishWord(_ s: String) -> Bool { english?.contains(s.lowercased()) ?? false }
}
