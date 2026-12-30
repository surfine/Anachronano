import Foundation
import NaturalLanguage

// MARK: - CJK script helpers

public enum ClioSpeechTextRules {
    /// Characters that begin a numeral + classifier pair ("一种", "每个").
    public static let numerals: Set<Character> = ["一", "二", "两", "三", "几", "每"]
    /// Classifiers that may not be separated from the numeral in front of them.
    public static let classifiers: Set<Character> = ["种", "个", "项", "篇", "份", "名", "位", "次", "年", "月", "天", "克"]
    /// Strong function words / adverbs / prepositions / conjunctions that
    /// must never end a sentence chunk.
    public static let danglingEndings: Set<Character> = [
        "都", "也", "就", "还", "被", "把", "从", "向", "对", "给",
        "和", "与", "并", "而", "的", "地", "得", "在", "有", "是", "将", "让",
    ]
    /// Particles that may not begin the next chunk.
    public static let danglingStarts: Set<Character> = ["的", "地", "得", "了", "着", "过", "们"]

    public static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            let v = scalar.value
            return (0x2E80...0x312F).contains(v) || (0x3400...0x9FFF).contains(v)
                || (0xF900...0xFAFF).contains(v) || (0xFF00...0xFFEF).contains(v)
        }
    }
}

// MARK: - Transcript sentence splitting and term normalization

public enum ClioTranscriptFormatter {
    /// Normalizes a Latin word/brand followed by a small Chinese numeral
    /// ("Omega三" -> "Omega3"). Left alone when the numeral belongs to a
    /// Chinese phrase (followed by a numeral, classifier or idiom character).
    public static func normalizeTerms(_ text: String) -> String {
        let chars = Array(text)
        guard !chars.isEmpty else { return text }
        let digits: [Character: String] = [
            "一": "1", "二": "2", "三": "3", "四": "4", "五": "5",
            "六": "6", "七": "7", "八": "8", "九": "9", "十": "10",
        ]
        // Characters that show the numeral is part of a Chinese phrase rather
        // than a count after a Latin name.
        let blockedFollowers: Set<Character> = [
            "一", "二", "两", "三", "四", "五", "六", "七", "八", "九", "十", "百", "千", "万", "零",
            "种", "个", "项", "篇", "份", "名", "位", "次", "年", "月", "天", "克", "类", "只", "条",
            "张", "件", "台", "套", "批", "组", "倍", "成", "折", "层", "步", "周", "届", "岁", "秒",
            "分", "点", "章", "节", "段", "本", "册", "页", "行", "字", "句", "首", "支", "根", "颗",
            "粒", "片", "块", "杯", "瓶", "碗", "盒", "包", "双", "对", "群", "堆", "排", "座", "栋",
            "间", "家", "所", "辆", "架", "艘", "匹", "头", "口", "尾", "棵", "株", "朵", "束", "把",
            "面", "扇", "盏", "枚", "轮", "场", "回", "遍", "趟", "顿",
            "心", "番", "思", "令", "申", "峡", "国", "角", "尺", "教", "流", "言", "更", "翻",
        ]
        func isLatinLetter(_ c: Character) -> Bool {
            guard let scalar = c.unicodeScalars.first, c.unicodeScalars.count == 1 else { return false }
            let v = scalar.value
            return (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v)
        }
        var out = String()
        out.reserveCapacity(chars.count)
        var i = 0
        while i < chars.count {
            if isLatinLetter(chars[i]) {
                // Copy the whole Latin run.
                var j = i
                while j < chars.count, isLatinLetter(chars[j]) {
                    out.append(chars[j])
                    j += 1
                }
                // A single Chinese numeral right after it?
                if j < chars.count, let digit = digits[chars[j]] {
                    let nextIsPhrase = (j + 1 < chars.count) && blockedFollowers.contains(chars[j + 1])
                    let prevIsLetter = (j - 1 >= 0) && isLatinLetter(chars[j - 1])
                    // Avoid converting inside a longer Chinese numeral like "十九".
                    if !nextIsPhrase, prevIsLetter {
                        out.append(digit)
                        j += 1
                    }
                }
                i = j
            } else {
                out.append(chars[i])
                i += 1
            }
        }
        return out
    }

