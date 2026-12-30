import Foundation

// The nano 7 Clock app's logic (user guide 2015, chapter 9 "Clock"; firmware 1.1.2
// strings and bitmaps). Views live in the iPhone app (`Nano7ClockApp.swift`); every
// decision that can be wrong is here, with tests in `Nano7ClockKitTests`.

// MARK: - Stopwatch

/// Start, Stop, Lap, Reset (firmware 0x0dad1195–0x0dad1198). Wall-clock based, so it
/// keeps running while the app is suspended or killed and relaunched (the state is
/// saved as JSON).
public struct PlayerStopwatch: Codable, Equatable, Sendable {
    public private(set) var runningSince: Date?
    /// Time banked before `runningSince` (earlier start/stop runs).
    public private(set) var banked: TimeInterval = 0
    /// Total elapsed time at each Lap press.
    public private(set) var lapMarks: [TimeInterval] = []

    public init() {}

    /// A stopwatch kept elsewhere, as this one shows it. `splits` are the laps'
    /// own times, newest first.
    public init(runningSince: Date?, banked: TimeInterval, splits: [TimeInterval]) {
        self.runningSince = runningSince
        self.banked = banked
        var total = 0.0
        lapMarks = splits.reversed().map { total += $0; return total }
    }

    public var isRunning: Bool { runningSince != nil }

    /// A clock set back while running never makes time negative or go backwards
    /// past the banked part.
    public func elapsed(at now: Date) -> TimeInterval {
        guard let since = runningSince else { return banked }
        return banked + max(0, now.timeIntervalSince(since))
    }

    /// The small time above the big one: time since the last Lap (emulator capture:
    /// big 00:02.95, small 00:00.44 after one lap at 00:02.50).
    public func currentLap(at now: Date) -> TimeInterval {
        max(0, elapsed(at: now) - (lapMarks.last ?? 0))
    }

    /// Finished laps, newest first (inferred, as in the iOS stopwatch of the time).
    public var laps: [Lap] {
        var out: [Lap] = []
        var previous = 0.0
        for (i, mark) in lapMarks.enumerated() {
            out.append(Lap(number: i + 1, time: mark - previous))
            previous = mark
        }
        return out.reversed()
    }

    public struct Lap: Equatable, Sendable {
        public let number: Int
        public let time: TimeInterval
    }

    /// Reset is enabled once there is something to clear (emulator: grey "Reset"
    /// before the first start).
    public var canReset: Bool { !isRunning && (banked > 0 || !lapMarks.isEmpty) }

    public mutating func start(at now: Date) {
        guard runningSince == nil else { return }
        runningSince = now
    }

    public mutating func stop(at now: Date) {
        guard runningSince != nil else { return }
        banked = elapsed(at: now)
        runningSince = nil
    }

    public mutating func lap(at now: Date) {
        guard isRunning else { return }
        lapMarks.append(elapsed(at: now))
    }

    /// "Tapping Reset deletes the information" (guide). Ignored while running.
    public mutating func reset() {
        guard !isRunning else { return }
        self = PlayerStopwatch()
    }

    /// "00:02.95": minutes, seconds, hundredths, truncated like a stopwatch. From one
    /// hour on, hours lead ("1:02:03.40"; inferred, the captures stop at seconds).
    public static func format(_ t: TimeInterval) -> String {
        let cs = Int((max(0, t.isFinite ? t : 0) * 100).rounded(.down))
        let h = cs / 360_000, m = cs / 6000 % 60, s = cs / 100 % 60, c = cs % 100
        if h > 0 { return String(format: "%d:%02d:%02d.%02d", h, m, s, c) }
        return String(format: "%02d:%02d.%02d", m, s, c)
    }
}

// MARK: - Timer

