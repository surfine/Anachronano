import Foundation
import NanoOnWatchCore
import Observation
import os

/// Which account the music tab uses, and the chosen account's library sent to the
/// watch. The screens read `current` (any `MusicAccountBackend`) and nothing else.
@MainActor
@Observable
final class MusicAccountModel {
    static let log = Logger(subsystem: AppIdentity.logSubsystem, category: "music-account")
    private static let selectionKey = "musicAccount"
    /// Re-send the catalog at most this often when nothing changed.
    static let republishInterval: TimeInterval = 600

    let device: any MusicAccountBackend
    #if SELF_EDITION
    /// Nil when the build has no Worker URL ("尚未設定").
    let web: WebMusicBackend?
    #endif
    /// Debug stand-in data is on screen (labelled in the UI).
    let isDemo: Bool
    /// Background-built index and caches of the chosen account's library (ticket H).
    let library: MusicLibraryModel
    private(set) var selection: MusicAccountSelection
    private(set) var lastCatalog: (date: Date, songs: Int, account: MusicAccountKind)?
    private(set) var catalogError: String?
    /// One-line nano notice (offline cloud song skipped, ...). Clears itself.
    private(set) var notice: MusicNotice?

    /// Sends the catalog to the watch (WCSession in the app).
    @ObservationIgnored var publish: ((AppleMusicCatalog) -> Void)?
    @ObservationIgnored private var publishTask: Task<Void, Never>?
    @ObservationIgnored private var publishedRevision: (MusicAccountKind, Int)?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?

    init(workerURL: URL? = MusicKitWebConfig.workerURL(from: Bundle.main.object(forInfoDictionaryKey: MusicKitWebConfig.infoKey)),
         demo: Bool = false) {
        isDemo = demo
        #if DEBUG
        device = ClioBackendFactory.device(demo: demo)
        #else
        device = DeviceMusicBackend()
        #endif
        #if SELF_EDITION
        web = workerURL.map(WebMusicBackend.init(worker:))
        #endif
        selection = UserDefaults.standard.data(forKey: Self.selectionKey)
            .flatMap { try? JSONDecoder().decode(MusicAccountSelection.self, from: $0) } ?? MusicAccountSelection()
        library = MusicLibraryModel(imported: .shared)
        library.attach(self)
        device.setNoticeHandler { [weak self] notice in self?.showNotice(notice) }
    }

    #if !SELF_EDITION
    var webStatus: WebAccountStatus { .notConfigured }
    var effectiveKind: MusicAccountKind { .device }
    var current: any MusicAccountBackend { device }
    #else
    var webStatus: WebAccountStatus {
        guard let web else { return .notConfigured }
        return web.isSignedIn ? .signedIn : .signedOut
    }

    var effectiveKind: MusicAccountKind { selection.effective(web: webStatus) }

    var current: any MusicAccountBackend {
        if effectiveKind == .web, let web { return web }
        return device
    }
    #endif

    /// The chosen account's Apple Music state (ticket H).
    var accountState: MusicAccountState { current.accountState }

    func availability(of kind: MusicAccountKind) -> MusicAccountAvailability {
        #if !SELF_EDITION
        kind == .device ? .available : .notConfigured
        #else
        MusicAccountSelection.availability(of: kind, web: webStatus)
        #endif
    }

    func choose(_ kind: MusicAccountKind) {
        #if !SELF_EDITION
        _ = kind
        #else
        guard selection.choose(kind, web: webStatus) else { return }
        UserDefaults.standard.set(try? JSONEncoder().encode(selection), forKey: Self.selectionKey)
        Self.log.info("account: \(kind.rawValue, privacy: .public)")
        library.backendDidChange()
        schedulePublish(force: true)
        #endif
    }

    /// Shows a one-line notice at the bottom of the nano Music screens.
    func showNotice(_ newNotice: MusicNotice) {
        notice = newNotice
        noticeTask?.cancel()
        let id = newNotice.id
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            if self?.notice?.id == id { self?.notice = nil }
        }
    }

    // MARK: The watch's Apple Music lists

    /// Re-sends the whole catalog now (launch, returning to the foreground, or
    /// the watch asking for a refresh).
    func publishNow() {
        schedulePublish(force: true)
    }

    /// Send the chosen account's library to the watch: after a change of account
    /// or an edit at once, otherwise at most every `republishInterval`.
    func schedulePublish(force: Bool = false) {
        let backend = current
        let key = (backend.kind, backend.revision)
        if !force, let p = publishedRevision, p == key,
           let last = lastCatalog, Date().timeIntervalSince(last.date) < Self.republishInterval { return }
        publishTask?.cancel()
        publishTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            await self?.publishCatalog(from: backend)
        }
    }

    private func publishCatalog(from backend: any MusicAccountBackend) async {
        guard backend.access == .ready else { return }
        do {
            let songs = try await backend.library(.song)
            var lists: [(playlist: MusicEntry, songs: [MusicEntry])] = []
            for p in try await backend.library(.playlist).prefix(100) {
                guard !Task.isCancelled else { return }
                lists.append((p, (try? await backend.children(of: p)) ?? []))
            }
            let catalog = AppleMusicCatalog.make(account: backend.kind, library: songs, playlists: lists)
            guard !Task.isCancelled else { return }
            publish?(catalog)
            publishedRevision = (backend.kind, backend.revision)
            lastCatalog = (Date(), catalog.songs.count, backend.kind)
            catalogError = nil
            Self.log.info("catalog for the watch: \(catalog.songs.count, privacy: .public) songs, \(catalog.playlists.count, privacy: .public) playlists")
        } catch {
            catalogError = error.localizedDescription
            Self.log.error("catalog failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
