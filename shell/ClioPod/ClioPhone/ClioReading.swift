import NanoOnWatchCore
import SwiftUI
import Translation

// What Lyrics and Transcript share: the tools at the top right, the search
// field, how lines dim around the one being heard, and translation. They are
// the same page of Now Playing for a song and for an episode, so they look
// and behave the same; only the type size and what a line is differ.

/// Where the line being heard sits, how lines are spaced and how they dim.
enum ClioReadingLayout {
    static let anchor = UnitPoint(x: 0, y: 0.3)
    static let spacing: CGFloat = 18
    static let topRoom: CGFloat = 0.12
    static let bottomRoom: CGFloat = 0.55

    static func opacity(_ index: Int, current: Int) -> Double {
        if index == current { return 1 }
        let distance = current < 0 ? index + 1 : abs(index - current)
        return index < current ? 0.55 : max(0.45, 0.85 - Double(distance - 1) * 0.1)
    }
}

/// Puts the line being heard in its place when the page opens or changes size.
/// The rows are lazy, so a jump to a far line lands on guessed heights and can
/// miss; on a last line nothing would ask again. This looks where the line
/// really is and asks until it is there.
struct ClioReadingLanding: ViewModifier {
    let size: CGSize
    /// The top of the current line in the scroll view; nil while it is not drawn.
    let lineY: CGFloat?
    let wanted: () -> Bool
    let scroll: () -> Void
    @State private var y: CGFloat?

    func body(content: Content) -> some View {
        content
            .onChange(of: lineY, initial: true) { _, now in y = now }
            .task(id: size) {
                var inPlace = 0
                for _ in 0..<12 {
                    try? await Task.sleep(for: .milliseconds(100))
                    guard !Task.isCancelled, wanted() else { return }
                    if let y, y > size.height * 0.05, y < size.height * 0.45 {
                        // Twice in a row: the heights around it may still settle.
                        inPlace += 1
                        if inPlace == 2 { return }
                    } else {
                        inPlace = 0
                        scroll()
                    }
                }
            }
    }
}

extension View {
    /// Reports where the current line is, for `ClioReadingLanding`.
    func clioReportsLine(_ isCurrent: Bool, to y: Binding<CGFloat?>) -> some View {
        onGeometryChange(for: CGFloat?.self) { geo in
            isCurrent ? geo.frame(in: .scrollView).minY.rounded() : nil
        } action: { now in
            if let now { y.wrappedValue = now }
        }
        .onDisappear { if isCurrent { y.wrappedValue = nil } }
    }
}

/// `search   translation → EN ⌄`
struct ClioReadingTools: View {
    let languages: ClioTranslationLanguages?
    let target: Locale.Language?
    let translating: Bool
    let showing: Bool
    let onSearch: () -> Void
    let onToggle: () -> Void
    let onChoose: (Locale.Language) -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Button(action: onSearch) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12, weight: .medium))
                    Text(String(localized: "search"))
                        .font(ClioType.secondary15())
                        .underline(true, color: .white.opacity(0.4))
                }
                .clioOnLight(.glow)
                .frame(minHeight: 44)
                .contentShape(.rect)
            }
            .buttonStyle(ClioPressFade())
            if let languages, let target {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    // As wide as its longer word, so "search" stays put when it changes.
                    ZStack(alignment: .trailing) {
                        ClioTextToggle(title: String(localized: "Translating…")) {}
                            .hidden()
                            .accessibilityHidden(true)
                        ClioTextToggle(title: translating ? String(localized: "Translating…")
                                        : String(localized: "translation"),
                                       active: showing, action: onToggle)
                    }
                    if languages.targets.count > 1 {
                        ClioTranslationTargetMenu(languages: languages, target: target, active: showing, onChoose: onChoose)
                    }
                }
                .disabled(translating)
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .frame(height: 36)
    }
}

