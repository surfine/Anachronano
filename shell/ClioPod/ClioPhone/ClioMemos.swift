import AVFoundation
import FoundationModels
import NanoOnWatchCore
import Speech

/// Voice memos with their words. Press, speak, let go: a moment later it is written.
/// The words are made and tidied on this iPhone, and what was said always stays.
@MainActor
@Observable
final class ClioMemos {
    enum Words: Equatable {
        case waiting, listening
        case heard(Text)
        /// This device or language has no recognizer, or it failed.
        case unavailable
    }

    nonisolated struct Text: Codable, Equatable {
        /// As it was said, line by line with its time.
        var cues: [PodcastCue]
        /// As it would have been written, or as the listener changed it.
        var tidy: String?
        /// The listener's own hand: never made again.
        var edited: Bool?

        var said: String { cues.map(\.text).reduce("", MemoTidy.join) }
        var best: String { tidy ?? said }
    }

    let store: ReceivedMemoStore
    let recorder: MemoRecorder
    private(set) var words: [String: Words] = [:]
    /// The memo that was just recorded: it opens by itself.
    var latest: String?
    /// Names the recognizer could not know: artists and songs of this library.
    @ObservationIgnored var names: () -> [String] = { [] }
    /// The words for the watch.
    @ObservationIgnored var onNotes: ([MemoNote]) -> Void = { _ in }
    @ObservationIgnored private var sent: [MemoNote] = []
    @ObservationIgnored private var work: Task<Void, Never>?

    init(store: ReceivedMemoStore) {
        self.store = store
        recorder = MemoRecorder(store: store)
        store.onReceived = { [weak self] in self?.open() }
    }

    private var folder: URL { store.folder.appending(path: ".words", directoryHint: .isDirectory) }
    private func file(_ id: String) -> URL { folder.appending(path: LibraryFiles.safe(id) + ".json") }

    func text(_ memo: ReceivedMemoStore.Memo) -> Text? {
        if case .heard(let text) = words[memo.id], !text.cues.isEmpty || text.tidy != nil { text } else { nil }
    }

    func title(_ memo: ReceivedMemoStore.Memo) -> String {
        if let title = memo.title { return title }
        if let text = text(memo) {
            let title = MemoTidy.title(text.best)
            if !title.isEmpty { return title }
        }
        return Self.name(memo.record.tag)
    }

