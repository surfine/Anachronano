import Foundation

/// Structured music query parsed from one natural-language sentence for
/// "Family Picks" / 一家人的選歌 (1.3, S20).
public struct ClioFamilySongQuery: Codable, Equatable, Sendable {
    public static let defaultLimit = 5

    public var era: String?
    public var language: String?
    public var mood: String?
    public var maxResults: Int
    public var requiresSyncedLyrics: Bool

    public init(
        era: String? = nil,
        language: String? = nil,
        mood: String? = nil,
        maxResults: Int = ClioFamilySongQuery.defaultLimit,
        requiresSyncedLyrics: Bool = true
    ) {
        self.era = era?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
        self.language = language?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
        self.mood = mood?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
        self.maxResults = min(max(1, maxResults), 10)
        self.requiresSyncedLyrics = requiresSyncedLyrics
    }
}

/// Protocol allowing on-device FoundationModels and deterministic offline parsing
/// to share one testable contract.
public protocol ClioFamilySongParsing: Sendable {
    func parse(prompt: String) async -> ClioFamilySongQuery
}

/// Deterministic offline fallback parser when on-device Apple Intelligence is
/// unavailable (Simulator, unsupported hardware, or disabled setting).
public struct ClioRuleBasedFamilyParser: ClioFamilySongParsing {
    public init() {}

    public func parse(prompt: String) async -> ClioFamilySongQuery {
        let lower = prompt.lowercased()
        let era = Self.detectEra(lower)
        let language = Self.detectLanguage(lower)
        let mood = Self.detectMood(lower)
        return ClioFamilySongQuery(era: era, language: language, mood: mood)
    }

    private static func detectEra(_ text: String) -> String? {
        for decade in ["70", "80", "90", "00", "10", "20"] {
            if text.contains("\(decade)s") || text.contains("\(decade)年代") || text.contains("19\(decade)") || text.contains("20\(decade)") {
                return "\(decade)s"
            }
        }
        return nil
    }

    private static func detectLanguage(_ text: String) -> String? {
        if text.contains("粵語") || text.contains("廣東") || text.contains("cantonese") { return "zh-HK" }
        if text.contains("國語") || text.contains("華語") || text.contains("中文") || text.contains("mandarin") { return "zh-Hant" }
        if text.contains("台語") || text.contains("閩南") || text.contains("hokkien") { return "nan" }
        if text.contains("日文") || text.contains("日語") || text.contains("japanese") { return "ja" }
        if text.contains("韓文") || text.contains("韓語") || text.contains("korean") { return "ko" }
        if text.contains("英文") || text.contains("英語") || text.contains("english") { return "en" }
        return nil
    }

    private static func detectMood(_ text: String) -> String? {
        if text.contains("溫暖") || text.contains("溫馨") || text.contains("warm") { return "warm" }
        if text.contains("輕快") || text.contains("開心") || text.contains("upbeat") || text.contains("happy") { return "upbeat" }
        if text.contains("安靜") || text.contains("夜晚") || text.contains("calm") || text.contains("quiet") { return "calm" }
        if text.contains("懷舊") || text.contains("經典") || text.contains("nostalgic") { return "nostalgic" }
        return nil
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
