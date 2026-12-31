import Foundation
import NanoOnWatchCore

/// What the watch's Smart Stack needs beyond the now playing snapshot (12-20 H11):
/// the lyrics laid out on the wall clock, so the widget can show the line being
/// sung from a timeline written ahead, and the newest pass in Ice. The watch app
/// writes it into the App Group; the widget extension reads it.
nonisolated struct ClioWristLyrics: Codable, Equatable, Sendable {
    struct Line: Codable, Equatable, Sendable {
        let at: Date
        let text: String
    }

    /// Lines with words, each at the moment it starts; empty when nothing is sung.
    var lines: [Line]
    var isPlaying: Bool

    /// The line sung at `date`, if any.
    func line(at date: Date) -> String? {
        guard isPlaying else { return nil }
        return lines.last { $0.at <= date }?.text
    }

    /// The line after the one sung at `date`.
    func next(after date: Date) -> String? {
        guard isPlaying else { return nil }
        return lines.first { $0.at > date }?.text
    }

    /// Lays synced lyrics out from now, given where the song is. At most `limit`
    /// lines ahead: widget timelines are kept short.
    static func laidOut(_ lyrics: TimedLyrics?, elapsed: TimeInterval, isPlaying: Bool,
                        now: Date = Date(), lead: TimeInterval = 0.15, limit: Int = 60) -> ClioWristLyrics {
        guard let lyrics, lyrics.isSynced, isPlaying else { return ClioWristLyrics(lines: [], isPlaying: isPlaying) }
        let start = now.addingTimeInterval(-elapsed - lead)
        var out: [Line] = []
        let current = lyrics.index(at: elapsed + lead)
        for index in lyrics.lines.indices where index >= max(0, current) {
            let line = lyrics.lines[index]
            guard let t = line.time, !line.text.isEmpty else { continue }
            out.append(Line(at: start.addingTimeInterval(t), text: line.text))
            if out.count >= limit { break }
        }
        return ClioWristLyrics(lines: out, isPlaying: isPlaying)
    }
}

/// The newest pass waiting in Ice, for the Ice card in the Smart Stack.
nonisolated struct ClioWristIce: Codable, Equatable, Sendable {
    var count: Int
    var title: String
    var sender: String?
    var received: Date

    /// 1 when it just arrived, 0 when it melts.
    func remaining(at date: Date) -> Double {
        max(0, min(1, 1 - date.timeIntervalSince(received) / IceBox.lifetime))
    }
}

nonisolated enum ClioWristStore {
    private static let lyricsKey = "cliopod.wrist.lyrics.v1"
    private static let iceKey = "cliopod.wrist.ice.v2"

    private static var defaults: UserDefaults? { UserDefaults(suiteName: AppIdentity.appGroupID) }

    static func save(lyrics: ClioWristLyrics) {
        defaults?.set(try? JSONEncoder().encode(lyrics), forKey: lyricsKey)
    }

    static func lyrics() -> ClioWristLyrics? {
        defaults?.data(forKey: lyricsKey).flatMap { try? JSONDecoder().decode(ClioWristLyrics.self, from: $0) }
    }

    static func save(ice: ClioWristIce?) {
        defaults?.set(ice.flatMap { try? JSONEncoder().encode($0) }, forKey: iceKey)
    }

    static func ice() -> ClioWristIce? {
        defaults?.data(forKey: iceKey).flatMap { try? JSONDecoder().decode(ClioWristIce.self, from: $0) }
    }
}
