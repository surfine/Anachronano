import Foundation

// Remote control of the iPhone's playback from the watch (ticket B: watch 1.0).
// All payloads travel as JSON in one dictionary key of their own, so the sync
// protocol (SyncProtocol.messageKey) and its version rules are untouched. The
// watch <-> iPhone link is immediate-only: commands go through sendMessage while
// both apps are reachable and are dropped otherwise (never queued).

public enum WatchRemoteProtocol {
    /// Key of the JSON payload in a WatchConnectivity dictionary.
    #if CLIO_STORE
    public static let key = "clio.remote"
    #else
    public static let key = "nano.remote"
    #endif
    /// Bumped when a payload changes shape. A newer payload is refused.
    public static let version = 1
}

public enum WatchRemoteDecodeError: Error, Equatable, Sendable {
    /// The dictionary carries no remote payload (some other sender's dictionary).
    case notARemotePayload
    /// The other app speaks a newer protocol.
    case unsupportedVersion(Int)
    case malformed
}

/// A command from the watch to the iPhone.
public enum WatchRemoteCommand: Codable, Equatable, Sendable {
    case play
    case pause
    case togglePlayPause
    case nextTrack
    case previousTrack
    /// 0...1 app playback volume (PlayerPlayback.setVolume).
    case setVolume(Double)
    /// Watch screen came into view or regained the link: send the current state.
    case requestState
    /// Play these songs of the iPhone's Apple Music account (ids as in
    /// `AppleMusicCatalog.Song.id`, without the watch's "am-" prefix) from `startAt`.
    /// watchOS has no MusicKit player, so an Apple Music song tapped on the watch
    /// plays on the iPhone and the watch shows the remote. Added in protocol 1 as a
    /// new case: an older iPhone app fails to decode it and drops it.
    case playAppleMusic(songIDs: [String], startAt: Int)
    /// ClioPod: play a pass from Ice on the iPhone (`PassPayload.encoded()`). Added
    /// as a new case: an older iPhone app fails to decode it and drops it.
    case playPass(token: String)
    /// ClioPod: play from this second (a lyric line tapped on the watch). Added
    /// as a new case: an older iPhone app fails to decode it and drops it.
    case seek(TimeInterval)
    /// ClioPod: save a moment of what the iPhone plays. Added as a new case: an
    /// older iPhone app fails to decode it and drops it.
    case saveMoment
    /// ClioPod: save a moment of what the watch plays by itself.
    case saveWatchMoment(WatchMomentRequest)
    /// ClioPod: podcast playback speed (one of `WatchRemoteMapping.podcastRates`).
    case setPodcastRate(Double)
    /// ClioPod: toggle shuffle on the iPhone.
    case toggleShuffle
    /// ClioPod: cycle repeat mode (off -> all -> one -> off) on the iPhone.
    case cycleRepeat
    /// ClioPod: jump playback position by a relative offset in seconds (e.g. ±30 s for podcasts).
    case skipBy(TimeInterval)
    /// ClioPod: set or clear the sleep timer in minutes (nil turns it off).
    case setSleepTimer(Int?)
    /// ClioPod: remove the item at `index` in the iPhone's Up Next list.
    case removeUpNext(index: Int)
    /// ClioPod: jump to the item at `index` in the iPhone's Up Next list.
    case playUpNext(index: Int)
    /// ClioPod: play a QuickPlay item by its stable id on the iPhone.
    case playQuickplay(id: String)
    /// ClioPod: play a saved Moment by its id on the iPhone.
    case playMoment(id: String)
    /// ClioPod: update the iPhone's Radio region to match the watch.
    case setRadioArea(countryCode: String?, country: String?, state: String?)
    /// ClioPod: the watch asks the iPhone to republish its Apple Music catalog.
    case requestCatalog
    /// ClioPod: the watch searches the iPhone's Apple Music library.
    case searchAppleMusic(query: String)
    /// ClioPod: the watch subscribed to or left a podcast show.
    case subscribePodcast(feedURL: String, subscribe: Bool)
    /// ClioPod: the watch asks the iPhone to republish its photo mirror and albums.
    case requestPhotos
    /// ClioPod: the watch asks for a single larger preview of a photo.
    case requestPhotoPreview(id: String)
    /// ClioPod: the watch set or cleared a photo's favorite flag.
    case photoFavorite(id: String, on: Bool)
    /// ClioPod: the watch marked or unmarked a photo for deletion.
    case photoMark(id: String, marked: Bool)
    /// ClioPod: the watch asks the iPhone to republish its imported video list.
    case requestVideos
    /// ClioPod: play an imported video on the iPhone.
    case playVideo(id: String)
    /// ClioPod: copy an imported video to the watch for standalone playback.
    case requestVideoTransfer(id: String)
    /// ClioPod: the watch plays this episode by itself and has no words for
    /// `position` on. The iPhone answers with `WatchRemoteMessage.transcript`.
    case requestTranscript(episodeID: String, position: TimeInterval)
    /// Stars given on the watch (`StarRatings`); 0 clears them.
    case rate(title: String, artist: String, stars: Int)
    /// ClioPod: the watch heard this episode to its end by itself.
    case episodePlayed(feed: String, episodeID: String)
}

