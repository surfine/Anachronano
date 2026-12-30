import Foundation

/// Editing up next by hand (ClioPod F9b, 2026-12-21): moves and removals of
/// the songs after the current one. The order is the whole queue, played and
/// not; only the part after `current` changes.
public enum UpNextEdit {
    /// The songs after `current`; nil when `current` is not in the order.
    public static func upcoming(_ order: [String], current: String) -> [String]? {
        order.firstIndex(of: current).map { Array(order[($0 + 1)...]) }
    }

    /// `from`/`to` index the upcoming songs, as a list's move does.
    public static func move(_ order: [String], current: String, from: IndexSet, to: Int) -> [String]? {
        order.firstIndex(of: current).flatMap { move(order, at: $0, from: from, to: to) }
    }

    /// The same, with the current song named by its place (it may be queued twice).
    public static func move(_ order: [String], at i: Int, from: IndexSet, to: Int) -> [String]? {
        guard order.indices.contains(i) else { return nil }
        var rest = Array(order[(i + 1)...])
        guard from.allSatisfy(rest.indices.contains), (0...rest.count).contains(to) else { return nil }
        let moving = from.map { rest[$0] }
        let before = from.filter { $0 < to }.count
        for index in from.sorted(by: >) { rest.remove(at: index) }
        rest.insert(contentsOf: moving, at: to - before)
        return Array(order[...i]) + rest
    }

    /// `offsets` index the upcoming songs.
    public static func remove(_ order: [String], current: String, at offsets: IndexSet) -> [String]? {
        order.firstIndex(of: current).flatMap { remove(order, at: $0, offsets: offsets) }
    }

    public static func remove(_ order: [String], at i: Int, offsets: IndexSet) -> [String]? {
        guard order.indices.contains(i) else { return nil }
        var rest = Array(order[(i + 1)...])
        guard offsets.allSatisfy(rest.indices.contains) else { return nil }
        for index in offsets.sorted(by: >) { rest.remove(at: index) }
        return Array(order[...i]) + rest
    }
}
