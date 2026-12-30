import Foundation

/// Parsed classical work and movement metadata.
public struct ClassicalInfo: Equatable, Hashable, Sendable {
    public var composer: String?
    public var work: String
    public var movementNumber: Int?
    public var movementCount: Int?
    public var movementName: String?

    public init(
        composer: String? = nil,
        work: String,
        movementNumber: Int? = nil,
        movementCount: Int? = nil,
        movementName: String? = nil
    ) {
        self.composer = composer
        self.work = work
        self.movementNumber = movementNumber
        self.movementCount = movementCount
        self.movementName = movementName
    }
}

/// Parses "Work: I. Movement" titles when MusicKit has no work name.
public enum ClassicalTitleParser: Sendable {
    private static let romanNumerals: [String: Int] = [
        "I": 1, "II": 2, "III": 3, "IV": 4, "V": 5,
        "VI": 6, "VII": 7, "VIII": 8, "IX": 9, "X": 10,
        "XI": 11, "XII": 12, "XIII": 13, "XIV": 14, "XV": 15,
        "XVI": 16, "XVII": 17, "XVIII": 18, "XIX": 19, "XX": 20,
    ]

    private static let markerPattern =
        #"\b(?:Op\.?\s*\d|BWV\s*\d|K\.?\s*\d|KV\s*\d|RV\s*\d|HWV\s*\d|Hob\.|D\.?\s*\d|WoO\s*\d|S\.\s*\d|L\.\s*\d)"#

    private static let wordPattern =
        #"\b(?:Symphony|Sinfonia|Sonata|Concerto|Suite|Partita|Quartet|Quintet|Trio|Mass|Requiem|Variations|Prelude|Fugue|Nocturne|Étude|Etude|Overture|Serenade|Divertimento|Cantata|Oratorio|Rhapsody\s+No|Symphonie)\b"#

