import MediaPlayer
import NanoOnWatchCore
import MusicKit

/// One song's lyrics and star rating, read when asked for (a 30,000-song library is
/// never read in full for them). No nano 7 screen shows these yet: the nano 7
/// firmware has no lyrics screen (no "Lyrics" string in SilverDB), and its rating
/// layout (`GotoRatingLayout`, `TStarRatingView`) has no recovered geometry. The
/// second account (Apple Music API) gives neither: lyrics need an entitlement the
/// app does not have, and the API has no user star rating.
@MainActor
enum SongDetailsLoader {
    struct Details: Equatable {
        var lyrics: String?
        var stars: Int
    }

    /// Imported songs: from their file tags. Device library songs: MediaPlayer by
    /// persistent ID (MusicKit's on-device library song IDs are that number).
    static func details(songID id: String) -> Details? {
        if ImportedSongLibrary.isImportedID(id) {
            guard let s = ImportedSongStore.shared.song(id: id) else { return nil }
            return Details(lyrics: s.lyrics, stars: TrackTags.stars(mediaItemRating: s.rating ?? 0))
        }
        #if os(iOS)
        guard MPMediaLibrary.authorizationStatus() == .authorized, let pid = UInt64(id) else { return nil }
        let query = MPMediaQuery.songs()
        query.addFilterPredicate(MPMediaPropertyPredicate(value: NSNumber(value: pid),
                                                          forProperty: MPMediaItemPropertyPersistentID))
        guard let item = query.items?.first else { return nil }
        return Details(lyrics: TrackTags.normalizedLyrics(item.lyrics),
                       stars: TrackTags.stars(mediaItemRating: item.rating))
        #else
        return nil
        #endif
    }
}

/// 補充 1: metadata resolved for ClioPod's system track through the MusicKit
/// catalog (lyrics, lossless / Dolby Atmos variants and album information).
struct ClioSystemTrackDetails: Sendable, Equatable {
    var id: String
    var album: String?
    var trackNumber: Int?
    var discNumber: Int?
    var year: Int?
    var genre: String?
    var composer: String?
    var duration: TimeInterval?
    var hasLyrics: Bool
    var lyrics: String?
    var variants: [PlayerAudioVariant]?
}

/// Looks up a system track by its ID through MusicKit's catalog request and
/// MusicDataRequest (lyrics endpoint). Results are cached per track ID so the
/// Now Playing screen and the playback backend share one lookup.
@MainActor
enum ClioSystemCatalog {
    private static var cache: [String: ClioSystemTrackDetails] = [:]
    private static var pending: [String: Task<ClioSystemTrackDetails?, Never>] = [:]

    static func details(songID: String, song: Song? = nil) async -> ClioSystemTrackDetails? {
        if let cached = cache[songID] { return cached }
        if let running = pending[songID] { return await running.value }
        let task = Task<ClioSystemTrackDetails?, Never> {
            await fetch(songID: songID, song: song)
        }
        pending[songID] = task
        let result = await task.value
        pending[songID] = nil
        if let result { cache[songID] = result }
        return result
    }

    static func lyrics(songID: String) async -> String? {
        await details(songID: songID)?.lyrics
    }

    static func hasLyrics(songID: String) async -> Bool? {
        await details(songID: songID)?.hasLyrics
    }

    private static func fetch(songID: String, song: Song?) async -> ClioSystemTrackDetails? {
        var resolved: Song?
        let request = MusicCatalogResourceRequest<Song>(matching: \.id, equalTo: MusicItemID(songID))
        if let first = try? await request.response().items.first {
            resolved = first
        } else if let song {
            resolved = try? await song.with([.audioVariants, .albums])
        }
        guard let base = resolved else { return nil }
        let extended = (try? await base.with([.audioVariants, .albums])) ?? base
        let variants: [PlayerAudioVariant]? = extended.audioVariants.map { list in
            list.compactMap { v in
                switch v {
                case .dolbyAtmos: .dolbyAtmos
                case .dolbyAudio: .dolbyAudio
                case .lossless: .lossless
                case .highResolutionLossless: .hiResLossless
                case .lossyStereo: .lossyStereo
                case .spatialAudio: .spatialAudio
                @unknown default: nil
                }
            }
        }
        let album = extended.albumTitle ?? extended.albums?.first?.title ?? song?.albumTitle
        let year = extended.releaseDate.map { Calendar(identifier: .gregorian).component(.year, from: $0) }
        let lyrics = await fetchLyrics(catalogID: extended.id.rawValue, hasLyrics: extended.hasLyrics)
        return ClioSystemTrackDetails(
            id: extended.id.rawValue,
            album: album,
            trackNumber: extended.trackNumber,
            discNumber: extended.discNumber,
            year: year,
            genre: extended.genreNames.first { $0 != "Music" },
            composer: extended.composerName,
            duration: extended.duration,
            hasLyrics: extended.hasLyrics,
            lyrics: lyrics,
            variants: variants
        )
    }

    private static func fetchLyrics(catalogID: String, hasLyrics: Bool) async -> String? {
        #if !SELF_EDITION
        return nil
        #else
        guard hasLyrics else { return nil }
        do {
            let storefront = (try? await MusicDataRequest.currentCountryCode) ?? "us"
            guard let url = URL(string: "https://api.music.apple.com/v1/catalog/\(storefront)/songs/\(catalogID)/lyrics") else {
                return nil
            }
            let response = try await MusicDataRequest(urlRequest: URLRequest(url: url)).response()
            return parseLyrics(response.data)
        } catch {
            return nil
        }
        #endif
    }

    private static func parseLyrics(_ data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = json["data"] as? [[String: Any]],
              let attributes = items.first?["attributes"] as? [String: Any] else { return nil }
        if let ttml = attributes["ttml"] as? String {
            return plainText(fromTTML: ttml)
        }
        if let lyrics = attributes["lyrics"] as? String {
            return TrackTags.normalizedLyrics(lyrics)
        }
        return nil
    }

    private static func plainText(fromTTML ttml: String) -> String? {
        var lines: [String] = []
        if let regex = try? NSRegularExpression(pattern: "<p[^>]*>(.*?)</p>",
                                                options: [.dotMatchesLineSeparators, .caseInsensitive]) {
            let ns = ttml as NSString
            let matches = regex.matches(in: ttml, range: NSRange(location: 0, length: ns.length))
            for match in matches where match.numberOfRanges > 1 {
                let cleaned = stripTags(ns.substring(with: match.range(at: 1)))
                if !cleaned.isEmpty { lines.append(cleaned) }
            }
        }
        if lines.isEmpty {
            return TrackTags.normalizedLyrics(stripTags(ttml))
        }
        return TrackTags.normalizedLyrics(lines.joined(separator: "\n"))
    }

    private static func stripTags(_ text: String) -> String {
        var s = text
            .replacingOccurrences(of: "<br/>", with: "\n", options: .caseInsensitive)
            .replacingOccurrences(of: "<br />", with: "\n", options: .caseInsensitive)
        s = s.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        let entities = ["&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&apos;": "'", "&#39;": "'"]
        for (entity, replacement) in entities {
            s = s.replacingOccurrences(of: entity, with: replacement)
        }
        let lines = s.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .joined(separator: "\n")
        return lines.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
