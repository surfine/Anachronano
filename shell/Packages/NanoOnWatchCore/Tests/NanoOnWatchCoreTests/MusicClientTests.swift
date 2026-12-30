import Foundation
import Testing
@testable import NanoOnWatchCore

// The iPhone's Apple Music client: accounts, capabilities, tokens, the Apple Music
// API, and the light catalog sent to the watch.

@Suite struct MusicAccountTests {
    @Test func `device and in-app accounts never show rename, remove or delete`() {
        for kind in MusicAccountKind.allCases {
            let caps = MusicCapabilities.of(kind)
            let a = MusicEditActions.forPlaylist(caps, isEditable: true)
            #expect(a.addSongsToThisPlaylist)
            #expect(!a.renamePlaylist && !a.removeFromPlaylist && !a.deletePlaylist)
            #expect(MusicEditActions.forPlaylistList(caps).createPlaylist)
        }
    }

    @Test func `a playlist the user cannot edit offers no edits`() {
        let all = MusicCapabilities(rawValue: 0xFF)
        #expect(MusicEditActions.forPlaylist(all, isEditable: false).isEmpty)
        let a = MusicEditActions.forPlaylist(all, isEditable: true)
        #expect(a.renamePlaylist && a.removeFromPlaylist && a.deletePlaylist)
    }

    @Test(arguments: [
        // (isLibrary, catalogID, kind, expected addToLibrary)
        (false, "123", MusicEntryKind.song, true),
        (true, "123", .song, false),
        (false, nil, .song, false),
        (false, "9", .album, true),
        (false, "9", .artist, false),
        (false, "9", .playlist, false),
    ] as [(Bool, String?, MusicEntryKind, Bool)])
    func `add to library only for catalog songs and albums`(isLibrary: Bool, catalogID: String?, kind: MusicEntryKind, expected: Bool) {
        let e = MusicEntry(id: "x", kind: kind, title: "t", catalogID: catalogID, isLibrary: isLibrary)
        #expect(MusicEditActions.forItem(.device, entry: e, hasEditablePlaylist: true).addToLibrary == expected)
        #expect(!MusicEditActions.forItem([], entry: e, hasEditablePlaylist: true).addToLibrary)
    }

    @Test func `add to playlist needs a playlist or the right to make one`() {
        let song = MusicEntry(id: "i.1", kind: .song, title: "t", isLibrary: true)
        #expect(MusicEditActions.forItem(.device, entry: song, hasEditablePlaylist: false).addToPlaylist)
        #expect(!MusicEditActions.forItem([.addToPlaylist], entry: song, hasEditablePlaylist: false).addToPlaylist)
        #expect(MusicEditActions.forItem([.addToPlaylist], entry: song, hasEditablePlaylist: true).addToPlaylist)
        let album = MusicEntry(id: "l.1", kind: .album, title: "a", isLibrary: true)
        #expect(!MusicEditActions.forItem(.device, entry: album, hasEditablePlaylist: true).addToPlaylist)
    }

    @Test func `an unconfigured in-app account is disabled and falls back to the device`() {
        var s = MusicAccountSelection(chosen: .web)
        #expect(s.effective(web: .notConfigured) == .device)
        #expect(s.effective(web: .signedOut) == .web)
        #expect(MusicAccountSelection.availability(of: .web, web: .notConfigured) == .notConfigured)
        #expect(MusicAccountSelection.availability(of: .web, web: .signedOut) == .needsSignIn)
        #expect(MusicAccountSelection.availability(of: .device, web: .notConfigured) == .available)

        s = MusicAccountSelection()
        let refused = s.choose(.web, web: .notConfigured)
        #expect(!refused && s.chosen == .device)
        let toWeb = s.choose(.web, web: .signedOut)
        #expect(toWeb && s.chosen == .web)
        let same = s.choose(.web, web: .signedIn) // already chosen
        #expect(!same)
        let back = s.choose(.device, web: .notConfigured)
        #expect(back && s.chosen == .device)
    }

    @Test func `the selection survives a round trip`() throws {
        let s = MusicAccountSelection(chosen: .web)
        #expect(try JSONDecoder().decode(MusicAccountSelection.self, from: JSONEncoder().encode(s)) == s)
    }