    /// Splits paragraph-sized speech cues into sentence/clause chunks with
    /// proportional timestamps, protecting Chinese word pairs at every cut.
    public static func splitIntoSentences(_ input: [PodcastCue]) -> [PodcastCue] {
        var result: [PodcastCue] = []
        result.reserveCapacity(input.count * 2)
        let leadingJunk = CharacterSet(charactersIn: "。，、；：！？.,;:!? \t\n")

        for cue in input {
            let trimmed = cue.text.trimmingCharacters(in: leadingJunk)
            guard !trimmed.isEmpty else { continue }
            let cleaned = normalizeTerms(trimmed)
            let isCJK = ClioSpeechTextRules.containsCJK(cleaned)
            let softMax = isCJK ? 26 : 72
            if cleaned.count <= softMax {
                result.append(PodcastCue(start: cue.start, end: cue.end, text: cleaned))
                continue
            }
            result += ClioTranscriptAssembler.lines(from: PodcastCue(start: cue.start, end: cue.end, text: cleaned))
        }
        return result
    }
}

// MARK: - Language detection

/// Script-first language detection for lyrics and transcripts. Han / kana /
/// hangul ratios settle CJK before any statistical model runs, so a Chinese
/// song with a few Latin words ("A.I.N.Y.", "OH") is never mistaken for
/// Indonesian or Malay.
public enum ClioLanguageDetector {
    /// Common Traditional/Simplified character pairs for script attribution.
    private static let scriptPairs: [(Character, Character)] = [
        ("們", "们"), ("個", "个"), ("這", "这"), ("說", "说"), ("時", "时"), ("來", "来"),
        ("對", "对"), ("會", "会"), ("開", "开"), ("關", "关"), ("愛", "爱"), ("與", "与"),
        ("學", "学"), ("國", "国"), ("書", "书"), ("車", "车"), ("門", "门"), ("長", "长"),
        ("風", "风"), ("雲", "云"), ("龍", "龙"), ("讓", "让"), ("還", "还"), ("進", "进"),
        ("過", "过"), ("麼", "么"), ("樣", "样"), ("種", "种"), ("發", "发"), ("見", "见"),
        ("間", "间"), ("問", "问"), ("題", "题"), ("實", "实"), ("現", "现"), ("點", "点"),
        ("兒", "儿"), ("為", "为"), ("誰", "谁"), ("嗎", "吗"), ("後", "后"), ("從", "从"),
        ("無", "无"), ("數", "数"), ("東", "东"), ("買", "买"), ("賣", "卖"), ("錢", "钱"),
        ("聽", "听"), ("寫", "写"), ("讀", "读"), ("語", "语"), ("話", "话"), ("認", "认"),
        ("識", "识"), ("記", "记"), ("憶", "忆"), ("夢", "梦"), ("願", "愿"), ("淚", "泪"),
        ("溫", "温"), ("習", "习"), ("覺", "觉"), ("歡", "欢"), ("樂", "乐"), ("傷", "伤"),
        ("離", "离"), ("別", "别"), ("陽", "阳"), ("經", "经"), ("歷", "历"), ("擁", "拥"),
        ("給", "给"), ("帶", "带"), ("鄧", "邓"), ("於", "于"), ("體", "体"), ("臉", "脸"),
        ("頭", "头"), ("聲", "声"), ("氣", "气"), ("親", "亲"), ("遠", "远"), ("請", "请"),
        ("謝", "谢"), ("戀", "恋"), ("變", "变"), ("壞", "坏"), ("獨", "独"), ("單", "单"),
        ("雙", "双"), ("歲", "岁"), ("燈", "灯"), ("燒", "烧"), ("飛", "飞"), ("翔", "翔"),
    ]
    private static let traditionalSet: Set<Character> = Set(scriptPairs.map { $0.0 })
    private static let simplifiedSet: Set<Character> = Set(scriptPairs.map { $0.1 })

