import Foundation

/// The order of the Home words, and which are out of sight. Kept by name: a word a
/// later version adds takes its place after the one it follows by default, and a
/// name no version knows any more is dropped.
public struct WordArrangement: Codable, Equatable, Sendable {
    public private(set) var order: [String]
    public private(set) var hidden: Set<String>

    public init(order: [String] = [], hidden: Set<String> = []) {
        self.order = order
        self.hidden = hidden
    }

    /// Every word in the listener's order, hidden ones too.
    public func all(_ words: [String]) -> [String] {
        let known = Set(words)
        var seen = Set<String>()
        var list = order.filter { known.contains($0) && seen.insert($0).inserted }
        for (i, word) in words.enumerated() where !seen.contains(word) {
            // After the nearest word before it that is already placed.
            let before = words[..<i].last { seen.contains($0) }
            let at = before.flatMap { list.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
            list.insert(word, at: at)
            seen.insert(word)
        }
        return list
    }

    /// The words on Home. `kept` is always there: the way back to Settings.
    public func shown(_ words: [String], keeping kept: String) -> [String] {
        all(words).filter { $0 == kept || !hidden.contains($0) }
    }

    /// Where a row was and, as a list's move counts, where it goes.
    public mutating func move(from: Int, to: Int, in words: [String]) {
        var list = all(words)
        guard list.indices.contains(from), (0...list.count).contains(to) else { return }
        let word = list.remove(at: from)
        list.insert(word, at: to > from ? to - 1 : to)
        order = list
    }

    public mutating func setHidden(_ word: String, _ on: Bool) {
        if on { hidden.insert(word) } else { hidden.remove(word) }
    }

    public var isDefault: Bool { order.isEmpty && hidden.isEmpty }
}
