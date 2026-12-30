import Foundation

/// ClioPod: a podcast episode's timed transcript on its way from iPhone to watch.
///
/// An hour of speech is more than one message holds, so it goes in parts around
/// the listener (`WatchTranscriptFeed`) and the watch puts them together.
public struct WatchRemoteTranscript: Codable, Equatable, Sendable {
    public var episodeID: String?
    public var cues: [PodcastCue]
    /// On-device translated lines (cue index -> translated text), when available.
    public var translations: [Int: String]?
    /// The part of the episode these lines are for. Nil: all of it.
    public var from: Double?
    public var through: Double?

    public init(episodeID: String? = nil, cues: [PodcastCue], translations: [Int: String]? = nil,
                from: Double? = nil, through: Double? = nil) {
        self.episodeID = episodeID
        self.cues = cues
        self.translations = translations
        self.from = from
        self.through = through
    }

    /// The transcript as timed lyrics, so the watch draws it with the same views as song lyrics.
    public var timedLyrics: TimedLyrics {
        TimedLyrics(lines: cues.map { TimedLyrics.Line(time: $0.start, text: $0.text) })
    }

    /// How far the words go on from `position`; nil when there are none there.
    public func reach(from position: Double) -> Double? {
        // A pause between two parts is not a hole; a jump past the end is.
        var end: Double?
        for cue in cues where cue.end >= position - 1 {
            if let e = end { guard cue.start - e < Self.gap else { break } } else if cue.start - position > Self.gap { return nil }
            end = max(end ?? 0, cue.end)
        }
        return end
    }
    private static let gap = 45.0

    /// This transcript with `part` put in its place.
    public func adding(_ part: WatchRemoteTranscript) -> WatchRemoteTranscript {
        guard part.episodeID == episodeID, let from = part.from, let through = part.through else { return part }
        struct Row { var cue: PodcastCue; var line: String? }
        func rows(_ t: WatchRemoteTranscript) -> [Row] {
            t.cues.enumerated().map { Row(cue: $1, line: t.translations?[$0]) }
        }
        let all = (rows(self).filter { $0.cue.start < from || $0.cue.start > through } + rows(part))
            .sorted { $0.cue.start < $1.cue.start }
        var lines: [Int: String] = [:]
        for (i, row) in all.enumerated() { lines[i] = row.line }
        return WatchRemoteTranscript(episodeID: episodeID, cues: all.map(\.cue), translations: lines.isEmpty ? nil : lines,
                                     from: min(from, self.from ?? 0), through: max(through, self.through ?? 0))
    }

    /// The lines from `start` to `end`, no more than `bytes` of them.
    public func part(from start: Double, to end: Double, bytes: Int) -> WatchRemoteTranscript? {
        var out: [PodcastCue] = [], lines: [Int: String] = [:], size = 0
        for (i, cue) in cues.enumerated() where cue.end > start && cue.start < end {
            let line = translations?[i]
            // Times and keys take about as much again as a short line.
            size += cue.text.utf8.count + (line?.utf8.count ?? 0) + 70
            if size > bytes, !out.isEmpty { break }
            if let line { lines[out.count] = line }
            out.append(cue)
        }
        guard let first = out.first, let last = out.last else { return nil }
        return WatchRemoteTranscript(episodeID: episodeID, cues: out, translations: lines.isEmpty ? nil : lines,
                                     from: first.start, through: last.start)
    }

    /// Compressed: text and times come down to about a fifth.
    public func packed() -> Data? {
        (try? JSONEncoder().encode(self)).flatMap { try? ($0 as NSData).compressed(using: .lzfse) as Data }
    }

    public init?(packed data: Data) {
        guard let raw = try? (data as NSData).decompressed(using: .lzfse) as Data,
              let transcript = try? JSONDecoder().decode(WatchRemoteTranscript.self, from: raw) else { return nil }
        self = transcript
    }

    /// Everything, in parts of at most `bytes`.
    public func parts(bytes: Int) -> [WatchRemoteTranscript] {
        var out: [WatchRemoteTranscript] = []
        var at = -1.0
        while let next = part(from: at, to: .greatestFiniteMagnitude, bytes: bytes) {
            out.append(next)
            guard let last = next.cues.last, let more = cues.first(where: { $0.start > last.start }) else { break }
            // `part` takes lines by their end: just past this one's.
            at = max(last.end, more.start)
        }
        return out
    }
}

/// Decides which lines go to the watch next while the iPhone plays.
public struct WatchTranscriptFeed: Sendable {
    private var episodeID: String?
    private var from = 0.0
    private var through = 0.0
    private var translated = 0

    public static let behind = 90.0
    public static let ahead = 600.0
    /// With less than this in hand the watch gets more.
    public static let low = 240.0
    /// One message holds 64 KB; the cover may travel in the same one.
    public static let bytes = 26_000

    public init() {}

    public mutating func reset() { self = WatchTranscriptFeed() }

    /// The part to send now, or nil when the watch has what it needs.
    /// Call `sent(_:)` once it is on its way.
    public func next(of all: WatchRemoteTranscript, at position: Double) -> WatchRemoteTranscript? {
        guard let part = all.part(from: position - Self.behind, to: position + Self.ahead, bytes: Self.bytes),
              let end = part.through else { return nil }
        guard episodeID == all.episodeID, position >= from - 1, position <= through + 60 else { return part }
        if (part.translations?.count ?? 0) > translated, end >= through { return part }
        return through - position < Self.low && end > through + 1 ? part : nil
    }

    public mutating func sent(_ part: WatchRemoteTranscript) {
        // Parts that follow on from each other are one stretch on the watch.
        let joins = episodeID == part.episodeID && (part.from ?? 0) <= through + 1 && (part.through ?? 0) >= from
        from = joins ? min(from, part.from ?? 0) : part.from ?? 0
        through = joins ? max(through, part.through ?? 0) : part.through ?? 0
        episodeID = part.episodeID
        translated = part.translations?.count ?? 0
    }
}