    private static let englishWords: Set<String> = [
        "i", "you", "he", "she", "it", "we", "they", "me", "him", "her", "us", "them",
        "my", "your", "his", "our", "their", "this", "that", "these", "those",
        "the", "a", "an", "and", "or", "but", "not", "no", "yes", "is", "are", "was",
        "were", "be", "been", "am", "do", "does", "did", "have", "has", "had", "will",
        "would", "can", "could", "should", "to", "of", "in", "on", "at", "for", "with",
        "from", "by", "as", "so", "if", "when", "what", "who", "how", "why", "where",
        "all", "just", "now", "right", "come", "together", "love", "want", "need",
        "know", "think", "feel", "let", "go", "get", "make", "take", "see", "say",
        "tell", "give", "never", "always", "again", "baby", "oh", "yeah", "hey",
        "over", "under", "into", "out", "up", "down", "here", "there", "too", "very",
        "don't", "can't", "won't", "it's", "i'm", "i'll", "you're", "we're", "that's",
    ]

    public static func detect(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        var kana = 0, hangul = 0, han = 0, latin = 0
        var traditional = 0, simplified = 0
        for scalar in trimmed.unicodeScalars {
            let v = scalar.value
            if isKana(v) {
                kana += 1
            } else if isHangul(v) {
                hangul += 1
            } else if isHan(v) {
                han += 1
                let ch = Character(scalar)
                if traditionalSet.contains(ch) { traditional += 1 }
                if simplifiedSet.contains(ch) { simplified += 1 }
            } else if isLatinLetter(v) {
                latin += 1
            }
        }
        let total = kana + hangul + han + latin
        guard total > 0 else { return nil }
        let kanaRatio = Double(kana) / Double(total)
        let hangulRatio = Double(hangul) / Double(total)
        let hanRatio = Double(han) / Double(total)

        if kanaRatio >= 0.05 { return "ja" }
        if hangulRatio >= 0.10 { return "ko" }
        if hanRatio >= 0.20 {
            if traditional > simplified { return "zh-Hant" }
            if simplified > traditional { return "zh-Hans" }
            let recognizer = NLLanguageRecognizer()
            recognizer.processString(trimmed)
            if recognizer.dominantLanguage == .traditionalChinese { return "zh-Hant" }
            if recognizer.dominantLanguage == .simplifiedChinese { return "zh-Hans" }
            // Default to the user-facing Traditional form when nothing differs.
            return "zh-Hant"
        }

        // Non-CJK text: statistical detection with confidence filtering.
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(trimmed)
        let hypotheses = recognizer.languageHypotheses(withMaximum: 5)
        let sorted = hypotheses.sorted { $0.value > $1.value }
        if let top = sorted.first, top.value >= 0.65 {
            return canonical(top.key.rawValue)
        }
        if hasStrongEnglishFeatures(trimmed) { return "en" }
        return nil
    }

    private static func canonical(_ raw: String) -> String {
        switch raw {
        case "zh-Hant", "zh-Hans", "ja", "ko", "en": return raw
        case "zh": return "zh-Hant"
        case "zh-TW", "zh-HK", "zh-MO": return "zh-Hant"
        case "zh-CN", "zh-SG": return "zh-Hans"
        default: return raw
        }
    }

    private static func hasStrongEnglishFeatures(_ text: String) -> Bool {
        var latinLetters = 0
        var otherLetters = 0
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if isLatinLetter(v) { latinLetters += 1 }
            else if isKana(v) || isHangul(v) || isHan(v) { otherLetters += 1 }
        }
        guard latinLetters > 0, latinLetters >= otherLetters * 4 else { return false }
        let lower = text.lowercased()
        let tokens = lower.split { !($0.isLetter || $0 == "'") }.map(String.init)
        guard !tokens.isEmpty else { return false }
        let hits = tokens.filter { englishWords.contains($0) }.count
        if tokens.count == 1 { return hits == 1 }
        return Double(hits) / Double(tokens.count) >= 0.4 || hits >= 2
    }

    private static func isKana(_ v: UInt32) -> Bool {
        (0x3040...0x309F).contains(v) || (0x30A0...0x30FF).contains(v)
            || (0x31F0...0x31FF).contains(v) || (0xFF66...0xFF9D).contains(v)
    }

    private static func isHangul(_ v: UInt32) -> Bool {
        (0xAC00...0xD7AF).contains(v) || (0x1100...0x11FF).contains(v)
            || (0x3130...0x318F).contains(v) || (0xA960...0xA97F).contains(v)
            || (0xD7B0...0xD7FF).contains(v)
    }

    private static func isHan(_ v: UInt32) -> Bool {
        (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v)
            || (0xF900...0xFAFF).contains(v) || (0x20000...0x2A6DF).contains(v)
            || (0x2A700...0x2EBEF).contains(v) || (0x30000...0x3134F).contains(v)
    }

    private static func isLatinLetter(_ v: UInt32) -> Bool {
        (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v)
            || (0xC0...0x24F).contains(v) || (0x1E00...0x1EFF).contains(v)
    }
}

