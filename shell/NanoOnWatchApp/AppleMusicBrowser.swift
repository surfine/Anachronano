import Foundation
import MusicKit
import NanoOnWatchCore
import struct NanoOnWatchCore.MusicTrack
import os

/// Shows the user's Apple Music library in the nano's music lists. When the iPhone
/// has sent a catalog (`AppleMusicCatalog`, the account chosen in the iPhone app)
/// that is what the lists show; otherwise the watch reads its own library with
/// MusicKit. Browse-only: `ApplicationMusicPlayer` and `SystemMusicPlayer` are
/// unavailable on watchOS (WatchOS27.2.sdk MusicKit swiftinterface), so these items
/// are drawn grey and cannot start playback.
///
/// Songs are fetched once and grouped by the same Core rules as the synced files,
/// so artists, albums, genres and composers come out of one request and match the
/// nano's drill-down. Playlists are a second request; their entries load when one
/// is opened.
@MainActor
final class AppleMusicBrowser {
    static let log = Logger(subsystem: "me.aaronlau.Anachronano", category: "musickit")
    /// The most songs read into the lists. Enough for the browse lists without
    /// holding a very large library in memory on the watch.
    static let songLimit = 3000

    private let store: PlayerOSStore
    private var playlists: [String: Playlist] = [:]
    /// Where the shown library comes from (the iPhone's catalog wins).
    private(set) var source = WatchAppleMusicSource.watchMusicKit
    private var shownCatalogDate: Date?
    private static var catalogFile: URL {
        URL.applicationSupportDirectory.appending(path: "NanoLibrary/AppleMusicCatalog.bin")
    }

    init(store: PlayerOSStore) {
        self.store = store
        if let data = try? Data(contentsOf: Self.catalogFile), let catalog = try? AppleMusicCatalog.decode(payload: data) {
            show(catalog)
        }
    }

