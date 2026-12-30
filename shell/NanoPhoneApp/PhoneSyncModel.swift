import Foundation
import NanoOnWatchCore
import Observation
import os

/// Everything the iPhone tabs show and do: the link, the watch's last report,
/// the sync settings (kept like iTunes kept them per device), and the sync itself.
@MainActor
@Observable
final class PhoneSyncModel {
    static let log = Logger(subsystem: AppIdentity.logSubsystem, category: "phone-sync")

    @ObservationIgnored let transport = WCSessionTransport()
    /// Ticket B: watch remote control of PlayerPlayback (attached once playback exists).
    @ObservationIgnored let remote = PhoneWatchRemote()
    @ObservationIgnored private(set) var engine: PhoneSyncEngine!
    let music: PhoneMusicSource
    let photos: PhonePhotoSource
    let memos: ReceivedMemoStore
    /// Debug-only stand-in data for screenshots (`-nanoPhoneDemo YES`); always labelled in the UI.
    let isDemo: Bool

    private(set) var link = LinkSnapshot()
    private(set) var inventory: WatchInventory?
    private(set) var phase: PhoneSyncEngine.Phase = .idle
    private(set) var lastSyncDate: Date?
    private(set) var lastPlan: SyncPlan?
    private(set) var exportFailures: [String] = []
    private(set) var outstandingFiles = 0
    private(set) var watchNeedsNewerPhone = false
    private(set) var isSyncing = false

    var musicSettings: MusicSyncSettings {
        didSet { save(musicSettings, "musicSync"); scheduleSync() }
    }
    var photoSettings: PhotoSyncSettings {
        didSet { save(photoSettings, "photoSync"); scheduleSync() }
    }

    /// Called when the watch app becomes reachable again (re-send ClioPod mirrors).
    @ObservationIgnored var onWatchReachable: (() -> Void)?
    @ObservationIgnored private var syncTask: Task<Void, Never>?
    @ObservationIgnored private var autoSyncOnNextInventory = true

    init() {
        let demo: Bool
        #if DEBUG
        demo = UserDefaults.standard.bool(forKey: "nanoPhoneDemo")
        #else
        demo = false
        #endif
        isDemo = demo
        music = PhoneMusicSource(demo: demo)
        photos = PhonePhotoSource(demo: demo)
        memos = ReceivedMemoStore(demo: demo)
        musicSettings = Self.load("musicSync") ?? MusicSyncSettings()
        photoSettings = Self.load("photoSync") ?? PhotoSyncSettings()
        lastSyncDate = UserDefaults.standard.object(forKey: "lastSync") as? Date
        let media = PhoneMediaExporter(music: music, photos: photos, transport: transport)
        engine = PhoneSyncEngine(transport: transport, media: media, inbox: memos, lastSyncDate: lastSyncDate)
        engine.trackDetail = { [music] in music.detailed($0) }
        engine.onChange = { [weak self] in self?.refresh() }
        engine.onInventory = { [weak self] _ in self?.inventoryArrived() }
        transport.onMessage = { [weak self] in self?.engine.receive($0) }
        transport.onFile = { [weak self] url, item in self?.engine.receiveFile(url, item: item) }
        transport.onFileFinished = { [weak self] _, _ in self?.refresh() }
        transport.onRemote = { [weak self] message in self?.remote.receive(message) }
        remote.sendHandler = { [weak self] message in self?.transport.sendRemote(message) ?? false }
        remote.snapshotHandler = { [weak self] snapshot in self?.transport.publishRemoteSnapshot(snapshot) }
        transport.onState = { [weak self] state in
            guard let self else { return }
            let wasReachable = self.link.isReachable
            self.link = state
            self.remote.linkChanged(reachable: state.isReachable)
            self.refresh()
            if state.activated, state.isReachable, !wasReachable {
                self.engine.requestInventory()
                self.onWatchReachable?()
            }
        }
        transport.onUnsupportedVersion = { [weak self] _ in self?.watchNeedsNewerPhone = true }
        #if DEBUG
        if demo, inventory == nil { inventory = DemoData.inventory() }
        if demo, UserDefaults.standard.data(forKey: "photoSync") == nil {
            photoSettings = PhotoSyncSettings(enabled: true, albumIDs: ["loop-al1", "loop-al2"])
        }
        if demo, let mode = UserDefaults.standard.string(forKey: "nanoPhoneDemoMode").flatMap(MusicSyncMode.init(rawValue:)) {
            musicSettings = musicSettings.switching(to: mode, inventory: inventory)
        }
        #endif
    }

