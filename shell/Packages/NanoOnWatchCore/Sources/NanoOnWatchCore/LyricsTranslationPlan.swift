import Foundation

/// How a song is handed to a language model: stanza by stanza, each time with
/// the whole song in view, so "Right" in a rock song is not the legal term.
/// A line that comes back later is translated once and reads the same each time.
public struct LyricsTranslationPlan: Sendable {
    public let lines: [String]
    /// Indices of the lines to translate, a stanza at a time.
    public let stanzas: [[Int]]
    /// A repeated line → the line it repeats.
    private let same: [Int: Int]
    private let song: String

    public init(lines: [String], title: String, artist: String, stanza: Int = 8, room: Int = 3_600) {
        self.lines = lines
        var first: [String: Int] = [:], same: [Int: Int] = [:], stanzas: [[Int]] = [], current: [Int] = []
        for (i, line) in lines.enumerated() {
            let key = line.lowercased().filter { $0.isLetter || $0.isNumber }
            if key.isEmpty || current.count == stanza {
                if !current.isEmpty { stanzas.append(current); current = [] }
            }
            guard !key.isEmpty else { continue }
            if let earlier = first[key] { same[i] = earlier } else { first[key] = i; current.append(i) }
        }
        if !current.isEmpty { stanzas.append(current) }
        // A last line or two on its own has little to go by.
        if stanzas.count > 1, stanzas.last!.count <= 2, stanzas[stanzas.count - 2].count + stanzas.last!.count <= stanza + 2 {
            stanzas[stanzas.count - 2] += stanzas.removeLast()
        }
        self.stanzas = stanzas
        self.same = same
        var text = "", left = room
        for i in stanzas.joined() {
            // One character of Chinese, Japanese or Korean weighs about as much as three Latin letters.
            left -= lines[i].unicodeScalars.reduce(1) { $0 + (LyricsRomanization.isEastAsian($1) ? 3 : 1) }
            guard left > 0 else { break }
            text += lines[i] + "\n"
        }
        let name = [title, artist].filter { !$0.isEmpty }
        song = (name.isEmpty ? "" : "Song: \(name.joined(separator: " — "))\n\n") + "The whole song:\n" + text
    }

    public static func instructions(language: String) -> String {
        """
        You translate song lyrics into \(language). A listener reads your lines under the original while the song plays.
        Before you translate, understand the whole song: who speaks to whom, its mood, its slang, its images and wordplay.
        - Say what the line means in this song. Never take a dictionary, legal or technical sense that does not fit it.
        - Write as a native lyricist would: natural, idiomatic, singable, about as short as the original.
        - A phrase that runs over several lines has to read on across your lines too.
        - Short cries and fillers become what a singer would cry in \(language).
        - Nonsense and invented words stay playful; do not explain them. Names of people, places and brands stay names.
        - Do not add, leave out, explain or soften anything. No notes, no brackets, no romanization.
        - Give one translation for each numbered line, with the same number.
        """
    }

    /// `done`: what was translated already, for the same words and tone.
    public func prompt(for stanza: [Int], language: String, done: [Int: String]) -> String {
        var text = song
        let before = done.keys.filter { $0 < stanza[0] }.sorted().suffix(4)
        if !before.isEmpty {
            text += "\nAlready translated, just before:\n" + before.map { "\(lines[$0]) → \(done[$0]!)" }.joined(separator: "\n") + "\n"
        }
        text += "\nTranslate only these lines into \(language):\n"
        text += stanza.enumerated().map { "\($0 + 1). \(lines[$1])" }.joined(separator: "\n")
        return text
    }

    /// The model's numbered lines back in place; those that cannot be right are left out.
    public func accept(_ reply: [(number: Int, text: String)], for stanza: [Int], into target: Locale.Language) -> [Int: String] {
        var out: [Int: String] = [:]
        for (number, raw) in reply where stanza.indices.contains(number - 1) {
            let i = stanza[number - 1]
            let text = raw.replacingOccurrences(of: #"^\s*\d+[.)、]\s*"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, !text.contains("\n"), out[i] == nil, text.count <= lines[i].count * 3 + 24 else { continue }
            // Chinese without a Chinese character: only names and cries.
            if target.languageCode == .chinese, lines[i].count > 12, !text.unicodeScalars.contains(where: LyricsRomanization.isEastAsian) { continue }
            out[i] = text
        }
        return out
    }

    /// Repeated lines get the words of the line they repeat.
    public func spread(_ done: [Int: String]) -> [Int: String] {
        var out = done
        for (i, earlier) in same { if let text = done[earlier] { out[i] = text } }
        return out
    }
}

/// Lines that are one short word. A translator that sees no song takes them for
/// something else ("Right" → 法定权利), so these are looked up instead.
public enum LyricsCries {
    private static let table: [String: (String, String)] = [
        "right": ("对", "對"), "all right": ("好吧", "好吧"), "alright": ("好吧", "好吧"), "yeah": ("耶", "耶"), "yes": ("是的", "是的"),
        "oh": ("噢", "噢"), "oh yeah": ("噢耶", "噢耶"), "ooh": ("呜", "嗚"), "ah": ("啊", "啊"), "hey": ("嘿", "嘿"), "hey hey": ("嘿嘿", "嘿嘿"),
        "come on": ("来吧", "來吧"), "come": ("来吧", "來吧"), "baby": ("宝贝", "寶貝"), "oh baby": ("噢，宝贝", "噢，寶貝"), "please": ("拜托", "拜託"),
        "well": ("嗯", "嗯"), "now": ("就现在", "就現在"), "no": ("不", "不"), "no no": ("不，不", "不，不"), "oh no": ("噢，不", "噢，不"),
        "ok": ("好", "好"), "okay": ("好", "好"), "so": ("那么", "那麼"), "shoot me": ("朝我开枪", "朝我開槍"), "over me": ("在我身上", "在我身上"),
        "come together": ("聚到一起来", "聚到一起來"), "come together right now": ("现在就聚到一起来", "現在就聚到一起來"),
    ]

    public static func translate(_ line: String, from source: Locale.Language?, to target: Locale.Language) -> String? {
        guard source?.languageCode == .english, target.languageCode == .chinese else { return nil }
        let words = line.lowercased().split { !$0.isLetter && $0 != "'" }.joined(separator: " ")
        guard let entry = table[words] else { return nil }
        return Locale.Language(identifier: target.maximalIdentifier).script == .hanTraditional ? entry.1 : entry.0
    }
}
