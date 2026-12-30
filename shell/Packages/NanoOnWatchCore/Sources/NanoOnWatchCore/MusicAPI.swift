import Foundation

// One item as the iPhone's music client shows it, from either account source, and
// the Apple Music API (REST) requests and responses the in-app account uses.

public enum MusicEntryKind: String, Codable, CaseIterable, Hashable, Sendable {
    case song
    case album
    case artist
    case playlist
}

/// A song, album, artist or playlist in a list. The device account fills it from
/// MusicKit items, the in-app account from Apple Music API resources.
public struct MusicEntry: Identifiable, Codable, Hashable, Sendable {
    /// Library ID (`i.…`, `l.…`, `p.…`, `r.…`) or catalog ID.
    public var id: String
    public var kind: MusicEntryKind
    public var title: String
    public var artist: String
    public var album: String
    public var durationMs: Int?
    public var trackNumber: Int?
    /// Apple Music artwork URL with `{w}` and `{h}` placeholders.
    public var artworkTemplate: String?
    /// The catalog ID, for an item in the catalog (needed to add it to the library).
    public var catalogID: String?
    /// The item is in the user's library (a `library-…` resource).
    public var isLibrary: Bool
    /// A library playlist the user may edit (API `canEdit`).
    public var canEdit: Bool
    // Song details for Genres, Composers, Compilations and Genius (`PlayerMusicBrowse`).
    // Nil when the source does not give them.
    public var genre: String?
    public var composer: String?
    public var year: Int?
    public var playCount: Int?
    /// The song's album is a compilation (iTunes "Part of a compilation").
    public var isCompilation: Bool?
    /// False when MusicKit knows the song only in the cloud (Sync Library on, not
    /// downloaded). Nil when the source does not say (imported files, catalog).
    public var isDownloaded: Bool?
    /// When the song was added to the library / file last modified (change detection).
    public var libraryAddedAt: Date?
    /// Disc of a multi-disc album; the album's songs go disc by disc, then by track
    /// (firmware `item.disc_number`, `track_number`). Nil when the source does not say.
    public var discNumber: Int?
    // Classical work and movement (MusicKit `Song.workName` and friends). Nil when
    // the source does not give them; `ClassicalTitleParser` is the fallback.
    public var workName: String?
    public var movementName: String?
    public var movementNumber: Int?
    public var movementCount: Int?

    public init(id: String, kind: MusicEntryKind, title: String, artist: String = "", album: String = "",
                durationMs: Int? = nil, trackNumber: Int? = nil, artworkTemplate: String? = nil,
                catalogID: String? = nil, isLibrary: Bool, canEdit: Bool = false,
                genre: String? = nil, composer: String? = nil, year: Int? = nil, playCount: Int? = nil,
                isCompilation: Bool? = nil, isDownloaded: Bool? = nil, libraryAddedAt: Date? = nil,
                discNumber: Int? = nil, workName: String? = nil, movementName: String? = nil,
                movementNumber: Int? = nil, movementCount: Int? = nil) {
        self.id = id
        self.kind = kind
        self.title = title
        self.artist = artist
        self.album = album
        self.durationMs = durationMs
        self.trackNumber = trackNumber
        self.artworkTemplate = artworkTemplate
        self.catalogID = catalogID
        self.isLibrary = isLibrary
        self.canEdit = canEdit
        self.genre = genre
        self.composer = composer
        self.year = year
        self.playCount = playCount
        self.isCompilation = isCompilation
        self.isDownloaded = isDownloaded
        self.libraryAddedAt = libraryAddedAt
        self.discNumber = discNumber
        self.workName = workName
        self.movementName = movementName
        self.movementNumber = movementNumber
        self.movementCount = movementCount
    }

    /// The artwork at `side` pixels square, or nil when the item has none.
    public func artworkURL(side: Int) -> URL? {
        guard let t = artworkTemplate, side > 0 else { return nil }
        let s = t.replacingOccurrences(of: "{w}", with: "\(side)")
            .replacingOccurrences(of: "{h}", with: "\(side)")
            .replacingOccurrences(of: "{f}", with: "jpg")
        return URL(string: s)
    }