/// The 25 alert sounds in the firmware's `Resources/Sounds` (m4a), in SilverDB string
/// order (0x0dad0b19 Marimba … 0x0dad0b31 Xylophone). Marimba comes first, out of
/// alphabetical order, so it is taken as the default (inferred).
public enum PlayerAlertSound: String, CaseIterable, Codable, Sendable {
    case marimba = "Marimba", alarm = "Alarm", ascending = "Ascending", bark = "Bark"
    case bellTower = "Bell Tower", blues = "Blues", boing = "Boing", crickets = "Crickets"
    case digital = "Digital", doorbell = "Doorbell", duck = "Duck", harp = "Harp"
    case motorcycle = "Motorcycle", oldCarHorn = "Old Car Horn", oldPhone = "Old Phone"
    case pianoRiff = "Piano Riff", pinball = "Pinball", robot = "Robot", sciFi = "Sci-Fi"
    case sonar = "Sonar", strum = "Strum", timba = "Timba", timePassing = "Time Passing"
    case trill = "Trill", xylophone = "Xylophone"

    public var stringKey: UInt32 {
        0x0dad_0b19 + UInt32(Self.allCases.firstIndex(of: self)!)
    }

    /// The firmware file name (Marimba is the only lower-case one).
    public var fileName: String { self == .marimba ? "marimba.m4a" : "\(rawValue).m4a" }

    /// The list under "When Timer Ends": alphabetical (inferred).
    public static var listed: [PlayerAlertSound] { allCases.sorted { $0.rawValue < $1.rawValue } }
}

/// What happens when the timer ends: an alert sound, or "Sleep iPod" (stop playing).
public enum PlayerTimerEnd: Codable, Hashable, Sendable {
    case sound(PlayerAlertSound)
    case sleep
}

/// The countdown timer: hours and minutes from the wheels, Start, Pause/Resume,
/// Cancel (firmware 0x0dad0c3b–0x0dad0c3f). Wall-clock based like the stopwatch.
public struct PlayerCountdownTimer: Codable, Equatable, Sendable {
    /// The wheels' value; at most 23 h 59 min.
    public var duration: TimeInterval = 15 * 60
    public var end: PlayerTimerEnd = .sound(.marimba)
    public private(set) var endsAt: Date?
    public private(set) var pausedRemaining: TimeInterval?

    public init() {}

    /// The same wheels, showing a countdown kept elsewhere.
    public func following(endsAt: Date?, pausedRemaining: TimeInterval?) -> PlayerCountdownTimer {
        var t = self
        t.endsAt = endsAt
        t.pausedRemaining = endsAt == nil ? pausedRemaining : nil
        return t
    }

    public enum Phase: Equatable, Sendable {
        case idle
        case running(endsAt: Date)
        case paused(remaining: TimeInterval)
    }

    public var phase: Phase {
        if let endsAt { return .running(endsAt: endsAt) }
        if let pausedRemaining { return .paused(remaining: pausedRemaining) }
        return .idle
    }

    public static let maxDuration: TimeInterval = 23 * 3600 + 59 * 60

    /// Sets the wheels (ignored while the timer runs or is paused).
    public mutating func set(hours: Int, minutes: Int) {
        guard phase == .idle else { return }
        duration = TimeInterval(min(max(hours, 0), 23) * 3600 + min(max(minutes, 0), 59) * 60)
    }

    public var hours: Int { Int(duration) / 3600 }
    public var minutes: Int { Int(duration) / 60 % 60 }

    public var canStart: Bool { phase == .idle && duration >= 60 }

    public func remaining(at now: Date) -> TimeInterval {
        switch phase {
        case .idle: duration
        case let .running(endsAt): max(0, endsAt.timeIntervalSince(now))
        case let .paused(remaining): remaining
        }
    }

    public func isDue(at now: Date) -> Bool {
        if let endsAt { return now >= endsAt }
        return false
    }

    @discardableResult
    public mutating func start(at now: Date) -> Bool {
        guard canStart else { return false }
        endsAt = now.addingTimeInterval(duration)
        return true
    }

    public mutating func pause(at now: Date) {
        guard let endsAt, now < endsAt else { return }
        pausedRemaining = endsAt.timeIntervalSince(now)
        self.endsAt = nil
    }

    public mutating func resume(at now: Date) {
        guard let pausedRemaining else { return }
        endsAt = now.addingTimeInterval(pausedRemaining)
        self.pausedRemaining = nil
    }

    /// Cancel, or the end handled: back to the wheels with the same setting.
    public mutating func reset() {
        endsAt = nil
        pausedRemaining = nil
    }

