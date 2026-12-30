import Foundation

// The nano 7 Music app's Now Playing logic (iPod 1.1.2, 39A10023). Evidence, in order:
// firmware (SilverDB strings, SilverImagesDB bitmaps, class and layout names in the
// decrypted OS), the user guide (MA1624, 2012/2015) and its Now Playing figure. Values
// marked "inferred" have no firmware number behind them. See docs/NANO7-PHONE-SKIN.md,
// 「Music App 1:1 對照」.

/// Repeat on Now Playing's second row. Guide: "Tap again for more options: Repeat all
/// songs in the current album or list / Repeat the current song". Firmware VoiceOver
/// strings 0x0dad0cfb–0x0dad0cfd; bitmaps 1339 (off), 1341 (all), 1340 (one, the "1").
public enum PlayerRepeatMode: Int, CaseIterable, Codable, Sendable {
    case off, all, one

    /// One tap: off → all → one → off.
    public var next: PlayerRepeatMode {
        switch self {
        case .off: .all
        case .all: .one
        case .one: .off
        }
    }

    public var imageIndex: Int {
        switch self {
        case .off: 1339
        case .all: 1341
        case .one: 1340
        }
    }

    /// "Repeat, Off / On / One".
    public var accessibilityKey: UInt32 {
        switch self {
        case .off: 0x0dad_0cfd
        case .all: 0x0dad_0cfb
        case .one: 0x0dad_0cfc
        }
    }

    public var accessibilityEnglish: String {
        switch self {
        case .off: "Repeat, Off"
        case .all: "Repeat, On"
        case .one: "Repeat, One"
        }
    }
}

/// Shuffle on the second row: bitmaps 1343 (off) / 1344 (on, blue); VoiceOver strings
/// 0x0dad0cff "Shuffle, On", 0x0dad0d00 "Shuffle, Off".
public enum PlayerShuffleButton {
    public static func imageIndex(on: Bool) -> Int { on ? 1344 : 1343 }
    public static func accessibilityKey(on: Bool) -> UInt32 { on ? 0x0dad_0cff : 0x0dad_0d00 }
}

/// A play queue in list order plus the order it plays in (shuffled or not).
///
/// Shuffle keeps the current song playing and shuffles the rest after it (the guide's
/// "Shuffle songs from the Now Playing screen" does not restart the song; inferred from
/// iOS 5 Music, which the nano 7 UI follows). Turning shuffle off continues in list order
/// from the current song.
public struct PlayerPlayQueue: Equatable, Sendable {
    /// The list as the user chose it.
    public private(set) var items: [String]
    /// Indices into `items` in play order.
    public private(set) var order: [Int]
    /// Position in `order`.
    public private(set) var position: Int
    public private(set) var shuffled = false
    public var repeatMode: PlayerRepeatMode = .off

    public init(items: [String], startAt index: Int) {
        self.items = items
        order = Array(items.indices)
        position = items.isEmpty ? 0 : min(max(0, index), items.count - 1)
    }

    public var currentItemIndex: Int? { order.indices.contains(position) ? order[position] : nil }
    public var current: String? { currentItemIndex.map { items[$0] } }

    /// "3 of 14" (firmware 0x0dad0cd6 "%d of %d"): the position in play order, 1-based.
    public var trackNumber: (index: Int, count: Int)? {
        items.isEmpty ? nil : (position + 1, items.count)
    }

    /// Indices into `items` of the next `limit` songs in play order, the way ⏭
    /// would reach them: Repeat One still lists what follows, Repeat All wraps to
    /// the start, and the current song is never listed again.
    public func upcoming(_ limit: Int) -> [Int] {
        guard limit > 0, !order.isEmpty else { return [] }
        var result: [Int] = []
        var p = position
        while result.count < limit {
            p += 1
            if p >= order.count {
                guard repeatMode == .all else { break }
                p = 0
            }
            if p == position { break }
            result.append(order[p])
        }
        return result
    }

    public mutating func setShuffle<R: RandomNumberGenerator>(_ on: Bool, using rng: inout R) {
        guard on != shuffled, let cur = currentItemIndex else { shuffled = on; return }
        shuffled = on
        if on {
            var rest = items.indices.filter { $0 != cur }
            rest.shuffle(using: &rng)
            order = [cur] + rest
            position = 0
        } else {
            order = Array(items.indices)
            position = cur
        }
    }

    public mutating func setShuffle(_ on: Bool) {
        var g = SystemRandomNumberGenerator()
        setShuffle(on, using: &g)
    }

    /// The song ended by itself. Repeat One plays it again; the end of the list stops
    /// unless Repeat All (then the first song in play order). Returns false at the end.
    public mutating func advanceAfterEnd() -> Bool {
        if repeatMode == .one { return !items.isEmpty }
        return skipForward()
    }

