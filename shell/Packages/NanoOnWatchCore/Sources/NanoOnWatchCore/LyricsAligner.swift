import Foundation
import NaturalLanguage

/// Gives plain lyrics their times. The device listens to the song (`SpeechTranscriber`)
/// and hears some of the words, some of them wrong; the lyrics are right but have no
/// times. The two are laid side by side in order, each line starts where its words
/// were heard, and lines nobody heard are placed between their neighbours.
public enum LyricsAligner {
    public struct Word: Codable, Equatable, Sendable {
        public var text: String
        public var start: TimeInterval
        public var end: TimeInterval
        public init(text: String, start: TimeInterval, end: TimeInterval) {
            self.text = text
            self.start = start
            self.end = end
        }
    }

    /// Lines that must have been heard. With fewer, guesses outweigh facts, and
    /// words that stand still are better than words at the wrong time. Of 43 songs
    /// with known times, the 34 that pass have 93 % of their lines within 2 seconds.
    public static let enough = 0.7

    /// Words of alphabetic scripts, single characters of Chinese, Japanese and
    /// Korean, folded so that either Chinese script matches the other.
    public static func tokens(_ text: String) -> [String] {
        let wide = text.precomposedStringWithCompatibilityMapping.replacingOccurrences(of: "’", with: "'")
        let folded = (wide.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? wide)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        var out: [String] = [], word = ""
        func flush() {
            let w = word.trimmingCharacters(in: CharacterSet(charactersIn: "'"))
            if !w.isEmpty { out.append(w) }
            word = ""
        }
        for c in folded {
            if let u = c.unicodeScalars.first, isSingle(u.value) {
                flush()
                out.append(String(c))
            } else if c.isLetter || c.isNumber || c == "'" {
                word.append(c)
            } else {
                flush()
            }
        }
        flush()
        return out
    }

    private static func isSingle(_ v: UInt32) -> Bool {
        (0x3040...0x30FF).contains(v) || (0x3400...0x9FFF).contains(v) || (0xAC00...0xD7AF).contains(v) || (0x20000...0x3FFFF).contains(v)
    }

    /// The same lyrics with times, or nil when too little was heard.
    public static func timed(_ plain: TimedLyrics, heard: [Word], duration: TimeInterval,
                             enough: Double = LyricsAligner.enough) -> TimedLyrics? {
        guard !plain.instrumental, !plain.isSynced else { return nil }
        let sung = plain.lines.indices.filter { !tokens(plain.lines[$0].text).isEmpty }
        let words = sung.map { tokens(plain.lines[$0].text) }
        guard sung.count >= 4 else { return nil }
        let match = align(words, heard)
        let known = match.starts.indices.filter { match.starts[$0] != nil }
        guard Double(known.count) >= enough * Double(sung.count), known.count >= 3 else { return nil }
        let starts = filled(match.starts, words: words, duration: duration)

        var lines: [TimedLyrics.Line] = []
        var next = 0, last: Int?
        for i in plain.lines.indices {
            if next < sung.count, sung[next] == i {
                let floor = lines.last?.time ?? 0
                lines.append(.init(time: max(floor, starts[next]), text: plain.lines[i].text))
                last = next
                next += 1
            } else if plain.lines[i].text.isEmpty, let before = last, next < sung.count, !(lines.last?.text.isEmpty ?? true) {
                // Between verses: only where the voice rests long enough to show it.
                let end = max(match.ends[before] ?? 0, starts[before] + match.pace * Double(words[before].count))
                if starts[next] - end > TimedLyrics.interludeMinimum { lines.append(.init(time: end, text: "")) }
            } else if !plain.lines[i].text.isEmpty {
                // A line of marks only ("♪") goes with the one after it.
                lines.append(.init(time: max(lines.last?.time ?? 0, next < sung.count ? starts[next] : starts[sung.count - 1]),
                                   text: plain.lines[i].text))
            }
        }
        return TimedLyrics(lines: lines)
    }

    /// The language to listen for. Cantonese is written with Chinese characters,
    /// and only its own words tell it from Mandarin.
    public static func speechLanguage(of lyrics: TimedLyrics) -> String {
        let text = lyrics.text
        let guess = NLLanguageRecognizer.dominantLanguage(for: text)
        guard guess == .traditionalChinese || guess == .simplifiedChinese else { return guess?.rawValue ?? "en" }
        if text.contains(where: { "嘅咗唔喺冇佢哋嚟啲".contains($0) }) { return "yue-CN" }
        return guess == .traditionalChinese ? "zh-TW" : "zh-CN"
    }

    // MARK: Matching

    struct Match {
        var starts: [TimeInterval?]
        var ends: [TimeInterval?]
        /// Seconds for each word.
        var pace: TimeInterval
    }

