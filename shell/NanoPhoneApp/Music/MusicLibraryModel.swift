import Foundation
import NanoOnWatchCore
import Observation
import os

/// Side lists cached beside the index (Artists, Albums, Playlists). Nonisolated so
/// it can be read and written off the main thread.
nonisolated struct MusicSideListsCache: Codable, Equatable, Sendable {
    var artists: [MusicEntry] = []
    var artistSections: [LibraryIndexSection] = []
    var albums: [MusicEntry] = []
    var albumSections: [LibraryIndexSection] = []
    var playlists: [MusicEntry] = []

    init() {}

    /// Built off the main thread from the backend lists (and imported files).
    static func make(artists: [MusicEntry], albums: [MusicEntry], playlists: [MusicEntry]) -> MusicSideListsCache {
        var c = MusicSideListsCache()
        c.artists = PlayerList.sorted(artists)
        c.artistSections = PlayerList.sections(forSortedTitles: c.artists.map(\.title))
        c.albums = PlayerList.sorted(albums)
        c.albumSections = PlayerList.sections(forSortedTitles: c.albums.map(\.title))
        c.playlists = playlists
        return c
    }
}

/// Background-built library index for the nano Music screens (ticket H).
///
/// The first launch builds PlayerLibraryIndex from the account's songs and the
/// imported files on a background thread, caches it to a binary plist and to a
/// side-lists plist. The next launch shows the cached index at once and then
/// compares the source library's signature (count, latest add date, content
/// hash): unchanged means no rebuild; small changes are patched incrementally;
/// large changes rebuild. Nothing here sorts, groups or folds on the main thread
/// beyond publishing finished values.
@MainActor
@Observable
final class MusicLibraryModel {
    static let log = Logger(subsystem: AppIdentity.logSubsystem, category: "music-library")

    enum Phase: Equatable { case idle, loading, ready }

    private(set) var index: PlayerLibraryIndex = .empty
    /// True once a cache or a build has been published, so screens can tell
    /// "still loading" from "empty library".
    private(set) var hasPublished = false
    private(set) var phase: Phase = .idle
    /// Bumped whenever published lists change.
    private(set) var generation = 0
    private(set) var artists: [MusicEntry] = []
    private(set) var artistSections: [LibraryIndexSection] = []
    private(set) var albums: [MusicEntry] = []
    private(set) var albumSections: [LibraryIndexSection] = []
    private(set) var playlists: [MusicEntry] = []
    private(set) var hasSideLists = false
    private(set) var cloudOnlyCount = 0
    private(set) var lastError: String?
    private(set) var lastRefreshAt: Date?
    /// True while a fetch is running, so a screen can say "Loading…" instead
    /// of "empty" right after access is granted.
    private(set) var isRefreshing = false
    private(set) var loadedFromCache = false

    @ObservationIgnored let compute = PlayerMusicComputeCache()
    @ObservationIgnored weak var owner: MusicAccountModel?
    @ObservationIgnored let imported: ImportedSongStore

    @ObservationIgnored private var activated = false
    @ObservationIgnored private var pipelineRunning = false
    @ObservationIgnored private var refreshQueued = false
    @ObservationIgnored private var loadedBackendID: ObjectIdentifier?
    @ObservationIgnored private var readyWaiters: [CheckedContinuation<PlayerLibraryIndex, Never>] = []
    @ObservationIgnored private var lastFetchedRevision: Int?
    @ObservationIgnored private var sideLists = MusicSideListsCache()
    @ObservationIgnored private var lastRefreshStart: Date?

    init(imported: ImportedSongStore) {
        self.imported = imported
    }

    func attach(_ owner: MusicAccountModel) { self.owner = owner }

    // MARK: Published helpers

    var songs: [MusicEntry] { index.songs }
    var songSections: [LibraryIndexSection] { index.songSections }
    var songCount: Int { index.songs.count }
    var genres: [PlayerIndexedGroup] { index.genres }
    var composers: [PlayerIndexedGroup] { index.composers }
    var compilations: [PlayerIndexedGroup] { index.compilations }
    var genreSections: [LibraryIndexSection] { index.genreSections }
    var composerSections: [LibraryIndexSection] { index.composerSections }
    var compilationSections: [LibraryIndexSection] { index.compilationSections }