    /// ⏭ (or ⏭ on the earphones): the next song; past the last one only with Repeat All
    /// (Repeat One does not hold ⏭ on iOS 5 Music; inferred).
    @discardableResult
    public mutating func skipForward() -> Bool {
        guard !items.isEmpty else { return false }
        if position + 1 < order.count { position += 1; return true }
        if repeatMode == .all { position = 0; return true }
        return false
    }

    /// ⏮ twice: the previous song; before the first one only with Repeat All.
    @discardableResult
    public mutating func skipBackward() -> Bool {
        guard !items.isEmpty else { return false }
        if position > 0 { position -= 1; return true }
        if repeatMode == .all { position = order.count - 1; return true }
        return false
    }

    /// Up next edited by hand (ClioPod F9b, 2026-12-21): what follows the current
    /// song becomes `upcoming` (indices into `items`, in play order). Songs left out
    /// stay in `items` and come back if shuffle is turned on or off.
    public mutating func replaceUpcoming(_ upcoming: [Int]) {
        guard order.indices.contains(position) else { return }
        let valid = upcoming.filter { items.indices.contains($0) && $0 != order[position] }
        order = Array(order[...position]) + valid
    }

    /// Moves among the songs after the current one (offsets into them, as `upcoming`
    /// lists them before any wrap to the start).
    public mutating func moveUpcoming(from: IndexSet, to: Int) {
        guard let cur = currentItemIndex,
              let new = UpNextEdit.move(order.map(String.init), current: String(cur), from: from, to: to)
        else { return }
        order = new.compactMap(Int.init)
    }

    /// Takes songs after the current one out of this pass through the list.
    public mutating func removeUpcoming(at offsets: IndexSet) {
        guard let cur = currentItemIndex,
              let new = UpNextEdit.remove(order.map(String.init), current: String(cur), at: offsets)
        else { return }
        order = new.compactMap(Int.init)
    }

    /// Puts songs right after the current one, or at the end (ClioPod, 2026-12-24).
    public mutating func enqueue(_ new: [String], next: Bool) {
        let added = Array(items.count..<(items.count + new.count))
        items += new
        order.insert(contentsOf: added, at: next && !order.isEmpty ? position + 1 : order.count)
    }

    /// Goes to a song after the current one (an offset into `upcoming`).
    @discardableResult
    public mutating func jump(toUpcoming offset: Int) -> Bool {
        let up = upcoming(offset + 1)
        guard offset >= 0, up.indices.contains(offset), let p = order.firstIndex(of: up[offset]) else { return false }
        position = p
        return true
    }

    /// Shake to Shuffle: guide "give iPod nano a quick shake to skip to a random song".
    /// Turns shuffle on and moves to a song other than the current one.
    public mutating func shakeToRandom<R: RandomNumberGenerator>(using rng: inout R) {
        guard items.count > 1 else { return }
        setShuffle(true, using: &rng)
        // After setShuffle(true) the current song is first and the rest are shuffled.
        position = 1
    }
}

/// The track position labels. Guide figure: "00:46" and "-03:11" — two-digit minutes and
/// an ASCII hyphen. Past an hour "1:02:03" (inferred: no figure shows one).
public enum PlayerTrackTime {
    public static func elapsed(_ t: TimeInterval) -> String { format(t) }

    public static func remaining(elapsed: TimeInterval, duration: TimeInterval) -> String {
        "-" + format(max(0, duration - elapsed))
    }

    static func format(_ t: TimeInterval) -> String {
        let s = Int(max(0, t.isFinite ? t : 0).rounded(.down))
        if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60) }
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}

/// Track position and volume sliders: a 10-px track from bitmaps 1346/1348/1347 (empty)
/// and 1349/1351/1350 (filled) between x = 10 and 230, knob 1353 (track position, with
/// glow) or 1352 (volume), 45×45 centred on the end of the fill (guide figure).
public struct PlayerSliderGeometry: Equatable, Sendable {
    public var minX: Double = 10
    public var maxX: Double = 230

    public init(minX: Double = 10, maxX: Double = 230) {
        self.minX = minX
        self.maxX = maxX
    }

    public var width: Double { maxX - minX }

    /// Knob centre for 0…1. The knob stays inside the track's rounded ends.
    public func knobX(_ fraction: Double) -> Double {
        let f = fraction.isFinite ? min(1, max(0, fraction)) : 0
        return minX + 7 + (width - 14) * f
    }

    /// The fraction under the finger (volume: touching the track moves the knob there).
    public func fraction(atX x: Double) -> Double {
        min(1, max(0, (x - minX - 7) / (width - 14)))
    }
}

