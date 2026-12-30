import Foundation
@preconcurrency import MusicKit
import NanoOnWatchCore
import Network
import Observation
import os
import Combine
import MediaPlayer

/// MusicKit objects kept behind a lock so background fetches can fill them
/// without touching the main thread. Screens only see MusicEntry.
final class DeviceLibraryStore: @unchecked Sendable {
    private let lock = NSLock()
    private var songs: [String: Song] = [:]
    /// Songs from the catalog or a list opened since: a library fetch that ends
    /// later replaces `songs`, and must not take these away.
    private var otherSongs: [String: Song] = [:]
    private var albums: [String: Album] = [:]
    private var artists: [String: Artist] = [:]
    private var playlists: [String: Playlist] = [:]

    func song(_ id: String) -> Song? {
        lock.lock(); defer { lock.unlock() }
        return songs[id] ?? otherSongs[id]
    }
    func album(_ id: String) -> Album? {
        lock.lock(); defer { lock.unlock() }
        return albums[id]
    }
    func artist(_ id: String) -> Artist? {
        lock.lock(); defer { lock.unlock() }
        return artists[id]
    }
    func playlist(_ id: String) -> Playlist? {
        lock.lock(); defer { lock.unlock() }
        return playlists[id]
    }
    func replace(songs newSongs: [String: Song], albums newAlbums: [String: Album],
                 artists newArtists: [String: Artist], playlists newPlaylists: [String: Playlist]) {
        lock.lock()
        songs = newSongs
        albums = newAlbums
        artists = newArtists
        playlists = newPlaylists
        lock.unlock()
    }
    func merge(songs newSongs: [String: Song]) {
        lock.lock(); otherSongs.merge(newSongs) { _, new in new }; lock.unlock()
    }
    func merge(albums newAlbums: [String: Album]) {
        lock.lock(); albums.merge(newAlbums) { _, new in new }; lock.unlock()
    }
    func merge(artists newArtists: [String: Artist]) {
        lock.lock(); artists.merge(newArtists) { _, new in new }; lock.unlock()
    }
    func merge(playlists newPlaylists: [String: Playlist]) {
        lock.lock(); playlists.merge(newPlaylists) { _, new in new }; lock.unlock()
    }
    func remember(_ song: Song) { merge(songs: [song.id.rawValue: song]) }
    func remember(_ album: Album) { merge(albums: [album.id.rawValue: album]) }
    func remember(_ artist: Artist) { merge(artists: [artist.id.rawValue: artist]) }
    func remember(_ playlist: Playlist) { merge(playlists: [playlist.id.rawValue: playlist]) }
}

/// The queue ClioPod gave the system player, kept so that closing ClioPod loses
/// neither up next nor the songs not handed over yet.
nonisolated struct ClioSavedQueue: Codable, Sendable {
    var savedAt: Date
    var songs: [Song]
    var rest: [MusicEntry]
    /// The list in its own order, and whether it plays shuffled. Nil in queues
    /// saved before 2026-12-24.
    var base: [MusicEntry]?
    var shuffled: Bool?

    private static let file = URL.applicationSupportDirectory.appending(path: "queue.json")
    /// One at a time, in order: an older queue never lands on a newer one.
    private static let writer = DispatchQueue(label: "me.aaronlau.ClioPod.queue", qos: .utility)

    static func load() -> ClioSavedQueue? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(ClioSavedQueue.self, from: data)
    }

    func save() {
        Self.writer.async {
            try? FileManager.default.createDirectory(at: .applicationSupportDirectory, withIntermediateDirectories: true)
            try? JSONEncoder().encode(self).write(to: Self.file, options: .atomic)
        }
    }

    static func clear() {
        writer.async { try? FileManager.default.removeItem(at: file) }
    }
}

/// Everything a library fetch produced, ready to publish and store.
nonisolated struct DeviceMappedLibrary: Sendable {
    var entries: [MusicEntryKind: [MusicEntry]]
    var songs: [String: Song]
    var albums: [String: Album]
    var artists: [String: Artist]
    var playlists: [String: Playlist]
    var compilationKeys: Set<String>
    var downloadedIDs: Set<String>?
    var cloudOnlyCount: Int
}

/// The device account: native MusicKit with the Apple Account in Settings ›
/// Media & Purchases. Plays with `ApplicationMusicPlayer` (which publishes Now
/// Playing and remote commands itself) and edits with `MusicLibrary.shared`:
/// add to the library, create a playlist, add songs to a playlist. Renaming and
/// removing are not offered (`MusicCapabilities.device`).
///
/// Ticket H: the whole library is fetched page by page (no 3000 / 1000 cap) and
/// converted off the main thread; songs are marked downloaded or cloud-only via
/// a downloaded-only library request; the queue starts with a small window and
/// appends more lazily (a lazy random order for Shuffle All / shake), skipping
/// cloud-only songs offline instead of stalling.
@MainActor
@Observable
final class DeviceMusicBackend: MusicAccountBackend {
    static let log = Logger(subsystem: AppIdentity.logSubsystem, category: "music-device")
    /// Songs put in the player queue at a time; more are appended as the queue plays.
    static let queueWindow = 32
    /// How close to the end of the queued window triggers the next append.
    /// The system player goes on by itself while ClioPod is suspended or closed,
    /// and only ClioPod can add songs, so hours of music are handed over early.
    static let refillThreshold = 64

    let kind = MusicAccountKind.device
    let capabilities = MusicCapabilities.device
    var tracksSystemQueue: Bool { true }
    private(set) var access: MusicBackendAccess
    private(set) var nowPlaying: NowPlayingInfo?
    private(set) var revision = 0
    private(set) var accountState: MusicAccountState = .normal
    private(set) var isOffline = false
    private(set) var hasCloudLibrary = false
    private(set) var cloudOnlySongCount = 0
    private(set) var subscriptionExpired = false

    @ObservationIgnored private let store = DeviceLibraryStore()
    @ObservationIgnored private var subscriptionTask: Task<Void, Never>?
    @ObservationIgnored private var networkMonitor: NWPathMonitor?
    @ObservationIgnored private var noticeHandler: ((MusicNotice) -> Void)?

    @ObservationIgnored private var subscriptionCanPlay = true
    @ObservationIgnored private var librarySnapshot: [MusicEntryKind: [MusicEntry]] = [:]
    @ObservationIgnored private var librarySnapshotAt = Date.distantPast
    @ObservationIgnored private var librarySnapshotTask: Task<[MusicEntryKind: [MusicEntry]], Error>?
    @ObservationIgnored private var compilationKeys: Set<String> = []
    @ObservationIgnored private var downloadedIDs: Set<String>?

    // Windowed play queue (lazy random order for shuffle).
    private enum QueuePlan {
        case linear(entries: [MusicEntry], next: Int)
        case shuffled(candidates: [MusicEntry], cursor: PlayerShuffleCursor)
    }
    @ObservationIgnored private var plan: QueuePlan?
    @ObservationIgnored private var repeatMode: PlayerRepeatMode = .off
    @ObservationIgnored private var refilling = false
    // 使用者要求的擴充（非韌體）：MusicKit `Song.audioVariants` of the playing song,
    // loaded once per song id with the extended attribute. Empty = looked up, none.
    @ObservationIgnored private var audioVariantsBySong: [String: [PlayerAudioVariant]] = [:]
    @ObservationIgnored private var pendingVariantSongID: String?
    /// ClioPod iPhone follows the system Music player instead of owning playback.
    @ObservationIgnored private var nowPlayingObserver: ((NowPlayingInfo?) -> Void)?
    @ObservationIgnored private var systemObservationStarted = false
    @ObservationIgnored private var stateCancellable: AnyCancellable?
    @ObservationIgnored private var queueCancellable: AnyCancellable?
    @ObservationIgnored private var systemObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var ownedQueueOrder: [String] = []
    /// The order the system has. It differs from `ownedQueueOrder` while an edit
    /// is on its way (`upNextCommit`).
    @ObservationIgnored private var handedOrder: [String] = []
    /// Counts the queues given to the system: work begun for an older one stops.
    @ObservationIgnored private var queueGeneration = 0
    /// Counts the plans: songs fetched for an older one are not taken from this one.
    @ObservationIgnored private var planGeneration = 0
    /// A song put aside while the system gets a new queue: where it goes on.
    @ObservationIgnored private var interrupted: (id: String, time: TimeInterval, playing: Bool)?
    /// What up next was last drawn for.
    @ObservationIgnored private var shownState = ""
    /// What each queued song is recognised by: the system may report it under
    /// another ID than the one it was queued with (`QueueLocator`).
    @ObservationIgnored private var ownedKeys: [String: QueueSongKey] = [:]
    /// Where the player last was in `ownedQueueOrder`.
    @ObservationIgnored private var ownedPlace: Int?
    /// The list as the person chose it: turning shuffle on or off orders this.
    @ObservationIgnored private var baseList: [MusicEntry] = []
    /// Shuffle is ClioPod's own order, handed over ready shuffled. The system's
    /// shuffle hides its order from apps, so it stays off for ClioPod's queues.
    @ObservationIgnored private var ownShuffle = false
    /// Titles of the songs ClioPod queued, by ID: the system player shows only
    /// its current entry, so Now Playing's up-next lines come from here.
    @ObservationIgnored private var ownedQueueTitles: [String: MusicEntry] = [:]
    /// Their covers, for Now Playing's up next rows (F9a, 2026-12-21).
    @ObservationIgnored private var ownedQueueArtwork: [String: Artwork] = [:]
    /// The songs themselves, to rebuild the system queue after an edit (F9b).
    @ObservationIgnored private var ownedQueueSongs: [String: Song] = [:]
    /// Bumped when up next is edited by hand, so Now Playing redraws it.
    private(set) var upNextRevision = 0
    @ObservationIgnored private var upNextCommit: Task<Void, Never>?
    @ObservationIgnored private var placeCheck: Task<Void, Never>?
    /// ClioPod has just handed over a queue. Until its first song shows up, the
    /// system player still reports the song before it.
    @ObservationIgnored private var queueStarting: Task<Void, Never>?
    /// The queue as it was when ClioPod last closed, until the system player
    /// says whether it is still the one playing.
    @ObservationIgnored private var savedQueue: ClioSavedQueue? = ClioSavedQueue.load()
    @ObservationIgnored private var pendingDetailsID: String?
    @ObservationIgnored private var detailsBySong: [String: ClioSystemTrackDetails] = [:]
    /// Library artwork URLs use the musicKit:// scheme, which URLSession cannot
    /// load: covers are drawn from these MusicKit values instead. Bumped when
    /// the objects behind the lists are replaced, so covers redraw.
    private(set) var artworkRevision = 0
    /// The system player's current cover as an image (MediaPlayer hands it out
    /// for library tracks) and as MusicKit artwork (for catalog tracks).
    private(set) var systemArtworkImage: ClioImage?
    private(set) var systemArtwork: Artwork?
    @ObservationIgnored private var systemArtworkTrackID: String?

#if os(macOS)
    /// macOS has no system Music player to drive: play in the app instead.
    private var player: ApplicationMusicPlayer { .shared }
    private func makeQueue(_ songs: [Song], startingAt start: Song?) -> ApplicationMusicPlayer.Queue {
        ApplicationMusicPlayer.Queue(for: songs, startingAt: start)
    }
#else
    private var player: SystemMusicPlayer { .shared }
    private func makeQueue(_ songs: [Song], startingAt start: Song?) -> MusicKit.MusicPlayer.Queue {
        MusicKit.MusicPlayer.Queue(for: songs, startingAt: start)
    }
#endif

