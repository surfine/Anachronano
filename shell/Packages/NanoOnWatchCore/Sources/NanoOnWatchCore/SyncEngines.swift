import Foundation

// The two ends of the sync, without WatchConnectivity. Each app wraps WCSession in
// a `SyncTransport` and hands what arrives to its engine; the tests connect the
// two engines with a loopback transport instead (the Simulator cannot transfer
// files, so this is where the file path is exercised before a real device).

/// Moves sync data to the other device.
@MainActor
public protocol SyncTransport: AnyObject {
    /// Queued, in order, delivered even if the other app is not running
    /// (`transferUserInfo`).
    func send(_ message: SyncMessage)
    /// Watch only: the latest inventory replaces any earlier one (application context).
    func publish(_ inventory: WatchInventory)
    /// Background file transfer (`transferFile`). The transport owns the file afterwards.
    func transferFile(_ url: URL, item: TransferItem)
    /// Keys of files queued and not yet delivered or failed.
    var outstandingTransferKeys: Set<String> { get }
}

// MARK: - Watch

/// What the watch app does with what arrives. `LibraryStore` implements it.
@MainActor
public protocol WatchSyncHost: AnyObject {
    func inventory() -> WatchInventory
    func importTrack(fileAt url: URL, metadata: TrackMetadata) throws
    func importArtwork(fileAt url: URL, trackID: String) throws
    func updateTracks(_ metadata: [TrackMetadata]) throws
    func removeTracks(_ ids: [String]) throws
    func upsertPlaylists(_ playlists: [PlaylistMetadata]) throws
    func removePlaylists(_ ids: [String]) throws
    func importPhoto(fileAt url: URL, metadata: PhotoMetadata) throws
    func removePhotos(_ ids: [String]) throws
    func upsertPhotoAlbums(_ albums: [PhotoAlbumMetadata]) throws
    func removePhotoAlbums(_ ids: [String]) throws
    /// Memos waiting to go (pending, with a file), oldest first.
    func memosAwaitingTransfer() -> [(memo: VoiceMemoRecord, file: URL)]
    /// Memos marked as being sent.
    func sendingMemoIDs() -> [String]
    func markMemoSending(id: String)
    func memoTransferFailed(id: String)
    /// Deletes the memo only if it is being sent; returns whether it did.
    @discardableResult func confirmMemoTransferred(id: String) -> Bool
    func keepMemoNotes(_ notes: [MemoNote])
}

public extension WatchSyncHost {
    func keepMemoNotes(_ notes: [MemoNote]) {}
}

@MainActor
public final class WatchSyncEngine {
    public let host: WatchSyncHost
    public let transport: SyncTransport
    /// The last thing that went wrong, for the log.
    public private(set) var lastError: String?
    public private(set) var filesImported = 0

    public init(host: WatchSyncHost, transport: SyncTransport) {
        self.host = host
        self.transport = transport
    }

    /// At launch / activation: recover memos whose transfer was cut off and report
    /// the inventory. With the nano's face memos go when the iPhone syncs (`requestInventory`),
    /// as they did when iTunes synced; with ClioPod's, the moment they are recorded.
    public func start() {
        for id in MemoTransferReconciler.memosToResend(sending: host.sendingMemoIDs(),
                                                       outstandingKeys: transport.outstandingTransferKeys) {
            host.memoTransferFailed(id: id)
        }
        publishInventory()
    }

    public func publishInventory() {
        transport.publish(host.inventory())
    }

    /// Queue every pending memo that is not already in flight.
    public func sendPendingMemos() {
        let outstanding = transport.outstandingTransferKeys
        for (memo, file) in host.memosAwaitingTransfer() where !outstanding.contains(TransferItem.memoKey(memo.id)) {
            guard FileManager.default.fileExists(atPath: file.path) else { continue }
            host.markMemoSending(id: memo.id)
            transport.transferFile(file, item: .voiceMemo(memo))
        }
    }