/// Positions on the 240×432 Now Playing screen, measured from the guide figure (188×338
/// JPEG, scaled by 240/188, ±1 px) and the bitmap sizes. Rows below the artwork are tied
/// to the bottom so a taller canvas keeps them on the bottom edge.
public enum PlayerNowPlayingLayout {
    /// `n7_1337` (240×104): status bar + song text band, its shadow over the artwork.
    public static let headerImage = 1337
    /// Song text: artist, song, album, baselines 17 px apart, band 27…86.
    public static let textBandTop = 27.0
    public static let textBandHeight = 60.0
    public static let artworkTop = 87.0
    public static let artworkSize = 240.0
    /// `n7_1354` (1×120, black at alpha 150) stretched to the width under the controls.
    public static let overlayImage = 1354
    public static let overlayHeight = 120.0
    /// Centre lines (absolute y).
    public static let trackCountCenterY = 98.0
    public static let timeCenterY = 114.0
    public static let scrubberCenterY = 135.0
    public static let secondRowCenterY = 176.0
    /// Second-row buttons (42×44): repeat, Genius, shuffle, track list.
    public static let secondRowX: [Double] = [7, 69, 132, 194]
    /// `n7_1355` (240×125): bottom panel with the two dividers (x = 79, 161).
    public static let bottomPanelImage = 1355
    public static let bottomPanelHeight = 125.0
    /// From the bottom edge: transport icon centres and the volume slider.
    public static let transportCenterFromBottom = 432.0 - 362.0
    public static let transportCenterX: [Double] = [39.5, 120.5, 201]
    public static let volumeCenterFromBottom = 432.0 - 410.5
}

/// Settings › Music › Shake to Shuffle. Guide: "“Shake to Shuffle” is on by default, but
/// you can turn it off in Settings > Music." Firmware: string 0x0dad10a9, preference
/// `Playback.Shake`, handler `HandleShakeShuffleSongsSelected`, sound `shake.wav`.
public enum PlayerMusicSettings {
    public static let shakeToShuffleKey = PlayerPreferences.key("music.shakeToShuffle", generation: 7)
    public static let shakeToShuffleDefault = true

    public static func shakeToShuffle(_ defaults: UserDefaults) -> Bool {
        defaults.object(forKey: shakeToShuffleKey) as? Bool ?? shakeToShuffleDefault
    }
}

/// A quick shake from accelerometer samples (g, gravity included).
///
/// The firmware's thresholds are not readable (only `accelgesture.shake` and
/// `TAccelGestureMsg`), so these are inferred: a shake is at least `minimumPeaks`
/// alternating peaks of more than `threshold` g away from rest along one axis within
/// `window` seconds, and one shake then waits `cooldown` before the next can fire.
/// Walking and a phone set down on a table stay well under 1 g of change.
public struct PlayerShakeDetector: Sendable {
    public static let threshold = 1.3
    public static let minimumPeaks = 3
    public static let window: TimeInterval = 0.8
    public static let cooldown: TimeInterval = 1.0

    private var baseline: (x: Double, y: Double, z: Double)?
    private var peaks: [(t: TimeInterval, axis: Int, sign: Int)] = []
    private var lastShake: TimeInterval = -.infinity

    public init() {}

    /// Feeds one sample; true when it completes a shake.
    public mutating func add(x: Double, y: Double, z: Double, at t: TimeInterval) -> Bool {
        // Gravity: a slow low-pass of the samples (the phone at rest in any orientation).
        let b = baseline ?? (x, y, z)
        let k = 0.1
        baseline = (b.x + (x - b.x) * k, b.y + (y - b.y) * k, b.z + (z - b.z) * k)
        let d = [x - b.x, y - b.y, z - b.z]
        peaks.removeAll { t - $0.t > Self.window }
        guard t - lastShake >= Self.cooldown else { return false }
        guard let axis = d.indices.max(by: { abs(d[$0]) < abs(d[$1]) }), abs(d[axis]) > Self.threshold else {
            return false
        }
        let sign = d[axis] > 0 ? 1 : -1
        // A run of samples on the same side is one peak.
        if let last = peaks.last, last.axis == axis, last.sign == sign { return false }
        peaks.append((t, axis, sign))
        let alternating = peaks.filter { $0.axis == axis }
        if alternating.count >= Self.minimumPeaks {
            peaks.removeAll()
            lastShake = t
            return true
        }
        return false
    }
}

#if !CLIO_STORE
public typealias Nano7RepeatMode = PlayerRepeatMode
public typealias Nano7ShuffleButton = PlayerShuffleButton
public typealias Nano7PlayQueue = PlayerPlayQueue
public typealias Nano7TrackTime = PlayerTrackTime
public typealias Nano7SliderGeometry = PlayerSliderGeometry
public typealias Nano7NowPlayingLayout = PlayerNowPlayingLayout
public typealias Nano7MusicSettings = PlayerMusicSettings
public typealias Nano7ShakeDetector = PlayerShakeDetector
#endif