/// A lightweight Up Next row pushed from the iPhone to the watch.
public struct WatchUpNextItem: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var title: String
    public var artist: String

    public init(id: String, title: String, artist: String) {
        self.id = id
        self.title = title
        self.artist = artist
    }
}

/// What the iPhone is playing, as shown on the watch's remote Now Playing screen.
/// Sending this with an empty title means "connected, nothing playing".
public struct WatchRemoteState: Codable, Equatable, Sendable {
    public var title: String
    public var artist: String
    public var album: String
    public var duration: TimeInterval
    public var elapsed: TimeInterval
    public var isPlaying: Bool
    /// 0...1 app playback volume.
    public var volume: Double
    /// 120 px JPEG thumbnail, sent only when the artwork changes. Nil means
    /// "keep the artwork already on the watch for this track".
    public var artworkJPEG: Data?
    /// ClioPod: the track's lyrics, sent once per track like the artwork. Nil
    /// means "keep what the watch has for this track" (none if it has none).
    public var lyrics: TimedLyrics?
    /// ClioPod: what is playing as a pass token (`PassPayload.encoded()`), so
    /// the watch can pass it on. Nil while the iPhone is still looking it up.
    public var passToken: String?
    /// ClioPod: a live station, which has no length and no position.
    public var isLive: Bool
    /// ClioPod: classical music, drawn in the serif face.
    public var isClassical: Bool
    /// ClioPod: the chosen podcast speed (the setting, one of
    /// `WatchRemoteMapping.podcastRates`); sent even when idle.
    public var podcastRate: Double?
    /// ClioPod: the iPhone is playing a podcast (spoken word). Elapsed is
    /// extrapolated at `podcastRate` only then.
    public var isPodcast: Bool
    /// ClioPod: shuffle state on the iPhone.
    public var isShuffle: Bool
    /// ClioPod: repeat mode on the iPhone.
    public var repeatMode: RepeatMode
    /// ClioPod: active sleep timer duration in minutes, or nil when off.
    public var sleepMinutes: Int?
    /// ClioPod: upcoming tracks on the iPhone (capped for WatchConnectivity size).
    public var upNext: [WatchUpNextItem]?
    /// ClioPod: whether the iPhone's Up Next list allows swipe-to-remove.
    public var upNextEditable: Bool
    /// ClioPod: on-device translated lyric lines from iPhone (line index -> translated text).
    public var lyricTranslations: [Int: String]?
    /// ClioPod: the podcast being played on the iPhone has timed transcript cues
    /// (plus optional translated lines), sent once per episode like the lyrics.
    public var transcript: WatchRemoteTranscript?
    /// ClioPod: the light the iPhone made from the cover, as hex stops from top
    /// to bottom. Nil while the cover is still loading and from other senders.
    public var light: [String]?
    /// The listener's stars for this song, 0…5. Nil where stars don't apply
    /// (radio, podcasts) and from older senders.
    public var stars: Int?
    /// ClioPod: a video, which has no moment to keep.
    public var isVideo: Bool