    public func receive(_ message: SyncMessage) {
        do {
            switch message {
            case .requestInventory:
                publishInventory()
                sendPendingMemos()
                return
            case .inventory:
                return // the watch does not take inventories
            case let .removeTracks(ids): try host.removeTracks(ids)
            case let .updateTracks(m): try host.updateTracks(m)
            case let .upsertPlaylists(p): try host.upsertPlaylists(p)
            case let .removePlaylists(ids): try host.removePlaylists(ids)
            case let .removePhotos(ids): try host.removePhotos(ids)
            case let .upsertPhotoAlbums(a): try host.upsertPhotoAlbums(a)
            case let .removePhotoAlbums(ids): try host.removePhotoAlbums(ids)
            case let .memoReceived(id):
                host.confirmMemoTransferred(id: id)
            case let .memoNotes(notes):
                host.keepMemoNotes(notes)
                return
            }
        } catch {
            lastError = "\(message): \(error)"
        }
        publishInventory()
    }

    /// A file arrived. `url` is only valid during this call (WCSessionFile).
    public func receiveFile(_ url: URL, item: TransferItem) {
        do {
            switch item {
            case let .track(m): try host.importTrack(fileAt: url, metadata: m)
            case let .artwork(id): try host.importArtwork(fileAt: url, trackID: id)
            case let .photo(p): try host.importPhoto(fileAt: url, metadata: p)
            case .voiceMemo, .inventory: return // iPhone → watch never sends these
            }
            filesImported += 1
        } catch {
            lastError = "\(item.key): \(error)"
        }
        publishInventory()
    }

    /// The system finished (or gave up on) one of our transfers.
    public func transferFinished(_ item: TransferItem, error: Error?) {
        guard case let .voiceMemo(memo) = item else { return }
        if error != nil {
            host.memoTransferFailed(id: memo.id)
        }
        // On success the memo stays `.sending` until the iPhone's `memoReceived`.
    }
}

// MARK: - iPhone

/// Produces the files a sync sends. The iPhone app exports with
/// AVAssetExportSession / PhotoKit; tests write small files.
@MainActor
public protocol SyncMediaSource: AnyObject {
    func exportTrack(id: String) async throws -> URL
    func exportArtwork(trackID: String) async throws -> URL?
    func renderPhoto(id: String) async throws -> URL
}

/// Where the iPhone keeps voice memos that came from the watch.
@MainActor
public protocol MemoInbox: AnyObject {
    func contains(memoID: String) -> Bool
    /// Move the file in and record it. Must be durable before it returns: the
    /// watch deletes its copy once it hears back.
    func save(fileAt url: URL, record: VoiceMemoRecord) throws
}

@MainActor
public final class PhoneSyncEngine {
    public enum Phase: Equatable, Sendable {
        case idle
        case waitingForWatch
        case preparing(done: Int, total: Int)
        case queued(files: Int)
        case failed(SyncFailure)
    }

    public let transport: SyncTransport
    public let media: SyncMediaSource
    public let inbox: MemoInbox
    public private(set) var inventory: WatchInventory?
    public private(set) var phase: Phase = .idle
    public private(set) var lastPlan: SyncPlan?
    public private(set) var lastSyncDate: Date?
    /// Tracks or photos that failed to export in the last sync.
    public private(set) var exportFailures: [String] = []
    /// Set when the watch speaks a newer protocol.
    public var watchNeedsNewerPhone = false
    /// Called after every inventory, so the app can start an automatic sync.
    public var onInventory: (@MainActor (WatchInventory) -> Void)?
    public var onChange: (@MainActor () -> Void)?
    public var reserveBytes: Int64 = SyncPlanner.defaultReserveBytes

    public init(transport: SyncTransport, media: SyncMediaSource, inbox: MemoInbox, lastSyncDate: Date? = nil) {
        self.transport = transport
        self.media = media
        self.inbox = inbox
        self.lastSyncDate = lastSyncDate
    }

    public func requestInventory() {
        transport.send(.requestInventory)
    }

    public func receive(_ message: SyncMessage) {
        guard case let .inventory(inv) = message else { return }
        if inv.protocolVersion > SyncProtocol.version { watchNeedsNewerPhone = true }
        inventory = inv
        onChange?()
        onInventory?(inv)
    }