    /// Every memo, or those that say `query` or were spoken over that song.
    func found(_ query: String) -> [ReceivedMemoStore.Memo] {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return store.memos }
        return store.memos.filter { memo in
            [title(memo), text(memo)?.best, text(memo)?.said, memo.heard].compactMap(\.self).contains { $0.localizedStandardContains(query) }
        }
    }

    // MARK: Words

    /// The words that are there already, then those that are missing.
    func open() {
        guard work == nil else { return }
        work = Task { [weak self] in
            await self?.listenToAll()
            self?.work = nil
        }
    }

    private func listenToAll() async {
        for memo in store.memos where words[memo.id] == nil {
            #if DEBUG
            if ClioDebug.isDemo { words[memo.id] = .heard(Self.demo(memo)); continue }
            #endif
            if let data = try? Data(contentsOf: file(memo.id)), let saved = try? JSONDecoder().decode(Text.self, from: data) {
                words[memo.id] = .heard(saved)
            } else {
                words[memo.id] = .waiting
            }
        }
        while let memo = store.memos.first(where: { (words[$0.id] ?? .waiting) == .waiting }), !Task.isCancelled {
            await listen(to: memo.id, language: nil)
        }
        sendNotes()
    }

    /// Again, in the language the listener chose.
    func listenAgain(to memo: ReceivedMemoStore.Memo, language: String) {
        words[memo.id] = .listening
        Task {
            await listen(to: memo.id, language: language)
            sendNotes()
        }
    }

    private func listen(to id: String, language: String?) async {
        words[id] = .listening
        await store.settle(id)
        guard let memo = store.memos.first(where: { $0.id == id }) else { return }
        do {
            // The languages of this iPhone, in the listener's order. A recognizer that hears
            // another language is unsure of nearly every word, so the surest one is right.
            let locales = language.map { [Locale(identifier: $0)] } ?? Self.languages
            var best: (cues: [PodcastCue], sure: Double)?
            for locale in locales {
                guard let heard = try await Self.hear(store.url(of: memo), locale: locale, names: Array(names().prefix(100))) else { continue }
                if best.map({ heard.sure > $0.sure + 0.05 }) ?? true { best = heard }
                if heard.sure >= 0.75, !heard.cues.isEmpty { break }
            }
            guard let best else {
                words[id] = .unavailable
                return
            }
            var text = Text(cues: best.cues)
            // Deleted while it was listened to.
            guard store.contains(memoID: id) else { return }
            words[id] = .heard(text)
            save(text, id)
            store.lock(id)
            let tidy = await Self.tidy(text)
            guard store.contains(memoID: id), case .heard(let now) = words[id], now == text, tidy != text.said else { return }
            text.tidy = tidy
            words[id] = .heard(text)
            save(text, id)
        } catch {
            words[id] = .unavailable
        }
    }

    private func save(_ text: Text, _ id: String) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? JSONEncoder().encode(text).write(to: file(id), options: [.atomic, .completeFileProtectionUnlessOpen])
    }

    func edit(_ id: String, to new: String) {
        guard case .heard(var text) = words[id] else { return }
        text.tidy = new
        text.edited = true
        words[id] = .heard(text)
        save(text, id)
        sendNotes()
    }

    private static var languages: [Locale] {
        var seen = Set<String>()
        return Locale.preferredLanguages.map(Locale.init(identifier:))
            .filter { seen.insert($0.language.minimalIdentifier).inserted }.prefix(3).map(\.self)
    }

    @concurrent private static func hear(_ url: URL, locale: Locale, names: [String]) async throws -> (cues: [PodcastCue], sure: Double)? {
        guard SpeechTranscriber.isAvailable, let locale = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else { return nil }
        let module = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [],
                                       attributeOptions: [.audioTimeRange, .transcriptionConfidence])
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
            try await request.downloadAndInstall()
        }
        let analyzer = SpeechAnalyzer(modules: [module])
        if !names.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = names
            try? await analyzer.setContext(context)
        }
        let sound = try AVAudioFile(forReading: url)
        async let heard = {
            var lines = ClioTranscriptAssembler(notes: []), sure = 0.0, count = 0.0
            for try await result in module.results {
                let tokens = ClioTranscriptJob.tokens(result.text, in: result.range)
                for token in tokens { if let c = token.confidence { sure += c; count += 1 } }
                lines.append(tokens)
            }
            return (lines.cues, count > 0 ? sure / count : 0)
        }()
        if let end = try await analyzer.analyzeSequence(from: sound) {
            try await analyzer.finalizeAndFinish(through: end)
        } else {
            await analyzer.cancelAndFinishNow()
        }
        return try await heard
    }

    // MARK: Tidying

    /// The speaker's own words are to be cleaned, not judged.
    private nonisolated static var model: SystemLanguageModel { SystemLanguageModel(guardrails: .permissiveContentTransformations) }

    @concurrent private static func tidy(_ text: Text) async -> String {
        let said = text.said
        let model = model
        guard MemoTidy.isWorthwhile(said), model.isAvailable else { return MemoTidy.light(said) }
        var out: [String] = []
        for piece in MemoTidy.pieces(text.cues.map(\.text)) {
            let session = LanguageModelSession(model: model, instructions: MemoTidy.instructions)
            let reply = try? await session.respond(to: MemoTidy.prompt(piece), options: GenerationOptions(temperature: 0.1)).content
            let clean = reply?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            // What was not said does not get in.
            out.append(MemoTidy.accepts(clean, for: piece) ? clean : MemoTidy.light(piece))
        }
        return out.joined(separator: "\n\n")
    }

    // MARK: The watch

    func sendNotes() {
        let notes = store.memos.lazy.compactMap { [self] memo in
            text(memo).map { MemoNote(id: memo.id, date: memo.record.date, text: memo.title.map { $0 + "\n" } ?? "" + $0.best) }
        }.prefix(MemoNote.shown)
        guard Array(notes) != sent else { return }
        sent = Array(notes)
        onNotes(sent)
    }

    func delete(_ memo: ReceivedMemoStore.Memo) {
        store.delete(memo)
        words[memo.id] = nil
        try? FileManager.default.removeItem(at: file(memo.id))
        sendNotes()
    }

    static func name(_ tag: VoiceMemoTag) -> String {
        switch tag {
        case .memo: String(localized: "memo")
        case .podcast: String(localized: "podcast")
        case .interview: String(localized: "interview")
        case .lecture: String(localized: "lecture")
        case .idea: String(localized: "idea")
        case .meeting: String(localized: "meeting")
        case .presentation: String(localized: "presentation")
        }
    }

    #if DEBUG
    private static func demo(_ memo: ReceivedMemoStore.Memo) -> Text {
        let hans = Bundle.main.preferredLocalizations.first == "zh-Hans"
        let (lines, tidy): ([String], String?) = switch memo.record.tag {
        case .idea where hans: (["嗯第二段主歌", "从正拍不对从反拍进来", "先哼慢一点", "再让鼓跟上"], "第二段主歌从反拍进来。先哼慢一点，再让鼓跟上。")
        case .meeting where hans: (["嗯记得星期四", "不对星期五之前", "把封面的颜色定下来", "那个蓝的那张先留着"], "记得星期五之前把封面的颜色定下来。蓝的那张先留着。")
        case .idea: (["Um the second verse should start", "on the on beat no on the off beat.", "Hum it slower then uh", "let the drums find it."],
                     "The second verse should start on the off beat. Hum it slower, then let the drums find it.")
        case .meeting: (["嗯記得星期四", "不對星期五之前", "把封面的顏色定下來", "那個藍的那張先留著"], "記得星期五之前把封面的顏色定下來。藍的那張先留著。")
        default: ([], nil)
        }
        return Text(cues: lines.enumerated().map { PodcastCue(start: Double($0.offset) * 1.6, end: Double($0.offset + 1) * 1.6, text: $0.element) },
                    tidy: tidy)
    }
    #endif
}
