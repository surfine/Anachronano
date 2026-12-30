import Foundation
import NaturalLanguage

/// One piece of recognized speech with its place in the audio: a character in
/// Chinese, a word in English, or a punctuation mark.
public struct ClioSpeechToken: Equatable, Sendable {
    public let text: String
    public let start: Double
    public let end: Double
    /// How sure the recognizer is, 0...1.
    public let confidence: Double?

    public init(text: String, start: Double, end: Double, confidence: Double? = nil) {
        self.text = text
        self.start = start
        self.end = end
        self.confidence = confidence
    }
}

/// Turns the recognizer's tokens into transcript lines.
///
/// The recognizer hands its text over in runs that end anywhere, even inside a
/// word ("同 | 时门 | 店"), and usually without punctuation. So the runs are
/// joined first and the lines are cut afterwards, where the speaker paused: the
/// token after a pause carries the silence in its duration. Lines never end
/// inside a word, and a phrase like "经营危机" stays on one line.
public struct ClioTranscriptAssembler {
    private var corrector: ClioTranscriptCorrector
    private let names: ClioNames
    private var tail: [Unit] = []
    private var added = 0
    private var done: [PodcastCue] = []
    private var open: [PodcastCue] = []

    /// - Parameter notes: the episode's title and show notes, whose spelling
    ///   settles words the recognizer only got right by sound.
    public init(notes: [String] = []) {
        corrector = ClioTranscriptCorrector(notes: notes)
        names = ClioNames(notes: notes)
    }

    /// Every line so far. The last few can still change with the next tokens.
    public var cues: [PodcastCue] { done + open }

    public mutating func append(_ tokens: [ClioSpeechToken]) {
        // A mark can arrive in a run of its own: it closes the word before it.
        var tokens = tokens[...]
        while let first = tokens.first, first.text.allSatisfy({ $0.isWhitespace || Self.marks.contains($0) }) {
            if let last = tail.indices.last {
                tail[last].mark += first.text.filter { !$0.isWhitespace }
                tail[last].end = max(tail[last].end, first.end)
            }
            tokens = tokens.dropFirst()
        }
        let new = Self.units(from: Array(tokens))
        added = new.count
        tail += new
        settle()
    }

    /// Cuts what is open. Lines well behind the newest token are final, so a
    /// long episode is not cut again from the start with every run.
    private mutating func settle() {
        let fixed = corrector.correct(tail.map(\.text))
        for i in tail.indices { tail[i].text = fixed[i] }
        putNames()
        let cuts = Self.cuts(in: &tail)
        var bounds = [0] + cuts + [tail.count]
        if tail.count > 240 {
            // Keep a stretch open: enough context for the next cut to be right.
            while bounds.count > 2, let first = bounds.dropFirst().first, tail.count - first > 120 {
                done += Self.cue(tail[bounds[0]..<first]).map { [$0] } ?? []
                bounds.removeFirst()
            }
            let settled = bounds[0]
            tail.removeFirst(settled)
            bounds = bounds.map { $0 - settled }
        }
        open = zip(bounds, bounds.dropFirst()).compactMap { Self.cue(tail[$0..<$1]) }
    }

    /// Names, which may have fewer or more words than what was heard.
    private mutating func putNames() {
        // A name can depend on the words after it, so the last stretch is looked at again.
        let changes = names.changes(in: tail.map { ClioNames.Piece(text: $0.text, confidence: $0.confidence) },
                                    from: max(0, tail.count - added - 50))
        for change in changes.reversed() {
            let old = tail[change.range]
            guard let first = old.first, let last = old.last else { continue }
            let step = (last.end - first.start) / Double(change.words.count)
            var new: [Unit] = []
            for (i, word) in change.words.enumerated() {
                // One for one, each keeps its own time.
                let own = change.words.count == old.count ? old[old.startIndex + i] : nil
                new.append(Unit(text: word, start: own?.start ?? first.start + step * Double(i),
                                end: own?.end ?? first.start + step * Double(i + 1),
                                spaced: own?.spaced ?? (i == 0 ? first.spaced : true),
                                isCJK: ClioSpeechTextRules.containsCJK(word), confidence: 1))
            }
            // A stop heard inside a name was not one.
            new[new.count - 1].mark = last.mark
            tail.replaceSubrange(change.range, with: new)
        }
    }

    // MARK: Units

    struct Unit {
        var text: String
        var start: Double
        var end: Double
        /// Punctuation right after it.
        var mark = ""
        /// Written with a space before it (Latin words).
        var spaced = false
        var isCJK: Bool
        var confidence: Double?
        /// Line length in Chinese characters: a Latin letter is about a third.
        var weight: Double { isCJK ? 1 : max(1, Double(text.count + 1) / 2.8) }
    }