    /// The ID MusicKit JS should queue: the catalog ID when there is one (library
    /// IDs play only for the signed-in account), else the library ID.
    public var playbackID: String { catalogID ?? id }
}

public struct MusicSearchResults: Equatable, Sendable {
    public var songs: [MusicEntry]
    public var albums: [MusicEntry]
    public var artists: [MusicEntry]
    public var playlists: [MusicEntry]

    public init(songs: [MusicEntry] = [], albums: [MusicEntry] = [], artists: [MusicEntry] = [], playlists: [MusicEntry] = []) {
        self.songs = songs
        self.albums = albums
        self.artists = artists
        self.playlists = playlists
    }

    public var isEmpty: Bool { songs.isEmpty && albums.isEmpty && artists.isEmpty && playlists.isEmpty }
}

/// A song's audio quality variants, as Apple Music reports them: Apple Music API
/// `audioVariants` (`extend=audioVariants`) and MusicKit `Song.audioVariants`.
/// Raw values follow the Apple Music API strings. Nil on `NowPlayingInfo` means the
/// source could not say (imported files, radio, offline lookup); the nano shows no
/// label then.
public enum PlayerAudioVariant: String, Codable, Hashable, Sendable {
    case dolbyAtmos = "dolby-atmos"
    case dolbyAudio = "dolby-audio"
    case hiResLossless = "hi-res-lossless"
    case lossless = "lossless"
    case lossyStereo = "lossy-stereo"
    case spatialAudio = "spatial-audio"
}

/// What the Now Playing screen and the mini player show, from either player.
public struct NowPlayingInfo: Equatable, Sendable {
    public var title: String
    public var artist: String
    public var album: String
    public var artworkURL: URL?
    public var duration: TimeInterval
    public var elapsed: TimeInterval
    public var isPlaying: Bool
    /// 使用者要求的擴充（非韌體）：Apple Music 的音質變體；拿不到資料時為 nil。
    public var audioVariants: [PlayerAudioVariant]?
    /// Composer, work and movement of a classical track; nil when unknown.
    public var composer: String?
    public var workName: String?
    public var movementName: String?
    public var movementNumber: Int?
    public var movementCount: Int?
    /// MusicKit `Song.genreNames` ("Classical", "Music"); nil when unknown.
    public var genreNames: [String]?

    public init(title: String, artist: String = "", album: String = "", artworkURL: URL? = nil,
                duration: TimeInterval = 0, elapsed: TimeInterval = 0, isPlaying: Bool = false,
                audioVariants: [PlayerAudioVariant]? = nil, composer: String? = nil,
                workName: String? = nil, movementName: String? = nil,
                movementNumber: Int? = nil, movementCount: Int? = nil, genreNames: [String]? = nil) {
        self.title = title
        self.artist = artist
        self.album = album
        self.artworkURL = artworkURL
        self.duration = duration
        self.elapsed = elapsed
        self.isPlaying = isPlaying
        self.audioVariants = audioVariants
        self.composer = composer
        self.workName = workName
        self.movementName = movementName
        self.movementNumber = movementNumber
        self.movementCount = movementCount
        self.genreNames = genreNames
    }

    /// 0…1 for the progress bar; 0 when the duration is unknown.
    public var progress: Double {
        guard duration > 0, duration.isFinite, elapsed.isFinite else { return 0 }
        return min(1, max(0, elapsed / duration))
    }

    /// 使用者要求的擴充（非韌體）：無損（含高解析度無損）。
    public var hasLossless: Bool {
        audioVariants?.contains { $0 == .lossless || $0 == .hiResLossless } ?? false
    }

    /// 使用者要求的擴充（非韌體）：杜比全景聲。
    public var hasDolbyAtmos: Bool {
        audioVariants?.contains(.dolbyAtmos) ?? false
    }

