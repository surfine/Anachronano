import Foundation

// Where each of a person's devices stopped. Every device writes only its own
// entry in the person's iCloud and reads the others'. Nothing starts, stops or
// moves by itself elsewhere: another device's place is only offered.

/// One device's place: what it plays or played last, and how far it was.
public struct ClioSpot: Codable, Equatable, Identifiable, Sendable {
    public enum Device: String, Codable, Sendable {
        case iPhone, iPad, watch

        /// Apple's names, the same in every language.
        public var name: String {
            switch self {
            case .iPhone: "iPhone"
            case .iPad: "iPad"
            case .watch: "Apple Watch"
            }
        }
    }

    /// A song waiting after the one playing.
    public struct Track: Codable, Equatable, Sendable {
        public var title: String
        public var artist: String
        /// Apple Music's number for it, the same on every device.
        public var catalogID: String?
        public var duration: TimeInterval?

        public init(title: String, artist: String, catalogID: String? = nil, duration: TimeInterval? = nil) {
            self.title = title
            self.artist = artist
            self.catalogID = catalogID
            self.duration = duration
        }
    }

    public static let queueLimit = 25

    /// In place of a catalog ID for a song known by its name only: a pass
    /// without an ID is not read (`PassPayload.decode`).
    public static let byName = "by-name"

    /// The pass the watch sends to the iPhone.
    public var sendable: PassPayload {
        var sent = pass
        if sent.id.isEmpty { sent.id = Self.byName }
        return sent
    }

    /// The device, not the person: an identifier only this app sees.
    public var id: String
    public var device: Device
    /// A song (its `id` is a catalog ID or empty), an episode or a station.
    /// `start` is the second it was at.
    public var pass: PassPayload
    public var duration: TimeInterval?
    public var isPlaying: Bool
    public var at: Date
    public var next: [Track]

    public init(id: String, device: Device, pass: PassPayload, duration: TimeInterval? = nil,
                isPlaying: Bool, at: Date, next: [Track] = []) {
        self.id = id
        self.device = device
        self.pass = pass
        self.duration = duration
        self.isPlaying = isPlaying
        self.at = at
        self.next = Array(next.prefix(Self.queueLimit))
    }

    /// The place as it is at `date`. A device whose app is suspended says no
    /// more, so its song is taken to play on to its end, then the next one is
    /// offered from its beginning. Nil when nothing is left.
    public func current(at date: Date) -> ClioSpot? {
        guard isPlaying, pass.kind != .station else { return self }
        let position = (pass.start ?? 0) + max(0, date.timeIntervalSince(at))
        guard let duration, duration > 0, position >= duration - 2 else {
            var here = self
            // Without a length nothing tells whether it still plays.
            if duration != nil { here.pass.start = position.rounded(.down) }
            return here
        }
        guard pass.kind == .song, let following = next.first else { return nil }
        var here = self
        here.pass = PassPayload(kind: .song, id: following.catalogID ?? "", title: following.title,
                                subtitle: following.artist, start: 0)
        here.duration = following.duration
        here.next = Array(next.dropFirst())
        return here
    }

    /// Whether writing `other` instead would tell the other devices anything new.
    public func saysTheSame(as other: ClioSpot) -> Bool {
        guard pass.kind == other.pass.kind, pass.id == other.pass.id, pass.title == other.pass.title,
              pass.subtitle == other.pass.subtitle, isPlaying == other.isPlaying, next == other.next else { return false }
        let moved = isPlaying ? other.at.timeIntervalSince(at) : 0
        return abs((other.pass.start ?? 0) - (pass.start ?? 0) - moved) < 3
    }

    /// The same thing still playing, only its position off (a podcast at 1.5×,
    /// a short seek): iCloud wants few writes, so this waits.
    public func isTooSoon(after last: ClioSpot) -> Bool {
        isPlaying && last.isPlaying && pass.kind == last.pass.kind && pass.id == last.pass.id
            && pass.title == last.pass.title && pass.subtitle == last.pass.subtitle && next == last.next
            && (0..<45).contains(at.timeIntervalSince(last.at))
    }
}

public enum ClioSpots {
    /// An offer is for picking up again soon, not a history.
    public static let songAge: TimeInterval = 2 * 24 * 3600
    public static let episodeAge: TimeInterval = 14 * 24 * 3600

    /// What this device offers to go on with: the newest place of another
    /// device, unless this one played later or is at the same spot already.
    public static func offer(from places: [ClioSpot], for me: String, here: ClioSpot?, now: Date) -> ClioSpot? {
        let others = places.filter { p in
            p.id != me && p.at <= now.addingTimeInterval(300)
                && now.timeIntervalSince(p.at) < (p.pass.kind == .episode ? episodeAge : songAge)
        }
        guard let newest = others.max(by: { $0.at < $1.at }) else { return nil }
        if let here, here.isPlaying || here.at >= newest.at { return nil }
        guard let place = newest.current(at: now) else { return nil }
        if let here, here.pass.kind == place.pass.kind, here.pass.title == place.pass.title,
           here.pass.subtitle == place.pass.subtitle,
           abs((here.pass.start ?? 0) - (place.pass.start ?? 0)) < 15 { return nil }
        return place
    }
}

/// How far an episode was heard, and when that was so.
public struct ClioEpisodeMark: Codable, Equatable, Sendable {
    public var feed: String
    public var episode: String
    public var position: TimeInterval
    public var played: Bool
    public var at: Date

    public init(feed: String, episode: String, position: TimeInterval, played: Bool, at: Date) {
        self.feed = feed
        self.episode = episode
        self.position = position
        self.played = played
        self.at = at
    }

    public var key: String { feed + "\u{1f}" + episode }
}

/// One device's marks, newest first. The newest mark of an episode counts,
/// whichever device made it.
public struct ClioEpisodeMarks: Codable, Equatable, Sendable {
    public static let limit = 200
    public private(set) var marks: [ClioEpisodeMark] = []

    public init() {}

    public mutating func note(_ mark: ClioEpisodeMark) {
        marks.removeAll { $0.key == mark.key }
        marks.insert(mark, at: 0)
        if marks.count > Self.limit { marks.removeLast(marks.count - Self.limit) }
    }

    /// The marks of other devices that are newer than this one's own.
    public func news(from others: [ClioEpisodeMarks]) -> [ClioEpisodeMark] {
        let mine = Dictionary(marks.map { ($0.key, $0.at) }, uniquingKeysWith: max)
        var newest: [String: ClioEpisodeMark] = [:]
        for mark in others.flatMap(\.marks) where mark.at > mine[mark.key] ?? .distantPast {
            if let known = newest[mark.key], known.at >= mark.at { continue }
            newest[mark.key] = mark
        }
        return newest.values.sorted { $0.at > $1.at }
    }
}
