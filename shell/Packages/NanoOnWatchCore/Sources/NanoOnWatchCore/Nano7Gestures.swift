import Foundation

// The nano 7 gestures the iPhone app adds on top of swipe back, Home paging and the Home
// button (Nano7Interaction.swift, Nano7HomeButton.swift). Source for each behaviour: the
// iPod nano User Guide (7th generation, 2012 and 2015 editions, "Use Multi-Touch",
// "Music and Other Audio"); firmware strings from SilverDB 1.1.2 where they exist. The
// numbers (thresholds, rates, speeds) are not in the guide and were not measurable on the
// emulator: each is marked inferred. docs/NANO7-PHONE-SKIN.md「nano 7 手勢對照」lists them.

/// Now Playing's previous button.
///
/// Guide: "Start a song over: Tap ⏮. Play the previous song: Tap ⏮ twice." So the first
/// tap restarts a song that has been playing, and a tap right after that (the song is
/// now near its start) goes to the previous song.
public enum PlayerPreviousButton {
    public enum Action: Equatable, Sendable { case restart, previous }

    /// Played longer than this, a tap restarts the song. Inferred (iOS uses about 3 s).
    public static let restartAfter: TimeInterval = 3

    public static func action(elapsed: TimeInterval) -> Action {
        elapsed > restartAfter ? .restart : .previous
    }
}

/// Touch and hold ⏮ or ⏭ to rewind or fast-forward.
///
/// Guide: "Fast-forward or rewind a song: Press and hold ⏮ or ⏭." Firmware strings
/// 0x0dad0b49 "Rewinding music", 0x0dad0b4a "Fast-forwarding music". A release before
/// `holdThreshold` is a tap (skip or previous); after it the song was scanned and the
/// release only stops the scan. Threshold and rates are inferred.
public struct PlayerScan: Equatable, Sendable {
    public enum Direction: Equatable, Sendable { case forward, backward }

    public static let holdThreshold: TimeInterval = 0.5
    /// How often the app seeks while scanning.
    public static let tick: TimeInterval = 0.25
    /// Seconds of song per second held: slower for the first `slowFor` seconds, then faster.
    public static let slowRate: Double = 4
    public static let fastRate: Double = 12
    public static let slowFor: TimeInterval = 3

    public let direction: Direction
    public let startPosition: TimeInterval
    public let duration: TimeInterval
    public let pressedAt: TimeInterval

    public init(direction: Direction, startPosition: TimeInterval, duration: TimeInterval, pressedAt: TimeInterval) {
        self.direction = direction
        self.startPosition = startPosition
        self.duration = duration
        self.pressedAt = pressedAt
    }

    public func isScanning(at time: TimeInterval) -> Bool {
        time - pressedAt >= Self.holdThreshold
    }

    /// Song position to seek to at `time`; nil before the hold starts scanning.
    public func position(at time: TimeInterval) -> TimeInterval? {
        guard isScanning(at: time) else { return nil }
        let s = time - pressedAt - Self.holdThreshold
        let travel = Self.slowRate * min(s, Self.slowFor) + Self.fastRate * max(0, s - Self.slowFor)
        let p = direction == .forward ? startPosition + travel : startPosition - travel
        return min(max(0, p), max(0, duration))
    }

    /// The finger lifted at `time`: true when it was a tap (run the button's tap action).
    public func releaseIsTap(at time: TimeInterval) -> Bool { !isScanning(at: time) }
}

/// Dragging the playhead along the track position control.
///
/// Guide: "Drag the playhead along the track position control. Slide your finger down to
/// slow the rate for greater precision. The farther down you slide your finger, the
/// smaller the increments." So the playhead moves with the finger's horizontal motion
/// (it does not jump to where the finger lands), scaled by how far below the control
/// the finger is. Zone heights and rates are inferred (iOS: hi-speed, half, quarter, fine).
public struct PlayerScrubber: Equatable, Sendable {
    /// Finger this far below the control (canvas px) → rate. Ordered by distance.
    public static let zones: [(below: Double, rate: Double)] = [(0, 1), (50, 0.5), (100, 0.25), (150, 0.1)]

    public let duration: TimeInterval
    /// Track length in canvas px.
    public let trackWidth: Double
    public private(set) var value: TimeInterval
    private var lastX: Double

    /// Touch down at `x` (canvas px) with the song at `value`.
    public init(value: TimeInterval, duration: TimeInterval, trackWidth: Double, startX: Double) {
        self.duration = max(0, duration)
        self.trackWidth = max(1, trackWidth)
        self.value = min(max(0, value), self.duration)
        self.lastX = startX
    }

