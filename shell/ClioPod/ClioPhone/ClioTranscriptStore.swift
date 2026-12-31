import Foundation
import NanoOnWatchCore
import Network
import Observation
#if !os(tvOS)
import Translation
#endif

/// The transcript of the episode in Now Playing, for every place that shows it:
/// the cover's line, the transcript page and the watch. It starts with the
/// episode, not with the page, so the words are there when somebody looks.
@MainActor
@Observable
final class ClioTranscriptStore {
    static let shared = ClioTranscriptStore()

    /// The episode in Now Playing.
    private(set) var job: ClioTranscriptJob?
    /// An episode the watch plays by itself.
    @ObservationIgnored private var guest: ClioTranscriptJob?
    @ObservationIgnored private var guestPlace: (position: Double, asked: Date)?
    @ObservationIgnored private var guestTask: Task<Void, Never>?

    /// The transcript page is open, or the watch shows it: worth mobile data.
    @ObservationIgnored private var viewers = 0
    @ObservationIgnored private var watchLooked = Date.distantPast
    @ObservationIgnored private var onWiFi = false

    private init() {
        // Up to 1.0 single files lay in Caches.
        let old = (try? FileManager.default.contentsOfDirectory(at: .cachesDirectory, includingPropertiesForKeys: nil)) ?? []
        for url in old where url.lastPathComponent.hasPrefix("transcript-") { try? FileManager.default.removeItem(at: url) }
        Task { [weak self] in
            for await path in NWPathMonitor() {
                self?.onWiFi = path.status == .satisfied && !path.isExpensive && !path.isConstrained
            }
        }
    }

    func cues(for episodeID: String) -> [PodcastCue] {
        #if DEBUG
        if ClioDebug.transcriptDemo { return ClioDemoData.transcript }
        #endif
        return job?.episode.id == episodeID ? job?.cues ?? [] : []
    }

    // MARK: The episode in Now Playing

    func play(_ episode: PodcastEpisode?, show: String, player: PlayerPodcastPlayer) {
        guard job?.episode.id != episode?.id else { return }
        job?.stop()
        translation?.cancel()
        translation = nil
        languages = nil
        target = nil
        lines = [:]
        translations = [:]
        job = nil
        guard let episode, !episode.isVideo else { return }
        let job = ClioTranscriptJob(episode: episode, show: show, place: { [weak player] in
            guard let player, player.episode?.id == episode.id, let now = player.nowPlaying else { return nil }
            return .init(position: now.elapsed, playing: now.isPlaying)
        }, allowed: { [weak self, weak player] in
            guard let self else { return false }
            if viewers > 0 || watchLooked.timeIntervalSinceNow > -120 { return true }
            // On its own only while playing, on Wi-Fi, with power to spare.
            return onWiFi && player?.nowPlaying?.isPlaying == true && !ProcessInfo.processInfo.isLowPowerModeEnabled
        })
        self.job = job
        job.start()
        translation = Task { [weak self] in await self?.keepTranslating() }
    }

    func pageOpened() { viewers += 1 }
    func pageClosed() { viewers = max(0, viewers - 1) }

    // MARK: Translation

    /// What the words can be translated into; nil until there are enough of them.
    private(set) var languages: ClioTranslationLanguages?
    private(set) var target: Locale.Language?
    /// Line number → translation, for the lines there are.
    private(set) var translations: [Int: String] = [:]
    private(set) var translating = false
    /// By the line itself: numbers move when an earlier part is filled in.
    @ObservationIgnored private var lines: [String: String] = [:]
    @ObservationIgnored private var translation: Task<Void, Never>?
    @ObservationIgnored private var translationFailures = 0

    private static let wantsKey = "clioTranslateTranscript", targetKey = "clioTranslateTarget"
    /// The listener's choice, for this and the next episodes.
    private(set) var wantsTranslation = UserDefaults.standard.bool(forKey: ClioTranscriptStore.wantsKey)

    func setTranslation(_ on: Bool) {
        wantsTranslation = on
        translationFailures = 0
        UserDefaults.standard.set(on, forKey: Self.wantsKey)
        if !on { translating = false }
    }

    func setTarget(_ language: Locale.Language) {
        UserDefaults.standard.set(language.minimalIdentifier, forKey: Self.targetKey)
        guard target?.minimalIdentifier != language.minimalIdentifier else { return }
        target = language
        lines = [:]
        translations = [:]
        translationFailures = 0
    }