    /// "1:04:09" / "4:09" for the running display (inferred: no capture of it).
    public static func format(_ t: TimeInterval) -> String {
        let s = Int(max(0, t.isFinite ? t : 0).rounded(.up))
        let h = s / 3600, m = s / 60 % 60, sec = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }
}

/// How a timer reaches the user when the app is not in front.
public enum PlayerTimerDelivery {
    public enum AlarmKitState: Sendable { case authorized, denied, notDetermined, unavailable }

    public struct Plan: Equatable, Sendable {
        /// An AlarmKit countdown (`AlarmConfiguration.timer`): counts down on the Lock
        /// Screen and in the Dynamic Island, rings over silent mode and Focus, even if
        /// the app was killed.
        public var alarmKit = false
        /// "Sleep iPod" ends silently by pausing music, which an alarm cannot do: a
        /// plain Live Activity counts down instead and the app pauses at the end.
        public var countdownActivity = false
        /// A local notification at the end date (the alert sound when AlarmKit is not
        /// allowed; the "Stop Music" offer for a sleep timer the app cannot carry out).
        public var notification: Notification?

        public init(alarmKit: Bool = false, countdownActivity: Bool = false, notification: Notification? = nil) {
            self.alarmKit = alarmKit
            self.countdownActivity = countdownActivity
            self.notification = notification
        }
    }

    public enum Notification: Equatable, Sendable {
        case alert(PlayerAlertSound)
        case stopMusicOffer
    }

    /// - appOwnsPlayback: the app plays the current source itself (imported songs,
    ///   in-app account), so it keeps running in the background while it plays and
    ///   can pause at the end on its own. The device account plays out of process
    ///   (ApplicationMusicPlayer): a suspended app cannot stop it, so the end posts a
    ///   notification whose "Stop Music" button pauses it from the background.
    public static func plan(end: PlayerTimerEnd, alarmKit: AlarmKitState, notificationsAllowed: Bool,
                            appOwnsPlayback: Bool) -> Plan {
        switch end {
        case let .sound(sound):
            if alarmKit == .authorized { return Plan(alarmKit: true) }
            return Plan(notification: notificationsAllowed ? .alert(sound) : nil)
        case .sleep:
            if appOwnsPlayback || !notificationsAllowed { return Plan(countdownActivity: true) }
            return Plan(countdownActivity: true, notification: .stopMusicOffer)
        }
    }

    /// What the app does itself when it sees the timer due.
    public struct OnDue: Equatable, Sendable {
        public var showTimerDone = false
        public var playSoundInApp = false
        public var pauseMusic = false
    }

    /// - lateBy: how long after the end the app noticed (it was suspended or killed).
    /// The nano's "Timer Done" alert shows only when the app is in front at the end;
    /// one noticed later was already delivered by the system. A sleep timer always
    /// stops music that is still playing, late or not.
    public static func onDue(end: PlayerTimerEnd, appActive: Bool, lateBy: TimeInterval,
                             deliveredByAlarmKit: Bool, isPlaying: Bool) -> OnDue {
        var r = OnDue()
        switch end {
        case .sound:
            guard appActive, lateBy < 2 else { return r }
            r.showTimerDone = true
            r.playSoundInApp = !deliveredByAlarmKit
        case .sleep:
            r.pauseMusic = isPlaying
        }
        return r
    }
}

// MARK: - Clock faces

/// The six faces ("1 of 6" on the emulator; TechRadar's review: six clock faces), in
/// firmware preview order (SilverImagesDB 1035, 1059, 1098, 1111, 1135, 1159).
public enum PlayerClockFaceKind: Int, CaseIterable, Codable, Sendable {
    case analog, analogColor, digital, digitalLarge, led, world
}

/// Body colour → the face variant. The firmware draws each face in the colours of the
/// nano: 12 backgrounds (both silvers and both REDs share one) and 10 accents plus
/// black for the dark models. The order is the previews' order; which preview belongs
/// to which body colour is matched by hue (inferred).
public enum PlayerFaceTone {
    public struct RGB: Equatable, Sendable {
        public let r, g, b: Int
        public init(_ r: Int, _ g: Int, _ b: Int) { self.r = r; self.g = g; self.b = b }
    }

