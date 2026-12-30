import Foundation

/// The 24 traditional East Asian solar terms (二十四節氣), computed offline from
/// the Sun's apparent ecliptic longitude (Jean Meeus, Astronomical Algorithms).
/// Dates are evaluated in Taiwan Standard Time (UTC+8).
public enum ClioSolarTerm: Int, CaseIterable, Sendable, Equatable {
    case xiaohan = 0       // 小寒 285°
    case dahan             // 大寒 300°
    case lichun            // 立春 315°
    case yushui            // 雨水 330°
    case jingzhe           // 驚蟄 345°
    case chunfen           // 春分 0°
    case qingming          // 清明 15°
    case guyu              // 穀雨 30°
    case lixia             // 立夏 45°
    case xiaoman           // 小滿 60°
    case mangzhong         // 芒種 75°
    case xiazhi            // 夏至 90°
    case xiaoshu           // 小暑 105°
    case dashu             // 大暑 120°
    case liqiu             // 立秋 135°
    case chushu            // 處暑 150°
    case bailu             // 白露 165°
    case qiufen            // 秋分 180°
    case hanlu             // 寒露 195°
    case shuangjiang       // 霜降 210°
    case lidong            // 立冬 225°
    case xiaoxue           // 小雪 240°
    case daxue             // 大雪 255°
    case dongzhi           // 冬至 270°

    /// Target apparent solar ecliptic longitude in degrees [0, 360).
    public var longitude: Double {
        let deg = (285 + rawValue * 15) % 360
        return Double(deg)
    }

    public var zhHant: String {
        switch self {
        case .xiaohan: "小寒"
        case .dahan: "大寒"
        case .lichun: "立春"
        case .yushui: "雨水"
        case .jingzhe: "驚蟄"
        case .chunfen: "春分"
        case .qingming: "清明"
        case .guyu: "穀雨"
        case .lixia: "立夏"
        case .xiaoman: "小滿"
        case .mangzhong: "芒種"
        case .xiazhi: "夏至"
        case .xiaoshu: "小暑"
        case .dashu: "大暑"
        case .liqiu: "立秋"
        case .chushu: "處暑"
        case .bailu: "白露"
        case .qiufen: "秋分"
        case .hanlu: "寒露"
        case .shuangjiang: "霜降"
        case .lidong: "立冬"
        case .xiaoxue: "小雪"
        case .daxue: "大雪"
        case .dongzhi: "冬至"
        }
    }

    /// The common English names (renderings vary; these are the most used).
    public var english: String {
        switch self {
        case .xiaohan: "Minor Cold"
        case .dahan: "Major Cold"
        case .lichun: "Start of Spring"
        case .yushui: "Rain Water"
        case .jingzhe: "Awakening of Insects"
        case .chunfen: "Spring Equinox"
        case .qingming: "Pure Brightness"
        case .guyu: "Grain Rain"
        case .lixia: "Start of Summer"
        case .xiaoman: "Grain Full"
        case .mangzhong: "Grain in Ear"
        case .xiazhi: "Summer Solstice"
        case .xiaoshu: "Minor Heat"
        case .dashu: "Major Heat"
        case .liqiu: "Start of Autumn"
        case .chushu: "End of Heat"
        case .bailu: "White Dew"
        case .qiufen: "Autumn Equinox"
        case .hanlu: "Cold Dew"
        case .shuangjiang: "Frost's Descent"
        case .lidong: "Start of Winter"
        case .xiaoxue: "Minor Snow"
        case .daxue: "Major Snow"
        case .dongzhi: "Winter Solstice"
        }
    }

    public func localizedName(locale: Locale = .current) -> String {
        guard locale.language.languageCode == .chinese else { return english }
        return Self.chinese(zhHant, for: locale)
    }

    /// True for Chinese locales that read Simplified script (zh-Hans, zh-CN,
    /// zh-SG); Traditional is the default for zh-Hant, TW, HK and MO.
    public static func prefersSimplified(_ locale: Locale) -> Bool {
        guard locale.language.languageCode == .chinese else { return false }
        if let script = locale.language.script {
            if script == .hanTraditional { return false }
            if script == .hanSimplified { return true }
        }
        let region = locale.region
        return !(region == .taiwan || region == .hongKong || region == .macao)
    }

    /// Traditional source text, converted to Simplified when the locale reads it.
    public static func chinese(_ hant: String, for locale: Locale) -> String {
        guard prefersSimplified(locale) else { return hant }
        return hant.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? hant
    }

    public static let taiwanTimeZone = TimeZone(secondsFromGMT: 8 * 3600)!

    /// Returns the solar term falling on the same UTC+8 calendar day as `date`, if any.
    public static func term(on date: Date) -> ClioSolarTerm? {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = taiwanTimeZone
        let year = cal.component(.year, from: date)
        let targetMonth = cal.component(.month, from: date)
        let targetDay = cal.component(.day, from: date)
        for entry in dates(inYear: year) {
            if cal.component(.month, from: entry.date) == targetMonth
                && cal.component(.day, from: entry.date) == targetDay {
                return entry.term
            }
        }
        return nil
    }

