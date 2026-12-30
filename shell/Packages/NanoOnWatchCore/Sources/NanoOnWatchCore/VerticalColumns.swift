import Foundation

/// Sets a line of Chinese or Japanese in vertical columns, for places that
/// must stay live text (widgets), where Core Text's own vertical layout can't
/// be used. Phrases break where the lyric has a space or a comma, as a poem is
/// set, and Latin words lie on their side.
public enum VerticalColumns {
    public enum Glyph: Equatable, Hashable, Sendable {
        case upright(String)
        /// Read sideways: a Latin word or number, or a dash.
        case turned(String)
        /// The pause between two phrases that share a column.
        case pause

        /// Rows it takes in a column.
        public var rows: Double {
            switch self {
            case .upright: 1
            case let .turned(s): s.count == 1 ? 1 : max(1, Double(s.count) * 0.52)
            case .pause: 0.5
            }
        }
    }

    public static func isCJK(_ c: Character) -> Bool {
        guard let v = c.unicodeScalars.first?.value else { return false }
        return (0x2E80...0x9FFF).contains(v) || (0xF900...0xFAFF).contains(v)
            || (0xFE30...0xFE4F).contains(v) || (0xFF00...0xFF9F).contains(v) || (0x20000...0x3FFFF).contains(v)
    }

    /// Whether a text reads better in columns: it has Chinese or Japanese, and
    /// at least as much of it as Latin.
    public static func prefersVertical(_ text: String) -> Bool {
        let cjk = text.reduce(0) { $0 + (isCJK($1) ? 1 : 0) }
        guard cjk > 0 else { return false }
        return cjk * 2 >= text.reduce(0) { $0 + ($1.isLetter && !isCJK($1) ? 1 : 0) }
    }

    private static let breaks: Set<Character> = ["，", "。", "、", "；", "：", "；", "…", "⋯", "|", "｜", ";"]
    private static let sideways: Set<Character> = ["ー", "—", "–", "-", "─", "～", "〜", "~", "・"]
    /// Brackets have their own upright forms for vertical setting.
    private static let brackets: [Character: String] = [
        "「": "﹁", "」": "﹂", "『": "﹃", "』": "﹄", "（": "︵", "）": "︶", "(": "︵", ")": "︶",
        "《": "︽", "》": "︾", "〈": "︿", "〉": "﹀", "【": "︻", "】": "︼",
    ]

    /// The line's phrases, each a run of glyphs.
    public static func phrases(_ text: String) -> [[Glyph]] {
        let chars = Array(text.trimmingCharacters(in: .whitespacesAndNewlines))
        var out: [[Glyph]] = []
        var phrase: [Glyph] = []
        var word = ""
        func endWord() {
            let w = word.trimmingCharacters(in: .whitespaces)
            if !w.isEmpty { phrase.append(.turned(w)) }
            word = ""
        }
        func endPhrase() {
            endWord()
            if !phrase.isEmpty { out.append(phrase) }
            phrase = []
        }
        for (i, c) in chars.enumerated() {
            if breaks.contains(c) {
                endPhrase()
            } else if c.isWhitespace {
                // Between two Latin words a space belongs to the run.
                let next = chars[(i + 1)...].first { !$0.isWhitespace }
                if !word.isEmpty, let next, !isCJK(next) { word += " " } else { endPhrase() }
            } else if let b = brackets[c] {
                endWord()
                phrase.append(.upright(b))
            } else if isCJK(c) || c == "？" || c == "！" {
                endWord()
                phrase.append(sideways.contains(c) ? .turned(String(c)) : .upright(String(c)))
            } else if sideways.contains(c), word.isEmpty {
                phrase.append(.turned(String(c)))
            } else {
                word.append(c)
            }
        }
        endPhrase()
        return out
    }

    /// The columns of a line, first column first, with at most `rows` rows
    /// each. A phrase starts a new column. One too long for a column goes on
    /// in the next: between two words, and shared out evenly, so that no
    /// character stands alone in the last.
    ///
    /// `most`: short phrases share a column, with a pause between them, when
    /// there would be more columns than this otherwise.
    public static func columns(_ text: String, rows: Int, most: Int? = nil) -> [[Glyph]] {
        let limit = Double(max(1, rows))
        var set = phrases(text).map { phrase in
            let glyphs = phrase.flatMap { split($0, limit: limit) }
            let count = filled(glyphs, limit: limit)
            return count < 2 ? [glyphs] : shared(glyphs, among: count, limit: limit)
        }
        guard let most else { return set.flatMap { $0 } }
        func height(_ glyphs: [Glyph]) -> Double { glyphs.reduce(0) { $0 + $1.rows } }
        while set.reduce(0, { $0 + $1.count }) > most {
            // The two neighbours that make the shortest column together.
            let pairs = set.indices.dropLast().filter { set[$0].count == 1 && set[$0 + 1].count == 1 }
                .map { (at: $0, height: height(set[$0][0]) + Glyph.pause.rows + height(set[$0 + 1][0])) }
            guard let pair = pairs.min(by: { $0.height < $1.height }), pair.height <= limit + 0.001 else { break }
            set[pair.at] = [set[pair.at][0] + [.pause] + set[pair.at + 1][0]]
            set.remove(at: pair.at + 1)
        }
        return set.flatMap { $0 }
    }

    /// Whether a word of the line is cut in two between two columns this tall,
    /// or a column starts with what belongs to the word before it. A taller
    /// column may avoid it. Where a phrase ends is the lyric's own break.
    public static func breaksWords(_ text: String, rows: Int) -> Bool {
        let limit = Double(max(1, rows))
        return phrases(text).contains { phrase in
            let glyphs = phrase.flatMap { split($0, limit: limit) }
            let count = filled(glyphs, limit: limit)
            guard count > 1 else { return false }
            let costs = startCosts(glyphs)
            var at = 0
            return shared(glyphs, among: count, limit: limit).dropLast().contains { column in
                at += column.count
                return costs[at] >= leaningCost
            }
        }
    }

