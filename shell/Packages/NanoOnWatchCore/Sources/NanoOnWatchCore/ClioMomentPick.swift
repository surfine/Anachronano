import Foundation

/// What the Moments widget needs of a saved moment; the app writes these into
/// the App Group, the widget never reads the app's own store.
public struct ClioMomentDigest: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var created: Date
    /// The line being sung, when there was one.
    public var line: String?
    public var title: String
    public var artist: String
    public var artwork: String?
    public var light: [String]

    public init(id: String, created: Date, line: String?, title: String, artist: String,
                artwork: String?, light: [String]) {
        self.id = id
        self.created = created
        self.line = line
        self.title = title
        self.artist = artist
        self.artwork = artwork
        self.light = light
    }

    public init(_ moment: ClioMoment) {
        self.init(id: moment.id, created: moment.created, line: moment.sentence ?? moment.pass.lyric,
                  title: moment.pass.title, artist: moment.pass.subtitle,
                  artwork: moment.pass.artwork, light: moment.light)
    }
}

/// Which saved moments to bring back on a day.
public enum ClioMomentPick {
    /// The solar term `date` falls under: the latest one on or before its day.
    public static func season(of date: Date) -> ClioSolarTerm {
        let longitude = ClioSolarTerm.apparentSolarLongitude(at: endOfTaiwanDay(date))
        // 小寒 (rawValue 0) is at 285°, then one term every 15°.
        let steps = Int(((longitude - 285 + 720).truncatingRemainder(dividingBy: 360)) / 15)
        return ClioSolarTerm(rawValue: min(23, max(0, steps))) ?? .dongzhi
    }

    /// True when `moment` was kept under the same term in an earlier year.
    public static func isAnniversary(_ created: Date, on date: Date) -> Bool {
        date.timeIntervalSince(created) > 300 * 86_400 && season(of: created) == season(of: date)
    }

    /// Up to `limit` moments for `date`: those from the same solar term in
    /// earlier years first (latest year first), then the newest ones.
    public static func pick(from moments: [ClioMomentDigest], on date: Date, limit: Int = 1) -> [ClioMomentDigest] {
        let past = moments.filter { $0.created <= date }.sorted { $0.created > $1.created }
        let anniversaries = past.filter { isAnniversary($0.created, on: date) }
        let rest = past.filter { !isAnniversary($0.created, on: date) }
        return Array((anniversaries + rest).prefix(max(0, limit)))
    }

    /// The end of the day in Taiwan time, so a term counts from the start of
    /// the day it falls on, as a calendar prints it.
    private static func endOfTaiwanDay(_ date: Date) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = ClioSolarTerm.taiwanTimeZone
        return cal.startOfDay(for: date).addingTimeInterval(86_399)
    }
}
