import Foundation
import NanoOnWatchCore
import os
import WatchConnectivity

/// What the link looks like right now (both apps show it).
struct LinkSnapshot: Equatable, Sendable {
    var activated = false
    var isPaired = false
    var isCounterpartInstalled = false
    var isReachable = false
}

/// `SyncTransport` over WCSession. Shared by the iPhone and watch apps.
///
/// - Commands: `sendMessage` when the other app is reachable (immediate), otherwise
///   `transferUserInfo` (queued, survives the other app not running). Every
///   command is idempotent, so the rare double delivery after a reply timeout is
///   harmless.
/// - Inventory: application context ("latest wins"), or a file when it is larger
///   than `InventoryDelivery.contextLimit`.
/// - Files: `transferFile` with a `TransferItem` in the metadata. The Simulator
///   does not support file transfers; that path is verified only by the Core
///   loopback tests until it runs on a real iPhone and Apple Watch.
@MainActor
final class WCSessionTransport: NSObject, SyncTransport, WCSessionDelegate {
    nonisolated static let log = Logger(subsystem: AppIdentity.logSubsystem, category: "sync")

    var onMessage: ((SyncMessage) -> Void)?
    var onFile: ((URL, TransferItem) -> Void)?
    var onFileFinished: ((TransferItem, Error?) -> Void)?
    var onState: ((LinkSnapshot) -> Void)?
    /// A payload from a newer protocol arrived.
    var onUnsupportedVersion: ((Int) -> Void)?
    /// Watch: the iPhone sent the chosen account's Apple Music catalog.
    var onCatalog: ((AppleMusicCatalog) -> Void)?
    /// Watch remote control (immediate-only): commands and state over sendMessage.
    var onRemote: ((WatchRemoteMessage) -> Void)?
    /// A remote sendMessage failed (no queue, no retry).
    var onRemoteDeliveryFailed: (() -> Void)?
    /// Watch: the iPhone's Settings › Radio area (nil = Automatic).
    var onRadioArea: ((RadioArea?) -> Void)?
    /// Watch: ClioPod's Ice from the iPhone (`IceBox.syncKey`).
    var onIce: ((IceBox) -> Void)?
    /// ClioPod: other payloads under a `clio.` key (stations pinned on iPhone).
    var onClio: ((String, Data) -> Void)?
    /// Watch: the iPhone's latest now-playing snapshot (application context fallback).
    var onRemoteSnapshot: ((WatchRemoteSnapshot) -> Void)?
    /// Watch: an iPhone video file arrived for standalone playback.
    var onClioFile: ((URL, String) -> Void)?

    /// Everything published to the application context, merged so that the
    /// inventory, the Apple Music catalog and the now-playing snapshot do not
    /// overwrite one another (the context is a single "latest wins" dictionary).
    private var contextBag: [String: Any] = [:]

    /// Where received files are moved during the delegate callback (the system
    /// deletes them when it returns), and where outgoing temporary files live.
    nonisolated let inbox: URL
    nonisolated let outbox: URL
    private(set) var snapshot = LinkSnapshot()

    /// Reading WCSession's queues waits for WatchConnectivity's own work, for seconds
    /// when many files are queued. On the main thread that froze the iPhone app until
    /// the system killed it (2026-12-21), so these calls run here, in order.
    #if !SELF_EDITION
    nonisolated private static let sessionQueue = DispatchQueue(label: "clio.wcsession", qos: .utility)
    #else
    nonisolated private static let sessionQueue = DispatchQueue(label: "nano.wcsession", qos: .utility)
    #endif
    /// What `outstandingTransferKeys` answers without asking WCSession.
    private var inFlight: Set<String> = []
    /// Finished while the queue was being read at activation.
    private var finishedKeys: Set<String> = []

    override init() {
        #if !SELF_EDITION
        let base = URL.cachesDirectory.appending(path: "ClioSync", directoryHint: .isDirectory)
        #else
        let base = URL.cachesDirectory.appending(path: "NanoSync", directoryHint: .isDirectory)
        #endif
        inbox = base.appending(path: "Inbox", directoryHint: .isDirectory)
        outbox = base.appending(path: "Outbox", directoryHint: .isDirectory)
        for d in [inbox, outbox] { try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        super.init()
    }

    var isSupported: Bool { WCSession.isSupported() }

    func activate() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    /// A new file in the outbox, deleted after its transfer finishes.
    func outboxURL(_ name: String) -> URL {
        outbox.appending(path: "\(UUID().uuidString)-\(name)")
    }

    // MARK: SyncTransport

    func send(_ message: SyncMessage) {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return }
        guard let dict = try? message.dictionary() else { return }
        let session = WCSession.default
        if session.isReachable {
            // @Sendable: WatchConnectivity calls this on its own queue; without it
            // the closure inherits @MainActor from this class and traps there.
            session.sendMessage(dict, replyHandler: nil) { @Sendable error in
                Self.log.info("sendMessage failed (\(error.localizedDescription, privacy: .public)); queued instead")
                Task { @MainActor in
                    if let again = try? message.dictionary() { WCSession.default.transferUserInfo(again) }
                }
            }
        } else {
            session.transferUserInfo(dict)
        }
    }