    /// Parses a title, returning nil unless the work looks classical.
    public static func parse(_ title: String) -> ClassicalInfo? {
        guard let separator = title.range(of: ": ", options: .backwards) else {
            return nil
        }
        var work = String(title[..<separator.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let movementPart = String(title[separator.upperBound...])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !work.isEmpty, !movementPart.isEmpty, looksClassical(work) else {
            return nil
        }
        // "Beethoven: Symphony No. 5 in C Minor, Op. 67: I. Allegro con brio":
        // a short name before the work is its composer.
        var composer: String?
        if let colon = work.range(of: ": ") {
            let head = String(work[..<colon.lowerBound]).trimmingCharacters(in: .whitespaces)
            let rest = String(work[colon.upperBound...]).trimmingCharacters(in: .whitespaces)
            if looksLikeName(head), looksClassical(rest) {
                composer = head
                work = rest
            }
        }
        let movement = parseMovement(movementPart)
        return ClassicalInfo(
            composer: composer,
            work: work,
            movementNumber: movement.number,
            movementCount: nil,
            movementName: movement.name
        )
    }

    /// A composer's name: one to five words, no digits, no catalogue marker
    /// or form word ("J.S. Bach", "Tchaikovsky", "Ludwig van Beethoven").
    private static func looksLikeName(_ text: String) -> Bool {
        let words = text.split(separator: " ")
        return (1...5).contains(words.count)
            && !text.contains(where: \.isNumber)
            && !looksClassical(text)
    }

    /// True when the work contains a catalogue marker or a classical form word.
    private static func looksClassical(_ work: String) -> Bool {
        let range = NSRange(work.startIndex..., in: work)
        return patterns.contains { $0.firstMatch(in: work, options: [], range: range) != nil }
    }

    /// Compiled once: a long list asks this for every row it draws.
    private static let patterns = [markerPattern, wordPattern].compactMap {
        try? NSRegularExpression(pattern: $0, options: [.caseInsensitive])
    }

    /// Splits an optional numeral prefix from the movement name.
    private static func parseMovement(_ part: String) -> (number: Int?, name: String) {
        let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = trimmed.range(of: ". ") else {
            return (nil, trimmed)
        }
        let prefix = String(trimmed[..<range.lowerBound])
        let rest = String(trimmed[range.upperBound...])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let number = romanNumerals[prefix.uppercased()] {
            return (number, rest)
        }
        if let number = Int(prefix), number > 0 {
            return (number, rest)
        }
        return (nil, trimmed)
    }
}

/// A search query compiled once and tried against many titles: "bwv1007"
/// finds "Suite No. 1, BWV 1007", "K 525" finds "KV 525", "prelude" finds
/// "Prélude". A number ends where its digits end: "Op. 6" is not "Op. 67".
public struct ClassicalCatalogQuery: Sendable {
    private let patterns: [NSRegularExpression]
    private let plainNeedle: String?

    public init(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasDigit = trimmed.unicodeScalars.contains { CharacterSet.decimalDigits.contains($0) }
        if !hasDigit {
            plainNeedle = trimmed.isEmpty ? nil : trimmed
            patterns = []
        } else {
            plainNeedle = nil
            patterns = ClassicalCatalogNumber.variants(trimmed).compactMap { variant in
                let folded = variant.folding(options: .diacriticInsensitive, locale: nil)
                guard !folded.isEmpty else { return nil }
                let tail = folded.last?.isNumber == true ? #"(?!\d)"# : ""
                return try? NSRegularExpression(pattern: NSRegularExpression.escapedPattern(for: folded) + tail,
                                                options: [.caseInsensitive])
            }
        }
    }

    public var isEmpty: Bool { plainNeedle == nil && patterns.isEmpty }

    public func matches(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        if let plainNeedle {
            return text.localizedStandardContains(plainNeedle)
        }
        guard !patterns.isEmpty else { return false }
        // A catalogue-number query always contains digits; skip normalizing texts that have none.
        guard text.unicodeScalars.contains(where: { CharacterSet.decimalDigits.contains($0) }) else { return false }
        let normalized = ClassicalCatalogNumber.normalize(text).folding(options: .diacriticInsensitive, locale: nil)
        let haystacks = [normalized, ClassicalCatalogNumber.withKV(normalized)]
        return haystacks.contains { haystack in
            let range = NSRange(haystack.startIndex..., in: haystack)
            return patterns.contains { $0.firstMatch(in: haystack, range: range) != nil }
        }
    }
}

/// Canonicalizes catalogue numbers inside search queries.
public enum ClassicalCatalogNumber: Sendable {
    private static let opPattern =
        #"\bop\.?\s*(\d+)(?:\s*,?\s*no\.?\s*(\d+))?"#
    private static let bwvPattern = #"\bbwv\.?\s*(\d+)"#
    private static let hwvPattern = #"\bhwv\.?\s*(\d+)"#
    private static let rvPattern = #"\brv\.?\s*(\d+)"#
    private static let kPattern = #"\b(?:kv|k)\.?\s*(\d+)"#
    private static let hobPattern = #"\bhob\.?\s*(\d+)"#
    private static let wooPattern = #"\bwoo\.?\s*(\d+)"#
    private static let dPattern = #"\bd\.?\s*(\d+)"#

    private static let kCanonicalPattern = #"\bK\.\s*(\d+)"#
    private static let dCanonicalPattern = #"\bD\.\s*(\d+)"#

    /// Collapses whitespace and rewrites catalogue numbers to canonical spelling.
    /// Liszt (S.) and Scarlatti (L.) numbers are left alone: a bare "s 5" or
    /// "l 2" is far more often part of ordinary words ("Beethoven's 5th").
    public static func normalize(_ query: String) -> String {
        var text = collapsingWhitespace(query)
        guard !text.isEmpty else { return text }

        text = replacingMatches(opPattern, in: text) { match, ns in
            let number = ns.substring(with: match.range(at: 1))
            if match.range(at: 2).location != NSNotFound {
                let sub = ns.substring(with: match.range(at: 2))
                return "Op. \(number) No. \(sub)"
            }
            return "Op. \(number)"
        }
        text = replacing(bwvPattern, in: text, with: "BWV $1")
        text = replacing(hwvPattern, in: text, with: "HWV $1")
        text = replacing(rvPattern, in: text, with: "RV $1")
        text = replacing(kPattern, in: text, with: "K. $1")
        text = replacing(hobPattern, in: text, with: "Hob. $1")
        text = replacing(wooPattern, in: text, with: "WoO $1")
        text = replacing(dPattern, in: text, with: "D. $1")
        return text
    }

    /// Canonical query followed by alternative catalogue spellings, without duplicates.
    public static func variants(_ query: String) -> [String] {
        let canonical = normalize(query)
        var result = [canonical]

        func appendUnique(_ candidate: String) {
            if !result.contains(candidate) {
                result.append(candidate)
            }
        }

        let kv = replacing(kCanonicalPattern, in: canonical, with: "KV $1")
        if kv != canonical {
            appendUnique(kv)
        }
        let d = replacing(dCanonicalPattern, in: canonical, with: "D $1")
        if d != canonical {
            appendUnique(d)
            if kv != canonical {
                appendUnique(replacing(dCanonicalPattern, in: kv, with: "D $1"))
            }
        }
        return result
    }

    /// True when `text` contains the query, with catalogue numbers in both
    /// written the same way first. See `ClassicalCatalogQuery`.
    public static func matches(_ text: String, query: String) -> Bool {
        ClassicalCatalogQuery(query).matches(text)
    }

    /// `K. 525` also written `KV 525`, so either spelling in a title is found.
    static func withKV(_ text: String) -> String {
        replacing(kCanonicalPattern, in: text, with: "KV $1")
    }

    /// Collapses runs of whitespace and trims the ends.
    private static func collapsingWhitespace(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Replaces matches using a regex replacement template.
    private static func replacing(_ pattern: String, in text: String, with template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return text
        }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }

    /// Replaces matches with a closure-built replacement string.
    private static func replacingMatches(
        _ pattern: String,
        in text: String,
        transform: (NSTextCheckingResult, NSString) -> String
    ) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return text
        }
        let ns = text as NSString
        let matches = regex.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }

        var result = ""
        var location = 0
        for match in matches {
            let range = match.range
            result += ns.substring(with: NSRange(location: location, length: range.location - location))
            result += transform(match, ns)
            location = range.location + range.length
        }
        result += ns.substring(with: NSRange(location: location, length: ns.length - location))
        return result
    }
}

/// A grouped run of tracks in a classical list.
public struct ClassicalSection<Element>: Identifiable {
    public var id: Int
    public var info: ClassicalInfo?
    public var items: [Element]
}

extension ClassicalSection: Sendable where Element: Sendable {}

/// Groups consecutive movements of the same work for display.
public enum ClassicalGrouping: Sendable {
    /// Groups 2+ consecutive movements with the same work and composer. A
    /// movement number that repeats or goes back starts another recording.
    public static func sections<E>(_ items: [E], info: (E) -> ClassicalInfo?) -> [ClassicalSection<E>] {
        var sections: [ClassicalSection<E>] = []
        var index = 0
        while index < items.count {
            let firstInfo = info(items[index])
            guard let firstInfo else {
                sections.append(ClassicalSection(id: index, info: nil, items: [items[index]]))
                index += 1
                continue
            }

            var end = index + 1
            var lastNumber = firstInfo.movementNumber
            while end < items.count,
                  let candidate = info(items[end]),
                  sameWork(firstInfo, candidate) {
                if let last = lastNumber, let next = candidate.movementNumber, next <= last { break }
                lastNumber = candidate.movementNumber ?? lastNumber
                end += 1
            }

            let run = Array(items[index..<end])
            if run.count >= 2 {
                sections.append(ClassicalSection(id: index, info: firstInfo, items: run))
            } else {
                sections.append(ClassicalSection(id: index, info: nil, items: run))
            }
            index = end
        }
        return sections
    }

    /// Same work and same composer, treating two missing composers as equal.
    static func sameWork(_ lhs: ClassicalInfo, _ rhs: ClassicalInfo) -> Bool {
        lhs.work == rhs.work && lhs.composer == rhs.composer
    }
}

/// Shuffles tracks while keeping each work's movements together and in order.
public enum ClassicalShuffle: Sendable {
    /// Shuffles runs of consecutive movements as units; singles are units too.
    public static func queue<E, R: RandomNumberGenerator>(
        _ items: [E],
        info: (E) -> ClassicalInfo?,
        using rng: inout R
    ) -> [E] {
        var units: [[E]] = []
        var index = 0
        while index < items.count {
            let firstInfo = info(items[index])
            guard let firstInfo else {
                units.append([items[index]])
                index += 1
                continue
            }

            var end = index + 1
            while end < items.count,
                  let candidate = info(items[end]),
                  ClassicalGrouping.sameWork(firstInfo, candidate) {
                end += 1
            }
            units.append(Array(items[index..<end]))
            index = end
        }

        units.shuffle(using: &rng)
        return units.flatMap { $0 }
    }
}