    public init(title: String = "", artist: String = "", album: String = "",
                duration: TimeInterval = 0, elapsed: TimeInterval = 0,
                isPlaying: Bool = false, volume: Double = 1,
                artworkJPEG: Data? = nil, lyrics: TimedLyrics? = nil,
                passToken: String? = nil, isLive: Bool = false, isClassical: Bool = false,
                podcastRate: Double? = nil, isPodcast: Bool = false,
                isShuffle: Bool = false, repeatMode: RepeatMode = .off,
                sleepMinutes: Int? = nil,
                upNext: [WatchUpNextItem]? = nil, upNextEditable: Bool = false,
                lyricTranslations: [Int: String]? = nil,
                transcript: WatchRemoteTranscript? = nil,
                light: [String]? = nil, stars: Int? = nil, isVideo: Bool = false) {
        self.title = title
        self.artist = artist
        self.album = album
        self.duration = duration
        self.elapsed = elapsed
        self.isPlaying = isPlaying
        self.volume = volume
        self.artworkJPEG = artworkJPEG
        self.lyrics = lyrics
        self.passToken = passToken
        self.isLive = isLive
        self.isClassical = isClassical
        self.podcastRate = podcastRate
        self.isPodcast = isPodcast
        self.isShuffle = isShuffle
        self.repeatMode = repeatMode
        self.sleepMinutes = sleepMinutes
        self.upNext = upNext
        self.upNextEditable = upNextEditable
        self.lyricTranslations = lyricTranslations
        self.transcript = transcript
        self.light = light
        self.stars = stars
        self.isVideo = isVideo
    }

    private enum CodingKeys: String, CodingKey {
        case title, artist, album, duration, elapsed, isPlaying, volume, artworkJPEG, lyrics, passToken, isLive
        case isClassical, podcastRate, isPodcast, isShuffle, repeatMode, sleepMinutes
        case upNext, upNextEditable, lyricTranslations, transcript, light, stars, isVideo
    }

