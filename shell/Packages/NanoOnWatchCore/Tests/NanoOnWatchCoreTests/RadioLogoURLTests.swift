import Foundation
import Testing
@testable import NanoOnWatchCore

@Suite("Radio station logos")
struct RadioLogoURLTests {
    @Test func httpsLogoIsKept() {
        #expect(RadioBrowser.logoURL("https://example.org/logo.png")?.absoluteString == "https://example.org/logo.png")
    }

    @Test func surroundingSpaceIsIgnored() {
        #expect(RadioBrowser.logoURL("  https://example.org/a.png \n") != nil)
    }

    @Test(arguments: ["", "http://example.org/logo.png", "example.org/logo.png", "https://", "ftp://x/y.png"])
    func otherLinksMeanNoLogo(_ favicon: String) {
        #expect(RadioBrowser.logoURL(favicon) == nil)
    }

    @Test func directoryEntryCarriesFavicon() throws {
        let json = #"[{"stationuuid":"a","name":"A","url_resolved":"https://s/a","codec":"MP3","bitrate":128,"hls":0,"lastcheckok":1,"countrycode":"TW","votes":1,"clickcount":1,"tags":"","favicon":"https://s/a.png"}]"#
        let entries = try JSONDecoder().decode([RadioBrowser.Entry].self, from: Data(json.utf8))
        #expect(entries.first?.favicon == "https://s/a.png")
    }

    @Test func oldArchiveWithoutLogoStillDecodes() throws {
        let json = #"{"id":"a","name":"A","streamURL":"https://s/a","codec":"MP3","bitrate":128,"isHLS":false,"countryCode":"TW","votes":0,"clickCount":0}"#
        let station = try JSONDecoder().decode(RadioStation.self, from: Data(json.utf8))
        #expect(station.logoURL == nil)
    }
}
