import CryptoKit
import Foundation
#if !os(tvOS)
import FoundationModels
#endif
import NanoOnWatchCore

/// Translates a song with the on-device language model, which can be told what
/// a translation service cannot: this is a song, this is all of it, and the
/// lines have to read like lyrics. Without the model (older iPhones, Apple
/// Intelligence off, a language it does not know) `ClioLineTranslator` does it.
#if os(tvOS)
/// Apple TV has no on-device language model: lines stay in the song's own words.
nonisolated enum ClioLyricsTranslator {
    struct Incomplete: Error {}
    static func canTranslate(from source: Locale.Language, to target: Locale.Language) -> Bool { false }
    @concurrent static func translate(_ lines: [String], title: String, artist: String, to target: Locale.Language,
                                      progress: @Sendable @MainActor ([Int: String]) -> Void) async throws -> [Int: String] {
        throw Incomplete()
    }
}
#else
nonisolated enum ClioLyricsTranslator {
    @Generable(description: "One translated line of the song.")
    struct Line {
        @Guide(description: "The number of the line that was given.")
        var number: Int
        @Guide(description: "The translation of that line alone.")
        var text: String
    }

    struct Incomplete: Error {}

    /// Lyrics say things the default guardrails stop at; turning the listener's
    /// own text into another language is what the permissive ones are for.
    private static var model: SystemLanguageModel { SystemLanguageModel(guardrails: .permissiveContentTransformations) }

    static func canTranslate(from source: Locale.Language, to target: Locale.Language) -> Bool {
        let model = model
        return model.isAvailable && model.supportsLocale(Locale(identifier: target.maximalIdentifier))
            && model.supportsLocale(Locale(identifier: source.maximalIdentifier))
    }

    /// `progress` gets everything translated so far after each stanza.
    @concurrent static func translate(_ lines: [String], title: String, artist: String, to target: Locale.Language,
                                      progress: @Sendable @MainActor ([Int: String]) -> Void) async throws -> [Int: String] {
        let plan = LyricsTranslationPlan(lines: lines, title: title, artist: artist)
        let language = name(target), model = model
        var done: [Int: String] = [:]
        for stanza in plan.stanzas {
            var missing = stanza
            // Lines it skipped get one more try, on their own.
            for attempt in 0..<2 where !missing.isEmpty {
                try Task.checkCancellation()
                let session = LanguageModelSession(model: model, instructions: LyricsTranslationPlan.instructions(language: language))
                let reply = try await session.respond(
                    to: plan.prompt(for: missing, language: language, done: done), generating: [Line].self,
                    options: GenerationOptions(temperature: attempt == 0 ? 0.4 : 0.7)).content
                done.merge(plan.accept(reply.map { ($0.number, $0.text) }, for: missing, into: target)) { old, _ in old }
                missing = missing.filter { done[$0] == nil }
            }
            guard missing.isEmpty else { throw Incomplete() }
            await progress(plan.spread(done))
        }
        return plan.spread(done)
    }

    private static func name(_ language: Locale.Language) -> String {
        if language.languageCode == .chinese {
            return Locale.Language(identifier: language.maximalIdentifier).script == .hanTraditional
                ? "Traditional Chinese (繁體中文)" : "Simplified Chinese (简体中文)"
        }
        return Locale(identifier: "en").localizedString(forIdentifier: language.minimalIdentifier) ?? language.minimalIdentifier
    }
}
#endif

/// Finished translations, so a song heard again has them at once.
enum ClioLyricsTranslationFiles {
    private static let limit = 200
    private static let folder = URL.cachesDirectory.appending(path: "Translations", directoryHint: .isDirectory)

    private static func file(_ parts: [String]) -> URL {
        folder.appending(path: SHA256.hash(data: Data(parts.joined(separator: "\u{1f}").utf8)).prefix(16)
            .map { String(format: "%02x", $0) }.joined() + ".json")
    }

    static func read(_ parts: [String]) -> [Int: String]? {
        (try? Data(contentsOf: file(parts))).flatMap { try? JSONDecoder().decode([Int: String].self, from: $0) }
    }

    static func write(_ words: [Int: String], _ parts: [String]) {
        let manager = FileManager.default
        try? manager.createDirectory(at: folder, withIntermediateDirectories: true)
        try? JSONEncoder().encode(words).write(to: file(parts), options: .atomic)
        guard let files = try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]),
              files.count > limit else { return }
        func date(_ url: URL) -> Date { (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast }
        for old in files.sorted(by: { date($0) < date($1) }).prefix(files.count - limit) { try? manager.removeItem(at: old) }
    }
}
