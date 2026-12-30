import Foundation
import NanoOnWatchCore
import Testing

@Suite("AirDrop / share: one importer")
struct Nano7IncomingTests {
    private func file(_ name: String) -> URL { URL(filePath: "/tmp/in/\(name)") }

    @Test("Files route by extension", arguments: [
        ("Song.MP3", IncomingKind.song), ("a.m4a", .song), ("b.flac", .song),
        ("Mix.m3u8", .playlist), ("Film.mp4", .video), ("clip.MOV", .video), ("ep.m4v", .video),
        ("IMG_0001.HEIC", .photo), ("p.jpeg", .photo), ("s.png", .photo),
        ("Overcast.opml", .podcastList), ("notes.pdf", .unsupported), ("noext", .unsupported),
    ])
    func fileKinds(name: String, kind: IncomingKind) {
        #expect(IncomingRouting.kind(of: file(name)) == kind)
    }

    @Test func webLinksAreOnlyPodcastLinks() {
        #expect(IncomingRouting.kind(of: URL(string: "https://podcasts.apple.com/tw/podcast/x/id1200361736")!) == .podcastLink)
        #expect(IncomingRouting.kind(of: URL(string: "https://www.apple.com/iphone/")!) == .unsupported)
    }

    @Test func livePhotoMotionIsDropped() {
        let plan = IncomingRouting.plan([file("IMG_0001.HEIC"), file("IMG_0001.MOV"), file("IMG_0002.MOV"), file("a.mp3")])
        #expect(plan.items.map(\.url.lastPathComponent) == ["IMG_0001.HEIC", "IMG_0002.MOV", "a.mp3"])
        #expect(plan.livePhotoMotion.map(\.lastPathComponent) == ["IMG_0001.MOV"])
        #expect(plan.urls(.video).map(\.lastPathComponent) == ["IMG_0002.MOV"])
    }

    @Test func duplicateURLsInOneDeliveryCountOnce() {
        let plan = IncomingRouting.plan([file("a.mp3"), file("a.mp3")])
        #expect(plan.items.count == 1)
    }

    @Test func leadingKindIsTheMostItemsThenFirst() {
        #expect(IncomingRouting.plan([file("a.jpg"), file("b.mp3"), file("c.mp3")]).leadingKind == .song)
        #expect(IncomingRouting.plan([file("a.jpg"), file("b.mp3")]).leadingKind == .photo)
        #expect(IncomingRouting.plan([file("a.pdf")]).leadingKind == nil)
        #expect(IncomingRouting.plan([]).leadingKind == nil)
    }

    @Test func destinationAfterImport() {
        #expect(Nano7DeepLink.after(importing: .photo) == .receivedPhotos)
        #expect(Nano7DeepLink.after(importing: .video) == .videos)
        #expect(Nano7DeepLink.after(importing: .song) == .songs)
        #expect(Nano7DeepLink.after(importing: .podcastLink) == .podcasts)
        #expect(Nano7DeepLink.after(importing: .unsupported) == nil)
    }

    @Test("Deep links round-trip", arguments: [
        Nano7DeepLink.home, .nowPlaying, .songs, .playlists, .videos, .photos, .receivedPhotos, .podcasts,
        .podcast(feedID: "https://feeds.example.com/show.xml?a=1&b=2"), .podcastNowPlaying, .radio, .fitness,
        .stopwatch, .timer,
    ])
    func deepLinkRoundTrip(link: Nano7DeepLink) {
        #expect(Nano7DeepLink(url: link.url) == link)
        #expect(link.url.scheme == Nano7DeepLink.scheme)
    }

    @Test func foreignURLsAreNotDeepLinks() {
        #expect(Nano7DeepLink(url: URL(string: "https://example.com/nowplaying")!) == nil)
        #expect(Nano7DeepLink(url: URL(string: "n7screen://nope")!) == nil)
        #expect(Nano7DeepLink(url: URL(string: "n7screen://podcast")!) == nil)
    }

    @Test func snapshotSourceDecidesTheWidgetTap() {
        var s = Nano7NowPlayingSnapshot(title: "Station", isPlaying: true, source: .radio)
        #expect(s.deepLink == .radio)
        s.source = nil
        #expect(s.deepLink == .nowPlaying)
        #expect(Nano7NowPlayingSnapshot.empty.deepLink == .home)
        let podcast = Nano7NowPlayingSnapshot(title: "Ep", source: .podcast)
        #expect(!podcast.sameDisplay(as: Nano7NowPlayingSnapshot(title: "Ep", source: .music)))
    }

    @Test func oldSnapshotsWithoutSourceStillDecode() throws {
        let json = #"{"title":"A","artist":"B","album":"C","isPlaying":true,"hasEmbeddedArtwork":false,"updatedAt":"2026-01-01T00:00:00Z"}"#
        let s = try #require(Nano7NowPlayingSnapshot.decoded(from: Data(json.utf8)))
        #expect(s.source == nil && s.playingSource == .music)
        let round = try #require(Nano7NowPlayingSnapshot.decoded(from: try Nano7NowPlayingSnapshot(title: "x", source: .video).encoded()))
        #expect(round.source == .video)
    }
}

