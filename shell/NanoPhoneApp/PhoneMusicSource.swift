import AVFoundation
import MediaPlayer
import NanoOnWatchCore
import Observation
import UIKit

/// The iPhone's music library through MediaPlayer. Only DRM-free files that are
/// on the iPhone can be copied: an Apple Music (protected) item has no
/// `assetURL`, and neither does an item that is only in iCloud. Those are listed
/// honestly as "cannot be copied" and never sent.
@MainActor
@Observable
final class PhoneMusicSource {
    enum Access: Equatable {
        case notDetermined
        case denied
        case authorized
    }

    private(set) var access: Access = .notDetermined
    private(set) var library = PhoneLibrary()
    private(set) var isLoading = false
    @ObservationIgnored private var items: [String: MPMediaItem] = [:]
    /// Lyrics read so far, only for songs the sync plan touches (`detailed`).
    @ObservationIgnored private var lyricsCache: [String: (text: String, unavailable: Bool)] = [:]
    let demo: Bool

    /// ClioPod: more tracks to sync (episodes downloaded for the watch) and
    /// where their files are. The personal app leaves these nil.
    static var extraTracks: (@MainActor () -> [PhoneTrack])?
    static var extraFile: (@MainActor (String) -> URL?)?

    init(demo: Bool) {
        self.demo = demo
        access = demo ? .authorized : Self.currentAccess()
    }

    static func currentAccess() -> Access {
        switch MPMediaLibrary.authorizationStatus() {
        case .authorized: .authorized
        case .notDetermined: .notDetermined
        default: .denied
        }
    }

    func requestAccess() async {
        _ = await withCheckedContinuation { (c: CheckedContinuation<MPMediaLibraryAuthorizationStatus, Never>) in
            MPMediaLibrary.requestAuthorization { c.resume(returning: $0) }
        }
        access = Self.currentAccess()
        await load()
    }

    func load() async {
        #if DEBUG
        if demo {
            library = DemoData.musicLibrary()
            return
        }
        #endif
        access = Self.currentAccess()
        guard access == .authorized else {
            library = PhoneLibrary(tracks: ImportedSongStore.shared.library.phoneTracks + (Self.extraTracks?() ?? []))
            return
        }
        isLoading = true
        defer { isLoading = false }
        // A large library takes long to read through MediaPlayer; read it off the
        // main actor so the tabs keep responding (docs/NANO6-PERF.md).
        let read = await Self.readLibrary(stars: StarStore.shared.ratings)
        items = read.items
        var old = read.ratings
        for t in ImportedSongStore.shared.library.phoneTracks where t.metadata.rating > 0 {
            old[StarRatings.key(title: t.metadata.title, artist: t.metadata.artist)] = t.metadata.rating
        }
        StarStore.shared.learn(old)
        lyricsCache = [:]
        library = PhoneLibrary(tracks: read.library.tracks + ImportedSongStore.shared.library.phoneTracks
                                   + (Self.extraTracks?() ?? []),
                               playlists: read.library.playlists)
    }

    /// MediaPlayer items are immutable once read; the box only carries them back.
    nonisolated private struct LibraryRead: @unchecked Sendable {
        let library: PhoneLibrary
        let items: [String: MPMediaItem]
        /// Ratings given in iTunes, by `StarRatings.key`.
        let ratings: [String: Int]
    }

    @concurrent
    private static func readLibrary(stars: StarRatings) async -> LibraryRead {
        let query = MPMediaQuery.songs()
        // Songs, podcasts, audiobooks and iTunes U: what the nano's Music menu lists.
        query.addFilterPredicate(MPMediaPropertyPredicate(value: MPMediaType.anyAudio.rawValue,
                                                          forProperty: MPMediaItemPropertyMediaType,
                                                          comparisonType: .contains))
        var tracks: [PhoneTrack] = []
        var byID: [String: MPMediaItem] = [:]
        var ratings: [String: Int] = [:]
        for item in query.items ?? [] {
            let id = String(item.persistentID)
            byID[id] = item
            var t = track(item)
            let key = StarRatings.key(title: t.metadata.title, artist: t.metadata.artist)
            if t.metadata.rating > 0 { ratings[key] = t.metadata.rating }
            if let own = stars.stars(key) { t.metadata.rating = own }
            tracks.append(t)
        }
        var playlists: [PlaylistMetadata] = []
        for case let p as MPMediaPlaylist in MPMediaQuery.playlists().collections ?? [] {
            let ids = p.items.map { String($0.persistentID) }.filter { byID[$0] != nil }
            guard !ids.isEmpty else { continue }
            playlists.append(PlaylistMetadata(id: String(p.persistentID), name: p.name ?? "", trackIDs: ids))
        }
        return LibraryRead(library: PhoneLibrary(tracks: tracks, playlists: playlists), items: byID, ratings: ratings)
    }

