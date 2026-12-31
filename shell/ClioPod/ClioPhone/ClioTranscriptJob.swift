import AVFoundation
import CryptoKit
import NanoOnWatchCore
import Speech

/// The words of one episode, made while it is listened to.
///
/// Few people hear an episode to its end, so this keeps about ten minutes ahead
/// of the listener and stops there; it goes on as they do, and starts afresh
/// wherever they jump to. What was heard is kept, so an episode opens with its
/// words the next time.
@MainActor
@Observable
final class ClioTranscriptJob {
    enum Phase: Equatable {
        /// Nothing under way.
        case idle
        case loading
        /// The language's speech model is on its way.
        case preparing
        case listening
        case unavailable
        case silent
        case failed(String)
    }

    /// Where the listener is, and whether they are listening.
    struct Place { var position: Double; var playing: Bool }

    let episode: PodcastEpisode
    private(set) var cues: [PodcastCue] = []
    private(set) var phase: Phase = .idle
    /// The publisher's own words: nothing to listen to here.
    private(set) var isPublished = false
    /// Changes with every new or corrected line.
    private(set) var revision = 0

    @ObservationIgnored private let notes: [String]
    /// The episode's own address, or a copy on this iPhone.
    @ObservationIgnored private let audioURL: URL
    @ObservationIgnored private let place: () -> Place?
    @ObservationIgnored private let allowed: () -> Bool
    @ObservationIgnored private(set) var spans = TranscriptSpans()
    @ObservationIgnored private var locale: String
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var savedAt = Date.distantPast

    /// Keeps this much ahead, and goes on when less than half is left.
    static let ahead = 600.0

    init(episode: PodcastEpisode, show: String, audio: URL? = nil, place: @escaping () -> Place?, allowed: @escaping () -> Bool) {
        self.episode = episode
        audioURL = audio ?? episode.enclosureURL
        notes = [episode.title, show, episode.summary] + episode.chapters.map(\.title)
        locale = episode.language ?? Locale.current.identifier
        self.place = place
        self.allowed = allowed
    }

    func start() {
        guard work == nil else { return }
        work = Task { [weak self] in
            await self?.load()
            while !Task.isCancelled {
                guard let self else { return }
                await step()
                try? await Task.sleep(for: .milliseconds(400))
            }
        }
    }

    func stop() {
        work?.cancel()
        work = nil
        if phase == .listening || phase == .preparing || phase == .loading { phase = .idle }
        save()
    }