    /// Slots of the 12-colour sets (colour analog, digital).
    static let colorOrder = ["slate", "silver", "blue12", "green", "yellow", "pink12", "purple", "red",
                             "spaceGray", "gold", "pink15", "blue15"]

    static func key(_ bodyID: String) -> String {
        switch bodyID {
        case "2012-slate": "slate"
        case "2012-silver", "2015-silver": "silver"
        case "2012-blue": "blue12"
        case "2012-green": "green"
        case "2012-yellow": "yellow"
        case "2012-pink": "pink12"
        case "2012-purple": "purple"
        case "2012-red", "2015-red": "red"
        case "2015-gold": "gold"
        case "2015-pink": "pink15"
        case "2015-blue": "blue15"
        default: "spaceGray"
        }
    }

    /// 0…11 in the 12-colour sets.
    public static func colorSlot(_ bodyID: String) -> Int {
        colorOrder.firstIndex(of: key(bodyID))!
    }

    /// 0…9 in the accent sets, nil for the black variant (Slate, Space Gray).
    public static func accentSlot(_ bodyID: String) -> Int? {
        let order = ["silver", "blue12", "green", "yellow", "pink12", "purple", "red", "gold", "pink15", "blue15"]
        return order.firstIndex(of: key(bodyID))
    }

    /// Index 0…10 in the 11-variant sets: 0 black, then the accents.
    public static func variant11(_ bodyID: String) -> Int { accentSlot(bodyID).map { $0 + 1 } ?? 0 }

    /// Measured on previews 1059–1070 (and 1098–1109, identical).
    public static let colorBackgrounds: [RGB] = [
        RGB(59, 59, 59), RGB(171, 171, 161), RGB(0, 138, 150), RGB(91, 173, 83), RGB(191, 191, 0),
        RGB(247, 106, 82), RGB(191, 109, 147), RGB(199, 0, 7), RGB(137, 140, 128), RGB(218, 197, 167),
        RGB(206, 33, 108), RGB(74, 134, 215),
    ]
    /// The colour analog face's second hand, measured on the same previews.
    public static let colorSecondHands: [RGB] = [
        RGB(106, 111, 121), RGB(102, 102, 102), RGB(12, 217, 235), RGB(10, 92, 3), RGB(115, 115, 44),
        RGB(158, 77, 63), RGB(128, 78, 101), RGB(128, 20, 24), RGB(102, 102, 102), RGB(155, 155, 155),
        RGB(145, 50, 91), RGB(33, 67, 116),
    ]
    /// Numerals and date of the white analog face (previews 1036–1045).
    public static let accentInk: [RGB] = [
        RGB(76, 76, 76), RGB(0, 138, 150), RGB(91, 173, 83), RGB(191, 191, 0), RGB(247, 106, 82),
        RGB(191, 109, 147), RGB(199, 0, 7), RGB(232, 186, 120), RGB(206, 33, 108), RGB(74, 134, 215),
    ]

    /// The large digital face's background: black, or the body's colour background.
    public static func largeBackground(_ bodyID: String) -> RGB {
        accentSlot(bodyID) == nil ? RGB(0, 0, 0) : colorBackgrounds[colorSlot(bodyID)]
    }

    /// The LED face's colour set (0 silver grey, 1 white for the dark models, then
    /// the accents), measured on previews 1135–1145.
    public static func ledColor(_ bodyID: String) -> Int {
        guard let a = accentSlot(bodyID) else { return 1 }
        return a == 0 ? 0 : a + 1
    }

    /// The Settings › Clock Face thumbnail (117×200) for a face in this body colour.
    public static func thumbnail(_ face: PlayerClockFaceKind, bodyID: String) -> Int {
        switch face {
        case .analog: 1047 + variant11(bodyID)
        case .analogColor: 1072 + colorSlot(bodyID)
        case .digital: 1085 + colorSlot(bodyID)
        case .digitalLarge: 1123 + variant11(bodyID)
        case .led: 1147 + variant11(bodyID)
        case .world: 1158
        }
    }
}