    init() {
        access = Self.access(for: MusicAuthorization.currentStatus)
        if access == .ready {
            startSystemObservation()
            refreshNowPlaying()
            startSubscriptionTracking()
        }
        startNetworkMonitor()
    }

    static func access(for status: MusicAuthorization.Status) -> MusicBackendAccess {
        switch status {
        case .authorized: .ready
        case .notDetermined: .needsAuthorization
        case .denied: .denied
        // Screen Time or a profile holds it back: the pages say access is off.
        case .restricted: .denied
        @unknown default: .denied
        }
    }

    func setNoticeHandler(_ handler: ((MusicNotice) -> Void)?) { noticeHandler = handler }

    // MARK: Following the system Music player (ClioPod iPhone)

    func setNowPlayingObserver(_ handler: ((NowPlayingInfo?) -> Void)?) {
        nowPlayingObserver = handler
        handler?(nowPlaying)
    }

    func refreshSystemState() {
        guard access == .ready else { return }
        startSystemObservation()
        refreshNowPlaying()
    }

    func systemTrackEntry() -> MusicEntry? {
        guard access == .ready else { return nil }
        guard let entry = player.queue.currentEntry else { return nil }
        var id = entry.id
        var title = entry.title
        var artist = entry.subtitle ?? ""
        var album = ""
        var durationMs: Int?
        var song: Song?
        if let item = entry.item {
            id = item.id.rawValue
            switch item {
            case let .song(s):
                song = s
                title = s.title
                artist = s.artistName
                album = s.albumTitle ?? ""
                durationMs = s.duration.map { Int($0 * 1000) }
            case let .musicVideo(v):
                title = v.title
                artist = v.artistName
                durationMs = v.duration.map { Int($0 * 1000) }
            @unknown default:
                break
            }
        }
        return MusicEntry(id: id, kind: .song, title: title, artist: artist, album: album,
                          durationMs: durationMs, isLibrary: false, composer: song?.composerName,
                          workName: song?.workName, movementName: song?.movementName,
                          movementNumber: song?.movementNumber, movementCount: song?.movementCount)
    }

    /// Only for a queue ClioPod set itself, in its own order: MusicKit does not
    /// show the system player's queue beyond the current entry, and with the
    /// system's shuffle on it plays in an order ClioPod cannot see.
    func systemUpNext(limit: Int) -> [MusicEntry] {
        _ = upNextRevision
        guard access == .ready, player.state.shuffleMode != .songs, let i = ownPlace() else { return [] }
        return ownedQueueOrder.dropFirst(i + 1).prefix(limit).compactMap { ownedQueueTitles[$0] }
    }

    /// Where the system player is in ClioPod's queue; nil when it plays another.
    private func ownPlace() -> Int? {
        guard !ownedQueueOrder.isEmpty, let entry = player.queue.currentEntry else { return nil }
        let current = Self.key(entry)
        if queueStarting != nil || upNextCommit != nil, let place = ownedPlace, ownedQueueOrder.indices.contains(place) {
            if ownedKeys[ownedQueueOrder[place]]?.matches(current) == true { return place }
            // A queue that is starting: this is still the song before it.
            guard queueStarting == nil else { return nil }
            // An edit is on its way, and the system went on in the order it has.
            guard let id = handedOrder.first(where: { ownedKeys[$0]?.matches(current) == true }) else { return nil }
            if !ownedQueueOrder.contains(id) { dropFromPlan(id) }
            let now = UpNextEdit.follow(ownedQueueOrder, at: place, reached: id)
            ownedQueueOrder = now.order
            ownedPlace = now.place
            return now.place
        }
        let keys = ownedQueueOrder.map { ownedKeys[$0] ?? QueueSongKey(ids: [$0], title: "", artist: "") }
        // With the system's shuffle on, its places say nothing.
        #if os(iOS)
        let place = player.state.shuffleMode == .songs ? NSNotFound : MPMusicPlayerController.systemMusicPlayer.indexOfNowPlayingItem
        #else
        let place = NSNotFound
        #endif
        let found = QueueLocator.index(of: current, in: keys, systemIndex: place == NSNotFound ? nil : place, last: ownedPlace)
        if let found { ownedPlace = found }
        return found
    }

    /// Where an edit starts from: a queue that is starting counts as playing its first song.
    private func editPlace() -> Int? { queueStarting == nil ? ownPlace() : ownedPlace }

    /// Takes a song out of the ones to come: it plays already.
    private func dropFromPlan(_ id: String) {
        guard case .linear(var entries, let next)? = plan, let key = ownedKeys[id],
              let i = entries.indices.dropFirst(next).first(where: { Self.key(entries[$0]).matches(key) }) else { return }
        entries.remove(at: i)
        plan = .linear(entries: entries, next: next)
    }

    private static func key(_ entry: MusicEntry) -> QueueSongKey {
        QueueSongKey(ids: [entry.id, entry.catalogID ?? ""], title: entry.title, artist: entry.artist,
                     duration: entry.durationMs.map { Double($0) / 1000 })
    }

    private static func key(_ entry: MusicKit.MusicPlayer.Queue.Entry) -> QueueSongKey {
        if case let .song(song)? = entry.item { return key(song) }
        return QueueSongKey(ids: [entry.item?.id.rawValue ?? entry.id], title: entry.title, artist: entry.subtitle ?? "")
    }

