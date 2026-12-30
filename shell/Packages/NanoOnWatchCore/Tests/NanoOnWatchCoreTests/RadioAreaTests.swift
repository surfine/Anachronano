import Foundation
import Testing
@testable import NanoOnWatchCore

@Suite("Radio area chosen by hand")
struct RadioAreaTests {
    func entry(_ id: String, _ name: String, state: String = "", cc: String) -> RadioBrowser.Entry {
        var e = RadioBrowser.Entry(stationuuid: id, name: name, url_resolved: "https://x/\(id)", codec: "MP3",
                                   bitrate: 128, hls: 0, lastcheckok: 1, countrycode: cc, votes: 0, clickcount: 0)
        e.state = state
        return e
    }

    @Test("China › Beijing: the directory state and Chinese station names are the city tier")
    func beijing() {
        let l = RadioArea(countryCode: "cn", country: "China", state: "Beijing Shi").locality
        #expect(l.countryCode == "CN")
        #expect(l.names == ["Beijing Shi", "北京"])
        #expect(l.tier(entry("a", "Beijing Radio", state: "Beijing Shi", cc: "CN")) == .city)
        #expect(l.tier(entry("b", "北京交通广播", cc: "CN")) == .city)
        #expect(l.tier(entry("c", "广东珠江", state: "Guangdong Sheng", cc: "CN")) == .elsewhere)
        let queries = l.directoryQueries.map { "\($0.field)=\($0.term)" }
        #expect(queries.contains("name=北京"))
        #expect(queries.contains("state=beijing"))
    }

    @Test("Provinces with long suffixes map to their Chinese names")
    func provinceSuffixes() {
        #expect(RadioArea.chineseNames(state: "Guangxi Zhuangzu Zizhiqu", countryCode: "CN") == ["广西"])
        #expect(RadioArea.chineseNames(state: "Xinjiang Uygur Zizhiqu", countryCode: "CN") == ["新疆"])
        #expect(RadioArea.chineseNames(state: "Hong Kong SAR", countryCode: "CN") == ["香港"])
        #expect(RadioArea.chineseNames(state: "California", countryCode: "US") == [])
    }

    @Test("Taiwan › Kaohsiung matches 高雄 station names, not Taipei's")
    func kaohsiung() {
        let l = RadioArea(countryCode: "TW", country: "Taiwan, Republic Of China", state: "Kaohsiung").locality
        #expect(l.names == ["Kaohsiung", "高雄"])
        #expect(l.tier(entry("a", "高雄廣播電台", cc: "TW")) == .city)
        #expect(l.tier(entry("b", "Taipei Pop", state: "Taipei", cc: "TW")) == .elsewhere)
    }

    @Test("Whole country: no place names, only the country")
    func wholeCountry() {
        let l = RadioArea(countryCode: "US", country: "The United States Of America").locality
        #expect(l.names.isEmpty && l.regions.isEmpty)
        #expect(l.countryCode == "US")
        #expect(l.directoryQueries.isEmpty)
        let urls = RadioBrowser.searchURLs(server: "s", countryCode: l.countryCode, locality: l)
        #expect(urls.count == 1)
        #expect(urls[0].query?.contains("countrycode=US") == true)
    }

    @Test("Payload round trip; empty or junk is Automatic")
    func payload() {
        let a = RadioArea(countryCode: "US", country: "The United States Of America", state: "California")
        #expect(RadioArea.decode(RadioArea.payload(a)) == a)
        #expect(RadioArea.decode(RadioArea.payload(nil)) == nil)
        #expect(RadioArea.decode(Data("nope".utf8)) == nil)
        #expect(RadioArea.signature(nil) == "auto")
        #expect(RadioArea.signature(a) != RadioArea.signature(RadioArea(countryCode: "US", country: a.country)))
    }

    @Test("Countries: one per ISO code, with stations only")
    func countries() {
        let json = """
        [{"name":"China","iso_3166_1":"CN","stationcount":2601},
         {"name":"Taiwan, Republic Of China","iso_3166_1":"TW","stationcount":173},
         {"name":"Taiwan","iso_3166_1":"TW","stationcount":3},
         {"name":"Nowhere","iso_3166_1":"","stationcount":5},
         {"name":"Empty","iso_3166_1":"EE","stationcount":0}]
        """
        let list = RadioAreaDirectory.parseCountries(Data(json.utf8))
        #expect(list.map(\.code) == ["CN", "TW"])
        #expect(list[1].name == "Taiwan, Republic Of China")
        #expect(RadioAreaDirectory.parseCountries(Data("{}".utf8)).isEmpty)
    }

    @Test("States: the country's own, each once, sorted")
    func states() {
        let json = """
        [{"name":"Taipei","country":"Taiwan, Republic Of China","countrycode":"TW","stationcount":9},
         {"name":"taipei","country":"Taiwan, Republic Of China","countrycode":"TW","stationcount":1},
         {"name":"Kaohsiung","country":"Taiwan, Republic Of China","countrycode":"TW","stationcount":1},
         {"name":"Taiwan Sheng","country":"China","countrycode":"CN","stationcount":1},
         {"name":"X","country":"Taiwan, Republic Of China","countrycode":"TW","stationcount":4}]
        """
        let list = RadioAreaDirectory.parseStates(Data(json.utf8), country: "Taiwan, Republic Of China")
        #expect(list.map(\.name) == ["Kaohsiung", "Taipei"])
        #expect(list[1].stationCount == 9)
    }

    @Test("States URL encodes the whole country name")
    func statesURL() {
        let url = RadioAreaDirectory.statesURL(server: "de1.api.radio-browser.info", country: "Taiwan, Republic Of China")
        #expect(url.absoluteString == "https://de1.api.radio-browser.info/json/states/Taiwan%2C%20Republic%20Of%20China/?hidebroken=true")
    }

    @Test("Firmware country names by ISO code")
    func firmwareKeys() {
        #expect(RadioAreaDirectory.firmwareCountries.count == 0x0e82 - 0x0d94 + 1)
        #expect(RadioAreaDirectory.firmwareCountryKey("AD") == 0x0dad_0d94)
        #expect(RadioAreaDirectory.firmwareCountryKey("cn") == 0x0dad_0dc1)
        #expect(RadioAreaDirectory.firmwareCountryKey("TW") == 0x0dad_0e6d)
        #expect(RadioAreaDirectory.firmwareCountryKey("US") == 0x0dad_0e72)
        #expect(RadioAreaDirectory.firmwareCountryKey("ZW") == 0x0dad_0e82)
        #expect(RadioAreaDirectory.firmwareCountryKey("CW") == 0x0dad_0e8f)
        #expect(RadioAreaDirectory.firmwareCountryKey("KP") == nil)
        #expect(RadioAreaDirectory.firmwareCountryKey("XK") == nil)
    }

    @Test("A state named after another country is dropped (Taiwan filed under China)")
    func otherCountryState() {
        let json = #"[{"name":"Taiwan","country":"China","stationcount":3},{"name":"Beijing Shi","country":"China","stationcount":40}]"#
        let names = RadioAreaDirectory.parseStates(Data(json.utf8), country: "China").map(\.name)
        #expect(names == ["Beijing Shi"])
        let tw = #"[{"name":"Taipei","country":"Taiwan","stationcount":9}]"#
        #expect(RadioAreaDirectory.parseStates(Data(tw.utf8), country: "Taiwan").map(\.name) == ["Taipei"])
    }
}