    @Test(arguments: [
        (nil, false), ("", false), ("   ", false), ("$(NANO_MUSICKIT_WORKER_URL)", false),
        ("http://example.workers.dev", false), ("https://", false), ("not a url", false),
        ("https://nano-token.example.workers.dev", true), (" https://a.b/c ", true),
    ] as [(String?, Bool)])
    func `worker URL from Info.plist`(value: String?, ok: Bool) {
        #expect((MusicKitWebConfig.workerURL(from: value) != nil) == ok)
    }

    @Test func `a non-string Info.plist value is no URL`() {
        #expect(MusicKitWebConfig.workerURL(from: 42) == nil)
        let u = MusicKitWebConfig.workerURL(from: "https://w.example.dev/base")!
        #expect(MusicKitWebConfig.tokenURL(worker: u).absoluteString == "https://w.example.dev/base/token")
    }
}

@Suite struct DeveloperTokenTests {
    static func jwt(exp: Double?) -> String {
        func b64(_ s: String) -> String {
            Data(s.utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        let payload = exp.map { "{\"iss\":\"TEAM\",\"iat\":1,\"exp\":\(Int($0))}" } ?? "{\"iss\":\"TEAM\"}"
        return "\(b64("{\"alg\":\"ES256\",\"kid\":\"K\"}")).\(b64(payload)).sig"
    }

    @Test func `worker response with expiresAt`() throws {
        let data = Data("{\"token\":\"\(Self.jwt(exp: 10))\",\"expiresAt\":1800000000}".utf8)
        let t = try DeveloperToken.parse(workerResponse: data)
        #expect(t.expiresAt == Date(timeIntervalSince1970: 1_800_000_000))
    }

    @Test func `without expiresAt the JWT exp claim is used`() throws {
        let data = Data("{\"token\":\"\(Self.jwt(exp: 1_790_000_123))\"}".utf8)
        #expect(try DeveloperToken.parse(workerResponse: data).expiresAt == Date(timeIntervalSince1970: 1_790_000_123))
        let none = Data("{\"token\":\"\(Self.jwt(exp: nil))\"}".utf8)
        #expect(throws: DeveloperToken.ParseError.noExpiry) { try DeveloperToken.parse(workerResponse: none) }
    }

    @Test(arguments: ["", "{}", "{\"token\":\"abc\"}", "{\"token\":5}", "<html>"])
    func `malformed worker responses are refused`(body: String) {
        #expect(throws: DeveloperToken.ParseError.malformed) { try DeveloperToken.parse(workerResponse: Data(body.utf8)) }
    }

    @Test func `a token near its expiry is not used`() {
        let now = Date(timeIntervalSince1970: 1000)
        #expect(DeveloperToken(token: "a.b.c", expiresAt: now.addingTimeInterval(301)).isUsable(at: now))
        #expect(!DeveloperToken(token: "a.b.c", expiresAt: now.addingTimeInterval(300)).isUsable(at: now))
        #expect(!DeveloperToken(token: "a.b.c", expiresAt: now.addingTimeInterval(-1)).isUsable(at: now))
    }

    @Test func `failure policy for expired tokens`() {
        #expect(MusicAPIFailureAction.decide(status: 200, attempt: 0) == nil)
        #expect(MusicAPIFailureAction.decide(status: 204, attempt: 1) == nil)
        #expect(MusicAPIFailureAction.decide(status: 401, attempt: 0) == .refreshDeveloperTokenAndRetry)
        #expect(MusicAPIFailureAction.decide(status: 401, attempt: 1) == .developerTokenRejected)
        #expect(MusicAPIFailureAction.decide(status: 403, attempt: 0) == .signInAgain)
        #expect(MusicAPIFailureAction.decide(status: 429, attempt: 0, retryAfter: "12") == .rateLimited(retryAfter: 12))
        #expect(MusicAPIFailureAction.decide(status: 429, attempt: 0, retryAfter: "soon") == .rateLimited(retryAfter: 5))
        #expect(MusicAPIFailureAction.decide(status: 500, attempt: 0) == .failed(status: 500))
    }
}

@Suite struct MusicAPIParsingTests {
    static let libraryPage = """
    {"next":"/v1/me/library/songs?offset=100","meta":{"total":250},"data":[
     {"id":"i.AAA","type":"library-songs","attributes":{"name":"Song A","artistName":"Artist","albumName":"Album",
      "durationInMillis":201000,"trackNumber":3,"artwork":{"url":"https://is1.example/{w}x{h}bb.jpg","width":1200,"height":1200},
      "playParams":{"id":"i.AAA","kind":"song","isLibrary":true,"catalogId":"1440"}}},
     {"id":"i.MV","type":"library-music-videos","attributes":{"name":"Video"}},
     {"id":"p.MINE","type":"library-playlists","attributes":{"name":"Mine","canEdit":true,
      "playParams":{"id":"p.MINE","kind":"playlist","isLibrary":true}}},
     {"id":"p.FOLLOWED","type":"library-playlists","attributes":{"name":"Followed","canEdit":false}},
     {"id":"i.NOATTR","type":"library-songs"}
    ]}
    """