    /// Again from here, in the language the listener chose (nil: as it is).
    func restart(language: String?) {
        stop()
        if let language { locale = language }
        spans = TranscriptSpans()
        isPublished = false
        publish()
        phase = .idle
        work = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await step()
                try? await Task.sleep(for: .milliseconds(400))
            }
        }
    }

    /// The words are there from `position` for a while.
    func isReady(at position: Double, ahead: Double = 60) -> Bool {
        spans.resumePoint(at: position, ahead: ahead) == nil
    }

    // MARK: Words that exist already

    private func load() async {
        phase = .loading
        if let saved = await ClioTranscriptFiles.read(episode.id) {
            spans = saved.spans
            isPublished = saved.published
            if let language = saved.language { locale = language }
            publish()
        }
        guard !isPublished else { phase = .idle; return }
        for url in episode.transcriptURLs ?? [] {
            let parsed = await Self.fetch(url)
            guard !Task.isCancelled else { return }
            guard !parsed.isEmpty else { continue }
            spans = TranscriptSpans(whole: ClioTranscriptFormatter.splitIntoSentences(parsed))
            isPublished = true
            publish()
            save()
            break
        }
        if phase == .loading { phase = .idle }
    }

    @concurrent static func fetch(_ url: URL) async -> [PodcastCue] {
        do {
            let (file, response) = try await URLSession.shared.download(for: URLRequest(url: url, timeoutInterval: 15))
            defer { try? FileManager.default.removeItem(at: file) }
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 8_000_000 else { return [] }
            return PodcastTranscript.parse(try Data(contentsOf: file))
        } catch { return [] }
    }

    private func publish() {
        cues = spans.cues
        revision += 1
    }

    private func save() {
        guard !spans.isEmpty else { return }
        savedAt = .now
        let saved = ClioTranscriptFiles.Saved(spans: spans, published: isPublished, language: locale)
        let id = episode.id
        Task.detached(priority: .utility) { ClioTranscriptFiles.write(saved, for: id) }
    }

    // MARK: Listening

    private func step() async {
        // After an error or an unknown language only the listener starts it again.
        switch phase {
        case .idle, .silent: break
        default: return
        }
        guard !isPublished, allowed(), let now = place(),
              let from = spans.resumePoint(at: now.position, ahead: Self.ahead / 2) else { return }
        do {
            try await listen(from: from)
            if phase != .unavailable { phase = cues.isEmpty && spans.reachedEnd ? .silent : .idle }
        } catch is CancellationError {
            if phase == .listening || phase == .preparing { phase = .idle }
        } catch {
            guard !Task.isCancelled else { return }
            // Offline for a moment: what is there stays, and it tries again.
            if (error as? URLError) != nil, !cues.isEmpty {
                phase = .idle
                try? await Task.sleep(for: .seconds(15))
            } else {
                phase = .failed(error.clioText)
            }
        }
        save()
    }

    private func listen(from: Double) async throws {
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: locale)) else {
            phase = .unavailable
            return
        }
        // How sure the recognizer is tells a misheard name from a word (`ClioNames`).
        let module = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [],
                                       attributeOptions: [.audioTimeRange, .transcriptionConfidence])
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
            phase = .preparing
            try await request.downloadAndInstall()
        }
        try Task.checkCancellation()
        phase = .listening
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
            phase = .unavailable
            return
        }
        let audio = ClioEpisodeAudio(url: audioURL)
        defer { audio.cancel() }
        let start = try await audio.open(at: from, format: format)
        let stop = spans.nextStart(after: start + 1) ?? .greatestFiniteMagnitude

        let analyzer = SpeechAnalyzer(modules: [module])
        let (inputs, feed) = AsyncStream.makeStream(of: AnalyzerInput.self)
        let hearing = Hearing(end: start)
        try await withTaskCancellationHandler {
            try await analyzer.start(inputSequence: inputs)
            let feeding = Task { @MainActor [weak self] in
                defer { feed.finish() }
                do {
                    try await self?.feed(audio, into: feed, from: start, to: stop, format: format, hearing: hearing)
                    feed.finish()
                    if hearing.left {
                        // What waits to be heard is of no use any more.
                        await analyzer.cancelAndFinishNow()
                    } else {
                        try await analyzer.finalizeAndFinishThroughEndOfInput()
                    }
                } catch {
                    hearing.error = error
                    await analyzer.cancelAndFinishNow()
                }
            }
            defer { feeding.cancel() }
            let lines = Lines(notes: notes)
            var shown = Date.distantPast, cues: [PodcastCue] = []
            do {
                for try await result in module.results {
                    try Task.checkCancellation()
                    cues = await lines.append(result.text, in: result.range)
                    let end = result.range.end.seconds
                    guard end.isFinite, end > start else { continue }
                    spans.put(cues, from: start, to: end)
                    // The recognizer is far ahead of the reader: a few times a second will do.
                    if end - start < 60 || Date.now.timeIntervalSince(shown) > 0.5 { shown = .now; publish() }
                    if Date.now.timeIntervalSince(savedAt) > 60 { save() }
                }
            } catch where !hearing.left {
                throw hearing.error ?? error
            } catch {}
            if let error = hearing.error { throw error }
            try Task.checkCancellation()
            guard !hearing.left else { publish(); return }
            // Silence and music have no results, but they were heard.
            spans.put(cues, from: start, to: max(hearing.end, start + 0.1), atEnd: hearing.reachedEnd)
            publish()
        } onCancel: {
            audio.cancel()
            Task { await analyzer.cancelAndFinishNow() }
        }
    }

    /// Puts the words into lines, away from the main thread.
    private actor Lines {
        var assembler: ClioTranscriptAssembler
        init(notes: [String]) { assembler = ClioTranscriptAssembler(notes: notes) }
        func append(_ text: AttributedString, in range: CMTimeRange) -> [PodcastCue] {
            assembler.append(ClioTranscriptJob.tokens(text, in: range))
            return assembler.cues
        }
    }

    /// How far the sound has been handed over.
    @MainActor private final class Hearing {
        var end: Double
        var reachedEnd = false
        /// The listener jumped away from this stretch.
        var left = false
        var error: Error?
        init(end: Double) { self.end = end }
    }

    private func feed(_ audio: ClioEpisodeAudio, into feed: AsyncStream<AnalyzerInput>.Continuation,
                      from start: Double, to stop: Double, format: AVAudioFormat, hearing: Hearing) async throws {
        var first = true
        var waiting = 0
        var full = false
        while hearing.end < stop {
            try Task.checkCancellation()
            // Jumped away: this stretch ends here and another starts there.
            guard let now = place(), now.position > start - 30, now.position < hearing.end + 30 else {
                hearing.left = true
                return
            }
            let left = hearing.end - now.position
            // In bursts, so the phone can rest in between.
            full = full ? left > Self.ahead / 2 : left >= Self.ahead
            if full || !allowed() {
                waiting += 1
                // Paused for a while: let go of the model.
                if waiting > (now.playing ? 2000 : 200) || !allowed() { return }
                try await Task.sleep(for: .milliseconds(300))
                continue
            }
            waiting = 0
            // The first words soon, then larger bites.
            guard let sound = try await audio.read(seconds: hearing.end - start < 20 ? 2 : 10) else {
                hearing.reachedEnd = true
                return
            }
            let length = Double(sound.frameLength) / format.sampleRate
            nonisolated(unsafe) let buffer = sound
            feed.yield(first ? AnalyzerInput(buffer: buffer, bufferStartTime: CMTime(seconds: start, preferredTimescale: CMTimeScale(format.sampleRate)))
                       : AnalyzerInput(buffer: buffer))
            first = false
            hearing.end += length
        }
    }

    /// The recognizer's words with their times. Marks may come without one.
    nonisolated static func tokens(_ text: AttributedString, in range: CMTimeRange) -> [ClioSpeechToken] {
        var at = range.start.seconds
        guard at.isFinite else { return [] }
        return text.runs.map { run in
            let time = run.audioTimeRange
            let start = time.map(\.start.seconds).flatMap { $0.isFinite ? $0 : nil } ?? at
            let end = max(start, time.map(\.end.seconds).flatMap { $0.isFinite ? $0 : nil } ?? start)
            at = end
            return ClioSpeechToken(text: String(text[run.range].characters), start: start, end: end,
                                   confidence: run.transcriptionConfidence)
        }
    }
}

/// Transcripts heard before. Text only, so the newest forty take a few megabytes;
/// they are in Caches, where the system may clear them.
nonisolated enum ClioTranscriptFiles {
    struct Saved: Codable, Sendable {
        var spans: TranscriptSpans
        var published: Bool
        var language: String?
    }

    private static let limit = 40
    private static var folder: URL { .cachesDirectory.appending(path: "Transcripts", directoryHint: .isDirectory) }

    private static func file(_ id: String) -> URL {
        let name = SHA256.hash(data: Data(id.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return folder.appending(path: name + ".json")
    }

    @concurrent static func read(_ id: String) async -> Saved? {
        let url = file(id)
        guard let data = try? Data(contentsOf: url),
              let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return nil }
        // Used again: among the last to go.
        try? FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: url.path)
        return saved
    }

    static func write(_ saved: Saved, for id: String) {
        let manager = FileManager.default
        try? manager.createDirectory(at: folder, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(saved) else { return }
        try? data.write(to: file(id), options: .atomic)
        guard let files = try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]),
              files.count > limit else { return }
        func date(_ url: URL) -> Date { (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast }
        for old in files.sorted(by: { date($0) < date($1) }).prefix(files.count - limit) { try? manager.removeItem(at: old) }
    }
}