    /// Older senders leave the ClioPod fields out.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(title: try c.decode(String.self, forKey: .title),
                  artist: try c.decode(String.self, forKey: .artist),
                  album: try c.decode(String.self, forKey: .album),
                  duration: try c.decode(TimeInterval.self, forKey: .duration),
                  elapsed: try c.decode(TimeInterval.self, forKey: .elapsed),
                  isPlaying: try c.decode(Bool.self, forKey: .isPlaying),
                  volume: try c.decode(Double.self, forKey: .volume),
                  artworkJPEG: try c.decodeIfPresent(Data.self, forKey: .artworkJPEG),
                  lyrics: try c.decodeIfPresent(TimedLyrics.self, forKey: .lyrics),
                  passToken: try c.decodeIfPresent(String.self, forKey: .passToken),
                  isLive: try c.decodeIfPresent(Bool.self, forKey: .isLive) ?? false,
                  isClassical: try c.decodeIfPresent(Bool.self, forKey: .isClassical) ?? false,
                  podcastRate: try c.decodeIfPresent(Double.self, forKey: .podcastRate),
                  isPodcast: try c.decodeIfPresent(Bool.self, forKey: .isPodcast) ?? false,
                  isShuffle: try c.decodeIfPresent(Bool.self, forKey: .isShuffle) ?? false,
                  repeatMode: try c.decodeIfPresent(RepeatMode.self, forKey: .repeatMode) ?? .off,
                  sleepMinutes: try c.decodeIfPresent(Int.self, forKey: .sleepMinutes),
                  upNext: try c.decodeIfPresent([WatchUpNextItem].self, forKey: .upNext),
                  upNextEditable: try c.decodeIfPresent(Bool.self, forKey: .upNextEditable) ?? false,
                  lyricTranslations: try c.decodeIfPresent([Int: String].self, forKey: .lyricTranslations),
                  transcript: try c.decodeIfPresent(WatchRemoteTranscript.self, forKey: .transcript),
                  light: try c.decodeIfPresent([String].self, forKey: .light),
                  stars: try c.decodeIfPresent(Int.self, forKey: .stars),
                  isVideo: try c.decodeIfPresent(Bool.self, forKey: .isVideo) ?? false)
    }

    public var hasTrack: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Identity of the track's text fields (artwork is tracked separately).
    public var trackKey: String {
        "\(title)\u{1F}\(artist)\u{1F}\(album)"
    }

    /// Elapsed time extrapolated on the watch from the last pushed state, clamped
    /// to the song. The phone does not send the time every second.
    public func elapsed(at now: TimeInterval, receivedAt: TimeInterval) -> TimeInterval {
        let rate = isPodcast ? WatchRemoteMapping.podcastRate(podcastRate) : 1
        let delta = isPlaying ? max(0, now - receivedAt) * rate : 0
        let raw = elapsed + delta
        let finite = raw.isFinite ? max(0, raw) : 0
        if duration > 0, duration.isFinite { return min(finite, duration) }
        return finite
    }
}

/// ClioPod: the last known "now playing" snapshot published by the iPhone through
/// `updateApplicationContext`, so the watch can show it at once even when
/// `sendMessage` cannot reach a locked or backgrounded iPhone.
public struct WatchRemoteSnapshot: Codable, Equatable, Sendable {
    #if CLIO_STORE
    public static let key = "clio.remoteSnapshot"
    #else
    public static let key = "nano.remoteSnapshot"
    #endif

    public var state: WatchRemoteState
    /// Wall-clock time the state was captured on the iPhone.
    public var capturedAt: Date

    public init(state: WatchRemoteState, capturedAt: Date = Date()) {
        self.state = state
        self.capturedAt = capturedAt
    }

    /// A copy without the large per-track payloads (lyrics, transcript, Up Next):
    /// the snapshot stays small enough for the application context.
    public static func light(_ state: WatchRemoteState) -> WatchRemoteState {
        var s = state
        s.lyrics = nil
        s.lyricTranslations = nil
        s.transcript = nil
        s.upNext = nil
        return s
    }

    /// The source kind shown on Now Playing, for the snapshot's source badge.
    public var sourceKind: WatchRemoteSourceKind {
        if state.isLive { return .radio }
        if state.isPodcast { return .podcast }
        return .music
    }
}

public enum WatchRemoteSourceKind: String, Codable, Equatable, Sendable {
    case music, radio, podcast
}

public enum WatchRemoteMessage: Codable, Equatable, Sendable {
    case command(WatchRemoteCommand)
    case state(WatchRemoteState)
    /// Watch -> iPhone: the remote screen is in the foreground (true) or left it
    /// (false). The iPhone only pushes states while it is true.
    case active(Bool)
    /// iPhone -> watch: words for the episode the watch plays by itself.
    case transcript(WatchRemoteTranscript)
}

public enum WatchRemoteCodec {
    private struct Envelope: Codable {
        var v: Int
        var message: WatchRemoteMessage
    }

    public static func encode(_ message: WatchRemoteMessage) throws -> Data {
        try JSONEncoder().encode(Envelope(v: WatchRemoteProtocol.version, message: message))
    }