    private static let marks: Set<Character> = ["。", "，", "、", "；", "：", "！", "？", ".", ",", ";", ":", "!", "?", "…"]
    private static let closers: Set<Character> = ["”", "’", "」", "』", "）", ")", "》", "\"", "%"]
    private static let quotes: Set<Character> = ["“", "‘", "「", "『", "（", "(", "《"]
    static let sentenceMarks: Set<Character> = ["。", "！", "？", "!", "?", ".", "…"]
    static let clauseMarks: Set<Character> = ["，", "；", "：", ",", ";", ":"]

    static func units(from tokens: [ClioSpeechToken]) -> [Unit] {
        var out: [Unit] = []
        for token in tokens {
            var pieces: [(text: String, spaced: Bool)] = []
            var spaced = false
            let chars = Array(token.text)
            for (k, ch) in chars.enumerated() {
                if ch.isWhitespace { spaced = true; continue }
                // "3.5" and "A.I." keep their dots; "word," gives up its comma.
                let ends = marks.contains(ch) && (k + 1 == chars.count || chars[k + 1].isWhitespace)
                if !ends, !spaced, !ClioSpeechTextRules.containsCJK(String(ch)),
                   let last = pieces.last, !ClioSpeechTextRules.containsCJK(last.text) {
                    pieces[pieces.count - 1].text.append(ch)
                } else {
                    pieces.append((String(ch), spaced))
                }
                spaced = false
            }
            guard !pieces.isEmpty else { continue }
            let total = Double(pieces.reduce(0) { $0 + $1.text.count })
            var cursor = token.start
            for piece in pieces {
                let end = cursor + (token.end - token.start) * Double(piece.text.count) / total
                if piece.text.allSatisfy({ marks.contains($0) || closers.contains($0) }) {
                    // A mark belongs to what it follows; one in front of everything says nothing.
                    if let last = out.indices.last { out[last].mark += piece.text; out[last].end = end }
                } else {
                    out.append(Unit(text: piece.text, start: cursor, end: end, spaced: piece.spaced,
                                    isCJK: ClioSpeechTextRules.containsCJK(piece.text), confidence: token.confidence))
                }
                cursor = end
            }
        }
        return out
    }

    /// Text without times (a publisher's transcript line), spread over the cue.
    static func units(from cue: PodcastCue) -> [Unit] {
        units(from: [ClioSpeechToken(text: cue.text, start: cue.start, end: cue.end)])
    }

    static func text(of units: ArraySlice<Unit>) -> String {
        var s = ""
        var previous: Unit?
        for unit in units {
            if let previous, unit.spaced, !(previous.isCJK && unit.isCJK), !(previous.isCJK != unit.isCJK && isNumber(previous.isCJK ? unit : previous)) {
                s += " "
            }
            s += unit.text + unit.mark
            previous = unit
        }
        return s
    }

    private static func isNumber(_ unit: Unit) -> Bool {
        unit.text.allSatisfy { $0.isNumber || $0 == "." || $0 == "," || $0 == "%" }
    }

    private static func cue(_ units: ArraySlice<Unit>) -> PodcastCue? {
        guard let first = units.first, let last = units.last else { return nil }
        let line = ClioTranscriptFormatter.normalizeTerms(text(of: units))
        guard !line.isEmpty else { return nil }
        return PodcastCue(start: first.start, end: max(first.start, last.end), text: line)
    }

    // MARK: Cutting

    /// Words that open a clause: a good place for a new line.
    private static let openers: Set<String> = [
        "根据", "随着", "但是", "但", "不过", "然而", "而", "而且", "并且", "同时", "因为", "所以", "因此", "如果",
        "虽然", "由于", "此外", "另外", "其中", "比如", "例如", "过去", "目前", "今年", "去年", "近期", "最近", "于是", "接下来",
        "根據", "隨著", "雖然", "並且", "同時", "因為", "由於", "過去", "目前", "近期", "於是", "接下來",
    ]
    /// Words that lean on what follows and never end a line.
    private static let leaning: Set<String> = [
        "到", "为", "于", "由", "用", "以", "很", "更", "最", "不", "这", "那", "没有", "还是", "就是", "以及", "或者", "因为", "所以", "如果", "根据", "随着", "正在", "可以", "但是", "而且", "并且", "不过",
        "為", "於", "這", "沒有", "還是", "因為", "根據", "隨著", "並且", "不過", "a", "an", "the", "of", "to", "and", "or", "in", "on", "at", "for", "with",
    ]
    private static let impossible = 1_000.0
    /// These lean too, but can end a sentence: "还没有。"
    private static let stops: Set<String> = ["没有", "沒有", "可以", "就是", "还是", "還是", "正在", "所以", "但是", "不过", "不過"]