    /// The state the MusicKit JS page reports through the script bridge:
    /// `{title, artist, album, artwork, duration, time, playing}` (seconds;
    /// `artwork` is a URL template). Nil for an empty queue (no title).
    public static func fromBridge(_ body: [String: Any]) -> NowPlayingInfo? {
        guard let title = body["title"] as? String, !title.isEmpty else { return nil }
        func num(_ k: String) -> Double {
            let v = (body[k] as? NSNumber)?.doubleValue ?? 0
            return v.isFinite ? max(0, v) : 0
        }
        let art = (body["artwork"] as? String).flatMap {
            MusicEntry(id: "", kind: .song, title: "", artworkTemplate: $0, isLibrary: false).artworkURL(side: 600)
        }
        return NowPlayingInfo(title: title, artist: body["artist"] as? String ?? "", album: body["album"] as? String ?? "",
                              artworkURL: art, duration: num("duration"), elapsed: num("time"),
                              isPlaying: (body["playing"] as? Bool) ?? false)
    }
}

// MARK: - Apple Music API responses

public enum MusicAPIParseError: Error, Equatable {
    case malformed
}

public struct MusicAPIPage: Equatable, Sendable {
    public var items: [MusicEntry]
    /// Path of the next page (`/v1/me/library/songs?offset=100`), if any.
    public var next: String?
}

public enum MusicAPIParser {
    struct Resource: Decodable {
        var id: String
        var type: String
        var attributes: Attributes?
        var relationships: Relationships?
    }

    /// `include=catalog` on library songs and albums: the catalog item, which has the
    /// composer and the compilation flag that library resources lack.
    struct Relationships: Decodable {
        struct Catalog: Decodable { var data: [CatalogResource]? }
        struct CatalogResource: Decodable { var attributes: Attributes? }
        var catalog: Catalog?
    }

    struct Attributes: Decodable {
        var name: String?
        var artistName: String?
        var albumName: String?
        var curatorName: String?
        var durationInMillis: Int?
        var trackNumber: Int?
        var discNumber: Int?
        var canEdit: Bool?
        var artwork: Artwork?
        var playParams: PlayParams?
        var genreNames: [String]?
        var composerName: String?
        var releaseDate: String?
        var isCompilation: Bool?
        var audioVariants: [String]?
    }

    struct Artwork: Decodable { var url: String? }

    struct PlayParams: Decodable {
        var id: String?
        var isLibrary: Bool?
        var catalogId: String?
    }

    struct Page: Decodable {
        var data: [Resource]
        var next: String?
    }

    /// `songs` and `library-songs` → (.song, false/true). Unknown types (music
    /// videos, stations…) are skipped.
    static func kind(of type: String) -> (MusicEntryKind, Bool)? {
        let isLibrary = type.hasPrefix("library-")
        let base = isLibrary ? String(type.dropFirst("library-".count)) : type
        switch base {
        case "songs": return (.song, isLibrary)
        case "albums": return (.album, isLibrary)
        case "artists": return (.artist, isLibrary)
        case "playlists": return (.playlist, isLibrary)
        default: return nil
        }
    }

    static func entry(_ r: Resource) -> MusicEntry? {
        guard let (kind, isLibrary) = kind(of: r.type) else { return nil }
        let a = r.attributes
        let c = r.relationships?.catalog?.data?.first?.attributes
        let catalogID: String? = isLibrary ? a?.playParams?.catalogId : r.id
        // "Music" is the catch-all parent genre the API appends; the first other name is the song's.
        let genres = (a?.genreNames ?? c?.genreNames ?? []).filter { $0 != "Music" }
        let year = (a?.releaseDate ?? c?.releaseDate).flatMap { Int($0.prefix(4)) }
        return MusicEntry(
            id: r.id, kind: kind, title: a?.name ?? "",
            artist: a?.artistName ?? a?.curatorName ?? "", album: a?.albumName ?? "",
            durationMs: a?.durationInMillis, trackNumber: a?.trackNumber,
            artworkTemplate: a?.artwork?.url, catalogID: catalogID, isLibrary: isLibrary,
            canEdit: isLibrary && kind == .playlist && (a?.canEdit ?? false),
            genre: genres.first, composer: a?.composerName ?? c?.composerName, year: year,
            isCompilation: a?.isCompilation ?? c?.isCompilation,
            discNumber: a?.discNumber
        )
    }

    /// A `{"data": [...], "next": "…"}` page.
    public static func page(_ data: Data) throws -> MusicAPIPage {
        guard let p = try? JSONDecoder().decode(Page.self, from: data) else { throw MusicAPIParseError.malformed }
        return MusicAPIPage(items: p.data.compactMap(entry), next: p.next)
    }