    /// A catalog arrived from the iPhone: keep it across launches and show it.
    func applyPhoneCatalog(_ catalog: AppleMusicCatalog) {
        guard AppleMusicCatalog.shouldReplace(current: shownCatalogDate, with: catalog) else {
            Self.log.info("kept the newer catalog (incoming one is from \(catalog.generatedAt, privacy: .public))")
            return
        }
        do {
            try FileManager.default.createDirectory(at: Self.catalogFile.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try catalog.payload().write(to: Self.catalogFile, options: .atomic)
        } catch {
            Self.log.error("could not save the iPhone catalog: \(error.localizedDescription, privacy: .public)")
        }
        show(catalog)
    }

    private func show(_ catalog: AppleMusicCatalog) {
        shownCatalogDate = catalog.generatedAt
        source = WatchAppleMusicSource.resolve(phoneCatalog: catalog)
        playlists = [:]
        store.appleMusicLibrary = catalog.musicLibrary()
        store.appleMusicStatus = .authorized(songCount: catalog.songs.count)
        Self.log.info("""
            iPhone catalog (\(catalog.account.rawValue, privacy: .public)): \(catalog.songs.count, privacy: .public) songs, \
            \(catalog.playlists.count, privacy: .public) playlists\(catalog.truncated ? ", truncated" : "", privacy: .public)
            """)
    }

    /// How long to wait for the authorization answer before showing the lists
    /// without Apple Music. On the watchOS 27.2 simulator `MusicAuthorization.request()`
    /// showed no prompt and had not returned after 20 s.
    static let authorizationTimeout: Duration = .seconds(15)

    /// Ask once (the first time Music opens) and load the library.
    func loadIfNeeded() async {
        guard store.appleMusicStatus == .notRequested else { return }
        store.appleMusicStatus = .loading
        let status = MusicAuthorization.currentStatus
        Self.log.info("MusicKit current status: \(String(describing: status), privacy: .public)")
        guard status == .notDetermined else {
            await apply(status)
            return
        }
        // The request runs on its own, so a late answer still takes effect.
        Task { @MainActor in
            let answer = await MusicAuthorization.request()
            Self.log.info("MusicKit authorization answer: \(String(describing: answer), privacy: .public)")
            await self.apply(answer)
        }
        try? await Task.sleep(for: Self.authorizationTimeout)
        if store.appleMusicStatus == .loading {
            Self.log.error("MusicKit authorization: no answer after 15 s; showing synced music only")
        }
        let settled = store.appleMusicStatus.timedOut()
        if settled != store.appleMusicStatus { store.appleMusicStatus = settled }
    }

    private func apply(_ status: MusicAuthorization.Status) async {
        // A late answer must not replace the iPhone's catalog.
        guard source.acceptsWatchMusicKit else { return }
        Self.log.info("MusicKit authorization: \(String(describing: status), privacy: .public)")
        switch status {
        case .authorized:
            await load()
        case .denied:
            store.appleMusicStatus = .denied
        case .restricted:
            store.appleMusicStatus = .restricted
        default:
            store.appleMusicStatus = .failed("authorization \(status)")
        }
    }

    private func load() async {
        do {
            var songRequest = MusicLibraryRequest<Song>()
            songRequest.limit = Self.songLimit
            let songs = try await songRequest.response().items
            var playlistRequest = MusicLibraryRequest<Playlist>()
            playlistRequest.limit = 500
            let lists = try await playlistRequest.response().items
            guard source.acceptsWatchMusicKit else { return }
            playlists = Dictionary(lists.map { (Self.playlistID($0.id), $0) }, uniquingKeysWith: { a, _ in a })
            store.appleMusicLibrary = MusicLibrary(
                tracks: songs.map(Self.track),
                playlists: lists.map {
                    LibraryPlaylist(id: Self.playlistID($0.id), name: $0.name, trackIDs: [],
                                    source: .appleMusic, entriesLoaded: false)
                }
            )
            store.appleMusicStatus = .authorized(songCount: songs.count)
            Self.log.info("MusicKit library: \(songs.count, privacy: .public) songs, \(lists.count, privacy: .public) playlists")
        } catch {
            store.appleMusicStatus = .failed(String(describing: error))
            Self.log.error("MusicKit library request failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// Fetch one Apple Music playlist's entries when it is opened.
    func loadEntries(playlistID: String) async {
        guard let playlist = playlists[playlistID],
              let i = store.appleMusicLibrary.playlists.firstIndex(where: { $0.id == playlistID }),
              !store.appleMusicLibrary.playlists[i].entriesLoaded
        else { return }
        do {
            let detailed = try await playlist.with([.tracks])
            var library = store.appleMusicLibrary
            var known = Set(library.tracks.map(\.id))
            var ids: [String] = []
            for entry in detailed.tracks ?? [] {
                guard case let .song(song) = entry else { continue }
                let t = Self.track(song)
                ids.append(t.id)
                if !known.contains(t.id) {
                    library.tracks.append(t)
                    known.insert(t.id)
                }
            }
            library.playlists[i].trackIDs = ids
            library.playlists[i].entriesLoaded = true
            store.appleMusicLibrary = library
        } catch {
            Self.log.error("playlist entries failed: \(String(describing: error), privacy: .public)")
        }
    }

    static func playlistID(_ id: MusicItemID) -> String { "am-pl-\(id.rawValue)" }

    static func track(_ s: Song) -> MusicTrack {
        MusicTrack(
            id: "am-\(s.id.rawValue)", title: s.title, artist: s.artistName, album: s.albumTitle ?? "",
            genre: s.genreNames.first ?? "", composer: s.composerName ?? "", duration: s.duration ?? 0,
            mediaKind: .song, trackNumber: s.trackNumber ?? 0, discNumber: s.discNumber ?? 0,
            playCount: s.playCount ?? 0, lastPlayed: s.lastPlayedDate, releaseDate: s.releaseDate,
            fileName: nil, source: .appleMusic
        )
    }
}
