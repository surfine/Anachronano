import Foundation
import Testing
@testable import NanoOnWatchCore

@Suite("ClioSolarTerms 2026 verification")
struct ClioSolarTermsTests {
    // 2026 solar term dates (Taiwan Standard Time, UTC+8) published by the
    // Central Weather Administration (交通部中央氣象署 2026 年二十四節氣時刻表).
    private static let expected2026: [(ClioSolarTerm, Int, Int)] = [
        (.xiaohan, 1, 5),
        (.dahan, 1, 20),
        (.lichun, 2, 4),
        (.yushui, 2, 18),
        (.jingzhe, 3, 5),
        (.chunfen, 3, 20),
        (.qingming, 4, 5),
        (.guyu, 4, 20),
        (.lixia, 5, 5),
        (.xiaoman, 5, 21),
        (.mangzhong, 6, 5),
        (.xiazhi, 6, 21),
        (.xiaoshu, 7, 7),
        (.dashu, 7, 23),
        (.liqiu, 8, 7),
        (.chushu, 8, 23),
        (.bailu, 9, 7),
        (.qiufen, 9, 23),
        (.hanlu, 10, 8),
        (.shuangjiang, 10, 23),
        (.lidong, 11, 7),
        (.xiaoxue, 11, 22),
        (.daxue, 12, 7),
        (.dongzhi, 12, 22),
    ]

    @Test("All 24 solar term dates in 2026 match CWA (UTC+8)")
    func all24Dates2026() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = ClioSolarTerm.taiwanTimeZone
        let computed = ClioSolarTerm.dates(inYear: 2026)
        #expect(computed.count == 24)

        for (term, expectedMonth, expectedDay) in Self.expected2026 {
            let match = computed.first { $0.term == term }
            #expect(match != nil, "Missing \(term.zhHant)")
            guard let date = match?.date else { continue }
            let m = cal.component(.month, from: date)
            let d = cal.component(.day, from: date)
            #expect(m == expectedMonth && d == expectedDay,
                    "\(term.zhHant): expected 2026-\(expectedMonth)-\(expectedDay), got 2026-\(m)-\(d)")
        }
    }

    @Test("2026-12-20 lunar date matches actual Chinese calendar")
    func lunarDate2026Dec20() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = ClioSolarTerm.taiwanTimeZone
        let date = cal.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 12))!
        let (month, day, isLeap) = ClioLunarCalendar.dateComponents(for: date)
        #expect(month == 11)
        #expect(day == 12)
        #expect(!isLeap)
    }

    @Test("2026-12-22 reports Dongzhi")
    func dongzhiTermDetection() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = ClioSolarTerm.taiwanTimeZone
        let date = cal.date(from: DateComponents(year: 2026, month: 12, day: 22, hour: 8))!
        #expect(ClioSolarTerm.term(on: date) == .dongzhi)
    }

    /// English moment names and lunar dates must not fall back to Chinese.
    @Test func everyTermHasAnEnglishName() {
        let names = ClioSolarTerm.allCases.map(\.english)
        #expect(Set(names).count == 24)
        for term in ClioSolarTerm.allCases {
            let ascii = term.english.unicodeScalars.allSatisfy { $0.isASCII }
            #expect(ascii, "\(term.zhHant)")
            #expect(term.localizedName(locale: Locale(identifier: "en_US")) == term.english)
            #expect(term.localizedName(locale: Locale(identifier: "zh_TW")) == term.zhHant)
        }
    }

    @Test("Solar term names match Traditional, Simplified, and English locales")
    func localizedNames() {
        #expect(ClioSolarTerm.jingzhe.localizedName(locale: Locale(identifier: "zh-Hant")) == "驚蟄")
        #expect(ClioSolarTerm.jingzhe.localizedName(locale: Locale(identifier: "zh-TW")) == "驚蟄")
        #expect(ClioSolarTerm.jingzhe.localizedName(locale: Locale(identifier: "zh-HK")) == "驚蟄")
        #expect(ClioSolarTerm.jingzhe.localizedName(locale: Locale(identifier: "zh-Hans")) == "惊蛰")
        #expect(ClioSolarTerm.jingzhe.localizedName(locale: Locale(identifier: "zh-CN")) == "惊蛰")
        #expect(ClioSolarTerm.chushu.localizedName(locale: Locale(identifier: "zh-Hans")) == "处暑")
        #expect(ClioSolarTerm.guyu.localizedName(locale: Locale(identifier: "zh-CN")) == "谷雨")
        #expect(ClioSolarTerm.dongzhi.localizedName(locale: Locale(identifier: "en_US")) == "Winter Solstice")
    }

    @Test("Lunar date follows the reader's Chinese script")
    func lunarDateScript() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = ClioSolarTerm.taiwanTimeZone
        let date = cal.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 12))!
        let hant = ClioLunarCalendar.displayString(for: date, locale: Locale(identifier: "zh-Hant-TW"))
        let hans = ClioLunarCalendar.displayString(for: date, locale: Locale(identifier: "zh-Hans-CN"))
        #expect(hant.hasPrefix("農曆"))
        #expect(hans.hasPrefix("农历"))
        #expect(ClioLunarCalendar.displayString(for: date, locale: Locale(identifier: "en_US")).hasPrefix("Lunar"))
    }
}
