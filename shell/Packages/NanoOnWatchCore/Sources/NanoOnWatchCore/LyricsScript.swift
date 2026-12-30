import Foundation

/// Lyrics of a Chinese, Japanese or Korean song written out in Latin letters
/// (pinyin, romaji, romaja). Databases hold many of these beside the real ones.
public enum LyricsRomanization: Sendable, Equatable {
    case chinese, japanese, korean

    public static func detect(_ lyrics: TimedLyrics) -> LyricsRomanization? { detect(lyrics.text) }

    public static func detect(_ text: String) -> LyricsRomanization? {
        let letters = text.unicodeScalars.filter { $0.properties.isAlphabetic }
        guard letters.count >= 40, letters.count(where: isEastAsian) * 10 < letters.count else { return nil }
        let raw = text.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil).lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        // Jyutping and numbered pinyin: "ngo5 oi3 nei5".
        let numbered = raw.count { $0.count > 1 && ("1"..."6").contains($0.last!) && $0.dropLast().allSatisfy(\.isLetter) }
        if numbered * 2 > raw.count { return .chinese }
        let words = raw.map { $0.filter(\.isLetter) }.filter { !$0.isEmpty }
        guard words.count >= 12 else { return nil }
        func share(_ test: (String) -> Bool) -> Double { Double(words.count(where: test)) / Double(words.count) }
        let distinct = Set(words)
        if share(isPinyin) >= 0.8 { return .chinese }
        if distinct.intersection(romaji).count >= 5, share(isRomaji) >= 0.7 { return .japanese }
        if distinct.intersection(romaja).count >= 3, share({ $0.contains("eo") || $0.contains("eu") }) >= 0.12 { return .korean }
        return nil
    }

    public static func isEastAsian(_ s: Unicode.Scalar) -> Bool {
        switch s.value {
        case 0x4E00...0x9FFF, 0x3400...0x4DBF, 0x3040...0x30FF, 0xAC00...0xD7AF: true
        default: false
        }
    }

    // Syllables of Mandarin; a word may join a few ("xiangnian").
    private static let syllables: Set<String> = {
        let table: [(String, String)] = [
            ("", "a o e ai ei ao ou an en ang er"),
            ("b", "a o ai ei ao an en ang eng i ie iao ian in ing u"), ("p", "a o ai ei ao ou an en ang eng i ie iao ian in ing u"),
            ("m", "a o e ai ei ao ou an en ang eng i ie iao iu ian in ing u"), ("f", "a o ei ou an en ang eng u"),
            ("d", "a e ai ei ao ou an ang eng ong i ie iao iu ian ing u uo ui uan un"), ("t", "a e ai ao ou an ang eng ong i ie iao ian ing u uo ui uan un"),
            ("n", "a e ai ei ao ou an en ang eng ong i ie iao iu ian in iang ing u uo uan v ve ue"),
            ("l", "a e ai ei ao ou an ang eng ong i ia ie iao iu ian in iang ing u uo uan un v ve ue"),
            ("g", "a e ai ei ao ou an en ang eng ong u ua uo uai ui uan un uang"), ("k", "a e ai ao ou an en ang eng ong u ua uo uai ui uan un uang"),
            ("h", "a e ai ei ao ou an en ang eng ong u ua uo uai ui uan un uang"),
            ("j", "i ia ie iao iu ian in iang ing iong u ue uan un"), ("q", "i ia ie iao iu ian in iang ing iong u ue uan un"),
            ("x", "i ia ie iao iu ian in iang ing iong u ue uan un"),
            ("zh", "a e i ai ao ou an en ang eng ong u ua uo uai ui uan un uang"), ("ch", "a e i ai ao ou an en ang eng ong u uo uai ui uan un uang"),
            ("sh", "a e i ai ei ao ou an en ang eng u ua uo uai ui uan un uang"), ("r", "e i ao ou an en ang eng ong u uo ui uan un"),
            ("z", "a e i ai ei ao ou an en ang eng ong u uo ui uan un"), ("c", "a e i ai ao ou an en ang eng ong u uo ui uan un"),
            ("s", "a e i ai ao ou an en ang eng ong u uo ui uan un"), ("y", "a e i ao ou an in ang ing ong u ue uan un"),
            ("w", "a o ai ei an en ang eng u"),
        ]
        return Set(table.flatMap { initial, finals in finals.split(separator: " ").map { initial + $0 } })
    }()

    private static func isPinyin(_ word: String) -> Bool {
        let c = Array(word)
        guard c.count <= 24 else { return false }
        var reach = [true] + Array(repeating: false, count: c.count)
        for i in c.indices where reach[i] {
            for n in 1...6 where i + n <= c.count && syllables.contains(String(c[i..<i + n])) { reach[i + n] = true }
        }
        return reach[c.count]
    }

    private static func isRomaji(_ word: String) -> Bool {
        word.wholeMatch(of: /(?:(?:kk|ss|tt|pp|cch|ssh|tch|tts)?(?:[kgnhbpmr]y|sh|ch|ts|[kgsztdnhbpmrjfwy])?[aiueo]|n)+/) != nil
    }

    // Words that Italian, Spanish or Hawaiian lyrics do not share.
    private static let romaji: Set<String> = [
        "wa", "ga", "wo", "kimi", "boku", "watashi", "anata", "kara", "koto", "nai", "desu", "kokoro", "yume", "sono", "kono",
        "itsu", "itsuka", "ashita", "shite", "kitto", "zutto", "dake", "mou", "ima", "naka", "sora", "kaze", "hitori", "futari", "aishiteru",
    ]
    private static let romaja: Set<String> = [
        "naega", "neoreul", "neol", "nal", "geu", "neo", "neoui", "nae", "sarang", "saranghae", "maeum", "uri", "jigeum", "modeun",
        "eopseo", "eobseo", "naneun", "neoneun", "geudae", "geuge", "gateun", "oneul", "dasi", "ireoke", "nareul", "niga",
    ]
}