    static func align(_ lines: [[String]], _ heard: [Word]) -> Match {
        var a: [(word: Int, line: Int, place: Int)] = []
        var b: [(word: Int, start: Double, end: Double)] = []
        var ids: [String: Int] = [:], names: [String] = []
        func id(_ w: String) -> Int {
            if let n = ids[w] { return n }
            ids[w] = names.count
            names.append(w)
            return names.count - 1
        }
        for (i, line) in lines.enumerated() { for (k, w) in line.enumerated() { a.append((id(w), i, k)) } }
        for h in heard {
            let t = tokens(h.text), step = (h.end - h.start) / Double(max(1, t.count))
            for (j, w) in t.enumerated() { b.append((id(w), h.start + step * Double(j), h.start + step * Double(j + 1))) }
        }
        var out = Match(starts: Array(repeating: nil, count: lines.count), ends: Array(repeating: nil, count: lines.count), pace: 0.3)
        let n = a.count, m = b.count
        guard n > 0, m > 0 else { return out }

        // Words that follow each other count for more than a lone one: a song says
        // "you" a hundred times, but "how I wonder" only where it is sung.
        var alike: [Int: Double] = [:]
        let letters = names.map(Array.init)
        func likeness(_ x: Int, _ y: Int) -> Double {
            if x == y { return 1 }
            let key = x * names.count + y
            if let known = alike[key] { return known }
            let s = similarity(letters[x], letters[y])
            alike[key] = s
            return s
        }
        var score = [Double](repeating: 0, count: m + 1), run = [Double](repeating: 0, count: m + 1)
        var way = [UInt8](repeating: 0, count: (n + 1) * (m + 1))
        for i in 1...n {
            var diagonal = score[0], diagonalRun = run[0]
            for j in 1...m {
                let up = score[j], upRun = run[j]
                var best = up, w: UInt8 = 1, r = 0.0
                if score[j - 1] > best { best = score[j - 1]; w = 2 }
                let s = likeness(a[i - 1].word, b[j - 1].word)
                if s > 0 {
                    let v = diagonal + s * (1 + 0.5 * min(diagonalRun, 3))
                    if v > best { best = v; w = 3; r = diagonalRun + 1 }
                }
                score[j] = best
                run[j] = r
                way[i * (m + 1) + j] = w
                diagonal = up
                diagonalRun = upRun
            }
        }
        var hits: [(a: Int, b: Int)] = []
        var i = n, j = m
        while i > 0, j > 0 {
            switch way[i * (m + 1) + j] {
            case 3: hits.append((i - 1, j - 1)); i -= 1; j -= 1
            case 1: i -= 1
            default: j -= 1
            }
        }
        hits.reverse()
        // One word alone proves nothing about a longer line.
        var count = [Int](repeating: 0, count: lines.count)
        for h in hits { count[a[h.a].line] += 1 }
        hits.removeAll { count[a[$0.a].line] < 2 && lines[a[$0.a].line].count > 2 }

        let steps = zip(hits, hits.dropFirst()).compactMap { x, y in
            a[x.a].line == a[y.a].line ? (b[y.b].start - b[x.b].start) / Double(y.a - x.a) : nil
        }.sorted()
        if !steps.isEmpty { out.pace = min(1.5, max(0.05, steps[steps.count / 2])) }
        for h in hits {
            let (_, line, place) = a[h.a]
            if out.starts[line] == nil { out.starts[line] = b[h.b].start - Double(place) * out.pace }
            out.ends[line] = b[h.b].end + Double(lines[line].count - 1 - place) * out.pace
        }
        return out
    }

    /// Misheard but close: the share of letters two words have in common, in order.
    private static func similarity(_ x: [Character], _ y: [Character]) -> Double {
        guard min(x.count, y.count) > 2, 2 * Double(min(x.count, y.count)) / Double(x.count + y.count) > 0.7 else { return 0 }
        var row = [Int](repeating: 0, count: y.count + 1)
        for c in x {
            var diagonal = 0
            for k in 1...y.count {
                let up = row[k]
                row[k] = c == y[k - 1] ? diagonal + 1 : max(up, row[k - 1])
                diagonal = up
            }
        }
        let r = 2 * Double(row[y.count]) / Double(x.count + y.count)
        return r > 0.7 ? r : 0
    }

    /// Lines not heard go between their neighbours, as far along as their words are.
    private static func filled(_ starts: [TimeInterval?], words: [[String]], duration: TimeInterval) -> [TimeInterval] {
        var at = [0.0]
        for w in words { at.append(at.last! + Double(w.count) + 1) }
        let known = starts.indices.filter { starts[$0] != nil }
        let slopes = zip(known, known.dropFirst()).map { (starts[$1]! - starts[$0]!) / (at[$1] - at[$0]) }.sorted()
        let slope = max(0, slopes.isEmpty ? 0.4 : slopes[slopes.count / 2])
        let limit = duration > 0 ? duration : .greatestFiniteMagnitude
        var out: [TimeInterval] = [], k = 0
        for i in starts.indices {
            while k + 1 < known.count, known[k + 1] <= i { k += 1 }
            let here = known[k]
            let t: Double = if let own = starts[i] { own }
                else if i < here || k + 1 == known.count { starts[here]! + (at[i] - at[here]) * slope }
                else { starts[here]! + (starts[known[k + 1]]! - starts[here]!) * (at[i] - at[here]) / (at[known[k + 1]] - at[here]) }
            out.append(min(limit, max(out.last ?? 0, t)))
        }
        return out
    }
}
