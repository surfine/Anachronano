import Foundation

// What the Home Screen widget, Lock Screen widgets and Control Center read from the
// App Group. The app writes one small snapshot; the widget extension never talks to
// the players directly (docs/SIRI-WIDGETS.md).

/// Which nano app is playing: the widget opens that app's Now Playing.
public enum PlayerNowPlayingSource: String, Codable, Sendable {
    case music, radio, podcast, video

    public var deepLink: PlayerDeepLink {
        switch self {
        case .music: .nowPlaying
        case .radio: .radio
        case .podcast: .podcastNowPlaying
        case .video: .videos
        }
    }
}

/// One synced lyric line for the widget: when it starts and what it says.
/// Empty text is an instrumental break.
public struct PlayerLyricCue: Codable, Equatable, Sendable {
    public var time: TimeInterval
    public var text: String
    public init(time: TimeInterval, text: String) { self.time = time; self.text = text }
}

/// Which movement of a classical work plays, for surfaces that draw one
/// progress segment per movement and set the work's name on its own.
public struct PlayerMovement: Codable, Equatable, Sendable {
    public var composer: String?
    public var number: Int?
    public var count: Int?
    public var name: String?

    public init(composer: String? = nil, number: Int? = nil, count: Int? = nil, name: String? = nil) {
        self.composer = composer
        self.number = number
        self.count = count
        self.name = name
    }

    public init(_ info: ClassicalInfo) {
        self.init(composer: info.composer, number: info.movementNumber, count: info.movementCount, name: info.movementName)
    }

    /// Segments to draw and the one playing (from 0); nil when the work has
    /// one part or the numbers don't fit.
    public var segments: (count: Int, playing: Int)? {
        guard let count, let number, count > 1, count <= 12, (1...count).contains(number) else { return nil }
        return (count, number - 1)
    }
}

/// A snapshot of what the nano is playing. `updatedAt` is for diagnostics only:
/// the widget never redraws for elapsed time, so two snapshots that differ only in
/// `updatedAt` are the same display state.
public struct PlayerNowPlayingSnapshot: Codable, Equatable, Sendable {
    public var title: String
    public var artist: String
    public var album: String
    public var isPlaying: Bool
    /// A concrete cover URL for an Apple Music song (not a {w}x{h} template).
    public var artworkURL: URL?
    /// The cover is an imported file's embedded image, stored in the App Group.
    public var hasEmbeddedArtwork: Bool
    /// Nil in snapshots written before the field existed (read as music).
    public var source: PlayerNowPlayingSource?
    public var updatedAt: Date
    /// ClioPod: classical music, drawn in the serif face. Nil in snapshots
    /// written before the field existed (read as not classical).
    public var isClassical: Bool?
    /// The song's length and how far it was at `updatedAt`: the widget's
    /// progress bar runs from these on its own. Nil in older snapshots and
    /// for live radio.
    public var duration: TimeInterval?
    public var elapsed: TimeInterval?
    /// Synced lyrics, one timeline entry per line. Nil without synced lyrics.
    public var lyrics: [PlayerLyricCue]?
    /// A classical work's movement. Nil for everything else.
    public var movement: PlayerMovement?
    /// The app itself makes the sound (an imported song), not the system's
    /// Music player. Nil in snapshots written before the field existed.
    public var ownAudio: Bool?

    public init(title: String, artist: String = "", album: String = "", isPlaying: Bool = false,
                artworkURL: URL? = nil, hasEmbeddedArtwork: Bool = false, source: PlayerNowPlayingSource? = nil,
                updatedAt: Date = Date(), isClassical: Bool? = nil,
                duration: TimeInterval? = nil, elapsed: TimeInterval? = nil, lyrics: [PlayerLyricCue]? = nil,
                movement: PlayerMovement? = nil, ownAudio: Bool? = nil) {
        self.title = title
        self.artist = artist
        self.album = album
        self.isPlaying = isPlaying
        self.artworkURL = artworkURL
        self.hasEmbeddedArtwork = hasEmbeddedArtwork
        self.source = source
        self.updatedAt = updatedAt
        self.isClassical = isClassical
        self.duration = duration.flatMap { $0 > 0 ? $0 : nil }
        self.elapsed = elapsed.map { max(0, $0) }
        self.lyrics = lyrics.flatMap { $0.isEmpty ? nil : $0 }
        self.movement = movement
        self.ownAudio = ownAudio
    }

    /// Nothing loaded or playing.
    public static let empty = PlayerNowPlayingSnapshot(title: "", updatedAt: Date(timeIntervalSince1970: 0))

