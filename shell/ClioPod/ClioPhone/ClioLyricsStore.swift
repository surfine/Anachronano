import CryptoKit
import Foundation
import NanoOnWatchCore
import Observation

/// Where the lyrics on screen came from.
enum ClioLyricsSource: String, Sendable {
    /// Lyrics saved in the song file (imported songs, synced library songs).
    case embedded
    /// LRCLIB, the open lyrics database.
    case lrclib
}

/// Lyrics for the song playing: the song's own tags first, then LRCLIB.
///
/// Adapted from HomePlay 2.0 (`Shell/Apps/Lyrics.swift`):
/// - LRCLIB gets only the title, artist and duration, one request at a time;
///   429/503 wait for Retry-After plus up to 30 % jitter.
/// - Results are cached in Caches/Lyrics; "not found" is kept for 3 days, a
///   network failure is asked again after 60 seconds.
/// - The setting "Find lyrics online" (on by default) stops all requests and
///   cache reads. Lyrics text is never logged.
@MainActor
@Observable
final class ClioLyricsStore {
    static let shared = ClioLyricsStore()

    enum State: Equatable {
        case loading
        case ready(TimedLyrics, ClioLyricsSource)
        case notFound
        case failed
    }

    struct Key: Hashable, Sendable {
        var title: String
        var artist: String
        var duration: Int

        init(title: String, artist: String, duration: TimeInterval) {
            func n(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            self.title = n(title)
            self.artist = n(artist)
            self.duration = duration > 0 ? Int(duration.rounded()) : 0
        }
    }

    /// Build switch: with CLIO_NO_ONLINE_LYRICS the lookup, the setting and the
    /// credit are not compiled in, in case App Review asks for the rights to the
    /// lyrics (5.2.2). The other places to change: docs/cliopod/review-rules.md.
    #if CLIO_NO_ONLINE_LYRICS
    static let hasLookup = false
    #else
    static let hasLookup = true
    private static let server = "https://lrclib.net"
    #endif

    static let onlineKey = "clioLyricsOnline"
    static let notFoundTTL: TimeInterval = 3 * 24 * 3600
    static let retryAfterFailure: TimeInterval = 60
    /// Bump when lookup heuristics improve so old `.notFound` caches are re-tried.
    /// 4: no pinyin where the song's own script can be found.
    static let cacheVersion = 4

    /// The widgets look lyrics up too, and follow the same setting.
    private static let groupDefaults = UserDefaults(suiteName: AppIdentity.appGroupID)

    private static var savedOnline: Bool {
        guard hasLookup else { return false }
        if let own = UserDefaults.standard.object(forKey: onlineKey) as? Bool {
            groupDefaults?.set(own, forKey: onlineKey)
            return own
        }
        return groupDefaults?.object(forKey: onlineKey) as? Bool ?? true
    }

    var online: Bool = ClioLyricsStore.savedOnline {
        didSet {
            UserDefaults.standard.set(online, forKey: Self.onlineKey)
            Self.groupDefaults?.set(online, forKey: Self.onlineKey)
            if !online {
                queue.removeAll()
                states = states.filter { if case .ready(_, .embedded) = $0.value { true } else { false } }
            }
        }
    }

    private struct LookupJob {
        let key: Key
        let title: String
        let artist: String
        let album: String
        let duration: TimeInterval
    }

    private(set) var states: [Key: State] = [:]
    @ObservationIgnored private var failedAt: [Key: Date] = [:]
    @ObservationIgnored private var queue: [LookupJob] = []
    @ObservationIgnored private var busy = false
    @ObservationIgnored private var retryAfter = Date.distantPast
    /// Tests and screenshots: no network, no disk.
    @ObservationIgnored var offline = false

    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 12
        config.httpAdditionalHeaders = ["User-Agent": ClioLyricsStore.userAgent]
        return URLSession(configuration: config)
    }()