    /// Computes all 24 solar term instants (in UTC, representing exact physical moments)
    /// falling within the Gregorian year `year` in Taiwan time (UTC+8).
    public static func dates(inYear year: Int) -> [(term: ClioSolarTerm, date: Date)] {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = taiwanTimeZone
        return allCases.map { term in
            let approxMonth = (term.rawValue / 2) + 1
            let approxDay = (term.rawValue % 2 == 0) ? 5 : 20
            var comps = NSDateComponents() as DateComponents
            comps.year = year
            comps.month = approxMonth
            comps.day = approxDay
            comps.hour = 12
            comps.timeZone = taiwanTimeZone
            let center = cal.date(from: comps)!
            let exact = solveLongitude(term.longitude, around: center)
            return (term, exact)
        }
    }

    /// Apparent solar ecliptic longitude λ (degrees in [0, 360)) using Meeus Chapter 25.
    public static func apparentSolarLongitude(at date: Date) -> Double {
        let jd = julianDay(for: date)
        let t = (jd - 2_451_545.0) / 36_525.0
        let l0 = normalizeDegrees(280.46646 + 36_000.76983 * t + 0.0003032 * t * t)
        let m = normalizeDegrees(357.52911 + 35_999.05029 * t - 0.0001537 * t * t)
        let mRad = m * .pi / 180.0
        let c = (1.914602 - 0.004817 * t - 0.000014 * t * t) * sin(mRad)
            + (0.019993 - 0.000101 * t) * sin(2 * mRad)
            + 0.000289 * sin(3 * mRad)
        let sunTrueLong = l0 + c
        let omega = 125.04 - 1_934.136 * t
        let apparent = sunTrueLong - 0.00569 - 0.00478 * sin(omega * .pi / 180.0)
        return normalizeDegrees(apparent)
    }

    private static func solveLongitude(_ target: Double, around center: Date) -> Date {
        var low = center.addingTimeInterval(-5 * 86_400)
        var high = center.addingTimeInterval(5 * 86_400)
        for _ in 0..<40 {
            let mid = Date(timeIntervalSince1970: (low.timeIntervalSince1970 + high.timeIntervalSince1970) / 2)
            let diff = signedAngleDiff(apparentSolarLongitude(at: mid), target)
            if diff < 0 {
                low = mid
            } else {
                high = mid
            }
        }
        return Date(timeIntervalSince1970: (low.timeIntervalSince1970 + high.timeIntervalSince1970) / 2)
    }

    private static func signedAngleDiff(_ current: Double, _ target: Double) -> Double {
        var d = (current - target).truncatingRemainder(dividingBy: 360.0)
        if d > 180 { d -= 360 }
        if d < -180 { d += 360 }
        return d
    }

    private static func normalizeDegrees(_ deg: Double) -> Double {
        let r = deg.truncatingRemainder(dividingBy: 360.0)
        return r < 0 ? r + 360.0 : r
    }

    private static func julianDay(for date: Date) -> Double {
        date.timeIntervalSince1970 / 86_400.0 + 2_440_587.5
    }
}

/// Formats Chinese lunar dates via Foundation's `Calendar(identifier: .chinese)` in UTC+8.
public enum ClioLunarCalendar {
    private static let monthNames = [
        "正月", "二月", "三月", "四月", "五月", "六月",
        "七月", "八月", "九月", "十月", "十一月", "十二月"
    ]
    private static let dayNames = [
        "初一", "初二", "初三", "初四", "初五", "初六", "初七", "初八", "初九", "初十",
        "十一", "十二", "十三", "十四", "十五", "十六", "十七", "十八", "十九", "二十",
        "廿一", "廿二", "廿三", "廿四", "廿五", "廿六", "廿七", "廿八", "廿九", "三十"
    ]

    public static func dateComponents(for date: Date) -> (month: Int, day: Int, isLeapMonth: Bool) {
        var cal = Calendar(identifier: .chinese)
        cal.timeZone = ClioSolarTerm.taiwanTimeZone
        let comps = cal.dateComponents([.month, .day], from: date)
        return (comps.month ?? 1, comps.day ?? 1, comps.isLeapMonth ?? false)
    }

    /// Formats e.g. `"農曆十一月十二"` (or `"農曆十一月十四　冬至"` on a solar term day).
    public static func displayString(for date: Date, locale: Locale = .current) -> String {
        let (month, day, isLeap) = dateComponents(for: date)
        let mName = (isLeap ? "閏" : "") + monthNames[max(0, min(11, month - 1))]
        let dName = dayNames[max(0, min(29, day - 1))]
        let base = locale.language.languageCode == .chinese
            ? "農曆\(mName)\(dName)"
            : "Lunar \(month)/\(day)"
        if let term = ClioSolarTerm.term(on: date) {
            let termName = term.localizedName(locale: locale)
            return ClioSolarTerm.chinese("\(base)  \(termName)", for: locale)
        }
        return ClioSolarTerm.chinese(base, for: locale)
    }
}