    /// Waiting for the very first data (cache read or first build).
    var isWaitingForFirstData: Bool { !hasPublished }

    /// Fast local search over the index (title, artist, album). Under 100 ms per
    /// keystroke for 50,000 songs (Core test). Empty before the first publish.
    func search(_ term: String, limit: Int = 50) -> [MusicEntry] {
        index.search(term, limit: limit)
    }

    // MARK: Activation and refresh

    /// Starts the background pipeline the first time Music opens (or a feature
    /// needs the library). Calling again does nothing.
    func activate() {
        guard !activated else { return }
        activated = true
        startPipeline()
    }

    /// Re-runs the pipeline now (library edits, imported files, Music opened
    /// again). Queues one rerun when one is already in flight.
    func refresh() {
        guard activated else { activate(); return }
        if pipelineRunning {
            refreshQueued = true
            return
        }
        startPipeline()
    }

    /// The account selection changed: show the new backend's cache or build.
    func backendDidChange() {
        guard activated else { return }
        if pipelineRunning {
            refreshQueued = true
            return
        }
        startPipeline()
    }

    /// Awaits the first published index (cache or build) and returns it.
    func readyIndex() async -> PlayerLibraryIndex {
        if hasPublished { return index }
        activate()
        if hasPublished { return index }
        return await withCheckedContinuation { (cont: CheckedContinuation<PlayerLibraryIndex, Never>) in
            readyWaiters.append(cont)
            if !pipelineRunning { startPipeline() }
        }
    }

    /// Every song the Music app lists (account + imported), in the nano order.
    func songs() async -> [MusicEntry] {
        await readyIndex().songs
    }

    private func resumeWaiters() {
        guard !readyWaiters.isEmpty else { return }
        let waiters = readyWaiters
        readyWaiters.removeAll()
        for w in waiters { w.resume(returning: index) }
    }

    private func startPipeline() {
        pipelineRunning = true
        isRefreshing = true
        Task { [weak self] in await self?.runPipeline() }
    }

