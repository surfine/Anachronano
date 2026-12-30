import Foundation
import Synchronization

/// Exact angle math for analog clock hands, supporting smooth 60fps sweeping seconds.
public struct ClockAngles: Sendable, Equatable {
    public let date: Date
    public let hourDegrees: Double
    public let minuteDegrees: Double
    public let secondDegrees: Double
    /// 0...23
    public let hourOfDay: Int
    /// 0...59
    public let minuteOfHour: Int
    /// 0...59
    public let secondOfMinute: Int
    public let dayOfMonth: Int
    /// 1...12
    public let month: Int
    /// 0 = Sunday ... 6 = Saturday
    public let weekdayIndex: Int

    public init(date: Date, calendar: Calendar = .current) {
        let comps = calendar.dateComponents(
            [.hour, .minute, .second, .day, .month, .weekday], from: date
        )
        let h = Double((comps.hour ?? 0) % 12)
        let m = Double(comps.minute ?? 0)
        let seconds = date.timeIntervalSinceReferenceDate
        let s = Double(comps.second ?? 0) + (seconds - seconds.rounded(.down))
        self.date = date
        self.secondDegrees = s * 6.0
        self.minuteDegrees = (m + s / 60.0) * 6.0
        self.hourDegrees = (h + m / 60.0 + s / 3600.0) * 30.0
        self.hourOfDay = comps.hour ?? 0
        self.minuteOfHour = comps.minute ?? 0
        self.secondOfMinute = comps.second ?? 0
        self.dayOfMonth = comps.day ?? 1
        self.month = comps.month ?? 1
        self.weekdayIndex = max(0, (comps.weekday ?? 1) - 1)
    }

    public func degrees(for driver: ClockHandDriver) -> Double {
        switch driver {
        case .hour: hourDegrees
        case .minute: minuteDegrees
        case .second: secondDegrees
        }
    }

    /// Hour-hand angle from whole minutes only. The firmware composites show the hour and
    /// minute hands at 10:09:00 while the seconds read 26, so those hands do not sweep.
    public var steppedHourDegrees: Double {
        (Double(hourOfDay % 12) + Double(minuteOfHour) / 60.0) * 30.0
    }

    public var steppedMinuteDegrees: Double {
        Double(minuteOfHour) * 6.0
    }

    /// The driver angle an element turns by, honouring whether it sweeps with the seconds.
    public func degrees(for driver: ClockHandDriver, includesSeconds: Bool) -> Double {
        guard !includesSeconds else { return degrees(for: driver) }
        switch driver {
        case .hour: return steppedHourDegrees
        case .minute: return steppedMinuteDegrees
        case .second: return secondDegrees
        }
    }

    /// 12-hour clock value, 1...12.
    public var hour12: Int {
        let h = Int(hourDegrees / 30.0) % 12
        return h == 0 ? 12 : h
    }
}

// MARK: - Drivers

public enum ClockHandDriver: String, Sendable, Codable, CaseIterable {
    case hour
    case minute
    case second
}

public enum ClockHandRole: String, Sendable, Codable, CaseIterable {
    case hour
    case minute
    case second
    case other
}

/// What turns a bitmap that is not one of the three main hands: a gear, a subdial
/// hand, a jewel that never moves.
public enum ClockLayerDriver: String, Sendable, Codable, CaseIterable {
    case fixed
    case hour
    case minute
    case second
    /// Steps `step` degrees per weekday; `baseAngle` is the angle for Sunday.
    case weekday
    /// Steps `step` degrees per day of the month; `baseAngle` is the angle for day 1.
    case dayOfMonth
}

// MARK: - Elements

/// A bitmap drawn above the plate, rotated about its own pivot.
public struct ClockHand: Sendable, Equatable {
    public let role: ClockHandRole
    public let asset: String
    public let width: Double
    public let height: Double
    /// Pivot inside the drawn bitmap, in its own pixels after the resize.
    public let pivotX: Double
    public let pivotY: Double
    /// Canvas point the pivot lands on.
    public let centerX: Double
    public let centerY: Double
    public let driver: ClockHandDriver
    public let ratio: Double
    /// Added to `driver angle * ratio`. Zero for hands that simply show the time.
    public let baseAngle: Double
    /// `false` for hands that move in whole minutes, as the firmware draws them.
    public let includesSeconds: Bool
    /// Solid fill that keeps the bitmap's alpha, when the asset is drawn as a mask.
    public let tintHex: UInt32?