    /// LRCLIB asks clients to name the app, its version and a link.
    static var userAgent: String {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        return "ClioPod/\(v) (\(ClioLinks.support.absoluteString))"
    }

    /// The lyrics state for a song; asks for it when not known yet.
    /// `embedded` is the song file's own lyrics, used first.
    func state(title: String, artist: String, duration: TimeInterval, embedded: String?) -> State? {
        let key = Key(title: title, artist: artist, duration: duration)
        if let embedded, case let parsed = TimedLyrics.parse(embedded), !parsed.isEmpty {
            return .ready(timing(of: parsed, key), .embedded)
        }
        guard online, !key.title.isEmpty, !key.artist.isEmpty else { return nil }
        if let known = states[key] {
            if known != .failed || Date().timeIntervalSince(failedAt[key] ?? .distantPast) < Self.retryAfterFailure {
                if case let .ready(lyrics, source) = known { return .ready(timing(of: lyrics, key), source) }
                return known
            }
        }
        return nil
    }

    // MARK: Times this device found (`ClioLyricsTiming`)

    nonisolated struct Timing: Codable {
        /// What the lyrics said, to notice when they change.
        var text: String
        /// LRC; nil when too little of the song was understood.
        var lrc: String?
        /// The listener would rather have them still.
        var still = false
        var version = Timing.current
        /// Bump when `LyricsAligner` gets better, so songs that failed are tried again.
        static let current = 1
    }

    private var timings: [Key: (timing: Timing, timed: TimedLyrics?)] = [:]

    private func timing(of lyrics: TimedLyrics, _ key: Key) -> TimedLyrics {
        guard !lyrics.isSynced, let known = timings[key], !known.timing.still, let timed = known.timed,
              known.timing.text == lyrics.text else { return lyrics }
        return timed
    }

    func needsTiming(_ lyrics: TimedLyrics, _ key: Key) -> Bool { timings[key]?.timing.text != lyrics.text }