    /// The library ID and the catalog ID are both in a song's play parameters.
    private static func key(_ song: Song) -> QueueSongKey {
        var ids: Set<String> = [song.id.rawValue]
        if let parameters = song.playParameters, let data = try? JSONEncoder().encode(parameters),
           let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for name in ["id", "catalogId", "globalId", "purchasedId"] {
                if let id = fields[name] as? String { ids.insert(id) }
            }
        }
        return QueueSongKey(ids: ids, title: song.title, artist: song.artistName, duration: song.duration)
    }

    // MARK: Editing up next (F9b, 2026-12-21)
    //
    // SystemMusicPlayer's queue can only be added to: MusicKit offers no way to
    // take an entry out or move one (only ApplicationMusicPlayer's queue is
    // mutable). So ClioPod edits its own order first, and once the hand has been
    // still for 0.8 s it gives the system a new queue in that order, starting at
    // the song playing, then puts the song back where it was and keeps it
    // playing or paused. Several quick edits make one rebuild, and none happens
    // in a song's last 4 seconds, where it could race the move to the next song.

    var upNextEditing: UpNextEditing {
        _ = upNextRevision
        guard access == .ready, player.queue.currentEntry != nil else { return .hidden }
        // A queue just handed over: the player still names the song before it.
        guard queueStarting == nil else { return .hidden }
        guard ownPlace() != nil else { return .foreignQueue }
        return player.state.shuffleMode == .songs ? .systemShuffle : .available
    }

    func moveUpNext(from: IndexSet, to: Int) {
        editUpNext { UpNextEdit.move($0, at: $1, from: from, to: to) }
    }

    func removeUpNext(at offsets: IndexSet) {
        editUpNext { UpNextEdit.remove($0, at: $1, offsets: offsets) }
    }

    private func editUpNext(_ change: ([String], Int) -> [String]?) {
        guard upNextEditing == .available, let i = ownPlace(), let new = change(ownedQueueOrder, i) else { return }
        // Until the system has the new order it may still reach a song taken
        // out of it: `handedOrder` knows that one (see `ownPlace`).
        ownedQueueOrder = new
        upNextRevision += 1
        saveQueue()
        commitUpNext()
    }

    /// Gives the system the new order once the hand has been still for a moment.
    private func commitUpNext() {
        upNextCommit?.cancel()
        upNextCommit = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            await self?.rebuildSystemQueue()
            self?.commitDone()
        }
    }

    /// At the end of a commit task. Songs that came in while the system took the
    /// queue are handed over in another round.
    private func commitDone() {
        guard !Task.isCancelled else { return }
        upNextCommit = nil
        if handedOrder != ownedQueueOrder, ownPlace() != nil { commitUpNext() }
        maybeRefillQueue()
    }

    /// Notes that the system gets this order now; returns the queue's number.
    private func handOver(_ order: [String]) -> Int {
        handedOrder = order
        queueGeneration += 1
        return queueGeneration
    }

    /// Plays a song from up next now. The ones passed over go behind it, as in
    /// the Music app.
    func playUpNext(at offset: Int) {
        guard upNextEditing == .available, offset >= 0, let i = ownPlace(),
              ownedQueueOrder.indices.contains(i + 1 + offset) else { return }
        upNextCommit?.cancel()
        upNextCommit = nil
        let songs = songsToHandOver(from: i + 1 + offset)
        guard let target = ownedPlace.flatMap({ ownedQueueSongs[ownedQueueOrder[$0]] }) else { return }
        interrupted = nil
        let number = handOver(ownedQueueOrder)
        expectQueueToStart()
        player.queue = makeQueue(songs, startingAt: target)
        observeCurrentQueue()
        saveQueue()
        Task { [weak self] in
            do { try await self?.player.play() } catch {
                Self.log.error("up next jump: \(error.localizedDescription, privacy: .public)")
            }
            if self?.queueGeneration == number { self?.refreshNowPlaying() }
        }
    }

    /// The order with `index` as its current song. A queue can only be told to
    /// start at a song, not at a place: earlier copies of that song would be
    /// taken for it, so they are left out.
    private func songsToHandOver(from index: Int) -> [Song] {
        let id = ownedQueueOrder[index]
        let before = ownedQueueOrder[..<index].filter { $0 != id }
        ownedQueueOrder = before + ownedQueueOrder[index...]
        ownedPlace = before.count
        upNextRevision += 1
        return ownedQueueOrder.compactMap { ownedQueueSongs[$0] }
    }

    /// Play Next and Play Last. Music that plays goes on without a break.
    func enqueue(_ list: [MusicEntry], next: Bool) async throws {
        guard access == .ready else { throw MusicBackendError(message: PlayerAccountStrings.noAccess) }
        guard player.queue.currentEntry != nil else { return try await play(list, startAt: 0) }
        var songs: [Song] = []
        for e in list {
            if let song = store.song(e.id) ?? e.catalogID.flatMap({ store.song($0) }) {
                songs.append(song)
            } else if let id = e.catalogID ?? (e.isLibrary ? nil : e.id), let song = try? await catalogSong(id) {
                store.remember(song)
                songs.append(song)
            }
        }
        guard !songs.isEmpty else { throw MusicBackendError(message: PlayerAccountStrings.songsMissing) }
        await untilQueueStarted()
        if let i = ownPlace() {
            let rest = songsToCome()
            // Songs not handed over yet come before one asked for last.
            if !next, !rest.isEmpty {
                plan = .linear(entries: rest + list, next: 0)
                baseList += list
                saveQueue()
                return
            }
            register(songs)
            ownedQueueOrder.insert(contentsOf: songs.map(\.id.rawValue), at: next ? i + 1 : ownedQueueOrder.count)
            let at = baseIndex(of: ownedQueueOrder[i]).map { $0 + 1 } ?? baseList.count
            baseList.insert(contentsOf: list, at: next ? at : baseList.count)
            upNextRevision += 1
            saveQueue()
            // An edit on its way takes these along, or `commitDone` sees them.
            if upNextCommit != nil { return }
            handedOrder = ownedQueueOrder
            do {
                try await player.queue.insert(songs, position: next ? .afterCurrentEntry : .tail)
            } catch {
                Self.log.error("enqueue: \(error.localizedDescription, privacy: .public)")
                if upNextCommit == nil { commitUpNext() }
            }
            return
        }
        try await player.queue.insert(songs, position: next ? .afterCurrentEntry : .tail)
    }

    private func register(_ songs: [Song]) {
        for song in songs {
            let id = song.id.rawValue
            ownedQueueTitles[id] = Self.upNextEntry(song)
            if let artwork = song.artwork { ownedQueueArtwork[id] = artwork }
            ownedQueueSongs[id] = song
            ownedKeys[id] = Self.key(song)
        }
    }

    private func baseIndex(of id: String) -> Int? {
        if let i = baseList.firstIndex(where: { $0.id == id || $0.catalogID == id }) { return i }
        guard let key = ownedKeys[id] else { return nil }
        return baseList.firstIndex { key.matches(Self.key($0)) }
    }

    // MARK: Shuffle (2026-12-24)

    /// Puts the songs after the current one in a random order of ClioPod's own,
    /// or back in the order of the list. The song playing goes on.
    private func orderUpNext(shuffled: Bool) {
        guard let i = editPlace(), ownedQueueOrder.indices.contains(i), !baseList.isEmpty else { return }
        let id = ownedQueueOrder[i]
        let at = baseIndex(of: id)
        var rest: [MusicEntry]
        var before: [String] = []
        if shuffled {
            rest = baseList
            if let at { rest.remove(at: at) }
            rest.shuffle()
        } else {
            // A song put in by hand is not in the list: go on after the last one that is.
            let from = at ?? ownedQueueOrder[..<i].reversed().lazy.compactMap { self.baseIndex(of: $0) }.first
            rest = Array(baseList[((from ?? -1) + 1)...])
            // So that Previous still goes somewhere.
            before = baseList[..<(at ?? 0)].suffix(10).compactMap { store.song($0.id)?.id.rawValue }
                .filter { ownedQueueSongs[$0] != nil && $0 != id }
        }
        let old = (plan: plan, order: ownedQueueOrder)
        plan = .linear(entries: rest, next: 0)
        planGeneration += 1
        ownedQueueOrder = before + [id]
        ownedPlace = before.count
        upNextRevision += 1
        // The rebuild waits for this first window; later ones are appended.
        upNextCommit?.cancel()
        upNextCommit = Task { [weak self] in
            await self?.appendNextWindow(handOver: false)
            guard !Task.isCancelled, let self else { return }
            if self.ownedQueueOrder.last == id, !rest.isEmpty {
                // None of the songs could be fetched: the system plays on in the old order.
                self.plan = old.plan
                self.planGeneration += 1
                self.ownedQueueOrder = old.order
                self.ownedPlace = nil
                self.ownShuffle = !shuffled
                self.upNextRevision += 1
                self.saveQueue()
                self.upNextCommit = nil
                self.refreshNowPlaying()
                return
            }
            await self.rebuildSystemQueue()
            self.commitDone()
        }
    }

    /// Makes a queue ClioPod can show and edit out of one it cannot: the rest of
    /// the album for music started elsewhere, or its own shuffle in place of the
    /// system's. The song playing keeps its place.
    func takeOverQueue() async throws {
        guard let entry = player.queue.currentEntry else { return }
        if ownPlace() != nil {
            player.state.shuffleMode = .off
            ownShuffle = true
            orderUpNext(shuffled: true)
            return
        }
        guard case let .song(song)? = entry.item else { throw MusicBackendError(message: PlayerAccountStrings.songsMissing) }
        let key = Self.key(song)
        var songs = await Self.albumSongs(of: song)
        var at = songs.firstIndex { Self.key($0).matches(key) }
        if at == nil { songs = [song]; at = 0 }
        songs[at!] = song
        let list = songs.map { remember($0) }
        // Another song may have come up while the album was fetched.
        guard let now = player.queue.currentEntry, Self.key(now).matches(key) else { return }
        ownShuffle = false
        player.state.shuffleMode = .off
        try await startQueue(.linear(entries: list, next: at!), base: list,
                             resumeAt: player.playbackTime, playing: player.state.playbackStatus == .playing)
    }

    private static func albumSongs(of song: Song) async -> [Song] {
        guard let album = try? await song.with([.albums]).albums?.first,
              let tracks = try? await album.with([.tracks]).tracks else { return [] }
        return tracks.compactMap { if case let .song(s) = $0 { s } else { nil } }
    }

    private static let signposter = OSSignposter(subsystem: "me.aaronlau.ClioPod", category: "upnext")

    private func untilQueueStarted() async {
        while queueStarting != nil, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(100)) }
    }

    private func rebuildSystemQueue() async {
        await untilQueueStarted()
        if Task.isCancelled { return }
        for _ in 0..<20 {
            guard let entry = player.queue.currentEntry else { return }
            guard case let .song(song)? = entry.item, let duration = song.duration else { break }
            let remaining = duration - player.playbackTime
            if remaining > 4 { break }
            try? await Task.sleep(for: .seconds(max(1, remaining + 1.5)))
            if Task.isCancelled { return }
        }
        guard let i = ownPlace(), let current = ownedQueueSongs[ownedQueueOrder[i]] else { return }
        // The songs already played stay before it, so ⏮ still reaches them.
        let songs = songsToHandOver(from: i)
        // A second edit can come before the first queue has gone on: the player
        // then says "paused, 0:00", so what the first one saw counts.
        let id = ownedQueueOrder[ownedPlace ?? 0]
        if interrupted?.id != id {
            interrupted = (id, player.playbackTime, player.state.playbackStatus == .playing)
        }
        let number = handOver(ownedQueueOrder)
        let state = Self.signposter.beginInterval("Rebuild", "\(songs.count) songs")
        let start = ContinuousClock.now
        player.queue = makeQueue(songs, startingAt: current)
        // In a task of its own: a newer edit cancels this one, and the song must
        // not stay silent for that. A newer queue ends it (`queueGeneration`).
        await Task {
            do {
                try await player.prepareToPlay()
                guard number == queueGeneration, let back = interrupted else { return }
                player.playbackTime = back.time
                if back.playing { try await player.play() }
            } catch {
                Self.log.error("up next rebuild: \(error.localizedDescription, privacy: .public)")
            }
        }.value
        let elapsed = start.duration(to: .now).components
        let ms = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
        Self.signposter.endInterval("Rebuild", state)
        guard number == queueGeneration else { return }
        Self.log.notice("up next rebuilt: \(songs.count) songs, back in \(ms) ms")
        interrupted = nil
        saveQueue()
        observeCurrentQueue()
        refreshNowPlaying()
    }

    // MARK: Whose queue it is

    /// The system player is at the place where ClioPod put this song. The Music
    /// app can play the same song from a list of its own. With shuffle on, or
    /// an edit on its way to the system, the places say nothing.
    private func isAtOwnPlace() -> Bool {
        guard upNextCommit == nil, player.state.shuffleMode != .songs else { return true }
        #if os(iOS)
        let place = MPMusicPlayerController.systemMusicPlayer.indexOfNowPlayingItem
        #else
        let place = NSNotFound
        #endif
        return place == NSNotFound || ownPlace() == place
    }

    /// MusicKit and MediaPlayer report a new song a moment apart, so a place
    /// that does not fit is looked at again before the queue is given up.
    private func confirmOwnPlace() {
        guard placeCheck == nil else { return }
        placeCheck = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self else { return }
            self.placeCheck = nil
            guard self.queueStarting == nil, self.ownPlace() != nil else { return }
            if self.isAtOwnPlace() { self.maybeRefillQueue() } else { self.disownQueue() }
        }
    }

    private func disownQueue() {
        ClioSavedQueue.clear()
        plan = nil
        planGeneration += 1
        queueGeneration += 1
        interrupted = nil
        handedOrder.removeAll()
        ownedQueueOrder.removeAll()
        ownedKeys.removeAll()
        ownedPlace = nil
        baseList.removeAll()
        ownShuffle = false
        ownedQueueTitles.removeAll()
        ownedQueueArtwork.removeAll()
        ownedQueueSongs.removeAll()
        upNextCommit?.cancel()
        upNextCommit = nil
        refilling = false
        upNextRevision += 1
    }

    // MARK: The queue across launches (2026-12-22)

    /// The songs of the plan the system does not have yet.
    private func songsToCome() -> [MusicEntry] {
        switch plan {
        case let .linear(entries, next): Array(entries.dropFirst(next))
        case .shuffled(let candidates, var cursor):
            Array(sequence(state: ()) { _ in cursor.nextIndex() }).compactMap {
                candidates.indices.contains($0) ? candidates[$0] : nil
            }
        case nil: []
        }
    }

    private func saveQueue() {
        ClioSavedQueue(savedAt: .now, songs: ownedQueueOrder.compactMap { ownedQueueSongs[$0] }, rest: songsToCome(),
                       base: baseList, shuffled: ownShuffle).save()
    }

    /// Takes the saved queue back when its song is still the one loaded, at the
    /// same place. Anything else means the Music app has moved on.
    private func restoreQueue(current: QueueSongKey) {
        guard let saved = savedQueue else { return }
        savedQueue = nil
        let order = saved.songs.map(\.id.rawValue)
        let keys = saved.songs.map(Self.key)
        #if os(iOS)
        let place = MPMusicPlayerController.systemMusicPlayer.indexOfNowPlayingItem
        #else
        let place = NSNotFound
        #endif
        let found = keys.contains { $0.matches(current) }
        Self.log.notice("saved queue: \(order.count) songs, \(saved.rest.count) to come, current among them \(found), system says \(place)")
        guard ownedQueueOrder.isEmpty, found, player.state.shuffleMode == .songs || place == NSNotFound
                || (keys.indices.contains(place) && keys[place].matches(current)) else {
            ClioSavedQueue.clear()
            return
        }
        ownedQueueOrder = order
        handedOrder = order
        for song in saved.songs { store.remember(song) }
        register(saved.songs)
        ownedPlace = keys.indices.contains(place) ? place : nil
        ownShuffle = saved.shuffled ?? false
        baseList = saved.base ?? saved.songs.map(Self.upNextEntry) + saved.rest
        plan = .linear(entries: saved.rest, next: 0)
        planGeneration += 1
        upNextRevision += 1
    }

    /// After a launch the songs still to come are only names: gets the next ones
    /// from the library or the catalog. Returns how many of them can be queued
    /// (the ones after are still only names), or nil to try again later.
    private func fetchMissingSongs() async -> Int? {
        guard case let .linear(entries, next)? = plan else { return Self.queueWindow }
        let window = entries.dropFirst(next).prefix(Self.queueWindow)
        func isKnown(_ e: MusicEntry) -> Bool {
            store.song(e.id) != nil || e.catalogID.flatMap { store.song($0) } != nil
        }
        let missing = window.filter { !isKnown($0) }
        guard !missing.isEmpty else { return Self.queueWindow }
        do {
            var library = MusicLibraryRequest<Song>()
            library.filter(matching: \.id, memberOf: missing.map { MusicItemID($0.id) })
            var found = Array(try await library.response().items)
            let known = Set(found.map(\.id.rawValue))
            let rest = missing.filter { !known.contains($0.id) }.map { MusicItemID($0.catalogID ?? $0.id) }
            if !rest.isEmpty, !isOffline {
                found += try await MusicCatalogResourceRequest<Song>(matching: \.id, memberOf: rest).response().items
            }
            store.merge(songs: Dictionary(found.map { ($0.id.rawValue, $0) }, uniquingKeysWith: { a, _ in a }))
            let usable = window.filter { isKnown($0) && !(isOffline && $0.isDownloaded == false) }.count
            // Songs that are gone everywhere are passed over, not waited for.
            if usable == 0, !isOffline, case let .linear(now, at)? = plan, at == next {
                plan = .linear(entries: now, next: min(now.count, next + Self.queueWindow))
            }
            return usable > 0 ? usable : nil
        } catch {
            Self.log.error("songs to come: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

#if DEBUG && os(iOS)
    /// `-clioQueueProbe "words"`: queues up to 125 catalog songs without playing
    /// them. `-clioQueueProbe state`: only reports. Counts and places, no titles.
    @ObservationIgnored private var probing = false
    func queueProbe(_ words: String) async {
        func say(_ line: String) { FileHandle.standardError.write(Data(("CLIO-QUEUE " + line + "\n").utf8)) }
        func state(_ tag: String) {
            let id = currentSongID
            let system = MPMusicPlayerController.systemMusicPlayer
            say("\(tag) order=\(ownedQueueOrder.count) at=\(id.flatMap { ownedQueueOrder.firstIndex(of: $0) } ?? -1) system=\(system.indexOfNowPlayingItem) upNext=\(systemUpNext(limit: 500).count) playing=\(nowPlaying?.isPlaying == true) current=\(id != nil)")
        }
        try? await Task.sleep(for: .seconds(1))
        state("start")
        if words == "elsewhere" {
            // As another app would: the system player gets a queue ClioPod did not make.
            let system = MPMusicPlayerController.systemMusicPlayer
            let before = nowPlaying?.title
            let ids = ownedQueueOrder.suffix(1)
            guard let id = ids.first else { say("no queue"); return }
            var descriptorIDs = Array(ownedQueueOrder.prefix(1)); descriptorIDs = [id] + descriptorIDs
            let start = ContinuousClock.now
            system.setQueue(with: descriptorIDs)
            try? await system.prepareToPlay()
            for _ in 0..<100 where nowPlaying?.title == before { try? await Task.sleep(for: .milliseconds(50)) }
            say("followed=\(nowPlaying?.title != before) after \(start.duration(to: .now))")
        } else if words != "state", words != "next" {
            do {
                var entries: [MusicEntry] = []
                for page in 0..<5 {
                    var request = MusicCatalogSearchRequest(term: words, types: [Song.self])
                    request.limit = 25
                    request.offset = page * 25
                    entries += try await request.response().songs.map { remember($0, catalog: true) }
                }
                var seen = Set<String>()
                entries = entries.filter { seen.insert($0.id).inserted }
                say("found \(entries.count)")
                probing = true
                try await startQueue(.linear(entries: entries, next: 0), base: entries)
            } catch { say("error \(error)") }
        } else if words == "next" {
            for _ in 0..<36 { try? await player.skipToNextEntry() }
            player.pause()
        }
        for i in 1...4 {
            try? await Task.sleep(for: .seconds(3))
            refreshNowPlaying()
            state("t\(i * 3)")
        }
    }
#endif

    private static func upNextEntry(_ song: Song) -> MusicEntry {
        // Library covers have addresses only MusicKit can open.
        let cover = song.artwork?.url(width: 480, height: 480).flatMap { $0.scheme == "https" ? $0.absoluteString : nil }
        return MusicEntry(id: song.id.rawValue, kind: .song, title: song.title, artist: song.artistName,
                   album: song.albumTitle ?? "", durationMs: song.duration.map { Int($0 * 1000) },
                   artworkTemplate: cover, isLibrary: false, composer: song.composerName,
                   workName: song.workName, movementName: song.movementName,
                   movementNumber: song.movementNumber, movementCount: song.movementCount)
    }

    func systemTrackPosition() -> (index: Int, count: Int)? {
        guard access == .ready else { return nil }
        guard let index = ownPlace() else { return nil }
        return (index + 1, ownedQueueOrder.count)
    }

    func currentPlaybackModes() -> (repeat: PlayerRepeatMode, shuffle: Bool)? {
        guard access == .ready else { return nil }
        let repeatMode: PlayerRepeatMode = switch player.state.repeatMode {
        case .one?: .one
        case .all?: .all
        default: .off
        }
        return (repeatMode, (ownShuffle && !ownedQueueOrder.isEmpty) || player.state.shuffleMode == .songs)
    }

    func setOffline(_ offline: Bool) {
        guard isOffline != offline else { return }
        isOffline = offline
        recomputeState()
    }

    private func recomputeState() {
        let next: MusicAccountState
        if access == .denied {
            next = .noAccess
        } else if case .failed = access {
            next = .noAccess
        } else if subscriptionExpired {
            next = .subscriptionExpired
        } else if isOffline {
            next = .offline
        } else if hasCloudLibrary && cloudOnlySongCount > 0 {
            next = .cloudOnly
        } else {
            next = .normal
        }
        if accountState != next { accountState = next }
    }

    private func markSubscriptionExpired() {
        guard !subscriptionExpired else { return }
        subscriptionExpired = true
        recomputeState()
    }

    private func notifySkippedCloud() {
        // The nano skips unplayable songs silently; no notice (no firmware equivalent).
    }

    /// iOS shows its prompt (the iOS 27.2 Simulator did too), so there is no
    /// timeout here: the state stays "authorizing" until the user answers.
    func authorize() async {
        guard access != .authorizing else { return }
        access = .authorizing
        recomputeState()
        let status = await MusicAuthorization.request()
        Self.log.info("MusicKit authorization: \(String(describing: status), privacy: .public)")
        access = Self.access(for: status)
        recomputeState()
        if access == .ready {
            startSystemObservation()
            refreshNowPlaying()
            startSubscriptionTracking()
        }
    }

    /// The device account is the system's; there is nothing to sign out of here.
    func signOut() {}

    // MARK: Network and subscription state

    private func startNetworkMonitor() {
        guard networkMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let offline = path.status != .satisfied
            Task { @MainActor [weak self] in self?.setOffline(offline) }
        }
        monitor.start(queue: DispatchQueue(label: AppIdentity.logSubsystem + ".music-network"))
        networkMonitor = monitor
    }

    private func startSubscriptionTracking() {
        guard subscriptionTask == nil else { return }
        subscriptionTask = Task { [weak self] in
            await self?.refreshSubscription()
            for await sub in MusicSubscription.subscriptionUpdates {
                self?.apply(sub)
            }
        }
    }

    private func refreshSubscription() async {
        do {
            let sub = try await MusicSubscription.current
            apply(sub)
        } catch {
            Self.log.error("subscription: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func apply(_ sub: MusicSubscription) {
        let cloud = sub.hasCloudLibraryEnabled
        if hasCloudLibrary != cloud { hasCloudLibrary = cloud }
        subscriptionCanPlay = sub.canPlayCatalogContent
        recomputeState()
    }

    // MARK: Browsing

    func library(_ kind: MusicEntryKind) async throws -> [MusicEntry] {
        guard access == .ready else { return [] }
        let snapshot = try await ensureLibrarySnapshot()
        return snapshot[kind] ?? []
    }

    /// One full library fetch (every page of songs, albums, artists, playlists,
    /// plus the downloaded-only song list when Sync Library is on). Reused by the
    /// four `library(_:)` calls and by the index refresh, for five seconds.
    private func ensureLibrarySnapshot() async throws -> [MusicEntryKind: [MusicEntry]] {
        if librarySnapshot.count == 4, Date().timeIntervalSince(librarySnapshotAt) < 5 {
            return librarySnapshot
        }
        if let task = librarySnapshotTask {
            return try await task.value
        }
        let task = Task { [weak self] () throws -> [MusicEntryKind: [MusicEntry]] in
            guard let self else { return [:] }
            return try await self.fetchLibrarySnapshot()
        }
        librarySnapshotTask = task
        do {
            let snapshot = try await task.value
            librarySnapshotTask = nil
            librarySnapshot = snapshot
            librarySnapshotAt = Date()
            return snapshot
        } catch {
            librarySnapshotTask = nil
            if librarySnapshot.count == 4 { return librarySnapshot }
            throw error
        }
    }

    private func invalidateLibraryCache() {
        librarySnapshotAt = .distantPast
        librarySnapshotTask?.cancel()
        librarySnapshotTask = nil
    }

    private func fetchLibrarySnapshot() async throws -> [MusicEntryKind: [MusicEntry]] {
        // Page through the whole library: no 3000 / 1000 song, album or artist cap.
        let songs = try await Self.fetchAll(Song.self, limit: 1000)
        let albums = try await Self.fetchAll(Album.self, limit: 1000)
        let artists = try await Self.fetchAll(Artist.self, limit: 1000)
        let playlists = try await Self.fetchAll(Playlist.self, limit: 500)
        // Sync Library on: a downloaded-only request tells which songs exist only
        // in the cloud (MusicKit's Song has no public isDownloaded property).
        var downloaded: Set<String>?
        if hasCloudLibrary, let ids = try? await Self.fetchAll(Song.self, limit: 1000, downloadedOnly: true) {
            downloaded = Set(ids.map(\.id.rawValue))
        }
        let mapped: DeviceMappedLibrary = await Task.detached(priority: .userInitiated) {
            Self.mapLibrary(songs: songs, albums: albums, artists: artists, playlists: playlists,
                            downloadedIDs: downloaded)
        }.value
        store.replace(songs: mapped.songs, albums: mapped.albums, artists: mapped.artists, playlists: mapped.playlists)
        artworkRevision &+= 1
        compilationKeys = mapped.compilationKeys
        downloadedIDs = mapped.downloadedIDs
        if cloudOnlySongCount != mapped.cloudOnlyCount {
            cloudOnlySongCount = mapped.cloudOnlyCount
            recomputeState()
        }
        return mapped.entries
    }

    private nonisolated static func fetchAll<T: MusicLibraryRequestable>(
        _ type: T.Type, limit: Int, downloadedOnly: Bool = false
    ) async throws -> [T] {
        var request = MusicLibraryRequest<T>()
        request.limit = limit
        request.includeOnlyDownloadedContent = downloadedOnly
        var collection = try await request.response().items
        var all: [T] = []
        all.reserveCapacity(collection.count)
        all.append(contentsOf: collection)
        while all.count < 200_000 {
            guard let next = try await collection.nextBatch(limit: limit), !next.isEmpty else { break }
            all.append(contentsOf: next)
            collection = next
        }
        return all
    }

    func children(of entry: MusicEntry) async throws -> [MusicEntry] {
        switch entry.kind {
        case .playlist:
            guard let p = store.playlist(entry.id) else { return [] }
            let tracks = try await p.with([.tracks]).tracks ?? []
            let songs = tracks.compactMap { if case let .song(s) = $0 { return s } else { return nil } }
            let comp = compilationKeys, downloaded = downloadedIDs
            let mapped = await Task.detached(priority: .userInitiated) {
                // A song added to a playlist twice is kept twice; the same
                // track under a second library ID is not.
                Self.mapSongs(Self.dedupedSongs(songs, downloadedIDs: downloaded, keepSameID: true),
                              compilationKeys: comp, downloadedIDs: downloaded, catalog: false)
            }.value
            store.merge(songs: mapped.map)
            return mapped.entries
        case .album:
            if !entry.isLibrary {
                return (try? await directCatalogAlbumTracks(entry.id)) ?? []
            }
            guard let a = store.album(entry.id) else { return [] }
            let tracks = try await a.with([.tracks]).tracks ?? []
            let songs = tracks.compactMap { if case let .song(s) = $0 { return s } else { return nil } }
            let comp = compilationKeys, downloaded = downloadedIDs
            let mapped = await Task.detached(priority: .userInitiated) {
                // Album tracks come back in the same pairs as the whole library.
                Self.mapSongs(Self.dedupedSongs(songs, downloadedIDs: downloaded),
                              compilationKeys: comp, downloadedIDs: downloaded, catalog: false)
            }.value
            store.merge(songs: mapped.map)
            return mapped.entries
        case .artist:
            if !entry.isLibrary {
                return (try? await directCatalogArtistAlbums(entry.id)) ?? []
            }
            guard let a = store.artist(entry.id) else { return [] }
            let collection: MusicItemCollection<Album> = try await a.with([.albums]).albums ?? []
            let albums = Array(collection)
            let mapped = await Task.detached(priority: .userInitiated) {
                Self.mapAlbums(albums, catalog: false)
            }.value
            store.merge(albums: mapped.map)
            return mapped.entries
        case .song:
            return []
        }
    }

    func search(_ term: String) async throws -> MusicSearchResults {
        if let direct = try? await directCatalogSearch(term) {
            return direct
        }
        return try await itunesCatalogSearch(term)
    }

    private struct DirectCatalogPage<T: Decodable>: Decodable {
        let data: [T]
    }

    private struct DirectCatalogSearchEnvelope: Decodable {
        struct Results: Decodable {
            let songs: DirectCatalogPage<Song>?
            let albums: DirectCatalogPage<Album>?
            let artists: DirectCatalogPage<Artist>?
        }
        let results: Results
    }

    private let directSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 6
        cfg.timeoutIntervalForResource = 8
        return URLSession(configuration: cfg)
    }()

    private var directStorefront: String {
        if let code = Locale.current.region?.identifier.lowercased(), code.count == 2 {
            return code
        }
        return "us"
    }

    private func directCatalogData(url: URL, token: String) async throws -> Data {
        var req = URLRequest(url: url, timeoutInterval: 6)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await directSession.data(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw MusicBackendError(message: "Apple Music API HTTP \(code)")
        }
        return data
    }

    /// Calls Apple Music's catalog search endpoint directly with the shipped developer
    /// token, bypassing MusicKit's system daemon (which can hang indefinitely on some networks).
    private func directCatalogSearch(_ term: String) async throws -> MusicSearchResults? {
        guard let token = ClioMusicToken.shared.shippedToken else { return nil }
        var comps = URLComponents(string: "https://api.music.apple.com/v1/catalog/\(directStorefront)/search")
        comps?.queryItems = [
            URLQueryItem(name: "term", value: term),
            URLQueryItem(name: "types", value: "songs,albums,artists"),
            URLQueryItem(name: "limit", value: "15")
        ]
        guard let url = comps?.url else { return nil }
        let data = try await directCatalogData(url: url, token: token)
        let decoded = try JSONDecoder().decode(DirectCatalogSearchEnvelope.self, from: data)
        return MusicSearchResults(
            songs: (decoded.results.songs?.data ?? []).map { remember($0, catalog: true) },
            albums: (decoded.results.albums?.data ?? []).map { remember($0, catalog: true) },
            artists: (decoded.results.artists?.data ?? []).map { remember($0, catalog: true) },
            playlists: []
        )
    }

    /// Public iTunes Search fallback when `api.music.apple.com` is unreachable.
    private func itunesCatalogSearch(_ term: String) async throws -> MusicSearchResults {
        var comps = URLComponents(string: "https://itunes.apple.com/search")
        comps?.queryItems = [
            URLQueryItem(name: "term", value: term),
            URLQueryItem(name: "country", value: directStorefront),
            URLQueryItem(name: "media", value: "music"),
            URLQueryItem(name: "entity", value: "song"),
            URLQueryItem(name: "limit", value: "15")
        ]
        guard let url = comps?.url else {
            return MusicSearchResults(songs: [], albums: [], artists: [], playlists: [])
        }
        let (data, response) = try await directSession.data(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = json["results"] as? [[String: Any]] else {
            throw MusicBackendError(message: "iTunes Search failed")
        }
        var songs: [MusicEntry] = []
        var albums: [MusicEntry] = []
        var artists: [MusicEntry] = []
        var seenAlbums = Set<String>()
        var seenArtists = Set<String>()
        for item in items {
            let trackName = item["trackName"] as? String ?? ""
            let artistName = item["artistName"] as? String ?? ""
            let albumName = item["collectionName"] as? String ?? ""
            let art = (item["artworkUrl100"] as? String)?.replacingOccurrences(of: "100x100", with: "300x300")
            if let tid = item["trackId"] as? Int, !trackName.isEmpty {
                let id = String(tid)
                songs.append(MusicEntry(
                    id: id, kind: .song, title: trackName, artist: artistName, album: albumName,
                    durationMs: item["trackTimeMillis"] as? Int,
                    trackNumber: item["trackNumber"] as? Int,
                    artworkTemplate: art, catalogID: id, isLibrary: false
                ))
            }
            if let cid = item["collectionId"] as? Int, !albumName.isEmpty {
                let id = String(cid)
                if seenAlbums.insert(id).inserted {
                    albums.append(MusicEntry(
                        id: id, kind: .album, title: albumName, artist: artistName,
                        artworkTemplate: art, catalogID: id, isLibrary: false
                    ))
                }
            }
            if let aid = item["artistId"] as? Int, !artistName.isEmpty {
                let id = String(aid)
                if seenArtists.insert(id).inserted {
                    artists.append(MusicEntry(
                        id: id, kind: .artist, title: artistName,
                        catalogID: id, isLibrary: false
                    ))
                }
            }
        }
        return MusicSearchResults(songs: songs, albums: albums, artists: artists, playlists: [])
    }

    private func directCatalogSong(_ songID: String) async throws -> Song? {
        guard let token = ClioMusicToken.shared.shippedToken,
              let url = URL(string: "https://api.music.apple.com/v1/catalog/\(directStorefront)/songs/\(songID)") else {
            return nil
        }
        let data = try await directCatalogData(url: url, token: token)
        return try JSONDecoder().decode(DirectCatalogPage<Song>.self, from: data).data.first
    }

    private func directCatalogArtistAlbums(_ artistID: String) async throws -> [MusicEntry]? {
        guard let token = ClioMusicToken.shared.shippedToken,
              let url = URL(string: "https://api.music.apple.com/v1/catalog/\(directStorefront)/artists/\(artistID)/albums?limit=15") else {
            return nil
        }
        let data = try await directCatalogData(url: url, token: token)
        let page = try JSONDecoder().decode(DirectCatalogPage<Album>.self, from: data)
        return page.data.map { remember($0, catalog: true) }
    }

    private func directCatalogAlbumTracks(_ albumID: String) async throws -> [MusicEntry]? {
        guard let token = ClioMusicToken.shared.shippedToken,
              let url = URL(string: "https://api.music.apple.com/v1/catalog/\(directStorefront)/albums/\(albumID)/tracks?limit=100") else {
            return nil
        }
        let data = try await directCatalogData(url: url, token: token)
        let page = try JSONDecoder().decode(DirectCatalogPage<Track>.self, from: data)
        let songs = page.data.compactMap { if case let .song(s) = $0 { return s } else { return nil } }
        return songs.map { remember($0, catalog: true) }
    }

    func isEditable(_ playlist: MusicEntry) -> Bool { playlist.kind == .playlist && playlist.canEdit }

    static func albumKey(_ album: String) -> String {
        album.trimmingCharacters(in: .whitespaces).lowercased()
    }
    private nonisolated static func albumKeyStatic(_ album: String) -> String {
        album.trimmingCharacters(in: .whitespaces).lowercased()
    }

    // MARK: Genius (catalog part)

    /// The seed artist's top songs and five similar artists' top songs, from the
    /// catalog (`Artist.similarArtists`, `Artist.topSongs`, MusicKit iOS 16+). MusicKit
    /// has no "songs like this song" request; `Song.station` plays an endless station
    /// whose songs cannot be listed or saved, so it cannot make a Genius playlist.
    func geniusCatalog(for seed: MusicEntry) async -> [MusicEntry] {
        guard access == .ready, !seed.artist.isEmpty else { return [] }
        do {
            var r = MusicCatalogSearchRequest(term: seed.artist, types: [Artist.self])
            r.limit = 3
            let wanted = seed.artist.lowercased()
            guard let artist = try await r.response().artists.first(where: { $0.name.lowercased() == wanted }) else { return [] }
            let a = try await artist.with([.topSongs, .similarArtists])
            var out = (a.topSongs ?? []).prefix(8).map { remember($0, catalog: true) }
            for similar in (a.similarArtists ?? []).prefix(5) {
                let s = try? await similar.with([.topSongs])
                out += (s?.topSongs ?? []).prefix(4).map { remember($0, catalog: true) }
            }
            return out
        } catch {
            Self.log.error("Genius catalog: \(error.localizedDescription, privacy: .public)")
            return []
        }
    }

    // MARK: Playback

    func play(_ list: [MusicEntry], startAt index: Int) async throws {
        guard access == .ready else { throw MusicBackendError(message: PlayerAccountStrings.noAccess) }
        guard !list.isEmpty else { throw MusicBackendError(message: PlayerAccountStrings.songsMissing) }
        let start = max(0, min(index, list.count - 1))
        var first = start
        if isOffline {
            // Cloud-only songs cannot play offline: say so, then start at the next
            // playable song (wrapping to the first playable one) so playback starts.
            guard list.contains(where: { $0.isDownloaded != false }) else {
                throw MusicBackendError(message: PlayerAccountStrings.cloudOnlyOffline, code: .cloudOnlyOffline)
            }
            if list[first].isDownloaded == false {
                notifySkippedCloud()
                if let next = list[(first + 1)...].first(where: { $0.isDownloaded != false }) {
                    first = list.firstIndex { $0.id == next.id } ?? first
                } else if let prev = list.firstIndex(where: { $0.isDownloaded != false }) {
                    first = prev
                }
            }
        } else if !subscriptionCanPlay, list[first].isDownloaded == false {
            markSubscriptionExpired()
            throw MusicBackendError(message: PlayerAccountStrings.expiredTitle, code: .subscriptionExpired)
        }
        do {
            let target = list[first]
            // Shuffle is on: the song asked for, then the rest in ClioPod's order.
            var order = list, from = first
            if ownShuffle {
                order.remove(at: first)
                order.shuffle()
                order.insert(target, at: 0)
                from = 0
            }
            if store.song(target.id) == nil, let cid = target.catalogID, store.song(cid) == nil {
                if let song = try? await directCatalogSong(cid) {
                    store.remember(song)
                } else if let song = try? await catalogSong(cid) {
                    store.remember(song)
                }
            }
            try await startQueue(.linear(entries: order, next: from), base: list)
        } catch let error as MusicBackendError {
            throw error
        } catch {
            throw mapPlayError(error)
        }
    }

    /// A ShazamKit match: one song straight from the Apple Music catalog.
    func playCatalogSong(_ id: String) async throws {
        guard access == .ready else { throw MusicBackendError(message: PlayerAccountStrings.noAccess) }
        do {
            let song = try await catalogSong(id)
            try await play([remember(song, catalog: true)], startAt: 0)
        } catch let error as MusicBackendError {
            throw error
        } catch {
            throw mapPlayError(error)
        }
    }

    func addCatalogSongToLibrary(_ id: String) async throws {
        let song = try await catalogSong(id)
        try await addToLibrary([remember(song, catalog: true)])
    }

    private func catalogSong(_ id: String) async throws -> Song {
        let request = MusicCatalogResourceRequest<Song>(matching: \.id, equalTo: MusicItemID(id))
        guard let song = try await request.response().items.first else {
            throw MusicBackendError(message: PlayerAccountStrings.songNotInCatalog)
        }
        return song
    }

    func playShuffled(_ songs: [MusicEntry]) async throws {
        guard access == .ready else { throw MusicBackendError(message: PlayerAccountStrings.noAccess) }
        guard !songs.isEmpty else { return }
        let candidates: [MusicEntry]
        if isOffline {
            candidates = songs.filter { $0.isDownloaded != false }
            if candidates.count < songs.count && !candidates.isEmpty { notifySkippedCloud() }
        } else {
            candidates = songs
        }
        guard !candidates.isEmpty else {
            throw MusicBackendError(message: isOffline ? PlayerAccountStrings.cloudOnlyOffline : PlayerAccountStrings.nothingPlayable,
                                     code: isOffline ? .cloudOnlyOffline : .generic)
        }
        var g = SystemRandomNumberGenerator()
        let cursor = PlayerShuffleCursor(count: candidates.count, seed: g.next())
        do {
            ownShuffle = true
            try await startQueue(.shuffled(candidates: candidates, cursor: cursor), base: candidates)
        } catch let error as MusicBackendError {
            throw error
        } catch {
            throw mapPlayError(error)
        }
    }

    private func mapPlayError(_ error: Error) -> MusicBackendError {
        if let e = error as? MusicBackendError { return e }
        if !subscriptionCanPlay {
            markSubscriptionExpired()
            return MusicBackendError(message: PlayerAccountStrings.expiredTitle, code: .subscriptionExpired)
        }
        if isOffline {
            return MusicBackendError(message: PlayerAccountStrings.offline, code: .offline)
        }
        return MusicBackendError(message: error.clioText)
    }

    /// Starts playing the plan at once with a small first window of songs.
    /// `resumeAt`: the first song goes on from there instead of its start.
    private func startQueue(_ newPlan: QueuePlan, base: [MusicEntry], resumeAt: TimeInterval? = nil,
                            playing: Bool = true) async throws {
        var plan = newPlan
        var skipped = 0
        let batch = takeNextSongs(from: &plan, limit: Self.queueWindow, skipped: &skipped)
        if skipped > 0 { notifySkippedCloud() }
        guard let first = batch.first else {
            self.plan = nil
            throw MusicBackendError(message: isOffline ? PlayerAccountStrings.cloudOnlyOffline : PlayerAccountStrings.nothingPlayable,
                                     code: isOffline ? .cloudOnlyOffline : .generic)
        }
        self.plan = plan
        planGeneration += 1
        interrupted = nil
        let number = handOver(batch.map { $0.id.rawValue })
        expectQueueToStart()
        // The order is ClioPod's, shuffled or not; the system plays it as it is.
        if player.state.shuffleMode == .songs { player.state.shuffleMode = .off }
        player.queue = makeQueue(batch, startingAt: first)
        ownedQueueOrder = handedOrder
        ownedPlace = 0
        baseList = base
        ownedQueueTitles.removeAll()
        ownedQueueArtwork.removeAll()
        ownedQueueSongs.removeAll()
        ownedKeys.removeAll()
        register(batch)
        upNextRevision += 1
        upNextCommit?.cancel()
        upNextCommit = nil
        savedQueue = nil
        saveQueue()
        observeCurrentQueue()
        do {
#if DEBUG && os(iOS)
            let playing = playing && !probing
#endif
            if let resumeAt {
                try await player.prepareToPlay()
                guard number == queueGeneration else { return }
                player.playbackTime = resumeAt
                if playing { try await player.play() }
            } else if playing {
                try await player.play()
            } else {
                try await player.prepareToPlay()
            }
        } catch {
            if number == queueGeneration { self.plan = nil }
            throw mapPlayError(error)
        }
        if number == queueGeneration { refreshNowPlaying() }
    }

    /// Until the first song of a queue shows up, at most ten seconds, the player
    /// still names the song before it.
    private func expectQueueToStart() {
        queueStarting?.cancel()
        queueStarting = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled else { return }
            self?.queueStarted()
        }
    }

    private func queueStarted() {
        queueStarting?.cancel()
        queueStarting = nil
        upNextRevision += 1
        refreshNowPlaying()
    }

    /// The next songs of the plan (up to `limit`), skipping entries that cannot
    /// play (cloud-only while offline, or not in the fetched library).
    private func takeNextSongs(from plan: inout QueuePlan, limit: Int, skipped: inout Int) -> [Song] {
        var out: [Song] = []
        out.reserveCapacity(limit)
        var steps = 0
        while out.count < limit && steps < 200_000 {
            steps += 1
            guard let entry = nextEntry(from: &plan, skipped: &skipped) else { break }
            if let song = store.song(entry.id) {
                out.append(song)
            } else if let cid = entry.catalogID, let song = store.song(cid) {
                out.append(song)
            }
        }
        return out
    }

    private func nextEntry(from plan: inout QueuePlan, skipped: inout Int) -> MusicEntry? {
        switch plan {
        case let .linear(entries, start):
            var next = start
            while next < entries.count {
                let e = entries[next]
                next += 1
                if isOffline && e.isDownloaded == false { skipped += 1; continue }
                if store.song(e.id) != nil || e.catalogID.flatMap({ store.song($0) }) != nil {
                    plan = .linear(entries: entries, next: next)
                    return e
                }
            }
            plan = .linear(entries: entries, next: next)
            return nil
        case let .shuffled(candidates, startCursor):
            var cursor = startCursor
            var restarted = false
            while true {
                while let idx = cursor.nextIndex() {
                    guard candidates.indices.contains(idx) else { continue }
                    let e = candidates[idx]
                    if isOffline && e.isDownloaded == false { skipped += 1; continue }
                    if store.song(e.id) != nil || e.catalogID.flatMap({ store.song($0) }) != nil {
                        plan = .shuffled(candidates: candidates, cursor: cursor)
                        return e
                    }
                }
                if repeatMode == .all && !candidates.isEmpty && !restarted {
                    restarted = true
                    var g = SystemRandomNumberGenerator()
                    cursor = PlayerShuffleCursor(count: candidates.count, seed: g.next())
                    continue
                }
                plan = .shuffled(candidates: candidates, cursor: cursor)
                return nil
            }
        }
    }

    func togglePlayPause() {
        if interrupted?.playing ?? (player.state.playbackStatus == .playing) { pause() } else { resume() }
    }

    func pause() { interrupted?.playing = false; player.pause(); refreshNowPlaying() }
    func resume() { interrupted?.playing = true; Task { try? await player.play(); refreshNowPlaying() } }

    func skipForward() {
        // The system does not have the new order yet: go to its next song.
        if upNextCommit != nil, upNextEditing == .available, let i = ownPlace(), i + 1 < ownedQueueOrder.count {
            return playUpNext(at: 0)
        }
        Task { try? await player.skipToNextEntry(); refreshNowPlaying() }
    }
    func skipBackward() { Task { try? await player.skipToPreviousEntry(); refreshNowPlaying() } }
    func seek(to seconds: TimeInterval) { interrupted?.time = max(0, seconds); player.playbackTime = max(0, seconds); refreshNowPlaying() }

    func setPlaybackModes(repeat mode: PlayerRepeatMode, shuffle: Bool) {
        repeatMode = mode
        player.state.repeatMode = switch mode {
        case .off: MusicPlayer.RepeatMode.none
        case .all: .all
        case .one: .one
        }
        // Repeat alone was changed: the songs stay as they are.
        guard shuffle != currentPlaybackModes()?.shuffle else { return }
        guard editPlace() != nil else {
            // A queue ClioPod did not make: only the system can shuffle it.
            ownShuffle = false
            player.state.shuffleMode = shuffle ? .songs : .off
            return
        }
        if player.state.shuffleMode == .songs { player.state.shuffleMode = .off }
        guard shuffle != ownShuffle else { return }
        ownShuffle = shuffle
        orderUpNext(shuffled: shuffle)
    }

    func expectShuffle(_ on: Bool) { ownShuffle = on }

    func shakeToRandom() {
        guard upNextEditing == .available, let i = ownPlace(), i + 1 < ownedQueueOrder.count else {
            // The native shuffle keeps the current entry; the next one is random.
            player.state.shuffleMode = .songs
            return skipForward()
        }
        ownShuffle = true
        ownedQueueOrder = Array(ownedQueueOrder[...i]) + ownedQueueOrder[(i + 1)...].shuffled()
        plan = .linear(entries: songsToCome().shuffled(), next: 0)
        planGeneration += 1
        playUpNext(at: 0)
    }

    /// Watches the system Music player through its observable state and the
    /// MediaPlayer change notifications (Music app, Control Center, Siri). No polling.
    private func startSystemObservation() {
        guard !systemObservationStarted else { return }
        systemObservationStarted = true
        stateCancellable = player.state.objectWillChange.sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshNowPlaying() }
        }
        observeCurrentQueue()
        #if os(iOS)
        let controller = MPMusicPlayerController.systemMusicPlayer
        controller.beginGeneratingPlaybackNotifications()
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            .MPMusicPlayerControllerNowPlayingItemDidChange,
            .MPMusicPlayerControllerPlaybackStateDidChange,
        ]
        for name in names {
            let token = center.addObserver(forName: name, object: controller, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshNowPlaying() }
            }
            systemObservers.append(token)
        }
        #endif
    }

    private func observeCurrentQueue() {
        queueCancellable = nil
        queueCancellable = player.queue.objectWillChange.sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshNowPlaying() }
        }
    }

    /// The player has no entry for an instant while it changes queues or songs.
    /// Only when that lasts has the music really gone.
    @ObservationIgnored private var emptyCheck: Task<Void, Never>?

    private func refreshNowPlaying(sureOfEmpty: Bool = false) {
        guard let entry = player.queue.currentEntry else {
            if nowPlaying != nil, !sureOfEmpty {
                if emptyCheck == nil {
                    emptyCheck = Task { [weak self] in
                        try? await Task.sleep(for: .milliseconds(800))
                        guard !Task.isCancelled else { return }
                        self?.emptyCheck = nil
                        self?.refreshNowPlaying(sureOfEmpty: true)
                    }
                }
                return
            }
            if systemArtworkTrackID != nil {
                systemArtworkTrackID = nil
                systemArtwork = nil
                systemArtworkImage = nil
            }
            if nowPlaying != nil {
                nowPlaying = nil
                nowPlayingObserver?(nil)
            }
            return
        }
        emptyCheck?.cancel()
        emptyCheck = nil
        restoreQueue(current: Self.key(entry))
        if !ownedQueueOrder.isEmpty {
            if queueStarting != nil {
                // The first song of the new queue is there.
                if ownPlace() != nil { return queueStarted() }
            } else if ownPlace() == nil {
                disownQueue()
            } else if !isAtOwnPlace() {
                confirmOwnPlace()
            }
        }
        // Up next is counted from the song playing: draw it again for another one.
        let state = "\(entry.id)|\(ownPlace() ?? -1)|\(player.state.shuffleMode == .songs)"
        if state != shownState {
            shownState = state
            upNextRevision += 1
        }
        var duration: TimeInterval = 0
        var album = ""
        var variants: [PlayerAudioVariant]?
        var song: Song?
        if let item = entry.item {
            switch item {
            case let .song(s):
                song = s
                duration = s.duration ?? 0
                album = s.albumTitle ?? ""
                let id = s.id.rawValue
                if let cached = audioVariantsBySong[id] {
                    variants = cached
                } else if let known = Self.variants(from: s.audioVariants) {
                    audioVariantsBySong[id] = known
                    variants = known
                } else {
                }
            case let .musicVideo(v):
                duration = v.duration ?? 0
            @unknown default:
                break
            }
        }
        let trackID = entry.item?.id.rawValue ?? entry.id
        if let details = detailsBySong[trackID] {
            if album.isEmpty, let a = details.album { album = a }
            if duration == 0, let d = details.duration { duration = d }
            if let v = details.variants { variants = v }
        }
        let info = NowPlayingInfo(title: entry.title, artist: entry.subtitle ?? "", album: album,
                                  artworkURL: entry.artwork?.url(width: 600, height: 600),
                                  duration: duration, elapsed: player.playbackTime,
                                  isPlaying: player.state.playbackStatus == .playing,
                                  audioVariants: variants, composer: song?.composerName,
                                  workName: song?.workName, movementName: song?.movementName,
                                  movementNumber: song?.movementNumber, movementCount: song?.movementCount,
                                  genreNames: song?.genreNames)
        if info != nowPlaying {
            nowPlaying = info
            nowPlayingObserver?(info)
        }
        maybeRefillQueue()
        refreshSystemArtwork(entry: entry, trackID: trackID)
        if let song {
            let id = song.id.rawValue
            if detailsBySong[id] == nil, pendingDetailsID != id {
                loadSystemDetails(song: song, id: id)
            }
        }
    }

    /// MusicKit artwork for a library entry, read from the fetched objects.
    func artwork(for entry: MusicEntry) -> Artwork? {
        _ = artworkRevision
        switch entry.kind {
        // A queued song outside the library still has the cover it was queued with.
        case .song: return store.song(entry.id)?.artwork ?? ownedQueueArtwork[entry.id]
        case .album: return store.album(entry.id)?.artwork
        case .artist: return store.artist(entry.id)?.artwork
        case .playlist: return store.playlist(entry.id)?.artwork
        }
    }

    /// The current track's cover. MediaPlayer's now-playing item can still be
    /// the previous track for a moment, so its image is used only when the
    /// titles match; the item-change notification calls this again.
    private func refreshSystemArtwork(entry: MusicKit.MusicPlayer.Queue.Entry, trackID: String) {
        #if os(iOS)
        let item = MPMusicPlayerController.systemMusicPlayer.nowPlayingItem
        let matches = item?.title == entry.title
        guard trackID != systemArtworkTrackID || (systemArtworkImage == nil && matches) else { return }
        systemArtworkTrackID = trackID
        systemArtwork = entry.artwork
        systemArtworkImage = matches ? item?.artwork?.image(at: CGSize(width: 600, height: 600)) : nil
        #endif
    }

    /// 補充 1: looks up the system track's ID in the MusicKit catalog for lyrics,
    /// lossless / Dolby Atmos variants and album metadata.
    private func loadSystemDetails(song: Song?, id: String) {
        guard pendingDetailsID != id else { return }
        pendingDetailsID = id
        Task { [weak self] in
            let details = await ClioSystemCatalog.details(songID: id, song: song)
            guard let self else { return }
            if self.pendingDetailsID == id { self.pendingDetailsID = nil }
            guard let details else { return }
            self.detailsBySong[id] = details
            if let variants = details.variants { self.audioVariantsBySong[id] = variants }
            guard self.currentSongID == id, var info = self.nowPlaying else { return }
            if info.album.isEmpty, let album = details.album, !album.isEmpty { info.album = album }
            if info.duration == 0, let d = details.duration, d > 0 { info.duration = d }
            if let variants = details.variants { info.audioVariants = variants }
            if info != self.nowPlaying {
                self.nowPlaying = info
                self.nowPlayingObserver?(info)
            }
        }
    }

    /// 使用者要求的擴充（非韌體）：MusicKit `Song.audioVariants` needs the extended
    /// attribute request (`.with([.audioVariants])`); a source that cannot answer
    /// (no catalog match, offline) leaves nil so the nano shows no label.
    private func loadAudioVariants(song: Song, id: String) {
        guard pendingVariantSongID != id else { return }
        pendingVariantSongID = id
        Task { [weak self] in
            let fetched = try? await song.with([.audioVariants])
            let mapped = Self.variants(from: fetched?.audioVariants) ?? []
            guard let self else { return }
            self.audioVariantsBySong[id] = mapped
            if self.pendingVariantSongID == id { self.pendingVariantSongID = nil }
            guard self.currentSongID == id, var info = self.nowPlaying else { return }
            info.audioVariants = mapped
            if info != self.nowPlaying { self.nowPlaying = info }
        }
    }

    private var currentSongID: String? {
        guard let entry = player.queue.currentEntry else { return nil }
        if let item = entry.item { return item.id.rawValue }
        return entry.id
    }

    private nonisolated static func variants(from list: [AudioVariant]?) -> [PlayerAudioVariant]? {
        guard let list else { return nil }
        return list.compactMap { v in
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

    /// Appends the next window when the queued songs are nearly played.
    private func maybeRefillQueue() {
        guard plan != nil, !refilling else { return }
        guard upNextCommit == nil, let i = ownPlace(),
              ownedQueueOrder.count - 1 - i < Self.refillThreshold, isAtOwnPlace() else { return }
        refilling = true
        let before = ownedQueueOrder.count
        Task { [weak self] in
            await self?.appendNextWindow()
            self?.refilling = false
            // Until enough is queued; an empty or failed window stops it.
            if let self, self.ownedQueueOrder.count > before { self.maybeRefillQueue() }
        }
    }

    /// `handOver` false: the system gets these with the whole queue instead.
    private func appendNextWindow(handOver: Bool = true) async {
        let mine = planGeneration
        guard let limit = await fetchMissingSongs() else { return }
        guard mine == planGeneration, handOver || !Task.isCancelled else { return }
        guard var plan = self.plan else { return }
        var skipped = 0
        let batch = takeNextSongs(from: &plan, limit: limit, skipped: &skipped)
        self.plan = plan
        if skipped > 0 { notifySkippedCloud() }
        guard !batch.isEmpty else { return }
        let ids = batch.map { $0.id.rawValue }
        ownedQueueOrder.append(contentsOf: ids)
        register(batch)
        upNextRevision += 1
        saveQueue()
        // An edit made meanwhile hands over the whole queue, these included.
        guard handOver, upNextCommit == nil else { return }
        handedOrder = ownedQueueOrder
        do {
            try await player.queue.insert(batch, position: .tail)
        } catch {
            Self.log.error("queue append: \(error.localizedDescription, privacy: .public)")
            // Handed over with the whole queue at the next edit.
            handedOrder.removeLast(min(batch.count, handedOrder.count))
        }
    }

    // MARK: Editing

    func createPlaylist(name: String, songs list: [MusicEntry]) async throws {
        _ = try await createPlaylistReturningID(name: name, songs: list)
    }

    func createPlaylistReturningID(name: String, songs list: [MusicEntry]) async throws -> String? {
#if os(iOS)
        let items = list.compactMap { store.song($0.id) }
        let p = try await MusicLibrary.shared.createPlaylist(name: name, items: items)
        store.remember(p)
        libraryDidEdit()
        return p.id.rawValue
#else
        return nil
#endif
    }

    /// `MusicLibrary.edit(_:items:)` (iOS 16+, iOS 27.2 SDK) replaces the items of a
    /// playlist this app created; other playlists throw, and the caller keeps the
    /// change locally. Imported files and songs MusicKit does not know cannot be listed.
    func replaceItems(of playlist: MusicEntry, with list: [MusicEntry]) async throws -> Bool {
#if os(iOS)
        guard let p = store.playlist(playlist.id) else { return false }
        let items = list.compactMap { store.song($0.id) }
        guard items.count == list.count else { return false }
        let edited = try await MusicLibrary.shared.edit(p, items: items)
        store.remember(edited)
        libraryDidEdit()
        return true
#else
        return false
#endif
    }

    func add(_ list: [MusicEntry], to playlist: MusicEntry) async throws {
#if os(iOS)
        guard let p = store.playlist(playlist.id) else { throw MusicBackendError(message: PlayerAccountStrings.playlistMissing) }
        for s in list.compactMap({ store.song($0.id) }) {
            try await MusicLibrary.shared.add(s, to: p)
        }
        libraryDidEdit()
#else
        // MusicLibrary editing is unavailable on macOS and tvOS.
        throw MusicBackendError(message: "Playlist editing is not available on this device")
#endif
    }

    func addToLibrary(_ entries: [MusicEntry]) async throws {
#if os(iOS)
        for e in entries {
            if let s = store.song(e.id), e.kind == .song {
                try await MusicLibrary.shared.add(s)
            } else if let a = store.album(e.id), e.kind == .album {
                try await MusicLibrary.shared.add(a)
            }
        }
        libraryDidEdit()
#else
        throw MusicBackendError(message: "Adding to the library is not available on this device")
#endif
    }

    private func libraryDidEdit() {
        revision += 1
        invalidateLibraryCache()
    }

    // MARK: MusicKit → MusicEntry

    private func remember(_ s: Song) -> MusicEntry { remember(s, catalog: false) }

    private func remember(_ s: Song, catalog: Bool) -> MusicEntry {
        store.remember(s)
        let id = s.id.rawValue
        return MusicEntry(id: id, kind: .song, title: s.title, artist: s.artistName, album: s.albumTitle ?? "",
                          durationMs: s.duration.map { Int($0 * 1000) }, trackNumber: s.trackNumber,
                          artworkTemplate: s.artwork?.url(width: 300, height: 300)?.absoluteString,
                          catalogID: catalog ? id : nil, isLibrary: !catalog,
                          genre: s.genreNames.first { $0 != "Music" }, composer: s.composerName,
                          year: s.releaseDate.map { Calendar(identifier: .gregorian).component(.year, from: $0) },
                          playCount: s.playCount,
                          isCompilation: compilationKeys.contains(Self.albumKey(s.albumTitle ?? "")) ? true : nil,
                          isDownloaded: downloadedIDs.map { $0.contains(id) },
                          libraryAddedAt: s.libraryAddedDate, discNumber: s.discNumber,
                          workName: s.workName, movementName: s.movementName,
                          movementNumber: s.movementNumber, movementCount: s.movementCount)
    }

    private func remember(_ a: Album) -> MusicEntry { remember(a, catalog: false) }

    private func remember(_ a: Album, catalog: Bool) -> MusicEntry {
        store.remember(a)
        return MusicEntry(id: a.id.rawValue, kind: .album, title: a.title, artist: a.artistName,
                          artworkTemplate: a.artwork?.url(width: 300, height: 300)?.absoluteString,
                          catalogID: catalog ? a.id.rawValue : nil, isLibrary: !catalog)
    }

    private func remember(_ a: Artist) -> MusicEntry { remember(a, catalog: false) }

    private func remember(_ a: Artist, catalog: Bool) -> MusicEntry {
        store.remember(a)
        return MusicEntry(id: a.id.rawValue, kind: .artist, title: a.name,
                          catalogID: catalog ? a.id.rawValue : nil, isLibrary: !catalog)
    }

    private func remember(_ p: Playlist, isLibrary: Bool) -> MusicEntry {
        store.remember(p)
        return Self.playlistEntry(p, isLibrary: isLibrary)
    }

    private nonisolated static func playlistEntry(_ p: Playlist, isLibrary: Bool) -> MusicEntry {
        // Editorial, personal-mix, replay and external playlists are not the user's own.
        let own: Bool = switch p.kind {
        case .editorial?, .personalMix?, .replay?, .external?: false
        default: isLibrary
        }
        return MusicEntry(id: p.id.rawValue, kind: .playlist, title: p.name, artist: p.curatorName ?? "",
                          artworkTemplate: p.artwork?.url(width: 300, height: 300)?.absoluteString,
                          isLibrary: isLibrary, canEdit: own)
    }

    /// Song conversion off the main thread (ticket H): 50,000 songs become
    /// MusicEntry values on a background task, not in the view's thread.
    private nonisolated static func mapSongs(
        _ songs: [Song], compilationKeys: Set<String>, downloadedIDs: Set<String>?, catalog: Bool
    ) -> (entries: [MusicEntry], map: [String: Song]) {
        var map: [String: Song] = [:]
        map.reserveCapacity(songs.count)
        var entries: [MusicEntry] = []
        entries.reserveCapacity(songs.count)
        let cal = Calendar(identifier: .gregorian)
        for s in songs {
            let id = s.id.rawValue
            map[id] = s
            let album = s.albumTitle ?? ""
            entries.append(MusicEntry(id: id, kind: .song, title: s.title, artist: s.artistName, album: album,
                                      durationMs: s.duration.map { Int($0 * 1000) }, trackNumber: s.trackNumber,
                                      artworkTemplate: s.artwork?.url(width: 300, height: 300)?.absoluteString,
                                      catalogID: catalog ? id : nil, isLibrary: !catalog,
                                      genre: s.genreNames.first { $0 != "Music" }, composer: s.composerName,
                                      year: s.releaseDate.map { cal.component(.year, from: $0) },
                                      playCount: s.playCount,
                                      isCompilation: compilationKeys.contains(albumKeyStatic(album)) ? true : nil,
                                      isDownloaded: downloadedIDs.map { $0.contains(id) },
                                      libraryAddedAt: s.libraryAddedDate, discNumber: s.discNumber,
                                      workName: s.workName, movementName: s.movementName,
                                      movementNumber: s.movementNumber, movementCount: s.movementCount))
        }
        return (entries, map)
    }

    private nonisolated static func mapAlbums(_ albums: [Album], catalog: Bool) -> (entries: [MusicEntry], map: [String: Album]) {
        var map: [String: Album] = [:]
        map.reserveCapacity(albums.count)
        var entries: [MusicEntry] = []
        entries.reserveCapacity(albums.count)
        for a in albums {
            map[a.id.rawValue] = a
            entries.append(MusicEntry(id: a.id.rawValue, kind: .album, title: a.title, artist: a.artistName,
                                      artworkTemplate: a.artwork?.url(width: 300, height: 300)?.absoluteString,
                                      catalogID: catalog ? a.id.rawValue : nil, isLibrary: !catalog))
        }
        return (entries, map)
    }

    /// The library request can return one track twice under two library IDs:
    /// same title, artist, album, disc, track number and length (measured on a
    /// 26,255-song library with Sync Library on: 9,940 such pairs). Lists show
    /// one row per track, so keep one copy: the downloaded one first, then the
    /// one played more, then the first returned.
    private nonisolated static func dedupedSongs(_ songs: [Song], downloadedIDs: Set<String>?,
                                                 keepSameID: Bool = false) -> [Song] {
        var slot: [String: Int] = [:]
        slot.reserveCapacity(songs.count)
        var out: [Song] = []
        out.reserveCapacity(songs.count)
        for s in songs {
            let key = [s.title, s.artistName, s.albumTitle ?? "",
                       String(s.discNumber ?? 0), String(s.trackNumber ?? 0),
                       String(Int((s.duration ?? 0).rounded()))].joined(separator: "\u{1F}")
            guard let i = slot[key] else {
                slot[key] = out.count
                out.append(s)
                continue
            }
            let kept = out[i]
            if keepSameID && kept.id == s.id {
                out.append(s)
                continue
            }
            let keptDownloaded = downloadedIDs?.contains(kept.id.rawValue) ?? false
            let newDownloaded = downloadedIDs?.contains(s.id.rawValue) ?? false
            if newDownloaded != keptDownloaded {
                if newDownloaded { out[i] = s }
            } else if (s.playCount ?? 0) > (kept.playCount ?? 0) {
                out[i] = s
            }
        }
        return out
    }

    private nonisolated static func mapLibrary(
        songs: [Song], albums: [Album], artists: [Artist], playlists: [Playlist],
        downloadedIDs: Set<String>?
    ) -> DeviceMappedLibrary {
        var compilationKeys = Set<String>()
        var albumMap: [String: Album] = [:]
        albumMap.reserveCapacity(albums.count)
        var albumEntries: [MusicEntry] = []
        albumEntries.reserveCapacity(albums.count)
        for a in albums {
            albumMap[a.id.rawValue] = a
            if a.isCompilation == true { compilationKeys.insert(albumKeyStatic(a.title)) }
            albumEntries.append(MusicEntry(id: a.id.rawValue, kind: .album, title: a.title, artist: a.artistName,
                                           artworkTemplate: a.artwork?.url(width: 300, height: 300)?.absoluteString,
                                           isLibrary: true))
        }
        var artistMap: [String: Artist] = [:]
        artistMap.reserveCapacity(artists.count)
        var artistEntries: [MusicEntry] = []
        artistEntries.reserveCapacity(artists.count)
        for a in artists {
            artistMap[a.id.rawValue] = a
            artistEntries.append(MusicEntry(id: a.id.rawValue, kind: .artist, title: a.name, isLibrary: true))
        }
        var playlistMap: [String: Playlist] = [:]
        playlistMap.reserveCapacity(playlists.count)
        var playlistEntries: [MusicEntry] = []
        playlistEntries.reserveCapacity(playlists.count)
        for p in playlists {
            playlistMap[p.id.rawValue] = p
            playlistEntries.append(playlistEntry(p, isLibrary: true))
        }
        let unique = dedupedSongs(songs, downloadedIDs: downloadedIDs)
        let mapped = mapSongs(unique, compilationKeys: compilationKeys, downloadedIDs: downloadedIDs, catalog: false)
        // A playlist may point at the copy that was left out of the lists: keep it playable.
        var songMap = mapped.map
        if unique.count != songs.count {
            for s in songs where songMap[s.id.rawValue] == nil { songMap[s.id.rawValue] = s }
        }
        var cloudOnly = 0
        if let downloadedIDs {
            for s in unique where !downloadedIDs.contains(s.id.rawValue) { cloudOnly += 1 }
        }
        return DeviceMappedLibrary(entries: [.song: mapped.entries, .album: albumEntries, .artist: artistEntries,
                                             .playlist: playlistEntries],
                                   songs: songMap, albums: albumMap, artists: artistMap, playlists: playlistMap,
                                   compilationKeys: compilationKeys, downloadedIDs: downloadedIDs,
                                   cloudOnlyCount: cloudOnly)
    }
}

// MARK: - Mixview (catalog)

/// One artist on a Mixview: the catalog ID, the name and the artist's picture.
struct MusicMixArtist: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let artwork: Artwork?
}

