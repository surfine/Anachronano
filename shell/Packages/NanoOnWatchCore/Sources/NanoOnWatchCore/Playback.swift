import Foundation

public enum PlaybackSpeed: Double, CaseIterable, Codable, Sendable {
    case normal = 1.0
    case double = 2.0
    case half = 0.5

    /// User guide p.22: tap to change speed, normal → double → half.
    public mutating func cycle() {
        switch self {
        case .normal: self = .double
        case .double: self = .half
        case .half: self = .normal
        }
    }

    public var iconAsset: String {
        switch self {
        case .normal: "n6_1157"
        case .double: "n6_1158"
        case .half: "n6_1159"
        }
    }
}

public enum RepeatMode: String, CaseIterable, Codable, Sendable {
    case off
    case one
    case all

    /// User guide p.20: tap once for "all", again for "one", again for off.
    public mutating func cycle() {
        switch self {
        case .off: self = .all
        case .all: self = .one
        case .one: self = .off
        }
    }
}

/// A small, seedable generator (SplitMix64) so a shuffle can be reproduced in tests.
public struct SeededGenerator: RandomNumberGenerator, Sendable {
    private var state: UInt64
    public init(seed: UInt64) { state = seed }
    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// What the nano is playing. This is state only: the app's audio engine reads it,
/// plays the file, and reports time and the end of a track back
/// (`sync(elapsed:)`, `trackDidFinish()`). Nothing here advances on its own.
public struct PlaybackState: Equatable, Sendable {
    /// The play order. When shuffle is on this is the shuffled order.
    public private(set) var queue: [MusicTrack] = []
    /// The order the list was in when it was started, restored when shuffle goes off.
    public private(set) var listOrder: [MusicTrack] = []
    public private(set) var currentIndex: Int = 0
    public var isPlaying: Bool = false
    /// Seconds into the current track, as last reported by the engine.
    public private(set) var elapsed: TimeInterval = 0
    public var repeatMode: RepeatMode = .off
    public private(set) var isShuffle: Bool = false
    public var speed: PlaybackSpeed = .normal
    public var volume: Double = 0.65
    /// Changes every time a track (re)starts, so the engine reloads even when the
    /// same track is started again.
    public private(set) var trackToken: Int = 0
    /// A seek the engine has not applied yet.
    public private(set) var pendingSeek: TimeInterval?
    private var shuffleSeed: UInt64

    public init(seed: UInt64 = UInt64.random(in: 0...UInt64.max)) {
        shuffleSeed = seed
    }

    public var currentTrack: MusicTrack? {
        guard queue.indices.contains(currentIndex) else { return nil }
        return queue[currentIndex]
    }


    /// Equal in everything but the reported time.
    public func isEqualIgnoringElapsed(_ other: PlaybackState) -> Bool {
        var copy = self
        copy.elapsed = other.elapsed
        return copy == other
    }

    // MARK: - Starting

    /// Start `tracks` at `index`. Items that cannot play on the watch are left out
    /// (the tapped one is never one of them; the list blocks that tap). With
    /// `shuffled`, the order is shuffled and starts from a random song, as the
    /// "Shuffle" row on the Songs list does.
    public mutating func play(_ tracks: [MusicTrack], startAt index: Int = 0, shuffled: Bool = false, resumeAt: TimeInterval = 0) {
        let wanted = tracks.indices.contains(index) ? tracks[index].id : nil
        let playable = tracks.filter(\.isPlayable)
        guard !playable.isEmpty else { return }
        listOrder = playable
        let start = playable.firstIndex { $0.id == wanted } ?? 0
        if shuffled {
            isShuffle = true
            queue = Self.shuffledOrder(playable, keepingFirst: nil, seed: nextSeed())
            currentIndex = 0
        } else if isShuffle {
            queue = Self.shuffledOrder(playable, keepingFirst: playable[start].id, seed: nextSeed())
            currentIndex = 0
        } else {
            queue = playable
            currentIndex = start
        }
        startCurrent(at: resumeAt)
    }

    /// Tap on the shuffle control: shuffle what is left around the current track,
    /// or put the list back in order and keep playing the same track.
    public mutating func toggleShuffle() {
        guard let current = currentTrack else {
            isShuffle.toggle()
            return
        }
        if isShuffle {
            isShuffle = false
            queue = listOrder
            currentIndex = queue.firstIndex { $0.id == current.id } ?? 0
        } else {
            isShuffle = true
            queue = Self.shuffledOrder(listOrder, keepingFirst: current.id, seed: nextSeed())
            currentIndex = 0
        }
    }

    /// The tracks in a random order (Fisher–Yates with a seeded generator). With
    /// `keepingFirst`, that track leads and the rest are shuffled behind it.
    public static func shuffledOrder(_ tracks: [MusicTrack], keepingFirst id: String?, seed: UInt64) -> [MusicTrack] {
        var rng = SeededGenerator(seed: seed)
        var rest = tracks
        var head: [MusicTrack] = []
        if let id, let i = rest.firstIndex(where: { $0.id == id }) {
            head = [rest.remove(at: i)]
        }
        rest.shuffle(using: &rng)
        return head + rest
    }

    // MARK: - Transport

    public mutating func togglePlayPause() {
        guard currentTrack != nil else { return }
        isPlaying.toggle()
    }