    private func runPipeline() async {
        defer {
            pipelineRunning = false
            if refreshQueued && activated {
                refreshQueued = false
                startPipeline()
            } else {
                isRefreshing = false
            }
        }
        guard let owner else { return }
        let backend = owner.current
        let backendObject = backend as AnyObject
        let backendID = ObjectIdentifier(backendObject)
        lastRefreshStart = Date()
        if loadedBackendID != backendID {
            loadedBackendID = backendID
            // Switching account source: drop the old lists and read this source's cache.
            index = .empty
            sideLists = MusicSideListsCache()
            hasPublished = false
            hasSideLists = false
            artists = [] ; artistSections = []
            albums = [] ; albumSections = []
            playlists = []
            cloudOnlyCount = 0
            loadedFromCache = false
            lastError = nil
            generation += 1
            phase = .loading
            await loadCaches(for: backend)
        }
        phase = hasPublished ? .ready : .loading

        let ready = backend.access == .ready
        let revision = backend.revision
        var fetchedSongs: [MusicEntry]?
        if ready {
            do {
                fetchedSongs = try await backend.library(.song)
            } catch {
                lastError = error.localizedDescription
                Self.log.error("library songs: \(error.localizedDescription, privacy: .public)")
            }
        } else {
            fetchedSongs = []
        }
        if Task.isCancelled { return }
        guard let accountSongs = fetchedSongs else {
            // Offline / failed: keep the cached index on screen; only stop the
            // loading state when there is nothing cached yet.
            if !hasPublished { publish(index: .empty) }
            return
        }

        // Combine with imported files off the main thread and patch or build.
        let importedLibrary = imported.library
        let importedEntries = importedLibrary.entries
        let unknownGenre = AppText.unknownGenre()
        let unknownComposer = AppText.unknownComposer()
        let variousArtists = AppText.variousArtists()
        let previous = index
        let previousPublished = hasPublished
        let computeStart = Date()
        let outcome: (index: PlayerLibraryIndex, cloudOnly: Int) = await Task.detached(priority: .userInitiated) {
            let input = accountSongs + importedEntries
            let built: PlayerLibraryIndex
            if previousPublished {
                built = PlayerLibraryIndex.incremental(from: previous, songs: input, unknownGenre: unknownGenre,
                                                      unknownComposer: unknownComposer, variousArtists: variousArtists)
            } else {
                built = PlayerLibraryIndex.build(songs: input, unknownGenre: unknownGenre,
                                                unknownComposer: unknownComposer, variousArtists: variousArtists)
            }
            let cloud = built.songs.reduce(0) { $0 + ($1.isDownloaded == false ? 1 : 0) }
            return (built, cloud)
        }.value
        if Task.isCancelled { return }
        let signatureSame = previousPublished && outcome.index.signature == previous.signature
        let indexChanged = !previousPublished || !signatureSame
            || outcome.index.songs.count != previous.songs.count
        let computeMs = Date().timeIntervalSince(computeStart) * 1000
        Self.log.info("index \(previousPublished ? "incremental" : "build", privacy: .public) signatureSame=\(signatureSame, privacy: .public) changed=\(indexChanged, privacy: .public) songs=\(outcome.index.songs.count, privacy: .public) computeMs=\(computeMs, format: .fixed(precision: 1))")
        if indexChanged || !hasPublished {
            publish(index: outcome.index, cloudOnly: outcome.cloudOnly)
            if indexChanged {
                // Persist off the main thread; the next launch reads this file.
                let store = Self.indexStore(name: backend.libraryCacheName)
                let snapshot = outcome.index
                await Task.detached(priority: .utility) { try? store.save(snapshot) }.value
            }
        } else if cloudOnlyCount != outcome.cloudOnly {
            cloudOnlyCount = outcome.cloudOnly
        }

        // Artists / Albums / Playlists (lists of entries, not part of the song index).
        if ready {
            do {
                let rawArtists = try await backend.library(.artist)
                let rawAlbums = try await backend.library(.album)
                let rawPlaylists = try await backend.library(.playlist)
                if Task.isCancelled { return }
                let nextSide = await Task.detached(priority: .userInitiated) { () -> MusicSideListsCache in
                    let extraArtists = PlayerLibraryMerge.importedArtists(importedLibrary, excluding: Set(rawArtists.map(\.title)))
                    let extraPlaylists = importedLibrary.playlistEntries
                    return MusicSideListsCache.make(artists: rawArtists + extraArtists, albums: rawAlbums,
                                                    playlists: rawPlaylists + extraPlaylists)
                }.value
                if nextSide != sideLists || !hasSideLists {
                    let persist = nextSide != sideLists || !loadedFromCache
                    publishSideLists(nextSide, persist: persist, cacheName: backend.libraryCacheName)
                }
            } catch {
                lastError = error.localizedDescription
                Self.log.error("library lists: \(error.localizedDescription, privacy: .public)")
            }
        }
        lastFetchedRevision = revision
        lastRefreshAt = Date()
        if hasPublished { phase = .ready }
    }

    // MARK: Cache load / publish