/// The LED face's dot-matrix bitmaps: per glyph, one bitmap per colour, 12 apart.
public enum PlayerLEDGlyph {
    /// Time digits, 52×102.
    public static func time(_ digit: Int, color c: Int) -> Int { 456 + 12 * digit + c }
    /// Step-count digits, 15×24.
    public static func steps(_ digit: Int, color c: Int) -> Int { 576 + 12 * digit + c }
    /// Date digits, 31×46.
    public static func date(_ digit: Int, color c: Int) -> Int { 696 + 12 * digit + c }
    /// Colon of the time, 15×37.
    public static func colon(color c: Int) -> Int { 828 + c }
    /// The shoe, 66×66.
    public static func shoe(color c: Int) -> Int { 840 + c }
    /// The dash of the date, 17×11.
    public static func dash(color c: Int) -> Int { 852 + c }
    /// SU MO TU WE TH FR SA (weekday 1 = Sunday), 70×46.
    public static func day(_ weekday: Int, color c: Int) -> Int { 864 + 12 * (min(max(weekday, 1), 7) - 1) + c }
}

/// Hand angles in degrees clockwise from 12. The second hand ticks once a second
/// (inferred: the captures are stills).
public enum PlayerClockHands {
    public static func angles(_ date: Date, calendar: Calendar) -> (hour: Double, minute: Double, second: Double) {
        let c = calendar.dateComponents([.hour, .minute, .second], from: date)
        let h = Double((c.hour ?? 0) % 12), m = Double(c.minute ?? 0), s = Double(c.second ?? 0)
        return (h * 30 + m * 0.5 + s / 120, m * 6 + s * 0.1, s * 6)
    }
}

// MARK: - Settings

/// Settings › General › Date & Time and Language, and the timer's end, kept as one
/// value so "Reset Settings" is one assignment.
public struct PlayerClockSettings: Codable, Equatable, Sendable {
    public var face: PlayerClockFaceKind = .analog
    /// nil follows the iPhone's 12/24-hour choice.
    public var use24Hour: Bool?
    /// "Show the clock face when iPod nano wakes" (off until turned on, per the guide).
    public var timeOnWake = false
    /// The world clock's two extra cities (the preview shows London and Tokyo).
    public var worldClocks = ["Europe/London", "Asia/Tokyo"]
    /// "en" or "zh_TW"; nil follows the iPhone's language.
    public var language: String?

    public init() {}

    public static let defaultsKey = PlayerPreferences.key("clock.settings", generation: 7)

    public func uses24Hour(localeDefault: Bool) -> Bool { use24Hour ?? localeDefault }
}

/// Clock arithmetic shared by the faces and the status bar.
public enum PlayerTimeText {
    /// Hour as shown: 0…23, or 1…12 with AM/PM.
    public static func hour(_ h24: Int, use24Hour: Bool) -> Int {
        if use24Hour { return h24 }
        let h = h24 % 12
        return h == 0 ? 12 : h
    }

    /// Digits for the digital faces: "10:09" / "9:41" (no leading zero in 12-hour,
    /// as on the 10:09 preview's style; inferred) or "09:41" in 24-hour.
    public static func hhmm(hour24: Int, minute: Int, use24Hour: Bool, padHour: Bool) -> String {
        let h = hour(hour24, use24Hour: use24Hour)
        let hs = (padHour || use24Hour) ? String(format: "%02d", h) : String(h)
        return hs + String(format: ":%02d", minute)
    }

    /// Whether a locale's short time format is 24-hour (the "j" skeleton has no "a").
    public static func localeUses24Hour(_ locale: Locale) -> Bool {
        let f = DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: locale) ?? "h a"
        return !f.contains("a")
    }
}

#if !CLIO_STORE
public typealias Nano7Stopwatch = PlayerStopwatch
public typealias Nano7AlertSound = PlayerAlertSound
public typealias Nano7TimerEnd = PlayerTimerEnd
public typealias Nano7CountdownTimer = PlayerCountdownTimer
public typealias Nano7TimerDelivery = PlayerTimerDelivery
public typealias Nano7ClockFaceKind = PlayerClockFaceKind
public typealias Nano7FaceTone = PlayerFaceTone
public typealias Nano7LEDGlyph = PlayerLEDGlyph
public typealias Nano7ClockHands = PlayerClockHands
public typealias Nano7ClockSettings = PlayerClockSettings
public typealias Nano7TimeText = PlayerTimeText
#endif