@Suite("Podcast links")
struct PodcastLinkTests {
    @Test func applePodcastsShowAndEpisode() {
        #expect(PodcastLink.parse(URL(string: "https://podcasts.apple.com/tw/podcast/%E8%B7%AF%E4%BA%BA/id1500000001")!)
            == .apple(showID: 1_500_000_001, episodeID: nil))
        #expect(PodcastLink.parse(URL(string: "https://podcasts.apple.com/us/podcast/the-daily/id1200361736?i=1000650000000")!)
            == .apple(showID: 1_200_361_736, episodeID: 1_000_650_000_000))
        #expect(PodcastLink.parse(URL(string: "https://itunes.apple.com/us/podcast/id123456")!) == .apple(showID: 123_456, episodeID: nil))
        #expect(PodcastLink.parse(URL(string: "podcasts://podcasts.apple.com/us/podcast/x/id42?i=7")!) == .apple(showID: 42, episodeID: 7))
    }

    @Test func applePagesWithoutAnIDAreNotLinks() {
        #expect(PodcastLink.parse(URL(string: "https://podcasts.apple.com/us/browse")!) == nil)
        #expect(PodcastLink.parse(URL(string: "https://podcasts.apple.com/us/podcast/idabc")!) == nil)
    }

    @Test func feedSchemesBecomeHTTPS() {
        #expect(PodcastLink.parse(URL(string: "feed://example.com/podcast.rss")!) == .feed(URL(string: "https://example.com/podcast.rss")!))
        #expect(PodcastLink.parse(URL(string: "feed:https://example.com/a.xml")!) == .feed(URL(string: "https://example.com/a.xml")!))
        #expect(PodcastLink.parse(URL(string: "pcast://feeds.example.com/show")!) == .feed(URL(string: "https://feeds.example.com/show")!))
        #expect(PodcastLink.parse(URL(string: "itpc://example.com/rss")!) == .feed(URL(string: "https://example.com/rss")!))
        #expect(PodcastLink.parse(URL(string: "feed://")!) == nil)
    }

    @Test func rssURLs() {
        #expect(PodcastLink.parse(URL(string: "http://example.com/show.xml")!) == .feed(URL(string: "https://example.com/show.xml")!))
        #expect(PodcastLink.parse(URL(string: "https://feeds.megaphone.fm/ABC123")!) == .feed(URL(string: "https://feeds.megaphone.fm/ABC123")!))
        #expect(PodcastLink.parse(URL(string: "https://anchor.fm/s/abc/podcast/rss")!) != nil)
        #expect(PodcastLink.parse(URL(string: "https://example.com/blog/post")!) == nil)
        #expect(PodcastLink.parse(URL(string: "mailto:a@b.c")!) == nil)
    }

    @Test func linksInSharedText() {
        let text = "Listen to this episode\nhttps://podcasts.apple.com/us/podcast/x/id42?i=7 and pcast://feeds.example.com/s also https://apple.com"
        #expect(PodcastLink.links(in: text) == [.apple(showID: 42, episodeID: 7), .feed(URL(string: "https://feeds.example.com/s")!)])
        #expect(PodcastLink.links(in: "nothing here").isEmpty)
    }

    @Test("A link's URL parses back to it", arguments: [
        PodcastLink.apple(showID: 42, episodeID: nil), .apple(showID: 42, episodeID: 7),
        .feed(URL(string: "https://feeds.example.com/s.xml")!),
    ])
    func linkURLRoundTrip(link: PodcastLink) {
        #expect(PodcastLink.parse(link.url) == link)
    }

    @Test func sharedFeedResultIsStable() {
        let u = URL(string: "https://example.com/a.xml")!
        let a = PodcastSearchResult.sharedFeed(u, title: "A", author: "", artworkURL: nil)
        let b = PodcastSearchResult.sharedFeed(u, title: "B", author: "x", artworkURL: nil)
        #expect(a.id == b.id && a.id >= 0 && a.feedURL == u)
    }
}

@Suite("Received photos and the share queue")
struct ReceivedPhotoTests {
    private func photo(_ sha: String, created: Date? = nil, added: Double = 0) -> ReceivedPhoto {
        ReceivedPhoto(sha256: sha, fileName: sha + ".jpg", pixelWidth: 4, pixelHeight: 3, created: created,
                      added: Date(timeIntervalSince1970: added))
    }

    @Test func dedupeBySHA() {
        var lib = ReceivedPhotoLibrary()
        let first = lib.add(photo("aa"))
        let again = lib.add(photo("aa", added: 9))
        #expect(first && !again)
        #expect(lib.contains(sha256: "aa") && !lib.contains(sha256: "bb"))
        #expect(lib.photos.count == 1)
        #expect(ReceivedPhotoLibrary.isReceived(lib.photos[0].id))
        #expect(!ReceivedPhotoLibrary.isReceived("ABCD-1234/L0/001"))
    }

    @Test func albumIsOrderedAndHiddenWhenEmpty() throws {
        var lib = ReceivedPhotoLibrary()
        #expect(lib.album(title: "Imports") == nil)
        lib.add(photo("new", added: 200))
        lib.add(photo("old", created: Date(timeIntervalSince1970: 50), added: 300))
        let album = try #require(lib.album(title: "Imports"))
        #expect(album.assetIDs == ["received:old", "received:new"])
        #expect(album.id == ReceivedPhotoLibrary.albumID && album.title == "Imports")
        lib.remove(id: "received:old")
        lib.keep { $0.id != "received:new" }
        #expect(lib.photos.isEmpty)
    }

    @Test func queueDedupesAndSurvivesDamage() throws {
        var q = IncomingQueue()
        q.append(.file("1/a.jpg"))
        q.append(.file("1/a.jpg"))
        q.append(.link(URL(string: "https://podcasts.apple.com/us/podcast/id1")!))
        #expect(q.entries.count == 2)
        #expect(IncomingQueue.decoded(try q.encoded()) == q)
        #expect(IncomingQueue.decoded(Data("{".utf8)).isEmpty)
        #expect(IncomingQueue.decoded(nil).isEmpty)
    }
}
