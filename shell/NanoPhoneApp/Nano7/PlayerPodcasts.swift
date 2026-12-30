import AVFoundation
import Foundation
import NanoOnWatchCore
import Observation
import os

// Podcasts (docs/NANO7-PHONE-SKIN.md「影片、Podcast、照片：基礎層」): subscriptions made in
// the app (Apple's public iTunes Search API, or an OPML file from another app), episodes
// from each feed, states and positions on this iPhone only. The episodes stream; they
// are not downloaded. The firmware-faithful screens plug in at `Nano7PodcastRoute`.

@MainActor
@Observable
final class PlayerPodcastModel {
    static let shared = PlayerPodcastModel()
    static let log = Logger(subsystem: AppIdentity.logSubsystem, category: "podcasts")

    private(set) var library = PodcastLibrary()
    private(set) var refreshing = false
    private(set) var searchResults: [PodcastSearchResult] = []
    private(set) var searchError: String?
    private(set) var lastMessage: String?
    let file: URL
    @ObservationIgnored private var throttle = RequestThrottle()
    /// No cookies, no cache, no credentials: requests carry only what the URL says.
    @ObservationIgnored private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieAcceptPolicy = .never
        c.httpShouldSetCookies = false
        c.urlCache = nil
        c.httpAdditionalHeaders = ["User-Agent": ITunesPodcastSearch.userAgent]
        c.timeoutIntervalForRequest = 20
        return URLSession(configuration: c)
    }()

    init(file: URL = URL.applicationSupportDirectory.appending(path: "Podcasts/library.json")) {
        self.file = file
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let d = try? Data(contentsOf: file), let lib = try? JSONDecoder().decode(PodcastLibrary.self, from: d) {
            library = AudiobookShelf.atHome(lib)
        }
    }

    private func save() {
        do {
            try JSONEncoder().encode(library).write(to: file, options: .atomic)
        } catch {
            Self.log.error("save failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    #if DEBUG
    /// Screenshot stand-in subscriptions. Debug only, only when the launch
    /// arguments ask for the demo and the real library is empty.
    func seedClioDemoIfNeeded() {
        guard library.isEmpty else { return }
        let now = Date()
        func ep(_ id: String, _ title: String, _ minutes: Int, _ n: Int) -> PodcastEpisode {
            PodcastEpisode(id: id, title: title, summary: "", published: now.addingTimeInterval(-Double(n) * 86_400),
                           duration: Double(minutes * 60),
                           // `-clioPodcastAudio http://127.0.0.1:…/talk.mp3`: something to hear.
                           enclosureURL: UserDefaults.standard.string(forKey: "clioPodcastAudio").flatMap(URL.init(string:))
                               ?? URL(string: "https://example.invalid/\(id).mp3")!,
                           episodeNumber: n)
        }
        let one = PodcastSubscription(
            feedURL: URL(string: "https://example.invalid/clio-one.xml")!, title: "The Quiet Hour", author: "Studio Clio",
            episodes: [ep("q1", "A room with one chair", 42, 1), ep("q2", "Slow morning", 38, 2), ep("q3", "The long way home", 51, 3)])
        let two = PodcastSubscription(
            feedURL: URL(string: "https://example.invalid/clio-two.xml")!, title: "城市散步", author: "巷口電台",
            episodes: [ep("c1", "從車站走到河邊", 34, 1), ep("c2", "夜裡的市場", 29, 2)])
        library = PodcastLibrary(subscriptions: [one, two])
    }
    #endif

    // MARK: Search and subscribe

    /// The storefront from the iPhone's region (search results differ per country).
    func search(_ term: String) async {
        guard let req = ITunesPodcastSearch.request(term: term, country: Locale.current.region?.identifier) else {
            searchResults = []
            return
        }
        let wait = throttle.admit(at: ProcessInfo.processInfo.systemUptime)
        guard wait == 0 else {
            searchError = AppText.podcastSearchTooFrequent(Int(wait.rounded(.up)))
            return
        }
        do {
            let (data, response) = try await session.data(for: req)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            searchResults = try ITunesPodcastSearch.parse(data)
            searchError = nil
        } catch {
            searchError = error.clioText
        }
    }

    func isSubscribed(_ r: PodcastSearchResult) -> Bool { library.contains(feedURL: r.feedURL) }

    func subscribe(_ r: PodcastSearchResult) async {
        guard library.subscribe(PodcastSubscription(feedURL: r.feedURL, title: r.title, author: r.author,
                                                    artworkURL: r.artworkURL)) else { return }
        save()
        await refresh(id: r.feedURL.absoluteString, manual: true)
    }

    func addBook(_ book: PodcastSubscription) {
        library.add(book: book)
        save()
    }

    func unsubscribe(_ id: String) {
        library.unsubscribe(id)
        save()
    }

    /// Subscribes to a feed suggested by the Apple Watch: adds it (or refreshes
    /// the existing one) and returns once the first fetch finished.
    func subscribeFromWatch(feedURL: URL, title: String, author: String, artworkURL: URL?) async {
        if library.subscribe(PodcastSubscription(feedURL: feedURL, title: title, author: author,
                                                 artworkURL: artworkURL)) {
            save()
        }
        await refresh(id: feedURL.absoluteString, manual: true)
    }

    /// OPML from the Files app (another podcast app's export).
    func importOPML(_ url: URL) async {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let feeds = try OPMLParser.parse(try Data(contentsOf: url))
            let added = library.add(feeds)
            save()
            lastMessage = AppText.podcastOPMLImported(added.count, feeds.count)
            await refreshAll(manual: true)
        } catch {
            lastMessage = AppText.podcastOPMLInvalid()
        }
    }

    // MARK: Refresh

    /// On opening Podcasts and on pull (`FeedRefreshPolicy`): due feeds, four at a time.
    func refreshAll(manual: Bool) async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        let now = Date()
        let due = library.sorted.filter { FeedRefreshPolicy.isDue($0.refresh, now: now, manual: manual) }.map(\.id)
        var i = 0
        while i < due.count {
            let batch = due[i..<min(due.count, i + FeedRefreshPolicy.maxConcurrent)]
            await withTaskGroup(of: Void.self) { g in
                for id in batch { g.addTask { await self.refresh(id: id, manual: manual) } }
            }
            i += FeedRefreshPolicy.maxConcurrent
        }
    }

    func refresh(id: String, manual: Bool) async {
        guard let s = library.subscription(id) else { return }
        var req = URLRequest(url: s.feedURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        for (k, v) in FeedRefreshPolicy.headers(s.refresh) { req.setValue(v, forHTTPHeaderField: k) }
        let outcome: FeedRefreshPolicy.Outcome
        var feed: PodcastFeed?
        do {
            let (data, response) = try await session.data(for: req)
            let http = response as? HTTPURLResponse
            switch http?.statusCode {
            case 304?: outcome = .notModified
            case 200?:
                feed = try PodcastFeedParser.parse(data)
                outcome = .updated(etag: http?.value(forHTTPHeaderField: "ETag"),
                                   lastModified: http?.value(forHTTPHeaderField: "Last-Modified"))
            default: outcome = .failed
            }
        } catch {
            Self.log.error("refresh failed: \(error.localizedDescription, privacy: .public)")
            outcome = .failed
        }
        library.update(id) { sub in
            if let feed { sub.apply(feed) }
            FeedRefreshPolicy.record(outcome, into: &sub.refresh, at: Date())
        }
        save()
    }

    // MARK: Episode state

    func state(_ episode: String, in id: String) -> EpisodeState {
        library.subscription(id)?.state(of: episode) ?? .unplayed
    }

    func record(position: TimeInterval, duration: TimeInterval?, episode: String, in id: String) {
        let next = EpisodeProgress.state(position: position, duration: duration, previous: state(episode, in: id))
        guard next != state(episode, in: id) else { return }
        library.setState(next, episode: episode, in: id)
        save()
        onProgress?(id, episode, next)
    }

    func markPlayed(_ episode: String, in id: String) {
        library.setState(.played, episode: episode, in: id)
        save()
        onProgress?(id, episode, .played)
    }

    /// Another of the person's devices heard this far (ClioPod).
    @ObservationIgnored var onProgress: ((_ id: String, _ episode: String, EpisodeState) -> Void)?

    func take(position: TimeInterval, played: Bool, episode: String, in id: String) {
        let next: EpisodeState = played ? .played : position > 0 ? .inProgress(position) : .unplayed
        guard next != state(episode, in: id) else { return }
        library.setState(next, episode: episode, in: id)
        save()
    }
}

// MARK: - Player

/// Streams one episode in AVPlayer. Lock screen, earphones and interruptions come
/// through `PlayerPlayback` (source `.podcast`) and `PlayerNowPlayingBridge`, the same
/// rules as imported songs; the speed button and the 30-second rewind are the
/// firmware's (`PodcastSpeed`, `PodcastTransport`).
@MainActor
@Observable
final class PlayerPodcastPlayer {
    private(set) var episode: PodcastEpisode?
    private(set) var subscriptionID: String?
    private(set) var nowPlaying: NowPlayingInfo?
    /// Kept across launches (UserDefaults `nano7.podcast.speed`, the rate).
    private(set) var speed = PodcastSpeed(stored: UserDefaults.standard.object(forKey: PlayerPodcastPlayer.speedKey) as? Double)
    static let speedKey = PlayerPreferences.key("podcast.speed", generation: 7)
    /// ClioPod's speed picker includes 0.75×, which is not in the original cycle.
    private(set) var customRate: Double? = UserDefaults.standard.object(forKey: "cliopod.podcast.speed") as? Double
    private var effectiveRate: Double { customRate ?? speed.rawValue }
    func setPlaybackRate(_ rate: Double) {
        customRate = rate
        UserDefaults.standard.set(rate, forKey: "cliopod.podcast.speed")
        player.defaultRate = Float(rate)
        if player.rate > 0 { player.rate = Float(rate) }
        tick()
    }
    /// Podcast Now Playing's repeat button (no shuffle or Genius there).
    var repeatMode: PlayerRepeatMode = .off
    private(set) var isFinished = false
    private(set) var chapters: [PodcastChapter] = []
    let model: PlayerPodcastModel
    private let player = AVPlayer()
    private(set) var buffering = false
    private(set) var playbackError: String?
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?
    @ObservationIgnored private var controlObservation: NSKeyValueObservation?
    @ObservationIgnored private var failureObserver: NSObjectProtocol?
    @ObservationIgnored private var stallTimeout: Task<Void, Never>?
    @ObservationIgnored private var pendingSeek: Double?
    @ObservationIgnored private var seekRevision = 0
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var lastSaved: TimeInterval = 0
    @ObservationIgnored private var chapterTask: Task<Void, Never>?

    init(model: PlayerPodcastModel = .shared) {
        self.model = model
        // Speech at 2X or ½X keeps its pitch.
        player.automaticallyWaitsToMinimizeStalling = true
        controlObservation = player.observe(\.timeControlStatus) { [weak self] _, _ in
            Task { @MainActor in self?.tick() }
        }
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 2), queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    var artworkURL: URL? {
        episode?.imageURL ?? subscriptionID.flatMap { model.library.subscription($0)?.artworkURL }
    }

    /// "Episode %d of %d" (0x0dad0cd7): the episode's place in its show, oldest first.
    var episodeNumber: (index: Int, count: Int)? {
        guard let e = episode, let id = subscriptionID, let s = model.library.subscription(id),
              let i = s.episodes.firstIndex(where: { $0.id == e.id }) else { return nil }
        return (i + 1, s.episodes.count)
    }

    /// "Chapter %d of %d" (0x0dad0cd8): inside the file, else the file's place in the book.
    var chapterNumber: (index: Int, count: Int)? {
        guard let i = PodcastTransport.chapterIndex(at: elapsed, in: chapters) else { return episodeNumber }
        return (i + 1, chapters.count)
    }

    // MARK: The episode across launches (2026-12-22)

    /// The episode in Now Playing, and when it last played.
    private func remember() {
        guard let e = episode, let id = subscriptionID else { return }
        ClioLastPlayed.note(.episode(show: id, id: e.id))
    }

    /// Shows the episode that was in Now Playing when ClioPod closed, paused at
    /// its place. Nothing is loaded until Play.
    func restore(episode episodeID: String, in id: String) -> Bool {
        guard episode == nil,
              let e = model.library.subscription(id)?.episodes.first(where: { $0.id == episodeID }) else { return false }
        episode = e
        subscriptionID = id
        chapters = e.chapters
        lastSaved = model.state(e.id, in: id).resumePosition
        pendingSeek = lastSaved
        loadChapters(e)
        tick()
        return true
    }

    /// Starts `episode` where it was left (p.19: a stopped podcast resumes where it stopped).
    func play(_ e: PodcastEpisode, in id: String) {
        savePosition()
        stallTimeout?.cancel()
        buffering = false
        playbackError = nil
        pendingSeek = nil
        seekRevision += 1
        episode = e
        subscriptionID = id
        chapters = e.chapters
        isFinished = false
        PlayerAudioSession.activateForPlayback()
        let item = AVPlayerItem(url: e.enclosureURL)
        item.audioTimePitchAlgorithm = .timeDomain
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item,
                                                             queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.ended() }
        }
        if let failureObserver { NotificationCenter.default.removeObserver(failureObserver) }
        failureObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification,
            object: item, queue: .main) { [weak self] note in
                let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
                MainActor.assumeIsolated { self?.fail(error) }
            }
        statusObservation = item.observe(\.status) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, let current = self.player.currentItem, current.status == .failed else { return }
                self.fail(current.error)
            }
        }
        player.replaceCurrentItem(with: item)
        let start = model.state(e.id, in: id).resumePosition
        lastSaved = start
        if start > 0 { seek(to: start) }
        player.defaultRate = Float(effectiveRate)
        player.play()
        remember()
        loadChapters(e)
        tick()
    }

    private func fail(_ error: Error?) {
        let error = error.flatMap { ($0 as NSError).domain == NSURLErrorDomain ? $0.clioText : nil }
        playbackError = error ?? String(localized: "Unable to play this episode")
        player.pause()
        tick()
    }

    private func loadChapters(_ e: PodcastEpisode) {
        chapterTask?.cancel()
        guard e.chapters.isEmpty, let url = e.chaptersURL else { return }
        chapterTask = Task { [weak self] in
            guard let (data, _) = try? await URLSession.shared.data(from: url), !Task.isCancelled else { return }
            let c = PodcastFeedParser.chaptersJSON(data)
            if self?.episode?.id == e.id { self?.chapters = c }
        }
    }

    var elapsed: TimeInterval {
        if let pendingSeek { return pendingSeek }
        let t = CMTimeGetSeconds(player.currentTime())
        return t.isFinite ? t : 0
    }

    private var duration: TimeInterval? {
        let d = player.currentItem.map { CMTimeGetSeconds($0.duration) } ?? .nan
        return d.isFinite && d > 0 ? d : episode?.duration
    }

    private func tick() {
        guard let e = episode, let id = subscriptionID else { nowPlaying = nil; return }
        let show = model.library.subscription(id)?.title ?? ""
        let waiting = player.timeControlStatus == .waitingToPlayAtSpecifiedRate && playbackError == nil
        if waiting != buffering {
            buffering = waiting
            stallTimeout?.cancel()
            if waiting {
                stallTimeout = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(45)) } catch { return }
                    guard let self, self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate else { return }
                    self.fail(URLError(.timedOut))
                }
            }
        }
        nowPlaying = NowPlayingInfo(title: e.title, artist: show, album: show, artworkURL: artworkURL,
                                    duration: duration ?? 0, elapsed: elapsed, isPlaying: player.timeControlStatus != .paused && playbackError == nil)
        if abs(elapsed - lastSaved) >= 10 { savePosition() }
    }

    func savePosition() {
        guard let e = episode, let id = subscriptionID else { return }
        guard !isFinished, playbackError == nil, pendingSeek == nil, player.currentItem?.status == .readyToPlay else { return }
        lastSaved = elapsed
        model.record(position: elapsed, duration: duration, episode: e.id, in: id)
        remember()
    }

    /// p.19: when an episode ends, the next unplayed or partly played one starts.
    private func ended() {
        guard let e = episode, let id = subscriptionID else { return }
        if repeatMode == .one {
            play(e, in: id)
            return
        }
        model.markPlayed(e.id, in: id)
        if let next = model.library.next(after: e.id, in: id, wrapping: repeatMode == .all) {
            play(next, in: id)
        } else {
            isFinished = true
            player.pause()
            tick()
        }
    }

    var rate: Double { effectiveRate }

    func resume() {
        if player.currentItem == nil, let e = episode, let id = subscriptionID {
            // Back from the last launch: loaded only now.
            play(e, in: id)
            return
        }
        guard player.currentItem != nil else { return }
        PlayerAudioSession.activateForPlayback()
        if isFinished || playbackError != nil, let e = episode, let id = subscriptionID {
            play(e, in: id)
            return
        }
        player.play()
        tick()
    }

    func pause() {
        player.pause()
        savePosition()
        tick()
    }

    func seek(to t: TimeInterval) {
        if player.currentItem == nil, let e = episode, let id = subscriptionID {
            pendingSeek = max(0, t)
            lastSaved = max(0, t)
            model.record(position: max(0, t), duration: duration, episode: e.id, in: id)
            tick()
            return
        }
        seekRevision += 1
        let revision = seekRevision
        pendingSeek = max(0, t)
        player.seek(to: CMTime(seconds: max(0, t), preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.seekRevision == revision else { return }
                self.pendingSeek = nil
                self.tick()
            }
        }
        tick()
    }

    /// The speed button (`n7_1298`–`1300`, plus the user-requested 1.25X and 1.5X).
    func cycleSpeed() {
        speed = speed.next
        customRate = nil
        UserDefaults.standard.removeObject(forKey: "cliopod.podcast.speed")
        UserDefaults.standard.set(speed.rawValue, forKey: Self.speedKey)
        player.defaultRate = Float(speed.rawValue)
        if player.rate > 0 { player.rate = Float(speed.rawValue) }
        tick()
    }

    /// `n7_1301`: back 30 seconds.
    func rewind30() { seek(to: PodcastTransport.rewind(from: elapsed)) }

    /// ClioPod: as far back as the system's podcast player goes.
    func rewind15() { seek(to: max(0, elapsed - 15)) }

    /// ⏭: the next chapter, else the next episode (p.21: ⏮/⏭ work on episodes or chapters).
    func skipForward() {
        if let i = PodcastTransport.chapterIndex(at: elapsed, in: chapters), i + 1 < chapters.count {
            seek(to: chapters[i + 1].start)
        } else if let e = episode, let id = subscriptionID, let next = model.library.next(after: e.id, in: id) {
            play(next, in: id)
        } else if let d = duration {
            seek(to: d)
        }
    }

    /// ⏮ after the 3-second rule (`PlayerPlayback.handle`): the previous chapter, else the
    /// previous episode from its start.
    func skipBackward() {
        if let i = PodcastTransport.chapterIndex(at: elapsed, in: chapters), i > 0 {
            seek(to: chapters[i - 1].start)
            return
        }
        guard let e = episode, let id = subscriptionID, let s = model.library.subscription(id),
              let i = s.episodes.firstIndex(where: { $0.id == e.id }), i > 0 else {
            seek(to: 0)
            return
        }
        play(s.episodes[i - 1], in: id)
        seek(to: 0)
    }

    func stop() {
        savePosition()
        player.pause()
        stallTimeout?.cancel()
        buffering = false
        playbackError = nil
        statusObservation = nil
        if let failureObserver { NotificationCenter.default.removeObserver(failureObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        player.replaceCurrentItem(with: nil)
        episode = nil
        nowPlaying = nil
    }

    func rebuildAfterMediaReset() {
        guard player.currentItem != nil, let e = episode, let id = subscriptionID else { return }
        savePosition()
        play(e, in: id)
        player.pause()
        tick()
    }
}