    @Test func `library page`() throws {
        let p = try MusicAPIParser.page(Data(Self.libraryPage.utf8))
        #expect(p.next == "/v1/me/library/songs?offset=100")
        #expect(p.items.map(\.id) == ["i.AAA", "p.MINE", "p.FOLLOWED", "i.NOATTR"])
        let s = p.items[0]
        #expect(s.kind == .song && s.isLibrary && s.catalogID == "1440")
        #expect(s.durationMs == 201_000 && s.trackNumber == 3 && s.album == "Album")
        #expect(s.playbackID == "1440")
        #expect(s.artworkURL(side: 120)?.absoluteString == "https://is1.example/120x120bb.jpg")
        #expect(p.items[1].canEdit)
        #expect(!p.items[2].canEdit)
        #expect(p.items[3].title.isEmpty && p.items[3].catalogID == nil && p.items[3].playbackID == "i.NOATTR")
    }

    @Test func `catalog search`() throws {
        let json = """
        {"results":{"songs":{"href":"x","next":"y","data":[{"id":"900","type":"songs","attributes":{"name":"S","artistName":"A",
          "albumName":"Al","durationInMillis":1000}}]},
         "playlists":{"data":[{"id":"pl.1","type":"playlists","attributes":{"name":"Top","curatorName":"Apple Music"}}]}}}
        """
        let r = try MusicAPIParser.search(Data(json.utf8))
        #expect(r.songs.map(\.id) == ["900"])
        #expect(r.songs[0].catalogID == "900" && !r.songs[0].isLibrary)
        #expect(r.playlists[0].artist == "Apple Music" && !r.playlists[0].canEdit)
        #expect(r.albums.isEmpty && r.artists.isEmpty)
        #expect(try MusicAPIParser.search(Data("{\"meta\":{}}".utf8)).isEmpty)
        #expect(throws: MusicAPIParseError.malformed) { try MusicAPIParser.search(Data("[]".utf8)) }
    }

    @Test func `storefront and errors`() throws {
        #expect(try MusicAPIParser.storefront(Data("{\"data\":[{\"id\":\"tw\",\"type\":\"storefronts\"}]}".utf8)) == "tw")
        #expect(throws: MusicAPIParseError.malformed) { try MusicAPIParser.storefront(Data("{\"data\":[]}".utf8)) }
        let err = Data("{\"errors\":[{\"title\":\"Forbidden\",\"detail\":\"Invalid user token\",\"status\":\"403\"},{\"title\":\"T\"}]}".utf8)
        #expect(MusicAPIParser.errorMessages(err) == ["Invalid user token", "T"])
        #expect(MusicAPIParser.errorMessages(Data("nope".utf8)).isEmpty)
    }

    @Test func `artwork template`() {
        let e = MusicEntry(id: "1", kind: .album, title: "", artworkTemplate: "https://a/{w}x{h}.{f}", isLibrary: false)
        #expect(e.artworkURL(side: 300)?.absoluteString == "https://a/300x300.jpg")
        #expect(e.artworkURL(side: 0) == nil)
        #expect(MusicEntry(id: "1", kind: .album, title: "", isLibrary: false).artworkURL(side: 300) == nil)
    }