    public init(
        role: ClockHandRole, asset: String, width: Double, height: Double,
        pivotX: Double, pivotY: Double, centerX: Double, centerY: Double,
        driver: ClockHandDriver, ratio: Double = 1.0, baseAngle: Double = 0.0,
        includesSeconds: Bool = false, tintHex: UInt32? = nil
    ) {
        self.role = role
        self.asset = asset
        self.width = width
        self.height = height
        self.pivotX = pivotX
        self.pivotY = pivotY
        self.centerX = centerX
        self.centerY = centerY
        self.driver = driver
        self.ratio = ratio
        self.baseAngle = baseAngle
        self.includesSeconds = includesSeconds
        self.tintHex = tintHex
    }

    /// Clockwise degrees from 12 o'clock at the given moment.
    public func angle(for angles: ClockAngles) -> Double {
        baseAngle + ratio * angles.degrees(for: driver, includesSeconds: includesSeconds)
    }
}

/// A circular window a layer is seen through, as the skeleton movement is.
public struct ClockClipCircle: Sendable, Equatable {
    public let centerX: Double
    public let centerY: Double
    public let radius: Double

    public init(centerX: Double, centerY: Double, radius: Double) {
        self.centerX = centerX
        self.centerY = centerY
        self.radius = radius
    }
}

/// A bitmap drawn above the plate and below the hands: gears, subdial hands, jewels.
public struct ClockLayer: Sendable, Equatable {
    public let asset: String
    public let width: Double
    public let height: Double
    public let pivotX: Double
    public let pivotY: Double
    public let centerX: Double
    public let centerY: Double
    public let driver: ClockLayerDriver
    public let ratio: Double
    /// Angle for the driver's zero (Sunday for `.weekday`, day 1 for `.dayOfMonth`).
    public let baseAngle: Double
    /// Degrees per step for `.weekday` (360/7) and `.dayOfMonth`.
    public let step: Double
    /// `false` for layers that move in whole minutes, as the firmware draws them.
    public let includesSeconds: Bool
    /// Solid fill that keeps the bitmap's alpha, when the asset is drawn as a mask.
    public let tintHex: UInt32?
    /// The movement window a gear is seen through, when the firmware clips it.
    public let clip: ClockClipCircle?

    public init(
        asset: String, width: Double, height: Double,
        pivotX: Double, pivotY: Double, centerX: Double, centerY: Double,
        driver: ClockLayerDriver = .fixed, ratio: Double = 1.0,
        baseAngle: Double = 0.0, step: Double = 0.0, includesSeconds: Bool = false,
        tintHex: UInt32? = nil, clip: ClockClipCircle? = nil
    ) {
        self.asset = asset
        self.width = width
        self.height = height
        self.pivotX = pivotX
        self.pivotY = pivotY
        self.centerX = centerX
        self.centerY = centerY
        self.driver = driver
        self.ratio = ratio
        self.baseAngle = baseAngle
        self.step = step
        self.includesSeconds = includesSeconds
        self.tintHex = tintHex
        self.clip = clip
    }

    public func angle(for angles: ClockAngles) -> Double {
        switch driver {
        case .fixed:
            return baseAngle
        case .hour, .minute, .second:
            let handDriver: ClockHandDriver = switch driver {
            case .hour: .hour
            case .minute: .minute
            default: .second
            }
            return baseAngle + ratio * angles.degrees(for: handDriver, includesSeconds: includesSeconds)
        case .weekday:
            return baseAngle + Double(angles.weekdayIndex) * step
        case .dayOfMonth:
            return baseAngle + Double(angles.dayOfMonth - 1) * step
        }
    }
}

/// A static bitmap drawn on top of everything else (hub caps, icons).
public struct ClockCap: Sendable, Equatable {
    public let asset: String
    public let x: Double
    public let y: Double
    public let width: Double?
    public let height: Double?
    public let tintHex: UInt32?

