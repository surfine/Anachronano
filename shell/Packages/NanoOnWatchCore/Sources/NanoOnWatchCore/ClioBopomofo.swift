import Foundation

/// Bopomofo written into Chinese lyrics.
///
/// Taiwanese songs spell Hokkien words and slang in bopomofo ("不是我ㄍㄧㄥ").
/// That is the lyric, so it is shown as written, but a translator drops it and
/// turns the line around ("It's not me."), and a reader who never learned
/// bopomofo cannot look it up. Known words get their meaning here; anything
/// else is left as it is rather than guessed.
public enum ClioBopomofo {
    private struct Word { let traditional: String; let simplified: String }

    /// Tone marks are optional in lyrics, so they are not part of the key.
    private static let words: [String: Word] = [
        "ㄍㄧㄥ": Word(traditional: "硬撐", simplified: "硬撑"),
        "ㄙㄨㄥ": Word(traditional: "俗氣", simplified: "俗气"),
        "ㄘㄨㄚ": Word(traditional: "發抖", simplified: "发抖"),
        "ㄎㄧㄤ": Word(traditional: "恍惚", simplified: "恍惚"),
        "ㄏㄧㄠ": Word(traditional: "輕浮", simplified: "轻浮"),
        "ㄋㄞ": Word(traditional: "撒嬌", simplified: "撒娇"),
        "ㄙㄞㄋㄞ": Word(traditional: "撒嬌", simplified: "撒娇"),
        "ㄉㄨㄞ": Word(traditional: "彈嫩", simplified: "弹嫩"),
        "ㄅㄧㄤ": Word(traditional: "很炫", simplified: "很炫"),
    ]
    /// A letter on its own is typing shorthand for a particle.
    private static let letters: [Character: Word] = [
        "ㄉ": Word(traditional: "的", simplified: "的"), "ㄌ": Word(traditional: "了", simplified: "了"),
        "ㄇ": Word(traditional: "嗎", simplified: "吗"), "ㄋ": Word(traditional: "呢", simplified: "呢"),
        "ㄅ": Word(traditional: "吧", simplified: "吧"), "ㄚ": Word(traditional: "啊", simplified: "啊"),
        "ㄏ": Word(traditional: "哈", simplified: "哈"), "ㄟ": Word(traditional: "欸", simplified: "欸"),
        "ㄛ": Word(traditional: "喔", simplified: "喔"),
    ]

    public static func contains(_ text: String) -> Bool { text.contains(where: isLetter) }

    /// The line for a translator: known bopomofo replaced by plain Chinese.
    public static func plain(_ line: String, simplified: Bool) -> String {
        guard contains(line) else { return line }
        return pieces(line).map { piece in
            guard piece.bopomofo, let word = meaning(piece.text) else { return piece.text }
            return simplified ? word.simplified : word.traditional
        }.joined()
    }

    /// "ㄍㄧㄥ：硬撐" for each spelled word in the line, nil when there is none.
    /// Single letters are only particles and need no note.
    public static func note(_ line: String, simplified: Bool) -> String? {
        guard contains(line) else { return nil }
        var seen: [String] = []
        for piece in pieces(line) where piece.bopomofo {
            guard let word = words[key(piece.text)] else { continue }
            let note = "\(piece.text)：\(simplified ? word.simplified : word.traditional)"
            if !seen.contains(note) { seen.append(note) }
        }
        return seen.isEmpty ? nil : seen.joined(separator: "　")
    }

    private static func meaning(_ text: String) -> Word? {
        let key = key(text)
        if let word = words[key] { return word }
        guard let first = key.first, key.allSatisfy({ $0 == first }), let letter = letters[first] else { return nil }
        return Word(traditional: String(repeating: letter.traditional, count: key.count),
                    simplified: String(repeating: letter.simplified, count: key.count))
    }

    /// Letters only, with the stand-ins people type for ㄧ put right.
    private static func key(_ text: String) -> String {
        String(text.compactMap { isLetter($0) ? $0 : (standIns.contains($0) ? "ㄧ" : nil) })
    }

    private static let standIns: Set<Character> = ["一", "ー", "丨", "｜"]
    private static let tones: Set<Character> = ["ˊ", "ˇ", "ˋ", "˙", "ˉ"]

    private static func isLetter(_ c: Character) -> Bool {
        c.unicodeScalars.count == 1 && (0x3105...0x312F).contains(c.unicodeScalars.first!.value)
    }

    private static func pieces(_ line: String) -> [(text: String, bopomofo: Bool)] {
        let chars = Array(line)
        var out: [(text: String, bopomofo: Bool)] = []
        for i in chars.indices {
            let c = chars[i]
            let inside = out.last?.bopomofo == true
            // "ㄍ一ㄥ": the Chinese one typed for ㄧ, only between two letters.
            let standIn = inside && standIns.contains(c) && i + 1 < chars.count && isLetter(chars[i + 1]) && isLetter(chars[i - 1])
            let part = isLetter(c) || (inside && tones.contains(c)) || standIn
            if part == inside, !out.isEmpty { out[out.count - 1].text.append(c) }
            else { out.append((String(c), part)) }
        }
        return out
    }
}
