import Foundation
import Testing
@testable import NanoOnWatchCore

@Suite("Radio local stations by city or county")
struct RadioLocalityTests {
    func entry(_ id: String, _ name: String, state: String = "", lat: Double? = nil, lon: Double? = nil,
               votes: Int = 0) -> RadioBrowser.Entry {
        var e = RadioBrowser.Entry(stationuuid: id, name: name, url_resolved: "https://x/\(id)", codec: "MP3",
                                   bitrate: 128, hls: 0, lastcheckok: 1, countrycode: "TW", votes: votes, clickcount: 0)
        e.state = state
        e.geoLatitude = lat
        e.geoLongitude = lon
        return e
    }

    @Test("Taichung: the county's stations come first, by name, state or distance")
    func taichungFirst() {
        let here = RadioLocality(names: ["西屯區", "臺中市", "Taichung City"], latitude: 24.16, longitude: 120.64)
        let list = [
            entry("a", "RTI 臺灣之音", votes: 2500),
            entry("b", "台中歡喜之聲FM105.5", votes: 10),
            entry("c", "山海屯青少年之聲", state: "Taichung", votes: 5),
            entry("d", "某電台", lat: 24.14, lon: 120.68, votes: 1),
            entry("e", "台北流行音樂廣播", votes: 800),
        ]
        let ids = RadioBrowser.selectStations(list, near: here).map(\.id)
        #expect(Set(ids.prefix(3)) == ["b", "c", "d"])
        #expect(ids.suffix(2) == ["a", "e"])
    }

    @Test("新北 is not 台北, and English \"taipei\" does not match \"New Taipei\"")
    func newTaipeiIsNotTaipei() {
        let taipei = RadioLocality(names: ["臺北市"])
        #expect(taipei.matches(entry("1", "台北古典廣播")))
        #expect(!taipei.matches(entry("2", "新北之聲")))
        #expect(!taipei.matches(entry("3", "Radio", state: "New Taipei")))
        #expect(taipei.matches(entry("4", "Radio", state: "Taipei")))
        let newTaipei = RadioLocality(names: ["New Taipei City"])
        #expect(newTaipei.matches(entry("5", "Radio", state: "New Taipei")))
        #expect(!newTaipei.matches(entry("6", "台北古典廣播")))
    }

    @Test("Only a district name: the county comes from the address")
    func districtOnly() {
        let en = RadioLocality(names: ["Xitun District"], address: ["Taichung City, Xitun District, Taiwan"])
        #expect(en.matches(entry("1", "台中歡喜之聲")))
        let zh = RadioLocality(names: ["西屯區"], address: ["407台灣台中市西屯區台灣大道三段99號"])
        #expect(zh.matches(entry("2", "Radio", state: "Taichung")))
        #expect(!zh.matches(entry("3", "台北古典廣播")))
        let nt = RadioLocality(names: ["板橋區"], address: ["220台灣新北市板橋區中山路一段161號"])
        #expect(nt.matches(entry("4", "新北之聲")))
        #expect(!nt.matches(entry("5", "Radio", state: "Taipei")))
        let ntEn = RadioLocality(names: ["Banqiao District"], address: ["New Taipei City, Banqiao District"])
        #expect(!ntEn.matches(entry("6", "Radio", state: "Taipei")))
    }

    @Test("Guangzhou: city by name first, then nearby, then the province by state")
    func guangzhou() {
        let here = RadioLocality(names: ["天河区", "广州市", "Guangzhou"], regions: ["广东省", "Guangdong"],
                                 latitude: 23.13, longitude: 113.26)
        let list = [
            entry("a", "中国之声", votes: 3000),
            entry("b", "广州新闻电台 FM96.2", votes: 5),
            entry("c", "佛山电台真爱946", state: "Guangdong Sheng", votes: 50),
            entry("d", "某台", lat: 23.0, lon: 113.1, votes: 1),
            entry("e", "Shanghai Radio", state: "Shanghai Shi", votes: 900),
            entry("f", "廣州古典", votes: 2),
        ]
        let ids = RadioBrowser.selectStations(list, near: here).map(\.id)
        #expect(ids == ["b", "f", "d", "c", "a", "e"])
    }

    @Test("Directory queries: city in local script and English, then the region in English")
    func queries() {
        let here = RadioLocality(names: ["广州市", "Guangzhou"], regions: ["广东省", "Guangdong"])
        let q = here.directoryQueries.map { "\($0.field)=\($0.term)" }
        #expect(q == ["name=广州", "name=guangzhou", "state=guangzhou", "state=guangdong"])
        let url = RadioBrowser.searchURL(server: "x", countryCode: "CN", limit: 100, filter: ("state", "guangdong"))
        #expect(url.absoluteString.contains("state=guangdong") && url.absoluteString.contains("countrycode=CN"))
    }

    @Test("Province and suffix forms fold: Xinjiang Uygur Zizhiqu, 臺北市, New York")
    func suffixes() {
        #expect(RadioLocality.normalize("Xinjiang Uygur Zizhiqu") == "xinjiang")
        #expect(RadioLocality.normalize("臺北市") == "台北")
        let ny = RadioLocality(names: ["New York"], regions: ["NY"])
        #expect(ny.tier(entry("1", "WNYC 93.9 New York")) == .city)
        let york = RadioLocality(names: ["York"])
        #expect(york.tier(entry("2", "WNYC New York")) == .elsewhere)
    }

    @Test("A station listed once per stream format counts once")
    func formatCopies() {
        let list = [entry("a", "广东文体广播", votes: 9), entry("b", "广东文体广播（HLS）", votes: 3),
                    entry("c", "两广之声音乐台(AAC)", votes: 2), entry("d", "两广之声音乐台", votes: 1)]
        #expect(RadioBrowser.selectStations(list).map(\.id) == ["a", "c"])
    }

    @Test("Without a place the order is unchanged (votes)")
    func noLocality() {
        let ids = RadioBrowser.selectStations([entry("a", "A", votes: 1), entry("b", "B", votes: 9)]).map(\.id)
        #expect(ids == ["b", "a"])
    }

    @Test("Directory JSON with state and coordinates decodes; missing ones stay empty")
    func decode() throws {
        let json = #"[{"stationuuid":"u","name":"N","url_resolved":"https://s","codec":"MP3","bitrate":128,"hls":0,"lastcheckok":1,"countrycode":"TW","votes":1,"clickcount":0,"tags":"","state":"Taipei","geo_lat":25.03,"geo_long":121.56},{"stationuuid":"v","name":"M","url_resolved":"https://t","codec":"MP3","bitrate":128,"hls":0,"lastcheckok":1,"countrycode":"TW","votes":1,"clickcount":0,"geo_lat":null}]"#
        let e = try RadioBrowser.parseStations(Data(json.utf8))
        #expect(e[0].state == "Taipei" && e[0].geoLatitude == 25.03)
        #expect(e[1].state.isEmpty && e[1].geoLatitude == nil)
    }
}