    /// How an app rewrites Now Playing for the widget (ClioPod shows a
    /// classical work and its movement). Nil leaves it as it is.
    nonisolated(unsafe) public static var displayTransform: ((NowPlayingInfo) -> NowPlayingInfo)?

    /// Synced lyrics for the widget (ClioPod sets it). Nil gives none.
    nonisolated(unsafe) public static var lyricsProvider: ((NowPlayingInfo) -> TimedLyrics?)?

    /// `elapsed` is where the song is at `date` (nil: the info's own value).
    public init(nowPlaying: NowPlayingInfo?, hasEmbeddedArtwork: Bool, source: PlayerNowPlayingSource? = nil, at date: Date,
                elapsed: TimeInterval? = nil, lyrics: TimedLyrics? = nil) {
        guard let n = nowPlaying.map({ Self.displayTransform?($0) ?? $0 }) else {
            self = PlayerNowPlayingSnapshot(title: "", updatedAt: date)
            return
        }
        self.init(title: n.title, artist: n.artist, album: n.album, isPlaying: n.isPlaying,
                  artworkURL: n.artworkURL, hasEmbeddedArtwork: hasEmbeddedArtwork, source: source, updatedAt: date,
                  isClassical: nowPlaying?.isClassical == true ? true : nil,
                  duration: source == .radio ? nil : n.duration,
                  elapsed: source == .radio ? nil : (elapsed ?? n.elapsed),
                  lyrics: lyrics.flatMap(Self.cues),
                  movement: nowPlaying?.classicalInfo.map(PlayerMovement.init))
    }

    /// The timed lines of synced lyrics, in order; nil for plain lyrics.
    public static func cues(_ lyrics: TimedLyrics) -> [PlayerLyricCue]? {
        let timed = lyrics.lines.compactMap { line in line.time.map { PlayerLyricCue(time: $0, text: line.text) } }
        return timed.isEmpty ? nil : timed.sorted { $0.time < $1.time }
    }

    /// When the song started, for a song playing now: the progress bar and the
    /// lyric entries count from it.
    public var startDate: Date? {
        guard isPlaying, duration != nil, let elapsed else { return nil }
        return updatedAt.addingTimeInterval(-elapsed)
    }

    /// Where the song is at `date`: it runs on while playing, stays while paused.
    public func elapsed(at date: Date) -> TimeInterval {
        let base = elapsed ?? 0
        let now = isPlaying ? base + date.timeIntervalSince(updatedAt) : base
        return max(0, min(duration ?? .greatestFiniteMagnitude, now))
    }

    /// Two positions further apart than this are a jump (a seek), not the clock.
    public static let seekTolerance: TimeInterval = 1.5

    public var isEmpty: Bool { title.isEmpty }

    public var playingSource: PlayerNowPlayingSource { source ?? .music }

    /// Where a tap on the widget goes: that source's Now Playing, or Home when idle.
    public var deepLink: PlayerDeepLink { isEmpty ? .home : playingSource.deepLink }

    /// Whether the widget would draw the same thing. Elapsed time and `updatedAt`
    /// are ignored, so a playing song republishes nothing while its clock ticks.
    /// An empty snapshot and nil are both "nothing playing".
    public func sameDisplay(as other: PlayerNowPlayingSnapshot?) -> Bool {
        let mine = isEmpty
        let theirs = other?.isEmpty ?? true
        if mine || theirs { return mine == theirs }
        guard let other else { return false }
        return title == other.title && artist == other.artist && album == other.album
            && isPlaying == other.isPlaying && artworkURL == other.artworkURL
            && hasEmbeddedArtwork == other.hasEmbeddedArtwork && playingSource == other.playingSource
            && (isClassical ?? false) == (other.isClassical ?? false)
            && duration == other.duration && lyrics == other.lyrics && movement == other.movement
            && samePosition(as: other)
    }

    /// The same place in the song: the start time while playing (so the clock
    /// ticking is not a change), the elapsed time while paused.
    private func samePosition(as other: PlayerNowPlayingSnapshot) -> Bool {
        if let a = startDate, let b = other.startDate {
            return abs(a.timeIntervalSince(b)) <= Self.seekTolerance
        }
        if startDate != nil || other.startDate != nil { return true }
        return abs((elapsed ?? 0) - (other.elapsed ?? 0)) <= Self.seekTolerance
    }