    /// The system has the language now (the page asked for it).
    func languagesChanged() async {
        guard let sample, let found = await ClioTranslationLanguages.find(for: sample) else { return }
        languages = found
    }

    private var sample: String? {
        guard let cues = job?.cues, cues.count >= 6 || job?.isPublished == true && !cues.isEmpty else { return nil }
        return cues.prefix(20).map(\.text).joined(separator: " ")
    }

    /// Translates what is about to be heard, then the rest, as the words come in.
    private func keepTranslating() async {
        while !Task.isCancelled {
            if languages == nil, let sample {
                languages = await ClioTranslationLanguages.find(for: sample)
                target = languages?.preferred(UserDefaults.standard.string(forKey: Self.targetKey) ?? "")
            }
            matchTranslations()
            if wantsTranslation, translationFailures < 3, let languages, let target, languages.isInstalled(target),
               let next = nextLines() {
                translating = translations.isEmpty
                do {
                    let texts = next.map { ClioNames.forTranslation($0, into: target.languageCode?.identifier ?? "") }
                    let out = try await ClioLineTranslator.translate(texts, from: languages.source, to: target)
                    guard !Task.isCancelled else { return }
                    if self.target?.minimalIdentifier == target.minimalIdentifier {
                        for (i, line) in out { lines[next[i]] = line }
                    }
                    translationFailures = 0
                } catch {
                    guard !Task.isCancelled else { return }
                    translationFailures += 1
                }
                matchTranslations()
                translating = false
                continue
            }
            try? await Task.sleep(for: .milliseconds(700))
        }
    }

    private func nextLines() -> [String]? {
        guard let job, let player = ClioRuntime.shared.playback.podcast.nowPlaying else { return nil }
        // The newest lines can still change.
        let settled = job.phase == .listening ? job.cues.dropLast(3) : job.cues[...]
        let now = settled.firstIndex { $0.end >= player.elapsed } ?? 0
        let order = settled[now...] + settled[..<now]
        let missing = order.lazy.map(\.text).filter { [lines] in lines[$0] == nil }.prefix(16)
        return missing.isEmpty ? nil : Array(missing)
    }

    private func matchTranslations() {
        guard let cues = job?.cues else { return }
        var found: [Int: String] = [:]
        if !lines.isEmpty { for (i, cue) in cues.enumerated() { found[i] = lines[cue.text] } }
        if found != translations { translations = found }
    }

    // MARK: The watch

    /// The watch shows the episode in Now Playing and has no words for it.
    func watchLooks() { watchLooked = .now }

    /// The words of the episode in Now Playing, with what is translated.
    func forWatch(_ episodeID: String) -> WatchRemoteTranscript? {
        let cues = cues(for: episodeID)
        guard !cues.isEmpty else { return nil }
        return WatchRemoteTranscript(episodeID: episodeID, cues: cues,
                                     translations: wantsTranslation && !translations.isEmpty ? translations : nil)
    }

    /// The watch plays `episode` by itself and has no words from `position` on:
    /// they are heard here and handed to `send` as they come.
    func serve(_ episode: PodcastEpisode, show: String, as watchID: String, position: Double,
               send: @escaping (WatchRemoteTranscript) -> Void) {
        guestPlace = (position, .now)
        if guest?.episode.id != episode.id {
            guest?.stop()
            guest = ClioTranscriptJob(episode: episode, show: show, place: { [weak self] in
                // The watch asks again as it goes on.
                guard let at = self?.guestPlace, Date.now.timeIntervalSince(at.asked) < 300 else { return nil }
                return .init(position: at.position, playing: true)
            }, allowed: { true })
            guest?.start()
        }
        guestTask?.cancel()
        guestTask = Task { [weak self] in
            var feed = WatchTranscriptFeed()
            for _ in 0..<120 {
                guard !Task.isCancelled, let guest = self?.guest, guest.episode.id == episode.id else { return }
                let all = WatchRemoteTranscript(episodeID: watchID, cues: guest.cues)
                let done = guest.isReady(at: position, ahead: WatchTranscriptFeed.ahead / 2)
                if all.reach(from: position) != nil || done, let part = feed.next(of: all, at: position) {
                    feed.sent(part)
                    send(part)
                }
                switch guest.phase {
                case .unavailable, .failed, .silent: return
                default: if done { return }
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}