    /// The best places to break `units`, as offsets. Marks the recognizer put
    /// inside a word ("单。独的") are removed on the way.
    static func cuts(in units: inout [Unit]) -> [Int] {
        guard units.count > 1 else { return [] }
        let words = wordStarts(in: units)
        for i in 1..<units.count where words[i] == nil { units[i - 1].mark = "" }
        // Nor does a sentence stop after "根据" or "因为".
        for i in 1..<units.count {
            guard !units[i - 1].mark.isEmpty, let next = words[i], let last = words[next.previous]?.text,
                  last.count >= 2, leaning.contains(last), ClioSpeechTextRules.containsCJK(last), !stops.contains(last) else { continue }
            units[i - 1].mark = ""
        }
        let costs = cutCosts(units, words: words)

        // Cheapest way to cut everything before `end`.
        var best = [Double](repeating: .infinity, count: units.count + 1)
        var from = [Int](repeating: 0, count: units.count + 1)
        best[0] = 0
        for end in 1...units.count {
            var length = 0.0
            var start = end - 1
            while start >= 0 {
                length += units[start].weight
                if length > 60, start < end - 1 { break }
                let cost = best[start] + lengthCost(length) + (start > 0 ? costs[start] : 0)
                if cost < best[end] { best[end] = cost; from[end] = start }
                start -= 1
            }
        }
        var cuts: [Int] = []
        var at = from[units.count]
        while at > 0 { cuts.append(at); at = from[at] }
        return cuts.reversed()
    }

    private static func lengthCost(_ length: Double) -> Double {
        if length < 7 { return (7 - length) * 0.8 }
        if length <= 22 { return 0 }
        return (min(length, 30) - 22) * 0.4 + max(0, length - 30) * 2
    }

    private static func cutCosts(_ units: [Unit], words: [Int: Word]) -> [Double] {
        let durations = units.filter(\.isCJK).map { $0.end - $0.start }.sorted()
        let usual = max(0.04, durations.isEmpty ? 0.18 : durations[durations.count / 2])
        var costs = [Double](repeating: impossible, count: units.count)
        for i in 1..<units.count {
            guard let next = words[i] else { continue }
            if units[i - 1].text.allSatisfy({ quotes.contains($0) }) { continue }
            var cost = 4.0
            let marks = units[i - 1].mark
            if marks.contains(where: sentenceMarks.contains) { cost -= 10 }
            else if marks.contains(where: clauseMarks.contains) { cost -= 6 }
            // A token that lasts much longer than usual starts with silence.
            let spare = units[i].isCJK ? (units[i].end - units[i].start) / usual - 1.6 : 0
            let gap = (units[i].start - units[i - 1].end) / usual
            let pause = max(0, spare) + max(0, gap)
            if pause > 0 { cost -= 4.5 + min(pause, 3) * 2 }
            if openers.contains(next.text) { cost -= 1.5 }
            if let previous = words[next.previous] {
                let last = previous.text, first = next.text
                if leaning.contains(last.lowercased()) { cost += 6 }
                if last.count == 1, let c = last.first {
                    if ClioSpeechTextRules.danglingEndings.contains(c) { cost += 6 }
                    if ClioSpeechTextRules.numerals.contains(c), let f = first.first,
                       ClioSpeechTextRules.classifiers.contains(f) { cost += 12 }
                }
                if first.count == 1, let c = first.first, ClioSpeechTextRules.danglingStarts.contains(c) { cost += 6 }
                if first == "之一" || first == "等等" || first == "等" { cost += 6 }
                // "经营 | 危机", "店铺 | 运营": one phrase, unless the voice says otherwise.
                if pause == 0, marks.isEmpty, next.noun, !previous.particle { cost += 3 }
            }
            costs[i] = cost
        }
        return costs
    }

    struct Word {
        var text: String
        /// Where the word before it starts.
        var previous: Int
        var noun: Bool
        var particle: Bool
    }

    /// Words by the unit they start at.
    private static func wordStarts(in units: [Unit]) -> [Int: Word] {
        var string = ""
        var unitAt: [Int: Int] = [:]   // UTF-16 offset -> unit
        for (i, unit) in units.enumerated() {
            if unit.spaced || (i > 0 && !unit.isCJK && !units[i - 1].isCJK) { string += " " }
            unitAt[string.utf16.count] = i
            string += unit.text
        }
        var words: [Int: Word] = [:]
        var previous = 0
        let tagger = NLTagger(tagSchemes: [.lexicalClass])
        tagger.string = string
        if ClioSpeechTextRules.containsCJK(string) {
            tagger.setLanguage(.simplifiedChinese, range: string.startIndex..<string.endIndex)
        }
        tagger.enumerateTags(in: string.startIndex..<string.endIndex, unit: .word, scheme: .lexicalClass,
                             options: [.omitWhitespace]) { tag, range in
            let offset = string.utf16.distance(from: string.startIndex, to: range.lowerBound)
            guard let unit = unitAt[offset] else { return true }
            words[unit] = Word(text: String(string[range]), previous: previous,
                               noun: tag == .noun, particle: tag == .particle || tag == .conjunction || tag == .preposition)
            previous = unit
            return true
        }
        return words
    }
}

extension ClioTranscriptAssembler {
    /// Cuts one long line of text that has no times of its own.
    static func lines(from cue: PodcastCue) -> [PodcastCue] {
        var units = units(from: cue)
        let bounds = [0] + cuts(in: &units) + [units.count]
        return zip(bounds, bounds.dropFirst()).compactMap { Self.cue(units[$0..<$1]) }
    }
}
