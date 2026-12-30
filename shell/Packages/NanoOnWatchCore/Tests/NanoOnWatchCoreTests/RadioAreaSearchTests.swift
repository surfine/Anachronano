import Testing
@testable import NanoOnWatchCore

@Suite struct RadioAreaSearchTests {
    let taiwan = RadioArea(countryCode: "TW", country: "Taiwan, Republic Of China")
    var candidates: [RadioAreaSearch.Candidate] {
        [
            .init(area: taiwan, names: ["Taiwan, Republic Of China", "Taiwan", "台灣"]),
            .init(area: RadioArea(countryCode: "TW", country: taiwan.country, state: "Taipei City"),
                  names: ["Taipei City", "台北"]),
            .init(area: RadioArea(countryCode: "TW", country: taiwan.country, state: "New Taipei City"),
                  names: ["New Taipei City", "新北"]),
            .init(area: RadioArea(countryCode: "TW", country: taiwan.country, state: "Kaohsiung"),
                  names: ["Kaohsiung", "高雄"]),
            .init(area: RadioArea(countryCode: "FR", country: "France", state: "Île-de-France"),
                  names: ["Île-de-France"]),
            .init(area: RadioArea(countryCode: "CN", country: "China", state: "Guangdong Sheng"),
                  names: ["Guangdong Sheng", "广东"]),
        ]
    }

    private func states(_ q: String) -> [String?] {
        RadioAreaSearch.matches(q, in: candidates).map(\.area.state)
    }

    @Test func findsChineseAndEnglishNames() {
        #expect(states("高雄") == ["Kaohsiung"])
        #expect(states("kaohsiung") == ["Kaohsiung"])
        #expect(states("KAOH") == ["Kaohsiung"])
    }

    @Test func traditionalFindsSimplifiedAndBack() {
        #expect(states("臺北") == ["Taipei City"])
        #expect(states("廣東") == ["Guangdong Sheng"])
        #expect(states("台灣") == [nil])
    }

    @Test func exactBeforePrefixBeforeContains() {
        // "taipei" is Taipei City itself (without "city"), and only inside "new taipei".
        #expect(states("taipei") == ["Taipei City", "New Taipei City"])
    }

    @Test func ignoresAccents() {
        #expect(states("ile de") == [])  // a hyphen is a character of the name
        #expect(states("ile-de") == ["Île-de-France"])
    }

    @Test func emptyQueryFindsNothing() {
        #expect(states("  ").isEmpty)
    }

    @Test func hintsTheCountryOfKnownPlaces() {
        #expect(RadioAreaSearch.countryHint(for: "高雄") == "TW")
        #expect(RadioAreaSearch.countryHint(for: "Kaohsiung") == "TW")
        #expect(RadioAreaSearch.countryHint(for: "臺中") == "TW")
        #expect(RadioAreaSearch.countryHint(for: "廣東") == "CN")
        #expect(RadioAreaSearch.countryHint(for: "Paris") == nil)
    }
}