    public static func decode(_ data: Data) throws -> WatchRemoteMessage {
        let envelope: Envelope
        do {
            envelope = try JSONDecoder().decode(Envelope.self, from: data)
        } catch {
            throw WatchRemoteDecodeError.malformed
        }
        guard envelope.v == WatchRemoteProtocol.version else {
            throw WatchRemoteDecodeError.unsupportedVersion(envelope.v)
        }
        return envelope.message
    }

    public static func dictionary(for message: WatchRemoteMessage) throws -> [String: Any] {
        [WatchRemoteProtocol.key: try encode(message)]
    }

    public static func message(from dictionary: [String: Any]) throws -> WatchRemoteMessage {
        guard let data = dictionary[WatchRemoteProtocol.key] as? Data else {
            throw WatchRemoteDecodeError.notARemotePayload
        }
        return try decode(data)
    }
}

/// How a watch command maps onto the iPhone's existing playback layer.
public enum WatchRemoteMapping {
    public static let volumeStep = 1.0 / 16.0

    /// The lock screen / earphone command PlayerPlayback.handle(_:) takes, or nil
    /// for commands it does not own (volume, state request).
    public static func remoteCommand(for command: WatchRemoteCommand) -> RemoteCommand? {
        switch command {
        case .play: .play
        case .pause: .pause
        case .togglePlayPause: .togglePlayPause
        case .nextTrack: .nextTrack
        case .previousTrack: .previousTrack
        case .setVolume, .requestState, .playAppleMusic, .playPass, .seek, .saveMoment, .saveWatchMoment,
             .setPodcastRate, .toggleShuffle, .cycleRepeat, .skipBy, .setSleepTimer,
             .removeUpNext, .playUpNext, .playQuickplay, .playMoment, .setRadioArea,
             .requestCatalog, .searchAppleMusic, .subscribePodcast, .requestPhotos, .requestPhotoPreview,
             .photoFavorite, .photoMark, .requestVideos, .playVideo, .requestVideoTransfer,
             .requestTranscript, .rate, .episodePlayed: nil
        }
    }

    /// Podcast speeds the watch may ask for (0.75…2).
    public static let podcastRates: [Double] = [0.75, 1, 1.25, 1.5, 2]

    /// The rate when it is one of `podcastRates`, else nil.
    public static func validPodcastRate(_ value: Double) -> Double? {
        podcastRates.first { abs($0 - value) < 1e-9 }
    }

    /// The rate to use for a podcast, defaulting to 1 when missing or invalid.
    public static func podcastRate(_ value: Double?) -> Double {
        value.flatMap(validPodcastRate) ?? 1
    }

    public static func clampVolume(_ value: Double) -> Double {
        value.isFinite ? min(1, max(0, value)) : 0
    }

    /// The most songs one `playAppleMusic` carries; WatchConnectivity messages stay small.
    public static let appleMusicQueueLimit = 200

    /// The iPhone queue for a tap on `tracks[index]`: the Apple Music songs of the list
    /// (ids without the "am-" prefix), at most `appleMusicQueueLimit` of them, in a window
    /// that keeps the tapped song. Nil when the tapped song is not an Apple Music song.
    public static func appleMusicQueue(_ tracks: [MusicTrack], startAt index: Int)
        -> (songIDs: [String], startAt: Int)? {
        guard tracks.indices.contains(index), tracks[index].source == .appleMusic else { return nil }
        let apple = tracks.enumerated().filter { $0.element.source == .appleMusic }
        guard let pos = apple.firstIndex(where: { $0.offset == index }) else { return nil }
        let ids = apple.map { id in
            id.element.id.hasPrefix("am-") ? String(id.element.id.dropFirst(3)) : id.element.id
        }
        let limit = appleMusicQueueLimit
        let lower = max(0, min(pos - limit / 2, ids.count - limit))
        let upper = min(ids.count, lower + limit)
        return (Array(ids[lower..<upper]), pos - lower)
    }

