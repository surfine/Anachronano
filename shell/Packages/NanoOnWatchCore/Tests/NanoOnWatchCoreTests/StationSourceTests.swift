import Foundation
import Testing
@testable import NanoOnWatchCore

@Suite("Stations the listener adds")
struct StationSourceTests {
    @Test("A link needs no https:// and no spaces; http and other schemes are refused")
    func links() throws {
        #expect(try StationSource.link("  radio.example.com/live \n").get().absoluteString == "https://radio.example.com/live")
        #expect(StationSource.link("http://radio.example.com/live") == .failure(.notSecure))
        for bad in ["", "my station", "ftp://example.com/a", "file:///etc/hosts", "localhost"] {
            #expect(StationSource.link(bad) == .failure(.notALink), "\(bad)")
        }
    }

    @Test("The same link is the same station, and a blank name shows the host")
    func identity() throws {
        let url = try StationSource.link("https://www.example.com/a.m3u8").get()
        let a = StationSource.station(url: url, name: " ")
        #expect(a.id == StationSource.station(url: url, name: "Mine").id)
        #expect(a.name == "example.com")
        #expect(a.isHLS)
        #expect(a.fmFrequency == nil)
        #expect(StationSource.station(url: url, name: "Harbour FM 99.9").fmFrequency == 99.9)
    }

    @Test("M3U: names after the comma, commas inside quotes, logos, relative links, repeats and http")
    func m3u() {
        let text = """
        #EXTM3U\r
        #EXTINF:-1 tvg-logo="https://example.com/l.png" group-title="Talk, News",城南, 早安\r
        https://example.com/one\r
        #EXTINF:-1,Two
        two.mp3
        https://example.com/one
        #EXTINF:-1,Old
        http://example.com/old
        """
        guard case let .playlist(list) = StationSource.parse(text, base: URL(string: "https://example.com/lists/a.m3u")) else {
            Issue.record("expected a playlist"); return
        }
        #expect(list.stations.map(\.name) == ["城南, 早安", "Two"])
        #expect(list.stations.map(\.streamURL) == ["https://example.com/one", "https://example.com/lists/two.mp3"])
        #expect(list.stations.first?.logoURL?.absoluteString == "https://example.com/l.png")
        #expect(list.insecure == 1)
    }

    @Test("PLS entries keep their number order")
    func pls() {
        let text = "[playlist]\nFile2=https://example.com/b\nTitle2=B\nfile1=https://example.com/a\nTitle1=A\nNumberOfEntries=2"
        guard case let .playlist(list) = StationSource.parse(text) else { Issue.record("expected a playlist"); return }
        #expect(list.stations.map(\.name) == ["A", "B"])
    }

    @Test("An HLS playlist is the stream itself, and a web page holds no stations")
    func other() {
        #expect(StationSource.parse("#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6,\nseg1.ts") == .stream)
        #expect(StationSource.parse("<html>\n<body>hello world</body>\n</html>")
            == .playlist(.init(stations: [], insecure: 0)))
    }

    @Test("Every region's dial has room for a full list")
    func room() {
        let ids = (0..<StationSource.limit).map { "own-\($0)" }
        for region in RadioRegion.allCases {
            #expect(RadioDial.assign(ids, region: region).count == ids.count)
        }
    }
}