    @Test func `now playing from the script bridge`() {
        let n = NowPlayingInfo.fromBridge(["title": "T", "artist": "A", "album": "B", "artwork": "https://x/{w}x{h}.jpg",
                                           "duration": 200.5, "time": 50, "playing": true])
        #expect(n?.title == "T" && n?.isPlaying == true && n?.duration == 200.5)
        #expect(n?.artworkURL?.absoluteString == "https://x/600x600.jpg")
        #expect(n?.progress == 50 / 200.5)
        #expect(NowPlayingInfo.fromBridge(["title": ""]) == nil)
        #expect(NowPlayingInfo.fromBridge([:]) == nil)
        let odd = NowPlayingInfo.fromBridge(["title": "T", "duration": Double.nan, "time": -3])
        #expect(odd?.duration == 0 && odd?.elapsed == 0 && odd?.progress == 0)
        #expect(NowPlayingInfo(title: "x", duration: 10, elapsed: 30).progress == 1)
    }
}

@Suite struct MusicAPIRequestTests {
    static let song = MusicEntry(id: "i.1", kind: .song, title: "a", catalogID: "100", isLibrary: true)
    static let catalogSong = MusicEntry(id: "200", kind: .song, title: "b", catalogID: "200", isLibrary: false)

    @Test func `search term is encoded word by word`() throws {
        let r = try #require(MusicAPIRequest.search("  Taylor  & Swift 周杰倫 ", storefront: "tw"))
        #expect(r.path == "/v1/catalog/tw/search?term=Taylor+%26+Swift+%E5%91%A8%E6%9D%B0%E5%80%AB&types=songs,albums,artists,playlists&limit=25")
        #expect(r.url?.host() == "api.music.apple.com")
        #expect(MusicAPIRequest.search(" \n ", storefront: "tw") == nil)
        #expect(MusicAPIRequest.search("x", storefront: "tw", limit: 500)?.path.hasSuffix("limit=25") == true)
    }

    @Test func `library pages and children`() {
        #expect(MusicAPIRequest.library(.song, offset: 200).path == "/v1/me/library/songs?limit=100&offset=200&include=catalog")
        #expect(MusicAPIRequest.library(.playlist, offset: -5).path == "/v1/me/library/playlists?limit=100&offset=0")
        let pl = MusicEntry(id: "p.X", kind: .playlist, title: "", isLibrary: true)
        #expect(MusicAPIRequest.children(of: pl, storefront: "tw")?.path == "/v1/me/library/playlists/p.X/tracks?limit=100")
        let cat = MusicEntry(id: "pl.u-1", kind: .playlist, title: "", isLibrary: false)
        #expect(MusicAPIRequest.children(of: cat, storefront: "us")?.path == "/v1/catalog/us/playlists/pl.u-1/tracks?limit=100")
        #expect(MusicAPIRequest.children(of: Self.song, storefront: "tw") == nil)
    }

    @Test func `create playlist body`() throws {
        let r = MusicAPIRequest.createPlaylist(name: "新的", songs: [Self.song, Self.catalogSong])
        #expect(r.method == "POST" && r.path == "/v1/me/library/playlists")
        let body = try #require(r.body.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        #expect((body["attributes"] as? [String: String])?["name"] == "新的")
        let data = ((body["relationships"] as? [String: Any])?["tracks"] as? [String: Any])?["data"] as? [[String: String]]
        #expect(data == [["id": "i.1", "type": "library-songs"], ["id": "200", "type": "songs"]])
        let empty = MusicAPIRequest.createPlaylist(name: "x", songs: [])
        let emptyBody = try #require(empty.body.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        #expect(emptyBody["relationships"] == nil)
    }

    @Test func `add tracks only to a library playlist`() {
        let mine = MusicEntry(id: "p.M", kind: .playlist, title: "", isLibrary: true, canEdit: true)
        let r = MusicAPIRequest.addTracks([Self.catalogSong], to: mine)
        #expect(r?.path == "/v1/me/library/playlists/p.M/tracks")
        #expect(r.flatMap { $0.body.map { String(decoding: $0, as: UTF8.self) } } == "{\"data\":[{\"id\":\"200\",\"type\":\"songs\"}]}")
        #expect(MusicAPIRequest.addTracks([], to: mine) == nil)
        #expect(MusicAPIRequest.addTracks([Self.song], to: MusicEntry(id: "pl.1", kind: .playlist, title: "", isLibrary: false)) == nil)
    }