    public static func rate(below: Double) -> Double {
        zones.last { below >= $0.below }?.rate ?? 1
    }

    /// The finger moved to `x`, `below` px under the control. Returns the new value.
    @discardableResult
    public mutating func move(x: Double, below: Double) -> TimeInterval {
        let dx = x - lastX
        lastX = x
        value = min(max(0, value + dx / trackWidth * duration * Self.rate(below: below)), duration)
        return value
    }
}

/// The index list on long song, artist and album lists.
///
/// Guide: "Drag your finger down an index list to show a large letter superimposed over
/// the list. When you reach the letter you want, lift your finger." Firmware strings
/// 0x0dad0af2 "Table index", 0x0dad0b07 "index item". The letter set (A–Z, #) and the
/// minimum list length are inferred (iOS 5 Music).
public enum PlayerSectionIndex {
    public static let letters: [String] = (UnicodeScalar("A").value...UnicodeScalar("Z").value)
        .compactMap { UnicodeScalar($0).map { String(Character($0)) } } + ["#"]
    /// Lists shorter than this show no index.
    public static let minimumRows = 20

    public static func shows(rowCount: Int) -> Bool { rowCount >= minimumRows }

    /// The index letter of a title: its first letter without accents, "#" otherwise.
    public static func key(for title: String) -> String {
        guard let first = title.trimmingCharacters(in: .whitespaces).first else { return "#" }
        let folded = String(first).folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en"))
            .uppercased()
        return letters.dropLast().contains(folded) ? folded : "#"
    }

    /// The letter under the finger at `y` on an index `height` tall.
    public static func letter(atY y: Double, height: Double) -> String {
        guard height > 0 else { return letters[0] }
        let i = Int((y / height * Double(letters.count)).rounded(.down))
        return letters[min(max(0, i), letters.count - 1)]
    }

    /// The row to show for `letter`: the first title with it; else the first with the
    /// nearest later letter; else the last row before it. Nil for an empty list.
    public static func row(for letter: String, titles: [String]) -> Int? {
        guard !titles.isEmpty, let target = letters.firstIndex(of: letter) else { return nil }
        let keys = titles.map { letters.firstIndex(of: key(for: $0)) ?? letters.count - 1 }
        if let exact = keys.firstIndex(of: target) { return exact }
        if let later = keys.enumerated().filter({ $0.element > target }).min(by: { $0.element < $1.element })?.offset {
            return later
        }
        return keys.enumerated().filter { $0.element < target }.max { $0.element < $1.element }?.offset
    }
}

/// "See all of a song, artist, or album name: Swipe lightly across the name" (guide;
/// "Swipe lightly across a title from right to left to see all of the text (the title
/// scrolls so you can read all of it)"). The swipe size is inferred; the scroll follows
/// the firmware's marquee (`PixoMarquee`): the text and a copy after a six-space gap move
/// left together until the copy sits where the text began, so it ends as it started.
#if !CLIO_STORE
public enum PlayerMarquee {
    /// A leftward, mostly horizontal move at least this long (canvas px) scrolls the title.
    /// Rightward moves belong to swipe back.
    public static let minSwipe: Double = 12
    /// Scroll speed, canvas px per second: one px per frame at the assumed 60 Hz.
    public static let speed: Double = PixoMarquee.pxPerFrame * PixoMarquee.assumedFramesPerSecond
    /// Delay before the text moves.
    public static let startDelay: TimeInterval = Double(PixoMarquee.startDelayMS) / 1000

    public static func isLightSwipe(dx: Double, dy: Double) -> Bool {
        dx <= -minSwipe && abs(dx) > abs(dy)
    }

    /// How far the text moves left: nothing when it fits, else its width plus the gap.
    public static func travel(textWidth: Double, boxWidth: Double, gap: Double) -> Double {
        textWidth > boxWidth ? PixoMarquee.travel(textWidth: textWidth, gap: gap) : 0
    }

    public static func duration(travel: Double) -> TimeInterval {
        travel / speed
    }
}

public typealias Nano7PreviousButton = PlayerPreviousButton
public typealias Nano7Scan = PlayerScan
public typealias Nano7Scrubber = PlayerScrubber
public typealias Nano7SectionIndex = PlayerSectionIndex
public typealias Nano7Marquee = PlayerMarquee
#endif