/// "作词：…", "Arranger: …": who made the song, not what is sung.
enum LyricsCredits {
    private static let roles: Set<String> = [
        "词", "詞", "曲", "词曲", "詞曲", "作词", "作詞", "填词", "填詞", "作曲", "编曲", "編曲", "制作", "製作", "制作人", "製作人", "监制", "監製",
        "混音", "混音师", "混音師", "母带", "母帶", "录音", "錄音", "录音师", "錄音師", "和声", "和聲", "和音", "吉他", "贝斯", "貝斯", "鼓", "钢琴", "鋼琴",
        "弦乐", "弦樂", "键盘", "鍵盤", "演唱", "原唱", "歌手", "出品", "出品人", "发行", "發行", "企划", "企劃", "统筹", "統籌", "op", "sp", "歌", "唄",
        "lyricist", "lyrics", "lyric", "lyricsby", "words", "wordsby", "composer", "composedby", "music", "musicby", "writer", "writers", "writtenby",
        "songwriter", "songwriters", "arranger", "arrangement", "arrangedby", "producer", "producers", "producedby", "executiveproducer",
        "mixer", "mixing", "mixedby", "mixingengineer", "mastering", "masteredby", "masteringengineer", "recording", "recordingengineer", "vocal",
        "vocals", "backingvocals", "guitar", "bass", "drums", "piano", "keyboards", "strings", "publisher", "label", "artist", "singer",
    ]

    static func isCredit(_ line: String) -> Bool {
        guard let colon = line.firstIndex(where: { $0 == ":" || $0 == "：" }), line.distance(from: line.startIndex, to: colon) <= 28 else { return false }
        // "词/曲", "Lyrics & Music by", "作词 Lyricist": each part names a role.
        let head = line[..<colon].lowercased()
        let whole = head.filter { $0.isLetter }
        if roles.contains(whole) { return true }
        let parts = head.split { "/&、,，+ ".contains($0) }.map { $0.filter(\.isLetter) }.filter { !$0.isEmpty && $0 != "by" && $0 != "and" }
        return !parts.isEmpty && parts.allSatisfy(roles.contains)
    }

    /// Credits stand at the start and, now and then, at the end.
    static func removed(from lines: [TimedLyrics.Line]) -> [TimedLyrics.Line] {
        let sung = lines.indices.filter { !lines[$0].text.isEmpty }
        var drop = Set(sung.prefix(16).filter { isCredit(lines[$0].text) })
        // "Song - Singer" above them.
        if let first = sung.first, drop.contains(where: { $0 > first && $0 <= first + 2 }), lines[first].text.contains(" - ") { drop.insert(first) }
        for i in sung.suffix(6).reversed() {
            guard isCredit(lines[i].text) else { break }
            drop.insert(i)
        }
        // Nothing but credits: better than an empty page.
        guard !drop.isEmpty, drop.count < sung.count else { return lines }
        return lines.indices.filter { !drop.contains($0) }.map { lines[$0] }
    }
}