/// `→ EN ⌄`: the language to translate into.
struct ClioTranslationTargetMenu: View {
    let languages: ClioTranslationLanguages
    let target: Locale.Language
    let active: Bool
    let onChoose: (Locale.Language) -> Void

    var body: some View {
        Menu {
            ForEach(languages.targets, id: \.minimalIdentifier) { language in
                Button { onChoose(language) } label: {
                    if language.minimalIdentifier == target.minimalIdentifier {
                        Label(ClioTranslationLanguages.name(language), systemImage: "checkmark")
                    } else {
                        Text(ClioTranslationLanguages.name(language))
                    }
                }
            }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text("→ \(ClioTranslationLanguages.shortName(target))")
                    .font(ClioType.secondary15())
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .baselineOffset(1)
            }
            .clioOnLight(active ? .focus : .glow)
            .fixedSize()
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
    }
}

/// The search field that takes the tools' place. Its cross clears and closes.
struct ClioReadingSearch: View {
    let placeholder: String
    @Binding var query: String
    var focus: FocusState<Bool>.Binding
    let onClose: () -> Void

    var body: some View {
        ClioFieldShell(onClear: onClose) {
            TextField("", text: $query, prompt: Text(placeholder).foregroundStyle(.white.opacity(0.55)))
                .font(ClioType.body17())
                #if !os(macOS)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled()
                .submitLabel(.search)
                .foregroundStyle(.white)
                .tint(.white)
                .focused(focus)
        }
    }
}

// MARK: - Translation

/// What a text can be translated into on this device.
struct ClioTranslationLanguages {
    let source: Locale.Language
    let targets: [Locale.Language]
    /// Targets whose languages are already on the device. Only these start by
    /// themselves: any other makes the system ask to download a language, and
    /// that question may only follow a tap, never a new song.
    let installed: Set<String>

    /// The person's own languages first, then the common ones.
    static func find(for text: String) async -> ClioTranslationLanguages? {
        #if os(tvOS)
        // Apple TV has no system translator.
        return nil
        #else
        guard let detected = ClioLanguageDetector.detect(text) else { return nil }
        let source = Locale.Language(identifier: detected)
        let raw = Locale.preferredLanguages.map { Locale.Language(identifier: $0) }
            + ["zh-Hans", "zh-Hant", "en", "ja"].map { Locale.Language(identifier: $0) }
        var seen = Set<String>()
        var targets: [Locale.Language] = []
        var installed = Set<String>()
        // The better of the system's two translators, where the device has it.
        let availability: LanguageAvailability
        if #available(iOS 26.4, *) {
            availability = LanguageAvailability(preferredStrategy: .highFidelity)
        } else {
            availability = LanguageAvailability()
        }
        for language in raw where language.languageCode != source.languageCode {
            let target = canonical(language)
            guard seen.insert(target.minimalIdentifier).inserted else { continue }
            let status = await availability.status(from: source, to: target)
            if Task.isCancelled { return nil }
            if status != .unsupported { targets.append(target) }
            if status == .installed { installed.insert(target.minimalIdentifier) }
        }
        guard !targets.isEmpty else { return nil }
        return ClioTranslationLanguages(source: source, targets: targets, installed: installed)
        #endif
    }

    /// The language chosen before, else one that is on the device, else the first.
    func preferred(_ id: String) -> Locale.Language {
        targets.first { $0.minimalIdentifier == id }
            ?? targets.first(where: isInstalled)
            ?? targets[0]
    }

    func isInstalled(_ language: Locale.Language) -> Bool { installed.contains(language.minimalIdentifier) }

    private static func isTraditional(_ language: Locale.Language) -> Bool {
        language.languageCode == .chinese && Locale.Language(identifier: language.maximalIdentifier).script == .hanTraditional
    }

    private static func canonical(_ language: Locale.Language) -> Locale.Language {
        if language.languageCode == .chinese {
            return Locale.Language(identifier: isTraditional(language) ? "zh-Hant" : "zh-Hans")
        }
        return language.languageCode.map { Locale.Language(identifier: $0.identifier) } ?? language
    }

    /// Every language by its own name, as in the system's language lists.
    static func shortName(_ language: Locale.Language) -> String {
        if language.languageCode == .chinese { return isTraditional(language) ? "繁" : "简" }
        let code = (language.languageCode?.identifier ?? language.minimalIdentifier).lowercased()
        switch code {
        case "ja": return "日"
        case "ko": return "한"
        default: return code.uppercased()
        }
    }

    static func name(_ language: Locale.Language) -> String {
        if language.languageCode == .chinese { return isTraditional(language) ? "繁體中文" : "简体中文" }
        let id = language.minimalIdentifier
        return Locale(identifier: id).localizedString(forIdentifier: id) ?? id
    }
}

