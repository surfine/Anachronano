import Foundation
import NaturalLanguage

/// Decisions behind the Apple Music editorial notes: which search result is
/// really the album or artist asked for, and what language the note is in.
public enum EditorialNotesMatch {
    /// The catalog language to ask for first, from the app's own language.
    public static func defaultLanguage(preferred: String?) -> String {
        let code = preferred ?? "en"
        if code.hasPrefix("zh-Hant") || code.hasPrefix("zh-TW") || code.hasPrefix("zh-HK") || code.hasPrefix("zh-MO") {
            return "zh-Hant-TW"
        }
        if code.hasPrefix("zh") { return "zh-Hans-CN" }
        if code.hasPrefix("ja") { return "ja-JP" }
        return "en-US"
    }

    /// Same artist: one name holds the other as whole words (「G.E.M. 邓紫棋」
    /// and 「鄧紫棋」), so a search that only came close shows no note at all.
    public static func sameArtist(_ a: String, _ b: String) -> Bool {
        let x = words(a), y = words(b)
        guard !x.isEmpty, !y.isEmpty else { return false }
        return contains(x, y) || contains(y, x)
    }

    /// Same album: the titles agree once an edition or a feature in brackets
    /// is dropped, and the artists agree when both are known.
    public static func sameAlbum(title: String, artist: String, candidateTitle: String, candidateArtist: String) -> Bool {
        let x = words(withoutBrackets(title)), y = words(withoutBrackets(candidateTitle))
        guard !x.isEmpty, x == y else { return false }
        if words(artist).isEmpty || words(candidateArtist).isEmpty { return true }
        return sameArtist(artist, candidateArtist)
    }

    /// The catalog answers in a storefront's own language when it does not
    /// carry the one asked for, so the language is read from the text.
    public static func language(of text: String) -> String? {
        let plain = text.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(plain)
        return recognizer.dominantLanguage?.rawValue
    }

    /// Whether a note in `language` can be read by someone who chose `wanted`.
    /// Simplified and Traditional count as one: no translation is offered.
    public static func isReadable(_ language: String, for wanted: String) -> Bool {
        language.prefix(2) == wanted.prefix(2)
    }

    private static func words(_ s: String) -> [String] {
        let simplified = s.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? s
        return simplified
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .replacingOccurrences(of: "&", with: " and ")
            .replacingOccurrences(of: ".", with: "")
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "’", with: "")
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    private static func contains(_ long: [String], _ short: [String]) -> Bool {
        guard short.count <= long.count else { return false }
        return (0...(long.count - short.count)).contains { Array(long[$0..<($0 + short.count)]) == short }
    }

    private static func withoutBrackets(_ s: String) -> String {
        let cut = s.replacingOccurrences(of: "[(\\[（【][^)\\]）】]*[)\\]）】]", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\\s+-\\s+(EP|Single)\\s*$", with: "", options: [.regularExpression, .caseInsensitive])
        return cut.trimmingCharacters(in: .whitespaces).isEmpty ? s : cut
    }
}