    @Test func `add to library groups catalog items`() {
        let album = MusicEntry(id: "300", kind: .album, title: "", catalogID: "300", isLibrary: false)
        let r = MusicAPIRequest.addToLibrary([Self.catalogSong, Self.song, album,
                                              MusicEntry(id: "201", kind: .song, title: "", catalogID: "201", isLibrary: false)])
        #expect(r?.path == "/v1/me/library?ids%5Balbums%5D=300&ids%5Bsongs%5D=200,201")
        #expect(r?.method == "POST")
        #expect(MusicAPIRequest.addToLibrary([Self.song]) == nil)
    }
}

@Suite struct AppleMusicCatalogTests {
    static func song(_ i: Int) -> MusicEntry {
        MusicEntry(id: "i.\(i)", kind: .song, title: "Song \(i)", artist: "A", album: "B", durationMs: 1500 * i, isLibrary: true)
    }

    @Test func `playlist songs come first and the limit is kept`() {
        let lib = (0..<10).map(Self.song)
        let pl = MusicEntry(id: "p.1", kind: .playlist, title: "List", isLibrary: true)
        let c = AppleMusicCatalog.make(account: .web, library: lib,
                                       playlists: [(pl, [Self.song(8), Self.song(9), Self.song(8)])], limit: 4)
        #expect(c.songs.map(\.id) == ["i.8", "i.9", "i.0", "i.1"])
        #expect(c.truncated)
        #expect(c.playlists == [.init(id: "p.1", name: "List", songIDs: ["i.8", "i.9", "i.8"])])
        #expect(c.songs[0].duration == 12)
        let all = AppleMusicCatalog.make(account: .device, library: lib, playlists: [], limit: 10)
        #expect(!all.truncated && all.songs.count == 10)
    }

    @Test func `playlist entries outside the catalog are dropped`() {
        let pl = MusicEntry(id: "p.1", kind: .playlist, title: "L", isLibrary: true)
        let c = AppleMusicCatalog.make(account: .web, library: [], playlists: [(pl, (0..<5).map(Self.song))], limit: 2)
        #expect(c.playlists[0].songIDs == ["i.0", "i.1"])
    }

    @Test func `round trip through the wire format`() throws {
        let c = AppleMusicCatalog.make(account: .web, library: (0..<50).map(Self.song), playlists: [],
                                       now: Date(timeIntervalSince1970: 1_800_000_000))
        let back = try AppleMusicCatalog(dictionary: c.dictionary())
        #expect(back == c)
    }

