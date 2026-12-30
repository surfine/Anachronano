import Foundation

/// Groups a long list under A–Z and `#` for the quick index.
public enum AlphabetIndex {
    public struct Section<Item>: Identifiable {
        public let letter: String
        public let items: [Item]
        public var id: String { letter }

        public init(letter: String, items: [Item]) {
            self.letter = letter
            self.items = items
        }
    }

    /// Sections in A–Z order with `#` last, whatever order the list came in,
    /// so sliding down the index always moves down the list.
    public static func sections<Item>(_ items: [Item], title: (Item) -> String) -> [Section<Item>] {
        var buckets: [String: [Item]] = [:]
        for item in items { buckets[letter(for: title(item)), default: []].append(item) }
        return buckets.map { Section(letter: $0.key, items: $0.value) }
            .sorted { a, b in
                if (a.letter == "#") != (b.letter == "#") { return b.letter == "#" }
                return a.letter < b.letter
            }
    }

    /// Skips a leading The, A or An; Chinese goes under its pinyin initial.
    public static func letter(for rawTitle: String) -> String {
        var s = Substring(rawTitle.trimmingCharacters(in: .whitespacesAndNewlines))
        for article in ["the ", "a ", "an "] where s.lowercased().hasPrefix(article) {
            let rest = s.dropFirst(article.count).drop(while: \.isWhitespace)
            if !rest.isEmpty { s = rest }
            break
        }
        guard let first = s.first else { return "#" }
        if first.isASCII { return first.isLetter ? first.uppercased() : "#" }
        let latin = String(s.prefix(2))
            .applyingTransform(.toLatin, reverse: false)?
            .applyingTransform(.stripDiacritics, reverse: false)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let initial = latin?.first, initial.isASCII, initial.isLetter else { return "#" }
        return initial.uppercased()
    }
}
