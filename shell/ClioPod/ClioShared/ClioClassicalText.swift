import Foundation
import NanoOnWatchCore

/// How ClioPod writes a classical work and its movements, everywhere it
/// shows one: the work is the title, the movement goes under it, and the
/// composer comes before the performers.
nonisolated enum ClioClassicalText {
    /// "Movement 2 of 4: Allegretto" (第 2 樂章／共 4　Allegretto).
    static func movementLine(_ c: ClassicalInfo) -> String? {
        let name = c.movementName.flatMap { $0.isEmpty ? nil : $0 }
        switch (c.movementNumber, c.movementCount, name) {
        case let (n?, m?, name?):
            return String(localized: "Movement \(n) of \(m): \(name)")
        case let (n?, m?, nil):
            return String(localized: "Movement \(n) of \(m)")
        case let (n?, nil, name?):
            return String(localized: "Movement \(n): \(name)")
        case let (n?, nil, nil):
            return String(localized: "Movement \(n)")
        case let (nil, _, name?):
            return name
        case (nil, _, nil):
            return nil
        }
    }

    /// "Op. 92" and "No. 7" stay on one line where a narrow title wraps.
    static func keepingNumbers(_ title: String) -> String {
        title.replacingOccurrences(of: #"\b(Op\.|No\.|K\.|KV|BWV|HWV|RV|WoO|D\.) (?=\d)"#,
                                   with: "$1\u{00A0}", options: .regularExpression)
    }

    /// "IV", as an album writes a movement's number.
    static func roman(_ n: Int) -> String {
        ClassicalInfo(work: "", movementNumber: n).shortMovement ?? String(n)
    }

    /// A song after the one playing: within the same work only its movement
    /// ("III. Presto"), else the work or the song's own title.
    static func upNextTitle(_ song: MusicEntry, playing: ClassicalInfo?) -> String {
        guard let c = song.classicalInfo else { return song.title }
        if let playing, playing.work == c.work, playing.composer == c.composer,
           let short = c.shortMovement {
            return short
        }
        return [c.work, c.shortMovement].compactMap { $0 }.joined(separator: ": ")
    }
}