/// An artist with the artists Apple Music calls similar and their top songs.
struct MusicMix: Sendable {
    let center: MusicMixArtist
    let similar: [MusicMixArtist]
    let topSongs: [MusicEntry]
}

/// Why a Mixview could not be made.
enum MusicMixFailure: Error, Sendable, Equatable {
    /// The user has not allowed ClioPod to use Apple Music.
    case noAccess
    /// The catalog has no artist by that name.
    case notFound
    /// The request failed (network, token or service); the text is for logs.
    case failed(String)
}

extension DeviceMusicBackend {
    /// The Mixview around an artist: by catalog ID when known, else by name.
    /// A name that lists several artists ("A, B & C") is looked up by the first.
    func mix(artistID: String?, name: String) async -> Result<MusicMix, MusicMixFailure> {
        guard access == .ready else { return .failure(.noAccess) }
        do {
            let artist: Artist
            if let artistID {
                let request = MusicCatalogResourceRequest<Artist>(matching: \.id, equalTo: MusicItemID(artistID))
                guard let found = try await request.response().items.first else { return .failure(.notFound) }
                artist = found
            } else {
                let primary = Self.primaryArtist(name)
                guard !primary.isEmpty else { return .failure(.notFound) }
                var search = MusicCatalogSearchRequest(term: primary, types: [Artist.self])
                search.limit = 5
                let found = try await search.response().artists
                let wanted = primary.lowercased()
                guard let match = found.first(where: { $0.name.lowercased() == wanted }) ?? found.first else {
                    return .failure(.notFound)
                }
                artist = match
            }
            let full = try await artist.with([.topSongs, .similarArtists])
            let similar = (full.similarArtists ?? []).prefix(6).map {
                MusicMixArtist(id: $0.id.rawValue, name: $0.name, artwork: $0.artwork)
            }
            let songs = (full.topSongs ?? []).prefix(5).map { remember($0, catalog: true) }
            return .success(MusicMix(center: MusicMixArtist(id: full.id.rawValue, name: full.name, artwork: full.artwork),
                                     similar: Array(similar), topSongs: Array(songs)))
        } catch {
            let text = String(describing: error)
            Self.log.error("Mixview: \(text, privacy: .public)")
            return .failure(.failed(text))
        }
    }

    /// "Lin-Manuel Miranda, Leslie Odom Jr. & Phillipa Soo" → "Lin-Manuel Miranda".
    nonisolated static func primaryArtist(_ name: String) -> String {
        var first = name
        for separator in [", ", " & ", " feat. ", " ft. ", " x ", "、"] {
            if let range = first.range(of: separator) { first = String(first[..<range.lowerBound]) }
        }
        return first.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