    /// Digital Crown quarter turns or -/+ steps; one step is 1/16 of full scale.
    public static func steppedVolume(from volume: Double, steps: Int) -> Double {
        clampVolume(clampVolume(volume) + Double(steps) * volumeStep)
    }
}

/// Throttle for iPhone -> watch state pushes.
///
/// Rules:
/// - The first state, track text/duration changes, play/pause changes and volume
///   changes are sent immediately.
/// - A seek or stall (actual position differs from the extrapolated one by more
///   than 1.5 s) is sent immediately.
/// - Elapsed-time-only updates while playing are sent at most once every 2 s.
/// - While paused and otherwise unchanged nothing is sent.
/// - Artwork bytes do not make a state "changed" (the phone sends the thumbnail
///   once per artwork and the watch keeps it).
public struct WatchRemoteThrottle: Sendable {
    public static let progressInterval: TimeInterval = 2.0
    public static let elapsedTolerance: TimeInterval = 1.5
    public static let volumeTolerance: Double = 0.005
    public static let durationTolerance: TimeInterval = 0.5

    public private(set) var lastSent: WatchRemoteState?
    public private(set) var lastSentAt: TimeInterval?
    public private(set) var hasSent = false

    public init() {}

    public mutating func reset() {
        lastSent = nil
        lastSentAt = nil
        hasSent = false
    }

    /// True when the state should be sent now; records it as sent when true.
    public mutating func allow(_ current: WatchRemoteState?, at now: TimeInterval, force: Bool = false) -> Bool {
        let send: Bool
        if force || !hasSent {
            send = true
        } else {
            switch (lastSent, current) {
            case (nil, nil):
                send = false
            case let (p?, c?):
                if Self.structuralChange(from: p, to: c) {
                    send = true
                } else {
                    let last = lastSentAt ?? now
                    let expected = p.elapsed(at: now, receivedAt: last)
                    if abs(expected - c.elapsed) > Self.elapsedTolerance {
                        send = true
                    } else if c.isPlaying && now - last >= Self.progressInterval {
                        send = true
                    } else {
                        send = false
                    }
                }
            case (_?, nil), (nil, _?):
                send = true
            }
        }
        if send {
            lastSent = current
            lastSentAt = now
            hasSent = true
        }
        return send
    }

    public static func structuralChange(from p: WatchRemoteState, to c: WatchRemoteState) -> Bool {
        p.title != c.title || p.artist != c.artist || p.album != c.album
            || p.isPlaying != c.isPlaying
            || abs(p.duration - c.duration) > durationTolerance
            || abs(p.volume - c.volume) > volumeTolerance
            || p.passToken != c.passToken || p.isLive != c.isLive
            || p.podcastRate != c.podcastRate || p.isPodcast != c.isPodcast
            || p.isShuffle != c.isShuffle || p.repeatMode != c.repeatMode
            || p.sleepMinutes != c.sleepMinutes
            || p.upNextEditable != c.upNextEditable || p.upNext != c.upNext
            || p.lyricTranslations != c.lyricTranslations
            || p.transcript != c.transcript || p.stars != c.stars || p.isVideo != c.isVideo
    }
}

/// The watch cover thumbnail: at most 120 px on the long side, JPEG.
public enum WatchRemoteArtwork {
    public static let maxPixel = 120
    /// Aim for this many bytes; the phone lowers JPEG quality until it fits.
    public static let maxBytes = 12_000

    /// Pixel dimensions preserving aspect ratio, never enlarging.
    public static func pixelSize(width: Int, height: Int, maxPixel: Int = maxPixel) -> (width: Int, height: Int) {
        guard width > 0, height > 0 else { return (0, 0) }
        let long = max(width, height)
        guard long > maxPixel else { return (width, height) }
        let scale = Double(maxPixel) / Double(long)
        return (max(1, Int((Double(width) * scale).rounded())),
                max(1, Int((Double(height) * scale).rounded())))
    }
}