    nonisolated static func track(_ item: MPMediaItem) -> PhoneTrack {
        let kind: MediaKind
        let type = item.mediaType
        if type.contains(.podcast) { kind = .podcast }
        else if type.contains(.audioBook) { kind = .audiobook }
        else if type.contains(.audioITunesU) { kind = .iTunesU }
        else { kind = .song }
        let meta = TrackMetadata(
            id: String(item.persistentID), title: item.title ?? "", artist: item.artist ?? "",
            albumArtist: item.albumArtist ?? "", album: item.albumTitle ?? "", genre: item.genre ?? "",
            composer: item.composer ?? "", duration: item.playbackDuration, mediaKind: kind,
            trackNumber: item.albumTrackNumber, discNumber: item.discNumber, playCount: item.playCount,
            rating: TrackTags.stars(mediaItemRating: item.rating), lastPlayed: item.lastPlayedDate,
            releaseDate: item.releaseDate, isCompilation: item.isCompilation ? true : nil
            // Lyrics are read later, only for songs on the watch (`detailed`).
        )
        let availability: TrackAvailability
        if item.assetURL != nil && !item.hasProtectedAsset {
            availability = .transferable
        } else if item.hasProtectedAsset {
            availability = .protected
        } else {
            availability = .notDownloaded
        }
        return PhoneTrack(metadata: meta, availability: availability,
                          estimatedBytes: PhoneTrack.estimatedBytes(duration: item.playbackDuration),
                          hasArtwork: item.artwork != nil)
    }

    /// The song's lyrics added for the sync (`SyncPlanner.plan` `detail`): read from
    /// MediaPlayer only for songs being sent or compared, so a 30,000-song library
    /// is not read in full; capped by `TrackTags.syncLyrics`. Imported songs already
    /// carry theirs.
    func detailed(_ meta: TrackMetadata) -> TrackMetadata {
        var result = embeddedDetail(meta)
        if result.lyrics.isEmpty, result.lyricsUnavailable != true,
           let cached = ClioLyricsStore.shared.cachedText(for: result) {
            let lyrics = TrackTags.syncLyrics(cached)
            result.lyrics = lyrics.text
            result.lyricsUnavailable = lyrics.unavailable ? true : nil
        }
        return result
    }

    private func embeddedDetail(_ meta: TrackMetadata) -> TrackMetadata {
        guard meta.lyrics.isEmpty, meta.lyricsUnavailable == nil, let item = items[meta.id] else { return meta }
        let lyrics: (text: String, unavailable: Bool)
        if let cached = lyricsCache[meta.id] {
            lyrics = cached
        } else {
            lyrics = TrackTags.syncLyrics(item.lyrics)
            lyricsCache[meta.id] = lyrics
        }
        var m = meta
        m.lyrics = lyrics.text
        m.lyricsUnavailable = lyrics.unavailable ? true : nil
        return m
    }

    enum ExportError: Error, LocalizedError {
        case notAvailable
        case exportFailed(String)

        var errorDescription: String? {
            switch self {
            case .notAvailable: "這首歌無法從 iPhone 讀取（受保護或未下載）。"
            case let .exportFailed(m): "匯出失敗：\(m)"
            }
        }
    }

    /// Export a DRM-free track to an M4A (AAC) file with AVAssetExportSession.
    func exportAudio(id: String, to url: URL) async throws -> URL {
        #if DEBUG
        if demo { return try DemoData.writeTone(to: url, seconds: 4) }
        #endif
        let assetURL: URL
        if let extra = Self.extraFile?(id) {
            assetURL = extra
        } else if ImportedSongLibrary.isImportedID(id) {
            // A song imported from Files: its own copy, re-encoded to M4A like the rest.
            guard let file = ImportedSongStore.shared.fileURL(id: id) else { throw ExportError.notAvailable }
            assetURL = file
        } else {
            guard let item = items[id], let itemURL = item.assetURL, !item.hasProtectedAsset else {
                throw ExportError.notAvailable
            }
            assetURL = itemURL
        }
        let asset = AVURLAsset(url: assetURL)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw ExportError.exportFailed("AVAssetExportSession")
        }
        try? FileManager.default.removeItem(at: url)
        try await session.export(to: url, as: .m4a)
        return url
    }

    /// Album artwork at the nano's 240-pixel size (2x for the watch), as JPEG.
    func exportArtwork(id: String, to url: URL) throws -> URL? {
        #if DEBUG
        if demo { return nil }
        #endif
        guard let art = items[id]?.artwork,
              let data = art.image(at: CGSize(width: 480, height: 480))?.jpegData(compressionQuality: 0.85) else { return nil }
        try data.write(to: url)
        return url
    }

    /// A small cover image for the iPhone lists.
    func artwork(id: String, side: CGFloat) -> UIImage? {
        items[id]?.artwork?.image(at: CGSize(width: side, height: side))
    }
}