    public init(asset: String, x: Double, y: Double, width: Double? = nil, height: Double? = nil, tintHex: UInt32? = nil) {
        self.asset = asset
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.tintHex = tintHex
    }
}

// MARK: - Glyph fields

public enum ClockFieldKind: String, Sendable, Codable, CaseIterable {
    case hour
    case minute
    case second
    case colon
    case dayOfMonth
    case monthAbbrev
    case weekdayAbbrev
    /// "M-dd", as the Fitness face prints it.
    case dateNumeric
    case steps
    /// A whole readout such as "10:09": one field, one slot per character, laid out by
    /// its `format` template.
    case time
    case meridiem
    /// Twelve bars around the dial; bars 1...hour12 are lit.
    case hourRing
    /// Font-drawn text, used only where the firmware has no glyph assets.
    case text
}

public enum ClockFieldAlign: String, Sendable, Codable, CaseIterable {
    case left
    /// The last character lands in the last slot.
    case right
    /// Centred in the slots, including a half-pitch shift when the count is odd.
    case center
}

/// One character position. Which asset it draws depends on the field kind and the
/// character: `digits` for 0...9, `chars` for letters, `literal` for punctuation,
/// `asset` for a fixed bitmap.
public struct ClockSlot: Sendable, Equatable {
    public let x: Double
    public let y: Double
    public let width: Double?
    public let height: Double?
    public let digits: [String]?
    public let chars: [String: String]?
    public let literal: String?
    public let asset: String?
    public let tintHex: UInt32?

    public init(
        x: Double, y: Double, width: Double? = nil, height: Double? = nil,
        digits: [String]? = nil, chars: [String: String]? = nil,
        literal: String? = nil, asset: String? = nil, tintHex: UInt32? = nil
    ) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.digits = digits
        self.chars = chars
        self.literal = literal
        self.asset = asset
        self.tintHex = tintHex
    }

    /// The bitmap this slot draws for `character`, or `nil` when the slot has
    /// nothing for it (a blank position).
    public func asset(for character: Character) -> String? {
        if let digits, let value = character.wholeNumberValue, digits.indices.contains(value) {
            return digits[value]
        }
        if let chars, let match = chars[String(character)] {
            return match
        }
        if let literal, !character.isLetter, !character.isNumber {
            return literal
        }
        return asset
    }
}

public struct ClockField: Sendable, Equatable {
    public let kind: ClockFieldKind
    public let align: ClockFieldAlign
    public let slots: [ClockSlot]
    /// Weekday names (Sunday first) or month names (January first), drawn in the first slot.
    public let names: [String]?
    /// Colour of the bars that are not lit, for `.hourRing`. `nil` hides them.
    public let unlitTintHex: UInt32?
    /// Format string for `.text` fields, e.g. "EEE dd".
    public let format: String?
    public let fontName: String?
    public let fontSize: Double?
    /// `true` when the firmware draws this field with a font instead of glyph assets.
    public let drawsText: Bool
    /// Top-left corner of the text, in canvas pixels.
    public let textX: Double?
    public let textY: Double?
    /// Colour sampled from the composite, when the firmware paints the text.
    public let textTintHex: UInt32?

    public init(
        kind: ClockFieldKind, align: ClockFieldAlign = .left, slots: [ClockSlot],
        names: [String]? = nil, unlitTintHex: UInt32? = nil, format: String? = nil,
        fontName: String? = nil, fontSize: Double? = nil,
        drawsText: Bool = false, textX: Double? = nil, textY: Double? = nil,
        textTintHex: UInt32? = nil
    ) {
        self.kind = kind
        self.align = align
        self.slots = slots
        self.names = names
        self.unlitTintHex = unlitTintHex
        self.format = format
        self.fontName = fontName
        self.fontSize = fontSize
        self.drawsText = drawsText
        self.textX = textX
        self.textY = textY
        self.textTintHex = textTintHex
    }