    /// From an earlier listen.
    func loadTiming(_ lyrics: TimedLyrics, _ key: Key) async -> Bool {
        guard let file = Self.file(key, "-timing"),
              let saved = await Task.detached(operation: {
                  (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Timing.self, from: $0) }
              }).value,
              saved.text == lyrics.text, saved.lrc != nil || saved.version >= Timing.current else { return false }
        timings[key] = (saved, saved.lrc.map(TimedLyrics.parse))
        return true
    }

    func keepTiming(_ timed: TimedLyrics?, of lyrics: TimedLyrics, _ key: Key) {
        let timing = Timing(text: lyrics.text, lrc: timed.map(Self.lrc))
        timings[key] = (timing, timed)
        Self.write(timing, key)
    }

    /// Whether the lyrics of this song move by this device's own times; nil when it has none.
    func followsOwnTiming(title: String, artist: String, duration: TimeInterval) -> Bool? {
        guard let known = timings[Key(title: title, artist: artist, duration: duration)], known.timed != nil else { return nil }
        return !known.timing.still
    }

    func followOwnTiming(_ on: Bool, title: String, artist: String, duration: TimeInterval) {
        let key = Key(title: title, artist: artist, duration: duration)
        guard var known = timings[key] else { return }
        known.timing.still = !on
        timings[key] = known
        Self.write(known.timing, key)
    }

    private static func write(_ timing: Timing, _ key: Key) {
        guard let dir = directory, let file = file(key, "-timing"), let data = try? JSONEncoder().encode(timing) else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    /// Sync uses only results already on this device. Never enqueue the library.
    func cachedText(for track: TrackMetadata) -> String? {
        guard online, !offline, track.mediaKind == .song else { return nil }
        let key = Key(title: track.title, artist: track.artist, duration: track.duration)
        guard case let .ready(lyrics, _)? = states[key] ?? Self.readCache(key),
              !lyrics.isEmpty else { return nil }
        return Self.lrc(lyrics)
    }

    /// Starts a lookup for the song if nothing is known about it (call from a task).
    func request(title: String, artist: String, duration: TimeInterval, album: String = "", priority: Bool = false) {
        let key = Key(title: title, artist: artist, duration: duration)
        guard online, !offline, !key.title.isEmpty, !key.artist.isEmpty else { return }
        if let known = states[key], known != .failed
            || Date().timeIntervalSince(failedAt[key] ?? .distantPast) < Self.retryAfterFailure { return }
        if let cached = Self.readCache(key) { states[key] = cached; return }
        enqueue(LookupJob(key: key, title: title, artist: artist, album: album, duration: duration), priority: priority)
    }

    /// Forces a fresh lookup, bypassing both in-memory state and on-disk `.notFound` cache.
    func retry(title: String, artist: String, duration: TimeInterval, album: String = "") {
        let key = Key(title: title, artist: artist, duration: duration)
        guard online, !offline, !key.title.isEmpty, !key.artist.isEmpty else { return }
        if states[key] == .loading { return }
        states[key] = nil
        failedAt[key] = nil
        if let f = Self.file(key) { try? FileManager.default.removeItem(at: f) }
        enqueue(LookupJob(key: key, title: title, artist: artist, album: album, duration: duration), priority: true)
    }

    /// For a widget, which has a few seconds: the lyrics if they are found in
    /// time. `pending` means asking again later may find them.
    func lookUp(title: String, artist: String, duration: TimeInterval, album: String,
                within limit: Duration) async -> (lyrics: TimedLyrics?, pending: Bool) {
        let key = Key(title: title, artist: artist, duration: duration)
        request(title: title, artist: artist, duration: duration, album: album, priority: true)
        let deadline = ContinuousClock.now + limit
        while states[key] == .loading, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        switch states[key] {
        case let .ready(lyrics, _)?: return (lyrics, false)
        case .loading?, .failed?: return (nil, true)
        case .notFound?, nil: return (nil, false)
        }
    }

    private func enqueue(_ job: LookupJob, priority: Bool) {
        states[job.key] = .loading
        queue.removeAll { $0.key == job.key }
        if priority {
            queue.insert(job, at: 0)
        } else {
            queue.append(job)
        }
        Task { await pump() }
    }

    /// Debug screenshots: put lyrics in place without the network.
    func inject(_ lyrics: TimedLyrics, title: String, artist: String, duration: TimeInterval) {
        states[Key(title: title, artist: artist, duration: duration)] = .ready(lyrics, .lrclib)
    }

    private func pump() async {
        guard !busy, let job = queue.first else { return }
        busy = true
        queue.removeFirst()
        let result = await lookup(job)
        busy = false
        if online { finish(job.key, result) }
        if !queue.isEmpty { await pump() }
    }

    private func finish(_ key: Key, _ state: State) {
        states[key] = state
        if state == .failed { failedAt[key] = Date() } else { failedAt[key] = nil }
        if state != .failed { Self.writeCache(key, state) }
    }

    #if CLIO_NO_ONLINE_LYRICS
    private func lookup(_ job: LookupJob) async -> State { .notFound }
    #else
    /// Progressive LRCLIB lookup:
    /// 1. Exact `/api/get` with raw title + artist + duration
    /// 2. `/api/search` with raw title + artist
    /// 3. `/api/search` with cleaned title (without feat./remaster/live tags) + artist
    /// 4. Title-only `/api/search` with cleaned title (handles localized/romanized artists like "A.F.U." vs "鄧福如")
    /// 5. Chinese Traditional ↔ Simplified script variants (title-only, strict duration/artist/album scoring)
    /// 6. The song's native title and artist, from Apple's catalog
    ///
    /// Lyrics written out in Latin letters (pinyin, romaji) do not end the search:
    /// the song's own script is looked for first. Romaji and romaja are used when
    /// nothing else is found; pinyin never is.
    private func lookup(_ job: LookupJob) async -> State {
        var romanized: TimedLyrics?
        func usable(_ found: TimedLyrics?) -> TimedLyrics? {
            guard let found else { return nil }
            guard let kind = LyricsRomanization.detect(found) else { return found }
            if kind != .chinese, romanized == nil { romanized = found }
            return nil
        }
        let title = job.title
        let artist = job.artist
        let album = job.album
        let duration = job.duration

        // Stage 1: Exact lookup
        if let get = LRCLIB.getURL(server: Self.server, title: title, artist: artist, duration: duration) {
            switch await fetch(get) {
            case .failure: return .failed
            case .success(let data?): if let l = usable(LRCLIB.decode(data)) { return .ready(l, .lrclib) }
            case .success(nil): break
            }
        }

        // Stage 2: Search with raw title + artist
        if let search = LRCLIB.searchURL(server: Self.server, title: title, artist: artist) {
            switch await fetch(search) {
            case .failure: return .failed
            case .success(let data?):
                if let l = usable(LRCLIB.pick(data, duration: duration, artist: artist, album: album)) {
                    return .ready(l, .lrclib)
                }
            case .success(nil): break
            }
        }

        // Stage 3: Search with cleaned title + artist
        let cleaned = LRCLIB.cleanTitle(title)
        if cleaned != title, let search = LRCLIB.searchURL(server: Self.server, title: cleaned, artist: artist) {
            switch await fetch(search) {
            case .failure: return .failed
            case .success(let data?):
                if let l = usable(LRCLIB.pick(data, duration: duration, artist: artist, album: album)) {
                    return .ready(l, .lrclib)
                }
            case .success(nil): break
            }
        }

        // Stage 4: Title-only fallback (catches romanized/localized artist names such as A.F.U. / Jay Chou)
        if let search = LRCLIB.searchURL(server: Self.server, title: cleaned, artist: nil) {
            switch await fetch(search) {
            case .failure: return .failed
            case .success(let data?):
                if let l = usable(LRCLIB.pick(data, duration: duration, artist: artist, album: album, requireStrictDuration: true)) {
                    return .ready(l, .lrclib)
                }
            case .success(nil): break
            }
        }

        // Stage 5: Traditional ↔ Simplified Chinese variants
        for variant in LRCLIB.scriptVariants(cleaned) {
            guard let search = LRCLIB.searchURL(server: Self.server, title: variant, artist: nil) else { continue }
            switch await fetch(search) {
            case .failure: return .failed
            case .success(let data?):
                if let l = usable(LRCLIB.pick(data, duration: duration, artist: artist, album: album, requireStrictDuration: true)) {
                    return .ready(l, .lrclib)
                }
            case .success(nil): break
            }
        }

        // Stage 6: Romanized title recovery (e.g. "Nu Er Xin Ru Shui" → "女兒心如水"
        // when Apple Music serves Pinyin/Romaji titles on an English-language iPhone).
        if let native = await resolveNativeMetadata(title: cleaned, artist: artist, duration: duration) {
            let nativeClean = LRCLIB.cleanTitle(native.title)
            // A title that is English everywhere still finds more under the singer's own name.
            var searches = ([nativeClean] + LRCLIB.scriptVariants(nativeClean)).filter { $0 != cleaned }.map { ($0, String?.none) }
            if native.artist != artist { searches += ([native.artist] + LRCLIB.scriptVariants(native.artist)).map { (nativeClean, $0) } }
            for (candidate, singer) in searches {
                guard let search = LRCLIB.searchURL(server: Self.server, title: candidate, artist: singer) else { continue }
                switch await fetch(search) {
                case .failure: return .failed
                case .success(let data?):
                    if let l = usable(LRCLIB.pick(data, duration: duration, artist: native.artist, album: native.album, requireStrictDuration: true)) {
                        return .ready(l, .lrclib)
                    }
                case .success(nil): break
                }
            }
        }

        return romanized.map { .ready($0, .lrclib) } ?? .notFound
    }

    private struct NativeMetadata {
        let title: String
        let artist: String
        let album: String
    }

    /// Resolves a Romanized/Pinyin/Romaji track title to its native-script title
    /// via Apple's iTunes Search + regional Lookup (`tw`, `jp`, `kr`, `cn`).
    private func resolveNativeMetadata(title: String, artist: String, duration: TimeInterval) async -> NativeMetadata? {
        // Only needed when the title has no CJK/Kana/Hangul characters.
        guard !title.unicodeScalars.contains(where: { LyricsRomanization.isEastAsian($0) }) else { return nil }
        var comps = URLComponents(string: "https://itunes.apple.com/search")
        comps?.queryItems = [
            URLQueryItem(name: "term", value: "\(title) \(artist)"),
            URLQueryItem(name: "entity", value: "song"),
            URLQueryItem(name: "limit", value: "5")
        ]
        guard let searchURL = comps?.url,
              case .success(let data?) = await fetch(searchURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = json["results"] as? [[String: Any]] else { return nil }

        let titleNorm = LRCLIB.normalizeToken(title), artistNorm = LRCLIB.normalizeToken(artist)
        func lasts(_ item: [String: Any], within seconds: Double) -> Bool {
            guard duration >= 1, let ms = item["trackTimeMillis"] as? Double else { return duration < 1 }
            return abs(ms / 1000 - duration) <= seconds
        }
        /// "Qing Tian" is how 晴天 sounds.
        func sounds(_ item: [String: Any]) -> Bool {
            let name = LRCLIB.cleanTitle(item["trackName"] as? String ?? "")
            return !titleNorm.isEmpty && LRCLIB.normalizeToken(name.applyingTransform(.toLatin, reverse: false) ?? name) == titleNorm
        }
        func isBySinger(_ item: [String: Any]) -> Bool {
            let singer = LRCLIB.normalizeToken(item["artistName"] as? String ?? "")
            return !singer.isEmpty && !artistNorm.isEmpty && (singer.contains(artistNorm) || artistNorm.contains(singer))
        }
        var match = results.first { item in
            let itemTitle = LRCLIB.normalizeToken(item["trackName"] as? String ?? "")
            let titleOK = !titleNorm.isEmpty && !itemTitle.isEmpty && (itemTitle.contains(titleNorm) || titleNorm.contains(itemTitle))
            return (titleOK || sounds(item)) && lasts(item, within: 6)
        } ?? results.first { isBySinger($0) && lasts($0, within: 2) }
        // Not among the results: among the singer's own songs, by its sound.
        if match == nil,
           let singer = (results.first { LRCLIB.normalizeToken($0["artistName"] as? String ?? "") == artistNorm } ?? results.first(where: isBySinger))?["artistId"] as? Int,
           let url = URL(string: "https://itunes.apple.com/lookup?id=\(singer)&entity=song&limit=200&country=tw"),
           case .success(let data?) = await fetch(url),
           let songs = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["results"] as? [[String: Any]] {
            match = songs.first { $0["trackId"] != nil && sounds($0) && lasts($0, within: 6) }
        }

        guard let trackID = match?["trackId"] as? Int else { return nil }

        for country in ["tw", "jp", "kr", "cn"] {
            guard let lookupURL = URL(string: "https://itunes.apple.com/lookup?id=\(trackID)&country=\(country)"),
                  case .success(let lData?) = await fetch(lookupURL),
                  let lJSON = try? JSONSerialization.jsonObject(with: lData) as? [String: Any],
                  let lResults = lJSON["results"] as? [[String: Any]],
                  let item = lResults.first,
                  let nativeTitle = item["trackName"] as? String,
                  (nativeTitle + (item["artistName"] as? String ?? "")).unicodeScalars.contains(where: { LyricsRomanization.isEastAsian($0) }) else { continue }
            return NativeMetadata(
                title: nativeTitle,
                artist: item["artistName"] as? String ?? artist,
                album: item["collectionName"] as? String ?? ""
            )
        }
        return nil
    }

    private struct NoConnection: Error {}

    /// 200 → data, 4xx (except 429) → nil, transient errors / 5xx → auto-retry with backoff.
    private func fetch(_ url: URL) async -> Result<Data?, NoConnection> {
        let backoff: [Double] = [0.8, 2.0, 4.0]
        for attempt in 0..<3 {
            let wait = retryAfter.timeIntervalSinceNow
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            guard online, !offline else { return .failure(NoConnection()) }
            do {
                let (data, response) = try await session.data(from: url)
                guard let http = response as? HTTPURLResponse else {
                    if attempt < 2 { try? await Task.sleep(for: .seconds(backoff[attempt])) }
                    continue
                }
                if http.statusCode == 429 || http.statusCode == 503 {
                    let seconds = Double(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 5
                    retryAfter = Date().addingTimeInterval(min(120, seconds) * Double.random(in: 1...1.3))
                    continue
                }
                if http.statusCode >= 500 {
                    if attempt < 2 { try? await Task.sleep(for: .seconds(backoff[attempt])) }
                    continue
                }
                return .success(http.statusCode == 200 ? data : nil)
            } catch {
                if attempt < 2 {
                    try? await Task.sleep(for: .seconds(backoff[attempt]))
                    continue
                }
                return .failure(NoConnection())
            }
        }
        return .failure(NoConnection())
    }

    #endif

    // MARK: Cache (JSON: the lyrics as LRC or plain text, instrumental, notFound, at, v)

    private static var directory: URL? {
        // In the App Group, so the app and its widgets look a song up once.
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: AppIdentity.appGroupID)?
            .appendingPathComponent("Library/Caches/Lyrics", isDirectory: true)
    }

    private static func file(_ key: Key, _ kind: String = "") -> URL? {
        let digest = SHA256.hash(data: Data("\(key.title)\u{1f}\(key.artist)\u{1f}\(key.duration)".utf8))
        let name = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        return directory?.appendingPathComponent(name + kind + ".json")
    }

    private static func readCache(_ key: Key) -> State? {
        guard let f = file(key), let d = try? Data(contentsOf: f),
              let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return nil }
        if o["notFound"] as? Bool == true {
            let version = o["v"] as? Int ?? 1
            guard version >= cacheVersion else { return nil }
            let at = o["at"] as? Double ?? 0
            return Date().timeIntervalSince1970 - at < notFoundTTL ? .notFound : nil
        }
        if o["instrumental"] as? Bool == true { return .ready(TimedLyrics(lines: [], instrumental: true), .lrclib) }
        guard let text = o["text"] as? String else { return nil }
        let l = TimedLyrics.parse(text)
        // Saved before the song's own script was looked for: once more.
        if (o["v"] as? Int ?? 1) < 4, LyricsRomanization.detect(l) != nil { return nil }
        return l.isEmpty ? nil : .ready(l, .lrclib)
    }

    private static func writeCache(_ key: Key, _ state: State) {
        guard let dir = directory, let f = file(key) else { return }
        var o: [String: Any] = ["at": Date().timeIntervalSince1970, "v": cacheVersion]
        switch state {
        case .ready(let l, _):
            if l.instrumental { o["instrumental"] = true } else { o["text"] = lrc(l) }
        case .notFound:
            o["notFound"] = true
        default:
            return
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let d = try? JSONSerialization.data(withJSONObject: o) { try? d.write(to: f, options: .atomic) }
    }

    /// Lyrics back to LRC (timed) or plain text, for the cache.
    static func lrc(_ l: TimedLyrics) -> String {
        l.lines.map { line in
            guard let t = line.time else { return line.text }
            let m = Int(t) / 60, s = t - Double(m * 60)
            return String(format: "[%02d:%05.2f]", m, s) + line.text
        }.joined(separator: "\n")
    }
}
