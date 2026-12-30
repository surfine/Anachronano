import Foundation

// ClioPod keeps the order of the queue it hands to the system's Music player,
// because the system shows an app only the song playing. To know where in that
// order the player is, the song it reports has to be recognised: the system may
// report it under another ID than the one it was queued with (a library song
// comes back as its catalog twin, and the other way round).

/// What a song is recognised by.
public struct QueueSongKey: Equatable, Sendable {
    /// Every ID the song is known by: library, catalog, store.
    public var ids: Set<String>
    public var title: String
    public var artist: String
    public var duration: TimeInterval?

    public init(ids: Set<String>, title: String, artist: String, duration: TimeInterval? = nil) {
        self.ids = ids.filter { !$0.isEmpty && $0 != "0" }
        self.title = title
        self.artist = artist
        self.duration = duration.flatMap { $0 > 0 ? $0 : nil }
    }

    /// The same recording: a common ID, or the same names at the same length.
    public func matches(_ other: QueueSongKey) -> Bool {
        !ids.isDisjoint(with: other.ids) || matchesByName(other)
    }

    func matchesByName(_ other: QueueSongKey) -> Bool {
        func same(_ a: String, _ b: String) -> Bool {
            a.compare(b, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) == .orderedSame
        }
        guard !title.isEmpty, same(title, other.title), same(artist, other.artist) else { return false }
        guard let a = duration, let b = other.duration else { return true }
        return abs(a - b) <= 2
    }
}

public enum QueueLocator {
    /// Where `current` is in `order`. The place the system names wins when that
    /// song fits; otherwise the nearest one from the `last` known place on, so
    /// a song queued twice is not taken for its first copy. Nil: not our queue.
    public static func index(of current: QueueSongKey, in order: [QueueSongKey],
                             systemIndex: Int? = nil, last: Int? = nil) -> Int? {
        if let systemIndex, order.indices.contains(systemIndex), order[systemIndex].matches(current) { return systemIndex }
        var places = order.indices.filter { !order[$0].ids.isDisjoint(with: current.ids) }
        if places.isEmpty { places = order.indices.filter { order[$0].matchesByName(current) } }
        guard let last else { return places.first }
        return places.first { $0 >= last } ?? places.last
    }
}

extension UpNextEdit {
    /// The player went on to the song `reached` in the old order while a new
    /// order was still on its way to it. The song takes its place after the one
    /// that was playing (`current`), and nothing in between is lost. A song that
    /// was already behind is a step back.
    public static func follow(_ order: [String], at current: Int, reached: String) -> (order: [String], place: Int) {
        guard order.indices.contains(current), order[current] != reached else { return (order, current) }
        if let behind = order[..<current].lastIndex(of: reached) { return (order, behind) }
        var order = order
        if let ahead = order[(current + 1)...].firstIndex(of: reached) { order.remove(at: ahead) }
        order.insert(reached, at: current + 1)
        return (order, current + 1)
    }
}
