import Foundation

// Moments (此刻), after "Save This Moment" in AI System 6's Soundscape: keep a
// song or an episode at a second, with the line being sung and the light it
// was heard in, and come back to it with one tap. The light is named on
// Soundscape's sensory field: seven bands from cold to warm, seven from tense
// to calm, forty-nine named cells (decisions J3–J6, 2026-12-20).

/// Soundscape's 7 × 7 sensory field. Row 0 is the densest, hardest colour and
/// row 6 the closest to paper; column 0 is the coldest and column 6 the warmest.
/// The chart is Soundscape's own, cell for cell, so a moment saved here is named
/// as it would be there.
public enum ClioField {
    public static let bands = 7

    public static let cells: [[String]] = [
        ["deep_sea", "ink_blue", "graphite", "type_metal", "pulse", "ochre", "ember"],
        ["indigo", "whetstone", "night_sail", "charcoal", "sealing_wax", "brass", "rust"],
        ["ice_lake", "celadon", "glass", "inkstone", "kraft", "resin", "amber"],
        ["steel", "slate", "lead", "standard", "hemp", "leather", "honey"],
        ["snow_blue", "washed_blue", "thin_smoke", "linen", "bone", "warm_wood", "hay"],
        ["thin_ice", "cold_mist", "moonlight", "xuan_paper", "oat", "sunlight", "dusk"],
        ["frost", "breath", "mica", "chalk", "eggshell", "fine_sand", "almond"],
    ]

    public struct Cell: Codable, Hashable, Sendable {
        public var row: Int
        public var col: Int

        public init(row: Int, col: Int) {
            self.row = min(ClioField.bands - 1, max(0, row))
            self.col = min(ClioField.bands - 1, max(0, col))
        }

        public var key: String { ClioField.cells[row][col] }
    }

    /// Where a colour sits on the field. Warmth is the hue's closeness to
    /// orange (35°) against blue (215°), weighed by how saturated it is; a grey
    /// stays in the middle column. Calm grows as saturation and darkness fall.
    public static func cell(for color: ClioRGB) -> Cell {
        let hsv = color.hsv
        let strength = min(1, hsv.saturation / 0.5)
        let warmth = cos((hsv.hue - 35) * .pi / 180)
        let across = 0.5 + 0.5 * warmth * strength
        let down = min(1, max(0, 1 - 0.6 * strength - 0.3 * (1 - hsv.value)))
        return Cell(row: band(down), col: band(across))
    }

    /// A light's cell: the colour it shows in the middle of the screen.
    public static func cell(for palette: ClioLightPalette) -> Cell {
        cell(for: palette.color(at: 0.44))
    }

    static func band(_ fraction: Double) -> Int {
        min(bands - 1, max(0, Int((fraction * Double(bands)).rounded(.down))))
    }
}

/// The part of the day a moment was saved in, for its name ("Ice Lake, Sunday night").
public enum ClioDayPart: String, Codable, CaseIterable, Sendable {
    case earlyMorning, morning, midday, afternoon, evening, night, lateNight

    public init(hour: Int) {
        switch hour {
        case 5..<8: self = .earlyMorning
        case 8..<11: self = .morning
        case 11..<13: self = .midday
        case 13..<17: self = .afternoon
        case 17..<19: self = .evening
        case 19..<23: self = .night
        default: self = .lateNight
        }
    }
}

public struct ClioMoment: Codable, Equatable, Identifiable, Sendable {
    public static let sentenceLimit = 60

    public var id: String
    public var created: Date
    /// What and where: the kind, title, subtitle, artwork, the second to start
    /// from and the line being sung. An episode plays from this alone.
    public var pass: PassPayload
    /// A song as your own library knows it, so it plays without a catalog look-up.
    public var entry: MusicEntry?
    public var cell: ClioField.Cell
    /// The light's six stops when it was saved.
    public var light: [String]
    /// One line of your own, written later.
    public var sentence: String?

    public init(id: String = UUID().uuidString, created: Date = Date(), pass: PassPayload,
                entry: MusicEntry? = nil, light: ClioLightPalette, sentence: String? = nil) {
        self.id = id
        self.created = Date(timeIntervalSince1970: created.timeIntervalSince1970.rounded(.down))
        self.pass = pass
        self.entry = entry
        self.cell = ClioField.cell(for: light)
        self.light = light.hexStops
        self.sentence = sentence.flatMap(Self.clean)
    }

    public var palette: ClioLightPalette? { ClioLightPalette(hexStops: light) }

    public func dayPart(calendar: Calendar = .current) -> ClioDayPart {
        ClioDayPart(hour: calendar.component(.hour, from: created))
    }

    static func clean(_ s: String) -> String? {
        let t = PassPayload.clip(s, sentenceLimit)
        return t.isEmpty ? nil : t
    }
}

/// Saved moments, newest first. They do not melt; past the limit the oldest goes.
public struct MomentBox: Codable, Equatable, Sendable {
    public static let limit = 48

    public private(set) var moments: [ClioMoment] = []

    public init(moments: [ClioMoment] = []) {
        self.moments = Array(moments.sorted { $0.created > $1.created }.prefix(Self.limit))
    }

    public mutating func add(_ moment: ClioMoment) {
        moments.removeAll { $0.id == moment.id }
        moments.insert(moment, at: 0)
        if moments.count > Self.limit { moments.removeLast(moments.count - Self.limit) }
    }

    public mutating func remove(id: String) {
        moments.removeAll { $0.id == id }
    }

    public mutating func setSentence(_ sentence: String, id: String) {
        guard let i = moments.firstIndex(where: { $0.id == id }) else { return }
        moments[i].sentence = ClioMoment.clean(sentence)
    }
}

/// What the watch was playing by itself when you saved a moment there. The
/// iPhone finds the song in its own library by these.
public struct WatchMomentRequest: Codable, Equatable, Sendable {
    public var title: String
    public var artist: String
    public var album: String
    public var elapsed: TimeInterval
    public var lyric: String?
    public var lyricTime: TimeInterval?

    public init(title: String, artist: String, album: String, elapsed: TimeInterval,
                lyric: String? = nil, lyricTime: TimeInterval? = nil) {
        self.title = title
        self.artist = artist
        self.album = album
        self.elapsed = max(0, elapsed)
        self.lyric = lyric
        self.lyricTime = lyricTime
    }
}

public enum ClioMomentStart {
    /// Where a moment starts: at the line being sung when it began less than
    /// 15 s ago (so the line is heard whole), otherwise at the second it was saved.
    public static func start(elapsed: TimeInterval, lyrics: TimedLyrics?) -> (start: Double, lyric: String?) {
        let at = max(0, elapsed)
        guard let lyrics, lyrics.isSynced else { return (at.rounded(.down), nil) }
        let i = lyrics.index(at: at)
        guard lyrics.lines.indices.contains(i) else { return (at.rounded(.down), nil) }
        let line = lyrics.lines[i]
        let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return (at.rounded(.down), nil) }
        let lineTime = line.time ?? at
        let start = at - lineTime <= 15 ? lineTime : at
        return (max(0, start).rounded(.down), text)
    }
}