    /// The string a font-drawn field shows, or `nil` when the field draws glyphs.
    public func text(_ angles: ClockAngles, is24Hour: Bool, steps: Int) -> String? {
        guard drawsText else { return nil }
        switch kind {
        case .weekdayAbbrev: return ClockField.weekdayNames[angles.weekdayIndex]
        case .monthAbbrev: return ClockField.monthNames[angles.month - 1]
        case .dayOfMonth: return String(angles.dayOfMonth)
        case .hour: return Self.padded(is24Hour ? angles.hourOfDay : angles.hour12, width: 2)
        case .minute: return Self.padded(angles.minuteOfHour, width: 2)
        case .second: return Self.padded(angles.secondOfMinute, width: 2)
        case .steps: return String(max(0, steps))
        case .time:
            guard let format else { return nil }
            return Self.formatted(format, angles: angles, is24Hour: is24Hour)
        case .text:
            guard let format else { return nil }
            return ClockTextFormatters.string(angles.date, format: format)
        case .colon, .dateNumeric, .meridiem, .hourRing:
            return nil
        }
    }

    /// English abbreviations the firmware prints; no glyph assets exist for them.
    static let weekdayNames = ["SUN", "MON", "TUE", "WED", "THU", "FRI", "SAT"]
    static let monthNames = ["JAN", "FEB", "MAR", "APR", "MAY", "JUN",
                             "JUL", "AUG", "SEP", "OCT", "NOV", "DEC"]

    /// What the field shows at a given moment.
    public func content(_ angles: ClockAngles, is24Hour: Bool, steps: Int) -> ClockFieldContent? {
        switch kind {
        case .hour:
            return .text(Self.padded(is24Hour ? angles.hourOfDay : angles.hour12, width: slots.count))
        case .minute:
            return .text(Self.padded(angles.minuteOfHour, width: slots.count))
        case .second:
            return .text(Self.padded(angles.secondOfMinute, width: slots.count))
        case .colon:
            return .text(":")
        case .dayOfMonth:
            return .text(String(angles.dayOfMonth))
        case .dateNumeric:
            return .text("\(angles.month)-" + Self.padded(angles.dayOfMonth, width: 2))
        case .steps:
            return .text(String(max(0, steps)))
        case .time:
            guard let format else { return nil }
            return .text(Self.formatted(format, angles: angles, is24Hour: is24Hour))
        case .meridiem:
            guard !is24Hour else { return nil }
            let index = angles.hourOfDay < 12 ? 0 : 1
            // The firmware ships one bitmap per half-day ("AM PM" with one half lit).
            if let names, names.indices.contains(index) { return .name(index) }
            return .text(angles.hourOfDay < 12 ? "AM" : "PM")
        case .weekdayAbbrev:
            guard let names, names.indices.contains(angles.weekdayIndex) else { return nil }
            return .name(angles.weekdayIndex)
        case .monthAbbrev:
            guard let names, names.indices.contains(angles.month - 1) else { return nil }
            return .name(angles.month - 1)
        case .hourRing:
            return .ring(lit: angles.hour12)
        case .text:
            guard let format else { return nil }
            return .text(ClockTextFormatters.string(angles.date, format: format))
        }
    }

    /// Glyphs this field draws, in draw order. Font-drawn fields draw no glyphs.
    public func glyphs(_ angles: ClockAngles, is24Hour: Bool, steps: Int) -> [ClockGlyph] {
        guard !drawsText, let content = content(angles, is24Hour: is24Hour, steps: steps) else { return [] }
        switch content {
        case let .name(index):
            guard let names, names.indices.contains(index), let slot = slots.first else { return [] }
            return [ClockGlyph(asset: names[index], x: slot.x, y: slot.y,
                               width: slot.width, height: slot.height, tintHex: slot.tintHex)]
        case let .ring(lit):
            return slots.enumerated().compactMap { offset, slot in
                guard let asset = slot.asset else { return nil }
                let isLit = offset + 1 <= lit
                if !isLit, unlitTintHex == nil { return nil }
                return ClockGlyph(
                    asset: asset, x: slot.x, y: slot.y, width: slot.width, height: slot.height,
                    tintHex: isLit ? slot.tintHex : unlitTintHex
                )
            }
        case let .text(string):
            return placed(Array(string)).compactMap { slot, character, shift in
                guard let asset = slot.asset(for: character) else { return nil }
                return ClockGlyph(asset: asset, x: slot.x + shift, y: slot.y,
                                  width: slot.width, height: slot.height, tintHex: slot.tintHex)
            }
        }
    }

