import Foundation
import Testing
@testable import NanoOnWatchCore

@Suite("Pass")
struct PassTests {
    let sent = Date(timeIntervalSince1970: 1_797_000_000)

    @Test func roundTripsThroughAppLink() throws {
        let p = PassPayload(kind: .song, id: "1440857781", title: "喜帖街", subtitle: "謝安琪",
                            storefront: "tw", start: 61.5, lyric: "一句原創的示範歌詞", note: "副歌那句", sender: "小安", sent: sent)
        let back = try #require(PassPayload.from(url: p.appURL))
        #expect(back == p)
        #expect(p.appURL.scheme == "cliopod")
        #expect(!p.encoded().contains("+") && !p.encoded().contains("/") && !p.encoded().contains("="))
    }

    @Test func clipsNoteLyricAndDropsEmptyText() {
        let long = String(repeating: "冰", count: 200)
        let p = PassPayload(kind: .song, id: "1", title: "T", lyric: long, note: long + "  ", sender: "  ", sent: sent)
        #expect(p.note?.count == PassPayload.noteLimit)
        #expect(p.lyric?.count == PassPayload.lyricLimit)
        #expect(p.sender == nil)
        #expect(PassPayload(kind: .song, id: "1", title: "T", note: "   ").note == nil)
    }

    @Test func webLinksForCatalogAndStreams() {
        let song = PassPayload(kind: .song, id: "1440857781", title: "T", storefront: "tw", sent: sent)
        #expect(song.webURL?.absoluteString == "https://music.apple.com/tw/song/1440857781")
        let playlist = PassPayload(kind: .playlist, id: "pl.u-abc", title: "T", sent: sent)
        #expect(playlist.webURL?.absoluteString == "https://music.apple.com/us/playlist/pl.u-abc")
        let bad = PassPayload(kind: .album, id: "../x?y", title: "T", sent: sent)
        #expect(bad.webURL == nil)
        let station = PassPayload(kind: .station, id: "uuid", title: "S", sent: sent, stream: "https://radio.example/live")
        #expect(station.webURL?.host == "radio.example")
        let noStream = PassPayload(kind: .station, id: "uuid", title: "S", sent: sent, stream: "file:///etc/passwd")
        #expect(noStream.webURL == nil)
    }

    @Test func webLinkCarriesThePass() throws {
        let p = PassPayload(kind: .album, id: "123", title: "Album", sender: "A", sent: sent)
        let carried = try #require(p.webURLCarryingPass)
        #expect(carried.host == "music.apple.com")
        #expect(PassPayload.from(url: carried) == p)
    }

    @Test func rejectsGarbageAndFutureVersions() {
        #expect(PassPayload.decode("not base64 !!") == nil)
        #expect(PassPayload.from(url: URL(string: "cliopod://pass")!) == nil)
        let future = #"{"v":99,"kind":"song","id":"1","title":"T","subtitle":"","sent":0}"#
        #expect(PassPayload.decode(data: Data(future.utf8)) == nil)
        let ok = #"{"v":1,"kind":"song","id":"1","title":"T","subtitle":"","sent":0}"#
        #expect(PassPayload.decode(data: Data(ok.utf8))?.title == "T")
    }

    @Test func fileDataRoundTrips() {
        let p = PassPayload(kind: .episode, id: "guid-1", title: "Ep", subtitle: "Show", start: 754,
                            sent: sent, stream: "https://cdn.example/ep.mp3", feed: "https://feed.example/rss")
        #expect(PassPayload.decode(data: p.fileData()) == p)
    }
}

@Suite("Ice")
struct IceTests {
    let t0 = Date(timeIntervalSince1970: 1_797_000_000)

    func pass(_ id: String, from sender: String? = "A") -> PassPayload {
        PassPayload(kind: .song, id: id, title: "Song \(id)", sender: sender, sent: t0)
    }

    @Test func meltsAfterSevenDays() {
        var box = IceBox()
        let ice = box.receive(pass("1"), at: t0)
        #expect(ice.daysLeft(now: t0) == 7)
        #expect(ice.daysLeft(now: t0.addingTimeInterval(6 * 86_400 + 1)) == 1)
        #expect(abs(ice.remaining(now: t0.addingTimeInterval(3.5 * 86_400)) - 0.5) < 0.0001)
        let early = box.melt(now: t0.addingTimeInterval(7 * 86_400 - 1))
        #expect(!early)
        let melted = box.melt(now: t0.addingTimeInterval(7 * 86_400))
        #expect(melted)
        #expect(box.items.isEmpty)
    }

    @Test func samePassFromSamePersonRefreshes() {
        var box = IceBox()
        box.receive(pass("1"), at: t0)
        box.receive(pass("2"), at: t0)
        box.receive(pass("1"), at: t0.addingTimeInterval(86_400))
        #expect(box.items.map(\.pass.id) == ["1", "2"])
        #expect(box.items[0].received == t0.addingTimeInterval(86_400))
        box.receive(pass("1", from: "B"), at: t0)
        #expect(box.items.count == 3)
    }

    @Test func keepsAtMostThirty() {
        var box = IceBox()
        for i in 0..<35 { box.receive(pass("\(i)"), at: t0) }
        #expect(box.items.count == IceBox.limit)
        #expect(box.items.first?.pass.id == "34")
    }

    @Test func removeAndLive() {
        var box = IceBox()
        box.receive(pass("1"), at: t0)
        box.receive(pass("2"), at: t0.addingTimeInterval(-8 * 86_400))
        #expect(box.live(now: t0).map(\.pass.id) == ["1"])
        box.remove(pass("1").key)
        #expect(box.live(now: t0).isEmpty)
    }

    @Test("Ice sent to the watch arrives whole; junk is refused")
    func watchPayloadRoundTrips() throws {
        var box = IceBox()
        box.receive(pass("1"), at: t0)
        box.receive(PassPayload(kind: .station, id: "s", title: "Harbor FM", note: "Try at night", sender: nil, sent: t0),
                    at: t0.addingTimeInterval(-86_400))
        let data = try #require(box.payload())
        let back = try #require(IceBox.decode(payload: data))
        #expect(back == box)
        #expect(back.items.map { $0.daysLeft(now: t0) } == [6, 7])
        #expect(IceBox.decode(payload: Data("not ice".utf8)) == nil)
    }

    @Test("The watch's play-this-pass request round-trips and maps to no system command")
    func playPassCodec() throws {
        let token = pass("1").encoded()
        let message = WatchRemoteMessage.command(.playPass(token: token))
        #expect(try WatchRemoteCodec.decode(WatchRemoteCodec.encode(message)) == message)
        #expect(WatchRemoteMapping.remoteCommand(for: .playPass(token: token)) == nil)
    }
}