#if os(tvOS)
/// Apple TV has no system translator: the phone's translation is not offered there.
nonisolated enum ClioLineTranslator {
    @concurrent static func translate(_ lines: [String], from source: Locale.Language, to target: Locale.Language) async throws -> [Int: String] { [:] }
    static func wasDeclined(_ error: any Error) -> Bool { false }
}
#else
nonisolated enum ClioLineTranslator {
    /// The same without a page on screen; both languages have to be on the device.
    @concurrent static func translate(_ lines: [String], from source: Locale.Language, to target: Locale.Language) async throws -> [Int: String] {
        let session: TranslationSession
        if #available(iOS 26.4, *) {
            session = TranslationSession(installedSource: source, target: target, preferredStrategy: .highFidelity)
        } else {
            session = TranslationSession(installedSource: source, target: target)
        }
        return try await translate(lines, from: source, with: session)
    }

    /// Translates lines in stanza-sized batches, so each is rendered with its
    /// context (a lone "Right" in Come Together is not the legal term). When
    /// the model merges or splits a batch's lines, that batch goes line by line.
    static func translate(_ lines: [String], from source: Locale.Language?,
                          with session: TranslationSession) async throws -> [Int: String] {
        let simplified = source?.minimalIdentifier.lowercased().contains("hant") != true
        let lines = lines.map { ClioBopomofo.plain($0, simplified: simplified) }
        let batches = ClioTranslationChunker.batches(for: lines)
        guard !batches.isEmpty else { return [:] }
        try await session.prepareTranslation()
        let responses = try await session.translations(from: batches.enumerated().map { i, batch in
            TranslationSession.Request(sourceText: batch.sourceText, clientIdentifier: "\(i)")
        })
        try Task.checkCancellation()
        var out: [Int: String] = [:]
        var single: [String: ClioTranslationChunker.LineRequest] = [:]
        for (i, batch) in batches.enumerated() {
            if let response = responses.first(where: { $0.clientIdentifier == "\(i)" }),
               let mapped = ClioTranslationChunker.split(response.targetText, for: batch) {
                out.merge(mapped) { _, new in new }
            } else {
                for request in ClioTranslationChunker.fallbackRequests(for: batch, allLines: lines) {
                    single["\(request.index)"] = request
                }
            }
        }
        if !single.isEmpty {
            let responses = try await session.translations(from: single.map {
                TranslationSession.Request(sourceText: $0.value.sourceText, clientIdentifier: $0.key)
            })
            for response in responses {
                guard let id = response.clientIdentifier, let request = single[id] else { continue }
                out[request.index] = ClioTranslationChunker.extractLine(response.targetText, contextLines: request.contextLines)
            }
        }
        try Task.checkCancellation()
        guard out.count == batches.reduce(0, { $0 + $1.indices.count }) else { throw CocoaError(.coderInvalidValue) }
        if let target = session.targetLanguage {
            for i in out.keys { if let cry = LyricsCries.translate(lines[i], from: source, to: target) { out[i] = cry } }
        }
        return out
    }

    /// The person closed the system's download question: that was an answer, not a failure.
    static func wasDeclined(_ error: any Error) -> Bool {
        error is CancellationError || (error as? CocoaError)?.code == .userCancelled
    }
}
#endif