    /// Pairs each character with the slot it lands in and a horizontal shift in pixels.
    private func placed(_ characters: [Character]) -> [(ClockSlot, Character, Double)] {
        guard !slots.isEmpty else { return [] }
        let count = slots.count
        switch align {
        case .left:
            return characters.enumerated().prefix(count).map { (slots[$0.offset], $0.element, 0) }
        case .right:
            return characters.reversed().enumerated().compactMap { offset, character in
                let index = count - 1 - offset
                guard index >= 0 else { return nil }
                return (slots[index], character, 0)
            }
        case .center:
            let spare = count - characters.count
            guard spare >= 0 else { return [] }
            let start = spare / 2
            var shift = 0.0
            if spare % 2 == 1, count > 1 {
                shift = (slots[count - 1].x - slots[0].x) / Double(count - 1) / 2.0
            }
            return characters.enumerated().map { (slots[start + $0.offset], $0.element, shift) }
        }
    }

    /// Expands a `.time` template. A run of `H`, `m`, `s` or `d` becomes the zero-padded
    /// hour (12- or 24-hour, following the setting), minute, second or day of the month,
    /// padded to the length of the run; every other character is literal.
    static func formatted(_ format: String, angles: ClockAngles, is24Hour: Bool) -> String {
        var result = ""
        let characters = Array(format)
        var index = 0
        while index < characters.count {
            let token = characters[index]
            guard "Hmsd".contains(token) else {
                result.append(token)
                index += 1
                continue
            }
            var width = 0
            while index < characters.count, characters[index] == token {
                width += 1
                index += 1
            }
            let value: Int
            switch token {
            case "H": value = is24Hour ? angles.hourOfDay : angles.hour12
            case "m": value = angles.minuteOfHour
            case "s": value = angles.secondOfMinute
            default: value = angles.dayOfMonth
            }
            result += padded(value, width: width)
        }
        return result
    }

    private static func padded(_ value: Int, width: Int) -> String {
        let digits = String(value)
        guard digits.count < width else { return digits }
        return String(repeating: "0", count: width - digits.count) + digits
    }
}

public enum ClockFieldContent: Sendable, Equatable {
    case text(String)
    /// Index into `ClockField.names`.
    case name(Int)
    /// How many of the hour-ring bars are lit.
    case ring(lit: Int)
}

/// One bitmap to draw at a top-left position, at native size unless a size is given.
public struct ClockGlyph: Sendable, Equatable {
    public let asset: String
    public let x: Double
    public let y: Double
    public let width: Double?
    public let height: Double?
    public let tintHex: UInt32?

    public init(asset: String, x: Double, y: Double, width: Double? = nil, height: Double? = nil, tintHex: UInt32? = nil) {
        self.asset = asset
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.tintHex = tintHex
    }
}

/// One string the firmware draws with a font, at a top-left position.
public struct ClockText: Sendable, Equatable {
    public let string: String
    public let x: Double
    public let y: Double
    public let fontName: String?
    public let fontSize: Double?
    public let tintHex: UInt32?

    public init(string: String, x: Double, y: Double, fontName: String? = nil,
                fontSize: Double? = nil, tintHex: UInt32? = nil) {
        self.string = string
        self.x = x
        self.y = y
        self.fontName = fontName
        self.fontSize = fontSize
        self.tintHex = tintHex
    }
}

// MARK: - Model

/// One clock face described as data, the way `TClockFaceModel` does it in the firmware:
/// a plate, the bitmaps that turn with the hands, the glyph fields, and the hands.
public struct ClockFaceModel: Sendable, Equatable, Identifiable {
    public let id: ClockFaceID
    /// 79x79 preview from SilverImagesDB.
    public let previewAsset: String
    /// The 240x240 base plate; `nil` when the view paints its own background.
    public let plate: String?
    public let layers: [ClockLayer]
    public let fields: [ClockField]
    public let hands: [ClockHand]
    public let caps: [ClockCap]
    /// `true` when the face still shows the firmware's own still render because its
    /// model has not been reconstructed yet. Such a face does not keep time.
    public let isFrozenComposite: Bool