// MARK: - Context-aware translation chunking

/// Groups lyric / transcript lines into context-rich batches for
/// TranslationSession, and maps the translated text back to the original
/// line indices (falling back to per-line requests when the model merges or
/// splits lines).
public enum ClioTranslationChunker {
    public static let maxLinesPerBatch = 8

    public struct Batch: Equatable, Sendable {
        public let indices: [Int]
        public let sourceText: String

        public init(indices: [Int], sourceText: String) {
            self.indices = indices
            self.sourceText = sourceText
        }
    }

    public struct LineRequest: Equatable, Sendable {
        public let index: Int
        public let sourceText: String
        /// 1 when the previous line was prepended as context for a very short line.
        public let contextLines: Int

        public init(index: Int, sourceText: String, contextLines: Int) {
            self.index = index
            self.sourceText = sourceText
            self.contextLines = contextLines
        }
    }

    /// Splits non-empty lines into stanza batches (blank line boundaries) of
    /// at most `maxLinesPerBatch` lines each.
    public static func batches(for lines: [String]) -> [Batch] {
        var result: [Batch] = []
        var indices: [Int] = []
        var texts: [String] = []
        func flush() {
            guard !indices.isEmpty else { return }
            result.append(Batch(indices: indices, sourceText: texts.joined(separator: "\n")))
            indices = []
            texts = []
        }
        for (index, raw) in lines.enumerated() {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty {
                flush()
                continue
            }
            indices.append(index)
            texts.append(text)
            if indices.count >= maxLinesPerBatch { flush() }
        }
        flush()
        return result
    }

    /// Maps one batch translation back to its original line indices. Returns
    /// nil when the number of translated lines no longer matches the batch,
    /// which tells the caller to fall back to per-line requests.
    public static func split(_ translated: String, for batch: Batch) -> [Int: String]? {
        var parts = normalizedLines(translated)
        while parts.first == "" { parts.removeFirst() }
        while parts.last == "" { parts.removeLast() }
        guard parts.count == batch.indices.count else { return nil }
        var out: [Int: String] = [:]
        for (index, text) in zip(batch.indices, parts) {
            guard !text.isEmpty else { return nil }
            out[index] = text
        }
        return out
    }

    /// Per-line fallback requests for a batch. Lines of two words or fewer
    /// (or a very short CJK line) carry the previous line as a context hint.
    public static func fallbackRequests(for batch: Batch, allLines: [String]) -> [LineRequest] {
        batch.indices.enumerated().map { offset, index in
            let text = allLines[index].trimmingCharacters(in: .whitespacesAndNewlines)
            var previous: String?
            if offset > 0 {
                let p = allLines[batch.indices[offset - 1]].trimmingCharacters(in: .whitespacesAndNewlines)
                if !p.isEmpty { previous = p }
            } else {
                var p = index - 1
                while p >= 0 {
                    let candidate = allLines[p].trimmingCharacters(in: .whitespacesAndNewlines)
                    if !candidate.isEmpty { previous = candidate; break }
                    p -= 1
                }
            }
            if isShortLine(text), let previous {
                return LineRequest(index: index, sourceText: previous + "\n" + text, contextLines: 1)
            }
            return LineRequest(index: index, sourceText: text, contextLines: 0)
        }
    }

    /// Extracts the translated target line from a fallback response.
    public static func extractLine(_ translated: String, contextLines: Int) -> String? {
        let parts = normalizedLines(translated).filter { !$0.isEmpty }
        if parts.isEmpty { return nil }
        if contextLines > 0 { return parts.last }
        return parts.joined(separator: " ")
    }

    private static func normalizedLines(_ text: String) -> [String] {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    private static func isShortLine(_ text: String) -> Bool {
        if ClioSpeechTextRules.containsCJK(text) { return text.count <= 4 }
        return text.split(whereSeparator: { $0.isWhitespace }).count <= 2
    }
}