    /// `GET /v1/catalog/{storefront}/search` → `{"results": {"songs": {"data": …}, …}}`.
    public static func search(_ data: Data) throws -> MusicSearchResults {
        struct Body: Decodable { var results: [String: Page]? }
        guard let body = try? JSONDecoder().decode(Body.self, from: data) else { throw MusicAPIParseError.malformed }
        let r = body.results ?? [:]
        func list(_ k: String) -> [MusicEntry] { r[k]?.data.compactMap(entry) ?? [] }
        return MusicSearchResults(songs: list("songs"), albums: list("albums"), artists: list("artists"),
                                  playlists: list("playlists"))
    }

    /// `GET /v1/me/storefront` → the first storefront ID ("tw").
    public static func storefront(_ data: Data) throws -> String {
        struct Raw: Decodable { var data: [Resource] }
        guard let id = (try? JSONDecoder().decode(Raw.self, from: data))?.data.first?.id, !id.isEmpty else {
            throw MusicAPIParseError.malformed
        }
        return id
    }

    /// `GET /v1/catalog/{storefront}/songs/{id}?extend=audioVariants` → the song's
    /// `attributes.audioVariants` as variants; nil when the response has none.
    public static func audioVariants(_ data: Data) -> [PlayerAudioVariant]? {
        struct Body: Decodable { var data: [Resource] }
        guard let body = try? JSONDecoder().decode(Body.self, from: data),
              let raw = body.data.first?.attributes?.audioVariants else { return nil }
        return raw.compactMap(PlayerAudioVariant.init(rawValue:))
    }

    /// The `errors[].detail` (or title) strings of an error response.
    public static func errorMessages(_ data: Data) -> [String] {
        struct E: Decodable { var title: String?; var detail: String? }
        struct Body: Decodable { var errors: [E] }
        return (try? JSONDecoder().decode(Body.self, from: data))?.errors.compactMap { $0.detail ?? $0.title } ?? []
    }
}

// MARK: - Apple Music API requests

/// The Apple Music API requests the in-app account makes (method, path, body).
public struct MusicAPIRequest: Equatable, Sendable {
    public var method: String
    /// Path and query under `https://api.music.apple.com`.
    public var path: String
    public var body: Data?

    public static let base = URL(string: "https://api.music.apple.com")!
    /// The API's page size limit for library resources.
    public static let pageLimit = 100

    public init(method: String = "GET", path: String, body: Data? = nil) {
        self.method = method
        self.path = path
        self.body = body
    }

    public var url: URL? { URL(string: path, relativeTo: Self.base)?.absoluteURL }