    @Test func `a newer catalog is refused, other payloads are not catalogs`() throws {
        struct V2: Encodable { var v = 2; var catalog = ["future": true] }
        let json = try JSONEncoder().encode(V2())
        let payload = try (json as NSData).compressed(using: .lzfse) as Data
        #expect(throws: AppleMusicCatalog.DecodeError.unsupportedVersion(2)) {
            try AppleMusicCatalog(dictionary: [AppleMusicCatalog.key: payload])
        }
        #expect(throws: AppleMusicCatalog.DecodeError.notACatalogPayload) {
            try AppleMusicCatalog(dictionary: SyncMessage.requestInventory.dictionary())
        }
        #expect(throws: AppleMusicCatalog.DecodeError.malformed) {
            try AppleMusicCatalog(dictionary: [AppleMusicCatalog.key: Data("not compressed".utf8)])
        }
    }

    /// An older watch app (protocol 1, no catalog support) decodes context and
    /// file metadata with `SyncMessage` / `TransferItem`: a catalog must read as
    /// "not a sync payload", which it ignores, never as a newer version (which
    /// would tell the user to update) or as a command.
    @Test func `older apps ignore the catalog`() throws {
        let dict = try AppleMusicCatalog.make(account: .device, library: [Self.song(1)], playlists: []).dictionary()
        #expect(throws: SyncDecodeError.notASyncPayload) { try SyncMessage(dictionary: dict) }
        #expect(throws: SyncDecodeError.notASyncPayload) { try TransferItem(metadata: dict) }
        #expect(SyncProtocol.version == 1)
    }

    @Test func `the watch library uses the am- prefix and is browse-only`() {
        let pl = MusicEntry(id: "p.1", kind: .playlist, title: "L", isLibrary: true)
        let lib = AppleMusicCatalog.make(account: .web, library: [Self.song(1)], playlists: [(pl, [Self.song(2)])]).musicLibrary()
        #expect(lib.tracks.map(\.id) == ["am-i.2", "am-i.1"])
        #expect(lib.tracks.allSatisfy { $0.source == .appleMusic && $0.fileName == nil && !$0.isPlayable })
        #expect(lib.playlists.map(\.id) == ["am-pl-p.1"])
        #expect(lib.playlists[0].trackIDs == ["am-i.2"] && lib.playlists[0].entriesLoaded)
    }

    @Test func `a large catalog goes as a file`() throws {
        // Random-ish titles so compression cannot hide the size.
        var rng = SeededRandom(seed: 7)
        let lib = (0..<AppleMusicCatalog.songLimit).map { i in
            MusicEntry(id: "i.\(rng.next())", kind: .song, title: "T\(rng.next())", artist: "A\(rng.next() % 500)",
                       album: "L\(rng.next() % 900)", durationMs: Int(rng.next() % 400_000), isLibrary: true)
        }
        let big = try AppleMusicCatalog.make(account: .device, library: lib, playlists: []).payload()
        #expect(AppleMusicCatalog.delivery(payloadBytes: big.count) == .file)
        let small = try AppleMusicCatalog.make(account: .device, library: Array(lib.prefix(20)), playlists: []).payload()
        #expect(AppleMusicCatalog.delivery(payloadBytes: small.count) == .context)
    }

    @Test func `a context delivered again does not undo a newer catalog`() {
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        let old = AppleMusicCatalog(account: .device, songs: [], playlists: [], generatedAt: t)
        let new = AppleMusicCatalog(account: .web, songs: [], playlists: [], generatedAt: t.addingTimeInterval(1))
        #expect(AppleMusicCatalog.shouldReplace(current: nil, with: old))
        #expect(AppleMusicCatalog.shouldReplace(current: old.generatedAt, with: new))
        #expect(!AppleMusicCatalog.shouldReplace(current: new.generatedAt, with: old))
        #expect(!AppleMusicCatalog.shouldReplace(current: old.generatedAt, with: old))
    }

    @Test func `the phone catalog wins over the watch's MusicKit`() {
        #expect(WatchAppleMusicSource.resolve(phoneCatalog: nil) == .watchMusicKit)
        #expect(WatchAppleMusicSource.resolve(phoneCatalog: nil).acceptsWatchMusicKit)
        let c = AppleMusicCatalog(account: .web, songs: [], playlists: [])
        #expect(WatchAppleMusicSource.resolve(phoneCatalog: c) == .phoneCatalog(.web))
        #expect(!WatchAppleMusicSource.resolve(phoneCatalog: c).acceptsWatchMusicKit)
    }
}

@Suite struct MusicAudioVariantsTests {
    @Test func `audioVariants request uses extend=audioVariants`() {
        let r = MusicAPIRequest.catalogSongAudioVariants(id: "1488408568", storefront: "tw")
        #expect(r.method == "GET")
        #expect(r.path == "/v1/catalog/tw/songs/1488408568?extend=audioVariants")
    }

    @Test func `parser reads the API audioVariants list`() throws {
        let json = """
        {"data":[{"id":"1488408568","type":"songs","attributes":{"name":"Blinding Lights","audioVariants":["dolby-atmos","lossless","lossy-stereo"]}}]}
        """
        let list = MusicAPIParser.audioVariants(Data(json.utf8))
        #expect(list == [.dolbyAtmos, .lossless, .lossyStereo])
        let none = "{\"data\":[{\"id\":\"1\",\"type\":\"songs\",\"attributes\":{\"name\":\"x\"}}]}"
        #expect(MusicAPIParser.audioVariants(Data(none.utf8)) == nil)
        #expect(MusicAPIParser.audioVariants(Data("not json".utf8)) == nil)
    }

    @Test func `lossless and Dolby Atmos flags, and unknown sources show neither`() {
        let both = NowPlayingInfo(title: "t", audioVariants: [.dolbyAtmos, .lossless, .lossyStereo])
        #expect(both.hasLossless && both.hasDolbyAtmos)
        let hiRes = NowPlayingInfo(title: "t", audioVariants: [.hiResLossless])
        #expect(hiRes.hasLossless && !hiRes.hasDolbyAtmos)
        let lossy = NowPlayingInfo(title: "t", audioVariants: [.lossyStereo])
        #expect(!lossy.hasLossless && !lossy.hasDolbyAtmos)
        let unknown = NowPlayingInfo(title: "t")
        #expect(!unknown.hasLossless && !unknown.hasDolbyAtmos)
        let atmos = NowPlayingInfo(title: "t", audioVariants: [.dolbyAtmos])
        #expect(!atmos.hasLossless && atmos.hasDolbyAtmos)
    }
}
