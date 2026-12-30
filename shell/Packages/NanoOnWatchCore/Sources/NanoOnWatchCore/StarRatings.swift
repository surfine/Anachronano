import Foundation

/// The listener's own stars, one table for every screen style and device.
/// Apple Music has no way for an app to write a rating, so ClioPod keeps its own:
/// a song is known by its title and artist, folded and hashed, so the same song
/// from the library, the catalog or a file carries the same stars, and what goes
/// to iCloud names no song. The newest change wins when two devices meet.
public struct StarRatings: Equatable, Sendable {
    public struct Mark: Equatable, Sendable {
        /// 1…5, or 0: cleared here, so an older rating from the library stays hidden.
        public var stars: Int
        /// Whole seconds since 1970.
        public var at: Int

        public init(stars: Int, at: Int) {
            self.stars = min(5, max(0, stars))
            self.at = at
        }
    }

    public private(set) var marks: [String: Mark] = [:]
    /// iCloud's key-value store holds 1 MB for all of the app; a mark is about 30 bytes.
    static let limit = 15_000

    public init() {}

    public var isEmpty: Bool { !marks.values.contains { $0.stars > 0 } }

    /// Sixteen hex digits (FNV-1a, 64 bits) of the folded title and artist.
    public static func key(title: String, artist: String) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in (PlayerName.key(title) + "\u{1F}" + PlayerName.key(artist)).utf8 { h = (h ^ UInt64(b)) &* 0x100_0000_01b3 }
        let hex = String(h, radix: 16)
        return String(repeating: "0", count: 16 - hex.count) + hex
    }

    public static func key(_ song: MusicEntry) -> String { key(title: song.title, artist: song.artist) }

    /// The stars given here; nil when this song was never rated here.
    public func stars(_ key: String) -> Int? { marks[key]?.stars }

    public mutating func set(_ stars: Int, for key: String, at: Date) {
        marks[key] = Mark(stars: stars, at: Int(at.timeIntervalSince1970))
        trim()
    }

    /// Takes over every newer mark of `other`. True when anything changed here.
    @discardableResult
    public mutating func merge(_ other: StarRatings) -> Bool {
        var changed = false
        for (key, theirs) in other.marks {
            if let mine = marks[key] {
                // The same second: the higher one, so both devices settle on one.
                guard (theirs.at, theirs.stars) > (mine.at, mine.stars) else { continue }
            }
            marks[key] = theirs
            changed = true
        }
        if changed { trim() }
        return changed
    }

    private mutating func trim() {
        guard marks.count > Self.limit else { return }
        let old = marks.sorted { ($0.value.at, $0.key) < ($1.value.at, $1.key) }.prefix(marks.count - Self.limit)
        for (key, _) in old { marks[key] = nil }
    }

    // MARK: Lists

    /// The songs with `stars` stars, each once, in the order they came.
    public static func songs(_ songs: [MusicEntry], with stars: Int, rating: (MusicEntry) -> Int) -> [MusicEntry] {
        var seen = Set<String>()
        return songs.filter { $0.kind == .song && rating($0) == stars && seen.insert(key($0)).inserted }
    }
}

/// `{"0f3c…": [4, 1798125549]}`: short, since iCloud's space is small.
extension StarRatings: Codable {
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode([String: [Int]].self)
        marks = raw.compactMapValues { $0.count == 2 ? Mark(stars: $0[0], at: $0[1]) : nil }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(marks.mapValues { [$0.stars, $0.at] })
    }
}