    /// Wire the app's single PlayerPlayback to the watch remote once it exists.
    func attach(playback: PlayerPlayback) {
        remote.attach(playback)
        StarStore.shared.onChange = { [weak self] in self?.remote.starsChanged() }
    }

    func start() async {
        transport.activate()
        refresh()
        await music.load()
        await photos.load()
        memos.load()
        engine.requestInventory()
    }

    /// The app came to the foreground: like plugging the iPod in, an automatic
    /// sync runs once the watch reports what it has.
    func becameActive() {
        autoSyncOnNextInventory = true
        engine.requestInventory()
    }

    private func inventoryArrived() {
        refresh()
        guard autoSyncOnNextInventory else { return }
        autoSyncOnNextInventory = false
        if musicSettings.mode == .automatic || photoSettings.enabled {
            Task { await syncNow() }
        }
    }

    /// Settings changed: sync shortly after the user stops tapping.
    private func scheduleSync() {
        syncTask?.cancel()
        syncTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            await self?.syncNow()
        }
    }

    func syncNow() async {
        guard !isSyncing else { return }
        isSyncing = true
        defer {
            isSyncing = false
            refresh()
        }
        await music.load()
        await photos.load()
        let catalog = photos.catalog(for: photoSettings)
        if let plan = await engine.sync(music: music.library, musicSettings: musicSettings,
                                        photos: catalog, photoSettings: photoSettings) {
            Self.log.info("""
                sync: +\(plan.addTracks.count, privacy: .public) −\(plan.removeTrackIDs.count, privacy: .public) \
                update \(plan.updateTracks.count, privacy: .public) art \(plan.sendArtwork.count, privacy: .public) \
                playlists +\(plan.upsertPlaylists.map(\.id), privacy: .public) −\(plan.removePlaylistIDs, privacy: .public) \
                photos +\(plan.addPhotos.count, privacy: .public) −\(plan.removePhotoIDs.count, privacy: .public) \
                not transferable \(plan.notTransferable.count, privacy: .public); \
                watch playlists \(self.inventory?.playlists.keys.sorted() ?? [], privacy: .public)
                """)
            UserDefaults.standard.set(engine.lastSyncDate, forKey: "lastSync")
        }
    }

    /// What the next sync would do, for the Music and Photos tabs.
    var preview: SyncPlan? {
        guard let inventory else { return nil }
        return SyncPlanner.plan(music: music.library, musicSettings: musicSettings,
                                photos: photos.catalog(for: photoSettings), photoSettings: photoSettings,
                                inventory: inventory, inFlight: transport.outstandingTransferKeys,
                                reserveBytes: engine.reserveBytes, detail: engine.trackDetail)
    }

    /// Switch between automatic and manual (iTunes asks before automatic replaces
    /// the watch's music; the Music tab shows that question first).
    func setMode(_ mode: MusicSyncMode) {
        musicSettings = musicSettings.switching(to: mode, inventory: inventory)
    }

    func isOnWatch(_ id: String) -> Bool { inventory?.tracks[id] != nil }

    private func refresh() {
        if let inv = engine.inventory { inventory = inv }
        phase = engine.phase
        lastSyncDate = engine.lastSyncDate ?? lastSyncDate
        lastPlan = engine.lastPlan
        exportFailures = engine.exportFailures
        outstandingFiles = transport.outstandingTransferKeys.count
        watchNeedsNewerPhone = watchNeedsNewerPhone || engine.watchNeedsNewerPhone
    }

    private func save<T: Encodable>(_ value: T, _ key: String) {
        UserDefaults.standard.set(try? JSONEncoder().encode(value), forKey: key)
    }

    private static func load<T: Decodable>(_ key: String) -> T? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
}

/// Feeds the engine files from the music library and Photos, written to the
/// transport's outbox (deleted there once each transfer finishes).
@MainActor
final class PhoneMediaExporter: SyncMediaSource {
    let music: PhoneMusicSource
    let photos: PhonePhotoSource
    let transport: WCSessionTransport

    init(music: PhoneMusicSource, photos: PhonePhotoSource, transport: WCSessionTransport) {
        self.music = music
        self.photos = photos
        self.transport = transport
    }

    func exportTrack(id: String) async throws -> URL {
        try await music.exportAudio(id: id, to: transport.outboxURL("\(LibraryFiles.safe(id)).m4a"))
    }

    func exportArtwork(trackID: String) async throws -> URL? {
        try music.exportArtwork(id: trackID, to: transport.outboxURL(LibraryFiles.artworkFileName(id: trackID)))
    }

    func renderPhoto(id: String) async throws -> URL {
        try await photos.render(id: id, to: transport.outboxURL(PhotoLibrary.fileName(id: id)))
    }
}