    private static func cacheDirectory() -> URL {
        let base = (try? FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: true)) ?? URL.cachesDirectory
        #if !SELF_EDITION
        return base.appending(path: "ClioLibraryCache", directoryHint: .isDirectory)
        #else
        return base.appending(path: "Nano7LibraryCache", directoryHint: .isDirectory)
        #endif
    }

    private static func indexStore(name: String) -> PlayerLibraryIndexFileStore {
        PlayerLibraryIndexFileStore(directory: cacheDirectory(), name: name + ".plist")
    }

    private static func sideListsURL(name: String) -> URL {
        cacheDirectory().appending(path: name + "-lists.plist")
    }

    private func loadCaches(for backend: any MusicAccountBackend) async {
        let cacheStart = Date()
        let store = Self.indexStore(name: backend.libraryCacheName)
        let sideURL = Self.sideListsURL(name: backend.libraryCacheName)
        let loaded: (PlayerLibraryIndex?, MusicSideListsCache?, Int) = await Task.detached(priority: .userInitiated) {
            let idx = store.load()
            let side: MusicSideListsCache? = (try? Data(contentsOf: sideURL))
                .flatMap { try? PropertyListDecoder().decode(MusicSideListsCache.self, from: $0) }
            let cloud = idx?.songs.reduce(0) { $0 + ($1.isDownloaded == false ? 1 : 0) } ?? 0
            return (idx, side, cloud)
        }.value
        if Task.isCancelled { return }
        let cacheMs = Date().timeIntervalSince(cacheStart) * 1000
        Self.log.info("cache \(backend.libraryCacheName, privacy: .public) hit=\(loaded.0 != nil, privacy: .public) songs=\(loaded.0?.songs.count ?? 0, privacy: .public) lists=\(loaded.1 != nil, privacy: .public) readMs=\(cacheMs, format: .fixed(precision: 1))")
        if let idx = loaded.0 {
            loadedFromCache = true
            publish(index: idx, cloudOnly: loaded.2)
        }
        if let side = loaded.1, side != sideLists || !hasSideLists {
            sideLists = side
            publishSideLists(side, persist: false, cacheName: backend.libraryCacheName, cached: true)
        }
    }

    private func publish(index newIndex: PlayerLibraryIndex, cloudOnly: Int? = nil) {
        index = newIndex
        if let cloudOnly {
            cloudOnlyCount = cloudOnly
        } else {
            cloudOnlyCount = newIndex.songs.reduce(0) { $0 + ($1.isDownloaded == false ? 1 : 0) }
        }
        hasPublished = true
        phase = .ready
        generation += 1
        resumeWaiters()
    }

    private func publishSideLists(_ side: MusicSideListsCache, persist: Bool, cacheName: String, cached: Bool = false) {
        sideLists = side
        artists = side.artists
        artistSections = side.artistSections
        albums = side.albums
        albumSections = side.albumSections
        playlists = side.playlists
        hasSideLists = true
        generation += 1
        if cached { loadedFromCache = true }
        guard persist else { return }
        let url = Self.sideListsURL(name: cacheName)
        let snapshot = side
        Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data = try? PropertyListEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    // MARK: Genius and Genius Mixes (background + cache)

    /// Cached Genius playlist: returns the stored outcome when the seed, the
    /// Refresh variation, catalog availability and the library signature all
    /// match; otherwise computes it off the main thread and stores it.
    func cachedGenius(seed: MusicEntry, variation: UInt64, index: PlayerLibraryIndex,
                      catalog: [MusicEntry], catalogAvailable: Bool) async -> PlayerGenius.Outcome {
        let signature = index.signature
        let cacheVariation = variation | (catalogAvailable ? (UInt64(1) << 63) : 0)
        if let hit = await compute.cachedGenius(seed: seed, variation: cacheVariation, signature: signature) {
            return hit
        }
        let songs = index.songs
        let cache = compute
        return await Task.detached(priority: .userInitiated) { () -> PlayerGenius.Outcome in
            let context = await cache.geniusContext(signature: signature) { PlayerGeniusContext(library: songs) }
            let result = await cache.geniusOutcome(seed: seed, variation: cacheVariation, signature: signature) {
                PlayerGenius.playlist(seed: seed, context: context, catalog: catalog,
                                     catalogAvailable: catalogAvailable, variation: variation)
            }
            return result.outcome
        }.value
    }

    /// Genius Mixes for the current index, computed in the background once per
    /// library signature.
    func mixes() async -> [PlayerGeniusMix] {
        let idx = await readyIndex()
        let signature = idx.signature
        let cache = compute
        return await Task.detached(priority: .userInitiated) { () -> [PlayerGeniusMix] in
            if let hit = await cache.cachedMixes(signature: signature) { return hit }
            return await cache.mixes(signature: signature) { PlayerGeniusMix.mixes(index: idx) }.mixes
        }.value
    }
}
