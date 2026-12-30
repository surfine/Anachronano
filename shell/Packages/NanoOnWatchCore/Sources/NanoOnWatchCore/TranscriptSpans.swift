import Foundation

/// The stretches of an episode that have been transcribed so far.
///
/// A long episode is transcribed a little ahead of the listener, from wherever
/// they are, so there can be gaps: listened to the start, then jumped to the end.
public struct TranscriptSpans: Codable, Equatable, Sendable {
    public struct Span: Codable, Equatable, Sendable {
        public var start: Double
        public var end: Double
        public var cues: [PodcastCue]
        public init(start: Double, end: Double, cues: [PodcastCue]) {
            self.start = start
            self.end = end
            self.cues = cues
        }
    }

    public private(set) var spans: [Span] = []
    /// The episode's end was reached from its last stretch.
    public private(set) var reachedEnd = false

    public init() {}

    /// A transcript that covers everything (the publisher's own).
    public init(whole cues: [PodcastCue]) {
        spans = [Span(start: 0, end: .greatestFiniteMagnitude, cues: cues)]
        reachedEnd = true
    }

    public var isEmpty: Bool { spans.allSatisfy(\.cues.isEmpty) }
    public var cues: [PodcastCue] { spans.flatMap(\.cues) }

    /// How far the transcript goes on without a gap from `time`; nil when there is none there.
    public func covered(from time: Double) -> Double? {
        guard let span = spans.first(where: { $0.start - Self.seam <= time && time < $0.end }) else { return nil }
        return reachedEnd && span == spans.last ? .greatestFiniteMagnitude : span.end
    }

    /// Where the next stretch after `time` starts: transcribing can stop there.
    public func nextStart(after time: Double) -> Double? {
        spans.first { $0.start > time }?.start
    }

    /// Where to go on transcribing for a listener at `time`, or nil when
    /// `ahead` seconds are there already.
    ///
    /// It goes on from the last line, which is heard again: the recording was
    /// cut there and the line may have ended too early.
    public func resumePoint(at time: Double, ahead: Double) -> Double? {
        guard let end = covered(from: time) else {
            // A little earlier: the listener is in the middle of a sentence.
            return max(0, time - 3)
        }
        guard end - time < ahead else { return nil }
        guard let span = spans.first(where: { $0.end == end }), let last = span.cues.last,
              last.start > span.start, end - last.start < 30 else { return end }
        return last.start
    }

    /// Puts in what was heard from `start` to `end`. What was there before in
    /// that stretch gives way.
    public mutating func put(_ cues: [PodcastCue], from start: Double, to end: Double, atEnd: Bool = false) {
        guard end > start else { return }
        var new = Span(start: start, end: end, cues: cues.filter { $0.start >= start - Self.seam })
        var rest: [Span] = []
        for old in spans {
            if old.end < start - Self.seam || old.start > end + Self.seam { rest.append(old); continue }
            let before = old.cues.filter { $0.start < start - 0.05 }
            let after = old.cues.filter { $0.start >= end - 0.05 && $0.start > (new.cues.last?.start ?? -1) }
            new = Span(start: min(old.start, new.start), end: max(old.end, new.end), cues: before + new.cues + after)
        }
        spans = (rest + [new]).sorted { $0.start < $1.start }
        if atEnd { reachedEnd = true }
    }

    /// Stretches closer than this are one.
    private static let seam = 0.75
}