    /// How many columns the glyphs need when each is filled before the next.
    private static func filled(_ glyphs: [Glyph], limit: Double) -> Int {
        var count = 0
        var used = Double.infinity
        for glyph in glyphs {
            if used + glyph.rows > limit + 0.001 {
                count += 1
                used = 0
            }
            used += glyph.rows
        }
        return count
    }

    /// The glyphs in `count` columns, at the breaks that cost least: room left
    /// at the foot of a column, a word cut in two, a character left alone, and
    /// a column that starts with what belongs to the one before.
    private static func shared(_ glyphs: [Glyph], among count: Int, limit: Double) -> [[Glyph]] {
        let costs = startCosts(glyphs)
        var best = [[Double]](repeating: Array(repeating: .infinity, count: glyphs.count + 1), count: count + 1)
        var from = [[Int]](repeating: Array(repeating: 0, count: glyphs.count + 1), count: count + 1)
        best[0][0] = 0
        for column in 1...count {
            for end in column...glyphs.count {
                var used = 0.0
                for start in stride(from: end - 1, through: column - 1, by: -1) {
                    used += glyphs[start].rows
                    guard used <= limit + 0.001 || start == end - 1 else { break }
                    let room = max(0, limit - used)
                    let alone = end - start == 1 && glyphs[start].rows == 1
                    let cost = best[column - 1][start] + room * room + (alone ? 50 : 0) + (start > 0 ? costs[start] : 0)
                    if cost < best[column][end] {
                        best[column][end] = cost
                        from[column][end] = start
                    }
                }
            }
        }
        var out: [[Glyph]] = []
        var end = glyphs.count
        for column in stride(from: count, through: 1, by: -1) {
            let start = from[column][end]
            out.insert(Array(glyphs[start..<end]), at: 0)
            end = start
        }
        return out
    }

    /// The end of what came before: never first in a column.
    private static let enders: Set<String> = ["？", "！", "﹂", "﹄", "︶", "︾", "﹀", "︼", "ー", "～", "〜"]
    /// Words of one character that lean on the word before them.
    private static let leaning: Set<String> = [
        "的", "了", "嗎", "吗", "呢", "吧", "啊", "著", "着", "過", "过", "得", "地", "們", "们", "個", "个",
        "裡", "裏", "里", "上", "中", "下", "內", "内", "外",
        "は", "が", "を", "に", "の", "と", "も", "で", "へ", "た", "て",
    ]

    /// Among them the ones that say where: "in the wind" is one word to a reader.
    private static let places: Set<String> = ["裡", "裏", "里", "上", "中", "下", "內", "内", "外", "前", "後", "后", "間", "间", "邊", "边"]
    private static let leaningCost = 8.0

    /// Words of one character that go with the word after them.
    private static let clinging: Set<String> = [
        "也", "又", "還", "还", "就", "都", "在", "和", "與", "与", "跟", "把", "被", "不", "沒", "没", "是", "很", "最",
        "再", "會", "会", "像", "而", "但", "卻", "却", "才", "只", "一", "這", "这", "那", "我", "你", "他", "她",
    ]

    /// What it costs to start a column at each glyph.
    private static func startCosts(_ glyphs: [Glyph]) -> [Double] {
        let strings = glyphs.map { g in switch g { case let .upright(s), let .turned(s): s; case .pause: " " } }
        let text = strings.joined()
        if let known = costCache.object(forKey: text as NSString) as? [Double], known.count == glyphs.count { return known }
        var inside: Set<String.Index> = []
        var leans: Set<String.Index> = []
        var inPlace: Set<String.Index> = []
        var clings: Set<String.Index> = []
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: .byWords) { word, range, _, _ in
            if let word, leaning.contains(word) { leans.insert(range.lowerBound) }
            if let word, places.contains(word) { inPlace.insert(range.lowerBound) }
            if let word, clinging.contains(word) { clings.insert(range.upperBound) }
            var i = text.index(after: range.lowerBound)
            while i < range.upperBound {
                inside.insert(i)
                i = text.index(after: i)
            }
        }
        var at = text.startIndex
        let costs = strings.map { s -> Double in
            defer { at = text.index(at, offsetBy: s.count) }
            if enders.contains(s) { return 1000 }
            return inside.contains(at) ? 60 : inPlace.contains(at) ? 30 : (leans.contains(at) ? leaningCost : 0) + (clings.contains(at) ? 4 : 0)
        }
        costCache.setObject(costs as NSArray, forKey: text as NSString)
        return costs
    }

    /// A widget sets the same line many times to find its size.
    nonisolated(unsafe) private static let costCache: NSCache<NSString, NSArray> = {
        let cache = NSCache<NSString, NSArray>()
        cache.countLimit = 200
        return cache
    }()

    /// A Latin run longer than a column, cut between words.
    private static func split(_ glyph: Glyph, limit: Double) -> [Glyph] {
        guard case let .turned(s) = glyph, glyph.rows > limit else { return [glyph] }
        var out: [Glyph] = []
        var run = ""
        for word in s.split(separator: " ") {
            let next = run.isEmpty ? String(word) : run + " " + word
            if Glyph.turned(next).rows > limit, !run.isEmpty {
                out.append(.turned(run))
                run = String(word)
            } else {
                run = next
            }
        }
        if !run.isEmpty { out.append(.turned(run)) }
        return out
    }
}