    public func encoded() throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return try e.encode(self)
    }

    /// Nil for missing or malformed data (the widget then shows its empty state).
    public static func decoded(from data: Data) -> PlayerNowPlayingSnapshot? {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return try? d.decode(PlayerNowPlayingSnapshot.self, from: data)
    }
}

/// What the app should do after a snapshot changed.
public enum PlayerWidgetRefreshDecision: Equatable, Sendable {
    /// Same song, same play/pause, same cover: do not reload the timeline.
    case unchanged
    /// A visible change that may be published now.
    case reload
    /// A visible change inside the minimum interval; try again after `retryAfter`.
    case throttled(retryAfter: TimeInterval)
}

/// Throttles widget timeline reloads. The app's player reports elapsed time twice a
/// second; a snapshot only reloads the widget when something visible changes, and
/// never more often than `minimumInterval` (so a rapid play/pause/play cannot spam
/// the widget). A throttled change is remembered as pending: until it is published
/// `lastPublished` stays the old state, so the next evaluation after the interval
/// returns `.reload`.
public struct PlayerWidgetRefreshGate: Sendable {
    public let minimumInterval: TimeInterval
    private var lastPublished: PlayerNowPlayingSnapshot?
    private var lastReloadAt: TimeInterval?

    public init(minimumInterval: TimeInterval = 1.0) {
        self.minimumInterval = max(0, minimumInterval)
    }

    /// `now` is any monotonic clock in seconds (the app passes system uptime).
    public mutating func decide(for current: PlayerNowPlayingSnapshot, now: TimeInterval) -> PlayerWidgetRefreshDecision {
        if current.sameDisplay(as: lastPublished) { return .unchanged }
        if let last = lastReloadAt, now >= last, now - last < minimumInterval {
            return .throttled(retryAfter: minimumInterval - (now - last))
        }
        lastPublished = current
        lastReloadAt = now
        return .reload
    }
}

/// The widget's timeline for a song: one entry now, then one at each synced
/// lyric line while it plays, until the song ends. Paused, or without synced
/// lyrics, it is one entry (the progress bar runs by itself).
public enum PlayerWidgetTimeline {
    public struct Moment: Equatable, Sendable {
        public var date: Date
        /// The lyric line sung from this moment; nil before the first line.
        public var line: Int?
        /// Which song of the chain plays; 0 is the one playing now.
        public var song: Int
        public init(date: Date, line: Int?, song: Int = 0) { self.date = date; self.line = line; self.song = song }
    }

    /// The line sung at `elapsed` seconds into the song.
    public static func line(at elapsed: TimeInterval, in cues: [PlayerLyricCue]) -> Int? {
        cues.lastIndex { $0.time <= elapsed + 0.001 }
    }

    public static func moments(for snapshot: PlayerNowPlayingSnapshot, now: Date, limit: Int = 150) -> [Moment] {
        moments(for: [snapshot], now: now, limit: limit)
    }

    /// The moments of a chain of songs (`ClioWidgetLive.chain`). A song is taken
    /// whole or left out, except the first, so the last one shown never stops
    /// halfway through its words. `byLine` false: one moment per song.
    public static func moments(for songs: [PlayerNowPlayingSnapshot], now: Date, limit: Int = 150,
                               byLine: Bool = true) -> [Moment] {
        var out: [Moment] = []
        for (n, song) in songs.enumerated() {
            let cues = byLine ? song.lyrics ?? [] : []
            let from = n == 0 ? now : song.updatedAt
            var own = [Moment(date: from, line: cues.isEmpty ? nil : line(at: song.elapsed(at: from), in: cues), song: n)]
            if let start = song.startDate, let end = song.endDate {
                for (i, cue) in cues.enumerated() {
                    let date = start.addingTimeInterval(cue.time)
                    if date > from, date < end { own.append(Moment(date: date, line: i, song: n)) }
                }
            }
            if n == 0 { own = Array(own.prefix(max(1, limit))) } else if out.count + own.count > limit { break }
            out += own
        }
        return out
    }
}

#if !CLIO_STORE
public typealias Nano7NowPlayingSource = PlayerNowPlayingSource
public typealias Nano7LyricCue = PlayerLyricCue
public typealias Nano7Movement = PlayerMovement
public typealias Nano7NowPlayingSnapshot = PlayerNowPlayingSnapshot
public typealias Nano7WidgetRefreshDecision = PlayerWidgetRefreshDecision
public typealias Nano7WidgetRefreshGate = PlayerWidgetRefreshGate
public typealias Nano7WidgetTimeline = PlayerWidgetTimeline
#endif