    /// Ticket B remote control: immediate only. Returns false when the other app
    /// is not reachable or the session is not activated; nothing is queued, so a
    /// command pressed while offline never runs later.
    @discardableResult
    func sendRemote(_ message: WatchRemoteMessage) -> Bool {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated,
              WCSession.default.isReachable,
              let dict = try? WatchRemoteCodec.dictionary(for: message) else { return false }
        WCSession.default.sendMessage(dict, replyHandler: nil) { @Sendable [weak self] error in
            Self.log.info("remote sendMessage failed: \(error.localizedDescription, privacy: .public)")
            Task { @MainActor in self?.onRemoteDeliveryFailed?() }
        }
        return true
    }

    /// Sends now when the other side is reachable, otherwise queues it to arrive
    /// when that app next runs (a moment saved on the watch with the iPhone away).
    func sendOrQueueRemote(_ message: WatchRemoteMessage) -> Bool {
        if sendRemote(message) { return true }
        guard WCSession.isSupported(), WCSession.default.activationState == .activated,
              let dict = try? WatchRemoteCodec.dictionary(for: message) else { return false }
        WCSession.default.transferUserInfo(dict)
        return true
    }

    func publish(_ inventory: WatchInventory) {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return }
        guard let dict = try? SyncMessage.inventory(inventory).dictionary(),
              let data = dict[SyncProtocol.messageKey] as? Data else { return }
        switch InventoryDelivery.choose(encodedBytes: data.count) {
        case .context:
            mergeContext(dict)
        case .file:
            let url = outboxURL("inventory.json")
            do {
                try data.write(to: url)
                // Replace an inventory file still waiting to go.
                Self.sessionQueue.async {
                    for t in WCSession.default.outstandingFileTransfers
                    where (try? TransferItem(metadata: t.file.metadata)) == .inventory { t.cancel() }
                }
                transferFile(url, item: .inventory)
            } catch {
                Self.log.error("inventory file: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Merge `entries` into the single application context and publish it.
    private func mergeContext(_ entries: [String: Any]) {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return }
        contextBag.merge(entries) { _, new in new }
        do {
            try WCSession.default.updateApplicationContext(contextBag)
        } catch {
            Self.log.error("application context: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// iPhone: publish the latest now-playing snapshot through the application
    /// context, so the watch can show it at once even when `sendMessage` cannot
    /// reach the iPhone (locked or in the background).
    func publishRemoteSnapshot(_ snapshot: WatchRemoteSnapshot) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        // Keep the context comfortably under WatchConnectivity's 256 KB limit.
        guard data.count <= 200_000 else { return }
        mergeContext([WatchRemoteSnapshot.key: data])
    }

    /// iPhone: send the chosen account's Apple Music catalog. It has its own key
    /// (`AppleMusicCatalog.key`), so an older watch app ignores it. Latest wins:
    /// the application context, or a file replacing any catalog file still queued.
    func publishCatalog(_ catalog: AppleMusicCatalog) {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return }
        do {
            let payload = try catalog.payload()
            Self.sessionQueue.async {
                for t in WCSession.default.outstandingFileTransfers where t.file.metadata?[AppleMusicCatalog.key] != nil {
                    t.cancel()
                }
            }
            switch AppleMusicCatalog.delivery(payloadBytes: payload.count) {
            case .context:
                mergeContext([AppleMusicCatalog.key: payload])
            case .file:
                let url = outboxURL("catalog.bin")
                try payload.write(to: url)
                // The metadata carries only a marker; the catalog is the file.
                Self.sessionQueue.async {
                    WCSession.default.transferFile(url, metadata: [AppleMusicCatalog.key: Data()])
                }
            }
            Self.log.info("published catalog: \(catalog.songs.count, privacy: .public) songs, \(payload.count, privacy: .public) bytes")
        } catch {
            Self.log.error("catalog: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// iPhone: the radio area chosen in Settings › Radio, queued so the watch gets it
    /// even when its app is not running. Its own key: an older watch app ignores it.
    func sendRadioArea(_ area: RadioArea?) {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return }
        replaceUserInfo(RadioArea.syncKey, RadioArea.payload(area))
    }

    /// iPhone: ClioPod's Ice, queued so the watch gets it when its app next runs.
    /// Latest wins: an older copy still waiting is cancelled.
    func sendIce(_ box: IceBox) {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated,
              let payload = box.payload() else { return }
        replaceUserInfo(IceBox.syncKey, payload)
    }

    /// ClioPod: a `clio.` payload, queued like Ice; latest wins per key.
    func sendClio(_ key: String, _ data: Data) {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return }
        replaceUserInfo(key, data)
    }

    #if SELF_EDITION
    /// The chosen face: at once when the other app is open, and queued, so it is
    /// there the next time that app runs. The receiver ignores the second copy.
    func sendFace(_ data: Data) {
        sendClio(FaceChoice.syncKey, data)
        guard WCSession.isSupported(), WCSession.default.activationState == .activated,
              WCSession.default.isReachable else { return }
        WCSession.default.sendMessage([FaceChoice.syncKey: data], replyHandler: nil) { @Sendable error in
            Self.log.info("face sendMessage failed: \(error.localizedDescription, privacy: .public)")
        }
    }
    #endif

    private func replaceUserInfo(_ key: String, _ data: Data) {
        Self.sessionQueue.async {
            for t in WCSession.default.outstandingUserInfoTransfers where t.userInfo[key] != nil { t.cancel() }
            WCSession.default.transferUserInfo([key: data])
        }
    }

    /// iPhone: copy an imported video to the watch for standalone playback.
    func transferClioVideo(url: URL, id: String) {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return }
        Self.sessionQueue.async {
            for t in WCSession.default.outstandingFileTransfers
            where (t.file.metadata?[ClioWatchCarryKeys.videoFileID] as? String) == id { t.cancel() }
            WCSession.default.transferFile(url, metadata: [ClioWatchCarryKeys.videoFileID: id])
        }
    }

    func transferFile(_ url: URL, item: TransferItem) {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated,
              (try? item.metadata()) != nil else { return }
        inFlight.insert(item.key)
        finishedKeys.remove(item.key)
        Self.sessionQueue.async {
            guard let metadata = try? item.metadata() else { return }
            WCSession.default.transferFile(url, metadata: metadata)
            Self.log.info("queued file \(item.key, privacy: .public)")
        }
    }

    var outstandingTransferKeys: Set<String> {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return [] }
        return inFlight
    }

    // MARK: Delegate (called on a background queue)

    nonisolated private func publishState(_ session: WCSession) {
        var s = LinkSnapshot()
        s.activated = session.activationState == .activated
        #if os(iOS)
        s.isPaired = session.isPaired
        s.isCounterpartInstalled = session.isWatchAppInstalled
        #else
        s.isPaired = true
        s.isCounterpartInstalled = session.isCompanionAppInstalled
        #endif
        s.isReachable = session.isReachable
        let snap = s
        Task { @MainActor in
            self.snapshot = snap
            self.onState?(snap)
        }
    }

    nonisolated private func deliver(_ dict: [String: Any], channel: String) {
        // An application context can carry several payloads at once (inventory,
        // catalog, now-playing snapshot, ClioPod mirrors), so every key is handled.
        for (key, value) in dict {
            guard let payload = value as? Data else { continue }
            if key == WatchRemoteProtocol.key {
                deliverRemote(payload, channel: channel)
            } else if key == WatchRemoteSnapshot.key {
                deliverSnapshot(payload, channel: channel)
            } else if key == AppleMusicCatalog.key {
                deliverCatalog(payload, channel: channel)
            } else if key == IceBox.syncKey {
                if let box = IceBox.decode(payload: payload) {
                    Task { @MainActor in self.onIce?(box) }
                }
            } else if key == RadioArea.syncKey {
                let area = RadioArea.decode(payload)
                Task { @MainActor in self.onRadioArea?(area) }
            } else if key.hasPrefix("clio.") {
                let name = key
                Task { @MainActor in self.onClio?(name, payload) }
            }
        }
        guard let raw = dict[SyncProtocol.messageKey] as? Data else { return }
        do {
            let message = try SyncMessage(dictionary: [SyncProtocol.messageKey: raw])
            Task { @MainActor in
                Self.log.info("received \(channel, privacy: .public) \(String(describing: message).prefix(80), privacy: .public)")
                self.onMessage?(message)
            }
        } catch SyncDecodeError.unsupportedVersion(let v) {
            Task { @MainActor in self.onUnsupportedVersion?(v) }
        } catch {
            Self.log.error("ignored a \(channel, privacy: .public) payload: \(String(describing: error), privacy: .public)")
        }
    }

    nonisolated private func deliverSnapshot(_ payload: Data, channel: String) {
        guard let snapshot = try? JSONDecoder().decode(WatchRemoteSnapshot.self, from: payload) else {
            Self.log.error("ignored a \(channel, privacy: .public) now-playing snapshot")
            return
        }
        Task { @MainActor in self.onRemoteSnapshot?(snapshot) }
    }

    nonisolated private func deliverRemote(_ payload: Data, channel: String) {
        do {
            let message = try WatchRemoteCodec.decode(payload)
            Task { @MainActor in
                self.onRemote?(message)
            }
        } catch {
            Self.log.error("ignored a \(channel, privacy: .public) remote payload: \(String(describing: error), privacy: .public)")
        }
    }

    nonisolated private func deliverCatalog(_ payload: Data, channel: String) {
        do {
            let catalog = try AppleMusicCatalog.decode(payload: payload)
            Task { @MainActor in
                Self.log.info("received catalog via \(channel, privacy: .public): \(catalog.songs.count, privacy: .public) songs")
                self.onCatalog?(catalog)
            }
        } catch {
            // A newer catalog format is ignored: the watch keeps what it shows.
            Self.log.error("ignored a \(channel, privacy: .public) catalog: \(String(describing: error), privacy: .public)")
        }
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
        if let error { Self.log.error("activation: \(error.localizedDescription, privacy: .public)") }
        // Files still queued from an earlier run, before anyone hears the link is up:
        // a sync that starts without them would queue them again.
        Self.sessionQueue.async {
            let queued = Set(WCSession.default.outstandingFileTransfers.compactMap { try? TransferItem(metadata: $0.file.metadata).key })
            Task { @MainActor in
                self.inFlight.formUnion(queued.subtracting(self.finishedKeys))
                self.finishedKeys = []
            }
            self.publishState(WCSession.default)
        }
        // A context that arrived while we were not running.
        let context = session.receivedApplicationContext
        if !context.isEmpty { deliver(context, channel: "context") }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) { publishState(session) }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        deliver(message, channel: "message")
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        deliver(userInfo, channel: "userInfo")
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        deliver(applicationContext, channel: "context")
    }

    nonisolated func session(_ session: WCSession, didReceive file: WCSessionFile) {
        if let videoID = file.metadata?[ClioWatchCarryKeys.videoFileID] as? String {
            let ext = file.fileURL.pathExtension.isEmpty ? "mp4" : file.fileURL.pathExtension
            let staged = inbox.appending(path: "\(UUID().uuidString).\(ext)")
            do {
                try FileManager.default.moveItem(at: file.fileURL, to: staged)
                Task { @MainActor in
                    self.onClioFile?(staged, videoID)
                    try? FileManager.default.removeItem(at: staged)
                }
            } catch {
                Self.log.error("could not keep video \(videoID, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
            return
        }
        if file.metadata?[AppleMusicCatalog.key] != nil {
            if let data = try? Data(contentsOf: file.fileURL) { deliverCatalog(data, channel: "catalog file") }
            return
        }
        let item: TransferItem
        do {
            item = try TransferItem(metadata: file.metadata)
        } catch SyncDecodeError.unsupportedVersion(let v) {
            Task { @MainActor in self.onUnsupportedVersion?(v) }
            return
        } catch {
            Self.log.error("ignored a file without sync metadata")
            return
        }
        // The file is deleted when this method returns: move it now.
        let staged = inbox.appending(path: "\(UUID().uuidString).\(file.fileURL.pathExtension)")
        do {
            try FileManager.default.moveItem(at: file.fileURL, to: staged)
        } catch {
            Self.log.error("could not keep \(item.key, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return
        }
        if item == .inventory {
            if let data = try? Data(contentsOf: staged) {
                deliver([SyncProtocol.messageKey: data], channel: "inventory file")
            }
            try? FileManager.default.removeItem(at: staged)
            return
        }
        Task { @MainActor in
            self.onFile?(staged, item)
            // Whatever the handler did not move away is not needed any more.
            try? FileManager.default.removeItem(at: staged)
        }
    }

    nonisolated func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        let item = try? TransferItem(metadata: fileTransfer.file.metadata)
        let url = fileTransfer.file.fileURL
        let message = error?.localizedDescription
        Task { @MainActor in
            if url.path.hasPrefix(self.outbox.path) { try? FileManager.default.removeItem(at: url) }
            guard let item else { return }
            self.inFlight.remove(item.key)
            self.finishedKeys.insert(item.key)
            Self.log.info("file \(item.key, privacy: .public) finished\(message.map { " with error: \($0)" } ?? "", privacy: .public)")
            self.onFileFinished?(item, message.map { NSError(domain: "WCSession", code: 1, userInfo: [NSLocalizedDescriptionKey: $0]) })
        }
    }

    #if os(iOS)
    nonisolated func sessionWatchStateDidChange(_ session: WCSession) { publishState(session) }
    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}
    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        // Another watch: its queue is read when the session activates again.
        Task { @MainActor in self.inFlight = [] }
        session.activate()
    }
    #else
    nonisolated func sessionCompanionAppInstalledDidChange(_ session: WCSession) { publishState(session) }
    #endif
}