    public init(
        id: ClockFaceID, previewAsset: String, plate: String?,
        layers: [ClockLayer] = [], fields: [ClockField] = [],
        hands: [ClockHand] = [], caps: [ClockCap] = [],
        isFrozenComposite: Bool = false
    ) {
        self.id = id
        self.previewAsset = previewAsset
        self.plate = plate
        self.layers = layers
        self.fields = fields
        self.hands = hands
        self.caps = caps
        self.isFrozenComposite = isFrozenComposite
    }

    /// Draw order: plate, layers, fields, hands, caps — the order the firmware composites.
    public func glyphs(_ angles: ClockAngles, is24Hour: Bool, steps: Int) -> [ClockGlyph] {
        fields.flatMap { $0.glyphs(angles, is24Hour: is24Hour, steps: steps) }
    }

    /// Strings the firmware draws with a font because it ships no glyph assets for them.
    public func texts(_ angles: ClockAngles, is24Hour: Bool, steps: Int) -> [ClockText] {
        fields.compactMap { field in
            guard let string = field.text(angles, is24Hour: is24Hour, steps: steps),
                  let x = field.textX, let y = field.textY else { return nil }
            return ClockText(string: string, x: x, y: y,
                             fontName: field.fontName, fontSize: field.fontSize,
                             tintHex: field.textTintHex)
        }
    }

    public func handAngles(_ angles: ClockAngles) -> [Double] {
        hands.map { $0.angle(for: angles) }
    }

    public func layerAngles(_ angles: ClockAngles) -> [Double] {
        layers.map { $0.angle(for: angles) }
    }

    /// `true` when something on the face moves between whole seconds: a second hand,
    /// or a hand or layer that follows the seconds. Every other face draws the same
    /// picture for the whole of each second, so it needs one redraw per second, not one
    /// per display frame (docs/NANO6-INVARIANTS.md proves this for every face).
    public var sweeps: Bool {
        hands.contains(where: \.sweeps) || layers.contains(where: \.sweeps)
    }
}

public extension ClockFaceModel {
    /// The longest wait between two redraws that keeps every point of every sweeping
    /// bitmap within `maxStepPixels` of its exact position, or nil for a face that does
    /// not sweep. Each redraw still draws the exact angle for its moment; this only sets
    /// how often. Clamped to 1/120…1 s.
    func sweepFrameInterval(pixelsPerUnit: Double, maxStepPixels: Double = 0.5) -> TimeInterval? {
        let speeds = hands.filter(\.sweeps).map { $0.tipSpeed } + layers.filter(\.sweeps).map { $0.tipSpeed }
        guard let fastest = speeds.max(), fastest > 0, pixelsPerUnit > 0 else { return sweeps ? 1.0 / 120 : nil }
        return min(1, max(1.0 / 120, maxStepPixels / (fastest * pixelsPerUnit)))
    }
}

/// Farthest distance (canvas units) from the pivot to a corner of a bitmap.
func pivotReach(width: Double, height: Double, pivotX: Double, pivotY: Double) -> Double {
    [(0.0, 0.0), (width, 0), (0, height), (width, height)]
        .map { ((($0.0 - pivotX) * ($0.0 - pivotX)) + (($0.1 - pivotY) * ($0.1 - pivotY))).squareRoot() }
        .max() ?? 0
}

/// Degrees per second a driver turns when it follows the seconds.
func sweepDegreesPerSecond(_ driver: ClockHandDriver) -> Double {
    switch driver {
    case .second: 6
    case .minute: 0.1
    case .hour: 1.0 / 120
    }
}

public extension ClockHand {
    /// The angle changes within a second (`ClockAngles.secondDegrees` carries nanoseconds).
    var sweeps: Bool { driver == .second || includesSeconds }

    /// Canvas units per second the farthest corner moves while sweeping.
    internal var tipSpeed: Double {
        abs(ratio) * sweepDegreesPerSecond(driver) * .pi / 180
            * pivotReach(width: width, height: height, pivotX: pivotX, pivotY: pivotY)
    }
}

public extension ClockLayer {
    var sweeps: Bool {
        switch driver {
        case .fixed, .weekday, .dayOfMonth: false
        case .second: true
        case .hour, .minute: includesSeconds
        }
    }