    /// Removes an upcoming track at `offset` (0 = next track after `currentIndex`).
    public mutating func removeUpNext(at offset: Int) {
        let target = currentIndex + 1 + offset
        guard target > currentIndex, queue.indices.contains(target) else { return }
        let removed = queue.remove(at: target)
        if let idx = listOrder.firstIndex(where: { $0.id == removed.id }) {
            listOrder.remove(at: idx)
        }
    }

    /// Jumps directly to an upcoming track at `offset` (0 = next track after `currentIndex`).
    public mutating func jumpToUpNext(at offset: Int) {
        let target = currentIndex + 1 + offset
        guard target > currentIndex, queue.indices.contains(target) else { return }
        currentIndex = target
        startCurrent(at: 0)
    }

    /// Next track. At the end of the list it wraps with repeat all, otherwise the
    /// queue ends: back to the first track, stopped.
    public mutating func nextTrack() {
        guard !queue.isEmpty else { return }
        if currentIndex + 1 < queue.count {
            currentIndex += 1
            startCurrent()
        } else if repeatMode == .all {
            currentIndex = 0
            startCurrent()
        } else {
            endOfQueue()
        }
    }

    /// User guide p.20: one tap restarts the song, a second (within 3 s) goes back.
    public mutating func previousTrack() {
        guard !queue.isEmpty else { return }
        if elapsed > 3.0 || (currentIndex == 0 && repeatMode != .all) {
            restartCurrent()
        } else {
            currentIndex = currentIndex == 0 ? queue.count - 1 : currentIndex - 1
            startCurrent()
        }
    }

    /// The engine reached the end of the file.
    public mutating func trackDidFinish() {
        guard !queue.isEmpty else { return }
        switch repeatMode {
        case .one:
            restartCurrent()
        case .all:
            currentIndex = (currentIndex + 1) % queue.count
            startCurrent()
        case .off:
            if currentIndex + 1 < queue.count {
                currentIndex += 1
                startCurrent()
            } else {
                endOfQueue()
            }
        }
    }

    public mutating func seek(to time: TimeInterval) {
        guard let track = currentTrack else { return }
        let t = max(0, min(track.duration, time))
        elapsed = t
        pendingSeek = t
    }

    /// Spoken word: "play the last 30 seconds" (user guide p.22).
    public mutating func skipBackward(seconds: TimeInterval = 30) {
        seek(to: elapsed - seconds)
    }

    public mutating func setRating(_ stars: Int) {
        guard queue.indices.contains(currentIndex) else { return }
        let r = max(0, min(5, stars))
        let id = queue[currentIndex].id
        for i in queue.indices where queue[i].id == id { queue[i].rating = r }
        for i in listOrder.indices where listOrder[i].id == id { listOrder[i].rating = r }
    }

    // MARK: - Engine reports

    /// Time reported by the engine. Never moves a pending seek.
    public mutating func sync(elapsed time: TimeInterval) {
        guard pendingSeek == nil else { return }
        elapsed = max(0, time)
    }

    /// The engine applied the pending seek.
    public mutating func didApplySeek() {
        pendingSeek = nil
    }

    /// Swap in fresh copies of the queued tracks (after a sync changed a title or
    /// removed a file). Tracks no longer playable drop out; the current one keeps
    /// playing if it is still there.
    public mutating func refresh(from catalog: (String) -> MusicTrack?) {
        guard !queue.isEmpty else { return }
        let currentID = currentTrack?.id
        queue = queue.compactMap { catalog($0.id) }.filter(\.isPlayable)
        listOrder = listOrder.compactMap { catalog($0.id) }.filter(\.isPlayable)
        if let currentID, let i = queue.firstIndex(where: { $0.id == currentID }) {
            currentIndex = i
        } else {
            currentIndex = 0
            if queue.isEmpty {
                isPlaying = false
                elapsed = 0
                pendingSeek = nil
            } else {
                startCurrent()
                isPlaying = false
            }
        }
    }

    // MARK: - Private

    private mutating func startCurrent(at time: TimeInterval = 0) {
        elapsed = max(0, time)
        pendingSeek = time > 0 ? time : nil
        isPlaying = true
        trackToken &+= 1
    }

    private mutating func restartCurrent() {
        startCurrent()
    }

    private mutating func endOfQueue() {
        currentIndex = 0
        elapsed = 0
        pendingSeek = nil
        isPlaying = false
        trackToken &+= 1
    }

    private mutating func nextSeed() -> UInt64 {
        var rng = SeededGenerator(seed: shuffleSeed)
        shuffleSeed = rng.next()
        return shuffleSeed
    }
}

/// Now Playing's drag scrubber: where the knob sits and what a drag seeks to.
public enum ScrubberMath {
    /// 0…1 along the bar.
    public static func fraction(elapsed: TimeInterval, duration: TimeInterval) -> Double {
        duration > 0 ? max(0, min(1, elapsed / duration)) : 0
    }

    /// The time a touch at `x` (points from the bar's left end) seeks to; nil when the
    /// bar or the track has no length.
    public static func seekTime(atX x: Double, width: Double, duration: TimeInterval) -> TimeInterval? {
        guard duration > 0, width > 0 else { return nil }
        return max(0, min(1, x / width)) * duration
    }
}