    /// A memo arrived from the watch: keep it (once), then confirm. A copy that
    /// arrives again is confirmed again, so the watch can finish deleting it.
    public func receiveFile(_ url: URL, item: TransferItem) {
        guard case let .voiceMemo(record) = item else { return }
        do {
            if !inbox.contains(memoID: record.id) {
                try inbox.save(fileAt: url, record: record)
            }
            transport.send(.memoReceived(record.id))
        } catch {
            // No confirmation: the watch keeps the memo and sends it again.
            phase = .failed(.memoNotSaved(error.localizedDescription))
            onChange?()
        }
    }

    /// Song details read only for songs on the watch (`SyncPlanner.plan` `detail`).
    public var trackDetail: (TrackMetadata) -> TrackMetadata = { $0 }

    public func plan(music: PhoneLibrary, musicSettings: MusicSyncSettings,
                     photos: PhonePhotoCatalog, photoSettings: PhotoSyncSettings) -> SyncPlan? {
        guard let inventory else { return nil }
        return SyncPlanner.plan(music: music, musicSettings: musicSettings, photos: photos, photoSettings: photoSettings,
                                inventory: inventory, inFlight: transport.outstandingTransferKeys,
                                reserveBytes: reserveBytes, detail: trackDetail)
    }

    /// Make the watch match the settings. Removals and metadata go first (they free
    /// space and need no file); then files; playlists and albums last, so they
    /// name tracks that are already queued. Returns the plan it carried out.
    @discardableResult
    public func sync(music: PhoneLibrary, musicSettings: MusicSyncSettings,
                     photos: PhonePhotoCatalog, photoSettings: PhotoSyncSettings,
                     now: @autoclosure () -> Date = Date()) async -> SyncPlan? {
        guard !watchNeedsNewerPhone else {
            phase = .failed(.watchAppNewer)
            onChange?()
            return nil
        }
        guard let plan = plan(music: music, musicSettings: musicSettings, photos: photos, photoSettings: photoSettings) else {
            phase = .waitingForWatch
            transport.send(.requestInventory)
            onChange?()
            return nil
        }
        lastPlan = plan
        exportFailures = []
        for m in SyncMessage.batched(plan.removeTrackIDs, SyncMessage.removeTracks) { transport.send(m) }
        for m in SyncMessage.batched(plan.removePhotoIDs, SyncMessage.removePhotos) { transport.send(m) }
        for m in SyncMessage.batched(plan.removePlaylistIDs, SyncMessage.removePlaylists) { transport.send(m) }
        for m in SyncMessage.batched(plan.removePhotoAlbumIDs, SyncMessage.removePhotoAlbums) { transport.send(m) }
        for m in SyncMessage.batchedTrackUpdates(plan.updateTracks) { transport.send(m) }

        let total = plan.fileCount
        var done = 0
        phase = .preparing(done: 0, total: total)
        onChange?()
        func step() {
            done += 1
            phase = .preparing(done: done, total: total)
            onChange?()
        }
        for m in plan.addTracks {
            do {
                let url = try await media.exportTrack(id: m.id)
                transport.transferFile(url, item: .track(m))
            } catch {
                exportFailures.append(m.id)
            }
            step()
        }
        for id in plan.sendArtwork {
            if let url = try? await media.exportArtwork(trackID: id) {
                transport.transferFile(url, item: .artwork(trackID: id))
            }
            step()
        }
        for p in plan.addPhotos {
            do {
                let url = try await media.renderPhoto(id: p.id)
                transport.transferFile(url, item: .photo(p))
            } catch {
                exportFailures.append(p.id)
            }
            step()
        }
        for m in SyncMessage.batched(plan.upsertPlaylists, SyncMessage.upsertPlaylists) { transport.send(m) }
        for m in SyncMessage.batched(plan.upsertPhotoAlbums, SyncMessage.upsertPhotoAlbums) { transport.send(m) }
        transport.send(.requestInventory)
        lastSyncDate = now()
        phase = .queued(files: total - exportFailures.count)
        onChange?()
        return plan
    }
}