    internal var tipSpeed: Double {
        let handDriver: ClockHandDriver = switch driver {
        case .hour: .hour
        case .minute: .minute
        default: .second
        }
        return abs(ratio) * sweepDegreesPerSecond(handDriver) * .pi / 180
            * pivotReach(width: width, height: height, pivotX: pivotX, pivotY: pivotY)
    }
}

public extension ClockAngles {
    /// The same moment cut to its whole second: what a face that does not sweep shows.
    var wholeSecond: Date {
        Date(timeIntervalSinceReferenceDate: date.timeIntervalSinceReferenceDate.rounded(.down))
    }
}

/// One `DateFormatter` per pattern, built once. Building a formatter costs ICU set-up;
/// the clock draws every frame, and making one per frame was the largest cost of the
/// clock screen in Time Profiler (docs/NANO6-PERF.md).
enum ClockTextFormatters {
    private static let cache = Mutex<[String: DateFormatter]>([:])

    static func string(_ date: Date, format: String) -> String {
        cache.withLock { formatters in
            let formatter: DateFormatter
            if let hit = formatters[format] {
                formatter = hit
            } else {
                formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = .autoupdatingCurrent
                formatter.dateFormat = format
                formatters[format] = formatter
            }
            return formatter.string(from: date)
        }
    }
}

// MARK: - Face identifiers

public enum ClockFaceID: String, CaseIterable, Identifiable, Codable, Sendable {
    case classicWhite
    case classicBlack
    case chronoSilver
    case chronoBlue
    case chronoGreen
    case chronoOrange
    case chronoPink
    case chronoRed
    case subdialChrono
    case nixie
    case floralBlue
    case floralGreen
    case floralOrange
    case floralPink
    case floralCoral
    case floralSilver
    case roman
    case brushedDark
    case fitnessLED
    case goldMinimal
    case skeletonSilver
    case skeletonBlue
    case skeletonGreen
    case skeletonOrange
    case skeletonPink
    case skeletonRed
    case daySubdialSilver
    case daySubdialBlue
    case daySubdialGreen
    case daySubdialOrange
    case daySubdialPink
    case daySubdialRed
    case animal
    case kermit
    case mickey
    case minnie
    case flipLED
    case boldDigital

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .classicWhite: "Classic White"
        case .classicBlack: "Classic Black"
        case .chronoSilver: "Chrono Silver"
        case .chronoBlue: "Chrono Blue"
        case .chronoGreen: "Chrono Green"
        case .chronoOrange: "Chrono Orange"
        case .chronoPink: "Chrono Pink"
        case .chronoRed: "Chrono Red"
        case .subdialChrono: "Chronograph"
        case .nixie: "Nixie"
        case .floralBlue: "Floral Blue"
        case .floralGreen: "Floral Green"
        case .floralOrange: "Floral Orange"
        case .floralPink: "Floral Pink"
        case .floralCoral: "Floral Coral"
        case .floralSilver: "Floral Silver"
        case .roman: "Roman"
        case .brushedDark: "Graphite"
        case .fitnessLED: "Fitness"
        case .goldMinimal: "Noir Gold"
        case .skeletonSilver: "Skeleton Silver"
        case .skeletonBlue: "Skeleton Blue"
        case .skeletonGreen: "Skeleton Green"
        case .skeletonOrange: "Skeleton Orange"
        case .skeletonPink: "Skeleton Pink"
        case .skeletonRed: "Skeleton Red"
        case .daySubdialSilver: "Sport Silver"
        case .daySubdialBlue: "Sport Blue"
        case .daySubdialGreen: "Sport Green"
        case .daySubdialOrange: "Sport Orange"
        case .daySubdialPink: "Sport Pink"
        case .daySubdialRed: "Sport Red"
        case .animal: "Animal"
        case .kermit: "Kermit"
        case .mickey: "Mickey Mouse"
        case .minnie: "Minnie Mouse"
        case .flipLED: "Dot Matrix"
        case .boldDigital: "Typographic"
        }
    }

    public var model: ClockFaceModel { ClockFaceCatalog.model(for: self) }
    public var previewAsset: String { model.previewAsset }
}