    static func encode(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    public static let storefront = MusicAPIRequest(path: "/v1/me/storefront")

    public static func library(_ kind: MusicEntryKind, offset: Int = 0) -> MusicAPIRequest {
        let name = switch kind {
        case .song: "songs"
        case .album: "albums"
        case .artist: "artists"
        case .playlist: "playlists"
        }
        let extra = kind == .song || kind == .album ? "&include=catalog" : ""
        return MusicAPIRequest(path: "/v1/me/library/\(name)?limit=\(pageLimit)&offset=\(max(0, offset))\(extra)")
    }

    /// What is inside an entry: a playlist's or album's songs, an artist's albums.
    public static func children(of e: MusicEntry, storefront: String) -> MusicAPIRequest? {
        let id = encode(e.id)
        let sf = encode(storefront)
        switch (e.kind, e.isLibrary) {
        case (.playlist, true): return MusicAPIRequest(path: "/v1/me/library/playlists/\(id)/tracks?limit=\(pageLimit)")
        case (.album, true): return MusicAPIRequest(path: "/v1/me/library/albums/\(id)/tracks?limit=\(pageLimit)")
        case (.artist, true): return MusicAPIRequest(path: "/v1/me/library/artists/\(id)/albums?limit=\(pageLimit)")
        case (.playlist, false): return MusicAPIRequest(path: "/v1/catalog/\(sf)/playlists/\(id)/tracks?limit=\(pageLimit)")
        case (.album, false): return MusicAPIRequest(path: "/v1/catalog/\(sf)/albums/\(id)/tracks")
        case (.artist, false): return MusicAPIRequest(path: "/v1/catalog/\(sf)/artists/\(id)/albums?limit=25")
        case (.song, _): return nil
        }
    }

    /// Catalog search for songs, albums, artists and playlists. Nil for a blank term.
    public static func search(_ term: String, storefront: String, limit: Int = 25) -> MusicAPIRequest? {
        let t = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        let words = t.split(whereSeparator: \.isWhitespace).map { encode(String($0)) }.joined(separator: "+")
        return MusicAPIRequest(path: "/v1/catalog/\(encode(storefront))/search?term=\(words)"
            + "&types=songs,albums,artists,playlists&limit=\(min(25, max(1, limit)))")
    }

    /// A catalog song's audio quality variants (Apple Music API `extend=audioVariants`;
    /// 使用者要求的擴充（非韌體）).
    public static func catalogSongAudioVariants(id: String, storefront: String) -> MusicAPIRequest {
        MusicAPIRequest(path: "/v1/catalog/\(encode(storefront))/songs/\(encode(id))?extend=audioVariants")
    }

    /// Genius (catalog part): the catalog artist with this name (`types=artists`, one result).
    public static func artistSearch(_ name: String, storefront: String) -> MusicAPIRequest? {
        let t = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        let words = t.split(whereSeparator: \.isWhitespace).map { encode(String($0)) }.joined(separator: "+")
        return MusicAPIRequest(path: "/v1/catalog/\(encode(storefront))/search?term=\(words)&types=artists&limit=1")
    }

    /// An artist view (`similar-artists`, `top-songs`): `GET /v1/catalog/{sf}/artists/{id}/view/{name}`.
    public static func artistView(_ artistID: String, _ view: String, storefront: String, limit: Int) -> MusicAPIRequest {
        MusicAPIRequest(path: "/v1/catalog/\(encode(storefront))/artists/\(encode(artistID))/view/\(encode(view))?limit=\(min(30, max(1, limit)))")
    }

    /// The `type` of an item in a request body.
    static func resourceType(_ e: MusicEntry) -> String {
        let base = switch e.kind {
        case .song: "songs"
        case .album: "albums"
        case .artist: "artists"
        case .playlist: "playlists"
        }
        return e.isLibrary ? "library-\(base)" : base
    }

    static func json(_ object: Any) -> Data? {
        try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    public static func createPlaylist(name: String, songs: [MusicEntry]) -> MusicAPIRequest {
        var body: [String: Any] = ["attributes": ["name": name]]
        let tracks = songs.filter { $0.kind == .song }.map { ["id": $0.id, "type": resourceType($0)] }
        if !tracks.isEmpty { body["relationships"] = ["tracks": ["data": tracks]] }
        return MusicAPIRequest(method: "POST", path: "/v1/me/library/playlists", body: json(body))
    }

    /// Nil when there is nothing to add or the playlist is not a library playlist.
    public static func addTracks(_ songs: [MusicEntry], to playlist: MusicEntry) -> MusicAPIRequest? {
        let tracks = songs.filter { $0.kind == .song }.map { ["id": $0.id, "type": resourceType($0)] }
        guard !tracks.isEmpty, playlist.kind == .playlist, playlist.isLibrary else { return nil }
        return MusicAPIRequest(method: "POST", path: "/v1/me/library/playlists/\(encode(playlist.id))/tracks",
                               body: json(["data": tracks]))
    }

    /// `POST /v1/me/library?ids[songs]=…` adds catalog items; library items need nothing.
    public static func addToLibrary(_ entries: [MusicEntry]) -> MusicAPIRequest? {
        var groups: [String: [String]] = [:]
        for e in entries where !e.isLibrary && (e.kind == .song || e.kind == .album) {
            guard let id = e.catalogID else { continue }
            groups[resourceType(e), default: []].append(encode(id))
        }
        guard !groups.isEmpty else { return nil }
        let query = groups.keys.sorted().map { "ids%5B\($0)%5D=\(groups[$0]!.joined(separator: ","))" }.joined(separator: "&")
        return MusicAPIRequest(method: "POST", path: "/v1/me/library?\(query)")
    }
}

#if !CLIO_STORE
public typealias Nano7AudioVariant = PlayerAudioVariant
#endif
